defmodule Mob.ScreenCase do
  @moduledoc """
  The blessed way to unit-test a `Mob.Screen` in the BEAM, no device or
  emulator required. The screen-level analog of `Phoenix.LiveViewTest`.

  A `Mob.Screen` is a GenServer-shaped module: `mount/3` builds state,
  `handle_event/3` and `handle_info/2` mutate it, and `render/1` turns the
  assigns into a **view tree** (plain data: `%{type:, props:, children:}`). That
  last part is the key difference from LiveView: the screen produces a typed
  data structure, not an HTML string, so assertions are tree queries against
  real data instead of brittle string matching.

  This module drives those callbacks directly (the same thing the on-device
  runtime does) and gives you query helpers whose vocabulary matches `Mob.Test`
  (the device-side driver): `assigns/1`, `tree/1`, `find/3`, `flatten/1`. So a
  test reads the same whether it runs here in milliseconds or, later, against a
  real device.

      defmodule MyApp.CounterScreenTest do
        use Mob.ScreenCase

        test "increment bumps the count and the rendered text" do
          view = mount_screen(MyApp.CounterScreen)
          assert assigns(view).count == 0

          view = render_event(view, "increment")
          assert assigns(view).count == 1
          assert text(view) =~ "Count: 1"
          assert find(view, :button, tag: "increment")

          # cheap native-contract check: every node the screen emits is a
          # type the Compose / SwiftUI layer actually renders.
          assert_renderable(view)
        end
      end

  ## What this does and does not catch

  This is tier 1 of the testing pyramid: it exercises **logic, state, and the
  shape of the view tree**, fast and deterministically. `assert_renderable/2`
  adds a tier-2 **contract** check (does the tree only use renderable node
  types). Neither runs the native layer, so they cannot catch a node that
  renders wrong or behaves wrong on a real iOS/Android build. That needs a
  device test driven through `Mob.Test`. Weight your suite heavily toward this
  module, with a thin band of device tests for the things only hardware proves.
  """

  use ExUnit.CaseTemplate

  using do
    quote do
      import Mob.ScreenCase
    end
  end

  # Many screens read or write `Mob.State` in `mount/3` (the home screen reads
  # the theme, for one), and it is DETS-backed, so without it open every such
  # screen crashes in `mix test` with a `:dets` argument error. It is one
  # globally named store, so concurrently running screen tests share it
  # through `Mob.ScreenCase.StateOwner` against a throwaway data dir; it is
  # stopped once no screen test holds it, so later tests never see it.
  setup do
    {:ok, ref} = Mob.ScreenCase.StateOwner.checkout()
    ExUnit.Callbacks.on_exit(fn -> Mob.ScreenCase.StateOwner.checkin(ref) end)
    :ok
  end

  defmodule View do
    @moduledoc """
    A screen under test. Two backends, same query/assertion surface:

      * `source: :beam`   — `module` + `socket`, driven in-process (the default,
        built by `mount_screen/3`).
      * `source: :device` — a `node` running the app, read over `Mob.Test`'s
        Erlang-distribution RPC (built by `device_view/1`, gated behind
        `@tag :on_device`).

    `tree/1`, `assigns/1`, `find/3`, `text/1`, `assert_renderable/2`,
    `navigated_to/1`, `alerts/1` and `answer_alert/2` work against either, so
    an assertion reads the same whether it ran here in milliseconds or against
    real hardware.
    """
    @enforce_keys [:source]
    defstruct [:source, :module, :socket, :node]
  end

  # Renderable node types, derived at compile time from the same authoritative
  # source the ~MOB sigil validates against (priv/tags/{ios,android}.txt, one
  # PascalCase tag per line, converted to the snake_case `:type` atom the same
  # way the sigil does). `NativeView` is on both lists, so `:native_view` (the
  # escape hatch plugin / custom components serialize to) is covered too.
  # Same compile-time-read caveat as Mob.Sigil's @known_tags: declare the
  # manifests external resources or a tag addition won't recompile this module.
  @external_resource Application.app_dir(:mob, "priv/tags/ios.txt")
  @external_resource Application.app_dir(:mob, "priv/tags/android.txt")

  @renderable_types (
                      read = fn name ->
                        path = Application.app_dir(:mob, "priv/tags/#{name}")

                        case File.read(path) do
                          {:ok, body} ->
                            body
                            |> String.split("\n", trim: true)
                            |> Enum.reject(&(&1 == "" or String.starts_with?(&1, "#")))
                            |> Enum.map(&(&1 |> Macro.underscore() |> String.to_atom()))

                          _ ->
                            []
                        end
                      end

                      (read.("ios.txt") ++ read.("android.txt"))
                      |> MapSet.new()
                    )

  @doc """
  The set of node types the native layer can render: the component tags in
  `priv/tags/{ios,android}.txt`. The contract surface `assert_renderable/2`
  checks against.
  """
  @spec renderable_types() :: MapSet.t(atom())
  def renderable_types, do: @renderable_types

  # ── Driving a screen ───────────────────────────────────────────────────────

  @doc """
  Mount a screen and return a `View` handle. Calls `Mob.Socket.new/1` then the
  screen's `mount/3`, asserting it returns `{:ok, socket}`.

  The socket carries `:size_class` and `:reserved_regions` before `mount/3`
  runs, as it does on device: `Mob.SizeClass.placeholder/0`
  (`{:compact, :regular}`, a portrait phone) and `[]` (no fold, no camera)
  unless `opts` sets them.

      view = mount_screen(MyApp.HomeScreen, %{}, %{}, size_class: {:regular, :regular})

  ## Options

    * `:size_class` — the window's `{horizontal, vertical}` size class.
    * `:reserved_regions` — the window's reserved regions, a list of
      `Mob.ReservedRegions.region/0` maps; see `change_reserved_regions/2`.
  """
  @spec mount_screen(module(), map(), map(), keyword()) :: View.t()
  def mount_screen(module, params \\ %{}, session \\ %{}, opts \\ []) when is_atom(module) do
    size_class = Keyword.get(opts, :size_class, Mob.SizeClass.placeholder())

    unless Mob.SizeClass.valid?(size_class) do
      raise ArgumentError,
            ":size_class must be {h, v} with each :compact or :regular, got: #{inspect(size_class)}"
    end

    regions = opts |> Keyword.get(:reserved_regions, []) |> checked_regions!()

    socket =
      module
      |> Mob.Socket.new()
      |> Mob.Socket.assign(:size_class, size_class)
      |> Mob.Socket.assign(:reserved_regions, regions)

    case module.mount(params, session, socket) do
      {:ok, %Mob.Socket{} = socket} ->
        %View{source: :beam, module: module, socket: socket}

      other ->
        raise ArgumentError,
              "#{inspect(module)}.mount/3 must return {:ok, socket}, got: #{inspect(other)}"
    end
  end

  @doc """
  Wrap a running device `node` as a `View` so the query/assertion helpers read
  it over `Mob.Test`'s Erlang-distribution RPC. The device-backed counterpart to
  `mount_screen/3`. Use behind `@tag :on_device`; get the `node` from
  `mix mob.connect` / `Mob.Test`. Driving (navigate, tap) stays on `Mob.Test`;
  this is for asserting against the live screen with the same helpers.

      @tag :on_device
      test "the live home screen is renderable" do
        node = :"my_app_android@127.0.0.1"
        Mob.Test.navigate(node, MyApp.HomeScreen)
        view = device_view(node)
        assert_renderable(view)
        assert navigated_to(view) == MyApp.HomeScreen
      end
  """
  @spec device_view(node()) :: View.t()
  def device_view(node) when is_atom(node), do: %View{source: :device, node: node}

  @doc """
  Dispatch a `handle_event/3` (the explicit-event style) and return the updated
  `View`. In-BEAM only; on a device, drive with `Mob.Test.tap/2`.
  """
  @spec render_event(View.t(), term(), map()) :: View.t()
  def render_event(
        %View{source: :beam, module: module, socket: socket} = view,
        event,
        params \\ %{}
      ) do
    {:noreply, socket} = module.handle_event(event, params, socket)
    %{view | socket: socket}
  end

  @doc """
  Deliver a message to the screen's `handle_info/2` and return the updated
  `View`. This is how taps reach a screen on device (a `Button`'s `on_tap`
  sends a message), so it is the in-BEAM equivalent of a tap. In-BEAM only.
  """
  @spec render_info(View.t(), term()) :: View.t()
  def render_info(%View{source: :beam, module: module, socket: socket} = view, message) do
    {:noreply, socket} = module.handle_info(message, socket)
    %{view | socket: socket}
  end

  @doc """
  Deliver a `{:touch, tag, payload}` to the screen's `handle_info/2`, shaped
  as a pointer on an `on_touch` node delivers it, and return the updated
  `View`. `fields` are `Mob.Event.Touch.message/3`'s. In-BEAM only.

      view = render_touch(view, :pad_3, :down, pointer_id: 1, y: 0.0, height: 100.0)
      assert assigns(view).hits == [{:pad_3, 127}]
  """
  @spec render_touch(View.t(), term(), Mob.Event.Touch.phase(), keyword()) :: View.t()
  def render_touch(%View{source: :beam} = view, tag, phase, fields \\ []) do
    render_info(view, Mob.Event.Touch.message(tag, phase, fields))
  end

  @doc """
  Send the system back gesture the way the router does and return the
  updated `View`. A screen with `handle_back/1` is asked: `{:pop, socket}`
  lets the back go ahead and `navigated_to/1` returns `{:pop}`, as after
  `Mob.Socket.pop_screen/1`; `{:stay, socket}` keeps the screen, and
  `navigated_to/1` returns whatever navigation it set, or `nil`. A screen
  without `handle_back/1` always goes back. In-BEAM only; on a device,
  `Mob.Test.back/2`.

      view = render_back(view)
      assert navigated_to(view) == nil
      assert assigns(view).confirming_discard

  `{:pop}` stands for the router's default (pop, the first stack at the root
  of another one, or leaving the app at the root), which depends on a stack
  the view doesn't have.
  """
  @spec render_back(View.t()) :: View.t()
  def render_back(%View{source: :beam, module: module, socket: socket} = view) do
    {decision, socket} = Mob.Screen.__back__(module, socket)

    socket =
      if decision == :pop, do: Mob.Socket.put_mob(socket, :nav_action, {:pop}), else: socket

    %{view | socket: socket}
  end

  @doc """
  Wait for every task the screen started with `Mob.Socket.start_async/3`,
  deliver each outcome to its `handle_async/3`, and return the updated `View`.
  The in-BEAM equivalent of the results arriving on device; mirrors
  `Phoenix.LiveViewTest.render_async/2`. In-BEAM only.

      view = mount_screen(MyApp.ProfileScreen, %{id: 1})
      assert assigns(view).profile == :loading

      view = render_async(view)
      assert assigns(view).profile.name == "Ada"

  A task that `handle_async/3` starts is awaited too. Flunks if they have not
  all finished within `timeout` milliseconds.
  """
  @spec render_async(View.t(), timeout()) :: View.t()
  def render_async(%View{source: :beam} = view, timeout \\ 1_000) do
    await_async(view, System.monotonic_time(:millisecond) + timeout)
  end

  defp await_async(%View{module: module, socket: socket} = view, deadline) do
    if Mob.Screen.Async.pending?(socket) do
      remaining = max(deadline - System.monotonic_time(:millisecond), 0)

      case Mob.Screen.Async.await(socket, remaining) do
        {:deliver, name, outcome, socket} ->
          {:noreply, socket} = module.handle_async(name, outcome, socket)
          await_async(%{view | socket: socket}, deadline)

        {:dropped, socket} ->
          await_async(%{view | socket: socket}, deadline)

        :timeout ->
          ExUnit.Assertions.flunk(
            "#{inspect(module)} still has start_async/3 tasks running after the timeout"
          )
      end
    else
      view
    end
  end

  @doc """
  Change the window's size class the way a rotation or a resize does on
  device, and return the updated `View`: `assigns.size_class` becomes
  `size_class`, then the screen's
  `handle_info({:mob_size_class_changed, size_class}, socket)` runs. Changing
  to the value the screen already holds does nothing, as on device. In-BEAM
  only; on a device, rotate it (`Mob.Device.lock_orientation/1`).

      view = mount_screen(MyApp.HomeScreen)
      view = change_size_class(view, {:regular, :compact})
      assert find(view, :row, id: "two_pane")
  """
  @spec change_size_class(View.t(), Mob.SizeClass.t()) :: View.t()
  def change_size_class(%View{source: :beam, module: module, socket: socket} = view, size_class) do
    unless Mob.SizeClass.valid?(size_class) do
      raise ArgumentError,
            "size class must be {h, v} with each :compact or :regular, got: #{inspect(size_class)}"
    end

    case Mob.SizeClass.apply_change(module, socket, size_class) do
      :unchanged -> view
      {:noreply, socket} -> %{view | socket: socket}
    end
  end

  @doc """
  Change the window's reserved regions the way folding, unfolding or rotating
  an iPhone Duo does on device, and return the updated `View`:
  `assigns.reserved_regions` becomes `regions` (in `Mob.ReservedRegions`'
  order), then the screen's
  `handle_info({:mob_reserved_regions_changed, regions}, socket)` runs.
  Changing to the regions the screen already holds does nothing, as on
  device. In-BEAM only; on a device, fold it.

      half_open = [
        %{kind: :division, frame: {455.5, 0.0, 40.0, 669.0},
          margins: %{top: 0.0, right: 20.0, bottom: 0.0, left: 20.0}, active: true}
      ]

      view = MyApp.ReaderScreen |> mount_screen() |> change_reserved_regions(half_open)
      assert find(view, :row, id: "two_pages")

  The root's automatic fold honouring (`respect_fold`) happens natively, so
  it is not visible here; the tree is what `render/1` returned.
  """
  @spec change_reserved_regions(View.t(), Mob.ReservedRegions.t()) :: View.t()
  def change_reserved_regions(
        %View{source: :beam, module: module, socket: socket} = view,
        regions
      ) do
    case Mob.ReservedRegions.apply_change(module, socket, checked_regions!(regions)) do
      :unchanged -> view
      {:noreply, socket} -> %{view | socket: socket}
    end
  end

  @doc """
  Move iPhone Duo's hinge the way folding the device does, and return the
  updated `View`. A screen that subscribed (`Mob.Hinge.subscribe/2`) gets
  `handle_info({:mob_hinge_change, hinge}, socket)`, one call per change as
  native delivers them after the subscription's throttle; a screen that
  didn't gets nothing and the view comes back unchanged, as on device.
  `hinge` is `%{status: :closed | :partially_open | :fully_open, angle:
  degrees}` with a float angle. In-BEAM only; on the simulator, fold it.

      view = mount_screen(MyApp.ShutterScreen)
      assert Mob.Hinge.subscribed?(view.socket)

      view = change_hinge(view, %{status: :partially_open, angle: 90.0})
      assert assigns(view).aperture == 0.5
  """
  @spec change_hinge(View.t(), Mob.Hinge.t()) :: View.t()
  def change_hinge(%View{source: :beam, module: module, socket: socket} = view, hinge) do
    unless Mob.Hinge.valid?(hinge) do
      raise ArgumentError,
            "hinge must be %{status: :closed | :partially_open | :fully_open, " <>
              "angle: float (degrees)}, got: #{inspect(hinge)}"
    end

    if Mob.Hinge.subscribed?(socket) do
      {:noreply, socket} = module.handle_info({:mob_hinge_change, hinge}, socket)
      %{view | socket: socket}
    else
      view
    end
  end

  defp checked_regions!(regions) do
    unless Mob.ReservedRegions.valid?(regions) do
      raise ArgumentError,
            "reserved regions must be a list of %{kind: :division | :occlusion, " <>
              "frame: {x, y, w, h}, margins: %{top:, right:, bottom:, left:}, active: boolean}, " <>
              "got: #{inspect(regions)}"
    end

    Mob.ReservedRegions.sort(regions)
  end

  @doc "The screen's current assigns. Mirrors `Mob.Test.assigns/1` (and uses it on device)."
  @spec assigns(View.t()) :: map()
  def assigns(%View{source: :beam, socket: socket}), do: socket.assigns
  def assigns(%View{source: :device, node: node}), do: Mob.Test.assigns(node)

  @doc """
  The alerts and action sheets (`Mob.Alert`) the screen has open, the one in
  front first. Mirrors `Mob.Test.alerts/1` (and uses it on device).

      view = render_info(view, {:tap, :close})
      assert [%{title: "Discard 2 pages?", buttons: buttons}] = alerts(view)
      assert Enum.map(buttons, & &1.label) == ["Discard", "Keep scanning"]

  An alert is listed from the `Mob.Alert.alert/2` call until it is answered
  with `answer_alert/2`. On a device this lists the whole window's alerts,
  like `Mob.Test.alerts/1`.
  """
  @spec alerts(View.t()) :: [Mob.Alert.open()]
  def alerts(%View{source: :beam, socket: socket}), do: Mob.Alert.__open__(socket)
  def alerts(%View{source: :device, node: node}), do: Mob.Test.alerts(node)

  @doc """
  Press the button labelled `label` on the alert or action sheet in front:
  the alert closes and the screen's `handle_info/2` receives that button's
  `{:alert, action}`. Returns the updated `View`. Mirrors
  `Mob.Test.answer_alert/2` (and uses it on device, which returns once the
  screen has the answer).

      view = answer_alert(view, "Discard")
      assert alerts(view) == []
      assert navigated_to(view) == {:pop}

  Raises `ArgumentError` when no alert is open or the one in front has no
  such button.
  """
  @spec answer_alert(View.t(), String.t()) :: View.t()
  def answer_alert(%View{source: :beam, socket: socket} = view, label) do
    with {:ok, %{id: id}, _index, action} <- Mob.Alert.__button__(alerts(view), label),
         {:ok, socket} <- Mob.Alert.__close__(socket, id) do
      render_info(%{view | socket: socket}, {:alert, action})
    else
      {:error, reason} -> raise ArgumentError, answer_alert_error(label, reason)
    end
  end

  def answer_alert(%View{source: :device, node: node} = view, label) do
    case Mob.Test.answer_alert(node, label) do
      :ok ->
        Mob.Test.settle(node)
        view

      {:error, reason} ->
        raise ArgumentError, answer_alert_error(label, reason)
    end
  end

  defp answer_alert_error(label, :no_alert),
    do: "answer_alert(view, #{inspect(label)}): the screen has no alert open"

  defp answer_alert_error(label, {:no_button, _label, labels}),
    do: "answer_alert(view, #{inspect(label)}): the alert in front has buttons #{inspect(labels)}"

  defp answer_alert_error(label, reason),
    do: "answer_alert(view, #{inspect(label)}): #{inspect(reason)}"

  @doc """
  The screen the last event navigated to, or `nil` if none.

  Returns the destination **module** on both backends, so the same assertion
  reads identically whether the test ran in-BEAM or against a device:

      assert navigated_to(view) == MyApp.CounterScreen

    * in-BEAM: the destination of the nav action recorded on the socket by
      `Mob.Socket.push_screen/3` and friends. Destination-bearing actions
      (`{:push, Dest, _}`, `{:reset, Dest, _}`, `{:reset, Dest, _, _}`,
      `{:reset, Dest, _, _, :all}`,
      `{:pop_to, Dest}`) return
      `Dest`; destinationless ones (`{:pop}`, `{:pop_to_root}`,
      `{:switch_tab, tab}`, `{:switch_tab, tab, transition}`,
      `{:switch_tab, tab, transition, mount_params}`) return the raw
      action unchanged.
    * on device: the screen currently showing (`Mob.Test.screen/1`).
  """
  @spec navigated_to(View.t()) :: term() | nil
  def navigated_to(%View{source: :beam, socket: socket}) do
    case Map.get(socket.__mob__, :nav_action) do
      {:push, dest, _params} -> dest
      {:reset, dest, _params} -> dest
      {:reset, dest, _params, _transition} -> dest
      {:reset, dest, _params, _transition, :all} -> dest
      {:pop_to, dest} -> dest
      other -> other
    end
  end

  def navigated_to(%View{source: :device, node: node}), do: Mob.Test.screen(node)

  # ── Querying the rendered tree ───────────────────────────────────────────────

  @doc "The current view tree, from in-BEAM render or the device. Mirrors `Mob.Test.tree/1`."
  @spec tree(View.t() | map()) :: map()
  def tree(%View{source: :beam, module: module, socket: socket}),
    do: module.render(socket.assigns)

  def tree(%View{source: :device, node: node}), do: Mob.Test.tree(node)
  def tree(%{type: _} = node), do: node

  @doc "Every node in the tree, depth-first. Mirrors `Mob.Test.flatten_tree/1`."
  @spec flatten(View.t() | map()) :: [map()]
  def flatten(view_or_tree), do: do_flatten(tree(view_or_tree))

  defp do_flatten(%{type: _} = node) do
    children = Map.get(node, :children, []) || []
    [node | Enum.flat_map(List.wrap(children), &do_flatten/1)]
  end

  defp do_flatten(_), do: []

  @doc """
  All nodes of `type` whose props are a superset of `props`. Mirrors
  `Mob.Test.find/2`, but matches on the typed tree rather than a substring.

      find_all(view, :button, tag: "increment")
  """
  @spec find_all(View.t() | map(), atom(), keyword()) :: [map()]
  def find_all(view_or_tree, type, props \\ []) when is_atom(type) do
    want = Map.new(props)

    view_or_tree
    |> flatten()
    |> Enum.filter(fn node ->
      node.type == type and props_match?(Map.get(node, :props, %{}), want)
    end)
  end

  @doc "The first node matching `find_all/3`, or `nil`."
  @spec find(View.t() | map(), atom(), keyword()) :: map() | nil
  def find(view_or_tree, type, props \\ []) do
    view_or_tree |> find_all(type, props) |> List.first()
  end

  @doc "Concatenated text of every `:text` node in the tree, joined by spaces."
  @spec text(View.t() | map()) :: String.t()
  def text(view_or_tree) do
    view_or_tree
    |> find_all(:text)
    |> Enum.map(&(&1.props[:text] || ""))
    |> Enum.join(" ")
  end

  defp props_match?(have, want) do
    Enum.all?(want, fn {k, v} -> Map.get(have, k) == v end)
  end

  # ── The native contract check (tier 2) ──────────────────────────────────────

  @doc """
  Assert every node in the tree is a type the native layer can render. Returns
  the tree on success so it composes; flunks (with the offending types) if a
  node uses a type that has no Compose / SwiftUI renderer.

  This catches the "you emitted a node the native side can't draw" class of bug
  at `mix test` time, no device needed. Pass extra types a plugin or your own
  app registers via `:extra`:

      assert_renderable(view, extra: [:gauge])
  """
  @spec assert_renderable(View.t() | map(), keyword()) :: map()
  def assert_renderable(view_or_tree, opts \\ []) do
    tree = tree(view_or_tree)
    allowed = MapSet.union(@renderable_types, MapSet.new(Keyword.get(opts, :extra, [])))

    offenders =
      tree
      |> do_flatten()
      |> Enum.map(& &1.type)
      |> Enum.uniq()
      |> Enum.reject(&MapSet.member?(allowed, &1))

    if offenders == [] do
      tree
    else
      ExUnit.Assertions.flunk("""
      view tree uses node type(s) the native layer cannot render: #{inspect(offenders)}

      Renderable types come from mob's priv/tags/{ios,android}.txt.
      If one of these is a plugin or custom component, pass it via
      `assert_renderable(view, extra: #{inspect(offenders)})`. Otherwise it is
      likely a typo or a component with no registered native renderer.
      """)
    end
  end
end
