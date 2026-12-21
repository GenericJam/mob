// MobRootView.swift — SwiftUI entry point. Observes MobViewModel and renders the
// node tree pushed by BEAM NIFs via MobViewModel.setRoot().

import SwiftUI
import AVKit
import WebKit

// ── Native view component registry ───────────────────────────────────────────
// Register platform-native views by name at app startup. The name is the
// Elixir module with "Elixir." stripped and "." replaced with "_":
//   MyApp.ChartComponent → "MyApp_ChartComponent"
//
//   MobNativeViewRegistry.shared.register("MyApp_ChartComponent") { props, send in
//       AnyView(ChartView(data: props["data"]) { index in
//           send("tapped", ["index": index])
//       })
//   }

public typealias MobNativeSend = (_ event: String, _ payload: [String: Any]) -> Void
public typealias MobNativeViewFactory = (_ props: [String: Any], _ send: @escaping MobNativeSend) -> AnyView

public final class MobNativeViewRegistry {
    public static let shared = MobNativeViewRegistry()
    private var factories: [String: MobNativeViewFactory] = [:]

    public func register(_ name: String, factory: @escaping MobNativeViewFactory) {
        factories[name] = factory
    }

    func view(for node: MobNode) -> AnyView? {
        guard let name = node.nativeViewModule,
              let factory = factories[name],
              let props = node.nativeViewProps as? [String: Any] else { return nil }
        let handle = node.nativeViewHandle
        // -1 means the BEAM couldn't get a native component slot (pool
        // exhausted — MOB-100). Render nothing rather than a view whose
        // events would go nowhere; matches Android's MobNativeViewRegistry
        // early-return for the same case.
        guard handle >= 0 else { return nil }
        let send: MobNativeSend = { event, payload in
            if let data = try? JSONSerialization.data(withJSONObject: payload),
               let json = String(data: data, encoding: .utf8) {
                mob_send_component_event(handle, event, json)
            }
        }
        return factory(props, send)
    }
}

enum MobLayoutWeightAxis {
    case horizontal
    case vertical
}

extension View {
    @ViewBuilder
    func ifLet<T>(_ value: T?, transform: (Self, T) -> some View) -> some View {
        if let value {
            transform(self, value)
        } else {
            self
        }
    }

    /// Apply Mob gesture handlers from a node — long press, double tap, swipe.
    /// Each is opt-in (nil callbacks become no-ops). Per-widget; most widgets
    /// won't have any of these set, so the cost is one nil check per gesture.
    /// Drag gesture is only attached if at least one swipe handler is set
    /// (otherwise it would interfere with ScrollView and tap behaviors).
    @ViewBuilder
    func mobGestures(_ node: MobNode) -> some View {
        let hasSwipe =
            node.onSwipe != nil ||
            node.onSwipeLeft != nil ||
            node.onSwipeRight != nil ||
            node.onSwipeUp != nil ||
            node.onSwipeDown != nil

        self
            .ifLet(node.onLongPress) { view, cb in
                view.onLongPressGesture(minimumDuration: 0.5) { cb() }
            }
            .ifLet(node.onDoubleTap) { view, cb in
                view.onTapGesture(count: 2) { cb() }
            }
            .ifLet(hasSwipe ? node : nil) { view, n in
                view.gesture(
                    DragGesture(minimumDistance: 30)
                        .onEnded { value in
                            let dx = value.translation.width
                            let dy = value.translation.height
                            let direction: String
                            if abs(dx) > abs(dy) {
                                direction = dx > 0 ? "right" : "left"
                            } else {
                                direction = dy > 0 ? "down" : "up"
                            }
                            n.onSwipe?(direction)
                            switch direction {
                            case "left":  n.onSwipeLeft?()
                            case "right": n.onSwipeRight?()
                            case "up":    n.onSwipeUp?()
                            case "down":  n.onSwipeDown?()
                            default:      break
                            }
                        }
                )
            }
    }
}

// Allow MobNode to be used as ForEach identity (NSObject provides hash/isEqual).
extension MobNode: Identifiable {
    public var id: ObjectIdentifier { ObjectIdentifier(self) }
}

// Logical icon name → SF Symbol. Logical names are platform-agnostic so the
// same Elixir tree renders an Apple-styled icon on iOS and a Material-styled
// icon on Android. Unknown logical names pass through verbatim, letting
// power users use raw SF Symbol identifiers (e.g. "globe.americas.fill").
private func sfSymbolName(_ logical: String) -> String {
    switch logical {
    case "settings":      return "gear"
    case "back":          return "chevron.left"
    case "forward":       return "chevron.right"
    case "close":         return "xmark"
    case "add":           return "plus"
    case "remove":        return "minus"
    case "edit":          return "pencil"
    case "check":         return "checkmark"
    case "chevron_right": return "chevron.right"
    case "chevron_left":  return "chevron.left"
    case "chevron_up":    return "chevron.up"
    case "chevron_down":  return "chevron.down"
    case "info":          return "info.circle"
    case "warning":       return "exclamationmark.triangle"
    case "error":         return "xmark.circle"
    case "search":        return "magnifyingglass"
    case "trash":         return "trash"
    case "share":         return "square.and.arrow.up"
    case "more":          return "ellipsis"
    case "menu":          return "line.3.horizontal"
    case "refresh":       return "arrow.clockwise"
    case "favorite":      return "heart"
    case "favorite_filled": return "heart.fill"
    case "star":          return "star"
    case "star_filled":   return "star.fill"
    case "user":          return "person"
    case "home":          return "house"
    case "history":       return "clock.arrow.circlepath"
    case "list":          return "list.bullet"
    case "qr_code":       return "qrcode"
    case "link":          return "link"
    case "snowflake":     return "snowflake"
    default:              return logical  // raw SF Symbol pass-through
    }
}

extension MobNode {
    var childNodes: [MobNode] {
        children.compactMap { $0 as? MobNode }
    }

    /// EdgeInsets that honour per-edge padding props (padding_top etc.).
    /// Falls back to the uniform `padding` value for any unset edge.
    var paddingEdgeInsets: EdgeInsets {
        let top    = paddingTop    >= 0 ? paddingTop    : padding
        let right  = paddingRight  >= 0 ? paddingRight  : padding
        let bottom = paddingBottom >= 0 ? paddingBottom : padding
        let left   = paddingLeft   >= 0 ? paddingLeft   : padding
        return EdgeInsets(top: top, leading: left, bottom: bottom, trailing: right)
    }

    /// Resolved SwiftUI Font respecting font family, size, weight, and italic.
    var resolvedFont: Font {
        let size: CGFloat = textSize > 0 ? textSize : 16.0
        let weight: Font.Weight = {
            switch fontWeight {
            case "bold":     return .bold
            case "semibold": return .semibold
            case "medium":   return .medium
            case "light":    return .light
            case "thin":     return .thin
            default:         return .regular
            }
        }()
        var font: Font
        switch MobNode.resolveFontFace(primary: fontFamily) {
        case .named(let name)?:
            font = Font.custom(name, size: size)
        case .system(let design)?:
            font = .system(size: size, design: design)
        case nil:
            font = .system(size: size)
        }
        if fontWeight != "regular" { font = font.weight(weight) } // else keep a named face ("Inter-Bold")
        if italic { font = font.italic() }
        return font
    }

    var textAlignEnum: TextAlignment {
        switch textAlign {
        case "center": return .center
        case "right":  return .trailing
        default:       return .leading
        }
    }

    var frameTextAlignment: Alignment {
        switch textAlign {
        case "center": return .center
        case "right":  return .trailing
        default:       return .leading
        }
    }

    /// Extra inter-line spacing derived from the lineHeight multiplier.
    var computedLineSpacing: CGFloat {
        guard lineHeight > 0 else { return 0 }
        let size: CGFloat = textSize > 0 ? textSize : 16.0
        return (lineHeight - 1.0) * size
    }
}

// ── Recursive node renderer ────────────────────────────────────────────────

extension MobNodeView: Equatable {
    /// Reference equality on the node, which is stronger here than it looks.
    ///
    /// `nif_set_root` builds a completely fresh `MobNode` graph on every render,
    /// so two renders never share a node object. An unchanged reference
    /// therefore means this subtree was not re-sent at all — which is only true
    /// for a slot the BEAM is not currently painting, i.e. a parked screen.
    /// Reference equality at the root of such a subtree implies the entire
    /// subtree is untouched, so short-circuiting it is sound rather than
    /// merely cheap.
    ///
    /// Deliberately NOT a content comparison. Every interactive node's handle
    /// prop is `(generation << 12) | slot` and `clear_taps` bumps the generation
    /// on every render, so any content-based equality would be false for any
    /// subtree containing a tappable node — which is most of them.
    static func == (lhs: MobNodeView, rhs: MobNodeView) -> Bool {
        lhs.node === rhs.node
            && lhs.layoutWeightAxis == rhs.layoutWeightAxis
            && lhs.lazyContainer == rhs.lazyContainer
            && lhs.prioritizeHorizontalText == rhs.prioritizeHorizontalText
            && lhs.screenRoot == rhs.screenRoot
    }
}

struct MobNodeView: View {
    let node: MobNode
    private let layoutWeightAxis: MobLayoutWeightAxis?
    // Set only for the direct children of a VERTICAL `scroll` that opted in with
    // `lazy: true`. Everywhere else the stacks stay eager.
    //
    // Opt-in because laziness has observable consequences beyond speed: rows
    // below the fold are never built, so they never register a frame and
    // `Mob.Test.element_frames` / `tap_id` cannot address them, and a
    // `LazyVStack`'s `contentSize` only reflects built rows — so
    // `scroll_to(:bottom)` under-scrolls and `screenshot_tour` truncates.
    // `lazy_list` already makes that trade explicitly; silently applying it to
    // every scroll would change harness behaviour under apps that never asked.
    private let lazyContainer: Bool
    // True only for direct children of a Row containing a flexible Spacer.
    // This lets labels claim the Spacer's slack before they are compressed.
    private let prioritizeHorizontalText: Bool
    // True only for the node a screen slot hosts. Android composes that node
    // with `Modifier.fillMaxSize()`, so a root Column spans the screen there
    // even without `fill_width`; this keeps the iOS root Column doing the same
    // now that other Columns hug (MOB-564).
    private let screenRoot: Bool

    init(
        node: MobNode,
        layoutWeightAxis: MobLayoutWeightAxis? = nil,
        lazyContainer: Bool = false,
        prioritizeHorizontalText: Bool = false,
        screenRoot: Bool = false
    ) {
        self.node = node
        self.layoutWeightAxis = layoutWeightAxis
        self.lazyContainer = lazyContainer
        self.prioritizeHorizontalText = prioritizeHorizontalText
        self.screenRoot = screenRoot
    }

    // A weighted node is clipped on its weighted frame by MobLayoutWeight, so
    // its own (content-sized) frame must not clip first (MOB-602).
    private var clipRadius: CGFloat {
        MobLayoutWeight.decorates(node, layoutWeightAxis) ? 0 : node.cornerRadius
    }

