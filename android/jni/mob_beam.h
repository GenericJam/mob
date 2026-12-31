// mob_beam.h — Public API for mob's BEAM launcher and UI initialisation.
// Include this in your app's beam_jni.c stub.

#ifndef MOB_BEAM_H
#define MOB_BEAM_H

#include <jni.h>
#include <stddef.h> // size_t  — ditto
#include <stdint.h> // uint8_t — for mob_deliver_vendor_usb_data

// Call from JNI_OnLoad (main thread).
// bridge_class: e.g. "com/myapp/MobBridge"
void mob_ui_cache_class(JNIEnv *env, const char *bridge_class);

// Send a tap event to the BEAM process registered for handle.
// Called from the app's Java_..._MobBridge_nativeSendTap JNI stub.
void mob_send_tap(int handle);

// Send a tap from a node that also declares on_press_in / on_press_out
// (MOB-380). Identity-tolerant: a handle from the previous render still
// resolves when its slot holds the same pid and tag (press_in usually
// re-renders before the lift). Called from Java_..._MobBridge_nativeSendPressTap.
void mob_send_press_tap(int handle);

// Send a {:dismiss, tag} event — the shape Mob.UI.sheet/2 documents for
// :on_dismiss, matching iOS. Called from the app's
// Java_..._MobBridge_nativeSendDismiss JNI stub.
void mob_send_dismiss(int handle);

// Send a {:change, tag, value} event.  Called from the app's
// Java_..._MobBridge_nativeSendChange* JNI stubs.
void mob_send_change_str(int handle, const char *utf8);
void mob_send_change_bool(int handle, int bool_val); // 0 = false, 1 = true
void mob_send_change_float(int handle, double value);

// Send {:focus, tag}, {:blur, tag}, {:submit, tag} events.
void mob_send_focus(int handle);
void mob_send_blur(int handle);
void mob_send_submit(int handle);

// Send {:select, tag} for pickers, menus, segmented controls.
void mob_send_select(int handle);

// Send {:compose, tag, %{text, phase}} for IME composition events on text
// fields. phase is "began" | "updating" | "committed" | "cancelled". Apps
// that observe this can implement commit-only behaviour for CJK input
// (ignore on_change while composing, replace text on :committed).
void mob_send_compose(int handle, const char *text, const char *phase);

// ── Gesture senders (Batch 4) ────────────────────────────────────────────
// Called from beam_jni.c JNI stubs when Compose's gesture detector fires.
// Per-widget opt-in — only nodes with the corresponding registered handle emit.
void mob_send_long_press(int handle);
void mob_send_double_tap(int handle);
void mob_send_swipe_left(int handle);
void mob_send_swipe_right(int handle);
void mob_send_swipe_up(int handle);
void mob_send_swipe_down(int handle);
// Direction-aware: emits {:swipe, tag, direction_atom} where direction is
// "left" | "right" | "up" | "down".
void mob_send_swipe_with_direction(int handle, const char *direction);
// on_press_in / on_press_out (MOB-380). Begin resolves both handles at
// touch-down (-1 for one the node doesn't declare), snapshots press_out's
// routing, then sends {:press_in, tag}; returns the token for mob_press_end, or
// -1 when there is no press_out to deliver. End sends {:press_out, tag} once.
int mob_press_begin(int in_handle, int out_handle);
void mob_press_end(int token);
// on_touch (MOB-518). Down resolves the node's handle, copies its routing,
// sends {:touch, tag, %{phase: :down, ...}} and returns a token (-1: nothing
// sent). Move and End send from that copy; End sends :up (cancelled 0) or
// :cancel and retires the token. Positions and sizes are dp, ts is ms.
// move_throttle_ms < 0 turns moves off for that pointer.
int mob_touch_down(int handle, int64_t pointer_id, double x, double y, double w, double h,
                   int64_t ts, int move_throttle_ms, double move_delta);
