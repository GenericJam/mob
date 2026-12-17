import SwiftUI

// ── The screen root keeps its children off an active fold (MOB-202) ──────────
//
// iPhone Duo reports its fold as a reserved region of kind division, active
// while the device is partly folded. SwiftUI does not move mob's stacks out of
// it (measured on the Duo simulator), so a naive "Column of Text" put text and
// buttons into the crease. Decision 4 of decisions/2026-10-01-fold-aware-
// layouts.md makes the screen root honour it by default, and MOB-202 fixed the
// geometry; the rules, as implemented here:
//
// * Only the screen's root, only when it is a Column, Row or Box, and only
//   its direct children. `respect_fold: false` on the root turns it off. An
//   inactive division (the device flat) and occlusions change nothing.
// * Nothing moves unless some child would straddle the band. A Spacer may
//   (it paints nothing), and so may a Scroll or a list: scrolling content
//   does not displace (Apple, Tech Talk 111463).
// * A band across the stack's main axis (a Column under a horizontal fold, a
//   Row under a vertical one) splits the stack in two at the first child that
//   would straddle it. The children before it are laid out as a stack in the
//   region before the band; that child and every later one as a stack in the
//   region after it, starting at the band's far edge. Order never changes.
// * A band along the main axis (a Column under a vertical fold, a Row under a
//   horizontal one) can't be cleared by moving along that axis, so the whole
//   stack is laid out in the larger of the two regions beside the band (the
//   leading or top one when they are equal), as it would be in a narrower or
//   shorter window.
// * A Box moves each child that would straddle the band into the larger
//   region, aligned there as it was in the whole Box.
// * Nothing is resized beyond what a smaller region offers. A child that is
//   longer than the region it would move to, or that keeps a fixed size
//   bigger than it, stays where it was and straddles the band.
//
// The band reaches the layout in the container's own coordinates:
// `MobFoldHost` measures where the container sits in its screen slot
// (`mobScreenSlotSpace`), and MobRootView puts the active division into the
// environment in slot coordinates (`mobScreenDivision`).
//
// Pure SwiftUI, no UIKit: test/native/fold_layout_test.swift lays real views
// out with this file on macOS.

/// The coordinate space of the view a screen slot hosts: the screen root.
let mobScreenSlotSpace = "mob.screenSlot"

/// The window's active division (its fold, while the device is partly
/// folded), in `mobScreenSlotSpace` coordinates, and the size of the slot.
struct MobScreenFold: Equatable {
    let division: CGRect
    let slot: CGSize
}

private struct MobScreenFoldKey: EnvironmentKey {
    static let defaultValue: MobScreenFold? = nil
}

extension EnvironmentValues {
    /// The active division the screen root keeps its children off; nil when
    /// there is none.
    var mobScreenFold: MobScreenFold? {
        get { self[MobScreenFoldKey.self] }
        set { self[MobScreenFoldKey.self] = newValue }
    }
}

/// Whether a root child may straddle the band: a Spacer, which paints
/// nothing, or scrolling content, which Apple's guidance says not to displace.
struct MobFoldExemptKey: LayoutValueKey {
    static let defaultValue = false
}

/// An active division in a container's own coordinates: the interval
/// `lower..<upper` along `axis`, and `end`, where the screen slot ends along
/// that axis. A vertical fold (iPhone Duo's orientation A) is an interval of
/// x, `axis == .horizontal`; a horizontal one an interval of y.
struct MobFoldBand: Equatable {
    let axis: Axis
    let lower: CGFloat
    let upper: CGFloat
    let end: CGFloat

    /// The band of `fold` for a container at `frame` in the slot. A fold runs
    /// across the whole window, so its short side is the one it divides.
    ///
    /// Right to left, a vertical band is kept in flow coordinates: x runs
    /// from the container's right edge leftwards, and "after the band" is
    /// towards the slot's left edge. The slot's coordinates (and so `frame`
    /// and the division) stay left to right, so the band is mirrored within
    /// the container. SwiftUI mirrors a Layout's own `place` calls within its
    /// bounds the same way, but not the rect it hands another layout, which
    /// lays out right to left inside that rect: `flowRect(_:in:)` converts.
    init?(_ fold: MobScreenFold, frame: CGRect, rightToLeft: Bool) {
        let division = fold.division
        guard division.width > 0, division.height > 0 else { return nil }
        if division.width > division.height {
            self.init(
                axis: .vertical, lower: division.minY - frame.minY, upper: division.maxY - frame.minY,
                end: fold.slot.height - frame.minY)
        } else if rightToLeft {
            self.init(
                axis: .horizontal, lower: frame.maxX - division.maxX, upper: frame.maxX - division.minX,
                end: frame.maxX, rightToLeft: true)
        } else {
            self.init(
                axis: .horizontal, lower: division.minX - frame.minX, upper: division.maxX - frame.minX,
                end: fold.slot.width - frame.minX)
        }
    }

