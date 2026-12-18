// MobDemo-Bridging-Header.h — Exposes Mob ObjC types to Swift.
// Passed to swiftc via -import-objc-header.

#import <stdint.h>

#import "MobNode.h"

// Called from MobHostingController to signal a back gesture to the BEAM, with
// the window scene id it happened in (NULL before the controller knows it).
// Implemented in mob_nif.m; sends {:mob, :back} to that window's router.
void mob_handle_back(const char *scene_id);

// Registers window scene `scene` with mob (MOB-245) and returns the
// MobViewModel its root view shows: the shared one for the default scene, one
// of its own for every further window. Main thread. Idempotent; implemented in
// mob_nif.m.
NSObject *mob_scene_attach(UIWindowScene *scene);

// Called from MobRootView.swift WebView delegate when JS sends a message or a
// URL is blocked, with the window scene id the WebView's tree was built for
// (NULL before scenes). Implemented in mob_nif.m; sends the tuple to that
// window's router.
void mob_deliver_webview_message(const char *scene_id, const char *json_utf8);
void mob_deliver_webview_blocked(const char *scene_id, const char *url_utf8);

// Called from MobRootView.swift as a WebView is created or updated: registers
// it (held weakly) with whether its screen is shown or parked, so the webview
// NIFs find the one shown in a given window. Main thread. Implemented in
// mob_nif.m.
void mob_webview_attach(WKWebView *webview, BOOL shown);

// Called from MobNativeViewRegistry.send closure when a native view fires an event.
// Implemented in mob_nif.m; looks up the component pid by handle and delivers
// {:component_event, event, payload_json} to it.
void mob_send_component_event(int handle, const char *event, const char *payload_json);

// Called from MobRootView.swift's .onChange(of: colorScheme) modifier when
// the OS appearance toggles (light/dark). Dispatches to Mob.Device subscribers.
// `scheme` is "light" or "dark".
void mob_notify_color_scheme(const char *scheme);

// Called from MobRootView.swift when its horizontal/vertical size class pair
// first appears and whenever it changes (rotation, Split View, Slide Over,
// Stage Manager), and from MobHostingController with the unchanged pair
// whenever the window's safe area changes (MOB-629); the BEAM re-reads the
// insets on a repeated pair. Each is "compact" or "regular"; `scene_id` is
// the root view's window scene (NULL before it knows). Sends
// {:mob_size_class, H, V} to that window's router. Implemented in mob_nif.m.
void mob_notify_size_class(const char *scene_id, const char *horizontal, const char *vertical);

// Called from MobHostingController when a layout pass finds the window's
// reserved regions (MOB-202) changed, and when it first reads them. `regions`
// holds one NSDictionary per region: kind ("division" | "occlusion"), frame
// (NSValue CGRect, window points), margins (NSValue UIEdgeInsets) and active
// (NSNumber BOOL). `scene_id` is the controller's window scene (NULL before it
// knows). Sends {:mob_reserved_regions, Regions} to that window's router.
// Implemented in mob_nif.m.
void mob_notify_reserved_regions(const char *scene_id, NSArray *regions);

// iPhone Duo's hinge (MOB-243) as MobHostingController hands it to mob_nif.m.
// None means the window has no hinge (UIKit's nil `hinge`). UIKit's `unknown`
// status has no case here: MobHostingController drops such a reading.
typedef NS_ENUM(NSInteger, MobHingeStatus) {
    MobHingeStatusNone = 0,
    MobHingeStatusClosed = 1,
    MobHingeStatusPartiallyOpen = 2,
    MobHingeStatusFullyOpen = 3,
};

// Called from MobHostingController's UIHingeInteraction handler with every
// reading UIKit delivers for window scene `scene`, `angle` in radians. Caches
// it as the window's current reading (hinge/0,1) and offers it to each screen
// subscribed to that window through its throttle (ios/mob_hinge_gate.h).
// Main thread. Implemented in mob_nif.m.
void mob_notify_hinge(UIWindowScene *scene, MobHingeStatus status, double angle);

// Called from MobFrameTracker (SwiftUI) as a tagged element lays out, recording
// its on-screen frame (logical points) keyed by the element's :id. Read back via
// the element_frames NIF so an agent can locate/drive elements without a
// screenshot. Implemented in mob_nif.m.
//
// `generation` is the value mob_frame_generation() returned when the caller
// appeared; writes stamped with a superseded generation are refused, so a
// screen animating out of a nav transition stops reporting itself. Pass 0 if
// it hasn't been captured yet and the write will be accepted.
//
// Returns a monotonic write sequence number the caller keeps so it can pair
// this write with mob_unregister_frame below; 0 means the write was rejected
// (unknown id, a superseded generation, or an id absent from the tree BEAM
// most recently sent).
uint64_t mob_register_frame(const char *id, uint64_t generation, double x, double y, double w,
                            double h);

// Current frame generation — bumped on every identity-destroying navigation.
// MobFrameTracker captures this on appear and stamps its writes with it.
uint64_t mob_frame_generation(void);

// Called from MobFrameTracker's .onDisappear when a tracked element stops being
// laid out — a lazy-list row scrolled out of range, an inactive tab's subtree —
// while its :id is still present in the BEAM tree, so nif_set_root's purge
// never drops it. `seq` is the value the matching mob_register_frame returned:
// the entry is removed only if that write is still the current one, so an
// outgoing screen can't delete an entry an incoming screen just claimed under
// the same :id.
void mob_unregister_frame(const char *id, uint64_t seq);

// Called from MobFonts.swift's resolveFontFace to get the ordered fallback
// font names from the last Mob.Theme.set/1 (nif_set_theme in mob_nif.m
// stores it). Empty (never nil) when no theme has set font_fallback.
NSArray<NSString *> *mob_font_fallback(void);

// Native frame timing, read back through the native_stats NIF.
//
// mob_native_stats_enabled() is checked on the main thread on every set_root,
// so the disabled path must stay cheap: it is a single relaxed atomic load and
// nothing else. MobViewModel only arms its run loop observer when this returns
// non-zero.
//
// mob_record_native_frame() takes main-thread busy time in microseconds for one
// applied tree, together with the transition that produced it ("push", "pop",
// "reset" or "none") so navigation frames can be told apart from steady-state
// re-renders. Implemented in mob_nif.m.
int mob_native_stats_enabled(void);
void mob_record_native_frame(double apply_us, const char *transition);
