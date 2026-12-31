// MobNode.h — Data model node for the Mob UI tree (iOS SwiftUI layer).
// Created and mutated by mob_nif.m NIFs; read by MobRootView.swift for rendering.
// No BEAM headers here — kept clean for Swift import via bridging header.

#pragma once

#import <AVFoundation/AVFoundation.h>
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>

// Shared camera preview session. Now OWNED by the mob_camera plugin (its NIF
// defines g_preview_session and drives start/stop_preview); core's MobRootView
// camera-preview view only reads it. Weak so core still links when mob_camera
// isn't activated — the symbol resolves to NULL and the preview shows black.
extern AVCaptureSession *_Nullable g_preview_session __attribute__((weak));

typedef NS_ENUM(NSInteger, MobNodeType) {
    MobNodeTypeColumn,
    MobNodeTypeRow,
    MobNodeTypeWrap,
    MobNodeTypeLabel,
    MobNodeTypeButton,
    MobNodeTypeScroll,
    MobNodeTypeBox,
    MobNodeTypeDivider,
    MobNodeTypeSpacer,
    MobNodeTypeProgress,
    MobNodeTypeTextField,
    MobNodeTypeToggle,
    MobNodeTypeSlider,
    MobNodeTypeImage,
    MobNodeTypeLazyList,
    MobNodeTypeTabBar,
    MobNodeTypeVideo,
    MobNodeTypeCameraPreview,
    MobNodeTypeWebView,
    MobNodeTypeNativeView,
    MobNodeTypeIcon,
    MobNodeTypeCanvas,
    MobNodeTypeGpuView,
    MobNodeTypeSheet,
    MobNodeTypeAnchored,
    MobNodeTypeArrangement,
};

NS_ASSUME_NONNULL_BEGIN

// on_touch (MOB-518): the rest of one pointer's stream after its down. Phase
// 0 is a move (sent only if that pointer's move throttle lets it through), 1
// the lift, 2 a cancel; after 1 or 2 the sink does nothing. Positions and
// sizes are points relative to the node, ts is milliseconds of UITouch time.
typedef void (^MobTouchSink)(NSInteger phase, CGFloat x, CGFloat y, CGFloat w, CGFloat h,
                             int64_t ts);

// accessibility_actions (MOB-608): one named screen-reader action. `perform`
// sends the action's {:tap, tag}.
@interface MobAccessibilityAction : NSObject
@property(nonatomic, copy) NSString *label;
@property(nonatomic, copy) void (^perform)(void);
@end

@interface MobNode : NSObject

// Layout
@property(nonatomic) MobNodeType nodeType;
@property(nonatomic, strong, nullable) UIColor *backgroundColor;
@property(nonatomic) CGFloat padding;       // uniform; -1 if unset
@property(nonatomic) CGFloat paddingTop;    // -1 = use uniform padding
@property(nonatomic) CGFloat paddingRight;  // -1 = use uniform padding
@property(nonatomic) CGFloat paddingBottom; // -1 = use uniform padding
@property(nonatomic) CGFloat paddingLeft;   // -1 = use uniform padding

// Text / Button
@property(nonatomic, copy, nullable) NSString *text;
@property(nonatomic) CGFloat textSize;
@property(nonatomic, strong, nullable) UIColor *textColor;
@property(nonatomic) NSInteger maxLines; // label only; 0 = unlimited (wrap). Button is always 1.

// Tap
@property(nonatomic, copy, nullable) void (^onTap)(void);

// Value-bearing change callbacks (set by mob_nif.m; called by SwiftUI)
@property(nonatomic, copy, nullable) void (^onChangeStr)(NSString *);
@property(nonatomic, copy, nullable) void (^onChangeBool)(BOOL);
@property(nonatomic, copy, nullable) void (^onChangeFloat)(double);

// Selection (pickers, menus, segmented controls)
@property(nonatomic, copy, nullable) void (^onSelect)(void);

// Gestures (Batch 4) — set by mob_nif.m via tap-handle registration.
// SwiftUI side wires these through .onLongPressGesture, .gesture(TapGesture(count:2)),
// .gesture(DragGesture(...)). Each is opt-in (nil = no gesture recognizer).
@property(nonatomic, copy, nullable) void (^onLongPress)(void);
@property(nonatomic, copy, nullable) void (^onDoubleTap)(void);
@property(nonatomic, copy, nullable) void (^onSwipe)(NSString *direction);
@property(nonatomic, copy, nullable) void (^onSwipeLeft)(void);
@property(nonatomic, copy, nullable) void (^onSwipeRight)(void);
@property(nonatomic, copy, nullable) void (^onSwipeUp)(void);
@property(nonatomic, copy, nullable) void (^onSwipeDown)(void);

