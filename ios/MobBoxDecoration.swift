import SwiftUI

// Backgrounds for Box, Column and Row, in the node's corner shape (the clip on
// their children is MobCornerClip). Kept out of MobRootView.swift, which sits
// near swiftlint's file_length error. When the active theme has `glass: true`
// the BEAM renderer sets `useGlass` on every box that has a `background:` so we
// swap the solid fill for a translucent material. Liquid Glass landed on iOS 26;
// on older systems we fall back to `.ultraThinMaterial` (visually similar, less
// expensive). Without `useGlass` the original solid behaviour is kept.
extension View {
    @ViewBuilder
    func mobBoxBackground(node: MobNode) -> some View {
        let radius = node.cornerRadius
        let shape: AnyShape =
            radius > 0
            ? AnyShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
            : AnyShape(Rectangle())
        let fill = node.backgroundColor.map { Color($0) }

        if node.useGlass {
            // The glass surface must still carry the node's `background:`. The BEAM
            // only sets `useGlass` on boxes that asked for a background, so dropping
            // the colour here made every glassy box collapse to the same neutral
            // grey: selected/active chips became indistinguishable from unselected
            // siblings, and semantic fills (warning, accent, avatar variants) all
            // rendered identically. Android ignores `glass:` and keeps its solid
            // fill, so the same app stayed legible there and not here.
            //
            // `Glass.clear` (vs `Glass.regular`) — the surface is noticeably
            // more transparent; what's behind shows through. Card-style
            // surfaces look "floating" rather than "frosted". Switch to
            // `.regular` if a tinted, opaque-leaning glass is wanted.
            if #available(iOS 26.0, *) {
                // `Glass.tint` takes an Optional, so a box whose background failed
                // to resolve still gets plain untinted clear glass.
                self.glassEffect(.clear.tint(fill), in: shape)
            } else {
                // Pre-26 approximation. A material blurs whatever is behind it, so
                // the fill goes *behind* the material (a later `.background` sits
                // further back) and reads as frosted colour rather than being
                // painted over by the grey.
                self.background(.ultraThinMaterial, in: shape)
                    .background(fill ?? Color.clear, in: shape)
            }
        } else {
            // `in: shape` so the solid fill is clipped to the corner radius — without
            // it the fill is a plain rectangle and only the (separately-stroked)
            // border looks rounded, leaving square fill corners on non-glass boxes.
            self.background(fill ?? Color.clear, in: shape)
        }
    }
}
