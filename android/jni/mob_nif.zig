//! mob_nif.zig — Mob Android NIF implementations (Zig).
//!
//! Phase 6b iter 3 of the build-system migration: incremental port of
//! mob_nif.c (~2570 lines, 79 NIFs) to Zig. The C file stays in the build
//! alongside this one — both contribute symbols to the final lib<app>.so.
//! mob_nif.c's static `ErlNifFunc nif_funcs[]` table references the Zig
//! exports here via `extern` declarations at the top of mob_nif.c.
//!
//! Sub-iter sequence:
//!   * iter 3a: 3 standalone NIFs — platform/0, log/1, log/2. No JNI, no
//!     shared state. Proved the cross-language linkage pattern.
//!   * iter 3b: test harness NIFs (ui_tree, ui_view_tree, screen_info,
//!     tap, tap_xy, type_text, delete_backward, key_press, clear_text,
//!     long_press_xy, swipe_xy, ax_action stubs, ui_debug) + the cached
//!     `Bridge` MobBridge method-ID struct + `get_jenv` (the thread-
//!     attach helper).
//!   * iter 3c (this iter): event senders (mob_send_* family — tap,
//!     change, focus/blur/submit/select/compose, gestures, throttled
//!     scroll/drag/pinch/rotate/pointer_move, scroll-began/ended/settled,
//!     back), tap + component handle registries with their mutexes,
//!     per-handle throttle state, and the 6 NIFs that touch these
//!     statics (nif_set_root, nif_register_tap, nif_clear_taps,
//!     nif_set_transition, nif_register_component, nif_deregister_component).
//!     The C-side `nif_load` calls `mob_nif_init_state` (exported here)
//!     to create the mutexes during BEAM init.
//!   * iter 3d (this iter): the finale. Remaining feature NIFs (color
//!     scheme, exit_app, safe_area, haptic, torch, clipboard, open_url,
//!     share_text, share_file, launch notification, request_permission,
//!     files_pick,
//!     audio ×5, motion ×2, scanner, notifications ×3, storage ×4,
//!     alert/action_sheet/toast, webview ×4, background ×2,
//!     Mob.Device ×7), the bridge bootstrap helpers
//!     (_mob_ui_cache_class_impl, _mob_bridge_init_activity,
//!     mob_set_startup_phase, mob_set_startup_error), all the
//!     deliver_* event dispatchers, and the NIF table itself with
//!     nif_load + the ERL_NIF_INIT entry point. mob_nif.c deleted.
//!
//! All exports use the C ABI so the C-side NIF table can reference them.

const std = @import("std");
const jni = @import("mob_zig.zig");
const erts = @import("mob_erts.zig");
const tap_handle_codec = @import("tap_handle_codec.zig");
const touch_throttle = @import("touch_throttle.zig");
const event_drops = @import("event_drops.zig");
const hinge_gate = @import("hinge_gate.zig");
const fold_mapping = @import("fold_mapping.zig");
const stored_queue = @import("mob_stored_queue.zig");
const battery = @import("mob_battery.zig");
const runtime_state = @import("runtime_state.zig");
const release = @import("mob_release.zig");

// ── Logging tag for NIFs that log to Android logcat ──────────────────────

const ELIXIR_TAG: [*:0]const u8 = "Elixir";

// ── NIF: platform/0 ──────────────────────────────────────────────────────
// Returns the atom :android. iOS has a parallel `nif_platform` in
// `ios/mob_nif.m` that returns :ios.

export fn nif_platform(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    _ = argv;
    return erts.atom(env, "android");
}

// ── NIF: log/1 ───────────────────────────────────────────────────────────
// Accept either a binary or an Erlang charlist; emit under tag "Elixir"
// at ANDROID_LOG_INFO. Truncates at 4 KB (matches the C version's local
// buffer size).

export fn nif_log(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    var buf: [4096]u8 = @splat(0);
    if (!fillBufferFromTerm(env, argv[0], &buf)) {
        return erts.badarg(env);
    }
    const cstr: [*:0]const u8 = @ptrCast(&buf);
    _ = jni.__android_log_print(jni.ANDROID_LOG_INFO, ELIXIR_TAG, "%s", cstr);
    return erts.ok(env);
}

// ── NIF: log/2 ───────────────────────────────────────────────────────────
// argv[0] is a level atom (:debug | :info | :warning | :error); argv[1] is
// the message (binary or charlist). Unknown atom → INFO.

export fn nif_log2(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    var buf: [4096]u8 = @splat(0);
    const priority = atomToAndroidPriority(env, argv[0]);
    if (!fillBufferFromTerm(env, argv[1], &buf)) {
        return erts.badarg(env);
    }
    const cstr: [*:0]const u8 = @ptrCast(&buf);
    _ = jni.__android_log_print(priority, ELIXIR_TAG, "%s", cstr);
    return erts.ok(env);
}

// ── NIF: resolve_ipv4/1 ──────────────────────────────────────────────────
//
// In-process IPv4 DNS via Bionic's getaddrinfo. Exists because BEAM's
// default DNS path — forking `inet_gethost` (a port program) — returns
// `:nxdomain` on physical Android devices we've tested, even though the
// app's own HTTP stack resolves the same hostnames fine. Suspected cause:
// Bionic's netd-routed resolver doesn't carry across to execve'd children
// of the app process the way it does to in-process calls. The emulator
// happens not to hit this, which is why it wasn't caught earlier.
//
// This NIF runs getaddrinfo in-process (same address space, same uid as
// the app), so it follows whatever DNS path the JVM and the app's libraries
// use. Mirrors iOS's `nif_resolve_ipv4` in `ios/mob_nif.m` and uses the
// same atom/error vocabulary so `Mob.DNS.resolve/1` is platform-agnostic.
//
// Dirty-scheduled because getaddrinfo can block on the resolver for the
// full timeout (seconds). Keep it off the regular schedulers.
//
// Returns:
//   {:ok, {a, b, c, d}}
//   {:error, :badarg}        — host arg wasn't a string/charlist
//   {:error, :nxdomain}      — no such hostname
//   {:error, :timeout}       — TRY_AGAIN
//   {:error, :no_address}    — got a result but no IPv4 in the chain
//   {:error, {:gai, code}}   — anything else; raw EAI_* int
export fn nif_resolve_ipv4(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    var host: [256]u8 = undefined;
    const got = erts.enif_get_string(env, argv[0], &host, host.len, erts.ERL_NIF_LATIN1);
    if (got <= 0) return erts.errorTuple(env, erts.atom(env, "badarg"));

    const hints: jni.AddrInfo = .{
        .ai_flags = 0,
        .ai_family = jni.AF_INET,
        .ai_socktype = jni.SOCK_STREAM,
        .ai_protocol = 0,
        .ai_addrlen = 0,
        .ai_canonname = null,
        .ai_addr = null,
        .ai_next = null,
    };

    var result: ?*jni.AddrInfo = null;
    const err = jni.getaddrinfo(@ptrCast(&host), null, &hints, &result);
    if (err != 0) {
        // `erts.atom` requires a comptime-known name, so each EAI_* maps to a
        // literal string in its own switch arm rather than a runtime-selected
        // pointer.
        return switch (err) {
            jni.EAI_NONAME, jni.EAI_NODATA => erts.errorTuple(env, erts.atom(env, "nxdomain")),
            jni.EAI_AGAIN => erts.errorTuple(env, erts.atom(env, "timeout")),
            else => blk: {
                // Surface raw EAI_* so callers can log/branch on it.
                const gai = erts.makeTuple(env, .{ erts.atom(env, "gai"), erts.enif_make_int(env, err) });
                break :blk erts.errorTuple(env, gai);
            },
        };
    }

    // Walk the chain for the first AF_INET sockaddr. getaddrinfo with
    // ai_family=AF_INET shouldn't return anything else, but be defensive.
    var ai: ?*jni.AddrInfo = result;
    var found: ?u32 = null;
    while (ai) |entry| : (ai = entry.ai_next) {
        if (entry.ai_family != jni.AF_INET) continue;
        const sin: *jni.SockAddrIn = @ptrCast(@alignCast(entry.ai_addr));
        // sin_addr is network byte order; bigToNative is the ntohl-equivalent
        // on little-endian Android.
        found = std.mem.bigToNative(u32, sin.sin_addr);
        break;
    }
    jni.freeaddrinfo(result);

    if (found) |addr| {
        const ip_tuple = erts.makeTuple(env, .{
            erts.enif_make_int(env, @intCast((addr >> 24) & 0xFF)),
            erts.enif_make_int(env, @intCast((addr >> 16) & 0xFF)),
            erts.enif_make_int(env, @intCast((addr >> 8) & 0xFF)),
            erts.enif_make_int(env, @intCast(addr & 0xFF)),
        });
        return erts.makeTuple(env, .{ erts.ok(env), ip_tuple });
    }
    return erts.errorTuple(env, erts.atom(env, "no_address"));
}

// ── Helpers ──────────────────────────────────────────────────────────────

/// Pull a binary or charlist into a NUL-terminated buffer. Returns false if
/// neither inspect_binary nor get_string succeeded.
fn fillBufferFromTerm(env: ?*erts.ErlNifEnv, term: erts.ERL_NIF_TERM, buf: *[4096]u8) bool {
    var bin: erts.ErlNifBinary = undefined;
    if (erts.enif_inspect_binary(env, term, &bin) != 0) {
        const len = @min(bin.size, buf.len - 1);
        @memcpy(buf[0..len], bin.data[0..len]);
        buf[len] = 0;
        return true;
    }
    return erts.enif_get_string(env, term, buf.ptr, @intCast(buf.len), erts.ERL_NIF_LATIN1) != 0;
}

/// Map :debug / :info / :warning / :error to the Android log priority.
/// Unknown atom → INFO (matches the C default).
fn atomToAndroidPriority(env: ?*erts.ErlNifEnv, level_atom: erts.ERL_NIF_TERM) c_int {
    var level: [16]u8 = @splat(0);
    if (erts.enif_get_atom(env, level_atom, &level, level.len, erts.ERL_NIF_LATIN1) == 0) {
        return jni.ANDROID_LOG_INFO;
    }
    const len = jni.zLen(&level);
    const view = level[0..len];
    if (std.mem.eql(u8, view, "debug")) return jni.ANDROID_LOG_DEBUG;
    if (std.mem.eql(u8, view, "warning")) return jni.ANDROID_LOG_WARN;
    if (std.mem.eql(u8, view, "error")) return jni.ANDROID_LOG_ERROR;
    return jni.ANDROID_LOG_INFO;
}

// ── Cached MobBridge method IDs (Phase 6b iter 3b) ───────────────────────
// Moved from mob_nif.c's `static struct { ... } Bridge;`. The C side now
// extern-declares a matching `struct BridgeMethods Bridge` so the senders
// and feature NIFs that haven't been ported yet can still read these
// fields. Field order matches the C struct exactly — drift here will
// silently mis-resolve method IDs at runtime.
//
// The set_startup_phase / set_startup_error pair is populated by mob_beam
// (during BEAM startup, before NIFs load); the rest are filled by
// nif_load on the BEAM-side load callback.

pub const BridgeMethods = extern struct {
    cls: jni.JClass = null,
    set_root: jni.JMethodID = null,
    set_theme: jni.JMethodID = null,
    move_to_back: jni.JMethodID = null,
    get_safe_area: jni.JMethodID = null,
    get_color_scheme: jni.JMethodID = null,
    haptic: jni.JMethodID = null,
    torch: jni.JMethodID = null,
    clipboard_put: jni.JMethodID = null,
    clipboard_get: jni.JMethodID = null,
    tts_speak: jni.JMethodID = null,
    tts_speak_for: jni.JMethodID = null,
    tts_stop: jni.JMethodID = null,
    tts_voices: jni.JMethodID = null,
    share_text: jni.JMethodID = null,
    share_file: jni.JMethodID = null,
    open_url: jni.JMethodID = null,
    open_settings: jni.JMethodID = null,
    request_permission: jni.JMethodID = null,
    alert_show: jni.JMethodID = null,
    action_sheet_show: jni.JMethodID = null,
    toast_show: jni.JMethodID = null,
    alert_open: jni.JMethodID = null,
    action_sheet_open: jni.JMethodID = null,
    alert_answer: jni.JMethodID = null,
    alert_dismiss: jni.JMethodID = null,
    webview_eval_js: jni.JMethodID = null,
    webview_post_message: jni.JMethodID = null,
    webview_can_go_back: jni.JMethodID = null,
    webview_go_back: jni.JMethodID = null,
    files_pick: jni.JMethodID = null,
    audio_start_recording: jni.JMethodID = null,
    audio_stop_recording: jni.JMethodID = null,
    audio_start_input_metering: jni.JMethodID = null,
    audio_input_level: jni.JMethodID = null,
    audio_stop_input_metering: jni.JMethodID = null,
    audio_play: jni.JMethodID = null,
    audio_play_at: jni.JMethodID = null,
    audio_stop_playback: jni.JMethodID = null,
    audio_set_volume: jni.JMethodID = null,
    // Output probes — optional (cacheOptional); a drifted MobBridge.kt that
    // predates them simply leaves these null and the NIFs return an error
    // atom instead of crashing nif_load.
    audio_output_status: jni.JMethodID = null,
    audio_output_level: jni.JMethodID = null,
    motion_start: jni.JMethodID = null,
    motion_stop: jni.JMethodID = null,
    take_launch_notification: jni.JMethodID = null,
    storage_dir: jni.JMethodID = null,
    storage_save_to_media_store: jni.JMethodID = null,
    storage_external_files_dir: jni.JMethodID = null,
    // Cached before nif_load (used during BEAM startup before NIFs are loaded)
    set_startup_phase: jni.JMethodID = null,
    set_startup_error: jni.JMethodID = null,
    // ── Test harness ──────────────────────────────────────────────────────
    ui_tree: jni.JMethodID = null,
    ui_view_tree: jni.JMethodID = null,
    screen_info: jni.JMethodID = null,
    tap_xy: jni.JMethodID = null,
    tap_by_label: jni.JMethodID = null,
    type_text: jni.JMethodID = null,
    delete_backward: jni.JMethodID = null,
    clear_text: jni.JMethodID = null,
    render_stats: jni.JMethodID = null,
    render_stats_enable: jni.JMethodID = null,
    long_press_xy: jni.JMethodID = null,
    swipe_xy: jni.JMethodID = null,
    // MOB-380 held press: pressDownXy(FFJ)I, pressMoveXy(FF)I, pressUpXy(FF)I.
    press_down_xy: jni.JMethodID = null,
    press_move_xy: jni.JMethodID = null,
    press_up_xy: jni.JMethodID = null,
    screenshot: jni.JMethodID = null,
    scroll_info: jni.JMethodID = null,
    scroll_to: jni.JMethodID = null,
    // MobBridge.orientationLock(Int) — calls activity.setRequestedOrientation.
    // Companion Kotlin method ships in the mob_new template (see PR notes).
    orientation_lock: jni.JMethodID = null,
    // MobBridge.keepAwake(Int) — toggles the window's FLAG_KEEP_SCREEN_ON.
    // Companion Kotlin method ships in the mob_new template.
    keep_awake: jni.JMethodID = null,
    element_frames: jni.JMethodID = null,
    // ── Mob.Peripheral.VendorUsb ─────────────────────────────────────────
    // Each takes a pid as jlong (so Kotlin can echo it back when calling
    // mob_deliver_vendor_usb_*) plus the operation's typed payload.
    vendor_usb_list_devices: jni.JMethodID = null,
    vendor_usb_request_permission: jni.JMethodID = null,
    vendor_usb_open: jni.JMethodID = null,
    vendor_usb_bulk_write: jni.JMethodID = null,
    vendor_usb_control_transfer: jni.JMethodID = null,
    vendor_usb_start_reading: jni.JMethodID = null,
    vendor_usb_stop_reading: jni.JMethodID = null,
    vendor_usb_close: jni.JMethodID = null,
    dismiss_keyboard: jni.JMethodID = null,
    // ── Mob.Bt (Bluetooth Classic) — extracted to the mob_bluetooth plugin ──
    // The bt method-id cache lives in the plugin NIF's own globals now.
};

/// Exported with C ABI so mob_nif.c (and beam_jni.c for the senders in
/// iter 3c) can extern-declare it and read/write the same memory.
pub export var Bridge: BridgeMethods = .{};

// ── Externs from mob_beam.zig (Phase 6b iter 2) ──────────────────────────
extern var g_jvm: ?*jni.JavaVM;
extern var g_activity: jni.JObject;
extern var g_app_context: jni.JObject;
extern fn mob_runtime_mark_ready() callconv(.c) void;

// ── get_jenv: attach the current thread if needed ────────────────────────
// Returns the env pointer; *attached is set to 1 iff this call had to
// attach (caller must DetachCurrentThread when done). Match the C
// signature byte-for-byte — `int *attached` in C → `*c_int` in Zig.
// Exported so the C-side senders + feature NIFs can call it.
//
// JNI_EDETACHED = -2 (from jni.h). When GetEnv returns it the calling
// thread is not yet attached; AttachCurrentThread takes care of that.
// Any other GetEnv return (JNI_OK = 0, JNI_EVERSION = -3) means "leave
// it alone" — attached stays 0 so we won't detach a thread we didn't
// attach (and detaching a Java-spawned thread aborts ART).
const JNI_EDETACHED: jni.JInt = -2;

pub export fn get_jenv(attached: *c_int) ?*jni.JNIEnv {
    attached.* = 0;
    const jvm = g_jvm orelse return null;
    var ptr: ?*anyopaque = null;
    const rc = jvm.*.GetEnv.?(jvm, &ptr, jni.JNI_VERSION_1_6);
    if (rc == JNI_EDETACHED) {
        var env: ?*jni.JNIEnv = null;
        if (jvm.*.AttachCurrentThread.?(jvm, &env, null) == jni.JNI_OK) {
            attached.* = 1;
            return env;
        }
        return null;
    }
    return @ptrCast(@alignCast(ptr));
}

/// Detach when get_jenv set *attached = 1. Convenience wrapper used by
/// every test harness NIF below — keeps the call-site idiom compact and
/// the comment-block "if attached → detach" rule local to one place.
inline fn detachIfAttached(attached: c_int) void {
    if (attached != 0) {
        if (g_jvm) |jvm| jni.detachCurrentThread(jvm);
    }
}

// ── Binary / string helpers ──────────────────────────────────────────────

/// Make an `ErlNifBinary` from a C-style {ptr, len} pair and wrap it as a
/// term. BEAM owns the allocated bytes after make_binary returns. Falls
/// back to `:nil` on allocation failure — the same sentinel this file's
/// call sites already use for "absent" (see the empty-label/value guards
/// above), so a caller that already tolerates `:nil` doesn't need a new
/// error shape.
fn cstrToBin(env: ?*erts.ErlNifEnv, src: [*]const u8, len: usize) erts.ERL_NIF_TERM {
    var bin: erts.ErlNifBinary = undefined;
    if (erts.enif_alloc_binary(len, &bin) == 0) {
        return erts.atom(env, "nil");
    }
    @memcpy(bin.data[0..len], src[0..len]);
    return erts.enif_make_binary(env, &bin);
}

/// jstring → binary term. Returns `:nil` if the jstring is null or the
/// UTF-8 view can't be obtained. Always releases the local ref + UTF
/// chars; caller doesn't need to clean up.
fn jstringToBin(env: ?*erts.ErlNifEnv, jenv: *jni.JNIEnv, js: jni.JString) erts.ERL_NIF_TERM {
    if (js == null) return erts.atom(env, "nil");
    const utf = jni.getStringUTFChars(jenv, js) orelse return erts.atom(env, "nil");
    const len = std.mem.span(utf).len;
    var bin: erts.ErlNifBinary = undefined;
    _ = erts.enif_alloc_binary(len, &bin);
    @memcpy(bin.data[0..len], utf[0..len]);
    jni.releaseStringUTFChars(jenv, js, utf);
    jni.deleteLocalRef(jenv, js);
    return erts.enif_make_binary(env, &bin);
}

/// Return `{:error, atom}` after detaching if needed. Centralised so the
/// test harness NIFs don't repeat the boilerplate.
inline fn errorAtom(env: ?*erts.ErlNifEnv, comptime reason: [:0]const u8) erts.ERL_NIF_TERM {
    return erts.errorTuple(env, erts.atom(env, reason));
}

/// `{:error, :not_loaded}` — the early-bail path for NIFs that need a
/// Bridge method that wasn't compiled into the app (e.g. older mob_dev
/// versions that pre-date a Kotlin-side helper).
inline fn notLoaded(env: ?*erts.ErlNifEnv) erts.ERL_NIF_TERM {
    return errorAtom(env, "not_loaded");
}

// ── Test harness NIFs (Phase 6b iter 3b) ─────────────────────────────────
// Drive the running app from a Mac-side IEx via Erlang distribution. They
// look up cached method IDs on `Bridge`, hop into the JVM via get_jenv,
// dispatch via Compose's gesture/test bridge on the Kotlin side, then
// either return an `:ok` atom or a structured error tuple. dp coordinates,
// matching iOS convention.

// nif_ui_tree/0 — returns [{type_atom, label_binary, value_binary, {x,y,w,h}}, ...]
//
// Calls MobBridge.uiTree() which returns a newline-separated string:
//   type|label|value|x|y|w|h\n...
// Parses that into a list of 4-tuples matching the iOS ui_tree format.
export fn nif_ui_tree(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    _ = argv;
    if (Bridge.ui_tree == null) return notLoaded(env);

    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "error");
    const jresult = jenv.*.CallStaticObjectMethod.?(jenv, Bridge.cls, Bridge.ui_tree);
    if (jresult == null) {
        detachIfAttached(attached);
        return erts.makeList(env, &.{});
    }

    const raw = jni.getStringUTFChars(jenv, jresult);
    var items_buf: [512]erts.ERL_NIF_TERM = undefined;
    var count: usize = 0;

    if (raw) |r| {
        const raw_slice = std.mem.span(r);
        var line_it = std.mem.splitScalar(u8, raw_slice, '\n');
        while (line_it.next()) |line| {
            if (count >= items_buf.len) break;
            if (line.len == 0 or line.len >= 512) continue;

            // Split on '|': type | label | value | x | y | w | h
            var fields: [7][]const u8 = undefined;
            var field_count: usize = 0;
            var field_it = std.mem.splitScalar(u8, line, '|');
            while (field_it.next()) |f| {
                if (field_count >= 7) {
                    field_count += 1; // overflow marker
                    break;
                }
                fields[field_count] = f;
                field_count += 1;
            }
            if (field_count != 7) continue;

            const x = std.fmt.parseFloat(f64, fields[3]) catch 0.0;
            const y = std.fmt.parseFloat(f64, fields[4]) catch 0.0;
            const w = std.fmt.parseFloat(f64, fields[5]) catch 0.0;
            const h = std.fmt.parseFloat(f64, fields[6]) catch 0.0;

            const frame = erts.makeTuple(env, .{
                erts.enif_make_double(env, x),
                erts.enif_make_double(env, y),
                erts.enif_make_double(env, w),
                erts.enif_make_double(env, h),
            });

            // Empty label/value → atom :nil, non-empty → binary.
            const label = if (fields[1].len == 0)
                erts.atom(env, "nil")
            else
                cstrToBin(env, fields[1].ptr, fields[1].len);
            const value = if (fields[2].len == 0)
                erts.atom(env, "nil")
            else
                cstrToBin(env, fields[2].ptr, fields[2].len);

            // The type field is small and unbounded in length theoretically;
            // copy it into a NUL-terminated buffer so enif_make_atom is safe.
            var type_buf: [64]u8 = @splat(0);
            const tlen = @min(fields[0].len, type_buf.len - 1);
            @memcpy(type_buf[0..tlen], fields[0][0..tlen]);
            const type_cstr: [*:0]const u8 = @ptrCast(&type_buf);

            items_buf[count] = erts.makeTuple(env, .{
                erts.enif_make_atom(env, type_cstr),
                label,
                value,
                frame,
            });
            count += 1;
        }
        jni.releaseStringUTFChars(jenv, jresult, r);
    }
    jni.deleteLocalRef(jenv, jresult);
    detachIfAttached(attached);

    return erts.makeList(env, items_buf[0..count]);
}

// nif_ui_view_tree/0 — returns nested-map UI tree from MobBridge.uiViewTree().
//
// Bridge contract: Kotlin returns a JSON string of the form
//   {"type":"root","label":null,"value":null,"frame":[0,0,W,H],
//    "bg_color":null,"text_color":null,"children":[...]}
// parsed by Mob.Test.tree/1 (jason decode is fast; no need for a C-side
// JSON tokenizer). Returns {:error, :not_loaded} when MobBridge.uiViewTree()
// isn't present (early-adopter apps without registry).
//
// bg_color/text_color are 0xAARRGGBB integers (guides/theming.md), matching
// what iOS build_view_node emits, so Mob.Test.view_tree/1 reads the same on
// both platforms, or null when the bridge does not know. The MobBridge.kt
// generated by mob_new 0.4.33+ implements uiViewTree() (MOB-157) and sends
// null for class, bg_color and text_color; older apps have no method, and
// view_tree returns {:error, :not_loaded}.
export fn nif_ui_view_tree(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    _ = argv;
    if (Bridge.ui_view_tree == null) return notLoaded(env);
    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "error");
    const jresult = jenv.*.CallStaticObjectMethod.?(jenv, Bridge.cls, Bridge.ui_view_tree);
    const result = jstringToBin(env, jenv, jresult);
    detachIfAttached(attached);
    return result;
}

// nif_screen_info/0 — returns %{width, height, scale, safe_area: %{...}}
//
// Width/height are in dp (already px-divided by density on the Kotlin
// side). scale is the density factor (1.0/1.5/2.0/2.625/3.0/...) — same
// role as UIScreen.scale on iOS.
//
// Bridge contract: MobBridge.screenInfo() returns float[6+] = [w, h,
// scale, safe_top, safe_bottom, safe_left, safe_right]. Falls back to
// safe_area-only info if screenInfo() isn't bound (older bridges).
export fn nif_screen_info(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    _ = argv;
    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "error");
    var vals: [7]f32 = @splat(0);
    if (Bridge.screen_info != null) {
        const arr = jenv.*.CallStaticObjectMethod.?(jenv, Bridge.cls, Bridge.screen_info);
        if (arr != null) {
            const got = jni.getArrayLength(jenv, arr);
            const take: jni.JInt = if (got > 7) 7 else got;
            jni.getFloatArrayRegion(jenv, arr, 0, take, &vals);
            jni.deleteLocalRef(jenv, arr);
        }
    }
    detachIfAttached(attached);

    const sa_keys = [_]erts.ERL_NIF_TERM{
        erts.atom(env, "top"),
        erts.atom(env, "bottom"),
        erts.atom(env, "left"),
        erts.atom(env, "right"),
    };
    const sa_vals = [_]erts.ERL_NIF_TERM{
        erts.enif_make_double(env, @floatCast(vals[3])),
        erts.enif_make_double(env, @floatCast(vals[4])),
        erts.enif_make_double(env, @floatCast(vals[5])),
        erts.enif_make_double(env, @floatCast(vals[6])),
    };
    const safe_area = erts.makeMap(env, &sa_keys, &sa_vals) orelse erts.atom(env, "error");

    const keys = [_]erts.ERL_NIF_TERM{
        erts.atom(env, "width"),
        erts.atom(env, "height"),
        erts.atom(env, "scale"),
        erts.atom(env, "safe_area"),
    };
    const vvals = [_]erts.ERL_NIF_TERM{
        erts.enif_make_double(env, @floatCast(vals[0])),
        erts.enif_make_double(env, @floatCast(vals[1])),
        erts.enif_make_double(env, @floatCast(vals[2])),
        safe_area,
    };
    return erts.makeMap(env, &keys, &vvals) orelse erts.atom(env, "error");
}

// ── In-process screenshot + scroll control (agent driving over dist) ─────────
//
// Mirrors the iOS NIFs. These delegate to MobBridge (PixelCopy for capture,
// Compose scroll state for scroll) so a remotely-connected agent gets pixels +
// deterministic scroll with no adb/xcrun. Bridge methods are optional: apps
// generated before these existed return {:error, :not_loaded}.

// Copy an id binary into a NUL-terminated buffer; returns the C string and an
// optional heap pointer the caller must free. Mirrors the nif_tap/type_text idiom.
const IdBuf = struct { cstr: [*:0]const u8, heap: ?*anyopaque };

fn idCString(bin: erts.ErlNifBinary, stack_buf: []u8) ?IdBuf {
    const use_heap = bin.size + 1 > stack_buf.len;
    const heap_buf: ?*anyopaque = if (use_heap) jni.malloc(bin.size + 1) else null;
    if (use_heap and heap_buf == null) return null;
    const buf_ptr: [*]u8 = if (use_heap) @ptrCast(heap_buf) else stack_buf.ptr;
    @memcpy(buf_ptr[0..bin.size], bin.data[0..bin.size]);
    buf_ptr[bin.size] = 0;
    return .{ .cstr = @ptrCast(buf_ptr), .heap = heap_buf };
}

// nif_screenshot/3 — capture the activity window; returns PNG/JPEG bytes.
export fn nif_screenshot(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    if (Bridge.screenshot == null) return notLoaded(env);

    var fmt: [8]u8 = @splat(0);
    if (erts.enif_get_atom(env, argv[0], &fmt, fmt.len, erts.ERL_NIF_LATIN1) == 0)
        return erts.badarg(env);
    var quality: c_int = 90;
    _ = erts.enif_get_int(env, argv[1], &quality);
    const scale = erts.getNumber(env, argv[2]) orelse 1.0;
    const fmt_cstr: [*:0]const u8 = @ptrCast(&fmt);

    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "error");
    defer detachIfAttached(attached);

    const jfmt = jni.newStringUTF(jenv, fmt_cstr);
    const jbytes = jenv.*.CallStaticObjectMethod.?(jenv, Bridge.cls, Bridge.screenshot, jfmt, @as(jni.JInt, @intCast(quality)), @as(f64, scale));
    jni.deleteLocalRef(jenv, jfmt);
    if (jbytes == null) return errorAtom(env, "no_window");

    const len = jni.getArrayLength(jenv, jbytes);
    var bin: erts.ErlNifBinary = undefined;
    _ = erts.enif_alloc_binary(@intCast(len), &bin);
    if (len > 0) jni.getByteArrayRegion(jenv, jbytes, 0, len, @ptrCast(bin.data));
    jni.deleteLocalRef(jenv, jbytes);
    return erts.enif_make_binary(env, &bin);
}

// nif_capabilities/0 — which probes this app can actually serve.
//
// On Android a capability is a per-APP fact, not a per-platform one: every
// harness NIF is registered, and each returns {:error, :not_loaded} when the
// matching MobBridge method is absent from the cache. MobBridge.kt is
// app-owned and generated once, so an app built against an older template
// silently lacks methods a newer one has — the same drift that makes a
// hardcoded support table wrong within a release or two. Reading the cache
// reports what THIS app can do.
export fn nif_capabilities(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    _ = argv;

    // Keys and values are parallel arrays: keep them in the same order, and
    // keep each value next to the NIF that actually serves that call.
    const keys = [_]erts.ERL_NIF_TERM{
        erts.atom(env, "view_tree"),       erts.atom(env, "ui_tree"),
        erts.atom(env, "screen_info"),     erts.atom(env, "tap_xy"),
        erts.atom(env, "tap_by_label"),    erts.atom(env, "long_press_xy"),
        erts.atom(env, "swipe_xy"),        erts.atom(env, "type_text"),
        erts.atom(env, "delete_backward"), erts.atom(env, "clear_text"),
        erts.atom(env, "ax_action"),       erts.atom(env, "element_frames"),
        erts.atom(env, "scroll_info"),     erts.atom(env, "scroll_to"),
        erts.atom(env, "sample_region"),   erts.atom(env, "screenshot"),
        erts.atom(env, "native_stats"),    erts.atom(env, "press_down_xy"),
        erts.atom(env, "press_move_xy"),   erts.atom(env, "press_up_xy"),
        erts.atom(env, "alert_answer"),
    };
    const vals = [_]erts.ERL_NIF_TERM{
        boolAtom(env, Bridge.ui_view_tree != null),
        boolAtom(env, Bridge.ui_tree != null),
        boolAtom(env, Bridge.screen_info != null),
        boolAtom(env, Bridge.tap_xy != null),
        boolAtom(env, Bridge.tap_by_label != null),
        boolAtom(env, Bridge.long_press_xy != null),
        boolAtom(env, Bridge.swipe_xy != null),
        boolAtom(env, Bridge.type_text != null),
        boolAtom(env, Bridge.delete_backward != null),
        boolAtom(env, Bridge.clear_text != null),
        // No accessibility-action bridge exists: nif_ax_action returns
        // :not_supported_on_android unconditionally.
        boolAtom(env, false),
        boolAtom(env, Bridge.element_frames != null),
        boolAtom(env, Bridge.scroll_info != null),
        boolAtom(env, Bridge.scroll_to != null),
        // Android has NO sample_region NIF — not a missing bridge method, an
        // absent implementation. `sample_color/2` fails with a stub raise on
        // this platform. Reporting it from Bridge.screenshot (the crop is
        // served that way on iOS) claimed a capability that does not exist,
        // which is worse than not reporting it at all: an agent commits to
        // pixel verification and finds out mid-run.
        // See decisions/2026-08-10-sample-region-crops-natively-and-stays-debug-only.md
        boolAtom(env, false),
        boolAtom(env, Bridge.screenshot != null),
        // Both halves come from the same generated bridge, so one flag answers
        // for the pair; renderStatsEnable without renderStats would be an app
        // that half-applied a template update.
        boolAtom(env, Bridge.render_stats != null),
        boolAtom(env, Bridge.press_down_xy != null),
        boolAtom(env, Bridge.press_move_xy != null),
        boolAtom(env, Bridge.press_up_xy != null),
        boolAtom(env, Bridge.alert_answer != null),
    };
    return erts.makeMap(env, &keys, &vals) orelse erts.atom(env, "error");
}

inline fn boolAtom(env: ?*erts.ErlNifEnv, on: bool) erts.ERL_NIF_TERM {
    // Branch before the call: `erts.atom` takes the name as a comptime
    // parameter, so selecting the string with a runtime `if` inside the
    // argument does not compile.
    return if (on) erts.atom(env, "true") else erts.atom(env, "false");
}

// nif_scroll_info/1 — read a scroll view's offset/extent (JSON string by :id).
export fn nif_scroll_info(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    if (Bridge.scroll_info == null) return notLoaded(env);
    var bin: erts.ErlNifBinary = undefined;
    if (erts.enif_inspect_binary(env, argv[0], &bin) == 0) return erts.badarg(env);

    var stack_buf: [256]u8 = undefined;
    const id = idCString(bin, &stack_buf) orelse return erts.atom(env, "error");
    defer if (id.heap) |h| jni.free(h);

    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "error");
    defer detachIfAttached(attached);

    const jid = jni.newStringUTF(jenv, id.cstr);
    const jresult = jenv.*.CallStaticObjectMethod.?(jenv, Bridge.cls, Bridge.scroll_info, jid);
    jni.deleteLocalRef(jenv, jid);
    if (jresult == null) return errorAtom(env, "scroll_view_not_found");
    return jstringToBin(env, jenv, jresult); // releases jresult
}

// nif_scroll_to/3 — scroll a view (by :id) to absolute (x, y).
export fn nif_scroll_to(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    if (Bridge.scroll_to == null) return notLoaded(env);
    var bin: erts.ErlNifBinary = undefined;
    if (erts.enif_inspect_binary(env, argv[0], &bin) == 0) return erts.badarg(env);
    const x = erts.getNumber(env, argv[1]) orelse return erts.badarg(env);
    const y = erts.getNumber(env, argv[2]) orelse return erts.badarg(env);

    var stack_buf: [256]u8 = undefined;
    const id = idCString(bin, &stack_buf) orelse return erts.atom(env, "error");
    defer if (id.heap) |h| jni.free(h);

    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "error");
    defer detachIfAttached(attached);

    const jid = jni.newStringUTF(jenv, id.cstr);
    const ok = jenv.*.CallStaticBooleanMethod.?(jenv, Bridge.cls, Bridge.scroll_to, jid, @as(f64, x), @as(f64, y));
    jni.deleteLocalRef(jenv, jid);
    return if (ok != 0) erts.ok(env) else errorAtom(env, "scroll_view_not_found");
}

// nif_element_frames/0 — JSON {id:[x,y,w,h],...} of tagged element frames (dp).
export fn nif_element_frames(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    _ = argv;
    if (Bridge.element_frames == null) return notLoaded(env);
    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "error");
    const jresult = jenv.*.CallStaticObjectMethod.?(jenv, Bridge.cls, Bridge.element_frames);
    const result = jstringToBin(env, jenv, jresult);
    detachIfAttached(attached);
    return result;
}

// nif_ax_action/2 + nif_ax_action_at_xy/3 — Android stubs.
//
// Both are iOS-only today. Compose semantics walker (the proper Android
// implementation) is queued under WireTap (see future_developments.md).
// Return a clear error so callers get `{:error, :not_supported_on_android}`
// instead of an `:undef` crash.

export fn nif_ax_action(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    _ = argv;
    return errorAtom(env, "not_supported_on_android");
}