    var body: some View {
        Group {
            switch node.nodeType {
            case .column:
                // Mob screens are written scroll > column > rows, so the column
                // inside a scroll is where the rows actually live. Making the
                // scroll's own stack lazy would buy nothing — this is the stack
                // that has 200 children. Rendering the column itself lazily keeps
                // every one of its modifiers below intact, which flattening the
                // column away would not.
                MobEitherStack(
                    lazy: lazyContainer,
                    alignment: .leading,
                    spacing: CGFloat(node.gap),
                    weighted: mobHasStackWeights(node.childNodes, axis: .vertical),
                    foldRoot: screenRoot,
                    respectsFold: node.respectFold
                ) {
                    ForEach(mobIdentifiedChildren(node.childNodes)) { item in
                        MobNodeView(node: item.node, layoutWeightAxis: .vertical)
                            .layoutValue(key: MobFoldExemptKey.self, value: mobFoldExempt(item.node))
                            .layoutValue(key: MobStackWeightKey.self, value: mobStackWeight(item.node, axis: .vertical))
                    }
                }
                // MOB-181: honor fixed_width / fixed_height on columns.
                // The inner .frame pins whichever fixed dim is set (nil for
                // unset dims leaves the child's own size intact). The outer
                // .frame adds fill_width / fill_height, but suppresses the
                // outer growth on whichever axis is already pinned — otherwise
                // a fixed dim would fight maxWidth/maxHeight: .infinity and
                // read as ignored. Fixed beats fill on iOS for internal
                // consistency (SwiftUI would apply the outer maxWidth after the
                // inner width, effectively overriding it). See
                // decisions/2026-09-11-column-row-fixed-dims-precedence.md.
                // `MobLayoutWeight` below is also fixed-dim-aware so weight
                // on the pinned axis is likewise suppressed.
                //
                // MOB-564: a Column hugs its widest child unless it sets
                // `fill_width: true`, as Compose's Column does. It used to take
                // maxWidth: .infinity unconditionally, so a Column could never
                // be centred by its parent (empty_state, anchor underline) and
                // every Column in an HStack was equally greedy (tab triggers
                // split the strip evenly and wrapped mid-word). A child that is
                // itself greedy (a Box, a fill_width Row or Text, a Divider)
                // still widens the VStack to the proposal, as fillMaxWidth does
                // inside a wrapping Compose Column. The screen root keeps
                // filling: Android hosts it with fillMaxSize. See
                // decisions/2026-11-27-ios-column-hugs-unless-fill-width.md.
                //
                // fill_height: true lets a column flex to fill its parent so children
                // with Spacer() or fill_height of their own can pin to the bottom
                // (unless fixed_height is set, which wins for iOS consistency).
                // Without maxHeight the VStack hugs its content vertically and a
                // trailing footer sits directly below the last child instead of the
                // parent's bottom edge.
                .frame(
                    width: node.fixedWidth > 0 ? CGFloat(node.fixedWidth) : nil,
                    height: node.fixedHeight > 0 ? CGFloat(node.fixedHeight) : nil,
                    alignment: .topLeading
                )
                .frame(
                    maxWidth: ((node.fillWidth || screenRoot) && node.fixedWidth <= 0) ? .infinity : nil,
                    maxHeight: (node.fillHeight && node.fixedHeight <= 0) ? .infinity : nil,
                    alignment: .topLeading
                )
                .padding(node.paddingEdgeInsets)
                // `.background(Color)` reaches into the safe area (a root
                // Column's colour under the status bar); MobCornerClip rounds it.
                .background(node.backgroundColor.map { Color($0) } ?? Color.clear)
                .modifier(MobCornerClip(radius: clipRadius))
                .ifLet(node.onTap) { view, tap in
                    view.contentShape(Rectangle()).onTapGesture { tap() }
                }
                .mobGestures(node)

            case .row:
                let alignment: VerticalAlignment = {
                    switch node.rowAlign {
                    case "top":      return .top
                    case "bottom":   return .bottom
                    case "baseline": return .lastTextBaseline
                    default:         return .center
                    }
                }()
                let prioritizesText = node.childNodes.contains { child in
                    child.nodeType == .spacer && child.fixedSize <= 0
                }
                // A weighted child switches the row to MobWeightedRowLayout,
                // which splits the leftover width by ratio (MOB-569). AnyLayout
                // keeps the children's identity across that switch.
                let rowLayout = mobHasStackWeights(node.childNodes, axis: .horizontal)
                    ? AnyLayout(MobWeightedRowLayout(alignment: alignment, spacing: CGFloat(node.gap)))
                    : AnyLayout(HStackLayout(alignment: alignment, spacing: CGFloat(node.gap)))
                MobFoldRow(
                    layout: rowLayout, alignment: alignment, spacing: CGFloat(node.gap),
                    foldRoot: screenRoot, respectsFold: node.respectFold,
                    weightedSizes: mobHasStackWeights(node.childNodes, axis: .horizontal)
                        ? mobWeightedMainSizes(axis: .horizontal, spacing: CGFloat(node.gap)) : nil
                ) {
                    ForEach(mobIdentifiedChildren(node.childNodes)) { item in
                        MobNodeView(
                            node: item.node,
                            layoutWeightAxis: .horizontal,
                            prioritizeHorizontalText: prioritizesText
                        )
                        .layoutValue(key: MobFoldExemptKey.self, value: mobFoldExempt(item.node))
                        .layoutValue(key: MobStackWeightKey.self, value: mobStackWeight(item.node, axis: .horizontal))
                    }
                }
                // MOB-181: honor fixed_width / fixed_height on rows. Same
                // shape as the column case above: inner .frame pins the
                // fixed dims (nil leaves the child alone) and the fill_width
                // outer frame is suppressed on the axis a fixed dim is
                // already pinning. Fixed beats fill on iOS (see the column
                // note above and the decision record).
                //
                // Without maxWidth: .infinity an HStack hugs its content.
                // Flex Spacers inside then have nothing to expand into and
                // centering tricks (spacer / content / spacer) collapse.
                // Honors `fill_width: true` to match Android's row behaviour.
                //
                // `alignment: .leading` is load-bearing: .frame defaults to
                // .center, so a fill_width row whose children don't span the
                // full width floated to the middle on iOS while Compose's
                // Row (horizontalArrangement = Start) left-aligned it. Every
                // row-based component drifted — headers, checkbox and radio
                // rows each centred independently and read as ragged. The
                // column case above already passes .topLeading for the same
                // reason.
                .frame(
                    width: node.fixedWidth > 0 ? CGFloat(node.fixedWidth) : nil,
                    height: node.fixedHeight > 0 ? CGFloat(node.fixedHeight) : nil,
                    alignment: .leading
                )
                .ifLet((node.fillWidth && node.fixedWidth <= 0) ? () : nil) { view, _ in
                    view.frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(node.paddingEdgeInsets)
                .background(node.backgroundColor.map { Color($0) } ?? Color.clear)
                .modifier(MobCornerClip(radius: clipRadius))
                .ifLet(node.onTap) { view, tap in
                    view.contentShape(Rectangle()).onTapGesture { tap() }
                }
                .mobGestures(node)

            case .wrap:
                MobWrap(node: node)

            case .box:
                MobBox(node: node, clipRadius: clipRadius, foldRoot: screenRoot)

            case .label:
                // Only span the parent's full width when the caller explicitly
                // asks (via `fill_width: true` or a non-leading `text_align`).
                // Defaulting to .frame(maxWidth: .infinity) made every Text
                // greedily fill its container, which broke centering when a
                // Text sat inside a row meant to size to its content (the row
                // would inflate to full width and the box's centering had
                // nothing to position).
                let textShouldFill = node.fillWidth || node.textAlign == "center" || node.textAlign == "right"
                Text(node.text ?? "")
                    .font(node.resolvedFont)
                    .foregroundColor(node.textColor.map { Color($0) } ?? Color.primary)
                    .multilineTextAlignment(node.textAlignEnum)
                    .lineSpacing(node.computedLineSpacing)
                    .kerning(node.letterSpacing)
                    // `max_lines`: cap and tail-ellipsise, matching Android's
                    // TextOverflow.Ellipsis. Unset (0) leaves the default
                    // unlimited wrap exactly as it was.
                    .ifLet(node.maxLines > 0 ? node.maxLines : nil) { view, lines in
                        view.lineLimit(lines).truncationMode(.tail)
                    }
                    // MOB-562: height is always what the lines need at the width
                    // given. A Text without this counts as vertically flexible
                    // (it can drop lines and end in "…"), and a Column placed at
                    // exactly its ideal height offers each child an equal share
                    // of what is left, least flexible first: a child that needs
                    // more than its share lost lines, and the height it gave up
                    // was left blank after the last child. Width still wraps;
                    // horizontal fixedSize stays rejected. See
                    // decisions/2026-11-27-ios-text-fixed-vertical-size.md.
                    .fixedSize(horizontal: false, vertical: true)
                    .ifLet(textShouldFill ? () : nil) { view, _ in
                        view.frame(maxWidth: .infinity, alignment: node.frameTextAlignment)
                    }
                    .padding(node.paddingEdgeInsets)
                    .background(node.backgroundColor.map { Color($0) } ?? Color.clear)
                    .ifLet(node.onTap) { view, tap in
                        view.contentShape(Rectangle()).onTapGesture { tap() }
                    }
                    .mobGestures(node)

            case .icon:
                // Resolve logical icon name (e.g. "settings") to the matching
                // SF Symbol. textSize controls glyph size; textColor controls tint.
                // node.text serves as accessibility label when set.
                Image(systemName: sfSymbolName(node.iconName ?? "questionmark"))
                    .font(.system(size: node.textSize > 0 ? node.textSize : 20))
                    .foregroundColor(node.textColor.map { Color($0) } ?? Color.primary)
                    .padding(node.paddingEdgeInsets)
                    .background(node.backgroundColor.map { Color($0) } ?? Color.clear)
                    .ifLet(node.onTap) { view, tap in
                        view.contentShape(Rectangle()).onTapGesture { tap() }
                    }
                    .ifLet(node.text) { view, label in view.accessibilityLabel(label) }
                    .ifLet(node.accessibilityId) { view, id in view.accessibilityIdentifier(id) }
                    .mobGestures(node)

            case .button:
                // Padding + background INSIDE the Button's label, not outside.
                // SwiftUI's Button only registers taps on its content view's
                // bounds — applying `.padding()` to the Button itself leaves
                // the padded area visually present but not tappable, so users
                // tap the visible edge of the button and nothing happens.
                // contentShape(Rectangle()) ensures the full padded area is
                // hit-testable even when the background is .clear.
                Button(action: { node.onTap?() }) {
                    Text(node.text ?? "")
                        .font(node.resolvedFont)
                        .foregroundColor(node.textColor.map { Color($0) } ?? Color.clear)
                        .lineLimit(1)
                        .frame(maxWidth: node.fillWidth ? .infinity : nil)
                        .padding(node.paddingEdgeInsets)
                        .background(node.backgroundColor.map { Color($0) } ?? Color.clear)
                        .contentShape(Rectangle())
                }
                .clipShape(RoundedRectangle(cornerRadius: node.cornerRadius))
                .ifLet(node.accessibilityId) { view, id in
                    view.accessibilityIdentifier(id)
                }

            case .scroll:
                let isHorizontal = node.axis == "horizontal"
                let axes: Axis.Set = isHorizontal ? .horizontal : .vertical
                ScrollView(axes, showsIndicators: node.showIndicator) {
                    if isHorizontal {
                        HStack(alignment: .top, spacing: 0) {
                            // Never lazy here. A LazyVStack under a HORIZONTAL
                            // ScrollView would be lazy on the wrong axis: the
                            // vertical axis is bounded and never scrolls, so
                            // anything below the fold would never be built at
                            // all rather than built on demand.
                            ForEach(mobIdentifiedChildren(node.childNodes)) { item in
                                MobNodeView(node: item.node)
                            }
                        }
                        .frame(maxHeight: .infinity, alignment: .topLeading)
                    } else {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(mobIdentifiedChildren(node.childNodes)) { item in
                                MobNodeView(node: item.node, lazyContainer: node.lazyContent)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .scrollDismissesKeyboard(.interactively)
                .padding(node.paddingEdgeInsets)
                .background(node.backgroundColor.map { Color($0) } ?? Color.clear)
                // Expose the node :id on the backing UIScrollView so the test
                // harness (Mob.Test.scroll_info/scroll_to) can address it by id.
                .ifLet(node.nativeViewId) { view, id in view.accessibilityIdentifier(id) }
                // ── Batch 5 Tier 1: scroll position observation ──
                // SwiftUI's onScrollGeometryChange is iOS 18+. On older iOS
                // there's no clean SwiftUI API for raw offset; UIKit-backed
                // alternative pending. Until then, scroll events are silently
                // unavailable on iOS 17 (renderer still accepts on_scroll
                // props — they just won't fire). Also the bottom anchor
                // (MOB-481); one call keeps MobNodeView's body within budget.
                .mobScrollBehaviors(node, isHorizontal: isHorizontal)

            case .textField:
                let placeholder = node.placeholder ?? ""
                let initialText = node.text ?? ""
                // Padding is applied inside MobTextField, between the text
                // and the background/border it now draws from props.
                MobTextField(node: node, placeholder: placeholder, initialText: initialText)

            case .toggle:
                MobToggle(node: node)
                    .padding(node.paddingEdgeInsets)

            case .slider:
                MobSlider(node: node)
                    .padding(node.paddingEdgeInsets)

            case .divider:
                // Horizontal in any stack, like Compose's HorizontalDivider. SwiftUI's
                // Divider() follows its stack's axis: a 1x1 tick in a Row (MOB-568).
                Rectangle()
                    .fill(node.color.map { Color($0) } ?? Color(UIColor.separator))
                    .frame(height: node.thickness)
                    .frame(maxWidth: .infinity)
                    .padding(node.paddingEdgeInsets)

            case .spacer:
                if node.fixedSize > 0 {
                    // Constrain both axes so a sized Spacer works as a fixed
                    // gap in both VStack (column) and HStack (row). Without
                    // the width constraint, an HStack treats it as flexible
                    // alongside other Spacers and the layout collapses.
                    Spacer().frame(width: node.fixedSize, height: node.fixedSize)
                } else {
                    Spacer()
                }

            case .image:
                MobImage(node: node)
                    .padding(node.paddingEdgeInsets)

            case .lazyList:
                MobLazyList(node: node)

            case .progress:
                let trackColor = node.color.map { Color($0) } ?? Color.accentColor
                if node.value.isNaN {
                    ProgressView()
                        .progressViewStyle(.linear)
                        .tint(trackColor)
                        .frame(maxWidth: .infinity)
                        .padding(node.paddingEdgeInsets)
                } else {
                    ProgressView(value: node.value, total: 1.0)
                        .progressViewStyle(.linear)
                        .tint(trackColor)
                        .frame(maxWidth: .infinity)
                        .padding(node.paddingEdgeInsets)
                }

            case .tabBar:
                let tabs = node.tabDefs as? [[String: Any]] ?? []
                MobTabView(node: node, tabs: tabs)

            case .video:
                if let src = node.src {
                    MobVideoPlayer(src: src, autoplay: node.videoAutoplay,
                                   loop: node.videoLoop, controls: node.videoControls)
                        .ifLet(node.fixedWidth  > 0 ? node.fixedWidth  : nil) { v, w in v.frame(width: CGFloat(w)) }
                        .ifLet(node.fixedHeight > 0 ? node.fixedHeight : nil) { v, h in v.frame(height: CGFloat(h)) }
                        .padding(node.paddingEdgeInsets)
                }

            case .cameraPreview:
                MobCameraPreviewView(facing: node.cameraFacing)
                    .ifLet(node.fixedWidth  > 0 ? node.fixedWidth  : nil) { v, w in v.frame(width: CGFloat(w)) }
                    .ifLet(node.fixedHeight > 0 ? node.fixedHeight : nil) { v, h in v.frame(height: CGFloat(h)) }
                    .padding(node.paddingEdgeInsets)

            case .webView:
                MobWebView(node: node)
                    .ifLet(node.fixedWidth  > 0 ? node.fixedWidth  : nil) { v, w in v.frame(width: CGFloat(w)) }
                    .ifLet(node.fixedHeight > 0 ? node.fixedHeight : nil) { v, h in v.frame(height: CGFloat(h)) }
                    .padding(node.paddingEdgeInsets)

            case .nativeView:
                if let view = MobNativeViewRegistry.shared.view(for: node) {
                    view.padding(node.paddingEdgeInsets)
                }

            case .canvas:
                MobCanvasView(node: node)
                    .padding(node.paddingEdgeInsets)

            case .gpuView:
                MobGpuView(node: node)
                    .ifLet(node.fixedWidth  > 0 ? node.fixedWidth  : nil) { v, w in v.frame(width: CGFloat(w)) }
                    .ifLet(node.fixedHeight > 0 ? node.fixedHeight : nil) { v, h in v.frame(height: CGFloat(h)) }
                    .padding(node.paddingEdgeInsets)

            case .sheet:
                // `.id` has to wrap MobSheetView itself. A modifier inside
                // `body` does not reset this struct's @State, so a replacement
                // sheet would keep the predecessor's presentation. Any authored
                // :id, "" included, is the identity, as on Android
                // (MobNodeIdentity.keyFor); no :id stays on the slot.
                MobSheetView(node: node)
                    .ifLet(node.nativeViewId) { view, id in view.id(id) }

            case .anchored: MobAnchoredView(node: node)
            case .arrangement: MobArrangementView(node: node) // MobArrangement.swift

            @unknown default:
                EmptyView()
            }
        }
        // Weight sizing must wrap the node's own visual decoration. Applying
        // the frame from the parent after MobNodeView has painted its
        // background leaves an expanded transparent region around a
        // content-sized fill. Repaint that decoration on the weighted frame
        // so iOS matches Compose's weight-before-nodeModifier ordering.
        .modifier(MobLayoutWeight(node: node, axis: layoutWeightAxis))
        // `clip_width` / `clip_height` (MOB-536) clip the node's own drawing —
        // background and border included, so after MobLayoutWeight repaints
        // them — and before `.offset`, so the clip travels with the node. Not
        // a sheet's: its view here is a zero-size anchor, and a clip toggling
        // on it would remount MobSheetView and re-present the sheet.
        // MobSheetView clips the presented content instead.
        .modifier(MobDrawClip(node: node.nodeType == .sheet ? nil : node))
        // Per-node offset — applied uniformly to every node type. Default is
        // (0, 0) which is a no-op. Used by SquareTriangle's hexagonal
        // snowflake to position rings absolutely within a center-aligned box.
        .offset(x: CGFloat(node.offsetX), y: CGFloat(node.offsetY))
        // Record on-screen frame + set accessibilityIdentifier for any node
        // carrying an :id, so the agent can read positions via the
        // element_frames NIF without a screenshot.
        .modifier(MobFrameTracker(node: node))
        // Pinch, rotation, pointer hover, press in/out (MOB-380) and per-pointer
        // touch (MOB-518) belong to the rendered node as a whole. Keeping them
        // outside the type switch covers every primitive — buttons, fields,
        // sliders and toggles, which never get mobGestures(), and GPU/native
        // views — with one attachment point instead of one per case.
        .modifier(MobContinuousInputModifier(node: node))
        .ifLet(node.onPress) { view, begin in
            view.modifier(MobPressModifier(begin: begin))
        }
        .ifLet(node.onTouch) { view, down in
            view.modifier(MobTouchModifier(down: down))
        }
        // In a Row, flexible Spacer views yield only after direct text labels
        // reach their ideal width. Without this priority, SwiftUI compresses
        // labels before consuming the Spacer's slack, producing avoidable wraps.
        .layoutPriority(
            prioritizeHorizontalText && node.nodeType == .label && node.layoutWeight <= 0 ? 1 : 0
        )
    }
}

private struct MobLayoutWeight: ViewModifier {
    let node: MobNode
    let axis: MobLayoutWeightAxis?

    // Whether `body` repaints the node's decoration on a weighted frame.
    static func decorates(_ node: MobNode, _ axis: MobLayoutWeightAxis?) -> Bool {
        guard node.layoutWeight > 0, let axis else { return false }
        return axis == .horizontal ? node.fixedWidth <= 0 : node.fixedHeight <= 0
    }

    @ViewBuilder
    func body(content: Content) -> some View {
        if node.layoutWeight > 0, let axis {
            switch axis {
            case .horizontal:
                // MOB-181: a fixed_width on the flexing axis wins over
                // layout_weight for iOS internal consistency — otherwise
                // this outer maxWidth: .infinity would hide the inner
                // .frame(width:) applied by the container case, and the
                // caller would see fixed_width silently ignored.
                if node.fixedWidth > 0 {
                    decorate(content)
                } else {
                    decorate(content.frame(maxWidth: .infinity, alignment: .leading))
                }
            case .vertical:
                if node.fixedHeight > 0 {
                    decorate(content)
                } else {
                    decorate(content.frame(maxHeight: .infinity, alignment: .top))
                }
            }
        } else {
            content
        }
    }

    private func decorate(_ content: some View) -> some View {
        content
            .mobBoxBackground(node: node)
            .modifier(MobCornerClip(radius: node.cornerRadius))
            .overlay(
                RoundedRectangle(cornerRadius: node.cornerRadius)
                    .stroke(node.borderColor.map { Color($0) } ?? Color.clear,
                            lineWidth: node.borderWidth)
                    .allowsHitTesting(false)
            )
    }
}

// `clip_width` / `clip_height`: draw only the leading fraction of the node's
// laid-out width and/or the top fraction of its height — a half star is a
// filled glyph at `clip_width: 0.5` over an empty one. `.clipShape` is
// draw-time: measurement, the parent's layout and the siblings are unchanged.
// See decisions/2026-11-20-clip-width-height-is-draw-time.md.
private struct MobDrawClip: ViewModifier {
    let node: MobNode?

    @ViewBuilder
    func body(content: Content) -> some View {
        if let node, node.clipWidth < 1 || node.clipHeight < 1 {
            content.clipShape(MobLeadingFractionShape(
                widthFraction: node.clipWidth,
                heightFraction: node.clipHeight
            ))
        } else {
            content
        }
    }
}

// The cut is a single line: `widthFraction` of the width from the left edge,
// `heightFraction` of the height from the top. Everything on the left of /
// above it stays, including what the node draws past its bounds on that side
// (the outer half of a centred border stroke, a glyph's overhang), and an
// axis without a clip is not cut at all.
//
// The path is built for left-to-right and must not resolve RTL itself: under
// `layoutDirection == .rightToLeft` SwiftUI mirrors a clip shape along with
// the layout, so the kept side lands on the leading (right) side. Flipping it
// here as well puts the clip back on the trailing side.
private struct MobLeadingFractionShape: Shape {
    let widthFraction: CGFloat
    let heightFraction: CGFloat

    func path(in rect: CGRect) -> Path {
        if widthFraction <= 0 || heightFraction <= 0 {
            return Path()
        }
        let unbounded: CGFloat = 1_000_000
        let minX = rect.minX - unbounded
        let minY = rect.minY - unbounded
        let maxX = widthFraction < 1 ? rect.minX + rect.width * widthFraction : rect.maxX + unbounded
        let maxY = heightFraction < 1 ? rect.minY + rect.height * heightFraction : rect.maxY + unbounded
        return Path(CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY))
    }
}

private struct MobFlowFillWidthKey: LayoutValueKey {
    static let defaultValue = false
}

/// A measured, greedy flow layout. Children stay on the current run while
/// their measured widths fit; the next child starts a new run when it would
/// exceed the proposed width. A child with `fill_width: true` owns a full run.
private struct MobFlowLayout: Layout {
    let spacing: CGFloat
    let runSpacing: CGFloat
    let layoutDirection: LayoutDirection

    private struct Item {
        let index: Int
        let origin: CGPoint
        let size: CGSize
    }

    private struct Result {
        let size: CGSize
        let items: [Item]
    }

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        arrange(in: finiteWidth(proposal.width), subviews: subviews).size
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        let result = arrange(in: bounds.width, subviews: subviews)

        for item in result.items {
            let itemX = layoutDirection == .rightToLeft
                ? bounds.maxX - item.origin.x - item.size.width
                : bounds.minX + item.origin.x
            subviews[item.index].place(
                at: CGPoint(x: itemX, y: bounds.minY + item.origin.y),
                anchor: UnitPoint(x: 0, y: 0),
                proposal: ProposedViewSize(width: item.size.width, height: item.size.height)
            )
        }
    }

    private func finiteWidth(_ width: CGFloat?) -> CGFloat? {
        guard let width, width.isFinite else { return nil }
        return max(0, width)
    }

    private func arrange(in availableWidth: CGFloat?, subviews: Subviews) -> Result {
        var items: [Item] = []
        var x: CGFloat = 0
        var y: CGFloat = 0
        var runHeight: CGFloat = 0
        var runHasItems = false
        var contentWidth: CGFloat = 0
        var contentHeight: CGFloat = 0

        for index in subviews.indices {
            let subview = subviews[index]
            let fillsRun = availableWidth != nil && subview[MobFlowFillWidthKey.self]
            let ideal = subview.sizeThatFits(.unspecified)
            var itemSize = ideal

            if let availableWidth, fillsRun || ideal.width > availableWidth {
                let constrained = subview.sizeThatFits(
                    ProposedViewSize(width: availableWidth, height: nil)
                )
                itemSize = CGSize(
                    width: fillsRun ? availableWidth : min(constrained.width, availableWidth),
                    height: constrained.height
                )
            }

            if let availableWidth,
               runHasItems,
               fillsRun || x + spacing + itemSize.width > availableWidth {
                y += runHeight + runSpacing
                x = 0
                runHeight = 0
                runHasItems = false
            }

            let itemX = runHasItems ? x + spacing : 0
            let origin = CGPoint(x: itemX, y: y)
            items.append(Item(index: index, origin: origin, size: itemSize))

            x = itemX + itemSize.width
            runHeight = max(runHeight, itemSize.height)
            runHasItems = true
            contentWidth = max(contentWidth, x)
            contentHeight = max(contentHeight, y + itemSize.height)

            if fillsRun {
                y += runHeight + runSpacing
                x = 0
                runHeight = 0
                runHasItems = false
            }
        }

        return Result(size: CGSize(width: contentWidth, height: contentHeight), items: items)
    }
}

private struct MobWrap: View {
    let node: MobNode
    @Environment(\.layoutDirection) private var layoutDirection

    var body: some View {
        MobFlowLayout(
            spacing: max(0, CGFloat(node.wrapSpacing)),
            runSpacing: max(0, CGFloat(node.wrapRunSpacing)),
            layoutDirection: layoutDirection
        ) {
            ForEach(mobIdentifiedChildren(node.childNodes)) { item in
                MobNodeView(node: item.node)
                    .layoutValue(
                        key: MobFlowFillWidthKey.self,
                        value: item.node.fillWidth ||
                            (item.node.nodeType == .box &&
                                !item.node.fillWidthSet && item.node.fixedWidth <= 0)
                    )
            }
        }
        .ifLet(node.fillWidth ? () : nil) { view, _ in
            view.frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(node.paddingEdgeInsets)
        .background(node.backgroundColor.map { Color($0) } ?? Color.clear)
        .ifLet(node.onTap) { view, tap in
            view.contentShape(Rectangle()).onTapGesture { tap() }
        }
        .mobGestures(node)
    }
}

// MobFrameTracker — for any node with an :id, set it as the accessibility
// identifier and report the element's global frame (logical points) to the C
// registry as it lays out / moves. Untagged nodes pass through untouched, so
// there's no cost unless a dev opts an element in by giving it an :id.
// Per-tracker bookkeeping, deliberately a reference type held by @State rather
// than @State scalars. Two reasons: mutating it never invalidates the view (the
// writes happen inside a GeometryReader's layout-driven callback, once per
// display frame per element during a transition — the classic "modifying state
// during view update" shape), and the values stay readable during the same
// transaction that tears the view down, which is exactly when .onDisappear
// needs the seq.
private final class MobFrameBox {
    var seq: UInt64 = 0
    var generation: UInt64 = 0
}

private struct MobFrameTracker: ViewModifier {
    let node: MobNode

    @State private var box = MobFrameBox()

    // Whether this tracker's screen is the one on display. Before MOB-129 a
    // navigation destroyed the outgoing tree, so a tracker only ever existed on
    // the live screen and this question could not arise.
    @Environment(\.mobScreenIsActive) private var isActive
    // Whether this window takes part in the element frame registry: only the
    // default scene's does (MOB-245). A second window showing the same screen
    // carries the same :ids and would overwrite the first window's frames.
    @Environment(\.mobTracksFrames) private var tracksFrames

    func body(content: Content) -> some View {
        // A sheet's own switch-case view is a zero-size anchor used only to
        // attach `.sheet(isPresented:)` — its real, visible content is
        // presented in a detached overlay that this GeometryReader can't
        // see. Reporting the anchor's frame would silently report 0x0
        // instead of the sheet's actual on-screen bounds, so tracking is
        // skipped entirely rather than publishing a frame known to be wrong.
        if let id = node.nativeViewId, node.nodeType != .sheet {
            content
                .accessibilityIdentifier(id)
                .background(
                    GeometryReader { geo in
                        Color.clear
                            // Registration must not depend on onChange alone.
                            // onChange fires on frame *value* changes, so an
                            // element that reappears at the position it left
                            // (a tab switched back to, a row scrolled back into
                            // range) would never re-register after the
                            // .onDisappear below removed it — and `initial:` is
                            // not guaranteed to re-run when SwiftUI preserved
                            // the view identity across that disappearance.
                            // Registering on appear makes every
                            // disappear/reappear cycle self-healing.
                            .onAppear {
                                box.generation = mob_frame_generation()
                                record(id, geo.frame(in: .global))
                            }
                            .onChange(of: geo.frame(in: .global), initial: true) { _, frame in
                                record(id, frame)
                            }
                            // Kept after MOB-127, but not for the reason the
                            // original comment gave. A tracker only exists when
                            // the node HAS an id (the `if let` above), so the
                            // "unnamed nodes still shift" rationale was wrong in
                            // both directions. Two cases remain. A tracked node
                            // nested inside an UNNAMED repeated row still shifts
                            // wholesale, because the row itself keys by
                            // position — the documented mis-use, where `:id` is
                            // put on something inside the repeated element
                            // rather than on it. And the duplicate-id fallback:
                            // those keys embed a position, so they genuinely do
                            // move between nodes when a duplicated id's list
                            // shrinks. The hazard is the same — a frame value
                            // may be unchanged (equal-height rows), so nothing
                            // else here fires, and the id just taken over keeps
                            // the previous occupant's entry, or loses it to the
                            // departing tracker's .onDisappear.
                            .onChange(of: id) { _, newId in
                                record(newId, geo.frame(in: .global))
                            }
                            // Being in the BEAM tree isn't the same as being on
                            // screen: a LazyVStack row scrolled out of range, an
                            // inactive tab's subtree, or a dismissed sheet's
                            // content all stay in the tree (so nif_set_root's
                            // purge keeps them) while SwiftUI stops laying them
                            // out — and onChange won't fire for them again.
                            // Without this their last frame is reported forever
                            // and Mob.Test.tap_id taps whatever is there now.
                            .onDisappear { mob_unregister_frame(id, box.seq) }
                            // Re-seed the generation when this screen comes
                            // back, and re-register at the settled position.
                            //
                            // Without this, MOB-129 silently breaks the frame
                            // registry for exactly the screens it optimises
                            // for. `mob_bump_frame_generation` still fires on
                            // every navigation and `mob_register_frame` refuses
                            // a write stamped older than the current
                            // generation. `.onAppear` above seeds the stamp
                            // once, and a parked slot is never removed from the
                            // hierarchy, so it never fires again — a screen you
                            // pop back to keeps a stamp two navigations stale
                            // and every one of its writes is rejected for ever.
                            // `Mob.Test.element_frames` and `tap_id` then read
                            // empty for the screen actually on display.
                            //
                            // Re-seeding on activation rather than dropping the
                            // generation gate: the gate exists to stop an
                            // outgoing screen re-registering at mid-animation
                            // coordinates while it slides away, and two screens
                            // sharing an `:id` would otherwise clobber each
                            // other. Parked trackers still carry a stale stamp
                            // and are still refused, which is what we want; only
                            // becoming active clears it.
                            .onChange(of: isActive) { _, nowActive in
                                guard nowActive else { return }
                                box.generation = mob_frame_generation()
                                record(id, geo.frame(in: .global))
                            }
                    }
                )
        } else {
            content
        }
    }

    private func record(_ id: String, _ frame: CGRect) {
        guard tracksFrames else { return }
        // Capture lazily as well as in onAppear: the ordering of onAppear
        // against onChange(initial: true) isn't contractual, and a write
        // stamped 0 is accepted rather than refused as stale.
        if box.generation == 0 {
            box.generation = mob_frame_generation()
        }
        let written = mob_register_frame(
            id, box.generation, Double(frame.minX), Double(frame.minY),
            Double(frame.width), Double(frame.height))

        // Keep the last SUCCESSFUL seq. A refused write returns 0, and
        // overwriting the token with 0 would make this tracker's .onDisappear
        // a permanent no-op (mob_unregister_frame ignores seq 0) — it could
        // then never clean up the entry it still owns. That bites when an
        // outgoing screen's `.move` writes are refused by the generation gate
        // and the incoming screen's element with the same :id isn't laid out
        // (a lazy row below the fold): the id stays in the tree so the purge
        // keeps it, nothing deletes it, and tap_id taps the old screen's
        // coordinates. Retaining the token is strictly safe — the
        // compare-and-delete still refuses to delete whenever an incoming
        // tracker has claimed the id since.
        if written != 0 {
            box.seq = written
        }
    }
}

// ── Box ──────────────────────────────────────────────────────────────────────
// Extracted from MobNodeView so the conditional sizing chain doesn't blow
// past SwiftUI's type-inference budget. When fixedWidth is set the box
// uses that exact width; otherwise it stretches to fill maxWidth (the
// original behavior). Same logic for fixedHeight (otherwise content-sized).
//
// The fixed-width path is what makes circular ring cells possible without
// a dedicated primitive — set width: N, height: N, corner_radius: N/2,
// border_color + border_width and the box renders as a ring.
// Tap wiring and accessibility semantics for a composite Box, kept out of
// MobBox's main modifier chain so the Swift type checker can cope.
private struct MobBoxSemantics: ViewModifier {
    let node: MobNode

    /// How the box collapses its subtree into one accessibility element, or
    /// nil when it is plain layout. Only a box standing in for a control (a
    /// label, a button role, or actions) collapses; a passive box with
    /// labelled children must keep them visible to VoiceOver. With a label the
    /// children are replaced (`.ignore`); with actions but no label they are
    /// merged (`.combine`) so the element still has a name to announce.
    private var accessibilityChildren: AccessibilityChildBehavior? {
        if node.accessibilityLabel != nil { return .ignore }
        if !node.accessibilityActions.isEmpty { return .combine }
        return node.accessibilityRole == "button" ? .ignore : nil
    }

    // Only .isButton is set explicitly. SwiftUI's AccessibilityTraits has no
    // .isNotEnabled member — the disabled trait is not something you add, it
    // is what `.disabled(true)` below already publishes to VoiceOver. An
    // explicit `.accessibilityAddTraits(.isNotEnabled)` does not compile.
    private var traits: AccessibilityTraits {
        node.accessibilityRole == "button" ? .isButton : []
    }

    func body(content: Content) -> some View {
        content
            // Branch on `onTap` presence only, never on `disabled`. `ifLet` is
            // @ViewBuilder if/else, i.e. _ConditionalContent — flipping the
            // branch gives SwiftUI a structurally different view and tears the
            // subtree down. `disabled` is routinely toggled, so branching on it
            // would drop a wrapped TextField's in-flight text and focus, and
            // re-present a wrapped Sheet. The check moves inside the closure,
            // where it costs nothing structurally.
            .ifLet(node.onTap) { view, tap in
                view.contentShape(Rectangle()).onTapGesture {
                    if !node.disabled { tap() }
                }
            }
            // Collapse to a single accessibility element whenever this box is
            // acting as a control. Traits added without collapsing land on
            // every descendant instead, so a role-only box would announce each
            // nested Text as its own button.
            .ifLet(accessibilityChildren) { view, children in
                view.accessibilityElement(children: children)
            }
            .ifLet(node.accessibilityLabel) { view, label in
                view.accessibilityLabel(label)
            }
            // One OptionSet, so no _ConditionalContent branch on `disabled`.
            .accessibilityAddTraits(traits)
            // accessibility_actions (MOB-608): VoiceOver's actions rotor. An
            // empty ForEach adds none, so this needs no branch either.
            .accessibilityActions {
                ForEach(Array(node.accessibilityActions.enumerated()), id: \.offset) { _, action in
                    Button(action.label) { action.perform() }
                }
            }
            // .disabled, not .allowsHitTesting: allowsHitTesting(false) makes
            // the view transparent to touches, so a disabled box used as a
            // blocking overlay or dimmed backdrop would pass taps through to
            // whatever sits behind it. .disabled blocks interaction in the
            // subtree while still consuming the touch.
            .disabled(node.disabled)
    }
}

private struct MobBox: View {
    let node: MobNode
    let clipRadius: CGFloat
    /// The screen's root Box (MOB-202): see MobBoxStack.
    var foldRoot = false

    var body: some View {
        let alignment: Alignment = boxAlignmentFromString(node.boxAlign)

        let stack = MobBoxStack(node: node, alignment: alignment, foldRoot: foldRoot)

        return Group {
            if node.fixedWidth > 0 {
                // `width` + `fill_height` is a vertical rule (MOB-568); height beats fill.
                stack
                    .frame(
                        width: CGFloat(node.fixedWidth),
                        height: node.fixedHeight > 0 ? CGFloat(node.fixedHeight) : nil,
                        alignment: alignment
                    )
                    .frame(
                        maxHeight: (node.fillHeight && node.fixedHeight <= 0) ? .infinity : nil,
                        alignment: alignment
                    )
            } else if node.fixedHeight > 0 {
                if node.fillWidthSet && !node.fillWidth {
                    stack.frame(height: CGFloat(node.fixedHeight), alignment: alignment)
                } else {
                    stack
                        .frame(height: CGFloat(node.fixedHeight), alignment: alignment)
                        .frame(maxWidth: .infinity, alignment: alignment)
                }
            } else if node.fillHeight {
                // fill_height: true is what lets a wrapping box stretch to the
                // viewport so center alignment lands on the visible midpoint
                // (e.g. for floating dialogs that need to sit mid-screen
                // regardless of their sibling's content size).
                if node.fillWidthSet && !node.fillWidth {
                    stack.frame(maxHeight: .infinity, alignment: alignment)
                } else {
                    stack.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment)
                }
            } else {
                if node.fillWidthSet && !node.fillWidth {
                    stack
                } else {
                    stack.frame(maxWidth: .infinity, alignment: alignment)
                }
            }
        }
        .padding(node.paddingEdgeInsets)
        .mobBoxBackground(node: node)
        .modifier(MobCornerClip(radius: clipRadius))
        .overlay(
            // Border opt-in via border_color + border_width on the BEAM side.
            // When width is 0 (default) the stroke draws nothing — no perf cost.
            // .allowsHitTesting(false) is critical: without it, SwiftUI routes
            // taps inside the border's bounding rect to the overlay instead of
            // the box's children, swallowing tap events on every nested button.
            RoundedRectangle(cornerRadius: node.cornerRadius)
                .stroke(node.borderColor.map { Color($0) } ?? Color.clear,
                        lineWidth: node.borderWidth)
                .allowsHitTesting(false)
        )
        .mobGestures(node)
        // Interaction + accessibility live in their own ViewModifier: folding
        // them into this chain inline pushed it past SwiftUI's type-inference
        // budget and the Swift build failed outright ("unable to type-check
        // this expression in reasonable time"). Same reason MobBox itself was
        // extracted from MobNodeView.
        .modifier(MobBoxSemantics(node: node))
        // (offset is applied uniformly by MobNodeView's body; not here)
    }
}

private func boxAlignmentFromString(_ s: String) -> Alignment {
    switch s {
    case "center":          return .center
    case "top":             return .top
    case "top_center":      return .top
    case "top_trailing":    return .topTrailing
    case "leading":         return .leading
    case "trailing":        return .trailing
    case "bottom":          return .bottom
    case "bottom_leading":  return .bottomLeading
    case "bottom_center":   return .bottom
    case "bottom_trailing": return .bottomTrailing
    default:                return .topLeading
    }
}

// ── Canvas (Mob.Canvas declarative draw spec) ────────────────────────────────
// Renders the node.canvasOps array via SwiftUI Canvas. Each op is an
// NSDictionary with an "op" key plus op-specific fields, pre-resolved by
// the Elixir renderer (color tokens already converted to ARGB integers).

private struct MobCanvasView: View {
    let node: MobNode

    // Tracks whether the active drag has emitted its "began" sample yet, so the
    // first onChanged reports phase "began" and the rest "dragging".
    @State private var dragging = false

    var body: some View {
        let canvas = Canvas { ctx, size in
            let ops = node.canvasOps as? [[String: Any]] ?? []
            for op in ops {
                drawOp(op, in: &ctx, size: size)
            }
        }
        .frame(
            width: node.canvasWidth > 0 ? CGFloat(node.canvasWidth) : nil,
            height: node.canvasHeight > 0 ? CGFloat(node.canvasHeight) : nil
        )

        // Every recognizer here goes through `.gesture`, never
        // `.simultaneousGesture`: a child's `.gesture` wins over ancestor
        // recognizers, so drawing on a canvas inside a `:scroll` does not also
        // scroll the page, and a touch on the canvas does not fire an ancestor's
        // on_tap / swipe. Android's detectDragGestures consumes the drag the same
        // way. With both handlers, tap and drag are composed into ONE gesture on
        // the canvas, so they arbitrate with each other and not with ancestors:
        // a stationary touch fires on_tap (plus the zero-length drag described
        // below); once the finger moves, the tap fails and only the drag fires.
        if let tap = node.onTap, node.onDrag != nil {
            canvas
                .contentShape(Rectangle())
                .gesture(dragGesture.simultaneously(with: TapGesture().onEnded { tap() }))
        } else if node.onDrag != nil {
            canvas.gesture(dragGesture)
        } else if let tap = node.onTap {
            // on_tap: delivered as {:tap, tag}, same as every other tappable node.
            canvas.contentShape(Rectangle()).onTapGesture { tap() }
        } else {
            canvas
        }
    }

    // Finger-drag input for on_drag: a continuous drag recognizer (the iOS
    // analog of Android MobCanvas's detectDragGestures). The Canvas frame is
    // sized to the declared logical units (points), and draw ops are drawn in
    // that same space, so the gesture's local-space location is already in
    // canvas coordinates — no pixel→logical rescale needed (unlike Android,
    // where it is).
    //
    // minimumDistance: 0 is intentional: a finger-drawing canvas wants an
    // immediate response and a stationary tap to register as a single point
    // (a dot). This is a deliberate divergence from Android's
    // detectDragGestures, which has a touch-slop threshold, so a bare tap
    // fires a zero-length began/ended drag on iOS but nothing on Android.
    private var dragGesture: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                // Flip the @State flag only once, on the first sample, so
                // a fast drag does not invalidate the view on every move.
                let phase: String
                if dragging {
                    phase = "dragging"
                } else {
                    dragging = true
                    phase = "began"
                }
                node.onDrag?(
                    value.translation.width, value.translation.height,
                    value.location.x, value.location.y, phase
                )
            }
            .onEnded { value in
                dragging = false
                node.onDrag?(
                    value.translation.width, value.translation.height,
                    value.location.x, value.location.y, "ended"
                )
            }
    }