// Press observation (MOB-380): on_press_in / on_press_out. Set by mob_nif.m when
// either prop is registered; SwiftUI calls it at touch-down. It sends press_in
// and returns the one-shot block that sends the paired press_out, to be called
// once at lift, cancel or teardown. Returns nil when there is nothing to send at
// release (press_in could not be delivered, or no on_press_out). On a node that
// declares both, a press_out never goes out without its press_in; an
// on_press_out-only node gets press_out alone. The pairing lives native-side; see
// mob_begin_press in mob_nif.m for why it can't be two independent callbacks.
@property(nonatomic, copy, nullable) void (^_Nullable (^onPress)(void))(void);

// on_touch (MOB-518). Set by mob_nif.m when the prop is registered; SwiftUI
// calls it at each pointer's touch-down. It sends {:touch, tag, %{phase:
// :down}} and returns that pointer's sink, or nil when nothing was sent (the
// handle no longer resolves), in which case the pointer is ignored. The
// routing is copied at the down, so the sink outlives re-renders.
@property(nonatomic, copy, nullable) MobTouchSink _Nullable (^onTouch)
    (int64_t pointerId, CGFloat x, CGFloat y, CGFloat w, CGFloat h, int64_t ts);

// ── Batch 5 Tier 1: high-frequency scroll/drag/pinch/rotate/pointer ──
// These callbacks are wired by mob_nif.m. Throttling and delta-thresholding
// happen native-side BEFORE invocation — by the time these fire, the BEAM
// crossing is already justified. Apps SHOULD NOT throttle in the closure.
//
// Scroll: SwiftUI .onScrollGeometryChange (iOS 17+) or UIScrollView delegate.
// (CGFloat dx, CGFloat dy, CGFloat x, CGFloat y, CGFloat vx, CGFloat vy, NSString phase)
@property(nonatomic, copy, nullable) void (^onScroll)
    (CGFloat, CGFloat, CGFloat, CGFloat, CGFloat, CGFloat, NSString *);

// Drag: pan gesture deltas.
// (CGFloat dx, CGFloat dy, CGFloat x, CGFloat y, NSString phase)
@property(nonatomic, copy, nullable) void (^onDrag)(CGFloat, CGFloat, CGFloat, CGFloat, NSString *);

// Pinch: scale + velocity. (CGFloat scale, CGFloat velocity, NSString phase)
@property(nonatomic, copy, nullable) void (^onPinch)(CGFloat, CGFloat, NSString *);

// Rotate: angle in degrees + velocity. (CGFloat degrees, CGFloat velocity, NSString phase)
@property(nonatomic, copy, nullable) void (^onRotate)(CGFloat, CGFloat, NSString *);

// Pointer move (iPad trackpad / Apple Pencil hover).
// (CGFloat x, CGFloat y)
@property(nonatomic, copy, nullable) void (^onPointerMove)(CGFloat, CGFloat);

// ── Batch 5 Tier 2: semantic scroll events (single-fire) ──
@property(nonatomic, copy, nullable) void (^onScrollBegan)(void);
@property(nonatomic, copy, nullable) void (^onScrollEnded)(void);
@property(nonatomic, copy, nullable) void (^onScrollSettled)(void);
@property(nonatomic, copy, nullable) void (^onTopReached)(void);
@property(nonatomic, copy, nullable) void (^onScrolledPast)(void);
@property(nonatomic) CGFloat scrolledPastThreshold; // y boundary

// ── Batch 5 Tier 3: native-side scroll-driven UI ──
// Each is a config dict (decoded from JSON). The SwiftUI view layer reads
// these and wires them up using .scrollPosition / .onScrollGeometryChange
// observers without going through the BEAM. nil = not configured.
@property(nonatomic, strong, nullable) NSDictionary *parallaxConfig;
@property(nonatomic, strong, nullable) NSDictionary *fadeOnScrollConfig;
@property(nonatomic, strong, nullable) NSDictionary *stickyWhenScrolledPastConfig;

// text_field
// `uppercase: true`: user edits are uppercased (ios/MobTextEditRule.swift).
@property(nonatomic) BOOL uppercase;
// `autocapitalize: :none` and `autocorrect: false`: typed literally (a search).
@property(nonatomic) BOOL autocapitalizeNone;
@property(nonatomic) BOOL autocorrectOff;
@property(nonatomic, copy, nullable) NSString *placeholder;
@property(nonatomic, copy, nonnull)
    NSString *keyboardTypeStr; // "default","number","decimal","email","phone","url"
