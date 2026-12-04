// Host test for ios/MobCornerClip.swift (MOB-602): `corner_radius` on a Box,
// Column or Row clips the children to the rounded shape, a radius of 0 clips
// nothing, and a radius change keeps the subtree's view state.
//
// Renders real SwiftUI views on macOS with the shipped file. Not covered: the
// renderer's wiring (which nodes get the clip, background → clip → border, the
// weighted frame), which needs the iOS renderer; the simulator checks in the PR
// cover that.

import AppKit
import SwiftUI

@MainActor var failures = 0

@MainActor func expectTrue(_ name: String, _ condition: Bool, _ what: String) {
    if !condition {
        print("FAIL \(name): \(what)")
        failures += 1
    }
}

// Renders `view` at scale 1 and returns its alpha channel, read by (x, y) from
// the top-left corner, in points.
@MainActor func alpha(_ view: some View, width: Int, height: Int) -> (Int, Int) -> UInt8 {
    let renderer = ImageRenderer(content: view.frame(width: CGFloat(width), height: CGFloat(height)))
    renderer.scale = 1
    guard let image = renderer.cgImage,
          let context = CGContext(
              data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
          )
    else { fatalError("could not render the view") }
    context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    let bytes = context.data!.bindMemory(to: UInt8.self, capacity: width * height * 4)
    return { x, y in withExtendedLifetime(context) { bytes[(y * width + x) * 4 + 3] } }
}

@MainActor final class InitCounter: ObservableObject {
    static var made = 0
    init() { InitCounter.made += 1 }
}

// Stands in for any stateful descendant: a text field's text, focus, a toggle.
struct StatefulChild: View {
    @StateObject private var counter = InitCounter()
    var body: some View { Color.blue }
}

@MainActor final class RadiusSource: ObservableObject {
    @Published var value: CGFloat = 0
}

struct ClippedHost: View {
    @ObservedObject var radius: RadiusSource
    var body: some View {
        StatefulChild().frame(width: 100, height: 50).modifier(MobCornerClip(radius: radius.value))
    }
}

@main
enum CornerClipTest {
    @MainActor static func main() {
        run()
    }
}

@MainActor func run() {
    _ = NSApplication.shared

    // A full-bleed child of a rounded container: the corners are cut, the
    // middle is drawn.
    let rounded = alpha(Color.red.modifier(MobCornerClip(radius: 30)), width: 200, height: 80)
    expectTrue("radius 30", rounded(2, 2) == 0, "top-left corner pixel is clipped")
    expectTrue("radius 30", rounded(197, 77) == 0, "bottom-right corner pixel is clipped")
    expectTrue("radius 30", rounded(100, 40) == 255, "centre pixel is drawn")
    expectTrue("radius 30", rounded(100, 1) == 255, "top edge between the corners is drawn")

    // A child hanging off a square container's leading edge (a badge, an
    // `offset_x` ring) still draws: radius 0 clips nothing, as on Android.
    func overhang(_ radius: CGFloat) -> (Int, Int) -> UInt8 {
        alpha(
            Color.gray.frame(width: 200, height: 60)
                .overlay(alignment: .topLeading) { Color.orange.frame(width: 60, height: 30).offset(x: -20) }
                .modifier(MobCornerClip(radius: radius))
                .padding(40),
            width: 280, height: 140
        )
    }
    expectTrue("radius 0", overhang(0)(25, 50) == 255, "a child overflowing a square container draws")
    expectTrue("radius 12", overhang(12)(25, 50) == 0, "a child overflowing a rounded container is clipped")

    // A Column's `.background(Color)` reaches into the safe area (a root
    // Column's colour under the status bar). Radius 0 must leave that reach
    // alone; a rounded node cuts it to its own frame.
    func underTopInset(_ radius: CGFloat) -> (Int, Int) -> UInt8 {
        alpha(
            Color.clear.frame(width: 200, height: 60)
                .background(Color.green)
                .modifier(MobCornerClip(radius: radius))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .safeAreaInset(edge: .top, spacing: 0) { Color.clear.frame(height: 30) },
            width: 200, height: 120
        )
    }
    expectTrue("radius 0", underTopInset(0)(100, 10) == 255, "the background fills the safe area above the node")
    expectTrue("radius 12", underTopInset(12)(100, 10) == 0, "a rounded node's background stops at its frame")
    expectTrue("radius 12", underTopInset(12)(100, 60) == 255, "a rounded node's own frame is drawn")

    // Changing the radius, including across 0, must not remount the subtree.
    let radius = RadiusSource()
    let host = NSHostingView(rootView: ClippedHost(radius: radius))
    host.frame = CGRect(x: 0, y: 0, width: 100, height: 50)
    let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    window.contentView = host
    for value in [0, 20, 0, 8] as [CGFloat] {
        radius.value = value
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    }
    expectTrue(
        "radius change", InitCounter.made == 1,
        "the child's @StateObject was created \(InitCounter.made) times; a radius change remounted it"
    )

    if failures > 0 {
        print("corner_clip_test: \(failures) failure(s)")
        exit(1)
    }
    print("corner_clip_test: ok")
}
