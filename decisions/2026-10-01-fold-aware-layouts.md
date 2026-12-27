# Fold-aware layouts: size class and reserved regions, never orientation

- Date: 2026-10-01
- Status: accepted
- Ticket: MOB-208 (epic MOB-200; records the design for MOB-201, MOB-202,
  MOB-203, MOB-204, MOB-206, MOB-243, MOB-244, MOB-245)

## Context

Apple announced iPhone Duo, a foldable iPhone, on 2026-09-09. It ships on
2026-10-23 running iOS 27.1. It has a compact outer display and a large inner
display that folds. The developer surface for it ships in Xcode 27.1 and the
iOS 27.1 SDK. Several mob primitives have to grow to meet it, and this record
fixes their shape before the first of them ships and becomes hard to change.

What can be checked on the machine where this was written: Xcode 27.0 (build
27A266a), the iOS 27.0 SDK, and the iOS 27.0 and 26.5 simulator runtimes.
There is no 27.1 SDK and no Duo simulator. So every Apple claim below comes
from Apple's published material. Where a claim could also be checked against
the 27.0 SDK headers, it was, and the record says so.

### Sources

All fetched on 2026-10-01.

- [Get ready for iPhone Duo](https://developer.apple.com/iphone-duo/), the
  developer landing page that indexes everything below.
- [Build for iPhone Duo with new resources](https://developer.apple.com/news/?id=nyuppv9r),
  Apple developer news, 2026-09-18: the Xcode 27.1 beta, design kits and
  workshops. It makes no API claims. The 2026-09-16 post
  [Get ready with the latest beta releases](https://developer.apple.com/news/?id=rfb1rooi)
  confirms the 2026-10-23 date, iOS 27.1, and that "Xcode 27.1 will add
  development support for iPhone Duo".
- Tech Talk 111461, [Prepare your app for iPhone Duo](https://developer.apple.com/videos/play/tech-talks/111461/)
  (transcript): size classes, orientation, safe areas, reserved regions, SDK
  behaviour.
- Tech Talk 111464, [Leverage multiple displays and scenes on iPhone Duo](https://developer.apple.com/videos/play/tech-talks/111464/)
  (transcript): the hinge, Split View multitasking, multiple scenes, scene
  accessories.
- Tech Talk 111463, [Strike a pose with adaptive layouts on iPhone Duo](https://developer.apple.com/videos/play/tech-talks/111463/)
  (transcript): reserved regions in detail, displacement patterns,
  `ArrangementView`.
- [Preparing your app for iPhone Duo](https://developer.apple.com/documentation/technologyoverviews/preparing-your-app-for-iphone-duo),
  a documentation article.
- [Designing for iPhone Duo](https://developer.apple.com/design/human-interface-guidelines/designing-for-iphone-duo),
  the Human Interface Guidelines page (read through its JSON data feed; the
  HTML page renders client-side).
- Android: [`FoldingFeature`](https://developer.android.com/reference/androidx/window/layout/FoldingFeature)
  (Jetpack WindowManager) and the
  [`Sensor`](https://developer.android.com/reference/android/hardware/Sensor)
  reference, which lists `TYPE_HINGE_ANGLE`.

Watched as transcripts only, not as video: the chapter timings and on-screen
demos were not checked frame by frame. Not read: Tech Talks 111462 (bars),
111465 (camera) and 111466 (design), and the Group Lab Q&A.

### What Apple's material says, and where the tickets got it wrong

The MOB-200 tickets were written from the same talks, but several of their
claims don't match what Apple published. The decisions below follow the
sources. Each correction is noted where it matters.

1. **Apple advises against orientation-keyed layout; it does not deprecate
   it.** 111461: "The inner display doesn't honor your supported interface
   orientations. As with Idiom, avoid checking interface orientation for
   layout decisions. Use size classes instead." The documentation article
   adds: "Don’t use `userInterfaceIdiom` or `UIInterfaceOrientation` for
   layout decisions in your UIKit app." What 111461 *does* say will be
   deprecated is referencing the **main screen**: "It's ambiguous and will
   be deprecated in a future release." The talk names no API. The 27.0 SDK
   already marks `UIScreen.mainScreen` (`UIScreen.main`) `API_DEPRECATED`
   as of iOS 26.0 (`UIScreen.h`), so which API the talk means is
   unverified; either way it isn't orientation. MOB-208's ticket text says
   Apple "deprecates orientation-keyed layout"; that overstates it.
   *(Corrected 2026-12-17, MOB-205: SDK — in the iOS 27.3 SDK `mainScreen`
   keeps its iOS 26.0 deprecation, and iOS 27.0 deprecates two more
   screen-and-orientation APIs: `-[UIScreen displayLinkWithTarget:selector:]`
   ("Use the equivalent display link API on UIWindowScene") and
   `supportedInterfaceOrientationsForWindow:` on `UIApplication` and its
   delegate ("Use UIWindowSceneDelegate.supportedInterfaceOrientations(for:)
   instead"). Which of these the talk means is still not stated. Duo
   simulator — `UIScreen.mainScreen` is always the outer panel, 466×678, even
   while the app runs on the inner display (MOB-628). Hardware unverified
   (MOB-209). See the addendum.)*
2. **Size classes on Duo.** 111461: on the outer display, compact horizontal
   with regular vertical in portrait, and compact in both in landscape, like
   other iPhones. The inner display is regular in both. Duo is "still an
   iPhone app" (111461). Apple names no new idiom; that the idiom stays
   `.phone` is an inference. Likewise no source states a `UIDeviceFamily`
   value for Duo, and plain iPhone family 1 is an inference. Both stay
   unverified until a 27.1 SDK or a built Duo app can be checked.
   *(Corrected 2026-12-17, MOB-205: SDK — the 27.3 SDK adds no
   `UIUserInterfaceIdiom` case. Duo simulator — `UIDevice.userInterfaceIdiom`
   is `.phone` and the model "iPhone" on both displays, and an app with
   `UIDeviceFamily` `[1, 2]` installs and runs. Hardware unverified (MOB-209).
   See the addendum.)*
   The HIG says: "A compact width layout for the outer display and a regular
   width layout for the inner display give you the fundamentals for every
   pose."
3. **Reserved regions** come in two kinds (111463 and the documentation
   article). A *division* is the fold, splitting a large area into smaller
   ones. An *occlusion* is a hardware element covering part of the view:
   the inner front camera when it is active, and the outer front camera,
   which always occludes. A region is *active* or *inactive*. The fold's
   division is active only while the device is partially folded; when the
   device is flat it is inactive with zero width. *(Corrected 2026-12-17,
   MOB-205: on the Duo simulator the flat device's division is not zero
   width. It is an inactive 40-pt band across the hinge, 40×669 at x 455.5 in
   a 951×669 window or 669×40 at y 455.5 in a 669×951 one, with 20-pt
   margins along the fold axis. Half-open, the same band becomes active.
   Hardware unverified (MOB-209). See the addendum.)* Queries return only active
   regions unless `includeInactive` is passed, and Apple suggests using
   inactive regions for decisions such as an even number of grid columns.
   The API is `GeometryProxy.reservedRegions(kind:options:...)` in SwiftUI
   and `UIView.reservedRegions(kind:options:)` in UIKit, new in iOS 27.1.
   The HIG introduces them with "In addition to standard considerations for
   safe areas". They are not part of the safe area.
4. **`ArrangementView` / `UIArrangementViewController`** is a container for
   a primary and a secondary view, with a *split* style and an *overlay*
   style (111463, documentation article, HIG). It takes the size classes,
   the aspect ratio and any active division as inputs, and decides whether
   each view is shown and where. Split places the views side by side when
   the container is wider than it is tall, and stacked when it is taller. Its axes
   can be restricted, and when it cannot split along its primary axis it
   shows only the primary view. Overlay layers primary over secondary when
   there is no active division, and puts them on either side of the fold
   when there is one. *(Corrected 2026-12-18, MOB-203: what Apple wrote is
   above; what Apple's view does on the iOS 27.3 simulator differs. The
   window's size class, not only the container's aspect ratio, picks the
   split direction: regular in both, the aspect ratio (a square stacks);
   regular width only, side by side; regular height only, stacked whatever
   the aspect ratio; compact in both, the primary view only. Restricted
   `axes` that rule out the direction picked show the primary view only;
   the view never falls back to the other direction. Overlay behaves as
   written. Simulator only, hardware unverified (MOB-209). See the MOB-203
   addendum.)* Where an arrangement may sit is stated three
   slightly different ways. The documentation article says to avoid placing
   one "inside a navigation split view, list, scroll view". 111463 says not
   to put navigation containers such as `NavigationSplitView`s *inside* an
   arrangement, and not to put an arrangement inside `List`/`ScrollView`.
   The HIG says to place navigation containers, including navigation split
   views, "around it rather than within it". 111463's own sample puts an
   `ArrangementView` inside a `NavigationStack`.
5. **The hinge is for effects.** 111464: "Hinge data is observed live, and
   is ideal for driving interactions or effects. For layout, use the
   arrangement and region APIs." The APIs are SwiftUI `onHingeChange` and
   UIKit `UIHingeInteraction`. They report a status (closed, partially open,
   fully open) and a continuous angle, and a nil hinge means the device has
   none. The MOB-208 2026-09-14 comment says "layout stays on size class";
   Apple's actual wording names the arrangement and region APIs, with size
   classes as the general resizing signal (111461).
6. **The outer display is not "accessory-only".** 111464: "On the outer
   display of iPhone Duo, new windows cannot be created. That behavior is
   reserved for the inner display." When the device is closed, the app's
   main UI runs on the outer display as on any iPhone. What is restricted
   is creating *additional* windows there. While the device is open, the
   only way described to put content on the outer display is
   `CameraCaptureAccessory`. It is available when the app is full screen on
   the inner display *and* has an active camera session, and it is
   registered on the same view as the camera UI. MOB-244 and the MOB-208
   comment both state the stronger "accessory-only" claim.
7. **Scene accessories are not Duo-only, and the container API is not
   27.1.** 111464 presents scene accessories as an iPhone and iPad concept
   ("using your iPhone as a controller for a game on an external display"),
   with `CameraCaptureAccessory` as the new Duo case. The **iOS 27.0 SDK on
   this machine** declares `View.sceneAccessory(content:)`,
   `SceneAccessoryContent` and `onAvailabilityChange(perform:)` as
   `@available(iOS 27.0, *)`, and UIKit's `UISceneAccessory` as
   `API_AVAILABLE(ios(27.0))`. Its UIKit header offers one kind of
   accessory: external and non-interactive, created through two factory
   overloads of `externalNonInteractive(sceneConfiguration:)` (with and
   without `userInfo`). It is presented, for example, "when an external
   display is connected", and it takes a `UISceneConfiguration`. The
   header's own description: "the app must
   remain fully functional without them." `CameraCaptureAccessory` is
   **absent** from the 27.0 SDK. It is expected to be 27.1 API, but its
   availability annotation has not been seen. *(Corrected 2026-12-17,
   MOB-205: SDK — it is `@available(iOS 27.1, *)`, and UIKit gains
   `cameraCaptureSceneAccessoryWithConfiguration:` at `ios(27.1)`. See the
   addendum.)*
8. **Multiple scenes reuse iPad's API.** 111464: "iPhone Duo is the first
   iPhone to support multiple instances of your app's UI. If your app
   supports this on iPad, it will on iPhone Duo as well." Apple's advice is
   to handle errors when requesting a scene and to use
   `UIWindowSceneActivationAction`, "which automatically hides when new
   windows aren't available". The 27.0 SDK headers declare
   `UIWindowSceneActivationAction` and `UIWindowSceneActivationInteraction`
   as `API_AVAILABLE(ios(15.0))`. MOB-245 calls `UIWindowSceneActivation` a
   27.1 API; it is not. The new part is that iPhone now allows it.
9. **SDK behaviour** (111461). Apps not rebuilt for iOS 27 still run on
   Duo. Closed, they use the space to the left of the status bar and
   camera; open, they get "a familiar size and aspect ratio". An app built
   with the iOS 27 SDK extends to the left of the status bar on the inner
   display. One built
   with the iOS 27.1 SDK reaches the screen edge, and its standard navigation
   bars and toolbars lay out vertically on the side. Apple attributes this
   to SDK linkage and names no plist opt-in for it. Whether 27.1 adds any
   plist metadata is unverified. *(Corrected 2026-12-17, MOB-205: SDK — the
   27.3 SDK headers document no plist key for it. The one public opt-out is
   for the vertical bars only: `UIViewController.preferredVerticalBarBehavior`
   returning `.disabled` (iOS 27.1) moves bar content back to horizontal bars;
   nothing opts out of reaching the panel edge. Duo simulator — a mob app
   linked against 27.3 runs edge to edge with a vertical status bar. See the
   addendum.)* "iPhone Duo will continue to honor the
   UIRequiresFullScreen key, but your app will still resize when someone
   opens or closes their iPhone Duo." 111464: "All apps participate in
   multitasking on iPhone Duo" (sentence truncated).
10. **Safe areas are asymmetric** (111461): "avoid assuming that insets on
    opposite sides are equal." Vertical bars can sit on the left in
    landscape and in Split View.

**Ticket claims no source confirms.** The MOB-208 ticket says hand-rolling a
split with reserved regions "loses the fold-transition animation and the
Split-View integration". The sources say neither; they say that system
containers adapt to reserved regions automatically. MOB-203 expects a closed
device to collapse an arrangement to its primary pane "per `ArrangementView`
default". The published rule is aspect-ratio based: a split arrangement on a
tall outer display stacks its two views unless its axes are restricted. Both
claims stay unverified until the 27.1 simulator is available. *(Corrected
2026-12-17, MOB-205: the Duo simulator is now available, but neither claim
was checked: no `ArrangementView` was built, so the closed-device
arrangement behaviour stays open for MOB-203.)* *(Corrected 2026-12-18,
MOB-203: on the Duo simulator a closed device does not simply collapse to
the primary pane, and the published aspect-ratio rule doesn't predict it
either. Closed in orientation A (compact width, regular height) a split
arrangement stacks both views; closed in orientation B (compact in both) it
shows the primary view only. Both follow from the size-class rule in the
MOB-203 addendum. Hardware unverified (MOB-209).)*

**Internal tension in 111461.** It says both "The inner display doesn't honor
your supported interface orientations" and "iPhone Duo respects your
supported interface orientations, but your app will scale on the inner
display". The second is probably about the outer display, or about scaling
instead of rotating. Because of this, decision 1 leaves
`lock_orientation/1` on the inner display as unverified rather than
concluding anything. *(Corrected 2026-12-17, MOB-205: on the Duo simulator,
on the inner display the lock updates the scene's orientation preferences
(UIKit logs "Scene updated orientation preferences") but the window does not
rotate; on the outer display it rotates the app. Hardware unverified
(MOB-209). See the addendum.)*

### What mob has today

- `:safe_area` is always on the socket as `%{top:, right:, bottom:, left:}`
  (`guides/screen_lifecycle.md`). Screens apply it themselves. The root
  respects the top inset automatically: `MobRootView` uses
  `.ignoresSafeArea(.container, edges: [.bottom, .horizontal])`, which ignores
  the bottom and sides and keeps the top.
- `Mob.Device.orientation/0`, the `:display` subscription's
  `{:mob_device, :orientation_changed, _}`, and
  `Mob.Device.lock_orientation/1`.
- One screen tree per screen process, presented in one window
  (`decisions/2026-09-04-two-slot-screen-presentation.md`,
  `decisions/2026-08-28-screen-processes-and-supervision.md`).
- The iOS deployment floor is iOS 17.0: `arm64-apple-ios17.0` in mob_new's
  `build.zig.eex` and `build_device.zig.eex`, and in mob_dev's
  `release.ex`.

## Decision

### 1. Layout keys on size class, never on orientation

The layout signal is the `:size_class` assign that MOB-204 is adding: a
`{horizontal, vertical}` tuple of `:compact | :regular`, sent to screens on
change as `{:mob_size_class_changed, new}`. It is the signal for choosing
the *layout mode* (compact or regular). Duo's fold, iPad, Split View, Slide
Over and rotation reach a screen through it **only when they cross a
size-class boundary**. Rotating the open inner display, which stays
`{:regular, :regular}`, sends nothing. Apple names scene geometry alongside
size classes (111464). Geometry-sensitive layout below the size-class
level belongs to containers that consume it, such as `<Arrangement>`
(aspect ratio, divisions), and never to interface orientation. Mob adds no
`:fold`, `:pose` or `:duo?` assign, and no Duo-specific idiom.

**Do not add an orientation check to a layout path "for symmetry"** with
size class. On the inner display it is simply wrong: the system ignores
supported orientations there (source item 1). Orientation remains available
for what it is actually for, such as camera rotation and sensor fusion.
`Mob.Device.lock_orientation/1` keeps working on other devices. **What it
does on Duo's inner display is unverified.** *(Corrected 2026-12-17,
MOB-205: on the Duo simulator the window does not rotate: the scene's
orientation preferences change and nothing else, and the call still returns
`:ok`, the MOB-165 pattern. Hardware unverified (MOB-209). See the
addendum.)*
Item 1 says the inner display
ignores an app's *supported* orientations. But the HIG says a game "can
choose to lock to either portrait or landscape orientation" on Duo, and
mob's lock also issues a geometry request (`nif_device_lock_orientation` in
`ios/mob_nif.m`), which item 1 does not cover. Whatever it does there, it
is not a layout tool. MOB-165 already found that `lock_orientation/1`
returns `:ok` when it had no effect, so check it on the inner display.

Screens get the same guidance Apple gives: use the compact layout for the
outer display and the regular one for the inner, and let the layout stretch
rather than designing one per pose (HIG).

### 2. `<Arrangement>` is a first-class primitive, a thin wrapper over Apple's

MOB-203 adds `<Arrangement>`. On iOS 27.1 or later it is backed by
`ArrangementView`, hosted in the same SwiftUI tree as everything else.
`UIArrangementViewController` is the UIKit twin, for the case where the
host needs it.

- **Why a primitive and not a recipe.** A screen could combine
  `:reserved_regions` and a `Row`/`Column` itself. But Apple's arrangement
  takes size class, aspect ratio and active divisions together (item 4),
  and Apple recommends it alongside split views and navigation stacks as
  the system-provided way to handle the fold (documentation article). A mob
  reimplementation would drift from it with every iOS release. The
  wrapper's job is to pass Apple's model through, not to reinvent it.
- **Shape.** The element takes exactly two children, primary and then
  secondary, in the same way `:anchored` takes trigger and then panel
  (`decisions/2026-09-12-ios-anchored-is-a-root-overlay.md`). Props follow
  Apple's names: `style: :split | :overlay` (Apple's default is split) and
  `axes: :horizontal | :vertical | :both`. *(Corrected 2026-12-17, MOB-205:
  SDK — the 27.3 SDK has a third style, `.automatic`
  (`AutomaticArrangementViewStyle`), and only `.split` and `.overlay` take
  `.axes(_:)`. Inference, from SwiftUI's `.automatic` convention: the default
  is `.automatic`, not `.split`. An `axes:` prop then has nothing to map to
  under the default style; MOB-203 must decide whether `style:` defaults to
  `:automatic` and whether `axes:` requires an explicit style.)* *(Decided
  2026-12-18, MOB-203: `style:` is `:automatic | :split | :overlay` and
  defaults to `:automatic`, Apple's default, so mob passes Apple's model
  through. `axes:` requires `style: :split` or `:overlay`; with no style or
  `:automatic` it raises at render time, because Apple's automatic style
  has nothing to take it, and silently dropping it would hide a mistake.
  Without `axes:` a split or overlay uses Apple's default axes. On the iOS
  27.3 simulator `.automatic` laid out exactly as `.split` in every case
  tried (iPhone 17 portrait, Duo open, half-open and closed, fixed frames),
  so the fallback treats it as split.)* Taps in either child go to the
  owning screen's pid, like taps anywhere else. MOB-203's draft API
  (`primary=`/`secondary=` props, `mode=`) is replaced by this.
- **Placement rules are checked, not just documented.** MOB-203 should
  reject an `<Arrangement>` inside a `Scroll` or `List` at render time; the
  documentation article and 111463 both say so (item 4). The navigation rules follow
  from mob's structure. Mob's navigation (stacks, and `Mob.App.tab_bar/1`)
  is declared at the app level, outside any screen's render tree. So an
  `<Arrangement>` always sits *inside* navigation and never wraps it. That
  is the arrangement 111463's sample uses with `NavigationStack`. Apple's
  sources disagree about an arrangement inside a *navigation split view*,
  but mob has no split-view navigation container, so the question doesn't
  arise. *(Decided 2026-12-18, MOB-203: `Mob.Renderer` raises an
  `ArgumentError` for an arrangement inside a `:scroll`, `:lazy_list` or
  `:list` at any depth, not only as a direct child, since Apple's rule is
  about scrolling content and a Column inside a Scroll is still scrolling.
  A Scroll inside a pane is fine, and so is a sheet's content or an
  anchored panel inside a Scroll: both are presented in their own host,
  outside the scroll's layout. Like every renderer error, the frame is
  not committed and the sender logs it.)*
- *(Decided 2026-12-18, MOB-203.)* **Backing view: SwiftUI's
  `ArrangementView`, not `UIArrangementViewController`.** Mob renders each
  screen as one SwiftUI tree. The SwiftUI view keeps both panes in that
  tree, with their identity, environment and the screen's tap routing
  unchanged; the controller would need a hosting controller per pane and
  would split the panes' state out of the screen's tree. The UIKit twin
  stays available should a host ever need it. It is compiled under
  `#if MOB_IOS_SDK_27_1` and used under `if #available(iOS 27.1, *)`
  (`ios/MobArrangement.swift`).
- *(Decided 2026-12-18, MOB-203.)* **No double handling with the root's
  fold layer (decision 4).** An arrangement places its own views around an
  active division, so as a direct child of a fold-honoured root it is
  exempt like a Spacer or a Scroll (`mobFoldExempt`) and may straddle the
  fold, and an arrangement that is itself the screen root never gets the
  fold host (`MobNodeView` hands it neither `screenRoot` nor `foldRoot`).
  On the half-open Duo simulator both placements put the two views on
  either side of the fold.
- **Fallback where Apple's view doesn't exist**, which means iOS before 27.1
  and Android. On any iOS 27.1 device, folding or not, Apple's view is used
  and decides for itself. The fallback is **Apple's published split rule
  with no division**: side by side when the arrangement's frame is wider
  than it is tall, stacked when it is taller, restricted by `axes`, and only
  the primary view when the permitted axis isn't available. Apple doesn't
  say what happens to a square frame; MOB-203 picks a tie-break and
  records it. Overlay falls back
  to primary over secondary. MOB-203 proposed "a Column on phones, a Row on
  tablets in landscape" instead, which is a device-class rule that would
  make the same screen behave differently on an Android tablet and an iPad.
  The aspect-ratio rule is what Apple ships, so a screen written for Duo
  gets the same layout everywhere a fold isn't present. *(Corrected
  2026-12-18, MOB-203: the aspect-only rule is what Apple published, not
  what Apple's view does on the iOS 27.3 simulator (item 4's correction).
  The reasoning above still holds, so the fallback follows what the view
  does, and a screen behaves the same on 27.1+ and in the fallback:*
  - *The direction comes from the window's size class, read from the same
    source as `assigns.size_class`: SwiftUI's size-class environment on
    iOS (the pair `MobRootView` reports), and on Android the activity
    configuration against 600dp / 480dp, the breakpoints of mob's
    `nif_size_class`. Only regular/regular looks at the arrangement's own
    frame.*
  - *Square tie-break: stacked, which is what Apple's view does (a 300×300
    frame on the open Duo stacked; 300.5×300 went side by side).*
  - *`axes` that rule out the picked direction show the primary only.*
  - *Each view gets an equal half with its content at the top leading
    corner, and overlay puts the primary over the secondary, both filling
    the arrangement; both as Apple's view does with no active division.*
  - *Consequence: an iPhone in landscape (compact/compact) shows the primary
    view only, in Apple's view and the fallback alike; the docs say so.
    The fallback is `ios/MobArrangementLayout.swift` and mob_new's
    `MobArrangement.kt`.)*

### 3. `:reserved_regions` sits alongside `:safe_area` and is never merged into it

MOB-202 adds a `:reserved_regions` assign and a
`{:mob_reserved_regions_changed, regions}` message.

- **Why not merged.** Safe area is four edge insets: padding. A division is
  a band through the middle of the frame, and an occlusion is an arbitrary
  rectangle. Neither can be written as an inset. Folding them into
  `:safe_area` would either lose the geometry or change `:safe_area` from
  "four numbers" into something every existing screen would mis-read. It
  would also make the non-Duo case confusing: a screen could not tell "no
  fold here" from "a fold of width zero". Apple keeps the two concepts
  separate too: the HIG introduces reserved regions with "In addition to
  standard considerations for safe areas".
- **Shape.** A list of maps,
  `%{kind: :division | :occlusion, frame: {x, y, w, h}, active: boolean()}`,
  window-relative, in the platform's logical units: points on iOS, dp on
  Android. That is what `Mob.Test.element_frames/1` already reports, so
  the two can be compared directly. It includes inactive regions with
  `active: false` (Apple's `includeInactive`), so a screen can make
  structural choices such as even grid columns while the device is flat, as
  Apple suggests (item 3). MOB-202's draft `[{kind, {x, y, w, h}}]` has
  nowhere to put the active flag; this shape replaces it. *(Decided
  2026-12-17, MOB-202: each map also carries `margins: %{top:, right:,
  bottom:, left:}`, shaped like `:safe_area`. Apple's region has margins
  (the 20-pt sides of the fold's 40-pt band are margin kept for
  interactive content), and `frame` includes them, as Apple's does. The
  list is ordered divisions first, then occlusions, each top to bottom and
  then left to right, so two reports compare equal when the regions are
  the same. Read on iOS from the window's root view
  (`MobHostingController`) on every layout pass, which UIKit repeats when
  the regions change; `[]` on Android and wherever the 27.1 API isn't
  compiled in or available. Every change is sent, so a fold, unfold or
  rotation can bring two to five reports while the window animates; the
  last is the settled one. See `Mob.ReservedRegions`.)*
- **Always present.** The assign is `[]` on every device without reserved
  regions. Until MOB-202 ships, every platform implementation returns `[]`.
  *(Decided 2026-12-17, MOB-202: iOS before the window has laid out holds
  `[]` too, and the real value arrives as an ordinary change.)* This follows the
  `:safe_area` rule that a documented assign is never missing
  (`decisions/2026-09-10-a-safe-area-read-with-no-window-is-not-an-answer.md`).
  Like safe area, a value read before a window exists must not be trusted
  as final.

### 4. The fold is honoured automatically at the root by default; `respect_fold: false` opts out

**Decision: the default is on, the lever is `respect_fold: false`, and the
scope is narrower than MOB-202 proposed. The mechanism is provisional.**
This record decides the default and the opt-out, not the geometry. MOB-202
has to specify the geometry, and the 27.1 simulator has to show it working,
before the default ships. *(Decided 2026-12-17, MOB-202: the geometry is
specified below, after the list of what MOB-202 had to specify, and it
ships on by default. It was checked on the iOS 27.3 Duo simulator in every
pose the simulator has.)*

Scope:

- Only when the screen's root is a non-scrolling layout container
  (`Column`, `Row`, `Box`), and only for an **active** division. Its goal is
  that no direct child of that root straddles the division.
- An inactive division (the device fully open) changes nothing. What the
  closed device's outer display reports, an inactive division or none at
  all, is unverified; either way nothing changes. *(Corrected 2026-12-17,
  MOB-205: on the Duo simulator, none at all: closed, the outer display
  reports no division even with `includeInactive`, only occlusions.
  Hardware unverified (MOB-209). See the addendum.)*
- A root `Scroll` or `List` is **not** fold-honoured.
- Occlusions are **not** auto-honoured; they reach screens through
  `:reserved_regions`, the same way safe-area insets do.
- Setting `respect_fold: false` on the root turns auto-honour off for
  screens that mean to paint across the crease, such as games, canvases,
  full-bleed media and camera viewfinders.

Why automatic:

- **Mob's audience writes "a Column of Text".** If honouring the fold is
  opt-in, a custom root written without the fold in mind can put text into
  the crease on the day Duo ships, unless 27.1 SwiftUI happens to displace
  plain stacks itself (see the revisit triggers). Apple's system containers
  adapt on their own (HIG: "Many system components automatically adapt to
  reserved regions"), and a mob root container is in the same position for
  a mob app.
- **Precedent in mob.** The root already respects the top safe-area inset
  without being asked (`MobRootView`, see "What mob has today").

Why not `Scroll`/`List` (amending MOB-202, which proposed the "outermost
`Column`/`Scroll`"):

- 111463 is explicit: "Continuous scrolling content like articles, feeds,
  documents, and lists don't displace. These experiences already adapt
  through scrolling, so moving them between the available regions can
  interrupt continuity." Auto-honouring a root scroll would contradict
  Apple's guidance.

Why only direct children, and nothing more ambitious:

- The HIG says "Move only what’s necessary" and to "favor small
  adjustments over rearrangement". Re-flowing a whole screen into two panes
  is what `<Arrangement>` is for. Nested containers and overlays
  (`:anchored` panels) are outside the automatic layer and must use
  `:reserved_regions` themselves.

**What MOB-202 must specify before the default ships:**

1. Which region a displaced child moves to. 111463 says the content's
   purpose decides, and that alerts go to the trailing side in book pose
   and controls to the bottom when the device stands on a table. A default
   rule is needed.
2. A band parallel to the root's main axis, such as a `Column` across a
   vertical fold. Moving children along the main axis can't clear it.
3. A child larger than either region (a fixed width or height), which
   can't avoid the band without being resized.
4. All of it confirmed on the 27.1 simulator in every pose: book, tent,
   laptop and rotated.

*(Decided 2026-12-17, MOB-202: the specification, as
`ios/MobFoldLayout.swift` implements it.*

- *Where it applies. The screen's root, when it is a `Column`, `Row` or
  `Box` and has no `respect_fold: false`, and only while
  `:reserved_regions` holds an **active** division. The band is the
  division's whole frame, margins included. An inactive division (the
  device flat) and a closed device (no division at all) change nothing:
  the root is laid out exactly as it is everywhere else. Only direct
  children move; occlusions are never honoured.*
- *Nothing moves unless a child would straddle the band. The root is laid
  out as it would be without a fold, and only a child whose frame would
  overlap the band starts a displacement. A `Spacer` may straddle it (it
  paints nothing), and so may a `Scroll` or a list: scrolling content
  doesn't displace (111463). Those are laid out where they fall, across
  the band. A root `Scroll` or `List` is not honoured at all.*
- *1, which region: a band across the root's main axis (a `Column` under
  a horizontal fold, orientation B; a `Row` under a vertical one,
  orientation A) splits the stack at the first child that would straddle
  it. The children before it are laid out as a stack in the region before
  the band and stay where they were; that child and every later one are
  laid out as a stack in the region after the band, starting at its far
  edge. So the default region is the one after the band (below it under a
  horizontal fold, trailing under a vertical one), which matches 111463's
  controls at the bottom in laptop pose and alerts on the trailing side in
  book pose, and order is never changed. Flexible children (`Spacer`,
  `weight`, `fill_height`) fill the region they end up in. In a `Box`,
  whose children don't flow, each child that would straddle the band is
  laid out in the larger of the two regions beside it, aligned there as it
  was in the whole `Box`; when the regions are equal, the leading or top
  one.*
- *2, a band along the main axis (a `Column` under a vertical fold,
  orientation A; a `Row` under a horizontal one, orientation B): moving
  children along the main axis can't clear it, so the whole stack is laid
  out in the larger of the two regions beside the band, within the stack's
  own frame (so its padding still applies), as it would be in a narrower
  or shorter window; the leading or top region when they are equal. On
  Duo's inner display in orientation A the regions are equal, so a root
  `Column` uses the leading half. This is whole-stack and not per-child so
  that the stack keeps one width, and spreading its children over both
  halves is `<Arrangement>`'s job (MOB-203).*
- *3, a child larger than the region: nothing is ever scaled, clipped or
  made smaller than the region offers. Across the main axis, when the
  straddling child and everything after it, laid out as a stack, don't fit
  in the region after the band, nothing moves and the child straddles the
  band: moving them would push the last children off the screen.
  (Corrected 2026-12-17, MOB-202 review: the first version checked only
  the straddling child, and pushed a footer below the screen.) Along it, a child that keeps a
  fixed size wider (or taller) than the region keeps it and straddles the
  band; its siblings still move into the region. In a `Box`, a child that
  doesn't fit beside the band stays where it was.*
- *Scroll views and lists that span the band are left alone, as the root
  and as the root's children, and so is what they contain. A screen that
  wants a fixed control inside one clear of the fold places it with
  `:reserved_regions`.*
- *Room after the band: a root stack hugs its content from the top-leading
  corner of the screen, so the room after a band across it runs to the
  end of the screen, not of the stack. Content moved there can run into a
  bottom inset the stack pads for, as overflowing content always could.*
- *4, poses checked on the Duo simulator (iOS 27.3), a root `Column` with
  a full-width button where the fold falls: half-open (book and laptop)
  in all four orientations, open and closed in A and B, the `respect_fold:
  false` opt-out in each half-open one, and a `Box` and a `Scroll` root
  half-open. The simulator's half-open pose is one angle (about 129°);
  tent pose is the laptop orientation rotated (`landscape-right` against
  `landscape-left`), and it behaves the same. The PR (MOB-202) has the
  readback.*
- *Right-to-left layout: "before" and "after" follow the layout
  direction, so under a vertical fold a right-to-left Row's children that
  move go to the left of the fold. (Corrected 2026-12-17, MOB-202 review:
  this note said right-to-left needed no handling because Duo's fold is
  centred. That was wrong: a root stack that hugs its content sits at the
  right edge right to left, so a band taken in left-to-right coordinates
  pointed at the wrong children and could move content off the screen. The
  band is now mirrored within the container, and the container is measured
  in the slot's coordinate space, which sits on the slot's filling frame so
  a root hugging the right edge is measured where it is (a second review
  found it on the root's own frame, which put every hugging root at 0).
  `fold_layout_test.swift` builds the slot the same way and has a
  right-to-left hugging Row. Not checked on the simulator.)*

**Triggers for revisiting this:**

- 27.1 SwiftUI may already displace plain stacks hosted in a
  `UIHostingController`. Apple says "framework-provided views and
  containers automatically adjust", but also that custom views need
  reserved regions, and neither source covers bare `VStack`s. If the
  simulator shows it does, mob adds no layer of its own, and
  `respect_fold: false` maps onto whatever opt-out SwiftUI has, or goes
  away.
- If MOB-202 cannot make cases 2 and 3 predictable, the default becomes
  opt-in (the alternative below), and a new record supersedes this one.

*(Decided 2026-12-17, MOB-202: neither fired. The Duo simulator showed that
SwiftUI doesn't displace mob's stacks (see the addendum), and cases 2 and 3
have the rules above.)*

**Alternative recorded and rejected for now:** opt-in with
`respect_fold: true`, or no automatic behaviour at all, leaving everything
to `<Arrangement>` and `:reserved_regions`. That is more honest about the
cost, because auto-honour can move content the author placed deliberately.
It was rejected because the failure modes are asymmetric. A wrongly
honoured fold moves content, and one prop turns that off. A wrongly ignored
fold can leave controls unreadable and untappable in the crease of a naive
app, and the author doesn't know there is a prop to look for.

**Misuse to watch for, once it ships:** `respect_fold: false` on an ordinary
text-and-controls screen, usually copied from a canvas example, will be the
usual cause of "content painted into the crease". `common_fixes.md` has the
entry.

### 5. Hinge events drive effects; layout never reads them

MOB-243 delivers `{:mob_hinge_change, %{status: s, angle: degrees}}` with
`s` in `:closed | :partially_open | :fully_open`, coalesced to at most 60 Hz.
There is **deliberately no hinge assign**. A screen that wants the angle for
an effect (parallax, a pitch bend, a shutter) assigns it itself in
`handle_info/2`. Putting it on the socket by default would invite
`render/1` to branch layout on the hinge, which Apple says not to do
("For layout, use the arrangement and region APIs", item 5).

The layout split is:

| Question | Signal |
|---|---|
| Which layout (compact vs regular)? | `:size_class` / `{:mob_size_class_changed, _}` (MOB-204) |
| What to keep clear of the fold or camera? | `:reserved_regions` / `{:mob_reserved_regions_changed, _}` (MOB-202) |
| Two views that adapt to the fold | `<Arrangement>` (MOB-203) |
| An effect that follows the fold angle | `{:mob_hinge_change, _}` (MOB-243), never in layout |

On devices with no hinge the message never arrives; this mirrors SwiftUI's
nil hinge.

*(Decided 2026-12-18, MOB-243.)* The contract above stands; these are the
parts it left open.

- **Delivery is by subscription, per screen, per window.** A screen calls
  `Mob.Hinge.subscribe(socket, opts)` (usually in `mount/3`) and
  `Mob.Hinge.unsubscribe/1`. Only subscribed screens get anything, and only
  from the window scene they are in; native sends straight to the screen's
  pid, never through the router. Unlike size class and reserved regions,
  which every live screen holds as an assign and so must all hear about, the
  hinge is a stream that only effects want: broadcasting it would wake every
  screen in every stack and tab on every reading of every fold. Not a
  `Mob.Device` category either: those fan out device-wide with no window
  and no rate control. Subscribing only marks the socket; `Mob.Screen.Server`
  registers the change with native after the callback (so it works from any
  callback and under `Mob.ScreenCase`), re-registers when its router moves to
  another window scene, and unsubscribes in `terminate/2`. A reading that
  reaches a screen after it unsubscribed is dropped. The first message
  arrives at once with the window's current reading, so a screen never waits
  for the hinge to move.
- **One stream, throttled natively per subscription.** Status and angle
  travel in the same message. Each subscription has its own throttle
  (`ios/mob_hinge_gate.h`, host-tested by `test/native/hinge_gate_test.c`),
  applied before anything reaches the BEAM: a status change is sent at once
  and never held or merged; angle readings are sent at most once per
  `throttle:` milliseconds (default and minimum 16, which is 60 Hz in
  `Mob.Event.Throttle`'s terms, as for `:drag`), with the newest held reading
  sent when the interval is up, so the last message is where the hinge
  stopped; a repeat of the last reading is not sent. A screen can ask for a
  slower rate (`throttle: 100`); nothing faster than 16 ms or slower than
  60 s (one a minute, well inside the NIF's int) is accepted. Held
  readings that a newer one replaces are counted as `:hinge`/`:throttled`
  in `Mob.Test.dropped_events/1`. The throttle is not `Mob.Event.Throttle`
  itself: that configures render-tree props, and its `debounce`/`delta`
  options mean nothing for a stream whose last value must always arrive.
- **Shape.** `%{status: :closed | :partially_open | :fully_open, angle:
  float}`, the angle in degrees only (UIKit's radians × 180/π): `0.0`
  closed, `180.0` fully open. Degrees match the ticket and the `:rotate`
  event. `Mob.Hinge.current/1` reads the socket's window now: the same map,
  or `nil` when there is no reading (no hinge, Android, iOS before 27.1, an
  app built without the 27.1 SDK or mob_dev's SDK defines, or no window yet).
- **UIKit, not SwiftUI.** `MobHostingController` adds a `UIHingeInteraction`
  to its view for the controller's life, as Apple's sample does, under
  `MOB_IOS_SDK_27_1` and `#available(iOS 27.1, *)`. Its handler gets the
  window's reading when the interaction joins a window, which is what makes
  `current/1` and the first message possible without the hinge moving;
  SwiftUI's `onHingeChange` reports changes only. With nobody subscribed a
  reading costs one cached value and sends nothing.
- **`unknown`.** UIKit's `UIHingeStatusUnknown` has no SwiftUI counterpart
  and no meaning a screen can use, so such a reading is dropped: nothing is
  sent, and the window keeps its last known reading. Mob never derives a
  status from the angle: on the simulator the status is hysteretic (opening,
  it read `closed` at 19.2° and `partially_open` from 20.2°; closing,
  `partially_open` at 86.8° and `closed` from 84.8°), so thresholds of mob's
  own would contradict UIKit. `fully_open` was read only at 180°. A nil
  hinge clears the window's reading and sends nothing.
- **Measured on the Duo simulator** (iOS 27.3; nothing from hardware, which
  MOB-209 repeats): UIKit delivered about 29 readings a second during a
  sweep, never faster than one per 17 ms, whatever the sweep's speed (a 5 s,
  a 1 s and a 0.25 s sweep). So the default 16 ms throttle dropped nothing
  there and a subscribed screen got every reading (139 in a 5 s sweep);
  `throttle: 100` gave 10.3 messages a second (50 sent, 84 dropped) and
  `throttle: 50` 18.6 (97 sent, 41 dropped). The 60 Hz cap is exercised at
  120 Hz input by the host test. A screen that hadn't subscribed got nothing
  while one below it in the stack got 69 messages, and an iPhone 17 reported
  no reading and sent nothing.
- **Testing.** `Mob.ScreenCase.change_hinge/2` delivers one reading to a
  subscribed screen, as native would after its throttle, and nothing to a
  screen that didn't subscribe.

### 6. Scene accessories are a companion tree, optional by contract

MOB-244 adds a companion tree: a subtree that belongs to the same screen
process but is presented on another display. It is a new concept for mob,
whose screens each render one tree into one window today.

- **Same process, separate tree.** Accessory content is declared inside the
  screen's `render/1`, on the node it belongs to (MOB-244 proposes a
  `<SceneAccessory>` element). It reads the same assigns, so the main and
  accessory displays never disagree about state. Availability arrives as
  `{:mob_scene_accessory_available, boolean}`, which is Apple's
  `onAvailabilityChange`.
- **One element, an explicit kind.** Apple has two different accessories
  (item 7):
  - The Duo **camera-capture** accessory: `CameraCaptureAccessory`, supplied
    as content to the `.sceneAccessory` modifier on the camera UI.
  - The generic **external-display** accessory (`UISceneAccessory`), which
    is non-interactive and backed by a `UISceneConfiguration`, so it is a
    scene the system connects.

  `<SceneAccessory>` therefore takes a `kind:`. MOB-244 implements
  `:camera_capture`, the Duo case. `:external_display` is a recognised
  future kind. It belongs with MOB-245's scene work because it needs a
  scene delegate, and it is out of MOB-244's scope.
- **Optional by contract.** The system decides when an accessory is shown;
  the UIKit header says "the app must remain fully functional without them".
  A screen must never require its accessory tree in order to work. The tree
  renders nowhere whenever its kind isn't available, which means always for
  `:camera_capture` on Android and on iPhones without a second display.
- **Not an app instance the screen requests, and not the outer display's
  only content.** When the device is closed, the main tree runs on the outer
  display as normal. While it is open, `CameraCaptureAccessory` is the only
  way onto the outer display that Apple describes. Per item 6 it needs full
  screen on the inner display and an active camera session. Apple registers
  it "on the same view as your camera UI"; its sample attaches it to the
  whole `CameraView`, not to a preview leaf. In mob terms
  `<SceneAccessory kind={:camera_capture}>` attaches to the container that
  holds the screen's camera UI, typically the parent of a `:camera_preview`
  node (`Mob.UI.camera_preview/1`, fed by the `mob_camera` plugin), and is
  visible only while that container is. MOB-244's "outer display is
  accessory-only" constraint is corrected to this.
- **Unverified:** whether `CameraCaptureAccessory` content accepts touches.
  27.0's only UIKit accessory is `externalNonInteractive`, and the
  teleprompter demo shows no touch input. MOB-244's "taps in the accessory
  reach the same screen pid" may describe a capability that doesn't exist.
  *(Corrected 2026-12-17, MOB-205: SDK — the 27.3 UIKit header says of the
  camera-capture accessory "The content can be interactive." Touch input was
  not exercised on the simulator, so whether taps reach the screen pid is
  still open. See the addendum.)*
- **Gating.** The generic `sceneAccessory`/`SceneAccessoryContent` API is
  iOS 27.0 (item 7). `CameraCaptureAccessory` is expected to be 27.1. Each
  is gated at its use site with its own `@available` (see 8), and the 27.1
  annotation is confirmed against the 27.1 SDK when it is installed.
  *(Corrected 2026-12-17, MOB-205: SDK — `CameraCaptureAccessory` is
  `@available(iOS 27.1, *)`.)*

### 7. Multi-instance is one model, shared with iPad, landed on iPad first

MOB-245's multi-scene model (one screen process per scene under a
`Mob.Screens` supervisor keyed by scene id, plus `Mob.Test.screens/1`) is
not a Duo feature. It is iPad's multi-window model, which Duo inherits
(item 8). It should land and be verified on iPad on today's toolchain, then
Duo picks it up when 27.1 arrives. Two consequences follow from the sources:

- Requesting a new scene can fail on Duo: the outer display cannot create
  windows. The request path returns an error the screen can handle, and the
  affordance uses `UIWindowSceneActivationAction`, which hides itself when
  new windows aren't available.
- No 27.1 gate is needed for the activation API itself. It is iOS 15, below
  mob's iOS 17 floor.

The multi-instance model is also what Split View exercises. Two mob apps side
by side are two processes, each with its own BEAM, but they share the Mac's
network stack on a simulator, which is the per-app dist-port problem
`decisions/2026-10-01-ios-sim-dist-port-per-app.md` already solved.

### 8. Deployment target: keep the iOS 17 floor; gate Duo API at each use site

This is MOB-201's recommendation 1, adopted. Mob keeps
`arm64-apple-ios17.0`. Every Duo symbol missing from the 27.0 SDK is used
only behind an `@available`/`#available` gate at its call site, never by
raising the floor. Apple places `ReservedRegion` and
`ArrangementView`/`UIArrangementViewController` in iOS 27.1, so they get
`@available(iOS 27.1, *)`. For `onHingeChange`/`UIHingeInteraction`
(MOB-243) and `CameraCaptureAccessory` (MOB-244), the 27.0 SDK shows only
that they are absent; their tickets use whatever version the 27.1 SDK
declares. *(Corrected 2026-12-17, MOB-205: SDK — the 27.3 SDK declares
`onHingeChange`, `DeviceHingeContext` and `DeviceHinge` as
`anyAppleOS 27.1`, `UIHingeInteraction` and `UIHinge` as `ios(27.1)`, and
`CameraCaptureAccessory` as `iOS 27.1`.)* iOS 27.0 API (`sceneAccessory`) gets `27.0`. On older systems each
primitive falls back as described above: `[]` regions, Apple's split rule
for `<Arrangement>`, no hinge messages, no accessory. MOB-201's option 2, a
`mob_ios_min: "27.1"` flag that raises the floor per app, was rejected:
it splits generated apps into two populations for no benefit the
`@available` gate doesn't already give, and it drops older iPhones that mob
supports.

Because the symbols are absent from the 27.0 SDK, `@available` alone does
not make the code compile there. The 27.1 call sites also need a
compile-time SDK guard so that mob still builds with Xcode 27.0 and 26.x.
MOB-201 owns the mechanism.

### 9. Android: a no-op seam now, with a candidate mapping

Mob's Android implementation isn't fold-aware. Every primitive above ships
on Android anyway, as a
defined no-op, so a screen written for Duo compiles and runs there
unchanged. *(Decided 2026-12-26, MOB-635: `:reserved_regions` and the hinge
are now filled on Android, from WindowManager and the hinge-angle sensor;
the root and `<Arrangement>` still don't avoid the fold there (MOB-636). See
the MOB-635 addendum.)* *(Decided 2026-12-27, MOB-636: they do now, in the
generated app's Compose renderer, by decision 4's rules; see the MOB-636
addendum.)*

The right-hand column is a **candidate**, read from the Jetpack WindowManager
reference. It shows that the contract can be filled on Android, not how it
will be:

| Primitive | Android today | Candidate mapping |
|---|---|---|
| `:reserved_regions` | always `[]` *(Decided 2026-12-26, MOB-635: the candidate, as written: one `:division` per fold, zero margins; see the addendum)* *(Decided 2026-12-27, MOB-636: a fold that is a line gets 20 dp margins either side; see that addendum)* | `FoldingFeature.bounds` (window pixels) divided by display density → `frame` in dp; `isSeparating` → `active` |
| `<Arrangement>` | Apple's split/overlay rule, no division *(Corrected 2026-12-18, MOB-203: the rule Apple's view follows on the simulator, keyed on mob's Android size class; see decision 2)* *(Decided 2026-12-27, MOB-636: the candidate; split and overlay at an active division as Apple's view does on the half-open Duo; see the MOB-636 addendum)* | same rule, with a separating `FoldingFeature` band as the division |
| `{:mob_hinge_change, _}` | never sent *(Decided 2026-12-18, MOB-243: `hinge/0` answers nil, so `Mob.Hinge.current/1` is `nil`; `hinge_subscribe/2` and `hinge_unsubscribe/0` are accepted and do nothing)* *(Decided 2026-12-26, MOB-635: sent, with the candidate's status mapping, `:closed` on the cover display and the sensor's angle; see the addendum)* | `FoldingFeature.State` gives only `FLAT`/`HALF_OPENED` (→ `:fully_open`/`:partially_open`); the angle would need `Sensor.TYPE_HINGE_ANGLE` |
| `<SceneAccessory>` | renders nothing; availability never sent | no counterpart identified |
| `:size_class` | per MOB-204 (Compose `WindowSizeClass`) | per MOB-204 |

Open questions for whoever implements it:

- `isSeparating` and `occlusionType` (`NONE`/`FULL`) are independent on
  Android. A hinge between two panels is both separating and fully
  occluding, while mob's `kind` is a single value. Either a division
  carries an `occluding` flag, or one feature becomes two regions.
  *(Decided 2026-12-26, MOB-635: neither. One `:division`, `active` =
  `isSeparating`; `occlusionType` is not carried, and a fully occluding
  hinge shows as the frame's width. See the addendum.)*
- `FoldingFeature.State` has no closed value, only `FLAT` and `HALF_OPENED`.
  So `:closed` must come from somewhere else (the hinge-angle sensor or
  display state), or Android never sends it. *(Decided 2026-12-26, MOB-635:
  from the window: `:closed` when a window that fills the default display
  has no fold, never from the angle; a window that can't tell has no
  reading. A foldable without the hinge-angle sensor has no hinge reading
  at all. See the addendum.)*
- Android's window size classes have more buckets than iOS's two: compact,
  medium and expanded, plus large and extra-large behind an opt-in. MOB-204
  owns the mapping.

The message and assign shapes above are the contract both platforms
implement. None of them are specific to Apple beyond the names of the
source APIs.

## Consequences

- **MOB-204 (`:size_class`, in flight).** Nothing here changes its contract.
  This record adds a rule for later code: layout reads `:size_class`, never
  `Mob.Device.orientation/0`. The outer display in landscape reads
  `{:compact, :compact}` (111461); the ticket lists only portrait cases.
- **MOB-206 (template plist, in flight).**
  - The ticket asks whether Apple added a `UIDeviceFamily` value 5 for Duo.
    Nothing published says so: Apple calls a Duo app "still an iPhone app"
    and names no new family. Keep `[1, 2]`, and confirm on the 27.1 SDK.
    *(Corrected 2026-12-17, MOB-205: SDK — no new idiom; Duo simulator —
    idiom `.phone`, `[1, 2]` installs and runs. Hardware unverified
    (MOB-209). See the addendum.)*
  - Apple ties the full-screen and vertical-bar behaviour to building with
    the 27.1 SDK and names no plist opt-in for it (item 9).
  - A portrait lock in the plist won't keep the inner display in portrait:
    the inner display doesn't honour supported orientations (item 1).
  - `UIRequiresFullScreen = true` is still honoured on Duo, but the app
    resizes on open and close anyway, and Apple says all apps take part in
    multitasking (item 9). So the doctor warning for "Duo-hostile" plists
    should say the app still resizes, not that it won't. Whether `true`
    keeps an app out of *Split View* on Duo, as it does on iPad, is not
    stated; leave it unverified.
- **MOB-202, MOB-203, MOB-243, MOB-244 and MOB-245** inherit the shapes and
  corrections above:
  - MOB-202: the `active` flag; the narrower, provisional auto-honour and
    the open cases it must settle.
  - MOB-203: two children, `style`/`axes`, and the aspect-ratio fallback.
    *(Corrected 2026-12-18, MOB-203: the size-class and aspect-ratio
    fallback, as decision 2's correction says.)*
  - MOB-243: no hinge assign. *(Decided 2026-12-18, MOB-243: and a
    per-screen subscription with a native throttle; see decision 5.)*
  - MOB-244: a `kind:`, attached to the camera UI container, and optional.
  - MOB-245: the activation API is iOS 15.

  Each ticket's own acceptance criteria still stand where this record
  doesn't contradict them.
- **Safe-area code must treat each side independently.** Duo's insets are
  asymmetric (item 10), and the root ignores the horizontal insets, so a
  screen padding with `assigns.safe_area` must use `left` and `right`
  separately. Any mob helper that assumes `left == right` is a Duo bug.
- **Nothing here is verified on a device.** Every Apple behaviour above comes
  from Apple's published material or, where noted, the 27.0 SDK headers.
  The first MOB-205 Duo-simulator session (Xcode 27.1) should check, in
  order: whether SwiftUI already displaces stacks (decision 4); the
  `ArrangementView` behaviour when closed (MOB-203); `lock_orientation/1` on
  the inner display; `UIRequiresFullScreen` with Split View; and touch
  input on `CameraCaptureAccessory`. MOB-209 then repeats them on hardware.
  *(Corrected 2026-12-17, MOB-205: no longer only published material: the
  inline notes and the addendum add 27.3 SDK declarations and Duo simulator
  observations, still nothing from hardware. That session (Xcode 27.3)
  checked stack displacement (SwiftUI does not displace mob's stacks) and
  `lock_orientation/1` on the inner display (no rotation). Still open:
  `ArrangementView` when closed (MOB-203, never built), `UIRequiresFullScreen`
  with Split View, and touch input on `CameraCaptureAccessory`, neither
  exercised.)* *(Corrected 2026-12-18, MOB-203: `ArrangementView` when
  closed has now been checked on the simulator; see the MOB-203 addendum.)*
  The MOB-201 slice reports that GitHub's preview `xcode-27` runner image
  has Xcode 27.1 (27A9269) with the 27.1 SDK, but only the iOS 27.0
  simulator runtime. If that holds, CI can compile the 27.1 call sites but
  can't run a Duo simulator. That report wasn't checked here.
- **Docs.** `AGENTS.md` points to this record under "Device shapes".
  `common_fixes.md` has the "content painted into the crease" entry.

## Addendum (2026-12-17, MOB-201/MOB-205): the iOS 27.3 SDK and the Duo simulator

Sources:
- **SDK:** Xcode 27.3 (27C47) and the iOS 27.3 SDK's headers and
  `.swiftinterface` files.
- **Simulator:** the `iPhone Duo` simulator (iOS 27.3, `iPhone19,4`), running
  a mob_new 0.6.30 app (mob 0.9.42, mob_dev 0.7.43) linked at
  `minos 17.0 sdk 27.3`. Values were read over dist. Reserved regions, idiom
  and the hinge came from a throwaway C NIF that called the UIKit API
  through the ObjC runtime.

Facts are labelled **SDK** (declared in headers or interfaces), **Simulator**
(observed) or **Inference**. Nothing here comes from hardware; MOB-209
repeats the simulator rows on a device.

### SDK

| API | Declaration | Availability |
|---|---|---|
| Reserved regions (UIKit) | `-[UIView reservedRegionsOfKind:]`, `reservedRegionsOfKind:options:`; `UIViewReservedRegion` (`identifier`, `kind`, `frame`, `margins`, `isActive`); `UIViewReservedRegionKind` `occlusionRegionKind` / `divisionRegionKind`; `UIViewReservedRegionQueryOptionsIncludeInactive` | `ios(27.1)`; all `NS_REFINED_FOR_SWIFT` |
| Reserved regions (SwiftUI) | `GeometryProxy.reservedRegions(kind:options:layoutDirectionBehavior:)`; `ReservedRegion` (`id`, `kind`, `frame`, `margins: EdgeInsets`, `isActive`), `.Kind.occlusion` / `.division`, `.QueryOptions.includeInactive` | `anyAppleOS 27.1` |
| Arrangement (UIKit) | `UIArrangementViewController` (`updateArrangement:animated:`, `setViewController:forPlacement:`, `stateForPlacement:`, most of them `NS_REFINED_FOR_SWIFT`); `UIArrangementViewControllerViewPlacement` `none` / `primary` / `secondary` (`NS_REFINED_FOR_SWIFT`); `UISplitArrangement` (`axes`, view properties sized with `UISplitArrangementDimension` automatic / intrinsic / fractional / absolute); `UIOverlayArrangement` (`axes`), with `edge` on `UIOverlayArrangementViewProperties` | `ios(27.1)` |
| Arrangement (SwiftUI) | `ArrangementView(primary:secondary:)`; `.arrangementViewStyle(_:)` with `.automatic`, `.split` or `.overlay`; only `.split` and `.overlay` take `.axes(_:)` | `anyAppleOS 27.1` |
| Hinge (UIKit) | `UIHingeInteraction(updateHandler:)`, a `UIInteraction` with `enabled`; `UIHingeInteractionUpdate.hinge`, nil without a hinge; `UIHinge.status` (`unknown`, `closed`, `partiallyOpen`, `fullyOpen`); `UIHinge.angle` in radians | `ios(27.1)` |
| Hinge (SwiftUI) | `View.onHingeChange(isEnabled:_:)` with `(DeviceHingeContext, DeviceHingeContext)`; `DeviceHingeContext.hinge: DeviceHinge?`; `DeviceHinge.status` (`closed`, `partiallyOpen`, `fullyOpen`, no `unknown`); `angle: Angle` | `anyAppleOS 27.1` |
| Camera-capture accessory | SwiftUI `CameraCaptureAccessory(content:)` and `(isEnabled:content:)`, a `SceneAccessoryContent`. UIKit `UISceneAccessory.cameraCaptureSceneAccessoryWithConfiguration:` (plus a `userInfo:` variant), whose header says "The content can be interactive." Session role `UIWindowSceneSessionRoleCameraCaptureAccessory`. | `iOS 27.1`; the role `ios(27.1)` |
| Vertical bar | `UIViewController.preferredVerticalBarBehavior` (`automatic` / `disabled`), `childViewControllerForPreferredVerticalBarBehavior`, `setNeedsUpdateOfVerticalBarConfiguration`; `UINavigationItem.verticalBarCompressionBehavior`; `UIBarButtonItem.axisBehavior` | `ios(27.1)` |
| Scene orientation | `UIWindowSceneDelegate supportedInterfaceOrientationsForWindowScene:` replaces the per-window application methods, now deprecated `ios(6.0, 27.0)` | `ios(27.0)` |
| Driving the hinge in tests | `XCUIDevice.hinge` → `XCUIHinge.angle` (radians, settable). The header says that on physical devices, opening a closed device this way fails the test. | XCUIAutomation (27.3) |

- **Idiom.** `UIUserInterfaceIdiom` has no new case.
- **Deprecations.** `UIScreen.mainScreen` stays deprecated `ios(2.0, 26.0)`.
  `-[UIScreen displayLinkWithTarget:selector:]` and
  `supportedInterfaceOrientationsForWindow:` are deprecated
  `ios(…, 27.0)`.
- **Plist.** The headers document no Duo key. The 27.3 runtime's UIKitCore
  contains the strings `UISupportsVerticalBar`,
  `UISupportsVerticalBarLayoutMargins` and
  `UIRequiresFullScreenIgnoredStartingWithVersion`. They are undocumented,
  and mob doesn't use them.
- **Hinge status.** UIKit has `unknown` and SwiftUI doesn't. MOB-243's
  `status` set (`:closed | :partially_open | :fully_open`) follows SwiftUI,
  so a UIKit-backed implementation must decide what `unknown` maps to.
  *(Decided 2026-12-18, MOB-243: dropped, nothing sent; see decision 5.)*
- **Compile-time guard (decision 8).** ObjC can test
  `__IPHONE_OS_VERSION_MAX_ALLOWED >= 270100`, since `__IPHONE_27_1` is
  defined. Swift's `#if canImport(UIKit.UIHinge)` is false even against
  27.3, so the build has to pass Swift a flag. This is still open on
  MOB-201.

### Simulator

The outer panel is 466×678 points and the inner panel 669×951. "A" and "B"
are the two device orientations set through XCUIDevice. Safe area is
`{top, right, bottom, left}` as read from the window.

| Posture | Window | Size class | Safe area | Division (`includeInactive`) | Occlusions |
|---|---|---|---|---|---|
| Closed, A | 466×678 | compact/regular | 0, 84, 34, 0 | none | camera 37×37 at (400, 29); bar 84×174 at the right edge; both active |
| Closed, B | 678×466 | compact/compact | 0, 0, 34, 84 | none | camera; bar 84×82 at the left edge; both active |
| Open, A | 951×669 | regular/regular | 0, 84, 34, 0 | 40×669 at x 455.5, inactive, margins 20 | inner camera 58×37, inactive (no capture session, inferred); bar 84×124 top right, active |
| Open, B | 669×951 | regular/regular | 82, 0, 34, 0 | 669×40 at y 455.5, inactive, margins 20 | inner camera, inactive; bar 144×82 top right, active |
| Half-open (≈129°), A and B | as open | regular/regular | as open | the same band, **active** | as open |

- **Idiom and family.** `UIDevice.userInterfaceIdiom` is `.phone` and the
  model is "iPhone" on both displays. `UIDeviceFamily` `[1, 2]` installs and
  runs.
- **Panel fit.** Every window fills its whole panel, with a vertical status
  bar on the side (item 9's 27.1 behaviour), for this app linked against
  27.3. No letterboxing or scaling was seen; apps linked against older SDKs
  were not tried.
- **`UIScreen.mainScreen`.** It is the outer panel (466×678) on both displays;
  the scene's `screen` is correct.
- **The hinge.** `UIHinge.status` reads `closed` at 0 rad, `partiallyOpen` at
  2.245 rad and `fullyOpen` at π.
- **Size-class events.** On each fold and unfold, `{:mob_size_class, h, v}`
  reaches every screen, so `{:mob_size_class_changed, _}` runs. Rotating the
  open device sends none, because the class stays regular/regular (decision 1).
- **No automatic displacement.** In orientation B, where the band crosses the
  content, the open and half-open screenshots are pixel-identical apart from
  the clock, and a button sits in the active band. So SwiftUI does not move
  mob's stacks for the division. Orientation A's screenshots are identical
  too. Inference: decision 4's first revisit trigger does not fire, and mob's
  own layer is needed.
- **The BEAM survives** folding, unfolding, half-opening and rotation: same
  OS pid, continuous uptime. `Mob.Test.tap/2` dispatches tap events by tag in
  both postures; it injects no touches.
- **`lock_orientation/1`.**
  - On the inner display, UIKit logs "Scene updated orientation preferences",
    the window does not rotate, and the call still returns `:ok` (the MOB-165
    pattern).
  - On the outer display it rotates the app, and the size class follows.
- **Multiple windows** (`multi_window: true`).
  - On the inner display, `Mob.Scene.request_new/0` opens a second full-size
    scene, and both can be driven with `scene:`.
  - Closed, `Mob.Scene.supported?/0` still returns `true`, but the request is
    denied (`SBSceneManagerErrorDomain` 1, "Target does not support
    multitasking").
  - Side-by-side Split View and `UIRequiresFullScreen` were not exercised.

### Mob issues filed from this

- **MOB-628.** `Mob.Device.screen_info/0` and the `ui_view_tree` root frame
  report 466×678 on the inner display, because they read
  `UIScreen.mainScreen` (observed). `tap_xy` normalises by the same screen on
  device; that part comes from reading the code, not from a run.
- **MOB-629.** `:safe_area` goes stale after a rotation on the inner display
  (observed). The cause, read from the code rather than a run: insets are
  re-read only after a size-class report.
  - Every rotation in this session went through a backgrounding test runner,
    so a foreground rotation is inferred from the code (`MobRootView` reports
    only on a pair change), not observed.
  - That the same holds for iPad is also an inference.
- **MOB-630.** `Mob.Scene.supported?/0` is documented as fixed for the app's
  life (`lib/mob/scene.ex`), but on Duo the answer depends on the display:
  it is `true` while closed, and the request is denied.
- **MOB-631.** The template's theme bar ignores the side insets and sits
  under the vertical status bar and the outer camera.

## Addendum (2026-12-18, MOB-203): Apple's ArrangementView on the simulator

Sources, all **Simulator** (iOS 27.3, Xcode 27.3); nothing from hardware,
which MOB-209 repeats:

- **A probe app**: a bare SwiftUI app built against the 27.3 SDK whose whole
  window is one `ArrangementView`. Each pane reported its global frame with
  `onGeometryChange` and the `splitArrangementAxis` environment value, and
  launch arguments set the style, the axes, a fixed frame for the
  arrangement, and overrides of SwiftUI's `horizontalSizeClass` and
  `verticalSizeClass` environment values.
- **The MOB-203 demo**: a mob_new app (local mob with MOB-203) whose root
  `Column` holds a header and a list/detail `<Arrangement>`, read over dist
  with `Mob.Test.element_frames/1`, with real touches injected by
  `Mob.Test.tap_id/2` in each pane. The PR has the readback table.

What Apple's view did with **no active division** (frames in points):

| Window (size class) | Arrangement | `.split` (and `.automatic`) |
|---|---|---|
| iPhone 17 portrait (c/r) | 402×778 | stacked, 389 each |
| iPhone 17 portrait (c/r) | fixed 400×100, 301×300 | stacked |
| iPhone 17 landscape (c/c) | 750×382; fixed 300×300 | primary only |
| Duo closed A (c/r) | 382×644; fixed 400×200 | stacked |
| Duo closed B (c/c) | 594×432; fixed 200×400 | primary only |
| Duo open A (r/r) | 867×635 | side by side, 433.5 each |
| Duo open A (r/r) | fixed 400×200 / 200×400 / 300×300 / 301×300 / 300.5×300 | side by side / stacked / stacked / side by side / side by side |
| Duo open B (r/r) | fixed 400×200 | side by side |
| Duo open B (r/r) | 669×835 | stacked, 417.5 each |

- **The size class is read from SwiftUI's environment.** On the closed Duo
  (c/r), overriding `horizontalSizeClass` to regular turned a 300×200
  arrangement from stacked to side by side; overriding both to compact
  showed the primary only; regular width with compact height put a 200×400
  arrangement side by side.
- **Axes.** `.split.axes(.vertical)` on the open Duo (wide) and
  `.split.axes(.horizontal)` on a portrait iPhone or the closed Duo A show
  the primary only. The direction is never switched to the permitted one.
- **Panes.** Each pane's content is proposed the pane and placed at its top
  leading corner; content that hugs stays there.
- **The secondary leaves the hierarchy** when only the primary shows
  (`onAppear` fired for the primary only).
- **Overlay.** Both views fill the arrangement and the primary is drawn on
  top, in every size class, axes or not. A touch on the secondary under an
  opaque part of the primary goes to the primary.
- **Active division (half-open).** Split puts the primary before the fold and
  the secondary after it: in A, 0–455.5 and 495.5–867; in B, the region above
  and below the band. A primary whose content is taller than the region
  before the fold keeps its content's height and runs into the band (seen
  with the demo's 293pt list when only 258.5pt were left above the fold).
  Overlay puts the **secondary before** the fold and the **primary after**
  it (A: secondary 0–455.5, primary 495.5–867; B: secondary above, primary
  below). Axes ruling out the fold's direction show the primary only.
- **Closed device.** See item 4's and the "Ticket claims" corrections: A
  stacks, B shows the primary only. There is no collapse to the primary
  that the size class doesn't explain.

## Addendum (2026-12-26, MOB-635): Android foldables report the fold

Android now fills `:reserved_regions` and `Mob.Hinge` through the contract
above, unchanged: the same map shape and the same native messages
(`{:mob_reserved_regions, regions}` to the router, `{:mob_hinge, status,
radians}` to a subscribed screen). The screen root keeping clear of the fold
and `<Arrangement>` splitting at it stay iOS only for now; MOB-636 does them
for Android. *(Done 2026-12-27, MOB-636; see that addendum.)*

Sources:

- **Docs**: the Jetpack WindowManager reference (`FoldingFeature`,
  `WindowInfoTracker`, `WindowMetricsCalculator`, androidx.window 1.5.1) and
  `Sensor.TYPE_HINGE_ANGLE` (API 30). `isSeparating`: "Display panels
  connected by a hinge are always separated. Folds on flexible screens should
  be treated as separating when they are not FLAT." `occlusionType`: NONE "can
  be treated as a guideline", FULL "should be avoided completely". The
  platform's own device state (`DeviceStateManager`/`DeviceState`, with its
  `PROPERTY_FOLDABLE_HARDWARE_CONFIGURATION_FOLD_IN_CLOSED`) is `@SystemApi`
  and hidden from apps (API 37 sources), so it is not a source of `:closed`.
- **Emulator**: Pixel 9 Pro Fold and Pixel Fold AVDs (API 36 `google_apis`
  arm64, `mix mob.emulators --create`), driven with `mix mob.adaptive
  fold/unfold/half-open`, rotated with the console's `rotate`, the hinge swept
  with the console's `sensor set hinge-angle0`. A fresh mob_new app (this
  branch, path deps on this mob) was read over distribution. A Pixel 8 AVD
  (no fold, no hinge sensor) is the control. Nothing from hardware.

### Decisions

1. **One `:division` per `FoldingFeature`; `occlusionType` is not carried**
   (question 1). `frame` is the feature's bounds divided by the display
   density (window-relative dp, the units of `Mob.Test.element_frames/1`),
   `margins` all zero, `active` = `isSeparating`. That makes a flexible
   screen's fold an inactive division while `FLAT` and an active one while
   `HALF_OPENED`, which is what iPhone Duo reports (inactive when fully open,
   active when partly folded), so the same screen code means the same thing
   on both. A hinge between two panels is always separating, so always
   active, and its bounds have the hinge's width: the occluded band shows as
   the frame. A second region for occlusion would describe the same band
   twice, and an `occluding` flag would change the shape for iOS, whose
   divisions have none. No margins are invented: Android doesn't report any,
   and how much room to leave either side of a zero-wide fold is an
   avoidance question (MOB-636). Android reports no occlusions; a camera
   cutout stays in `:safe_area`.
   *(Superseded 2026-12-27, MOB-636: a fold that is a line is now reported
   with 20 dp of margin either side, `frame` the 40 dp band; see that
   addendum's decision 1.)*
2. **`:closed` comes from the window, never from the angle** (question 2).
   The status is `FoldingFeature.State` (`FLAT` → `:fully_open`,
   `HALF_OPENED` → `:partially_open`, any fold half open → `:partially_open`
   when a window has several), and `:closed` when the app's window fills the
   default display and has no fold. On a book-style foldable the fold is on
   the inner panel, and a window filling the inner panel always reports it,
   so a full-display window with no fold is on the cover display. A window
   with no fold that doesn't fill the display (one side of split screen,
   letterboxed, an external display) can't tell, and has no reading:
   `current/1` is `nil` and nothing is sent, the way iOS drops a reading it
   can't stand behind. Thresholds of mob's own on the angle were rejected for
   the reason decision 5 gives on iOS (they would contradict the platform's
   own, hysteretic status), and the platform's device state is hidden from
   apps. Known gap: rear-display mode (an app that asks to run on the cover
   display of an open device) would read `:closed`; mob doesn't use it.
3. **No hinge-angle sensor, no hinge reading** (question 3). The angle is
   `Sensor.TYPE_HINGE_ANGLE`'s, in degrees as the sensor reports it (mob
   converts to radians for the native message and Elixir back to degrees).
   A foldable without the sensor still reports its fold in
   `:reserved_regions`, but `Mob.Hinge.current/1` is `nil` and nothing is
   sent: the contract's angle is not optional, and a status-only reading
   would have to invent one.
4. **Inactive regions: yes** (the brief's fourth question). A `FLAT`,
   non-separating fold is reported as an inactive division, as Duo's fully
   open fold is.
5. **The throttle is iOS's, in Zig.** `android/jni/hinge_gate.zig` is
   `ios/mob_hinge_gate.h`'s rule with the same `zig test` cases. The trailing
   edge, which iOS schedules with `dispatch_after`, is a timerfd armed for the
   earliest held reading and read by one thread, started the first time a
   reading is held. The state is shared by the UI thread, BEAM schedulers and
   that thread, and the app can report before `nif_load`, so it sits behind a
   spin lock that needs no initialisation; messages are built and sent after
   it is released.
6. **Kotlin forwards, Zig decides.** The generated app's `MobFold.kt`
   collects `WindowInfoTracker.windowLayoutInfo` while the activity is
   started and the hinge sensor between `onStart` and `onStop`, and passes
   the raw values (bounds, `isSeparating`, `HALF_OPENED`, density, whether
   the window fills the default display) to `mob_notify_window_layout` and
   `mob_notify_hinge_angle`. The mapping lives in mob
   (`android/jni/fold_mapping.zig`), so a fix to it ships in a mob release,
   not as an edit to every app. It also reports on every configuration
   change, since a resize changes whether the window fills the display
   without changing its folds. The sensor is registered at a 16 ms sampling
   period, the fastest throttle a screen can ask for; `SENSOR_DELAY_UI`
   (66 ms) capped the emulator at about 15 readings a second.

### Emulator

Frames in dp; "rotated" is the console's `rotate` from the default
orientation.

| Device | Orientation | Posture | `reserved_regions` | `Mob.Hinge.current/1` | Size class | Demo badge |
|---|---|---|---|---|---|---|
| Pixel 9 Pro Fold (inner 2076×2152 px, 2.4375) | default | flat | division `{425.8, 0, 0, 882.9}`, inactive | `fully_open`, 180.0 | regular/regular | "fully open, 180° (hinge)" |
| | default | half open | the same, active | `partially_open`, 90.0 | regular/regular | "partially open, 90° (hinge)" |
| | default | closed | `[]` | `closed`, 0.0 | compact/regular | "closed (hinge)" |
| | rotated | flat | division `{0, 425.8, 882.9, 0}`, inactive | `fully_open`, 180.0 | regular/regular | "fully open, 180° (hinge)" |
| | rotated | half open | the same, active | `partially_open`, 90.0 | regular/regular | "partially open, 90° (hinge)" |
| | rotated | closed | `[]` | `closed`, 0.0 | regular/compact | "closed (hinge)" |
| Pixel Fold (inner 2208×1840 px, 2.625) | default | flat | division `{420.6, 0, 0, 701.0}`, inactive | `fully_open`, 180.0 | regular/regular | "fully open, 180° (hinge)" |
| | default | half open | the same, active | `partially_open`, 90.0 | regular/regular | "partially open, 90° (hinge)" |
| | default | closed | `[]` | `closed`, 0.0 | compact/regular | "closed (hinge)" |
| | rotated | flat / half open | division `{0, 420.6, 701.0, 0}`, inactive / active | `fully_open` 180.0 / `partially_open` 90.0 | regular/regular | as default |
| | rotated | closed | `[]` | `closed`, 0.0 | compact/regular (the cover display stayed portrait) | "closed (hinge)" |
| Pixel 8 (no fold, no hinge sensor) | portrait, landscape | — | `[]` | `nil` | compact/regular, regular/compact | "no fold" |

- Every reading above is what the screen's `assigns.reserved_regions` held
  too, and the Foldables demo's badge showed it (screenshots in the PR).
- **The fold is a line.** Both emulators report a zero-wide (or zero-high)
  `FoldingFeature`, `occlusionType` NONE, down the middle of the inner panel.
- **Status against the angle.** Sweeping the sensor on the half-open Pixel
  9 Pro Fold, the status turned `:fully_open` at 150° on the way up and back
  to `:partially_open` below it on the way down. The status follows the
  device state the system derives from the sensor, through WindowManager, so
  it reaches the app just after the angle that caused it.
- **Folding locks the emulator by default** ("Swipe up to continue" on the
  cover display); until the swipe the activity is stopped, so the app hears
  nothing more. After the swipe it reads `:closed` and `[]`.
- **Split screen** on both emulators stacked the two apps across the fold,
  so each window still held it, shorter (`{425.8, 0, 0, 436.5}`); the
  window-can't-tell branch was not reached on a device (it is covered by
  `fold_mapping.zig`'s tests).
- **No crash, no messages on the Pixel 8**: subscribed and unsubscribed
  probe screens got only `{:mob_size_class_changed, _}` on rotation, and
  `Mob.Test.dropped_events/1` stayed empty.

Hinge messages, three probe screens stacked on the half-open Pixel 9 Pro
Fold (one subscribed with the default throttle, one with `throttle: 100`,
one not subscribed), while the console swept the sensor 60° → 120° → 60°:

| Sweep | Readings the app got | Default (16 ms) | `throttle: 100` | Not subscribed |
|---|---|---|---|---|
| 5 s, 401 steps | ~395 (79/s) | 294 (58.8/s), last 60.0° | 51 (10.2/s), last 60.0° | 0 |
| 5 s, 151 steps | ~150 (30/s) | 150 (30/s), none dropped | 51 (10.2/s) | 0 |
| 1 s, 121 steps | — | 57 | 11 | 0 |
| 4 s, 90° → 180° → 90° | — | 122: partly open, fully open from 150°, partly open | 42 | 0 (it got the two region changes) |

- Readings the app got = sent + `Mob.Test.dropped_events/1`'s
  `:hinge`/`:throttled`, solved across the two subscribed screens; the
  emulator delivered faster than the 16 ms the app asked for.
- The smallest gap between two arrivals at the default screen was 12.8 ms:
  the native gate sends at least 16 ms apart, and delivery adds jitter.
- The Pixel Fold gave the same rates (299 and 150 at the default throttle,
  51 and 51 at 100 ms).
- The last angle arrives as 59.99999999999999°: radians and back. iOS's
  path does the same conversion.

### Not verified

- Hardware. Every row above is the emulator.
- A foldable without a hinge-angle sensor (decision 3), a hinge between two
  panels (`occlusionType` FULL), a window beside the fold, letterboxing, an
  external display and rear-display mode: none of the emulators produce
  them. `fold_mapping.zig`'s tests cover the mapping for each.
- Review changes made after the emulator runs above and checked only by
  tests and a compile: the angle is clamped to 0–180° (Android's sensor
  allows up to 360°), `MobFold.kt` sends NaN on `onStop` so a stale angle is
  never paired with a newer window state, the trailing-edge timer is created
  at the first subscription outside the lock, a failed timer arm records no
  deadline, and native accepts 256 subscribers (more is logged from Elixir).

## Addendum (2026-12-27, MOB-636): Android keeps content clear of the fold

Android now does what iOS does on a half-open iPhone Duo: the screen root
keeps its direct children off an active division (decision 4) and
`<Arrangement>` splits at it (decision 2, the MOB-203 addendum). The rules
are decision 4's, unchanged; the Android port is the generated app's
`MobFoldLayout.kt` (mob_new), a line-by-line port of `ios/MobFoldLayout.swift`
with JVM tests (`MobFoldLayoutTest.kt`) mirroring
`test/native/fold_layout_test.swift` case for case, plus the weighted and
right-to-left cases MOB-202's review found.

Sources: the Pixel 9 Pro Fold, Pixel Fold and Pixel 8 AVDs (API 36
`google_apis` arm64), a mob_new app generated from the MOB-636 branch with
path deps on this mob, and, as the control, an app generated from mob_new
0.6.34 with mob 0.9.47. Read over distribution with
`Mob.Test.element_frames/1`; postures with `mix mob.adaptive`, rotation with
the emulator console. Nothing from hardware.

### Decisions

1. **A fold that is a line gets 20 dp of margin either side, reported by
   mob, not added by the renderer.** Android's flexible-screen fold is a
   zero-wide `FoldingFeature` (`occlusionType` NONE on both emulators). Duo's
   fold is a 40 pt band that is all margin, 20 pt either side of the crease:
   Apple keeps that room clear of interactive content. A line with no room
   either side lets a button's edge sit in the crease, and the iOS layout
   (`MobFoldBand`) ignores a division with no area, so a zero margin would
   also mean no avoidance at all. dp and pt are both ~1/160 inch, so 20 dp
   is the same physical room. The margin is part of the region mob reports
   (`android/jni/fold_mapping.zig`, `region`): `frame` is the band 20 dp
   either side of the line, `margins` 20 on those two sides, the shape Duo
   reports. The Compose renderer reads that same frame back from mob
   (`mob_active_division`, which MobFold.kt calls after every report), so
   `assigns.reserved_regions` and the layout agree and there is one
   geometry. This changes MOB-635's reported values, not the map's shape;
   decision 1 of the MOB-635 addendum ("no margins are invented") is
   superseded for folds that are lines.
2. **A hinge with a width (`occlusionType` FULL) is its bounds, no margin.**
   MOB-635 reports it as an active division its width wide, separating even
   flat; the occluded band is the reserved area itself, and each panel's
   content may run up to its edge, so no margin is added. The layout treats
   it like any division: the band is its frame. Not testable on an emulator
   (no API 36 profile has a hinge); `fold_mapping.zig`'s tests pin the
   mapping and `MobFoldLayoutTest.kt` the layout of a band of any width.
3. **The Compose port keeps Compose's own arithmetic where nothing moves.**
   The root `Column`/`Row`/`Box` is laid out by mob's port of Compose's
   `RowColumnMeasurementHelper`, `Arrangement.spacedBy` and `Box` (foundation
   1.6.1), so a screen on a phone without a fold, or on a flat foldable,
   lays out exactly as before: the Pixel 8 and the flat Pixel Fold readbacks
   below are identical to the control app. A child that moves is measured
   again for the room it moves to (`MultiMeasureLayout`), as iOS proposes
   it again; with no active division every child is measured once. Weights
   use mob's own parent data on the root (`Modifier.weight` needs Compose's
   internal `ColumnScope`).
4. **Two differences from iOS, both from Compose.** The root fills the
   screen (minus the system bars), so the room after a band across it is the
   root's own and moved content stops above the navigation bar, where iOS's
   hugging root lets it run into the bottom inset. And Compose narrows every
   child to what it is offered, so on Android "a child that keeps a fixed
   size" is one with `width:`/`height:` set: such a child wider than the
   side it would move to keeps its size (a stack along the fold) or stays
   put (a `Box`), as on iOS; anything else is offered the side's size, as in
   a narrower window.
5. **A band never extends outside the window.** Each division's band (a
   line plus its margins, or a hinge's bounds) is clipped to the window,
   whose size MobFold.kt passes (`mob_notify_window_layout_sized`). A line
   strictly inside the window but near its edge keeps the clipped band, and
   its margins are the clipped amounts (a line at x 5 dp is `{0, y, 25, h}`,
   margins 5 and 20). A line on or outside the window's edge (x ≤ 0 or
   x ≥ the window's width for a vertical line; y and height for a
   horizontal one) separates nothing in this window, so it is no region at
   all: `reserved_regions` doesn't list it and the renderer reserves
   nothing. A hinge is clipped the same way and dropped when nothing of it
   is left. Raised by Codex's review of mob#321 (an unclipped band at the
   window's edge reserved 20 dp inside a split-screen window whose docs
   said it held `[]`). The old `mob_notify_window_layout` stays, so an app
   generated before mob_new 0.6.35 keeps linking; without the window's size
   it clips only at the top and left edges. A window beside the fold was not
   reached on an emulator (`mix mob.adaptive split` always splits across
   it); the rule is covered by `fold_mapping.zig`'s tests.
6. **`<Arrangement>` at the fold** follows the MOB-203 addendum: with an
   active band that crosses the arrangement (room on both sides), the fold
   decides whatever the size class. `:split` (and `:automatic`) puts the
   primary in the room before the band and the secondary after it, side by
   side under a vertical fold and stacked under a horizontal one; `:overlay`
   swaps them; `axes` ruling that direction out shows the primary only,
   filling the arrangement, for either style. A band that doesn't cross it
   leaves the size-class rule. "Before" follows the layout direction.

### Emulator

Frames in dp from `Mob.Test.element_frames/1`; "band" is the active
division's `frame` along its axis. The probe screen's root holds full-width
blocks `a`–`d` 150 dp tall (`column`), the same with `respect_fold: false`
(`optout`), `a` 150 / `b` 400 / `c` 150 (`toolong`), `a` 150 / a `weight: 1`
box `w` / `c` 100 (`weighted`), a Row of three 160 dp boxes 120 tall (`row`)
or filling the height (`rowtall`), a centred 200 dp box in a Box (`box`), and
a root Column holding an `<Arrangement>` of two filling boxes (`split`,
`overlay`); the Foldables demo is mob_new's DuoScreen.

| Device, posture | Band | Result (moved items; everything else unchanged) |
|---|---|---|
| Pixel 9 Pro Fold, half open, default (vertical fold) | x 405.8–445.8 | `column`, `toolong`, `weighted`: the whole stack in the left side, 405.7 wide (`optout`: 851.7); `row`: `c` 320 → 445.9; `box`: x 325.7 → 103.0; `split`: primary 0–405.7, secondary 445.9–851.7; `overlay`: secondary 0–405.7, primary 445.9–851.7; demo: list x 16–389.7, detail from 461.9 |
| Pixel 9 Pro Fold, half open, rotated (horizontal fold) | y 405.8–445.8 | `column`: `c` 336.4 → 445.9, `d` 486.6 → 596.1; `optout`: unchanged, `c` in the band; `toolong`: unchanged (`b` straddles, `b`+`c` 550 > 350 of room); `weighted`: `w` 186.3 (509.5 tall) → 445.9 (249.8), `c` stays at 695.8; `rowtall`: 759.8 → 369.6 tall (top side); `box`: y 315.9 → 121.0; `split`: primary 36.1–405.7, secondary 445.9–795.9; `overlay` the other way round; demo: list above, detail from 461.9 |
| Pixel Fold, half open, default (vertical fold) | x 400.6–440.6 | `column`: 400.4 wide; `row`/`rowtall`: `c` 320 → 440.8; `box`: x 320.8 → 100.2; `split`: 0–400.4 / 440.8–841.1; `overlay` the other way round; demo detail from 456.8 |
| Pixel Fold, half open, rotated (horizontal fold) | y 400.6–440.6 | `column`: `c` 328.4 → 440.8, `d` → 590.9; `optout`, `toolong`: unchanged; `weighted`: `w` → 440.8 (268.2 tall); `rowtall`: 372.2 tall; `box`: y 318.9 → 114.3; `split`: 28.2–400.4 / 440.8–809.2; demo detail from 456.8 |
| Pixel 9 Pro Fold, half open, default, right to left | x 405.8–445.8 | `column`: right side, x 445.9; `row`: `a` 691.7, `b` 531.7, `c` 371.7 → 245.7 (left of the band); `box`: x 548.9; `split`: primary right, secondary left; `overlay`: primary left |
| Both, flat, both orientations | inactive | nothing moves; the Pixel Fold's 15 readbacks (template screens and probes) are identical to the control app's |
| Pixel 8 | none (`[]`) | portrait and landscape: element frames of 15 screens identical to the control app's, screenshots pixel-identical below the status bar except the app's own name |

- `reserved_regions` read `%{kind: :division, frame: {405.8, 0.0, 40.0,
  882.9}, margins: %{left: 20.0, right: 20.0, ...}}` on the Pixel 9 Pro
  Fold (rotated: `{0.0, 405.8, 882.9, 40.0}`, margins top and bottom), and
  `{400.6, 0.0, 40.0, 701.0}` on the Pixel Fold; the layout bands above are
  those frames.
- **Right to left needs the app to declare it.** mob_new's
  `AndroidManifest.xml` has no `android:supportsRtl="true"`, so a generated
  app lays out left to right in every locale. The right-to-left row above
  is a test build with the attribute added and the app's locale set to
  Hebrew (`cmd locale set-app-locales`); the template is unchanged.

### Not verified

- Hardware, a hinge between two panels (`occlusionType` FULL), and a
  window beside the fold in split screen: no emulator produces them.
- The cover display of a folded device has no division, so nothing moves
  there by construction; it was not re-read for this change.