    /// True when a horizontal band is in right-to-left flow coordinates.
    let rightToLeft: Bool

    init(axis: Axis, lower: CGFloat, upper: CGFloat, end: CGFloat, rightToLeft: Bool = false) {
        self.axis = axis
        self.lower = lower
        self.upper = upper
        self.end = end
        self.rightToLeft = rightToLeft
    }

    /// `rect`, in flow coordinates within `bounds`, as the left-to-right rect
    /// to hand another layout.
    func flowRect(_ rect: CGRect, in bounds: CGRect) -> CGRect {
        guard rightToLeft else { return rect }
        return CGRect(x: bounds.minX + bounds.maxX - rect.maxX, y: rect.minY, width: rect.width, height: rect.height)
    }

    /// The band in the coordinates a Layout places in: its `bounds` are in
    /// its parent's space, with the container's own origin at `bounds.origin`.
    func placed(in bounds: CGRect) -> MobFoldBand {
        let shift = axis == .horizontal ? bounds.minX : bounds.minY
        return MobFoldBand(
            axis: axis, lower: lower + shift, upper: upper + shift, end: end + shift, rightToLeft: rightToLeft)
    }

    /// Whether `start..<end` along `axis` overlaps the band.
    func overlaps(_ start: CGFloat, _ end: CGFloat) -> Bool {
        start < upper && end > lower
    }

    /// The larger of the two regions of `start..<end` beside the band, the
    /// first one when they are equal; nil when neither has room.
    func largerRegion(_ start: CGFloat, _ end: CGFloat) -> (lower: CGFloat, upper: CGFloat)? {
        let before = lower - start
        let after = end - upper
        guard before > 0 || after > 0 else { return nil }
        return after > before ? (upper, end) : (start, lower)
    }
}

/// Measures where a screen root's container sits in its slot and hands its
/// layout the active division in the container's own coordinates.
///
/// The container is placed at the slot's top-leading corner (plus its
/// padding), and the fold layouts report the same size with or without a
/// band, so displacing children never moves the origin this measures.
struct MobFoldHost<Content: View>: View {
    let layout: (MobFoldBand?) -> AnyLayout
    let content: Content
    @Environment(\.mobScreenFold) private var fold
    @Environment(\.layoutDirection) private var layoutDirection
    @State private var frame: CGRect?

    init(layout: @escaping (MobFoldBand?) -> AnyLayout, @ViewBuilder content: () -> Content) {
        self.layout = layout
        self.content = content()
    }

    var body: some View {
        let layout = self.layout(band)
        layout { content }
            .onGeometryChange(for: CGRect.self) {
                $0.frame(in: .named(mobScreenSlotSpace))
            } action: { frame = $0 }
    }

    private var band: MobFoldBand? {
        guard let fold, let frame else { return nil }
        return MobFoldBand(fold, frame: frame, rightToLeft: layoutDirection == .rightToLeft)
    }
}

// ── Stacks ───────────────────────────────────────────────────────────────────

/// Lays a root Row or Column out with `inner` (the stack mob would use
/// anyway: an HStack / VStack, or the weighted layout) and keeps its children
/// off `band`. With no band, or nothing that would straddle it, it is `inner`,
/// with `inner`'s own cache: every screen root goes through here, on every
/// device, so the undisplaced path must cost what the stack alone costs.
private struct MobFoldStack {
    let axis: Axis
    let spacing: CGFloat
    let inner: AnyLayout
    let band: MobFoldBand?
    /// The sizes `inner` hands out along the main axis when it is the
    /// weighted layout (MOB-569), whose arithmetic is not a VStack's; nil for
    /// a VStack / HStack.
    let weightedSizes: ((ProposedViewSize, LayoutSubviews) -> [CGFloat])?
    /// The child's cross-axis alignment guide, as in MobWeightedStack.
    let crossGuide: (ViewDimensions) -> CGFloat

