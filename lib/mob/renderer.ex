defmodule Mob.Renderer do
  @moduledoc """
  Serializes a component tree to JSON and passes it to the platform NIF in
  a single call. Compose (Android) and SwiftUI (iOS) handle diffing and
  rendering internally.

  ## Node format

      %{
        type: :column,
        props: %{padding: :space_md, background: :surface},
        children: [
          %{type: :text,   props: %{text: "Hello", text_size: :xl, text_color: :on_surface}, children: []},
          %{type: :button, props: %{text: "Tap", on_tap: self()},    children: []}
        ]
      }

  ## Token resolution

  Atom values for color props, spacing props, radius props, and text sizes are
  resolved at render time through the active `Mob.Theme` and the base palette.

  **Color props** (`:background`, `:text_color`, `:border_color`, `:color`,
  `:placeholder_color`, `:caret_color`): resolved via theme semantic tokens first, then the
  base palette. E.g. `:primary` → theme's primary → `:blue_500` → `0xFF2196F3`.
  `:tint` is one on `:image` only; on any other node it passes through as given.

  **Spacing props** (`:padding`, `:padding_top`, etc., `:gap`, `:spacing`,
  `:run_spacing`): accept spacing
  tokens (`:space_xs`, `:space_sm`, `:space_md`, `:space_lg`, `:space_xl`)
  that are scaled by `theme.space_scale`.

  **Radius props** (`:corner_radius`): accept `:radius_sm`, `:radius_md`,
  `:radius_lg`, `:radius_pill` from the active theme.

  **Border** (honored on `:box` and `:text_field`): set both `:border_color`
  (a color token like `:primary` or `:border`) and `:border_width` (an
  integer pt/dp value, e.g. `1`). When width is 0 or color is unset, no
  border draws.

  **Text size props** (`:text_size`, `:font_size`): token atoms (`:xl`, `:lg`,
  etc.) are multiplied by `theme.type_scale`. Every such prop, a number or a
  token, is then multiplied by `theme.text_scale`, the user's text-size
  preference (1.0 by default, which leaves every value as written). A Canvas
  `text` op's `size` is drawing geometry and isn't scaled.

  **Font props** (`:font`): an atom (`:heading`) resolves through the active
  theme's `fonts` map to a platform-specific family name; an unresolved atom
  or a raw string passes through unchanged. When the theme declares a
  `:default` font token, any node without its own `font:` gets it injected
  automatically — see `Mob.Theme`'s "Font tokens" section.

  ## Component defaults

  When a component's props omit styling keys, the renderer injects sensible
  defaults from the active theme. Inline props win over a `%Mob.Style{}`'s
  props, and both win over the defaults. The theme's own injections (a glass
  theme's `glass: true` on a `:box` with a `background`, the `:default` font)
  see the inline and style props together.

      # Gets primary background, white text, medium radius automatically:
      %{type: :button, props: %{text: "Save", on_tap: {self(), :save}}, children: []}

  ## Style structs

  A `%Mob.Style{}` value under the `:style` key is merged under the node's own
  props, and over the component defaults, before serialisation. Inline props
  override style values.

  ## Platform blocks

  Props scoped to one platform are silently ignored on the other:

      props: %{padding: 12, ios: %{padding: 20}}
      # iOS sees padding: 20; Android sees padding: 12

  ## System bars

  The root node's `:system_bars` prop sets the status bar's content (and, on
  Android, the navigation bar's) for as long as that screen is shown:

      %{type: :column, props: %{background: 0xFF0E0F12, system_bars: :light_content}, children: [...]}

  * `:light_content` — light icons, for a dark background (a camera screen).
  * `:dark_content` — dark icons, for a light background.
  * `:auto` (or no prop) — whichever reads better against the background
    behind the bars: the root's own opaque `background` when the root is a
    `:scroll`, or a square `:column` or `:row` (both platforms paint that colour
    under the status bar), else the active theme's `:background`.

  Every frame carries the resolved value as the root's `"system_bars"` prop
  in the tree handed to native, so native never guesses. `Mob.Test.tree/1`
  and `find/2` show the screen's own render, from before this step, so they
  show only an explicit value.
  See the [theming guide](theming.html#status-and-navigation-bars).

  ## Injecting a mock NIF

      Mob.Renderer.render(tree, :android, MockNIF)
  """

  import Bitwise, only: [>>>: 2, &&&: 2]

  require Logger

  alias Mob.{Style, Theme, UI}

  @default_nif :mob_nif

  # ── Base palette ──────────────────────────────────────────────────────────
  # Raw named colors. Semantic tokens (:primary, :surface, etc.) resolve
  # through the active Mob.Theme first, then fall through to this table.

  @colors %{
    # Semantic fallbacks (used when no theme is configured or as base values)
    primary: 0xFF2196F3,
    surface: 0xFFFFFFFF,
    on_primary: 0xFFFFFFFF,
    on_surface: 0xFF212121,
    error: 0xFFF44336,
    # Basic
    white: 0xFFFFFFFF,
    black: 0xFF000000,
    transparent: 0x00000000,
    # Grays
    gray_50: 0xFFFAFAFA,
    gray_100: 0xFFF5F5F5,
    gray_200: 0xFFEEEEEE,
    gray_300: 0xFFE0E0E0,
    gray_400: 0xFFBDBDBD,
    gray_500: 0xFF9E9E9E,
    gray_600: 0xFF757575,
    gray_700: 0xFF616161,
    gray_800: 0xFF424242,
    gray_900: 0xFF212121,
    gray_950: 0xFF121212,
    # Blues
    blue_100: 0xFFBBDEFB,
    blue_300: 0xFF64B5F6,
    blue_500: 0xFF2196F3,
    blue_700: 0xFF1976D2,
    blue_900: 0xFF0D47A1,
    # Greens
    green_400: 0xFF66BB6A,
    green_500: 0xFF4CAF50,
    green_700: 0xFF388E3C,
    emerald_400: 0xFF34D399,
    emerald_500: 0xFF10B981,
    emerald_700: 0xFF047857,
    # Reds
    red_400: 0xFFEF5350,
    red_500: 0xFFF44336,
    red_700: 0xFFD32F2F,
    # Oranges / Amber
    orange_400: 0xFFFFA726,
    orange_500: 0xFFFF9800,
    amber_400: 0xFFFBBF24,
    amber_500: 0xFFF59E0B,
    amber_700: 0xFFF57C00,
    # Limes / Yellows
    lime_300: 0xFFBEF264,
    lime_400: 0xFFA3E635,
    lime_500: 0xFF84CC16,
    lime_600: 0xFF65A30D,
    yellow_400: 0xFFFACC15,
    yellow_500: 0xFFEAB308,
    # Purples / Indigo / Violet
    purple_500: 0xFF9C27B0,
    purple_700: 0xFF7B1FA2,
    indigo_500: 0xFF3F51B5,
    deep_purple_700: 0xFF512DA8,
    violet_400: 0xFFA78BFA,
    violet_500: 0xFF8B5CF6,
    violet_600: 0xFF7C3AED,
    violet_700: 0xFF6D28D9,
    # Teals / Cyans
    teal_500: 0xFF009688,
    cyan_500: 0xFF00BCD4,
    # Stone / Warm neutrals
    stone_100: 0xFFF5F5F4,
    stone_200: 0xFFE7E5E4,
    stone_400: 0xFFA8A29E,
    stone_500: 0xFF78716C,
    stone_600: 0xFF57534E,
    stone_800: 0xFF292524,
    # Warm browns
    brown_400: 0xFFA0785A,
    brown_600: 0xFF7C4A1E,
    brown_800: 0xFF3E2010,
    # Pinks / Roses
    pink_500: 0xFFE91E63,
    rose_500: 0xFFF43F5E
  }

  @text_sizes %{
    xs: 12.0,
    sm: 14.0,
    base: 16.0,
    lg: 18.0,
    xl: 20.0,
    "2xl": 24.0,
    "3xl": 30.0,
    "4xl": 36.0,
    "5xl": 48.0,
    "6xl": 60.0
  }

  # Props whose atom values are resolved as colors
  @color_props ~w(background text_color border_color color placeholder_color caret_color scrim drag_indicator_color)a
  # Props whose atom values are resolved as spacing or radius tokens
  @spacing_props ~w(padding padding_top padding_right padding_bottom padding_left gap spacing run_spacing)a
  @radius_props ~w(corner_radius)a
  # Props resolved as text sizes: atom tokens through @text_sizes × type_scale,
  # then every size (number or token) × text_scale
  @size_props ~w(text_size font_size)a
  # Props whose atom values are resolved as font tokens
  @font_props ~w(font)a

  # Native prefix checks treat a missing or empty allow string as "allow every
  # URL". A NUL cannot begin a platform URL, so wherever that check runs it
  # preserves an explicit empty list as an allow-list that matches nothing.
  @webview_allow_none <<0>>

  # ── Component defaults ────────────────────────────────────────────────────
  # Injected for missing styling props. Use semantic tokens so they inherit
  # the active theme automatically. Explicit props, and a `%Mob.Style{}`'s,
  # always win.
  #
  # `:text` and `:icon` carry `text_color: :on_surface` so an uncoloured label
  # follows `Mob.Theme`, not the platform: iOS drew it in `Color.primary` (the
  # system appearance) and Android in Compose's `LocalContentColor`, black
  # outside a Material surface — dark text on a dark theme's surfaces (MOB-567).
  # A `:sheet` carries `background: :surface`, the fill that text is readable
  # on: iOS presented a sheet with no `background` on the system material,
  # which follows the phone's appearance, and Android on Material's own
  # `surfaceContainerLow`, not the theme's.

  @component_defaults %{
    text: %{
      text_color: :on_surface
    },
    icon: %{
      text_color: :on_surface
    },
    button: %{
      background: :primary,
      text_color: :on_primary,
      padding: :space_md,
      corner_radius: :radius_md,
      text_size: :base,
      font_weight: "medium",
      fill_width: true,
      text_align: :center
    },
    text_field: %{
      background: :surface_raised,
      text_color: :on_surface,
      placeholder_color: :muted,
      border_color: :border,
      padding: :space_sm,
      corner_radius: :radius_sm,
      text_size: :base
    },
    divider: %{
      color: :border
    },
    progress: %{
      color: :primary
    },
    sheet: %{
      background: :surface
    }
  }

  # ── Public API ────────────────────────────────────────────────────────────

  @doc """
  Render a component tree for the given platform.

  Loads the active `Mob.Theme`, clears the tap registry, serialises the tree
  to JSON, and calls `set_root/1` on the NIF. Returns `{:ok, :json_tree}`.

  `transition` is an atom for the nav animation: `:push`, `:pop`, `:reset` or
  `:none`, defaulting to `:none` (instant swap).

  For a navigation that REPLACES the stack, the router passes
  `{animation, :replace}` instead. The animation half still reaches
  `set_transition/1` as a plain atom — the vocabulary native matches on stays
  closed — and the replacement half is emitted as a `"replaces_stack"` key on
  the JSON root, which tells native the outgoing screen is unreachable and its
  retained view tree can be released.

  The flag is deliberately NOT folded into the transition atom. That atom's name
  reaches Android as a raw string and `MainActivity.kt` matches
  `"push"`/`"pop"`/`"reset"` with an exact `when`, so any value outside that set
  falls through to no animation at all. An unknown JSON key is skipped by every
  parser on both platforms, so a host that does not read it keeps its behaviour.

  Callers never construct the tuple; `Mob.Socket` validates the public
  `:push | :pop | :reset` vocabulary.

  `scene` is the window scene a router bound to one renders into (MOB-245):
  the frame is built with `clear_taps/1` and carries `"scene"` on the JSON
  root, so native builds, commits and shows it in that scene's own tap set
  and view model. `nil`, the default, is the unbound path every
  single-window app takes: `clear_taps/0` and no key, which native shows in
  its default scene. See
  `decisions/2026-10-02-one-router-per-window-scene.md`.
  """
  @spec render(map(), atom(), module() | atom(), atom() | {atom(), :replace}, String.t() | nil) ::
          {:ok, :json_tree} | {:error, term()}
  def render(tree, platform, nif \\ @default_nif, transition \\ :none, scene \\ nil) do
    theme = Theme.current()

    ctx = %{
      colors: Theme.color_map(theme),
      spacing: Theme.spacing_map(theme),
      radii: Theme.radius_map(theme),
      type_scale: theme.type_scale,
      # Map.get: a theme struct built before the field existed (a hot-loaded
      # renderer over a theme already in the application env) has no key.
      text_scale: Map.get(theme, :text_scale, 1.0),
      flags: Theme.flags_map(theme),
      fonts: Theme.fonts_map(theme),
      platform: platform
    }

    # Split the animation from the stack-replacement flag. The router sends
    # `{animation, :replace}` for a navigation that replaces the stack; native
    # needs both facts and they must not be inferred from each other.
    #
    # The animation goes on the existing channel with an UNCHANGED vocabulary,
    # because `set_transition/1`'s atom name reaches Android as a raw string and
    # `MainActivity.kt` matches it exactly. The flag rides on the JSON root,
    # where an unknown key is ignored by both platforms' parsers, so an old host
    # simply keeps its current behaviour instead of losing its animation.
    {animation, replaces_stack?} =
      case transition do
        {anim, :replace} -> {anim, true}
        anim -> {anim, false}
      end

    if scene, do: nif.clear_taps(scene), else: nif.clear_taps()
    nif.set_transition(animation)

    prepared =
      Mob.RenderStats.time(:prepare_us, fn ->
        tree |> prepare(nif, platform, ctx) |> put_system_bars(ctx)
      end)

    # Root-only sidecar. `mob_node_from_dict` and Compose's `toMobNode` both
    # read named keys and ignore the rest, so this is additive on the wire:
    # a host that does not know it behaves exactly as it did.
    prepared = if replaces_stack?, do: Map.put(prepared, "replaces_stack", true), else: prepared
    prepared = if scene, do: Map.put(prepared, "scene", scene), else: prepared

    json =
      Mob.RenderStats.time(:encode_us, fn ->
        prepared |> :json.encode() |> IO.iodata_to_binary()
      end)

    Mob.RenderStats.time(:set_root_us, fn -> nif.set_root(json) end)
    Mob.RenderStats.finish(prepared, byte_size(json))
    {:ok, :json_tree}
  end

  # Every interactive prop registers through here rather than calling
  # nif.register_tap/1 directly, so the inbound path can be moved off a single
  # hard-wired screen process in one place instead of ~35. Mob.Listener.handler/1
  # returns the target unchanged when no listener is running, which is what the
  # renderer's own tests rely on. See Mob.Listener.
  defp register_handler(nif, target) do
    # Timed separately from the rest of prepare: prepare dominates the frame on
    # a dense screen, and it does two very different jobs — pure-Elixir prop and
    # theme resolution, and one register_tap NIF call per interactive node.
    # Which of the two it is decides what the fix even looks like.
    # Resolve outside the timed closure: Mob.Listener.handler/1 does a whereis
    # and a tuple allocation, which is not the NIF and is a meaningful share of
    # the sub-microsecond per-call baseline this number is compared against.
    handler = Mob.Listener.handler(target)
    Mob.RenderStats.accumulate(:register_tap_us, fn -> nif.register_tap(handler) end)
  end

  defp encode_accessibility_action({label, {pid, _tag} = target}, nif)
       when is_binary(label) and label != "" and is_pid(pid),
       do: %{"label" => label, "on_action" => register_handler(nif, target)}

  defp encode_accessibility_action(other, _nif) do
    raise ArgumentError,
          "accessibility_actions takes {label, {pid, tag}} entries with a non-empty label, " <>
            "got: #{inspect(other)}"
  end

  @doc "Return the full color palette map (token → ARGB integer)."
  @spec colors() :: %{atom() => non_neg_integer()}
  def colors, do: @colors

  @doc "Return the text-size scale map (token → float sp)."
  @spec text_sizes() :: %{atom() => float()}
  def text_sizes, do: @text_sizes

  @doc "Return the set of prop keys resolved as colors (theme token or ARGB integer)."
  @spec color_props() :: [atom()]
  def color_props, do: @color_props

  # ── System bars (MOB-604) ──────────────────────────────────────────────────

  # Root types whose `background` both platforms paint under the status bar:
  # SwiftUI's `.background(Color)` on a Scroll, or a square Column or Row, reaches
  # into the safe area (MOB-602), and MainActivity paints the same colour
  # behind the bars (mob_new's `rootBarBackground`, which must agree with
  # this). A rounded root is cut to its own frame on both.
  @bar_backed_roots ["scroll", "column", "row"]

  # Every frame states the bar appearance it wants, resolved here once, so the
  # two platforms cannot disagree and an `:auto` root follows the theme rather
  # than the phone's light/dark setting (which is what left dark icons on a
  # dark app in light mode).
  defp put_system_bars(%{"type" => type, "props" => props} = root, ctx) do
    value =
      case Map.get(props, "system_bars") do
        auto when auto in [nil, :auto, "auto"] ->
          auto_system_bars(type, props, ctx)

        explicit when explicit in [:light_content, :dark_content] ->
          Atom.to_string(explicit)

        explicit when explicit in ["light_content", "dark_content"] ->
          explicit

        other ->
          raise ArgumentError,
                "system_bars must be :light_content, :dark_content or :auto, got: #{inspect(other)}"
      end

    %{root | "props" => Map.put(props, "system_bars", value)}
  end

  defp auto_system_bars(type, props, ctx) do
    behind_bars =
      case props do
        %{"background" => argb}
        when type in @bar_backed_roots and is_integer(argb) and argb >= 0xFF000000 ->
          if type == "scroll" or square?(props),
            do: argb,
            else: resolve_color(:background, ctx.colors)

        _ ->
          resolve_color(:background, ctx.colors)
      end

    if is_integer(behind_bars) and dark_color?(behind_bars),
      do: "light_content",
      else: "dark_content"
  end

  # A Scroll never rounds (corner_radius clips only Box, Column and Row), so
  # its background always reaches under the bars; only those three check here.
  defp square?(props) do
    case Map.get(props, "corner_radius") do
      radius when is_number(radius) -> radius <= 0
      _ -> true
    end
  end

  @doc false
  # Whether white reads better than black on `argb` (WCAG contrast). The two
  # contrasts are equal at a relative luminance of about 0.179, well below the
  # 0.5 a naive midpoint would pick: mid greys take dark icons.
  @spec dark_color?(non_neg_integer()) :: boolean()
  def dark_color?(argb) do
    luminance =
      0.2126 * linear_channel(argb >>> 16 &&& 0xFF) +
        0.7152 * linear_channel(argb >>> 8 &&& 0xFF) +
        0.0722 * linear_channel(argb &&& 0xFF)

    (luminance + 0.05) * (luminance + 0.05) < 1.05 * 0.05
  end

  defp linear_channel(c) do
    s = c / 255
    if s <= 0.04045, do: s / 12.92, else: :math.pow((s + 0.055) / 1.055, 2.4)
  end

  # ── Tree preparation ──────────────────────────────────────────────────────

  defp prepare(%{type: type, props: props, children: children}, nif, platform, ctx) do
    props =
      if type == :arrangement, do: arrangement_props!(props, children, platform, ctx), else: props

    defaults = Map.get(@component_defaults, type, %{})
    with_defaults = Map.merge(defaults, merge_style(type, props))
    with_theme_flags = inject_theme_flags(type, with_defaults, ctx)
    with_font_default = inject_font_default(with_theme_flags, ctx)

    %{
      "type" => Atom.to_string(type),
      "props" => prepare_props(type, with_font_default, nif, platform, ctx),
      "children" => prepare_children(type, children, nif, platform, ctx)
    }
  end

  # A sheet's content and an anchored panel (children[1]) are presented in
  # their own host (a sheet controller, the root overlay, a Popup), not in the
  # layout of a scroll around them, so they leave its scrolling context.
  defp prepare_children(:anchored, [anchor, panel | rest], nif, platform, ctx) do
    [
      prepare(anchor, nif, platform, ctx),
      prepare(panel, nif, platform, Map.delete(ctx, :scrolling))
      | Enum.map(rest, &prepare(&1, nif, platform, ctx))
    ]
  end

  defp prepare_children(type, children, nif, platform, ctx) do
    child_ctx = child_ctx(type, ctx)
    Enum.map(children, &prepare(&1, nif, platform, child_ctx))
  end

  # Scrolling containers an `:arrangement` may not sit in, at any depth. A
  # `:list` is expanded to a `:lazy_list` before rendering; it is here for a
  # tree handed to the renderer directly.
  @scrolling_types [:scroll, :lazy_list, :list]

  defp child_ctx(type, ctx) when type in @scrolling_types, do: Map.put(ctx, :scrolling, type)
  defp child_ctx(:sheet, ctx), do: Map.delete(ctx, :scrolling)
  defp child_ctx(_type, ctx), do: ctx

  # MOB-203. Apple says not to put an arrangement inside a list or a scroll
  # view, and its views must be exactly a primary and a secondary.
  defp arrangement_props!(props, children, platform, ctx) do
    case ctx do
      %{scrolling: scroller} ->
        raise ArgumentError,
              "an Arrangement can't sit inside a #{inspect(scroller)} (at any depth): " <>
                "Apple's arrangement must not be placed in scrolling content. " <>
                "Put the Arrangement outside it and scroll inside a pane"

      _ ->
        :ok
    end

    case length(children) do
      2 ->
        # `style`/`axes` in an `:ios`/`:android` block are checked as that
        # platform sees them, and the active platform's win here, so nothing
        # unchecked reaches native.
        for block <- [:ios, :android],
            do: UI.normalize_arrangement_props!(with_block(props, block))

        props
        |> with_block(if(platform == :ios, do: :ios, else: :android))
        |> UI.normalize_arrangement_props!()

      n ->
        raise ArgumentError,
              "an Arrangement takes exactly two children, the primary and then the " <>
                "secondary, got #{n}"
    end
  end

  @arrangement_keys [:style, :axes]

  defp with_block(props, block) do
    case Map.get(props, block) do
      %{} = overrides ->
        props
        |> Map.merge(Map.take(overrides, @arrangement_keys))
        |> Map.put(block, Map.drop(overrides, @arrangement_keys))

      _ ->
        props
    end
  end

  # A `%Mob.Style{}` under `:style` merges under the node's inline props, and
  # both over the component defaults: merged after the defaults, a default
  # (`text_color: :on_surface`) would beat the style's own value. An
  # Arrangement's `:style` is its arrangement style, an atom.
  defp merge_style(:arrangement, props), do: props

  defp merge_style(_type, props) do
    case Map.pop(props, :style) do
      {%Style{props: style_props}, inline} -> Map.merge(style_props, inline)
      {nil, inline} -> inline
    end
  end

  # When the active theme has `glass: true`, mark surface-style nodes so the
  # native side can swap solid fills for a translucent material (Liquid Glass
  # on iOS 26+; ultraThinMaterial on iOS 17–25). Only iOS reads the flag
  # today; Android receives it but ignores it (Material 3 doesn't have a
  # first-class glassy surface yet).
  #
  # A node is "surface-style" if it has a `background:` set — that's what
  # the user perceives as a card / sheet. Other nodes (text, scroll, etc.)
  # pass through untouched.
  #
  # `put_new`, not `put`: the theme supplies a *default*, so an explicit
  # `glass:` on the node wins. That's the escape hatch a glass theme needs —
  # `glass: false` keeps a solid fill on the one box (a selected row, a
  # warning banner) where translucency would cost legibility.
  defp inject_theme_flags(:box, props, %{flags: %{glass: true}}) do
    if Map.get(props, :background) != nil, do: Map.put_new(props, :glass, true), else: props
  end

  defp inject_theme_flags(_type, props, _ctx), do: props

  # App-wide default font: when the active theme declares a `:default` font
  # token, any node that doesn't already carry its own `font:` prop gets it
  # stamped on here — that's what makes "set a custom font once" work
  # without repeating `font:` on every text-bearing node. Not type-restricted
  # (unlike the glass flag above) because native already treats `font` as a
  # generic pass-through prop on any node type, not just `:text`.
  #
  # Themes that never set `fonts[:default]` (the neutral base) hit the second
  # clause and this is a no-op — zero behavior change for apps that don't use
  # this feature.
  defp inject_font_default(props, %{fonts: %{default: _}} = _ctx) when is_map_key(props, :font),
    do: props

  defp inject_font_default(props, %{fonts: %{default: _}}), do: Map.put(props, :font, :default)
  defp inject_font_default(props, _ctx), do: props

  defp prepare_props(type, props, nif, platform, ctx) do
    # 1. Resolve platform blocks (:ios / :android). The style is already
    #    merged in (merge_style/1).
    ios_extras = Map.get(props, :ios, %{})
    android_extras = Map.get(props, :android, %{})
    platform_extra = if platform == :ios, do: ios_extras, else: android_extras

    final =
      props
      |> Map.delete(:ios)
      |> Map.delete(:android)
      |> Map.merge(platform_extra)

    # 2. Serialize: convert atom keys, register taps/changes, resolve tokens.
    # on_tap with a tagged tuple also emits "accessibility_id" so test tooling
    # can locate elements by tag name without relying on screen coordinates.
    final
    |> Enum.flat_map(fn
      {:on_tap, pid} when is_pid(pid) ->
        [{"on_tap", register_handler(nif, pid)}]

      {:on_tap, {pid, tag}} when is_pid(pid) and is_atom(tag) ->
        [{"on_tap", register_handler(nif, {pid, tag})}, {"accessibility_id", Atom.to_string(tag)}]

      {:on_tap, {pid, tag}} when is_pid(pid) ->
        [{"on_tap", register_handler(nif, {pid, tag})}]

      {:on_change, {pid, tag}} when is_pid(pid) ->
        [{"on_change", register_handler(nif, {pid, tag})}]

      {:on_focus, {pid, tag}} when is_pid(pid) ->
        [{"on_focus", register_handler(nif, {pid, tag})}]

      {:on_blur, {pid, tag}} when is_pid(pid) ->
        [{"on_blur", register_handler(nif, {pid, tag})}]

      {:on_submit, {pid, tag}} when is_pid(pid) ->
        [{"on_submit", register_handler(nif, {pid, tag})}]

      # Sheet dismissal — swipe-down, back gesture, or outside tap. Native
      # fires this exactly once per presentation (see ios/MobRootView.swift
      # and mob_new's generated MobSheet composable).
      {:on_dismiss, {pid, tag}} when is_pid(pid) ->
        [{"on_dismiss", register_handler(nif, {pid, tag})}]

      {:detents, detents} ->
        encoded_detents =
          detents |> UI.normalize_sheet_detents!() |> Enum.map(&encode_sheet_detent/1)

        [{"detents", encoded_detents}]

      # IME composition — fires for languages with multi-stage input (CJK,
      # Korean, Vietnamese, accent input). Phase atom is :began | :updating
      # | :committed | :cancelled. Apps that need commit-only behaviour
      # combine on_change + on_compose: ignore on_change while a composition
      # is active, replace text on :committed.
      {:on_compose, {pid, tag}} when is_pid(pid) ->
        [{"on_compose", register_handler(nif, {pid, tag})}]

      {:on_end_reached, {pid, tag}} when is_pid(pid) ->
        [{"on_end_reached", register_handler(nif, {pid, tag})}]

      {:on_tab_select, {pid, tag}} when is_pid(pid) ->
        [{"on_tab_select", register_handler(nif, {pid, tag})}]

      # Generic selection event — used by pickers, menus, segmented controls.
      # Lists use a structured tag (see Mob.List) and emit on_tap; this is for
      # widgets where "selection" is the only meaningful interaction.
      {:on_select, {pid, tag}} when is_pid(pid) ->
        [{"on_select", register_handler(nif, {pid, tag})}]

      # Named screen-reader actions (MOB-608): `[{"Move left", {pid, tag}}, …]`.
      # Each is a VoiceOver custom action / TalkBack CustomAccessibilityAction
      # on the node's element; invoking one sends `{:tap, tag}`, as on_tap does.
      {:accessibility_actions, nil} ->
        []

      {:accessibility_actions, actions} when type == :box ->
        [{"accessibility_actions", Enum.map(actions, &encode_accessibility_action(&1, nif))}]

      {:accessibility_actions, _actions} ->
        raise ArgumentError,
              "accessibility_actions is only supported on :box, got it on #{inspect(type)}"

      # ── Gestures (Batch 4) ────────────────────────────────────────────────
      # Each maps to a UIGestureRecognizer (iOS) / GestureDetector (Android).
      # The native side fires the registered handle when the gesture ends in
      # the recognized state. Per-widget opt-in — most widgets don't carry
      # gesture overhead by default.

      {:on_long_press, {pid, tag}} when is_pid(pid) ->
        [{"on_long_press", register_handler(nif, {pid, tag})}]

      {:on_double_tap, {pid, tag}} when is_pid(pid) ->
        [{"on_double_tap", register_handler(nif, {pid, tag})}]

      # Press in / out (MOB-380): finger down on the node / that finger lifted
      # or its gesture was cancelled. Observes without consuming, so on_tap,
      # long press and scrolling on the same node keep working. Native
      # snapshots press_out's routing at touch-down, so the pair survives the
      # re-render a press usually causes.
      {:on_press_in, {pid, tag}} when is_pid(pid) ->
        [{"on_press_in", register_handler(nif, {pid, tag})}]

      {:on_press_out, {pid, tag}} when is_pid(pid) ->
        [{"on_press_out", register_handler(nif, {pid, tag})}]

      # Per-pointer touch (MOB-518): `{:touch, tag, %{phase, pointer_id, x, y,
      # width, height, ts}}`. Observes without consuming, like press in/out.
      # Moves are opt-in; their per-pointer throttle travels as "touch_moves"
      # and native applies it at the C level (see Mob.Event.Touch).
      {:on_touch, {pid, tag}} when is_pid(pid) ->
        [{"on_touch", register_handler(nif, {pid, tag})}]

      {:on_touch, {pid, tag, opts}} when is_pid(pid) and is_list(opts) ->
        case Mob.Event.Touch.parse_opts(opts) do
          %{moves: false} ->
            [{"on_touch", register_handler(nif, {pid, tag})}]

          %{moves: true, throttle_ms: throttle_ms, delta: delta} ->
            [
              {"on_touch", register_handler(nif, {pid, tag})},
              {"touch_moves", %{"throttle_ms" => throttle_ms, "delta" => delta}}
            ]
        end

      {:on_swipe, {pid, tag}} when is_pid(pid) ->
        [{"on_swipe", register_handler(nif, {pid, tag})}]

      {:on_swipe_left, {pid, tag}} when is_pid(pid) ->
        [{"on_swipe_left", register_handler(nif, {pid, tag})}]

      {:on_swipe_right, {pid, tag}} when is_pid(pid) ->
        [{"on_swipe_right", register_handler(nif, {pid, tag})}]

      {:on_swipe_up, {pid, tag}} when is_pid(pid) ->
        [{"on_swipe_up", register_handler(nif, {pid, tag})}]

      {:on_swipe_down, {pid, tag}} when is_pid(pid) ->
        [{"on_swipe_down", register_handler(nif, {pid, tag})}]

      # ── Batch 5: high-frequency events ────────────────────────────────────
      # `on_scroll` is the prototype: native side throttles + delta-thresholds
      # before any enif_send. Default is 30 Hz / 1 px (see Mob.Event.Throttle).
      # Forms accepted:
      #   on_scroll: {pid, tag}                     # default throttle
      #   on_scroll: {pid, tag, throttle: 100}      # 10 Hz
      #   on_scroll: {pid, tag, debounce: 200}      # only after stillness
      #   on_scroll: {pid, tag, throttle: 0}        # raw (escape hatch)
      # The throttle config is serialised as a sibling prop "scroll_config"
      # which the native side reads alongside the registered handle.

      {:on_scroll, {pid, tag}} when is_pid(pid) ->
        [{"on_scroll", register_handler(nif, {pid, tag})}]

      {:on_scroll, {pid, tag, opts}} when is_pid(pid) and is_list(opts) ->
        cfg = Mob.Event.Throttle.parse(:scroll, opts)

        [
          {"on_scroll", register_handler(nif, {pid, tag})},
          {"scroll_config", encode_throttle(cfg)}
        ]

      {:on_drag, {pid, tag}} when is_pid(pid) ->
        [{"on_drag", register_handler(nif, {pid, tag})}]

      {:on_drag, {pid, tag, opts}} when is_pid(pid) and is_list(opts) ->
        cfg = Mob.Event.Throttle.parse(:drag, opts)
        [{"on_drag", register_handler(nif, {pid, tag})}, {"drag_config", encode_throttle(cfg)}]

      {:on_pinch, {pid, tag}} when is_pid(pid) ->
        [{"on_pinch", register_handler(nif, {pid, tag})}]

      {:on_pinch, {pid, tag, opts}} when is_pid(pid) and is_list(opts) ->
        cfg = Mob.Event.Throttle.parse(:pinch, opts)
        [{"on_pinch", register_handler(nif, {pid, tag})}, {"pinch_config", encode_throttle(cfg)}]

      {:on_rotate, {pid, tag}} when is_pid(pid) ->
        [{"on_rotate", register_handler(nif, {pid, tag})}]

      {:on_rotate, {pid, tag, opts}} when is_pid(pid) and is_list(opts) ->
        cfg = Mob.Event.Throttle.parse(:rotate, opts)

        [
          {"on_rotate", register_handler(nif, {pid, tag})},
          {"rotate_config", encode_throttle(cfg)}
        ]

      {:on_pointer_move, {pid, tag}} when is_pid(pid) ->
        [{"on_pointer_move", register_handler(nif, {pid, tag})}]

      {:on_pointer_move, {pid, tag, opts}} when is_pid(pid) and is_list(opts) ->
        cfg = Mob.Event.Throttle.parse(:pointer_move, opts)

        [
          {"on_pointer_move", register_handler(nif, {pid, tag})},
          {"pointer_config", encode_throttle(cfg)}
        ]

      # ── Batch 5 Tier 2: semantic scroll events (single-fire, no payload) ──
      {:on_scroll_began, {pid, tag}} when is_pid(pid) ->
        [{"on_scroll_began", register_handler(nif, {pid, tag})}]

      {:on_scroll_ended, {pid, tag}} when is_pid(pid) ->
        [{"on_scroll_ended", register_handler(nif, {pid, tag})}]

      {:on_scroll_settled, {pid, tag}} when is_pid(pid) ->
        [{"on_scroll_settled", register_handler(nif, {pid, tag})}]

      {:on_top_reached, {pid, tag}} when is_pid(pid) ->
        [{"on_top_reached", register_handler(nif, {pid, tag})}]

      # `on_scrolled_past` requires a threshold; native side fires once when
      # scroll y crosses the boundary (latched: re-emits only after going back
      # below and past again).
      {:on_scrolled_past, {pid, tag, threshold}} when is_pid(pid) and is_number(threshold) ->
        [
          {"on_scrolled_past", register_handler(nif, {pid, tag})},
          {"scrolled_past_threshold", threshold}
        ]

      # ── Batch 5 Tier 3: native-side scroll-driven UI primitives ───────────
      # These never round-trip to BEAM during scroll. Native side wires them
      # directly. Pass-through for the renderer; consumed by the platform
      # layer (SwiftUI .scrollPosition observer / Compose snapshotFlow).
      {:parallax, %{} = config} ->
        [{"parallax", encode_native_config(config)}]

      {:fade_on_scroll, %{} = config} ->
        [{"fade_on_scroll", encode_native_config(config)}]

      {:sticky_when_scrolled_past, %{} = config} ->
        [{"sticky_when_scrolled_past", encode_native_config(config)}]

      # Canvas draw ops — list of op maps. Each op may carry a `:color` field
      # holding a theme token (`:primary`, `:on_surface`, …) that needs the
      # same two-step resolution as top-level color props. Walk the list,
      # resolve color per op, leave everything else untouched.
      {:draw, ops} when is_list(ops) ->
        [{"draw", Enum.map(ops, &encode_canvas_op(&1, ctx))}]

      # `:id` is node identity on both platforms and they must agree on it.
      # iOS reads it as an NSString and ignores anything else, so a numeric id —
      # `id: user.id`, the most natural way to write it — keyed rows on Android
      # and fell back to positional on iOS. Coerced once here so the two cannot
      # disagree.
      #
      # Numbers ONLY. `:json.encode/1` already stringifies bare atoms (`:foo`
      # arrives as "foo"), so including atoms would change nothing for them
      # while widening `true`/`false` from a JSON boolean — which both platforms
      # correctly reject — into the real id "true", and `nil` from "nil" into "".
      # That would hand ids to nodes the author never named.
      {:id, value} when is_number(value) ->
        [{"id", to_string(value)}]

      {:allow, nil} when type == :web_view ->
        []

      {:allow, allow} when type == :web_view ->
        [{"allow", normalize_webview_allow!(allow)}]

      {key, value} when type == :arrangement and key in [:style, :axes] ->
        [{Atom.to_string(key), Atom.to_string(value)}]

      # Not in @color_props: outside :image, `tint` is a native view's or a
      # plugin component's own prop, and an atom in it need not be a colour.
      {:tint, nil} when type == :image ->
        []

      {:tint, tint} when type == :image ->
        [{"tint", resolve_color(tint, ctx.colors)}]

      {:max_lines, nil} when type == :text ->
        []

      {:max_lines, lines}
      when type == :text and is_integer(lines) and lines > 0 and lines <= 2_147_483_647 ->
        [{"max_lines", lines}]

      {:max_lines, other} when type == :text ->
        raise ArgumentError,
              "max_lines must be an integer from 1 through 2147483647, got: #{inspect(other)}"

      # A nil color prop means unset (e.g. `border_color={border}` when border
      # is nil). Drop it before token resolution so nil — an atom — neither
      # warns as an unresolved theme token nor serialises as the string "nil".
      {key, nil} when key in @color_props ->
        []

      {key, value} ->
        [{Atom.to_string(key), resolve_token(key, value, ctx)}]
    end)
    |> Map.new()
  end

  # ── Token resolution ──────────────────────────────────────────────────────

  defp normalize_webview_allow!(""), do: ""

  defp normalize_webview_allow!(allow) when is_binary(allow) do
    if allow |> String.split(",") |> Enum.any?(&(&1 == "")) do
      raise ArgumentError,
            "web_view allow string must contain non-empty comma-separated prefixes, " <>
              "got: #{inspect(allow)}"
    end

    allow
  end

  defp normalize_webview_allow!([]), do: @webview_allow_none

  defp normalize_webview_allow!(allow) when is_list(allow) do
    valid? =
      Enum.all?(allow, fn prefix ->
        is_binary(prefix) and prefix != "" and not String.contains?(prefix, ",")
      end)

    if valid? do
      Enum.join(allow, ",")
    else
      raise ArgumentError,
            "web_view allow must be a string or a list of non-empty strings without commas, " <>
              "got: #{inspect(allow)}"
    end
  end

  defp normalize_webview_allow!(allow) do
    raise ArgumentError,
          "web_view allow must be a string, a list of strings, or nil, got: #{inspect(allow)}"
  end

  # Color props — two-step: theme semantic map → base palette
  defp resolve_token(key, value, ctx) when is_atom(value) and key in @color_props do
    resolve_color(value, ctx.colors)
  end

  # Font props — theme fonts map → platform-specific name. An atom not found
  # in the map passes through unresolved (mirrors resolve_color/2's unknown-
  # atom behavior) rather than raising, since a typo'd token shouldn't crash
  # a render — it'll just look like the system font, same as an unset font.
  defp resolve_token(key, value, ctx) when is_atom(value) and key in @font_props do
    resolve_font(value, ctx.fonts, ctx.platform)
  end

  # Text size props — a token's table value × type_scale; then the user's
  # text_scale over every size. At 1.0 a number passes through untouched (an
  # integer stays an integer on the wire).
  defp resolve_token(key, value, ctx) when is_atom(value) and key in @size_props do
    case Map.get(@text_sizes, value) do
      nil -> value
      size -> size * ctx.type_scale * ctx.text_scale
    end
  end

  defp resolve_token(key, value, %{text_scale: scale})
       when is_number(value) and key in @size_props and scale != 1.0 do
    value * scale
  end

  # Spacing props — spacing tokens first, then radius tokens, then pass through
  defp resolve_token(key, value, ctx) when key in @spacing_props do
    cond do
      is_atom(value) ->
        case Map.get(ctx.spacing, value) do
          nil -> value
          v -> v
        end

      true ->
        value
    end
  end

  # Radius props — radius tokens from theme
  defp resolve_token(key, value, ctx) when is_atom(value) and key in @radius_props do
    Map.get(ctx.radii, value, value)
  end

  # A `src` of the form `plugin://<plugin>/<file>` (e.g. an Image shipped by a
  # tier-3 plugin) resolves to the absolute on-device bundle path the native
  # Image loader reads. A non-plugin src (URL, file path, theme atom) is left
  # untouched.
  defp resolve_token(:src, "plugin://" <> _ = value, _ctx) do
    case Mob.Plugins.resolve_image(value) do
      {:ok, path} -> path
      _ -> value
    end
  end

  defp resolve_token(_key, value, _ctx), do: value

  # Two-step color resolution:
  # 1. Check theme semantic map  (:primary → :blue_500)
  # 2. Check base palette        (:blue_500 → 0xFF2196F3)
  # 3. Pass through              (unknown atoms serialise as strings)
  defp resolve_color(value, theme_colors) when is_atom(value) do
    case Map.get(theme_colors, value) do
      nil ->
        case Map.fetch(@colors, value) do
          {:ok, resolved} -> resolved
          :error -> warn_unresolved_color(value)
        end

      palette_atom when is_atom(palette_atom) ->
        case Map.fetch(@colors, palette_atom) do
          {:ok, resolved} -> resolved
          :error -> warn_unresolved_color(palette_atom)
        end

      raw_int when is_integer(raw_int) ->
        raw_int
    end
  end

  defp resolve_color(value, _theme_colors), do: value

  # An atom that resolves through neither the active theme nor the base
  # palette serializes as a bare string to native, which then fails to
  # parse it as a color (silently — e.g. iOS's NSString.longLongValue on a
  # non-numeric string returns 0, an invisible fully-transparent color).
  # Logging here turns that into a loud signal instead of a silent
  # wrong-render, without changing pass-through behavior (theme tokens are
  # app-defined and open-ended, so rejecting outright would be a false
  # positive for any token this module doesn't know about).
  defp warn_unresolved_color(atom) do
    Logger.warning(
      "Mob.Renderer: color token #{inspect(atom)} did not resolve against the active " <>
        "theme or the base palette — passing it through unresolved to native, which " <>
        "will fail to parse it as a color. Likely a typo'd theme token."
    )

    atom
  end

  # Font token resolution: theme fonts map → the value for the CURRENT
  # platform only. Unlike colors (which resolve to one value used by both
  # platforms — an ARGB int), a font value carries a name per platform, so
  # this is where the split happens; native only ever sees one platform's
  # string.
  #
  # A map value missing the requested platform key falls back to whichever
  # platform key IS present, rather than to the raw token atom — a
  # differently-cased/typo'd platform key is still a usable font name,
  # while sending back the token atom's name (e.g. "heading") would silently
  # ask the OS for a font literally named "heading".
  defp resolve_font(value, theme_fonts, platform) do
    case Map.get(theme_fonts, value) do
      %{} = spec -> Map.get(spec, platform) || spec[:ios] || spec[:android]
      string when is_binary(string) -> string
      nil -> value
    end
  end

  # ── Batch 5 helpers ─────────────────────────────────────────────────────
  # Encode a Mob.Event.Throttle config for the native side. We use string
  # keys + plain numeric/boolean values so the JSON serialiser sends a flat
  # map across the NIF boundary. Native side reads these and stores per-handle.

  defp encode_throttle(%{} = cfg) do
    %{
      "throttle_ms" => cfg.throttle_ms,
      "debounce_ms" => cfg.debounce_ms,
      "delta_threshold" => cfg.delta_threshold,
      "leading" => cfg.leading,
      "trailing" => cfg.trailing
    }
  end

  # Encode a Tier-3 native-side scroll-driven config (parallax, fade_on_scroll,
  # sticky_when_scrolled_past). Atoms are stringified; nested structures
  # passed through as-is for native consumption.
  defp encode_native_config(%{} = config) do
    Map.new(config, fn
      {k, v} when is_atom(k) -> {Atom.to_string(k), encode_native_value(v)}
      {k, v} -> {k, encode_native_value(v)}
    end)
  end

  defp encode_native_value(v) when is_atom(v) and not is_boolean(v) and not is_nil(v),
    do: Atom.to_string(v)

  defp encode_native_value(v), do: v

  defp encode_sheet_detent(%{} = detent), do: encode_native_config(detent)
  defp encode_sheet_detent(detent) when is_atom(detent), do: Atom.to_string(detent)

  # Encode one Mob.Canvas op map for the wire. The `:op` atom becomes a
  # string ("line"/"circle"/...) so the native dispatch is a string switch.
  # `:color` is resolved through the same two-step theme path as top-level
  # color props. Other atom-valued enums (cap, join, anchor, weight) are
  # stringified for native consumption. Numeric/boolean/string values pass
  # through. Nested points lists in `:path` ops are already plain [x, y]
  # arrays after Mob.Canvas.path/2.
  defp encode_canvas_op(%{op: op_name} = op, ctx) do
    op
    |> Map.delete(:op)
    |> Enum.flat_map(fn
      {:color, nil} -> []
      {:color, value} -> [{"color", resolve_color(value, ctx.colors)}]
      {key, value} when is_atom(key) -> [{Atom.to_string(key), encode_canvas_value(value)}]
      {key, value} -> [{key, encode_canvas_value(value)}]
    end)
    |> Map.new()
    |> Map.put("op", Atom.to_string(op_name))
  end

  defp encode_canvas_value(v) when is_atom(v) and not is_boolean(v) and not is_nil(v),
    do: Atom.to_string(v)

  defp encode_canvas_value(v), do: v
end