    private func drawOp(_ op: [String: Any], in ctx: inout GraphicsContext, size: CGSize) {
        guard let opName = op["op"] as? String else { return }

        let color = canvasColor(op["color"])
        let opacity = (op["opacity"] as? Double) ?? 1.0
        let strokeStyle = canvasStrokeStyle(op)
        let isFill = (op["fill"] as? Bool) ?? false

        ctx.opacity = opacity
        defer { ctx.opacity = 1.0 }

        switch opName {
        case "line":
            let path = Path { p in
                p.move(to: CGPoint(x: cgNum(op["x1"]), y: cgNum(op["y1"])))
                p.addLine(to: CGPoint(x: cgNum(op["x2"]), y: cgNum(op["y2"])))
            }
            ctx.stroke(path, with: .color(color), style: strokeStyle)

        case "circle":
            let r = cgNum(op["r"])
            let rect = CGRect(x: cgNum(op["x"]) - r, y: cgNum(op["y"]) - r, width: r * 2, height: r * 2)
            let path = Path(ellipseIn: rect)
            if isFill { ctx.fill(path, with: .color(color)) } else { ctx.stroke(path, with: .color(color), style: strokeStyle) }

        case "ellipse":
            let rx = cgNum(op["rx"])
            let ry = cgNum(op["ry"])
            let rect = CGRect(x: cgNum(op["x"]) - rx, y: cgNum(op["y"]) - ry, width: rx * 2, height: ry * 2)
            let path = Path(ellipseIn: rect)
            if isFill { ctx.fill(path, with: .color(color)) } else { ctx.stroke(path, with: .color(color), style: strokeStyle) }

        case "arc":
            // Mob.Canvas arc convention: degrees, 0° to the right, sweeping clockwise.
            // SwiftUI Path.addArc uses radians; we negate for clockwise from the start.
            let center = CGPoint(x: cgNum(op["x"]), y: cgNum(op["y"]))
            let r = cgNum(op["r"])
            let start = Angle(degrees: cgDouble(op["start_deg"]))
            let end = Angle(degrees: cgDouble(op["end_deg"]))
            let path = Path { p in
                p.addArc(center: center, radius: r, startAngle: start, endAngle: end, clockwise: false)
            }
            ctx.stroke(path, with: .color(color), style: strokeStyle)

        case "rect":
            let rect = CGRect(
                x: cgNum(op["x"]),
                y: cgNum(op["y"]),
                width: cgNum(op["w"]),
                height: cgNum(op["h"])
            )
            let radius = cgNum(op["radius"])
            let path: Path = radius > 0
                ? Path(roundedRect: rect, cornerRadius: radius)
                : Path(rect)
            if isFill { ctx.fill(path, with: .color(color)) } else { ctx.stroke(path, with: .color(color), style: strokeStyle) }

        case "path":
            guard let pts = op["points"] as? [[Double]], !pts.isEmpty else { return }
            let closed = (op["closed"] as? Bool) ?? false
            let path = Path { p in
                p.move(to: CGPoint(x: pts[0][0], y: pts[0][1]))
                for pt in pts.dropFirst() {
                    p.addLine(to: CGPoint(x: pt[0], y: pt[1]))
                }
                if closed || isFill { p.closeSubpath() }
            }
            if isFill { ctx.fill(path, with: .color(color)) } else { ctx.stroke(path, with: .color(color), style: strokeStyle) }

        case "text":
            let str = (op["text"] as? String) ?? ""
            let size = cgNum(op["size"])
            let weight = canvasFontWeight(op["weight"] as? String)
            var text = Text(str).font(.system(size: size, weight: weight))
            if let family = op["family"] as? String, !family.isEmpty {
                text = Text(str).font(.custom(family, size: size).weight(weight))
            }
            let resolved = ctx.resolve(text.foregroundColor(color))
            // Anchor: SwiftUI's draw(at:anchor:) takes a UnitPoint.
            let anchor: UnitPoint = {
                switch op["anchor"] as? String {
                case "center": return .leading  // y stays top; horizontal center handled by switching
                default:       return .topLeading
                }
            }()
            // For horizontal anchor handling we measure first.
            let measured = resolved.measure(in: CGSize(width: CGFloat.infinity, height: CGFloat.infinity))
            let x = cgNum(op["x"])
            let y = cgNum(op["y"])
            let drawX: CGFloat = {
                switch op["anchor"] as? String {
                case "center": return x - measured.width / 2
                case "end":    return x - measured.width
                default:       return x
                }
            }()
            ctx.draw(resolved, at: CGPoint(x: drawX, y: y), anchor: .topLeading)
            _ = anchor // anchor variable unused after switching to manual offset; kept to document intent

        case "image":
            guard let src = op["source"] as? String else { return }
            if let img = UIImage(named: src) {
                let rect = CGRect(
                    x: cgNum(op["x"]),
                    y: cgNum(op["y"]),
                    width: cgNum(op["w"]),
                    height: cgNum(op["h"])
                )
                ctx.draw(Image(uiImage: img), in: rect)
            }

        default:
            break
        }
    }
}

