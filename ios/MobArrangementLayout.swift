import SwiftUI

// `<Arrangement>` where Apple's ArrangementView doesn't exist (MOB-203): iOS
// before 27.1, or a build against an SDK older than 27.1. It follows the rule
// Apple's view was seen to follow on the iOS 27.3 simulator when there is no
// active fold (decisions/2026-10-01-fold-aware-layouts.md, decision 2):
//
// - overlay: the primary over the secondary, both filling the arrangement;
// - split (and automatic, which behaved as split): the window's size class
//   picks the direction. Regular in both: side by side when the arrangement
//   is wider than it is tall, stacked otherwise (a square stacks). Regular
//   width only: side by side. Regular height only: stacked. Compact in both:
//   the primary view only. When `axes` rules out the direction picked, the
//   primary view only; it never falls back to the other direction.
//
// Each view of a split gets an equal half, its content at the half's top
// leading corner, as Apple's does. No SDK or UIKit symbol here, so the macOS
// harness (test/native/arrangement_layout_test.swift) builds this file as is.

enum MobArrangementStyle: Equatable {
    case automatic, split, overlay

    init(_ name: String) {
        switch name {
        case "split": self = .split
        case "overlay": self = .overlay
        default: self = .automatic
        }
    }
}

struct MobArrangementAxes: OptionSet, Equatable {
    let rawValue: Int
    static let horizontal = MobArrangementAxes(rawValue: 1)
    static let vertical = MobArrangementAxes(rawValue: 2)
    static let both: MobArrangementAxes = [.horizontal, .vertical]

    init(rawValue: Int) { self.rawValue = rawValue }

    /// The renderer's `axes`; nil (not given) is both, Apple's default.
    init(_ name: String?) {
        switch name {
        case "horizontal": self = .horizontal
        case "vertical": self = .vertical
        default: self = .both
        }
    }
}

enum MobArrangementMode: Equatable {
    case sideBySide, stacked, primaryOnly, overlay
}

/// Where the two views go in an arrangement of `size`, in a window whose size
/// class is regular horizontally and/or vertically.
func mobArrangementMode(
    size: CGSize, style: MobArrangementStyle, axes: MobArrangementAxes,
    horizontalRegular: Bool, verticalRegular: Bool
) -> MobArrangementMode {
    if style == .overlay { return .overlay }
    let sideBySide: Bool
    switch (horizontalRegular, verticalRegular) {
    case (true, true): sideBySide = size.width > size.height
    case (true, false): sideBySide = true
    case (false, true): sideBySide = false
    case (false, false): return .primaryOnly
    }
    if sideBySide { return axes.contains(.horizontal) ? .sideBySide : .primaryOnly }
    return axes.contains(.vertical) ? .stacked : .primaryOnly
}

/// The fallback arrangement. It takes all the space it is offered, as
/// Apple's view does. The primary keeps its identity across every change of
/// mode; the secondary leaves the hierarchy while only the primary shows.
struct MobArrangementFallback<Primary: View, Secondary: View>: View {
    let style: MobArrangementStyle
    let axes: MobArrangementAxes
    let horizontalRegular: Bool
    let verticalRegular: Bool
    @ViewBuilder let primary: Primary
    @ViewBuilder let secondary: Secondary

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let mode = mobArrangementMode(
                size: size, style: style, axes: axes,
                horizontalRegular: horizontalRegular, verticalRegular: verticalRegular)
            let pane: CGSize = {
                switch mode {
                case .sideBySide: return CGSize(width: size.width / 2, height: size.height)
                case .stacked: return CGSize(width: size.width, height: size.height / 2)
                case .primaryOnly, .overlay: return size
                }
            }()
            let layout: AnyLayout = {
                switch mode {
                case .sideBySide: return AnyLayout(HStackLayout(spacing: 0))
                case .overlay: return AnyLayout(ZStackLayout(alignment: .topLeading))
                case .stacked, .primaryOnly: return AnyLayout(VStackLayout(spacing: 0))
                }
            }()
            layout {
                // zIndex puts the primary over the secondary in an overlay;
                // the stacks never overlap them.
                primary
                    .frame(width: pane.width, height: pane.height, alignment: .topLeading)
                    .zIndex(1)
                if mode != .primaryOnly {
                    secondary
                        .frame(width: pane.width, height: pane.height, alignment: .topLeading)
                }
            }
        }
    }
}
