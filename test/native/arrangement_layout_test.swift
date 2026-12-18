// Host test for ios/MobArrangementLayout.swift (MOB-203): the `<Arrangement>`
// fallback used before iOS 27.1, which follows the rule Apple's ArrangementView
// was seen to follow on the iOS 27.3 simulator with no active fold.
//
// Lays real SwiftUI views out in an NSHostingView on macOS and reads back the
// frames of the two views, so it exercises the fallback view itself, not only
// the rule. The arrangement sits in a screen slot built as MobRootView builds
// one (a top-leading frame filling the window), as a screen root would.
//
// Not covered: Apple's view (27.1+, compiled only against the 27.1 SDK), the
// size class read from SwiftUI's environment, and the renderer around each
// view (iOS only). The simulator checks in the PR cover those.

import AppKit
import SwiftUI

// ── Harness ─────────────────────────────────────────────────────────────────
@MainActor var frames: [String: CGRect] = [:]
@MainActor var failures = 0

extension View {
    func probe(_ name: String) -> some View {
        onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frames[name] = $0 }
    }

    /// A screen slot (the whole window) holding this view as its root: the
    /// root in a top-leading frame that fills it, as MobRootView builds one.
    func inSlot() -> some View {
        frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

@MainActor func layOut(_ view: some View, width: CGFloat, height: CGFloat) {
    frames = [:]
    let host = NSHostingView(rootView: view.frame(width: width, height: height, alignment: .topLeading))
    host.frame = CGRect(x: 0, y: 0, width: width, height: height)
    let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    host.layoutSubtreeIfNeeded()
    RunLoop.main.run(until: Date().addingTimeInterval(0.1))
}

@MainActor func expectFrame(_ name: String, _ view: String, _ expected: CGRect?) {
    let actual = frames[view]
    switch (actual, expected) {
    case (nil, nil):
        return
    case let (actual?, expected?)
    where abs(actual.minX - expected.minX) < 0.51 && abs(actual.minY - expected.minY) < 0.51
        && abs(actual.width - expected.width) < 0.51 && abs(actual.height - expected.height) < 0.51:
        return
    default:
        print("FAIL \(name): \(view) = \(actual.map { "\($0)" } ?? "absent"), expected \(expected.map { "\($0)" } ?? "absent")")
        failures += 1
    }
}

/// Both views fill their pane, so their frames are the panes.
func arrangement(
    _ style: MobArrangementStyle, _ axes: MobArrangementAxes = .both, regular: (Bool, Bool)
) -> some View {
    MobArrangementFallback(
        style: style, axes: axes, horizontalRegular: regular.0, verticalRegular: regular.1
    ) {
        Color.red.probe("primary")
    } secondary: {
        Color.blue.probe("secondary")
    }
    .inSlot()
}

let regularRegular = (true, true)
let regularCompact = (true, false)
let compactRegular = (false, true)
let compactCompact = (false, false)

/// One case: an arrangement filling a `width` × `height` window, and where
/// its two views must be (nil: not in the hierarchy).
@MainActor func check(
    _ name: String, _ style: MobArrangementStyle, _ axes: MobArrangementAxes = .both,
    regular: (Bool, Bool), width: CGFloat, height: CGFloat,
    primary: CGRect?, secondary: CGRect?
) {
    layOut(arrangement(style, axes, regular: regular), width: width, height: height)
    expectFrame(name, "primary", primary)
    expectFrame(name, "secondary", secondary)
}

/// The colour drawn at the window's (x, y), as 0xRRGGBB.
@MainActor func colour(of view: some View, width: CGFloat, height: CGFloat, x: Int, y: Int) -> UInt32? {
    let renderer = ImageRenderer(content: view.frame(width: width, height: height))
    renderer.scale = 1
    guard let image = renderer.cgImage,
        let data = image.dataProvider?.data as Data?
    else { return nil }
    let bytesPerPixel = image.bitsPerPixel / 8
    let offset = y * image.bytesPerRow + x * bytesPerPixel
    let info = image.bitmapInfo.rawValue & CGBitmapInfo.byteOrderMask.rawValue
    let (r, g, b) = info == CGBitmapInfo.byteOrder32Little.rawValue
        ? (data[offset + 2], data[offset + 1], data[offset])
        : (data[offset], data[offset + 1], data[offset + 2])
    return UInt32(r) << 16 | UInt32(g) << 8 | UInt32(b)
}

@main
enum ArrangementLayoutTest {
    @MainActor static func main() {
        run()
    }
}

@MainActor func run() {
    _ = NSApplication.shared

    // ── Split: the size class picks the direction ───────────────────────────

    // Regular in both: the arrangement's own shape decides. Wider than tall
    // goes side by side; taller, or square, stacks.
    check("regular/regular wide", .split, regular: regularRegular, width: 600, height: 400,
          primary: CGRect(x: 0, y: 0, width: 300, height: 400),
          secondary: CGRect(x: 300, y: 0, width: 300, height: 400))
    check("regular/regular tall", .split, regular: regularRegular, width: 400, height: 600,
          primary: CGRect(x: 0, y: 0, width: 400, height: 300),
          secondary: CGRect(x: 0, y: 300, width: 400, height: 300))
    check("regular/regular square stacks", .split, regular: regularRegular, width: 400, height: 400,
          primary: CGRect(x: 0, y: 0, width: 400, height: 200),
          secondary: CGRect(x: 0, y: 200, width: 400, height: 200))
    check("regular/regular one point wider", .split, regular: regularRegular, width: 401, height: 400,
          primary: CGRect(x: 0, y: 0, width: 200.5, height: 400),
          secondary: CGRect(x: 200.5, y: 0, width: 200.5, height: 400))

    // Regular width only: side by side, even when the arrangement is tall.
    check("regular/compact tall", .split, regular: regularCompact, width: 400, height: 600,
          primary: CGRect(x: 0, y: 0, width: 200, height: 600),
          secondary: CGRect(x: 200, y: 0, width: 200, height: 600))

    // Regular height only (a portrait phone, a closed Duo upright): stacked,
    // even when the arrangement is wide.
    check("compact/regular wide", .split, regular: compactRegular, width: 600, height: 400,
          primary: CGRect(x: 0, y: 0, width: 600, height: 200),
          secondary: CGRect(x: 0, y: 200, width: 600, height: 200))

    // Compact in both (a phone in landscape): the primary view only.
    check("compact/compact", .split, regular: compactCompact, width: 600, height: 400,
          primary: CGRect(x: 0, y: 0, width: 600, height: 400), secondary: nil)

    // Automatic is split.
    check("automatic", .automatic, regular: regularRegular, width: 600, height: 400,
          primary: CGRect(x: 0, y: 0, width: 300, height: 400),
          secondary: CGRect(x: 300, y: 0, width: 300, height: 400))

    // ── Axes: ruling out the direction picked leaves the primary only ───────

    check("vertical only, wide", .split, .vertical, regular: regularRegular, width: 600, height: 400,
          primary: CGRect(x: 0, y: 0, width: 600, height: 400), secondary: nil)
    check("horizontal only, tall", .split, .horizontal, regular: regularRegular, width: 400, height: 600,
          primary: CGRect(x: 0, y: 0, width: 400, height: 600), secondary: nil)
    // A portrait phone with horizontal only: it doesn't fall back to stacking.
    check("horizontal only, compact/regular", .split, .horizontal, regular: compactRegular,
          width: 600, height: 400,
          primary: CGRect(x: 0, y: 0, width: 600, height: 400), secondary: nil)
    check("horizontal only, wide", .split, .horizontal, regular: regularRegular, width: 600, height: 400,
          primary: CGRect(x: 0, y: 0, width: 300, height: 400),
          secondary: CGRect(x: 300, y: 0, width: 300, height: 400))
    check("vertical only, compact/regular", .split, .vertical, regular: compactRegular,
          width: 600, height: 400,
          primary: CGRect(x: 0, y: 0, width: 600, height: 200),
          secondary: CGRect(x: 0, y: 200, width: 600, height: 200))

    // ── Overlay: both fill the arrangement, the primary on top ──────────────

    for regular in [regularRegular, compactCompact] {
        check("overlay", .overlay, .horizontal, regular: regular, width: 600, height: 400,
              primary: CGRect(x: 0, y: 0, width: 600, height: 400),
              secondary: CGRect(x: 0, y: 0, width: 600, height: 400))
    }
    let drawn = colour(of: arrangement(.overlay, regular: regularRegular), width: 60, height: 40, x: 30, y: 20)
    // The primary is red, the secondary blue (system colours, not pure).
    let primaryOnTop = drawn.map { $0 >> 16 & 0xFF > $0 & 0xFF } ?? false
    if !primaryOnTop {
        print("FAIL overlay: drew \(drawn.map { String($0, radix: 16) } ?? "nothing") on top, expected the primary (red)")
        failures += 1
    }

    // ── A pane's content sits at the pane's top leading corner ──────────────

    layOut(
        MobArrangementFallback(
            style: .split, axes: .both, horizontalRegular: true, verticalRegular: true
        ) {
            Color.red.frame(width: 50, height: 20).probe("primary")
        } secondary: {
            Color.blue.frame(width: 50, height: 20).probe("secondary")
        }
        .inSlot(),
        width: 600, height: 400)
    expectFrame("hugging content", "primary", CGRect(x: 0, y: 0, width: 50, height: 20))
    expectFrame("hugging content", "secondary", CGRect(x: 300, y: 0, width: 50, height: 20))

    // Below a header, the arrangement takes the rest of a Column.
    layOut(
        VStack(alignment: .leading, spacing: 0) {
            Color.gray.frame(height: 100)
            arrangement(.split, regular: compactRegular)
        }.inSlot(),
        width: 400, height: 600)
    expectFrame("under a header", "primary", CGRect(x: 0, y: 100, width: 400, height: 250))
    expectFrame("under a header", "secondary", CGRect(x: 0, y: 350, width: 400, height: 250))

    if failures > 0 {
        print("arrangement_layout_test: \(failures) failure(s)")
        exit(1)
    }
    print("arrangement_layout_test: ok")
}
