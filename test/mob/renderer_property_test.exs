defmodule Mob.RendererPropertyTest do
  # MOB-639. Mob.Renderer's documented invariants for the JSON it hands
  # native, over generated trees. The encoding is one-way (tokens resolve,
  # defaults are injected, handlers become tap handles), so these are its
  # invariants rather than a decode(encode(tree)) == tree round trip.
  #
  # async: false — the renderer reads the active Mob.Theme from the
  # application env, which other modules set.
  use ExUnit.Case, async: false
  use ExUnitProperties

  import Bitwise

  alias Mob.Renderer

  # Hands the JSON frame to the test process instead of native.
  defmodule WireNif do
    @moduledoc false
    def clear_taps, do: :ok
    def clear_taps(_scene), do: :ok
    def set_transition(_transition), do: :ok
    def register_tap(_target), do: 0

    def set_root(json) do
      send(self(), {:set_root, json})
      :ok
    end
  end

  defp wire(tree, platform \\ :android) do
    {:ok, :json_tree} = Renderer.render(tree, platform, WireNif)
    assert_received {:set_root, json}
    :json.decode(json)
  end

  defp text, do: string(:utf8, max_length: 24)

  defp leaf do
    one_of([
      map(text(), &%{type: :text, props: %{text: &1}, children: []}),
      constant(%{type: :spacer, props: %{}, children: []}),
      constant(%{type: :divider, props: %{}, children: []})
    ])
  end

  defp node_tree do
    tree(leaf(), fn child ->
      map({member_of([:column, :row, :box, :scroll]), list_of(child, max_length: 3)}, fn {type,
                                                                                          children} ->
        %{type: type, props: %{}, children: children}
      end)
    end)
  end

  defp shape(%{type: type, children: children}),
    do: {Atom.to_string(type), Enum.map(children, &shape/1)}

  defp wire_shape(%{"type" => type, "props" => props, "children" => children}) when is_map(props),
    do: {type, Enum.map(children, &wire_shape/1)}

  defp texts(%{type: :text, props: %{text: text}}), do: [text]
  defp texts(%{children: children}), do: Enum.flat_map(children, &texts/1)

  defp wire_texts(%{"type" => "text", "props" => %{"text" => text}}), do: [text]
  defp wire_texts(%{"children" => children}), do: Enum.flat_map(children, &wire_texts/1)

  property "every node reaches native with its type, its props and its children, in order" do
    check all tree <- node_tree(), platform <- member_of([:ios, :android]) do
      assert wire_shape(wire(tree, platform)) == shape(tree)
    end
  end

  property "strings reach native exactly as written, unicode included" do
    check all tree <- node_tree() do
      assert wire_texts(wire(tree)) == texts(tree)
    end
  end

  property "a platform block's props win on that platform and never reach the other" do
    check all shared <- integer(0..64),
              ios <- integer(0..64),
              android <- integer(0..64),
              label <- text() do
      tree = %{
        type: :column,
        props: %{
          padding: shared,
          ios: %{padding: ios, accessibility_label: label},
          android: %{padding: android}
        },
        children: []
      }

      ios_props = wire(tree, :ios)["props"]
      android_props = wire(tree, :android)["props"]

      assert ios_props["padding"] == ios
      assert ios_props["accessibility_label"] == label
      assert android_props["padding"] == android
      refute Map.has_key?(android_props, "accessibility_label")

      for props <- [ios_props, android_props],
          do: refute(Map.has_key?(props, "ios") or Map.has_key?(props, "android"))
    end
  end

  property "a numeric id reaches native as the same string on both platforms" do
    check all id <- one_of([integer(), float(), member_of([0, -1, 2_147_483_648, 10 ** 30])]) do
      tree = %{
        type: :column,
        props: %{},
        children: [%{type: :text, props: %{id: id, text: "x"}, children: []}]
      }

      [ios_child] = wire(tree, :ios)["children"]
      [android_child] = wire(tree, :android)["children"]

      assert is_binary(ios_child["props"]["id"])
      assert android_child["props"]["id"] == ios_child["props"]["id"]
    end
  end

  property "inline props win over a style's, and both over the component defaults" do
    check all inline <- one_of([constant(nil), integer(0..0xFFFFFFFF)]),
              styled <- one_of([constant(nil), integer(0..0xFFFFFFFF)]) do
      props =
        %{text: "Save"}
        |> then(&if(inline, do: Map.put(&1, :text_color, inline), else: &1))
        |> then(
          &if(styled, do: Map.put(&1, :style, %Mob.Style{props: %{text_color: styled}}), else: &1)
        )

      default =
        wire(%{type: :button, props: %{text: "Save"}, children: []})["props"]["text_color"]

      got = wire(%{type: :button, props: props, children: []})["props"]["text_color"]

      assert got == (inline || styled || default)
    end
  end

  property "the root always tells native its system bars: light_content or dark_content" do
    check all tree <- node_tree(),
              bars <-
                member_of([
                  nil,
                  :auto,
                  "auto",
                  :light_content,
                  :dark_content,
                  "light_content",
                  "dark_content"
                ]) do
      tree = if bars, do: put_in(tree, [:props, :system_bars], bars), else: tree
      resolved = wire(tree)["props"]["system_bars"]

      assert resolved in ["light_content", "dark_content"]

      if bars in [:light_content, :dark_content, "light_content", "dark_content"],
        do: assert(resolved == to_string(bars))
    end
  end

  property "any other system_bars value is an ArgumentError, not a frame" do
    check all bars <- term(),
              bars not in [
                nil,
                :auto,
                "auto",
                :light_content,
                :dark_content,
                "light_content",
                "dark_content"
              ] do
      tree = %{type: :column, props: %{system_bars: bars}, children: []}

      assert_raise ArgumentError, ~r/system_bars/, fn ->
        Renderer.render(tree, :android, WireNif)
      end

      refute_received {:set_root, _}
    end
  end

  property "a high-frequency handler's options reach native as Mob.Event.Throttle parses them" do
    check all {prop, kind, key} <-
                member_of([
                  {:on_scroll, :scroll, "scroll_config"},
                  {:on_drag, :drag, "drag_config"},
                  {:on_pinch, :pinch, "pinch_config"},
                  {:on_rotate, :rotate, "rotate_config"},
                  {:on_pointer_move, :pointer_move, "pointer_config"}
                ]),
              throttle <- integer(0..1_000),
              delta <- one_of([integer(0..50), float(min: 0.0, max: 50.0)]),
              trailing <- boolean() do
      opts = [throttle: throttle, delta: delta, trailing: trailing]
      tree = %{type: :box, props: %{prop => {self(), :moved, opts}}, children: []}
      config = Mob.Event.Throttle.parse(kind, opts)

      assert wire(tree)["props"][key] == %{
               "throttle_ms" => config.throttle_ms,
               "debounce_ms" => config.debounce_ms,
               "delta_threshold" => config.delta_threshold,
               "leading" => config.leading,
               "trailing" => config.trailing
             }
    end
  end

  # The relative luminance where white and black contrast equally:
  # (L + 0.05)² = 1.05 × 0.05.
  @crossover :math.sqrt(1.05 * 0.05) - 0.05

  # An opaque colour, the only kind the renderer asks about; most of them
  # near the crossover, where a wrong coefficient or threshold shows.
  defp argb do
    one_of([
      map({integer(0..255), integer(0..255), integer(0..255)}, fn {r, g, b} -> rgb(r, g, b) end),
      map(integer(0x70..0x7C), &rgb(&1, &1, &1)),
      near_crossover(),
      near_crossover()
    ])
  end

  defp rgb(r, g, b), do: 0xFF000000 ||| r <<< 16 ||| g <<< 8 ||| b

  # Any red and blue, with the green that puts the luminance within about
  # ±0.01 of the crossover (when one exists).
  defp near_crossover do
    map({integer(0..255), integer(0..255), float(min: -0.01, max: 0.01)}, fn {r, b, offset} ->
      green_linear = (@crossover + offset - 0.2126 * linear(r) - 0.0722 * linear(b)) / 0.7152
      rgb(r, green_linear |> max(0.0) |> min(1.0) |> encode() |> round(), b)
    end)
  end

  # sRGB encoding of a linear channel, 0..255.
  defp encode(l) when l <= 0.0031308, do: l * 12.92 * 255
  defp encode(l), do: (1.055 * l ** (1 / 2.4) - 0.055) * 255

  # WCAG 2's relative luminance, written out from the spec.
  defp luminance(argb) do
    0.2126 * linear(argb >>> 16 &&& 0xFF) + 0.7152 * linear(argb >>> 8 &&& 0xFF) +
      0.0722 * linear(argb &&& 0xFF)
  end

  defp linear(c) do
    s = c / 255
    if s <= 0.04045, do: s / 12.92, else: ((s + 0.055) / 1.055) ** 2.4
  end

  property "dark_color?/1 is true exactly when white has the higher WCAG contrast ratio than black" do
    check all argb <- argb() do
      l = luminance(argb)
      on_white = 1.05 / (l + 0.05)
      on_black = (l + 0.05) / 0.05

      # Away from the tie, where rounding may fall either way.
      if abs(on_white - on_black) > 1.0e-9,
        do: assert(Renderer.dark_color?(argb) == on_white > on_black)
    end
  end

  test "dark_color?/1 either side of the grey crossover (luminance ≈ 0.179)" do
    assert Renderer.dark_color?(0xFF757575)
    refute Renderer.dark_color?(0xFF767676)
  end

  property "dark_color?/1 never turns dark as a channel brightens" do
    check all argb <- argb(), shift <- member_of([0, 8, 16]), bump <- integer(1..255) do
      channel = argb >>> shift &&& 0xFF
      brighter = argb + ((min(channel + bump, 255) - channel) <<< shift)

      if Renderer.dark_color?(brighter), do: assert(Renderer.dark_color?(argb))
    end
  end
end