export fn nif_ax_action_at_xy(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    _ = argv;
    return errorAtom(env, "not_supported_on_android");
}

// nif_ui_debug/0 — returns raw uiTree string as a binary (for debugging).
export fn nif_ui_debug(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    _ = argv;
    if (Bridge.ui_tree == null) return notLoaded(env);
    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "error");
    const jresult = jenv.*.CallStaticObjectMethod.?(jenv, Bridge.cls, Bridge.ui_tree);
    const result = jstringToBin(env, jenv, jresult);
    detachIfAttached(attached);
    return result;
}

// nif_tap/1 — tap by accessibility label binary.
export fn nif_tap(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    if (Bridge.tap_by_label == null) return notLoaded(env);
    var bin: erts.ErlNifBinary = undefined;
    if (erts.enif_inspect_binary(env, argv[0], &bin) == 0) return erts.badarg(env);

    // NewStringUTF takes a NUL-terminated C string; binary's data isn't
    // NUL-terminated. Copy to a stack buffer for typical short labels;
    // fall back to malloc on long ones.
    var stack_buf: [512]u8 = undefined;
    const use_heap = bin.size + 1 > stack_buf.len;
    const heap_buf: ?*anyopaque = if (use_heap) jni.malloc(bin.size + 1) else null;
    if (use_heap and heap_buf == null) return erts.atom(env, "error");
    const buf_ptr: [*]u8 = if (use_heap) @ptrCast(heap_buf) else &stack_buf;
    defer if (use_heap) jni.free(heap_buf);

    @memcpy(buf_ptr[0..bin.size], bin.data[0..bin.size]);
    buf_ptr[bin.size] = 0;
    const label_cstr: [*:0]const u8 = @ptrCast(buf_ptr);

    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "error");
    const jlabel = jni.newStringUTF(jenv, label_cstr);
    const ok = jenv.*.CallStaticBooleanMethod.?(jenv, Bridge.cls, Bridge.tap_by_label, jlabel);
    jni.deleteLocalRef(jenv, jlabel);
    detachIfAttached(attached);
    return if (ok != 0) erts.ok(env) else errorAtom(env, "no_element_with_label");
}

// nif_tap_xy/2 — tap at (x, y) dp coordinates.
export fn nif_tap_xy(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    if (Bridge.tap_xy == null) return notLoaded(env);
    const x = erts.getNumber(env, argv[0]) orelse return erts.badarg(env);
    const y = erts.getNumber(env, argv[1]) orelse return erts.badarg(env);

    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "error");
    const ok = jenv.*.CallStaticBooleanMethod.?(jenv, Bridge.cls, Bridge.tap_xy, @as(f32, @floatCast(x)), @as(f32, @floatCast(y)));
    detachIfAttached(attached);
    return if (ok != 0) erts.ok(env) else errorAtom(env, "dispatch_failed");
}

// nif_type_text/1 — type text into the focused view.
export fn nif_type_text(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    if (Bridge.type_text == null) return notLoaded(env);
    var bin: erts.ErlNifBinary = undefined;
    if (erts.enif_inspect_binary(env, argv[0], &bin) == 0) return erts.badarg(env);

    var stack_buf: [4096]u8 = undefined;
    const use_heap = bin.size + 1 > stack_buf.len;
    const heap_buf: ?*anyopaque = if (use_heap) jni.malloc(bin.size + 1) else null;
    if (use_heap and heap_buf == null) return erts.atom(env, "error");
    const buf_ptr: [*]u8 = if (use_heap) @ptrCast(heap_buf) else &stack_buf;
    defer if (use_heap) jni.free(heap_buf);

    @memcpy(buf_ptr[0..bin.size], bin.data[0..bin.size]);
    buf_ptr[bin.size] = 0;
    const text_cstr: [*:0]const u8 = @ptrCast(buf_ptr);

    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "error");
    const jtext = jni.newStringUTF(jenv, text_cstr);
    const ok = jenv.*.CallStaticBooleanMethod.?(jenv, Bridge.cls, Bridge.type_text, jtext);
    jni.deleteLocalRef(jenv, jtext);
    detachIfAttached(attached);
    return if (ok != 0) erts.ok(env) else errorAtom(env, "no_first_responder");
}

// nif_delete_backward/0 — delete one character backward.
export fn nif_delete_backward(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    _ = argv;
    if (Bridge.delete_backward == null) return notLoaded(env);
    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "error");
    const ok = jenv.*.CallStaticBooleanMethod.?(jenv, Bridge.cls, Bridge.delete_backward);
    detachIfAttached(attached);
    return if (ok != 0) erts.ok(env) else errorAtom(env, "no_first_responder");
}

// nif_key_press/1 — not yet implemented on Android (no KeyCharacterMap lookup).
export fn nif_key_press(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    _ = argv;
    return errorAtom(env, "not_implemented");
}

// nif_clear_text/0 — select-all + delete in the focused view.
export fn nif_clear_text(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    _ = argv;
    if (Bridge.clear_text == null) return notLoaded(env);
    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "error");
    const ok = jenv.*.CallStaticBooleanMethod.?(jenv, Bridge.cls, Bridge.clear_text);
    detachIfAttached(attached);
    return if (ok != 0) erts.ok(env) else errorAtom(env, "no_first_responder");
}

// nif_long_press_xy/3 — long press at (x, y) for duration_ms milliseconds.
export fn nif_long_press_xy(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    if (Bridge.long_press_xy == null) return notLoaded(env);
    const x = erts.getNumber(env, argv[0]) orelse return erts.badarg(env);
    const y = erts.getNumber(env, argv[1]) orelse return erts.badarg(env);
    var dur: c_int = 0;
    if (erts.enif_get_int(env, argv[2], &dur) == 0) return erts.badarg(env);

    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "error");
    const ok = jenv.*.CallStaticBooleanMethod.?(
        jenv,
        Bridge.cls,
        Bridge.long_press_xy,
        @as(f32, @floatCast(x)),
        @as(f32, @floatCast(y)),
        @as(i64, @intCast(dur)),
    );
    detachIfAttached(attached);
    return if (ok != 0) erts.ok(env) else errorAtom(env, "dispatch_failed");
}

// nif_swipe_xy/4 — swipe from (x1, y1) to (x2, y2) in dp.
export fn nif_swipe_xy(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    if (Bridge.swipe_xy == null) return notLoaded(env);
    const x1 = erts.getNumber(env, argv[0]) orelse return erts.badarg(env);
    const y1 = erts.getNumber(env, argv[1]) orelse return erts.badarg(env);
    const x2 = erts.getNumber(env, argv[2]) orelse return erts.badarg(env);
    const y2 = erts.getNumber(env, argv[3]) orelse return erts.badarg(env);

    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "error");
    const ok = jenv.*.CallStaticBooleanMethod.?(
        jenv,
        Bridge.cls,
        Bridge.swipe_xy,
        @as(f32, @floatCast(x1)),
        @as(f32, @floatCast(y1)),
        @as(f32, @floatCast(x2)),
        @as(f32, @floatCast(y2)),
    );
    detachIfAttached(attached);
    return if (ok != 0) erts.ok(env) else errorAtom(env, "dispatch_failed");
}

// ── Held press (MOB-380) ─────────────────────────────────────────────────
// press_down_xy/3, press_move_xy/2, press_up_xy/2: a finger that stays down
// across calls. The bridge answers with a code rather than a boolean, since
// "a press is already held" and "no press is held" are different mistakes
// from "nothing took the touch". Codes mirror PRESS_* in MobBridge.kt.
fn pressResult(env: ?*erts.ErlNifEnv, code: jni.JInt) erts.ERL_NIF_TERM {
    return switch (code) {
        0 => erts.ok(env),
        1 => errorAtom(env, "dispatch_failed"),
        2 => errorAtom(env, "already_pressed"),
        3 => errorAtom(env, "no_window"),
        4 => errorAtom(env, "not_pressed"),
        5 => errorAtom(env, "window_gone"),
        6 => errorAtom(env, "timeout"),
        else => errorAtom(env, "unknown"),
    };
}

export fn nif_press_down_xy(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    if (Bridge.press_down_xy == null) return notLoaded(env);
    const x = erts.getNumber(env, argv[0]) orelse return erts.badarg(env);
    const y = erts.getNumber(env, argv[1]) orelse return erts.badarg(env);
    var max_hold: c_int = 0;
    if (erts.enif_get_int(env, argv[2], &max_hold) == 0 or max_hold <= 0) return erts.badarg(env);

    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "error");
    const code = jenv.*.CallStaticIntMethod.?(
        jenv,
        Bridge.cls,
        Bridge.press_down_xy,
        @as(f32, @floatCast(x)),
        @as(f32, @floatCast(y)),
        @as(i64, @intCast(max_hold)),
    );
    detachIfAttached(attached);
    return pressResult(env, code);
}

fn pressAt(
    env: ?*erts.ErlNifEnv,
    argv: [*]const erts.ERL_NIF_TERM,
    method: jni.JMethodID,
) erts.ERL_NIF_TERM {
    if (method == null) return notLoaded(env);
    const x = erts.getNumber(env, argv[0]) orelse return erts.badarg(env);
    const y = erts.getNumber(env, argv[1]) orelse return erts.badarg(env);

    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "error");
    const code = jenv.*.CallStaticIntMethod.?(
        jenv,
        Bridge.cls,
        method,
        @as(f32, @floatCast(x)),
        @as(f32, @floatCast(y)),
    );
    detachIfAttached(attached);
    return pressResult(env, code);
}

export fn nif_press_move_xy(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    return pressAt(env, argv, Bridge.press_move_xy);
}

export fn nif_press_up_xy(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    return pressAt(env, argv, Bridge.press_up_xy);
}

// ── Handle registries (Phase 6b iter 3c) ─────────────────────────────────
//
// Two pools of per-widget routing slots. The tap registry is cleared every
// render frame (clear_taps); the component registry is persistent — slots
// stay live across renders and are explicitly freed by deregister_component.
//
// Both pools sit behind mutexes. The mutexes are created lazily by
// mob_nif_init_state (called from mob_nif.c's nif_load BEAM callback).

const MAX_TAP_HANDLES: usize = tap_handle_codec.slot_count;
// MOB-100: bumped from 64 — a single screen legitimately rendering ~60
// components (e.g. an icon catalog) plus a few leftover slots from prior
// navigation could tip over the old cap. Keep in sync with the identical
// constant in ios/mob_nif.m. Still fixed-size: a growable pool or component
// recycling is a longer-term follow-up, not this fix.
const MAX_COMPONENT_HANDLES: usize = 256;

/// Per-tap slot: the registered pid, an optional caller-supplied tag, and
/// the throttle state for high-frequency events. tag_env is non-null while
/// the slot is in use; clear_taps frees it and nulls it back out.
const TapHandle = extern struct {
    pid: erts.ErlNifPid,
    tag_env: ?*erts.ErlNifEnv,
    tag: erts.ERL_NIF_TERM,
    // First generation in the current consecutive run of identical PID/tag
    // registrations at this slot. Identity events can safely outlive the two
    // physical tables while their route remains unchanged.
    identity_start_generation: u32,

    // ── Batch 5 throttle state — populated by mob_set_throttle_config ──
    // Set once the app has actually configured this slot. Without it, 0 is
    // ambiguous: `throttle: 0` is a documented escape hatch meaning "raw firing
    // rate", but a zeroed slot also means "never configured, use the default".
    // Mob.Event.Throttle documents `throttle: 0` and has a doctest for it, so
    // the one value a user reaches for was the one that could not be expressed.
    throttle_configured: c_int,
    throttle_ms: c_int,
    debounce_ms: c_int,
    delta_threshold: f64,
    leading: c_int,
    trailing: c_int,
    last_emit_ns: i64,
    last_x: f64,
    last_y: f64,
    seq: u64,
};

const ComponentHandle = extern struct {
    pid: erts.ErlNifPid,
    active: c_int,
};

// Double-buffered tap registry. Readers (mob_send_*) resolve a handle against
// the ACTIVE table; a render frame builds into the INACTIVE table (register_tap)
// and swaps it in atomically at set_root. This closes a race where a high-
// frequency event (drag/scroll) firing *during* a re-render saw a half-rebuilt
// table and got dropped — worse the later a widget registered (e.g. a canvas
// after a row of buttons). With the swap a concurrent send always sees a
// complete table (old or new), never a partial one.
// Grown on demand rather than fixed. These were 256 entries, and a 200-row list
// overran that: every interactive element past the cap got the -1 "no handler"
// sentinel and silently stopped responding. A fixed array big enough for that
// case would be ~700 KB resident in every app, nearly all of which register a
// few dozen handles, so it is allocated to fit instead. MAX_TAP_HANDLES is the
// ceiling the handle encoding can address, not a target.
var tap_tables: [2]?[*]TapHandle = .{ null, null };
var tap_table_capacity: [2]usize = .{ 0, 0 };
const TAP_INITIAL_CAPACITY: usize = 256;

/// Grow one table to hold at least `needed` slots. Caller holds tap_mutex,
/// which is what makes this safe: every reader resolves under the same lock, so
/// nobody can hold a pointer into a table while it moves. Only the table being
/// built is grown mid-frame; the active one is untouched until the swap.
fn tapGrowLocked(which: usize, needed: usize) bool {
    if (needed <= tap_table_capacity[which]) return true;
    if (needed > MAX_TAP_HANDLES) return false;

    var cap = if (tap_table_capacity[which] == 0) TAP_INITIAL_CAPACITY else tap_table_capacity[which];
    while (cap < needed) cap *= 2;
    if (cap > MAX_TAP_HANDLES) cap = MAX_TAP_HANDLES;

    const bytes = cap * @sizeOf(TapHandle);
    const grown = jni.realloc(@ptrCast(tap_tables[which]), bytes) orelse return false;
    const table: [*]TapHandle = @ptrCast(@alignCast(grown));

    // Zero the new tail: clearTaps and the resolvers key off tag_env being null
    // to decide a slot is free, and realloc leaves it uninitialised.
    var i = tap_table_capacity[which];
    while (i < cap) : (i += 1) {
        table[i] = std.mem.zeroes(TapHandle);
        // leading/trailing are the two fields whose "unset" value is 1, not 0.
        // clearTaps resets them to 1 for reused slots, so without this a slot's
        // default would depend on whether it arrived by growth or by reuse.
        table[i].leading = 1;
        table[i].trailing = 1;
    }

    tap_tables[which] = table;
    tap_table_capacity[which] = cap;
    return true;
}
// How many slots of each table were actually written, so clearTaps only walks
// those rather than the whole cap on every frame.
var tap_table_used: [2]usize = .{ 0, 0 };
// Exhausted registrations in the frame being built. Counted rather than logged
// per call — see the note in register_tap.
var tap_exhausted_count: c_int = 0;
var tap_active: usize = 0; // index of the table readers resolve against
var tap_active_count: c_int = 0; // committed handle count in the active table
var tap_table_generations: [2]u32 = .{ 0, 0 };
var tap_build_count: c_int = 0; // handles registered so far into the building table
var tap_build_generation: u32 = 0; // generation encoded while building the next tree
var tap_mutex: ?*erts.ErlNifMutex = null;
/// Snapshotted by nif_set_root; written by nif_set_transition. Guarded by
/// tap_mutex (the C original reused that mutex rather than allocating a
/// second one — keep the lock geometry the same).
var g_transition: [16]u8 = blk: {
    var buf: [16]u8 = @splat(0);
    buf[0] = 'n';
    buf[1] = 'o';
    buf[2] = 'n';
    buf[3] = 'e';
    break :blk buf;
};

var component_handles: [MAX_COMPONENT_HANDLES]ComponentHandle = @splat(std.mem.zeroes(ComponentHandle));
var component_generations: [MAX_COMPONENT_HANDLES]u32 = @splat(0);
var component_mutex: ?*erts.ErlNifMutex = null;

/// Initialise the mutexes. Called from mob_nif.c's nif_load BEAM callback
/// — must run once before any sender or NIF that locks them. Returns 0
/// on success, -1 on failure (matches the C nif_load return convention).
pub export fn mob_nif_init_state() callconv(.c) c_int {
    tap_mutex = erts.enif_mutex_create("mob_tap_mutex") orelse return -1;
    component_mutex = erts.enif_mutex_create("mob_component_mutex") orelse return -1;
    press_mutex = erts.enif_mutex_create("mob_press_mutex") orelse return -1;
    touch_mutex = erts.enif_mutex_create("mob_touch_mutex") orelse return -1;
    return 0;
}

// ── Sender helpers ───────────────────────────────────────────────────────
// All senders allocate their delivery env first, then lock tap_mutex, validate
// the handle, and copy the tag into that delivery env while its source tag_env
// is protected. The lock is dropped before message construction and enif_send
// so we don't hold it across potentially-blocking work.

/// Snapshot a TapHandle's routing under the tap_mutex. Returns null if
/// the handle does not resolve. The boolean flag pulls seq too —
/// only the throttled-event senders care about that.
const TapSnap = struct {
    pid: erts.ErlNifPid,
    tag: erts.ERL_NIF_TERM,
    seq: u64,
};

fn resolveActiveTapLocked(handle: c_int) ?*TapHandle {
    const slot_index = tap_handle_codec.slotForActive(
        handle,
        tap_table_generations[tap_active],
        @intCast(tap_active_count),
    ) orelse return null;
    const tap = &(tap_tables[tap_active] orelse return null)[slot_index];
    return if (tap.tag_env == null) null else tap;
}

/// How every native event finds its route (MOB-509): by identity
/// (tap_handle_codec.resolve). A handle from the committed render resolves;
/// one from an earlier render still resolves when its slot has held the same
/// pid and tag ever since that render (identity_start_generation, carried
/// across unchanged renders by set_root). That is the window every event can
/// fire in: set_root commits the new table on the BEAM thread before Compose
/// applies the tree it describes, and a screen that re-renders ~30x/s is inside
/// it most of the time. Handles were generation-strict for plain taps,
/// gestures and scrolls, which dropped 10 of 14 real taps on such a screen. A
/// slot whose pid or tag changed (another node now in the slot, or a tag that
/// names something else) restarts its identity run, so an old handle is still
/// refused rather than routed to what replaced it. Component events keep their
/// own generation-strict table (decodeComponentHandle).
fn resolveTapLocked(handle: c_int) ?*TapHandle {
    const table = tap_tables[tap_active] orelse return null;
    const committed = table[0..@intCast(tap_active_count)];
    const slot = tap_handle_codec.resolve(handle, tap_table_generations[tap_active], committed) orelse return null;
    return &committed[slot];
}

fn copyTap(tap: *const TapHandle, env: ?*erts.ErlNifEnv) TapSnap {
    return .{ .pid = tap.pid, .tag = erts.enif_make_copy(env, tap.tag), .seq = tap.seq };
}

/// Count a dropped event (MOB-512) and log it at debug level. Throttled
/// samples are counted but not logged: the throttle discards them by design,
/// at the input rate, and a log write per sample would cost the UI thread more
/// than the throttle saves. Never call with tap_mutex held: the log writes
/// synchronously.
fn noteDrop(kind: event_drops.Kind, reason: event_drops.Reason, handle: c_int) void {
    event_drops.record(kind, reason);
    if (reason != .throttled) {
        logd_nif("dropped {s} event: {s} (handle {d})", .{ @tagName(kind), @tagName(reason), handle });
    }
}

fn snapTap(handle: c_int, env: ?*erts.ErlNifEnv, kind: event_drops.Kind) ?TapSnap {
    erts.enif_mutex_lock(tap_mutex);
    const h = resolveTapLocked(handle) orelse {
        erts.enif_mutex_unlock(tap_mutex);
        noteDrop(kind, event_drops.unresolved(handle), handle);
        return null;
    };
    const snap = copyTap(h, env);
    erts.enif_mutex_unlock(tap_mutex);
    return snap;
}

/// `{atom, tag}` — used by tap, focus/blur/submit/select and the gesture
/// senders that don't carry a payload.
fn sendEvent(handle: c_int, comptime atom_name: [:0]const u8, kind: event_drops.Kind) void {
    const env = erts.enif_alloc_env() orelse return;
    defer erts.enif_free_env(env);
    const snap = snapTap(handle, env, kind) orelse return;
    const msg = erts.makeTuple(env, .{
        erts.enif_make_atom(env, atom_name.ptr),
        snap.tag,
    });
    var pid = snap.pid;
    _ = erts.enif_send(null, &pid, env, msg);
}

/// `{:change, tag, value}` — used by the three change senders below. The
/// value term must originate in the same env we're delivering through.
fn sendChange(handle: c_int, value_term: erts.ERL_NIF_TERM) void {
    const env = erts.enif_alloc_env() orelse return;
    defer erts.enif_free_env(env);
    const snap = snapTap(handle, env, .change) orelse return;
    const msg = erts.makeTuple(env, .{
        erts.enif_make_atom(env, "change"),
        snap.tag,
        erts.enif_make_copy(env, value_term),
    });
    var pid = snap.pid;
    _ = erts.enif_send(null, &pid, env, msg);
}

// ── Tap + change senders ────────────────────────────────────────────────

/// Called from beam_jni.c's `nativeSendTap` JNI stub. Sends `{:tap, tag}`
/// to the pid registered for `handle`, resolved by identity (resolveTapLocked).
pub export fn mob_send_tap(handle: c_int) callconv(.c) void {
    sendEvent(handle, "tap", .tap);
}

/// Called from beam_jni.c's `nativeSendPressTap` JNI stub, which the bridge
/// uses instead of `nativeSendTap` for a node that also declares on_press_in
/// or on_press_out (MOB-380). It was the identity-tolerant tap while plain
/// taps were generation-strict; now that every tap resolves by identity
/// (MOB-509) the two are the same, and this stays for the generated
/// beam_jni.c that still calls it.
pub export fn mob_send_press_tap(handle: c_int) callconv(.c) void {
    sendEvent(handle, "tap", .tap);
}

/// Called from beam_jni.c's `nativeSendDismiss` JNI stub. Sends
/// `{:dismiss, tag}` — the shape `Mob.UI.sheet/2` documents for `:on_dismiss`
/// and the one iOS has always delivered (`mob_send_dismiss` in ios/mob_nif.m).
///
/// Android had no dismiss sender at all, so the generated sheet renderer fell
/// back to `nativeSendTap` and delivered `{:tap, tag}`. A screen written to the
/// documented contract never matched it: `Mob.Screen` forwards the unmatched
/// message to `handle_info`, which raises `FunctionClauseError` and takes the
/// screen down — or silently drops it if the screen has a catch-all, in which
/// case the BEAM never learns the sheet closed and can't re-present it (MOB-104).
pub export fn mob_send_dismiss(handle: c_int) callconv(.c) void {
    sendEvent(handle, "dismiss", .dismiss);
}

pub export fn mob_send_change_str(handle: c_int, utf8: [*:0]const u8) callconv(.c) void {
    const tmp = erts.enif_alloc_env() orelse return;
    defer erts.enif_free_env(tmp);
    var bin: erts.ErlNifBinary = undefined;
    const len = std.mem.span(utf8).len;
    _ = erts.enif_alloc_binary(len, &bin);
    @memcpy(bin.data[0..len], utf8[0..len]);
    const term = erts.enif_make_binary(tmp, &bin);
    sendChange(handle, term);
}

pub export fn mob_send_change_bool(handle: c_int, bool_val: c_int) callconv(.c) void {
    const tmp = erts.enif_alloc_env() orelse return;
    defer erts.enif_free_env(tmp);
    const term = erts.enif_make_atom(tmp, if (bool_val != 0) "true" else "false");
    sendChange(handle, term);
}

pub export fn mob_send_change_float(handle: c_int, value: f64) callconv(.c) void {
    const tmp = erts.enif_alloc_env() orelse return;
    defer erts.enif_free_env(tmp);
    const term = erts.enif_make_double(tmp, value);
    sendChange(handle, term);
}

// ── Focus / blur / submit / select / compose ────────────────────────────

pub export fn mob_send_focus(handle: c_int) callconv(.c) void {
    sendEvent(handle, "focus", .focus);
}
/// Focus is lost on the UI thread, often by the same handler that re-renders
/// (Mob.Keyboard.dismiss/1 next to an assign), so the blur usually carries the
/// previous render's handle; identity resolution delivers it (mob#173).
pub export fn mob_send_blur(handle: c_int) callconv(.c) void {
    sendEvent(handle, "blur", .blur);
}
pub export fn mob_send_submit(handle: c_int) callconv(.c) void {
    sendEvent(handle, "submit", .submit);
}
pub export fn mob_send_select(handle: c_int) callconv(.c) void {
    sendEvent(handle, "select", .select);
}

/// `{:compose, tag, %{text, phase}}` — IME composition events. phase is
/// began | updating | committed | cancelled (the latter two are terminal).
pub export fn mob_send_compose(handle: c_int, text: ?[*:0]const u8, phase: [*:0]const u8) callconv(.c) void {
    const env = erts.enif_alloc_env() orelse return;
    defer erts.enif_free_env(env);
    const snap = snapTap(handle, env, .compose) orelse return;

    const text_cstr: [*:0]const u8 = text orelse "";
    const keys = [_]erts.ERL_NIF_TERM{
        erts.enif_make_atom(env, "text"),
        erts.enif_make_atom(env, "phase"),
    };
    const vals = [_]erts.ERL_NIF_TERM{
        erts.enif_make_string(env, text_cstr, erts.ERL_NIF_LATIN1),
        erts.enif_make_atom(env, phase),
    };
    const payload = erts.makeMap(env, &keys, &vals) orelse return;
    const msg = erts.makeTuple(env, .{
        erts.enif_make_atom(env, "compose"),
        snap.tag,
        payload,
    });
    var pid = snap.pid;
    _ = erts.enif_send(null, &pid, env, msg);
}

// ── Gesture senders (Batch 4) ───────────────────────────────────────────
// Per-widget opt-in — only handles with a registered tag emit. Direction-
// aware swipes go through mob_send_swipe_with_direction; the legacy fixed
// directions stay around for any beam_jni.c stubs that haven't migrated.

pub export fn mob_send_long_press(handle: c_int) callconv(.c) void {
    sendEvent(handle, "long_press", .long_press);
}
pub export fn mob_send_double_tap(handle: c_int) callconv(.c) void {
    sendEvent(handle, "double_tap", .double_tap);
}
pub export fn mob_send_swipe_left(handle: c_int) callconv(.c) void {
    sendEvent(handle, "swipe_left", .swipe);
}
pub export fn mob_send_swipe_right(handle: c_int) callconv(.c) void {
    sendEvent(handle, "swipe_right", .swipe);
}
pub export fn mob_send_swipe_up(handle: c_int) callconv(.c) void {
    sendEvent(handle, "swipe_up", .swipe);
}
pub export fn mob_send_swipe_down(handle: c_int) callconv(.c) void {
    sendEvent(handle, "swipe_down", .swipe);
}

// ── Press in / out (MOB-380) ─────────────────────────────────────────────
// A press_out has to reach the screen however many renders happen while the
// finger is down, and the press itself usually causes one ("listening"). So
// its routing is resolved at touch-down and kept here until the lift, rather
// than looked up again from a handle that may be stale by then. Both handles
// resolve by identity, like every event (resolveTapLocked): same slot, pid
// and tag across renders. Ten slots: one per finger on a different node.
const MAX_PRESSES: usize = 10;
const PressSlot = struct {
    env: ?*erts.ErlNifEnv = null,
    pid: erts.ErlNifPid = undefined,
    tag: erts.ERL_NIF_TERM = 0,
};
var press_slots: [MAX_PRESSES]PressSlot = @splat(PressSlot{});
var press_mutex: ?*erts.ErlNifMutex = null;

fn takePress(token: c_int) ?PressSlot {
    if (token < 0 or token >= MAX_PRESSES) return null;
    erts.enif_mutex_lock(press_mutex);
    defer erts.enif_mutex_unlock(press_mutex);
    const slot = press_slots[@intCast(token)];
    if (slot.env == null) return null;
    press_slots[@intCast(token)] = .{};
    return slot;
}

/// Called at touch-down with the node's on_press_in and on_press_out handles
/// (-1 for one it doesn't declare). Snapshots press_out first, then sends
/// `{:press_in, tag}`; when a declared handle can't be resolved nothing is
/// sent, so a press_out never arrives without its press_in. Returns the token
/// for mob_press_end, or -1 when there is no press_out to deliver.
pub export fn mob_press_begin(in_handle: c_int, out_handle: c_int) callconv(.c) c_int {
    var token: c_int = -1;
    if (out_handle >= 0) {
        const keep = erts.enif_alloc_env() orelse return -1;
        const snap = snapTap(out_handle, keep, .press) orelse {
            erts.enif_free_env(keep);
            return -1;
        };
        erts.enif_mutex_lock(press_mutex);
        for (&press_slots, 0..) |*slot, i| {
            if (slot.env == null) {
                slot.* = .{ .env = keep, .pid = snap.pid, .tag = snap.tag };
                token = @intCast(i);
                break;
            }
        }
        erts.enif_mutex_unlock(press_mutex);
        if (token < 0) {
            erts.enif_free_env(keep);
            noteDrop(.press, .no_slot, out_handle);
            return -1;
        }
    }

    if (in_handle >= 0) {
        const env = erts.enif_alloc_env() orelse {
            if (takePress(token)) |slot| erts.enif_free_env(slot.env);
            return -1;
        };
        defer erts.enif_free_env(env);
        const snap = snapTap(in_handle, env, .press) orelse {
            if (takePress(token)) |slot| erts.enif_free_env(slot.env);
            return -1;
        };
        const msg = erts.makeTuple(env, .{ erts.enif_make_atom(env, "press_in"), snap.tag });
        var pid = snap.pid;
        _ = erts.enif_send(null, &pid, env, msg);
    }
    return token;
}

/// The finger lifted or the gesture was cancelled: `{:press_out, tag}` from
/// the touch-down snapshot. A token is delivered at most once.
pub export fn mob_press_end(token: c_int) callconv(.c) void {
    const slot = takePress(token) orelse return;
    defer erts.enif_free_env(slot.env);
    const msg = erts.makeTuple(slot.env, .{ erts.enif_make_atom(slot.env, "press_out"), slot.tag });
    var pid = slot.pid;
    _ = erts.enif_send(null, &pid, slot.env, msg);
}

// ── Per-pointer touch (MOB-518) ──────────────────────────────────────────
// One slot per pointer that is down on an on_touch node, shared by every node.
// Like press_out, a pointer's routing is resolved once, at its down, and the
// rest of its stream is sent from that copy: a pad re-renders on every hit,
// and a handle looked up again at the lift could be stale by then. The down
// itself resolves by identity, because a second finger can land between the
// BEAM's set_root and Compose applying the tree it describes.
// The slot also holds the pointer's move throttle (touch_throttle.zig): the
// per-handle throttle fields are one position per node and clear_taps zeroes
// them on every render.
//
// A token is `generation << 5 | slot`, so a token kept past its pointer's end
// can't drive whichever pointer reuses the slot.
const MAX_TOUCHES: usize = 32;
const TOUCH_SLOT_BITS = 5;
const TOUCH_GEN_MASK: u32 = (1 << (31 - TOUCH_SLOT_BITS)) - 1;
const TouchSlot = struct {
    env: ?*erts.ErlNifEnv = null,
    pid: erts.ErlNifPid = undefined,
    tag: erts.ERL_NIF_TERM = 0,
    pointer_id: i64 = 0,
    generation: u32 = 0,
    gate: touch_throttle.State = undefined,
};
var touch_slots: [MAX_TOUCHES]TouchSlot = @splat(TouchSlot{});
var touch_mutex: ?*erts.ErlNifMutex = null;

// A token that doesn't resolve is not counted as a dropped event: the bridge
// only holds tokens mob_touch_down returned, and ends each once, so a miss here
// means the down already failed (and was counted) or the stream already ended.
fn touchSlotLocked(token: c_int) ?*TouchSlot {
    if (token < 0) return null;
    const raw: u32 = @intCast(token);
    const slot = &touch_slots[raw & (MAX_TOUCHES - 1)];
    if (slot.env == null or slot.generation != raw >> TOUCH_SLOT_BITS) return null;
    return slot;
}

fn sendTouch(
    env: ?*erts.ErlNifEnv,
    pid: erts.ErlNifPid,
    tag: erts.ERL_NIF_TERM,
    phase: [*:0]const u8,
    pointer_id: i64,
    x: f64,
    y: f64,
    w: f64,
    h: f64,
    ts: i64,
) void {
    const keys = [_]erts.ERL_NIF_TERM{
        erts.enif_make_atom(env, "phase"),
        erts.enif_make_atom(env, "pointer_id"),
        erts.enif_make_atom(env, "x"),
        erts.enif_make_atom(env, "y"),
        erts.enif_make_atom(env, "width"),
        erts.enif_make_atom(env, "height"),
        erts.enif_make_atom(env, "ts"),
    };
    const vals = [_]erts.ERL_NIF_TERM{
        erts.enif_make_atom(env, phase),
        erts.enif_make_int64(env, pointer_id),
        erts.enif_make_double(env, x),
        erts.enif_make_double(env, y),
        erts.enif_make_double(env, w),
        erts.enif_make_double(env, h),
        erts.enif_make_int64(env, ts),
    };
    const payload = erts.makeMap(env, &keys, &vals) orelse return;
    const msg = erts.makeTuple(env, .{ erts.enif_make_atom(env, "touch"), tag, payload });
    var to = pid;
    _ = erts.enif_send(null, &to, env, msg);
}

/// A pointer went down on a node with on_touch `handle`. Copies the routing,
/// sends `{:touch, tag, %{phase: :down, ...}}` and returns the token for
/// mob_touch_move / mob_touch_end, or -1 when nothing was sent (handle not
/// resolvable, or every slot in use). `move_throttle_ms` < 0 turns moves off.
pub export fn mob_touch_down(
    handle: c_int,
    pointer_id: i64,
    x: f64,
    y: f64,
    w: f64,
    h: f64,
    ts: i64,
    move_throttle_ms: c_int,
    move_delta: f64,
) callconv(.c) c_int {
    const keep = erts.enif_alloc_env() orelse return -1;
    const snap = snapTap(handle, keep, .touch) orelse {
        erts.enif_free_env(keep);
        return -1;
    };
    const env = erts.enif_alloc_env() orelse {
        erts.enif_free_env(keep);
        return -1;
    };
    defer erts.enif_free_env(env);
    const tag = erts.enif_make_copy(env, snap.tag);

    var token: c_int = -1;
    erts.enif_mutex_lock(touch_mutex);
    for (&touch_slots, 0..) |*slot, i| {
        if (slot.env == null) {
            const generation = ((slot.generation + 1) & TOUCH_GEN_MASK) | @intFromBool(slot.generation == TOUCH_GEN_MASK);
            slot.* = .{
                .env = keep,
                .pid = snap.pid,
                .tag = snap.tag,
                .pointer_id = pointer_id,
                .generation = generation,
                .gate = touch_throttle.State.init(move_throttle_ms, move_delta, ts, x, y),
            };
            token = @intCast((generation << TOUCH_SLOT_BITS) | @as(u32, @intCast(i)));
            break;
        }
    }
    erts.enif_mutex_unlock(touch_mutex);
    if (token < 0) {
        erts.enif_free_env(keep);
        noteDrop(.touch, .no_slot, handle);
        return -1;
    }
    sendTouch(env, snap.pid, tag, "down", pointer_id, x, y, w, h, ts);
    return token;
}

/// The pointer moved. Sent only when its move throttle lets it through.
pub export fn mob_touch_move(token: c_int, x: f64, y: f64, w: f64, h: f64, ts: i64) callconv(.c) void {
    const env = erts.enif_alloc_env() orelse return;
    defer erts.enif_free_env(env);
    erts.enif_mutex_lock(touch_mutex);
    const slot = touchSlotLocked(token) orelse {
        erts.enif_mutex_unlock(touch_mutex);
        return;
    };
    if (!slot.gate.moveDue(ts, x, y)) {
        erts.enif_mutex_unlock(touch_mutex);
        event_drops.record(.touch, .throttled);
        return;
    }
    const pid = slot.pid;
    const pointer_id = slot.pointer_id;
    const tag = erts.enif_make_copy(env, slot.tag);
    erts.enif_mutex_unlock(touch_mutex);
    sendTouch(env, pid, tag, "move", pointer_id, x, y, w, h, ts);
}

/// The pointer lifted (`cancelled` 0) or was cancelled: sends `:up` or
/// `:cancel` and frees the slot. A token ends at most once.
pub export fn mob_touch_end(token: c_int, cancelled: c_int, x: f64, y: f64, w: f64, h: f64, ts: i64) callconv(.c) void {
    erts.enif_mutex_lock(touch_mutex);
    const found = touchSlotLocked(token) orelse {
        erts.enif_mutex_unlock(touch_mutex);
        return;
    };
    const slot = found.*;
    found.env = null;
    erts.enif_mutex_unlock(touch_mutex);
    defer erts.enif_free_env(slot.env);
    sendTouch(slot.env, slot.pid, slot.tag, if (cancelled != 0) "cancel" else "up", slot.pointer_id, x, y, w, h, ts);
}

