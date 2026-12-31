# Styling & Native Rendering

This page maps every Mob component and style prop to its native counterpart on iOS (SwiftUI) and Android (Jetpack Compose). Use it when you need to understand platform behaviour, look up what constraints apply, or reach for a platform-specific override.

Mob does not wrap a web renderer — you are writing directly to SwiftUI and Compose. That means native look-and-feel, native performance, and native constraints.

## Component → native widget

| Mob type | iOS (SwiftUI) | Android (Compose) |
|---|---|---|
| `:column` | `VStack(alignment: .leading, spacing: gap)`; `MobWeightedColumnLayout` when a child has a `weight` | `Column` |
| `:row` | `HStack(alignment:, spacing: gap)`; `MobWeightedRowLayout` when a child has a `weight` | `Row` |
| `:wrap` | custom measured `Layout` | `FlowRow` |
| `:box` | `ZStack(alignment: .topLeading)` | `Box(contentAlignment = Alignment.TopStart)` |
| `:scroll` | `ScrollView` (vertical or horizontal) | `Column/Row` + `.verticalScroll` / `.horizontalScroll` |
| `:text` | `Text` | `Text` |
| `:button` | `Button` with `Text` label | `Button` with `Text` content |
| `:text_field` | `TextField` (`.plain` style; the node's `background`, `border_color` and `corner_radius` draw the box), or a wrapped `UITextField` for `caret: "end"`, `on_compose` and single-line `max_length` | `TextField` (Material 3 filled style) |
| `:toggle` | `Toggle` | `Switch` inside a `Row` |
| `:slider` | `Slider` | `Slider` |
| `:divider` | a filled `Rectangle`, `thickness` tall, horizontal in a row or a column | `HorizontalDivider` |
| `:spacer` | `Spacer()`, or `Spacer().frame(width:, height:)` with a `size` | `Spacer(modifier = Modifier.size())`, or `weight(1)` without a `size` |
| `:progress` | `ProgressView` with `.progressViewStyle(.linear)` | `LinearProgressIndicator` |
| `:image` | `AsyncImage` | `AsyncImage` (Coil) |
| `:lazy_list` | `ScrollView` + `LazyVStack` | `LazyColumn` |
| `:tab_bar` | `TabView` | `Scaffold` + `NavigationBar` |
| `:video` | `AVPlayerViewController` (UIKit wrapper) | Not implemented: a black placeholder box naming the `src` (see below) |
| `:icon` | `Image(systemName:)` (SF Symbol) | `Icon` (Material icon) |
| `:canvas` | `Canvas` | `Canvas` |
| `:sheet` | `.sheet` with `presentationDetents` | `ModalBottomSheet` |
| `:anchored` | panel drawn at the root, placed from an anchor preference | `Popup` |
| `:web_view` | `WKWebView` | `android.webkit.WebView` in an `AndroidView` |
| `:camera_preview` | `AVCaptureVideoPreviewLayer` | CameraX `PreviewView` |
| `:gpu_view` | `MTKView` (Metal) | `GLSurfaceView` |
| `:native_view` | the view a plugin registered with `MobNativeViewRegistry` | the composable a plugin registered with `MobNativeViewRegistry` |

Platform docs:
- iOS SwiftUI: [developer.apple.com/documentation/swiftui/views-and-controls](https://developer.apple.com/documentation/swiftui/views-and-controls)
- Android Compose: [developer.android.com/develop/ui/compose/components](https://developer.android.com/develop/ui/compose/components)

---

## Common layout props

On Android `nodeModifier` applies these props to every node. On iOS each component applies the ones it supports; the notes say where that differs.

| Prop | iOS | Android | Notes |
|---|---|---|---|
| `background` | `.background(Color(argb))` | `Modifier.background(color)` | Drawn before padding so it fills the full area including padding space. iOS draws it only on `:column`, `:row`, `:wrap`, `:box`, `:scroll`, `:lazy_list`, `:text`, `:icon`, `:button`, `:text_field`, `:sheet` and `:anchored`, and on any node with a `weight` |
| `padding` | `.padding(EdgeInsets)` | `Modifier.padding(all =)` | Uniform on all sides |
| `padding_top/right/bottom/left` | `.padding(EdgeInsets)` | `Modifier.padding(top=, end=, bottom=, start=)` | Per-edge; falls back to `padding` for unset edges |
| `corner_radius` | `:button` and `:image`: `.clipShape(RoundedRectangle(cornerRadius:))`. `:box`, `:column` and `:row`: the shape of the background (and of a box's border), and a clip of the children. `:text_field`: the shape of the background and border. `:sheet`: `presentationCornerRadius` | `RoundedCornerShape(dp)` applied to background, border and a clip of the content | Applied after background, before children render. On a box, column or row a radius of 0 clips nothing, so children may overflow a square container. On a node with a `weight` the shape and clip follow the weighted frame. iOS applies it only on the components listed |
| `fill_width` | `.frame(maxWidth: .infinity)` | `Modifier.fillMaxWidth()` | Defaults `true` on `:button` and `:box`; `false` on others unless set (a screen's root column fills regardless). Explicit `false` makes a box hug its content. On iOS `:text_field` always fills width (ignores `fill_width: false`); Android defaults to `false`. |
| `clip_width` | `.clipShape` of the leading fraction of the frame (SwiftUI mirrors it in right-to-left) | `drawWithContent` + `clipRect` | Number `0`–`1`; draw-time only, so the node's size and its siblings' layout are unchanged. Keeps the left in LTR, the right in RTL. See [Clipping](components.md#clipping-what-a-node-draws-clip_width-clip_height) |
| `clip_height` | `.clipShape` of the top fraction of the frame | `drawWithContent` + `clipRect` | Number `0`–`1`; keeps the top part. Both set: the corner where they meet |

`wrap` greedily packs children in source order using their measured native size.
`spacing` controls horizontal item spacing and `run_spacing` controls vertical
spacing between rows; both accept numbers or theme spacing tokens. Intrinsic
children that exceed the available width are proposed that width so text can
wrap, and a child with `fill_width: true` occupies a complete run. An explicit
fixed `width` remains an overflow escape hatch. `weight` has no meaning inside
`wrap`; use it only for children of `row` or `column`.

iOS reference: [SwiftUI Layout](https://developer.apple.com/documentation/swiftui/layout-fundamentals)
Android reference: [Compose modifiers](https://developer.android.com/develop/ui/compose/modifiers)

### Ordering note

On both platforms, background is applied **before** padding so the color fills the full padded box. Corner radius clips after padding so the rounded mask covers the entire padded area. Changing this order visually by hand (e.g. via platform overrides) is unsupported and will produce inconsistent results across platforms.

---

## Typography props (`:text` and `:button`)

| Prop | iOS | Android | Values |
|---|---|---|---|
| `text_size` | `Font.system(size:)` | `fontSize =` | Number (sp/pt) or size token (`:base`, `:xl`, etc.) |
| `font_weight` | `Font.weight(_:)` | `fontWeight =` | `"bold"`, `"semibold"`, `"medium"`, `"regular"`, `"light"`, `"thin"` |
| `italic` | `.italic()` | `fontStyle = FontStyle.Italic` | Boolean |
| `text_align` | `.multilineTextAlignment()` + `.frame(alignment:)` | `textAlign =` | `"left"` / `"center"` / `"right"` (default: `"left"`) |
| `letter_spacing` | `.kerning(_:)` | `letterSpacing =` | Float (sp/pt) |
| `line_height` | `.lineSpacing(_:)` (derived as `(multiplier - 1.0) × size`) | `lineHeight =` | Float multiplier (e.g. `1.5` = 150%) |
| `font` | `Font.custom(name, size:)` | `FontFamily` loaded from assets | A `Mob.Theme` font token (`:heading`) or a raw platform-specific name string. Walks `Mob.Theme.font_fallback`, then the system font, if the resolved name can't be loaded — see "Custom fonts" below. |

On a `:text_field` both platforms apply `text_size`, `font_weight`, `italic`,
`text_align`, `letter_spacing` and `font` (to the typed text and the
placeholder), but not `line_height`.

On a `:button` the label takes fewer of these. iOS applies `text_size`,
`font_weight`, `italic` and `font`. Android applies `text_size` only: the
label keeps Material's medium weight and the default face.

iOS font reference: [Font (SwiftUI)](https://developer.apple.com/documentation/swiftui/font)
Android font reference: [Typography (Compose)](https://developer.android.com/develop/ui/compose/designsystems/custom#typography)

### line_height difference

SwiftUI's `.lineSpacing` adds *extra space between lines*, not total line height. Mob converts the multiplier to extra spacing as `(multiplier - 1.0) × font_size`, matching Compose's `lineHeight` behaviour as closely as possible. For very tight values (multiplier < 1.0) results will differ between platforms — test on both.

### Custom fonts

Drop `.ttf` / `.otf` files into `priv/fonts/` in your Mix project (or list
them in a plugin's or an activated style package's
`assets: %{fonts: [...]}`). `mix mob.deploy --native` copies them into the
correct platform directories and patches `Info.plist` for iOS.

The **recommended way to reference a font** is a named token on `Mob.Theme`,
resolved by the renderer exactly like a color token (`text_color: :primary`):

```elixir
Mob.Theme.set(
  fonts: %{
    default: Mob.Theme.font("Inter-Regular", from_file: "priv/fonts/Inter-Regular.ttf"),
    heading: Mob.Theme.font("Inter-Bold", from_file: "priv/fonts/Inter-Bold.ttf")
  }
)
```

```elixir
%{type: :text, props: %{text: "Section", font: :heading}, children: []}
%{type: :text, props: %{text: "Body copy"}, children: []}   # no font: -> :default applies automatically
```

`Mob.Theme.font/2` takes the iOS PostScript name (visible in Font Book →
⌘I — it can't be derived from the filename, since it's embedded in the
font file's own metadata) and computes the Android resource name from the
file you point it at, so the two can never drift apart. Setting
`fonts[:default]` is also what makes "one custom font, everywhere" work:
any node that doesn't specify its own `font:` picks it up automatically.

A plugin can suggest its own default the same way, without touching the
whole theme — see `default_font:` in `MOB_PLUGINS.md`.

**Escape hatch:** `font: "Some-Family"` (a raw string, not a theme token)
still works and is sent to each platform as-is — but then it's on you to
make sure that exact string is valid on both platforms; there's no
automatic normalisation for a literal string the way there is for a
`Mob.Theme.font/2`-built token.

**Generic families:** `font: "monospace"` and `"serif"` are the system
font's monospaced and serif designs on both platforms (SF Mono / New York on
iOS, Compose's `FontFamily.Monospace` / `FontFamily.Serif` on Android).
`"sans-serif"` is SF on iOS and `FontFamily.SansSerif` on Android;
`"rounded"` is SF Rounded on iOS, and Android, which has no rounded family,
draws its default face. `font_weight` and `italic` still apply. On Android
`"rounded"` counts as unresolved, so a `font_fallback` list after it is
still tried there — see `MOB_FONTS.md` §6.

**Fallback:** set `Mob.Theme.font_fallback` (same value shape as a `fonts`
entry) to an ordered list of names tried when the resolved font can't be
loaded on-device. Empty by default — the platform's own system font is
still the final fallback either way. See `MOB_FONTS.md` for the full
design (named tokens, plugin defaults, precedence, fallback).

---

## Color props

| Prop | Applies to |
|---|---|
| `background` | All components on Android; on iOS only those listed under [Common layout props](#common-layout-props) |
| `text_color` | `:text`, `:button`, `:icon`, `:text_field` |
| `color` | `:slider`, `:progress`, `:divider`; `:toggle` on Android only |
| `border_color` | `:text_field`, `:box` (with `border_width`) |
| `placeholder_color` | `:text_field`; `:image` on iOS only |
| `tint` | `:image` |
| `caret_color` | `:text_field` |
| `scrim`, `drag_indicator_color` | `:sheet` |

Color values are resolved in this order:

1. **Semantic theme token** (`:primary`, `:surface`, `:on_surface`, etc.) — resolved via the active `Mob.Theme`
2. **Palette atom** (`:blue_500`, `:gray_200`, etc.) — resolved from the built-in palette
3. **Raw ARGB integer** (`0xFFFF5733`) — used as-is
4. **Unknown atom** — logged as a warning, then serialised as a string, which native can't parse as a color

iOS color rendering: all ARGB integers are passed as `UIColor(argb:)` via the NIF and converted to `Color(_:)` in SwiftUI.
Android: ARGB integers are passed as `Long` and converted with `Color(long)`.

iOS reference: [Color (SwiftUI)](https://developer.apple.com/documentation/swiftui/color)
Android reference: [Color (Compose)](https://developer.android.com/develop/ui/compose/graphics/draw/brush)

---

## Input props (`:text_field`)

The prop name is `keyboard`, not `keyboard_type` — neither renderer reads
`keyboard_type`. On Android, `secure: true` overrides `keyboard` with
`KeyboardType.Password`, and a multi-line field (`lines > 1`) with no explicit
`return_key` defaults to `ImeAction.Default`.

| Prop | iOS | Android |
|---|---|---|
| `keyboard: :default` | `.keyboardType(.default)` | `KeyboardType.Text` |
| `keyboard: :email` | `.keyboardType(.emailAddress)` | `KeyboardType.Email` |
| `keyboard: :number` | `.keyboardType(.numberPad)` | `KeyboardType.Number` |
| `keyboard: :decimal` | `.keyboardType(.decimalPad)` | `KeyboardType.Decimal` |
| `keyboard: :phone` | `.keyboardType(.phonePad)` | `KeyboardType.Phone` |
| `keyboard: :url` | `.keyboardType(.URL)` | `KeyboardType.Uri` |
| `return_key: :done` (default) | `.submitLabel(.done)`; return closes the keyboard | `ImeAction.Done` |
| `return_key: :next` | `.submitLabel(.next)`; the keyboard stays open (next field focus handled by app) | `ImeAction.Next` |
| `return_key: :go` | `.submitLabel(.go)`; return closes the keyboard | `ImeAction.Go` |
| `return_key: :search` | `.submitLabel(.search)`; return closes the keyboard | `ImeAction.Search` |
| `return_key: :send` | `.submitLabel(.send)`; return closes the keyboard | `ImeAction.Send` |
| `text_content_type: :one_time_code` | `.textContentType(.oneTimeCode)` / `UITextContentType.oneTimeCode` | Not read (use `mob_sms` `MobSms.OneTimeCode.arm/2`) |
| `text_content_type: :username` | `.textContentType(.username)` / `UITextContentType.username` | Not read |
| `text_content_type: :password` | `.textContentType(.password)` / `UITextContentType.password` | Not read |
| `text_content_type: :email_address` | `.textContentType(.emailAddress)` / `UITextContentType.emailAddress` | Not read |
| `text_content_type: :telephone_number` | `.textContentType(.telephoneNumber)` / `UITextContentType.telephoneNumber` | Not read |
| `on_compose` | UIKit `UITextField` marked-text observer (`lines` ignored) | Not read |
| `autocapitalize: :none` (the only value) | `.textInputAutocapitalization(.never)` / `autocapitalizationType = .none`; unset keeps sentence capitals | `KeyboardCapitalization.None`; unset keeps Android's default |
| `autocorrect: false` | `.autocorrectionDisabled()` / `autocorrectionType = .no` | `autoCorrectEnabled = false` |
| `uppercase: true` | Caps keyboard, autocorrect off; typed, pasted and dictated text uppercased after the IME commits, before `max_length` | `KeyboardCapitalization.Characters`, autocorrect off; same rule in `onValueChange` |
| `accessibility_label` | `.accessibilityLabel` (default: the placeholder) | `semantics { contentDescription }` |

The `:email` and `:url` keyboards never autocapitalize or autocorrect.

Unset or unrecognised `text_content_type` values pass `nil` on iOS (no hint).

iOS reference: [TextField (SwiftUI)](https://developer.apple.com/documentation/swiftui/textfield)
Android reference: [TextField (Compose)](https://developer.android.com/develop/ui/compose/text/user-input)

### iOS keyboard toolbar

iOS automatically shows a "Done" button in a keyboard toolbar above the keyboard for all text fields. This lets users dismiss the keyboard without triggering `on_submit`. There is no equivalent on Android — the IME action button handles both submit and dismiss.

---

## Image props (`:image`)

| Prop | iOS | Android | Notes |
|---|---|---|---|
| `src` | `AsyncImage(url:)` | Coil `AsyncImage` | URL string; local file paths also accepted |
| `content_mode: "fit"` | `.aspectRatio(contentMode: .fit)` | `ContentScale.Fit` | Default |
| `content_mode: "fill"` | `.aspectRatio(contentMode: .fill)` | `ContentScale.Crop` | Crops to fill |
| `width` | `.frame(width:)` | `Modifier.width()` | Fixed width in pt/dp |
| `height` | `.frame(height:)` | `Modifier.height()` | Fixed height in pt/dp |
| `corner_radius` | `.clipShape(RoundedRectangle(cornerRadius:))` | `RoundedCornerShape` + clip | Applied after dimensions |
| `placeholder_color` | `Color(argb)` shown while loading or on error | Not read | Defaults to system gray. iOS only |
| `grayscale: true` | `.grayscale(1)` | `ColorFilter.colorMatrix`, saturation 0 | The picture in shades of grey |
| `tint` | `.colorMultiply(Color(argb))` | `ColorFilter.colorMatrix`, scaled by the color | Multiplied over the picture, after `grayscale`. Use an opaque color |
| `zoomable: true` | `UIScrollView` zooming a `UIImageView` | `graphicsLayer` scale/translation driven by `pointerInput` | Pinch, double-tap and pan zoom, all native; see [`:image`](components.md#image) |
| `max_zoom` | `maximumZoomScale` | Zoom clamp | Default `4.0` |
| `double_tap_zoom` | `zoom(to:animated:)` around the tap | Zoom about the tap point | Default `2.5`, clamped to `max_zoom` |

iOS reference: [AsyncImage (SwiftUI)](https://developer.apple.com/documentation/swiftui/asyncimage)
Android reference: [Coil](https://coil-kt.github.io/coil/compose/)

---

## Scroll props (`:scroll`)

| Prop | iOS | Android |
|---|---|---|
| `axis: "vertical"` (default) | `ScrollView(.vertical)` | `Modifier.verticalScroll` on a `Column` |
| `axis: "horizontal"` | `ScrollView(.horizontal)` | `Modifier.horizontalScroll` on a `Row` |
| `show_indicator: false` | `.scrollIndicators(.hidden)` | `ScrollState` (indicators not natively controllable in Compose) |

Android's `verticalScroll` modifier also applies `.imePadding()` so the keyboard does not obscure text fields inside a scroll view.

---

## Video props (`:video`)

| Prop | iOS | Android |
|---|---|---|
| `src` | `AVPlayer(url:)` | Not implemented |
| `autoplay` | `player.play()` on appear | Not implemented |
| `loop` | `AVPlayerLooper` | Not implemented |
| `controls` | `AVPlayerViewController.showsPlaybackControls` | Not implemented |

**Android note:** the generated `MobBridge.kt` has no video player. `:video`
draws a black box with the text "Video: <src>". Adding Media3 ExoPlayer
(`androidx.media3:media3-exoplayer`, `androidx.media3:media3-ui`) to
`android/app/build.gradle` is not enough on its own: the `MobVideoPlayer`
composable in `MobBridge.kt` also has to be replaced with a player.

iOS reference: [AVPlayerViewController](https://developer.apple.com/documentation/avkit/avplayerviewcontroller)
Android reference: [Media3 ExoPlayer](https://developer.android.com/media/media3/exoplayer)

---

## Tab bar props (`:tab_bar`)

| Prop | iOS | Android |
|---|---|---|
| `tabs` | `TabView` with `.tabItem { Label(...) }` | `Scaffold` + `NavigationBar` + `NavigationBarItem` |
| `active` | `TabView(selection:)` binding | `selectedItem` state |
| `on_tab_select` | `Binding.set` calls NIF | `onClick` calls NIF |
| Tab `icon` | Mob icon name mapped to an SF Symbol, or a raw SF Symbol name | Material icon for a Mob icon name |

Tab icons take Mob's logical icon names (`"home"`, `"settings"`, `"search"`, `"user"`, …). iOS maps each to an SF Symbol and passes any other string through as an SF Symbol name (e.g. `"person.fill"`). See [SF Symbols](https://developer.apple.com/sf-symbols/).

Android maps `home`, `history`, `list`, `qr_code`, `link`, `snowflake`, `star`, `settings`, `search` and `user` to Material icons. Any other name, an SF Symbol name included, draws a star. See [Material Symbols](https://fonts.google.com/icons).

---

## Platform-specific overrides

Any prop can be overridden per-platform using nested `:ios` and `:android` keys:

```elixir
props: %{
  padding:    12,
  ios:        %{padding: 20},       # iOS sees 20; Android sees 12
  android:    %{corner_radius: 4},  # Android gets extra radius; iOS doesn't
}
```

The unmatched platform's block is silently dropped before serialisation. Use this sparingly — prefer semantic tokens and let the platform render naturally.

---

## Component defaults

The renderer injects these defaults for missing styling props. Explicit
props always win, and so do a `%Mob.Style{}`'s props and a platform block's
(`ios:` / `android:`).

| Component | Default props |
|---|---|
| `:text` | `text_color: :on_surface` |
| `:icon` | `text_color: :on_surface` |
| `:button` | `background: :primary`, `text_color: :on_primary`, `padding: :space_md`, `corner_radius: :radius_md`, `text_size: :base`, `font_weight: "medium"`, `fill_width: true`, `text_align: :center` |
| `:text_field` | `background: :surface_raised`, `text_color: :on_surface`, `placeholder_color: :muted`, `border_color: :border`, `padding: :space_sm`, `corner_radius: :radius_sm`, `text_size: :base` |
| `:divider` | `color: :border` |
| `:progress` | `color: :primary` |
| `:sheet` | `background: :surface` |

All other components have no injected defaults — unstyled components use the platform's own defaults.

Both platforms paint the theme's `background` behind every screen, so a
screen or list with no `background` of its own sits on the page colour.

---

## Toggle and slider props

### `:toggle`

| Prop | iOS | Android |
|---|---|---|
| `label` | Not read: iOS takes the label from `text` (`Toggle(text, isOn:)`) | `Text` inside a `Row` beside `Switch` |
| `value` | `isOn` binding initial value | `checked` state |
| `on_change` | `.onChange(of: isOn)` → NIF | `onCheckedChange` → NIF |
| `color` | Not applied | `SwitchDefaults.colors(checkedThumbColor:)` |
| `width` | `.frame(minWidth:maxWidth:)` at that width, label at the leading edge, switch at the trailing one | Row width, same layout |

### `:slider`

| Prop | iOS | Android |
|---|---|---|
| `value` | Initial `Slider` value | `value` state |
| `min` | `in: min...max` range lower bound | `valueRange` lower bound |
| `max` | `in: min...max` range upper bound | `valueRange` upper bound |
| `on_change` | `.onChange(of: value)` → NIF | `onValueChange` → NIF |
| `color` | `.tint(Color)` | `SliderDefaults.colors(thumbColor:, activeTrackColor:)` |

---

## Human Interface Guidelines

For design decisions not covered here, refer to the platform design systems directly:

- [Apple Human Interface Guidelines](https://developer.apple.com/design/human-interface-guidelines/)
- [Material Design 3](https://m3.material.io/)

## Don't want to style from scratch?

[Mishka Chelekom](packages.md#component-kits) is 70+ components strong on the
web, with a growing set already ported — sliders, dialogs, avatars, menus,
pickers, and more — to the
native widgets in the table above, all theme-token driven (see
[Theming](theming.md)).
