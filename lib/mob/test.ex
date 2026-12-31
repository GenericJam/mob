defmodule Mob.Test do
  @moduledoc """
  Remote inspection and interaction helpers for connected Mob apps.

  All functions accept a `node` atom and operate on the running screen via
  Erlang distribution. Connect first with `mix mob.connect`, then use these
  from IEx or from an agent via `:rpc.call/4`.

  ## Quick reference

      node = :"my_app_ios@127.0.0.1"

      # Inspection
      Mob.Test.screen(node)               #=> MyApp.HomeScreen
      Mob.Test.assigns(node)              #=> %{count: 3, ...}
      Mob.Test.tree(node)                 #=> %{type: :column, ...}
      Mob.Test.find(node, "Save")         #=> [{[0, 2], %{...}}]
      Mob.Test.inspect(node)              #=> %{screen: ..., assigns: ..., tree: ...}
      Mob.Test.screens(node)              #=> [{"8A3F…", MyApp.HomeScreen, #PID<...>}]

      # Interaction
      Mob.Test.tap(node, :increment)      # tap a button by tag
      Mob.Test.back(node)                 # system back gesture
      Mob.Test.pop(node)                  # pop to previous screen (synchronous)
      Mob.Test.navigate(node, MyApp.DetailScreen, %{id: 42})
      Mob.Test.pop_to(node, MyApp.HomeScreen)
      Mob.Test.pop_to_root(node)

      # Lists
      Mob.Test.select(node, :my_list, 0)  # select first row

      # Visual capture + scroll (in-process, over dist — no adb/xcrun)
      {:ok, png} = Mob.Test.screenshot(node)
      Mob.Test.scroll_info(node, "feed")            # offset/content/viewport
      Mob.Test.scroll_to(node, "feed", :bottom)
      Mob.Test.screenshot_tour(node, "feed")        # page top→bottom, capture each

      # Element positions without a screenshot (elements need an :id)
      Mob.Test.element_frames(node)                 # %{id => {x, y, w, h}}
      Mob.Test.frame(node, "save")                  # {x, y, w, h}
      Mob.Test.tap_id(node, "save")                 # drive by id at real coords

      # What colour did the app actually draw? (samples pixels — the view tree can't)
      Mob.Test.sample_color(node, "my-card")        # %{average: 0xFF2196F3, ...}

      # Device API simulation
      Mob.Test.send_message(node, {:permission, :camera, :granted})
      Mob.Test.send_message(node, {:camera, :photo, %{path: "/tmp/photo.jpg", width: 1920, height: 1080}})
      Mob.Test.send_message(node, {:location, %{lat: 43.65, lon: -79.38, accuracy: 10.0, altitude: 80.0}})
      Mob.Test.send_message(node, {:notification, %{id: "n1", title: "Hi", body: "Hey", data: %{}, source: :push, presentation: :tap, action: "default"}})

  ## Several windows (`scene:`)

  An iPad app can show several windows of itself (`Mob.Scene`), each with its
  own navigation and screens. `screens/1` lists them as
  `{scene_id, screen_module, screen_pid}`. With more than one window live,
  every helper that addresses "the current screen" — `screen`, `assigns`,
  `inspect`, `tree`, `find`, `tap`, `back`, `select`, `send_message`,
  `press_in`, `press_out`, `hold` and the navigation helpers — needs
  `scene: scene_id` to say which, and raises
  `Mob.Test.MultipleScenesError` without it rather than guess:

      [{_, HomeScreen, _}, {second, HomeScreen, _}] = Mob.Test.screens(node)
      Mob.Test.tap(node, :open_detail, scene: second)
      Mob.Test.screen(node, scene: second)  #=> MyApp.DetailScreen

  `scene:` takes an id from `screens/1`, or what `Mob.Scene.of/1` returns for
  a screen: `nil` for the screens of the window the app started in, so
  `scene: nil` addresses that window.

  With one window nothing changes: no `scene:` needed. `settle/2` settles
  every window.

  ## Tap vs send_message

  `tap/2` sends the same `{:tap, tag}` message a native tap produces, so it
  arrives in the screen's `handle_info/2` exactly like a real button press.
  `send_message/2` delivers any term to `handle_info/2`.
  Use `send_message/2` to simulate async results from device APIs (camera, location,
  notifications, etc.) without having to trigger the actual hardware.

  ## Synchronous vs fire-and-forget

  Navigation functions (`pop`, `navigate`, `pop_to`, `pop_to_root`) are synchronous —
  they block until the navigation and re-render complete. This makes them safe to
  follow immediately with `screen/1` or `assigns/1` to verify the result.

  `back/1`, `tap/2` and `send_message/2` are fire-and-forget (they send a message
  to the screen process and return immediately). Use `settle/2` as a sync point
  if you need to wait before reading state:

      Mob.Test.send_message(node, {:permission, :camera, :granted})
      Mob.Test.settle(node)
      Mob.Test.assigns(node)

  `:sys.get_state/1` on `:mob_screen` is no longer sufficient on its own: since
  MOB-110 the tree is handed to `Mob.Sender` and committed asynchronously, and
  since MOB-112 `:mob_screen` is the navigation owner rather than the screen
  itself. That only matters for the
  functions that read the *native* side — `view_tree/1`, `screenshot/2`,
  `tap_id/2`, `element_frames/1`. `tree/1` and `assigns/1` re-render in-process
  and are unaffected by that, but a native tap reaches the screen through
  `Mob.Listener`, so read them after `settle/2` there too.

  ## Two layers of inspection: render tree vs native UI

  `Mob.Test` exposes two complementary views of what the app is showing:

  | API                           | Source                              | When to use |
  |-------------------------------|-------------------------------------|-------------|
  | `tree/1`, `find/2`            | Mob render tree (logical components) | Mob apps you control. Fast, exact, has `on_tap` tags, no AX activation needed. |
  | `view_tree/1`, `find_view/2`  | Native view hierarchy via NIF       | Native pixel frames **and painted colours**; works for any app on iOS UIKit; shallow on SwiftUI/Compose. |
  | `ui_tree/1`                   | OS accessibility tree               | What sighted users read; works on any app *if* AX is active (iOS: VoiceOver). Strict superset of `view_tree` for UIKit; the only path to semantics inside SwiftUI/Compose. |

  Choose render tree first if your app is Mob-rendered. Reach for `view_tree`
  when you want native frames or geometry. Reach for `ui_tree` when you need
  to inspect non-Mob content (alerts, system overlays, third-party SDK UI),
  or to verify the *rendered* state matches the logical render.

  ## Driving controls beyond plain taps

  - **Buttons / nav items** — `tap/2` (by tag, fastest), or
    `mob_nif:tap/1` (by accessibility label), or `tap_xy/3` (by coordinate).
  - **Sliders, steppers, pickers** — `adjust_slider/4` and the underlying
    `ax_action/3` / `ax_action_at_xy/4` use `accessibilityIncrement` /
    `accessibilityDecrement`. Synthetic drag gestures don't fire SwiftUI's
    `DragGesture` reliably; AX actions do.
  - **Switches / toggles** — `toggle/2` finds the switch by nearby label and
    activates it via the AX path (sends `accessibilityActivate`).
  - **Modals / alerts / sheets** — `alerts/1` lists what `Mob.Alert` has open
    and `answer_alert/2` presses a button by label. `dismiss_alert/2` uses
    `accessibilityActivate` on the named button for other alerts;
    `ax_action/3` with `:escape` sends `accessibilityPerformEscape`.
  - **Scroll views** — `ax_action/3` with `:scroll_up`/`:scroll_down`/
    `:scroll_left`/`:scroll_right` sends `accessibilityScroll:`.
  - **System back** — `back/1` (Mob screens, framework-level) or — for
    sidecar mode against arbitrary apps — synthetic edge-pan via `swipe/5`
    from `x=0`, but iOS owns that gesture above the app process and the
    synthetic pan won't fire. Use `back/1` for Mob, document the limitation
    for sidecar.

  ## Platform support matrix

  | Helper                       | iOS sim       | iOS device    | Android         |
  |------------------------------|---------------|---------------|-----------------|
  | `screen/1`, `assigns/1`      | ✅            | ✅            | ✅              |
  | `tap/2` (by tag)             | ✅            | ✅            | ✅              |
  | `press_in/2`, `press_out/2`, `hold/3` (by tag) | ✅ | ✅    | ✅              |
  | `back/1`, `pop/1`, `navigate`| ✅            | ✅            | ✅              |
  | `send_message/2`             | ✅            | ✅            | ✅              |
  | `screen_info/1`              | ✅            | ✅            | ✅              |
  | `view_tree/1`                | ✅ (shallow†) | ✅ (shallow†) | ✅ (0.4.33+)‡   |
  | `sample_color/2`             | ✅            | ✅            | ❌ not_loaded°  |
  | `find_view/2`                | ✅            | ✅            | ✅ (0.4.33+)‡   |
  | `ui_tree/1` (legacy AX)      | ⚠️ AX active§ | ⚠️ AX active§ | ❌ not_loaded   |
  | `ax_action/3`                | ⚠️ AX active§ | ⚠️ AX active§ | ❌ not_supported |
  | `ax_action_at_xy/4`          | ⚠️ AX active§ | ⚠️ AX active§ | ❌ not_supported |
  | `toggle/2`                   | ⚠️ AX active§ | ⚠️ AX active§ | ❌ ui_tree_unavailable |
  | `alerts/1`, `answer_alert/2` | ✅            | ✅            | ✅ ¤            |
  | `dismiss_alert/2`            | ⚠️ AX active§ | ⚠️ AX active§ | ❌ ui_tree_unavailable |
  | `adjust_slider/4`            | ⚠️ AX active§ | ⚠️ AX active§ | ❌ ui_tree_unavailable |
  | `tap_xy/3`                   | ⚠️ AX-activatable only¶ | ❌ no_effect¶ | ✅ ⊕  |
  | `long_press_xy/4`            | ⚠️ `:id` nodes◇| ⚠️ acceptance only✱| ✅ ⊕  |
  | `press_down_xy/4`, `press_move_xy/3`, `press_up_xy/3`, `hold_xy/4` | ❌ not_supported | ❌ not_supported | ✅ ⊕ |
  | `swipe/5`                    | ⚠️ scroll only| ⚠️ acceptance only✱| ✅ ⊕      |
  | `type_text/2`                | ⚠️ acceptance only✱| ⚠️ acceptance only✱| ✅ ASCII only⊕ |
  | `delete_backward/1`          | ⚠️ acceptance only✱| ⚠️ acceptance only✱| ✅ ⊕   |
  | `clear_text/1`               | ⚠️ acceptance only✱| ⚠️ acceptance only✱| ❌ not_loaded⊕ |
  | `capabilities/1`             | ✅            | ✅            | ✅              |

  **This table is a snapshot, and snapshots drift.** Ask the running app
  instead — `capabilities/1` reports what THIS build can actually serve. On
  Android that is a per-*app* fact, since each harness NIF bails when its
  cached `MobBridge` method is absent and the bridge is generated once and
  never re-rendered; on iOS it is per-*configuration*, since the whole harness
  is compiled out of release builds. Android release (non-debuggable) builds
  bind none of the harness methods, so every harness probe reports `false`
  there too. Apps generated before `mob_new` 0.4.32
  have no synthetic-input methods in their bridge at all and report `false` for
  every one of them; regenerate with a new enough `mob_new` to pick them up.

  - **†** SwiftUI doesn't expose its content as separate UIView instances —
    `view_tree` reaches the SwiftUI hosting view's container and stops.
    For semantic content on Mob screens use `tree/1` (render tree); for any
    other SwiftUI-based content use `ui_tree/1`.
  - **‡** Android's `ui_view_tree` NIF delegates to a `MobBridge.uiViewTree()`
    Kotlin method that lives in the app's generated bridge. Apps generated by
    `mob_new` 0.4.33 or newer have it (MOB-157): it walks the Mob node tree
    and emits the same eight keys iOS does, with `frame` populated only for
    nodes carrying an `:id` and `class` / `bg_color` / `text_color` `null`
    for now. Apps generated earlier return `{:error, :not_loaded}` until
    `MobBridge.kt` is regenerated; `capabilities/1` tells you which you have.
  - **°** `sample_region/4` is implemented in `ios/mob_nif.m` only. Android
    would need the same crop-in-the-render treatment against the activity
    window; until then `sample_color/2` returns `{:error, {:badrpc, _}}` there.
  - **§** "AX active" means an iOS accessibility client is asking for the
    AX tree so SwiftUI materializes it. Today: VoiceOver toggle. Production:
    `XCAXClient_iOS` activation, debug-only — see WireTap stretch goals in
    `future_developments.md`.
  - **¶** `tap_xy/3` now verifies that the tap actually produced an event
    before returning `:ok`. On the simulator that limits it to elements SwiftUI
    exposes an accessibility action for (`Button`, text fields) — a `Box` with
    `on_tap:` returns `{:error, :no_effect}`. On a physical device the
    IOHID-injected touch is accepted but never delivered, so **every**
    coordinate returns `{:error, :no_effect}`. Drive taps with `tap/2` (by tag);
    see `tap_xy/3` and
    `decisions/2026-08-09-ios-device-tap-injection-has-no-effect.md`.
  - **⊕** Android synthesises input in-process, dispatching `MotionEvent`s at
    the activity's decor view and `KeyEvent`s at the activity. No `adb`, no
    `INJECT_EVENTS` (a signature permission no app can hold).

    **The ✅ is a property of the app, not of mob.** These call methods on the
    app's own generated `MobBridge`, which ships in `mob_new` — they work in an
    app generated by `mob_new` 0.4.32 or newer, and return
    `{:error, :not_loaded}` in every app generated before that, however new the
    `mob` it runs. `MobBridge.kt` is generated once and never re-rendered, so
    an existing app needs regenerating. `capabilities/1` answers this for the
    build in front of you; the table cannot.

    The held press (`press_down_xy/4` and friends) and the `on_press_in` /
    `on_press_out` props need a bridge from `mob_new` 0.6.5 or newer
    (MOB-380): an older app answers `{:error, :not_loaded}` here and never
    fires the props.

    Four more consequences worth knowing before you rely on it:

      * **Gestures cost real wall-clock.** A long press or swipe has to hold
        the pointer for its real duration, because Android's detectors wait on
        posted callbacks and frame boundaries — synthesised timestamps are
        ignored. `long_press_xy(node, x, y, 800)` blocks for 800ms. These NIFs
        run on a dirty IO scheduler for that reason.
      * **Only the activity's own window is reachable.** A `Dialog` or a
        Material `ModalBottomSheet` renders in its own window, so a tap aimed
        at one lands on the dimmed activity behind it.
      * **`type_text/2` is ASCII-only.** The virtual keyboard has no key
        sequence for emoji or accented Latin, and one unmappable character
        rejects the whole string, so nothing is typed.
      * **`clear_text/1` is absent, not broken.** Two implementations reported
        success while clearing nothing (events coalesce faster than the field
        recomposes), so the bridge ships without it and the call returns
        `{:error, :not_loaded}`. Select-all-and-delete by hand, or rebuild the
        field's state through your own event.

    Verified on a physical device: tap navigates, long press fires
    `on_long_press`, swipe scrolls a scroll view, typing and backspace change
    the field. `on_long_press` fires on `column`, `row`, `text`, `icon` and
    `box` — not `button`, matching iOS — so a long press on a `button` does
    nothing by design.

  - **◇** On the simulator `long_press_xy/4` calls the `on_long_press` of the
    `column`, `row`, `wrap`, `box`, `text`, `icon` or `anchored` node with an
    `:id` whose frame is the smallest containing the point, and its `:ok`
    means the event reached the BEAM (MOB-572). A node without an `:id` is
    not found. A presented sheet and the scrim of an open `:anchored` panel
    with `on_tap` are honoured; other things drawn over the node are not: a
    panel without a scrim, a fixed header over a scrolled row, the keyboard.
    See `long_press_xy/4`.

  - **¤** `answer_alert/2` presses the button through `MobBridge.alert_answer`,
    which an Android app generated by `mob_new` 0.6.26 or earlier doesn't
    have. Such an app shows alerts the old way: `alerts/1` lists none, and
    `capabilities/1` reports `alert_answer: false`.

  - **✱** These report `:ok` when the OS *accepted* the input, not when the app
    was observed to react — they have not been converted to the observation
    model `tap_xy/3` uses. Treat their `:ok` as "sent", not "worked".

    Two different reasons sit behind that, and they lead to different bugs.
    `swipe/5` and `long_press_xy/4` ride the same IOHID injection path as
    `tap_xy/3` on a physical device, where it is accepted and never delivered
    — so their `:ok` there is actively misleading. `type_text/2`,
    `delete_backward/1` and `clear_text/1` do NOT touch that path; they
    `dispatch_sync` and message the first responder directly, so they do
    something real, and merely fail to confirm it.

  Helpers that depend on AX return clear error tuples on Android instead of
  raising. Callers should match on `{:error, :not_supported_on_android}` and
  `{:error, :ui_tree_unavailable}` and either skip or fall back to
  `send_message/2` for state mutations.

  ## Known limitations affecting AX automation

  Even on iOS with AX active, three Mob component defects keep the natural
  paths from working today. Workarounds in each helper's docstring:

  - **Slider** — `accessibilityIncrement`/`Decrement` are no-ops because
    Mob's iOS Slider doesn't attach `.accessibilityAdjustableAction`.
    See `issues.md` #7.
  - **Toggle** — the `label:` prop doesn't reach the AX tree; `toggle/2`
    can't find the switch by label name. Use `ax_action_at_xy/4` with
    coordinates for now. See `issues.md` #8.
  - **Alert OK button** — `accessibilityActivate` on the AX-tree button
    doesn't fire the underlying `UIAlertAction`. For alerts shown with
    `Mob.Alert`, use `answer_alert/3`. See `issues.md` #9.

  System-level gestures iOS owns *above* the app process (edge-pan back,
  swipe-up app switcher, pull-down notification center) are out of reach
  for in-process synthetic touches on physical devices. Use `back/1` for
  Mob screens; for sidecar mode against arbitrary apps, document the
  limitation rather than promising the gesture.
  """

  # ── Inspection ────────────────────────────────────────────────────────────────

  @doc """
  Return the current screen module.

  With several windows live, pass `scene:` (see the moduledoc); without it
  this raises `Mob.Test.MultipleScenesError`.
  """
  @spec screen(node(), [{:scene, Mob.Scene.id()}]) :: module()
  def screen(node, opts \\ []), do: rpc(node, :get_current_module, opts, "screen/1")

  @doc """
  What every window shows, as `{scene_id, screen_module, screen_pid}`: the
  window the app started in first, then one per further window scene
  (`Mob.Scene`) in the order they connected.

  A single-window app returns one entry. Its scene id is native's id for its
  window on iOS, and `nil` on Android or before iOS has connected a window.
  A screen mid-restart is left out.

      Mob.Test.screens(node)
      #=> [{"8A3F…", MyApp.HomeScreen, #PID<123.456.0>},
      #=>  {"C01D…", MyApp.DetailScreen, #PID<123.789.0>}]
  """
  @spec screens(node()) :: [{Mob.Scene.id(), module(), pid()}]
  def screens(node) do
    case :rpc.call(node, Mob.Scenes, :screens, []) do
      [_ | _] = screens -> screens
      _none_or_older_mob -> single_screen(node)
    end
  end

  # An app running a mob from before MOB-245 has no Mob.Scenes, and one
  # window: the :mob_screen router's.
  defp single_screen(node) do
    with module when is_atom(module) and module != nil <- rpc(node, :get_current_module),
         pid when is_pid(pid) <- :rpc.call(node, Mob.Screen, :get_screen_pid, [:mob_screen]) do
      [{nil, module, pid}]
    else
      _ -> []
    end
  end

  @doc """
  Return the current screen's assigns map, or `nil` while that screen is being
  restarted after a crash (MOB-112 — the socket lives in the screen's own
  process, which is briefly absent). Takes `scene:`.
  """
  @spec assigns(node(), [{:scene, Mob.Scene.id()}]) :: map() | nil
  def assigns(node, opts \\ []) do
    case rpc(node, :get_socket, opts, "assigns/1") do
      nil -> nil
      socket -> socket.assigns
    end
  end

  @doc """
  Return a map with `:screen`, `:assigns`, `:nav_history`, and `:tree`
  (the raw render tree from calling `render/1` on the current screen).
  Takes `scene:`.
  """
  @spec inspect(node(), [{:scene, Mob.Scene.id()}]) :: map()
  def inspect(node, opts \\ []), do: rpc(node, :inspect, opts, "inspect/1")

  @doc "Return the current rendered tree (calls render/1 on the live assigns). Takes `scene:`."
  @spec tree(node(), [{:scene, Mob.Scene.id()}]) :: map()
  def tree(node, opts \\ []), do: rpc(node, :inspect, opts, "tree/1").tree

  @doc """
  Find all nodes in the current tree whose text contains `substring`.
  Returns a list of `{path, node}` tuples where `path` is a list of
  indices from the root. Takes `scene:`.

      Mob.Test.find(node, "Device APIs")
      #=> [{[0, 1, 8], %{type: :button, props: %{text: "Device APIs →", ...}, children: []}}]
  """
  @spec find(node(), String.t(), [{:scene, Mob.Scene.id()}]) :: [{list(), map()}]
  def find(node, substring, opts \\ []) do
    search(rpc(node, :inspect, opts, "find/2").tree, substring, [])
  end

  # ── Tap ───────────────────────────────────────────────────────────────────────

  @doc """
  Send a tap event to the current screen by tag atom.

  The tag comes from `on_tap: {self(), :tag_atom}` in the screen's `render/1`.
  Check the screen's render function to find available tags.

  Fire-and-forget — does not wait for the screen to finish processing. Follow
  with `settle/2` before reading the native side.

  Sends the `{:tap, tag}` a real tap delivers, so the screen observes it the
  same way: `Mob.Agent.Receipts.recent/1` then holds a receipt with `event:
  {:tap, %Mob.Event.Address{id: tag}}`, and `Mob.Event.Trace` subscribers see
  it.

  A disabled node sends nothing on a device, so neither does this: when every
  node in the screen's tree (composites expanded) whose `on_tap` carries `tag`
  has `disabled: true`, it returns `{:error, :disabled}` and the screen gets no
  message. A tag no node carries is sent, and so is an `:anchored` panel's
  `on_tap`, its outside-tap dismiss, which `disabled` doesn't stop. The check
  renders the screen once on the device before sending, and a list's item
  renderer isn't run for it. A node running a mob without the check sends
  unconditionally. To deliver the message regardless, use `send_message/2`.

      Mob.Test.tap(node, :save)
      Mob.Test.tap(node, :open_detail)
      Mob.Test.tap(node, :open_detail, scene: scene_id)   # several windows
  """
  @spec tap(node(), atom(), [{:scene, Mob.Scene.id()}]) :: :ok | {:error, :disabled}
  def tap(node, tag, opts \\ []) do
    target = owner(node, opts, "tap/2")

    # Asked on the device, so the tree is expanded with the mob it runs. On a
    # mob without __tap_disabled__/2 the call is a badrpc and the tap is sent,
    # as before; asking the router for :inspect directly would not be safe
    # there, since an owner without that clause crashes on it.
    case :rpc.call(node, __MODULE__, :__tap_disabled__, [target, tag]) do
      true ->
        {:error, :disabled}

      _enabled_or_older_mob ->
        :rpc.call(node, Process, :send, [target, {:tap, tag}, []])
        :ok
    end
  end

  @doc false
  # Runs on the device for tap/3. True when the current screen's tree, with
  # composites expanded, has a node tapping `tag` and every one of them is
  # disabled: then no native tap could produce `{:tap, tag}`. An :anchored
  # node's on_tap is its outside-tap dismiss, which neither platform gates on
  # `disabled`, so it is left out.
  @spec __tap_disabled__(GenServer.server(), atom()) :: boolean()
  def __tap_disabled__(owner, tag) do
    with %{tree: tree} when is_map(tree) or is_list(tree) <- GenServer.call(owner, :inspect),
         screen when is_pid(screen) <- Mob.Router.get_screen_pid(owner) do
      case tree |> Mob.Composite.expand(screen) |> tap_targets(tag, []) do
        [] -> false
        targets -> Enum.all?(targets, &(&1[:disabled] == true))
      end
    else
      _no_tree -> false
    end
  end

  defp tap_targets(%{type: type, props: props} = tree_node, tag, acc) when is_map(props) do
    acc =
      case props[:on_tap] do
        {_pid, ^tag} when type != :anchored -> [props | acc]
        _other -> acc
      end

    tap_targets(Map.get(tree_node, :children), tag, acc)
  end

  defp tap_targets(children, tag, acc) when is_list(children),
    do: Enum.reduce(children, acc, &tap_targets(&1, tag, &2))

  defp tap_targets(_leaf, _tag, acc), do: acc

  @doc """
  Block until the app has finished processing and the current frame is on
  screen, in every window.

  Drains `Mob.Listener`, then each window's navigation owner and its screen
  process (twice, since an event that navigates hands off to a *different*
  screen), then waits for `Mob.Sender` to commit. All four are needed: native
  tap handles point at the listener, which forwards the event to the screen;
  the owner forwards window events; the screen builds the tree; and the sender
  commits it — so a drained owner mailbox alone does not mean the frame has
  been rendered.

  Only events already delivered to the BEAM are waited for: a tap native has
  not sent yet is not in any mailbox. A node with no `Mob.Listener` (a mob from
  before it existed) skips that step.

  Use after any fire-and-forget call (`tap/2`, `back/1`, `send_message/2`)
  before reading the native side with `view_tree/1`, `screenshot/2`, `tap_id/2`
  or `element_frames/1`.

      Mob.Test.tap(node, :save)
      Mob.Test.settle(node)
      Mob.Test.view_tree(node)
  """
  @spec settle(node(), timeout()) :: :ok
  def settle(node, timeout \\ 5000) do
    # Tap handles point at Mob.Listener, which forwards to the screen. Drained
    # first, or a tap still in its mailbox finds every router, screen and
    # sender idle and settle returns before the screen has seen it (MOB-633).
    # The badrpc on a node without a listener is ignored like the rest.
    :rpc.call(node, :sys, :get_state, [Mob.Listener, timeout])

    # Since MOB-112 the process registered as :mob_screen is the navigation
    # *owner*; it forwards events to the screen, which builds the tree, which
    # the sender commits. Draining only the owner proves nothing about the rest.
    #
    # Twice, because an event that navigates moves through owner -> old screen
    # -> owner -> NEW screen. Draining once settles the screen that is on its
    # way out and returns before the incoming one has rendered, so a
    # tap -> settle -> screenshot would read the stale frame.
    owners = owners(node)
    Enum.each(owners, &drain_owner_and_screen(node, &1))
    Enum.each(owners, &drain_owner_and_screen(node, &1))

    :rpc.call(node, Mob.Sender, :sync, [timeout])
    :ok
  end

  # Every window's router; just :mob_screen on a mob from before MOB-245.
  defp owners(node) do
    case :rpc.call(node, Mob.Scenes, :list, []) do
      [_ | _] = routers -> Enum.map(routers, &elem(&1, 1))
      _none_or_older_mob -> [:mob_screen]
    end
  end

  defp drain_owner_and_screen(node, owner) do
    :rpc.call(node, :sys, :get_state, [owner])

    case :rpc.call(node, Mob.Screen, :get_screen_pid, [owner]) do
      pid when is_pid(pid) -> :rpc.call(node, :sys, :get_state, [pid])
      _ -> :ok
    end
  end

  # ── System gestures ───────────────────────────────────────────────────────────

  @doc """
  Simulate the system back gesture (Android hardware back / iOS edge-pan).

  Fire-and-forget — follow with `settle/2` before reading the native side. The
  framework pops the navigation stack; if already at the root, it exits the
  app. A screen that defines `handle_back/1` is asked first and may stay.
  Prefer `pop/1` when you need to know that navigation has finished before
  reading state. Takes `scene:`.
  """
  @spec back(node(), [{:scene, Mob.Scene.id()}]) :: :ok
  def back(node, opts \\ []) do
    send_to(node, {:mob, :back}, opts, "back/1")
  end

  # ── Navigation (synchronous) ──────────────────────────────────────────────────

  @doc """
  Pop the current screen and return to the previous one. Synchronous.

  Returns `:ok` once the navigation and re-render are complete, so it is safe
  to call `screen/1` or `assigns/1` immediately after.

  No-op (returns `:ok`) if already at the root of the stack. Takes `scene:`.
  """
  @spec pop(node(), [{:scene, Mob.Scene.id()}]) :: :ok
  def pop(node, opts \\ []), do: nav(node, {:pop}, opts, "pop/1")

  @doc """
  Push a new screen onto the navigation stack. Synchronous.

  `params` are passed to the new screen's `mount/3`. Takes `scene:`.

      Mob.Test.navigate(node, MyApp.DetailScreen, %{id: 42})
      Mob.Test.navigate(node, :detail, %{id: 42})
      Mob.Test.navigate(node, MyApp.SettingsScreen)
  """
  @spec navigate(node(), module() | atom(), map(), [{:scene, Mob.Scene.id()}]) :: :ok
  def navigate(node, dest, params \\ %{}, opts \\ [])

  # navigate(node, dest, scene: id): options in the params position.
  def navigate(node, dest, [{:scene, _scene} | _] = opts, []),
    do: navigate(node, dest, %{}, opts)

  def navigate(node, dest, params, opts),
    do: nav(node, {:push, dest, params}, opts, "navigate/3")

  @doc """
  Pop the stack until `dest` is at the top. Synchronous.

  `dest` is a screen module or registered name atom. No-op if not in history.
  Takes `scene:`.
  """
  @spec pop_to(node(), module() | atom(), [{:scene, Mob.Scene.id()}]) :: :ok
  def pop_to(node, dest, opts \\ []), do: nav(node, {:pop_to, dest}, opts, "pop_to/2")

  @doc """
  Pop all screens back to the root of the current stack. Synchronous. Takes `scene:`.
  """
  @spec pop_to_root(node(), [{:scene, Mob.Scene.id()}]) :: :ok
  def pop_to_root(node, opts \\ []), do: nav(node, {:pop_to_root}, opts, "pop_to_root/1")

  @doc """
  Replace the current navigation stack with a new root screen. Synchronous.

  Use this to simulate auth transitions (e.g. login → home with no back button).

  Pass `transition: :push` or `transition: :pop` to drive a directional reset,
  matching `Mob.Socket.reset_to/4`. Pass `scope: :all` to discard every parked
  stack as well as the active one. Takes `scene:`.
  """
  @spec reset_to(node(), module() | atom(), map(), [
          {:transition, atom()} | {:scope, :stack | :all} | {:scene, Mob.Scene.id()}
        ]) :: :ok
  def reset_to(node, dest, params \\ %{}, opts \\ []) do
    transition = Keyword.get(opts, :transition)
    navigate = &nav(node, &1, opts, "reset_to/4")

    case Keyword.get(opts, :scope, :stack) do
      :stack when is_nil(transition) ->
        navigate.({:reset, dest, params})

      :stack ->
        navigate.({:reset, dest, params, transition})

      :all ->
        navigate.({:reset, dest, params, transition || :reset, :all})

      other ->
        raise ArgumentError,
              "Mob.Test.reset_to/4: invalid scope #{Kernel.inspect(other)}. " <>
                "Expected one of [:stack, :all]."
    end
  end

  @doc """
  What this node can actually be probed with, right now.

  Every helper in this module is a thin `:rpc.call` into `:mob_nif`, and which
  of those the app can serve is a runtime fact, not a property of the platform:

    * On **Android** each harness NIF checks a cached `MobBridge` method and
      returns `{:error, :not_loaded}` when it is absent. `MobBridge.kt` is
      app-owned and generated once, so an app built from an older template
      silently lacks methods a newer one has. A release (non-debuggable) APK
      runs with `MOB_RELEASE=1` and binds none of them.
    * On **iOS** the whole harness is compiled out of release builds, leaving
      the Erlang stubs behind.

  Without this an agent finds out by running the probe and reading an error
  mid-investigation, having already committed to an approach.

      iex> Mob.Test.capabilities(node)
      %{
        dist_rpc: true,
        view_tree: false,
        tap_xy: true,
        ax_action: false,
        element_frames: true,
        screenshot: true,
        ...
      }

  `dist_rpc` is `true` whenever the node answered, since that is what answering
  proves. When it is unreachable every capability is `false` — including
  against an iOS **release** build, which drops `-name` entirely and so has no
  distribution to answer over.

  A node whose `load_nif` failed reports `dist_rpc: true` with every probe
  `false`: it answered, and every NIF really is down.

  Two side effects worth knowing. `:mob_nif` is `-on_load`, so calling this on
  a node that has not loaded it triggers the code load and the NIF load — in a
  booted Mob app it is always loaded already, so this is theory rather than
  practice. And the device runs an interactive code server, so probing a module
  it has not loaded causes it to load; that makes the answer reflect the code
  path rather than the resident set.

  An app built before `mob_nif:capabilities/0` existed cannot answer. Rather
  than guess from a table that would drift the same way, those report
  `:unknown` for each probe with `dist_rpc: true` — the honest answer, and one
  a caller can branch on.
  """
  @spec capabilities(node(), timeout()) :: %{atom() => boolean() | :unknown}
  def capabilities(node, timeout \\ 5_000) do
    node
    |> :rpc.call(:mob_nif, :capabilities, [], timeout)
    |> classify_capabilities()
  end

  @doc false
  # Extracted so the classification is testable without a device — every branch
  # below describes a real state an agent hits, and the interesting ones cannot
  # be produced from a host test otherwise.
  @spec classify_capabilities(term()) :: %{atom() => boolean() | :unknown}
  def classify_capabilities(%{} = caps) do
    # A native build older than a probe doesn't report it; it can't serve it.
    probe_keys() |> Map.new(&{&1, false}) |> Map.merge(caps) |> Map.put(:dist_rpc, true)
  end

  def classify_capabilities({:badrpc, {:EXIT, {:undef, _}}}),
    # The app predates `mob_nif:capabilities/0`. It answered, so dist works;
    # what it can serve is genuinely unknown, and guessing from a table is the
    # drift this function exists to avoid.
    do: Map.put(unknown_probes(), :dist_rpc, true)

  def classify_capabilities({:badrpc, {:EXIT, {:not_loaded, _}}}),
    # `load_nif` failed on the device, so EVERY NIF is down, not just this one.
    # Reporting `:unknown` would send an agent off to try probes that cannot
    # work; false is the truth here.
    do: unreachable() |> Map.put(:dist_rpc, true)

  def classify_capabilities(_unreachable_or_unrecognised), do: unreachable()

  @probe_keys [
    :view_tree,
    :ui_tree,
    :screen_info,
    :tap_xy,
    :tap_by_label,
    :long_press_xy,
    :swipe_xy,
    :type_text,
    :delete_backward,
    :clear_text,
    :ax_action,
    :element_frames,
    :scroll_info,
    :scroll_to,
    :sample_region,
    :screenshot,
    :native_stats,
    :press_down_xy,
    :press_move_xy,
    :press_up_xy,
    :alert_answer
  ]

  @doc false
  @spec probe_keys() :: [atom()]
  def probe_keys, do: @probe_keys

  defp unknown_probes, do: Map.new(@probe_keys, &{&1, :unknown})

  defp unreachable,
    do: @probe_keys |> Map.new(&{&1, false}) |> Map.put(:dist_rpc, false)

  @doc """
  Native events the bridge dropped instead of delivering, by kind and reason.

  A real touch reaches the screen through the native bridge, which resolves
  the node's event handle and can refuse it. `tap/3` and `send_message/3`
  skip that path, so a test driving them never sees those losses; drive the
  UI natively (`tap_xy/3`, `adb shell input tap`, a person) and read this
  before and after.

      Mob.Test.reset_dropped_events(node)
      # ... 20 real taps ...
      Mob.Test.dropped_events(node)
      #=> %{drag: %{throttled: 41}}       # nothing lost but throttled samples
      #=> %{tap: %{stale_handle: 3}}      # 3 taps never reached the screen

  Kinds with no drops are absent, so `%{}` means nothing was dropped.

  Kinds: `:tap`, `:press` (press_in/press_out), `:long_press`, `:double_tap`,
  `:swipe`, `:change`, `:focus`, `:blur`, `:submit`, `:select`, `:dismiss`,
  `:compose`, `:scroll` (including `scroll_began`/`scroll_ended`/... and
  `top_reached`/`scrolled_past`), `:drag`, `:pinch`, `:rotate`,
  `:pointer_move`, `:touch`, `:component`, `:hinge` (hinge readings on iPhone
  Duo or an Android foldable that a subscribed screen's throttle held back and
  replaced, `Mob.Hinge`).

  Reasons:

    * `:stale_handle` — the handle no longer resolves: it was minted by an
      earlier render and its slot now holds another pid or tag, or the node
      left the tree. A handle from an earlier render whose node is unchanged
      still resolves, so this means the event's target really went away.
    * `:no_handler` — the node got the "no handler" sentinel because the
      screen has more interactive elements than the handle table holds.
    * `:throttled` — a high-frequency sample (scroll, drag, pinch, rotate,
      pointer_move, touch move, hinge) the node's or subscription's throttle
      discarded by design.
    * `:no_slot` — every press/touch slot was taken (too many fingers down;
      Android only, iOS has no slot cap).

  Each drop other than `:throttled` is also logged at debug level
  (`dropped tap event: stale_handle (handle N)`; logcat tag `MobNIF` on
  Android, `[MobNIF][DEBUG]` in debug iOS builds).

  The counters are process-wide and live since boot. Returns
  `{:error, :not_loaded}` for an app whose native code predates them.
  """
  @spec dropped_events(node()) ::
          %{atom() => %{atom() => non_neg_integer()}} | {:error, term()}
  def dropped_events(node) do
    node |> :rpc.call(:mob_nif, :dropped_events, []) |> normalize_dropped_events()
  end

  @doc """
  Zero the counters `dropped_events/1` reads. Returns `:ok`, or
  `{:error, :not_loaded}` for an app whose native code predates them.
  """
  @spec reset_dropped_events(node()) :: :ok | {:error, term()}
  def reset_dropped_events(node) do
    harness_result(:rpc.call(node, :mob_nif, :reset_dropped_events, []))
  end

  @doc false
  # The NIF returns flat `[{kind, reason, count}]`; tests want to pattern-match
  # `%{tap: %{stale_handle: n}}`. Split out so the shape is testable on the host.
  @spec normalize_dropped_events(term()) ::
          %{atom() => %{atom() => non_neg_integer()}} | {:error, term()}
  def normalize_dropped_events(entries) when is_list(entries) do
    Enum.reduce(entries, %{}, fn {kind, reason, count}, acc ->
      Map.update(acc, kind, %{reason => count}, &Map.put(&1, reason, count))
    end)
  end

  def normalize_dropped_events(other), do: harness_result(other)

  @doc """
  Switch to a named tab stack. Synchronous.

  Pass `transition: :none` explicitly, or use `:push`, `:pop`, or `:reset` to
  exercise the same animation as `Mob.Socket.switch_tab/3`.
  `mount_params: %{...}` is passed to a target root only on its first mount.
  Takes `scene:`.
  """
  @spec switch_tab(node(), atom(), [
          {:transition, atom()} | {:mount_params, map()} | {:scene, Mob.Scene.id()}
        ]) :: :ok
  def switch_tab(node, tab, opts \\ []) do
    transition =
      case Keyword.fetch(opts, :transition) do
        :error -> :none
        {:ok, value} -> validate_tab_transition!(value)
      end

    navigate = &nav(node, &1, opts, "switch_tab/3")

    case Keyword.fetch(opts, :mount_params) do
      {:ok, mount_params} when is_map(mount_params) ->
        navigate.({:switch_tab, tab, transition, mount_params})

      {:ok, mount_params} ->
        raise ArgumentError,
              "Mob.Test.switch_tab/3: invalid mount_params #{Kernel.inspect(mount_params)}. " <>
                "Expected a map."

      :error when transition == :none ->
        navigate.({:switch_tab, tab})

      :error ->
        navigate.({:switch_tab, tab, transition})
    end
  end

  defp validate_tab_transition!(transition) when transition in [:none, :push, :pop, :reset],
    do: transition

  defp validate_tab_transition!(transition) do
    raise ArgumentError,
          "Mob.Test.switch_tab/3: invalid transition #{Kernel.inspect(transition)}. " <>
            "Expected one of [:none, :push, :pop, :reset]."
  end

  # ── Lists ─────────────────────────────────────────────────────────────────────

  @doc """
  Select a row in a `:list` component by index.

  `list_id` must match the `:id` prop on the `type: :list` node. `index` is
  zero-based. Delivers `{:select, list_id, index}` to `handle_info/2`.

  Sends `{:tap, {:list, list_id, :select, index}}`, which the screen handles
  as it does a real row tap (that one also carries the item's hash), so it
  records a receipt for it (`event: {:select, %Address{widget: :list, id:
  list_id, instance: index}}`) and traces it, as it would a finger.

  Fire-and-forget. Takes `scene:`.

      Mob.Test.select(node, :my_list, 0)   # first row
  """
  @spec select(node(), atom(), non_neg_integer(), [{:scene, Mob.Scene.id()}]) :: :ok
  def select(node, list_id, index, opts \\ []) when is_atom(list_id) and is_integer(index) do
    send_to(node, {:tap, {:list, list_id, :select, index}}, opts, "select/3")
  end

  # ── send_message ──────────────────────────────────────────────────────────────

  @doc """
  Send an arbitrary message to the screen's `handle_info/2`. Fire-and-forget.
  Takes `scene:`.

  Use this to simulate results from device APIs without triggering real hardware:

      # Permissions
      Mob.Test.send_message(node, {:permission, :camera, :granted})
      Mob.Test.send_message(node, {:permission, :notifications, :denied})

      # Camera
      Mob.Test.send_message(node, {:camera, :photo, %{path: "/tmp/photo.jpg", width: 1920, height: 1080}})
      Mob.Test.send_message(node, {:camera, :cancelled})

      # Location
      Mob.Test.send_message(node, {:location, %{lat: 43.6532, lon: -79.3832, accuracy: 10.0, altitude: 80.0}})
      Mob.Test.send_message(node, {:location, :error, :denied})

      # Photos / Files
      Mob.Test.send_message(node, {:photos, :picked, [%{path: "/tmp/photo.jpg", width: 800, height: 600}]})
      Mob.Test.send_message(node, {:files, :picked, [%{path: "/tmp/doc.pdf", name: "doc.pdf", size: 4096}]})

      # Audio / Motion / Scanner
      Mob.Test.send_message(node, {:audio, :recorded, %{path: "/tmp/audio.aac", duration: 12}})
      Mob.Test.send_message(node, {:motion, %{accel: {0.1, 9.8, 0.0}, gyro: {0.0, 0.0, 0.0}, timestamp: 1_764_547_200_000}})
      Mob.Test.send_message(node, {:scan, :result, %{type: :qr, value: "https://example.com"}})

      # Notifications
      Mob.Test.send_message(node, {:notification, %{id: "n1", title: "Hi", body: "Hello", data: %{}, source: :push, presentation: :tap, action: "default"}})
      Mob.Test.send_message(node, {:push_token, :ios, "abc123def456"})

      # Biometric
      Mob.Test.send_message(node, {:biometric, :success})
      Mob.Test.send_message(node, {:biometric, :failure})

      # Custom
      Mob.Test.send_message(node, {:my_event, %{key: "value"}})
  """
  @spec send_message(node(), term(), [{:scene, Mob.Scene.id()}]) :: :ok
  def send_message(node, message, opts \\ []) do
    send_to(node, message, opts, "send_message/2")
  end

  # ── Alerts ───────────────────────────────────────────────────────────────────

  @doc """
  The alerts and action sheets (`Mob.Alert`) open in the window, the one in
  front first. Takes `scene:`.

      Mob.Test.tap(node, :close)
      Mob.Test.settle(node)
      Mob.Test.alerts(node)
      #=> [%{id: 41, screen: MyApp.ScanScreen, kind: :alert,
      #=>    title: "Discard 2 pages?", message: "",
      #=>    buttons: [%{label: "Discard", style: :destructive, action: :discard},
      #=>              %{label: "Keep scanning", style: :cancel, action: :dismiss}]}]

  Every screen of the window counts, not just the one on screen: an alert a
  screen showed before pushing another stays up, and is listed with the
  `:screen` that showed it, which is the screen its answer goes to.

  This reads what `Mob.Alert` recorded on the screens' sockets, not the native
  view hierarchy, so it lists only alerts shown through `Mob.Alert` whose
  socket the screen kept, and it doesn't need accessibility. An alert stays
  listed until it closes. On an Android app whose `MobBridge.kt` predates
  `alert_open` (see `answer_alert/3`) it lists nothing.
  """
  @spec alerts(node(), [{:scene, Mob.Scene.id()}]) :: [Mob.Alert.open()]
  def alerts(node, opts \\ []) do
    case :rpc.call(node, Mob.Alert, :__window__, [owner(node, opts, "alerts/1")]) do
      alerts when is_list(alerts) -> alerts
      {:badrpc, reason} -> raise "Mob.Test.alerts/1 failed on #{node}: #{Kernel.inspect(reason)}"
    end
  end

  @doc """
  Press the button labelled `label` on the alert or action sheet in front, as
  a user would: the native dialog closes, then the screen that showed it
  receives the button's `{:alert, action}`. Takes `scene:`.

      :ok = Mob.Test.answer_alert(node, "Discard")

  The native layer presses the button, through the same completion a tap
  goes through, so an alert is answered once: a user tapping it at the same
  moment, or a second `answer_alert/3`, finds it already answered. Returns
  once the screen has the answer; follow with `settle/2` before reading the
  native side.

  Returns:

    * `{:error, :no_alert}` when the window has none open (see `alerts/2`).
    * `{:error, {:no_button, label, labels}}` when the alert in front has no
      button `label`; `labels` are the ones it has.
    * `{:error, :timeout}` when the answer hasn't reached the screen within
      five seconds.

  On Android this needs `MobBridge.kt`'s `alert_open`, `alert_answer` and
  friends, from a `mob_new` released after 0.6.26. An app generated earlier
  shows alerts the old way, which nothing can answer from here: `alerts/2`
  lists none and `capabilities/1` reports `alert_answer: false`. Copy the
  "Alerts answered by id" section of `MobBridge.kt` and
  `nativeDeliverAlertAnswer` in `beam_jni.c` from a newly generated project.

  The button is found by its label, so a label Android doesn't draw (an
  `AlertDialog` shows at most two non-cancel buttons and one cancel) can
  still be answered.
  """
  @spec answer_alert(node(), String.t(), [{:scene, Mob.Scene.id()}]) ::
          :ok | {:error, term()}
  def answer_alert(node, label, opts \\ []) do
    owner = owner(node, opts, "answer_alert/2")
    harness_result(:rpc.call(node, Mob.Alert, :__answer__, [owner, label]))
  end

  # ── Native UI — unmodified app test harness ─────────────────────────────────
  #
  # These functions drive the native UI of any app — not just Mob-rendered ones.
  # They call mob_nif directly via RPC and do not require a mob screen process.

  @doc """
  Return the live accessibility tree from the running native app.

  Each element is a tuple: `{type, label, value, {x, y, w, h}}`

      Mob.Test.ui_tree(node)
      #=> [{:button, "Increment", "", {164.0, 400.0, 54.0, 54.0}}, ...]
  """
  @spec ui_tree(node()) :: list()
  def ui_tree(node) do
    :rpc.call(node, :mob_nif, :ui_tree, [])
  end

  @doc """
  Return the live UI tree as a nested map, walking native views directly.

  Unlike `ui_tree/1` (which uses the accessibility subsystem and requires
  VoiceOver activation on iOS), this walks UIView/View hierarchies directly:
  no AX activation needed.

  ## Coverage caveat

  - **UIKit apps (sidecar mode)**: full UIView hierarchy with labels and frames.
  - **SwiftUI apps (current Mob)**: shallow — SwiftUI doesn't expose its content
    as separate UIView instances under the hosting view. You'll see containers
    and scroll views but not individual buttons/text. For Mob apps, prefer
    `Mob.Test.tree/1` (the logical render tree, which has all the semantic info)
    or `Mob.Test.ui_tree/1` (AX walk, requires VoiceOver activation).
  - **Android (planned)**: a registry populated via `onGloballyPositioned` in
    Mob's Compose components — see `future_developments.md` "WireTap" section.

  Returns a nested map:

      %{
        type: :root, class: nil, label: nil, value: nil,
        frame: {0.0, 0.0, 393.0, 852.0},
        bg_color: nil, text_color: nil,
        children: [
          %{type: :window, class: "UIWindow", ..., children: [
            %{type: :scroll, ..., children: [
              %{type: :button, class: "SwiftUI.CGDrawingView", label: "Roll Dice",
                frame: {24.0, 416.0, 327.0, 53.5},
                bg_color: 0xFF2196F3, text_color: 0xFFFFFFFF, children: []}
            ]}
          ]}
        ]
      }

  `:class` is the concrete native view class. On SwiftUI it is usually the only
  thing that identifies a node — `:type` collapses anything it doesn't recognise
  to `:view` — and it's what tells you which renderer drew a node when a colour
  comes back `nil`.

  ## Colours

  `:bg_color` and `:text_color` are the colours the view **actually painted**,
  as `0xAARRGGBB` integers — the same representation component props use
  (`guides/theming.md`). `nil` means nothing paintable was found, or the colour
  has no single RGBA value (a multi-stop gradient, a pattern fill).

  UIKit puts colour on the view (`UIView.backgroundColor`, `UILabel.textColor`).
  **SwiftUI mostly does not** — `.background(Color, in: shape)` and
  `.foregroundColor`, which is what Mob's renderer uses for every Box and Text,
  go through SwiftUI's own renderer and land on a `CALayer` (typically a
  `CAShapeLayer` fill) under a structural view whose own `backgroundColor` stays
  `nil`. So each node also harvests from its own layer subtree, excluding layers
  owned by its subviews so a container never claims a child's paint.

  Sources consulted per node, first match wins:

  | | Background | Text |
  |---|---|---|
  | view | `UIView.backgroundColor` | `UILabel`/`UITextField`/`UITextView`/`UIButton` |
  | layer subtree | `CAShapeLayer.fillColor`, single-stop `CAGradientLayer`, `CALayer.backgroundColor` | `CATextLayer.foregroundColor` |

  Fully-transparent colours are treated as no colour, so a `Color.clear`
  placeholder doesn't read as "painted black at alpha 0".

  Because these are read back off `UIView`/`CALayer` rather than echoed from the
  render tree, they are the way to catch a styling regression where a theme or
  modifier silently drops a colour Elixir sent. Compare against `tree/1` (what
  Elixir asked for) to see the two diverge.

  **If colours come back `nil` across the board**, don't guess at the reason —
  call `paint_debug/1`, which reports which view/layer classes the renderer
  produced and which colour properties they actually set. On iOS 26 SwiftUI that
  is the expected outcome, and `sample_color/2` (real pixels) is the way to
  verify a drawn colour.

  On Android, the JSON returned by `mob_nif:ui_view_tree/0` is decoded here.
  The `uiViewTree()` it calls lives in the app's generated `MobBridge.kt`:
  apps generated by `mob_new` 0.4.33 or newer walk the Mob node tree and
  return the same shape iOS does (frames only for nodes with an `:id`);
  apps generated earlier return `{:error, :not_loaded}` until the bridge is
  regenerated. `capabilities/1` says which you have.
  """
  @spec view_tree(node()) :: map() | {:error, term()}
  def view_tree(node) do
    case :rpc.call(node, :mob_nif, :ui_view_tree, []) do
      bin when is_binary(bin) -> bin |> :json.decode() |> normalize_view_tree()
      %{} = m -> m
      other -> other
    end
  end

  @doc """
  Normalize an Android-shaped (JSON-decoded, string-keyed) view tree into the
  iOS map shape: atom keys, atom `:type`, `{x, y, w, h}` frame tuple.

  `view_tree/1` applies this automatically. It's public so a captured tree can
  be normalized without a device.
  """
  @spec normalize_view_tree(map() | term()) :: map() | term()
  def normalize_view_tree(%{"type" => _} = node) do
    %{
      type: normalize_atom(node["type"]),
      class: denull(node["class"]),
      label: denull(node["label"]),
      value: denull(node["value"]),
      frame:
        case node["frame"] do
          [x, y, w, h] -> {x * 1.0, y * 1.0, w * 1.0, h * 1.0}
          other -> denull(other)
        end,
      bg_color: denull(node["bg_color"]),
      text_color: denull(node["text_color"]),
      children: Enum.map(denull(node["children"]) || [], &normalize_view_tree/1)
    }
  end

  def normalize_view_tree(other), do: other

  # `:json.decode/1` maps JSON null to the atom :null. Left as-is it leaks into
  # every comparison against nil, and `:null || []` is truthy, so an absent
  # children list would crash Enum.map.
  defp denull(:null), do: nil
  defp denull(other), do: other

  defp normalize_atom(s) when is_binary(s), do: String.to_atom(s)
  defp normalize_atom(a) when is_atom(a), do: a

  @doc """
  Census of where colour lives in the native view tree — the diagnostic to reach
  for when `view_tree/1` reports `nil` colours and you need to know why.

  Groups every native view by `(view class, layer class, sublayer classes)` and
  reports, per group, how many views set each colour-bearing property:

      Mob.Test.paint_debug(node)
      #=> %{
      #     "total_views" => 443,
      #     "groups" => [
      #       %{"view" => "SwiftUI.CGDrawingView", "layer" => "SwiftUI.CGDrawingLayer",
      #         "sublayers" => ["CAShapeLayer"], "count" => 40,
      #         "view_bg" => 0, "layer_bg" => 0, "shape_fill" => 40,
      #         "gradient" => 0, "text_layer_fg" => 0, "uikit_text" => 0,
      #         "has_contents" => 40},
      #       ...
      #     ]
      #   }

  Read a row as: for these 40 views the only colour set is
  `CAShapeLayer.fillColor`, so that is the property the extractor has to read.
  A group where every tally is 0 but `has_contents` is high is a view that drew
  itself into a bitmap — its colour is not recoverable without pixel sampling.

  iOS only, debug builds only. Android raises `:nif_error`.
  """
  @spec paint_debug(node()) :: map() | {:error, term()}
  def paint_debug(node) do
    case :rpc.call(node, :mob_nif, :ui_paint_debug, []) do
      bin when is_binary(bin) -> :json.decode(bin)
      other -> other
    end
  end

  @doc """
  Tally of the distinct painted colours in a view tree — the cheap way to assert
  a styling change actually reached the screen.

  Pass a node to fetch the tree, or an already-fetched tree to work offline.
  Returns `%{background: %{argb => count}, text: %{argb => count}}`, `nil`
  colours excluded.

      Mob.Test.color_census(node)
      #=> %{background: %{0xFF2196F3 => 4, 0xFF1E1E1E => 1}, text: %{0xFFFFFFFF => 9}}

  A theme regression that discards backgrounds shows up as an empty (or
  collapsed) `:background` map, and two themes that should differ produce
  different key sets.
  """
  @spec color_census(node() | map()) :: %{background: map(), text: map()}
  def color_census(node) when is_atom(node), do: color_census(view_tree(node))

  def color_census(%{} = tree) do
    tree
    |> flatten_tree()
    |> Enum.reduce(%{background: %{}, text: %{}}, fn {_path, n}, acc ->
      acc
      |> tally(:background, n[:bg_color])
      |> tally(:text, n[:text_color])
    end)
  end

  defp tally(acc, _key, nil), do: acc

  defp tally(acc, key, color) do
    Map.update!(acc, key, &Map.update(&1, color, 1, fn n -> n + 1 end))
  end

  @doc """
  Return the view tree flattened to a list of `{path, node}` tuples.

  `path` is the list of child indices from the root — e.g. `[0, 2, 1]` is
  "the second child of the third child of the first child of the root."

  Useful for filter/find — see `find_view/2`.

      Mob.Test.view_tree_flat(node)
      #=> [
      #     {[], %{type: :root, ...}},
      #     {[0], %{type: :window, ...}},
      #     {[0, 0], %{type: :scroll, ...}},
      #     ...
      #   ]
  """
  @spec view_tree_flat(node()) :: [{[non_neg_integer()], map()}]
  def view_tree_flat(node) when is_atom(node), do: flatten_tree(view_tree(node))

  @doc """
  Flatten an already-fetched view tree. Pure function — useful for tests
  and for inspecting a captured tree without re-fetching.

      tree = Mob.Test.view_tree(node)
      flat = Mob.Test.flatten_tree(tree)
  """
  @spec flatten_tree(map()) :: [{[non_neg_integer()], map()}]
  def flatten_tree(%{} = tree), do: do_flatten(tree, []) |> Enum.reverse()
  def flatten_tree(other), do: other

  defp do_flatten(%{children: children} = node, path) do
    self_entry = [{path, Map.delete(node, :children)}]

    children
    |> Enum.with_index()
    |> Enum.reduce(self_entry, fn {child, i}, acc ->
      do_flatten(child, path ++ [i]) ++ acc
    end)
  end

  defp do_flatten(other, path), do: [{path, other}]

  @doc """
  Find nodes in the view tree whose label or value contains `text`.

  Returns `[{path, node}]` for each match. Faster and more accurate than
  `find_native/2` (no AX dependency, sees all views).

      Mob.Test.find_view(node, "Roll Dice")
      #=> [{[0, 0, 0, 4], %{type: :button, label: "Roll Dice", ...}}]
  """
  @spec find_view(node(), String.t()) :: [{[non_neg_integer()], map()}]
  def find_view(node, text) do
    node
    |> view_tree_flat()
    |> Enum.filter(fn {_path, %{} = n} ->
      String.contains?(to_string(n[:label] || ""), text) or
        String.contains?(to_string(n[:value] || ""), text)
    end)
  end

  @doc """
  Invoke an accessibility action on the first AX element matching `match`.

  ## Platform support

  - **iOS**: works once AX is active (today: VoiceOver on; future:
    `XCAXClient_iOS` activation, see `future_developments.md`).
  - **Android**: returns `{:error, :not_supported_on_android}`. The Compose
    semantics walker is queued under WireTap (issues.md #11).

  Used for controls where synthetic touches don't reach the gesture recognizer
  (sliders, scrolls, modal dismissal).

  `match` is a string searched in both label and value. `action` is one of:
  `:increment`, `:decrement`, `:activate`, `:escape`, `:scroll_up`,
  `:scroll_down`, `:scroll_left`, `:scroll_right`.

      Mob.Test.ax_action(node, "Volume", :decrement)
      Mob.Test.ax_action(node, "Cancel", :activate)
  """
  @spec ax_action(node(), String.t(), atom()) :: :ok | {:error, atom()}
  def ax_action(node, match, action) do
    :rpc.call(node, :mob_nif, :ax_action, [match, action])
  end

  @doc """
  Invoke an AX action on whatever element occupies the given screen coordinates.

  Useful when label/value substring matching is ambiguous (e.g. multiple
  sliders that all read "50%", a toggle whose accessibility label is empty).
  Caller picks coordinates from `ui_tree/1` and points at the exact element.

      Mob.Test.ax_action_at_xy(node, 187.0, 296.0, :increment)

  ## Platform support

  - **iOS**: works once AX is active (VoiceOver on, today).
  - **Android**: returns `{:error, :not_supported_on_android}` — see
    `ax_action/3`.
  """
  @spec ax_action_at_xy(node(), number(), number(), atom()) :: :ok | {:error, atom()}
  def ax_action_at_xy(node, x, y, action) do
    :rpc.call(node, :mob_nif, :ax_action_at_xy, [x * 1.0, y * 1.0, action])
  end

  @doc """
  Toggle a switch by a label substring. SwiftUI exposes `Toggle` as a button
  with an empty accessibility label and value `"0"` or `"1"` — so we find the
  Text element matching `label_match`, then activate the next button below it.

      Mob.Test.toggle(node, "Notifications")

  ## Known limitation (issues.md #8)

  Mob's iOS Toggle component does not currently surface its `label:` prop as
  a separate `:text` AX element, so `find_label_y/2` returns
  `{:error, :label_not_found}`. Workaround: use `ax_action_at_xy/4` directly
  with the toggle's frame from `ui_tree/1` (filter for `:button` with value
  `"0"` or `"1"`). Once issue #8 lands, this helper works as documented.
  """
  @spec toggle(node(), String.t()) :: :ok | {:error, atom()}
  def toggle(node, label_match) do
    with {:ok, label_y} <- find_label_y(node, label_match),
         {:ok, {x, y, w, h}} <-
           find_actionable_below(node, label_y, fn {_t, l, v, _f} ->
             is_binary(v) and v in ["0", "1"] and to_string(l) == ""
           end) do
      ax_action_at_xy(node, x + w / 2, y + h / 2, :activate)
    end
  end

  @doc """
  Dismiss a modal/alert overlay by tapping its first button labelled with
  `button_label` (e.g. "OK", "Cancel"). Mirrors what a user does when an
  alert pops up.

      Mob.Test.dismiss_alert(node, "OK")

  For an alert your app shows through `Mob.Alert`, use `answer_alert/3`: it
  works on both platforms without accessibility. This helper is for alerts
  `Mob.Alert` didn't show.

  ## Known limitation (issues.md #9)

  UIAlertController exposes its buttons twice in the AX tree (visual view +
  action target). Activating the visual view doesn't fire the action. This
  helper currently reports `:ok` while the alert stays on screen.
  """
  @spec dismiss_alert(node(), String.t()) :: :ok | {:error, atom()}
  def dismiss_alert(node, button_label) do
    with {:ok, tree} <- safe_ui_tree(node) do
      case Enum.find(tree, fn {t, l, _v, _f} ->
             t == :button and to_string(l) == button_label
           end) do
        {_, _, _, {x, y, w, h}} ->
          ax_action_at_xy(node, x + w / 2, y + h / 2, :activate)

        _ ->
          {:error, :button_not_found}
      end
    end
  end

  defp find_label_y(node, match) do
    with {:ok, tree} <- safe_ui_tree(node) do
      case Enum.find(tree, fn {t, l, _v, _f} ->
             t == :text and is_binary(l) and String.contains?(l, match)
           end) do
        {_, _, _, {_x, y, _w, h}} -> {:ok, y + h}
        _ -> {:error, :label_not_found}
      end
    end
  end

  defp find_actionable_below(node, threshold_y, predicate) do
    with {:ok, tree} <- safe_ui_tree(node) do
      case tree
           |> Enum.filter(fn {_t, _l, _v, {_x, y, _w, _h}} -> y >= threshold_y end)
           |> Enum.sort_by(fn {_t, _l, _v, {_x, y, _w, _h}} -> y end)
           |> Enum.find(predicate) do
        {_, _, _, frame} -> {:ok, frame}
        _ -> {:error, :no_actionable_below}
      end
    end
  end

  # Returns {:ok, list} when AX tree is available; {:error, :ui_tree_unavailable}
  # otherwise. Lets callers degrade cleanly on Android (no AX walker yet) and on
  # iOS when VoiceOver isn't activated.
  defp safe_ui_tree(node) do
    case ui_tree(node) do
      list when is_list(list) -> {:ok, list}
      _ -> {:error, :ui_tree_unavailable}
    end
  end

  @doc """
  Step a slider toward a target percentage (0.0..1.0) using accessibility
  increment/decrement actions. Reliable when synthetic-drag won't fire
  (SwiftUI Slider's DragGesture ignores in-process touches on iOS).

  `match` is a substring of the slider's label or value (e.g. `"Volume"`).
  `target` is a fraction 0.0..1.0. `max_steps` caps the increment loop
  (default 30) so a wrong match can't spin forever.

  Returns `{:ok, final_pct}` or `{:error, reason}`.

      Mob.Test.adjust_slider(node, "Volume", 0.30)
      #=> {:ok, 0.30}

  Implementation note: each AX increment/decrement on a SwiftUI slider moves
  by the slider's `.step` value (default 0.10 of the range). The function
  re-reads the slider value after each step to converge.

  ## Known limitation (issues.md #7)

  Mob's iOS Slider component does not currently attach
  `.accessibilityAdjustableAction { … }`, so `accessibilityIncrement` and
  `accessibilityDecrement` are silently dropped by SwiftUI even though the
  NIF returns `:ok`. This helper currently returns `{:error,
  :max_steps_exhausted}` against an unfixed slider. Until issue #7 lands,
  drive sliders via `Mob.Test.send_message(node, {:change, :slider_tag, value})`.
  """
  @spec adjust_slider(node(), String.t(), float(), keyword()) ::
          {:ok, float()} | {:error, term()}
  def adjust_slider(node, match, target, opts \\ []) when target >= 0.0 and target <= 1.0 do
    max_steps = Keyword.get(opts, :max_steps, 30)
    do_adjust_slider(node, match, target, max_steps)
  end

  defp do_adjust_slider(_node, _match, _target, 0), do: {:error, :max_steps_exhausted}

  defp do_adjust_slider(node, match, target, steps_left) do
    with {:ok, label_y} <- find_label_y(node, match),
         {:ok, {x, y, w, h} = frame} <- find_actionable_below(node, label_y, &slider_predicate/1),
         {:ok, pct} <- pct_from_frame(node, frame) do
      cx = x + w / 2
      cy = y + h / 2

      cond do
        abs(pct - target) < 0.05 ->
          {:ok, pct}

        pct < target ->
          ax_action_at_xy(node, cx, cy, :increment)
          Process.sleep(80)
          do_adjust_slider(node, match, target, steps_left - 1)

        true ->
          ax_action_at_xy(node, cx, cy, :decrement)
          Process.sleep(80)
          do_adjust_slider(node, match, target, steps_left - 1)
      end
    end
  end

  defp slider_predicate({_t, _l, v, _f}),
    do: is_binary(v) and String.contains?(v, "%")

  defp slider_predicate(_), do: false

  defp pct_from_frame(node, target_frame) do
    case Enum.find(ui_tree(node), fn {_t, _l, _v, f} -> f == target_frame end) do
      {_, _, value_str, _} when is_binary(value_str) ->
        case value_str |> String.trim_trailing("%") |> Float.parse() do
          {n, _} -> {:ok, n / 100.0}
          :error -> {:error, :unparseable_value}
        end

      _ ->
        {:error, :slider_not_found}
    end
  end

  @doc """
  Return screen geometry in logical units (points on iOS, dp on Android).

      Mob.Test.screen_info(node)
      #=> %{
      #     width: 393.0, height: 852.0, scale: 3.0,
      #     safe_area: %{top: 59.0, bottom: 34.0, left: 0.0, right: 0.0}
      #   }

  `:scale` is the device-pixel ratio (UIScreen.scale on iOS, displayMetrics.density
  on Android). All other values are already in logical units; no further conversion
  needed in the agent.
  """
  @spec screen_info(node()) :: map()
  def screen_info(node) do
    :rpc.call(node, :mob_nif, :screen_info, [])
  end

  @doc """
  Tap at screen coordinates on the native app.

      Mob.Test.tap_xy(node, 289.7, 518.8)

  ## Return values

  `:ok` means **the app reacted** — an event reached the BEAM within 300ms of
  the tap. Every other outcome is an error tuple; there is no "probably worked".

  | Value | Meaning |
  |---|---|
  | `:ok` | A `tap`/`focus`/`change`/`submit`/`select` event reached the BEAM. |
  | `{:error, :no_view_at_point}` | Hit-test found nothing — the coordinate is outside every visible window. |
  | `{:error, :no_element_at_point}` | iOS simulator only: a view is there but no accessibility element to activate. |
  | `{:error, :no_effect}` | Input was accepted by the OS but no handler ran. |
  | `{:error, probe}` | iOS device only: the private injection API is missing; `probe` lists which selectors resolved. |

  ## Real capability per platform — read before trusting a result

  - **iOS simulator** — activates the accessibility element under the point.
    That works for `Button`, and for text fields (the responder chain is walked
    to focus them). It does **not** work for Mob's `Box`/`Row`/`Column` with
    `on_tap:`: SwiftUI gives a plain `.onTapGesture` no accessibility action, so
    activation is accepted and the handler never runs. A `Box` with
    `accessibility_role: "button"` is a real AX element (`.isButton`) since
    #94, but it still has no activate action, so the result is the same.
    Those taps return `{:error, :no_effect}`. Use `tap/2` (by tag) to drive
    them.
  - **iOS physical device** — synthesises an `IOHIDEvent`. As of iOS 26.5 UIKit
    accepts the event and delivers no touch, so this returns
    `{:error, :no_effect}` for every coordinate. Treat coordinate tapping as
    **not working on device** and use `tap/2`. See
    `decisions/2026-08-09-ios-device-tap-injection-has-no-effect.md`.
  - **Android** — taps for real through the app's `MobBridge.tapXy` (apps
    generated by mob_new 0.4.32 or later). It returns `:ok` when a view
    consumed the touch and `{:error, :dispatch_failed}` when nothing did; it
    never returns `{:error, :no_effect}`. While a `press_down_xy/4` is held, the
    in-process synthetic gestures (`tap_xy/3`, `long_press_xy/3`, `swipe/5`)
    refuse and answer `{:error, :dispatch_failed}`: lift it with
    `press_up_xy/3` first.

  ## `:no_effect` in sidecar mode

  The check is "did an event reach the BEAM", so it only sees handlers Mob owns.
  Driving a non-Mob app (sidecar mode), a genuinely successful tap still reports
  `{:error, :no_effect}` because there is nothing for the NIF to observe.
  Confirm those with `ui_tree/1` or a screenshot instead.

  The counter behind the check is process-wide, not per-tap: any Mob event that
  reaches the BEAM inside the 300ms settle window (a scroll notification, a
  timer-driven `change`, another handler) counts as the tap's effect and can
  turn a miss into a false `:ok`. The check assumes a serial harness — one
  synthetic interaction in flight at a time, no concurrent UI activity.
  """
  @spec tap_xy(node(), number(), number()) ::
          :ok | {:error, :no_view_at_point | :no_element_at_point | :no_effect | term()}
  def tap_xy(node, x, y) do
    :rpc.call(node, :mob_nif, :tap_xy, [x * 1.0, y * 1.0])
  end

  @doc """
  Type text into the currently focused text field.

  Tap the field first to give it focus, then call this function.

      Mob.Test.tap_xy(node, 195.0, 300.0)
      Process.sleep(100)
      Mob.Test.type_text(node, "hello@example.com")
  """
  @spec type_text(node(), String.t()) :: :ok | {:error, atom()}
  def type_text(node, text) do
    :rpc.call(node, :mob_nif, :type_text, [text])
  end

  @doc "Delete one character behind the cursor (backspace)."
  @spec delete_backward(node()) :: :ok | {:error, atom()}
  def delete_backward(node) do
    :rpc.call(node, :mob_nif, :delete_backward, [])
  end

  @doc """
  Press a special key on the focused text input.

  Keys: `:return` | `:tab` | `:escape` | `:space`

      Mob.Test.key_press(node, :return)
      Mob.Test.key_press(node, :escape)
  """
  @spec key_press(node(), atom()) :: :ok | {:error, atom()}
  def key_press(node, key) when key in [:return, :tab, :escape, :space] do
    :rpc.call(node, :mob_nif, :key_press, [key])
  end

  @doc """
  Clear all text in the focused input (select-all + delete).

  On Android this returns `{:error, :not_loaded}`: the generated bridge ships
  without a `clearText` method on purpose, because both implementations tried
  reported success while clearing nothing. See the `⊕` note on the platform
  matrix above.
  """
  @spec clear_text(node()) :: :ok | {:error, atom()}
  def clear_text(node) do
    :rpc.call(node, :mob_nif, :clear_text, [])
  end

  @doc """
  Long-press at screen coordinates for `duration_ms` milliseconds (default 800ms).

      Mob.Test.long_press_xy(node, 195.0, 400.0)
      Mob.Test.long_press_xy(node, 195.0, 400.0, 1200)

  **iOS simulator.** SwiftUI's long-press gesture has no UIKit recognizer to
  drive and the simulator drops synthetic touches, so the NIF finds the Mob
  node at the point and calls its `on_long_press` handler directly. That node
  is a `column`, `row`, `wrap`, `box`, `text`, `icon` or `anchored` with both
  `on_long_press` and an `:id`, the one whose frame (the one
  `element_frames/1` reports) is the smallest containing the point; of equal
  frames the later node in the tree wins. Those are the types that take a
  long press on iOS: a `button`, `text_field`, `slider`, `toggle`, `image` or
  `scroll` with `on_long_press` never runs it, and is not found. **Give the
  node an `:id`**: without one it has no frame to find. A UIKit long-press
  recognizer under the point (a text field's, a native view's) is fired
  instead when there is one. A point on a presented sheet only reaches nodes
  inside the `:sheet`, and a point on the screen never reaches them. While an
  `:anchored` panel whose node has `on_tap` is open, its dismiss scrim covers
  the screen, so only nodes inside the open panels are reached. Only the
  default window is searched. The press fires at once; `duration_ms` is not
  waited.

  Anything else drawn over a node is not seen, and the node under it is
  still pressed: an open `:anchored` panel without `on_tap` (no scrim), a
  fixed header over a row scrolled under it, the keyboard. Nor is the node's
  hit shape: a press inside its frame where a real touch would miss (a clear
  background) still fires it.

  The result reports an observed effect, as `tap_xy/3` does:

    * `:ok` — a UI event reached the BEAM (normally `{:long_press, tag}`).
    * `{:error, :no_long_press_recognizer}` — nothing at the point takes a
      long press: no node with `on_long_press` and an `:id` there, and no
      UIKit recognizer.
    * `{:error, :no_effect}` — something was fired and no event arrived,
      e.g. a stale handle from a tree that has since been replaced.

  **Physical iOS device.** The press is injected through IOHID and `:ok`
  means only that it was accepted (the ✱ note on the platform matrix);
  `{:error, :no_view_at_point}` means the point is outside every window.
  **Android** dispatches real `MotionEvent`s and holds for `duration_ms`.
  """
  @spec long_press_xy(node(), number(), number(), non_neg_integer()) :: :ok | {:error, atom()}
  def long_press_xy(node, x, y, duration_ms \\ 800) do
    :rpc.call(node, :mob_nif, :long_press_xy, [x * 1.0, y * 1.0, duration_ms])
  end

  @doc """
  Swipe from (x1, y1) to (x2, y2). Drives UIScrollView contentOffset on
  simulator; synthesises a drag gesture on real device.

      Mob.Test.swipe(node, 195.0, 500.0, 195.0, 100.0)   # scroll down
  """
  @spec swipe(node(), number(), number(), number(), number()) :: :ok | {:error, atom()}
  def swipe(node, x1, y1, x2, y2) do
    :rpc.call(node, :mob_nif, :swipe_xy, [x1 * 1.0, y1 * 1.0, x2 * 1.0, y2 * 1.0])
  end

  # ── Press and hold (MOB-380) ──────────────────────────────────────────────────

  @doc """
  Send `{:press_in, tag}` to the current screen, as a finger landing on a node
  with `on_press_in: {pid, tag}` would. Works on every platform; no touch is
  involved, so it tests the screen's handling, not the native detector. Pair
  it with `press_out/2`, or use `hold/3`. Takes `scene:`.

      Mob.Test.press_in(node, :mic)
  """
  @spec press_in(node(), term(), [{:scene, Mob.Scene.id()}]) :: :ok
  def press_in(node, tag, opts \\ []) do
    send_to(node, {:press_in, tag}, opts, "press_in/2")
  end

  @doc "Send `{:press_out, tag}` to the current screen. See `press_in/2`. Takes `scene:`."
  @spec press_out(node(), term(), [{:scene, Mob.Scene.id()}]) :: :ok
  def press_out(node, tag, opts \\ []) do
    send_to(node, {:press_out, tag}, opts, "press_out/2")
  end

  @doc """
  `press_in/2`, wait `duration_ms`, `press_out/2`: a hold, by tag, on every
  platform. Blocks the caller for the duration. Takes `scene:`.

      Mob.Test.hold(node, :mic, 1_500)
  """
  @spec hold(node(), term(), non_neg_integer(), [{:scene, Mob.Scene.id()}]) :: :ok
  def hold(node, tag, duration_ms, opts \\ [])
      when is_integer(duration_ms) and duration_ms >= 0 do
    press_in(node, tag, opts)
    Process.sleep(duration_ms)
    press_out(node, tag, opts)
  end

  # ── Per-pointer touch (MOB-518) ───────────────────────────────────────────────

  @doc """
  Send `{:touch, tag, payload}` to the current screen, as a pointer on a node
  with `on_touch: {pid, tag}` would. `fields` sets the payload's `pointer_id`,
  `x`, `y`, `width`, `height` and `ts` (see `Mob.Event.Touch.message/3` for the
  defaults). Works on every platform; no touch is involved, so it tests the
  screen's handling, not the native detector. Takes `scene:` in `opts`.

      Mob.Test.touch(node, :pad_3, :down, pointer_id: 7, y: 12.0, height: 96.0)
      Mob.Test.touch(node, :pad_3, :up, pointer_id: 7, y: 12.0, height: 96.0)
  """
  @spec touch(node(), term(), Mob.Event.Touch.phase(), keyword(), [{:scene, Mob.Scene.id()}]) ::
          :ok
  def touch(node, tag, phase, fields \\ [], opts \\ []) do
    send_to(node, Mob.Event.Touch.message(tag, phase, fields), opts, "touch/4")
  end

  @default_max_hold_ms 30_000

  @doc """
  Put a finger down at (x, y) dp and leave it there until `press_up_xy/3`.

  A genuine held touch, not a message: on Android the app's own window gets an
  in-process `ACTION_DOWN`, so `on_press_in` fires through the native detector,
  and a Compose `detectTapGestures` `onPress` is still waiting in
  `tryAwaitRelease()` while you look at the app (`assigns/1`, `screenshot/2`,
  logs). Between down and up you can read state, move the finger with
  `press_move_xy/3`, or send messages; other synthetic gestures (`tap_xy/3`,
  `swipe/5`, `long_press_xy/4`) refuse while the finger is down, since their
  own touch would restart the gesture under it.

  Options:

    * `:max_hold_ms` (default #{@default_max_hold_ms}): the finger is
      cancelled, not released, after this long, so a test that crashes
      between down and up does not leave the app believing a finger is on the
      glass for the rest of the session.

  Returns `:ok`, or `{:error, reason}`: `:already_pressed` (one held press at
  a time), `:dispatch_failed` (nothing in the window took the touch),
  `:no_window`, `:timeout` (the UI thread didn't answer within 2 s, e.g.
  another synthetic gesture still running), `:not_loaded` (an app whose generated `MobBridge.kt` predates
  the held-press methods — see the `⊕` note above; `capabilities/1` tells you),
  `:not_supported` (iOS: no in-process touch injection reaches SwiftUI; drive
  the screen with `press_in/2` / `hold/3`, or a real touch through the
  simulator).

      :ok = Mob.Test.press_down_xy(node, 40.0, 700.0)
      Mob.Test.assigns(node).listening  #=> true
      :ok = Mob.Test.press_up_xy(node, 40.0, 700.0)
  """
  @spec press_down_xy(node(), number(), number(), keyword()) :: :ok | {:error, term()}
  def press_down_xy(node, x, y, opts \\ []) do
    max_hold_ms = Keyword.get(opts, :max_hold_ms, @default_max_hold_ms)

    node
    |> :rpc.call(:mob_nif, :press_down_xy, [x * 1.0, y * 1.0, max_hold_ms])
    |> harness_result()
  end

  @doc """
  Move the finger held by `press_down_xy/4` to (x, y) dp, over a few real
  frames so touch slop can be crossed. `{:error, :not_pressed}` when no finger
  is down.
  """
  @spec press_move_xy(node(), number(), number()) :: :ok | {:error, term()}
  def press_move_xy(node, x, y) do
    node
    |> :rpc.call(:mob_nif, :press_move_xy, [x * 1.0, y * 1.0])
    |> harness_result()
  end

  @doc """
  Lift the finger held by `press_down_xy/4` at (x, y) dp (moving it there
  first if it is elsewhere). `{:error, :not_pressed}` when no finger is down
  (including after `:max_hold_ms` cancelled it); `{:error, :window_gone}` when
  the window the press started in has since been detached.
  """
  @spec press_up_xy(node(), number(), number()) :: :ok | {:error, term()}
  def press_up_xy(node, x, y) do
    node
    |> :rpc.call(:mob_nif, :press_up_xy, [x * 1.0, y * 1.0])
    |> harness_result()
  end

  @doc """
  Hold a real finger at (x, y) dp for `duration_ms`, then lift it:
  `press_down_xy/4`, sleep, `press_up_xy/3`. Unlike `long_press_xy/4` each
  stage reports its own result, and the press stays a press — use this for
  hold-to-talk and anything else keyed on press in / out.

      :ok = Mob.Test.hold_xy(node, 40.0, 700.0, 1_500)
  """
  @spec hold_xy(node(), number(), number(), non_neg_integer()) :: :ok | {:error, term()}
  def hold_xy(node, x, y, duration_ms) when is_integer(duration_ms) and duration_ms >= 0 do
    with :ok <- press_down_xy(node, x, y, max_hold_ms: duration_ms + 10_000) do
      Process.sleep(duration_ms)
      press_up_xy(node, x, y)
    end
  end

  @doc false
  # An app running a mob without these NIFs answers `undef`; say what that
  # means rather than handing the caller an RPC exit to decode.
  @spec harness_result(term()) :: :ok | {:error, term()}
  def harness_result(:ok), do: :ok
  def harness_result({:error, _reason} = error), do: error
  def harness_result({:badrpc, {:EXIT, {:undef, _}}}), do: {:error, :not_loaded}
  def harness_result({:badrpc, {:EXIT, {:not_loaded, _}}}), do: {:error, :not_loaded}
  def harness_result({:badrpc, reason}), do: {:error, {:badrpc, reason}}
  # The Android NIFs answer a bare `error` when the thread can't attach to the JVM.
  def harness_result(:error), do: {:error, :jni_attach_failed}

  @doc """
  Find elements in the native accessibility tree whose label or value contains `text`.

      Mob.Test.find_native(node, "Increment")
      #=> [{:button, "Increment", "", {164.0, 400.0, 54.0, 54.0}}]
  """
  @spec find_native(node(), String.t()) :: list()
  def find_native(node, text) do
    node
    |> ui_tree()
    |> Enum.filter(fn {_type, label, value, _frame} ->
      String.contains?(to_string(label), text) or
        String.contains?(to_string(value), text)
    end)
  end

  @doc """
  Wait until `predicate` returns true when called with the current `ui_tree`,
  polling every `interval_ms` until `timeout_ms` elapses.

      Mob.Test.wait_for(node, fn tree ->
        Enum.any?(tree, fn {_, label, _, _} -> label == "Success" end)
      end)
  """
  @spec wait_for(node(), (list() -> boolean()), keyword()) :: :ok | {:error, :timeout}
  def wait_for(node, predicate, opts \\ []) do
    timeout_ms = Keyword.get(opts, :timeout_ms, 5000)
    interval_ms = Keyword.get(opts, :interval_ms, 200)
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_wait_for(node, predicate, deadline, interval_ms)
  end

  @doc """
  Wait until an element whose label or value contains `text` appears in the
  accessibility tree.

      Mob.Test.wait_for_text(node, "Welcome")
      Mob.Test.wait_for_text(node, "Error", timeout_ms: 2000)
  """
  @spec wait_for_text(node(), String.t(), keyword()) :: :ok | {:error, :timeout}
  def wait_for_text(node, text, opts \\ []) do
    wait_for(
      node,
      fn tree ->
        Enum.any?(tree, fn {_type, label, value, _frame} ->
          String.contains?(to_string(label), text) or
            String.contains?(to_string(value), text)
        end)
      end,
      opts
    )
  end

  defp do_wait_for(node, predicate, deadline, interval_ms) do
    tree = ui_tree(node)

    if predicate.(tree) do
      :ok
    else
      remaining = deadline - System.monotonic_time(:millisecond)

      if remaining <= 0 do
        {:error, :timeout}
      else
        Process.sleep(min(interval_ms, remaining))
        do_wait_for(node, predicate, deadline, interval_ms)
      end
    end
  end

  # ── In-process visual capture + scroll control ───────────────────────────────
  #
  # Remote-driving primitives: a connected agent gets pixels and deterministic
  # scroll over Erlang distribution, with no adb / xcrun / idb. These call
  # mob_nif directly via RPC. screenshot returns the raw image bytes, which
  # cross the dist boundary fine (the same path camera frames already take).

  @doc """
  Capture the running app's own window in-process and return the image bytes.

  Returns `{:ok, binary}` (PNG or JPEG) or `{:error, reason}`. The bytes come
  back over Erlang distribution — no `adb screencap` / `xcrun simctl io`, so it
  works against a remote device an agent can only reach over dist.

  Options:

    * `:format` — `:png` (default) or `:jpeg`
    * `:quality` — `0..100`, JPEG only (default `90`)
    * `:scale` — output scale factor (default `1.0`); `0.5` halves resolution

  Captures only the app's own surface, not system layers or other processes.
  Secure text fields (iOS) and `FLAG_SECURE` windows (Android) render blank by
  OS policy. A backgrounded app has no live window, so this fails when the app
  is not foregrounded.

      {:ok, png} = Mob.Test.screenshot(node)
      File.write!("/tmp/shot.png", png)

      {:ok, jpg} = Mob.Test.screenshot(node, format: :jpeg, quality: 60, scale: 0.5)
  """
  @spec screenshot(node(), keyword()) :: {:ok, binary()} | {:error, term()}
  def screenshot(node, opts \\ []) do
    %{format: format, quality: quality, scale: scale} = normalize_screenshot_opts(opts)

    case :rpc.call(node, :mob_nif, :screenshot, [format, quality, scale]) do
      bin when is_binary(bin) -> {:ok, bin}
      {:error, _} = err -> err
      other -> {:error, other}
    end
  end

  @doc false
  # Pure: keyword opts -> the {format, quality, scale} args the NIF expects.
  @spec normalize_screenshot_opts(keyword()) ::
          %{format: :png | :jpeg, quality: 0..100, scale: float()}
  def normalize_screenshot_opts(opts) do
    format =
      case Keyword.get(opts, :format, :png) do
        f when f in [:png, :jpeg] ->
          f

        other ->
          raise ArgumentError,
                "screenshot format must be :png or :jpeg, got: #{Kernel.inspect(other)}"
      end

    quality = opts |> Keyword.get(:quality, 90) |> clamp_int(0, 100)
    scale = opts |> Keyword.get(:scale, 1.0) |> Kernel.*(1.0)
    %{format: format, quality: quality, scale: scale}
  end

  @doc """
  Read a scroll view's current offset and extent, addressed by its `:id` prop
  (the same `:id` you set on a `type: :scroll` or `type: :list` node).

  Returns a map, or `{:error, reason}`:

      %{
        offset:     {x, y},   # current scroll position
        content:    {w, h},   # full scrollable content size
        viewport:   {w, h},   # visible area
        max_offset: {x, y},   # offset at the bottom/right edge
        kind:       :pixel | :index
      }

  `:kind` is `:pixel` for pixel-precise scroll views (iOS `UIScrollView`,
  Android `verticalScroll`). It is `:index` for item-indexed lists (Android
  `LazyColumn`), where the y components count items, not pixels, and `viewport`
  height is the number of visible items. `scroll_to/4` and `screenshot_tour/3`
  work in whichever unit `:kind` reports, so paging stays coherent either way.

      Mob.Test.scroll_info(node, "feed")
      #=> %{offset: {0.0, 0.0}, content: {393.0, 2400.0}, viewport: {393.0, 756.0},
      #     max_offset: {0.0, 1644.0}, kind: :pixel}

  > #### These are device pixels, not dp {: .warning}
  >
  > `element_frames/1` returns dp, and `tap_xy/3` and `swipe/5` take dp. A
  > `:pixel` scroll offset is in raw device pixels. Feeding one straight into
  > the other overshoots by the display density — 2.75x on a moto g power.
  > Divide by the density, or drive scrolling with `scroll_to/4`, which works
  > in whatever unit `:kind` reports.
  """
  @spec scroll_info(node(), String.t() | atom()) :: map() | {:error, term()}
  def scroll_info(node, id) do
    case :rpc.call(node, :mob_nif, :scroll_info, [to_string(id)]) do
      json when is_binary(json) -> decode_scroll_info(json)
      {:error, _} = err -> err
      other -> {:error, other}
    end
  end

  # The NIF returns a flat JSON object on both platforms (iOS builds it via
  # NSJSONSerialization, Android via the Kotlin bridge). Decode to the
  # tuple-shaped public map.
  defp decode_scroll_info(json) do
    m = :json.decode(json)

    %{
      offset: {f(m["offset_x"]), f(m["offset_y"])},
      content: {f(m["content_w"]), f(m["content_h"])},
      viewport: {f(m["viewport_w"]), f(m["viewport_h"])},
      max_offset: {f(m["max_x"]), f(m["max_y"])},
      kind: if(m["kind"] == "index", do: :index, else: :pixel)
    }
  end

  defp f(n) when is_number(n), do: n * 1.0
  defp f(_), do: 0.0

  @doc """
  Scroll a view (by `:id`) to a target position. Reads `scroll_info/2` first to
  resolve and clamp the absolute offset, then drives the native scroll view.

  `target`:

    * `{x, y}` — absolute offset (pixels, or item index on an `:index` list)
    * `:top` / `:bottom` — the extremes
    * `{:page, n}` — `n` viewport-heights down from the top (works on both
      `:pixel` and `:index` views)

  Returns `:ok` or `{:error, reason}`.

      Mob.Test.scroll_to(node, "feed", :bottom)
      Mob.Test.scroll_to(node, "feed", {:page, 2})
      Mob.Test.scroll_to(node, "feed", {0.0, 500.0})
  """
  @spec scroll_to(node(), String.t() | atom(), tuple() | atom(), keyword()) ::
          :ok | {:error, term()}
  def scroll_to(node, id, target, _opts \\ []) do
    with %{} = info <- scroll_info(node, id),
         {x, y} <- resolve_scroll_target(target, info) do
      raw_scroll_to(node, id, x, y)
    end
  end

  defp raw_scroll_to(node, id, x, y) do
    case :rpc.call(node, :mob_nif, :scroll_to, [to_string(id), x * 1.0, y * 1.0]) do
      :ok -> :ok
      {:error, _} = err -> err
      other -> {:error, other}
    end
  end

  @doc false
  # Pure: turn a target (:top | :bottom | {:page, n} | {x, y}) into an absolute
  # {x, y} offset clamped to the scroll view's extent. A "page" is one viewport
  # height in whatever unit `:kind` uses (pixels or item count).
  @spec resolve_scroll_target(tuple() | atom(), map()) :: {float(), float()}
  def resolve_scroll_target(target, %{max_offset: {mx, my}, viewport: {_vw, vh}} = info) do
    {ox, _oy} = Map.get(info, :offset, {0.0, 0.0})

    {x, y} =
      case target do
        :top -> {0.0, 0.0}
        :bottom -> {mx, my}
        {:page, n} when is_number(n) -> {ox, n * vh}
        {x, y} when is_number(x) and is_number(y) -> {x, y}
      end

    {clamp(x * 1.0, 0.0, mx), clamp(y * 1.0, 0.0, my)}
  end

  @doc """
  Walk a scroll view top→bottom, capturing a screenshot at each page. Returns a
  list of `{offset, image_binary}` pairs — the agent's "see the whole long
  screen" path, entirely over dist.

  Options:

    * `:format` / `:quality` / `:scale` — passed through to `screenshot/2`
    * `:overlap` — `0.0..0.9`, fraction of a viewport to overlap between pages
      (default `0.0`)
    * `:settle_ms` — pause after each scroll before capturing (default `150`)

      pages = Mob.Test.screenshot_tour(node, "feed", format: :jpeg, quality: 60)
      for {{_x, y}, bin} <- pages, do: File.write!("/tmp/page_\#{trunc(y)}.jpg", bin)
  """
  @spec screenshot_tour(node(), String.t() | atom(), keyword()) ::
          [{{float(), float()}, binary()}] | {:error, term()}
  def screenshot_tour(node, id, opts \\ []) do
    settle_ms = Keyword.get(opts, :settle_ms, 150)
    shot_opts = Keyword.take(opts, [:format, :quality, :scale])

    with %{} = info <- scroll_info(node, id) do
      info
      |> tour_offsets(opts)
      |> Enum.reduce_while([], fn {x, y} = off, acc ->
        case raw_scroll_to(node, id, x, y) do
          :ok ->
            Process.sleep(settle_ms)

            case screenshot(node, shot_opts) do
              {:ok, bin} -> {:cont, [{off, bin} | acc]}
              {:error, _} = err -> {:halt, err}
            end

          {:error, _} = err ->
            {:halt, err}
        end
      end)
      |> case do
        {:error, _} = err -> err
        list when is_list(list) -> Enum.reverse(list)
      end
    end
  end

  @doc false
  # Pure: the list of {x, y} offsets a top→bottom tour should visit. Steps by
  # one viewport (minus `:overlap`) and always pins a final page to the bottom.
  @spec tour_offsets(map(), keyword()) :: [{float(), float()}]
  def tour_offsets(%{max_offset: {_mx, my}, viewport: {_vw, vh}} = info, opts) do
    {ox, _oy} = Map.get(info, :offset, {0.0, 0.0})
    overlap = opts |> Keyword.get(:overlap, 0.0) |> clamp(0.0, 0.9)
    step = max(vh * (1.0 - overlap), 1.0)

    my
    |> tour_ys(step)
    |> Enum.map(fn y -> {ox, y} end)
  end

  defp tour_ys(my, _step) when my <= 0.0, do: [0.0]

  defp tour_ys(my, step) do
    count = ceil(my / step)

    0..count
    |> Enum.map(fn i -> min(i * step * 1.0, my * 1.0) end)
    |> Enum.uniq()
  end

  defp clamp(v, lo, hi), do: v |> max(lo) |> min(hi)
  defp clamp_int(v, lo, hi) when is_integer(v), do: v |> max(lo) |> min(hi)
  defp clamp_int(v, lo, hi), do: v |> trunc() |> max(lo) |> min(hi)

  # ── Element frames (positions without a screenshot) ─────────────────────────

  @doc """
  Return the on-screen frame of every rendered element that carries an `:id`,
  as `%{id => {x, y, w, h}}` in logical units (points on iOS, dp on Android).

  This is the screenshot-free way for an agent to know *where* things are: give
  the elements you want to inspect or drive an `:id`, and their live positions
  come back as a small structured map — no image bytes, no accessibility
  activation. The renderer also sets the `:id` as the element's accessibility
  identifier, so the same tags are visible to external tools (XCUITest, etc.).

  Pairs with `tap_id/2` to drive by id at real coordinates.

      Mob.Test.element_frames(node)
      #=> %{"save" => {24.0, 720.0, 327.0, 48.0}, "row_3" => {0.0, 300.0, 393.0, 56.0}}

  ## What counts as "rendered" — and it differs by platform

  **On iOS**, an element appears here once it has laid out, and is dropped when
  it leaves the tree *or* stops being laid out — a lazy-list row scrolled out of
  range, a tab that isn't the active one, a dismissed sheet's content. Those all
  stay in the render tree while off screen, so tree membership alone would
  report them; they're dropped on the platform's own disappear signal instead.

  **On Android**, only the first half holds. Frames are cleared wholesale on a
  navigation transition and never per-element, so an element that stays in the
  tree but stops being laid out keeps its last frame until you navigate. A
  scrolled-away `lazy_list` row still reports a position there, and `tap_id/2`
  will happily tap it — so on Android, treat a frame for content that may have
  scrolled or switched tabs as unverified, and confirm against `render_tree/1`
  or a screenshot before acting on it. Bringing Android to parity is MOB-105.

  A frame is a *last known* position, not a synchronous read: it's recorded as
  the element lays out. After a render that moves an element, there's a brief
  window before the next layout pass where the previous frame is still what's
  reported. If you've just triggered a change and are about to act on the
  result, poll until the frame settles rather than trusting the first read.

  On iOS a frame is refreshed when the element appears, when the `:id` at that
  position changes, or when the element's own frame *value* changes — so a
  rearrangement that moves ids between same-sized slots without moving any slot
  can briefly report a stale position. For list content where that's a risk,
  confirm against `render_tree/1` or a screenshot before acting on coordinates.
  """
  @spec element_frames(node()) ::
          %{optional(String.t()) => {float(), float(), float(), float()}} | {:error, term()}
  def element_frames(node) do
    case :rpc.call(node, :mob_nif, :element_frames, []) do
      json when is_binary(json) -> decode_frames(json)
      {:error, _} = err -> err
      other -> {:error, other}
    end
  end

  defp decode_frames(json) do
    json
    |> :json.decode()
    |> Map.new(fn {id, [x, y, w, h]} -> {id, {f(x), f(y), f(w), f(h)}} end)
  end

  @doc """
  Frame `{x, y, w, h}` of the element with `id`, or `nil` if it has no tracked
  position. See `element_frames/1`.

      Mob.Test.frame(node, "save")   #=> {24.0, 720.0, 327.0, 48.0}
  """
  @spec frame(node(), String.t() | atom()) ::
          {float(), float(), float(), float()} | nil | {:error, term()}
  def frame(node, id) do
    case element_frames(node) do
      %{} = frames -> frames[to_string(id)]
      {:error, _} = err -> err
    end
  end

  @doc """
  Tap the element with `id` at the center of its tracked frame — driving by id
  without a screenshot or coordinate guess. The element must carry an `:id`
  (see `element_frames/1`).

      Mob.Test.tap_id(node, "save")

  Inherits `tap_xy/3`'s return contract, including its platform limits — read
  those before treating a non-`:ok` result as a test failure.
  """
  @spec tap_id(node(), String.t() | atom()) :: :ok | {:error, term()}
  def tap_id(node, id) do
    case frame(node, id) do
      {x, y, w, h} -> tap_xy(node, x + w / 2, y + h / 2)
      nil -> {:error, :not_found}
      {:error, _} = err -> err
    end
  end

  # ── Colour sampling (pixels, because the view tree can't answer) ─────────────

  @doc """
  What colour did the app actually draw in a region? Samples real pixels.

  Address the region either by an element `:id` (resolved through
  `element_frames/1`) or by an explicit `{x, y, w, h}` rect in logical points:

      Mob.Test.sample_color(node, "my-card")
      Mob.Test.sample_color(node, {24.0, 416.0, 327.0, 53.5})

  Returns `{:ok, sample}` where `sample` is the map `reduce_rgba/3` produces:

      {:ok, %{average: 0xFF2196F3, dominant: 0xFF2196F3, dominant_share: 0.94,
              distinct: 37, pixels: 2400}}

  ## Why pixels and not `view_tree/1`

  `view_tree/1`'s `:bg_color` is `nil` for virtually all SwiftUI content — on
  iOS 26 SwiftUI paints via `SDFLayer` or rasterises into `contents`, exposing no
  readable paint property (measured: colour for 4 of 443 nodes; see
  `decisions/2026-08-09-view-tree-colour-needs-screenshot-sampling.md`). Sampling
  the rendered pixels is the only way to catch a regression like the glass theme
  that discarded every Box background — under which a `background: :primary` Box
  and a `:surface_raised` Box sample to the *same* colour, and that difference is
  what this asserts.

  ## Reading the result

  A region is rarely one flat colour — a card has text, a border, antialiased
  corners — so a bare mean can be misleading. `:average` is the mean, `:dominant`
  is the most common exact pixel value (the background of a mostly-flat region),
  and `:dominant_share` says how much to trust it: `0.9` is a flat fill, `0.2` is
  a gradient or a busy region where only `:average` means much. Assert on
  `:dominant` for solid fills, on `:average` for anything glassy.

  ## Errors

    * `{:error, :not_found}` — no element with that `:id` has a tracked frame
      (the element needs an `:id`, and must have laid out at least once)
    * `{:error, :empty_frame}` — the element's frame has zero width or height
    * `{:error, :offscreen}` — the rect lies entirely outside the window
    * `{:error, :no_window}` — app has no visible window (backgrounded)
    * `{:error, :size_mismatch}` — the buffer didn't match the reported
      dimensions, so no colour is reported rather than a wrong one
    * `{:error, {:badrpc, _}}` — no `sample_region/4` on this platform; the NIF
      is iOS-only and debug-build only

  A rect that only partly overlaps the window is clamped to the visible part and
  `:pixels` reports what was actually sampled.

  The payload is `w * h * screen_scale^2 * 4` bytes — cropping happens in the
  native render, so an element-sized region is tens to hundreds of KB, not a
  framebuffer. Don't hand it a full-screen rect.
  """
  @spec sample_color(node(), String.t() | atom() | {number(), number(), number(), number()}) ::
          {:ok, map()} | {:error, term()}
  def sample_color(node, id_or_rect)

  def sample_color(node, {x, y, w, h})
      when is_number(x) and is_number(y) and is_number(w) and is_number(h) do
    sample_rect(node, x, y, w, h)
  end

  def sample_color(node, id) do
    case frame(node, id) do
      {_x, _y, w, h} when w <= 0.0 or h <= 0.0 -> {:error, :empty_frame}
      {x, y, w, h} -> sample_rect(node, x, y, w, h)
      nil -> {:error, :not_found}
      {:error, _} = err -> err
    end
  end

  defp sample_rect(node, x, y, w, h) do
    args = [x * 1.0, y * 1.0, w * 1.0, h * 1.0]

    case :rpc.call(node, :mob_nif, :sample_region, args) do
      {:ok, pixel_w, pixel_h, rgba} -> reduce_rgba(rgba, pixel_w, pixel_h)
      {:error, _} = err -> err
      other -> {:error, other}
    end
  end

  @doc """
  Reduce a raw RGBA buffer to colour statistics. Pure — no device needed.

  `rgba` is `width * height` pixels of 4 bytes each in R, G, B, A order (what
  `:mob_nif.sample_region/4` returns). Colours come back as `0xAARRGGBB`
  integers, alpha first, matching component props (`guides/theming.md`).

      Mob.Test.reduce_rgba(<<0, 0, 255, 255, 0, 0, 255, 255>>, 2, 1)
      #=> {:ok, %{average: 0xFF0000FF, dominant: 0xFF0000FF, dominant_share: 1.0,
      #           distinct: 1, pixels: 2}}

  `:average` is the per-channel mean (each channel independently, alpha
  included, rounded to nearest). `:dominant` is the most frequent exact pixel
  value, ties broken by the higher `0xAARRGGBB` value so the result is
  deterministic. `:dominant_share` is its fraction of all pixels and
  `:distinct` counts distinct values — together they say whether `:dominant`
  describes a flat fill or just the most common pixel of a gradient.

  The capture path renders opaque, so alpha is `255` in practice; a buffer with
  varying alpha is averaged channel-wise and *not* un-premultiplied.

  `{:error, :empty_region}` for a non-positive dimension, `{:error,
  :size_mismatch}` when `byte_size(rgba) != width * height * 4`.
  """
  @spec reduce_rgba(binary(), integer(), integer()) :: {:ok, map()} | {:error, atom()}
  def reduce_rgba(rgba, width, height)
      when is_binary(rgba) and is_integer(width) and is_integer(height) do
    pixels = width * height

    cond do
      width <= 0 or height <= 0 -> {:error, :empty_region}
      byte_size(rgba) != pixels * 4 -> {:error, :size_mismatch}
      true -> {:ok, rgba_stats(rgba, pixels)}
    end
  end

  defp rgba_stats(rgba, pixels) do
    {sum_a, sum_r, sum_g, sum_b, freq} =
      for <<r, g, b, a <- rgba>>, reduce: {0, 0, 0, 0, %{}} do
        {sum_a, sum_r, sum_g, sum_b, freq} ->
          {sum_a + a, sum_r + r, sum_g + g, sum_b + b,
           Map.update(freq, argb(a, r, g, b), 1, &(&1 + 1))}
      end

    {dominant, count} = Enum.max_by(freq, fn {color, n} -> {n, color} end)

    %{
      average:
        argb(
          round(sum_a / pixels),
          round(sum_r / pixels),
          round(sum_g / pixels),
          round(sum_b / pixels)
        ),
      dominant: dominant,
      dominant_share: count / pixels,
      distinct: map_size(freq),
      pixels: pixels
    }
  end

  defp argb(a, r, g, b), do: a * 0x1000000 + r * 0x10000 + g * 0x100 + b

  # ── Native UI (requires MCP tools) ───────────────────────────────────────────

  @doc """
  Locate an element and tap it via the simulator's native UI mechanism.

  Requires `idb` (iOS) to be installed. Exercises the full native gesture path
  rather than sending a BEAM message — useful for testing gesture recognizers
  or verifying that the native layer wired up the tap handler correctly.

  Prefer `tap/2` for testing Elixir logic; use `tap_native/1` when you need
  the native path.

      Mob.Test.tap_native("Save")      # by visible text
      Mob.Test.tap_native(:save)       # by accessibility_id (= tag atom name)
  """
  @spec tap_native(atom() | String.t()) :: :ok | {:error, term()}
  def tap_native(tag_or_label) do
    case locate(tag_or_label) do
      {:ok, %{x: x, y: y, width: w, height: h}} ->
        cx = trunc(x + w / 2)
        cy = trunc(y + h / 2)

        case System.cmd("idb", ["ui", "tap", "#{cx}", "#{cy}"]) do
          {_, 0} -> :ok
          {out, code} -> {:error, {code, out}}
        end

      {:error, _} = err ->
        err
    end
  end

  @doc """
  Locate an element by visible label text or accessibility ID (tag atom name).
  Returns the element's screen frame.

  Requires `idb` (iOS) to be installed.

      Mob.Test.locate(:save)
      #=> {:ok, %{x: 0.0, y: 412.0, width: 402.0, height: 44.0}}

      Mob.Test.locate("Save")
      #=> {:ok, %{x: 0.0, y: 412.0, width: 402.0, height: 44.0}}
  """
  @spec locate(atom() | String.t()) :: {:ok, map()} | {:error, :not_found}
  def locate(tag_or_label) do
    search_str = if is_atom(tag_or_label), do: Atom.to_string(tag_or_label), else: tag_or_label

    case accessibility_tree() do
      {:ok, elements} ->
        match =
          Enum.find(elements, fn el ->
            label = if is_binary(el[:label]), do: el[:label], else: ""
            id = if is_binary(el[:id]), do: el[:id], else: ""
            String.contains?(label, search_str) or String.contains?(id, search_str)
          end)

        case match do
          nil -> {:error, :not_found}
          el -> {:ok, el[:frame]}
        end

      {:error, _} = err ->
        err
    end
  end

  # ── Internals ─────────────────────────────────────────────────────────────────

  defp nav(node, action, opts, caller) do
    :rpc.call(node, GenServer, :call, [owner(node, opts, caller), {:navigate, action}])
    :ok
  end

  defp rpc(node, call) do
    :rpc.call(node, GenServer, :call, [:mob_screen, call])
  end

  defp rpc(node, call, opts, caller) do
    :rpc.call(node, GenServer, :call, [owner(node, opts, caller), call])
  end

  defp send_to(node, message, opts, caller) do
    :rpc.call(node, Process, :send, [owner(node, opts, caller), message, []])
    :ok
  end

  # The navigation owner a helper addresses. `scene:` picks that window's
  # router. Without it, one window means :mob_screen, as before MOB-245; more
  # than one is ambiguous, and a guess would turn a wrong target into a silent
  # no-op, so it raises. A node running a mob from before MOB-245 answers the
  # Mob.Scenes call with a badrpc and has one window.
  defp owner(node, opts, caller) do
    case Keyword.fetch(opts, :scene) do
      {:ok, scene} ->
        case :rpc.call(node, Mob.Scenes, :router, [scene]) do
          router when is_pid(router) ->
            router

          _none ->
            raise ArgumentError,
                  "Mob.Test.#{caller}: no window scene #{Kernel.inspect(scene)} on " <>
                    "#{Kernel.inspect(node)}. Live scenes: " <>
                    Kernel.inspect(Enum.map(screens(node), &elem(&1, 0)))
        end

      :error ->
        case :rpc.call(node, Mob.Scenes, :list, []) do
          [_, _ | _] ->
            raise Mob.Test.MultipleScenesError,
              node: node,
              function: caller,
              screens: screens(node)

          _one_none_or_older_mob ->
            :mob_screen
        end
    end
  end

  # Query the iOS simulator accessibility tree via idb.
  # NOTE: intended to run on the dev machine (not via RPC on-device).
  defp accessibility_tree do
    case System.cmd("idb", ["ui", "describe-all", "--json"], stderr_to_stdout: true) do
      {output, 0} ->
        try do
          list = :json.decode(String.trim(output))

          elements =
            Enum.map(list, fn el ->
              frame = el["frame"] || %{}

              %{
                label: el["AXLabel"],
                id: el["AXUniqueId"],
                frame: %{
                  x: frame["x"] || 0.0,
                  y: frame["y"] || 0.0,
                  width: frame["width"] || 0.0,
                  height: frame["height"] || 0.0
                }
              }
            end)

          {:ok, elements}
        rescue
          # The iOS accessibility-tree payload is opaque JSON whose shape
          # has historically drifted across iOS versions. Narrow to the
          # concrete decode/extraction failures we can predict, so a real
          # bug (e.g. an arithmetic error inside the mapper) still raises
          # instead of getting silently downgraded to :parse_error.
          _ in [KeyError, ArgumentError, MatchError, FunctionClauseError, Protocol.UndefinedError] ->
            {:error, :parse_error}
        end

      {reason, _code} ->
        {:error, reason}
    end
  end

  defp search(%{type: _, props: _, children: _} = node, sub, path) do
    text = get_in(node, [:props, :text]) || ""
    own = if String.contains?(to_string(text), sub), do: [{path, node}], else: []

    children_results =
      node
      |> Map.get(:children, [])
      |> Enum.with_index()
      |> Enum.flat_map(fn {child, i} -> search(child, sub, path ++ [i]) end)

    own ++ children_results
  end

  defp search(_, _sub, _path), do: []
end