@property(nonatomic, copy, nonnull) NSString *returnKeyStr; // "done","next","go","search","send"
// UITextContentType hint for QuickType autofill above the keyboard. "one_time_code"
// is the flagship value — pairs with mob_sms's SMS Retriever on Android to give
// a cross-platform OTP flow. Empty string = no hint. Additional values map onto
// UITextContentType (username, password, email_address, etc.) as callers ask.
@property(nonatomic, copy, nonnull) NSString *textContentTypeStr;
@property(nonatomic, assign) BOOL isSecure; // mask input (SecureField on iOS)
@property(nonatomic, copy, nullable) void (^onFocus)(void);
@property(nonatomic, copy, nullable) void (^onBlur)(void);
@property(nonatomic, copy, nullable) void (^onSubmit)(void);
// Sends the field's final change/submit/blur as one native transaction. The
// NIF snapshots every requested route before delivering the first event, so a
// change-triggered repaint cannot invalidate submit or blur.
@property(nonatomic, copy, nullable) void (^onFinalizeText)
    (NSString *text, BOOL sendChange, BOOL sendSubmit, BOOL sendBlur);
// IME composition (CJK, Korean, Vietnamese, accent input). Called by
// the iOS text-input layer when marked-text state changes.
//   text:  the in-progress (or committed) text
//   phase: "began" | "updating" | "committed" | "cancelled"
@property(nonatomic, copy, nullable) void (^onCompose)(NSString *text, NSString *phase);
@property(nonatomic, strong, nullable) UIColor *caretColor; // nil = follow textColor
@property(nonatomic) BOOL caretAtEnd;          // `caret: "end"`: insertion point pinned to the end
@property(nonatomic) NSInteger maxLength;      // UTF-16 units; 0 = unlimited
@property(nonatomic) NSInteger textFieldLines; // `lines:`; > 1 = multi-line, n rows tall
// toggle
@property(nonatomic) BOOL checked;
// slider
@property(nonatomic) CGFloat minValue; // default 0.0
@property(nonatomic) CGFloat maxValue; // default 1.0

// Divider
@property(nonatomic) CGFloat thickness; // default 1.0

// Scroll
@property(nonatomic, copy, nonnull) NSString *axis; // "vertical" | "horizontal"
@property(nonatomic) BOOL showIndicator;            // default YES

// Row vertical alignment — "top" | "center" (default) | "bottom"
@property(nonatomic, copy, nonnull) NSString *rowAlign;

// Row / Column spacing between adjacent children.
@property(nonatomic) CGFloat gap;

// Wrap spacing — horizontal space between items and vertical space between runs.
@property(nonatomic) CGFloat wrapSpacing;
@property(nonatomic) CGFloat wrapRunSpacing;

// Box content alignment — "top_leading" (default) | "center" | "top_center" |
// "bottom_leading" | "bottom_center" | "bottom_trailing" | "top_trailing".
// Affects how a box's children are placed within its frame; relevant when
// the box has explicit width/height larger than the children.
@property(nonatomic, copy, nonnull) NSString *boxAlign;

// Per-node offset applied as .offset(x:y:) on iOS / Modifier.offset on
// Compose. Useful for absolute positioning within an aligned box. Default 0.
@property(nonatomic) CGFloat offsetX;
@property(nonatomic) CGFloat offsetY;

// `clip_width` / `clip_height`: the fraction of the node's laid-out width
// (from the leading edge) / height (from the top) that is drawn. Draw-time
// only: measurement and layout ignore it. >= 1 means no clip (default 1),
// <= 0 draws nothing. See decisions/2026-11-20-clip-width-height-is-draw-time.md.
@property(nonatomic) CGFloat clipWidth;
@property(nonatomic) CGFloat clipHeight;

// Spacer — fixedSize == 0 means fill available space
@property(nonatomic) CGFloat fixedSize;

// Progress — NaN means indeterminate
@property(nonatomic) CGFloat value;
@property(nonatomic, strong, nullable) UIColor *color; // track / indicator color

// Layout behaviour
@property(nonatomic) CGFloat layoutWeight; // positive = expand on a row/column's main axis
@property(nonatomic) BOOL fillWidth;       // fill parent width (default NO; button default YES)
@property(nonatomic) BOOL fillWidthSet;    // distinguish an explicit false from an absent prop
// scroll only: build content lazily (LazyVStack). Opt-in — see MOB-128.
@property(nonatomic) BOOL lazyContent;
// scroll only: `anchor: "bottom"` — open at the end, follow it while pinned (MOB-481).
@property(nonatomic) BOOL scrollAnchorBottom;
// screen root only: `respect_fold: false` stops the root keeping its children
// off an active fold (MOB-202). Default YES.
@property(nonatomic) BOOL respectFold;
@property(nonatomic)
    BOOL fillHeight; // fill parent height (default NO) — used for full-screen overlays/dialogs