pub export fn mob_send_swipe_with_direction(handle: c_int, direction: [*:0]const u8) callconv(.c) void {
    const env = erts.enif_alloc_env() orelse return;
    defer erts.enif_free_env(env);
    const snap = snapTap(handle, env, .swipe) orelse return;
    const msg = erts.makeTuple(env, .{
        erts.enif_make_atom(env, "swipe"),
        snap.tag,
        erts.enif_make_atom(env, direction),
    });
    var pid = snap.pid;
    _ = erts.enif_send(null, &pid, env, msg);
}

// ── Throttle infrastructure (Batch 5 Tier 1) ────────────────────────────
// Per-handle throttle + delta-threshold gating, mirroring iOS. Phase
// boundaries (began/ended) bypass the throttle so the BEAM always sees
// the start + stop of a gesture even when intermediate samples are
// dropped.

pub export fn mob_set_throttle_config(
    handle: c_int,
    throttle_ms: c_int,
    debounce_ms: c_int,
    delta_threshold: f64,
    leading: c_int,
    trailing: c_int,
) callconv(.c) void {
    erts.enif_mutex_lock(tap_mutex);
    defer erts.enif_mutex_unlock(tap_mutex);
    const h = resolveActiveTapLocked(handle) orelse return;
    h.throttle_configured = 1;
    h.throttle_ms = throttle_ms;
    h.debounce_ms = debounce_ms;
    h.delta_threshold = delta_threshold;
    h.leading = leading;
    h.trailing = trailing;
}

/// Returns true if this sample should emit (and updates last_emit_ns +
/// last_x/y + seq under the mutex). `default_throttle_ms` and
/// `default_delta` are the gesture-specific defaults applied when the
/// per-handle config left those fields at 0. A sample it refuses is counted
/// against `kind`: throttled, or unresolved when the handle no longer resolves.
fn throttleCheck(handle: c_int, kind: event_drops.Kind, x: f64, y: f64, default_throttle_ms: i32, default_delta: f64) bool {
    erts.enif_mutex_lock(tap_mutex);
    const h = resolveTapLocked(handle) orelse {
        erts.enif_mutex_unlock(tap_mutex);
        noteDrop(kind, event_drops.unresolved(handle), handle);
        return false;
    };
    const due = throttleDueLocked(h, x, y, default_throttle_ms, default_delta);
    erts.enif_mutex_unlock(tap_mutex);
    if (!due) event_drops.record(kind, .throttled);
    return due;
}

fn throttleDueLocked(h: *TapHandle, x: f64, y: f64, default_throttle_ms: i32, default_delta: f64) bool {
    // An unconfigured slot takes the built-in default; a configured one takes
    // what the app asked for, including 0 (raw) for either field.
    const configured = h.throttle_configured != 0;
    const throttle_ms: i32 = if (configured) h.throttle_ms else default_throttle_ms;
    const delta_threshold: f64 = if (configured) h.delta_threshold else default_delta;

    const now_ns = jni.nowNs();
    const dx = x - h.last_x;
    const dy = y - h.last_y;
    const dist = @abs(dx) + @abs(dy);

    if (h.last_emit_ns > 0 and throttle_ms > 0) {
        const elapsed_ms = @divTrunc(now_ns - h.last_emit_ns, 1_000_000);
        if (elapsed_ms < throttle_ms) return false;
    }
    if (h.last_emit_ns > 0 and dist < delta_threshold) return false;

    h.last_emit_ns = now_ns;
    h.last_x = x;
    h.last_y = y;
    h.seq +%= 1; // wrap on overflow; matches C's `++` on unsigned long long
    return true;
}

inline fn isPhaseBoundary(phase: [*:0]const u8) bool {
    const span = std.mem.span(phase);
    return std.mem.eql(u8, span, "began") or std.mem.eql(u8, span, "ended");
}

/// Build the scroll/drag payload map. Caller owns `env`.
fn buildScrollMap(
    env: ?*erts.ErlNifEnv,
    x: f64,
    y: f64,
    dx: f64,
    dy: f64,
    vx: f64,
    vy: f64,
    phase: [*:0]const u8,
    ts_ms: i64,
    seq: u64,
) erts.ERL_NIF_TERM {
    const keys = [_]erts.ERL_NIF_TERM{
        erts.enif_make_atom(env, "x"),
        erts.enif_make_atom(env, "y"),
        erts.enif_make_atom(env, "dx"),
        erts.enif_make_atom(env, "dy"),
        erts.enif_make_atom(env, "velocity_x"),
        erts.enif_make_atom(env, "velocity_y"),
        erts.enif_make_atom(env, "phase"),
        erts.enif_make_atom(env, "ts"),
        erts.enif_make_atom(env, "seq"),
    };
    const vals = [_]erts.ERL_NIF_TERM{
        erts.enif_make_double(env, x),
        erts.enif_make_double(env, y),
        erts.enif_make_double(env, dx),
        erts.enif_make_double(env, dy),
        erts.enif_make_double(env, vx),
        erts.enif_make_double(env, vy),
        erts.enif_make_atom(env, phase),
        erts.enif_make_int64(env, ts_ms),
        erts.enif_make_uint64(env, seq),
    };
    return erts.makeMap(env, &keys, &vals) orelse erts.atom(env, "error");
}

pub export fn mob_send_scroll(
    handle: c_int,
    x: f64,
    y: f64,
    dx: f64,
    dy: f64,
    vx: f64,
    vy: f64,
    phase: [*:0]const u8,
) callconv(.c) void {
    if (!isPhaseBoundary(phase) and !throttleCheck(handle, .scroll, x, y, 33, 1.0)) return;
    const env = erts.enif_alloc_env() orelse return;
    defer erts.enif_free_env(env);
    const snap = snapTap(handle, env, .scroll) orelse return;
    const ts_ms = @divTrunc(jni.nowNs(), 1_000_000);
    const payload = buildScrollMap(env, x, y, dx, dy, vx, vy, phase, ts_ms, snap.seq);
    const msg = erts.makeTuple(env, .{
        erts.enif_make_atom(env, "scroll"),
        snap.tag,
        payload,
    });
    var pid = snap.pid;
    _ = erts.enif_send(null, &pid, env, msg);
}

pub export fn mob_send_drag(
    handle: c_int,
    x: f64,
    y: f64,
    dx: f64,
    dy: f64,
    phase: [*:0]const u8,
) callconv(.c) void {
    if (!isPhaseBoundary(phase) and !throttleCheck(handle, .drag, x, y, 16, 1.0)) return;
    const env = erts.enif_alloc_env() orelse return;
    defer erts.enif_free_env(env);
    const snap = snapTap(handle, env, .drag) orelse return;
    const ts_ms = @divTrunc(jni.nowNs(), 1_000_000);
    const keys = [_]erts.ERL_NIF_TERM{
        erts.enif_make_atom(env, "x"),
        erts.enif_make_atom(env, "y"),
        erts.enif_make_atom(env, "dx"),
        erts.enif_make_atom(env, "dy"),
        erts.enif_make_atom(env, "phase"),
        erts.enif_make_atom(env, "ts"),
        erts.enif_make_atom(env, "seq"),
    };
    const vals = [_]erts.ERL_NIF_TERM{
        erts.enif_make_double(env, x),
        erts.enif_make_double(env, y),
        erts.enif_make_double(env, dx),
        erts.enif_make_double(env, dy),
        erts.enif_make_atom(env, phase),
        erts.enif_make_int64(env, ts_ms),
        erts.enif_make_uint64(env, snap.seq),
    };
    const payload = erts.makeMap(env, &keys, &vals) orelse return;
    const msg = erts.makeTuple(env, .{
        erts.enif_make_atom(env, "drag"),
        snap.tag,
        payload,
    });
    var pid = snap.pid;
    _ = erts.enif_send(null, &pid, env, msg);
}

pub export fn mob_send_pinch(handle: c_int, scale: f64, velocity: f64, phase: [*:0]const u8) callconv(.c) void {
    if (!isPhaseBoundary(phase) and !throttleCheck(handle, .pinch, scale, 0, 16, 0.01)) return;
    const env = erts.enif_alloc_env() orelse return;
    defer erts.enif_free_env(env);
    const snap = snapTap(handle, env, .pinch) orelse return;
    const ts_ms = @divTrunc(jni.nowNs(), 1_000_000);
    const keys = [_]erts.ERL_NIF_TERM{
        erts.enif_make_atom(env, "scale"),
        erts.enif_make_atom(env, "velocity"),
        erts.enif_make_atom(env, "phase"),
        erts.enif_make_atom(env, "ts"),
        erts.enif_make_atom(env, "seq"),
    };
    const vals = [_]erts.ERL_NIF_TERM{
        erts.enif_make_double(env, scale),
        erts.enif_make_double(env, velocity),
        erts.enif_make_atom(env, phase),
        erts.enif_make_int64(env, ts_ms),
        erts.enif_make_uint64(env, snap.seq),
    };
    const payload = erts.makeMap(env, &keys, &vals) orelse return;
    const msg = erts.makeTuple(env, .{
        erts.enif_make_atom(env, "pinch"),
        snap.tag,
        payload,
    });
    var pid = snap.pid;
    _ = erts.enif_send(null, &pid, env, msg);
}

pub export fn mob_send_rotate(handle: c_int, degrees: f64, velocity: f64, phase: [*:0]const u8) callconv(.c) void {
    if (!isPhaseBoundary(phase) and !throttleCheck(handle, .rotate, degrees, 0, 16, 1.0)) return;
    const env = erts.enif_alloc_env() orelse return;
    defer erts.enif_free_env(env);
    const snap = snapTap(handle, env, .rotate) orelse return;
    const ts_ms = @divTrunc(jni.nowNs(), 1_000_000);
    const keys = [_]erts.ERL_NIF_TERM{
        erts.enif_make_atom(env, "degrees"),
        erts.enif_make_atom(env, "velocity"),
        erts.enif_make_atom(env, "phase"),
        erts.enif_make_atom(env, "ts"),
        erts.enif_make_atom(env, "seq"),
    };
    const vals = [_]erts.ERL_NIF_TERM{
        erts.enif_make_double(env, degrees),
        erts.enif_make_double(env, velocity),
        erts.enif_make_atom(env, phase),
        erts.enif_make_int64(env, ts_ms),
        erts.enif_make_uint64(env, snap.seq),
    };
    const payload = erts.makeMap(env, &keys, &vals) orelse return;
    const msg = erts.makeTuple(env, .{
        erts.enif_make_atom(env, "rotate"),
        snap.tag,
        payload,
    });
    var pid = snap.pid;
    _ = erts.enif_send(null, &pid, env, msg);
}

pub export fn mob_send_pointer_move(handle: c_int, x: f64, y: f64) callconv(.c) void {
    if (!throttleCheck(handle, .pointer_move, x, y, 33, 4.0)) return;
    const env = erts.enif_alloc_env() orelse return;
    defer erts.enif_free_env(env);
    const snap = snapTap(handle, env, .pointer_move) orelse return;
    const ts_ms = @divTrunc(jni.nowNs(), 1_000_000);
    const keys = [_]erts.ERL_NIF_TERM{
        erts.enif_make_atom(env, "x"),
        erts.enif_make_atom(env, "y"),
        erts.enif_make_atom(env, "ts"),
        erts.enif_make_atom(env, "seq"),
    };
    const vals = [_]erts.ERL_NIF_TERM{
        erts.enif_make_double(env, x),
        erts.enif_make_double(env, y),
        erts.enif_make_int64(env, ts_ms),
        erts.enif_make_uint64(env, snap.seq),
    };
    const payload = erts.makeMap(env, &keys, &vals) orelse return;
    const msg = erts.makeTuple(env, .{
        erts.enif_make_atom(env, "pointer_move"),
        snap.tag,
        payload,
    });
    var pid = snap.pid;
    _ = erts.enif_send(null, &pid, env, msg);
}

// ── Tier 2: semantic single-fire scroll events ──────────────────────────

pub export fn mob_send_scroll_began(handle: c_int) callconv(.c) void {
    sendEvent(handle, "scroll_began", .scroll);
}
pub export fn mob_send_scroll_ended(handle: c_int) callconv(.c) void {
    sendEvent(handle, "scroll_ended", .scroll);
}
pub export fn mob_send_scroll_settled(handle: c_int) callconv(.c) void {
    sendEvent(handle, "scroll_settled", .scroll);
}
pub export fn mob_send_top_reached(handle: c_int) callconv(.c) void {
    sendEvent(handle, "top_reached", .scroll);
}
pub export fn mob_send_scrolled_past(handle: c_int) callconv(.c) void {
    sendEvent(handle, "scrolled_past", .scroll);
}

// ── Component event sender ──────────────────────────────────────────────

fn decodeComponentHandle(handle: c_int) ?usize {
    const decoded = tap_handle_codec.decode(handle) orelse return null;
    if (decoded.slot >= MAX_COMPONENT_HANDLES or
        component_generations[decoded.slot] != decoded.generation or
        component_handles[decoded.slot].active == 0)
    {
        return null;
    }
    return decoded.slot;
}

pub export fn mob_send_component_event(
    handle: c_int,
    event: [*:0]const u8,
    payload_json: [*:0]const u8,
) callconv(.c) void {
    erts.enif_mutex_lock(component_mutex);
    const slot_index = decodeComponentHandle(handle) orelse {
        erts.enif_mutex_unlock(component_mutex);
        noteDrop(.component, event_drops.unresolved(handle), handle);
        return;
    };
    const slot = &component_handles[slot_index];
    const pid_copy = slot.pid;
    erts.enif_mutex_unlock(component_mutex);

    const env = erts.enif_alloc_env() orelse return;
    defer erts.enif_free_env(env);
    // Binaries, not charlists (enif_make_string) — Mob.ComponentServer decodes
    // payload_json with :json.decode/1, which requires a binary.
    const msg = erts.makeTuple(env, .{
        erts.enif_make_atom(env, "component_event"),
        cstrToBin(env, event, std.mem.span(event).len),
        cstrToBin(env, payload_json, std.mem.span(payload_json).len),
    });
    var pid = pid_copy;
    _ = erts.enif_send(null, &pid, env, msg);
}

// ── Back gesture ────────────────────────────────────────────────────────

/// Called from beam_jni.c's nativeHandleBack JNI stub when the Android
/// back gesture fires. Looks up the :mob_screen registered process and
/// sends {:mob, :back}. Mob.Screen handles popping the nav stack or
/// exiting the app at root.
pub export fn mob_handle_back() callconv(.c) void {
    const env = erts.enif_alloc_env() orelse return;
    defer erts.enif_free_env(env);
    var pid: erts.ErlNifPid = undefined;
    if (erts.enif_whereis_pid(env, erts.enif_make_atom(env, "mob_screen"), &pid) != 0) {
        const msg = erts.makeTuple(env, .{
            erts.enif_make_atom(env, "mob"),
            erts.enif_make_atom(env, "back"),
        });
        _ = erts.enif_send(null, &pid, env, msg);
    }
}

// ── NIFs that touch the tap registry / g_transition / Bridge.set_root ───
// (Ported alongside the senders so all consumers of these statics are
// co-located in Zig.)

// nif_set_root/1 — pass JSON node tree to Compose. Snapshots the current
// `g_transition` (set by nif_set_transition before this call) and resets
// it to "none" so the next render starts from a clean default.
export fn nif_set_root(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    var bin: erts.ErlNifBinary = undefined;
    if (erts.enif_inspect_binary(env, argv[0], &bin) == 0 and
        erts.enif_inspect_iolist_as_binary(env, argv[0], &bin) == 0)
    {
        return erts.badarg(env);
    }

    // Null-terminate for NewStringUTF.
    const json_ptr: ?*anyopaque = jni.malloc(bin.size + 1) orelse
        return erts.atom(env, "error");
    defer jni.free(json_ptr);
    const json_buf: [*]u8 = @ptrCast(json_ptr);
    @memcpy(json_buf[0..bin.size], bin.data[0..bin.size]);
    json_buf[bin.size] = 0;
    const json_cstr: [*:0]const u8 = @ptrCast(json_buf);

    // Snapshot transition under the mutex; reset to "none" for next call.
    var transition: [16]u8 = @splat(0);
    erts.enif_mutex_lock(tap_mutex);
    @memcpy(&transition, &g_transition);
    @memset(&g_transition, 0);
    g_transition[0] = 'n';
    g_transition[1] = 'o';
    g_transition[2] = 'n';
    g_transition[3] = 'e';
    // Commit the freshly-built tap table: register_tap wrote this frame's
    // handlers into 1 - tap_active, so make that table active now. Events for
    // the new tree (delivered to Compose just below) resolve against it, and
    // any send racing this swap sees a complete table on either side.
    // Bound the commit by what the tables can actually hold, not by
    // tap_build_count alone. Only clear_taps resets that count, so a set_root
    // arriving without an intervening clear_taps carries the previous frame's
    // value — harmless when both tables were a fixed 256, but the two are now
    // separate allocations that can differ in size, and an unbounded loop reads
    // (and later writes, once tap_active_count is set from it) past the end of
    // whichever is smaller.
    const build_cap = tap_table_capacity[@intCast(1 - tap_active)];
    const prev_cap = tap_table_capacity[@intCast(tap_active)];
    const wanted = @as(usize, @intCast(tap_build_count));
    const committed = if (wanted < build_cap) wanted else build_cap;

    // Both tables are null until the first register_tap allocates them; a frame
    // with no interactive nodes never does, and has nothing to carry over.
    if (tap_tables[1 - tap_active]) |build| {
        var slot_index: usize = 0;
        while (slot_index < committed) : (slot_index += 1) {
            const current = &build[slot_index];
            if (tap_tables[tap_active]) |previous| {
                if (slot_index < @as(usize, @intCast(tap_active_count)) and slot_index < prev_cap) {
                    const prior = &previous[slot_index];
                    if (prior.tag_env != null and prior.pid.pid == current.pid.pid and
                        erts.enif_compare(prior.tag, current.tag) == 0)
                    {
                        current.identity_start_generation = prior.identity_start_generation;
                    }
                }
            }
        }
    }
    // Snapshot now, log after the mutex is released. The log call writes
    // synchronously, and holding tap_mutex across it would block concurrent
    // mob_send_* — reintroducing, once per frame, exactly the cost this change
    // removed from the per-call path.
    const exhausted_this_frame = tap_exhausted_count;
    tap_exhausted_count = 0;

    tap_active = 1 - tap_active;
    tap_active_count = @intCast(committed);
    tap_table_generations[tap_active] = tap_build_generation;
    // Reset here as well as in clear_taps, so a second set_root without an
    // intervening clear_taps commits an empty table rather than re-committing
    // this frame's handlers against whatever the other table now holds.
    tap_build_count = 0;
    erts.enif_mutex_unlock(tap_mutex);

    if (exhausted_this_frame > 0) {
        // One line per frame rather than one per overflowing node. The count is
        // the useful number: it says how many interactive elements are silently
        // inert, which the per-call line never made obvious.
        loge_nif(
            "register_tap: pool exhausted (cap={d}) — {d} interactive element(s) in this frame have no handler and will not respond",
            .{ MAX_TAP_HANDLES, exhausted_this_frame },
        );
    }

    const transition_cstr: [*:0]const u8 = @ptrCast(&transition);

    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "error");
    const jjson = jni.newStringUTF(jenv, json_cstr);
    const jtransition = jni.newStringUTF(jenv, transition_cstr);
    jenv.*.CallStaticVoidMethod.?(jenv, Bridge.cls, Bridge.set_root, jjson, jtransition);
    jni.deleteLocalRef(jenv, jjson);
    jni.deleteLocalRef(jenv, jtransition);
    detachIfAttached(attached);
    return erts.ok(env);
}

// nif_register_tap/1 — accepts a pid (tag = :ok) or {pid, tag} (any term
// as the tag). Returns the integer handle.
export fn nif_register_tap(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    var pid: erts.ErlNifPid = undefined;
    var tag_term: erts.ERL_NIF_TERM = undefined;

    if (erts.enif_get_local_pid(env, argv[0], &pid) != 0) {
        tag_term = erts.enif_make_atom(env, "ok");
    } else {
        var arity: c_int = 0;
        var elems: [*]const erts.ERL_NIF_TERM = undefined;
        if (erts.enif_get_tuple(env, argv[0], &arity, &elems) == 0 or arity != 2) {
            return erts.badarg(env);
        }
        if (erts.enif_get_local_pid(env, elems[0], &pid) == 0) return erts.badarg(env);
        tag_term = elems[1];
    }

    erts.enif_mutex_lock(tap_mutex);
    defer erts.enif_mutex_unlock(tap_mutex);
    if (tap_build_count >= @as(c_int, @intCast(MAX_TAP_HANDLES)) or
        !tapGrowLocked(@intCast(1 - tap_active), @as(usize, @intCast(tap_build_count)) + 1))
    {
        // MOB-100 follow-up: this used to be erts.badarg(env), which
        // crashed Mob.Renderer.render/3 (and the whole screen process) the
        // same way a full component pool used to crash Mob.ComponentServer
        // — an unvirtualized long list or big form with >MAX_TAP_HANDLES
        // interactive elements would hit this on every render. Every
        // sender goes through snapTap/sendEvent/sendChange, which already
        // no-op on an out-of-range handle, so -1 is a safe "no handler
        // wired up" sentinel here — the interactive prop silently does
        // nothing instead of taking the screen down.
        // Deliberately not logged here. This is reached once per interactive
        // node beyond the cap — measured on iOS at 359 times per frame on a
        // 200-row screen — and the log call writes synchronously. On iOS that
        // logging alone was 47% of the frame. Reported once per frame from
        // set_root instead.
        tap_exhausted_count += 1;
        return erts.enif_make_int(env, -1);
    }

    const slot_index: usize = @intCast(tap_build_count);
    const handle = tap_handle_codec.encode(tap_build_generation, slot_index) orelse {
        loge_nif("register_tap: invalid generation {d}", .{tap_build_generation});
        return erts.enif_make_int(env, -1);
    };
    const tag_env = erts.enif_alloc_env() orelse {
        loge_nif("register_tap: unable to allocate tag environment", .{});
        return erts.atom(env, "error");
    };
    const slot = &(tap_tables[1 - tap_active].?)[slot_index];
    slot.pid = pid;
    slot.tag_env = tag_env;
    slot.tag = erts.enif_make_copy(slot.tag_env, tag_term);
    slot.identity_start_generation = tap_build_generation;
    tap_build_count += 1;
    // The high-water mark has to be raised HERE, not in set_root. clear_taps
    // frees exactly `used` slots, and a frame can register taps and then never
    // reach set_root — Mob.Renderer.render/4 calls clear_taps, then prepare,
    // then :json.encode, then set_root, and Mob.Sender.commit/1 rescues anything
    // that raises in between. Recording the mark only at set_root left those
    // slots' tag_envs uncleared and unreachable: one leaked ErlNifEnv per tap,
    // per failed frame, forever, on a path deliberately designed to survive.
    tap_table_used[@intCast(1 - tap_active)] = @intCast(tap_build_count);
    return erts.enif_make_int(env, handle);
}

// nif_clear_taps/0 — cleared at the start of every render. Frees each
// slot's tag_env (which owns the persistent tag term) and zeroes the
// throttle state so reuse across renders doesn't leak stale config.
export fn nif_clear_taps(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    _ = argv;
    erts.enif_mutex_lock(tap_mutex);
    defer erts.enif_mutex_unlock(tap_mutex);
    tap_build_generation = tap_handle_codec.nextGeneration(tap_build_generation);
    tap_table_generations[1 - tap_active] = 0;
    // Prepare the INACTIVE (building) table for a fresh frame; leave the active
    // table intact so concurrent mob_send_* keep resolving the last committed
    // frame. The freshly built table is swapped in at set_root.
    var i: usize = 0;
    const used = tap_table_used[@intCast(1 - tap_active)];
    const build = tap_tables[1 - tap_active] orelse {
        // Never allocated, so nothing to free and nothing to reset.
        tap_table_used[@intCast(1 - tap_active)] = 0;
        tap_build_count = 0;
        tap_exhausted_count = 0;
        return erts.ok(env);
    };
    while (i < used) : (i += 1) {
        const h = &build[i];
        if (h.tag_env != null) {
            erts.enif_free_env(h.tag_env);
            h.tag_env = null;
        }
        // Reset throttle state — slots get reused across renders.
        h.throttle_configured = 0;
        h.throttle_ms = 0;
        h.debounce_ms = 0;
        h.delta_threshold = 0;
        h.leading = 1;
        h.trailing = 1;
        h.last_emit_ns = 0;
        h.last_x = 0;
        h.last_y = 0;
        h.seq = 0;
    }
    tap_table_used[@intCast(1 - tap_active)] = 0;
    tap_build_count = 0;
    // Reset here, not only in set_root. set_root reports and clears the count,
    // but a frame that overflows and then never reaches set_root would otherwise
    // carry its overflow into the next frame's report — which claims to describe
    // "this frame". clear_taps is the one entry point every frame runs.
    tap_exhausted_count = 0;
    return erts.ok(env);
}

// nif_set_transition/1 — store the transition type atom (push/pop/reset/
// none) to be picked up by the next set_root call. Must be called before
// set_root for the transition to take effect on that render.
export fn nif_set_transition(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    erts.enif_mutex_lock(tap_mutex);
    defer erts.enif_mutex_unlock(tap_mutex);
    if (erts.enif_get_atom(env, argv[0], &g_transition, g_transition.len, erts.ERL_NIF_LATIN1) == 0) {
        return erts.badarg(env);
    }
    return erts.ok(env);
}

// nif_register_component/1 — allocate a persistent component handle for
// a Native View pid. Linear scan through MAX_COMPONENT_HANDLES slots.
//
// Returns {ok, Handle} on success, {error, component_slots_exhausted} when
// the pool is full — MOB-100: a full pool used to return the same
// erts.badarg(env) as a malformed pid argument, which crashed
// Mob.ComponentServer.init (and, via the unhandled {:error, _} tuple
// unmatched in Mob.Component.ensure_started, the whole screen process)
// instead of failing just the one component that couldn't get a slot.
export fn nif_register_component(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    var pid: erts.ErlNifPid = undefined;
    if (erts.enif_get_local_pid(env, argv[0], &pid) == 0) return erts.badarg(env);

    erts.enif_mutex_lock(component_mutex);
    defer erts.enif_mutex_unlock(component_mutex);
    var i: usize = 0;
    while (i < MAX_COMPONENT_HANDLES) : (i += 1) {
        if (component_handles[i].active == 0) {
            component_generations[i] = tap_handle_codec.nextGeneration(component_generations[i]);
            const handle = tap_handle_codec.encode(component_generations[i], i) orelse unreachable;
            component_handles[i].pid = pid;
            component_handles[i].active = 1;
            return erts.makeTuple(env, .{ erts.atom(env, "ok"), erts.enif_make_int(env, handle) });
        }
    }
    return erts.errorTuple(env, erts.atom(env, "component_slots_exhausted"));
}

// nif_deregister_component/1 — release a component handle. Slot becomes
// available for the next register call.
export fn nif_deregister_component(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    var handle: c_int = 0;
    if (erts.enif_get_int(env, argv[0], &handle) == 0) return erts.badarg(env);
    erts.enif_mutex_lock(component_mutex);
    const slot_index = decodeComponentHandle(handle) orelse {
        erts.enif_mutex_unlock(component_mutex);
        return erts.badarg(env);
    };
    component_handles[slot_index].active = 0;
    erts.enif_mutex_unlock(component_mutex);
    return erts.ok(env);
}

// ══════════════════════════════════════════════════════════════════════════
// Phase 6b iter 3d — finale: bridge bootstrap, feature NIFs, deliver_* event
// dispatchers, NIF table, and the ERL_NIF_INIT entry point. After this iter
// mob_nif.c is gone — everything below was the last residency of native
// state and entry points in C.
// ══════════════════════════════════════════════════════════════════════════

const NIF_LOG_TAG: [*:0]const u8 = "MobNIF";

inline fn logi_nif(comptime fmt: []const u8, args: anytype) void {
    jni.logWrite(jni.ANDROID_LOG_INFO, NIF_LOG_TAG, fmt, args);
}

inline fn logd_nif(comptime fmt: []const u8, args: anytype) void {
    jni.logWrite(jni.ANDROID_LOG_DEBUG, NIF_LOG_TAG, fmt, args);
}

inline fn loge_nif(comptime fmt: []const u8, args: anytype) void {
    jni.logWrite(jni.ANDROID_LOG_ERROR, NIF_LOG_TAG, fmt, args);
}

// ── Bridge bootstrap helpers ─────────────────────────────────────────────
// Called from mob_beam.zig during BEAM startup, BEFORE nif_load runs. The
// startup_phase / startup_error paths must be safe to call when only
// `Bridge.cls` + `Bridge.set_startup_phase` / `Bridge.set_startup_error`
// are populated (which is what _mob_ui_cache_class_impl does first).

/// `_mob_ui_cache_class_impl(jenv, bridge_class)` — invoked by
/// `mob_ui_cache_class` (in mob_beam.zig) from JNI_OnLoad. Caches the
/// MobBridge `jclass` as a global ref and pre-caches set_startup_phase /
/// set_startup_error so the BEAM launcher can drive the splash screen
/// before NIF load.
pub export fn _mob_ui_cache_class_impl(jenv_p: *jni.JNIEnv, bridge_class: [*:0]const u8) callconv(.c) void {
    logi_nif("mob_ui_cache_class: looking up {s}", .{bridge_class});
    const cls = jni.findClass(jenv_p, bridge_class);
    if (cls == null) {
        loge_nif("mob_ui_cache_class: {s} not found", .{bridge_class});
        return;
    }
    Bridge.cls = jni.newGlobalRef(jenv_p, cls);
    jni.deleteLocalRef(jenv_p, cls);
    // Pre-cache startup status methods — needed before nif_load runs.
    // These are optional (older MobBridge versions may not have them);
    // clear any pending exception rather than aborting.
    Bridge.set_startup_phase = jni.getStaticMethodID(jenv_p, Bridge.cls, "setStartupPhase", "(Ljava/lang/String;)V");
    if (Bridge.set_startup_phase == null) jni.exceptionClear(jenv_p);
    Bridge.set_startup_error = jni.getStaticMethodID(jenv_p, Bridge.cls, "setStartupError", "(Ljava/lang/String;)V");
    if (Bridge.set_startup_error == null) jni.exceptionClear(jenv_p);
    logi_nif("mob_ui_cache_class: {s} cached OK", .{bridge_class});
}

pub export fn mob_set_startup_phase(phase: [*:0]const u8) callconv(.c) void {
    if (g_jvm == null or Bridge.cls == null or Bridge.set_startup_phase == null) return;
    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return;
    const js = jni.newStringUTF(jenv, phase);
    jenv.*.CallStaticVoidMethod.?(jenv, Bridge.cls, Bridge.set_startup_phase, js);
    jni.deleteLocalRef(jenv, js);
    detachIfAttached(attached);
    logi_nif("startup: {s}", .{phase});
}

pub export fn mob_set_startup_error(err: [*:0]const u8) callconv(.c) void {
    if (g_jvm == null or Bridge.cls == null or Bridge.set_startup_error == null) return;
    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return;
    const js = jni.newStringUTF(jenv, err);
    jenv.*.CallStaticVoidMethod.?(jenv, Bridge.cls, Bridge.set_startup_error, js);
    jni.deleteLocalRef(jenv, js);
    detachIfAttached(attached);
    loge_nif("startup ERROR: {s}", .{err});
}

/// `_mob_bridge_init_context` — invoked once per process by mob_init_runtime
/// (mob_beam.zig) with the application context, before any activity may
/// exist. Calls MobBridge.initContext(Context) for the process-wide setup that
/// needs no activity; a MobBridge generated before MOB-638 has none, and gets
/// that setup from init(Activity) as before.
pub export fn _mob_bridge_init_context(env: *jni.JNIEnv, context: jni.JObject) callconv(.c) void {
    if (Bridge.cls == null) return;
    const init_context = jni.getStaticMethodID(env, Bridge.cls, "initContext", "(Landroid/content/Context;)V");
    if (init_context == null) {
        jni.exceptionClear(env);
        return;
    }
    env.*.CallStaticVoidMethod.?(env, Bridge.cls, init_context, context);
    jni.exceptionClear(env);
}

/// `_mob_bridge_init_activity` — invoked by `mob_init_bridge` (mob_beam.zig)
/// after the Activity global ref is set. Calls MobBridge.init(Activity)
/// which wires the Kotlin side to the running activity.
pub export fn _mob_bridge_init_activity(env: *jni.JNIEnv, activity: jni.JObject) callconv(.c) void {
    if (Bridge.cls == null) {
        loge_nif("_mob_bridge_init_activity: Bridge.cls not cached", .{});
        return;
    }
    const init = jni.getStaticMethodID(env, Bridge.cls, "init", "(Landroid/app/Activity;)V");
    env.*.CallStaticVoidMethod.?(env, Bridge.cls, init, activity);
    logi_nif("_mob_bridge_init_activity: MobBridge.init called", .{});
    // A recreated activity (a configuration change the manifest does not
    // handle, e.g. a multi-window resize across smallestScreenSize) gets no
    // onConfigurationChanged, but the BEAM and its screens live on. Report
    // the new window's size class; on first launch the BEAM is not up yet and
    // this does nothing.
    notifySizeClass();
}

// ── Helpers for the feature NIFs below ───────────────────────────────────

/// Accept either a plain binary or an iolist (deep-flatten to binary).
/// Returns null on failure — the caller turns that into `badarg`.
fn getBinOrIolist(env: ?*erts.ErlNifEnv, term: erts.ERL_NIF_TERM) ?erts.ErlNifBinary {
    var bin: erts.ErlNifBinary = undefined;
    if (erts.enif_inspect_binary(env, term, &bin) != 0) return bin;
    if (erts.enif_inspect_iolist_as_binary(env, term, &bin) != 0) return bin;
    return null;
}

/// Heap-allocate a NUL-terminated copy of an `ErlNifBinary` for JNI's
/// NewStringUTF. Returns null on OOM. Caller frees via `freeCString`.
fn binToCString(bin: erts.ErlNifBinary) ?[*:0]u8 {
    const buf_ptr = jni.malloc(bin.size + 1) orelse return null;
    const dst: [*]u8 = @ptrCast(buf_ptr);
    @memcpy(dst[0..bin.size], bin.data[0..bin.size]);
    dst[bin.size] = 0;
    return @ptrCast(buf_ptr);
}

inline fn freeCString(p: ?[*:0]u8) void {
    if (p) |ptr| jni.free(@as(?*anyopaque, @ptrCast(ptr)));
}

/// Pack an ErlNifPid into a jlong for the JNI-side delivery handle. Kotlin
/// hands it back unchanged when it calls one of the mob_deliver_* hooks;
/// we round-trip via `pidFromLong`.
///
/// Size mismatch handling: on aarch64 ERL_NIF_TERM is c_ulong = u64,
/// same width as jlong (i64), so a @bitCast is a true reinterpret. On
/// armeabi-v7a (32-bit ARM) ERL_NIF_TERM is u32 but jlong is still i64,
/// so we zero-extend on the way out and truncate on the way back. This
/// mirrors the C original's `memcpy(min(sizeof(ErlNifPid), sizeof(jlong)))`
/// dance — the high 32 bits of the jlong carry no information on 32-bit
/// ARM, they just round-trip whatever Kotlin saw.
inline fn pidToJlong(pid: erts.ErlNifPid) jni.JLong {
    if (@sizeOf(erts.ERL_NIF_TERM) == @sizeOf(jni.JLong)) {
        return @bitCast(pid.pid);
    }
    // 32-bit ARM: zero-extend the u32 pid into the low 32 bits of i64.
    return @intCast(pid.pid);
}

inline fn pidFromLong(jpid: jni.JLong) erts.ErlNifPid {
    if (@sizeOf(erts.ERL_NIF_TERM) == @sizeOf(jni.JLong)) {
        return .{ .pid = @bitCast(jpid) };
    }
    // 32-bit ARM: take the low 32 bits of the jlong. The high bits are
    // whatever Kotlin's been passing around — discard them.
    const low: u32 = @truncate(@as(u64, @bitCast(jpid)));
    return .{ .pid = low };
}

/// Call `MobBridge.<method>(pid_long, arg)` — the standard shape for
/// async device-capability NIFs (camera, audio_play, etc.).
/// Returns the `:ok` atom unconditionally; results land later via one of
/// the mob_deliver_* JNI hooks. `arg` may be null for void-of-pid methods.
fn callBridgePidStr(env: ?*erts.ErlNifEnv, method: jni.JMethodID, pid: erts.ErlNifPid, arg: ?[*:0]const u8) erts.ERL_NIF_TERM {
    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "error");
    const jarg: jni.JString = if (arg) |a| jni.newStringUTF(jenv, a) else null;
    jenv.*.CallStaticVoidMethod.?(jenv, Bridge.cls, method, pidToJlong(pid), jarg);
    if (jarg != null) jni.deleteLocalRef(jenv, jarg);
    detachIfAttached(attached);
    return erts.ok(env);
}

fn callBridgePidStr2(env: ?*erts.ErlNifEnv, method: jni.JMethodID, pid: erts.ErlNifPid, a1: ?[*:0]const u8, a2: ?[*:0]const u8) erts.ERL_NIF_TERM {
    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "error");
    const j1: jni.JString = if (a1) |a| jni.newStringUTF(jenv, a) else null;
    const j2: jni.JString = if (a2) |a| jni.newStringUTF(jenv, a) else null;
    jenv.*.CallStaticVoidMethod.?(jenv, Bridge.cls, method, pidToJlong(pid), j1, j2);
    if (j1 != null) jni.deleteLocalRef(jenv, j1);
    if (j2 != null) jni.deleteLocalRef(jenv, j2);
    detachIfAttached(attached);
    return erts.ok(env);
}

