import SwiftUI

// The renderer's side of keeping a screen root's children off an active fold
// (MOB-202): which nodes may straddle it, and a Box's children laid out with
// MobFoldBoxLayout. The layouts themselves are in MobFoldLayout.swift.

/// Whether a screen root's child may straddle an active fold: a Spacer
/// paints nothing, scrolling content (a Scroll, a list) is not displaced, as
/// Apple's guidance has it (Tech Talk 111463), and an arrangement places its
/// own views around the fold (MOB-203).
func mobFoldExempt(_ node: MobNode) -> Bool {
    switch node.nodeType {
    case .spacer, .scroll, .lazyList, .arrangement: return true
    default: return false
    }
}

/// A Box's children in a ZStack. The screen's root Box lays them out with
/// MobFoldBoxLayout instead, which takes the room the Box's frames give it
/// on the axes they fill and moves a child that would straddle an active
/// fold beside it. `foldRoot` is fixed for a given position, so a fold coming
/// or going keeps the children's identity.
struct MobBoxStack: View {
    let node: MobNode
    let alignment: Alignment
    let foldRoot: Bool

    var body: some View {
        let content = ForEach(mobIdentifiedChildren(node.childNodes)) { item in
            MobNodeView(node: item.node)
                .layoutValue(key: MobFoldExemptKey.self, value: mobFoldExempt(item.node))
        }
        if foldRoot {
            // The frames MobBox puts around this: a fixed or filling width
            // (unless `fill_width: false`), a fixed or filling height.
            let fillsWidth = node.fixedWidth > 0 || !(node.fillWidthSet && !node.fillWidth)
            let fillsHeight = node.fixedHeight > 0 || node.fillHeight
            let respectsFold = node.respectFold
            MobFoldHost(layout: { [alignment] band in
                AnyLayout(MobFoldBoxLayout(
                    alignment: alignment, fillsWidth: fillsWidth, fillsHeight: fillsHeight,
                    band: respectsFold ? band : nil))
            }) { content }
        } else {
            ZStack(alignment: alignment) { content }
        }
    }
}