// ── Canvas helpers ───────────────────────────────────────────────────────────

private func cgNum(_ value: Any?) -> CGFloat {
    if let d = value as? Double { return CGFloat(d) }
    if let i = value as? Int { return CGFloat(i) }
    if let n = value as? NSNumber { return CGFloat(n.doubleValue) }
    return 0
}

private func cgDouble(_ value: Any?) -> Double {
    if let d = value as? Double { return d }
    if let i = value as? Int { return Double(i) }
    if let n = value as? NSNumber { return n.doubleValue }
    return 0
}

private func canvasColor(_ value: Any?) -> Color {
    // Pre-resolved ARGB integer from the renderer, or hex string fallback.
    if let argb = value as? Int {
        let a = Double((argb >> 24) & 0xFF) / 255.0
        let r = Double((argb >> 16) & 0xFF) / 255.0
        let g = Double((argb >>  8) & 0xFF) / 255.0
        let b = Double((argb >>  0) & 0xFF) / 255.0
        return Color(red: r, green: g, blue: b, opacity: a)
    }
    if let n = value as? NSNumber {
        return canvasColor(n.intValue)
    }
    if let hex = value as? String, hex.hasPrefix("#") {
        let scanner = Scanner(string: String(hex.dropFirst()))
        var rgb: UInt64 = 0
        if scanner.scanHexInt64(&rgb) {
            let r = Double((rgb >> 16) & 0xFF) / 255.0
            let g = Double((rgb >>  8) & 0xFF) / 255.0
            let b = Double((rgb >>  0) & 0xFF) / 255.0
            return Color(red: r, green: g, blue: b)
        }
    }
    return Color.black
}

private func canvasStrokeStyle(_ op: [String: Any]) -> StrokeStyle {
    let width = cgNum(op["width"])
    let cap: CGLineCap = {
        switch op["cap"] as? String {
        case "round":  return .round
        case "square": return .square
        default:       return .butt
        }
    }()
    let join: CGLineJoin = {
        switch op["join"] as? String {
        case "round": return .round
        case "bevel": return .bevel
        default:      return .miter
        }
    }()
    let dash: [CGFloat] = (op["dash"] as? [Any])?.compactMap { cgNum($0) } ?? []
    return StrokeStyle(
        lineWidth: width > 0 ? width : 1,
        lineCap: cap,
        lineJoin: join,
        dash: dash
    )
}

private func canvasFontWeight(_ name: String?) -> Font.Weight {
    switch name {
    case "thin":     return .thin
    case "light":    return .light
    case "medium":   return .medium
    case "semibold": return .semibold
    case "bold":     return .bold
    default:         return .regular
    }
}

// ── Tab bar ───────────────────────────────────────────────────────────────────

private struct MobTabView: View {
    let node: MobNode
    let tabs: [[String: Any]]

    var body: some View {
        let activeId = node.activeTab ?? (tabs.first?["id"] as? String ?? "")
        TabView(selection: Binding(
            get: { activeId },
            set: { newId in node.onTabSelect?(newId) }
        )) {
            // Keyed on the tab's own id, not on position. This ForEach does
            // iterate child nodes (the subscript below), so toggling a
            // conditional tab shifted every later tab's whole content subtree
            // into its neighbour's identity — text-field buffers and scroll
            // positions discarded, and every named node in those subtrees
            // re-registered with the frame registry.
            ForEach(mobIdentifiedTabs(tabs)) { item in
                let index = item.index
                let tab = item.tab
                if index < node.childNodes.count {
                    let child = node.childNodes[index]
                    MobNodeView(node: child)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .background(child.backgroundColor.map { Color($0) } ?? Color.clear)
                        .tabItem {
                            Label(
                                tab["label"] as? String ?? "",
                                systemImage: sfSymbolName(tab["icon"] as? String ?? "circle")
                            )
                        }
                        .tag(tab["id"] as? String ?? "\(index)")
                        .ignoresSafeArea(.container, edges: .bottom)
                }
            }
        }
    }
}

// ── Video player ─────────────────────────────────────────────────────────────

private struct MobVideoPlayer: UIViewControllerRepresentable {
    let src: String
    let autoplay: Bool
    let loop: Bool
    let controls: Bool

    // MOB-129 keeps a navigated-away screen mounted, so without this a parked
    // video keeps playing — audio included — behind the screen the user is
    // actually looking at.
    @Environment(\.mobScreenIsActive) private var isActive

    private func makePlayer() -> AVPlayer {
        let url: URL
        if src.hasPrefix("http://") || src.hasPrefix("https://") {
            url = URL(string: src)!
        } else {
            url = URL(fileURLWithPath: src)
        }
        let player = AVPlayer(url: url)
        if loop {
            NotificationCenter.default.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime,
                object: player.currentItem, queue: .main) { _ in
                player.seek(to: .zero)
                player.play()
            }
        }
        return player
    }

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let vc = AVPlayerViewController()
        let player = makePlayer()
        vc.player = player
        vc.showsPlaybackControls = controls
        context.coordinator.src = src
        if autoplay { player.play() }
        return vc
    }

    final class Coordinator {
        /// Whether the player was actually playing at the moment its screen was
        /// parked, and so should resume on return.
        ///
        /// Deliberately not "did a park happen". Resuming on `autoplay` alone
        /// undoes a pause the user made before navigating away: park sees an
        /// already-paused player and does nothing, and the return sees
        /// `autoplay && .paused` and starts it. What matters is the state the
        /// player was in, not how it got parked.
        var wasPlaying = false

        /// The `src` the current player was built for.
        ///
        /// Two-slot presentation deliberately preserves view identity across
        /// *different* screens: screen C is written into the slot screen A
        /// left, so C's video representable can be A's, coordinator and all.
        /// `makeUIViewController` does not run again, so without this the
        /// player is never rebuilt and C shows A's video — and, because
        /// `wasPlaying` came from A being parked, plays it unbidden with audio.
        var src: String?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func updateUIViewController(_ vc: AVPlayerViewController, context: Context) {
        // Pause on park; resume only what was playing itself. A video the user
        // had paused stays paused, and one that never autoplayed does not start
        // just because the screen came back.
        // A changed `src` means this is a different video in a recycled view.
        // Rebuild rather than resume: the old player belongs to another screen,
        // and so does anything `wasPlaying` remembers about it.
        if context.coordinator.src != src {
            context.coordinator.src = src
            context.coordinator.wasPlaying = false
            let rebuilt = makePlayer()
            vc.player = rebuilt
            vc.showsPlaybackControls = controls
            if autoplay && isActive { rebuilt.play() }
            return
        }

        guard let player = vc.player else { return }

        // Pause on park; resume only what was playing when it was parked.
        //
        // Two separate traps here. Gating the resume on `isActive` alone
        // restarts the video on every render, because this runs on every
        // SwiftUI update of the active screen and a fresh node graph arrives on
        // every BEAM render. And gating it on `autoplay` undoes a pause the
        // user made before navigating away — the park finds it already paused
        // and does nothing, the return finds `autoplay && .paused` and plays
        // it. Recording what the player was doing avoids both.
        if isActive {
            if context.coordinator.wasPlaying {
                context.coordinator.wasPlaying = false
                if player.timeControlStatus == .paused { player.play() }
            }
        } else if player.timeControlStatus != .paused {
            context.coordinator.wasPlaying = true
            player.pause()
        }
    }
}

// ── Camera preview ────────────────────────────────────────────────────────

// Custom UIView whose backing layer is an AVCaptureVideoPreviewLayer.
// UIKit automatically keeps the layer frame in sync with the view bounds —
// no manual frame management required.
private class CameraPreviewUIView: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    var cameraLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
}

private struct MobCameraPreviewView: UIViewRepresentable {
    let facing: String

    func makeUIView(context: Context) -> CameraPreviewUIView {
        let view = CameraPreviewUIView()
        view.backgroundColor = .black
        view.cameraLayer.videoGravity = .resizeAspectFill
        // Connect immediately if the session is already running.
        view.cameraLayer.session = g_preview_session
        rotatePreviewConnection(view: view)
        // Observe future session changes (start, stop, facing swap).
        context.coordinator.startObserving(view: view)
        return view
    }

    // Pin the preview to portrait so what the user sees matches the
    // upright frame we ship to the model. Without this, the sensor's
    // landscape-native output renders sideways in a portrait UI.
    private func rotatePreviewConnection(view: CameraPreviewUIView) {
        guard let conn = view.cameraLayer.connection else { return }
        if #available(iOS 17.0, *) {
            if conn.isVideoRotationAngleSupported(90) {
                conn.videoRotationAngle = 90
            }
        } else if conn.isVideoOrientationSupported {
            conn.videoOrientation = .portrait
        }
    }

    func updateUIView(_ view: CameraPreviewUIView, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator() }

    class Coordinator: NSObject {
        private var observer: NSObjectProtocol?
        private weak var hostView: CameraPreviewUIView?

        func startObserving(view: CameraPreviewUIView) {
            hostView = view
            observer = NotificationCenter.default.addObserver(
                forName: .mobCameraSessionChanged,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                guard let view = self?.hostView else { return }
                view.cameraLayer.session = g_preview_session
                if let conn = view.cameraLayer.connection {
                    if #available(iOS 17.0, *) {
                        if conn.isVideoRotationAngleSupported(90) {
                            conn.videoRotationAngle = 90
                        }
                    } else if conn.isVideoOrientationSupported {
                        conn.videoOrientation = .portrait
                    }
                }
            }
        }

        deinit {
            if let obs = observer { NotificationCenter.default.removeObserver(obs) }
        }
    }
}

extension Notification.Name {
    static let mobCameraSessionChanged = Notification.Name("MobCameraSessionChanged")
}

// ── WebView ───────────────────────────────────────────────────────────────────

