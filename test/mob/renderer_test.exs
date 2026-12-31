defmodule Mob.RendererTest do
  use ExUnit.Case, async: false

  import Mob.Sigil, only: [sigil_MOB: 2]

  alias Mob.Renderer

  # A mock NIF backend that records calls instead of touching Android.
  defmodule MockNIF do
    use Agent

    # Use Agent.start (not start_link) so the Agent is not linked to the test
    # process and survives across test process boundaries. The setup resets state
    # rather than restarting the process, eliminating name-registry races.
    def start_link,
      do:
        Agent.start(fn -> %{calls: [], tap_next: 0, tap_result: :allocate} end, name: __MODULE__)

    def calls, do: Agent.get(__MODULE__, & &1.calls)

    def reset,
      do: Agent.update(__MODULE__, fn _ -> %{calls: [], tap_next: 0, tap_result: :allocate} end)

    # :exhausted simulates a full tap pool (MOB-100 follow-up) — the tables
    # grow on demand now, but MOB_TAP_SLOT_LIMIT is still a ceiling —
    # both native sides now return the -1 "unhandled" sentinel instead of
    # badarg when the pool is full, since every mob_send_* sender already
    # no-ops on an out-of-range handle.
    def set_tap_result(result), do: Agent.update(__MODULE__, &%{&1 | tap_result: result})

    def clear_taps do
      Agent.update(__MODULE__, fn s ->
        %{s | calls: [{:clear_taps, []} | s.calls], tap_next: 0}
      end)

      :ok
    end

    def set_transition(trans) do
      Agent.update(__MODULE__, fn s -> %{s | calls: [{:set_transition, [trans]} | s.calls]} end)
      :ok
    end

    def register_tap(pid_or_tagged) do
      Agent.get_and_update(__MODULE__, fn s ->
        calls = [{:register_tap, [pid_or_tagged]} | s.calls]

        case s.tap_result do
          :allocate -> {s.tap_next, %{s | calls: calls, tap_next: s.tap_next + 1}}
          :exhausted -> {-1, %{s | calls: calls}}
        end
      end)
    end

    def set_root(json) do
      Agent.update(__MODULE__, fn s -> %{s | calls: [{:set_root, [json]} | s.calls]} end)
      :ok
    end
  end

  setup do
    # Start the Agent if not running, or just reset state if already running.
    # Using Agent.start (not start_link) means it persists across test processes.
    case Process.whereis(MockNIF) do
      nil -> {:ok, _} = MockNIF.start_link()
      _ -> MockNIF.reset()
    end

    :ok
  end

  describe "render/3" do
    test "calls clear_taps before serializing" do
      tree = %{type: :column, props: %{}, children: []}
      Renderer.render(tree, :android, MockNIF)
      assert Enum.any?(MockNIF.calls(), fn {f, _} -> f == :clear_taps end)
    end

    test "calls set_root with a JSON binary" do
      tree = %{type: :column, props: %{}, children: []}
      Renderer.render(tree, :android, MockNIF)

      assert Enum.any?(MockNIF.calls(), fn
               {:set_root, [json]} -> is_binary(json)
               _ -> false
             end)
    end

    test "returns {:ok, :json_tree}" do
      tree = %{type: :column, props: %{}, children: []}
      assert {:ok, :json_tree} = Renderer.render(tree, :android, MockNIF)
    end

    test "JSON contains correct node type" do
      tree = %{type: :text, props: %{text: "Hello"}, children: []}
      Renderer.render(tree, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      decoded = :json.decode(json)
      assert decoded["type"] == "text"
    end

    test "JSON contains text prop" do
      tree = %{type: :text, props: %{text: "Hello"}, children: []}
      Renderer.render(tree, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      decoded = :json.decode(json)
      assert decoded["props"]["text"] == "Hello"
    end

    # The Compose renderer reads `props["respect_fold"] == false` on a screen
    # root Column/Row/Box (MOB-636); absent, the root keeps clear of the fold.
    test "respect_fold: false reaches Android as a JSON false on the root" do
      for type <- [:column, :row, :box] do
        MockNIF.reset()

        Renderer.render(
          %{type: type, props: %{respect_fold: false}, children: []},
          :android,
          MockNIF
        )

        {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
        assert :json.decode(json)["props"]["respect_fold"] == false
      end

      MockNIF.reset()
      Renderer.render(%{type: :column, props: %{}, children: []}, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      refute Map.has_key?(:json.decode(json)["props"], "respect_fold")
    end

    # Both renderers branch on the encoded string: iOS reads `axis` as an
    # NSString (mob_nif.m) and compares it with "horizontal" (MobRootView.swift);
    # Android's bridge compares `node.props["axis"] == "horizontal"`.
    test "a scroll's axis reaches the renderer as a string, atom or not" do
      for platform <- [:ios, :android], axis <- [:horizontal, "horizontal"] do
        MockNIF.reset()

        tree = %{
          type: :scroll,
          props: %{axis: axis},
          children: [%{type: :row, props: %{}, children: []}]
        }

        Renderer.render(tree, platform, MockNIF)
        {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
        assert :json.decode(json)["props"]["axis"] == "horizontal", inspect({platform, axis})
      end
    end

    # Both native sides read these by JSON type, not by value: iOS keeps
    # `zoomable`/`max_zoom`/`double_tap_zoom` only when they decode as
    # NSNumber (mob_nif.m), and Android's boolProp/floatProp ignore anything
    # but a boolean/number. A zoomable that reached the renderer as the string
    # "true" would leave the image silently unzoomable on iOS.
    test "an image's zoom props reach the renderer as a JSON boolean and numbers" do
      sigil_node = ~MOB(<Image src="/p.jpg" zoomable={true} max_zoom={6.0} double_tap_zoom={3} />)
      ui_node = Mob.UI.image(src: "/p.jpg", zoomable: true, max_zoom: 6.0, double_tap_zoom: 3)

      for platform <- [:ios, :android], node <- [sigil_node, ui_node] do
        MockNIF.reset()
        Renderer.render(node, platform, MockNIF)
        {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
        decoded = :json.decode(json)

        assert decoded["type"] == "image"

        assert Map.take(decoded["props"], ~w(zoomable max_zoom double_tap_zoom)) ==
                 %{"zoomable" => true, "max_zoom" => 6.0, "double_tap_zoom" => 3},
               inspect({platform, node})
      end
    end

    test "box accessibility and disabled props survive the renderer boundary" do
      tree = %{
        type: :box,
        props: %{
          accessibility_label: "Open Acme company",
          accessibility_role: :button,
          disabled: true
        },
        children: []
      }

      Renderer.render(tree, :ios, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      props = :json.decode(json)["props"]

      assert props["accessibility_label"] == "Open Acme company"
      assert props["accessibility_role"] == "button"
      assert props["disabled"] == true
      refute Map.has_key?(props, "on_tap")
    end

    test "JSON contains nested children" do
      tree = %{
        type: :column,
        props: %{},
        children: [
          %{type: :text, props: %{text: "A"}, children: []},
          %{type: :text, props: %{text: "B"}, children: []}
        ]
      }

      Renderer.render(tree, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      decoded = :json.decode(json)
      assert Enum.count(decoded["children"]) == 2
      assert Enum.at(decoded["children"], 0)["props"]["text"] == "A"
      assert Enum.at(decoded["children"], 1)["props"]["text"] == "B"
    end

    test "a plugin:// image src resolves to its bundle path" do
      Mob.Plugins.install_asset_root("/bundle/priv/generated/plugin_assets")
      on_exit(fn -> Mob.Plugins.install_asset_root("") end)
      tree = %{type: :image, props: %{src: "plugin://kv/icon.png"}, children: []}
      Renderer.render(tree, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      decoded = :json.decode(json)

      assert decoded["props"]["src"] ==
               "/bundle/priv/generated/plugin_assets/assets/plugin/kv/icon.png"
    end

    test "an unresolvable plugin:// image src passes through unchanged (asset root not cached)" do
      tree = %{type: :image, props: %{src: "plugin://kv/icon.png"}, children: []}

      ExUnit.CaptureLog.capture_log(fn ->
        Renderer.render(tree, :android, MockNIF)
      end)

      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      decoded = :json.decode(json)
      assert decoded["props"]["src"] == "plugin://kv/icon.png"
    end

    test "a non-plugin image src is left untouched" do
      tree = %{type: :image, props: %{src: "https://x/y.png"}, children: []}
      Renderer.render(tree, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      decoded = :json.decode(json)
      assert decoded["props"]["src"] == "https://x/y.png"
    end

    test "on_tap pid is replaced by integer handle" do
      pid = self()
      tree = %{type: :button, props: %{text: "Tap", on_tap: pid}, children: []}
      Renderer.render(tree, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      decoded = :json.decode(json)
      assert is_integer(decoded["props"]["on_tap"])
    end

    test "an exhausted tap pool (-1 sentinel) renders instead of crashing (MOB-100 follow-up)" do
      MockNIF.set_tap_result(:exhausted)

      tree = %{
        type: :column,
        props: %{},
        children: [
          %{type: :button, props: %{text: "A", on_tap: self()}, children: []},
          %{type: :text_field, props: %{id: "f", on_change: {self(), :changed}}, children: []}
        ]
      }

      assert {:ok, :json_tree} = Renderer.render(tree, :android, MockNIF)

      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      decoded = :json.decode(json)
      [button, field] = decoded["children"]
      assert button["props"]["on_tap"] == -1
      assert field["props"]["on_change"] == -1
    end

    test "register_tap is called for each on_tap pid" do
      pid = self()

      tree = %{
        type: :column,
        props: %{},
        children: [
          %{type: :button, props: %{text: "A", on_tap: pid}, children: []},
          %{type: :button, props: %{text: "B", on_tap: pid}, children: []}
        ]
      }

      Renderer.render(tree, :android, MockNIF)
      tap_calls = Enum.filter(MockNIF.calls(), fn {f, _} -> f == :register_tap end)
      assert Enum.count(tap_calls) == 2
    end

    test "on_tap {pid, tag} is replaced by integer handle" do
      pid = self()
      tree = %{type: :button, props: %{text: "Tap", on_tap: {pid, :my_action}}, children: []}
      Renderer.render(tree, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      decoded = :json.decode(json)
      assert is_integer(decoded["props"]["on_tap"])
    end

    test "on_drag {pid, tag} is replaced by integer handle" do
      pid = self()
      tree = %{type: :canvas, props: %{on_drag: {pid, :draw}}, children: []}
      Renderer.render(tree, :ios, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      decoded = :json.decode(json)
      assert is_integer(decoded["props"]["on_drag"])
    end

    test "register_tap is called for an on_drag handle" do
      pid = self()
      tree = %{type: :canvas, props: %{on_drag: {pid, :draw}}, children: []}
      Renderer.render(tree, :ios, MockNIF)
      assert Enum.any?(MockNIF.calls(), fn {f, _} -> f == :register_tap end)
    end

    test "on_change {pid, tag} is replaced by integer handle" do
      pid = self()
      tree = %{type: :text_field, props: %{value: "hi", on_change: {pid, :name}}, children: []}
      Renderer.render(tree, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      decoded = :json.decode(json)
      assert is_integer(decoded["props"]["on_change"])
    end

    test "on_focus {pid, tag} is replaced by integer handle" do
      pid = self()

      tree = %{
        type: :text_field,
        props: %{value: "hi", on_focus: {pid, :name_focused}},
        children: []
      }

      Renderer.render(tree, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      decoded = :json.decode(json)
      assert is_integer(decoded["props"]["on_focus"])
    end

    test "on_blur {pid, tag} is replaced by integer handle" do
      pid = self()

      tree = %{
        type: :text_field,
        props: %{value: "hi", on_blur: {pid, :name_blurred}},
        children: []
      }

      Renderer.render(tree, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      decoded = :json.decode(json)
      assert is_integer(decoded["props"]["on_blur"])
    end

    test "on_submit {pid, tag} is replaced by integer handle" do
      pid = self()

      tree = %{
        type: :text_field,
        props: %{value: "hi", on_submit: {pid, :name_submitted}},
        children: []
      }

      Renderer.render(tree, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      decoded = :json.decode(json)
      assert is_integer(decoded["props"]["on_submit"])
    end

    test "on_compose {pid, tag} is replaced by integer handle (IME composition)" do
      pid = self()

      tree = %{
        type: :text_field,
        props: %{value: "", on_compose: {pid, :ime}},
        children: []
      }

      Renderer.render(tree, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      decoded = :json.decode(json)
      assert is_integer(decoded["props"]["on_compose"])
    end

    # ── Batch 3: on_select ────────────────────────────────────────────────
    test "on_select {pid, tag} is replaced by integer handle" do
      pid = self()
      tree = %{type: :picker, props: %{on_select: {pid, :picked}}, children: []}

      Renderer.render(tree, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      decoded = :json.decode(json)
      assert is_integer(decoded["props"]["on_select"])
    end

    # ── Batch 4: gestures ─────────────────────────────────────────────────
    test "on_long_press {pid, tag} is replaced by integer handle" do
      pid = self()
      tree = %{type: :button, props: %{on_long_press: {pid, :menu}}, children: []}

      Renderer.render(tree, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      decoded = :json.decode(json)
      assert is_integer(decoded["props"]["on_long_press"])
    end

    test "accessibility_actions keep their labels and order, each with its own handle" do
      pid = self()

      tree = %{
        type: :box,
        props: %{
          accessibility_label: "Top-left corner",
          accessibility_actions: [
            {"Move left", {pid, {:nudge, :tl, :left}}},
            {"Move right", {pid, {:nudge, :tl, :right}}}
          ]
        },
        children: []
      }

      Renderer.render(tree, :ios, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)

      assert [
               %{"label" => "Move left", "on_action" => left},
               %{"label" => "Move right", "on_action" => right}
             ] =
               :json.decode(json)["props"]["accessibility_actions"]

      assert is_integer(left) and is_integer(right) and left != right
    end

    test "an accessibility action without a label or a {pid, tag} fails the render" do
      for bad <- [{"", {self(), :x}}, {:move, {self(), :x}}, {"Move", :x}, "Move"] do
        assert_raise ArgumentError, ~r/accessibility_actions takes/, fn ->
          Renderer.render(
            %{type: :box, props: %{accessibility_actions: [bad]}, children: []},
            :android,
            MockNIF
          )
        end
      end
    end

    test "accessibility_actions: nil renders as no actions" do
      Renderer.render(
        %{type: :box, props: %{accessibility_actions: nil}, children: []},
        :ios,
        MockNIF
      )

      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      refute Map.has_key?(:json.decode(json)["props"], "accessibility_actions")
    end

    test "accessibility_actions on a non-box node fails the render" do
      assert_raise ArgumentError, ~r/only supported on :box/, fn ->
        Renderer.render(
          %{
            type: :text,
            props: %{text: "Hi", accessibility_actions: [{"Move", {self(), :x}}]},
            children: []
          },
          :ios,
          MockNIF
        )
      end
    end

    test "on_double_tap {pid, tag} is replaced by integer handle" do
      pid = self()
      tree = %{type: :button, props: %{on_double_tap: {pid, :zoom}}, children: []}

      Renderer.render(tree, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      decoded = :json.decode(json)
      assert is_integer(decoded["props"]["on_double_tap"])
    end

    test "on_press_in / on_press_out register their own handles, carrying the tag" do
      pid = self()

      tree = %{
        type: :box,
        props: %{on_press_in: {pid, :mic}, on_press_out: {pid, :mic_up}},
        children: []
      }

      Renderer.render(tree, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      decoded = :json.decode(json)
      assert is_integer(decoded["props"]["on_press_in"])
      assert is_integer(decoded["props"]["on_press_out"])
      assert decoded["props"]["on_press_in"] != decoded["props"]["on_press_out"]

      registered = for {:register_tap, [target]} <- MockNIF.calls(), do: target
      assert {pid, :mic} in registered
      assert {pid, :mic_up} in registered
    end

    test "on_touch registers its tag; moves stay off unless asked for" do
      pid = self()

      tree = %{
        type: :column,
        props: %{},
        children: [
          %{type: :box, props: %{on_touch: {pid, :pad_a}}, children: []},
          %{type: :box, props: %{on_touch: {pid, :pad_b, moves: true}}, children: []},
          %{
            type: :box,
            props: %{on_touch: {pid, :pad_c, moves: true, throttle: 0, delta: 0.5}},
            children: []
          }
        ]
      }

      Renderer.render(tree, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      [a, b, c] = Enum.map(:json.decode(json)["children"], & &1["props"])

      assert is_integer(a["on_touch"])
      # Native reads an absent "touch_moves" as moves off.
      refute Map.has_key?(a, "touch_moves")
      assert b["touch_moves"] == %{"throttle_ms" => 16, "delta" => 1.0}
      assert c["touch_moves"] == %{"throttle_ms" => 0, "delta" => 0.5}

      registered = for {:register_tap, [target]} <- MockNIF.calls(), do: target
      assert {pid, :pad_a} in registered
      assert {pid, :pad_b} in registered
      assert {pid, :pad_c} in registered
    end

    test "on_touch throttle without moves: true fails the render instead of doing nothing" do
      tree = %{type: :box, props: %{on_touch: {self(), :pad, throttle: 8}}, children: []}

      assert_raise ArgumentError, ~r/add moves: true/, fn ->
        Renderer.render(tree, :android, MockNIF)
      end
    end

    test "on_swipe and directional swipes are replaced by integer handles" do
      pid = self()

      tree = %{
        type: :card,
        props: %{
          on_swipe: {pid, :any},
          on_swipe_left: {pid, :delete},
          on_swipe_right: {pid, :archive},
          on_swipe_up: {pid, :reveal},
          on_swipe_down: {pid, :collapse}
        },
        children: []
      }

      Renderer.render(tree, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      decoded = :json.decode(json)
      assert is_integer(decoded["props"]["on_swipe"])
      assert is_integer(decoded["props"]["on_swipe_left"])
      assert is_integer(decoded["props"]["on_swipe_right"])
      assert is_integer(decoded["props"]["on_swipe_up"])
      assert is_integer(decoded["props"]["on_swipe_down"])
    end

    test "register_tap is called once per gesture prop" do
      pid = self()

      tree = %{
        type: :card,
        props: %{
          on_tap: {pid, :tap},
          on_long_press: {pid, :long},
          on_double_tap: {pid, :double},
          on_swipe_left: {pid, :left}
        },
        children: []
      }

      Renderer.render(tree, :android, MockNIF)
      tap_calls = Enum.filter(MockNIF.calls(), fn {f, _} -> f == :register_tap end)
      assert Enum.count(tap_calls) == 4
    end

    test "gesture tags must be {pid, tag} — bare pid is rejected at serialisation" do
      # Gestures intentionally require a {pid, tag} shape. A bare pid falls
      # through to the generic catch-all clause and crashes JSON encoding
      # because pids aren't serialisable. This documents the contract: gesture
      # props must always be tagged.
      pid = self()
      tree = %{type: :button, props: %{on_long_press: pid}, children: []}

      assert_raise ErlangError, ~r/unsupported_type/, fn ->
        Renderer.render(tree, :android, MockNIF)
      end
    end

    # ── Batch 5 Tier 1: high-frequency events with throttle config ────────
    test "on_scroll without opts uses default throttle (no scroll_config emitted)" do
      pid = self()
      tree = %{type: :scroll, props: %{on_scroll: {pid, :main}}, children: []}

      Renderer.render(tree, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      decoded = :json.decode(json)
      assert is_integer(decoded["props"]["on_scroll"])
      # Default config not emitted; native side uses Mob.Event.Throttle.default_for(:scroll)
      refute Map.has_key?(decoded["props"], "scroll_config")
    end

    test "on_scroll with throttle opts emits scroll_config" do
      pid = self()

      tree = %{
        type: :scroll,
        props: %{on_scroll: {pid, :main, throttle: 100}},
        children: []
      }

      Renderer.render(tree, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      decoded = :json.decode(json)
      assert is_integer(decoded["props"]["on_scroll"])
      cfg = decoded["props"]["scroll_config"]
      assert cfg["throttle_ms"] == 100
      assert cfg["delta_threshold"] == 1
      assert cfg["leading"] == true
      assert cfg["trailing"] == true
    end

    test "on_scroll with throttle: 0 (raw firing rate) is valid" do
      pid = self()

      tree = %{
        type: :scroll,
        props: %{on_scroll: {pid, :main, throttle: 0, delta: 0}},
        children: []
      }

      Renderer.render(tree, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      decoded = :json.decode(json)
      assert decoded["props"]["scroll_config"]["throttle_ms"] == 0
      assert decoded["props"]["scroll_config"]["delta_threshold"] == 0
    end

    test "on_scroll with debounce opts" do
      pid = self()

      tree = %{
        type: :scroll,
        props: %{on_scroll: {pid, :main, debounce: 200}},
        children: []
      }

      Renderer.render(tree, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      decoded = :json.decode(json)
      assert decoded["props"]["scroll_config"]["debounce_ms"] == 200
      # Throttle default still applies:
      assert decoded["props"]["scroll_config"]["throttle_ms"] == 33
    end

    test "on_drag, on_pinch, on_rotate, on_pointer_move all accept throttle opts" do
      pid = self()

      tree = %{
        type: :container,
        props: %{
          on_drag: {pid, :pan, throttle: 16},
          on_pinch: {pid, :zoom, throttle: 16, delta: 0.05},
          on_rotate: {pid, :twist, throttle: 16},
          on_pointer_move: {pid, :hover, throttle: 50, delta: 8}
        },
        children: []
      }

      Renderer.render(tree, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      props = :json.decode(json)["props"]

      assert is_integer(props["on_drag"])
      assert props["drag_config"]["throttle_ms"] == 16
      assert is_integer(props["on_pinch"])
      assert props["pinch_config"]["delta_threshold"] == 0.05
      assert is_integer(props["on_rotate"])
      assert is_integer(props["on_pointer_move"])
      assert props["pointer_config"]["delta_threshold"] == 8
    end

    test "throttle: invalid value raises during render" do
      pid = self()

      tree = %{
        type: :scroll,
        props: %{on_scroll: {pid, :main, throttle: -1}},
        children: []
      }

      assert_raise ArgumentError, ~r/throttle/, fn ->
        Renderer.render(tree, :android, MockNIF)
      end
    end

    # ── Batch 5 Tier 2: semantic scroll events ────────────────────────────
    test "on_scroll_began, on_scroll_ended, on_scroll_settled get handles" do
      pid = self()

      tree = %{
        type: :scroll,
        props: %{
          on_scroll_began: {pid, :s_began},
          on_scroll_ended: {pid, :s_ended},
          on_scroll_settled: {pid, :s_settled}
        },
        children: []
      }

      Renderer.render(tree, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      props = :json.decode(json)["props"]
      assert is_integer(props["on_scroll_began"])
      assert is_integer(props["on_scroll_ended"])
      assert is_integer(props["on_scroll_settled"])
    end

    test "on_top_reached gets a handle" do
      pid = self()
      tree = %{type: :scroll, props: %{on_top_reached: {pid, :hit_top}}, children: []}

      Renderer.render(tree, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      assert is_integer(:json.decode(json)["props"]["on_top_reached"])
    end

    test "on_scrolled_past requires a threshold and emits both handle + threshold" do
      pid = self()

      tree = %{
        type: :scroll,
        props: %{on_scrolled_past: {pid, :crossed_100, 100}},
        children: []
      }

      Renderer.render(tree, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      props = :json.decode(json)["props"]
      assert is_integer(props["on_scrolled_past"])
      assert props["scrolled_past_threshold"] == 100
    end

    test "on_scrolled_past supports float thresholds" do
      pid = self()
      tree = %{type: :scroll, props: %{on_scrolled_past: {pid, :tag, 250.5}}, children: []}

      Renderer.render(tree, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      assert :json.decode(json)["props"]["scrolled_past_threshold"] == 250.5
    end

    # ── Batch 5 Tier 3: native-side scroll-driven UI ──────────────────────
    test "parallax config passes through with stringified atoms" do
      tree = %{
        type: :image,
        props: %{
          src: "hero.jpg",
          parallax: %{ratio: 0.5, container: :main_scroll}
        },
        children: []
      }

      Renderer.render(tree, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      cfg = :json.decode(json)["props"]["parallax"]
      assert cfg["ratio"] == 0.5
      assert cfg["container"] == "main_scroll"
    end

    test "fade_on_scroll config" do
      tree = %{
        type: :navbar,
        props: %{
          fade_on_scroll: %{container: :main, fade_after: 100, fade_over: 60}
        },
        children: []
      }

      Renderer.render(tree, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      cfg = :json.decode(json)["props"]["fade_on_scroll"]
      assert cfg["container"] == "main"
      assert cfg["fade_after"] == 100
      assert cfg["fade_over"] == 60
    end

    test "sticky_when_scrolled_past config" do
      tree = %{
        type: :header,
        props: %{
          sticky_when_scrolled_past: %{container: :feed, threshold: 200}
        },
        children: []
      }

      Renderer.render(tree, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      cfg = :json.decode(json)["props"]["sticky_when_scrolled_past"]
      assert cfg["container"] == "feed"
      assert cfg["threshold"] == 200
    end

    test "Tier 3 props do NOT register taps (no BEAM round-trip)" do
      tree = %{
        type: :image,
        props: %{parallax: %{ratio: 0.5, container: :main}},
        children: []
      }

      Renderer.render(tree, :android, MockNIF)
      tap_calls = Enum.filter(MockNIF.calls(), fn {f, _} -> f == :register_tap end)
      assert tap_calls == []
    end

    test "keyboard atom is serialised as string" do
      tree = %{type: :text_field, props: %{value: "", keyboard: :decimal}, children: []}
      Renderer.render(tree, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      decoded = :json.decode(json)
      assert decoded["props"]["keyboard"] == "decimal"
    end

    test "text input trait props reach the native side as the renderers read them" do
      tree = %{
        type: :text_field,
        props: %{
          value: "",
          autocapitalize: :none,
          autocorrect: false,
          uppercase: true,
          accessibility_label: "Promo code"
        },
        children: []
      }

      Renderer.render(tree, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      props = :json.decode(json)["props"]
      assert props["autocapitalize"] == "none"
      # Booleans stay booleans: both renderers ignore a string "false".
      assert props["autocorrect"] == false
      assert props["uppercase"] == true
      assert props["accessibility_label"] == "Promo code"
    end

    test "return_key atom is serialised as string" do
      tree = %{type: :text_field, props: %{value: "", return_key: :next}, children: []}
      Renderer.render(tree, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      decoded = :json.decode(json)
      assert decoded["props"]["return_key"] == "next"
    end

    test "text_content_type atom is serialised as string" do
      # Pairs with mob_sms's SMS Retriever for a cross-platform OTP flow:
      # iOS surfaces the SMS-delivered code in QuickType above the keyboard
      # when a text field with textContentType = .oneTimeCode is focused.
      # (mob_sms 0.2.0 depends on this shipping.)
      tree = %{
        type: :text_field,
        props: %{value: "", text_content_type: :one_time_code},
        children: []
      }

      Renderer.render(tree, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      decoded = :json.decode(json)
      assert decoded["props"]["text_content_type"] == "one_time_code"
    end

    test "text_content_type absent when not set on the node" do
      # The Elixir renderer must not synthesise a key for a prop the caller
      # never wrote. Native init already defaults textContentTypeStr to "",
      # so an absent key means "no hint" without a redundant round-trip.
      tree = %{type: :text_field, props: %{value: ""}, children: []}
      Renderer.render(tree, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      decoded = :json.decode(json)
      refute Map.has_key?(decoded["props"], "text_content_type")
    end

    test "unknown text_content_type atom falls through as its own string (native chooses default)" do
      # A typo'd atom (`:one_time_cade`) should not raise at the Elixir layer —
      # the renderer's job is transport, not validation. Native maps unknown
      # values to nil / no-hint. Adversarial review flagged this as a silent
      # failure mode for callers; the test pins the pass-through behaviour so
      # a future decision to reject typos happens explicitly, not by accident.
      tree = %{
        type: :text_field,
        props: %{value: "", text_content_type: :one_time_cade},
        children: []
      }

      Renderer.render(tree, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      decoded = :json.decode(json)
      assert decoded["props"]["text_content_type"] == "one_time_cade"
    end

    test "secure boolean is passed through unchanged" do
      tree = %{type: :text_field, props: %{value: "", secure: true}, children: []}
      Renderer.render(tree, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      decoded = :json.decode(json)
      assert decoded["props"]["secure"] == true
    end

    test "secure defaults to absent when unset" do
      tree = %{type: :text_field, props: %{value: ""}, children: []}
      Renderer.render(tree, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      decoded = :json.decode(json)
      refute Map.has_key?(decoded["props"], "secure")
    end

    test "register_tap receives {pid, tag} for tagged taps" do
      pid = self()
      tree = %{type: :button, props: %{text: "Tap", on_tap: {pid, :my_action}}, children: []}
      Renderer.render(tree, :android, MockNIF)
      tap_calls = Enum.filter(MockNIF.calls(), fn {f, _} -> f == :register_tap end)
      assert [{:register_tap, [{^pid, :my_action}]}] = tap_calls
    end

    test "padding prop is serialized into JSON" do
      tree = %{type: :column, props: %{padding: 16}, children: []}
      Renderer.render(tree, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      decoded = :json.decode(json)
      assert decoded["props"]["padding"] == 16
    end

    test "background color integer is preserved in JSON" do
      tree = %{type: :column, props: %{background: 0xFFFFFFFF}, children: []}
      Renderer.render(tree, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      decoded = :json.decode(json)
      assert decoded["props"]["background"] == 0xFFFFFFFF
    end

    test "on_end_reached {pid, tag} is replaced by integer handle" do
      pid = self()
      tree = %{type: :lazy_list, props: %{on_end_reached: {pid, :load_more}}, children: []}
      Renderer.render(tree, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      decoded = :json.decode(json)
      assert is_integer(decoded["props"]["on_end_reached"])
    end

    test "image src prop is serialized as string" do
      tree = %{type: :image, props: %{src: "https://example.com/photo.jpg"}, children: []}
      Renderer.render(tree, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      decoded = :json.decode(json)
      assert decoded["props"]["src"] == "https://example.com/photo.jpg"
    end

    test "placeholder_color atom is resolved to ARGB integer" do
      tree = %{
        type: :image,
        props: %{src: "https://example.com/photo.jpg", placeholder_color: :gray_200},
        children: []
      }

      Renderer.render(tree, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      decoded = :json.decode(json)
      assert decoded["props"]["placeholder_color"] == 0xFFEEEEEE
    end

    test "an image's grayscale and tint reach the renderer as a boolean and a color" do
      # :primary goes through the theme, :gray_200 only through the palette.
      for platform <- [:ios, :android],
          {tint, argb} <- [
            {:primary, 0xFF2196F3},
            {:gray_200, 0xFFEEEEEE},
            {0xFFC2200E, 0xFFC2200E}
          ],
          node <- [
            ~MOB(<Image src="/p.jpg" zoomable={true} grayscale={true} tint={tint} />),
            Mob.UI.image(src: "/p.jpg", zoomable: true, grayscale: true, tint: tint)
          ] do
        props = rendered_props(node, platform)
        assert props["grayscale"] == true
        assert props["tint"] == argb, inspect({platform, tint})
      end
    end

    test "an image's nil tint is dropped, without a warning" do
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          props = rendered_props(Mob.UI.image(src: "/p.jpg", tint: nil), :android)
          refute Map.has_key?(props, "tint")
        end)

      assert log == ""
    end

    test "tint on anything but an image is the author's own prop" do
      # A native view's `tint: :primary` may name a mode of its own, and a
      # canvas op resolves only its `color`.
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          for type <- [:native_view, :box], tint <- [:primary, :warm] do
            node = %{type: type, props: %{tint: tint}, children: []}
            assert rendered_props(node, :android)["tint"] == Atom.to_string(tint)
          end

          canvas = %{type: :canvas, props: %{draw: [%{op: :rect, tint: :primary}]}, children: []}
          assert [%{"tint" => "primary"}] = rendered_props(canvas, :android)["draw"]
        end)

      assert log == ""
    end

    test "caret_color atom is resolved to ARGB integer" do
      tree = %{type: :text_field, props: %{caret_color: :gray_200}, children: []}
      Renderer.render(tree, :ios, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      assert :json.decode(json)["props"]["caret_color"] == 0xFFEEEEEE
    end
  end

  describe "style token resolution" do
    test "color atom in background is resolved to ARGB integer" do
      tree = %{type: :column, props: %{background: :primary}, children: []}
      Renderer.render(tree, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      decoded = :json.decode(json)
      assert decoded["props"]["background"] == 0xFF2196F3
    end

    test "color atom in text_color is resolved" do
      # :on_surface resolves through the default dark theme → :gray_100 → 0xFFF5F5F5
      tree = %{type: :text, props: %{text: "hi", text_color: :on_surface}, children: []}
      Renderer.render(tree, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      decoded = :json.decode(json)
      assert decoded["props"]["text_color"] == 0xFFF5F5F5
    end

    test "text_size atom is resolved to float sp" do
      tree = %{type: :text, props: %{text: "hi", text_size: :xl}, children: []}
      Renderer.render(tree, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      decoded = :json.decode(json)
      assert decoded["props"]["text_size"] == 20.0
    end

    test "unknown color atom is left as-is (serialised as string)" do
      tree = %{type: :column, props: %{background: :not_a_real_color}, children: []}
      Renderer.render(tree, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      decoded = :json.decode(json)
      assert decoded["props"]["background"] == "not_a_real_color"
    end
  end

  describe "platform blocks" do
    test "android block is merged on android platform" do
      tree = %{type: :column, props: %{padding: 8, android: %{padding: 16}}, children: []}
      Renderer.render(tree, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      decoded = :json.decode(json)
      assert decoded["props"]["padding"] == 16
    end

    test "ios block is merged on ios platform" do
      tree = %{type: :column, props: %{padding: 8, ios: %{padding: 20}}, children: []}
      Renderer.render(tree, :ios, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      decoded = :json.decode(json)
      assert decoded["props"]["padding"] == 20
    end

    test "ios block is ignored on android platform" do
      tree = %{type: :column, props: %{padding: 8, ios: %{padding: 20}}, children: []}
      Renderer.render(tree, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      decoded = :json.decode(json)
      assert decoded["props"]["padding"] == 8
      refute Map.has_key?(decoded["props"], "ios")
    end

    test "platform keys are stripped from serialised JSON" do
      tree = %{type: :column, props: %{android: %{padding: 8}, ios: %{padding: 20}}, children: []}
      Renderer.render(tree, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      decoded = :json.decode(json)
      refute Map.has_key?(decoded["props"], "android")
      refute Map.has_key?(decoded["props"], "ios")
    end
  end

  describe "system_bars (MOB-604)" do
    setup do
      on_exit(fn -> Application.delete_env(:mob, :theme) end)
      :ok
    end

    defp root_bars(tree, platform \\ :android) do
      MockNIF.reset()
      Renderer.render(tree, platform, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      :json.decode(json)["props"]["system_bars"]
    end

    test "an explicit value wins over the background, atom or string, on both platforms" do
      for platform <- [:ios, :android], value <- [:light_content, "light_content"] do
        tree = %{type: :column, props: %{background: :white, system_bars: value}, children: []}
        assert root_bars(tree, platform) == "light_content"
      end

      tree = %{
        type: :column,
        props: %{background: 0xFF0E0F12, system_bars: :dark_content},
        children: []
      }

      assert root_bars(tree) == "dark_content"
    end

    test "a dark camera Column under a light theme gets light content" do
      Mob.Theme.set(background: :white)
      tree = %{type: :column, props: %{background: 0xFF0E0F12}, children: []}
      assert root_bars(tree) == "light_content"
    end

    test "with no root background, the theme's background decides" do
      Mob.Theme.set(background: :white)
      assert root_bars(%{type: :column, props: %{}, children: []}) == "dark_content"

      Mob.Theme.set(background: :gray_950)

      assert root_bars(%{type: :column, props: %{system_bars: :auto}, children: []}) ==
               "light_content"
    end

    test "a Scroll root's own background decides, as for a Column (both paint it under the bars)" do
      # Scroll is the usual root. When it followed the theme, a white Scroll
      # under the default dark theme got white icons on white on iOS.
      for platform <- [:ios, :android] do
        Mob.Theme.set(background: :gray_900)
        light = %{type: :scroll, props: %{background: :white}, children: []}
        assert root_bars(light, platform) == "dark_content"

        Mob.Theme.set(background: :white)
        dark = %{type: :scroll, props: %{background: 0xFF0E0F12}, children: []}
        assert root_bars(dark, platform) == "light_content"
      end
    end

    test "a Scroll root's corner_radius does not stop its background reaching the bars" do
      # Scroll ignores corner_radius, so its colour still fills the status bar.
      Mob.Theme.set(background: :white)

      rounded = %{type: :scroll, props: %{background: :black, corner_radius: 8}, children: []}
      assert root_bars(rounded) == "light_content"
    end

    test "a translucent Scroll root follows the theme" do
      Mob.Theme.set(background: :white)

      assert root_bars(%{type: :scroll, props: %{background: 0x80000000}, children: []}) ==
               "dark_content"
    end

    test "a root whose background stops at the safe area follows the theme, not its own colour" do
      Mob.Theme.set(background: :white)

      assert root_bars(%{type: :box, props: %{background: :black}, children: []}) ==
               "dark_content"

      rounded = %{type: :column, props: %{background: :black, corner_radius: 12}, children: []}
      assert root_bars(rounded) == "dark_content"
    end

    test "a translucent root background follows the theme" do
      Mob.Theme.set(background: :white)

      assert root_bars(%{type: :column, props: %{background: 0x80000000}, children: []}) ==
               "dark_content"
    end

    test "a theme token background resolves before deciding" do
      Mob.Theme.set(background: :white, surface: :gray_900)

      assert root_bars(%{type: :row, props: %{background: :surface}, children: []}) ==
               "light_content"
    end

    test "only the root is stamped" do
      tree = %{
        type: :column,
        props: %{},
        children: [%{type: :text, props: %{text: "x"}, children: []}]
      }

      MockNIF.reset()
      Renderer.render(tree, :ios, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      [child] = :json.decode(json)["children"]
      refute Map.has_key?(child["props"], "system_bars")
    end

    test "an unknown value fails the render" do
      assert_raise ArgumentError, ~r/system_bars must be/, fn ->
        Renderer.render(
          %{type: :column, props: %{system_bars: :light}, children: []},
          :ios,
          MockNIF
        )
      end
    end

    test "the light/dark split is by contrast, not a 50% midpoint" do
      # Relative luminance 0.162: white icons contrast better.
      assert Renderer.dark_color?(0xFF707070)
      # Relative luminance 0.184: black icons contrast better.
      refute Renderer.dark_color?(0xFF777777)
      assert Renderer.dark_color?(0xFF0E0F12)
      refute Renderer.dark_color?(0xFFFFFFFF)
    end
  end

  describe "theme token resolution" do
    setup do
      # Reset to default theme after each test
      on_exit(fn -> Application.delete_env(:mob, :theme) end)
      :ok
    end

    test "spacing token :space_md resolves to 16 at default scale" do
      tree = %{type: :column, props: %{padding: :space_md}, children: []}
      Renderer.render(tree, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      assert :json.decode(json)["props"]["padding"] == 16
    end

    test "spacing token scales with space_scale" do
      Mob.Theme.set(space_scale: 2.0)
      tree = %{type: :column, props: %{padding: :space_md}, children: []}
      Renderer.render(tree, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      assert :json.decode(json)["props"]["padding"] == 32
    end

    test "wrap spacing tokens resolve for both axes" do
      tree = %{
        type: :wrap,
        props: %{spacing: :space_sm, run_spacing: :space_md},
        children: []
      }

      Renderer.render(tree, :ios, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)

      assert Map.delete(:json.decode(json)["props"], "system_bars") ==
               %{"spacing" => 8, "run_spacing" => 16}
    end

    test "radius token :radius_md resolves to theme value" do
      tree = %{type: :button, props: %{text: "x", corner_radius: :radius_md}, children: []}
      Renderer.render(tree, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      assert :json.decode(json)["props"]["corner_radius"] == 10
    end

    test "radius token reflects custom theme radius" do
      Mob.Theme.set(radius_md: 20)
      tree = %{type: :button, props: %{text: "x", corner_radius: :radius_md}, children: []}
      Renderer.render(tree, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      assert :json.decode(json)["props"]["corner_radius"] == 20
    end

    test "text_size scales with type_scale" do
      Mob.Theme.set(type_scale: 2.0)
      tree = %{type: :text, props: %{text: "hi", text_size: :base}, children: []}
      Renderer.render(tree, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      assert :json.decode(json)["props"]["text_size"] == 32.0
    end

    test "type_scale leaves a numeric text_size alone" do
      Mob.Theme.set(type_scale: 2.0)
      tree = %{type: :text, props: %{text: "hi", text_size: 15}, children: []}
      Renderer.render(tree, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      assert :json.decode(json)["props"]["text_size"] == 15
    end

    test "text_scale multiplies a numeric text_size and font_size" do
      Mob.Theme.set(text_scale: 1.5)

      tree = %{
        type: :column,
        props: %{},
        children: [
          %{type: :text, props: %{text: "a", text_size: 14}, children: []},
          %{type: :text, props: %{text: "b", font_size: 10.5}, children: []}
        ]
      }

      Renderer.render(tree, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      [a, b] = :json.decode(json)["children"]
      assert a["props"]["text_size"] == 21.0
      assert b["props"]["font_size"] == 15.75
    end

    test "text_scale multiplies a token after type_scale, and the defaults' :base" do
      Mob.Theme.set(type_scale: 1.25, text_scale: 2.0)

      tree = %{
        type: :column,
        props: %{},
        children: [
          %{type: :text, props: %{text: "a", text_size: :sm}, children: []},
          %{type: :text_field, props: %{value: ""}, children: []}
        ]
      }

      Renderer.render(tree, :ios, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      [text, field] = :json.decode(json)["children"]
      assert text["props"]["text_size"] == 35.0
      assert field["props"]["text_size"] == 40.0
    end

    test "text_scale leaves other numeric props (padding, line_height) alone" do
      Mob.Theme.set(text_scale: 2.0)
      props = %{text: "hi", text_size: 12, padding: 8, line_height: 1.5, letter_spacing: 1}
      Renderer.render(%{type: :text, props: props, children: []}, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)

      assert Map.take(
               :json.decode(json)["props"],
               ~w(text_size padding line_height letter_spacing)
             ) ==
               %{"text_size" => 24, "padding" => 8, "line_height" => 1.5, "letter_spacing" => 1}
    end

    test "a theme struct from before text_scale existed renders sizes as written" do
      Application.put_env(:mob, :theme, Map.delete(Mob.Theme.default(), :text_scale))

      Renderer.render(
        %{type: :text, props: %{text: "hi", text_size: 13}, children: []},
        :android,
        MockNIF
      )

      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      assert :json.decode(json)["props"]["text_size"] == 13
    end

    test "text_scale survives a {module, overrides} theme switch" do
      Mob.Theme.set({Mob.Theme.Dark, text_scale: 1.5})

      Renderer.render(
        %{type: :text, props: %{text: "hi", text_size: 10}, children: []},
        :android,
        MockNIF
      )

      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      assert :json.decode(json)["props"]["text_size"] == 15.0
    end

    test "semantic color :primary resolves through theme to palette integer" do
      Mob.Theme.set(primary: :emerald_500)
      tree = %{type: :column, props: %{background: :primary}, children: []}
      Renderer.render(tree, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      assert :json.decode(json)["props"]["background"] == 0xFF10B981
    end

    test "semantic color accepts raw ARGB integer in theme" do
      Mob.Theme.set(primary: 0xFFDEADBEEF)
      tree = %{type: :column, props: %{background: :primary}, children: []}
      Renderer.render(tree, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      assert :json.decode(json)["props"]["background"] == 0xFFDEADBEEF
    end

    test "button gets default background from theme when not specified" do
      tree = %{type: :button, props: %{text: "Go"}, children: []}
      Renderer.render(tree, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      props = :json.decode(json)["props"]
      # Default primary → blue_500 → 0xFF2196F3
      assert props["background"] == 0xFF2196F3
    end

    test "explicit button background overrides default" do
      tree = %{type: :button, props: %{text: "Go", background: :red_500}, children: []}
      Renderer.render(tree, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      assert :json.decode(json)["props"]["background"] == 0xFFF44336
    end

    test "divider gets default color from theme border token" do
      tree = %{type: :divider, props: %{}, children: []}
      Renderer.render(tree, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      # default border → :gray_700 → 0xFF616161
      assert :json.decode(json)["props"]["color"] == 0xFF616161
    end

    # MOB-567: an uncoloured Text drew in the platform's colour (iOS
    # Color.primary, Android LocalContentColor), not the theme's.
    defp rendered_props(tree, platform) do
      Renderer.render(tree, platform, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      :json.decode(json)["props"]
    end

    defp on_surface(platform) do
      rendered_props(%{type: :box, props: %{background: :on_surface}, children: []}, platform)[
        "background"
      ]
    end

    test "a Text with no text_color draws in the theme's on_surface" do
      Mob.Theme.set(on_surface: 0xFF123456)

      for platform <- [:ios, :android] do
        props = rendered_props(%{type: :text, props: %{text: "hi"}, children: []}, platform)
        assert props["text_color"] == 0xFF123456
      end
    end

    test "an uncoloured Text and Icon follow a dark and a light theme" do
      colours =
        for theme <- [Mob.Theme.Dark, Mob.Theme.Light] do
          Mob.Theme.set(theme)
          expected = on_surface(:ios)
          text = rendered_props(%{type: :text, props: %{text: "hi"}, children: []}, :ios)
          icon = rendered_props(%{type: :icon, props: %{name: "star"}, children: []}, :ios)
          assert text["text_color"] == expected
          assert icon["text_color"] == expected
          expected
        end

      assert Enum.uniq(colours) == colours
    end

    test "an explicit text_color beats the default" do
      props =
        rendered_props(
          %{type: :text, props: %{text: "hi", text_color: :red_500}, children: []},
          :ios
        )

      assert props["text_color"] == 0xFFF44336
    end

    test "a platform block's text_color beats the default" do
      tree = %{type: :text, props: %{text: "hi", ios: %{text_color: :red_500}}, children: []}
      assert rendered_props(tree, :ios)["text_color"] == 0xFFF44336
      assert rendered_props(tree, :android)["text_color"] == on_surface(:android)
    end

    test "a style's text_color beats the default" do
      style = %Mob.Style{props: %{text_color: :red_500}}
      tree = %{type: :text, props: %{text: "hi", style: style}, children: []}
      assert rendered_props(tree, :ios)["text_color"] == 0xFFF44336
    end

    test "a style's props beat a button's defaults too" do
      style = %Mob.Style{props: %{background: :red_500, text_color: :black}}
      tree = %{type: :button, props: %{text: "Go", style: style}, children: []}
      props = rendered_props(tree, :ios)
      assert props["background"] == 0xFFF44336
      assert props["text_color"] == 0xFF000000
    end

    test "a button keeps its on_primary label" do
      Mob.Theme.set(on_primary: 0xFF654321, on_surface: 0xFF123456)
      props = rendered_props(%{type: :button, props: %{text: "Go"}, children: []}, :ios)
      assert props["text_color"] == 0xFF654321
    end
  end

  # ── Component type name serialization ────────────────────────────────────
  describe "web view allow-list serialization" do
    test "joins a ~MOB list before it reaches the wire" do
      node =
        ~MOB(<WebView url="https://a.example" allow={["https://a.example", "https://b.example"]} />)

      assert rendered_props(node, :ios)["allow"] ==
               "https://a.example,https://b.example"
    end

    test "joins a raw map list before it reaches the wire" do
      node = %{
        type: :web_view,
        props: %{allow: ["https://a.example", "https://b.example"]},
        children: []
      }

      assert rendered_props(node, :android)["allow"] ==
               "https://a.example,https://b.example"
    end

    test "passes a string through unchanged" do
      allow = "https://a.example,https://b.example"

      nodes = [
        %{type: :web_view, props: %{allow: allow}, children: []},
        Mob.UI.webview(url: "https://a.example", allow: allow)
      ]

      for node <- nodes do
        assert rendered_props(node, :ios)["allow"] == allow
      end
    end

    test "Mob.UI.webview/1 preserves list, empty-list, and nil semantics" do
      list = Mob.UI.webview(url: "https://a.example", allow: ["https://a.example"])
      empty = Mob.UI.webview(url: "https://a.example", allow: [])
      unrestricted = Mob.UI.webview(url: "https://a.example", allow: nil)

      assert rendered_props(list, :ios)["allow"] == "https://a.example"
      assert rendered_props(empty, :ios)["allow"] == <<0>>
      refute Map.has_key?(rendered_props(unrestricted, :ios), "allow")
    end

    test "keeps an omitted allow prop in native allow-all mode" do
      sigil_props = rendered_props(~MOB(<WebView url="https://a.example" />), :ios)
      ui_props = rendered_props(Mob.UI.webview(url: "https://a.example"), :android)

      nil_props =
        rendered_props(%{type: :web_view, props: %{allow: nil}, children: []}, :ios)

      refute Map.has_key?(sigil_props, "allow")
      assert ui_props["allow"] == ""
      refute Map.has_key?(nil_props, "allow")
    end

    test "~MOB encodes an empty list as escaped NUL with no raw NUL on the wire" do
      node = ~MOB(<WebView url="https://a.example" allow={[]} />)

      assert rendered_props(node, :ios)["allow"] == <<0>>

      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      assert json =~ ~S("allow":"\u0000")
      refute String.contains?(json, <<0>>)
    end

    test "normalizes allow after merging the active platform block" do
      node = %{
        type: :web_view,
        props: %{
          allow: ["https://base.example"],
          ios: %{allow: []},
          android: %{allow: ["https://android.example"]}
        },
        children: []
      }

      assert rendered_props(node, :ios)["allow"] == <<0>>
      assert rendered_props(node, :android)["allow"] == "https://android.example"
    end

    test "rejects a non-string list entry" do
      node = %{
        type: :web_view,
        props: %{allow: ["https://a.example", 42]},
        children: []
      }

      assert_raise ArgumentError, ~r/allow.*list.*strings/, fn ->
        rendered_props(node, :android)
      end
    end

    test "rejects a value that is neither a string nor a list" do
      nodes = [
        %{type: :web_view, props: %{allow: 42}, children: []},
        Mob.UI.webview(url: "https://a.example", allow: false)
      ]

      for node <- nodes do
        assert_raise ArgumentError, ~r/allow.*string.*list of strings.*nil/, fn ->
          rendered_props(node, :ios)
        end
      end
    end

    test "rejects empty and comma-containing list entries" do
      for allow <- [[""], ["", ""], ["https://a.example/path,broader"]] do
        node = %{type: :web_view, props: %{allow: allow}, children: []}

        assert_raise ArgumentError, ~r/non-empty strings without commas/, fn ->
          rendered_props(node, :android)
        end
      end
    end

    test "rejects non-empty strings with an empty comma-separated segment" do
      for allow <- [",", ",,", "https://a.example,,", ",https://a.example"] do
        node = %{type: :web_view, props: %{allow: allow}, children: []}

        assert_raise ArgumentError, ~r/non-empty comma-separated prefixes/, fn ->
          rendered_props(node, :ios)
        end
      end
    end
  end

  # The renderer converts atom types to strings via Atom.to_string/1.
  # Multi-word types (PascalCase in the native layer, snake_case in Elixir) are
  # the risky ones: a mismatch between "web_view" and "webview" causes a silent
  # white-screen. Each test below pins the exact string the native layer must match.

  describe "component type name serialization" do
    defp rendered_type(type) do
      tree = %{type: type, props: %{}, children: []}
      MockNIF.reset()
      Renderer.render(tree, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      :json.decode(json)["type"]
    end

    # Single-word types — baseline sanity
    test "text → \"text\"", do: assert(rendered_type(:text) == "text")
    test "button → \"button\"", do: assert(rendered_type(:button) == "button")
    test "column → \"column\"", do: assert(rendered_type(:column) == "column")
    test "row → \"row\"", do: assert(rendered_type(:row) == "row")
    test "wrap → \"wrap\"", do: assert(rendered_type(:wrap) == "wrap")
    test "image → \"image\"", do: assert(rendered_type(:image) == "image")
    test "scroll → \"scroll\"", do: assert(rendered_type(:scroll) == "scroll")

    # Multi-word types — the ones where a missing underscore causes a white screen
    test "web_view → \"web_view\" (not \"webview\")" do
      assert rendered_type(:web_view) == "web_view"
    end

    test "camera_preview → \"camera_preview\"" do
      assert rendered_type(:camera_preview) == "camera_preview"
    end

    test "lazy_list → \"lazy_list\"" do
      assert rendered_type(:lazy_list) == "lazy_list"
    end

    test "tab_bar → \"tab_bar\"" do
      assert rendered_type(:tab_bar) == "tab_bar"
    end

    test "text_field → \"text_field\"" do
      assert rendered_type(:text_field) == "text_field"
    end

    test "native_view → \"native_view\"" do
      assert rendered_type(:native_view) == "native_view"
    end

    # Mob.UI constructors — verify the constructor atom matches the expected string
    test "Mob.UI.webview/1 produces type \"web_view\"" do
      node = Mob.UI.webview(url: "https://example.com")
      MockNIF.reset()
      Renderer.render(node, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      assert :json.decode(json)["type"] == "web_view"
    end

    test "Mob.UI.camera_preview/1 produces type \"camera_preview\"" do
      node = Mob.UI.camera_preview(facing: :back)
      MockNIF.reset()
      Renderer.render(node, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      assert :json.decode(json)["type"] == "camera_preview"
    end

    test "Mob.UI.native_view/2 produces type \"native_view\"" do
      node = Mob.UI.native_view(MyApp.FakeComponent, id: :chart)
      MockNIF.reset()
      Renderer.render(node, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      assert :json.decode(json)["type"] == "native_view"
    end
  end

  describe "Mob.Style struct" do
    test "style props are merged into node props" do
      style = %Mob.Style{props: %{text_size: :xl, text_color: :white}}
      tree = %{type: :text, props: %{text: "hi", style: style}, children: []}
      Renderer.render(tree, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      decoded = :json.decode(json)
      assert decoded["props"]["text_size"] == 20.0
      assert decoded["props"]["text_color"] == 0xFFFFFFFF
    end

    test "inline props override style props" do
      style = %Mob.Style{props: %{text_size: :xl, text_color: :white}}
      tree = %{type: :text, props: %{text: "hi", style: style, text_size: :sm}, children: []}
      Renderer.render(tree, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      decoded = :json.decode(json)
      assert decoded["props"]["text_size"] == 14.0
    end

    test "style key is not present in serialised JSON" do
      style = %Mob.Style{props: %{text_size: :base}}
      tree = %{type: :text, props: %{text: "hi", style: style}, children: []}
      Renderer.render(tree, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      decoded = :json.decode(json)
      refute Map.has_key?(decoded["props"], "style")
    end
  end

  # ── Canvas draw-op encoding ──────────────────────────────────────────────
  # Canvas's `:draw` prop is a list of op maps, each potentially with an atom
  # `:color` token that needs the same theme/palette resolution as top-level
  # color props. These tests pin the wire shape AND the resolution behavior.

  describe "canvas draw-op encoding" do
    setup do
      # Two tests in this describe call `Mob.Theme.set(primary: :emerald_500)`
      # to verify draw-op token resolution. Without an on_exit reset the
      # mutated theme persisted into later tests (e.g. the "style token
      # resolution" describe's `assert background == 0xFF2196F3` started
      # asserting against whatever color the theme leaked).
      on_exit(fn -> Application.delete_env(:mob, :theme) end)
      :ok
    end

    defp canvas_draw(ops) do
      tree = %{type: :canvas, props: %{width: 100, height: 100, draw: ops}, children: []}
      MockNIF.reset()
      Renderer.render(tree, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      :json.decode(json)["props"]["draw"]
    end

    test "type :canvas serializes as the string \"canvas\"" do
      tree = %{type: :canvas, props: %{width: 100, height: 100, draw: []}, children: []}
      Renderer.render(tree, :android, MockNIF)
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      assert :json.decode(json)["type"] == "canvas"
    end

    test "draw is serialized as a JSON array of op objects" do
      ops = [%{op: :line, x1: 0, y1: 0, x2: 10, y2: 10, color: :primary}]
      [op] = canvas_draw(ops)
      assert op["op"] == "line"
      assert {op["x1"], op["y1"], op["x2"], op["y2"]} == {0, 0, 10, 10}
    end

    test ":color tokens inside ops resolve through the theme" do
      Mob.Theme.set(primary: :emerald_500)
      [op] = canvas_draw([%{op: :line, x1: 0, y1: 0, x2: 1, y2: 1, color: :primary}])
      # emerald_500 → 0xFF10B981
      assert op["color"] == 0xFF10B981
    end

    test ":color hex strings pass through unchanged" do
      [op] = canvas_draw([%{op: :line, x1: 0, y1: 0, x2: 1, y2: 1, color: "#abcdef"}])
      assert op["color"] == "#abcdef"
    end

    test "raw palette atom resolves to ARGB integer" do
      [op] = canvas_draw([%{op: :circle, x: 10, y: 10, r: 5, color: :red_500}])
      assert op["color"] == 0xFFF44336
    end

    test "atom enums (cap, join, anchor, weight) become strings" do
      ops = [
        %{op: :line, x1: 0, y1: 0, x2: 1, y2: 1, color: :primary, cap: :round},
        %{op: :path, points: [[0, 0], [1, 1]], color: :primary, join: :bevel},
        %{op: :text, x: 0, y: 0, text: "hi", color: :primary, size: 12, anchor: :center}
      ]

      [line_op, path_op, text_op] = canvas_draw(ops)
      assert line_op["cap"] == "round"
      assert path_op["join"] == "bevel"
      assert text_op["anchor"] == "center"
    end

    test "numeric and boolean op fields pass through untouched" do
      [op] =
        canvas_draw([
          %{op: :rect, x: 1, y: 2, w: 3, h: 4, color: :primary, fill: true, radius: 8}
        ])

      assert op["fill"] == true
      assert op["radius"] == 8
      assert op["w"] == 3
    end

    test "path points serialize as an array of [x, y] arrays" do
      ops = [%{op: :path, points: [[0, 0], [10, 20], [30, 40]], color: :primary}]
      [op] = canvas_draw(ops)
      assert op["points"] == [[0, 0], [10, 20], [30, 40]]
    end

    test "Mob.Canvas helper output round-trips through the renderer" do
      Mob.Theme.set(primary: :emerald_500)
      ops = [Mob.Canvas.line(0, 0, 100, 100, color: :primary, width: 4, cap: :round)]
      [op] = canvas_draw(ops)
      assert op["op"] == "line"
      assert op["color"] == 0xFF10B981
      assert op["width"] == 4
      assert op["cap"] == "round"
    end
  end

  describe "theme glass flag" do
    setup do
      on_exit(fn -> Mob.Theme.set(%Mob.Theme{}) end)
      :ok
    end

    defp box_with_background do
      %{
        type: :box,
        props: %{background: :surface},
        children: [%{type: :text, props: %{text: "card"}, children: []}]
      }
    end

    defp set_root_json do
      MockNIF.calls()
      |> Enum.find_value(fn
        {:set_root, [json]} -> :json.decode(json)
        _ -> nil
      end)
    end

    test "Box with a background gets glass: true when theme.glass is on" do
      Mob.Theme.set(glass: true)
      Renderer.render(box_with_background(), :ios, MockNIF)

      tree = set_root_json()
      assert tree["type"] == "box"
      assert tree["props"]["glass"] == true
    end

    test "Box with no background does NOT get glass: true (nothing to swap)" do
      Mob.Theme.set(glass: true)

      Renderer.render(
        %{type: :box, props: %{}, children: []},
        :ios,
        MockNIF
      )

      tree = set_root_json()
      refute Map.has_key?(tree["props"], "glass")
    end

    test "non-box surface-style nodes are NOT marked (text, scroll, column)" do
      Mob.Theme.set(glass: true)

      Renderer.render(
        %{
          type: :column,
          props: %{background: :surface},
          children: [%{type: :text, props: %{text: "x", background: :surface}, children: []}]
        },
        :ios,
        MockNIF
      )

      tree = set_root_json()
      refute Map.has_key?(tree["props"], "glass")
      refute Map.has_key?(hd(tree["children"])["props"], "glass")
    end

    test "default theme (glass: false) emits no glass prop" do
      Mob.Theme.set(%Mob.Theme{})
      Renderer.render(box_with_background(), :ios, MockNIF)

      tree = set_root_json()
      refute Map.has_key?(tree["props"], "glass")
    end

    test "a glass: true theme triggers the flag at the boundary" do
      # (MobThemes.ObsidianGlass — now in the mob_themes style package — is
      # the shipped example of a glass theme; the renderer contract is the
      # flag itself.)
      Mob.Theme.set(%Mob.Theme{glass: true})
      Renderer.render(box_with_background(), :ios, MockNIF)

      tree = set_root_json()
      assert tree["props"]["glass"] == true
    end

    test "a glassy Box still ships its background colour" do
      # The iOS side tints the glass with this colour. If the flag ever
      # displaced the fill on the wire, every glassy box would render as the
      # same untinted grey and selected/semantic states would be invisible.
      Mob.Theme.set(glass: true)

      Renderer.render(
        %{type: :box, props: %{background: 0xFF112233}, children: []},
        :ios,
        MockNIF
      )

      tree = set_root_json()
      assert tree["props"]["glass"] == true
      assert tree["props"]["background"] == 0xFF112233
    end

    test "explicit glass: false on a Box survives a glass theme" do
      Mob.Theme.set(glass: true)

      Renderer.render(
        %{type: :box, props: %{background: :surface, glass: false}, children: []},
        :ios,
        MockNIF
      )

      tree = set_root_json()
      assert tree["props"]["glass"] == false
    end

    test "explicit glass: true opts one Box in without a glass theme" do
      Mob.Theme.set(%Mob.Theme{})

      Renderer.render(
        %{type: :box, props: %{background: :surface, glass: true}, children: []},
        :ios,
        MockNIF
      )

      tree = set_root_json()
      assert tree["props"]["glass"] == true
    end

    test "a Box whose background comes from a style gets glass: true" do
      Mob.Theme.set(glass: true)

      Renderer.render(
        %{type: :box, props: %{style: %Mob.Style{props: %{background: :surface}}}, children: []},
        :ios,
        MockNIF
      )

      tree = set_root_json()
      assert tree["props"]["glass"] == true
    end

    test "a style's glass: false survives a glass theme" do
      Mob.Theme.set(glass: true)

      Renderer.render(
        %{
          type: :box,
          props: %{background: :surface, style: %Mob.Style{props: %{glass: false}}},
          children: []
        },
        :ios,
        MockNIF
      )

      tree = set_root_json()
      assert tree["props"]["glass"] == false
    end
  end

  describe "font token resolution" do
    setup do
      on_exit(fn -> Mob.Theme.set(%Mob.Theme{}) end)
      :ok
    end

    test "font atom resolves to the platform-specific name" do
      Mob.Theme.set(fonts: %{heading: %{ios: "Inter-Bold", android: "inter_bold"}})

      tree = %{type: :text, props: %{text: "hi", font: :heading}, children: []}

      Renderer.render(tree, :ios, MockNIF)
      assert set_root_json()["props"]["font"] == "Inter-Bold"

      MockNIF.reset()
      Renderer.render(tree, :android, MockNIF)
      assert set_root_json()["props"]["font"] == "inter_bold"
    end

    test "a bare string font value is used as-is on both platforms" do
      Mob.Theme.set(fonts: %{mono: "Courier"})
      tree = %{type: :text, props: %{text: "hi", font: :mono}, children: []}

      Renderer.render(tree, :ios, MockNIF)
      assert set_root_json()["props"]["font"] == "Courier"
    end

    test "unknown font atom is left as-is (serialised as string)" do
      tree = %{type: :text, props: %{text: "hi", font: :not_a_real_font}, children: []}
      Renderer.render(tree, :ios, MockNIF)
      assert set_root_json()["props"]["font"] == "not_a_real_font"
    end

    test "a node with an explicit font: prop is untouched even with a default set" do
      Mob.Theme.set(
        fonts: %{
          default: %{ios: "Inter-Regular", android: "inter_regular"},
          heading: %{ios: "Inter-Bold", android: "inter_bold"}
        }
      )

      tree = %{type: :text, props: %{text: "hi", font: :heading}, children: []}
      Renderer.render(tree, :ios, MockNIF)
      assert set_root_json()["props"]["font"] == "Inter-Bold"
    end

    test "a node with no font: prop gets the theme's :default font injected" do
      Mob.Theme.set(fonts: %{default: %{ios: "Inter-Regular", android: "inter_regular"}})

      tree = %{type: :text, props: %{text: "hi"}, children: []}
      Renderer.render(tree, :ios, MockNIF)
      assert set_root_json()["props"]["font"] == "Inter-Regular"
    end

    test "default font injection is not restricted to :text — any node type gets it" do
      Mob.Theme.set(fonts: %{default: %{ios: "Inter-Regular", android: "inter_regular"}})

      tree = %{type: :button, props: %{text: "Save", on_tap: self()}, children: []}
      Renderer.render(tree, :ios, MockNIF)
      assert set_root_json()["props"]["font"] == "Inter-Regular"
    end

    test "no :default font token configured: nothing is injected (zero-config no-op)" do
      Mob.Theme.set(%Mob.Theme{})

      tree = %{type: :text, props: %{text: "hi"}, children: []}
      Renderer.render(tree, :ios, MockNIF)
      refute Map.has_key?(set_root_json()["props"], "font")
    end

    test "a style's font beats the theme's :default font" do
      Mob.Theme.set(
        fonts: %{
          default: %{ios: "Inter-Regular", android: "inter_regular"},
          heading: %{ios: "Inter-Bold", android: "inter_bold"}
        }
      )

      tree = %{
        type: :text,
        props: %{text: "hi", style: %Mob.Style{props: %{font: :heading}}},
        children: []
      }

      Renderer.render(tree, :ios, MockNIF)
      assert set_root_json()["props"]["font"] == "Inter-Bold"
    end
  end

  describe "sheet serialization" do
    setup do
      on_exit(fn -> Application.delete_env(:mob, :theme) end)
      :ok
    end

    # Builds the raw node map directly rather than going through Mob.UI.sheet/2
    # — Renderer serialization is tested independently of Mob.UI's validation
    # layer (which has its own test coverage in test/mob/ui_test.exs), so a
    # deliberately-incomplete prop set here (e.g. one indicator prop without
    # the other three) isn't rejected before reaching the code under test.
    defp sheet_tree(props, children \\ [%{type: :text, props: %{text: "hi"}, children: []}]) do
      %{type: :sheet, props: props, children: children}
    end

    test "type serializes as the string \"sheet\"" do
      Renderer.render(sheet_tree(%{}), :android, MockNIF)
      assert set_root_json()["type"] == "sheet"
    end

    test "a sheet with no background gets the theme's :surface; an explicit one wins" do
      Mob.Theme.set(surface: :gray_700)
      Renderer.render(sheet_tree(%{}), :ios, MockNIF)
      assert set_root_json()["props"]["background"] == 0xFF616161

      MockNIF.reset()
      Renderer.render(sheet_tree(%{background: :primary}), :ios, MockNIF)
      assert set_root_json()["props"]["background"] == 0xFF2196F3
    end

    test "children serialize recursively like normal children" do
      children = [
        %{type: :text, props: %{text: "a"}, children: []},
        %{type: :text, props: %{text: "b"}, children: []}
      ]

      Renderer.render(sheet_tree(%{}, children), :android, MockNIF)
      decoded_children = set_root_json()["children"]

      assert Enum.count(decoded_children) == 2
      assert Enum.at(decoded_children, 0)["props"]["text"] == "a"
      assert Enum.at(decoded_children, 1)["props"]["text"] == "b"
    end

    test "detents serialize in canonical built-in and content forms" do
      for {detents, expected} <- [
            {[:medium], ["medium"]},
            {[:large, :medium], ["large", "medium"]},
            {[:content], [%{"type" => "content"}]},
            {[{:content, max_height: 240}], [%{"type" => "content", "max_height" => 240}]},
            {[%{type: :content}], [%{"type" => "content"}]},
            {[%{type: :content, max_height: 320}], [%{"type" => "content", "max_height" => 320}]}
          ] do
        MockNIF.reset()
        Renderer.render(sheet_tree(%{detents: detents}), :android, MockNIF)
        assert set_root_json()["props"]["detents"] == expected
      end
    end

    test "renderer rejects invalid raw detent nodes" do
      for detents <- [
            [:content, :medium],
            [%{type: :content, max_height: -1}],
            [%{type: :content, unknown: true}],
            :content,
            [{:content, :not_options}],
            [%{type: :bogus}]
          ] do
        assert_raise ArgumentError, ~r/:detents/, fn ->
          Renderer.render(sheet_tree(%{detents: detents}), :android, MockNIF)
        end
      end
    end

    test "on_dismiss registers through the tap registry and serializes as an integer handle" do
      tag = {self(), :dismissed}
      Renderer.render(sheet_tree(%{on_dismiss: tag}), :android, MockNIF)

      assert is_integer(set_root_json()["props"]["on_dismiss"])
      assert Enum.any?(MockNIF.calls(), fn {f, args} -> f == :register_tap and args == [tag] end)
    end

    test ":id reaches the platform as one string however it was written (#115)" do
      # iOS keys a sheet's presentation on :id read as an NSString, so a
      # numeric id must arrive as the same string an author would write.
      # Otherwise `id: 1` and `id: "1"` would be two different sheets, and a
      # numeric id would not key the sheet at all.
      for id <- [1, "1"] do
        MockNIF.reset()
        Renderer.render(sheet_tree(%{id: id}), :ios, MockNIF)
        assert set_root_json()["props"]["id"] == "1"
      end

      # No :id stays absent, so the sheet keeps positional identity.
      MockNIF.reset()
      Renderer.render(sheet_tree(%{}), :ios, MockNIF)
      refute Map.has_key?(set_root_json()["props"], "id")
    end

    test "scrim is a color-token prop — resolves through the theme like :background" do
      Mob.Theme.set(muted: :black)
      Renderer.render(sheet_tree(%{scrim: :muted}), :android, MockNIF)
      assert set_root_json()["props"]["scrim"] == 0xFF000000
    end

    test "scrim passes through a raw ARGB integer unresolved" do
      Renderer.render(sheet_tree(%{scrim: 0x33000000}), :android, MockNIF)
      assert set_root_json()["props"]["scrim"] == 0x33000000
    end

    test "drag_indicator_color is a color-token prop" do
      Mob.Theme.set(muted: :gray_500)
      Renderer.render(sheet_tree(%{drag_indicator_color: :muted}), :android, MockNIF)
      resolved = set_root_json()["props"]["drag_indicator_color"]
      assert is_integer(resolved)
    end

    test "an unresolvable scrim color token logs a warning and passes through unchanged" do
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          Renderer.render(sheet_tree(%{scrim: :not_a_real_token}), :android, MockNIF)
        end)

      assert log =~ "not_a_real_token"
      assert set_root_json()["props"]["scrim"] == "not_a_real_token"
    end

    test "corner_radius resolves through radius tokens" do
      Mob.Theme.set(radius_md: 20)
      Renderer.render(sheet_tree(%{corner_radius: :radius_md}), :android, MockNIF)
      assert set_root_json()["props"]["corner_radius"] == 20
    end

    test "corner_radius passes a raw number through unresolved" do
      Renderer.render(sheet_tree(%{corner_radius: 10}), :android, MockNIF)
      assert set_root_json()["props"]["corner_radius"] == 10
    end

    test "drag_indicator_width/height/rail_height pass through as plain numbers" do
      Renderer.render(
        sheet_tree(%{
          drag_indicator_color: :muted,
          drag_indicator_width: 36,
          drag_indicator_height: 5,
          drag_indicator_rail_height: 22
        }),
        :android,
        MockNIF
      )

      props = set_root_json()["props"]
      assert props["drag_indicator_width"] == 36
      assert props["drag_indicator_height"] == 5
      assert props["drag_indicator_rail_height"] == 22
    end

    test "ios override flattens on ios platform, stripped from serialised JSON" do
      Renderer.render(
        sheet_tree(%{corner_radius: 10, ios: %{corner_radius: 4}}),
        :ios,
        MockNIF
      )

      props = set_root_json()["props"]
      assert props["corner_radius"] == 4
      refute Map.has_key?(props, "ios")
      refute Map.has_key?(props, "android")
    end

    test "android override flattens on android platform, ios override ignored" do
      Renderer.render(
        sheet_tree(%{corner_radius: 10, ios: %{corner_radius: 4}, android: %{corner_radius: 28}}),
        :android,
        MockNIF
      )

      assert set_root_json()["props"]["corner_radius"] == 28
    end

    test "base value used when the active platform has no override" do
      Renderer.render(
        sheet_tree(%{corner_radius: 10, ios: %{corner_radius: 4}}),
        :android,
        MockNIF
      )

      assert set_root_json()["props"]["corner_radius"] == 10
    end
  end

  describe "max_lines" do
    test "a positive integer is retained on text" do
      Renderer.render(
        %{type: :text, props: %{text: "hi", max_lines: 2_147_483_647}, children: []},
        :ios,
        MockNIF
      )

      assert set_root_json()["props"]["max_lines"] == 2_147_483_647
    end

    test "nil is dropped rather than sent as a JSON null" do
      Renderer.render(
        %{type: :text, props: %{text: "hi", max_lines: nil}, children: []},
        :ios,
        MockNIF
      )

      refute Map.has_key?(set_root_json()["props"], "max_lines")
    end

    test "values outside the cross-platform integer range raise during render" do
      for bad <- [0, -1, 1.0, "1", 2_147_483_648] do
        assert_raise ArgumentError,
                     ~r/max_lines must be an integer from 1 through 2147483647/,
                     fn ->
                       Renderer.render(
                         %{type: :text, props: %{text: "hi", max_lines: bad}, children: []},
                         :ios,
                         MockNIF
                       )
                     end
      end
    end

    test "native views retain opaque props named max_lines" do
      for value <- ["auto", nil] do
        Renderer.render(
          Mob.UI.native_view(MyApp.FakeComponent, max_lines: value),
          :ios,
          MockNIF
        )

        props = set_root_json()["props"]
        assert Map.has_key?(props, "max_lines")
        assert props["max_lines"] == if(is_nil(value), do: "nil", else: value)
      end
    end
  end

  describe "arrangement (MOB-203)" do
    defp leaf(text), do: %{type: :text, props: %{text: text}, children: []}

    defp arrangement(props, children \\ [leaf("primary"), leaf("secondary")]),
      do: %{type: :arrangement, props: props, children: children}

    defp render_json(tree) do
      MockNIF.reset()
      Renderer.render(tree, :ios, MockNIF)
      set_root_json()
    end

    test "encodes the two views in order, the style defaulting to automatic and no axes" do
      json = render_json(arrangement(%{}))

      assert json["type"] == "arrangement"
      assert json["props"]["style"] == "automatic"
      refute Map.has_key?(json["props"], "axes")

      assert [%{"props" => %{"text" => "primary"}}, %{"props" => %{"text" => "secondary"}}] =
               json["children"]
    end

    test "style and axes reach native as strings, from atoms or sigil strings" do
      for {style, axes} <- [{:split, :horizontal}, {"overlay", "both"}, {:split, "vertical"}] do
        props = render_json(arrangement(%{style: style, axes: axes}))["props"]
        assert props["style"] == to_string(style)
        assert props["axes"] == to_string(axes)
      end

      tree = ~MOB"""
      <Arrangement style="split" axes="vertical">
        <Text text="a" />
        <Text text="b" />
      </Arrangement>
      """

      assert %{"style" => "split", "axes" => "vertical"} = render_json(tree)["props"]
    end

    test "a %Mob.Style{} is not taken for the arrangement style" do
      assert_raise ArgumentError, ~r/Arrangement style must be one of/, fn ->
        render_json(arrangement(%{style: %Mob.Style{props: %{padding: 4}}}))
      end
    end

    test "an unknown style or axes raises" do
      assert_raise ArgumentError,
                   ~r/style must be one of \[:automatic, :split, :overlay\], got: :row/,
                   fn ->
                     render_json(arrangement(%{style: :row}))
                   end

      assert_raise ArgumentError,
                   ~r/axes must be one of \[:horizontal, :vertical, :both\], got: "diagonal"/,
                   fn ->
                     render_json(arrangement(%{style: :split, axes: "diagonal"}))
                   end
    end

    test "axes need an explicit split or overlay style: Apple's automatic takes none" do
      for props <- [%{axes: :horizontal}, %{style: :automatic, axes: :both}] do
        assert_raise ArgumentError, ~r/axes: needs style: :split or :overlay/, fn ->
          render_json(arrangement(props))
        end
      end
    end

    test "anything but exactly two children raises" do
      for children <- [[], [leaf("only")], [leaf("a"), leaf("b"), leaf("c")]] do
        assert_raise ArgumentError, ~r/exactly two children.*got #{length(children)}/, fn ->
          render_json(arrangement(%{}, children))
        end
      end
    end

    test "an arrangement inside a Scroll or a list, at any depth, raises" do
      inner = arrangement(%{style: :split})
      column = %{type: :column, props: %{}, children: [leaf("header"), inner]}

      for {container, type} <- [
            {%{type: :scroll, props: %{}, children: [inner]}, ":scroll"},
            {%{type: :scroll, props: %{}, children: [column]}, ":scroll"},
            {%{type: :lazy_list, props: %{}, children: [column]}, ":lazy_list"},
            {%{type: :list, props: %{id: :items}, children: [inner]}, ":list"}
          ] do
        assert_raise ArgumentError, ~r/can't sit inside a #{type}/, fn ->
          render_json(container)
        end
      end
    end

    test "outside scrolling content it renders anywhere, and may hold a Scroll in a pane" do
      pane = %{type: :scroll, props: %{}, children: [leaf("rows")]}
      inner = arrangement(%{}, [pane, leaf("detail")])

      for tree <- [
            inner,
            %{type: :column, props: %{}, children: [leaf("header"), inner]},
            %{type: :box, props: %{}, children: [inner]},
            arrangement(%{}, [inner, leaf("side")])
          ] do
        assert render_json(tree)["type"] in ["arrangement", "column", "box"]
      end

      # A sibling Scroll earlier in the same Column doesn't count.
      tree = %{
        type: :column,
        props: %{},
        children: [%{type: :scroll, props: %{}, children: [leaf("x")]}, inner]
      }

      assert [_, %{"type" => "arrangement"}] = render_json(tree)["children"]
    end

    test "style and axes in a platform block are checked, and the active one wins" do
      assert render_json(arrangement(%{style: :split, ios: %{style: "overlay"}}))["props"][
               "style"
             ] ==
               "overlay"

      for props <- [
            %{ios: %{style: :bogus}},
            %{android: %{style: :bogus}},
            %{ios: %{axes: :horizontal}},
            %{style: :split, android: %{axes: :diagonal}}
          ] do
        assert_raise ArgumentError, ~r/Arrangement (style|axes)/, fn ->
          render_json(arrangement(props))
        end
      end
    end

    test "a sheet or an anchored panel inside a Scroll is presented outside it" do
      inner = arrangement(%{})
      button = %{type: :button, props: %{text: "open"}, children: []}

      for presented <- [
            %{type: :sheet, props: %{}, children: [inner]},
            %{type: :anchored, props: %{}, children: [button, inner]}
          ] do
        assert render_json(%{type: :scroll, props: %{}, children: [presented]})["type"] ==
                 "scroll"
      end

      # The anchor itself stays in the scroll's layout.
      anchored = %{type: :anchored, props: %{}, children: [inner, button]}

      assert_raise ArgumentError, ~r/can't sit inside a :scroll/, fn ->
        render_json(%{type: :scroll, props: %{}, children: [anchored]})
      end
    end

    test "taps in either view are registered for the screen that rendered them" do
      screen = self()

      tree =
        arrangement(%{style: :split}, [
          %{type: :button, props: %{text: "list", on_tap: {screen, :pick}}, children: []},
          %{type: :button, props: %{text: "detail", on_tap: {screen, :save}}, children: []}
        ])

      json = render_json(tree)

      assert [{:register_tap, [{^screen, :pick}]}, {:register_tap, [{^screen, :save}]}] =
               MockNIF.calls() |> Enum.reverse() |> Enum.filter(&(elem(&1, 0) == :register_tap))

      assert [%{"props" => %{"on_tap" => 0}}, %{"props" => %{"on_tap" => 1}}] = json["children"]
    end
  end

  describe "nil color props (MOB-526)" do
    test "a nil border_color produces no warning and no key in the native payload" do
      tree = %{
        type: :button,
        props: %{text: "Go", border_color: nil, border_width: nil},
        children: []
      }

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          Renderer.render(tree, :android, MockNIF)
        end)

      assert log == ""
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      refute Map.has_key?(:json.decode(json)["props"], "border_color")
    end

    test "every color prop drops nil with no warning, including platform overrides" do
      props = Map.new(Renderer.color_props(), &{&1, nil})

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          Renderer.render(%{type: :box, props: props, children: []}, :ios, MockNIF)
        end)

      assert log == ""
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      rendered = :json.decode(json)["props"]

      for key <- Renderer.color_props() do
        refute Map.has_key?(rendered, Atom.to_string(key)),
               "expected nil #{key} to be dropped from native payload"
      end
    end

    test "a platform block setting a color prop to nil drops it without warning" do
      tree = %{
        type: :box,
        props: %{border_color: :primary, ios: %{border_color: nil}},
        children: []
      }

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          Renderer.render(tree, :ios, MockNIF)
        end)

      assert log == ""
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      refute Map.has_key?(:json.decode(json)["props"], "border_color")
    end

    test "a box with background: nil does not get glass: true under a glass theme" do
      Mob.Theme.set(glass: true)
      on_exit(fn -> Mob.Theme.set(%Mob.Theme{}) end)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          Renderer.render(%{type: :box, props: %{background: nil}, children: []}, :ios, MockNIF)
        end)

      assert log == ""
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      props = :json.decode(json)["props"]
      refute Map.has_key?(props, "background")
      refute Map.has_key?(props, "glass")
    end

    test "a canvas draw op with color: nil produces no warning and drops color" do
      tree = %{
        type: :canvas,
        props: %{
          width: 10,
          height: 10,
          draw: [%{op: :line, x1: 0, y1: 0, x2: 1, y2: 1, color: nil}]
        },
        children: []
      }

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          Renderer.render(tree, :android, MockNIF)
        end)

      assert log == ""
      {:set_root, [json]} = Enum.find(MockNIF.calls(), fn {f, _} -> f == :set_root end)
      [op] = :json.decode(json)["props"]["draw"]
      refute Map.has_key?(op, "color")
    end
  end
end