    func place(
        in bounds: CGRect, _ proposal: ProposedViewSize, _ subviews: LayoutSubviews,
        _ cache: inout AnyLayout.Cache
    ) {
        if let band = band?.placed(in: bounds), !subviews.isEmpty {
            let displaced = band.axis == axis
                ? placeAcross(band, bounds, proposal, subviews)
                : placeAlong(band, bounds, proposal, subviews)
            if displaced { return }
        }
        inner.placeSubviews(in: bounds, proposal: proposal, subviews: subviews, cache: &cache)
    }

    // A band across the main axis: split at the first child that would
    // straddle it. False, having placed nothing, when nothing needs to move.
    private func placeAcross(
        _ band: MobFoldBand, _ bounds: CGRect, _ proposal: ProposedViewSize, _ subviews: LayoutSubviews
    ) -> Bool {
        let sizes = naturalMainSizes(proposal, subviews)
        let start = main(bounds.origin)
        // A root stack hugs its content along its main axis, from the slot's
        // top-leading corner, so the room after the band runs to the end of
        // the slot rather than of the stack.
        let end = max(start + mainLength(bounds.size), band.end)
        var position = start
        var split: Int?
        for index in subviews.indices {
            let size = sizes[index]
            if !subviews[index][MobFoldExemptKey.self], band.overlaps(position, position + size) {
                split = index
                break
            }
            position += size + spacing
        }
        guard let split else { return false }

        // An explicit Range: slicing LayoutSubviews with a partial or closed
        // range traps in SwiftUI (macOS 27), a half-open one works.
        let after = subviews[split..<subviews.endIndex]
        let afterRoom = end - band.upper
        let afterOffer = propose(main: afterRoom, cross: crossOf(proposal))
        let afterSize = mobLayoutSize(inner, afterOffer, after)
        // Everything from the straddling child on has to fit after the band,
        // or moving it would push content off the screen: then nothing moves
        // and the child straddles the band (decision 4, case 3).
        guard mainLength(afterSize) <= afterRoom + 0.5 else { return false }

        let cross = crossLength(bounds.size)
        if split > 0 {
            let before = subviews[subviews.startIndex..<split]
            let offer = propose(main: max(0, band.lower - start), cross: crossOf(proposal))
            let size = mobLayoutSize(inner, offer, before)
            mobLayoutPlace(
                inner,
                band.flowRect(
                    rect(main: start, mainLength: mainLength(size), crossIn: bounds, crossLength: cross),
                    in: bounds),
                offer, before)
        }
        mobLayoutPlace(
            inner,
            band.flowRect(
                rect(main: band.upper, mainLength: mainLength(afterSize), crossIn: bounds, crossLength: cross),
                in: bounds),
            afterOffer, after)
        return true
    }

    // A band along the main axis: the whole stack goes into the larger
    // region beside it, when any child would straddle it. The regions are
    // the stack's own across its cross axis (a root Column fills the width),
    // so they keep the stack's padding. False, having placed nothing, when
    // nothing needs to move.
    private func placeAlong(
        _ band: MobFoldBand, _ bounds: CGRect, _ proposal: ProposedViewSize, _ subviews: LayoutSubviews
    ) -> Bool {
        let start = cross(bounds.origin)
        let end = start + max(crossLength(bounds.size), finite(crossOf(proposal)) ?? 0)
        let sizes = naturalMainSizes(proposal, subviews)
        let dimensions = subviews.indices.map {
            subviews[$0].dimensions(in: propose(main: sizes[$0], cross: crossOf(proposal)))
        }
        let guides = dimensions.map(crossGuide)
        let lead = guides.max() ?? 0
        let straddles = subviews.indices.contains { (index: Int) -> Bool in
            let from = start + lead - guides[index]
            return !subviews[index][MobFoldExemptKey.self]
                && band.overlaps(
                    from,
                    from + crossLength(CGSize(width: dimensions[index].width, height: dimensions[index].height)))
        }
        guard straddles, let beside = band.largerRegion(start, end) else { return false }
        let room = beside.upper - beside.lower
        let region = axis == .vertical
            ? CGRect(x: beside.lower, y: bounds.minY, width: room, height: bounds.height)
            : CGRect(x: bounds.minX, y: beside.lower, width: bounds.width, height: room)
        mobLayoutPlace(
            inner, band.flowRect(region, in: bounds), propose(main: mainOf(proposal), cross: room), subviews)
        return true
    }