private let kMobJsShimSwift =
    "(function(){" +
    "if(window.mob)return;" +
    "var _h=[];" +
    "window.mob={" +
      "send:function(d){window.webkit.messageHandlers.mob.postMessage(JSON.stringify(d));}," +
      "onMessage:function(h){_h.push(h);return function(){_h=_h.filter(function(x){return x!==h;});};}," +
      "_dispatch:function(j){try{var d=JSON.parse(j);_h.forEach(function(h){h(d);});}catch(e){}}" +
    "};" +
    "})();"

private struct MobWebView: View {
    let node: MobNode

    var body: some View {
        let request = MobWebViewRequest(url: node.webViewUrl, allow: node.webViewAllow)
        VStack(spacing: 0) {
            if let title = node.webViewTitle {
                Text(title)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 4)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if !request.isIdle {
                MobWKWebView(request: request)
                    .id(request)
            }
        }
    }
}

private struct MobWKWebView: UIViewRepresentable {
    let request: MobWebViewRequest
    // Whether this WebView's screen is the one on show rather than the one the
    // two-slot presenter keeps parked: the webview NIFs act on the shown one.
    @Environment(\.mobScreenIsActive) private var isActive
    // The window scene this tree was built for (MOB-245). Captured here, not
    // read from webView.window in a callback: that is nil before the view is
    // attached (the first load starts in makeUIView) and while it is torn down.
    @Environment(\.mobSceneId) private var sceneId

    func makeCoordinator() -> Coordinator { Coordinator(request: request) }

    func makeUIView(context: Context) -> WKWebView {
        context.coordinator.sceneId = sceneId
        let config = WKWebViewConfiguration()
        // Media plays where the page puts it (an inline embed stays in its
        // card, as on Android) instead of jumping to fullscreen, when the page
        // asks for it (`playsinline`). Requiring a user gesture to start (`.all`) is already the iOS default; it is set
        // here so the behaviour is explicit.
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = .all
        config.userContentController.add(context.coordinator, name: "mob")
        let shim = WKUserScript(source: kMobJsShimSwift,
                                injectionTime: .atDocumentStart,
                                forMainFrameOnly: true)
        config.userContentController.addUserScript(shim)
        let wv = WKWebView(frame: .zero, configuration: config)
        wv.navigationDelegate = context.coordinator
        mob_webview_attach(wv, isActive)
        context.coordinator.lifecycle.apply { action in
            switch action {
            case .idle:
                break
            case let .load(url):
                wv.load(URLRequest(url: url))
            case let .block(url):
                mobWithSceneId(context.coordinator.sceneId) {
                    mob_deliver_webview_blocked($0, url)
                }
            }
        }
        return wv
    }

    func updateUIView(_ wv: WKWebView, context: Context) {
        mob_webview_attach(wv, isActive)
        context.coordinator.sceneId = sceneId
    }

    static func dismantleUIView(_ wv: WKWebView, coordinator: Coordinator) {
        coordinator.lifecycle.release {
            mob_webview_attach(wv, false)
            wv.stopLoading()
            wv.navigationDelegate = nil
            let content = wv.configuration.userContentController
            content.removeScriptMessageHandler(forName: "mob")
            content.removeAllUserScripts()
            wv.removeFromSuperview()
        }
    }

    class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        let lifecycle: MobWebViewLifecycle
        var sceneId: String?
        init(request: MobWebViewRequest) {
            lifecycle = MobWebViewLifecycle(request: request)
        }

        // JS → Elixir: window.mob.send(data) arrives here. Delegates to
        // mob_deliver_webview_message() in mob_nif.m with the window scene this
        // WebView's tree was built for, so the message reaches that window's
        // screen (MOB-245). A message from an iframe is dropped (MOB-634).
        func userContentController(_ ucc: WKUserContentController,
                                   didReceive message: WKScriptMessage) {
            let frame = message.frameInfo
            switch MobWebViewScriptMessage(name: message.name, body: message.body,
                                           isMainFrame: frame.isMainFrame) {
            case let .deliver(json):
                mobWithSceneId(sceneId) { mob_deliver_webview_message($0, json) }
            case .dropFromIframe:
                let origin = frame.securityOrigin
                let port = origin.port == 0 ? "" : ":\(origin.port)"
                NSLog("[Mob] webview: dropped a message from the iframe at %@://%@%@",
                      origin.protocol, origin.host, port)
            case .ignore:
                break
            }
        }

        // URL whitelist enforcement.
        func webView(_ wv: WKWebView,
                     decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard let url = action.request.url?.absoluteString else {
                decisionHandler(.allow); return
            }
            if lifecycle.request.allows(url) {
                decisionHandler(.allow)
            } else {
                decisionHandler(.cancel)
                mobWithSceneId(sceneId) { mob_deliver_webview_blocked($0, url) }
            }
        }
    }
}

// ── Input component views ──────────────────────────────────────────────────

private struct MobTextField: View {
    let node: MobNode
    let placeholder: String
    let initialText: String
    @Environment(\.mobScreenIsActive) private var isActive
    @State private var text: String
    // See MobToggle. Covers the controlled-input sync below as well as the
    // activation re-seed: both write `text` programmatically, and reporting
    // either back to the BEAM echoes a value the BEAM just sent.
    @FocusState private var isFocused: Bool
    // The UIKit field's focus. A @FocusState bound to no `.focused` view is
    // reset by SwiftUI on the next update, so routing the UIKit field through
    // `isFocused` resigned the keyboard after every keystroke.
    @State private var uikitFocused = false
    // Last value delivered to on_change. The UIKit field flushes its final
    // committed text before blur; this state deduplicates that flush against
    // ordinary editingChanged callbacks in either order.
    @State private var lastSentText: String
    // Return/Done can deliver blur in the same final-event transaction. Skip
    // the ensuing focus observer so blur remains exactly-once.
    @State private var finalizedBeforeBlur = false

    private var focused: Bool { isFocused || uikitFocused }

    private func dropFocus() {
        isFocused = false
        uikitFocused = false
    }

    init(node: MobNode, placeholder: String, initialText: String) {
        self.node = node
        self.placeholder = placeholder
        self.initialText = initialText
        _text = State(initialValue: initialText)
        _lastSentText = State(initialValue: initialText)
    }

    private var keyboardType: UIKeyboardType {
        switch node.keyboardTypeStr {
        case "number":  return .numberPad
        case "decimal": return .decimalPad
        case "email":   return .emailAddress
        case "phone":   return .phonePad
        case "url":     return .URL
        default:        return .default
        }
    }

    private var submitLabel: SubmitLabel {
        switch node.returnKeyStr {
        case "next":   return .next
        case "go":     return .go
        case "search": return .search
        case "send":   return .send
        default:       return .done
        }
    }

    private var returnKeyType: UIReturnKeyType {
        switch node.returnKeyStr {
        case "next":   return .next
        case "go":     return .go
        case "search": return .search
        case "send":   return .send
        default:       return .done
        }
    }

    // Maps the `text_content_type` prop into UITextContentType. Only the values
    // we've had a concrete ask for are enumerated; adding a case here + a native
    // format test is trivial when a new value shows up. Empty string / unknown =
    // nil (no hint, iOS's default heuristic).
    //
    // one_time_code: the flagship pairing. Set on a text field, iOS surfaces an
    //   SMS-received code in the QuickType bar above the keyboard. Pairs with
    //   mob_sms's SMS Retriever on Android for a cross-platform OTP flow.
    private var textContentType: UITextContentType? {
        switch node.textContentTypeStr {
        case "one_time_code":  return .oneTimeCode
        case "username":       return .username
        case "password":       return .password
        case "email_address":  return .emailAddress
        case "telephone_number": return .telephoneNumber
        default:               return nil
        }
    }

    // The placeholder in the theme's placeholder_color. A plain-string title
    // would draw in the system's placeholder grey whatever the theme says.
    private var prompt: Text {
        let prompt = Text(placeholder)
        guard let color = node.placeholderColor else { return prompt }
        return prompt.foregroundColor(Color(color))
    }

    private var textColor: Color {
        let color = node.textColor.map { Color($0) } ?? Color.primary
        // Dimmed like Android's disabled text (38% of the text colour).
        return node.disabled ? color.opacity(0.38) : color
    }

    // The caret follows the text unless told otherwise, as on Android, so a
    // field with transparent text (the OTP overlay) shows no caret over the
    // slots drawn behind it. nil keeps the system accent.
    private var caretColor: Color? {
        (node.caretColor ?? node.textColor).map { Color($0) }
    }

    @ViewBuilder
    private var field: some View {
        // `caret: "end"` needs the UIKit field (no SwiftUI selection before
        // iOS 18; this targets 17), and so does a single-line `max_length`: a
        // SwiftUI rollback in onChange can leave the extra character on screen.
        if node.onCompose != nil || node.caretAtEnd || (node.maxLength > 0 && node.textFieldLines <= 1) {
            MobComposingTextField(
                node: node,
                placeholder: placeholder,
                keyboardType: keyboardType,
                returnKeyType: returnKeyType,
                textContentType: textContentType,
                text: $text,
                isFocused: uikitFocused,
                onBeginEditing: {
                    uikitFocused = true
                    node.onFocus?()
                },
                onFinalize: { finalText, submit, blur in
                    let changed = finalText != lastSentText
                    if changed { lastSentText = finalText }
                    node.onFinalizeText?(finalText, changed, submit, blur)
                    uikitFocused = !blur
                }
            )
        } else if node.isSecure {
            SecureField(text: $text, prompt: prompt) { Text(placeholder) }
                .focused($isFocused)
        } else if node.textFieldLines > 1 {
            // Return inserts a newline here, so on_submit is single-line only,
            // as on Android.
            TextField(text: $text, prompt: prompt, axis: .vertical) { Text(placeholder) }
                .lineLimit(node.textFieldLines, reservesSpace: true)
                .focused($isFocused)
        } else {
            TextField(text: $text, prompt: prompt) { Text(placeholder) }
                .focused($isFocused)
        }
    }

    var body: some View {
        field
            // No platform chrome: the background, border and radius below
            // come from the node, which the renderer fills from the theme.
            // `.roundedBorder` drew a white system field on every theme and
            // ignored all four colour props (MOB-237).
            .textFieldStyle(.plain)
            .font(node.resolvedFont)
            .kerning(node.letterSpacing)
            .foregroundStyle(textColor)
            .tint(caretColor)
            .multilineTextAlignment(node.textAlignEnum)
            .disabled(node.disabled)
            .keyboardType(keyboardType)
            .textContentType(textContentType)
            .textInputAutocapitalization(node.uppercase ? .characters : (node.keyboardTypeStr == "email" || node.keyboardTypeStr == "url" || node.autocapitalizeNone) ? .never : nil)
            .autocorrectionDisabled(node.uppercase || node.keyboardTypeStr == "email" || node.keyboardTypeStr == "url" || node.autocorrectOff)
            .ifLet(node.accessibilityLabel) { view, label in view.accessibilityLabel(label) }
            .submitLabel(submitLabel)
            .onSubmit {
                let changed = text != lastSentText
                if changed { lastSentText = text }
                let closes = node.returnKeyStr != "next"
                node.onFinalizeText?(text, changed, true, closes)
                if closes {
                    finalizedBeforeBlur = true
                    dropFocus()
                }
            }
            // See MobToggle: only focused changes are user edits. Remember the
            // last delivered value so the UIKit field's final pre-blur flush
            // is exactly-once even if editingChanged races it.
            .onChange(of: text) { oldValue, newValue in
                // Rewriting `text` re-enters this handler, which reports the uppercased value.
                if node.uppercase {
                    let value = newValue.uppercased()
                    if value != newValue {
                        text = value
                        return
                    }
                }
                // Multi-line `max_length` (single-line is the UIKit field's):
                // reject a lengthening user edit, as the UIKit delegate does.
                // Programmatic re-seeds set lastSentText before writing text,
                // so deduplication—not current focus—is what distinguishes
                // them. A final user edit can be observed after focus ends.
                if node.maxLength > 0, focused,
                   newValue.utf16.count > node.maxLength,
                   newValue.utf16.count > oldValue.utf16.count {
                    text = oldValue
                    return
                }
                if newValue != lastSentText {
                    lastSentText = newValue
                    node.onChangeStr?(newValue)
                }
            }
            // SwiftUI-backed fields report focus here. The UIKit-backed field
            // reports begin/final-text/end from one delegate turn above.
            .onChange(of: isFocused) { _, focused in
                if focused {
                    node.onFocus?()
                } else if finalizedBeforeBlur {
                    finalizedBeforeBlur = false
                } else {
                    let changed = text != lastSentText
                    if changed { lastSentText = text }
                    node.onFinalizeText?(text, changed, false, true)
                }
            }
            // Sync from parent when the `value:` prop changes externally —
            // but only if the user isn't actively typing (which would yank
            // the cursor and overwrite their in-flight edits). This is the
            // controlled-input fix for the case where Elixir code updates
            // the bound value via Mob.Socket.assign without user input.
            .onChange(of: initialText) { _, newValue in
                if !focused {
                    lastSentText = newValue
                    if text != newValue { text = newValue }
                }
            }
            // Re-seed when this screen becomes active. The watcher above fires
            // on a VALUE change, and slots alternate, so screen C reuses screen
            // A's view identities — if both fields carry `""`, the default for
            // an uncontrolled input, the value never changes and C shows what
            // was typed on A. `secure: true` renders a SecureField, so that is
            // a password crossing screens, not just a stale string.
            //
            // Focus is dropped too: a field that had the keyboard on the
            // outgoing screen must not arrive focused on the incoming one.
            .onChange(of: isActive) { _, nowActive in
                guard nowActive else {
                    dropFocus()
                    return
                }

                lastSentText = initialText
                if text != initialText {
                    text = initialText
                }
            }
            .frame(maxWidth: .infinity)
            .padding(node.paddingEdgeInsets)
            .background(
                RoundedRectangle(cornerRadius: node.cornerRadius)
                    .fill(node.backgroundColor.map { Color($0) } ?? Color.clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: node.cornerRadius)
                    .stroke(node.borderColor.map { Color($0) } ?? Color.clear,
                            lineWidth: node.borderWidth)
                    .allowsHitTesting(false)
            )
            // Only contribute keyboard-toolbar items when THIS field is
            // focused. Without the `if focused` guard, every MobTextField
            // on the screen contributes its own Done button to the shared
            // keyboard accessory toolbar — producing N stacked Done buttons
            // when there are N fields visible. Guarded, only the focused
            // field's button shows.
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    if focused {
                        Spacer()
                        Button("Done") { dropFocus() }
                    }
                }
            }
    }
}

private struct MobToggle: View {
    let node: MobNode
    @Environment(\.mobScreenIsActive) private var isActive
    @State private var isOn: Bool
    init(node: MobNode) {
        self.node = node
        _isOn = State(initialValue: node.checked)
    }

    var body: some View {
        let label = node.text ?? ""
        Toggle(label, isOn: $isOn)
            // Report only what the user did. A re-seed assigns the BEAM's own
            // value, so it compares equal and stays silent; a tap never does.
            // This replaced a `seeding` latch, which was order-dependent: two
            // programmatic writes straddling one SwiftUI pass left it armed for
            // the wrong write and echoed a change the user never made.
            .onChange(of: isOn) { _, newValue in
                if newValue != node.checked { node.onChangeBool?(newValue) }
            }
            // Re-seed when this screen becomes active, not only when the value
            // changes. `onChange(of:)` fires on a VALUE change, and slots
            // alternate, so screen C reuses screen A's view identities — if
            // both have `checked == false`, the default, the value never
            // changes and C silently inherits whatever the user toggled on A.
            // That is the common case, not an edge one.
            .onChange(of: isActive) { _, nowActive in
                if nowActive, node.checked != isOn {
                    isOn = node.checked
                }
            }
            // Still needed for a BEAM-driven change while the screen is up.
            //
            // `State(initialValue:)` runs once per view identity, and before
            // MOB-129 a navigation destroyed every identity, so arriving on a
            // new screen always re-seeded. Two-slot presentation keeps
            // identities alive across navigation, so without this a toggle
            // inherits the state of whatever toggle sat at the same position on
            // the screen that last occupied this slot — which is the screen two
            // navigations back, not one.
            //
            // `lib/mob/socket.ex` raises ArgumentError on `transition: :none`
            // for exactly this hazard; MOB-129 made it the default path.
            .onChange(of: node.checked) { _, fromBeam in
                if fromBeam != isOn {
                    isOn = fromBeam
                }
            }
            // No label (MOB-569): only the switch, hugging it. The stock Toggle
            // keeps its label + spacer layout even for "", so it filled the row.
            .ifLet(label.isEmpty ? () : nil) { view, _ in view.labelsHidden() }
            // A `width` sizes the toggle; without it the Toggle is greedy, and
            // a row beside a text label gave the label only half the width.
            .ifLet(node.fixedWidth > 0 ? CGFloat(node.fixedWidth) : nil) { view, width in
                view.labelsHidden().frame(width: width, alignment: .trailing)
            }
            .ifLet(node.fixedWidth > 0 ? nil : ()) { view, _ in
                view.frame(maxWidth: label.isEmpty ? nil : .infinity, alignment: .leading)
            }
            // issues.md #8: SwiftUI's Toggle("Label", …) initializer does
            // not propagate the label string into the underlying control's
            // accessibilityLabel — the AX tree exposes the visual Text as
            // a separate node and the Switch as a button with empty label.
            // Setting it here lets `Mob.Test.toggle(node, "Notifications")`
            // find the toggle via plain label match.
            .accessibilityLabel(label)
    }
}