void mob_touch_move(int token, double x, double y, double w, double h, int64_t ts);
void mob_touch_end(int token, int cancelled, double x, double y, double w, double h, int64_t ts);

// ── Batch 5 Tier 1: high-frequency scroll/drag/pinch/rotate/pointer ─────
// Throttling and delta-thresholding are applied native-side BEFORE these
// fire — by the time they're called, the BEAM crossing is justified.
// Defaults (when no explicit config): scroll 33ms/1px, drag 16ms/1px,
// pinch 16ms/0.01, rotate 16ms/1°, pointer_move 33ms/4px.
void mob_set_throttle_config(int handle, int throttle_ms, int debounce_ms, double delta_threshold,
                             int leading, int trailing);
// Phase is "began" | "dragging" | "decelerating" | "ended"
void mob_send_scroll(int handle, double x, double y, double dx, double dy, double vx, double vy,
                     const char *phase);
void mob_send_drag(int handle, double x, double y, double dx, double dy, const char *phase);
void mob_send_pinch(int handle, double scale, double velocity, const char *phase);
void mob_send_rotate(int handle, double degrees, double velocity, const char *phase);
void mob_send_pointer_move(int handle, double x, double y);

// ── Batch 5 Tier 2: semantic single-fire scroll events ──
void mob_send_scroll_began(int handle);
void mob_send_scroll_ended(int handle);
void mob_send_scroll_settled(int handle);
void mob_send_top_reached(int handle);
void mob_send_scrolled_past(int handle);

// Signal a system back gesture to the BEAM screen process.
// The BEAM pops the nav stack or calls exit_app if at root.
void mob_handle_back(void);

// Apps generated by mob_new 0.6.36+ start and attach through
// io.mob.plugin.MobRuntime (generated by mob_dev 0.7.47+), whose JNI entry
// points mob exports itself (MOB-638); these are what it calls, and what
// older templates' beam_jni.c calls directly.

// Process-wide setup from any Context: stdio to logcat, the application
// context (g_app_context), MOB_RELEASE, the app's paths. Once per process.
void mob_init_runtime(JNIEnv *env, jobject context);

// Attach an activity: mob_init_runtime if nothing ran it yet, then the
// activity. On every activity create. Older templates: from nativeSetActivity.
void mob_init_bridge(JNIEnv *env, jobject activity);

// Start the BEAM on the calling thread; it never returns while the BEAM runs.
// Only the first call in a process starts it, later ones return at once.
// app_module: Erlang module name, e.g. "mob_demo". Older templates: from
// nativeStartBeam.
void mob_start_beam(const char *app_module);

// Update the startup status shown on screen while BEAM is initialising.
// mob_set_startup_error stalls the screen with an error message (does not crash).
// Both are safe to call from any thread; no-op if MobBridge lacks the method.
void mob_set_startup_phase(const char *phase);
void mob_set_startup_error(const char *error);

// Global JVM pointer and activity — defined in the app's beam_jni.c.
// g_activity is null until an activity attaches; g_app_context (mob) is set
// by mob_init_runtime, with or without one.
extern JavaVM *g_jvm;
extern jobject g_activity;
extern jobject g_app_context;

// ── Device capability delivery functions ─────────────────────────────────
// Called from beam_jni.c JNI stubs when Kotlin delivers async results.
// pid is an ErlNifPid passed as jlong through Kotlin.

void mob_deliver_atom2(jlong pid, const char *a1, const char *a2);
void mob_deliver_atom3(jlong pid, const char *a1, const char *a2, const char *a3);
void mob_deliver_motion(jlong pid, double ax, double ay, double az, double gx, double gy, double gz,
                        long long ts);
void mob_deliver_motion_mag(jlong pid, double ax, double ay, double az, double gx, double gy,
                            double gz, double mx, double my, double mz, double heading,
                            long long ts);