fn callBridgePidStr3(env: ?*erts.ErlNifEnv, method: jni.JMethodID, pid: erts.ErlNifPid, a1: ?[*:0]const u8, a2: ?[*:0]const u8, a3: ?[*:0]const u8) erts.ERL_NIF_TERM {
    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "error");
    const j1: jni.JString = if (a1) |a| jni.newStringUTF(jenv, a) else null;
    const j2: jni.JString = if (a2) |a| jni.newStringUTF(jenv, a) else null;
    const j3: jni.JString = if (a3) |a| jni.newStringUTF(jenv, a) else null;
    jenv.*.CallStaticVoidMethod.?(jenv, Bridge.cls, method, pidToJlong(pid), j1, j2, j3);
    if (j1 != null) jni.deleteLocalRef(jenv, j1);
    if (j2 != null) jni.deleteLocalRef(jenv, j2);
    if (j3 != null) jni.deleteLocalRef(jenv, j3);
    detachIfAttached(attached);
    return erts.ok(env);
}

/// Read a jstring into an `ErlNifBinary` via UTF-8. Returns the binary
/// term + 1 (success) or 0 (null jstring / GetStringUTFChars failed).
/// Deletes the local ref on success.
fn jstringToBinaryTerm(env: ?*erts.ErlNifEnv, jenv: *jni.JNIEnv, js: jni.JString) ?erts.ERL_NIF_TERM {
    if (js == null) return null;
    const utf = jni.getStringUTFChars(jenv, js) orelse return null;
    const len = jni.strlen(utf);
    var bin: erts.ErlNifBinary = undefined;
    _ = erts.enif_alloc_binary(len, &bin);
    @memcpy(bin.data[0..len], utf[0..len]);
    jni.releaseStringUTFChars(jenv, js, utf);
    jni.deleteLocalRef(jenv, js);
    return erts.enif_make_binary(env, &bin);
}

// ── Core feature NIFs ────────────────────────────────────────────────────

// nif_color_scheme/0 — :light | :dark. Returns :light if the optional
// MobBridge.getColorScheme() isn't compiled into the app.
export fn nif_color_scheme(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    _ = argv;
    if (Bridge.get_color_scheme == null) return erts.atom(env, "light");
    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "light");
    const result = jenv.*.CallStaticObjectMethod.?(jenv, Bridge.cls, Bridge.get_color_scheme);
    var out = erts.atom(env, "light");
    if (result != null) {
        if (jni.getStringUTFChars(jenv, result)) |str| {
            if (jni.strncmp(str, "dark", 4) == 0 and str[4] == 0) {
                out = erts.atom(env, "dark");
            }
            jni.releaseStringUTFChars(jenv, result, str);
        }
        jni.deleteLocalRef(jenv, result);
    }
    detachIfAttached(attached);
    return out;
}

// nif_exit_app/0 — Activity.moveTaskToBack(true). Called by Mob.Screen
// when the back gesture fires at the root of the nav stack.
export fn nif_exit_app(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    _ = argv;
    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "error");
    jenv.*.CallStaticVoidMethod.?(jenv, Bridge.cls, Bridge.move_to_back);
    detachIfAttached(attached);
    return erts.ok(env);
}

// nif_safe_area/0 — {Top, Right, Bottom, Left} in dp via
// MobBridge.getSafeArea(). The Kotlin side returns float[4] in
// {top, right, bottom, left} order.
export fn nif_safe_area(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    _ = argv;
    // A background entry point started the BEAM and no activity has attached:
    // MobBridge would answer zeros, which a screen would keep as its insets.
    // `no_window` makes it a placeholder, re-read once the activity reports its
    // size class on attaching (MOB-638).
    if (g_activity == null) return erts.atom(env, "no_window");
    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "error");
    var vals: [4]f32 = @splat(0);
    const arr = jenv.*.CallStaticObjectMethod.?(jenv, Bridge.cls, Bridge.get_safe_area);
    if (arr != null) {
        jni.getFloatArrayRegion(jenv, arr, 0, 4, &vals);
        jni.deleteLocalRef(jenv, arr);
    }
    detachIfAttached(attached);
    return erts.makeTuple(env, .{
        erts.enif_make_double(env, @floatCast(vals[0])),
        erts.enif_make_double(env, @floatCast(vals[1])),
        erts.enif_make_double(env, @floatCast(vals[2])),
        erts.enif_make_double(env, @floatCast(vals[3])),
    });
}

// nif_haptic/1 — pass an atom (heavy/medium/light/...) to
// MobBridge.haptic(String).
export fn nif_haptic(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    var type_buf: [32]u8 = @splat(0);
    _ = erts.enif_get_atom(env, argv[0], &type_buf, type_buf.len, erts.ERL_NIF_LATIN1);
    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "error");
    const jtype = jni.newStringUTF(jenv, jni.asCStr(&type_buf));
    jenv.*.CallStaticVoidMethod.?(jenv, Bridge.cls, Bridge.haptic, jtype);
    jni.deleteLocalRef(jenv, jtype);
    detachIfAttached(attached);
    return erts.ok(env);
}

// nif_dismiss_keyboard/0 — MobBridge.dismissKeyboard(): hide the soft input.
// Optional on the bridge (templates generated before it lack the method), in
// which case this returns {error, not_loaded} like the other optional calls.
export fn nif_dismiss_keyboard(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    _ = argv;
    if (Bridge.dismiss_keyboard == null) return notLoaded(env);
    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "error");
    jenv.*.CallStaticVoidMethod.?(jenv, Bridge.cls, Bridge.dismiss_keyboard);
    detachIfAttached(attached);
    return erts.ok(env);
}

// nif_torch/1 — pass the atom `on` or `off` to MobBridge.torch(String), which
// toggles the rear-camera torch. No-op on a device without a flash unit.
export fn nif_torch(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    var state_buf: [8]u8 = @splat(0);
    _ = erts.enif_get_atom(env, argv[0], &state_buf, state_buf.len, erts.ERL_NIF_LATIN1);
    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "error");
    const jstate = jni.newStringUTF(jenv, jni.asCStr(&state_buf));
    jenv.*.CallStaticVoidMethod.?(jenv, Bridge.cls, Bridge.torch, jstate);
    jni.deleteLocalRef(jenv, jstate);
    detachIfAttached(attached);
    return erts.ok(env);
}

// nif_clipboard_put/1 — ClipboardManager.setPrimaryClip via Kotlin.
export fn nif_clipboard_put(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    const bin = getBinOrIolist(env, argv[0]) orelse return erts.badarg(env);
    const text = binToCString(bin) orelse return erts.atom(env, "error");
    defer freeCString(text);
    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "error");
    const jtext = jni.newStringUTF(jenv, text);
    jenv.*.CallStaticVoidMethod.?(jenv, Bridge.cls, Bridge.clipboard_put, jtext);
    jni.deleteLocalRef(jenv, jtext);
    detachIfAttached(attached);
    return erts.ok(env);
}

// nif_clipboard_get/0 — returns {:ok, Binary} or :empty.
export fn nif_clipboard_get(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    _ = argv;
    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "error");
    const result = jenv.*.CallStaticObjectMethod.?(jenv, Bridge.cls, Bridge.clipboard_get);
    var out: erts.ERL_NIF_TERM = undefined;
    if (jstringToBinaryTerm(env, jenv, result)) |bin_term| {
        out = erts.makeTuple(env, .{ erts.atom(env, "ok"), bin_term });
    } else {
        out = erts.atom(env, "empty");
    }
    detachIfAttached(attached);
    return out;
}

// nif_tts_speak/2 — speaks Text via MobBridge. The OptsJson string carries
// {"rate","pitch","voice"} (all optional). ttsSpeakFor(pid, text, opts)
// (mob_new 0.6.14+) resolves "voice" as a voice id before a language tag and
// sends the caller {speech, done | cancelled | failed}; older bridges only
// have ttsSpeak(text, opts). Both are optional: an app generated before TTS
// existed has neither, so we return :ok without doing anything.
export fn nif_tts_speak(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    if (Bridge.tts_speak_for == null and Bridge.tts_speak == null) return erts.ok(env);
    const text_bin = getBinOrIolist(env, argv[0]) orelse return erts.badarg(env);
    const text = binToCString(text_bin) orelse return erts.atom(env, "error");
    defer freeCString(text);
    const opts_bin = getBinOrIolist(env, argv[1]) orelse return erts.badarg(env);
    const opts = binToCString(opts_bin) orelse return erts.atom(env, "error");
    defer freeCString(opts);
    if (Bridge.tts_speak_for != null) {
        var pid: erts.ErlNifPid = undefined;
        _ = erts.enif_self(env, &pid);
        return callBridgePidStr2(env, Bridge.tts_speak_for, pid, text, opts);
    }
    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "error");
    const jtext = jni.newStringUTF(jenv, text);
    const jopts = jni.newStringUTF(jenv, opts);
    jenv.*.CallStaticVoidMethod.?(jenv, Bridge.cls, Bridge.tts_speak, jtext, jopts);
    jni.deleteLocalRef(jenv, jtext);
    jni.deleteLocalRef(jenv, jopts);
    detachIfAttached(attached);
    return erts.ok(env);
}

// nif_tts_voices/0 — the installed voices as the JSON string
// MobBridge.ttsVoices() returns, or :unavailable when it returns null (the
// engine failed to start or took longer than its 5 s wait). Dirty IO: the
// first call waits for TextToSpeech to bind. :unsupported when the app's
// bridge predates the method (mob_new < 0.6.14).
export fn nif_tts_voices(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    _ = argv;
    if (Bridge.tts_voices == null) return erts.atom(env, "unsupported");
    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "unavailable");
    const result = jenv.*.CallStaticObjectMethod.?(jenv, Bridge.cls, Bridge.tts_voices);
    // A Kotlin exception would otherwise stay pending on this dirty scheduler
    // thread and break its next JNI call; result is null then, so :unavailable.
    jni.exceptionClear(jenv);
    const out = jstringToBinaryTerm(env, jenv, result) orelse erts.atom(env, "unavailable");
    detachIfAttached(attached);
    return out;
}

// nif_tts_stop/0 — stops any in-progress speech via MobBridge.ttsStop().
export fn nif_tts_stop(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    _ = argv;
    if (Bridge.tts_stop == null) return erts.ok(env);
    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "error");
    jenv.*.CallStaticVoidMethod.?(jenv, Bridge.cls, Bridge.tts_stop);
    detachIfAttached(attached);
    return erts.ok(env);
}

// nif_set_theme/1 — push the resolved theme palette (as JSON) to Kotlin so
// Compose MaterialTheme follows runtime `Mob.Theme.set/1` calls. The
// `setTheme(String)` Bridge method is optional (older MobBridge templates
// predate it); if the cache lookup at load time didn't find it, this
// returns :ok without doing anything so apps don't crash on a theme push.
export fn nif_set_theme(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    if (Bridge.set_theme == null) return erts.ok(env);
    const bin = getBinOrIolist(env, argv[0]) orelse return erts.badarg(env);
    const json = binToCString(bin) orelse return erts.atom(env, "error");
    defer freeCString(json);
    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "error");
    const jjson = jni.newStringUTF(jenv, json);
    jenv.*.CallStaticVoidMethod.?(jenv, Bridge.cls, Bridge.set_theme, jjson);
    jni.deleteLocalRef(jenv, jjson);
    detachIfAttached(attached);
    return erts.ok(env);
}

// nif_open_url/1 — Intent ACTION_VIEW with the URI.
export fn nif_open_url(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    const bin = getBinOrIolist(env, argv[0]) orelse return erts.badarg(env);
    const url = binToCString(bin) orelse return erts.atom(env, "error");
    defer freeCString(url);
    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "error");
    const jurl = jni.newStringUTF(jenv, url);
    jenv.*.CallStaticVoidMethod.?(jenv, Bridge.cls, Bridge.open_url, jurl);
    jni.deleteLocalRef(jenv, jurl);
    detachIfAttached(attached);
    return erts.ok(env);
}

// nif_open_settings/1 — open an OS settings screen. target is "app" |
// "notifications" | "exact_alarm" (the Kotlin side maps it to the Intent).
// Cached optionally, so an app whose scaffolded MobBridge.kt predates
// openSettings just no-ops instead of crashing.
export fn nif_open_settings(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    const bin = getBinOrIolist(env, argv[0]) orelse return erts.badarg(env);
    const target = binToCString(bin) orelse return erts.atom(env, "error");
    defer freeCString(target);
    if (Bridge.open_settings == null) return erts.ok(env);
    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "error");
    const jtarget = jni.newStringUTF(jenv, target);
    jenv.*.CallStaticVoidMethod.?(jenv, Bridge.cls, Bridge.open_settings, jtarget);
    jni.deleteLocalRef(jenv, jtarget);
    detachIfAttached(attached);
    return erts.ok(env);
}

// nif_audio_output_status/0 — {Volume, Muted, RouteCode, OtherAudio} as four
// doubles (decoded by Mob.Audio.output_status/0). MobBridge.audioOutputStatus()
// returns float[4] = [volume0..1, muted(0/1), routeCode, otherAudio(0/1)].
// Optional bridge method: an older MobBridge.kt leaves it null → return all
// zeros (Mob.Audio decodes that as route :none, which reads as "unknown-ish"
// rather than crashing).
export fn nif_audio_output_status(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    _ = argv;
    var vals: [4]f32 = @splat(0);
    if (Bridge.audio_output_status != null) {
        var attached: c_int = 0;
        const jenv = get_jenv(&attached) orelse return erts.atom(env, "error");
        const arr = jenv.*.CallStaticObjectMethod.?(jenv, Bridge.cls, Bridge.audio_output_status);
        if (arr != null) {
            jni.getFloatArrayRegion(jenv, arr, 0, 4, &vals);
            jni.deleteLocalRef(jenv, arr);
        }
        detachIfAttached(attached);
    }
    return erts.makeTuple(env, .{
        erts.enif_make_double(env, @floatCast(vals[0])),
        erts.enif_make_double(env, @floatCast(vals[1])),
        erts.enif_make_double(env, @floatCast(vals[2])),
        erts.enif_make_double(env, @floatCast(vals[3])),
    });
}

// nif_audio_output_level/1 — {RmsDb, PeakDb} as two doubles, or an error atom.
// Source is "mob" (Mob's own player session) | "mix". The global output mix is
// privileged on modern Android (a normal app gets ERROR_NO_INIT attaching a
// Visualizer to session 0), so "mix" is unsupported here — global device-audio
// capture lives in a separate MediaProjection-based plugin. MobBridge returns:
//   float[2] = [rms_db, peak_db]  → success
//   float[1] = [code]             → 1 unsupported_on_platform, 2 needs_record_audio,
//                                    3 not_playing (no active Mob.Audio player)
//   null                          → generic error
export fn nif_audio_output_level(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    if (Bridge.audio_output_level == null) return erts.atom(env, "unsupported_on_platform");
    const bin = getBinOrIolist(env, argv[0]) orelse return erts.badarg(env);
    const source = binToCString(bin) orelse return erts.atom(env, "error");
    defer freeCString(source);
    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "error");
    const jsource = jni.newStringUTF(jenv, source);
    const arr = jenv.*.CallStaticObjectMethod.?(jenv, Bridge.cls, Bridge.audio_output_level, jsource);
    jni.deleteLocalRef(jenv, jsource);
    if (arr == null) {
        detachIfAttached(attached);
        return erts.atom(env, "error");
    }
    const len = jni.getArrayLength(jenv, arr);
    if (len >= 2) {
        var vals: [2]f32 = @splat(0);
        jni.getFloatArrayRegion(jenv, arr, 0, 2, &vals);
        jni.deleteLocalRef(jenv, arr);
        detachIfAttached(attached);
        return erts.makeTuple(env, .{
            erts.enif_make_double(env, @floatCast(vals[0])),
            erts.enif_make_double(env, @floatCast(vals[1])),
        });
    }
    // Length-1 array carries an error code the Kotlin couldn't express otherwise.
    var code: [1]f32 = @splat(0);
    if (len == 1) jni.getFloatArrayRegion(jenv, arr, 0, 1, &code);
    jni.deleteLocalRef(jenv, arr);
    detachIfAttached(attached);
    return switch (@as(i32, @intFromFloat(code[0]))) {
        1 => erts.atom(env, "unsupported_on_platform"),
        2 => erts.atom(env, "needs_record_audio"),
        3 => erts.atom(env, "not_playing"),
        else => erts.atom(env, "error"),
    };
}

// nif_share_text/1 — system share sheet (Intent ACTION_SEND text/plain).
export fn nif_share_text(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    const bin = getBinOrIolist(env, argv[0]) orelse return erts.badarg(env);
    const text = binToCString(bin) orelse return erts.atom(env, "error");
    defer freeCString(text);
    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "error");
    const jtext = jni.newStringUTF(jenv, text);
    jenv.*.CallStaticVoidMethod.?(jenv, Bridge.cls, Bridge.share_text, jtext);
    jni.deleteLocalRef(jenv, jtext);
    detachIfAttached(attached);
    return erts.ok(env);
}

fn clearPendingException(jenv: *jni.JNIEnv) bool {
    // ExceptionOccurred is opaque in mob_zig, so give it its JNI signature here.
    const exception_occurred: *align(1) const fn (*jni.JNIEnv) callconv(.c) jni.JObject =
        @ptrCast(jenv.*.ExceptionOccurred.?);
    const thrown = exception_occurred(jenv);
    if (thrown == null) return false;
    jni.exceptionClear(jenv);
    jni.deleteLocalRef(jenv, thrown);
    return true;
}

const ArgStringResult = union(enum) {
    ok: jni.JString,
    badarg,
    failed,
};

// Marshal a UTF-8 binary across JNI as UTF-16 via NewString so non-BMP
// characters (e.g. emoji in titles) are preserved without modified-UTF-8
// corruption. Uses BEAM's enif_alloc/enif_free since mob_nif.zig compiles
// without libc.
fn argString(env: ?*erts.ErlNifEnv, jenv: *jni.JNIEnv, term: erts.ERL_NIF_TERM) ArgStringResult {
    var bin: erts.ErlNifBinary = undefined;
    if (erts.enif_inspect_binary(env, term, &bin) == 0) return .badarg;

    // NewString is opaque in mob_zig, so cast it to its JNI signature here.
    const new_string: *align(1) const fn (*jni.JNIEnv, [*]const u16, jni.JSize) callconv(.c) jni.JString =
        @ptrCast(jenv.*.NewString.?);

    if (bin.size == 0) {
        const empty = [_]u16{0};
        const jstr = new_string(jenv, &empty, 0);
        if (clearPendingException(jenv) or jstr == null) {
            if (jstr != null) jni.deleteLocalRef(jenv, jstr);
            return .failed;
        }
        return .{ .ok = jstr };
    }

    // UTF-16 never needs more code units than UTF-8 has bytes.
    const alloc_bytes = std.math.mul(usize, bin.size, @sizeOf(u16)) catch return .failed;
    const raw = erts.enif_alloc(alloc_bytes) orelse return .failed;
    defer erts.enif_free(raw);

    const units: [*]u16 = @ptrCast(@alignCast(raw));
    const len = std.unicode.utf8ToUtf16Le(units[0..bin.size], bin.data[0..bin.size]) catch return .badarg;
    if (len > std.math.maxInt(jni.JSize)) return .failed;

    const jstr = new_string(jenv, units, @intCast(len));
    if (clearPendingException(jenv) or jstr == null) {
        if (jstr != null) jni.deleteLocalRef(jenv, jstr);
        return .failed;
    }
    return .{ .ok = jstr };
}

// nif_share_file/3 — system share sheet for a local file (Intent ACTION_SEND).
// Not exported: reached only through nif_funcs, and plugins (e.g. Humdinger's
// humdinger_file_share) export their own `nif_share_file` into the same .so.
fn nif_share_file(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    if (Bridge.share_file == null) return erts.errorTuple(env, erts.atom(env, "unsupported"));

    var pid: erts.ErlNifPid = undefined;
    _ = erts.enif_self(env, &pid);

    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.errorTuple(env, erts.atom(env, "failed"));
    defer detachIfAttached(attached);

    var jargs = [_]jni.JString{ null, null, null };
    defer for (jargs) |a| {
        if (a != null) jni.deleteLocalRef(jenv, a);
    };

    for (0..3) |i| {
        switch (argString(env, jenv, argv[i])) {
            .ok => |s| jargs[i] = s,
            .badarg => return erts.badarg(env),
            .failed => return erts.errorTuple(env, erts.atom(env, "failed")),
        }
    }

    jenv.*.CallStaticVoidMethod.?(jenv, Bridge.cls, Bridge.share_file, pidToJlong(pid), jargs[0], jargs[1], jargs[2]);
    if (clearPendingException(jenv)) return erts.errorTuple(env, erts.atom(env, "failed"));
    return erts.ok(env);
}

// ── Stored for the router ────────────────────────────────────────────────
// Notifications and opened links both reach the BEAM through the :mob_screen
// router. When it can't take one yet — the BEAM not up, as for the
// notification tap or the link that cold-launched the app — it waits in a
// FIFO (mob_stored_queue.zig) the router drains when it starts, one entry per
// take. One queue per kind, each drained by its own take NIF.

var g_stored_notifs: stored_queue.StoredQueue = .{};
var g_stored_links: stored_queue.StoredQueue = .{};

// Set at the end of nif_load: enif_* calls are safe from then on.
var g_nif_loaded = std.atomic.Value(bool).init(false);

// Stores a copy of `s`. `what` names the kind in the drop log.
fn storeFor(q: *stored_queue.StoredQueue, comptime what: []const u8, s: [*:0]const u8, unless_queued: bool) void {
    const copy = jni.strdup(s) orelse {
        loge_nif(what ++ " dropped: out of memory", .{});
        return;
    };
    switch (q.push(copy, unless_queued)) {
        .stored => return,
        .already_queued => {},
        .full => loge_nif(what ++ " dropped: {d} already waiting for the router", .{stored_queue.capacity}),
    }
    jni.free(@as(?*anyopaque, @ptrCast(copy)));
}

// What a take NIF returns: the oldest entry as a binary, or :none. An entry
// whose binary can't be allocated is logged and dropped, and the take reports
// :none; the router's next drain picks up what follows it. Raising instead
// would take the router, and the app, down from init.
fn takeStored(q: *stored_queue.StoredQueue, comptime what: []const u8, env: ?*erts.ErlNifEnv) erts.ERL_NIF_TERM {
    const s = q.pop() orelse return erts.atom(env, "none");
    defer jni.free(@as(?*anyopaque, @ptrCast(s)));
    return cstringBinary(env, s) orelse {
        loge_nif(what ++ " dropped: out of memory", .{});
        return erts.atom(env, "none");
    };
}

fn cstringBinary(env: ?*erts.ErlNifEnv, s: [*:0]const u8) ?erts.ERL_NIF_TERM {
    const len = jni.strlen(s);
    var bin: erts.ErlNifBinary = undefined;
    if (erts.enif_alloc_binary(len, &bin) == 0) return null;
    @memcpy(bin.data[0..len], s[0..len]);
    return erts.enif_make_binary(env, &bin);
}

fn whereisRouter(env: ?*erts.ErlNifEnv, router: *erts.ErlNifPid) bool {
    return erts.enif_whereis_pid(env, erts.atom(env, "mob_screen"), router) != 0;
}

// The router's pid, if it is registered. Only after nif_load.
fn findRouter(router: *erts.ErlNifPid) bool {
    const env = erts.enif_alloc_env() orelse return false;
    defer erts.enif_free_env(env);
    return whereisRouter(env, router);
}

// Called right after storing an entry the router could not take. The router
// drains in its init, which runs after nif_load and after it registers
// :mob_screen; a store that misses that drain happened after both, so this
// check finds the router and tells it to drain again (`stored_atom`, e.g.
// :mob_notification_stored). Each take pops one entry under the lock, so
// whichever drain comes first gets it and the other finds nothing: delivered
// once.
fn pokeRouter(comptime stored_atom: [:0]const u8) void {
    if (!g_nif_loaded.load(.acquire)) return;
    const env = erts.enif_alloc_env() orelse return;
    defer erts.enif_free_env(env);
    var router: erts.ErlNifPid = undefined;
    if (whereisRouter(env, &router)) _ = erts.enif_send(null, &router, env, erts.atom(env, stored_atom));
}

// ── Notification delivery ────────────────────────────────────────────────
// Every notification reaches the BEAM as Mob.Notification's JSON envelope,
// handed to the router as {:mob_notification, json, target | nil}; the router
// decodes it once for both platforms and forwards {:notification, map}
// (decisions/2026-10-01-notification-delivery-envelope.md). Kotlin enters
// through mob_deliver_notification (MainActivity, and NotificationReceiver
// for arrivals, in mob_new templates with the matching change) and
// mob_set_launch_notification (the legacy entry of app-owned activities
// generated before it).

// {:mob_notification, json, target | nil} to the router; false when there is
// no router to send to (or the binary can't be allocated), so the caller
// stores the envelope instead. Only after nif_load.
fn sendNotificationToRouter(json: [*:0]const u8, jtarget: jni.JLong) bool {
    const env = erts.enif_alloc_env() orelse return false;
    defer erts.enif_free_env(env);
    var router: erts.ErlNifPid = undefined;
    if (!whereisRouter(env, &router)) return false;
    const bin = cstringBinary(env, json) orelse return false;
    // enif_make_pid is a C macro: the pid's term is the pid itself.
    const target = if (jtarget != 0) pidFromLong(jtarget).pid else erts.atom(env, "nil");
    const msg = erts.makeTuple(env, .{ erts.atom(env, "mob_notification"), bin, target });
    return erts.enif_send(null, &router, env, msg) != 0;
}

// Send the envelope to the router, or store it for the router to take.
// `jtarget` is MobNotifyHub.notifyPid; 0 means none.
fn deliverNotification(json: [*:0]const u8, jtarget: jni.JLong) void {
    if (g_nif_loaded.load(.acquire) and sendNotificationToRouter(json, jtarget)) return;
    storeFor(&g_stored_notifs, "notification", json, false);
    pokeRouter("mob_notification_stored");
}

// Legacy entry. App-owned MainActivity code generated before mob_new's matching
// change calls it from every onCreate (the template now calls
// mob_deliver_notification and skips replays), including re-creation from saved
// state and relaunch from Recents, which replay the launching intent; and from
// onNewIntent when nothing registered through mob_notify. It keeps its old
// meaning: store for the router to take at boot, and drop once a router runs,
// so a replay is not delivered again. The old single slot also collapsed a
// replay during boot (an activity re-created before the router registered)
// into one delivery, so an envelope already waiting is not queued twice. The
// store-then-poke closes the window where the router registers and drains
// between the check and the store.
pub export fn mob_set_launch_notification(json: ?[*:0]const u8) callconv(.c) void {
    const j = json orelse {
        var taken: [stored_queue.capacity][*:0]u8 = undefined;
        for (g_stored_notifs.takeAll(&taken)) |s| jni.free(@as(?*anyopaque, @ptrCast(s)));
        return;
    };
    var router: erts.ErlNifPid = undefined;
    if (g_nif_loaded.load(.acquire) and findRouter(&router)) {
        logi_nif("legacy launch notification dropped: the app is running", .{});
        return;
    }
    storeFor(&g_stored_notifs, "notification", j, true);
    pokeRouter("mob_notification_stored");
}

export fn nif_take_launch_notification(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    _ = argv;
    return takeStored(&g_stored_notifs, "notification", env);
}

// ── Link delivery (Mob.Link) ─────────────────────────────────────────────
// A URL the app was opened with: MainActivity hands each ACTION_VIEW intent's
// data to MobBridge.nativeDeliverLink, whose beam_jni.c stub calls
// mob_deliver_link, from onCreate (the link that launched the app, before the
// BEAM is up) and onNewIntent. Sent to the router as {:mob_link, url}, or
// stored until the router takes it once the root screen has mounted
// (decisions/2026-10-03-deep-link-delivery.md).

// {:mob_link, url} to the router; false when there is no router to send to
// (or the binary can't be allocated), so the caller stores the URL instead.
// Only after nif_load.
fn sendLinkToRouter(url: [*:0]const u8) bool {
    const env = erts.enif_alloc_env() orelse return false;
    defer erts.enif_free_env(env);
    var router: erts.ErlNifPid = undefined;
    if (!whereisRouter(env, &router)) return false;
    const bin = cstringBinary(env, url) orelse return false;
    return erts.enif_send(null, &router, env, erts.makeTuple(env, .{ erts.atom(env, "mob_link"), bin })) != 0;
}

pub export fn mob_deliver_link(url: ?[*:0]const u8) callconv(.c) void {
    const u = url orelse return;
    if (g_nif_loaded.load(.acquire) and sendLinkToRouter(u)) return;
    storeFor(&g_stored_links, "link", u, false);
    pokeRouter("mob_link_stored");
}

export fn nif_take_launch_link(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    _ = argv;
    return takeStored(&g_stored_links, "link", env);
}

// ── Opened document ("open with"): a file handed to us by another app ────
// MainActivity reads the ACTION_VIEW / ACTION_SEND intent, copies the content
// into the app's storage, builds an item JSON ({path,name,mime,size}), and calls
// MobBridge.setOpenedDocument(json) → mob_set_opened_document(json). Apps consume
// it via Mob.Files.take_opened_document/0 → nif_take_opened_document. Same
// store/take shape as the launch notification; cold-launch oriented, since the
// Activity stores it before the BEAM is up.
var g_opened_doc_json: ?[*:0]u8 = null;
var g_opened_doc_mutex: ?*erts.ErlNifMutex = null;

pub export fn mob_set_opened_document(json: ?[*:0]const u8) callconv(.c) void {
    // Store even before nif_load created the mutex: at a cold launch the Activity
    // calls this before the BEAM thread starts, and nothing reads the global
    // until take_opened_document, so there's no concurrent access in that window.
    if (g_opened_doc_mutex) |mutex| erts.enif_mutex_lock(mutex);
    if (g_opened_doc_json) |old| jni.free(@as(?*anyopaque, @ptrCast(old)));
    g_opened_doc_json = if (json) |j| jni.strdup(j) else null;
    if (g_opened_doc_mutex) |mutex| erts.enif_mutex_unlock(mutex);
}

export fn nif_take_opened_document(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    _ = argv;
    const mutex = g_opened_doc_mutex orelse return erts.atom(env, "none");
    erts.enif_mutex_lock(mutex);
    const taken = g_opened_doc_json;
    g_opened_doc_json = null;
    erts.enif_mutex_unlock(mutex);
    const json = taken orelse return erts.atom(env, "none");
    const len = jni.strlen(json);
    var bin: erts.ErlNifBinary = undefined;
    _ = erts.enif_alloc_binary(len, &bin);
    @memcpy(bin.data[0..len], json[0..len]);
    jni.free(@as(?*anyopaque, @ptrCast(json)));
    return erts.enif_make_binary(env, &bin);
}

// ── Async result delivery (called from Kotlin via JNI) ───────────────────
// Each `mob_deliver_*` is invoked by the Kotlin side (after an async
// operation like cameraCapturePhoto completes) with
// the pid encoded as a jlong + the typed result. We rebuild an ErlNifPid
// and ship the appropriate {:tag, payload} message.

/// `mob_nif_deliver_json` exists for legacy callers in beam_jni.c — it's a
/// no-op. Typed dispatchers below cover the real surface.
pub export fn mob_nif_deliver_json(pid_long: jni.JLong, json_str: [*:0]const u8) callconv(.c) void {
    _ = pid_long;
    _ = json_str;
}

pub export fn mob_deliver_atom2(jpid: jni.JLong, a1: [*:0]const u8, a2: [*:0]const u8) callconv(.c) void {
    var pid = pidFromLong(jpid);
    const env = erts.enif_alloc_env() orelse return;
    defer erts.enif_free_env(env);
    const msg = erts.makeTuple(env, .{
        erts.enif_make_atom(env, a1),
        erts.enif_make_atom(env, a2),
    });
    _ = erts.enif_send(null, &pid, env, msg);
}

pub export fn mob_deliver_atom3(jpid: jni.JLong, a1: [*:0]const u8, a2: [*:0]const u8, a3: [*:0]const u8) callconv(.c) void {
    var pid = pidFromLong(jpid);
    const env = erts.enif_alloc_env() orelse return;
    defer erts.enif_free_env(env);
    const msg = erts.makeTuple(env, .{
        erts.enif_make_atom(env, a1),
        erts.enif_make_atom(env, a2),
        erts.enif_make_atom(env, a3),
    });
    _ = erts.enif_send(null, &pid, env, msg);
}

pub export fn mob_deliver_motion(
    jpid: jni.JLong,
    ax: f64,
    ay: f64,
    az: f64,
    gx: f64,
    gy: f64,
    gz: f64,
    ts: i64,
) callconv(.c) void {
    var pid = pidFromLong(jpid);
    const env = erts.enif_alloc_env() orelse return;
    defer erts.enif_free_env(env);
    const accel = erts.makeTuple(env, .{
        erts.enif_make_double(env, ax),
        erts.enif_make_double(env, ay),
        erts.enif_make_double(env, az),
    });
    const gyro = erts.makeTuple(env, .{
        erts.enif_make_double(env, gx),
        erts.enif_make_double(env, gy),
        erts.enif_make_double(env, gz),
    });
    const keys = [_]erts.ERL_NIF_TERM{
        erts.atom(env, "accel"),
        erts.atom(env, "gyro"),
        erts.atom(env, "timestamp"),
    };
    const vals = [_]erts.ERL_NIF_TERM{
        accel,
        gyro,
        erts.enif_make_int64(env, ts),
    };
    const map = erts.makeMap(env, &keys, &vals) orelse return;
    const msg = erts.makeTuple(env, .{ erts.atom(env, "motion"), map });
    _ = erts.enif_send(null, &pid, env, msg);
}

/// Like `mob_deliver_motion` but with the magnetometer field (µT) and a fused
/// heading. Sentinels for "no reading": `heading < 0` and a NaN `mag` component
/// are each delivered as the atom `nil` (RFC: magnetic north, degrees [0,360)).
/// This is the delivery used whenever `:magnetometer` was requested — even on a
/// device with no magnetometer, so the `mag`/`heading` keys are always present
/// (as `nil`) rather than absent. Emits the 5-key `{:motion, _}` map.
pub export fn mob_deliver_motion_mag(
    jpid: jni.JLong,
    ax: f64,
    ay: f64,
    az: f64,
    gx: f64,
    gy: f64,
    gz: f64,
    mx: f64,
    my: f64,
    mz: f64,
    heading: f64,
    ts: i64,
) callconv(.c) void {
    var pid = pidFromLong(jpid);
    const env = erts.enif_alloc_env() orelse return;
    defer erts.enif_free_env(env);
    const accel = erts.makeTuple(env, .{
        erts.enif_make_double(env, ax),
        erts.enif_make_double(env, ay),
        erts.enif_make_double(env, az),
    });
    const gyro = erts.makeTuple(env, .{
        erts.enif_make_double(env, gx),
        erts.enif_make_double(env, gy),
        erts.enif_make_double(env, gz),
    });
    const mag = if (std.math.isNan(mx) or std.math.isNan(my) or std.math.isNan(mz))
        erts.atom(env, "nil")
    else
        erts.makeTuple(env, .{
            erts.enif_make_double(env, mx),
            erts.enif_make_double(env, my),
            erts.enif_make_double(env, mz),
        });
    const heading_term = if (heading >= 0.0)
        erts.enif_make_double(env, heading)
    else
        erts.atom(env, "nil");
    const keys = [_]erts.ERL_NIF_TERM{
        erts.atom(env, "accel"),
        erts.atom(env, "gyro"),
        erts.atom(env, "mag"),
        erts.atom(env, "heading"),
        erts.atom(env, "timestamp"),
    };
    const vals = [_]erts.ERL_NIF_TERM{
        accel,
        gyro,
        mag,
        heading_term,
        erts.enif_make_int64(env, ts),
    };
    const map = erts.makeMap(env, &keys, &vals) orelse return;
    const msg = erts.makeTuple(env, .{ erts.atom(env, "motion"), map });
    _ = erts.enif_send(null, &pid, env, msg);
}

/// `{:webview, tag, binary}`. When `jpid == 0` the message routes to the
/// :mob_screen registered process; otherwise to the explicit pid.
fn deliverWebviewBinary(jpid: jni.JLong, comptime tag: [:0]const u8, utf8: [*:0]const u8) void {
    const env = erts.enif_alloc_env() orelse return;
    defer erts.enif_free_env(env);
    var pid: erts.ErlNifPid = undefined;
    if (jpid != 0) {
        pid = pidFromLong(jpid);
    } else if (erts.enif_whereis_pid(env, erts.atom(env, "mob_screen"), &pid) == 0) {
        return;
    }
    const len = jni.strlen(utf8);
    var bin: erts.ErlNifBinary = undefined;
    _ = erts.enif_alloc_binary(len, &bin);
    @memcpy(bin.data[0..len], utf8[0..len]);
    const msg = erts.makeTuple(env, .{
        erts.atom(env, "webview"),
        erts.atom(env, tag),
        erts.enif_make_binary(env, &bin),
    });
    _ = erts.enif_send(null, &pid, env, msg);
}