    /// Where the stack would put each child along its main axis: the sizes a
    /// VStack / HStack hands out. Children are offered an equal share of what
    /// is left, least flexible first and higher layout priority before lower,
    /// which is SwiftUI's documented stack behaviour. Used only to find the
    /// child that would straddle the band; placement is always `inner`'s.
    private func naturalMainSizes(_ proposal: ProposedViewSize, _ subviews: LayoutSubviews) -> [CGFloat] {
        if let weightedSizes { return weightedSizes(proposal, subviews) }
        let cross = crossOf(proposal)
        guard let available = finite(mainOf(proposal)) else {
            return subviews.map { mainLength($0.sizeThatFits(propose(main: mainOf(proposal), cross: cross))) }
        }
        let minimum = subviews.map { mainLength($0.sizeThatFits(propose(main: 0, cross: cross))) }
        let maximum = subviews.map { mainLength($0.sizeThatFits(propose(main: .infinity, cross: cross))) }
        var sizes = [CGFloat](repeating: 0, count: subviews.count)
        var remaining = available - spacing * CGFloat(max(0, subviews.count - 1))
        for priority in Set(subviews.map(\.priority)).sorted(by: >) {
            let group = subviews.indices
                .filter { subviews[$0].priority == priority }
                .sorted { maximum[$0] - minimum[$0] < maximum[$1] - minimum[$1] }
            let reserved = subviews.indices
                .filter { subviews[$0].priority < priority }
                .reduce(0) { $0 + minimum[$1] }
            var left = remaining - reserved
            for (offset, index) in group.enumerated() {
                let offer = max(0, left / CGFloat(group.count - offset))
                let size = mainLength(subviews[index].sizeThatFits(propose(main: offer, cross: cross)))
                sizes[index] = size
                left -= size
                remaining -= size
            }
        }
        return sizes
    }

    private func finite(_ value: CGFloat?) -> CGFloat? {
        guard let value, value.isFinite else { return nil }
        return value
    }

    private func mainOf(_ proposal: ProposedViewSize) -> CGFloat? {
        axis == .horizontal ? proposal.width : proposal.height
    }

    private func crossOf(_ proposal: ProposedViewSize) -> CGFloat? {
        axis == .horizontal ? proposal.height : proposal.width
    }

    private func main(_ point: CGPoint) -> CGFloat { axis == .horizontal ? point.x : point.y }
    private func cross(_ point: CGPoint) -> CGFloat { axis == .horizontal ? point.y : point.x }
    private func mainLength(_ size: CGSize) -> CGFloat { axis == .horizontal ? size.width : size.height }
    private func crossLength(_ size: CGSize) -> CGFloat { axis == .horizontal ? size.height : size.width }

    private func propose(main: CGFloat?, cross: CGFloat?) -> ProposedViewSize {
        axis == .horizontal
            ? ProposedViewSize(width: main, height: cross)
            : ProposedViewSize(width: cross, height: main)
    }

    private func rect(main: CGFloat, mainLength: CGFloat, crossIn bounds: CGRect, crossLength: CGFloat) -> CGRect {
        axis == .horizontal
            ? CGRect(x: main, y: bounds.minY, width: mainLength, height: crossLength)
            : CGRect(x: bounds.minX, y: main, width: crossLength, height: mainLength)
    }
}

/// A screen root Column (MOB-202). `stackOrientation` matches a VStack's, so a
/// Spacer in it stays flexible vertically only.
struct MobFoldColumnLayout: Layout {
    let inner: AnyLayout
    let alignment: HorizontalAlignment
    let spacing: CGFloat
    let band: MobFoldBand?
    /// `inner`'s main-axis sizes when it is the weighted layout.
    var weightedSizes: ((ProposedViewSize, LayoutSubviews) -> [CGFloat])?

    static var layoutProperties: LayoutProperties {
        var properties = LayoutProperties()
        properties.stackOrientation = .vertical
        return properties
    }

    private var stack: MobFoldStack {
        MobFoldStack(
            axis: .vertical, spacing: spacing, inner: inner, band: band, weightedSizes: weightedSizes
        ) { [alignment] in $0[alignment] }
    }

