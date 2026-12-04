import SwiftUI

// `corner_radius` clips a Box, Column or Row's children to the rounded shape
// (MOB-602), as Android's nodeModifier does (`m.clip(shape)`): a full-bleed
// child, such as a progress bar's bands, keeps the parent's rounded ends.
// Applied after the background and before the border stroke, so the stroke's
// outer half still draws, and a Column or Row background that reaches into the
// safe area is cut to the node's rounded frame. A square container (radius 0)
// is not clipped: children that overflow it stay visible on both platforms,
// and a square Column's background still fills the safe area behind it.
//
// The clip is always applied, with a shape that is unbounded at radius 0. An
// if/else on the radius would be a _ConditionalContent branch: a radius
// crossing zero would tear the subtree down and reset its text fields, focus
// and other view state.
struct MobCornerClip: ViewModifier {
    let radius: CGFloat

    func body(content: Content) -> some View {
        content.clipShape(MobCornerClipShape(radius: radius))
    }
}

struct MobCornerClipShape: Shape {
    let radius: CGFloat

    func path(in rect: CGRect) -> Path {
        guard radius > 0 else {
            return Path(rect.insetBy(dx: -1_000_000, dy: -1_000_000))
        }
        return RoundedRectangle(cornerRadius: radius, style: .continuous).path(in: rect)
    }
}
