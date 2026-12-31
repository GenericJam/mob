# Components

The `~MOB` sigil (imported automatically by `use Mob.Screen`) is the primary way to write Mob UI. It compiles to plain Elixir maps at compile time — there is no runtime overhead.

## Sigil syntax

```elixir
~MOB"""
<Column padding={16}>
  <Text text="Hello" text_size={:xl} />
  <Button text="Save" on_tap={tap} />
</Column>
"""
```

Expression attributes use `{...}` and support any Elixir expression. For `on_tap` and similar handler props, pre-compute the `{pid, tag}` tuple before the sigil to avoid nested parentheses:

```elixir
def render(assigns) do
  save_tap = {self(), :save}
  ~MOB"""
  <Column padding={16}>
    <Text text={"Count: #{assigns.count}"} text_size={:xl} />
    <Button text="Save" on_tap={save_tap} />
  </Column>
  """
end
```

Expression child slots use `{...}` and accept a single node map or a list:

```elixir
~MOB"""
<Column>
  {Enum.map(assigns.items, fn item ->
    ~MOB(<Text text={item} />)
  end)}
</Column>
"""
```

## Control flow

The sigil borrows three authoring idioms from Phoenix HEEx, so screens read the way LiveView developers expect.

### `@assigns` shorthand

Inside a `{...}` expression, `@foo` rewrites to `assigns.foo` at compile time. It works in attribute values, `{expr}` children, and the `:if`/`:for` directives below. Nested access like `@user.name` works too.

```elixir
def render(assigns) do
  ~MOB"""
  <Column padding={16}>
    <Text text={@title} text_size={:xl} />
    <Text text={"by #{@author.name}"} />
  </Column>
  """
end
```

`@title` is exactly `assigns.title` — the two forms are interchangeable, so reach for whichever reads better.