@property(nonatomic) CGFloat cornerRadius; // rounded corners in pt (default 0)

// Border (currently honored on box). Both must be set for a border to draw.
@property(nonatomic, strong, nullable) UIColor *borderColor;
@property(nonatomic) CGFloat borderWidth; // pt; default 0 = no border

// Liquid Glass opt-in (set by Mob.Renderer when the active theme has
// `glass: true` AND the node has a `background:`). MobBox replaces the
// solid fill with `.glassEffect()` on iOS 26+, falling back to
// `.ultraThinMaterial` on iOS 17–25. The original `backgroundColor` is
// preserved so the swap can be undone at runtime by toggling the theme.
@property(nonatomic) BOOL useGlass;

// image
@property(nonatomic, copy, nullable) NSString *src;
@property(nonatomic, copy, nonnull) NSString *contentModeStr; // "fit" | "fill" | "stretch"
@property(nonatomic) CGFloat fixedWidth;                      // 0 = fill available
@property(nonatomic) CGFloat fixedHeight;                     // 0 = auto
@property(nonatomic, strong, nullable) UIColor *placeholderColor;

// `grayscale` and `tint` on :image: the picture in shades of grey, then
// multiplied by the tint. nil = no tint.
@property(nonatomic) BOOL imageGrayscale;
@property(nonatomic, strong, nullable) UIColor *imageTint;

// Zoomable image: pinch/double-tap zoom and pan, handled natively. The
// picture fits its frame; maxZoom >= 1, doubleTapZoom is clamped into
// 1...maxZoom at use.
@property(nonatomic) BOOL zoomable;
@property(nonatomic) CGFloat maxZoom;       // default 4.0
@property(nonatomic) CGFloat doubleTapZoom; // default 2.5

// Typography
@property(nonatomic, copy, nullable) NSString *fontFamily; // nil = system font
@property(nonatomic, copy, nonnull)
    NSString *fontWeight; // "regular","medium","semibold","bold","light","thin"
@property(nonatomic, copy, nonnull) NSString *textAlign; // "left","center","right"
@property(nonatomic) BOOL italic;
@property(nonatomic) CGFloat lineHeight; // multiplier; 0 = default
@property(nonatomic) CGFloat letterSpacing;

// Tab bar
@property(nonatomic, strong, nullable)
    NSArray *tabDefs; // array of NSDictionary, each with id/label/icon
@property(nonatomic, copy, nullable) NSString *activeTab; // selected tab id
@property(nonatomic, copy, nullable) void (^onTabSelect)(NSString *)
    ; // sends selected tab id as string

// Video player
@property(nonatomic) BOOL videoAutoplay;
@property(nonatomic) BOOL videoLoop;
@property(nonatomic) BOOL videoControls;

// Camera preview
@property(nonatomic, copy, nonnull) NSString *cameraFacing; // "back" | "front"

// WebView
@property(nonatomic, copy, nullable) NSString *webViewUrl;   // URL to load
@property(nonatomic, copy, nullable) NSString *webViewAllow; // comma-separated allowed URL prefixes
@property(nonatomic) BOOL webViewShowUrl;
@property(nonatomic, copy, nullable)
    NSString *webViewTitle; // static title label; overrides show_url

// NativeView — rendered by MobNativeViewRegistry
@property(nonatomic, copy, nullable)
    NSString *nativeViewModule; // registry key (e.g. "MyApp_ChartComponent")
@property(nonatomic, copy, nullable) NSString *nativeViewId; // user-assigned id
@property(nonatomic) int nativeViewHandle; // NIF component handle for event callbacks
@property(nonatomic, strong, nullable)
    NSDictionary *nativeViewProps; // full props dict forwarded to the factory