pub export fn mob_deliver_webview_message(jpid: jni.JLong, json: [*:0]const u8) callconv(.c) void {
    deliverWebviewBinary(jpid, "message", json);
}

pub export fn mob_deliver_webview_blocked(jpid: jni.JLong, url: [*:0]const u8) callconv(.c) void {
    deliverWebviewBinary(jpid, "blocked", url);
}

/// `mob_deliver_file_result` — used by camera/photos/files/audio/scanner
/// capture results. Two shapes:
///   * `{event_atom, :cancelled}` when json_items is null OR "cancelled"
///   * `{:mob_file_result, event_bin, sub_bin, json_bin}` otherwise
pub export fn mob_deliver_file_result(
    jpid: jni.JLong,
    event: [*:0]const u8,
    sub: [*:0]const u8,
    json_items: ?[*:0]const u8,
) callconv(.c) void {
    var pid = pidFromLong(jpid);
    const env = erts.enif_alloc_env() orelse return;
    defer erts.enif_free_env(env);

    const cancelled = blk: {
        const j = json_items orelse break :blk true;
        const span = std.mem.span(j);
        break :blk std.mem.eql(u8, span, "cancelled");
    };

    const msg = if (cancelled) erts.makeTuple(env, .{
        erts.enif_make_atom(env, event),
        erts.atom(env, "cancelled"),
    }) else build: {
        const j = json_items.?;
        const jl = jni.strlen(j);
        const el = jni.strlen(event);
        const sl = jni.strlen(sub);
        var jb: erts.ErlNifBinary = undefined;
        var eb: erts.ErlNifBinary = undefined;
        var sb: erts.ErlNifBinary = undefined;
        _ = erts.enif_alloc_binary(jl, &jb);
        _ = erts.enif_alloc_binary(el, &eb);
        _ = erts.enif_alloc_binary(sl, &sb);
        @memcpy(jb.data[0..jl], j[0..jl]);
        @memcpy(eb.data[0..el], event[0..el]);
        @memcpy(sb.data[0..sl], sub[0..sl]);
        break :build erts.makeTuple(env, .{
            erts.atom(env, "mob_file_result"),
            erts.enif_make_binary(env, &eb),
            erts.enif_make_binary(env, &sb),
            erts.enif_make_binary(env, &jb),
        });
    };
    _ = erts.enif_send(null, &pid, env, msg);
}

pub export fn mob_deliver_push_token(jpid: jni.JLong, token: [*:0]const u8) callconv(.c) void {
    var pid = pidFromLong(jpid);
    const env = erts.enif_alloc_env() orelse return;
    defer erts.enif_free_env(env);
    const len = jni.strlen(token);
    var tb: erts.ErlNifBinary = undefined;
    _ = erts.enif_alloc_binary(len, &tb);
    @memcpy(tb.data[0..len], token[0..len]);
    const msg = erts.makeTuple(env, .{
        erts.atom(env, "push_token"),
        erts.atom(env, "android"),
        erts.enif_make_binary(env, &tb),
    });
    _ = erts.enif_send(null, &pid, env, msg);
}

// A notification opened or arrived while the Activity exists: `jpid` is
// MobNotifyHub.notifyPid (0 = nothing registered). See deliverNotification.
pub export fn mob_deliver_notification(jpid: jni.JLong, json: [*:0]const u8) callconv(.c) void {
    deliverNotification(json, jpid);
}

/// `mob_deliver_alert_action` — called from beam_jni.c when a dialog shown
/// with the legacy alert_show / action_sheet_show (an app whose MobBridge.kt
/// predates MOB-610) is answered. Routes to :mob_screen as
/// {:alert, action_atom}.
pub export fn mob_deliver_alert_action(action: [*:0]const u8) callconv(.c) void {
    const env = erts.enif_alloc_env() orelse return;
    defer erts.enif_free_env(env);
    var pid: erts.ErlNifPid = undefined;
    if (erts.enif_whereis_pid(env, erts.atom(env, "mob_screen"), &pid) == 0) return;
    const msg = erts.makeTuple(env, .{
        erts.atom(env, "alert"),
        erts.enif_make_atom(env, action),
    });
    _ = erts.enif_send(null, &pid, env, msg);
}

/// `mob_deliver_alert_answer` — called from beam_jni.c when an alert shown
/// with alert_open / action_sheet_open completes (MOB-610), once. Sends
/// {:mob_alert, id, action_atom} to `jowner`, the screen whose socket showed
/// it, or to :mob_screen (its current screen) when it has none (0). A null
/// action is the atom nil: closed without an answer.
pub export fn mob_deliver_alert_answer(jowner: jni.JLong, id: jni.JLong, action: ?[*:0]const u8) callconv(.c) void {
    if (jowner != 0) {
        var owner = pidFromLong(jowner);
        if (sendAlertAnswer(&owner, "mob_alert", id, action)) return;
        // The screen has stopped since (popped, or remounted after a crash):
        // :mob_screen hands {:mob_alert_fallback, id, action} to the screen
        // on top.
    }
    const env = erts.enif_alloc_env() orelse return;
    defer erts.enif_free_env(env);
    var pid: erts.ErlNifPid = undefined;
    if (erts.enif_whereis_pid(env, erts.atom(env, "mob_screen"), &pid) == 0) return;
    _ = sendAlertAnswer(&pid, "mob_alert_fallback", id, action);
}

/// {tag, id, action} to `pid`, in its own env. False when `pid` is no longer
/// alive.
fn sendAlertAnswer(pid: *erts.ErlNifPid, comptime tag: [:0]const u8, id: jni.JLong, action: ?[*:0]const u8) bool {
    const env = erts.enif_alloc_env() orelse return false;
    defer erts.enif_free_env(env);
    const msg = erts.makeTuple(env, .{
        erts.atom(env, tag),
        erts.enif_make_int64(env, id),
        if (action) |a| erts.enif_make_atom(env, a) else erts.atom(env, "nil"),
    });
    return erts.enif_send(null, pid, env, msg) != 0;
}

// ── Mob.Peripheral.VendorUsb delivery functions ──────────────────────────
//
// Typed delivery functions, called from beam_jni.c's
// Java_..._MobBridge_nativeDeliverVendorUsb* thunks when Kotlin-side USB
// events fire (enumeration result, permission grant/deny, device opened,
// inbound chunk, write completion, lifecycle events). They build a
// 5-tuple `{:peripheral, :vendor_usb, tag, session, payload}` and post
// it to `pid`. session==-1 → atom :nil; session>=0 → integer.
//
// devices_json / permission_*_json / opened_json carry a JSON binary
// payload that the Elixir side decodes via
// `Mob.VendorUsb.normalize_message/1` (mirrors the :mob_file_result
// JSON-binary precedent for camera/photos/files/audio/scan).

/// Session integer or :nil atom, depending on whether the Kotlin side
/// knows a session yet.
inline fn vendorUsbSessionTerm(env: ?*erts.ErlNifEnv, session: c_int) erts.ERL_NIF_TERM {
    return if (session < 0) erts.atom(env, "nil") else erts.enif_make_int(env, session);
}

pub export fn mob_deliver_vendor_usb_devices(jpid: jni.JLong, json_array: ?[*:0]const u8) callconv(.c) void {
    var pid = pidFromLong(jpid);
    const env = erts.enif_alloc_env() orelse return;
    defer erts.enif_free_env(env);

    const len: usize = if (json_array) |p| jni.strlen(p) else 0;
    var jb: erts.ErlNifBinary = undefined;
    _ = erts.enif_alloc_binary(len, &jb);
    if (len > 0) {
        if (json_array) |p| @memcpy(jb.data[0..len], p[0..len]);
    }

    const msg = erts.makeTuple(env, .{
        erts.atom(env, "peripheral"),
        erts.atom(env, "vendor_usb"),
        erts.atom(env, "devices_json"),
        erts.atom(env, "nil"),
        erts.enif_make_binary(env, &jb),
    });
    _ = erts.enif_send(null, &pid, env, msg);
}

pub export fn mob_deliver_vendor_usb_permission(jpid: jni.JLong, granted: c_int, device_json: ?[*:0]const u8) callconv(.c) void {
    var pid = pidFromLong(jpid);
    const env = erts.enif_alloc_env() orelse return;
    defer erts.enif_free_env(env);

    const len: usize = if (device_json) |p| jni.strlen(p) else 0;
    var jb: erts.ErlNifBinary = undefined;
    _ = erts.enif_alloc_binary(len, &jb);
    if (len > 0) {
        if (device_json) |p| @memcpy(jb.data[0..len], p[0..len]);
    }

    const tag = if (granted != 0)
        erts.atom(env, "permission_granted_json")
    else
        erts.atom(env, "permission_denied_json");

    const msg = erts.makeTuple(env, .{
        erts.atom(env, "peripheral"),
        erts.atom(env, "vendor_usb"),
        tag,
        erts.atom(env, "nil"),
        erts.enif_make_binary(env, &jb),
    });
    _ = erts.enif_send(null, &pid, env, msg);
}

pub export fn mob_deliver_vendor_usb_opened(jpid: jni.JLong, session: c_int, device_json: ?[*:0]const u8) callconv(.c) void {
    var pid = pidFromLong(jpid);
    const env = erts.enif_alloc_env() orelse return;
    defer erts.enif_free_env(env);

    const len: usize = if (device_json) |p| jni.strlen(p) else 0;
    var jb: erts.ErlNifBinary = undefined;
    _ = erts.enif_alloc_binary(len, &jb);
    if (len > 0) {
        if (device_json) |p| @memcpy(jb.data[0..len], p[0..len]);
    }

    const msg = erts.makeTuple(env, .{
        erts.atom(env, "peripheral"),
        erts.atom(env, "vendor_usb"),
        erts.atom(env, "opened_json"),
        vendorUsbSessionTerm(env, session),
        erts.enif_make_binary(env, &jb),
    });
    _ = erts.enif_send(null, &pid, env, msg);
}

pub export fn mob_deliver_vendor_usb_data(jpid: jni.JLong, session: c_int, bytes: ?[*]const u8, nbytes: usize) callconv(.c) void {
    deliverVendorUsbBytes(jpid, "data", session, bytes, nbytes);
}

pub export fn mob_deliver_vendor_usb_control_complete(jpid: jni.JLong, session: c_int, bytes: ?[*]const u8, nbytes: usize) callconv(.c) void {
    deliverVendorUsbBytes(jpid, "control_complete", session, bytes, nbytes);
}

fn deliverVendorUsbBytes(jpid: jni.JLong, tag: [*:0]const u8, session: c_int, bytes: ?[*]const u8, nbytes: usize) void {
    var pid = pidFromLong(jpid);
    const env = erts.enif_alloc_env() orelse return;
    defer erts.enif_free_env(env);

    var db: erts.ErlNifBinary = undefined;
    _ = erts.enif_alloc_binary(nbytes, &db);
    if (nbytes > 0) {
        if (bytes) |p| @memcpy(db.data[0..nbytes], p[0..nbytes]);
    }

    const msg = erts.makeTuple(env, .{
        erts.atom(env, "peripheral"),
        erts.atom(env, "vendor_usb"),
        erts.enif_make_atom(env, tag),
        vendorUsbSessionTerm(env, session),
        erts.enif_make_binary(env, &db),
    });
    _ = erts.enif_send(null, &pid, env, msg);
}

pub export fn mob_deliver_vendor_usb_write_complete(jpid: jni.JLong, session: c_int, bytes_written: c_int) callconv(.c) void {
    var pid = pidFromLong(jpid);
    const env = erts.enif_alloc_env() orelse return;
    defer erts.enif_free_env(env);

    const keys = [_]erts.ERL_NIF_TERM{erts.atom(env, "bytes")};
    const vals = [_]erts.ERL_NIF_TERM{erts.enif_make_int(env, bytes_written)};
    const map = erts.makeMap(env, &keys, &vals) orelse return;

    const msg = erts.makeTuple(env, .{
        erts.atom(env, "peripheral"),
        erts.atom(env, "vendor_usb"),
        erts.atom(env, "write_complete"),
        vendorUsbSessionTerm(env, session),
        map,
    });
    _ = erts.enif_send(null, &pid, env, msg);
}

pub export fn mob_deliver_vendor_usb_event(jpid: jni.JLong, session: c_int, tag: ?[*:0]const u8, reason: ?[*:0]const u8) callconv(.c) void {
    var pid = pidFromLong(jpid);
    const env = erts.enif_alloc_env() orelse return;
    defer erts.enif_free_env(env);

    const payload = if (reason) |r|
        erts.enif_make_atom(env, r)
    else
        erts.atom(env, "ok");
    const tag_term = if (tag) |t|
        erts.enif_make_atom(env, t)
    else
        erts.atom(env, "error");

    const msg = erts.makeTuple(env, .{
        erts.atom(env, "peripheral"),
        erts.atom(env, "vendor_usb"),
        tag_term,
        vendorUsbSessionTerm(env, session),
        payload,
    });
    _ = erts.enif_send(null, &pid, env, msg);
}

// ── Capability NIFs (thin shims to Kotlin) ───────────────────────────────

export fn nif_request_permission(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    var cap_buf: [32]u8 = @splat(0);
    _ = erts.enif_get_atom(env, argv[0], &cap_buf, cap_buf.len, erts.ERL_NIF_LATIN1);
    var pid: erts.ErlNifPid = undefined;
    _ = erts.enif_self(env, &pid);
    return callBridgePidStr(env, Bridge.request_permission, pid, jni.asCStr(&cap_buf));
}

export fn nif_files_pick(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    const bin = getBinOrIolist(env, argv[0]) orelse return erts.badarg(env);
    const json = binToCString(bin) orelse return erts.atom(env, "error");
    defer freeCString(json);
    var pid: erts.ErlNifPid = undefined;
    _ = erts.enif_self(env, &pid);
    return callBridgePidStr(env, Bridge.files_pick, pid, json);
}

export fn nif_audio_start_recording(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    const bin = getBinOrIolist(env, argv[0]) orelse return erts.badarg(env);
    const json = binToCString(bin) orelse return erts.atom(env, "error");
    defer freeCString(json);
    var pid: erts.ErlNifPid = undefined;
    _ = erts.enif_self(env, &pid);
    return callBridgePidStr(env, Bridge.audio_start_recording, pid, json);
}

export fn nif_audio_stop_recording(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    _ = argv;
    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "error");
    jenv.*.CallStaticVoidMethod.?(jenv, Bridge.cls, Bridge.audio_stop_recording);
    detachIfAttached(attached);
    return erts.ok(env);
}

// Audio input metering (mic level probe) — MediaRecorder.getMaxAmplitude via the
// Kotlin bridge. The level NIF converts amplitude (0..32767, or -1 when not
// metering) to dBFS and returns {rms, peak} (rms == peak here) or :not_metering.
export fn nif_audio_start_input_metering(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    _ = argv;
    if (Bridge.audio_start_input_metering == null) return erts.atom(env, "unsupported_on_platform");
    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "error");
    jenv.*.CallStaticVoidMethod.?(jenv, Bridge.cls, Bridge.audio_start_input_metering);
    detachIfAttached(attached);
    return erts.ok(env);
}

export fn nif_audio_input_level(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    _ = argv;
    if (Bridge.audio_input_level == null) return erts.atom(env, "unsupported_on_platform");
    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "error");
    const amp = jenv.*.CallStaticIntMethod.?(jenv, Bridge.cls, Bridge.audio_input_level);
    detachIfAttached(attached);
    if (amp < 0) return erts.atom(env, "not_metering");
    const db: f64 = if (amp == 0)
        -160.0
    else
        20.0 * std.math.log10(@as(f64, @floatFromInt(amp)) / 32767.0);
    return erts.makeTuple(env, .{ erts.enif_make_double(env, db), erts.enif_make_double(env, db) });
}

export fn nif_audio_stop_input_metering(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    _ = argv;
    if (Bridge.audio_stop_input_metering == null) return erts.atom(env, "unsupported_on_platform");
    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "error");
    jenv.*.CallStaticVoidMethod.?(jenv, Bridge.cls, Bridge.audio_stop_input_metering);
    detachIfAttached(attached);
    return erts.ok(env);
}

export fn nif_audio_play(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    const path_bin = getBinOrIolist(env, argv[0]) orelse return erts.badarg(env);
    const opts_bin = getBinOrIolist(env, argv[1]) orelse return erts.badarg(env);
    const path = binToCString(path_bin) orelse return erts.atom(env, "error");
    defer freeCString(path);
    const opts = binToCString(opts_bin) orelse return erts.atom(env, "error");
    defer freeCString(opts);
    var pid: erts.ErlNifPid = undefined;
    _ = erts.enif_self(env, &pid);
    return callBridgePidStr2(env, Bridge.audio_play, pid, path, opts);
}

export fn nif_audio_play_at(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    const path_bin = getBinOrIolist(env, argv[0]) orelse return erts.badarg(env);
    const opts_bin = getBinOrIolist(env, argv[1]) orelse return erts.badarg(env);
    // `at_wall_ms` arrives as a binary string. The wall-clock-ms-since-1970
    // value doesn't fit in `c_int`, and Mob's Android ERTS build doesn't
    // export `enif_get_int64` dynamically. Marshaling as a string sidesteps
    // both issues — matches the pattern audio_set_volume uses for floats.
    const at_bin = getBinOrIolist(env, argv[2]) orelse return erts.badarg(env);
    const path = binToCString(path_bin) orelse return erts.atom(env, "error");
    defer freeCString(path);
    const opts = binToCString(opts_bin) orelse return erts.atom(env, "error");
    defer freeCString(opts);
    const at_str = binToCString(at_bin) orelse return erts.atom(env, "error");
    defer freeCString(at_str);
    var pid: erts.ErlNifPid = undefined;
    _ = erts.enif_self(env, &pid);
    return callBridgePidStr3(env, Bridge.audio_play_at, pid, path, opts, at_str);
}

export fn nif_audio_stop_playback(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    _ = argv;
    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "error");
    jenv.*.CallStaticVoidMethod.?(jenv, Bridge.cls, Bridge.audio_stop_playback);
    detachIfAttached(attached);
    return erts.ok(env);
}

export fn nif_audio_set_volume(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    var vol: f64 = 1.0;
    _ = erts.enif_get_double(env, argv[0], &vol);
    var vol_buf: [32]u8 = @splat(0);
    _ = std.fmt.bufPrint(&vol_buf, "{d:.6}", .{vol}) catch {};
    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "error");
    const jvol = jni.newStringUTF(jenv, jni.asCStr(&vol_buf));
    jenv.*.CallStaticVoidMethod.?(jenv, Bridge.cls, Bridge.audio_set_volume, jvol);
    jni.deleteLocalRef(jenv, jvol);
    detachIfAttached(attached);
    return erts.ok(env);
}

/// True if `list` (a list of sensor-name binaries) contains `name`. Used to
/// plumb the requested sensor set through to the Kotlin bridge, which otherwise
/// only sees the interval.
fn motionSensorRequested(env: ?*erts.ErlNifEnv, list: erts.ERL_NIF_TERM, name: []const u8) bool {
    var cur = list;
    var head: erts.ERL_NIF_TERM = undefined;
    var tail: erts.ERL_NIF_TERM = undefined;
    while (erts.enif_get_list_cell(env, cur, &head, &tail) != 0) {
        var bin: erts.ErlNifBinary = undefined;
        if (erts.enif_inspect_binary(env, head, &bin) != 0 and
            std.mem.eql(u8, bin.data[0..bin.size], name)) return true;
        cur = tail;
    }
    return false;
}

export fn nif_motion_start(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    var interval_ms: c_int = 100;
    _ = erts.enif_get_int(env, argv[1], &interval_ms);
    // Encode the sensor request into the spec string the Kotlin bridge parses:
    // "<interval>" or "<interval>,magnetometer". Android's motion_start only had
    // the interval before, so it registered the magnetometer whenever the
    // hardware existed — regardless of what the app asked for. Passing the flag
    // lets it honor the request (and keep the plain accel/gyro stream plain).
    const want_mag = motionSensorRequested(env, argv[0], "magnetometer");
    var spec_buf: [32]u8 = @splat(0);
    if (want_mag)
        _ = std.fmt.bufPrint(&spec_buf, "{d},magnetometer", .{interval_ms}) catch {}
    else
        _ = std.fmt.bufPrint(&spec_buf, "{d}", .{interval_ms}) catch {};
    var pid: erts.ErlNifPid = undefined;
    _ = erts.enif_self(env, &pid);
    return callBridgePidStr(env, Bridge.motion_start, pid, jni.asCStr(&spec_buf));
}

export fn nif_motion_stop(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    _ = argv;
    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "error");
    jenv.*.CallStaticVoidMethod.?(jenv, Bridge.cls, Bridge.motion_stop);
    detachIfAttached(attached);
    return erts.ok(env);
}

export fn nif_storage_dir(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    var loc: [32]u8 = @splat(0);
    _ = erts.enif_get_atom(env, argv[0], &loc, loc.len, erts.ERL_NIF_LATIN1);
    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "error");
    const jloc = jni.newStringUTF(jenv, jni.asCStr(&loc));
    const result = jenv.*.CallStaticObjectMethod.?(jenv, Bridge.cls, Bridge.storage_dir, jloc);
    jni.deleteLocalRef(jenv, jloc);
    const out = jstringToBinaryTerm(env, jenv, result) orelse erts.atom(env, "nil");
    detachIfAttached(attached);
    return out;
}

/// No-op: Android has no per-file backup flag. Generated apps set
/// `android:allowBackup="false"`; an app that needs a path out of a backup or
/// an Android 12+ device-to-device transfer excludes it in its backup rules XML.
export fn nif_storage_exclude_from_backup(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    _ = getBinOrIolist(env, argv[0]) orelse return erts.badarg(env);
    return erts.ok(env);
}

/// Always false: Android has no per-file backup flag (see above).
export fn nif_storage_excluded_from_backup(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    _ = getBinOrIolist(env, argv[0]) orelse return erts.badarg(env);
    return erts.atom(env, "false");
}

export fn nif_storage_save_to_media_store(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    const bin = getBinOrIolist(env, argv[0]) orelse return erts.badarg(env);
    const path = binToCString(bin) orelse return erts.atom(env, "error");
    defer freeCString(path);
    var type_buf: [16]u8 = @splat(0);
    jni.copyZ(&type_buf, "auto");
    _ = erts.enif_get_atom(env, argv[1], &type_buf, type_buf.len, erts.ERL_NIF_LATIN1);
    var pid: erts.ErlNifPid = undefined;
    _ = erts.enif_self(env, &pid);
    return callBridgePidStr2(env, Bridge.storage_save_to_media_store, pid, path, jni.asCStr(&type_buf));
}

export fn nif_storage_external_files_dir(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    var type_buf: [32]u8 = @splat(0);
    _ = erts.enif_get_atom(env, argv[0], &type_buf, type_buf.len, erts.ERL_NIF_LATIN1);
    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "error");
    const jtype = jni.newStringUTF(jenv, jni.asCStr(&type_buf));
    const result = jenv.*.CallStaticObjectMethod.?(jenv, Bridge.cls, Bridge.storage_external_files_dir, jtype);
    jni.deleteLocalRef(jenv, jtype);
    const out = jstringToBinaryTerm(env, jenv, result) orelse erts.atom(env, "nil");
    detachIfAttached(attached);
    return out;
}

/// iOS-only — Android has no equivalent. Returns `{:error, :not_supported}`.
export fn nif_storage_save_to_photo_library(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    _ = argv;
    return erts.errorTuple(env, erts.atom(env, "not_supported"));
}

// ── Alert / action sheet / toast ─────────────────────────────────────────
//
// MOB-610. alert_open/6 and action_sheet_open/5 take Mob.Alert's id for the
// alert, the pid of the screen its answer goes to (or nil), and the scene
// (always nil on Android). MobBridge keeps the dialog by id, and every way it
// closes (a button, back, alert_answer, alert_dismiss) goes through one
// completion that claims the id first, so it answers once, as
// {:mob_alert, id, action} to that screen (mob_deliver_alert_answer).
//
// A MobBridge.kt from mob_new 0.6.26 or earlier has only alert_show and
// action_sheet_show, which answer with a bare {:alert, action} naming no
// alert. Those apps still get their dialog; the NIF returns :untracked, and
// Mob.Alert keeps no record that nothing would ever close.

/// The C and Java strings an alert method takes, freed in one place.
const AlertStrings = struct {
    c: [3]?[*:0]u8 = .{ null, null, null },
    j: [3]jni.JString = .{ null, null, null },

    fn freeC(self: *AlertStrings) void {
        for (self.c) |cs| freeCString(cs);
    }

    fn freeJ(self: *AlertStrings, jenv: *jni.JNIEnv) void {
        for (self.j) |js| if (js != null) jni.deleteLocalRef(jenv, js);
    }
};

fn alertId(env: ?*erts.ErlNifEnv, term: erts.ERL_NIF_TERM) ?jni.JLong {
    var id: i64 = 0;
    if (erts.enif_get_int64(env, term, &id) == 0) return null;
    return id;
}

/// The screen an alert's answer goes to, as the jlong MobBridge hands back to
/// mob_deliver_alert_answer; 0 for nil (the window's router then).
fn alertOwner(env: ?*erts.ErlNifEnv, term: erts.ERL_NIF_TERM) ?jni.JLong {
    if (erts.enif_is_identical(term, erts.atom(env, "nil")) != 0) return 0;
    var pid: erts.ErlNifPid = undefined;
    if (erts.enif_get_local_pid(env, term, &pid) == 0) return null;
    return pidToJlong(pid);
}

/// Converts `terms` (binaries or iolists) to C strings. False on a bad term.
fn alertCStrings(env: ?*erts.ErlNifEnv, terms: []const erts.ERL_NIF_TERM, out: *AlertStrings) bool {
    for (terms, 0..) |term, i| {
        const bin = getBinOrIolist(env, term) orelse return false;
        out.c[i] = binToCString(bin) orelse return false;
    }
    return true;
}

export fn nif_alert_open(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    const id = alertId(env, argv[0]) orelse return erts.badarg(env);
    const owner = alertOwner(env, argv[1]) orelse return erts.badarg(env);
    var s = AlertStrings{};
    defer s.freeC();
    if (!alertCStrings(env, argv[3..6], &s)) return erts.badarg(env);
    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "error");
    defer detachIfAttached(attached);
    defer s.freeJ(jenv);
    for (0..3) |i| s.j[i] = jni.newStringUTF(jenv, s.c[i].?);

    if (Bridge.alert_open != null) {
        const shown = jenv.*.CallStaticBooleanMethod.?(jenv, Bridge.cls, Bridge.alert_open, id, owner, s.j[0], s.j[1], s.j[2]);
        return if (shown != 0) erts.ok(env) else erts.atom(env, "error");
    }
    if (Bridge.alert_show == null) return notLoaded(env);
    jenv.*.CallStaticVoidMethod.?(jenv, Bridge.cls, Bridge.alert_show, s.j[0], s.j[1], s.j[2]);
    return erts.atom(env, "untracked");
}

export fn nif_action_sheet_open(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    const id = alertId(env, argv[0]) orelse return erts.badarg(env);
    const owner = alertOwner(env, argv[1]) orelse return erts.badarg(env);
    var s = AlertStrings{};
    defer s.freeC();
    if (!alertCStrings(env, argv[3..5], &s)) return erts.badarg(env);
    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "error");
    defer detachIfAttached(attached);
    defer s.freeJ(jenv);
    for (0..2) |i| s.j[i] = jni.newStringUTF(jenv, s.c[i].?);

    if (Bridge.action_sheet_open != null) {
        const shown = jenv.*.CallStaticBooleanMethod.?(jenv, Bridge.cls, Bridge.action_sheet_open, id, owner, s.j[0], s.j[1]);
        return if (shown != 0) erts.ok(env) else erts.atom(env, "error");
    }
    if (Bridge.action_sheet_show == null) return notLoaded(env);
    jenv.*.CallStaticVoidMethod.?(jenv, Bridge.cls, Bridge.action_sheet_show, s.j[0], s.j[1]);
    return erts.atom(env, "untracked");
}

// nif_alert_answer/2 — MobBridge.alert_answer(id, index): press button `index`
// of alert `id` for Mob.Test.answer_alert/3, through the same completion a
// tap runs. Returns at once; the press runs on the UI thread.
export fn nif_alert_answer(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    const id = alertId(env, argv[0]) orelse return erts.badarg(env);
    var index: c_int = 0;
    if (erts.enif_get_int(env, argv[1], &index) == 0 or index < 0) return erts.badarg(env);
    if (Bridge.alert_answer == null) return notLoaded(env);
    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "error");
    jenv.*.CallStaticVoidMethod.?(jenv, Bridge.cls, Bridge.alert_answer, id, @as(jni.JInt, index));
    detachIfAttached(attached);
    return erts.ok(env);
}

// nif_alert_dismiss/1 — MobBridge.alert_dismiss(id): close alert `id`
// unanswered, when the screen that showed it stops.
export fn nif_alert_dismiss(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    const id = alertId(env, argv[0]) orelse return erts.badarg(env);
    if (Bridge.alert_dismiss == null) return notLoaded(env);
    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "error");
    jenv.*.CallStaticVoidMethod.?(jenv, Bridge.cls, Bridge.alert_dismiss, id);
    detachIfAttached(attached);
    return erts.ok(env);
}

export fn nif_toast_show(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    const msg_bin = getBinOrIolist(env, argv[0]) orelse return erts.badarg(env);
    var dur: [8]u8 = @splat(0);
    jni.copyZ(&dur, "short");
    _ = erts.enif_get_atom(env, argv[1], &dur, dur.len, erts.ERL_NIF_LATIN1);
    const msg = binToCString(msg_bin) orelse return erts.atom(env, "error");
    defer freeCString(msg);

    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "error");
    const jmsg = jni.newStringUTF(jenv, msg);
    const jdur = jni.newStringUTF(jenv, jni.asCStr(&dur));
    jenv.*.CallStaticVoidMethod.?(jenv, Bridge.cls, Bridge.toast_show, jmsg, jdur);
    jni.deleteLocalRef(jenv, jmsg);
    jni.deleteLocalRef(jenv, jdur);
    detachIfAttached(attached);
    return erts.ok(env);
}

// ── WebView ──────────────────────────────────────────────────────────────

export fn nif_webview_eval_js(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    const bin = getBinOrIolist(env, argv[0]) orelse return erts.badarg(env);
    const code = binToCString(bin) orelse return erts.atom(env, "error");
    defer freeCString(code);
    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "error");
    const jcode = jni.newStringUTF(jenv, code);
    jenv.*.CallStaticVoidMethod.?(jenv, Bridge.cls, Bridge.webview_eval_js, jcode);
    jni.deleteLocalRef(jenv, jcode);
    detachIfAttached(attached);
    return erts.ok(env);
}

export fn nif_webview_post_message(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    const bin = getBinOrIolist(env, argv[0]) orelse return erts.badarg(env);
    const json = binToCString(bin) orelse return erts.atom(env, "error");
    defer freeCString(json);
    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "error");
    const jjson = jni.newStringUTF(jenv, json);
    jenv.*.CallStaticVoidMethod.?(jenv, Bridge.cls, Bridge.webview_post_message, jjson);
    jni.deleteLocalRef(jenv, jjson);
    detachIfAttached(attached);
    return erts.ok(env);
}

export fn nif_webview_can_go_back(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    _ = argv;
    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "false");
    const result = jenv.*.CallStaticBooleanMethod.?(jenv, Bridge.cls, Bridge.webview_can_go_back);
    detachIfAttached(attached);
    return if (result != 0) erts.atom(env, "true") else erts.atom(env, "false");
}

export fn nif_webview_go_back(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    _ = argv;
    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "error");
    jenv.*.CallStaticVoidMethod.?(jenv, Bridge.cls, Bridge.webview_go_back);
    detachIfAttached(attached);
    return erts.ok(env);
}

// ── Mob.Device — lifecycle events + queries ──────────────────────────────
// Android implementation is partial. Wired: `:app` lifecycle (the template's
// MainActivity onStart/onResume/onPause/onStop/onDestroy →
// mob_send_app_lifecycle), `:appearance` (color scheme) and orientation from
// MainActivity.onConfigurationChanged, and connectivity. Battery, thermal and
// memory are queued behind ComponentCallbacks2 plumbing; their query NIFs
// return reasonable defaults.

var g_device_dispatcher_pid: erts.ErlNifPid = .{ .pid = 0 };
var g_device_dispatcher_set: bool = false;

fn deviceSendAtomPayload(comptime tag: [:0]const u8, atom_name: [*:0]const u8, payload_atom_str: [*:0]const u8) void {
    if (!g_device_dispatcher_set) return;
    const env = erts.enif_alloc_env() orelse return;
    defer erts.enif_free_env(env);
    const msg = erts.makeTuple(env, .{
        erts.atom(env, tag),
        erts.enif_make_atom(env, atom_name),
        erts.enif_make_atom(env, payload_atom_str),
    });
    var pid = g_device_dispatcher_pid;
    _ = erts.enif_send(null, &pid, env, msg);
}

/// Called from beam_jni.c's `Java_..._MobBridge_nativeNotifyColorScheme`
/// when MainActivity.onConfigurationChanged sees a uiMode flip. `scheme`
/// must be "light" or "dark".
pub export fn mob_send_color_scheme_changed(scheme: ?[*:0]const u8) callconv(.c) void {
    const s = scheme orelse return;
    deviceSendAtomPayload("mob_device", "color_scheme_changed", s);
}

// The `:app` lifecycle atoms, identical to iOS's. The event name crosses JNI
// as a string, so it is matched against this list and the atom is made from
// the static literal: an app-owned MainActivity can't mint arbitrary atoms.
const app_lifecycle_events = [_][:0]const u8{
    "will_resign_active",
    "did_become_active",
    "did_enter_background",
    "will_enter_foreground",
    "will_terminate",
};

// Backs device_foreground/0, matching iOS's "applicationState == Active":
// true from did_become_active until will_resign_active. Unknown until either
// arrives, which answers true so an app whose MainActivity predates the
// lifecycle hook keeps the old answer (runtime_state.AppActive).
var g_app_active: runtime_state.AppActive = .{};

/// mob_start_beam, starting the BEAM in a process that has no activity (a
/// background entry point booted it, MOB-638): the app is not active until an
/// activity's onResume says so. Only from unknown: an activity that attached
/// and resumed in the meantime has the last word.
pub export fn mob_note_no_activity() callconv(.c) void {
    g_app_active.noteNoActivity();
}

fn deviceSendAtom(comptime tag: [:0]const u8, atom_name: [*:0]const u8) void {
    if (!g_device_dispatcher_set) return;
    const env = erts.enif_alloc_env() orelse return;
    defer erts.enif_free_env(env);
    const msg = erts.makeTuple(env, .{ erts.atom(env, tag), erts.enif_make_atom(env, atom_name) });
    var pid = g_device_dispatcher_pid;
    _ = erts.enif_send(null, &pid, env, msg);
}

/// Called from beam_jni.c's `Java_..._MainActivity_nativeNotifyAppLifecycle`
/// with one of `app_lifecycle_events`. Delivers `{:mob_device, event}` (the
/// cross-platform `:app` category) and `{:mob_device_android, event}`
/// (`Mob.Device.Android`), as iOS does with `mob_device_ios`. Unknown names
/// are ignored.
pub export fn mob_send_app_lifecycle(event: ?[*:0]const u8) callconv(.c) void {
    const name = std.mem.sliceTo(event orelse return, 0);
    for (app_lifecycle_events) |known| {
        if (std.mem.eql(u8, name, known)) {
            if (std.mem.eql(u8, known, "did_become_active")) g_app_active.set(true);
            if (std.mem.eql(u8, known, "will_resign_active")) g_app_active.set(false);
            deviceSendAtom("mob_device", known.ptr);
            deviceSendAtom("mob_device_android", known.ptr);
            return;
        }
    }
}

// Last-known interface orientation, updated by mob_send_orientation_changed.
// device_orientation/0 returns this (a partial getter, like the other Android
// device queries — accurate after the first onConfigurationChanged).
// Cached as an int code, NOT the incoming string pointer: the JNI string from
// beam_jni.c is released as soon as the trampoline returns (mirrors the
// network-connectivity fix below), so storing that pointer would dangle and
// the query would read freed memory. The atom is always derived from a
// static literal.
// 0 portrait, 1 landscape_left, 2 landscape_right, 3 portrait_upside_down.
var g_last_orientation = std.atomic.Value(c_int).init(0);

fn orientationCode(name: [*:0]const u8) c_int {
    const s = std.mem.sliceTo(name, 0);
    if (std.mem.eql(u8, s, "landscape_left")) return 1;
    if (std.mem.eql(u8, s, "landscape_right")) return 2;
    if (std.mem.eql(u8, s, "portrait_upside_down")) return 3;
    return 0;
}

fn orientationAtomName(code: c_int) [*:0]const u8 {
    return switch (code) {
        1 => "landscape_left",
        2 => "landscape_right",
        3 => "portrait_upside_down",
        else => "portrait",
    };
}