> **`@foo` only works where `assigns` is in scope** — that is, a screen's or component's `render(assigns)`. Reusable helper functions (the [function composites](#pure-elixir-composite-components) below) take **positional arguments**, and there is no `assigns` inside them, so interpolate the argument directly:
>
> ```elixir
> # Screen render — assigns is in scope:
> def render(assigns), do: ~MOB(<Text text={@title} />)
>
> # Helper — NO @; use the argument:
> def label(title), do: ~MOB(<Text text={title} />)   # not @title
> ```
>
> Reaching for `@foo` inside a helper is the most common mistake here. It raises a `CompileError` naming the fix (`{title}` instead of `@title`) rather than a cryptic "undefined variable assigns". If your `render` parameter is named something other than `assigns` (e.g. `socket`), `@foo` won't find it either — name it `assigns`.

### `:if` — conditional rendering

`:if={expr}` renders the element only when the expression is truthy. A falsy `:if` drops the element entirely (it does not render an empty placeholder):

```elixir
~MOB"""
<Column>
  <Badge text="New" :if={@unread > 0} />
  <Text text="All caught up" :if={@unread == 0} />
</Column>
"""
```

### `:for` — comprehension

`:for={x <- list}` repeats the element once per item and splices the results into the parent's children:

```elixir
~MOB"""
<Column>
  <Row :for={user <- @users}>
    <Text text={user.name} />
  </Row>
</Column>
"""
```

This is the declarative equivalent of the `{Enum.map(...)}` child slot shown above — use whichever is clearer for the case at hand.

### Combining `:for` and `:if`

When both are present on the same element, `:if` acts as a comprehension filter (matching LiveView): an element is produced only for items where the condition holds.

```elixir
# Renders a Text for 2 and 4 only
<Text text={to_string(n)} :for={n <- 1..4} :if={rem(n, 2) == 0} />
```

`:if` and `:for` each require a `{expr}` value — `:if="true"` (a string) raises a `CompileError`. Only `:if` and `:for` are recognised; any other `:`-prefixed attribute is a compile-time error.

## Map syntax

The sigil compiles to plain maps. You can also write them directly — useful when building components programmatically:

```elixir
%{
  type:     :column,
  props:    %{padding: 16},
  children: [
    %{type: :text,   props: %{text: "Hello", text_size: :xl}, children: []},
    %{type: :button, props: %{text: "Save",  on_tap: {self(), :save}}, children: []}
  ]
}
```

The two styles are fully interchangeable — you can mix them freely in the same `render/1` function.

---

`Mob.Renderer` serialises the component tree to JSON and passes it to the native side in a single NIF call. Compose (Android) and SwiftUI (iOS) handle diffing and rendering.

## Prop values

Props accept:

- **Integers and floats** — used as-is (dp on Android, pt on iOS)
- **Strings** — used as-is
- **Booleans** — used as-is
- **Color atoms** (`:primary`, `:blue_500`, etc.) — resolved via the active theme and the base palette to ARGB integers. See [Theming](theming.md).
- **Raw colors** — a 32-bit **`0xAARRGGBB` integer** (alpha first, e.g. `0xFF2196F3`), **not** a CSS `"#RRGGBB"` string and **not** alpha-last. Include the `0xFF` alpha byte or the color renders transparent. See [Theming → Raw colors](theming.md#raw-colors-are-0xaarrggbb-integers-not-css-hex-strings).
- **Spacing tokens** (`:space_xs`, `:space_sm`, `:space_md`, `:space_lg`, `:space_xl`) — scaled by `theme.space_scale` and resolved to integers.
- **Radius tokens** (`:radius_sm`, `:radius_md`, `:radius_lg`, `:radius_pill`) — resolved to integers from the active theme.
- **Text size tokens** (`:xs`, `:sm`, `:base`, `:lg`, `:xl`, `:2xl`, `:3xl`, `:4xl`, `:5xl`, `:6xl`) — scaled by `theme.type_scale` and resolved to floats. Every `text_size`/`font_size` prop, numeric or token, is also multiplied by `theme.text_scale` (the user's text-size preference, 1.0 by default; Canvas `text` ops aren't).

## Platform-specific props

Wrap props in `:ios` or `:android` to apply them only on that platform:

```elixir
props: %{
  padding: 12,
  ios: %{padding: 20}   # iOS sees 20; Android sees 12
}
```

## Layout components

### `:column`

Stacks children vertically.

| Prop | Type | Description |
|------|------|-------------|
| `padding` | number / token | Uniform padding |
| `padding_top`, `padding_bottom`, `padding_left`, `padding_right` | number / token | Per-side padding |
| `gap` | number / token | Space between children |
| `background` | color | Background color |
| `width` | positive number | Fixed width in dp/pt. Overrides `fill_width`. |
| `height` | positive number | Fixed height in dp/pt. Overrides `fill_height`. |
| `fill_width` | boolean | Stretch to fill available width (default `false`: the column is as wide as its widest child) |
| `fill_height` | boolean | Stretch to fill available height |
| `respect_fold` | boolean | Screen root only (a `:column`, `:row` or `:box`): `false` stops the root keeping its children off an active fold (iPhone Duo, an Android foldable). Default `true`; see [Reserved regions and the fold](screen_lifecycle.md#reserved-regions-and-the-fold) |

A column's children start at its leading edge. `align` is not implemented on a
column yet, on either platform.

Positive `width` and `height` win over `fill_*` on both platforms. Setting `width`
also pins a `weight`-flexed child on the parent's flex axis, so
`<Column width={90} weight={1}>` inside a Row stays 90 wide.

A column without `fill_width` hugs its content on both platforms, so its
`background` and its `on_tap` area cover only its widest child. It still spans
the parent when any child fills (a `Box`, a `Button`, a `Divider`, a `fill_width`
Row or Text), and a screen's root column always spans the screen's width. Set
`fill_width={true}` on a card or panel column that should span the width
whatever it holds. (On iOS the column directly under a `lazy: true` scroll is a
lazy stack and fills regardless.) Earlier mob releases filled every iOS column;
see the CHANGELOG entry for MOB-564 for that migration.

### `:row`

Lays out children horizontally.

| Prop | Type | Description |
|------|------|-------------|
| `padding` | number / token | Uniform padding |
| `gap` | number / token | Space between children |
| `background` | color | Background color |
| `width` | positive number | Fixed width in dp/pt. Overrides `fill_width`. |
| `height` | positive number | Fixed height in dp/pt. |
| `fill_width` | boolean | Stretch to fill available width |
| `align` | `"top"` / `"center"` / `"bottom"` | Vertical alignment of children (default `"center"`; iOS also takes `"baseline"`) |

To distribute children evenly across a row, give each child a `weight` prop (analogous to `flex: 1` in CSS):

```elixir
save_tap   = {self(), :save}
cancel_tap = {self(), :cancel}
~MOB"""
<Row fill_width={true}>
  <Button text="Cancel" on_tap={cancel_tap} weight={1} background={:surface} text_color={:on_surface} />
  <Spacer size={8} />
  <Button text="Save" on_tap={save_tap} weight={1} />
</Row>
"""
```

A weighted child expands into the parent's remaining main-axis space. The children
without a weight are measured first; what is left is divided between the weighted
children by ratio, so `weight={1}` and `weight={2}` take a third and two thirds. Both
platforms do this. They differ on an unweighted child that fills (a Box, a
`fill_width` Button): Android lets it take the leftover, leaving the weighted children
nothing, while iOS caps every unweighted child at its natural (ideal) size. To share a
row predictably, weight every child that should grow. A flexible `<Spacer />` in a row
or column that has a weighted child counts as `weight={1}`. Weight values must be
positive; a fixed `width` (in a row) or `height` (in a column) wins over `weight`.

### `:wrap`

Greedily lays out children from start to end and starts a new run when the
next child's measured native width would exceed the available width. This is
the layout to use for chips, tags, filters, and other content-sized items:

```elixir
~MOB"""
<Wrap spacing={:space_sm} run_spacing={:space_sm} fill_width={true}>
  <Box :for={tag <- @tags} fill_width={false} padding={:space_sm} corner_radius={:radius_lg}>
    <Text text={tag} />
  </Box>
</Wrap>
"""
```

| Prop | Type | Description |
|------|------|-------------|
| `spacing` | number / token | Horizontal space between children |
| `run_spacing` | number / token | Vertical space between runs |
| `padding` | number / token | Uniform padding |
| `background` | color | Background color |
| `fill_width` | boolean | Stretch the wrap container to the available width |

Children with `fill_width: true` occupy a complete run. `weight` is not
supported inside a wrap; it remains a row/column main-axis concept.

### `:box`

A single-child container. Use it to add background, padding, or corner radius to a child:

```elixir
~MOB"""
<Box background={:surface} padding={:space_md} corner_radius={:radius_md}>
  <Text text="Card content" />
</Box>
"""
```

| Prop | Type | Description |
|------|------|-------------|
| `padding` | number / token | Uniform padding |
| `background` | color | Background color |
| `corner_radius` | number / token | Corner radius |
| `fill_width` | boolean | Stretch to fill available width (default `true`; `false` hugs the content) |
| `accessibility_label` | string | Makes the box one screen-reader element with this name |
| `accessibility_role` | `"button"` | Announce the box as a button |
| `accessibility_actions` | `[{label, {pid, tag}}]` | Named actions a screen-reader user can pick from the element's actions menu (VoiceOver's actions rotor, TalkBack's actions). Choosing one delivers `{:tap, tag}`, as `on_tap` does. Makes the box one screen-reader element; without an `accessibility_label` its children's text is read as its name. Box only. |

A box's children stack on top of each other from its top-leading corner, so
a child can sit anywhere over an earlier one with `offset_x` / `offset_y`
(pt/dp from that corner; every node takes them). The canvas section below
uses this to give screen readers regions drawn on a canvas.

### `:scroll`

A scrolling container: vertical by default, or horizontal with
`axis: "horizontal"`.

| Prop | Type | Description |
|------|------|-------------|
| `axis` | `"vertical"` / `"horizontal"` | Scroll direction. Default `"vertical"`. Horizontal lays its children out as a row (`ScrollView(.horizontal)` on iOS, `Modifier.horizontalScroll` on a `Row` on Android) |
| `padding` | number / token | Padding inside the scroll area |
| `background` | color | Background color |
| `show_indicator` | boolean | `false` hides the scroll indicator on iOS; Android has no control for it |
| `lazy` | boolean | Build only the rows currently on screen. Vertical only; opt-in; see below |
| `anchor` | `"top"` / `"bottom"` | `"bottom"` opens at the end and keeps new content in view, chat-style. Default `"top"`. Vertical only; see below |

A horizontal scroll suits content wider than the screen that should keep its
shape, such as a row of cards or a wide table:

```elixir
~MOB"""
<Scroll axis="horizontal">
  <Row gap={8}>
    {cards}
  </Row>
</Scroll>
"""
```

The value may also be an atom (`axis: :horizontal`); props are encoded as JSON,
so both reach the renderer as `"horizontal"`.

For a scrolling body with a pinned footer, use
`box(width, fill_height) > column(fill_width, fill_height) > [header, scroll(weight: 1), footer]`.
This gives the weighted scroll bounded height while the footer remains in the
column's non-scrolling space.

#### `lazy: true`

By default a `:scroll` builds every child up front. With `lazy: true`, a scroll
whose direct content is a single `column` builds only what is on screen. On a
500-row screen on a Moto G Power this takes main-thread frame cost from 498.9 ms
to 115.8 ms (p50), and the worst frame from 1385.9 ms to 164.8 ms. Lazy cost is
flat in list length where eager grows, so short lists gain nothing and may be
marginally slower: this is a long-list optimisation.

It is opt-in rather than automatic because laziness has consequences beyond
speed, and all of them are silent:

* **Rows below the fold are never built**, so they never register a frame.
  `Mob.Test.element_frames/1` and `Mob.Test.tap_id/2` cannot address them.
* **`scroll_to(:bottom)` under-scrolls**, because content size reflects only
  what has been built.
* **`screenshot_tour` truncates** for the same reason.
* **Scroll position becomes index-based** rather than pixel-based.

`:lazy_list` already makes that trade explicitly, which is why it is a separate
component. Applying it silently to every `:scroll` would change harness
behaviour under apps that never asked for it.

The narrowing is deliberate: only a **vertical** scroll whose sole child is a
plain `column` qualifies. A `row` under a horizontal scroll would be lazy on the
wrong axis, and a child carrying `weight` needs its siblings measured, so both
stay eager. Anything deeper than the scroll's direct child stays eager too.

Available on both platforms from mob 0.7.39 / mob_new 0.4.31. An app that
upgrades `mob` alone gets it on iOS only.

#### `anchor: "bottom"`

For chat logs and consoles, where the newest content is at the end:

```elixir
~MOB"""
<Scroll anchor="bottom" weight={1}>
  <Column fill_width={true}>
    <Text :for={m <- @messages} id={m.id} text={m.body} />
  </Column>
</Scroll>
"""
```

On Android and on iOS 18 and later:

* The scroll **opens at the end** of its content, and again each time its
  screen is navigated to, back navigation included.
* When the content grows (a message sent or received) or the viewport shrinks
  (something below it appears) while the view is at the end, or within
  32 pt/dp of it, it **moves to the new end**. The jump is not animated.
* When the user has scrolled further up to read, growth **leaves them where they
  are**. Scrolling back to the end resumes following.
* Content shorter than the viewport stays top-aligned.

On iOS 17 the scroll opens at the end, and what happens as content grows is
SwiftUI's own `defaultScrollAnchor(.bottom)` handling: there is no
scroll-geometry observer before iOS 18, so the 32 pt rule and the
leave-them-where-they-are guarantee do not apply. Content shorter than the
viewport sits at the bottom there.

Vertical scrolls only: `axis: "horizontal"` and `lazy: true` ignore it. Give
rows a stable `:id` so appending a row doesn't rebuild the others.

Android renders this from the generated `MobBridge.kt`, so it needs a project
generated by a mob_new with the matching template; an app that upgrades `mob`
alone gets it on iOS only.

### `:spacer`

Inserts fixed space in a row or column, or fills available space when no `size` is given.

| Prop | Type | Description |
|------|------|-------------|
| `size` | number | Fixed size in dp/pt. Omit to fill remaining space. |

```elixir
# Fixed gap:
~MOB(<Spacer size={16} />)

# Push children to opposite ends of a row:
~MOB"""
<Row>
  <Text text="Left" />
  <Spacer />
  <Text text="Right" />
</Row>
"""
```

### `:arrangement`

Two views, a primary and a secondary, that adapt to the space they get and
to a fold (iPhone Duo, an Android foldable): the list and the detail of a list/detail screen. It
takes exactly two children, the primary and then the secondary, and fills
the space its parent offers. Taps in either child reach the screen, like taps
anywhere else.

| Prop | Type | Description |
|------|------|-------------|
| `style` | `:automatic` / `:split` / `:overlay` | Default `:automatic`, Apple's default, which behaves as `:split`. `:overlay` layers the primary over the secondary |
| `axes` | `:horizontal` / `:vertical` / `:both` | The directions a split may use. Only with `style: :split` or `:overlay`; default `:both` |

```elixir
~MOB"""
<Arrangement style={:split}>
  <Column id="list" fill_width={true}>{rows}</Column>
  <Column id="detail" fill_width={true}>{detail}</Column>
</Arrangement>
"""
```

On iOS 27.1 and later it is Apple's `ArrangementView`. On older iOS and on
Android, mob lays it out by the rule Apple's view follows when there is no
fold (observed on the iOS 27.3 simulator). A split's direction comes from the
window's size class (`assigns.size_class`), and only a `{:regular, :regular}`
window looks at the arrangement's own shape:

| Size class | Split |
|---|---|
| `{:regular, :regular}` | side by side when the arrangement is wider than it is tall, stacked otherwise (a square stacks) |
| `{:regular, :compact}` | side by side |
| `{:compact, :regular}` | stacked, however wide the arrangement is |
| `{:compact, :compact}` | the primary view only |

Each view gets half, with its content at the half's top leading corner.

**At an active fold** (a half-open Duo or Android foldable) the fold decides
instead, as Apple's view does: `:split` puts the primary before the fold and
the secondary after it, `:overlay` the secondary before and the primary
after, each in the room on its side of the fold's `frame` (side by side
under a vertical fold, stacked under a horizontal one). An `axes` that rules
out that direction shows the primary only. "Before" follows the layout
direction (right of a vertical fold right to left). On iOS 27.1 Apple's view
does this; on Android, mob's `MobArrangement.kt`. Before iOS 27.1 there is no
fold to split at.

Two cases show **the primary view only**, which surprises people:

- An iPhone in landscape (`{:compact, :compact}`), and a closed Duo in
  landscape.
- An `axes` that rules out the direction the table picks: `axes: :horizontal`
  on a portrait phone, or `axes: :vertical` on a wide `{:regular, :regular}`
  window. The arrangement doesn't fall back to the other direction.

A screen that needs both views in those cases should not rely on an
`:arrangement`; lay the two out with a `:row` or `:column` keyed on
`assigns.size_class`.

An arrangement can't sit inside a `:scroll`, `:list` or `:lazy_list`, at any
depth: Apple says not to put one in scrolling content, and rendering raises.
Scroll inside a pane instead. A `:sheet`'s content or an `:anchored` panel
is presented outside the scroll, so an arrangement may sit there. As a screen's root, or a direct child of a root
`:column`, `:row` or `:box`, it is left out of the root's fold handling
(`respect_fold`), because it handles the fold itself. `Mob.UI.arrangement/3`
builds the same node; its docs and
`decisions/2026-10-01-fold-aware-layouts.md` (decision 2) have the details.

Android renders this from the generated `MobArrangement.kt`, so it needs a
project generated by a mob_new with the matching template (0.6.35 for the
split at the fold); see mob_new's changelog for copying it into an existing
app.

## Giving children a stable `:id`

Set `:id` on the children of any container and their view state follows the
child rather than the slot it happens to occupy.

```elixir
for user <- @users do
  %{type: :text_field, props: %{id: user.id, value: user.name}, children: []}
end
```

Without an `:id`, children are identified by position. Insert a row at the top
and every row below it becomes a different view to the platform, so each one
adopts the previous occupant's state: typed text, scroll offset, focus, and any
in-flight animation all shift by one. With an `:id`, they move with the row.

This is the same idea as `:key` in LiveView's `for` comprehensions, and the same
failure mode when it is missing.

### What it affects

Anything the platform owns rather than your socket:

* text a user has typed into a `:text_field` but not submitted
* which field holds focus, and the keyboard's position in it
* scroll offset inside a nested scroll
* toggle and slider positions mid-drag
* animations that are partway through

Values you render from assigns are unaffected either way, because those come
from the tree on every frame.

### Rules

* **An `:id` is opt-in.** A list without one keeps positional identity, so
  nothing changes for code that never asked.
* **Ids only need to be unique among siblings**, not app-wide.
* **A duplicate falls back to position** for the second occurrence rather than
  merging two rows.
* **An authored id and a positional key cannot collide.** They live in separate
  namespaces, so a child whose id is literally `"3"` is distinct from the child
  at position 3.
* **Numbers are coerced**, so `id: user.id` works with integer ids exactly as
  `id: "#{user.id}"` would.

### Limits worth knowing

The coercion is scoped to top-level props. An id nested inside a prop *value* —
`tabs: [%{id: 1}]` — is not coerced and falls back to positional.

Coverage differs by platform for one component. Column, row, box, both scroll
axes, the lazy list and the sheet body key children on both platforms from
mob 0.7.39 / mob_new 0.4.31. **The tab bar is iOS-only**: Compose's
`NavigationBar` still iterates tabs positionally, so reordering or inserting a
tab moves per-tab state on Android and not on iOS.

An app that upgrades `mob` without regenerating from `mob_new` gets the iOS half
only.

## Clipping what a node draws: `clip_width` / `clip_height`

Every node type takes `clip_width` and `clip_height`: the fraction of the
node's own laid-out width or height that stays visible.

| Prop | Type | Description |
|------|------|-------------|
| `clip_width` | number, `0`–`1` | Keep the leading part of the node's width: the left in a left-to-right layout, the right in a right-to-left one |
| `clip_height` | number, `0`–`1` | Keep the top part of the node's height |

The clip is applied when the node is drawn, not when it is measured. The node
keeps its full size, so its parent and siblings lay out exactly as without the
clip; only what the node draws (its background, border and children) is cut.
Absent or `1` (or more) draws everything, `0` (or less) draws nothing, and
setting both keeps the corner where the two meet.

The cut is a single line, `clip_width` of the width in from the leading edge
(or `clip_height` of the height down from the top). Everything on the kept
side of it stays, including whatever the node draws past its own bounds on
that side, and an axis you don't name is not cut at all: with `clip_width`
alone, anything the node draws above or below its bounds still shows.

On a `:sheet` the clip cuts the content inside the presented sheet, not the
sheet's own background or drag handle. The floating panel of an `:anchored` is
drawn above the screen rather than inside the node, so only its anchor is
clipped.

A half star in a rating is a filled glyph stacked over an empty one, with the
filled one (the later child of the `:box`, so drawn on top) cut to half its
width:

```elixir
~MOB"""
<Box fill_width={false}>
  <Icon name="star" text_color={:muted} />
  <Icon name="star_filled" text_color={:amber_500} clip_width={0.5} />
</Box>
"""
```

Pass the fraction in braces: `clip_width="0.5"` is a string, and both
renderers ignore a string there.

On Android this needs a project generated by mob_new 0.6.21 or later; an older
`MobBridge.kt` ignores both props.

## List components

### `:list`

A data-driven list: Mob expands it into a `:lazy_list` with one tappable row per
item. Prefer this over `:scroll` + `:column` for any list of more than ~20 items.

| Prop | Type | Description |
|------|------|-------------|
| `id` | atom | Required list identity; selections arrive as `{:select, id, index}`. |
| `items` | list | Data items. Each becomes a row: a text row by default (a string, or a map with `:label` or `:text`), or whatever the function registered with `Mob.List.put_renderer/3` returns. Children written inside the tag are ignored. |

```elixir
~MOB(<List id={:names} items={assigns.names} />)
```

The required `id` is preserved when `:list` expands to `:lazy_list`. It is the
list's canonical identity for helpers such as `Mob.Test.scroll_info/2` and
`Mob.Test.scroll_to/3`, so keep it stable across renders.

### `:lazy_list`

A virtualized list that renders rows on demand. Supports `on_end_reached` for pagination.

| Prop | Type | Description |
|------|------|-------------|
| `on_end_reached` | `{pid, tag}` | Fired when the last row appears: `{:tap, tag}` |

On iOS, `on_end_reached` fires when the final row becomes visible, and is
latched on the row count so that replacing the list's contents does not re-fire it. That
matters because children key on `:id` (see below): replacing the contents gives
every row a new identity, which without the latch reads as a fresh arrival at
the end. A search screen re-queried on each keystroke would otherwise fire one
pagination request per keystroke.

The latch releases when the count changes, which is what makes pagination work:
reach the end, load a page, the list grows, the callback re-arms. Three cases it
does **not** cover, so write the handler to be idempotent:

* a re-query whose result count differs every time still fires once per
  distinct count;
* a **windowed** list holding a rolling buffer at constant length fires once and
  then never again;
* a page load that fails or returns nothing leaves the count unchanged, so
  scrolling away and back will not retry it.

On Android there is no latch: `on_end_reached` fires each time the last row
comes into view, including after scrolling away and back.

## Content components

### `:text`

Displays a string.

| Prop | Type | Description |
|------|------|-------------|
| `text` | string | The text to display (required) |
| `text_size` | number / token | Font size |
| `text_color` | color | Text color (default `:on_surface`) |
| `font` | token / string | A named font token from `Mob.Theme`'s `fonts:` map (e.g. `:heading`), or a raw platform font name. See [Styling → Custom fonts](styling.md#custom-fonts). |
| `font_weight` | `"thin"` / `"light"` / `"regular"` / `"medium"` / `"semibold"` / `"bold"` | Font weight |
| `text_align` | `"left"` / `"center"` / `"right"` | Horizontal alignment |
| `max_lines` | integer, 1–2,147,483,647 | Maximum lines to render; overflow is truncated with an ellipsis. Omit to wrap without limit. When the Text's height is bounded (a fixed `height` on an ancestor, a `weight` share, a screen that does not scroll) and its lines do not fit, Android clips the Text at the bound and iOS draws past it. `max_lines` caps it only if that many lines fit in the bound. |

A one-line name beside an amount that must not shrink:

```elixir
~MOB"""
<Row fill_width={true}>
  <Text text={@merchant} max_lines={1} weight={1} />
  <Text text={@amount} />
</Row>
"""
```

### `:button`

A tappable button. Has sensible defaults injected by the renderer (primary background, on_primary text, medium radius, fill width).

| Prop | Type | Description |
|------|------|-------------|
| `text` | string | Button label |
| `on_tap` | `{pid, tag}` | Tap handler. Delivers `{:tap, tag}` to `handle_info/2`. |
| `background` | color | Background color (default `:primary`) |
| `text_color` | color | Label color (default `:on_primary`) |
| `text_size` | number / token | Font size (default `:base`) |
| `font_weight` | string | Font weight (default `"medium"`). iOS only: Android draws the label in Material's medium weight |
| `padding` | number / token | Padding (default `:space_md`) |
| `corner_radius` | number / token | Corner radius (default `:radius_md`) |
| `fill_width` | boolean | Fill available width (default `true`) |
| `weight` | float | Flex weight inside a `:row` or `:column` |
| `disabled` | boolean | `true` draws the button at 38% opacity and stops its taps: `on_tap` doesn't fire, screen readers announce it as dimmed, and `Mob.Test.tap/2` returns `{:error, :disabled}`. iOS needs a native rebuild; Android needs a mob_new template newer than 0.7.0 (older templates still fire the tap) |

```elixir
save_tap   = {self(), :save}
cancel_tap = {self(), :cancel}
~MOB(<Button text="Save" on_tap={save_tap} />)
~MOB(<Button text="Cancel" on_tap={cancel_tap} background={:surface} text_color={:on_surface} />)
```

### `:text_field`

An editable text input. Has defaults injected by the renderer (`surface_raised` background, `on_surface` text, `muted` placeholder, `border` color, small padding, small radius, `base` text size).

| Prop | Type | Description |
|------|------|-------------|
| `value` | string | Current text (controlled). Omit for an uncontrolled field whose local edits survive re-renders |
| `placeholder` | string | Hint text when empty |
| `on_change` | `{pid, tag}` | Fires as the user types. Delivers `{:change, tag, value}` to `handle_info/2`. |
| `on_submit` | `{pid, tag}` | Fires on the keyboard's return / IME action. Delivers `{:submit, tag}`. A multi-line field (`lines` > 1) inserts a newline instead and does not fire it, except on Android when an explicit `return_key` is set. |
| `on_focus` | `{pid, tag}` | Fires when the field gains focus. Delivers `{:focus, tag}`. |
| `on_blur` | `{pid, tag}` | Fires when the field loses focus. Delivers `{:blur, tag}`. |
| `on_compose` | `{pid, tag}` | iOS only: IME marked-text composition events. Delivers `{:compose, tag, %{phase: :began \| :updating \| :committed \| :cancelled, text: string}}` (see the [events guide](events.md#ime-composition-cjk--korean--vietnamese--accent-input)). Uses a single-line UIKit field, so `lines` is ignored. Android never sends `:compose`; its `on_change` fires for composing text too |
| `secure` | boolean | Password masking. On Android this also overrides `keyboard` with `KeyboardType.Password` and omits the text from saved instance state; on iOS a secure field is single-line (`lines` is ignored) |
| `keyboard` | `:default` / `:number` / `:decimal` / `:email` / `:phone` / `:url` (atom or string) | Keyboard variant (default `:default`; see the [styling guide](styling.md#input-props-text_field) for the native keyboard each maps to). Not aliased as `keyboard_type` — neither renderer reads `keyboard_type` |
| `autocapitalize` | `:none` (atom or string) | Turns off automatic capitals on any keyboard (a search field). The `:email` and `:url` keyboards never capitalize |
| `autocorrect` | boolean | `false` turns off autocorrect and its suggestions. The `:email` and `:url` keyboards never autocorrect |
| `uppercase` | boolean | Uppercases what the user types or pastes, and opens the keyboard in caps (codes, plates). `max_length` counts the uppercased text. Text still being composed by the IME is uppercased once committed. A `value` set by the screen is shown as given. Implies `autocorrect: false` |
| `return_key` | `:done` / `:next` / `:go` / `:search` / `:send` (atom or string) | Keyboard return / IME action label (default `:done`; on Android a multi-line field defaults to `ImeAction.Default`). Every value except `:next` dismisses the keyboard on submit; `:next` keeps it open (see the [styling guide](styling.md#input-props-text_field)) |
| `text_content_type` | `:one_time_code` / `:username` / `:password` / `:email_address` / `:telephone_number` (atom or string) | iOS only: `UITextContentType` autofill hint for QuickType above the keyboard (unset or any other value gives no hint). Pair `:one_time_code` with `mob_sms`'s `MobSms.OneTimeCode.arm/2` for cross-platform SMS OTP autofill. Android ignores this prop |
| `background` | color | Background color (default `:surface_raised`) |
| `text_color` | color | Input text color (default `:on_surface`) |
| `placeholder_color` | color | Placeholder color (default `:muted`) |
| `border_color` | color | Border color (default `:border`; draws only when `border_width` > 0) |
| `border_width` | number | Border width in pt/dp (default `0`). Setting `border_width` > 0 draws the border and, on Android, hides Material's default underline unless `underline: true` is set |
| `padding`, `padding_top/right/bottom/left` | number / token | Padding (default `padding: :space_sm`; per-edge props fall back to `padding`) |
| `corner_radius` | number / token | Corner radius (default `:radius_sm`) |
| `caret_color` | color | Caret colour (default: follows `text_color`, so transparent text hides the caret) |
| `text_size`, `font_weight`, `italic`, `font`, `letter_spacing` | as `:text` | Type of the typed text and the placeholder (default `text_size: :base`; `line_height` is not applied on `:text_field`) |
| `text_align` | `:left` / `:center` / `:right` (atom or string) | Alignment of the text and the placeholder (default `:left`) |
| `disabled` / `enabled` | boolean | `disabled: true` or `enabled: false` makes the field read-only and dims its text to 38% |
| `max_length` | integer | Rejects edits that would lengthen the text past this many UTF-16 units; a longer value set by the screen can still be shortened |
| `accessibility_label` | string | The screen reader's name for the field (default: the placeholder) |
| `lines` | integer | Above 1: a multi-line field this many rows tall; return inserts a newline and `on_submit` does not fire (unless an explicit `return_key` is set on Android). On iOS, `lines` is ignored when `secure: true`, `caret: "end"`, or `on_compose` is set |
| `caret` | `"end"` / `:end` | Pins the insertion point to the end of the text wherever the field is tapped (segmented code inputs; hides selection handles on Android). On iOS a pinned field (as one with `on_compose`) is single-line: `lines` is ignored with it |
| `underline` | boolean | Android only: Material's indicator line (default: on unless the field draws its own border) |
| `fill_width` | boolean | Stretch to fill available width. Android defaults to `false`; iOS always fills available width and ignores `fill_width: false` |
| `weight` | float | Flex weight inside a `:row` or `:column` |
| `width` / `height` | positive number | Android only: fixed size in dp (ignored on iOS; use `weight` or wrap in a sized container for cross-platform sizing) |

```elixir
~MOB"""
<TextField
  value={@code}
  placeholder="Verification code"
  keyboard={:number}
  return_key={:done}
  text_content_type={:one_time_code}
  on_change={{self(), :code}}
/>
"""
```

### `:image`

A picture from an `http(s)` URL or a local file path. Also `Mob.UI.image/1`.

| Prop | Type | Description |
|------|------|-------------|
| `src` | string | `http(s)` URL or local file path |
| `content_mode` | `"fit"` / `"fill"` / `"stretch"` | How the picture meets its frame (default `"fit"`; `"fill"` crops; `"stretch"` is Android-only, iOS fits) |
| `width` / `height` | number | Fixed size in pt/dp |
| `corner_radius` | number | Rounded corners in pt/dp |
| `placeholder_color` | color | Shown until the picture loads (default system gray). iOS only |
| `grayscale` | boolean | `true`: draw the picture in shades of grey |
| `tint` | color | Multiplied over the picture, after `grayscale`: white leaves it as it is, black blackens it. Use an opaque color |
| `zoomable` | boolean | `true`: the user can zoom the picture in place (below) |
| `max_zoom` | number | Largest zoom for a zoomable image, ≥ 1 (default `4.0`) |
| `double_tap_zoom` | number | Zoom a double tap goes to (default `2.5`, clamped to `max_zoom`) |

`grayscale` and `tint` together draw the picture in shades of one color, for
example for a night mode:

```elixir
~MOB(<Image src={assigns.photo_path} grayscale={true} tint={:red_500} />)
```

Both also work on a zoomable image.

#### `zoomable: true`

For a full-screen photo viewer. The picture fits its frame, and then:

- **pinch** zooms about the pinch, from 1× up to `max_zoom`;
- **double tap** zooms to `double_tap_zoom` centred on the tapped point, and a
  second double tap goes back to 1×;
- **one finger pans** while zoomed in. At 1× a one-finger drag is left alone,
  so a zoomable image inside a `:scroll` or a pager still scrolls it.

The zoom is clipped to the image's frame and panning stops at the picture's
edges. A new `src` starts again at 1×. Everything happens natively; no event
reaches the screen, so don't also put `on_double_tap` or `on_pinch` on it.

A zoomable image fills the space it is offered, because that space is the
zoom viewport: a landscape photo on a portrait screen can be zoomed into the
whole screen, not just the letterboxed strip. An axis with no bound (the height
inside a vertical `:scroll`) follows the picture's aspect ratio. Set the
viewport with `width`/`height`, or with the space its parent gives it (a
`weight` in a column or row).

```elixir
~MOB(<Image src={assigns.photo_path} zoomable={true} max_zoom={6.0} weight={1} />)
```

Pass the flags and the numbers in braces: `zoomable="true"`, `grayscale="true"`
and `max_zoom="6"` are strings, and iOS ignores a string there.

### `:divider`

A horizontal rule that fills the width it is given, in a column or a row alike.
Default color is `:border`.

| Prop | Type | Description |
|------|------|-------------|
| `color` | color | Line color (default `:border`) |
| `thickness` | number | Line height in dp/pt (default `1`) |

### `:progress`

A horizontal progress bar (SwiftUI `ProgressView` with the linear style on iOS,
`LinearProgressIndicator` on Android). Without `value` it animates
indeterminately.

| Prop | Type | Description |
|------|------|-------------|
| `value` | number, `0.0`–`1.0` | Fraction complete. Omit for an indeterminate bar |
| `color` | color | Indicator color (default `:primary`) |

### `:toggle`

A boolean switch. Delivers `{:change, tag, value}` to `handle_info/2` where `value` is `true` or `false`.

| Prop | Type | Description |
|------|------|-------------|
| `value` | boolean | Current checked state |
| `label` | string | Label text displayed beside the toggle, which then fills the row. Android reads `label`, iOS reads `text`: set both for a label on both platforms. Without a label the toggle is just the switch, at its own width |
| `on_change` | `{pid, tag}` | Fires when toggled. Delivers `{:change, tag, bool}`. |
| `color` | color | Android only: the checked thumb's color. iOS ignores it |
| `width` | number | Fixed width in pt/dp: the label at the leading edge, the switch at the trailing one. Without a label, the switch sits at the leading edge |

```elixir
toggle_change = {self(), :notifications_toggled}
~MOB(<Toggle value={assigns.notifications_on} label="Enable notifications" text="Enable notifications" on_change={toggle_change} />)

def handle_info({:change, :notifications_toggled, enabled}, socket) do
  {:noreply, Mob.Socket.assign(socket, :notifications_on, enabled)}
end
```

### `:slider`

A continuous value input. Delivers `{:change, tag, value}` to `handle_info/2` where `value` is a float.

| Prop | Type | Description |
|------|------|-------------|
| `value` | float | Current value |
| `min` | float | Minimum value (default `0.0`) |
| `max` | float | Maximum value (default `1.0`) |
| `on_change` | `{pid, tag}` | Fires as the user drags. Delivers `{:change, tag, float}`. |
| `color` | color | Track and thumb color |

```elixir
volume_change = {self(), :volume_changed}
~MOB(<Slider value={assigns.volume} min={0.0} max={1.0} on_change={volume_change} />)

def handle_info({:change, :volume_changed, value}, socket) do
  {:noreply, Mob.Socket.assign(socket, :volume, value)}
end
```

### `:canvas`

A declarative 2D drawing surface (SwiftUI `Canvas` on iOS, Compose `Canvas` on Android). Build the op list with `Mob.Canvas` helpers. Coordinates are canvas-local in pt/dp, top-left origin.

| Prop | Type | Description |
|------|------|-------------|
| `width` | number | Canvas width in pt/dp |
| `height` | number | Canvas height in pt/dp |
| `draw` | list | Draw ops (`Mob.Canvas.line/5`, `circle/4`, …) |
| `on_tap` | `{pid, tag}` | A tap anywhere on the canvas delivers `{:tap, tag}`. |
| `on_drag` | `{pid, tag}` / `{pid, tag, throttle_opts}` | Finger drag. Delivers `{:drag, tag, payload}` with canvas-local `x`/`y` (see the [Events guide](events.md)). On iOS a stationary tap also fires a zero-length drag; on Android a drag starts only past touch slop. |

```elixir
import Mob.Canvas

board_tap = {self(), :board}
ops = [circle(60, 60, 50, color: :primary, width: 4)]
~MOB(<Canvas width={120} height={120} draw={ops} on_tap={board_tap} />)

def handle_info({:tap, :board}, socket), do: {:noreply, socket}
```

**Screen readers and regions on a canvas.** A canvas is one accessibility
element: VoiceOver and TalkBack can't reach a handle or marker drawn on it.
Put the canvas in a `:box` and lay an empty, labelled box over each region
you want reachable, at the region's spot with `offset_x` / `offset_y`. Give
it `accessibility_actions` for what a finger would do there. A box without
`on_tap` takes no touches, so the canvas still gets the drag:

```elixir
grip_boxes =
  for {grip, {x, y}} <- grips do
    %{
      type: :box,
      props: %{
        width: 44, height: 44, fill_width: false,
        offset_x: x - 22, offset_y: y - 22,
        accessibility_label: label(grip),
        accessibility_actions:
          for dir <- [:left, :right, :up, :down],
              do: {"Move #{dir}", {self(), {:nudge, grip, dir}}}
      },
      children: []
    }
  end

%{type: :box, props: %{width: w, height: h, fill_width: false},
  children: [%{type: :canvas, props: %{width: w, height: h, draw: ops, on_touch: drag}, children: []} | grip_boxes]}

def handle_info({:tap, {:nudge, grip, dir}}, socket), do: ...
```

## Overlay components

### `:sheet`

A native modal bottom sheet (iOS `.sheet`, Android Material 3
`ModalBottomSheet`) that composes ordinary Mob nodes as its content. Build one
with `Mob.UI.sheet/2` or the `<Sheet>` tag.

There is no `presented` boolean: **presence in the render tree is
presentation**. Rendering the sheet node presents it, a re-render that still
includes it updates its content in place, and removing it from the tree
dismisses it. So sheet visibility is an ordinary assign plus `:if`:

```elixir
def render(assigns) do
  dismiss = {self(), :sheet_dismissed}
  ~MOB"""
  <Column padding={:space_md}>
    <Text text="Main content" />
    <Sheet detents={[:medium, :large]} on_dismiss={dismiss} :if={@show_sheet}>
      <Text text="Hello from the sheet" padding={:space_md} />
    </Sheet>
  </Column>
  """
end

def handle_info({:dismiss, :sheet_dismissed}, socket) do
  # The user swiped the sheet down — mirror that in your state, or the next
  # render will present it again.
  {:noreply, Mob.Socket.assign(socket, :show_sheet, false)}
end
```

A sheet's `:id` is its identity. A re-render with the same `:id` keeps the
sheet as it is: up if it is up, dismissed if the user dismissed it. A
different `:id` in the same place is a new sheet, which presents even if the
previous one was dismissed, and whose `on_dismiss` is its own: replacing a
sheet that is still open does not deliver the old sheet's `on_dismiss`.
Without an `:id`, the sheet's identity is its position in the tree. `1` and
`"1"` are the same id, because `Mob.Renderer` stringifies a numeric `:id`
before either platform sees it.

| Prop | Type | Description |
|------|------|-------------|
| `detents` | list | Stops the sheet can rest at: a subset of `[:medium, :large]`, or the exclusive content-height detent `[:content]` / `[{:content, max_height: n}]`. Default `[:medium, :large]`. Invalid detents raise, both in `Mob.UI.sheet/2` and again at render time. |
| `on_dismiss` | `{pid, tag}` | Delivered as `{:dismiss, tag}` to `handle_info/2`, exactly once, when the user dismisses the sheet (swipe-down, back gesture, outside tap) |
| `background` | color | Sheet container color. Default `:surface` |
| `scrim` | color | Dimming-layer color. Applied exactly on Android; **iOS cannot set the system dimming opacity** and stays system-black |
| `corner_radius` | number / token | Top-corner radius |
| `drag_indicator_color` / `_width` / `_height` / `_rail_height` | color / numbers | Custom drag-indicator capsule. All four together, or omit all four for the platform default |
| `ios` / `android` | map | Per-platform overrides of the style props above |

A `:content` detent sizes the sheet from its content's *intrinsic* height —
it hugs short content and caps at `max_height` (and at live screen geometry).
Because a scrollable child (`scroll`, `lazy_list`) reports its full content
height, it expands inside the sheet rather than scrolling independently; use
`:medium`/`:large` when the sheet's body is itself scrollable. On iOS a
content sheet presents at `:medium` for its first frame and resizes once the
content has been measured.

See `Mob.UI.sheet/2` for the full option reference and validation rules.

### `:anchored`

A floating panel positioned relative to an in-flow anchor: the first child is
the **anchor** (a popover's trigger) and renders in place; the second child is
the **panel** and renders over the page, above every Box and Scroll between it
and the screen root, so nothing on the way up can clip it. Omit the panel to
render the anchor alone (a closed popover). The screen owns open and closed:
the panel never dismisses itself.

```elixir
close = {self(), :close_menu}

~MOB"""
<Anchored side="bottom" align="start" side_offset={4} on_tap={close}>
  <Button text="Options" on_tap={{self(), :open_menu}} />
  <Box :if={@menu_open} background={:surface} corner_radius={:radius_md} padding={:space_sm}>
    <Text text="Rename" />
  </Box>
</Anchored>
"""
```

| Prop | Type | Description |
|------|------|-------------|
| `side` | `"top"` / `"right"` / `"bottom"` / `"left"` | Which side of the anchor the panel sits on (default `"bottom"`) |
| `align` | `"start"` / `"center"` / `"end"` | Alignment along the other axis (default `"center"`) |
| `side_offset` | number | Gap between anchor and panel |
| `align_offset` | number | Nudge along the align axis; positive pushes inward on `"end"` |
| `panel_offset_x`, `panel_offset_y` | number | Raw nudge applied last (the node's own `offset_x`/`offset_y` would move the anchor) |
| `flip` | boolean | Swap to the opposite side when the requested one has no room and the other does (default `true`) |
| `clamp` | boolean | Keep the panel inside the window while the anchor is on screen (default `true`) |
| `edge_padding` | number | Distance kept from the window edges, added to the safe area (default `8`) |
| `panel_max_width`, `panel_max_height` | number | Caps on the panel (default: window minus twice `edge_padding`) |
| `on_tap` | `{pid, tag}` | A tap **outside** the panel delivers `{:tap, tag}` — the dismiss request. Without it an outside tap does nothing. |

Placement is the same arithmetic on both platforms (the web `positionPopup()`
transliterated): a main-axis flip only when both conditions hold, then a clamp
on both axes. Android renders the panel in its own window; iOS collects the
anchor's bounds with an anchor preference and draws the panel at the root.
The Mishka Chelekom popover, tooltip, menu, select and combobox ports build on
it.

## Native view components

### `:web_view`

Embeds a native web view. Communicates bidirectionally with JS via the `window.mob` bridge. Build it with `Mob.UI.webview/1` or the `<WebView>` tag. See [WebView](device_capabilities.md#webview) for the full message-passing API.

| Prop | Type | Description |
|------|------|-------------|
| `url` | string | Initial URL to load (required) |
| `allow` | string or list of strings | URL prefixes that are allowed to navigate; a string uses commas to separate prefixes. Other URLs are blocked and delivered as `{:webview, :blocked, url}`. See the note below |
| `show_url` | boolean | Show the native URL bar. iOS only |
| `title` | string | Static title label, overrides `show_url` |
| `width` | number | Fixed width in dp/pt |
| `height` | number | Fixed height in dp/pt |
| `weight` | float | Flex weight inside a `:row` or `:column` |

```elixir
~MOB"""
<WebView url="https://example.com"
         allow="https://example.com"
         show_url={true}
         weight={1} />
"""
```

> **`allow` accepts the same values from every node-building API.** A list is
> joined before it reaches either platform, while a comma-separated string is
> passed through unchanged. Omitting `allow`, passing `nil`, or passing `""`
> allows every URL. An explicit empty list means allow no URLs. List entries
> must be non-empty strings without commas, and a non-empty string cannot have
> an empty comma-separated segment. Invalid values raise `ArgumentError` at
> render time rather than dropping or broadening the restriction. For
> example, both `allow={["https://a.example", "https://b.example"]}`
> and `allow="https://a.example,https://b.example"` allow those two prefixes.
>
> iOS enforces the list on the initial load and later navigation, and uses an
> updated list after a re-render. A changed URL or policy tears down the old
> native view before a replacement loads; an identical permitted re-render
> retains its page. Generated Android apps need the regenerated `MobBridge.kt`
> and the new `MobWebViewLifecycle.kt` from mob_new 0.6.25 for those same
> guarantees. In
> apps generated before that fix, Android loads the initial `url` without an
> allow-list check, then checks later page-initiated navigation and redirects
> against the list captured at mount; changing `allow` on a re-render has no
> effect. Consequently, `allow={[]}` does not block the initial Android page in
> those apps, although it blocks subsequent navigation from that page.
>
> This is a navigation filter, not a network sandbox. iOS checks the initial
> URL and every main-frame and iframe navigation, including form submissions,
> so on iOS an embedded player in an iframe needs its origin or prefix in
> `allow` too, e.g. `"https://www.youtube-nocookie.com/embed/"`.
> Android checks the initial URL and the main-frame navigations Android
> WebView reports to its client: links, script navigation, and redirects. It
> does not report POST form submissions or HTTP(S) iframe navigations, so on
> Android an allowed page can still submit a form to, or frame, an unlisted
> URL. Images, scripts, API calls, and other subresources fetched by an allowed
> document are never filtered on either platform.
>
> **Media can play inline.** On iOS a `<video playsinline>` plays inside the
> web view where the page lays it out (as on Android) rather than jumping to
> fullscreen; on iPhone a `<video>` without `playsinline`, or a YouTube embed
> without `playsinline=1` in its URL, still goes fullscreen. Media starts only
> after a user gesture. Needs a native rebuild.
>
> **Only the main frame's page can message the screen.** `window.mob.send`
> exists only in the main frame, and on both platforms a message an iframe
> posts to the native bridge directly (`window.webkit.messageHandlers.mob` on
> iOS, `MobNative` on Android) is dropped and logged, whatever the iframe's
> origin, even one `allow` lists. A cross-origin ad or embedded player can't
> send `{:webview, :message, _}`. A same-origin iframe (including
> `about:blank` and `srcdoc` frames the page creates) can still reach the
> page's bridge through `parent`, as it can script the page; put untrusted
> content in `<iframe sandbox="allow-scripts">` (without `allow-same-origin`)
> or on another origin. On Android a main-frame page reached by a form POST
> (which the navigation filter doesn't see) can message only if its origin is
> one an `allow` prefix covers: the check is per origin, not per URL. With
> `allow` set, a `file:` or `content:` page can't message the screen (its
> origin is opaque); serve local content over `https://` with
> `WebViewAssetLoader`. Origins are compared in canonical form, so write
> `allow` prefixes with a lowercase
> scheme and host, no default port and a punycode host; otherwise the page
> loads but can't message the screen. Generated Android apps need the
> `MobBridge.kt`, `MobWebViewLifecycle.kt` and `build.gradle` changes from
> mob_new 0.6.33 for this; in older ones any frame can message the screen.

### `:camera_preview`

Displays a live camera feed inline. The `<CameraPreview>` node itself ships in core, but the preview session is driven by `MobCamera` (the `mob_camera` plugin — add the dep + activate in `mob.exs`; see the [Plugins guide](plugins.md)). Call `MobCamera.start_preview/2` before rendering and `MobCamera.stop_preview/1` in `terminate/2`. No OS permission dialog is shown for preview alone.

| Prop | Type | Description |
|------|------|-------------|
| `facing` | `:back` / `:front` | Camera to use |
| `weight` | float | Flex weight inside a `:row` or `:column` |
| `width` | number | Fixed width in dp/pt |
| `height` | number | Fixed height in dp/pt |

```elixir
def mount(_params, _session, socket) do
  socket = MobCamera.start_preview(socket, facing: :back)
  {:ok, socket}
end

def render(assigns) do
  flip_tap = {self(), :flip}
  ~MOB"""
  <Column>
    <CameraPreview facing={:back} weight={1} />
    <Button text="Flip" on_tap={flip_tap} />
  </Column>
  """
end

def terminate(_reason, socket) do
  MobCamera.stop_preview(socket)
  :ok
end
```

<a id="pure-elixir-composite-components"></a>

## Defining your own components

You can build reusable components out of the built-in widgets with no native
code, in two forms: **function composites** (a plain function you call) and
**tag composites** (a custom `<Tag>` you register). Both are stateless, pure
Elixir, and hot-pushable. Events raised from inside either kind route to the
**screen's** `handle_info/2`, exactly like a built-in widget does.

> **Reached for `use Mob.Component`?** Easy mix-up: it's a *different* feature.
> `Mob.Component` is the behaviour for **native view components**, a stateful BEAM
> process paired with a platform-native view (declared via `Mob.UI.native_view/2`),
> whose `render/1` returns a **props map for a native factory** rather than a `~MOB`
> tree. That's an advanced, native-code path (see the [Plugins guide](plugins.md)). If
> you just want a reusable widget or custom `<Tag>` built out of the **built-in**
> components, with no native code, that's the `Mob.Composite` path below. The names are
> close; for pure-Elixir tags the one you want is **Composite**, and its module returns
> a `~MOB` tree from `expand/3`.

### Function composites

A function composite is a function that returns a render tree. You call it
through `{...}` interpolation inside the sigil. This is the lightest way to
factor out a chunk of UI you repeat.

Here is a complete screen that defines a `stat_card/3` composite and uses it.
The tap target is built in `render/1` and passed in as an argument, so the
button inside the composite delivers to this screen's `handle_info/2`:

```elixir
defmodule MyApp.DashboardScreen do
  use Mob.Screen

  @impl true
  def mount(_params, _session, socket) do
    {:ok, Mob.Socket.assign(socket, :taps, 0)}
  end

  # A function composite: returns a render tree, so it drops into the screen
  # via {...}. `on_tap` is a pre-built {pid, tag} tuple passed in by the caller.
  defp stat_card(label, value, on_tap) do
    ~MOB"""
    <Box background={:surface_raised} corner_radius={:radius_md} padding={:space_md}>
      <Column gap={4}>
        <Text text={label} text_size={:sm} text_color={:muted} />
        <Text text={to_string(value)} text_size={:2xl} text_color={:on_surface} />
        <Button text="Tap me" on_tap={on_tap} />
      </Column>
    </Box>
    """
  end

  @impl true
  def render(assigns) do
    bump = {self(), :bump}

    ~MOB"""
    <Column padding={:space_lg} gap={12}>
      <Text text="Dashboard" text_size={:xl} text_color={:on_surface} />
      {stat_card("Taps", @taps, bump)}
    </Column>
    """
  end

  @impl true
  def handle_info({:tap, :bump}, socket) do
    {:noreply, Mob.Socket.update(socket, :taps, &(&1 + 1))}
  end
end
```

Two things to notice:

- `@taps` inside `{stat_card(...)}` is `assigns.taps` (the `@` shorthand works
  in any `{...}` expression, including a composite call).
- The composite is a plain function call in `render/1`, which runs in the screen
  process, so events from the `<Button>` inside it reach this screen. Building
  the `{self(), :bump}` tuple in `render/1` and passing it in keeps the
  composite reusable and follows the pre-compute-the-tuple convention.

### Tag composites

A tag composite gives you custom tag syntax, like `<Card title="...">`. You
register an *expander* for the tag, then write the tag in any screen.

The sigil turns a PascalCase tag into a snake_case atom (`<Card>` becomes
`:card`, `<LabeledButton>` becomes `:labeled_button`), and the expander is
looked up by that atom. An expander is a function `expand(props, children, ctx)`
that returns a render tree (`~MOB` output).

**Step 1 — write the expanders.** `Card` wraps its children in a titled
surface; `LabeledButton` raises a tap event:

```elixir
defmodule MyApp.UI.Card do
  @moduledoc "`<Card title=\"...\">children</Card>` — a titled raised surface."
  import Mob.Sigil

  @spec expand(map(), [map()], map()) :: map()
  def expand(props, children, _ctx) do
    title = Map.get(props, :title, "")

    ~MOB"""
    <Column fill_width={true} background={:surface_raised} corner_radius={:radius_md} padding={:space_md}>
      <Text text={title} text_size={:lg} text_color={:on_surface} />
      <Spacer size={8} />
      {children}
    </Column>
    """
  end
end

defmodule MyApp.UI.LabeledButton do
  @moduledoc ~S(`<LabeledButton label="..." on_press="save" />` — a button with an auto-injected tap target.)
  import Mob.Sigil

  @spec expand(map(), [map()], map()) :: map()
  def expand(props, _children, _ctx) do
    label = Map.get(props, :label, "")
    # `on_press` arrives already shaped as {screen_pid, :save} (see "Event
    # ergonomics" below), so we pass it straight to the button's on_tap.
    on_press = Map.fetch!(props, :on_press)

    ~MOB"""
    <Button text={label} on_tap={on_press} />
    """
  end
end
```

`~MOB` is auto-imported inside `use Mob.Screen`, but an expander is a plain
module, so it needs `import Mob.Sigil`.

**Step 2 — register the tags.** Through a plugin manifest's `ui_components`:

```elixir
ui_components: [
  %{tag: "Card",          atom: :card,           expand: {MyApp.UI.Card, :expand}},
  %{tag: "LabeledButton", atom: :labeled_button, expand: {MyApp.UI.LabeledButton, :expand}}
]
```

…or at runtime, for a plain Hex UI kit with no manifest (call from the host's
`on_start/0`) via `Mob.Composite.register/2`:

```elixir
Mob.Composite.register(:card, {MyApp.UI.Card, :expand})
Mob.Composite.register(:labeled_button, {MyApp.UI.LabeledButton, :expand})
```

**Declare the tag in config so the sigil accepts it at compile time.**
Registration happens at *runtime* (from `on_start/0` or a plugin manifest), so
the `~MOB` macro can't see it while compiling a screen. Without a declaration
every custom tag prints a warning the first time it's compiled:

```
~MOB: <Card> is not in the Mob tag whitelist — pass-through as :card
```

That is informational, not an error — the sigil compiles `<Card>` to the atom
`:card` and defers resolution to whatever expander is registered under that atom
at render time — but under `--warnings-as-errors` it is a wall. List the tags
your app registers and the warning goes away:

```elixir
# config/config.exs
config :mob, :extra_tags, ~w(Card LabeledButton)   # PascalCase strings, [:card, ...], or [Card, ...]
```

This whitelists the tag for the sigil only. `Mob.ScreenCase.assert_renderable/2`
checks the *expanded* tree against the native whitelist, so expand composites
first (`Mob.Composite.expand/2`) or pass the type via `extra:`.

The list is read at each screen's compile time from the app's own config, so
nothing in `deps/mob` is edited. Mix does not track that read: after editing
the list, `mix compile --force` (or touching the screens) recompiles modules
that were already built. (A tag that is declared but never registered
renders nothing, which is the real "it doesn't work" symptom to look for.)

**Step 3 — use them in a screen.** Note there is no `self()` anywhere in this
markup:

```elixir
defmodule MyApp.ProfileScreen do
  use Mob.Screen

  @impl true
  def mount(_params, _session, socket) do
    {:ok, Mob.Socket.assign(socket, :status, "not saved yet")}
  end

  @impl true
  def render(assigns) do
    ~MOB"""
    <Column padding={:space_lg} gap={12}>
      <Card title="Profile">
        <Text text="Tap save to record it." text_color={:muted} />
        <Spacer size={8} />
        <LabeledButton label="Save" on_press="save" />
      </Card>
      <Card title="Status">
        <Text text={@status} text_color={:primary} />
      </Card>
    </Column>
    """
  end

  @impl true
  def handle_info({:tap, :save}, socket) do
    {:noreply, Mob.Socket.assign(socket, :status, "saved")}
  end
end
```

**The expander contract.** `expand(props, children, ctx)` returns a node map or
a list of nodes, which is re-expanded to a fixpoint so composites can build on
other composites. `ctx` carries the screen process as `ctx.screen`.

**Event ergonomics (auto-injected targets).** Any `on_*` prop you write on a
composite tag as a bare string or atom (`on_press="save"`) arrives in the
expander's `props` already shaped as `{screen_pid, :save}`. That is why
`ProfileScreen` never writes `self()`, and why the screen receives
`{:tap, :save}` in `handle_info/2`.

This auto-injection applies only to a composite tag's **own** props. A built-in
widget you place directly (a `<TextField>` or `<Button>` in a screen's own
markup, even one nested inside a composite's children) still needs an explicit
`{self(), tag}` tuple, because its props are not run through an expander. That
is why `DashboardScreen` above builds `bump = {self(), :bump}` for its plain
`<Button>`, while `ProfileScreen` can write `<LabeledButton on_press="save">`
unadorned: `LabeledButton` is a composite tag, so its `on_press` is shaped for
you.

For the full design see `Mob.Composite` and the "Pure-Elixir composite
components" section of [`MOB_PLUGINS.md`](../MOB_PLUGINS.md). The `mob_demo_kit`
plugin in `mob_plugin_demo` (`<DemoCard>` / `<DemoCombobox>`) is a worked,
device-verified example.

## Using `Mob.Style` for reusable styles

Define shared styles as module attributes and attach them via the `:style` prop. Inline props override style values:

```elixir
@card_style %Mob.Style{props: %{background: :surface, padding: :space_md, corner_radius: :radius_md}}
@title_style %Mob.Style{props: %{text_size: :xl, font_weight: "bold", text_color: :on_surface}}

def render(assigns) do
  %{type: :box, props: %{style: @card_style}, children: [
    %{type: :text, props: %{style: @title_style, text: assigns.title}, children: []},
    %{type: :text, props: %{text: assigns.body,  text_color: :muted,  text_size: :sm}, children: []}
  ]}
end
```

## Tap handler conventions

Use tagged tuples for tap handlers so you can pattern-match on the tag in `handle_info/2`. Pre-compute the tuple before the sigil to avoid nesting parentheses inside `{...}`:

```elixir
def render(assigns) do
  save_tap = {self(), :save}
  ~MOB"""
  <Button text="Save" on_tap={save_tap} />
  """
end

def handle_info({:tap, :save}, socket) do
  ...
end
```

## Event routing

**All events are delivered to the screen process via `handle_info/2`.** `self()` inside `render/1` is always the screen's GenServer pid. Event handler props such as `on_tap` and `on_change` send directly to that process, regardless of how deeply the component is nested in the tree. `Mob.List` selections are routed separately through the list's `id`.

| Handler or component | Message delivered to `handle_info/2` |
|---|---|
| `on_tap: {pid, tag}` | `{:tap, tag}` |
| `on_change: {pid, tag}` | `{:change, tag, value}` |
| `Mob.List` with `id: id` | `{:select, id, index}` |
| `on_submit: {pid, tag}` | `{:submit, tag}` |
| `on_focus: {pid, tag}` | `{:focus, tag}` |
| `on_blur: {pid, tag}` | `{:blur, tag}` |
| `on_compose: {pid, tag}` | `{:compose, tag, %{phase: ..., text: ...}}` (iOS only) |
| `on_long_press: {pid, tag}` | `{:long_press, tag}` |
| `on_press_in: {pid, tag}` | `{:press_in, tag}` |
| `on_press_out: {pid, tag}` | `{:press_out, tag}` |
| `on_touch: {pid, tag}` | `{:touch, tag, %{phase: ..., pointer_id: ..., x: ..., y: ..., width: ..., height: ..., ts: ...}}` |

### Press and release: `on_press_in` / `on_press_out`

`on_press_in` fires when a finger goes down on the node; `on_press_out` when
that finger lifts **or** its touch is cancelled (the system took the gesture,
the node left the screen). Sliding off the node, or an ancestor scrolling
under the finger, does not end the press: it lasts until the finger lifts.
On a node that declares both, every `{:press_in, tag}` is followed by exactly
one `{:press_out, tag}`, even when the screen re-renders in between, which a
press usually causes. They work on every node type, `:button` included, and
they observe without consuming: `on_tap`, `on_long_press` and an ancestor's
scrolling keep working on the same node. A quick tap delivers
`{:press_in, tag}`, `{:press_out, tag}`, then `{:tap, tag}`.

On iOS 17 the observer is a SwiftUI `DragGesture` fallback (iOS 18 added the
UIKit bridge the 18+ path uses), not yet run on an iOS 17 device: there it may
stop an enclosing ScrollView from scrolling when the drag starts on the node,
and inside a ScrollView a quick tap's `{:tap, tag}` may arrive before its
`{:press_in, tag}`. Don't rely on the order of `tap` and `press_in` there.

That is what hold-to-talk, push-to-record, "peek" previews and press-and-hold
buttons need:

```elixir
def render(assigns) do
  ~MOB"""
  <Box id="mic" padding={16} background={:primary}
       on_press_in={{self(), :mic}} on_press_out={{self(), :mic}}>
    <Text text={if @listening, do: "● listening", else: "hold to talk"} />
  </Box>
  """
end

def handle_info({:press_in, :mic}, socket),
  do: {:noreply, Mob.Socket.assign(socket, listening: true, pressed_at: System.monotonic_time(:millisecond))}

def handle_info({:press_out, :mic}, socket) do
  held = System.monotonic_time(:millisecond) - socket.assigns.pressed_at
  # A press too short to say anything: cancel instead of transcribing.
  {:noreply, Mob.Socket.assign(socket, listening: false, too_short: held < 300)}
end
```

Measure the hold on the BEAM as above: both events cross the same channel,
so the latency cancels out. Test it without a finger: `Mob.Test.hold/3`
sends the pair by tag on any platform, and on Android `Mob.Test.hold_xy/4`
(or `press_down_xy/4` … `press_up_xy/3`) holds a real touch through the
native detector. Android needs a bridge generated by `mob_new` 0.6.5 or newer.

### Per-finger touch: `on_touch`

`on_touch` reports every finger that lands on a node as its own stream, with
the position inside the node. It's what drum pads, piano keys, a mixer's
faders or any surface where several fingers act at once need:

```elixir
def render(assigns) do
  ~MOB"""
  <Row gap={8}>
    <Box :for={pad <- @pads} id={"pad_#{pad}"} weight={1} height={120}
         background={if pad in @held, do: :primary, else: :surface}
         on_touch={{self(), {:pad, pad}}} />
  </Row>
  """
end

def handle_info({:touch, {:pad, pad}, %{phase: :down, pointer_id: id, y: y, height: h}}, socket) do
  velocity = round(127 * (1 - 0.85 * y / h))
  play(pad, velocity)
  {:noreply, socket |> Mob.Socket.update(:held, &[pad | &1]) |> Mob.Socket.update(:fingers, &Map.put(&1, id, pad))}
end

def handle_info({:touch, {:pad, _pad}, %{phase: phase, pointer_id: id}}, socket)
    when phase in [:up, :cancel] do
  {pad, fingers} = Map.pop(socket.assigns.fingers, id)
  {:noreply, Mob.Socket.assign(socket, fingers: fingers, held: List.delete(socket.assigns.held, pad))}
end
```

The payload (`Mob.Event.Touch`):

| Key | |
|---|---|
| `phase` | `:down`, `:move`, `:up` or `:cancel` |
| `pointer_id` | the same from a finger's down to its up/cancel, different from every other finger down at the same time. Not necessarily small or zero-based |
| `x`, `y` | dp from the node's top-left corner |
| `width`, `height` | the node's size in dp at that moment |
| `ts` | ms from the platform's monotonic input clock; only differences mean anything |

- **A finger belongs to the node it landed on until it lifts.** Sliding onto
  another `on_touch` node sends that node nothing; the first node keeps the
  finger, and its `x`/`y` go outside `0..width`/`0..height`.
- **Fingers are independent.** Two fingers on two nodes give each node its
  own `:down` and `:up`; two fingers on one node are two pointers.
- **Every `:down` gets exactly one `:up` or `:cancel`**, however many times
  the screen re-renders in between. `:cancel` means the system took the
  finger: iOS cancelled the touch (an enclosing ScrollView started
  scrolling, a system gesture), Android delivered a cancel, or the node left
  the screen. On Android a scroll that takes over doesn't cancel the finger;
  it reports until it lifts.
- **Moves are off unless you ask.** `on_touch: {self(), :pad, moves: true}`
  sends a finger's move once at least 16 ms have passed and it has travelled
  at least 1 dp (|dx| + |dy|) since that finger's last event; tune with
  `throttle:` (ms, `0` for every move) and `delta:` (dp). `throttle:` or
  `delta:` without `moves: true` raises. `:up` always carries the final
  position.
- **The down isn't delayed** by touch slop or a double-tap wait.
- **It observes without consuming**, on any node type: `on_tap`,
  `on_long_press`, `on_press_in`/`on_press_out`, swipes and an ancestor's
  scrolling keep working on the same node. A quick tap on a node with all of
  them delivers `:down` and `press_in`, then `:up` and `press_out`, then the
  `tap`. Nested `on_touch` nodes both see a finger that lands on the inner one.

Test without a finger: `Mob.Test.touch/4` sends a touch by tag to a device,
and `Mob.ScreenCase.render_touch/4` delivers one in a host test, both shaped
exactly as native sends them. iOS needs iOS 18 or newer (on iOS 17 the prop
is ignored and logged once). Android needs the `MobBridge` from a `mob_new`
release that includes MOB-518 (after 0.6.17). Android allows 32 fingers down
on `on_touch` nodes at once.

### Handle limits

The native layer stores event handlers per committed frame:

- **4096 interactive handles per frame.** Every `on_tap`, `on_change`,
  `on_focus`, etc. in the rendered tree registers one handle. The tables grow
  on demand — they start small and are allocated to fit — so an app that uses
  a few dozen handles pays for a few dozen. Past 4096 the element still renders
  but its handler is silently unwired, and the count of unwired elements is
  logged once per frame; it does not crash the screen.

  This was 256 until MOB-133, which is low enough that an ordinary long list
  reached it: a 200-row list with three interactive elements per row left more
  than half of them inert. If you are anywhere near the current limit, prefer
  `:list` / `:lazy_list`, or `lazy: true` on a `:scroll`, so only what is on
  screen registers at all.
- **256 native component slots.** `Mob.UI.native_view/2` / `Mob.Component`
  instances each take a slot. A full pool returns
  `{:error, :component_slots_exhausted}`; the framework logs and fails just
  that one component, leaving the screen alive.

### Sub-component event isolation (planned, not yet implemented)

Per-subtree event isolation, where a render subtree owns its own `handle_info/2` so its events route to a dedicated process instead of the screen, is planned but not yet implemented. (Distinct from `Mob.Composite`, the tag-composite mechanism under "Defining your own components" above, which exists today for reusable widgets and custom tags; and from `Mob.Component`, the existing native-view behaviour.) Until then, use the `tag` field to distinguish events from different parts of the same screen:

```elixir
top_save_tap    = {self(), :top_save}
bottom_save_tap = {self(), :bottom_save}
~MOB"""
<Button text="Top Save"    on_tap={top_save_tap} />
<Button text="Bottom Save" on_tap={bottom_save_tap} />
"""
```

---

## Code formatting

`mix format` understands `~MOB` sigils through `Mob.Formatter`, a first-class
formatter plugin. Generated projects include a `.formatter.exs` that enables it
automatically:

```elixir
# .formatter.exs
[
  plugins: [Mob.Formatter],
  inputs: ["{mix,.formatter}.exs", "{config,lib,test}/**/*.{ex,exs}"]
]
```

Running `mix format` then normalises indentation, wraps long attribute lists, and
aligns expression children — in a single pass alongside all other Elixir code.

See [Tooling & Formatting](tooling.md) for the full guide and `Mob.Formatter` for
the API reference.
