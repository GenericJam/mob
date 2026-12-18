import SwiftUI

// `<Arrangement>` (MOB-203): Apple's ArrangementView on iOS 27.1 and later,
// built against the iOS 27.1 SDK or newer (mob_dev defines MOB_IOS_SDK_27_1,
// decision 8 of decisions/2026-10-01-fold-aware-layouts.md); the fallback in
// MobArrangementLayout.swift everywhere else.
//
// SwiftUI's ArrangementView rather than UIKit's UIArrangementViewController:
// mob renders one SwiftUI tree per screen, and the SwiftUI view keeps both
// panes in it, with their identity, environment and the screen's tap routing
// unchanged. The controller would need a hosting controller per pane, and the
// panes' state would no longer be part of the screen's tree.
//
// The screen root's fold handling leaves an arrangement alone: mobFoldExempt
// (MobFoldRoot.swift) lets one straddle the fold as a root child, and an
// arrangement root never gets the fold host. Apple's view places its own
// panes around the fold.

struct MobArrangementView: View {
    let node: MobNode
    // The window's size class: the pair MobRootView reports as
    // `assigns.size_class`, so the fallback agrees with what the screen sees.
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    var body: some View {
        // Mob.Renderer sends exactly two children.
        let children = node.childNodes
        if children.count == 2 {
            #if MOB_IOS_SDK_27_1
            if #available(iOS 27.1, *) {
                MobSystemArrangement(
                    style: MobArrangementStyle(node.arrangementStyle),
                    axes: node.arrangementAxes.map { MobArrangementAxes($0).axisSet }
                ) {
                    MobNodeView(node: children[0])
                } secondary: {
                    MobNodeView(node: children[1])
                }
            } else {
                fallback(children)
            }
            #else
            fallback(children)
            #endif
        }
    }

    private func fallback(_ children: [MobNode]) -> some View {
        MobArrangementFallback(
            style: MobArrangementStyle(node.arrangementStyle),
            axes: MobArrangementAxes(node.arrangementAxes),
            horizontalRegular: horizontalSizeClass == .regular,
            verticalRegular: verticalSizeClass == .regular
        ) {
            MobNodeView(node: children[0])
        } secondary: {
            MobNodeView(node: children[1])
        }
    }
}

extension MobArrangementAxes {
    var axisSet: Axis.Set {
        var set: Axis.Set = []
        if contains(.horizontal) { set.insert(.horizontal) }
        if contains(.vertical) { set.insert(.vertical) }
        return set
    }
}

#if MOB_IOS_SDK_27_1
/// Apple's arrangement. `axes` nil leaves the style's own default; Apple's
/// automatic style takes none (Mob.Renderer rejects `axes` with it).
@available(iOS 27.1, *)
struct MobSystemArrangement<Primary: View, Secondary: View>: View {
    let style: MobArrangementStyle
    let axes: Axis.Set?
    @ViewBuilder let primary: Primary
    @ViewBuilder let secondary: Secondary

    var body: some View {
        let view = ArrangementView { primary } secondary: { secondary }
        switch (style, axes) {
        case (.split, let axes?): view.arrangementViewStyle(.split.axes(axes))
        case (.split, nil): view.arrangementViewStyle(.split)
        case (.overlay, let axes?): view.arrangementViewStyle(.overlay.axes(axes))
        case (.overlay, nil): view.arrangementViewStyle(.overlay)
        case (.automatic, _): view.arrangementViewStyle(.automatic)
        }
    }
}
#endif
