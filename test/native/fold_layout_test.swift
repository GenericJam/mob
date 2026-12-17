// Host test for ios/MobFoldLayout.swift (MOB-202): a screen root Column, Row
// or Box keeps its direct children off an active fold.
//
// Lays real SwiftUI views out in an NSHostingView on macOS and reads back the
// frames, so it exercises the layouts themselves. The root is set up the way
// MobRootView sets up a screen slot: the division in the environment, in the
// coordinates of the `mobScreenSlotSpace` coordinate space, which is the
// root's own frame.
//
// Not covered: reading the regions from UIKit, the model, and the renderer's
// modifier chain around each child (iOS only). The Duo simulator checks in the
// PR cover those.

import AppKit
import SwiftUI

// ── Harness ─────────────────────────────────────────────────────────────────
@MainActor var frames: [String: CGRect] = [:]
@MainActor var failures = 0

extension View {
    // Follows the frame, not only the first one: MobFoldHost learns where the
    // root sits from its first layout, so the band applies from the second.
    func probe(_ name: String) -> some View {
        onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frames[name] = $0 }
    }

    func exempt() -> some View { layoutValue(key: MobFoldExemptKey.self, value: true) }

    /// A screen slot (the whole 400×600 window) holding this view as its
    /// root, with `division` (in slot coordinates) the window's active fold.
    /// Built as MobRootView builds a slot: the root in a top-leading frame
    /// that fills it, the coordinate space on that frame.
    func inSlot(_ division: CGRect?) -> some View {
        frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .coordinateSpace(.named(mobScreenSlotSpace))
            .environment(\.mobScreenFold, division.map { MobScreenFold(division: $0, slot: CGSize(width: 400, height: 600)) })
    }
}

@MainActor func layOut(_ view: some View, width: CGFloat = 400, height: CGFloat = 600) {
    frames = [:]
    let size = CGSize(width: width, height: height)
    let host = NSHostingView(rootView: view.frame(width: width, height: height, alignment: .topLeading))
    host.frame = CGRect(origin: .zero, size: size)
    let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    // Two passes: MobFoldHost learns its origin from the first layout.
    RunLoop.main.run(until: Date().addingTimeInterval(0.2))
    host.layoutSubtreeIfNeeded()
    RunLoop.main.run(until: Date().addingTimeInterval(0.2))
}

@MainActor func expect(_ name: String, _ actual: CGFloat?, _ expected: CGFloat, _ what: String) {
    guard let actual, abs(actual - expected) < 0.51 else {
        print("FAIL \(name): \(what) = \(actual.map { "\($0)" } ?? "missing"), expected \(expected)")
        failures += 1
        return
    }
}

// The root Column the renderer builds: a VStack in MobFoldHost, filling the
// width at the slot's top-leading corner.
struct Column<Content: View>: View {
    var spacing: CGFloat = 0
    @ViewBuilder let content: Content

    var body: some View {
        MobFoldHost(layout: { band in
            AnyLayout(MobFoldColumnLayout(
                inner: AnyLayout(VStackLayout(alignment: .leading, spacing: spacing)),
                alignment: .leading, spacing: spacing, band: band))
        }) { content }
            .frame(maxWidth: .infinity, alignment: .topLeading)
    }
}

struct Row<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        MobFoldHost(layout: { band in
            AnyLayout(MobFoldRowLayout(
                inner: AnyLayout(HStackLayout(alignment: .top, spacing: 0)),
                alignment: .top, spacing: 0, band: band))
        }) { content }
    }
}

struct Box<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        MobFoldHost(layout: { band in
            AnyLayout(MobFoldBoxLayout(alignment: .center, fillsWidth: true, fillsHeight: true, band: band))
        }) { content }
    }
}

func block(_ height: CGFloat) -> some View {
    Color.gray.frame(maxWidth: .infinity).frame(height: height)
}

let horizontalFold = CGRect(x: 0, y: 280, width: 400, height: 40) // orientation B
let verticalFold = CGRect(x: 180, y: 0, width: 40, height: 600) // orientation A, centred

@main
enum FoldLayoutTest {
    @MainActor static func main() {
        run()
    }
}