/// Called from beam_jni.c's `Java_..._MobBridge_nativeNotifyOrientation` from
/// MainActivity.onConfigurationChanged — on EVERY configuration change the
/// activity handles itself (rotation, multi-window resize, ...), not only an
/// orientation flip. `orient` is one of "portrait" | "landscape_left" |
/// "landscape_right" | "portrait_upside_down". (Companion hook ships in the
/// mob_new template.)
///
/// Because it is the one hook every generated app already calls on a
/// configuration change, it also reports the size class (MOB-204).
pub export fn mob_send_orientation_changed(orient: ?[*:0]const u8) callconv(.c) void {
    const o = orient orelse return;
    g_last_orientation.store(orientationCode(o), .monotonic);
    deviceSendAtomPayload("mob_device", "orientation_changed", o);
    notifySizeClass();
}

// ── Size class (MOB-204) ─────────────────────────────────────────────────────
//
// Android has no OS size class, so it is derived from the activity's
// Configuration.screenWidthDp / screenHeightDp with the Material
// window-size-class breakpoints: horizontal is regular from 600dp wide,
// vertical from 480dp tall (Material's medium and expanded both map to
// regular). Those are the numbers Android's own w600dp / h480dp resource
// qualifiers select on.
//
// Configuration rather than WindowMetrics or Compose's WindowSizeClass (see
// decisions/2026-10-01-size-class-in-socket-assigns.md): it is a field read,
// so this needs no hop to the UI thread; it is already updated when
// onConfigurationChanged runs, on every supported API level (MobBridge's
// pre-API-30 screenInfo path measures the decor view, which has not been
// re-laid out yet at that point); and it needs no Kotlin, so apps generated
// before this change get it from a native rebuild.

const size_class_regular_width_dp: jni.JInt = 600;
const size_class_regular_height_dp: jni.JInt = 480;

const SizeClass = struct { h: [*:0]const u8, v: [*:0]const u8 };

fn sizeClassAxis(dp: jni.JInt, regular_from: jni.JInt) [*:0]const u8 {
    return if (dp >= regular_from) "regular" else "compact";
}

/// The current activity's size class, or null when there is no activity yet or
/// its configuration does not say (screenWidthDp is 0, "undefined").
fn readSizeClass(jenv: *jni.JNIEnv) ?SizeClass {
    const activity = g_activity;
    if (activity == null) return null;

    const activity_cls = jni.getObjectClass(jenv, activity);
    defer jni.deleteLocalRef(jenv, activity_cls);
    const get_resources = jni.getMethodID(jenv, activity_cls, "getResources", "()Landroid/content/res/Resources;");
    if (get_resources == null) {
        jni.exceptionClear(jenv);
        return null;
    }
    const resources = jni.callObjectMethod(jenv, activity, get_resources);
    if (resources == null) {
        jni.exceptionClear(jenv);
        return null;
    }
    defer jni.deleteLocalRef(jenv, resources);

    const resources_cls = jni.getObjectClass(jenv, resources);
    defer jni.deleteLocalRef(jenv, resources_cls);
    const get_config = jni.getMethodID(jenv, resources_cls, "getConfiguration", "()Landroid/content/res/Configuration;");
    if (get_config == null) {
        jni.exceptionClear(jenv);
        return null;
    }
    const config = jni.callObjectMethod(jenv, resources, get_config);
    if (config == null) {
        jni.exceptionClear(jenv);
        return null;
    }
    defer jni.deleteLocalRef(jenv, config);

    const config_cls = jni.getObjectClass(jenv, config);
    defer jni.deleteLocalRef(jenv, config_cls);
    const width_fid = jni.getFieldID(jenv, config_cls, "screenWidthDp", "I");
    const height_fid = jni.getFieldID(jenv, config_cls, "screenHeightDp", "I");
    if (width_fid == null or height_fid == null) {
        jni.exceptionClear(jenv);
        return null;
    }
    const width_dp = jni.getIntField(jenv, config, width_fid);
    const height_dp = jni.getIntField(jenv, config, height_fid);
    if (width_dp <= 0 or height_dp <= 0) return null;

    return .{
        .h = sizeClassAxis(width_dp, size_class_regular_width_dp),
        .v = sizeClassAxis(height_dp, size_class_regular_height_dp),
    };
}

/// size_class/0 — {Horizontal, Vertical} atoms, or `no_window` before an
/// activity is attached. Read at screen mount; changes arrive through
/// notifySizeClass. A field read, not a UI-thread round trip, so it returns
/// promptly and runs on a normal scheduler (iOS's waits on the main thread).
export fn nif_size_class(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    _ = argv;
    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "no_window");
    defer detachIfAttached(attached);
    const sc = readSizeClass(jenv) orelse return erts.atom(env, "no_window");
    return erts.makeTuple(env, .{ erts.enif_make_atom(env, sc.h), erts.enif_make_atom(env, sc.v) });
}

// ── Fold: reserved regions and the hinge (MOB-635) ───────────────────────────
//
// An Android foldable fills the contract iPhone Duo fills (decisions 3 and 5
// of decisions/2026-10-01-fold-aware-layouts.md; the Android answers are its
// MOB-635 addendum). The generated app's MobFold.kt collects Jetpack
// WindowManager's WindowLayoutInfo and the hinge-angle sensor and hands both
// here: mob_notify_window_layout with the window's FoldingFeatures, and
// mob_notify_hinge_angle with each sensor event. fold_mapping.zig turns them
// into the reserved regions and the hinge reading; this keeps them, answers
// reserved_regions/0 and hinge/0 from them, sends {mob_reserved_regions,
// Regions} to the :mob_screen router when the regions change (the router hands
// it to every live screen, as for size class), and puts each new hinge reading
// through every subscribed screen's own throttle (hinge_gate.zig, the rule of
// ios/mob_hinge_gate.h), sending {mob_hinge, Status, AngleRadians} straight to
// the screen. Mob.Screen.Server turns that into {:mob_hinge_change, _}.
//
// One window: Android's router is not bound to a window scene, so the scene a
// subscription names is ignored.
//
// The state is shared by the UI thread (MobFold.kt's callbacks), BEAM
// schedulers (the NIFs) and the trailing-edge thread, and MobFold.kt can report
// before nif_load has run, so it is guarded by a spin lock that needs no
// initialisation rather than an enif mutex. Held, it does bounded state work
// and at most one timerfd_settime syscall; the timer and its thread are made
// before the lock is taken (ensureHingeTimer, from hinge_subscribe), and
// messages are built and sent after it is released.

const MAX_HINGE_SUBSCRIBERS = 256;

const HingeSubscriber = struct {
    used: bool = false,
    pid: erts.ErlNifPid = undefined,
    gate: hinge_gate.Gate = hinge_gate.Gate.init(hinge_gate.min_throttle_ms),
};

const HingeSend = struct {
    pid: erts.ErlNifPid,
    reading: hinge_gate.Reading,
};

var fold_lock = std.atomic.Value(bool).init(false);
// Guarded by fold_lock.
var g_folds: [fold_mapping.max_folds]fold_mapping.Fold = undefined;
var g_fold_count: usize = 0;
var g_fold_density: f64 = 1.0;
// The window's size in pixels, which the regions are clipped to.
var g_window_w: i32 = 0;
var g_window_h: i32 = 0;
var g_fills_display = false;
var g_hinge_degrees: ?f64 = null;
// The window layout was reported since the angle was last forgotten (the
// activity stopped): a reading needs both from the same started period.
var g_layout_fresh = false;
var g_hinge_subscribers: [MAX_HINGE_SUBSCRIBERS]HingeSubscriber = @splat(HingeSubscriber{});
// The trailing-edge timer (a timerfd its own thread blocks on), created at the
// first subscription, and the deadline it is armed for (0: none).
var g_hinge_timer_fd = std.atomic.Value(c_int).init(-1);
var g_hinge_flush_at: i64 = 0;
var hinge_timer_lock = std.atomic.Value(bool).init(false);

fn foldLock() void {
    while (fold_lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
}

fn foldUnlock() void {
    fold_lock.store(false, .release);
}

fn foldRegionsLocked(out: *[fold_mapping.max_folds]fold_mapping.Region) []const fold_mapping.Region {
    var n: usize = 0;
    for (g_folds[0..g_fold_count]) |fold| {
        if (fold_mapping.region(fold, g_fold_density, g_window_w, g_window_h)) |r| {
            out[n] = r;
            n += 1;
        }
    }
    return out[0..n];
}

fn hingeReadingLocked() ?fold_mapping.Reading {
    if (!g_layout_fresh) return null;
    return fold_mapping.reading(g_folds[0..g_fold_count], g_fills_display, g_hinge_degrees);
}

fn sameReading(a: ?fold_mapping.Reading, b: ?fold_mapping.Reading) bool {
    const x = a orelse return b == null;
    const y = b orelse return false;
    return x.status == y.status and x.radians == y.radians;
}

fn gateReading(r: fold_mapping.Reading) hinge_gate.Reading {
    return .{ .status = @backingInt(r.status), .angle = r.radians };
}

fn hingeStatusAtom(env: ?*erts.ErlNifEnv, status: c_int) erts.ERL_NIF_TERM {
    const s: fold_mapping.Status = @fromBackingInt(@intCast(status));
    return erts.enif_make_atom(env, s.atomName().ptr);
}

/// Offer `r` to one subscriber's throttle (lock held). True when it is to be
/// sent now; a held reading arms the trailing-edge timer.
fn offerHingeLocked(sub: *HingeSubscriber, now: i64, r: fold_mapping.Reading) bool {
    const offer = sub.gate.offer(now, gateReading(r));
    if (offer.superseded) event_drops.record(.hinge, .throttled);
    switch (offer.verdict) {
        .send => return true,
        .hold => armHingeFlushLocked(now + offer.wait_ns),
        .same => {},
    }
    return false;
}

/// Offer the window's new reading to every subscriber (lock held); the ones to
/// send now go in `out`.
fn offerHingeToAllLocked(r: fold_mapping.Reading, out: *[MAX_HINGE_SUBSCRIBERS]HingeSend) usize {
    const now = jni.nowNs();
    var n: usize = 0;
    for (&g_hinge_subscribers) |*sub| {
        if (!sub.used) continue;
        if (offerHingeLocked(sub, now, r)) {
            out[n] = .{ .pid = sub.pid, .reading = gateReading(r) };
            n += 1;
        }
    }
    return n;
}

fn forgetHingeLocked(pid: erts.ErlNifPid) void {
    for (&g_hinge_subscribers) |*sub| {
        if (sub.used and erts.enif_compare(sub.pid.pid, pid.pid) == 0) sub.* = .{};
    }
}

/// Send each reading to its screen. A screen that is gone is dropped from the
/// subscribers: one killed without running terminate/2 never unsubscribed.
fn deliverHinge(sends: []const HingeSend) void {
    for (sends) |s| {
        const env = erts.enif_alloc_env() orelse return;
        defer erts.enif_free_env(env);
        const msg = erts.makeTuple(env, .{
            erts.atom(env, "mob_hinge"),
            hingeStatusAtom(env, s.reading.status),
            erts.enif_make_double(env, s.reading.angle),
        });
        var to = s.pid;
        if (erts.enif_send(null, &to, env, msg) == 0) {
            foldLock();
            forgetHingeLocked(s.pid);
            foldUnlock();
        }
    }
}

/// Make sure the trailing edge fires by `deadline` (lock held). Without a
/// timer (its creation failed) a held reading waits for the next one.
fn armHingeFlushLocked(deadline: i64) void {
    if (g_hinge_flush_at != 0 and g_hinge_flush_at <= deadline) return;
    setHingeTimerLocked(deadline);
}

fn setHingeTimerLocked(deadline: i64) void {
    const fd = g_hinge_timer_fd.load(.acquire);
    if (fd < 0) return;
    var spec = std.mem.zeroes(jni.Itimerspec);
    if (deadline != 0) {
        spec.it_value = .{
            .tv_sec = @intCast(@divTrunc(deadline, std.time.ns_per_s)),
            .tv_nsec = @intCast(@mod(deadline, std.time.ns_per_s)),
        };
    }
    // A deadline is recorded only once armed: a failed arm leaves none, so the
    // next held reading tries again.
    if (jni.timerfd_settime(fd, jni.TFD_TIMER_ABSTIME, &spec, null) == 0) {
        g_hinge_flush_at = deadline;
    } else {
        g_hinge_flush_at = 0;
        loge_nif("hinge: timerfd_settime failed (errno {d}); a held reading waits for the next one", .{jni.__errno().*});
    }
}

/// Create the trailing-edge timer and its thread once, outside fold_lock
/// (hinge_subscribe calls it before subscribing: nothing is held without a
/// subscriber). A failure is logged, and the next subscription tries again.
fn ensureHingeTimer() void {
    if (g_hinge_timer_fd.load(.acquire) >= 0) return;
    while (hinge_timer_lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
    defer hinge_timer_lock.store(false, .release);
    if (g_hinge_timer_fd.load(.acquire) >= 0) return;
    const fd = jni.timerfd_create(jni.CLOCK_MONOTONIC, jni.TFD_CLOEXEC);
    if (fd < 0) {
        loge_nif("hinge: timerfd_create failed (errno {d}); held readings wait for the next one", .{jni.__errno().*});
        return;
    }
    var tid: jni.PthreadT = 0;
    if (jni.pthread_create(&tid, null, hingeFlushThread, @ptrFromInt(@as(usize, @intCast(fd)))) != 0) {
        loge_nif("hinge: no trailing-edge thread; held readings wait for the next one", .{});
        _ = jni.close(fd);
        return;
    }
    _ = jni.pthread_detach(tid);
    g_hinge_timer_fd.store(fd, .release);
}

/// The trailing edge, the role ios/mob_nif.m's dispatch_after plays: blocks
/// until the timer is due, sends every held reading that is due, and re-arms
/// for the next one.
fn hingeFlushThread(arg: ?*anyopaque) callconv(.c) ?*anyopaque {
    const fd: c_int = @intCast(@intFromPtr(arg));
    var expirations: u64 = 0;
    while (true) {
        if (jni.read(fd, @ptrCast(&expirations), @sizeOf(u64)) < 0) {
            const errno = jni.__errno().*;
            if (errno == 4) continue; // EINTR
            loge_nif("hinge: trailing-edge timer read failed (errno {d})", .{errno});
            return null;
        }
        flushHinge();
    }
}

fn flushHinge() void {
    var sends: [MAX_HINGE_SUBSCRIBERS]HingeSend = undefined;
    var n: usize = 0;
    foldLock();
    const now = jni.nowNs();
    var next: i64 = 0;
    for (&g_hinge_subscribers) |*sub| {
        if (!sub.used) continue;
        switch (sub.gate.due(now)) {
            .send => |r| {
                sends[n] = .{ .pid = sub.pid, .reading = r };
                n += 1;
            },
            .wait => |w| if (next == 0 or now + w < next) {
                next = now + w;
            },
            .none => {},
        }
    }
    setHingeTimerLocked(next);
    foldUnlock();
    deliverHinge(sends[0..n]);
}

fn regionsTerm(env: ?*erts.ErlNifEnv, regions: []const fold_mapping.Region) erts.ERL_NIF_TERM {
    var items: [fold_mapping.max_folds]erts.ERL_NIF_TERM = undefined;
    const margin_keys = [_]erts.ERL_NIF_TERM{ erts.atom(env, "top"), erts.atom(env, "right"), erts.atom(env, "bottom"), erts.atom(env, "left") };
    const keys = [_]erts.ERL_NIF_TERM{ erts.atom(env, "kind"), erts.atom(env, "frame"), erts.atom(env, "margins"), erts.atom(env, "active") };
    for (regions, 0..) |r, i| {
        const margins = erts.makeMap(env, &margin_keys, &.{
            erts.enif_make_double(env, r.margins.top),
            erts.enif_make_double(env, r.margins.right),
            erts.enif_make_double(env, r.margins.bottom),
            erts.enif_make_double(env, r.margins.left),
        }) orelse return erts.makeList(env, &.{});
        const vals = [_]erts.ERL_NIF_TERM{
            erts.atom(env, "division"),
            erts.makeTuple(env, .{
                erts.enif_make_double(env, r.x),
                erts.enif_make_double(env, r.y),
                erts.enif_make_double(env, r.w),
                erts.enif_make_double(env, r.h),
            }),
            margins,
            erts.enif_make_atom(env, boolAtomName(r.active)),
        };
        items[i] = erts.makeMap(env, &keys, &vals) orelse return erts.makeList(env, &.{});
    }
    return erts.makeList(env, items[0..regions.len]);
}

/// The router hands {mob_reserved_regions, Regions} to every live screen. Before
/// the BEAM has loaded mob_nif there is no router, and screens mounted later
/// read reserved_regions/0 themselves.
fn sendRegionsToRouter(regions: []const fold_mapping.Region) void {
    if (!g_nif_loaded.load(.acquire)) return;
    const env = erts.enif_alloc_env() orelse return;
    defer erts.enif_free_env(env);
    var router: erts.ErlNifPid = undefined;
    if (!whereisRouter(env, &router)) return;
    const msg = erts.makeTuple(env, .{ erts.atom(env, "mob_reserved_regions"), regionsTerm(env, regions) });
    _ = erts.enif_send(null, &router, env, msg);
}

fn sameRegions(a: []const fold_mapping.Region, b: []const fold_mapping.Region) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (x.x != y.x or x.y != y.y or x.w != y.w or x.h != y.h or x.active != y.active) return false;
        if (!std.meta.eql(x.margins, y.margins)) return false;
    }
    return true;
}

/// The window's FoldingFeatures changed, or its configuration did (MobFold.kt
/// reports both). See mob_beam.h.
pub export fn mob_notify_window_layout(folds: ?[*]const i32, int_count: c_int, density: f64, fills_display: c_int) callconv(.c) void {
    mob_notify_window_layout_sized(folds, int_count, density, fills_display, 0, 0);
}

/// mob_notify_window_layout with the window's size in pixels, which each
/// division is clipped to (MOB-636). See mob_beam.h.
pub export fn mob_notify_window_layout_sized(folds: ?[*]const i32, int_count: c_int, density: f64, fills_display: c_int, window_w: c_int, window_h: c_int) callconv(.c) void {
    const ints: []const i32 = if (folds) |p| p[0..@intCast(@max(int_count, 0))] else &.{};
    var unpacked: [fold_mapping.max_folds]fold_mapping.Fold = undefined;
    const count = fold_mapping.unpack(ints, &unpacked);

    var old_buf: [fold_mapping.max_folds]fold_mapping.Region = undefined;
    var new_buf: [fold_mapping.max_folds]fold_mapping.Region = undefined;
    var sends: [MAX_HINGE_SUBSCRIBERS]HingeSend = undefined;
    var n: usize = 0;

    foldLock();
    const old_regions = foldRegionsLocked(&old_buf);
    const old_reading = hingeReadingLocked();
    g_folds = unpacked;
    g_fold_count = count;
    g_fold_density = if (density > 0) density else 1.0;
    g_fills_display = fills_display != 0;
    g_window_w = window_w;
    g_window_h = window_h;
    g_layout_fresh = true;
    const new_regions = foldRegionsLocked(&new_buf);
    const changed = !sameRegions(old_regions, new_regions);
    // Only a changed reading is offered: the angle hasn't moved, so an equal
    // one would only replace a held reading with itself.
    const reading = hingeReadingLocked();
    if (reading) |r| {
        if (!sameReading(old_reading, reading)) n = offerHingeToAllLocked(r, &sends);
    }
    foldUnlock();

    if (changed) sendRegionsToRouter(new_regions);
    deliverHinge(sends[0..n]);
}

/// A hinge-angle sensor event, in degrees, or NaN when MobFold.kt stops
/// listening (the activity stopped): the angle is then unknown until the
/// sensor reports again, so a stale one is never paired with a newer window
/// state. See mob_beam.h.
pub export fn mob_notify_hinge_angle(degrees: f64) callconv(.c) void {
    var sends: [MAX_HINGE_SUBSCRIBERS]HingeSend = undefined;
    var n: usize = 0;
    foldLock();
    const old_reading = hingeReadingLocked();
    if (std.math.isNan(degrees)) {
        g_hinge_degrees = null;
        g_layout_fresh = false;
    } else {
        g_hinge_degrees = degrees;
    }
    const reading = hingeReadingLocked();
    if (reading) |r| {
        if (!sameReading(old_reading, reading)) n = offerHingeToAllLocked(r, &sends);
    }
    foldUnlock();
    deliverHinge(sends[0..n]);
}

/// The window's active division (fold_mapping.activeDivision): its frame,
/// window-relative in dp and margins included, in `out` as x, y, width,
/// height. 1 when there is one, 0 while none is active (flat, no fold, or
/// nothing reported yet). The generated app's MobFold.kt asks after every
/// report, so the screen root and `<Arrangement>` keep clear of the same band
/// `assigns.reserved_regions` holds (MOB-636). See mob_beam.h.
pub export fn mob_active_division(out: *[4]f64) callconv(.c) c_int {
    var buf: [fold_mapping.max_folds]fold_mapping.Region = undefined;
    foldLock();
    const division = fold_mapping.activeDivision(foldRegionsLocked(&buf));
    foldUnlock();
    const d = division orelse return 0;
    out.* = .{ d.x, d.y, d.w, d.h };
    return 1;
}

/// reserved_regions/0 — the window's folds as `:division` regions (see
/// fold_mapping.zig), `[]` on a device without a fold, on a foldable's cover
/// display, and before MobFold.kt has reported (an app generated before
/// mob_new added it reports nothing). A change reaches screens through the
/// router.
export fn nif_reserved_regions(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    _ = argv;
    var buf: [fold_mapping.max_folds]fold_mapping.Region = undefined;
    foldLock();
    const regions = foldRegionsLocked(&buf);
    foldUnlock();
    return regionsTerm(env, regions);
}

/// hinge/0 — {Status, AngleRadians}, or nil with no reading: no hinge-angle
/// sensor, a window that can't tell (split screen, letterboxed, another
/// display), or nothing reported yet. See fold_mapping.reading.
export fn nif_hinge(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    _ = argv;
    foldLock();
    const reading = hingeReadingLocked();
    foldUnlock();
    const r = reading orelse return erts.atom(env, "nil");
    return erts.makeTuple(env, .{
        erts.enif_make_atom(env, r.status.atomName().ptr),
        erts.enif_make_double(env, r.radians),
    });
}

/// hinge_subscribe(SceneId | nil, ThrottleMs) — subscribe the calling process
/// to the hinge, replacing any subscription it had; the current reading, if
/// there is one, is sent at once. ok, or {error, too_many_subscribers} when
/// MAX_HINGE_SUBSCRIBERS live screens already subscribe.
export fn nif_hinge_subscribe(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    var throttle_ms: c_int = 0;
    if (erts.enif_get_int(env, argv[1], &throttle_ms) == 0 or throttle_ms < hinge_gate.min_throttle_ms)
        return erts.badarg(env);
    var pid: erts.ErlNifPid = undefined;
    if (erts.enif_self(env, &pid) == null) return erts.badarg(env);
    ensureHingeTimer();

    var sends: [1]HingeSend = undefined;
    var n: usize = 0;
    foldLock();
    forgetHingeLocked(pid);
    const slot = freeHingeSlotLocked(env) orelse {
        foldUnlock();
        loge_nif("hinge: {d} screens already subscribe; this one gets nothing", .{MAX_HINGE_SUBSCRIBERS});
        return erts.errorTuple(env, erts.atom(env, "too_many_subscribers"));
    };
    slot.* = .{ .used = true, .pid = pid, .gate = hinge_gate.Gate.init(throttle_ms) };
    if (hingeReadingLocked()) |r| {
        if (offerHingeLocked(slot, jni.nowNs(), r)) {
            sends[0] = .{ .pid = pid, .reading = gateReading(r) };
            n = 1;
        }
    }
    foldUnlock();
    deliverHinge(sends[0..n]);
    return erts.ok(env);
}

/// A free subscriber slot; when none is, the slots of screens that died
/// without unsubscribing (and were never sent to since) are freed first.
fn freeHingeSlotLocked(env: ?*erts.ErlNifEnv) ?*HingeSubscriber {
    for (&g_hinge_subscribers) |*sub| if (!sub.used) return sub;
    var freed: ?*HingeSubscriber = null;
    for (&g_hinge_subscribers) |*sub| {
        if (erts.enif_is_process_alive(env, &sub.pid) == 0) {
            sub.* = .{};
            freed = sub;
        }
    }
    return freed;
}

/// hinge_unsubscribe/0 — the calling process gets no more readings. One already
/// sent can still arrive; Mob.Screen.Server drops it.
export fn nif_hinge_unsubscribe(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    _ = argv;
    var pid: erts.ErlNifPid = undefined;
    if (erts.enif_self(env, &pid) == null) return erts.badarg(env);
    foldLock();
    forgetHingeLocked(pid);
    foldUnlock();
    return erts.ok(env);
}

/// Send {:mob_size_class, H, V} to the :mob_screen router, which hands it to
/// every live screen. Sent on every configuration change and on every activity
/// (re)creation; screens drop a value they already hold, so a change that did
/// not move the class costs one message. Before the BEAM has loaded mob_nif
/// there is no router to tell, and screens mounted later read it themselves.
fn notifySizeClass() void {
    if (!g_nif_loaded.load(.acquire)) return;
    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return;
    defer detachIfAttached(attached);
    const sc = readSizeClass(jenv) orelse return;

    const env = erts.enif_alloc_env() orelse return;
    defer erts.enif_free_env(env);
    var router: erts.ErlNifPid = undefined;
    if (!whereisRouter(env, &router)) return;
    const msg = erts.makeTuple(env, .{
        erts.atom(env, "mob_size_class"),
        erts.enif_make_atom(env, sc.h),
        erts.enif_make_atom(env, sc.v),
    });
    _ = erts.enif_send(null, &router, env, msg);
}

// ── Network connectivity ─────────────────────────────────────────────────────
//
// Last-known connectivity, updated by mob_send_connectivity_changed (pushed
// from the template's ConnectivityManager.NetworkCallback via beam_jni.c).
// device_network_state/0 returns this; defaults to offline until the first
// callback fires (which happens on registration at app start).
// Transport is cached as an int code, NOT the incoming string pointer: the
// JNI string from beam_jni.c is released as soon as the trampoline returns, so
// storing that pointer would dangle and the query would read freed memory. The
// atom is always derived from a static literal (mirrors the iOS int-code path).
// 0 none, 1 wifi, 2 cellular, 3 wired, 4 other.
// Atomic to match the iOS half of this feature: written on the JNI callback
// thread, read on a BEAM scheduler thread in nif_device_network_state. Monotonic
// is sufficient — the fields are independent and the snapshot is
// eventually-consistent.
var g_net_online = std.atomic.Value(bool).init(false);
var g_net_transport = std.atomic.Value(c_int).init(0);
var g_net_expensive = std.atomic.Value(bool).init(false);
var g_net_validated = std.atomic.Value(bool).init(false);

fn boolAtomName(b: bool) [*:0]const u8 {
    return if (b) "true" else "false";
}

fn transportCode(name: [*:0]const u8) c_int {
    const s = std.mem.sliceTo(name, 0);
    if (std.mem.eql(u8, s, "wifi")) return 1;
    if (std.mem.eql(u8, s, "cellular")) return 2;
    if (std.mem.eql(u8, s, "wired")) return 3;
    if (std.mem.eql(u8, s, "other")) return 4;
    return 0;
}

fn transportAtomName(code: c_int) [*:0]const u8 {
    return switch (code) {
        1 => "wifi",
        2 => "cellular",
        3 => "wired",
        4 => "other",
        else => "none",
    };
}

// Builds %{online, transport, expensive, validated, constrained}. `constrained`
// is always :unavailable on Android — NetworkCapabilities has no per-network
// Low-Data-Mode equivalent (iOS nw_path_is_constrained). `validated` is
// Android's real-internet-reachability probe (NET_CAPABILITY_VALIDATED).
fn networkStateMap(
    env: ?*erts.ErlNifEnv,
    online: bool,
    transport_code: c_int,
    expensive: bool,
    validated: bool,
) erts.ERL_NIF_TERM {
    const keys = [_]erts.ERL_NIF_TERM{
        erts.enif_make_atom(env, "online"),
        erts.enif_make_atom(env, "transport"),
        erts.enif_make_atom(env, "expensive"),
        erts.enif_make_atom(env, "validated"),
        erts.enif_make_atom(env, "constrained"),
    };
    const vals = [_]erts.ERL_NIF_TERM{
        erts.enif_make_atom(env, boolAtomName(online)),
        erts.enif_make_atom(env, transportAtomName(transport_code)),
        erts.enif_make_atom(env, boolAtomName(expensive)),
        erts.enif_make_atom(env, boolAtomName(validated)),
        erts.enif_make_atom(env, "unavailable"),
    };
    return erts.makeMap(env, &keys, &vals) orelse erts.enif_make_atom(env, "nil");
}

/// Called from beam_jni.c's `Java_..._MobBridge_nativeNotifyConnectivity` when
/// the template's ConnectivityManager.NetworkCallback fires. `online`/`expensive`/
/// `validated` are 0/1; `transport` is "wifi" | "cellular" | "wired" | "other" |
/// "none". (Companion Kotlin hook ships in the mob_new template.)
pub export fn mob_send_connectivity_changed(
    online: c_int,
    transport: ?[*:0]const u8,
    expensive: c_int,
    validated: c_int,
) callconv(.c) void {
    const new_online = online != 0;
    const new_transport = transportCode(transport orelse "none");
    const new_expensive = expensive != 0;
    const new_validated = validated != 0;
    // Only emit when the exposed snapshot changed; onCapabilitiesChanged also
    // fires on bandwidth/signal updates. Cache is refreshed either way so the
    // synchronous query stays current.
    const changed = new_online != g_net_online.load(.monotonic) or
        new_transport != g_net_transport.load(.monotonic) or
        new_expensive != g_net_expensive.load(.monotonic) or
        new_validated != g_net_validated.load(.monotonic);
    g_net_online.store(new_online, .monotonic);
    g_net_transport.store(new_transport, .monotonic);
    g_net_expensive.store(new_expensive, .monotonic);
    g_net_validated.store(new_validated, .monotonic);
    if (!changed) return;
    if (!g_device_dispatcher_set) return;
    const env = erts.enif_alloc_env() orelse return;
    defer erts.enif_free_env(env);
    const payload = networkStateMap(env, new_online, new_transport, new_expensive, new_validated);
    const msg = erts.makeTuple(env, .{
        erts.enif_make_atom(env, "mob_device"),
        erts.enif_make_atom(env, "connectivity_changed"),
        payload,
    });
    var pid = g_device_dispatcher_pid;
    _ = erts.enif_send(null, &pid, env, msg);
}

// Map a lock atom (+ :unspecified for unlock) to an Android
// ActivityInfo.SCREEN_ORIENTATION_* constant.
fn androidOrientationConst(name: []const u8) c_int {
    if (std.mem.eql(u8, name, "portrait")) return 1; // PORTRAIT
    if (std.mem.eql(u8, name, "portrait_upside_down")) return 9; // REVERSE_PORTRAIT
    if (std.mem.eql(u8, name, "landscape")) return 6; // SENSOR_LANDSCAPE (either side)
    if (std.mem.eql(u8, name, "landscape_left")) return 0; // LANDSCAPE
    if (std.mem.eql(u8, name, "landscape_right")) return 8; // REVERSE_LANDSCAPE
    return -1; // UNSPECIFIED -> unlock
}

// nif_device_keep_awake/1 — pass the boolean atom `true`/`false` to
// MobBridge.keepAwake(Int) (1 = keep on). No-op if the app's bridge predates
// the method (cacheOptional + null guard).
export fn nif_device_keep_awake(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    var buf: [8]u8 = @splat(0);
    _ = erts.enif_get_atom(env, argv[0], &buf, buf.len, erts.ERL_NIF_LATIN1);
    const on: jni.JInt = if (std.mem.eql(u8, std.mem.sliceTo(&buf, 0), "true")) 1 else 0;

    if (Bridge.keep_awake == null) return notLoaded(env);
    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "error");
    defer detachIfAttached(attached);
    jenv.*.CallStaticVoidMethod.?(jenv, Bridge.cls, Bridge.keep_awake, on);
    return erts.ok(env);
}

export fn nif_device_set_dispatcher(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    var pid: erts.ErlNifPid = undefined;
    if (erts.enif_get_local_pid(env, argv[0], &pid) == 0) return erts.badarg(env);
    g_device_dispatcher_pid = pid;
    g_device_dispatcher_set = true;
    return erts.ok(env);
}

export fn nif_device_battery_state(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    _ = argv;
    var status: i32 = std.math.minInt(i32);
    var capacity: i32 = std.math.minInt(i32);
    readBattery(&status, &capacity);
    return erts.makeTuple(env, .{
        erts.enif_make_atom(env, battery.stateAtom(status)),
        erts.enif_make_int(env, battery.percent(capacity)),
    });
}

// context.getSystemService("batterymanager").getIntProperty(STATUS / CAPACITY).
// Leaves the outputs untouched (unknown) when there's no activity or JNI fails.
fn readBattery(status: *i32, capacity: *i32) void {
    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return;
    defer detachIfAttached(attached);
    const ctx = applicationContext(jenv) orelse return;
    defer jni.deleteLocalRef(jenv, ctx);

    const ctx_cls = jni.getObjectClass(jenv, ctx);
    defer jni.deleteLocalRef(jenv, ctx_cls);
    const get_service = jni.getMethodID(jenv, ctx_cls, "getSystemService", "(Ljava/lang/String;)Ljava/lang/Object;");
    if (get_service == null) return jni.exceptionClear(jenv);
    const name = jni.newStringUTF(jenv, "batterymanager");
    if (name == null) return jni.exceptionClear(jenv);
    defer jni.deleteLocalRef(jenv, name);
    const bm = callObjWithObj(jenv, ctx, get_service, name);
    if (bm == null) return jni.exceptionClear(jenv);
    defer jni.deleteLocalRef(jenv, bm);

    const bm_cls = jni.getObjectClass(jenv, bm);
    defer jni.deleteLocalRef(jenv, bm_cls);
    const get_prop = jni.getMethodID(jenv, bm_cls, "getIntProperty", "(I)I");
    if (get_prop == null) return jni.exceptionClear(jenv);
    // getIntProperty can rethrow a dead system server. Never make the next JNI
    // call with an exception pending, and treat a throw as "unknown".
    status.* = callIntWithInt(jenv, bm, get_prop, battery.property_status);
    if (takeException(jenv)) status.* = std.math.minInt(i32);
    capacity.* = callIntWithInt(jenv, bm, get_prop, battery.property_capacity);
    if (takeException(jenv)) capacity.* = std.math.minInt(i32);
}

// Clears a pending Java exception; true if there was one.
fn takeException(env: *jni.JNIEnv) bool {
    const ExceptionOccurred = fn (*jni.JNIEnv) callconv(.c) jni.JObject;
    const occurred: *const ExceptionOccurred = @ptrCast(@alignCast(env.*.ExceptionOccurred.?));
    const exc = occurred(env);
    if (exc == null) return false;
    jni.exceptionClear(env);
    jni.deleteLocalRef(env, exc);
    return true;
}

// Build.<field> / Build.VERSION.<field> as a binary; "" when unavailable.
fn buildStringField(env: ?*erts.ErlNifEnv, class: [*:0]const u8, field: [*:0]const u8) erts.ERL_NIF_TERM {
    const empty = cstrToBin(env, "", 0);
    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return empty;
    defer detachIfAttached(attached);
    const cls = jni.findClass(jenv, class);
    if (cls == null) {
        jni.exceptionClear(jenv);
        return empty;
    }
    defer jni.deleteLocalRef(jenv, cls);
    const GetStaticFieldID = fn (*jni.JNIEnv, jni.JClass, [*:0]const u8, [*:0]const u8) callconv(.c) jni.JFieldID;
    const GetStaticObjectField = fn (*jni.JNIEnv, jni.JClass, jni.JFieldID) callconv(.c) jni.JObject;
    const get_fid: *const GetStaticFieldID = @ptrCast(@alignCast(jenv.*.GetStaticFieldID.?));
    const get_obj: *const GetStaticObjectField = @ptrCast(@alignCast(jenv.*.GetStaticObjectField.?));
    const fid = get_fid(jenv, cls, field, "Ljava/lang/String;");
    if (fid == null) {
        jni.exceptionClear(jenv);
        return empty;
    }
    const js = get_obj(jenv, cls, fid);
    if (js == null) return empty;
    defer jni.deleteLocalRef(jenv, js);
    const utf = jni.getStringUTFChars(jenv, js) orelse {
        jni.exceptionClear(jenv);
        return empty;
    };
    defer jni.releaseStringUTFChars(jenv, js, utf);
    return cstrToBin(env, utf, std.mem.span(utf).len);
}

export fn nif_device_thermal_state(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    _ = argv;
    // TODO(android): PowerManager.getCurrentThermalStatus() (API 29+).
    return erts.atom(env, "nominal");
}

export fn nif_device_network_state(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    _ = argv;
    // Partial getter (like the other Android device queries): returns the last
    // snapshot pushed by mob_send_connectivity_changed; offline until then.
    return networkStateMap(
        env,
        g_net_online.load(.monotonic),
        g_net_transport.load(.monotonic),
        g_net_expensive.load(.monotonic),
        g_net_validated.load(.monotonic),
    );
}

export fn nif_device_low_power_mode(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    _ = argv;
    // TODO(android): PowerManager.isPowerSaveMode().
    return erts.atom(env, "false");
}