private struct MobSlider: View {
    let node: MobNode
    @Environment(\.mobScreenIsActive) private var isActive
    // See MobToggle: distinguishes a programmatic re-seed from a user drag, so
    // arriving at a screen does not report a `change` the user never made.
    @State private var value: Double

    init(node: MobNode) {
        self.node = node
        let initial = node.value.isNaN ? node.minValue : node.value
        _value = State(initialValue: initial)
    }

    var body: some View {
        // issues.md #7: SwiftUI's plain Slider doesn't emit AX adjustable
        // actions unless `.accessibilityAdjustableAction` is attached. Without
        // it, VoiceOver users (and `Mob.Test.adjust_slider/4` which calls the
        // same AX API) see :ok back from increment/decrement but the value
        // never changes. Default step is (max - min) / 10 — the same default
        // VoiceOver picks for native UISlider when no explicit step is set.
        let step = (node.maxValue - node.minValue) / 10.0
        Slider(value: $value, in: node.minValue...node.maxValue)
            // See MobToggle: compare against the BEAM's value rather than
            // latching, so a re-seed is silent by construction.
            .onChange(of: value) { _, newValue in
                if newValue != node.value { node.onChangeFloat?(newValue) }
            }
            // Re-seed on activation. See MobToggle: a value-change watcher
            // alone misses the common case where both screens carry the same
            // value, which is exactly when the stale one is invisible.
            .onChange(of: isActive) { _, nowActive in
                if nowActive, node.value != value {
                    value = node.value
                }
            }
            // Still needed for a BEAM-driven change while the screen is up.
            .onChange(of: node.value) { _, fromBeam in
                if fromBeam != value {
                    value = fromBeam
                }
            }
            .tint(node.color.map { Color($0) } ?? Color.accentColor)
            .frame(maxWidth: .infinity)
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment:
                    value = Swift.min(value + step, node.maxValue)
                    node.onChangeFloat?(value)
                case .decrement:
                    value = Swift.max(value - step, node.minValue)
                    node.onChangeFloat?(value)
                @unknown default:
                    break
                }
            }
    }
}

// MobSheetView — native modal bottom sheet. Presentation state
// (`isPresented`, `dismissSent`, `dismissedByPark`, `contentMetrics`) lives
// in this view's @State, which SwiftUI keeps for one view identity. An
// authored `nativeViewId` applies `.id` at the `.sheet` call site, so that
// identity is the sheet's `:id`: the same id keeps the state across a
// rerender, and a different id presents fresh. `.id` inside `body` does not
// reset this struct's @State. Without an id, identity stays the slot.
//
// Replacing an open sheet tears this view down, and SwiftUI then runs the
// old `.sheet`'s `onDismiss` (seen on the iOS simulator, about half a second
// later). `lifetime` is a class captured in `body`, so that callback reads
// the flag of the view that built it; this view's @State is no longer
// installed by then. The zero-size anchor clears the flag in `.onDisappear`.
// A dismiss that arrives while the flag is clear is held, not dropped: a
// view that is only hidden (its TabView tab deselected while the sheet is
// up) appears again and delivers it from `.onAppear`, and a torn-down view
// never appears again, so its late dismiss is never delivered. A swipe
// leaves the anchor mounted, so the dismiss is delivered once. A park only
// sets `dismissedByPark`.

// Measured intrinsic content height plus the bottom safe-area inset that
// applies *inside* the sheet. `.presentationDetents(.height(x))` sets the
// sheet's TOTAL height, but the content region is inset by the home indicator,
// so a detent of exactly the content height leaves the last rows under it and
// makes a sheet that should fit exactly scroll instead.
private struct MobSheetContentMetrics: Equatable {
    var height: CGFloat = 0
    var bottomInset: CGFloat = 0
}

private struct MobSheetContentHeightKey: PreferenceKey {
    static var defaultValue = MobSheetContentMetrics()

    static func reduce(value: inout MobSheetContentMetrics, nextValue: () -> MobSheetContentMetrics) {
        let next = nextValue()
        value = MobSheetContentMetrics(
            height: max(value.height, next.height),
            bottomInset: max(value.bottomInset, next.bottomInset)
        )
    }
}

// 0 means "root geometry not read yet". Distinguishing unknown from a real
// measurement matters: defaulting to a small number collapsed the first
// presentation of every content sheet to a hairline.
private struct MobAvailableSheetHeightKey: EnvironmentKey {
    static let defaultValue: CGFloat = 0
}

/// Whether the screen this view belongs to is the one the user is looking at.
///
/// Before MOB-129 there was no such thing: a navigation destroyed the outgoing
/// tree, so "not active" and "not alive" were the same state and nothing needed
/// to ask. Two-slot presentation keeps the outgoing screen mounted, which makes
/// the distinction real and makes several widgets wrong by default — a parked
/// video keeps playing, a parked sheet stays presented on the window, a parked
/// GPU view keeps rendering at 60 fps.
///
/// Defaults to `true` so anything rendered outside a slot (the startup and
/// error branches) behaves as before.
///
/// Internal rather than private: `MobGpuView.swift` is a separate file and
/// reads this to pause a parked Metal view, and `private` at file scope is
/// fileprivate in Swift. Note `swiftc -parse` does not do cross-file access
/// checking, so getting this wrong type-checks locally and fails the build.
struct MobScreenIsActiveKey: EnvironmentKey {
    static let defaultValue: Bool = true
}

/// Whether frame trackers in this tree write to the element frame registry,
/// which belongs to the default window scene (MOB-245). Set by `MobRootView`.
struct MobTracksFramesKey: EnvironmentKey {
    static let defaultValue: Bool = true
}

/// The window scene id this tree is shown in (MOB-245): the root view's model's
/// `sceneId`, nil before any scene exists. Set by `MobRootView`.
private struct MobSceneIdKey: EnvironmentKey {
    static let defaultValue: String? = nil
}

extension EnvironmentValues {
    var mobScreenIsActive: Bool {
        get { self[MobScreenIsActiveKey.self] }
        set { self[MobScreenIsActiveKey.self] = newValue }
    }

    var mobTracksFrames: Bool {
        get { self[MobTracksFramesKey.self] }
        set { self[MobTracksFramesKey.self] = newValue }
    }
}

private extension EnvironmentValues {
    var mobAvailableSheetHeight: CGFloat {
        get { self[MobAvailableSheetHeightKey.self] }
        set { self[MobAvailableSheetHeightKey.self] = newValue }
    }

    var mobSceneId: String? {
        get { self[MobSceneIdKey.self] }
        set { self[MobSceneIdKey.self] = newValue }
    }
}

// A class, like MobFrameBox: the dismiss callback can run after this view is
// gone, and the flags have to stay readable across that teardown.
private final class MobSheetLifetime {
    var active = true
    // A dismiss that arrived while `active` was false.
    var pendingDismiss = false
}

private struct MobSheetView: View {
    let node: MobNode
    @Environment(\.mobAvailableSheetHeight) private var availableHeight
    @Environment(\.mobScreenIsActive) private var isActive
    // Starts false and is set from the anchor's first `.onAppear`, not at
    // init. A sheet that replaces an open one under a different `:id` is
    // inserted in the same update that removes its predecessor; asking for
    // the presentation in that update put the new sheet up at the system
    // default (full height, no drag indicator) instead of its detents.
    @State private var isPresented = false
    @State private var appeared = false
    @State private var dismissSent = false
    // Set when a park dismissed the sheet, so the resume can put it back and
    // the dismiss is not reported to the BEAM as a user action.
    @State private var dismissedByPark = false
    @State private var lifetime = MobSheetLifetime()
    // nil until the content has actually been measured. A numeric sentinel
    // here is what produced a 1pt sheet on first presentation: content can
    // only be measured after the sheet is up, so the first detent was
    // computed from the sentinel.
    @State private var contentMetrics: MobSheetContentMetrics?

    var body: some View {
        // Capture the instance: a late callback must read the flag of the
        // view that built it, not this view's @State after teardown.
        let lifetime = lifetime
        Color.clear
            .frame(width: 0, height: 0)
            .onAppear {
                lifetime.active = true
                if lifetime.pendingDismiss {
                    lifetime.pendingDismiss = false
                    sendDismissOnce()
                }
                guard !appeared else { return }
                appeared = true
                if isActive {
                    isPresented = true
                } else {
                    // Mounted on a parked screen: present on resume.
                    dismissedByPark = true
                }
            }
            .onDisappear { lifetime.active = false }
            .sheet(isPresented: $isPresented, onDismiss: {
                guard lifetime.active else {
                    if !dismissedByPark { lifetime.pendingDismiss = true }
                    return
                }
                sendDismissOnce()
            }) {
                sheetContent
            }
            // Dismiss while parked, re-present on return.
            //
            // MOB-129 keeps the outgoing screen mounted, and `.sheet` presents
            // on the WINDOW rather than inside the slot — so the slot's
            // `.allowsHitTesting(false)` does not reach it. A screen parked
            // with a sheet up would leave that sheet visible AND interactive
            // over the incoming screen, or make UIKit refuse the incoming
            // screen's own presentation.
            //
            // `dismissedByPark` keeps the two dismissals apart. A park is not a
            // user action, so it must not send `on_dismiss` — the BEAM still
            // believes the sheet is open, which is right, because it is coming
            // back.
            .onChange(of: isActive) { _, nowActive in
                if nowActive {
                    if dismissedByPark {
                        dismissedByPark = false
                        isPresented = true
                    }
                } else if isPresented {
                    dismissedByPark = true
                    isPresented = false
                }
            }
    }

    private func sendDismissOnce() {
        // A park dismissal is bookkeeping, not the user closing the sheet.
        if dismissedByPark { return }

        guard !dismissSent else { return }
        dismissSent = true
        node.onDismiss?()
    }

    private var contentDetent: [String: Any]? {
        node.sheetDetents?.compactMap { $0 as? [String: Any] }
            .first { $0["type"] as? String == "content" }
    }

    /// Ceiling for the sheet. `availableHeight` is 0 until the root has
    /// reported geometry; treat that as "no ceiling known yet" rather than
    /// clamping to it, so an unmeasured root can never collapse the sheet.
    private var maximumHeight: CGFloat {
        let configured = (contentDetent?["max_height"] as? NSNumber).map { CGFloat(truncating: $0) }

        switch (configured, availableHeight > 0) {
        case let (.some(limit), true): return min(limit, availableHeight)
        case let (.some(limit), false): return limit
        case (.none, true): return availableHeight
        case (.none, false): return .greatestFiniteMagnitude
        }
    }

    /// Total sheet height for the detent: measured content plus the sheet's
    /// own bottom safe-area inset, capped. nil while unmeasured.
    private var limitedContentHeight: CGFloat? {
        guard let metrics = contentMetrics, metrics.height > 0 else { return nil }
        return max(1, min(metrics.height + metrics.bottomInset, maximumHeight))
    }