// swiftlint:disable:next function_body_length
@MainActor func run() {
    _ = NSApplication.shared

    // ── A band across a Column ───────────────────────────────────────────────

    // The third block (200..300) straddles 280..320: it and every later block
    // move to start at the band's far edge, in order; the first two stay.
    layOut(Column {
        block(100).probe("a")
        block(100).probe("b")
        block(100).probe("c")
        block(100).probe("d")
    }.inSlot(horizontalFold))
    expect("column across", frames["a"]?.minY, 0, "a y")
    expect("column across", frames["b"]?.minY, 100, "b y")
    expect("column across", frames["c"]?.minY, 320, "c y (moved past the band)")
    expect("column across", frames["d"]?.minY, 420, "d y (follows c)")

    // With no active division the same Column is a plain VStack.
    layOut(Column {
        block(100).probe("a")
        block(100).probe("b")
        block(100).probe("c")
    }.inSlot(nil))
    expect("column no band", frames["c"]?.minY, 200, "c y")

    // Nothing straddles: nothing moves, even with the band active.
    layOut(Column(spacing: 10) {
        block(80).probe("a")
        block(80).probe("b")
        block(80).probe("c")
    }.inSlot(horizontalFold))
    expect("column clear", frames["c"]?.minY, 180, "c y")

    // A child that may straddle (a Spacer, a Scroll) does, and nothing after
    // it moves: the footer stays pinned to the bottom.
    layOut(Column {
        block(100).probe("header")
        Spacer().probe("spacer").exempt()
        block(100).probe("footer")
    }.inSlot(horizontalFold))
    expect("column spacer", frames["spacer"]?.minY, 100, "spacer y")
    expect("column spacer", frames["footer"]?.minY, 500, "footer y")

    // The same Column with a block where the Spacer was: the body straddles,
    // but it and the footer (350) don't fit in the 280 after the band, so
    // moving them would push the footer off the screen. Nothing moves.
    layOut(Column {
        block(100).probe("header")
        block(250).probe("body")
        block(100).probe("footer")
    }.inSlot(horizontalFold))
    expect("column body", frames["body"]?.minY, 100, "body y")
    expect("column body", frames["footer"]?.minY, 350, "footer y")

    // With a Spacer above the body, the body (250..500) straddles and the
    // group after it (body and button, 350) still doesn't fit: nothing moves,
    // the button stays on screen.
    layOut(Column {
        block(100).probe("title")
        Spacer().exempt()
        block(250).probe("body")
        block(100).probe("button")
    }.inSlot(horizontalFold))
    expect("column group too long", frames["body"]?.minY, 250, "body y")
    expect("column group too long", frames["button"]?.minY, 500, "button y")

    // A child longer than the region after the band (600 - 320 = 280) can't
    // clear it: nothing moves.
    layOut(Column {
        block(150).probe("a")
        block(300).probe("tall")
        block(50).probe("c")
    }.inSlot(horizontalFold))
    expect("column too long", frames["tall"]?.minY, 150, "tall y")
    expect("column too long", frames["c"]?.minY, 450, "c y")

    // The band is taken in the Column's own coordinates: a Column 50 below the
    // slot's top sees the 280..320 band at 230..270.
    layOut(Column {
        block(100).probe("a")
        block(100).probe("b")
        block(100).probe("c")
    }.padding(.top, 50).inSlot(horizontalFold))
    expect("column offset", frames["b"]?.minY, 150, "b y (150..250 is clear)")
    expect("column offset", frames["c"]?.minY, 320, "c y (250..350 straddled; moved to 320)")

    // ── A band along a Column ────────────────────────────────────────────────

    // A full-width child straddles a vertical fold: the whole Column goes into
    // the larger region beside it, the leading one when they are equal.
    layOut(Column {
        block(100).probe("wide")
        Color.gray.frame(width: 100, height: 100).probe("narrow")
    }.inSlot(verticalFold))
    expect("column along", frames["wide"]?.minX, 0, "wide x")
    expect("column along", frames["wide"]?.width, 180, "wide width (leading region)")
    expect("column along", frames["narrow"]?.minX, 0, "narrow x")

    // The trailing region is larger: the Column goes there.
    layOut(Column {
        block(100).probe("wide")
    }.inSlot(CGRect(x: 150, y: 0, width: 40, height: 600)))
    expect("column along trailing", frames["wide"]?.minX, 190, "wide x")
    expect("column along trailing", frames["wide"]?.width, 210, "wide width")

    // Narrow children don't reach the band: nothing moves.
    layOut(Column {
        Color.gray.frame(width: 150, height: 100).probe("narrow")
    }.inSlot(verticalFold))
    expect("column along clear", frames["narrow"]?.minX, 0, "narrow x")
    expect("column along clear", frames["narrow"]?.width, 150, "narrow width")

    // A scrolling child may straddle: nothing moves.
    layOut(Column {
        block(100).probe("scroll").exempt()
    }.inSlot(verticalFold))
    expect("column along exempt", frames["scroll"]?.width, 400, "scroll width")

    // A fixed size wider than either region stays as it is.
    layOut(Column {
        Color.gray.frame(width: 300, height: 100).probe("fixed")
    }.inSlot(verticalFold))
    expect("column along fixed", frames["fixed"]?.width, 300, "fixed width")

    // ── A band across a Row ──────────────────────────────────────────────────

    layOut(Row {
        Color.gray.frame(width: 80, height: 50).probe("a")
        Color.gray.frame(width: 80, height: 50).probe("b")
        Color.gray.frame(width: 80, height: 50).probe("c")
    }.inSlot(verticalFold))
    expect("row across", frames["a"]?.minX, 0, "a x")
    expect("row across", frames["b"]?.minX, 80, "b x")
    expect("row across", frames["c"]?.minX, 220, "c x (160..240 straddled; moved past the band)")

    // Right to left the slot puts the hugging Row at its leading (right)
    // edge, flowing leftwards: a 320..400, b 240..320, c 160..240. A fold at
    // 220..260 is straddled by b, which moves (with c) past it towards the
    // left edge.
    layOut(Row {
        Color.gray.frame(width: 80, height: 50).probe("a")
        Color.gray.frame(width: 80, height: 50).probe("b")
        Color.gray.frame(width: 80, height: 50).probe("c")
    }.inSlot(CGRect(x: 220, y: 0, width: 40, height: 600))
        .environment(\.layoutDirection, .rightToLeft))
    expect("row across rtl", frames["a"]?.minX, 320, "a x")
    expect("row across rtl", frames["b"]?.minX, 140, "b x (moved to end at the band)")
    expect("row across rtl", frames["c"]?.minX, 60, "c x (follows b)")

    // ── A Box ────────────────────────────────────────────────────────────────

    // A centred child (150..250) straddles the vertical fold and moves into
    // the leading region, centred there; a child clear of it stays put.
    layOut(Box {
        Color.gray.frame(width: 100, height: 100).probe("centred")
        Color.gray.frame(width: 20, height: 20).offset(y: -200).probe("clear")
    }.inSlot(verticalFold))
    expect("box", frames["centred"]?.minX, 40, "centred x (centred in 0..180)")
    expect("box", frames["centred"]?.minY, 250, "centred y (unchanged)")

    // Under a horizontal fold the larger region is below it.
    layOut(Box {
        Color.gray.frame(width: 100, height: 100).probe("centred")
    }.inSlot(CGRect(x: 0, y: 260, width: 400, height: 40)))
    expect("box below", frames["centred"]?.minY, 400, "centred y (centred in 300..600)")

    // A child that can't fit beside the band stays where it was.
    layOut(Box {
        Color.gray.frame(width: 300, height: 100).probe("wide")
    }.inSlot(verticalFold))
    expect("box too wide", frames["wide"]?.minX, 50, "wide x")

    // No band: a plain centred ZStack.
    layOut(Box {
        Color.gray.frame(width: 100, height: 100).probe("centred")
    }.inSlot(nil))
    expect("box no band", frames["centred"]?.minX, 150, "centred x")

    if failures > 0 {
        print("fold_layout_test: \(failures) failure(s)")
        exit(1)
    }
    print("fold_layout_test: ok")
}