export fn nif_device_foreground(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    _ = argv;
    return if (g_app_active.active()) erts.atom(env, "true") else erts.atom(env, "false");
}

// runtime_ready/0 — Mob.App.mark_ready/0: the app's on_start/0 ran, so a
// background entry point waiting in MobRuntime.awaitReady can deliver (MOB-638).
export fn nif_runtime_ready(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    _ = argv;
    mob_runtime_mark_ready();
    return erts.ok(env);
}

export fn nif_device_os_version(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    _ = argv;
    return buildStringField(env, "android/os/Build$VERSION", "RELEASE");
}

export fn nif_device_app_version(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    _ = argv;
    const nil = erts.atom(env, "nil");
    // The application context: there may be no activity (MOB-638).
    const context = g_app_context orelse return nil;
    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return nil;
    defer detachIfAttached(attached);

    const context_cls = jni.getObjectClass(jenv, context);
    defer jni.deleteLocalRef(jenv, context_cls);
    const get_pm = jni.getMethodID(jenv, context_cls, "getPackageManager", "()Landroid/content/pm/PackageManager;");
    const get_name = jni.getMethodID(jenv, context_cls, "getPackageName", "()Ljava/lang/String;");
    if (get_pm == null or get_name == null) {
        jni.exceptionClear(jenv);
        return nil;
    }

    const pm = jni.callObjectMethod(jenv, context, get_pm);
    if (pm == null) {
        jni.exceptionClear(jenv);
        return nil;
    }
    defer jni.deleteLocalRef(jenv, pm);
    const pkg = jni.callObjectMethod(jenv, context, get_name);
    if (pkg == null) {
        jni.exceptionClear(jenv);
        return nil;
    }
    defer jni.deleteLocalRef(jenv, pkg);

    const pm_cls = jni.getObjectClass(jenv, pm);
    defer jni.deleteLocalRef(jenv, pm_cls);
    const get_info = jni.getMethodID(jenv, pm_cls, "getPackageInfo", "(Ljava/lang/String;I)Landroid/content/pm/PackageInfo;");
    if (get_info == null) {
        jni.exceptionClear(jenv);
        return nil;
    }
    // Throws NameNotFoundException on failure; the null check covers it.
    const info = callObjWithObjInt(jenv, pm, get_info, pkg, 0);
    if (info == null) {
        jni.exceptionClear(jenv);
        return nil;
    }
    defer jni.deleteLocalRef(jenv, info);

    const info_cls = jni.getObjectClass(jenv, info);
    defer jni.deleteLocalRef(jenv, info_cls);
    const version_fid = jni.getFieldID(jenv, info_cls, "versionName", "Ljava/lang/String;");
    if (version_fid == null) {
        jni.exceptionClear(jenv);
        return nil;
    }
    return jstringToBin(env, jenv, jni.getObjectField(jenv, info, version_fid));
}

export fn nif_device_model(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    _ = argv;
    // Build.MODEL is the end-user-visible name ("Pixel 8", "moto g power (2021)").
    return buildStringField(env, "android/os/Build", "MODEL");
}

export fn nif_device_orientation(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    _ = argv;
    // Partial getter (like the other Android device queries): returns the last
    // orientation reported via onConfigurationChanged; "portrait" until then.
    return erts.enif_make_atom(env, orientationAtomName(g_last_orientation.load(.monotonic)));
}

export fn nif_device_lock_orientation(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    var buf: [32]u8 = undefined;
    if (erts.enif_get_atom(env, argv[0], &buf, buf.len, erts.ERL_NIF_LATIN1) == 0)
        return erts.badarg(env);
    const code = androidOrientationConst(std.mem.sliceTo(&buf, 0));

    if (Bridge.orientation_lock == null) return notLoaded(env);
    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "error");
    defer detachIfAttached(attached);
    jenv.*.CallStaticVoidMethod.?(jenv, Bridge.cls, Bridge.orientation_lock, @as(jni.JInt, code));
    return erts.ok(env);
}

// ── Mob.Peripheral.VendorUsb NIFs ────────────────────────────────────────
//
// Thin wrappers over MobBridge's @JvmStatic vendor_usb_* methods. Each
// runs on the caller's BEAM scheduler, dispatches to Kotlin via the
// cached jmethodID, and returns :ok. Results (devices listed, permission
// granted, read chunks, etc.) flow back asynchronously via the
// mob_deliver_vendor_usb_* exports above, which Kotlin invokes from its
// USB receiver / reader thread through the beam_jni.c thunks.
//
// bulk_write and control_transfer copy their bytes into a Java byte[] and
// return; Kotlin queues the transfer on the session's own thread. Only
// stop_reading waits, for the reads still with the kernel to come back, so
// it alone runs on a dirty IO scheduler.

/// Mob.VendorUsb checks payload sizes before calling; these bounds keep a
/// direct :mob_nif call from overflowing the jsize below.
const vendor_usb_max_write_bytes = 16 * 1024;
const vendor_usb_max_control_bytes = 4096;

/// Sentinel-style guard: if `method` is null (MobBridge.kt doesn't have
/// the matching vendor_usb_* @JvmStatic), send a single
/// `{:peripheral, :vendor_usb, :error, nil, :unsupported}` to the caller
/// and short-circuit the NIF with :ok. Mirrors the iOS stub behaviour so
/// downstream code paths look the same whether the user is on iOS or an
/// Android app generated from an older mob_new template.
fn vendorUsbUnsupported(env: ?*erts.ErlNifEnv) erts.ERL_NIF_TERM {
    var pid: erts.ErlNifPid = undefined;
    _ = erts.enif_self(env, &pid);
    const msg_env = erts.enif_alloc_env() orelse return erts.ok(env);
    defer erts.enif_free_env(msg_env);
    const msg = erts.makeTuple(msg_env, .{
        erts.atom(msg_env, "peripheral"),
        erts.atom(msg_env, "vendor_usb"),
        erts.atom(msg_env, "error"),
        erts.atom(msg_env, "nil"),
        erts.atom(msg_env, "unsupported"),
    });
    _ = erts.enif_send(null, &pid, msg_env, msg);
    return erts.ok(env);
}

export fn nif_vendor_usb_list_devices(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    if (Bridge.vendor_usb_list_devices == null) return vendorUsbUnsupported(env);
    const bin = getBinOrIolist(env, argv[0]) orelse return erts.badarg(env);
    const json = binToCString(bin) orelse return erts.atom(env, "error");
    defer freeCString(json);
    var pid: erts.ErlNifPid = undefined;
    _ = erts.enif_self(env, &pid);
    return callBridgePidStr(env, Bridge.vendor_usb_list_devices, pid, json);
}

export fn nif_vendor_usb_request_permission(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    if (Bridge.vendor_usb_request_permission == null) return vendorUsbUnsupported(env);
    const bin = getBinOrIolist(env, argv[0]) orelse return erts.badarg(env);
    const ref = binToCString(bin) orelse return erts.atom(env, "error");
    defer freeCString(ref);
    var pid: erts.ErlNifPid = undefined;
    _ = erts.enif_self(env, &pid);
    return callBridgePidStr(env, Bridge.vendor_usb_request_permission, pid, ref);
}

export fn nif_vendor_usb_open(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    if (Bridge.vendor_usb_open == null) return vendorUsbUnsupported(env);
    const bin = getBinOrIolist(env, argv[0]) orelse return erts.badarg(env);
    const json = binToCString(bin) orelse return erts.atom(env, "error");
    defer freeCString(json);
    var pid: erts.ErlNifPid = undefined;
    _ = erts.enif_self(env, &pid);
    return callBridgePidStr(env, Bridge.vendor_usb_open, pid, json);
}

export fn nif_vendor_usb_bulk_write(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    if (Bridge.vendor_usb_bulk_write == null) return vendorUsbUnsupported(env);
    var session: c_int = 0;
    if (erts.enif_get_int(env, argv[0], &session) == 0) return erts.badarg(env);
    const bin = getBinOrIolist(env, argv[1]) orelse return erts.badarg(env);
    if (bin.size > vendor_usb_max_write_bytes) return erts.badarg(env);
    var timeout_ms: c_int = 1000;
    if (erts.enif_get_int(env, argv[2], &timeout_ms) == 0) return erts.badarg(env);

    var pid: erts.ErlNifPid = undefined;
    _ = erts.enif_self(env, &pid);

    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "error");
    defer detachIfAttached(attached);

    // Copy the bytes into a fresh Java `byte[]` so Kotlin can hand it to
    // UsbDeviceConnection.bulkTransfer without re-resolving the BEAM
    // binary. SetByteArrayRegion is a straight memcpy; the byte[]
    // outlives this NIF call but Kotlin will let it GC once the bulk
    // transfer returns.
    const size: jni.JSize = @intCast(bin.size);
    const jbytes = jni.newByteArray(jenv, size);
    if (jbytes != null) {
        // BEAM stores binary contents as unsigned bytes; JNI's byte[] is
        // signed (jbyte = int8_t). A bit-for-bit copy is fine — the
        // signed/unsigned distinction is irrelevant for bulk I/O bytes.
        jni.setByteArrayRegion(jenv, jbytes, 0, size, @ptrCast(bin.data));
        jenv.*.CallStaticVoidMethod.?(
            jenv,
            Bridge.cls,
            Bridge.vendor_usb_bulk_write,
            pidToJlong(pid),
            @as(jni.JInt, session),
            jbytes,
            @as(jni.JInt, timeout_ms),
        );
        jni.deleteLocalRef(jenv, jbytes);
    }
    return erts.ok(env);
}

export fn nif_vendor_usb_control_transfer(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    if (Bridge.vendor_usb_control_transfer == null) return vendorUsbUnsupported(env);
    // session, request type, request, value, index, then length and timeout
    // on the other side of the data.
    var ints: [7]c_int = undefined;
    for ([_]usize{ 0, 1, 2, 3, 4, 6, 7 }, 0..) |arg, i| {
        if (erts.enif_get_int(env, argv[arg], &ints[i]) == 0) return erts.badarg(env);
    }
    const bin = getBinOrIolist(env, argv[5]) orelse return erts.badarg(env);
    if (bin.size > vendor_usb_max_control_bytes) return erts.badarg(env);

    var pid: erts.ErlNifPid = undefined;
    _ = erts.enif_self(env, &pid);

    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "error");
    defer detachIfAttached(attached);

    const size: jni.JSize = @intCast(bin.size);
    const jbytes = jni.newByteArray(jenv, size) orelse return erts.atom(env, "error");
    defer jni.deleteLocalRef(jenv, jbytes);
    jni.setByteArrayRegion(jenv, jbytes, 0, size, @ptrCast(bin.data));
    jenv.*.CallStaticVoidMethod.?(
        jenv,
        Bridge.cls,
        Bridge.vendor_usb_control_transfer,
        pidToJlong(pid),
        @as(jni.JInt, ints[0]),
        @as(jni.JInt, ints[1]),
        @as(jni.JInt, ints[2]),
        @as(jni.JInt, ints[3]),
        @as(jni.JInt, ints[4]),
        jbytes,
        @as(jni.JInt, ints[5]),
        @as(jni.JInt, ints[6]),
    );
    return erts.ok(env);
}

export fn nif_vendor_usb_start_reading(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    if (Bridge.vendor_usb_start_reading == null) return vendorUsbUnsupported(env);
    var session: c_int = 0;
    if (erts.enif_get_int(env, argv[0], &session) == 0) return erts.badarg(env);
    var chunk_bytes: c_int = 4096;
    if (erts.enif_get_int(env, argv[1], &chunk_bytes) == 0) return erts.badarg(env);

    var pid: erts.ErlNifPid = undefined;
    _ = erts.enif_self(env, &pid);

    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "error");
    defer detachIfAttached(attached);

    jenv.*.CallStaticVoidMethod.?(
        jenv,
        Bridge.cls,
        Bridge.vendor_usb_start_reading,
        pidToJlong(pid),
        @as(jni.JInt, session),
        @as(jni.JInt, chunk_bytes),
    );
    return erts.ok(env);
}

export fn nif_vendor_usb_stop_reading(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    if (Bridge.vendor_usb_stop_reading == null) return vendorUsbUnsupported(env);
    var session: c_int = 0;
    if (erts.enif_get_int(env, argv[0], &session) == 0) return erts.badarg(env);

    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "error");
    defer detachIfAttached(attached);

    jenv.*.CallStaticVoidMethod.?(
        jenv,
        Bridge.cls,
        Bridge.vendor_usb_stop_reading,
        @as(jni.JInt, session),
    );
    return erts.ok(env);
}

export fn nif_vendor_usb_close(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    if (Bridge.vendor_usb_close == null) return vendorUsbUnsupported(env);
    var session: c_int = 0;
    if (erts.enif_get_int(env, argv[0], &session) == 0) return erts.badarg(env);

    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "error");
    defer detachIfAttached(attached);

    jenv.*.CallStaticVoidMethod.?(
        jenv,
        Bridge.cls,
        Bridge.vendor_usb_close,
        @as(jni.JInt, session),
    );
    return erts.ok(env);
}

// ── Mob.PostMortem.IOS — MetricKit drain (iOS-only, Android stub) ────────
//
// The MetricKit channel is iOS-only; the equivalent Android substrate is
// `ApplicationExitInfo`, whose ingest is nif_post_mortem_android_drain
// below. This stub exists so the shared `mob_nif.erl`
// `-nifs([post_mortem_ios_drain/0])` declaration resolves on Android
// without the loader raising. Returns [] unconditionally — the Elixir
// side (Mob.PostMortem.IOS.sweep/0) also gates on
// `Mob.PostMortem.platform() == :ios` before it even calls this, so a
// well-formed caller never reaches here on Android.
export fn nif_post_mortem_ios_drain(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    _ = argv;
    return erts.makeList(env, &.{});
}

// ── Mob.PostMortem.Android — ApplicationExitInfo drain (MOB-180) ─────────
//
// ActivityManager.getHistoricalProcessExitReasons returns the OS-held
// history of process exits — ANRs, crashes, OOMs, user-kills — that
// this app's process has recorded across reboots. We pull it on demand
// and hand each entry to the BEAM as an Elixir map. The Elixir side
// (Mob.PostMortem.Android.sweep/0) then builds capsules via
// Mob.Defect.emit_appexit_reason/1.
//
// **Availability.** Requires API 30 (Android 11). The Zig call checks
// `Build.VERSION.SDK_INT` at runtime and returns [] on anything older,
// so a debug build on an emulator ≤ API 29 does not raise.
//
// **Architectural choice.** All native access is through this NIF —
// no MobBridge.kt template addition. MobBridge is app-owned and never
// regenerated per `project_mob_plugin_permissions_host_drift`: a
// template-addition would silently degrade to [] on every existing app,
// exactly the wrong shape for a passive framework observability
// feature. Pure JNI from mob-side works on every app the moment they
// bump mob.
//
// **Persistent marker.** ApplicationExitInfo history survives across
// app reboots — a fresh install would otherwise re-emit every historic
// crash on first sweep, and every boot after would re-emit them again.
// We persist the most-recent-seen exit timestamp to
// `<filesDir>/mob_post_mortem_appexit_marker.txt` and filter the OS
// list to entries strictly newer than that. First sweep on a fresh
// install still emits the current history (that is the point); every
// subsequent sweep emits only what accumulated since.
//
// **Redaction.** The emitted map carries: reason code (numeric enum),
// process name (normally the app's package; not user data), OS-generated
// description (a short string like "remote process crash"; not
// app-controlled), pid, and timestamp. NOT included: trace file
// contents (an ANR's trace can carry app strings — same discipline as
// the receipt module; a follow-up phase can add it with per-capsule
// truncation).

// Android ApplicationExitInfo.REASON_* constants (public SDK API).
// Hard-coded rather than reflected so a stale device with an odd
// system image cannot desync us — these values are stable across
// every Android 11+ release.
const AEI_REASON_UNKNOWN: i32 = 0;
const AEI_REASON_EXIT_SELF: i32 = 1;
const AEI_REASON_SIGNALED: i32 = 2;
const AEI_REASON_LOW_MEMORY: i32 = 3;
const AEI_REASON_CRASH: i32 = 4;
const AEI_REASON_CRASH_NATIVE: i32 = 5;
const AEI_REASON_ANR: i32 = 6;
const AEI_REASON_INITIALIZATION_FAILURE: i32 = 7;
const AEI_REASON_PERMISSION_CHANGE: i32 = 8;
const AEI_REASON_EXCESSIVE_RESOURCE_USAGE: i32 = 9;
const AEI_REASON_USER_REQUESTED: i32 = 10;
const AEI_REASON_USER_STOPPED: i32 = 11;
const AEI_REASON_DEPENDENCY_DIED: i32 = 12;
const AEI_REASON_OTHER: i32 = 13;
const AEI_REASON_FREEZER: i32 = 14;

// JNI method-call signatures we need beyond what mob_zig.zig types.
//
// The JNI `Call*Method` slots are variadic in C, and the ones we need
// here are `?*anyopaque` or arity-mismatched in `mob_zig.zig`. Cast
// the raw slot to a concrete arity per call site — Zig cannot call a
// variadic function pointer with a fixed argument count directly, so
// this cast is the standard idiom. The `mob_zig.zig` `callObjectMethod`
// helper covers arity 0; the helpers below cover arities we hit in
// this NIF.

const CallIntMethodNoArgs = fn (env: *jni.JNIEnv, obj: jni.JObject, mid: jni.JMethodID) callconv(.c) jni.JInt;
const CallLongMethodNoArgs = fn (env: *jni.JNIEnv, obj: jni.JObject, mid: jni.JMethodID) callconv(.c) i64;
const CallObjOneObj = fn (env: *jni.JNIEnv, obj: jni.JObject, mid: jni.JMethodID, a: jni.JObject) callconv(.c) jni.JObject;
const CallObjOneInt = fn (env: *jni.JNIEnv, obj: jni.JObject, mid: jni.JMethodID, a: jni.JInt) callconv(.c) jni.JObject;
const CallObjObjIntInt = fn (env: *jni.JNIEnv, obj: jni.JObject, mid: jni.JMethodID, a: jni.JObject, b: jni.JInt, c: jni.JInt) callconv(.c) jni.JObject;
const CallObjObjInt = fn (env: *jni.JNIEnv, obj: jni.JObject, mid: jni.JMethodID, a: jni.JObject, b: jni.JInt) callconv(.c) jni.JObject;

inline fn callIntNoArgs(env: *jni.JNIEnv, obj: jni.JObject, mid: jni.JMethodID) jni.JInt {
    const fptr: *const CallIntMethodNoArgs = @ptrCast(@alignCast(env.*.CallIntMethod.?));
    return fptr(env, obj, mid);
}

inline fn callLongNoArgs(env: *jni.JNIEnv, obj: jni.JObject, mid: jni.JMethodID) i64 {
    const fptr: *const CallLongMethodNoArgs = @ptrCast(@alignCast(env.*.CallLongMethod.?));
    return fptr(env, obj, mid);
}

const CallIntMethodOneInt = fn (env: *jni.JNIEnv, obj: jni.JObject, mid: jni.JMethodID, a: jni.JInt) callconv(.c) jni.JInt;

inline fn callIntWithInt(env: *jni.JNIEnv, obj: jni.JObject, mid: jni.JMethodID, a: jni.JInt) jni.JInt {
    const fptr: *const CallIntMethodOneInt = @ptrCast(@alignCast(env.*.CallIntMethod.?));
    return fptr(env, obj, mid, a);
}

inline fn callObjWithObj(env: *jni.JNIEnv, obj: jni.JObject, mid: jni.JMethodID, a: jni.JObject) jni.JObject {
    const fptr: *const CallObjOneObj = @ptrCast(@alignCast(env.*.CallObjectMethod.?));
    return fptr(env, obj, mid, a);
}

inline fn callObjWithObjInt(env: *jni.JNIEnv, obj: jni.JObject, mid: jni.JMethodID, a: jni.JObject, b: jni.JInt) jni.JObject {
    const fptr: *const CallObjObjInt = @ptrCast(@alignCast(env.*.CallObjectMethod.?));
    return fptr(env, obj, mid, a, b);
}

inline fn callObjWithInt(env: *jni.JNIEnv, obj: jni.JObject, mid: jni.JMethodID, a: jni.JInt) jni.JObject {
    const fptr: *const CallObjOneInt = @ptrCast(@alignCast(env.*.CallObjectMethod.?));
    return fptr(env, obj, mid, a);
}

inline fn callObjWithObjIntInt(env: *jni.JNIEnv, obj: jni.JObject, mid: jni.JMethodID, a: jni.JObject, b: jni.JInt, c: jni.JInt) jni.JObject {
    const fptr: *const CallObjObjIntInt = @ptrCast(@alignCast(env.*.CallObjectMethod.?));
    return fptr(env, obj, mid, a, b, c);
}

// Cached Build.VERSION.SDK_INT. Populated lazily on the first drain
// call via `buildSdkInt` rather than at nif_load time — nif_load runs
// before `mob_init_bridge` captures `g_activity`, so there is no
// Context to reach the class from yet. A drain that arrives before
// the first successful lookup treats the field as unknown and
// proceeds; on an API-29 device that means `getMethodID` for
// `getHistoricalProcessExitReasons` returns null and the drain
// returns [] cleanly. Zero is the "unknown" sentinel, matching
// Android's convention that SDK_INT is always > 0 on a real device.
var g_android_sdk_int: i32 = 0;

// Cached filesDir absolute path. Written once on the first successful
// getFilesDir call. Bounded at 512 bytes — mob's data dir path is well
// under this on every device.
var g_files_dir_buf: [512]u8 = @splat(0);
var g_files_dir_len: usize = 0;

fn filesDirPath(env: *jni.JNIEnv, context: jni.JObject) ?[]const u8 {
    if (g_files_dir_len > 0) return g_files_dir_buf[0..g_files_dir_len];

    // context.getFilesDir() → java.io.File
    const ctx_cls = jni.getObjectClass(env, context);
    defer jni.deleteLocalRef(env, ctx_cls);

    const get_files_dir_mid = jni.getMethodID(env, ctx_cls, "getFilesDir", "()Ljava/io/File;");
    if (get_files_dir_mid == null) {
        jni.exceptionClear(env);
        return null;
    }

    const files_dir = jni.callObjectMethod(env, context, get_files_dir_mid);
    if (files_dir == null) {
        jni.exceptionClear(env);
        return null;
    }
    defer jni.deleteLocalRef(env, files_dir);

    const file_cls = jni.getObjectClass(env, files_dir);
    defer jni.deleteLocalRef(env, file_cls);

    const get_abs_path_mid = jni.getMethodID(env, file_cls, "getAbsolutePath", "()Ljava/lang/String;");
    if (get_abs_path_mid == null) {
        jni.exceptionClear(env);
        return null;
    }

    const jstr = jni.callObjectMethod(env, files_dir, get_abs_path_mid);
    if (jstr == null) {
        jni.exceptionClear(env);
        return null;
    }
    defer jni.deleteLocalRef(env, jstr);

    const chars = jni.getStringUTFChars(env, jstr) orelse return null;
    defer jni.releaseStringUTFChars(env, jstr, chars);

    var i: usize = 0;
    while (chars[i] != 0 and i < g_files_dir_buf.len - 1) : (i += 1) {
        g_files_dir_buf[i] = chars[i];
    }
    g_files_dir_buf[i] = 0;
    g_files_dir_len = i;
    return g_files_dir_buf[0..i];
}

const MARKER_FILENAME = "mob_post_mortem_appexit_marker.txt";

// Formats into `buf` and NUL-terminates. Built on std.fmt.bufPrint because it
// exists in both Zig toolchains apps may build with: the 0.17.0 stable mob_dev
// pins now and the 0.17.0-dev.269 nightly older mob_dev pins. The sentinel
// helpers differ between them (bufPrintZ is gone in 0.17.0, printSentinel is
// missing in the nightly), and an app can resolve this mob with either.
fn printZ(buf: []u8, comptime fmt: []const u8, args: anytype) ?[:0]u8 {
    if (buf.len == 0) return null;
    const s = std.fmt.bufPrint(buf[0 .. buf.len - 1], fmt, args) catch return null;
    buf[s.len] = 0;
    return buf[0..s.len :0];
}

// Read the persisted last-seen timestamp. Returns 0 on first-ever
// sweep (no marker file), on parse failure, or on any I/O error —
// treating any of those as "we have not seen anything yet" is the
// safe direction: at worst we re-emit some historic capsules the
// Registry then dedups within the current BEAM session.
fn readMarker(dir: []const u8) i64 {
    var path_buf: [640]u8 = @splat(0);
    const path = printZ(&path_buf, "{s}/{s}", .{ dir, MARKER_FILENAME }) orelse return 0;

    const f = jni.fopen(path.ptr, "rb") orelse return 0;
    defer _ = jni.fclose(f);

    var buf: [32]u8 = @splat(0);
    const n = jni.fread(&buf, 1, buf.len - 1, f);
    if (n == 0) return 0;
    buf[@min(n, buf.len - 1)] = 0;

    const trimmed = std.mem.sliceTo(&buf, '\n');
    return std.fmt.parseInt(i64, std.mem.trim(u8, trimmed, " \t\r\n"), 10) catch 0;
}

// Persist the last-seen timestamp via POSIX open+write+close. The file
// is at most ~24 bytes ("9223372036854775807\n"), and we truncate on
// every write so a stale longer content never leaks in.
//
// **Failure modes.** Marker advance is best-effort: the worst outcome
// of a silent failure is that next boot re-emits already-emitted exits,
// which the Registry then dedups within the session. But cross-boot
// dedup depends on the marker actually advancing, and an operator
// staring at duplicate capsules across restarts needs a hint that
// this write path is why. We log an :error line the first time EACH
// failure kind is hit — a per-kind flag so `open_failed` followed
// later by `write_failed` (say, a disk that filled after install)
// still produces a visible line, without a chatty NIF drowning the
// console on a permanently-failing path.
fn writeMarker(dir: []const u8, ts_ms: i64) void {
    var path_buf: [640]u8 = @splat(0);
    const path = printZ(&path_buf, "{s}/{s}", .{ dir, MARKER_FILENAME }) orelse {
        logMarkerFailureOnce(.path_too_long);
        return;
    };

    const fd = jni.open(path.ptr, jni.O_WRONLY | jni.O_CREAT | jni.O_TRUNC, 0o600);
    if (fd < 0) {
        logMarkerFailureOnce(.open_failed);
        return;
    }
    defer _ = jni.close(fd);

    var out_buf: [32]u8 = @splat(0);
    const out = printZ(&out_buf, "{d}\n", .{ts_ms}) orelse {
        logMarkerFailureOnce(.format_failed);
        return;
    };
    const written = jni.write(fd, out.ptr, out.len);
    if (written < 0) logMarkerFailureOnce(.write_failed);
}

const MarkerFailure = enum { path_too_long, open_failed, format_failed, write_failed };

// One flag per kind so a later failure of a different kind is not
// silenced by an earlier one. `.acq_rel` is enough for a set-once
// flag with no other synchronization dependency (per the pre-merge
// review nitpick — `.seq_cst` was overkill).
var g_marker_failure_logged_path = std.atomic.Value(bool).init(false);
var g_marker_failure_logged_open = std.atomic.Value(bool).init(false);
var g_marker_failure_logged_format = std.atomic.Value(bool).init(false);
var g_marker_failure_logged_write = std.atomic.Value(bool).init(false);

fn logMarkerFailureOnce(kind: MarkerFailure) void {
    const flag: *std.atomic.Value(bool) = switch (kind) {
        .path_too_long => &g_marker_failure_logged_path,
        .open_failed => &g_marker_failure_logged_open,
        .format_failed => &g_marker_failure_logged_format,
        .write_failed => &g_marker_failure_logged_write,
    };
    if (flag.swap(true, .acq_rel)) return;

    const reason: []const u8 = switch (kind) {
        .path_too_long => "path_too_long",
        .open_failed => "open_failed",
        .format_failed => "format_failed",
        .write_failed => "write_failed",
    };

    var buf: [128]u8 = @splat(0);
    const msg = printZ(&buf, "mob_post_mortem: marker write failed ({s}); cross-boot dedup will re-emit until this clears", .{reason}) orelse return;
    jni.logWrite(jni.ANDROID_LOG_ERROR, "MobNIF", "{s}", .{msg});
}

// Get the Application context through the one mob_init_runtime captured
// before the BEAM started, with or without an activity (MOB-638). Returns null
// if the JNI lookup fails.
//
// **Ownership**: the returned JObject is a local ref. Caller must
// `jni.deleteLocalRef` it before returning to Java, or the ref lives
// until the current JNI stack frame unwinds.
fn applicationContext(env: *jni.JNIEnv) ?jni.JObject {
    const context = g_app_context orelse return null;

    const context_cls = jni.getObjectClass(env, context);
    defer jni.deleteLocalRef(env, context_cls);

    const get_app_ctx = jni.getMethodID(env, context_cls, "getApplicationContext", "()Landroid/content/Context;");
    if (get_app_ctx == null) {
        jni.exceptionClear(env);
        return null;
    }

    const app_ctx = jni.callObjectMethod(env, context, get_app_ctx);
    if (app_ctx == null) {
        jni.exceptionClear(env);
        return null;
    }
    return app_ctx;
}

fn buildSdkInt(env: *jni.JNIEnv) i32 {
    const cls = jni.findClass(env, "android/os/Build$VERSION");
    if (cls == null) {
        jni.exceptionClear(env);
        return 0;
    }
    defer jni.deleteLocalRef(env, cls);

    const fid = jni.getFieldID(env, cls, "SDK_INT", "I");
    if (fid == null) {
        jni.exceptionClear(env);
        return 0;
    }

    // GetStaticIntField is typed opaque in mob_zig; cast inline.
    const GetStaticIntField = fn (env_: *jni.JNIEnv, cls_: jni.JClass, fid_: jni.JFieldID) callconv(.c) jni.JInt;
    const fptr: *const GetStaticIntField = @ptrCast(@alignCast(env.*.GetStaticIntField.?));
    return fptr(env, cls, fid);
}

// Copy a Java String's UTF-8 into a Zig buffer, truncating to fit.
// Returns the slice actually written. Buffer must be caller-provided so
// this stays alloc-free on the hot path.
fn copyJStringTruncated(env: *jni.JNIEnv, jstr: jni.JObject, buf: []u8) []const u8 {
    if (jstr == null or buf.len == 0) return buf[0..0];
    const chars = jni.getStringUTFChars(env, jstr) orelse return buf[0..0];
    defer jni.releaseStringUTFChars(env, jstr, chars);

    var i: usize = 0;
    while (chars[i] != 0 and i < buf.len - 1) : (i += 1) {
        buf[i] = chars[i];
    }
    buf[i] = 0;
    return buf[0..i];
}

export fn nif_post_mortem_android_drain(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    _ = argv;

    // API 30+ only. Older devices → [].
    if (g_android_sdk_int > 0 and g_android_sdk_int < 30) {
        return erts.makeList(env, &.{});
    }

    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.makeList(env, &.{});
    defer detachIfAttached(attached);

    const app_ctx = applicationContext(jenv) orelse return erts.makeList(env, &.{});
    defer jni.deleteLocalRef(jenv, app_ctx);

    // Recompute SDK_INT the first time — buildSdkInt is cheap enough
    // to run per-drain if the nif_load-time cache wasn't set.
    if (g_android_sdk_int == 0) {
        g_android_sdk_int = buildSdkInt(jenv);
        if (g_android_sdk_int > 0 and g_android_sdk_int < 30) {
            return erts.makeList(env, &.{});
        }
    }

    // Persistent marker read — filter to entries strictly newer.
    const dir = filesDirPath(jenv, app_ctx) orelse return erts.makeList(env, &.{});
    const last_seen_ms = readMarker(dir);

    // context.getSystemService("activity") → ActivityManager
    const ctx_cls = jni.getObjectClass(jenv, app_ctx);
    defer jni.deleteLocalRef(jenv, ctx_cls);

    const get_service_mid = jni.getMethodID(jenv, ctx_cls, "getSystemService", "(Ljava/lang/String;)Ljava/lang/Object;");
    if (get_service_mid == null) {
        jni.exceptionClear(jenv);
        return erts.makeList(env, &.{});
    }

    const svc_name = jni.newStringUTF(jenv, "activity");
    defer jni.deleteLocalRef(jenv, svc_name);

    const am = callObjWithObj(jenv, app_ctx, get_service_mid, svc_name);
    if (am == null) {
        jni.exceptionClear(jenv);
        return erts.makeList(env, &.{});
    }
    defer jni.deleteLocalRef(jenv, am);

    // ActivityManager.getHistoricalProcessExitReasons(packageName, pid, maxNum)
    // — pass nulls / zeros to get the full list for this app.
    const am_cls = jni.getObjectClass(jenv, am);
    defer jni.deleteLocalRef(jenv, am_cls);

    const get_history_mid = jni.getMethodID(
        jenv,
        am_cls,
        "getHistoricalProcessExitReasons",
        "(Ljava/lang/String;II)Ljava/util/List;",
    );
    if (get_history_mid == null) {
        // Older API — should be caught by the SDK check above, but
        // clear any exception just in case.
        jni.exceptionClear(jenv);
        return erts.makeList(env, &.{});
    }

    const list = callObjWithObjIntInt(jenv, am, get_history_mid, @as(jni.JObject, null), @as(jni.JInt, 0), @as(jni.JInt, 0));
    if (list == null) {
        jni.exceptionClear(jenv);
        return erts.makeList(env, &.{});
    }
    defer jni.deleteLocalRef(jenv, list);

    // List.size() / List.get(i)
    const list_cls = jni.getObjectClass(jenv, list);
    defer jni.deleteLocalRef(jenv, list_cls);
    const size_mid = jni.getMethodID(jenv, list_cls, "size", "()I");
    const get_mid = jni.getMethodID(jenv, list_cls, "get", "(I)Ljava/lang/Object;");
    if (size_mid == null or get_mid == null) {
        jni.exceptionClear(jenv);
        return erts.makeList(env, &.{});
    }

    const n = callIntNoArgs(jenv, list, size_mid);
    if (n <= 0) return erts.makeList(env, &.{});

    // ApplicationExitInfo method IDs — resolved once per drain.
    var aei_cls: jni.JClass = null;
    var get_pid: jni.JMethodID = null;
    var get_timestamp: jni.JMethodID = null;
    var get_reason: jni.JMethodID = null;
    var get_description: jni.JMethodID = null;
    var get_process_name: jni.JMethodID = null;

    // Build up a result list. We iterate in OS order (typically
    // most-recent first per Android docs) and prepend each entry so
    // the returned Elixir list ends up chronological — same shape as
    // the iOS drain.
    var out = erts.makeList(env, &.{});
    var new_max_ts: i64 = last_seen_ms;
    var name_buf: [128]u8 = @splat(0);
    var desc_buf: [256]u8 = @splat(0);

    var i: jni.JInt = 0;
    while (i < n) : (i += 1) {
        const entry = callObjWithInt(jenv, list, get_mid, i);
        if (entry == null) {
            jni.exceptionClear(jenv);
            continue;
        }
        defer jni.deleteLocalRef(jenv, entry);

        if (aei_cls == null) {
            aei_cls = jni.getObjectClass(jenv, entry);
            get_pid = jni.getMethodID(jenv, aei_cls, "getPid", "()I");
            get_timestamp = jni.getMethodID(jenv, aei_cls, "getTimestamp", "()J");
            get_reason = jni.getMethodID(jenv, aei_cls, "getReason", "()I");
            get_description = jni.getMethodID(jenv, aei_cls, "getDescription", "()Ljava/lang/String;");
            get_process_name = jni.getMethodID(jenv, aei_cls, "getProcessName", "()Ljava/lang/String;");
            if (get_pid == null or get_timestamp == null or get_reason == null or get_process_name == null) {
                // Method-ID lookup failed on a documented public API —
                // shouldn't happen on any Android 11+ device. Reset
                // aei_cls so the next iteration retries the cache
                // block; otherwise the loop would skip past the
                // `if (aei_cls == null)` gate and call the still-null
                // method IDs as if they were live. That would be UB
                // from a hypothetical future OEM oddity rather than
                // the [] we want on that path.
                jni.deleteLocalRef(jenv, aei_cls);
                aei_cls = null;
                jni.exceptionClear(jenv);
                continue;
            }
        }

        const ts_ms = callLongNoArgs(jenv, entry, get_timestamp);
        if (ts_ms <= last_seen_ms) continue;
        if (ts_ms > new_max_ts) new_max_ts = ts_ms;

        const pid = callIntNoArgs(jenv, entry, get_pid);
        const reason = callIntNoArgs(jenv, entry, get_reason);

        // process_name and description are best-effort; a null return
        // becomes an empty binary.
        const jname = jni.callObjectMethod(jenv, entry, get_process_name);
        const name_slice = copyJStringTruncated(jenv, jname, &name_buf);
        if (jname != null) jni.deleteLocalRef(jenv, jname);

        var desc_slice: []const u8 = &[_]u8{};
        if (get_description != null) {
            const jdesc = jni.callObjectMethod(jenv, entry, get_description);
            desc_slice = copyJStringTruncated(jenv, jdesc, &desc_buf);
            if (jdesc != null) jni.deleteLocalRef(jenv, jdesc);
        }

        // Build the Elixir map for this entry.
        const proc_bin = makeBinaryFromSlice(env, name_slice) orelse continue;
        const desc_bin = makeBinaryFromSlice(env, desc_slice) orelse continue;

        const keys = [_]erts.ERL_NIF_TERM{
            erts.atom(env, "reason_code"),
            erts.atom(env, "pid"),
            erts.atom(env, "timestamp_ms"),
            erts.atom(env, "process_name"),
            erts.atom(env, "description"),
        };
        const vals = [_]erts.ERL_NIF_TERM{
            erts.enif_make_int(env, @intCast(reason)),
            erts.enif_make_int(env, @intCast(pid)),
            erts.enif_make_int64(env, ts_ms),
            proc_bin,
            desc_bin,
        };
        const entry_map = erts.makeMap(env, &keys, &vals) orelse continue;
        out = erts.enif_make_list_cell(env, entry_map, out);
    }

    if (aei_cls != null) jni.deleteLocalRef(jenv, aei_cls);

    if (new_max_ts > last_seen_ms) writeMarker(dir, new_max_ts);

    return out;
}