void mob_deliver_file_result(jlong pid, const char *event, const char *sub, const char *json_items);
void mob_deliver_camera_frame(jlong pid, const unsigned char *bytes, size_t nbytes, int width,
                              int height, const char *format, jlong timestamp_ms, jlong dropped);
void mob_deliver_push_token(jlong pid, const char *token);
// Hand mob a notification as the Mob.Notification JSON envelope
// ({"id","title","body","source","presentation","action","data"}; a missing
// "presentation" means "tap"). The BEAM delivers {:notification, map} to `pid`
// (MobNotifyHub.notifyPid; 0 = none) while it lives, else to the screen showing.
// Safe before the BEAM is up: the envelope is kept until the router starts.
// mob_set_launch_notification is the legacy entry of app-owned MainActivity
// code: it only stores, and only while the router is not running (a cold
// launch), dropping replays once the app runs; NULL clears any stored, not yet
// delivered notifications.
void mob_deliver_notification(jlong pid, const char *json);
void mob_set_launch_notification(const char *json);
// Hand mob a URL the app was opened with (Mob.Link): MainActivity's ACTION_VIEW
// intent data, from onCreate and onNewIntent, via MobBridge.nativeDeliverLink.
// Delivered as {:link, %{url: url, source: ...}} to the process registered with
// Mob.Link.register/1, else to the screen showing. Safe before the BEAM is up:
// the link that launched the app is kept until the root screen has mounted, and
// delivered once. mob copies the string.
void mob_deliver_link(const char *url);
// Store a document ("open with") item JSON ({path,name,mime,size}) handed to us
// by MainActivity from an ACTION_VIEW / ACTION_SEND intent. Consumed via
// Mob.Files.take_opened_document/0.
void mob_set_opened_document(const char *json);

// Deliver WebView events from Java/Kotlin to the registered owner pid.
// `mob_deliver_webview_message` for postMessage payloads from JS,
// `mob_deliver_webview_blocked` for navigation attempts to disallowed URLs.
void mob_deliver_webview_message(jlong pid, const char *json);
void mob_deliver_webview_blocked(jlong pid, const char *url);

// Deliver vendor_usb (Mob.VendorUsb / USB host) events. Each builds a
// 5-tuple {:peripheral, :vendor_usb, tag, session, payload} and posts
// it to pid. devices/permission/opened carry a JSON binary, decoded
// Elixir-side by Mob.VendorUsb.normalize_message/1. session=-1 → :nil
// atom; session>=0 → integer.
void mob_deliver_vendor_usb_devices(jlong pid, const char *json_array);
void mob_deliver_vendor_usb_permission(jlong pid, int granted, const char *device_json);
void mob_deliver_vendor_usb_opened(jlong pid, int session, const char *device_json);
void mob_deliver_vendor_usb_data(jlong pid, int session, const uint8_t *bytes, size_t nbytes);
void mob_deliver_vendor_usb_write_complete(jlong pid, int session, int bytes_written);
void mob_deliver_vendor_usb_control_complete(jlong pid, int session, const uint8_t *bytes,
                                             size_t nbytes);
void mob_deliver_vendor_usb_event(jlong pid, int session,
                                  const char *tag,     // "closed" | "disconnected" | "error"
                                  const char *reason); // atom-safe ASCII or NULL

// Deliver {:alert, action_atom} to the registered :mob_screen process.
// Called from beam_jni.c when a dialog shown with the legacy alert_show /
// action_sheet_show is answered.
void mob_deliver_alert_action(const char *action);

// Deliver {:mob_alert, id, action_atom} (MOB-610) to `owner`, the screen an
// alert shown with alert_open / action_sheet_open belongs to, or to
// :mob_screen when it is 0. Called from beam_jni.c when the alert completes;
// `id` is Mob.Alert's id for it, and a NULL action is the atom nil.
void mob_deliver_alert_answer(jlong owner, jlong id, const char *action);