    private var sheetBody: some View {
        VStack(spacing: 0) {
            ForEach(mobIdentifiedChildren(node.childNodes)) { item in
                MobNodeView(node: item.node)
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .padding(node.paddingEdgeInsets)
        // The sheet node's `clip_width` / `clip_height` cut its content
        // (MobNodeView skips the sheet's zero-size anchor). On the content
        // itself, inside any ScrollView, so the fraction is of the content's
        // height and the cut scrolls with it, as on Android.
        .modifier(MobDrawClip(node: node))
    }

    @ViewBuilder
    private var sheetContent: some View {
        Group {
            if contentDetent != nil {
                ScrollView(.vertical) {
                    sheetBody
                        .fixedSize(horizontal: false, vertical: true)
                        .background {
                            GeometryReader { geometry in
                                Color.clear.preference(
                                    key: MobSheetContentHeightKey.self,
                                    value: MobSheetContentMetrics(
                                        height: geometry.size.height,
                                        bottomInset: geometry.safeAreaInsets.bottom
                                    )
                                )
                            }
                        }
                }
                .frame(maxHeight: maximumHeight)
                .onPreferenceChange(MobSheetContentHeightKey.self) { measured in
                    // Ignore sub-point churn so a measurement that feeds the
                    // detent, which resizes the sheet, which re-measures,
                    // settles instead of oscillating.
                    let changed =
                        contentMetrics.map {
                            abs(measured.height - $0.height) > 0.5
                                || abs(measured.bottomInset - $0.bottomInset) > 0.5
                        } ?? true

                    if changed, measured.height > 0 {
                        contentMetrics = measured
                    }
                }
            } else {
                sheetBody
            }
        }
        // Screen readers should treat the sheet as a self-contained modal —
        // VoiceOver focus stays inside it until dismissed, matching
        // .presentationDetents/.sheet's own system-modal behavior.
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
        .ifLet(node.backgroundColor) { view, bg in
            view.presentationBackground(Color(bg))
        }
        // sheetCornerRadius has its own -1-means-unset sentinel (see
        // MobNode.h) so an explicit corner_radius: 0 (square corners) is
        // distinguishable from "not set" (system default radius).
        .ifLet(node.sheetCornerRadius >= 0 ? node.sheetCornerRadius : nil) { view, radius in
            view.presentationCornerRadius(radius)
        }
        .presentationDetents(detentSet)
        .ifLet(hasCustomIndicator ? () : nil) { view, _ in
            view.presentationDragIndicator(.hidden)
        }
        .overlay(alignment: .top) {
            if hasCustomIndicator {
                customIndicator
            }
        }
    }

    private var detentSet: Set<PresentationDetent> {
        if contentDetent != nil {
            // Content can only be measured once the sheet is on screen, so the
            // first evaluation has nothing to size against. Present at .medium
            // for that one frame and switch to the exact height as soon as the
            // measurement lands — the previous sentinel-based version resolved
            // to .height(1) and flashed a hairline on every presentation.
            guard let height = limitedContentHeight else { return [.medium] }
            return [.height(height)]
        }

        let builtInDetents = node.sheetDetents?.compactMap { $0 as? String } ?? []
        var resolved: Set<PresentationDetent> = []
        if builtInDetents.contains("medium") { resolved.insert(.medium) }
        if builtInDetents.contains("large") { resolved.insert(.large) }
        // Mob.Renderer normalizes :detents through Mob.UI.normalize_sheet_detents!/1
        // at the encode boundary, so an invalid list now raises before it ever
        // reaches here rather than arriving as an unknown string. This fallback
        // is therefore only reachable for a node whose detents key is absent
        // entirely.
        return resolved.isEmpty ? [.medium, .large] : resolved
    }

    // Mob.UI.sheet/2 requires all four custom-indicator props together or
    // none — checking one non-sentinel value is enough once that contract
    // holds, but check all four defensively for the same hand-built-node
    // reason as detentSet above.
    private var hasCustomIndicator: Bool {
        node.dragIndicatorColor != nil
            && node.dragIndicatorWidth >= 0
            && node.dragIndicatorHeight >= 0
            && node.dragIndicatorRailHeight >= 0
    }

    private var customIndicator: some View {
        Capsule()
            .fill(node.dragIndicatorColor.map { Color($0) } ?? Color.secondary)
            .frame(width: node.dragIndicatorWidth, height: node.dragIndicatorHeight)
            .frame(height: node.dragIndicatorRailHeight)
            .padding(.top, 6)
    }
}

// ── Local-file image cache ───────────────────────────────────────────────────
// UIImage(contentsOfFile:) reads the file and builds a CGImageSource-backed
// image; the decompression itself is deferred to first draw, which is why
// UIImage.preparingForDisplay() exists. Either way it is synchronous work on
// whichever thread touches it, and unlike UIImage(named:) there is no system
// cache behind it, so nothing survives to the next render.
// The asset-catalogue path gets one for free; the loose-file path gets nothing.
// Calling it from a SwiftUI `body`, as MobImage used to, means that
// read-and-decode runs on the main thread on every evaluation of the node. That
// is bad in the steady state, and it used to be much worse across a navigation:
// the root carried .id(currentNavVersion), so a push or a pop tore the whole
// tree down and every local-file image on the incoming screen was decoded from
// scratch mid-animation. MOB-129 removed that identity change, so a navigation
// into a slot that already holds a similar tree now reuses the image views
// rather than rebuilding them.
//
// Be precise about what this does and does not fix, because the surrounding
// issue is easy to overclaim. A first visit to a screen is a cold cache by
// definition, so a forward push to a new screen full of images is helped not at
// all: that stall needs downsampling, or preparingForDisplay() off the main
// thread, and both are their own change. What goes away here is every decode
// AFTER the first: re-rendering a screen already up, and returning to one
// visited before.
//
// This cache is only for the local-file branch. The http(s) branch goes through
// AsyncImage, which is backed by URLSession's own caching, and is left alone.
final class MobImageCache {
    static let shared = MobImageCache()

    private let cache = NSCache<NSString, UIImage>()

    // path -> the key currently holding that path's image, so a rewrite can
    // evict the entry it superseded. See image(atPath:).
    private let keysByPath = NSCache<NSString, NSString>()

    private init() {
        cache.totalCostLimit = Self.budget()
    }

    /// How many decoded bytes we are willing to hold, scaled to the device.
    ///
    /// Cost is counted in decoded bytes (see decodedByteCost below). For scale,
    /// a full-bleed image on a 3x phone is about 1290 * 2796 * 4 which is
    /// roughly 14 MB decoded, so 64 MB holds four or five full-screen photos or
    /// many hundreds of list thumbnails. That is comfortably more than one
    /// screen's worth, which is what makes a back-and-forth between two screens
    /// free without letting a Mob app spend the bulk of its footprint on images
    /// it is not showing.
    ///
    /// It is a fraction of physical memory rather than a flat 64 MB because a
    /// flat number is only defensible on the largest device it will run on.
    /// Mob targets old hardware deliberately, and on a 2 GB iPhone a 64 MB
    /// image cache is a real share of what the app is allowed before the
    /// watchdog takes it, on top of a BEAM that has already reserved its own.
    /// A sixty-fourth gives 16 MB on a 1 GB device and 32 MB on a 2 GB one, and
    /// reaches the 64 MB ceiling from 4 GB up.
    ///
    /// NSCache also evicts on the system's memory-pressure notifications
    /// independently of this number. That is a backstop, not the plan: the
    /// documented behaviour is deliberately vague about when it fires, so the
    /// budget has to be defensible on its own.
    private static func budget() -> Int {
        let physical = ProcessInfo.processInfo.physicalMemory
        let scaled = Int(physical / 64)
        return min(64 * 1024 * 1024, max(16 * 1024 * 1024, scaled))
    }

    /// Decoded image for a local file path, from cache when we have a current
    /// one. Returns nil on the same inputs the uncached call returned nil for,
    /// so the caller's placeholder fallback is unchanged.
    func image(atPath path: String) -> UIImage? {
        guard let key = Self.cacheKey(forPath: path) else {
            // No usable key means no way to tell a later edit of this path from
            // what we might already be holding, so bypass the cache entirely
            // and do exactly what the uncached code did. This is also the
            // missing-file path: stat fails, the decode below fails too, and
            // the caller draws its placeholder as before.
            return UIImage(contentsOfFile: path)
        }

        if let hit = cache.object(forKey: key) { return hit }

        guard let decoded = UIImage(contentsOfFile: path) else {
            // Deliberately no negative caching. A path can become valid later
            // (a download landing into it, a file the app is about to write),
            // and a remembered nil would pin the placeholder there for the life
            // of the process. Re-attempting costs a failed open on a file that
            // stays broken, which is much cheaper than being permanently wrong.
            return nil
        }

        let cost = Self.decodedByteCost(decoded)

        // NSCache silently DROPS an object whose cost exceeds totalCostLimit:
        // setObject appears to succeed and the very next object(forKey:) returns
        // nil. Verified against Foundation rather than assumed. Without this
        // guard a full-resolution photo is re-decoded on every render exactly as
        // before, plus a stat, and the reader has no way to tell.
        //
        // The numbers are not hypothetical: a 12 MP capture is 4032 * 3024 * 4,
        // about 48.75 MB decoded, which is over the 48 MB budget of a 3 GB
        // device and over the 32 MB of a 2 GB one. So on the very hardware the
        // scaled budget exists to protect, the single most likely large image in
        // a Mob app does not fit.
        //
        // Skipping the insert is the honest floor, not the fix. The real fix is
        // to stop holding full-resolution bitmaps for a view that is drawing
        // them at a fraction of the size: downsample at load with
        // CGImageSourceCreateThumbnailAtIndex against the node's measured frame.
        // That changes what is rendered, not just what is remembered, so it is
        // its own change with its own verification rather than a rider here.
        guard cost <= cache.totalCostLimit else { return decoded }

        // Drop the entry this path used to have. The old key encodes the old
        // size and mtime, so nothing can ever look it up again, but it keeps
        // occupying budget until NSCache evicts it, and what NSCache evicts to
        // make room is some other screen's images. A path rewritten in place
        // over and over, which is exactly what a camera capture or a thumbnail
        // refresh does, would otherwise push the rest of the app out of the
        // cache one dead full-size bitmap at a time.
        //
        // The side table is itself an NSCache so it cannot grow without bound.
        // Losing an entry to eviction only costs us this cleanup, degrading to
        // the behaviour we would have had without it.
        if let previous = keysByPath.object(forKey: path as NSString), previous != key {
            cache.removeObject(forKey: previous)
        }
        keysByPath.setObject(key, forKey: path as NSString)

        cache.setObject(decoded, forKey: key, cost: cost)
        return decoded
    }

    /// Identity of a file's *contents*, as far as we can cheaply establish it.
    private static func cacheKey(forPath path: String) -> NSString? {
        // Keyed on (path, size, mtime) rather than on the path alone, because a
        // file can be rewritten in place: a photo re-cropped over its original,
        // a downloaded avatar overwritten at the same cache location. Path-only
        // keying serves the superseded picture for the rest of the process,
        // which is a correctness bug, not a performance one. Size is in the key
        // as well as mtime because a rewrite inside the filesystem's timestamp
        // granularity is not impossible, and the length usually moves when the
        // bytes do.
        //
        // The price is one stat(2) per body evaluation, and that is the one
        // syscall this change knowingly leaves on the main thread. It is the
        // right trade: a stat on an inode the VFS already has hot is a few
        // microseconds, against the tens of milliseconds a JPEG decode costs on
        // the same thread, so we are buying "never stale" for roughly a
        // thousandth of what we are saving. Both alternatives are worse: drop
        // the stat and serve stale images, or push cache-busting onto authors
        // by making them vary the path, which they would forget to do.
        // Resolve first. attributesOfItem does NOT traverse a terminal symlink,
        // while UIImage(contentsOfFile:) does, so a symlinked path would be
        // keyed on the link's own size and mtime while being decoded from the
        // target. Rewriting the target then leaves the key unchanged and serves
        // the superseded image for ever, which is precisely the failure the
        // (path, size, mtime) key exists to prevent, silently defeated for the
        // one case where a path is most likely to be a stable alias for
        // changing content.
        let resolved = (path as NSString).resolvingSymlinksInPath
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: resolved) else {
            return nil
        }
        // Bypass rather than substitute a default. Falling back to 0 here would
        // silently degrade the key to path-only, which is the exact correctness
        // bug this function exists to avoid, and it would do it invisibly. The
        // documented policy above is that an unusable key means no caching.
        guard
            let size = (attrs[.size] as? NSNumber)?.uint64Value,
            let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970
        else {
            return nil
        }
        // \u{1} separates the fields so a path ending in digits cannot run into
        // the size and collide with a different (path, size) pair, the same
        // trick mobIdentifiedChildren uses for its keys.
        return "\(path)\u{1}\(size)\u{1}\(mtime)" as NSString
    }

    /// What one cached image actually costs us in memory.
    private static func decodedByteCost(_ image: UIImage) -> Int {
        // The decoded footprint, not the file size. A 2 MB JPEG is ~14 MB of
        // bitmap once decoded, so budgeting by file size would let the cache
        // hold several times the memory it believes it is holding and defeat
        // the point of having a limit. Read it off the backing CGImage where
        // there is one: bytesPerRow already accounts for row padding and for
        // formats that are not four bytes per pixel. Fall back to a 4-bytes-
        // per-pixel estimate at the image's scale for the images that have no
        // CGImage (a CIImage-backed one, say). An estimate is fine there; the
        // number only steers eviction.
        if let cg = image.cgImage {
            return cg.bytesPerRow * cg.height
        }
        let scale = image.scale
        return Int(image.size.width * scale * image.size.height * scale * 4)
    }

    // Thread safety: NSCache does its own locking, and everything wrapped
    // around it here is either pure (deriving a key string) or a filesystem
    // read. The lookup is a check-then-insert and so is not atomic: two
    // threads can miss on the same key and both decode. That race costs one
    // duplicate decode and a setObject that overwrites an equal value; it
    // cannot yield a wrong image, because the key encodes the file's size and
    // mtime, so two threads that derived the same key were looking at the same
    // bytes. Holding a lock across the whole lookup would instead serialise
    // decodes onto the caller, which is the cost this cache exists to remove.
}

// ── Lazy list ────────────────────────────────────────────────────────────────
//
// Its own view rather than a case in MobNodeView's body, because it needs
// @State to latch `on_end_reached` and MobNodeView renders every node in the
// tree: an Optional<Int> on that struct is storage paid thousands of times over
// for a thing only one node type uses.
private struct MobLazyList: View {
    let node: MobNode

    // The child count we last fired `on_end_reached` for.
    //
    // Without this, the callback fires on content REPLACEMENT rather than on
    // arrival at the end. Since MOB-127 keyed children on the author's `:id`,
    // replacing a list's contents gives every row a new identity, so the last
    // row's `.onAppear` runs again even though nobody scrolled. A search screen
    // re-queried on each keystroke then fires one pagination request per
    // keystroke, where before it fired none (MOB-141).
    //
    // Latching on the count is what makes this survive a replacement. It used
    // to be true that only navigation changed the container's identity; since
    // MOB-129 nothing does, so the latch is cleared explicitly on activation
    // (below) to keep navigation behaving as it did. Re-querying and getting twenty
    // results again is suppressed; loading a page and going twenty to forty is
    // not, which is exactly the pagination flow the callback exists for.
    //
    // What it does NOT fix: a re-query whose result count differs every time
    // still fires once per distinct count. Distinguishing "new content, user is
    // at the end" from "new content, user never scrolled" needs scroll
    // position, not content identity, and the honest fix for that is to drive
    // this from the scroll observer rather than from `.onAppear`. Handlers
    // should still be written to be idempotent.
    @State private var firedForCount: Int?

    // MOB-129 keeps view identity alive across navigation, which invalidates
    // the reasoning above: `@State` now outlives a navigation too, not just a
    // re-render. Without this, a list at the same slot position on a different
    // screen inherits the previous list's latch, and if the two happen to have
    // the same row count its first page never loads.
    //
    // Clearing on activation restores exactly the pre-MOB-129 behaviour, where
    // `.id(currentNavVersion)` destroyed this state on every navigation. It
    // does mean returning to a list already at its end re-fires once, which is
    // what users had before and is the conservative choice: the alternative
    // silently drops a page load.
    @Environment(\.mobScreenIsActive) private var isActive

    var body: some View {
        let children = mobIdentifiedChildren(node.childNodes)

        ScrollView(.vertical, showsIndicators: true) {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(children) { item in
                    MobNodeView(node: item.node)
                        .onAppear {
                            guard item.index == children.count - 1 else { return }
                            guard firedForCount != children.count else { return }
                            firedForCount = children.count
                            node.onTap?()
                        }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxHeight: .infinity)
        .padding(node.paddingEdgeInsets)
        .background(node.backgroundColor.map { Color($0) } ?? Color.clear)
        .ifLet(node.nativeViewId) { view, id in view.accessibilityIdentifier(id) }
        .onChange(of: isActive) { _, nowActive in
            if nowActive { firedForCount = nil }
        }
    }
}

private struct MobImage: View {
    let node: MobNode

    private var contentMode: ContentMode {
        node.contentModeStr == "fill" ? .fill : .fit
    }

    private var placeholder: Color {
        node.placeholderColor.map { Color($0) } ?? Color(UIColor.systemGray5)
    }

    var body: some View {
        if node.zoomable {
            // A UIScrollView that does its own loading, sizing and gestures;
            // see MobZoomableImage.swift.
            MobZoomableImage(node: node)
        } else {
            fixed
        }
    }

    private var fixed: some View {
        Group {
            if let src = node.src {
                if src.hasPrefix("http://") || src.hasPrefix("https://"),
                   let url = URL(string: src) {
                    AsyncImage(url: url) { phase in
                        switch phase {
                        case .success(let image):
                            image.resizable().aspectRatio(contentMode: contentMode)
                        default:
                            placeholder
                        }
                    }
                } else if let uiImage = MobImageCache.shared.image(atPath: src) {
                    Image(uiImage: uiImage)
                        .resizable()
                        .aspectRatio(contentMode: contentMode)
                } else {
                    placeholder
                }
            } else {
                placeholder
            }
        }
        .frame(
            width: node.fixedWidth  > 0 ? node.fixedWidth  : nil,
            height: node.fixedHeight > 0 ? node.fixedHeight : nil
        )
        .clipShape(RoundedRectangle(cornerRadius: node.cornerRadius))
    }
}

// ── Root view — observed by the hosting controller ─────────────────────────

public struct MobRootView: View {
    // The window scene's own view model (MOB-245): `MobViewModel.shared` for
    // the default scene, a model of its own for every further window.
    @ObservedObject var model: MobViewModel
    @Environment(\.colorScheme) private var colorScheme
    // The hosting window's trait size classes (MOB-204). Read as one pair so a
    // rotation, which flips both axes in one trait update, is reported once
    // with its final value rather than as two half-changed intermediates.
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    // ── Two-slot screen presentation (MOB-129) ──────────────────────────────
    //
    // The root used to be one view carrying `.id(currentNavVersion)`, which
    // destroyed and rebuilt the entire tree on every push, pop and reset.
    // Measured on a 1614-node screen: a navigation cost 235 ms against a 65.7 ms
    // steady-state re-render, and the whole 169 ms gap was the identity change.
    // With identity preserved a navigation costs what a re-render costs.
    //
    // So navigation no longer changes identity. Two slots sit at fixed
    // structural positions in the ZStack — that position IS their identity, and
    // no `.id()` is needed — and a navigation ping-pongs between them: the
    // incoming tree goes into whichever slot is not active, and the active flag
    // moves. The slide is driven by `slotOffset` rather than by `.transition()`,
    // because `.transition()` only fires on insert/remove and insert/remove is
    // exactly what costs 169 ms.
    //
    // The outgoing slot is deliberately NOT cleared. Holding it gives depth-1
    // retention for free: popping back puts that screen's tree into the slot
    // that still holds its previous tree, so SwiftUI diffs rather than rebuilds.
    // One level is where nearly all back-navigation lands, and the cost is
    // bounded at exactly two trees rather than growing with stack depth.
    //
    // What this does NOT buy: a first visit to a screen whose shape differs from
    // the outgoing one still builds every node that does not yet exist. Measured
    // at 12-28% saving there, against 73% when the shapes match. No identity
    // scheme avoids building nodes that were never built.
    @State private var slots: [MobNode?] = [nil, nil]
    @State private var activeSlot: Int = 0
    @State private var slotOffset: [CGFloat] = [0, 0]
    @State private var slotOpacity: [Double] = [1, 1]
    @State private var containerWidth: CGFloat = 400

    /// Monotonic navigation counter, so a deferred release can tell whether the
    /// navigation it belongs to is still the most recent one.
    ///
    /// A slot index cannot answer that. `incoming = 1 - activeSlot` alternates,
    /// so a captured `outgoing` returns to being non-active every SECOND
    /// navigation — reset, push, pop inside one animation leaves the reset's
    /// completion looking at a slot that passes an `activeSlot != outgoing`
    /// check while holding the tree the pop just retained. It would then
    /// release the screen the user popped away from, and snap its offset
    /// outside any animation mid-slide.
    @State private var navToken: Int = 0
    @State private var availableSheetHeight: CGFloat = 1
    /// The slots' frame in the window, to move the fold into slot space (MOB-202).
    @State private var slotFrame: CGRect = .zero

    /// Share of the root's height a content-detent sheet may occupy at most.
    /// Keeps a tall sheet visibly a sheet — parent still showing behind it —
    /// rather than an unrecognisable full-screen cover.
    private static let sheetHeightCeilingFraction: CGFloat = 0.9

    public init(model: MobViewModel = .shared) {
        self.model = model
    }

    public var body: some View {
        ZStack {
            if slots[0] != nil || slots[1] != nil {
                screenSlot(0)
                screenSlot(1)
            } else {
                MobBootScreen(model: model)
                    .transition(.opacity)
            }
        }
        // The theme's page colour behind every screen, as Android's
        // MainActivity paints `colorScheme.background`: a screen, list or
        // Box with no `background` shows it, not the system background, so
        // the default `text_color: :on_surface` stays readable when the
        // theme and the phone's appearance disagree (MOB-567). Nil until the
        // first `Mob.Theme.set/1`, which `use Mob.App` makes before the first
        // render. The boot screen paints its own background over it.
        .background {
            if let background = model.themeBackground {
                Color(background).ignoresSafeArea()
            }
        }
        // Live root height, published so a content-detent sheet can cap itself
        // against real geometry rather than a guess. Read in a `.background`
        // so it costs no layout, and `initial: true` so the first value lands
        // without waiting for a resize. Re-fires on rotation, split view and
        // Stage Manager resizes, which is what re-clamps a presented sheet.
        //
        // The ceiling is a fraction of the root rather than the whole thing:
        // a content sheet that measures taller than the screen should still
        // leave the parent visible behind it, the way .large does, instead of
        // becoming an indistinguishable full-screen cover.
        .background {
            GeometryReader { geometry in
                Color.clear
                    .onChange(of: geometry.size.height, initial: true) { _, height in
                        availableSheetHeight = max(1, height * Self.sheetHeightCeilingFraction)
                    }
                    // The slide distance. Read from real geometry rather than
                    // UIScreen so it is right under split view, Stage Manager
                    // and rotation, and re-read so a parked screen's parked
                    // offset stays off-screen after a resize.
                    .onChange(of: geometry.size.width, initial: true) { _, width in
                        guard width > 0 else { return }
                        containerWidth = width
                        for i in 0..<2 where i != activeSlot && slots[i] != nil {
                            slotOffset[i] = slotOffset[i] < 0 ? -width : width
                        }
                    }
                    .onChange(of: geometry.frame(in: .global), initial: true) { _, frame in
                        slotFrame = frame
                    }
            }
        }
        // The active fold for the screen root to keep its children off
        // (MOB-202), moved from window points into the slots' coordinates.
        // Nil while the device is flat or closed, and on every other device.
        .environment(\.mobScreenFold, model.activeDivision.map { division in
            MobScreenFold(
                division: division.offsetBy(dx: -slotFrame.minX, dy: -slotFrame.minY),
                slot: slotFrame.size)
        })
        .environment(\.mobAvailableSheetHeight, availableSheetHeight)
        // Every open `:anchored` panel on the active screen is drawn here, at
        // the root, so no Box or Scroll between it and its anchor can clip it.
        .overlayPreferenceValue(MobAnchoredKey.self) { entries in
            MobAnchoredPanelHost(entries: entries, windowSafeArea: model.windowSafeArea)
        }
        // Only the default scene's window takes part in the element frame
        // registry (MOB-245). Applied after the anchored-panel overlay so it
        // reaches a further window's open popover or select panel too.
        .environment(\.mobTracksFrames, model === MobViewModel.shared)
        .environment(\.mobSceneId, model.sceneId)
        .ignoresSafeArea(.container, edges: [.bottom, .horizontal])
        .onChange(of: model.rootVersion) {
            applyRoot(
                model.root,
                transition: model.transition,
                navVersion: model.navVersion,
                replacesStack: model.replacesStack
            )
        }
        // Notify Elixir when the OS appearance toggles so subscribers
        // (Mob.Device → Mob.Theme.Adaptive consumers) can re-resolve.
        // SwiftUI re-evaluates `colorScheme` automatically on system change,
        // so this fires reliably without polling.
        .onChange(of: colorScheme) { _, newScheme in
            mob_notify_color_scheme(newScheme == .dark ? "dark" : "light")
        }
        // Report the size class when the root first appears and on every
        // change. The first report is what corrects a screen that mounted
        // before the window existed (prewarmed launch) and so holds the
        // placeholder. A pair a screen already holds skips its
        // `{:mob_size_class_changed, _}` callback but still re-reads the
        // insets; MobHostingController sends such repeats on every safe-area
        // change (MOB-629).
        .onChange(of: MobSizeClassPair(horizontalSizeClass, verticalSizeClass), initial: true) {
            _, pair in
            pair.notify(sceneId: model.sceneId)
        }
    }