// Anchored — a floating panel positioned relative to an in-flow anchor
// (children[0] = anchor, children[1] = panel). `align` reuses boxAlign
// ("start" | "center" | "end"). See MobAnchoredView in MobAnchored.swift.
@property(nonatomic, copy, nullable) NSString *anchoredSide; // top|right|bottom|left; nil = bottom
@property(nonatomic) CGFloat anchoredSideOffset;             // pt gap between anchor and panel
@property(nonatomic) CGFloat anchoredAlignOffset;            // pt nudge along the align axis
@property(nonatomic) CGFloat anchoredPanelOffsetX;           // pt raw nudge, applied last
@property(nonatomic) CGFloat anchoredPanelOffsetY;
@property(nonatomic) CGFloat anchoredEdgePadding;    // pt kept clear of the window edges; 8
@property(nonatomic) BOOL anchoredFlip;              // flip sides when out of room; YES
@property(nonatomic) BOOL anchoredClamp;             // keep the panel in the window; YES
@property(nonatomic) CGFloat anchoredPanelMaxWidth;  // 0 = window - 2 * edge
@property(nonatomic) CGFloat anchoredPanelMaxHeight; // 0 = window - 2 * edge

// arrangement (MOB-203) — read off THIS node; children[0] is the primary view,
// children[1] the secondary.
@property(nonatomic, copy, nonnull) NSString *arrangementStyle; // automatic|split|overlay
@property(nonatomic, copy, nullable)
    NSString *arrangementAxes; // horizontal|vertical|both; nil = both

// Accessibility — identifiers support test addressing; labels and disabled
// state describe composite controls such as tappable boxes.
@property(nonatomic, copy, nullable) NSString *accessibilityId;
@property(nonatomic, copy, nullable) NSString *accessibilityLabel;
@property(nonatomic, copy, nullable) NSString *accessibilityRole;
// Named actions for VoiceOver's actions rotor; empty when the node has none.
@property(nonatomic, copy) NSArray<MobAccessibilityAction *> *accessibilityActions;
@property(nonatomic) BOOL disabled;

// Icon — logical name resolved to an SF Symbol on iOS / Material Symbol
// on Android. textSize and textColor control glyph sizing + tint.
@property(nonatomic, copy, nullable) NSString *iconName;

// Canvas — declarative draw-op list from Mob.Canvas. Each entry is an
// NSDictionary with an "op" key (e.g. "line", "circle") and op-specific
// fields. Color values arrive pre-resolved (ARGB integers) from the
// renderer's encode_canvas_op/2.
@property(nonatomic, strong, nullable) NSArray *canvasOps;
@property(nonatomic) CGFloat canvasWidth;  // pt; required (>0)
@property(nonatomic) CGFloat canvasHeight; // pt; required (>0)

// GpuView — Metal shader source + per-frame uniforms. The native side
// compiles `gpuShaderMSL` into an MTLRenderPipelineState (cached by
// the source hash) and binds `gpuUniforms` to fragment buffer slot 0
// every frame. Shader compile errors surface as a translucent overlay
// on top of the view. See `Mob.UI.gpu_view/1` for the BEAM-side
// contract and the iOS-only / MSL-only scope.
@property(nonatomic, copy, nullable) NSString *gpuShaderMSL;
// May be an NSArray (preferred — ordered uniform list) or NSDictionary
// (legacy — iteration order undefined). See MobGpuView.swift for the
// expected packing semantics per element.
@property(nonatomic, strong, nullable) id gpuUniforms;

// Sheet — native modal bottom sheet. `backgroundColor` (declared above,
// shared by every node type) doubles as the sheet's own container
// background, matching how every other prop name is shared across types —
// `nil` unambiguously means "unset" for a color, so sharing it is safe.
// `cornerRadius` is NOT reused here: it defaults to 0 for every other node
// type, where 0-vs-unset is harmless (a 0-radius box looks like a
// system-default box in practice), but a sheet's corners are visibly
// square-vs-rounded, so `sheetCornerRadius` gets its own -1 sentinel
// (unset — use the system default) instead. `sheetDetents` is the raw
// built-in strings or content-detent dictionaries from Mob.Renderer — mapped to
// PresentationDetent by MobSheetView (see MobRootView.swift), not here, so
// this header stays framework-agnostic. Indicator geometry defaults to -1
// (unset — use the system default indicator); Mob.UI.sheet's validation
// guarantees all four arrive together or not at all, so checking any one
// for >= 0 is enough to know whether a complete custom indicator was
// supplied.
@property(nonatomic) CGFloat sheetCornerRadius;
@property(nonatomic, strong, nullable) NSArray *sheetDetents;
@property(nonatomic, strong, nullable) UIColor *dragIndicatorColor;
@property(nonatomic) CGFloat dragIndicatorWidth;
@property(nonatomic) CGFloat dragIndicatorHeight;
@property(nonatomic) CGFloat dragIndicatorRailHeight;
@property(nonatomic, copy, nullable) void (^onDismiss)(void);

// Children
@property(nonatomic, strong, nonnull) NSMutableArray<MobNode *> *children;

@end

NS_ASSUME_NONNULL_END