// Deliver {:component_event, event, payload_json} to a native view component process.
// Called from beam_jni.c when Kotlin fires a component event via the send callback.
void mob_send_component_event(int handle, const char *event, const char *payload_json);

// Deliver {:mob_device, :color_scheme_changed, :light | :dark} to the
// dispatcher pid registered via Mob.Device. Called from beam_jni.c's
// nativeNotifyColorScheme when MainActivity sees a uiMode flip.
// `scheme` must be "light" or "dark".
void mob_send_color_scheme_changed(const char *scheme);

// Deliver {:mob_device, event} and {:mob_device_android, event} (the Mob.Device
// :app category, same atoms as iOS) to the dispatcher pid registered via
// Mob.Device. Called from beam_jni.c's nativeNotifyAppLifecycle, driven by
// MainActivity's onStart/onResume/onPause/onStop/onDestroy. `event` is one of
// "will_resign_active" | "did_become_active" | "did_enter_background" |
// "will_enter_foreground" | "will_terminate"; anything else is ignored.
// Also drives Mob.Device.foreground?/0 (true from did_become_active until
// will_resign_active).
void mob_send_app_lifecycle(const char *event);

// Deliver {:mob_device, :connectivity_changed,
//          %{online, transport, expensive, validated, constrained}}
// to the dispatcher pid registered via Mob.Device. Called from beam_jni.c's
// nativeNotifyConnectivity when the ConnectivityManager.NetworkCallback fires.
// `online`/`expensive`/`validated` are 0/1; `transport` is
// "wifi" | "cellular" | "wired" | "other" | "none".
void mob_send_connectivity_changed(int online, const char *transport, int expensive, int validated);

// The window's fold (MOB-635), from MobFold.kt's Jetpack WindowManager
// WindowLayoutInfo, through beam_jni.c's nativeNotifyWindowLayout. `folds`
// holds six ints per FoldingFeature: its bounds in window pixels (left, top,
// right, bottom), isSeparating (0/1) and state == HALF_OPENED (0/1);
// `int_count` is the array's length. `density` is pixels per dp.
// `fills_display` is 1 when the window covers the whole default display.
// Updates reserved_regions/0 and hinge/0, sends {mob_reserved_regions,
// Regions} to the :mob_screen router when the regions change, and offers a
// changed hinge reading to subscribed screens. Safe before the BEAM is up.
void mob_notify_window_layout(const int32_t *folds, int int_count, double density,
                              int fills_display);

// mob_notify_window_layout with the window's size in pixels (MOB-636), which
// MobFold.kt passes from mob_new 0.6.35: each division is clipped to the
// window, and a fold line on or outside its edge (one side of split screen)
// is no region at all. Without it (the call above) the window's size is
// unknown: bands are clipped only at its top and left edges.
void mob_notify_window_layout_sized(const int32_t *folds, int int_count, double density,
                                    int fills_display, int window_w, int window_h);

// The window's active division (MOB-636): the first active `:division` of
// reserved_regions/0, its frame window-relative in dp with its margins
// included, written to `out` as x, y, width, height. Returns 1 when there is
// one, 0 while none is active (the fold flat, no fold, or nothing reported).
// MobFold.kt reads it after each mob_notify_window_layout_sized so the Compose
// renderer keeps the screen root and <Arrangement> clear of the same band
// screens see. Safe before the BEAM is up.
int mob_active_division(double out[4]);

// The hinge-angle sensor's reading in degrees (MOB-635), from MobFold.kt
// through beam_jni.c's nativeNotifyHingeAngle, or NaN when MobFold.kt stops
// listening (the activity stopped): the angle is unknown until the next
// reading. Never called on a device without the sensor, which then has no
// hinge reading.
void mob_notify_hinge_angle(double degrees);