    /// One presentation slot.
    ///
    /// No `.id()`: the slot's fixed structural position in the ZStack is its
    /// identity, which is the whole point — an identity that never changes is
    /// what lets SwiftUI diff a new tree into existing views instead of
    /// rebuilding them.
    ///
    /// `.equatable()` is what makes the inactive slot cheap. `nif_set_root`
    /// allocates a fresh `MobNode` graph on every render, so the active slot's
    /// reference always differs and its body always re-runs. The inactive slot's
    /// reference does NOT change, because the BEAM only sends the active
    /// screen's tree — so an equality check short-circuits its entire subtree.
    /// Without this the inactive slot would be re-evaluated on every render of
    /// the active one, and holding it would cost more than rebuilding it.
    @ViewBuilder
    private func screenSlot(_ index: Int) -> some View {
        if let root = slots[index] {
            MobNodeView(node: root, screenRoot: true)
                .equatable()
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                // The slot, before the slide offset: where the fold honouring
                // measures a root that hugs either edge (MOB-202).
                .coordinateSpace(.named(mobScreenSlotSpace))
                .offset(x: slotOffset[index])
                .opacity(slotOpacity[index])
                // Explicit, not inherited from opacity. SwiftUI hit-tests over
                // its own display list and does not necessarily honour a zero
                // opacity the way UIKit's hitTest: honours a zero alpha, and
                // `MobBoxSemantics` applies `.contentShape` liberally. A parked
                // screen that can still be tapped would resolve handles from a
                // superseded tap-table generation.
                .allowsHitTesting(index == activeSlot)
                .accessibilityHidden(index != activeSlot)
                // Published so widgets that own live resources can stand down
                // while parked. Before MOB-129 the outgoing tree was destroyed,
                // so nothing had to ask.
                .environment(\.mobScreenIsActive, index == activeSlot)
        }
    }

    /// Apply a new root, either in place or as a navigation.
    ///
    /// A `"none"` render is the steady-state path and updates the active slot
    /// directly: same slot, same identity, so SwiftUI diffs. That is the 65.7 ms
    /// path a navigation now also takes.
    private func applyRoot(
        _ newRoot: MobNode?,
        transition t: String,
        navVersion: Int,
        replacesStack: Bool
    ) {
        guard t != "none" else {
            slots[activeSlot] = newRoot
            return
        }

        // Log every nav transition so log-tail-based checks can verify the
        // animation fired without resorting to video recording.
        // Format: [MobNav] transition=<push|pop|reset|none> navVersion=<n>
        NSLog("[MobNav] transition=%@ navVersion=%d", t, navVersion)

        let incoming = 1 - activeSlot
        let outgoing = activeSlot

        let crossfading = t == "reset"
        let releasing = replacesStack

        navToken += 1
        let token = navToken

        // Seat the incoming tree off-screen on the side it should arrive from,
        // OUTSIDE any animation, so the placement itself is not animated.
        slotOffset[incoming] = enterOffset(t)
        slotOpacity[incoming] = crossfading ? 0 : 1
        slots[incoming] = newRoot
        activeSlot = incoming

        let settle = {
            slotOffset[incoming] = 0
            slotOpacity[incoming] = 1
            slotOffset[outgoing] = exitOffset(t)
            slotOpacity[outgoing] = crossfading ? 0 : 1
        }

        // Release AFTER the animation, not before it.
        //
        // Clearing the outgoing slot synchronously removed it from the
        // hierarchy in the same turn, so a reset hard-cut instead of
        // cross-fading: the outgoing screen vanished rather than fading, and
        // there is no `.transition()` any more to animate its removal. Holding
        // it until the animation completes is what lets the opacity actually
        // play.
        let release = {
            // Release only if no navigation has happened since this one.
            //
            // This closure runs on the animation's completion, so anything can
            // have happened in between. An `activeSlot != outgoing` check is not
            // enough: slots alternate, so a captured slot returns to being
            // non-active every second navigation, and reset-push-pop inside one
            // animation duration leaves this completion clearing the tree the
            // pop just retained — and snapping its offset outside any animation
            // while it is still sliding.
            //
            // Comparing the token answers the actual question. It also
            // subsumes the blanking case, where the slot became active again.
            guard releasing, token == navToken else { return }
            slots[outgoing] = nil
            slotOffset[outgoing] = 0
            slotOpacity[outgoing] = 1
        }

        if let anim = navAnimation(t) {
            withAnimation(anim, settle, completion: release)
        } else {
            settle()
            release()
        }
    }

    /// Where an incoming screen starts, before it slides in.
    private func enterOffset(_ t: String) -> CGFloat {
        switch t {
        case "push": return containerWidth
        case "pop": return -containerWidth
        default: return 0
        }
    }

    /// Where an outgoing screen ends up. It stays there, parked off-screen,
    /// until a later navigation reuses its slot.
    private func exitOffset(_ t: String) -> CGFloat {
        switch t {
        case "push": return -containerWidth
        case "pop": return containerWidth
        default: return 0
        }
    }

    private func navAnimation(_ t: String) -> Animation? {
        switch t {
        case "push", "pop":
            return .spring(response: 0.3, dampingFraction: 0.85)
        case "reset":
            return .easeInOut(duration: 0.25)
        default:
            return nil
        }
    }
}

/// The root's size classes as one equatable value, so `onChange` sees a single
/// transition per trait update. Unspecified on either axis is not reported:
/// the BEAM keeps what it has until the platform gives a real answer.
private struct MobSizeClassPair: Equatable {
    let horizontal: UserInterfaceSizeClass?
    let vertical: UserInterfaceSizeClass?

    init(_ horizontal: UserInterfaceSizeClass?, _ vertical: UserInterfaceSizeClass?) {
        self.horizontal = horizontal
        self.vertical = vertical
    }

    func notify(sceneId: String?) {
        guard let h = Self.name(horizontal), let v = Self.name(vertical) else { return }
        mobWithSceneId(sceneId) { mob_notify_size_class($0, h, v) }
    }

    private static func name(_ sizeClass: UserInterfaceSizeClass?) -> String? {
        switch sizeClass {
        case .compact: return "compact"
        case .regular: return "regular"
        default: return nil
        }
    }
}

// MARK: - Batch 5: scroll position observation
//
// MobScrollObserver wires SwiftUI's scroll-geometry observer to MobNode's
// closures. Tier 1 (raw deltas) goes through node.onScroll which is throttled
// native-side. Tier 2 (semantic begin/end/top) is derived here. Tier 3 (parallax,
// fade-on-scroll, sticky) is rendered with no BEAM round-trip.

// MobScrollObserverGate applies the iOS 18+ observer when available and
// falls through to a no-op on older iOS. Once a UIKit-backed observer for
// iOS 17 lands, this is where the alternative would dispatch.
struct MobScrollObserverGate: ViewModifier {
    let node: MobNode
    let isHorizontal: Bool

    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content.modifier(MobScrollObserver(node: node, isHorizontal: isHorizontal))
        } else {
            content
        }
    }
}

/// A tab paired with a stable identity.
///
/// Tabs are dictionaries rather than MobNodes, so they cannot go through
/// mobIdentifiedChildren — but the ForEach over them subscripts childNodes, so
/// positional keying there discards a whole tab's content subtree when the tab
/// list changes. Same rules as the child helper, including the duplicate
/// fallback: two unkeyed tabs must not share a key.
struct MobIdentifiedTab: Identifiable {
    let id: String
    let index: Int
    let tab: [String: Any]
}

func mobIdentifiedTabs(_ tabs: [[String: Any]]) -> [MobIdentifiedTab] {
    var seen = Set<String>()
    seen.reserveCapacity(tabs.count)

    return tabs.enumerated().map { index, tab in
        var key: String
        if let authored = tab["id"] as? String, !authored.isEmpty {
            key = "i\u{1}" + authored
        } else {
            key = "p\u{1}\(index)"
        }
        if !seen.insert(key).inserted {
            key = "d\u{1}\(index)\u{1}" + key
        }
        return MobIdentifiedTab(id: key, index: index, tab: tab)
    }
}

/// A child paired with a stable identity for `ForEach`.
///
/// Positional identity (`id: \.offset`) means an insert or delete makes every
/// later row a different view as far as SwiftUI is concerned, so it is rebuilt
/// rather than patched. That is what MOB-127 is about.
///
/// Author `:id` when the node has one, position otherwise. The two are prefixed
/// differently so an author id of "3" cannot collide with position 3. A
/// repeated id falls back to including the position, because SwiftUI requires
/// ForEach ids to be unique and misbehaves quietly when they are not — which
/// would be a worse bug than the one being fixed.
struct MobIdentifiedChild: Identifiable {
    let id: String
    let index: Int
    let node: MobNode
}

func mobIdentifiedChildren(_ children: [MobNode]) -> [MobIdentifiedChild] {
    var seen = Set<String>()
    seen.reserveCapacity(children.count)

    return children.enumerated().map { index, child in
        var key: String
        if let authored = child.nativeViewId, !authored.isEmpty {
            key = "i\u{1}" + authored
        } else {
            key = "p\u{1}\(index)"
        }
        if !seen.insert(key).inserted {
            key = "d\u{1}\(index)\u{1}" + key
        }
        return MobIdentifiedChild(id: key, index: index, node: child)
    }
}

// MobScrollObserver wires SwiftUI's onScrollGeometryChange (iOS 18+) to the
// MobNode closures populated by mob_nif.m. Throttling and delta-thresholding
// happen native-side in mob_send_scroll, so this modifier just forwards every
// geometry change. End-of-scroll is detected by a debounced "no motion for N
// ms" timer.
@available(iOS 18.0, *)
struct MobScrollObserver: ViewModifier {
    let node: MobNode
    let isHorizontal: Bool

    @State private var lastX: CGFloat = 0
    @State private var lastY: CGFloat = 0
    @State private var lastTs: TimeInterval = 0
    @State private var hasBegun: Bool = false
    @State private var pastThreshold: Bool = false
    @State private var endTask: Task<Void, Never>?

    private static let endDebounceMs: Int = 150

    func body(content: Content) -> some View {
        content
            .onScrollGeometryChange(for: CGPoint.self, of: { $0.contentOffset }) { _, offset in
                let now = ProcessInfo.processInfo.systemUptime
                let dt = lastTs > 0 ? now - lastTs : 0
                let x = offset.x
                let y = offset.y
                let dx = x - lastX
                let dy = y - lastY
                let vx = dt > 0 ? dx / CGFloat(dt) : 0
                let vy = dt > 0 ? dy / CGFloat(dt) : 0

                if !hasBegun {
                    hasBegun = true
                    node.onScrollBegan?()
                    node.onScroll?(0, 0, x, y, 0, 0, "began")
                } else {
                    node.onScroll?(dx, dy, x, y, vx, vy, "dragging")
                }

                // Tier 2 — top reached (fires on entering y == 0)
                if y <= 0.001 && lastY > 0.001 {
                    node.onTopReached?()
                }

                // Tier 2 — scrolled-past (latched, only fires on transition)
                let threshold = node.scrolledPastThreshold
                if threshold > 0 {
                    let nowPast = (isHorizontal ? x : y) > threshold
                    if nowPast && !pastThreshold {
                        node.onScrolledPast?()
                    }
                    pastThreshold = nowPast
                }

                lastX = x
                lastY = y
                lastTs = now

                // Debounced scroll-ended detector. Cancel any prior task and
                // schedule a fresh one — fires only after motion stops for
                // endDebounceMs.
                endTask?.cancel()
                let ms = Self.endDebounceMs
                endTask = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: UInt64(ms) * 1_000_000)
                    if Task.isCancelled { return }
                    if hasBegun {
                        node.onScrollEnded?()
                        node.onScrollSettled?()
                        node.onScroll?(0, 0, lastX, lastY, 0, 0, "ended")
                        hasBegun = false
                    }
                }
            }
    }
}

// MARK: - Scroll anchor (MOB-481)
//
// `anchor: "bottom"` on a vertical, non-lazy :scroll: open at the end, and
// keep following the end as the content grows or the viewport resizes, but
// only while the user is at (or within pinThreshold of) the end. Someone who
// scrolled up to read is left where they are. Horizontal and lazy scrolls
// ignore it, matching Android.

extension View {
    /// A :scroll's behaviour beyond layout: position events and the anchor.
    func mobScrollBehaviors(_ node: MobNode, isHorizontal: Bool) -> some View {
        modifier(MobScrollObserverGate(node: node, isHorizontal: isHorizontal))
            .modifier(MobScrollBottomAnchorGate(
                enabled: node.scrollAnchorBottom && !isHorizontal && !node.lazyContent))
    }
}

struct MobScrollBottomAnchorGate: ViewModifier {
    let enabled: Bool

    func body(content: Content) -> some View {
        if !enabled {
            content
        } else if #available(iOS 18.0, *) {
            content.modifier(MobScrollBottomAnchor())
        } else {
            // No scroll-geometry observer before iOS 18, so following is left
            // to SwiftUI's own size-change handling for this anchor. It also
            // bottom-aligns content shorter than the viewport.
            content.defaultScrollAnchor(.bottom)
        }
    }
}

/// The parts of a scroll view's geometry the bottom anchor reacts to. A change
/// in anything but `offset` is the content or viewport resizing.
struct MobScrollExtent: Equatable {
    let offset: CGFloat
    let contentHeight: CGFloat
    let containerHeight: CGFloat
    let bottomInset: CGFloat

    @available(iOS 18.0, *)
    init(_ geometry: ScrollGeometry) {
        offset = geometry.contentOffset.y
        contentHeight = geometry.contentSize.height
        containerHeight = geometry.containerSize.height
        bottomInset = geometry.contentInsets.bottom
    }

    var distanceToEnd: CGFloat { distanceToEnd(from: offset) }

    func distanceToEnd(from contentOffset: CGFloat) -> CGFloat {
        contentHeight + bottomInset - containerHeight - contentOffset
    }

    func sameSize(as other: MobScrollExtent) -> Bool {
        contentHeight == other.contentHeight
            && containerHeight == other.containerHeight
            && bottomInset == other.bottomInset
    }
}

@available(iOS 18.0, *)
struct MobScrollBottomAnchor: ViewModifier {
    static let pinThreshold: CGFloat = 32

    @Environment(\.mobScreenIsActive) private var isActive
    @State private var position = ScrollPosition(edge: .bottom)
    @State private var jumpPending = false

    func body(content: Content) -> some View {
        content
            .scrollPosition($position)
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            // Navigation reuses the parked slot's view identities (MOB-129), so
            // a screen arriving there inherits the offset of the scroll that
            // sat at this position before, and the initial-offset anchor does
            // not apply again. Arriving opens at the end, as Android's
            // per-navigation ScrollState does.
            .onChange(of: isActive) { _, nowActive in
                if nowActive {
                    position.scrollTo(edge: .bottom)
                }
            }
            .onScrollGeometryChange(for: MobScrollExtent.self, of: { MobScrollExtent($0) }) { old, new in
                if new.sameSize(as: old) {
                    jumpPending = false
                    return
                }
                // Judged by the offset now against the OLD end: a drag and a
                // resize delivered in one callback must not pull the user
                // back. A jump not yet landed still counts as at the end, or a
                // second growth right behind the first is missed.
                let wasAtEnd = jumpPending || old.distanceToEnd(from: new.offset) <= Self.pinThreshold
                // Already at the end: nothing will land to clear the flag.
                jumpPending = wasAtEnd && new.distanceToEnd > 0.5
                if jumpPending {
                    // Not animated: growth arriving mid-animation would find
                    // the offset far from the old end and stop following.
                    position.scrollTo(edge: .bottom)
                }
            }
    }
}