fn makeBinaryFromSlice(env: ?*erts.ErlNifEnv, slice: []const u8) ?erts.ERL_NIF_TERM {
    var bin: erts.ErlNifBinary = undefined;
    if (erts.enif_alloc_binary(slice.len, &bin) == 0) return null;
    if (slice.len > 0) @memcpy(bin.data[0..slice.len], slice);
    return erts.enif_make_binary(env, &bin);
}

// ── nif_load: cache all method IDs at BEAM startup ───────────────────────

/// Required-method helper. Returns false if the method isn't on the
/// Kotlin side — caller turns that into a `return -1` from nif_load.
inline fn cacheRequired(jenv: *jni.JNIEnv, name: [*:0]const u8, sig: [*:0]const u8, field: *jni.JMethodID) bool {
    field.* = jni.getStaticMethodID(jenv, Bridge.cls, name, sig);
    if (field.* == null) {
        loge_nif("nif_load: {s} not found", .{name});
        return false;
    }
    return true;
}

/// Optional-method helper. Clears any JNI exception and logs at INFO.
inline fn cacheOptional(jenv: *jni.JNIEnv, name: [*:0]const u8, sig: [*:0]const u8, field: *jni.JMethodID) void {
    field.* = jni.getStaticMethodID(jenv, Bridge.cls, name, sig);
    if (field.* == null) {
        jni.exceptionClear(jenv);
        logi_nif("nif_load: {s} not found (optional)", .{name});
    }
}

fn nifLoad(env: ?*erts.ErlNifEnv, priv: *?*anyopaque, info: erts.ERL_NIF_TERM) callconv(.c) c_int {
    _ = env;
    _ = priv;
    _ = info;
    logi_nif("nif_load: entered, Bridge.cls={any}", .{Bridge.cls});
    if (Bridge.cls == null) {
        loge_nif("Bridge.cls not cached — was mob_ui_cache_class called?", .{});
        return -1;
    }

    // tap_mutex, component_mutex, press_mutex and touch_mutex are created here (mob_nif_init_state is
    // a Zig-side export, but for the all-Zig finale we just call the
    // initialiser directly — no C boundary to cross).
    if (mob_nif_init_state() != 0) {
        loge_nif("nif_load: mob_nif_init_state failed (mutex create)", .{});
        return -1;
    }

    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse {
        loge_nif("nif_load: get_jenv returned null", .{});
        return -1;
    };
    defer detachIfAttached(attached);

    if (!cacheRequired(jenv, "setRootJson", "(Ljava/lang/String;Ljava/lang/String;)V", &Bridge.set_root)) return -1;
    if (!cacheRequired(jenv, "moveToBack", "()V", &Bridge.move_to_back)) return -1;
    if (!cacheRequired(jenv, "getSafeArea", "()[F", &Bridge.get_safe_area)) return -1;

    // getColorScheme() is optional — apps that haven't been regenerated
    // since it was added still load fine; nif_color_scheme falls back to
    // :light.
    cacheOptional(jenv, "getColorScheme", "()Ljava/lang/String;", &Bridge.get_color_scheme);

    // setTheme() is optional — older MobBridge templates predate the
    // BEAM-driven theme push. When absent, nif_set_theme just returns :ok
    // and the host's MaterialTheme stays at whatever the app code set.
    cacheOptional(jenv, "setTheme", "(Ljava/lang/String;)V", &Bridge.set_theme);

    if (!cacheRequired(jenv, "haptic", "(Ljava/lang/String;)V", &Bridge.haptic)) return -1;
    // Optional: apps generated before Mob.Keyboard existed lack this method.
    cacheOptional(jenv, "dismissKeyboard", "()V", &Bridge.dismiss_keyboard);
    if (!cacheRequired(jenv, "torch", "(Ljava/lang/String;)V", &Bridge.torch)) return -1;
    if (!cacheRequired(jenv, "clipboardPut", "(Ljava/lang/String;)V", &Bridge.clipboard_put)) return -1;
    if (!cacheRequired(jenv, "clipboardGet", "()Ljava/lang/String;", &Bridge.clipboard_get)) return -1;
    // Optional: apps generated before TTS existed lack these MobBridge methods.
    cacheOptional(jenv, "ttsSpeak", "(Ljava/lang/String;Ljava/lang/String;)V", &Bridge.tts_speak);
    cacheOptional(jenv, "ttsStop", "()V", &Bridge.tts_stop);
    // Optional: voice ids, voice listing and end-of-speech events (mob_new 0.6.14).
    cacheOptional(jenv, "ttsSpeakFor", "(JLjava/lang/String;Ljava/lang/String;)V", &Bridge.tts_speak_for);
    cacheOptional(jenv, "ttsVoices", "()Ljava/lang/String;", &Bridge.tts_voices);
    if (!cacheRequired(jenv, "shareText", "(Ljava/lang/String;)V", &Bridge.share_text)) return -1;
    // Optional: apps generated before Mob.Share.file/3 lack MobBridge.shareFile.
    cacheOptional(jenv, "shareFile", "(JLjava/lang/String;Ljava/lang/String;Ljava/lang/String;)V", &Bridge.share_file);
    if (!cacheRequired(jenv, "openUrl", "(Ljava/lang/String;)V", &Bridge.open_url)) return -1;
    cacheOptional(jenv, "openSettings", "(Ljava/lang/String;)V", &Bridge.open_settings);

    // Async device-capability methods. Most take (J, String) where J is
    // the pid as a long.
    if (!cacheRequired(jenv, "request_permission", "(JLjava/lang/String;)V", &Bridge.request_permission)) return -1;
    if (!cacheRequired(jenv, "files_pick", "(JLjava/lang/String;)V", &Bridge.files_pick)) return -1;
    if (!cacheRequired(jenv, "audio_start_recording", "(JLjava/lang/String;)V", &Bridge.audio_start_recording)) return -1;
    if (!cacheRequired(jenv, "audio_stop_recording", "()V", &Bridge.audio_stop_recording)) return -1;
    // Optional: input-level metering ships in a separate mob_new bridge
    // template (mob_new#31). Cache-optional so core can merge independently
    // of the template and a stale/drifted MobBridge degrades to
    // :unsupported_on_platform at call time instead of crashing nif_load.
    cacheOptional(jenv, "audio_start_input_metering", "()V", &Bridge.audio_start_input_metering);
    cacheOptional(jenv, "audio_input_level", "()I", &Bridge.audio_input_level);
    cacheOptional(jenv, "audio_stop_input_metering", "()V", &Bridge.audio_stop_input_metering);
    if (!cacheRequired(jenv, "audio_play", "(JLjava/lang/String;Ljava/lang/String;)V", &Bridge.audio_play)) return -1;
    if (!cacheRequired(jenv, "audio_play_at", "(JLjava/lang/String;Ljava/lang/String;Ljava/lang/String;)V", &Bridge.audio_play_at)) return -1;
    if (!cacheRequired(jenv, "audio_stop_playback", "()V", &Bridge.audio_stop_playback)) return -1;
    if (!cacheRequired(jenv, "audio_set_volume", "(Ljava/lang/String;)V", &Bridge.audio_set_volume)) return -1;
    // Output probes are optional so a drifted MobBridge.kt that predates them
    // no-ops (NIF returns an error atom) instead of failing nif_load.
    cacheOptional(jenv, "audioOutputStatus", "()[F", &Bridge.audio_output_status);
    cacheOptional(jenv, "audioOutputLevel", "(Ljava/lang/String;)[F", &Bridge.audio_output_level);
    if (!cacheRequired(jenv, "storage_dir", "(Ljava/lang/String;)Ljava/lang/String;", &Bridge.storage_dir)) return -1;
    if (!cacheRequired(jenv, "storage_save_to_media_store", "(JLjava/lang/String;Ljava/lang/String;)V", &Bridge.storage_save_to_media_store)) return -1;
    if (!cacheRequired(jenv, "storage_external_files_dir", "(Ljava/lang/String;)Ljava/lang/String;", &Bridge.storage_external_files_dir)) return -1;
    // MOB-610. MobBridge.kt is app-owned: one generated by mob_new 0.6.26 or
    // earlier has only alert_show / action_sheet_show, and a newer one has the
    // alert_open family, so each is optional and nif_alert_open picks.
    cacheOptional(jenv, "alert_open", "(JJLjava/lang/String;Ljava/lang/String;Ljava/lang/String;)Z", &Bridge.alert_open);
    cacheOptional(jenv, "action_sheet_open", "(JJLjava/lang/String;Ljava/lang/String;)Z", &Bridge.action_sheet_open);
    cacheOptional(jenv, "alert_answer", "(JI)V", &Bridge.alert_answer);
    cacheOptional(jenv, "alert_dismiss", "(J)V", &Bridge.alert_dismiss);
    cacheOptional(jenv, "alert_show", "(Ljava/lang/String;Ljava/lang/String;Ljava/lang/String;)V", &Bridge.alert_show);
    cacheOptional(jenv, "action_sheet_show", "(Ljava/lang/String;Ljava/lang/String;)V", &Bridge.action_sheet_show);
    if (!cacheRequired(jenv, "toast_show", "(Ljava/lang/String;Ljava/lang/String;)V", &Bridge.toast_show)) return -1;
    if (!cacheRequired(jenv, "webview_eval_js", "(Ljava/lang/String;)V", &Bridge.webview_eval_js)) return -1;
    if (!cacheRequired(jenv, "webview_post_message", "(Ljava/lang/String;)V", &Bridge.webview_post_message)) return -1;
    if (!cacheRequired(jenv, "webview_can_go_back", "()Z", &Bridge.webview_can_go_back)) return -1;
    if (!cacheRequired(jenv, "webview_go_back", "()V", &Bridge.webview_go_back)) return -1;
    if (!cacheRequired(jenv, "motion_start", "(JLjava/lang/String;)V", &Bridge.motion_start)) return -1;
    if (!cacheRequired(jenv, "motion_stop", "()V", &Bridge.motion_stop)) return -1;

    // Mob.Peripheral.VendorUsb. Optional rather than required so apps
    // generated from an older `mob_new` template (without the matching
    // MobBridge.kt vendor_usb block from mob_new#2) still load — every
    // vendor_usb NIF below short-circuits with `:unsupported` when the
    // matching methodID is null. The user-visible effect on a stale
    // app is "call returns :ok but you get a single :error event with
    // reason :unsupported", which mirrors the iOS stubs' behaviour.
    cacheOptional(jenv, "vendor_usb_list_devices", "(JLjava/lang/String;)V", &Bridge.vendor_usb_list_devices);
    cacheOptional(jenv, "vendor_usb_request_permission", "(JLjava/lang/String;)V", &Bridge.vendor_usb_request_permission);
    cacheOptional(jenv, "vendor_usb_open", "(JLjava/lang/String;)V", &Bridge.vendor_usb_open);
    cacheOptional(jenv, "vendor_usb_bulk_write", "(JI[BI)V", &Bridge.vendor_usb_bulk_write);
    cacheOptional(jenv, "vendor_usb_control_transfer", "(JIIIII[BII)V", &Bridge.vendor_usb_control_transfer);
    cacheOptional(jenv, "vendor_usb_start_reading", "(JII)V", &Bridge.vendor_usb_start_reading);
    cacheOptional(jenv, "vendor_usb_stop_reading", "(I)V", &Bridge.vendor_usb_stop_reading);
    cacheOptional(jenv, "vendor_usb_close", "(I)V", &Bridge.vendor_usb_close);

    // ── Mob.Bt (Bluetooth Classic) ───────────────────────────────────────
    // Extracted to the `mob_bluetooth` plugin (tier-1). The bt method-id cache,
    // atom cache, paired-list accumulator, NIFs, and delivery exports now live
    // in the plugin's own zig NIF + bridge class; core no longer knows about bt.

    g_opened_doc_mutex = erts.enif_mutex_create("mob_opened_doc_mutex");
    if (g_opened_doc_mutex == null) {
        loge_nif("nif_load: failed to create opened doc mutex", .{});
        return -1;
    }

    // Public bridge methods: bound in every build.
    cacheOptional(jenv, "screenInfo", "()[F", &Bridge.screen_info);
    cacheOptional(jenv, "orientationLock", "(I)V", &Bridge.orientation_lock);
    cacheOptional(jenv, "keepAwake", "(I)V", &Bridge.keep_awake);

    // Test harness method IDs: optional, and never bound in a release build
    // (MOB-510). An unbound method makes its harness NIF return
    // {:error, :not_loaded} and capabilities/0 report it false: the same
    // contract as an app whose MobBridge predates the method. This is the
    // runtime counterpart of iOS's `#if !MOB_RELEASE` and gates the same set,
    // screenshot and native_stats included. A runtime gate because debug
    // and release APKs link the same .so; mob_init_runtime sets MOB_RELEASE=1
    // for a non-debuggable app (mob_release.zig).
    if (release.harnessEnabled(jni.getenv("MOB_RELEASE"))) {
        cacheOptional(jenv, "uiTree", "()Ljava/lang/String;", &Bridge.ui_tree);
        cacheOptional(jenv, "uiViewTree", "()Ljava/lang/String;", &Bridge.ui_view_tree);
        cacheOptional(jenv, "screenshot", "(Ljava/lang/String;ID)[B", &Bridge.screenshot);
        cacheOptional(jenv, "scrollInfo", "(Ljava/lang/String;)Ljava/lang/String;", &Bridge.scroll_info);
        cacheOptional(jenv, "scrollTo", "(Ljava/lang/String;DD)Z", &Bridge.scroll_to);
        cacheOptional(jenv, "elementFrames", "()Ljava/lang/String;", &Bridge.element_frames);
        cacheOptional(jenv, "tapXy", "(FF)Z", &Bridge.tap_xy);
        cacheOptional(jenv, "tapByLabel", "(Ljava/lang/String;)Z", &Bridge.tap_by_label);
        cacheOptional(jenv, "typeText", "(Ljava/lang/String;)Z", &Bridge.type_text);
        cacheOptional(jenv, "deleteBackward", "()Z", &Bridge.delete_backward);
        cacheOptional(jenv, "clearText", "()Z", &Bridge.clear_text);
        cacheOptional(jenv, "longPressXy", "(FFJ)Z", &Bridge.long_press_xy);
        cacheOptional(jenv, "swipeXy", "(FFFF)Z", &Bridge.swipe_xy);
        cacheOptional(jenv, "pressDownXy", "(FFJ)I", &Bridge.press_down_xy);
        cacheOptional(jenv, "pressMoveXy", "(FF)I", &Bridge.press_move_xy);
        cacheOptional(jenv, "pressUpXy", "(FF)I", &Bridge.press_up_xy);
        cacheOptional(jenv, "renderStats", "()Ljava/lang/String;", &Bridge.render_stats);
        cacheOptional(jenv, "renderStatsEnable", "(Z)Z", &Bridge.render_stats_enable);
    } else {
        logi_nif("nif_load: MOB_RELEASE=1, test harness not bound", .{});
    }

    logi_nif("Mob NIF loaded (Compose backend)", .{});
    g_nif_loaded.store(true, .release);
    return 0;
}

// nif_native_stats/0 — JSON of the recorded native frame samples, newest
// first, matching the shape iOS emits so `Mob.RenderStats` needs no
// per-platform parsing:
//
//   {"enabled":bool,"recorded":N,"dropped":M,
//    "samples":[{"apply_us":f,"transition":s,"seq":n},...]}
//
// The ring buffer lives in Kotlin rather than here, unlike iOS where it sits in
// C beside the NIF. On Android the measurement can only be taken on the main
// thread — it brackets a Compose frame — so keeping the buffer next to the
// thing that writes it avoids a JNI hop per sample on the hot path. This
// mirrors elementFrames, which is built in Kotlin for the same reason.
export fn nif_native_stats(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    _ = argv;
    if (Bridge.render_stats == null) return notLoaded(env);
    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "error");
    const jresult = jenv.*.CallStaticObjectMethod.?(jenv, Bridge.cls, Bridge.render_stats);
    const result = jstringToBin(env, jenv, jresult);
    detachIfAttached(attached);
    return result;
}

// nif_native_stats_enable/1 — turn native frame timing on or off.
//
// Off by default: an enabled measurement arms an idle handler per set_root and
// takes two timestamps, which is not free on a screen that re-renders steadily.
// Enabling also clears the buffer, so a caller measures the run it just started
// rather than whatever was left over from the last one.
export fn nif_native_stats_enable(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    if (Bridge.render_stats_enable == null) return notLoaded(env);

    var on_buf: [8]u8 = @splat(0);
    if (erts.enif_get_atom(env, argv[0], &on_buf, on_buf.len, erts.ERL_NIF_LATIN1) == 0)
        return erts.badarg(env);

    // Exact compare against the NUL-terminated atom, not a prefix: `on_buf` is
    // 8 bytes, so a prefix test on the first four accepts `:truthy` and
    // `:true_x` as "on" — the very typo-enables-it case this refuses. Anything
    // that is neither `true` nor `false` is a caller error rather than a
    // silent no-op, matching what iOS does.
    const on_atom = std.mem.sliceTo(&on_buf, 0);
    const on: bool = if (std.mem.eql(u8, on_atom, "true"))
        true
    else if (std.mem.eql(u8, on_atom, "false"))
        false
    else
        return erts.badarg(env);

    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "error");
    _ = jenv.*.CallStaticBooleanMethod.?(
        jenv,
        Bridge.cls,
        Bridge.render_stats_enable,
        @as(jni.JBoolean, if (on) 1 else 0),
    );
    detachIfAttached(attached);
    return erts.ok(env);
}

// nif_dropped_events/0 — `[{Kind, Reason, Count}]` for every native event
// kind/reason the bridge has dropped since boot (or the last reset), in
// event_drops order; kinds with no drops are left out (MOB-512).
export fn nif_dropped_events(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    _ = argv;
    var items: [event_drops.kind_count * event_drops.reason_count]erts.ERL_NIF_TERM = undefined;
    var n: usize = 0;
    inline for (@typeInfo(event_drops.Kind).@"enum".field_names) |kind_name| {
        inline for (@typeInfo(event_drops.Reason).@"enum".field_names) |reason_name| {
            const count = event_drops.count(@field(event_drops.Kind, kind_name), @field(event_drops.Reason, reason_name));
            if (count > 0) {
                items[n] = erts.makeTuple(env, .{
                    erts.enif_make_atom(env, kind_name.ptr),
                    erts.enif_make_atom(env, reason_name.ptr),
                    erts.enif_make_uint64(env, count),
                });
                n += 1;
            }
        }
    }
    return erts.makeList(env, items[0..n]);
}

// nif_reset_dropped_events/0 — zero every counter dropped_events/0 reports.
export fn nif_reset_dropped_events(
    env: ?*erts.ErlNifEnv,
    argc: c_int,
    argv: [*]const erts.ERL_NIF_TERM,
) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    _ = argv;
    event_drops.reset();
    return erts.ok(env);
}

// ── NIF table + ERL_NIF_INIT entry point ─────────────────────────────────
// Replaces the static `ErlNifFunc nif_funcs[]` + `ERL_NIF_INIT` macro
// that used to live at the bottom of mob_nif.c. The entry point is the
// `<MODNAME>_nif_init` symbol the BEAM looks up from the driver_tab —
// driver_tab_android.zig already extern-declares `mob_nif_nif_init` for
// the static-NIF link path.

const nif_funcs = [_]erts.ErlNifFunc{
    // Test harness first — matches the iOS nif_funcs[] ordering convention.
    .{ .name = "ui_tree", .arity = 0, .fptr = nif_ui_tree, .flags = erts.ERL_NIF_DIRTY_JOB_CPU_BOUND },
    .{ .name = "ui_view_tree", .arity = 0, .fptr = nif_ui_view_tree, .flags = erts.ERL_NIF_DIRTY_JOB_CPU_BOUND },
    .{ .name = "capabilities", .arity = 0, .fptr = nif_capabilities, .flags = 0 },
    .{ .name = "ax_action", .arity = 2, .fptr = nif_ax_action, .flags = 0 },
    .{ .name = "ax_action_at_xy", .arity = 3, .fptr = nif_ax_action_at_xy, .flags = 0 },
    .{ .name = "ui_debug", .arity = 0, .fptr = nif_ui_debug, .flags = erts.ERL_NIF_DIRTY_JOB_CPU_BOUND },
    .{ .name = "screen_info", .arity = 0, .fptr = nif_screen_info, .flags = erts.ERL_NIF_DIRTY_JOB_IO_BOUND },
    .{ .name = "tap", .arity = 1, .fptr = nif_tap, .flags = erts.ERL_NIF_DIRTY_JOB_IO_BOUND },
    .{ .name = "tap_xy", .arity = 2, .fptr = nif_tap_xy, .flags = erts.ERL_NIF_DIRTY_JOB_IO_BOUND },
    .{ .name = "type_text", .arity = 1, .fptr = nif_type_text, .flags = erts.ERL_NIF_DIRTY_JOB_IO_BOUND },
    .{ .name = "delete_backward", .arity = 0, .fptr = nif_delete_backward, .flags = erts.ERL_NIF_DIRTY_JOB_IO_BOUND },
    // Not dirty: this one is a stub that returns :not_implemented without
    // touching the UI thread. Flag it when it grows a real body.
    .{ .name = "key_press", .arity = 1, .fptr = nif_key_press, .flags = 0 },
    .{ .name = "clear_text", .arity = 0, .fptr = nif_clear_text, .flags = erts.ERL_NIF_DIRTY_JOB_IO_BOUND },
    .{ .name = "long_press_xy", .arity = 3, .fptr = nif_long_press_xy, .flags = erts.ERL_NIF_DIRTY_JOB_IO_BOUND },
    .{ .name = "swipe_xy", .arity = 4, .fptr = nif_swipe_xy, .flags = erts.ERL_NIF_DIRTY_JOB_IO_BOUND },
    // A held press dispatches one MotionEvent per call, but each still waits on
    // the UI thread (and on another gesture holding the gesture mutex).
    .{ .name = "press_down_xy", .arity = 3, .fptr = nif_press_down_xy, .flags = erts.ERL_NIF_DIRTY_JOB_IO_BOUND },
    .{ .name = "press_move_xy", .arity = 2, .fptr = nif_press_move_xy, .flags = erts.ERL_NIF_DIRTY_JOB_IO_BOUND },
    .{ .name = "press_up_xy", .arity = 2, .fptr = nif_press_up_xy, .flags = erts.ERL_NIF_DIRTY_JOB_IO_BOUND },
    .{ .name = "native_stats", .arity = 0, .fptr = nif_native_stats, .flags = erts.ERL_NIF_DIRTY_JOB_CPU_BOUND },
    .{ .name = "native_stats_enable", .arity = 1, .fptr = nif_native_stats_enable, .flags = 0 },
    .{ .name = "screenshot", .arity = 3, .fptr = nif_screenshot, .flags = erts.ERL_NIF_DIRTY_JOB_CPU_BOUND },
    .{ .name = "scroll_info", .arity = 1, .fptr = nif_scroll_info, .flags = 0 },
    .{ .name = "scroll_to", .arity = 3, .fptr = nif_scroll_to, .flags = erts.ERL_NIF_DIRTY_JOB_IO_BOUND },
    .{ .name = "element_frames", .arity = 0, .fptr = nif_element_frames, .flags = erts.ERL_NIF_DIRTY_JOB_CPU_BOUND },
    .{ .name = "dropped_events", .arity = 0, .fptr = nif_dropped_events, .flags = 0 },
    .{ .name = "reset_dropped_events", .arity = 0, .fptr = nif_reset_dropped_events, .flags = 0 },
    // Core mob functions.
    .{ .name = "platform", .arity = 0, .fptr = nif_platform, .flags = 0 },
    .{ .name = "color_scheme", .arity = 0, .fptr = nif_color_scheme, .flags = 0 },
    .{ .name = "log", .arity = 1, .fptr = nif_log, .flags = 0 },
    .{ .name = "log", .arity = 2, .fptr = nif_log2, .flags = 0 },
    .{ .name = "set_transition", .arity = 1, .fptr = nif_set_transition, .flags = erts.ERL_NIF_DIRTY_JOB_CPU_BOUND },
    .{ .name = "set_root", .arity = 1, .fptr = nif_set_root, .flags = erts.ERL_NIF_DIRTY_JOB_CPU_BOUND },
    .{ .name = "set_theme", .arity = 1, .fptr = nif_set_theme, .flags = 0 },
    .{ .name = "register_tap", .arity = 1, .fptr = nif_register_tap, .flags = 0 },
    .{ .name = "clear_taps", .arity = 0, .fptr = nif_clear_taps, .flags = 0 },
    .{ .name = "exit_app", .arity = 0, .fptr = nif_exit_app, .flags = 0 },
    .{ .name = "safe_area", .arity = 0, .fptr = nif_safe_area, .flags = erts.ERL_NIF_DIRTY_JOB_IO_BOUND },
    .{ .name = "size_class", .arity = 0, .fptr = nif_size_class, .flags = 0 },
    .{ .name = "reserved_regions", .arity = 0, .fptr = nif_reserved_regions, .flags = 0 },
    .{ .name = "hinge", .arity = 0, .fptr = nif_hinge, .flags = 0 },
    .{ .name = "hinge_subscribe", .arity = 2, .fptr = nif_hinge_subscribe, .flags = 0 },
    .{ .name = "hinge_unsubscribe", .arity = 0, .fptr = nif_hinge_unsubscribe, .flags = 0 },
    .{ .name = "haptic", .arity = 1, .fptr = nif_haptic, .flags = 0 },
    .{ .name = "dismiss_keyboard", .arity = 0, .fptr = nif_dismiss_keyboard, .flags = 0 },
    .{ .name = "torch", .arity = 1, .fptr = nif_torch, .flags = 0 },
    .{ .name = "clipboard_put", .arity = 1, .fptr = nif_clipboard_put, .flags = 0 },
    .{ .name = "clipboard_get", .arity = 0, .fptr = nif_clipboard_get, .flags = erts.ERL_NIF_DIRTY_JOB_IO_BOUND },
    .{ .name = "tts_speak", .arity = 2, .fptr = nif_tts_speak, .flags = 0 },
    .{ .name = "tts_stop", .arity = 0, .fptr = nif_tts_stop, .flags = 0 },
    .{ .name = "tts_voices", .arity = 0, .fptr = nif_tts_voices, .flags = erts.ERL_NIF_DIRTY_JOB_IO_BOUND },
    .{ .name = "share_text", .arity = 1, .fptr = nif_share_text, .flags = 0 },
    .{ .name = "share_file", .arity = 3, .fptr = nif_share_file, .flags = 0 },
    .{ .name = "open_url", .arity = 1, .fptr = nif_open_url, .flags = 0 },
    .{ .name = "open_settings", .arity = 1, .fptr = nif_open_settings, .flags = 0 },
    .{ .name = "request_permission", .arity = 1, .fptr = nif_request_permission, .flags = 0 },
    .{ .name = "files_pick", .arity = 1, .fptr = nif_files_pick, .flags = 0 },
    .{ .name = "audio_start_recording", .arity = 1, .fptr = nif_audio_start_recording, .flags = 0 },
    .{ .name = "audio_stop_recording", .arity = 0, .fptr = nif_audio_stop_recording, .flags = 0 },
    .{ .name = "audio_start_input_metering", .arity = 0, .fptr = nif_audio_start_input_metering, .flags = 0 },
    .{ .name = "audio_input_level", .arity = 0, .fptr = nif_audio_input_level, .flags = 0 },
    .{ .name = "audio_stop_input_metering", .arity = 0, .fptr = nif_audio_stop_input_metering, .flags = 0 },
    .{ .name = "audio_play", .arity = 2, .fptr = nif_audio_play, .flags = 0 },
    .{ .name = "audio_play_at", .arity = 3, .fptr = nif_audio_play_at, .flags = 0 },
    .{ .name = "audio_stop_playback", .arity = 0, .fptr = nif_audio_stop_playback, .flags = 0 },
    .{ .name = "audio_set_volume", .arity = 1, .fptr = nif_audio_set_volume, .flags = 0 },
    .{ .name = "audio_output_status", .arity = 0, .fptr = nif_audio_output_status, .flags = 0 },
    // Dirty IO: the Android side briefly settles a Visualizer measurement
    // window, and iOS dispatch_syncs to the main queue — keep it off the
    // regular schedulers.
    .{ .name = "audio_output_level", .arity = 1, .fptr = nif_audio_output_level, .flags = erts.ERL_NIF_DIRTY_JOB_IO_BOUND },
    .{ .name = "motion_start", .arity = 2, .fptr = nif_motion_start, .flags = 0 },
    .{ .name = "motion_stop", .arity = 0, .fptr = nif_motion_stop, .flags = 0 },
    .{ .name = "take_launch_notification", .arity = 0, .fptr = nif_take_launch_notification, .flags = 0 },
    .{ .name = "take_launch_link", .arity = 0, .fptr = nif_take_launch_link, .flags = 0 },
    .{ .name = "take_opened_document", .arity = 0, .fptr = nif_take_opened_document, .flags = 0 },
    .{ .name = "storage_dir", .arity = 1, .fptr = nif_storage_dir, .flags = 0 },
    .{ .name = "storage_exclude_from_backup", .arity = 1, .fptr = nif_storage_exclude_from_backup, .flags = 0 },
    .{ .name = "storage_excluded_from_backup", .arity = 1, .fptr = nif_storage_excluded_from_backup, .flags = 0 },
    .{ .name = "storage_save_to_media_store", .arity = 2, .fptr = nif_storage_save_to_media_store, .flags = 0 },
    .{ .name = "storage_external_files_dir", .arity = 1, .fptr = nif_storage_external_files_dir, .flags = 0 },
    .{ .name = "storage_save_to_photo_library", .arity = 1, .fptr = nif_storage_save_to_photo_library, .flags = 0 },
    .{ .name = "alert_open", .arity = 6, .fptr = nif_alert_open, .flags = 0 },
    .{ .name = "action_sheet_open", .arity = 5, .fptr = nif_action_sheet_open, .flags = 0 },
    .{ .name = "alert_answer", .arity = 2, .fptr = nif_alert_answer, .flags = 0 },
    .{ .name = "alert_dismiss", .arity = 1, .fptr = nif_alert_dismiss, .flags = 0 },
    .{ .name = "toast_show", .arity = 2, .fptr = nif_toast_show, .flags = 0 },
    .{ .name = "webview_eval_js", .arity = 1, .fptr = nif_webview_eval_js, .flags = 0 },
    .{ .name = "webview_post_message", .arity = 1, .fptr = nif_webview_post_message, .flags = 0 },
    .{ .name = "webview_can_go_back", .arity = 0, .fptr = nif_webview_can_go_back, .flags = erts.ERL_NIF_DIRTY_JOB_IO_BOUND },
    .{ .name = "webview_go_back", .arity = 0, .fptr = nif_webview_go_back, .flags = 0 },
    .{ .name = "register_component", .arity = 1, .fptr = nif_register_component, .flags = 0 },
    .{ .name = "deregister_component", .arity = 1, .fptr = nif_deregister_component, .flags = 0 },
    // Mob.Device — lifecycle events + queries.
    .{ .name = "device_set_dispatcher", .arity = 1, .fptr = nif_device_set_dispatcher, .flags = 0 },
    // Dirty: two BatteryManager.getIntProperty binder round-trips.
    .{ .name = "device_battery_state", .arity = 0, .fptr = nif_device_battery_state, .flags = erts.ERL_NIF_DIRTY_JOB_IO_BOUND },
    .{ .name = "device_thermal_state", .arity = 0, .fptr = nif_device_thermal_state, .flags = 0 },
    .{ .name = "device_network_state", .arity = 0, .fptr = nif_device_network_state, .flags = 0 },
    .{ .name = "device_low_power_mode", .arity = 0, .fptr = nif_device_low_power_mode, .flags = 0 },
    .{ .name = "device_foreground", .arity = 0, .fptr = nif_device_foreground, .flags = 0 },
    .{ .name = "device_os_version", .arity = 0, .fptr = nif_device_os_version, .flags = 0 },
    // Dirty: getPackageInfo is a binder round-trip to PackageManagerService.
    .{ .name = "device_app_version", .arity = 0, .fptr = nif_device_app_version, .flags = erts.ERL_NIF_DIRTY_JOB_IO_BOUND },
    .{ .name = "device_model", .arity = 0, .fptr = nif_device_model, .flags = 0 },
    .{ .name = "device_orientation", .arity = 0, .fptr = nif_device_orientation, .flags = 0 },
    .{ .name = "device_lock_orientation", .arity = 1, .fptr = nif_device_lock_orientation, .flags = 0 },
    .{ .name = "device_keep_awake", .arity = 1, .fptr = nif_device_keep_awake, .flags = 0 },
    // ── Mob.Peripheral.VendorUsb (Android USB host) ──────────────────────────
    .{ .name = "vendor_usb_list_devices", .arity = 1, .fptr = nif_vendor_usb_list_devices, .flags = 0 },
    .{ .name = "vendor_usb_request_permission", .arity = 1, .fptr = nif_vendor_usb_request_permission, .flags = 0 },
    .{ .name = "vendor_usb_open", .arity = 1, .fptr = nif_vendor_usb_open, .flags = 0 },
    .{ .name = "vendor_usb_bulk_write", .arity = 3, .fptr = nif_vendor_usb_bulk_write, .flags = 0 },
    .{ .name = "vendor_usb_control_transfer", .arity = 8, .fptr = nif_vendor_usb_control_transfer, .flags = 0 },
    .{ .name = "vendor_usb_start_reading", .arity = 2, .fptr = nif_vendor_usb_start_reading, .flags = 0 },
    .{ .name = "vendor_usb_stop_reading", .arity = 1, .fptr = nif_vendor_usb_stop_reading, .flags = erts.ERL_NIF_DIRTY_JOB_IO_BOUND },
    .{ .name = "vendor_usb_close", .arity = 1, .fptr = nif_vendor_usb_close, .flags = 0 },
    // ── Mob.Bt (Bluetooth Classic) — extracted to the mob_bluetooth plugin ──
    // ── Mob.DNS (in-process IPv4 resolver via Bionic getaddrinfo) ────────
    .{ .name = "resolve_ipv4", .arity = 1, .fptr = nif_resolve_ipv4, .flags = erts.ERL_NIF_DIRTY_JOB_IO_BOUND },
    // ── Mob.PostMortem.IOS (Android stub — the iOS substrate is MOB-179) ─
    .{ .name = "post_mortem_ios_drain", .arity = 0, .fptr = nif_post_mortem_ios_drain, .flags = 0 },
    // ── Mob.PostMortem.Android (ApplicationExitInfo, MOB-180) ────────────
    // Dirty-IO: the JNI dance dispatches into ActivityManager and reads
    // a small marker file; individually cheap, but chained JNI calls
    // through opaque Java collections can be tens of ms on a slow phone.
    .{ .name = "post_mortem_android_drain", .arity = 0, .fptr = nif_post_mortem_android_drain, .flags = erts.ERL_NIF_DIRTY_JOB_IO_BOUND },
    .{ .name = "runtime_ready", .arity = 0, .fptr = nif_runtime_ready, .flags = 0 },
};

var mob_nif_entry: erts.ErlNifEntry = .{
    .major = erts.ERL_NIF_MAJOR_VERSION,
    .minor = erts.ERL_NIF_MINOR_VERSION,
    .name = "mob_nif",
    .num_of_funcs = nif_funcs.len,
    .funcs = &nif_funcs,
    .load = nifLoad,
    .reload = null,
    .upgrade = null,
    .unload = null,
    .vm_variant = erts.ERL_NIF_VM_VARIANT,
    .options = 1, // enable dirty-NIF support — matches what ERL_NIF_INIT emits.
    .sizeof_ErlNifResourceTypeInit = erts.SIZEOF_ErlNifResourceTypeInit,
    .min_erts = erts.ERL_NIF_MIN_ERTS_VERSION,
};

/// `mob_nif_nif_init` — the symbol the BEAM looks up via the static NIF
/// table to find this NIF's `ErlNifEntry`. driver_tab_android.zig already
/// extern-declares it. STATIC_ERLANG_NIF + ERL_NIF_INIT_NAME(mob_nif) in
/// the C header would have expanded to the same symbol.
pub export fn mob_nif_nif_init() callconv(.c) *erts.ErlNifEntry {
    return &mob_nif_entry;
}
