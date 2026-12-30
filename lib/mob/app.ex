defmodule Mob.App do
  @moduledoc """
  Behaviour for Mob application entry point.

  ## Usage

      defmodule MyApp do
        use Mob.App

        def navigation(_platform) do
          stack(:home, root: MyApp.HomeScreen)
        end

        def on_start do
          Mob.Screen.start_root(MyApp.HomeScreen)
          Mob.Dist.ensure_started(node: :"my_app@127.0.0.1", cookie: :secret)
        end
      end

  `use Mob.App` generates a `start/0` that the BEAM entry point calls. It
  handles all framework initialization (native logger, navigation registry)
  before delegating to `on_start/0`. App code only goes in `on_start/0`.

  ## Navigation

  Implement `navigation/1` to declare the app's navigation structure.
  Use the helper functions `stack/2`, `tab_bar/1`, and `drawer/1`:

      def navigation(:ios),     do: tab_bar([stack(:home, root: HomeScreen), ...])
      def navigation(:android), do: drawer([stack(:home, root: HomeScreen), ...])
      def navigation(_),        do: stack(:home, root: HomeScreen)

  All `name` atoms used in stacks become valid `push_screen` destinations
  without needing to reference modules directly.
  """

  @callback navigation(platform :: atom()) :: map()

  @doc """
  App-specific startup hook. Called by the generated `start/0` after all
  framework initialization is complete.

  Override to start your root screen, configure Erlang distribution,
  set the Logger level, etc. The default implementation is a no-op.
  """
  @callback on_start() :: term()

  @optional_callbacks [on_start: 0]

  defmacro __using__(opts) do
    theme_opts = Keyword.get(opts, :theme, [])

    # The host OTP app name, captured at compile time. A mob app boots via a
    # custom BEAM entry (not `Application.start`), so `Application.get_application/1`
    # returns nil at runtime — but the host module compiles inside its own Mix
    # project, so `Mix.Project.config[:app]` is the reliable source. Used to find
    # the host's `priv/generated/mob_plugins.exs` (the tier-3/4 runtime manifest).
    otp_app =
      Keyword.get(opts, :otp_app) ||
        try do
          Mix.Project.config()[:app]
        rescue
          # Mix may be absent at expansion; nil falls back to runtime otp_app lookup
          # credo:disable-for-next-line ExSlop.Check.Warning.BlanketRescue
          _ -> nil
        end

    quote do
      @behaviour Mob.App
      import Mob.App

      @mob_otp_app unquote(otp_app)

      @doc """
      Framework entry point — called from the BEAM entry module (e.g.
      `mob_demo.erl`) after OTP applications have started.

      Installs `Mob.NativeLogger` so all Elixir Logger output is routed to
      the platform system log (logcat / NSLog) from this point forward,
      applies the project's config (`Mob.AppConfig`), seeds the
      `Mob.Nav.Registry` from this module's `navigation/1` declarations,
      starts the framework services and the activated plugins
      (`Mob.Plugins.start/0`: their OTP applications, then their `on_start`),
      then calls `on_start/0` for app-specific initialization, and then
      `Mob.App.mark_ready/0`.

      Do not override — implement `on_start/0` instead.
      """
      def start do
        # iOS-only: BEAM's default :native hostname lookup spawns the
        # `inet_gethost` port program via execve, which the iOS app
        # sandbox refuses. Any subsequent code path that resolves a
        # hostname — Node.connect, :erpc.call, gen_tcp.connect with a
        # binary host, Logger forwarding to a named node — crashes the
        # calling process with badarg before this is fixed. Switch to
        # file-only lookup and seed `localhost` so distribution and
        # local TCP work out of the box. Apps that need real outbound
        # DNS layer Mob.DNS.configure_pure_beam/1 on top in on_start/0.
        Mob.App.configure_ios_inet_db()

        Mob.NativeLogger.install()

        # config/*.exs never reaches the device on its own; mob_dev ships it
        # as :mob_app_config. Before anything below reads the environment, and
        # after the logger so a failure is visible. No-op when absent.
        Mob.AppConfig.load()

        # Compile theme from options passed to `use Mob.App, theme: [...]`
        # and store it so Mob.Renderer picks it up on every render.
        # Always called — even with [] this seeds the default theme explicitly.
        Mob.Theme.set(unquote(theme_opts))

        case Mob.Nav.Registry.start_link(__MODULE__) do
          {:ok, _} -> :ok
          {:error, {:already_started, _}} -> :ok
        end

        # Load the activated plugins' tier-3/4 runtime manifest and register
        # their screens into the nav registry (no-op when none are active).
        Mob.Plugins.boot(@mob_otp_app)

        case Mob.State.start_link() do
          {:ok, _} -> :ok
          {:error, {:already_started, _}} -> :ok
        end

        case Mob.ComponentRegistry.start_link() do
          {:ok, _} -> :ok
          {:error, {:already_started, _}} -> :ok
        end

        # The only process allowed to call the render NIFs. Must be up before
        # on_start/0, which is where the app starts its root screen and the
        # first render happens.
        case Mob.Sender.start_link() do
          {:ok, _} -> :ok
          {:error, {:already_started, _}} -> :ok
        end

        # The single inbound entry point from native. Must also be up before the
        # first render, because that render is what bakes the listener's pid
        # into the native tap handles.
        case Mob.Listener.start_link() do
          {:ok, _} -> :ok
          {:error, {:already_started, _}} -> :ok
        end

        # Mob.Device dispatcher + platform fan-out modules. Order matters:
        # the IOS / Android modules must exist before Mob.Device starts,
        # because Mob.Device forwards platform-tagged messages to them.
        case Mob.Device.IOS.start_link() do
          {:ok, _} -> :ok
          {:error, {:already_started, _}} -> :ok
        end

        case Mob.Device.Android.start_link() do
          {:ok, _} -> :ok
          {:error, {:already_started, _}} -> :ok
        end

        case Mob.Device.start_link() do
          {:ok, _} -> :ok
          {:error, {:already_started, _}} -> :ok
        end

        # Adaptive-theme watcher: subscribes to Mob.Device :appearance and
        # re-resolves Mob.Theme on OS color-scheme flips. Started after
        # Mob.Device so the subscribe call has a target.
        case Mob.Theme.AdaptiveWatcher.start_link() do
          {:ok, _} -> :ok
          {:error, {:already_started, _}} -> :ok
        end

        # Start the activated plugins BEFORE the host's own on_start: first
        # their OTP applications (nothing else starts a plugin's supervision
        # tree or its deps on device; a failure is logged and boot continues),
        # then the tier-4 lifecycle (on_start MFAs, supervised children,
        # fore/background dispatcher). The framework services a plugin's
        # on_start depends on (State, Device, ComponentRegistry, …) are
        # already up; running here means a host on_start that never returns
        # (e.g. one that blocks on a run loop — observed on iOS via
        # Mob.Dist.ensure_started) can't starve plugin startup.
        Mob.Plugins.start()

        started = __MODULE__.on_start()
        Mob.App.mark_ready()
        started
      end

      def on_start, do: :ok

      defoverridable on_start: 0
    end
  end

  @doc """
  Tells the platform the app has started: its `on_start/0` has returned, so
  whatever it registers (handlers, screens, plugin state) is in place.

  On Android, a background entry point that starts the BEAM in a process with
  no activity (a `mob_wake` worker after Android reclaimed the app's process)
  waits for this before it delivers anything, through
  `io.mob.plugin.MobRuntime.awaitReady`. An `on_start/0` that raises or never
  returns never gets here, and such a worker gives up at its timeout.

  `use Mob.App`'s `start/0` calls it. An entry point that does not
  `use Mob.App` (a LiveView app's `MobApp`) calls it at the end of its own
  start. A no-op on iOS and off device.
  """
  @spec mark_ready() :: :ok
  def mark_ready do
    :mob_nif.runtime_ready()
    :ok
  catch
    :error, reason when reason in [:undef, :not_loaded] -> :ok
  end

  @doc """
  Apply the iOS-only `:inet_db` workaround so distribution, RPC, and
  TCP-by-hostname don't crash on the first lookup.

  iOS sandboxes any app that isn't Apple's own and refuses `execve` of
  binaries the app didn't get a special pass for. BEAM's default
  `:native` hostname-resolution path spawns the `inet_gethost` port
  program — exactly the kind of `execve` iOS rejects — so the very
  first `:inet.getaddr/2` call (transitively reached by `Node.connect`,
  `:erpc.call`, `gen_tcp.connect/3` with a binary host, etc.) crashes
  the calling process with `:badarg`. The simulator hits the same
  failure for a related but distinct reason: `inet_gethost` doesn't
  live at the path BEAM expects under the mob iOS sim OTP layout.
  Either way, the fix is the same.

  Switching the lookup chain to `[:file]` keeps everything in BEAM's
  in-process name table — no port program, no fork, no `execve`. We
  also seed `localhost` so apps using `@localhost` node names (or any
  `gen_tcp` call that resolves `"localhost"`) work without further
  setup.

  Called automatically by the macro-generated `start/0` before
  anything else, so app `on_start/0` code never has to think about it.
  Apps that need outbound DNS (Req / Finch / Mint to arbitrary hosts)
  can layer `Mob.DNS.configure_pure_beam/1` on top — it upgrades the
  chain to `[:file, :dns]` and seeds fallback nameservers, while the
  file-table entries we add here keep winning.

  Does nothing on `:android` and `:host`, where `inet_gethost` runs.
  Whether it then resolves correctly on physical Android depends on the
  device — see `Mob.DNS`. Safe to call on host BEAM where the NIF isn't
  loaded; rescues the `UndefinedFunctionError` / `ErlangError` and
  returns `:ok`.
  """
  @spec configure_ios_inet_db() :: :ok
  def configure_ios_inet_db do
    case safe_platform() do
      :ios ->
        :inet_db.set_lookup([:file])
        :inet_db.add_host({127, 0, 0, 1}, [~c"localhost"])
        :ok

      _ ->
        :ok
    end
  end

  defp safe_platform do
    :mob_nif.platform()
  rescue
    _ in [UndefinedFunctionError, ErlangError] -> :host
  end

  # ── Navigation helpers ─────────────────────────────────────────────────────

  @doc """
  Declare a navigation stack.

  `name` is the atom identifier used with `push_screen/2,3`, `pop_to/2`,
  and `reset_to/2,3,4`. The `:root` option is the module mounted when the stack
  is first entered.

  Options:
  - `:root` (required) — screen module that is the stack's initial screen
  - `:title` — optional display label shown in tabs or drawer entries
  """
  @spec stack(atom(), keyword()) :: map()
  def stack(name, opts) when is_atom(name) and is_list(opts) do
    %{
      type: :stack,
      name: name,
      root: Keyword.fetch!(opts, :root),
      title: Keyword.get(opts, :title)
    }
  end

  @doc """
  Declare a tab bar containing multiple named stacks.

  Each branch must be a `stack/2` map. Each declared stack keeps its own
  navigation history and its own live screens; switch between them with
  `Mob.Socket.switch_tab/2` (see `Mob.Nav` for the state model).

  No tab-bar chrome is drawn yet — the runtime fully backs the declaration,
  but switching is programmatic for now.
  """
  @spec tab_bar([map()]) :: map()
  def tab_bar(branches) when is_list(branches) do
    %{type: :tab_bar, branches: branches}
  end

  @doc """
  Declare a side drawer containing multiple named stacks.

  Same multi-stack semantics as `tab_bar/1`; the two differ only in intended
  chrome. No drawer chrome is drawn yet — switching is programmatic via
  `Mob.Socket.switch_tab/2` for now.
  """
  @spec drawer([map()]) :: map()
  def drawer(branches) when is_list(branches) do
    %{type: :drawer, branches: branches}
  end
end