// mob_beam.h additions for Mob.Bt
//
// Append these to the existing mob_beam.h, after the
// mob_deliver_vendor_usb_* block. Order matches the
// `pub export fn mob_deliver_bt_*` definitions in mob_nif.zig.
//
// All BT deliveries take a jlong pid (ErlNifPid round-tripped through
// Kotlin) and post a 4-tuple `{:bt|:bt_hfp|:bt_spp|:bt_hid, tag, session_or_nil, payload}`
// to that pid. Payload shape varies by event; see mob_nif.zig for details.

// ── Discovery (no-payload 2-tuples) ──────────────────────────────────────
void mob_deliver_bt_discovery_started(jlong pid);
void mob_deliver_bt_discovery_finished(jlong pid);
void mob_deliver_bt_discovery_cancelled(jlong pid);

// ── Discovery / pairing events (3-tuples, no session) ────────────────────
void mob_deliver_bt_discovered(jlong pid, const char *address, const char *name, int bonded);
void mob_deliver_bt_paired(jlong pid, const char *address, const char *name, int bonded);
void mob_deliver_bt_pair_failed(jlong pid, const char *address, const char *reason);
void mob_deliver_bt_unpaired(jlong pid, const char *address);
void mob_deliver_bt_error(jlong pid, const char *reason);

// ── Legacy JSON paired-devices envelope (compat with older mob_new templates) ──
void mob_deliver_bt_paired_devices(jlong pid, const char *json);

// ── Paired-list streaming (begin / entry / finish) ──────────────────────
// Kotlin invokes begin, then 0..N entry calls, then finish. The finish
// call emits a single `{:bt, :paired_list, list}` to the originating pid.
void mob_deliver_bt_paired_list_begin(jlong pid);
void mob_deliver_bt_paired_list_entry(jlong pid, const char *address, const char *name, int bonded);
void mob_deliver_bt_paired_list_finish(jlong pid);

// ── HFP profile (8 deliveries) ──────────────────────────────────────────
void mob_deliver_bt_hfp_connecting(jlong pid, int session, const char *address);
void mob_deliver_bt_hfp_connected(jlong pid, int session, const char *address, const char *name);
void mob_deliver_bt_hfp_connect_failed(jlong pid, const char *address, const char *reason);
void mob_deliver_bt_hfp_disconnected(jlong pid, int session, const char *reason_atom);
void mob_deliver_bt_hfp_vendor_subscribed(jlong pid, int session);
void mob_deliver_bt_hfp_vendor_at(jlong pid, int session, const char *cmd, int cmd_type,
                                  const char *args, const char *address);
void mob_deliver_bt_hfp_sco_started(jlong pid, int session, const char *address);
void mob_deliver_bt_hfp_sco_stopped(jlong pid, int session);
void mob_deliver_bt_hfp_sco_audio(jlong pid, int session, const char *pcm, size_t len);
void mob_deliver_bt_hfp_error(jlong pid, int session, const char *reason);

// ── SPP profile (6 deliveries) ──────────────────────────────────────────
void mob_deliver_bt_spp_connected(jlong pid, int session, const char *address, const char *name);
void mob_deliver_bt_spp_connect_failed(jlong pid, const char *address, const char *reason);
void mob_deliver_bt_spp_disconnected(jlong pid, int session, const char *reason_atom);
void mob_deliver_bt_spp_data(jlong pid, int session, const char *bytes, size_t len);
void mob_deliver_bt_spp_written(jlong pid, int session, int size);
void mob_deliver_bt_spp_error(jlong pid, int session, const char *reason);

// ── HID profile (5 deliveries) ──────────────────────────────────────────
void mob_deliver_bt_hid_connected(jlong pid, int session, const char *address);
void mob_deliver_bt_hid_connect_failed(jlong pid, const char *address, const char *reason);
void mob_deliver_bt_hid_disconnected(jlong pid, int session, const char *reason_atom);
void mob_deliver_bt_hid_input(jlong pid, int session, int type, int code, int value);
void mob_deliver_bt_hid_raw_report(jlong pid, int session, const char *bytes, size_t len);

#endif // MOB_BEAM_H
