defmodule Mob.Router do
  @moduledoc """
  Owns navigation, and the one process per live screen that serves it.

  Which stacks exist, which is active, and one `Mob.Screen.Server` per live
  screen — this process starts them, stops them, and restarts one that crashes.
  It keeps the `:mob_screen` registered name, so the native layer's
  `enif_whereis_pid` lookups (back gesture, alert actions, notifications) are
  unaffected.

  ## Not in the per-message path

  A screen handling an ordinary message never touches this process. Native
  events reach a screen directly: `Mob.Listener` unwraps the envelope and sends
  to the screen's own pid, the screen renders, and `Mob.Sender` commits. The
  router hears only about navigation.

  That is the property MOB-113 exists to guarantee, and it is what makes one
  process per screen affordable. An earlier costing of this design assumed a
  router in the loop and concluded per-screen processes could not escape a hop
  per message; splitting the router from the sender is what dissolved that.

  `Mob.Screen` delegates its public API here, so callers keep using
  `Mob.Screen.dispatch/3` and friends.

  ## A navigation entry

  `%{module:, pid:, params:, ref:}`.

  `params` is carried because a restart has to reproduce the screen exactly —
  one that mounts on `%{id: id}` cannot come back from `%{}`.

  `ref` identifies the screen to `Mob.Sender`, and is unique **per screen**,
  not per stack. Every screen is a live process that repaints on any message it
  receives, including the ones below the top of a stack; keyed by stack, a timer
  tick in a screen the user cannot see would commit its tree — tap table
  included — over the screen they can. The sender only commits the tree whose
  ref is active. The ref survives a restart, because the replacement is the same
  logical screen.

  See `decisions/2026-08-28-screen-processes-and-supervision.md`.

  ## One router per window scene

  An app with several windows (iPad scenes, MOB-245) runs one router per
  window. The router `start_root/3` starts is the **primary**: it registers
  `:mob_screen`, is unbound to any scene id and renders to native's default
  scene, exactly as a single-window app always has. `Mob.Scenes` starts a
  router per further scene with `start_scene/3`; those are **bound** to their
  scene id, which their screens render into and read their window from. See
  `decisions/2026-10-02-one-router-per-window-scene.md`.
  """

  use GenServer

  require Logger

  # Stopping a screen must not block the owner forever on one that is wedged in
  # a long callback. GenServer.stop/3 otherwise waits :infinity.
  @stop_timeout_ms 5_000

  # A screen that mounts fine but crashes on every render otherwise loops at
  # full speed — measured at ~6500 restarts/sec, each writing a log line. An
  # OTP supervisor would cap this with max_restart_intensity; the owner restarts
  # screens itself (it is the only thing that knows where one sat), so it has to
  # carry the ceiling too.
  @max_restarts 5
  @restart_window_ms 10_000

  @doc """
  Start a screen process linked to the calling process.

  `params` is passed as the first argument to `mount/3`.
  """
  @spec start_link(module(), map(), keyword()) :: GenServer.on_start()
  def start_link(screen_module, params, opts \\ []) do
    {nif, opts} = Keyword.pop(opts, :nif, :mob_nif)

    GenServer.start_link(
      __MODULE__,
      {screen_module, params, :no_render, :android, nif, nil, %{primary: false, scene: nil}},
      opts
    )
  end

  @doc """
  Start the router of a further window scene, bound to scene id `scene`
  (MOB-245). `Mob.Scenes` calls this when a scene connects that no router
  shows; apps don't.

  It renders like `start_root/3` but into `scene`, does not register
  `:mob_screen` and does not end the app when it is left with no live screen:
  that window keeps its last frame. Takes `:nif`.
  """
  @spec start_scene(module(), map(), keyword()) :: GenServer.on_start()
  def start_scene(screen_module, params, opts) do
    {scene, opts} = Keyword.pop!(opts, :scene)
    {nif, opts} = Keyword.pop(opts, :nif, :mob_nif)
    roles = %{primary: false, scene: scene}
    init_arg = {screen_module, params, :render, nif.platform(), nif, nil, roles}

    case GenServer.start_link(__MODULE__, init_arg, opts) do
      {:error, reason} = error ->
        Logger.error(
          "[mob] the screen of window scene #{inspect(scene)} (#{inspect(screen_module)}) " <>
            "failed to start: " <> Mob.CrashReport.format(reason)
        )

        error

      started ->
        started
    end
  end

  @doc """
  Return the module of the currently active screen in the navigation stack.
  Intended for testing and debugging.
  """
  @spec get_current_module(pid()) :: module()
  def get_current_module(pid), do: GenServer.call(pid, :get_current_module)

  @doc """
  Return the navigation history (list of `{module, socket}` pairs, head = most recent).
  Intended for testing and debugging.
  """
  @spec get_nav_history(pid()) :: [{module(), Mob.Socket.t() | nil}]
  def get_nav_history(pid), do: GenServer.call(pid, :get_nav_history)

  @doc """
  Every screen entry the router holds, as `{module, pid}` — current, history and
  parked tabs alike.

  For `Mob.Invariant`: `get_nav_history/1` returns sockets, which is what a test
  wants, but an invariant needs the pids in order to ask whether they are still
  alive.
  """
  @spec entries(pid()) :: [{module(), pid()}]
  def entries(pid), do: GenServer.call(pid, :__entries__)

  @doc """
  Start a screen as the root UI screen. Calls mount, renders the component tree
  via `Mob.Renderer`, and calls `set_root` on the resulting view.

  This is the main entry point for production use. `start_link/2` is for tests
  (no NIF calls).

  ## When no screen is left

  If the root screen fails to start (its `mount/3` returns an error or
  raises) while no other router is live, or the current screen crashes,
  can't be restarted and there is no other live screen to fall back to, the
  app would sit on a blank screen for good: the process stays alive, so
  relaunching from the launcher brings the same blank process back. On a
  device (the real `:mob_nif`), the router logs the reason, flushes the
  logger and ends the process with `System.halt(1)`, so the next launch boots
  fresh. That also lets a plugin that watches for a launch that never
  becomes stable (mob_deliver's probation) see this one die.

  `:on_no_live_screen` replaces that behaviour with a 1-arity function called
  with the module of the screen that failed. Anything injected as `:nif`
  (host tests) gets no action by default, so a test VM is never halted.
  """
  @spec start_root(module(), map(), keyword()) :: GenServer.on_start()
  def start_root(screen_module, params \\ %{}, opts \\ []) do
    {nif, opts} = Keyword.pop(opts, :nif, :mob_nif)

    {on_no_live_screen, opts} =
      Keyword.pop(opts, :on_no_live_screen, default_on_no_live_screen(nif))

    platform = nif.platform()

    init_arg =
      {screen_module, params, :render, platform, nif, on_no_live_screen,
       %{primary: true, scene: nil}}

    case GenServer.start_link(__MODULE__, init_arg, opts) do
      {:error, reason} = error ->
        # A failed init leaves no crash log of its own, and the caller is
        # usually an on_start that ignores the result: without this the app
        # sits on a black screen with nothing in logcat.
        Logger.error(
          "[mob] root screen #{inspect(screen_module)} failed to start; the app has no screen: " <>
            Mob.CrashReport.format(reason)
        )

        # Nothing else registered as the router means no screen will ever
        # show; the same blank process a relaunch would bring back as the
        # render-crash give-up path.
        if on_no_live_screen && is_nil(Process.whereis(:mob_screen)) do
          end_app(
            on_no_live_screen,
            screen_module,
            "root screen #{inspect(screen_module)} failed to start"
          )
        end

        error

      started ->
        started
    end
  end

  defp default_on_no_live_screen(:mob_nif), do: &halt_app/1
  defp default_on_no_live_screen(_injected_nif), do: nil

  @doc false
  # Public so the default can be named as a capture; not API.
  @spec halt_app(module()) :: no_return()
  def halt_app(_screen_module) do
    # The native logger handler writes synchronously, but a queued message in
    # Logger's own pipeline would be lost with the VM.
    Logger.flush()
    System.halt(1)
  end

  @doc false
  # Called by `Mob.Theme.set/1`. Colour, spacing, radius and font tokens are
  # resolved when a screen paints, so a screen keeps its last paint's palette
  # until something repaints it: an adaptive theme's light/dark flip repainted
  # the root background natively and left every screen's text in the old
  # palette (MOB-575). Every window's router hears it and tells the screen it
  # is showing.
  #
  # From a separate process, so `set/1` never waits on Mob.Scenes: it is
  # called from screens, inside the router's own synchronous mount.
  @spec theme_changed() :: :ok
  def theme_changed do
    primary = Process.whereis(:mob_screen)

    if primary || Process.whereis(Mob.Scenes) do
      spawn(fn ->
        # The primary first, so it is told even if Mob.Scenes goes away
        # under the list call.
        if primary, do: send(primary, {:mob_theme, :changed})

        for {_scene, router} <- Mob.Scenes.list(),
            router != primary,
            do: send(router, {:mob_theme, :changed})
      end)
    end

    :ok
  end

  @doc """
  Dispatch a UI event to the screen process. Returns `:ok` synchronously once
  the event has been processed and the state updated.
  """
  @spec dispatch(pid(), term(), map()) :: :ok
  def dispatch(pid, event, params), do: GenServer.call(pid, {:event, event, params}, :infinity)

  @doc """
  Return the current socket state of a running screen, or `nil` while that
  screen is being restarted.

  Intended for testing and debugging — not for production app logic.
  """
  @spec get_socket(pid()) :: Mob.Socket.t() | nil
  def get_socket(pid), do: GenServer.call(pid, :get_socket)

  @doc """
  Return the pid of the process owning the currently active screen.

  Each live screen is its own process since MOB-112; this is how tooling
  reaches the one that is on screen.
  """
  @spec get_screen_pid(GenServer.server()) :: pid()
  def get_screen_pid(pid), do: GenServer.call(pid, :get_screen_pid)

  @doc false
  @spec reset_navigation(map(), module(), module()) :: map()
  def reset_navigation(nav, new_module, nav_module \\ Mob.Nav) do
    if function_exported?(nav_module, :reset, 2) do
      nav_module.reset(nav, new_module)
    else
      roots = Map.get(nav, :roots, %{})

      active =
        Enum.find_value(Map.get(nav, :order, []), :__mob_root__, fn name ->
          if Map.get(roots, name) == new_module, do: name
        end)

      nav
      |> Map.put(:active, active)
      |> Map.put(:history, [])
      |> Map.put(:parked, %{})
    end
  end

  @doc false
  @spec reset_all_supported?(module(), module()) :: boolean()
  def reset_all_supported?(
        screen_server \\ Mob.Screen.Server,
        screen_state \\ Mob.ScreenState
      ) do
    Code.ensure_loaded?(screen_server) and
      function_exported?(screen_server, :discard_persisted_state, 1) and
      Code.ensure_loaded?(screen_state) and
      function_exported?(screen_state, :delete_all, 0)
  end

  # ── GenServer callbacks ───────────────────────────────────────────────────

  @impl GenServer
  # The six-element form is what a caller compiled before MOB-245 passes (hot
  # code push): a render-mode router started that way was the app's root.
  def init({screen_module, params, render_mode, platform, nif, on_no_live_screen}) do
    roles = %{primary: render_mode == :render, scene: nil}
    init({screen_module, params, render_mode, platform, nif, on_no_live_screen, roles})
  end

  def init({screen_module, params, render_mode, platform, nif, on_no_live_screen, roles}) do
    # Linked *and* trapping. Linking alone makes the owner die with any screen
    # it stops or that crashes; trapping alone orphans every screen when the
    # owner dies — and an orphaned persisted screen keeps dumping to
    # Mob.ScreenState under the same key as its live replacement. Together the
    # owner sees each exit as a message and screens still come down with it.
    Process.flag(:trap_exit, true)

    primary? = render_mode == :render and roles.primary

    if render_mode == :render do
      if primary?, do: Process.register(self(), :mob_screen)
      # Renders are casts, so a missing sender would blank the screen silently.
      Mob.Sender.ensure_started()
      # Started before the first render: that render is what bakes the
      # listener's pid into the native tap handles.
      Mob.Listener.ensure_started()
    end

    # The app's root: every further window scene starts from the same screen
    # and params (MOB-245). A cast, so Mob.Scenes can tell this router which
    # scene it now shows without calling into a process still in init.
    if primary? do
      Mob.Scenes.ensure_started()
      Mob.Scenes.register_primary(self(), screen_module, params, nif)
    end

    # Notifications native stored while no router was registered: the tap
    # that launched the app from a killed state, and anything that arrived
    # during boot. Taken now, right after registering (see
    # :mob_notification_stored), and delivered once the root screen has
    # mounted, from init itself: a notification sent live while the screen
    # mounts waits in the mailbox, so it still arrives after these.
    stored_notifications =
      if primary?, do: take_stored_notifications(nif), else: []

    # Links native stored the same way (Mob.Link): the one that launched the
    # app, and any that arrived during boot. Taken now and delivered from init
    # after the root screen mounts, for the same reasons. Like notifications,
    # only the app's root router takes them, not a further window's (MOB-245).
    stored_links = if primary?, do: take_stored_links(nif), else: []

    # Seed the stacks this app declared. The screen we are about to mount
    # becomes the active stack's current screen; every other declared stack
    # stays unmounted until first visited.
    nav = Mob.Nav.from_layout(Mob.Nav.Registry.layout(platform), screen_module)

    state = %{
      current: nil,
      nav: nav,
      render_mode: render_mode,
      platform: platform,
      nif: nif,
      scene: roles.scene,
      screens: %{},
      restarts: %{},
      on_no_live_screen: on_no_live_screen
    }

    if roles.scene do
      # A further window's router (MOB-245) is started from Mob.Scenes, which
      # must not wait on the root screen's mount: that mount may call
      # Mob.Scene.list/0, and every window's events route through Mob.Scenes.
      # Calls to this router queue behind the continue.
      {:ok, state, {:continue, {:mount_root, screen_module, params}}}
    else
      case mount_root(screen_module, params, state) do
        {:ok, state} ->
          state = deliver_stored_notifications(stored_notifications, state)
          {:ok, deliver_links(stored_links, :launch, state)}

        {:error, reason} ->
          {:stop, reason}
      end
    end
  end

  @impl GenServer
  def handle_continue({:mount_root, screen_module, params}, state) do
    case mount_root(screen_module, params, state) do
      {:ok, state} ->
        {:noreply, state}

      {:error, reason} ->
        Logger.error(
          "[mob] the screen of window scene #{inspect(state.scene)} (#{inspect(screen_module)}) " <>
            "failed to start: " <> Mob.CrashReport.format(reason)
        )

        {:stop, reason, state}
    end
  end

  defp mount_root(screen_module, params, state) do
    case start_screen(screen_module, params, state) do
      {:ok, entry, state} ->
        state = make_current(state, entry, :none)
        if state.render_mode == :render, do: paint(entry, :none, state)
        {:ok, state}

      {:error, _reason} = error ->
        error
    end
  end

  @impl GenServer
  def handle_call({:event, event, params}, _from, state) do
    # The whole point of MOB-112: a crash in the user's handle_event must not
    # come back up this call and take the owner — and with it navigation and
    # every sibling screen — down. The exit that follows restarts the screen.
    case safe_call(fn -> Mob.Screen.Server.dispatch(state.current.pid, event, params) end) do
      {:ok, {:ok, nav_action}} -> {:reply, :ok, apply_nav_action(nav_action, state, :sync)}
      {:exit, _reason} -> {:reply, :ok, state}
    end
  end

  def handle_call({:navigate, nav_action}, _from, state) do
    {:reply, :ok, apply_nav_action(nav_action, state, :sync)}
  end

  def handle_call(:get_socket, _from, state) do
    {:reply, current_socket(state), state}
  end

  def handle_call(:get_screen_pid, _from, state) do
    {:reply, state.current.pid, state}
  end

  def handle_call(:get_current_module, _from, state) do
    {:reply, state.current.module, state}
  end

  # Every entry the router is holding — current, history, and parked tabs —
  # as {module, pid}. `get_nav_history/1` returns sockets, which is what a test
  # wants; an invariant needs the pids to ask whether they are alive.
  def handle_call(:__entries__, _from, state) do
    {:reply, Enum.map(all_entries(state), &{&1.module, &1.pid}), state}
  end

  def handle_call(:get_nav_history, _from, state) do
    {:reply, Enum.map(Mob.Nav.history(state.nav), &entry_with_socket/1), state}
  end

  def handle_call(:inspect, _from, state) do
    socket = current_socket(state)

    # The tree is built in the screen's own process. Calling render/1 here would
    # run user code in the owner, so a raise in it — reached by Mob.Test.tree/1,
    # i.e. the debugging path — would kill navigation and every screen.
    tree =
      case safe_call(fn -> Mob.Screen.Server.tree(state.current.pid) end) do
        {:ok, tree} -> tree
        {:exit, _reason} -> nil
      end

    info = %{
      screen: state.current.module,
      assigns: socket && socket.assigns,
      nav_history: Enum.map(Mob.Nav.history(state.nav), & &1.module),
      tree: tree
    }

    {:reply, info, state}
  end

  @impl GenServer
  def handle_cast(:__mob_hot_reload__, state) do
    # A broadcast, not one cast: every live screen has to repaint with the
    # newly loaded code, not just the one on screen.
    Enum.each(all_entries(state), &Mob.Screen.Server.hot_reload(&1.pid))
    {:noreply, state}
  end

  @impl GenServer
  # A screen's callback asked to navigate. Only the active screen may drive
  # navigation — a background screen's timer must not yank the stack out from
  # under whatever the user is looking at.
  def handle_info({:nav_action, action, from}, state) do
    if from == state.current.pid do
      {:noreply, apply_nav_action(action, state, :async)}
    else
      {:noreply, state}
    end
  end

  # A screen exited. Trapping turns this into a message rather than the owner's
  # death — the isolation MOB-112 exists to deliver. A pid we have already
  # dropped from `screens` was stopped deliberately, so its exit is expected.
  # Any alert fallback it hadn't acknowledged goes to the screen on top now.
  def handle_info({:EXIT, pid, reason}, state) do
    state = readdress_alert_fallbacks(state, pid)

    case Map.pop(state.screens, pid) do
      {nil, _screens} ->
        {:noreply, deliver_alert_fallbacks(state)}

      {entry, screens} ->
        state = restart_screen(entry, reason, %{state | screens: screens})
        {:noreply, deliver_alert_fallbacks(state)}
    end
  end

  # MOB-610. Native couldn't hand an alert's answer to the screen that showed
  # it (that screen stopped), so it belongs to the screen on top. Held until
  # that screen acknowledges it: the screen on top may be the very one that
  # stopped, its EXIT still queued behind this, or a replacement that dies
  # before reading it. Each EXIT, and each screen stop_screen/2 stops, sends
  # what that screen hadn't acknowledged to the screen on top after it. The
  # screen acknowledges before anything else it sends here, and its EXIT or
  # DOWN comes after that, so an answer it took is never sent on to another
  # screen.
  def handle_info({:mob_alert_fallback, id, action}, state) do
    fallback = {id, action, nil}
    state = Map.update(state, :alert_fallbacks, [fallback], &(&1 ++ [fallback]))
    {:noreply, deliver_alert_fallbacks(state)}
  end

  def handle_info({:mob_alert_fallback_ack, id}, state) do
    {:noreply, Map.update(state, :alert_fallbacks, [], &List.keydelete(&1, id, 0))}
  end

  # A screen stop_screen/2 stopped, which sends no EXIT (it was unlinked),
  # still held fallbacks. Queued behind any acknowledgement it sent (see
  # stop_screen/2), so only the ones it never took go to the screen on top.
  def handle_info({:__mob_alert_fallbacks_of__, pid}, state) do
    {:noreply, state |> readdress_alert_fallbacks(pid) |> deliver_alert_fallbacks()}
  end

  # Every notification native hands over, as Mob.Notification's JSON envelope.
  # `target` is the pid registered through mob_notify, or nil. Decoded here,
  # once for both platforms, rather than natively per platform; see
  # Mob.Notification. Anything native stored first goes first: a sender can
  # store, then lose the race to poke this process against a live send.
  def handle_info({:mob_notification, json, target}, state) when is_binary(json) do
    state = deliver_stored_notifications(take_stored_notifications(state.nif), state)
    {:noreply, deliver_envelope(json, target, state)}
  end

  # Native stored a notification instead of sending it, because this process
  # was not registered when it checked, and then saw it registered. Taking
  # here covers a store that landed after init's take.
  def handle_info(:mob_notification_stored, state) do
    {:noreply, deliver_stored_notifications(take_stored_notifications(state.nif), state)}
  end

  # A link the app was opened with while this process ran (Mob.Link). As with
  # notifications, anything native stored first goes first; a stored link
  # arrived while the app was starting, so it is a :launch one.
  def handle_info({:mob_link, url}, state) when is_binary(url) do
    state = deliver_links(take_stored_links(state.nif), :launch, state)
    {:noreply, deliver_link(url, :running, state)}
  end

  # Native stored a link and then found this process registered; see
  # :mob_notification_stored.
  def handle_info(:mob_link_stored, state) do
    {:noreply, deliver_links(take_stored_links(state.nif), :launch, state)}
  end

  # System back gesture (Android back button/gesture, iOS edge-pan). Native
  # never navigates on its own: both platforms only report the gesture, so
  # every screen gets back navigation here without implementing anything. A
  # WebView in this router's window with history of its own goes back within
  # the page first. Then a screen that defines handle_back/1 decides (MOB-611).
  def handle_info({:mob, :back}, state) do
    cond do
      state.render_mode == :render && webview_can_go_back?(state) ->
        webview_go_back(state)
        {:noreply, state}

      screen_back(state.current) == :stay ->
        {:noreply, state}

      true ->
        {:noreply, system_back(state)}
    end
  end

  # The window's size class changed (MOB-204). Every live screen gets it —
  # current, history and parked tabs — because each holds `:size_class` in its
  # own socket and the screen the user returns to must already have the class
  # of the window it reappears in. A screen holding the value already drops it.
  def handle_info({:mob_size_class, _h, _v} = message, state) do
    Enum.each(all_entries(state), &send(&1.pid, message))
    {:noreply, state}
  end

  # The window's reserved regions changed (MOB-202). Every live screen gets
  # them, for the same reason every one gets a size class.
  def handle_info({:mob_reserved_regions, _regions} = message, state) do
    Enum.each(all_entries(state), &send(&1.pid, message))
    {:noreply, state}
  end

  # The theme changed (`theme_changed/0`). Only the screen on show repaints.
  # Any other screen's frame would be dropped by Mob.Sender, and a screen
  # popped back to or a parked tab switched to repaints unconditionally when
  # it becomes current, in whatever theme is set then.
  def handle_info({:mob_theme, :changed} = message, state) do
    send(state.current.pid, message)
    {:noreply, state}
  end

  # Mob.Scenes moved this router to another window scene (MOB-245): the scene
  # it showed was the last and went away, and iPadOS connected a new session
  # instead of bringing it back. The screens hear first, so they read the new
  # window from here on; then the current one is re-activated under the new
  # scene, which drops the old scene from the sender, and repainted into it.
  def handle_info({:mob_scene_bind, scene}, state) when is_binary(scene) do
    old = Map.get(state, :scene)
    state = Map.put(state, :scene, scene)
    Enum.each(all_entries(state), &send(&1.pid, {:mob_scene, :bound, scene}))

    if is_binary(old) and old != scene, do: Mob.Sender.deactivate_scene(old)

    state = make_current(state, state.current, :none)
    paint(state.current, :none, state)
    {:noreply, state}
  end

  # mob_dev sends a deploy's reload as a bare message to :mob_screen, which
  # names one window's router. Every window repaints with the new code: this
  # router's screens, and every other window's router (MOB-245). Asked from a
  # separate process so this router never waits on Mob.Scenes.
  def handle_info(:__mob_hot_reload__, state) do
    me = self()

    spawn(fn ->
      for {_scene, router} <- Mob.Scenes.list(),
          router != me,
          do: GenServer.cast(router, :__mob_hot_reload__)
    end)

    handle_cast(:__mob_hot_reload__, state)
  end

  # Anything else addressed to :mob_screen — device events, notifications,
  # plugin messages — belongs to the screen the user is looking at.
  def handle_info(message, state) do
    send(state.current.pid, message)
    {:noreply, state}
  end

  @impl GenServer
  def terminate(_reason, _state) do
    # Deliberately does NOT stop screens. They are linked and trap exits, so
    # each shuts down gracefully on its own — gen_server turns the parent's EXIT
    # into a terminate/2 call, which runs the user's terminate/2 and the final
    # state dump.
    #
    # Calling GenServer.stop/3 here instead corrupts the owner's own exit: the
    # screen's :shutdown travels back while the owner is mid-terminate and
    # replaces its reason, so a clean stop(owner, :normal) exits :shutdown.
    :ok
  end

  # ── Screen lifecycle ──────────────────────────────────────────────────────

  # Calling into a screen that is mid-crash must not propagate into the owner.
  # The exit signal that follows is what actually repairs the screen.
  defp safe_call(fun) do
    {:ok, fun.()}
  catch
    :exit, reason -> {:exit, reason}
  end

  # The current screen's handle_back/1 answer, `:pop` for a screen without one.
  # A screen that crashes answering counts as :stay: no answer is no consent to
  # leave. The exit then restarts (remounts) it like any crash, and the restart
  # limit pops a screen that keeps crashing.
  defp screen_back(%{module: module, pid: pid}) do
    if function_exported?(module, :handle_back, 1) do
      case safe_call(fn -> Mob.Screen.Server.back(pid) end) do
        {:ok, decision} -> decision
        {:exit, _reason} -> :stay
      end
    else
      :pop
    end
  end

  defp system_back(state) do
    case {Mob.Nav.history(state.nav), Mob.Nav.back_target(state.nav)} do
      {[_ | _], _} ->
        apply_nav_action({:pop}, state, :async)

      # Nothing left to pop on a secondary stack: fall back to the first one
      # rather than exiting and discarding every parked stack.
      {[], {:switch, target}} ->
        apply_nav_action({:switch_tab, target}, state, :async)

      {[], :exit} ->
        if state.render_mode == :render, do: state.nif.exit_app()
        state
    end
  end

  defp start_screen(module, params, state), do: start_screen(module, params, make_ref(), state)

  defp start_screen(module, params, ref, state) do
    start_screen(module, params, ref, state, [])
  end

  defp start_screen(module, params, ref, state, screen_opts) do
    opts = [
      module: module,
      params: params,
      ref: ref,
      owner: self(),
      render_mode: state.render_mode,
      platform: state.platform,
      nif: state.nif,
      restore_persisted_state: Keyword.get(screen_opts, :restore_persisted_state, true),
      # Map.get: a router started before MOB-245 (hot code push) is unbound.
      scene: Map.get(state, :scene)
    ]

    case Mob.Screen.Server.start_link(opts) do
      {:ok, pid} ->
        entry = %{module: module, pid: pid, params: params, ref: ref}
        {:ok, entry, %{state | screens: Map.put(state.screens, pid, entry)}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # The single place `current` changes. The sender is told here and nowhere
  # else, so only the screen the user is looking at can commit a frame.
  defp make_current(state, entry, transition) do
    case Map.get(state, :scene) do
      nil -> make_current_unbound(state, entry, transition)
      scene -> make_current_in_scene(state, entry, transition, scene)
    end
  end

  defp make_current_unbound(state, entry, transition) do
    # Before activating, from this process, so the sender has it when this
    # screen's first frame commits (:after_first_render names the screen).
    if function_exported?(Mob.Sender, :note_active_screen, 2),
      do: Mob.Sender.note_active_screen(entry.ref, entry.module)

    activation_token =
      if activation_frame_supported?() do
        Mob.Sender.activate_frame(entry.ref, transition)
      else
        Mob.Sender.activate(entry.ref, transition)
        nil
      end

    %{state | current: Map.put(entry, :activation_token, activation_token)}
  end

  # A router bound to a window scene (MOB-245) activates per scene, so its
  # screen and every other window's are committed side by side. Bound routers
  # only exist with a sender that knows scenes, so no fallback is needed.
  defp make_current_in_scene(state, entry, transition, scene) do
    Mob.Sender.note_active_screen(entry.ref, entry.module, scene)
    activation_token = Mob.Sender.activate_frame(entry.ref, transition, scene)
    %{state | current: Map.put(entry, :activation_token, activation_token)}
  end

  # A bound router asks about the WebView in its own window (MOB-245): the back
  # gesture of one window must not step another window's page history.
  defp webview_can_go_back?(state) do
    case Map.get(state, :scene) do
      nil -> state.nif.webview_can_go_back()
      scene -> state.nif.webview_can_go_back(scene)
    end
  end

  defp webview_go_back(state) do
    case Map.get(state, :scene) do
      nil -> state.nif.webview_go_back()
      scene -> state.nif.webview_go_back(scene)
    end
  end

  # During a code push modules are loaded independently. Only enter the token
  # protocol once every participant can carry it end-to-end; otherwise use the
  # established activation/render API until the next navigation.
  defp activation_frame_supported? do
    function_exported?(Mob.Sender, :activate_frame, 2) and
      function_exported?(Mob.Sender, :render, 6) and
      function_exported?(Mob.Screen.Server, :render, 3) and
      function_exported?(Mob.Screen.Server, :render_sync, 3)
  end

  # Each held fallback not yet sent to a live screen goes to the screen on top,
  # tagged with this router so the screen can acknowledge it. One whose screen
  # is still alive waits for its acknowledgement.
  defp deliver_alert_fallbacks(state) do
    pid = state.current && state.current.pid

    case Map.get(state, :alert_fallbacks, []) do
      [_ | _] = held when is_pid(pid) ->
        held =
          Enum.map(held, fn
            {id, action, nil} ->
              send(pid, {:mob_alert_fallback, id, action, self()})
              {id, action, pid}

            sent ->
              sent
          end)

        Map.put(state, :alert_fallbacks, held)

      _none_or_no_screen ->
        state
    end
  end

  # `pid` exited without acknowledging these, so they go out again.
  defp readdress_alert_fallbacks(state, pid) do
    case Map.get(state, :alert_fallbacks) do
      nil ->
        state

      held ->
        Map.put(state, :alert_fallbacks, Enum.map(held, &unsend(&1, pid)))
    end
  end

  defp unsend({id, action, pid}, pid), do: {id, action, nil}
  defp unsend(fallback, _pid), do: fallback

  defp all_entries(state) do
    parked =
      state.nav
      |> Map.get(:parked, %{})
      |> Enum.flat_map(fn {_name, %{current: current, history: history}} ->
        [current | history]
      end)

    ([state.current] ++ Mob.Nav.history(state.nav) ++ parked)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq_by(& &1.pid)
  end

  defp current_socket(state) do
    case safe_call(fn -> Mob.Screen.Server.socket(state.current.pid) end) do
      {:ok, socket} -> socket
      {:exit, _reason} -> nil
    end
  end

  defp entry_with_socket(entry) do
    case safe_call(fn -> Mob.Screen.Server.socket(entry.pid) end) do
      {:ok, socket} -> {entry.module, socket}
      {:exit, _reason} -> {entry.module, nil}
    end
  end

  # A crashed screen is re-mounted in place, with the params and stack ref it
  # was created with. It loses its assigns — a restart runs mount/3 again —
  # which is the documented consequence of the isolation.
  defp restart_screen(entry, reason, state) do
    {allowed?, state} = record_restart(entry.ref, state)

    if allowed? do
      do_restart_screen(entry, reason, state)
    else
      Logger.error(
        "[mob] screen #{inspect(entry.module)} crashed #{@max_restarts + 1} times in " <>
          "#{@restart_window_ms}ms and is being given up on rather than restarted in a loop. " <>
          "Reason: " <> Mob.CrashReport.format(reason)
      )

      recover_from_failed_restart(entry, state)
    end
  end

  # Sliding window per screen ref, so the ceiling follows a logical screen
  # across its restarts rather than resetting with each new pid.
  defp record_restart(ref, state) do
    now = System.monotonic_time(:millisecond)
    recent = Map.get(state.restarts, ref, []) |> Enum.filter(&(now - &1 < @restart_window_ms))
    state = %{state | restarts: Map.put(state.restarts, ref, [now | recent])}
    {length(recent) < @max_restarts, state}
  end

  defp do_restart_screen(%{pid: dead_pid} = entry, reason, state) do
    log_restart(entry.module, reason)

    case start_screen(entry.module, entry.params, entry.ref, state) do
      {:ok, new_entry, state} ->
        state = substitute(state, dead_pid, new_entry)
        if state.current.pid == new_entry.pid, do: paint(new_entry, :none, state)
        state

      {:error, mount_reason} ->
        # Re-mounting failed, so the screen cannot come back. Leaving the dead
        # entry in place would freeze the app silently — every later event
        # would call a corpse and return :ok. Pop to whatever is underneath if
        # there is anything; otherwise say so loudly rather than pretend.
        log_restart_failure(entry.module, mount_reason)
        recover_from_failed_restart(entry, state)
    end
  end

  defp substitute(state, dead_pid, new_entry) do
    new_entry =
      case state.current do
        %{pid: ^dead_pid} = current ->
          Map.put(new_entry, :activation_token, Map.get(current, :activation_token))

        _other ->
          new_entry
      end

    replace = fn
      %{pid: ^dead_pid} -> new_entry
      other -> other
    end

    nav =
      state.nav
      |> Mob.Nav.put_history(Enum.map(Mob.Nav.history(state.nav), replace))
      |> Mob.Nav.map_parked(replace)

    current = if state.current.pid == dead_pid, do: new_entry, else: state.current
    %{state | nav: nav, current: current}
  end

  defp recover_from_failed_restart(%{pid: dead_pid} = entry, state) do
    cond do
      state.current.pid != dead_pid ->
        # A background screen. Drop it from the stack it sat in rather than
        # leave a corpse for a later pop or tab switch to restore.
        drop_entry(state, dead_pid)

      Mob.Nav.history(state.nav) != [] ->
        state = drop_entry(state, dead_pid)
        [previous | rest] = Mob.Nav.history(state.nav)

        state =
          make_current(
            %{state | nav: Mob.Nav.put_history(state.nav, rest)},
            previous,
            replacing(:pop)
          )

        paint(previous, :none, state)
        state

      true ->
        fall_back_to_parked_stack(entry, state)
    end
  end

  # "Nothing beneath it" is the *common* shape in a tab-bar app — every tab root
  # has an empty history — and there is usually a live screen parked under
  # another tab. Leaving a dead pid as `current` bricks the app: every later
  # event is safe_call'd into a corpse and replies :ok, while a perfectly good
  # screen sits parked one call away.
  defp fall_back_to_parked_stack(entry, state) do
    with [name | _] <- Mob.Nav.parked_stacks(state.nav),
         {:switched, nav, live} <- Mob.Nav.switch(state.nav, name, entry) do
      # switch/3 parks the dead entry under the outgoing stack; drop it straight
      # after, so nothing can restore a corpse by switching back.
      nav = Mob.Nav.drop_parked(nav, &(&1.pid == entry.pid))
      # Tagged for the same reason the sibling recovery branch is: `entry` is a
      # corpse and has just been dropped from the parked list, so the tree the
      # presenter is holding for it can never be shown again.
      state = make_current(%{state | nav: nav}, live, replacing(:pop))
      paint(live, :none, state)
      state
    else
      _ ->
        Logger.error(
          "[mob] #{inspect(entry.module)} could not be restarted and there is no other live " <>
            "screen to fall back to. The app has no live screen."
        )

        no_live_screen(entry.module, state)
    end
  end

  # Map.get: a router started before this key existed (hot code push) has no
  # action to take.
  defp no_live_screen(module, state) do
    case Map.get(state, :on_no_live_screen) do
      nil ->
        state

      action ->
        end_app(action, module, "no live screen after #{inspect(module)} could not be restarted")
        state
    end
  end

  # Staying up would leave a blank process that a relaunch from the launcher
  # only brings back to the front.
  defp end_app(action, module, why) do
    Logger.error("[mob] ending the app process so the next launch starts fresh (#{why})")
    action.(module)
  end

  defp drop_entry(state, dead_pid) do
    dead? = fn %{pid: pid} -> pid == dead_pid end

    nav =
      state.nav
      |> Mob.Nav.put_history(Enum.reject(Mob.Nav.history(state.nav), dead?))
      |> Mob.Nav.drop_parked(dead?)

    %{state | nav: nav}
  end

  # MOB-310. A screen's exit reason carries its socket (a FunctionClauseError's
  # stack frame holds the call's arguments) and exception messages embed
  # assigns, and this line reaches logcat in release builds.
  defp log_restart(module, reason) do
    Logger.error(
      "[mob] screen #{inspect(module)} crashed and is being restarted; its assigns are lost. " <>
        "Reason: " <> Mob.CrashReport.format(reason)
    )
  end

  defp log_restart_failure(module, reason) do
    Logger.error(
      "[mob] screen #{inspect(module)} could not be restarted — mount/3 failed: " <>
        Mob.CrashReport.format(reason)
    )
  end

  defp paint(entry, transition, state), do: do_paint(entry, transition, state, :async)

  defp do_paint(_entry, _transition, %{render_mode: :no_render}, _mode), do: :ok

  defp do_paint(entry, transition, state, :sync) do
    # Unprotected, this is the other way a screen crash killed the owner: the
    # user's render/1 runs inside the screen, and a raise there exits this call.
    token = activation_token(entry, state)

    case safe_call(fn -> render_screen_sync(entry.pid, transition, token) end) do
      {:ok, _} -> :ok
      {:exit, _reason} -> :ok
    end
  end

  defp do_paint(entry, transition, state, :async) do
    token = activation_token(entry, state)

    if token && function_exported?(Mob.Screen.Server, :render, 3) do
      Mob.Screen.Server.render(entry.pid, transition, token)
    else
      Mob.Screen.Server.render(entry.pid, transition)
    end
  end

  defp render_screen_sync(pid, transition, token) do
    if token && function_exported?(Mob.Screen.Server, :render_sync, 3) do
      Mob.Screen.Server.render_sync(pid, transition, token)
    else
      Mob.Screen.Server.render_sync(pid, transition)
    end
  end

  defp activation_token(%{pid: pid}, %{current: %{pid: pid} = current}),
    do: Map.get(current, :activation_token)

  defp activation_token(_entry, _state), do: nil

  # Drop the entry from tracking BEFORE stopping, so the exit we asked for is
  # recognised as deliberate rather than restarted as a crash.
  defp stop_screen(%{pid: pid} = entry, state) do
    # Forget the restart history too — the map is keyed by screen ref and
    # nothing else ever removes a key, so it grows for the owner's lifetime.
    state = %{
      state
      | screens: Map.delete(state.screens, pid),
        restarts: Map.delete(state.restarts, entry.ref)
    }

    stop_process(pid)

    # MOB-610. Any fallback sent to it and not yet acknowledged goes to the
    # screen on top once this navigation is done. stop_process/1 returns after
    # the screen's DOWN, so an acknowledgement it sent is already queued here,
    # ahead of this message, and drops its fallback first.
    if Enum.any?(Map.get(state, :alert_fallbacks, []), &match?({_id, _action, ^pid}, &1)),
      do: send(self(), {:__mob_alert_fallbacks_of__, pid})

    state
  end

  defp discard_screen(entry, state) do
    # This call both deletes the current module/key snapshot and disables the
    # periodic/final dumps before stop_screen/2 asks the process to terminate.
    # The order matters: deleting first and then allowing terminate/2 to dump
    # would immediately recreate the session we are trying to discard.
    safe_call(fn ->
      Mob.Screen.Server.discard_persisted_state(entry.pid, @stop_timeout_ms)
    end)

    stop_screen(entry, state)
  end

  # Returns once `pid` is gone.
  defp stop_process(pid) do
    ref = Process.monitor(pid)

    if Process.alive?(pid) do
      # Unlink first. We are discarding this screen deliberately, so its
      # :shutdown exit must not travel back up the link — during the owner's own
      # terminate/2 that signal overrides the owner's exit reason, which turns a
      # clean GenServer.stop(owner, :normal) into an exit with :shutdown.
      Process.unlink(pid)

      try do
        GenServer.stop(pid, :shutdown, @stop_timeout_ms)
      catch
        # A wedged screen ignores the shutdown request. GenServer.stop/3 kills
        # only its own proxy on timeout, so without this the screen survives —
        # unlinked, untracked, and still dumping to Mob.ScreenState under the
        # same key as its replacement. That is the orphan hazard linking exists
        # to prevent.
        :exit, _reason -> Process.exit(pid, :kill)
      end
    end

    receive do
      {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
    end
  end

  # ── Navigation ────────────────────────────────────────────────────────────

  defp apply_nav_action(nil, state, _mode), do: state

  defp apply_nav_action({:push, dest, params}, state, mode) do
    with {:ok, new_module, route_params} <- mounting_resolve(dest, state, mode) do
      push_resolved(new_module, Map.merge(route_params, params), state, mode)
    end
  end

  defp apply_nav_action({:pop}, state, mode) do
    case Mob.Nav.history(state.nav) do
      [previous | rest] ->
        # The screen being popped off leaves the stack for good, so its process
        # goes with it. The ones still in `rest` stay resident — that is what
        # makes pop restore prior state without re-mounting.
        state = stop_screen(state.current, state)

        state =
          make_current(
            %{state | nav: Mob.Nav.put_history(state.nav, rest)},
            previous,
            replacing(:pop)
          )

        do_paint(previous, :none, state, mode)
        state

      [] ->
        repaint_current(state, mode)
    end
  end

  defp apply_nav_action({:pop_to_root}, state, mode) do
    case Enum.reverse(Mob.Nav.history(state.nav)) do
      [root | _] ->
        discarded = [
          state.current | Enum.reject(Mob.Nav.history(state.nav), &(&1.pid == root.pid))
        ]

        state = Enum.reduce(discarded, state, &stop_screen/2)

        state =
          make_current(%{state | nav: Mob.Nav.put_history(state.nav, [])}, root, replacing(:pop))

        do_paint(root, :none, state, mode)
        state

      [] ->
        repaint_current(state, mode)
    end
  end

  defp apply_nav_action({:pop_to, dest}, state, mode) do
    with {:ok, target, _params} <- safe_resolve(dest, state) do
      pop_to_resolved(target, state, mode)
    end
  end

  # The three-element form predates the transition option. It still arrives from
  # `Mob.Test.reset_to/3`, and from any socket built before a hot code push, so
  # it keeps working and means what it always did.
  defp apply_nav_action({:reset, dest, params}, state, mode) do
    apply_nav_action({:reset, dest, params, :reset}, state, mode)
  end

  defp apply_nav_action({:reset, dest, params, transition}, state, mode) do
    with {:ok, new_module, route_params} <- mounting_resolve(dest, state, mode) do
      reset_resolved(new_module, Map.merge(route_params, params), transition, state, mode)
    end
  end

  defp apply_nav_action({:reset, dest, params, transition, :all}, state, mode) do
    if reset_all_supported?() do
      with {:ok, new_module, route_params} <- mounting_resolve(dest, state, mode) do
        reset_all_resolved(new_module, Map.merge(route_params, params), transition, state, mode)
      end
    else
      refuse_reset_all(state, mode)
    end
  end

  defp apply_nav_action({:switch_tab, tab}, state, mode) do
    apply_tab_switch(tab, :none, state, mode)
  end

  defp apply_nav_action({:switch_tab, tab, transition}, state, mode) do
    apply_tab_switch(tab, transition, %{}, state, mode)
  end

  defp apply_nav_action({:switch_tab, tab, transition, mount_params}, state, mode)
       when is_map(mount_params) do
    apply_tab_switch(tab, transition, mount_params, state, mode)
  end

  # A shape this router does not know. Reachable during a hot code push, where
  # module loading is not atomic: a screen already running new code can hand an
  # action to a router still running old code. Unmatched, that is a
  # FunctionClauseError in the owner — navigation and every live screen down,
  # which is the failure safe_resolve/2 and safe_call/1 exist to prevent.
  # Repaint and carry on instead.
  defp apply_nav_action(action, state, mode) do
    Logger.error(
      "[mob] unrecognised navigation action #{inspect(action)} was ignored. " <>
        "If this followed a hot code push, restart the app to clear it."
    )

    repaint_current(state, mode)
  end

  defp apply_tab_switch(tab, transition, state, mode) do
    apply_tab_switch(tab, transition, %{}, state, mode)
  end

  defp apply_tab_switch(tab, transition, mount_params, state, mode) do
    case Mob.Nav.switch(state.nav, tab, state.current) do
      {:switched, nav, entry} ->
        state = make_current(%{state | nav: nav}, entry, transition)
        do_paint(entry, transition, state, mode)
        state

      {:mount_root, nav, root_module} ->
        # Start first, mutate after. Switching nav before the mount could fail
        # leaves navigation pointing at a stack whose screen never started.
        case start_screen(root_module, mount_params, state) do
          {:ok, entry, state} ->
            state = make_current(%{state | nav: nav}, entry, transition)
            do_paint(entry, transition, state, mode)
            state

          {:error, _reason} ->
            repaint_current(state, mode)
        end

      :noop ->
        repaint_current(state, mode)
    end
  end

  defp push_resolved(new_module, mount_params, state, mode) do
    case start_screen(new_module, mount_params, state) do
      {:ok, entry, state} ->
        nav = Mob.Nav.put_history(state.nav, [state.current | Mob.Nav.history(state.nav)])
        state = make_current(%{state | nav: nav}, entry, :push)
        do_paint(entry, :none, state, mode)
        state

      {:error, _reason} ->
        repaint_current(state, mode)
    end
  end

  # A navigation that REPLACES the navigation stack, tagged so native can tell.
  #
  # Native needs two independent facts: which animation to play, and whether the
  # outgoing screen is still reachable. Since MOB-129 it keeps the outgoing
  # screen's view tree so popping back diffs rather than rebuilds, and holding a
  # tree nobody can navigate back to is pure cost.
  #
  # Those two facts were conflated because both travelled as one atom. Keying
  # the release on the animation name got it wrong in both directions:
  # `reset_to(..., transition: :push)` is documented and replaces the stack, but
  # read as a push and was retained for ever; `switch_tab(..., transition:
  # :reset)` is also documented, does NOT replace the stack — a parked tab can
  # be switched back to — and was released, throwing away the retention.
  #
  # Carried as a TUPLE rather than a suffixed atom. A suffix (`:reset_replace`)
  # was tried first and was wrong: `set_transition/1`'s atom name reaches
  # Android as a raw string, and `MainActivity.kt`'s `when` matches
  # "push"/"pop"/"reset" exactly, so a suffixed value fell to `else` and every
  # `reset_to` silently lost its animation. Those files are app-owned and never
  # re-rendered, so a template fix would not have reached existing apps either.
  # The tuple keeps the wire vocabulary closed — `Mob.Renderer` unwraps it and
  # still sends a plain `:push | :pop | :reset | :none` — and puts the flag on
  # the JSON root, which both platforms already ignore when unknown.
  defp replacing(:none), do: :none
  defp replacing(transition), do: {transition, :replace}

  defp reset_resolved(new_module, mount_params, transition, state, mode) do
    case start_screen(new_module, mount_params, state) do
      {:ok, entry, state} ->
        discarded = [state.current | Mob.Nav.history(state.nav)]
        state = Enum.reduce(discarded, state, &stop_screen/2)

        state =
          make_current(
            %{state | nav: Mob.Nav.put_history(state.nav, [])},
            entry,
            replacing(transition)
          )

        do_paint(entry, :none, state, mode)
        state

      {:error, _reason} ->
        repaint_current(state, mode)
    end
  end

  defp reset_all_resolved(new_module, mount_params, transition, state, mode) do
    discarded = all_entries(state)

    # Mount first and mutate only after it succeeds. An auth reset often points
    # at user code, and a failed mount must not destroy every still-live tab.
    case start_screen(
           new_module,
           mount_params,
           make_ref(),
           state,
           restore_persisted_state: false
         ) do
      {:ok, entry, state} ->
        state = Enum.reduce(discarded, state, &discard_screen/2)
        # Every old screen is now stopped, so nothing from the prior session
        # can recreate a record after this sweep. This also covers one that
        # exited between collection and its synchronous preparation call.
        Mob.ScreenState.delete_all()
        nav = reset_navigation(state.nav, new_module)
        state = make_current(%{state | nav: nav}, entry, replacing(transition))
        do_paint(entry, :none, state, mode)
        state

      {:error, _reason} ->
        repaint_current(state, mode)
    end
  end

  defp pop_to_resolved(target, state, mode) do
    history = Mob.Nav.history(state.nav)

    case pop_to_module(history, target) do
      {:found, previous, rest} ->
        discarded = [state.current | Enum.take_while(history, &(&1.pid != previous.pid))]
        state = Enum.reduce(discarded, state, &stop_screen/2)

        state =
          make_current(
            %{state | nav: Mob.Nav.put_history(state.nav, rest)},
            previous,
            replacing(:pop)
          )

        do_paint(previous, :none, state, mode)
        state

      :not_found ->
        repaint_current(state, mode)
    end
  end

  # A nav action that changed nothing still has to paint. The screen deliberately
  # does not paint when it produced an action, so without this the assigns it set
  # in the same callback would never reach the screen — re-tapping the active tab
  # being the everyday case.
  defp repaint_current(state, mode) do
    do_paint(state.current, :none, state, mode)
    state
  end

  # Destinations that mount a new screen go past the plugins' navigation
  # hooks first (Mob.Router.Hooks): they may redirect, reset or refuse. A
  # refusal behaves like a bad destination — navigation untouched, repaint.
  #
  # A reset verdict is carried out here and returns the resulting state, which
  # the callers' `with` passes straight through like a refusal's: the caller's
  # own action (push, reset, reset :all) no longer applies, and neither do its
  # params. The hook is not consulted again for the reset's own destination —
  # a gate that resets to its "please update" screen would otherwise loop.
  defp mounting_resolve(dest, state, mode) do
    case Mob.Router.Hooks.before_navigate(dest) do
      :ok ->
        safe_resolve(dest, state)

      {:redirect, target} ->
        safe_resolve(target, state)

      {:reset, target} ->
        with {:ok, module, route_params} <- safe_resolve(target, state) do
          if reset_all_supported?(),
            do: reset_all_resolved(module, route_params, :reset, state, mode),
            else: refuse_reset_all(state, mode)
        end

      {:error, reason} ->
        Logger.warning(
          "[mob] navigation to #{inspect(dest)} refused by a navigation hook: #{inspect(reason)}"
        )

        repaint_current(state, :async)
    end
  end

  defp refuse_reset_all(state, mode) do
    Logger.error(
      "[mob] all-stack reset was ignored while older navigation lifecycle code was loaded. " <>
        "Retry after the code push finishes or restart the app."
    )

    repaint_current(state, mode)
  end

  # `push_screen/2` and friends take any atom, and an unregistered one raises.
  # That raise runs in the OWNER, where it would kill navigation and every
  # screen — falsifying the isolation this module's moduledoc promises, over a
  # typo. A bad destination leaves navigation untouched and repaints instead.
  #
  # Returns the state unchanged (via repaint_current/2) rather than an error
  # tuple, so the `with` in each caller falls straight through.
  defp safe_resolve(dest, state) do
    {module, route_params} = resolve_destination(dest)
    {:ok, module, route_params}
  rescue
    error ->
      Logger.error(
        "[mob] navigation to #{inspect(dest)} failed and was ignored: " <>
          Exception.message(error)
      )

      repaint_current(state, :async)
  end

  # Resolves a navigation destination to {module, route_params}. A loaded
  # module navigates directly (no route-bound params); a registered route atom
  # may carry params (Mob.Nav.Registry.register/3 — the data-driven-plugin
  # pattern), merged UNDER the caller's push params at the mount call site.
  defp resolve_destination(dest) when is_atom(dest) do
    case Code.ensure_loaded(dest) do
      {:module, ^dest} ->
        {dest, %{}}

      _ ->
        case Mob.Nav.Registry.lookup_route(dest) do
          {:ok, module, route_params} ->
            {module, route_params}

          {:error, :not_found} ->
            raise ArgumentError,
                  "Mob.Router: unknown navigation destination #{inspect(dest)}. " <>
                    "Register it via Mob.Nav.Registry.register/2 or declare it in " <>
                    "your App.navigation/1."
        end
    end
  end

  defp pop_to_module([], _target), do: :not_found

  defp pop_to_module([%{module: module} = entry | rest], target) do
    if module == target do
      {:found, entry, rest}
    else
      pop_to_module(rest, target)
    end
  end

  # ── Helpers ───────────────────────────────────────────────────────────────

  # Native keeps stored envelopes in a FIFO and hands back one per take,
  # oldest first.
  defp take_stored_notifications(nif) do
    case nif.take_launch_notification() do
      :none -> []
      json -> [json | take_stored_notifications(nif)]
    end
  end

  # Stored envelopes carry no target: the registration of a launching tap
  # belonged to a previous boot, and nothing could register for one that
  # arrived during boot. They go to the current screen.
  defp deliver_stored_notifications(jsons, state) do
    Enum.reduce(jsons, state, &deliver_envelope(&1, nil, &2))
  end

  defp deliver_envelope(json, target, state) do
    case Mob.Notification.decode(json) do
      {:ok, notification} ->
        {:noreply, state} = deliver_notification(notification, target, state)
        state

      {:error, reason} ->
        Logger.error("[mob] dropped a notification that could not be decoded: #{reason}")
        state
    end
  end

  # To the process that registered through mob_notify while it lives; it need
  # not be the screen showing (a tab that called register_push still hears
  # taps from another tab). Otherwise to the current screen, which is also
  # where a cold-launch tap goes: nothing has registered yet at that point.
  defp deliver_notification(notification, target, state) do
    message = {:notification, notification}

    if is_pid(target) and target != self() and Process.alive?(target) do
      send(target, message)
      {:noreply, state}
    else
      handle_info(message, state)
    end
  end

  # Same FIFO shape as the notification store, one URL per take.
  defp take_stored_links(nif) do
    case nif.take_launch_link() do
      :none -> []
      url when is_binary(url) -> [url | take_stored_links(nif)]
    end
  end

  defp deliver_links(urls, source, state),
    do: Enum.reduce(urls, state, &deliver_link(&1, source, &2))

  # Unlike a stored notification's target, the registration is this boot's:
  # Mob.Link.register/1 is Elixir-side, so even the link that launched the app
  # goes to a process registered before the root screen mounted.
  defp deliver_link(url, source, state) do
    message = {:link, %{url: url, source: source}}
    handler = Mob.Link.registered()

    if is_pid(handler) and handler != self() and Process.alive?(handler) do
      send(handler, message)
    else
      send(state.current.pid, message)
    end

    state
  end
end