    // The inner stack's cache, so the undisplaced path is exactly `inner`.
    // Rebuilt rather than updated: `inner` can change type (a weight coming
    // or going) under the same cache.
    func makeCache(subviews: Subviews) -> AnyLayout.Cache {
        inner.makeCache(subviews: subviews)
    }

    func updateCache(_ cache: inout AnyLayout.Cache, subviews: Subviews) {
        cache = inner.makeCache(subviews: subviews)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout AnyLayout.Cache) -> CGSize {
        inner.sizeThatFits(proposal: proposal, subviews: subviews, cache: &cache)
    }

    func placeSubviews(
        in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout AnyLayout.Cache
    ) {
        stack.place(in: bounds, proposal, subviews, &cache)
    }

    func spacing(subviews: Subviews, cache: inout AnyLayout.Cache) -> ViewSpacing {
        inner.spacing(subviews: subviews, cache: &cache)
    }
}

/// A screen root Row (MOB-202); see `MobFoldColumnLayout`.
struct MobFoldRowLayout: Layout {
    let inner: AnyLayout
    let alignment: VerticalAlignment
    let spacing: CGFloat
    let band: MobFoldBand?
    /// `inner`'s main-axis sizes when it is the weighted layout.
    var weightedSizes: ((ProposedViewSize, LayoutSubviews) -> [CGFloat])?

    static var layoutProperties: LayoutProperties {
        var properties = LayoutProperties()
        properties.stackOrientation = .horizontal
        return properties
    }

    private var stack: MobFoldStack {
        MobFoldStack(
            axis: .horizontal, spacing: spacing, inner: inner, band: band, weightedSizes: weightedSizes
        ) { [alignment] in $0[alignment] }
    }

    // See MobFoldColumnLayout.
    func makeCache(subviews: Subviews) -> AnyLayout.Cache {
        inner.makeCache(subviews: subviews)
    }

    func updateCache(_ cache: inout AnyLayout.Cache, subviews: Subviews) {
        cache = inner.makeCache(subviews: subviews)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout AnyLayout.Cache) -> CGSize {
        inner.sizeThatFits(proposal: proposal, subviews: subviews, cache: &cache)
    }

    func placeSubviews(
        in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout AnyLayout.Cache
    ) {
        stack.place(in: bounds, proposal, subviews, &cache)
    }

    func spacing(subviews: Subviews, cache: inout AnyLayout.Cache) -> ViewSpacing {
        inner.spacing(subviews: subviews, cache: &cache)
    }
}

/// A Row's stack. The screen's root Row is laid out by MobFoldRowLayout
/// around `layout`; `respectsFold` false (`respect_fold: false`) gives it no
/// band. `foldRoot` is fixed for a given position, so a fold coming or going
/// keeps the children's identity.
struct MobFoldRow<Content: View>: View {
    let layout: AnyLayout
    let alignment: VerticalAlignment
    let spacing: CGFloat
    let foldRoot: Bool
    let respectsFold: Bool
    /// `layout`'s main-axis sizes when it is the weighted row layout.
    let weightedSizes: ((ProposedViewSize, LayoutSubviews) -> [CGFloat])?
    let content: Content

    init(
        layout: AnyLayout, alignment: VerticalAlignment, spacing: CGFloat, foldRoot: Bool,
        respectsFold: Bool, weightedSizes: ((ProposedViewSize, LayoutSubviews) -> [CGFloat])?,
        @ViewBuilder content: () -> Content
    ) {
        self.layout = layout
        self.alignment = alignment
        self.spacing = spacing
        self.foldRoot = foldRoot
        self.respectsFold = respectsFold
        self.weightedSizes = weightedSizes
        self.content = content()
    }

    var body: some View {
        if foldRoot {
            MobFoldHost(layout: { [layout, alignment, spacing, respectsFold, weightedSizes] band in
                AnyLayout(MobFoldRowLayout(
                    inner: layout, alignment: alignment, spacing: spacing,
                    band: respectsFold ? band : nil, weightedSizes: weightedSizes))
            }) { content }
        } else {
            layout { content }
        }
    }
}

// ── Box ──────────────────────────────────────────────────────────────────────

/// A screen root Box (MOB-202): a ZStack whose children that would straddle
/// the band move into the larger region beside it.
///
/// A Box's ZStack hugs its children and the Box's frame then fills the
/// screen, so a ZStack's own bounds say nothing about the room beside the
/// band. This layout takes the space the Box's frame would give it on the
/// axes that frame fills (`fillsWidth` / `fillsHeight`), and places every
/// child in it as the ZStack inside that frame would have: aligned by
/// `alignment`.
struct MobFoldBoxLayout: Layout {
    let alignment: Alignment
    let fillsWidth: Bool
    let fillsHeight: Bool
    let band: MobFoldBand?

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let natural = mobLayoutSize(ZStackLayout(alignment: alignment), proposal, subviews)
        return CGSize(
            width: fillsWidth ? finite(proposal.width) ?? natural.width : natural.width,
            height: fillsHeight ? finite(proposal.height) ?? natural.height : natural.height
        )
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let band = band?.placed(in: bounds)
        for child in subviews {
            let moved = band.flatMap { band in
                child[MobFoldExemptKey.self] ? nil : displacement(band, bounds, proposal, child)
            }
            if let moved {
                place(child, in: moved.region, moved.offer)
            } else {
                place(child, in: bounds, proposal)
            }
        }
    }

    /// Place `child` in `rect` as a ZStack with `alignment` filling it would:
    /// its alignment point on the rect's.
    private func place(_ child: LayoutSubview, in rect: CGRect, _ proposal: ProposedViewSize) {
        let anchor = UnitPoint(x: fraction(true), y: fraction(false))
        child.place(
            at: CGPoint(x: rect.minX + rect.width * anchor.x, y: rect.minY + rect.height * anchor.y),
            anchor: anchor, proposal: proposal)
    }

    /// Where `child` goes instead of its own place, and what it is offered
    /// there; nil when it doesn't straddle the band or can't fit beside it.
    private func displacement(
        _ band: MobFoldBand, _ bounds: CGRect, _ proposal: ProposedViewSize, _ child: LayoutSubview
    ) -> (region: CGRect, offer: ProposedViewSize)? {
        let size = child.sizeThatFits(proposal)
        let horizontal = band.axis == .horizontal
        let length = horizontal ? bounds.width : bounds.height
        let childLength = horizontal ? size.width : size.height
        let start = horizontal ? bounds.minX : bounds.minY
        let from = start + (length - childLength) * fraction(horizontal)
        guard band.overlaps(from, from + childLength),
            let beside = band.largerRegion(start, start + length)
        else { return nil }

        let lower = beside.lower
        let room = beside.upper - lower
        let offer = horizontal
            ? ProposedViewSize(width: room, height: proposal.height)
            : ProposedViewSize(width: proposal.width, height: room)
        let fitted = child.sizeThatFits(offer)
        guard (horizontal ? fitted.width : fitted.height) <= room + 0.5 else { return nil }
        let region = horizontal
            ? CGRect(x: lower, y: bounds.minY, width: room, height: bounds.height)
            : CGRect(x: bounds.minX, y: lower, width: bounds.width, height: room)
        return (region, offer)
    }

    /// Where `alignment` puts a child along an axis: 0 leading/top, 0.5
    /// centre, 1 trailing/bottom. Custom alignments count as leading.
    private func fraction(_ horizontal: Bool) -> CGFloat {
        if horizontal {
            switch alignment.horizontal {
            case .center: return 0.5
            case .trailing: return 1
            default: return 0
            }
        }
        switch alignment.vertical {
        case .center: return 0.5
        case .bottom: return 1
        default: return 0
        }
    }

    private func finite(_ value: CGFloat?) -> CGFloat? {
        guard let value, value.isFinite else { return nil }
        return value
    }
}

// ── Running another layout over a slice of the subviews ──────────────────────

/// `layout`'s size for `subviews`, with a cache of its own.
private func mobLayoutSize<L: Layout>(
    _ layout: L, _ proposal: ProposedViewSize, _ subviews: L.Subviews
) -> CGSize {
    var cache = layout.makeCache(subviews: subviews)
    return layout.sizeThatFits(proposal: proposal, subviews: subviews, cache: &cache)
}

/// Let `layout` place `subviews` in `bounds`, with a cache of its own.
private func mobLayoutPlace<L: Layout>(
    _ layout: L, _ bounds: CGRect, _ proposal: ProposedViewSize, _ subviews: L.Subviews
) {
    var cache = layout.makeCache(subviews: subviews)
    layout.placeSubviews(in: bounds, proposal: proposal, subviews: subviews, cache: &cache)
}
