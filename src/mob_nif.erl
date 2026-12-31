%% mob_nif.erl — Erlang NIF stub module.
%% ERL_NIF_INIT in mob_nif.c / mob_nif.m registers functions under this module name.
-module(mob_nif).
-export([
    platform/0,
    color_scheme/0,
    log/1, log/2,
    set_transition/1,
    set_root/1,
    set_theme/1,
    register_tap/1,
    clear_taps/0, clear_taps/1,
    exit_app/0,
    safe_area/0, safe_area/1,
    size_class/0, size_class/1,
    reserved_regions/0, reserved_regions/1,
    hinge/0, hinge/1,
    hinge_subscribe/2,
    hinge_unsubscribe/0,
    %% Window scenes (MOB-245; iOS only)
    scenes/0,
    scene_request/0,
    scene_multiple_supported/0,
    %% Device utilities (no permission required)
    haptic/1,
    dismiss_keyboard/0, dismiss_keyboard/1,
    torch/1,
    clipboard_put/1,
    clipboard_get/0,
    share_text/1,
    share_file/3,
    open_url/1,
    open_settings/1,
    %% Permissions
    request_permission/1,
    %% Biometric
    %% Photo library
    %% File picker
    files_pick/1,
    %% Audio recording
    audio_start_recording/1,
    audio_stop_recording/0,
    %% Audio input metering (mic level probe)
    audio_start_input_metering/0,
    audio_input_level/0,
    audio_stop_input_metering/0,
    %% Audio playback
    audio_play/2,
    audio_play_at/3,
    audio_stop_playback/0,
    audio_set_volume/1,
    %% Audio output probes — verify sound is actually working (see Mob.Audio)
    audio_output_status/0,
    audio_output_level/1,
    %% Text-to-speech (no permission required)
    tts_speak/2,
    tts_stop/0,
    tts_voices/0,
    %% Motion sensors
    motion_start/2,
    motion_stop/0,
    %% QR / barcode scanner
    %% Notifications and deep links (Mob.Link)
    take_launch_notification/0,
    take_launch_link/0,
    take_opened_document/0,
    %% Post-mortem — iOS MetricKit ingest (drain-on-demand)
    post_mortem_ios_drain/0,
    %% Post-mortem — Android ApplicationExitInfo ingest (drain-on-demand)
    post_mortem_android_drain/0,
    %% Android: the app's on_start/0 has run (MOB-638)
    runtime_ready/0,
    %% Storage
    storage_dir/1,
    storage_exclude_from_backup/1,
    storage_excluded_from_backup/1,
    storage_save_to_photo_library/1,
    storage_save_to_media_store/2,
    storage_external_files_dir/1,
    %% Alerts / overlays
    alert_open/6,
    action_sheet_open/5,
    alert_answer/2,
    alert_dismiss/1,
    toast_show/2,
    %% WebView
    webview_eval_js/1, webview_eval_js/2,
    webview_post_message/1, webview_post_message/2,
    webview_can_go_back/0, webview_can_go_back/1,
    webview_go_back/0, webview_go_back/1,
    %% Native view components
    register_component/1,
    deregister_component/1,
    %% Device state
    battery_level/0,
    %% Device lifecycle (Mob.Device)
    device_set_dispatcher/1,
    device_battery_state/0,
    device_thermal_state/0,
    device_network_state/0,
    device_low_power_mode/0,
    device_foreground/0,
    device_os_version/0,
    device_app_version/0,
    device_model/0,
    device_orientation/0,
    device_lock_orientation/1,
    device_keep_awake/1,
    %% Screen geometry: public API (Mob.Device.screen_info/0), in every build.
    screen_info/0,
    screen_info/1,
    %% Test harness — native UI inspection and interaction
    ui_tree/0,
    ui_view_tree/0,
    capabilities/0,
    ui_paint_debug/0,
    ui_debug/0,
    tap/1,
    ax_action/2,
    ax_action_at_xy/3,
    tap_xy/2,
    type_text/1,
    delete_backward/0,
    key_press/1,
    clear_text/0,
    long_press_xy/3,
    swipe_xy/4,
    press_down_xy/3,
    press_move_xy/2,
    press_up_xy/2,
    %% Test harness — in-process visual capture and scroll control
    %% (remote-driving: agent gets pixels + deterministic scroll over dist,
    %% no adb/xcrun). See Mob.Test.screenshot/2, scroll_info/2, scroll_to/3.
    screenshot/3,
    sample_region/4,
    scroll_info/1,
    scroll_to/3,
    element_frames/0,
    native_stats/0,
    native_stats_enable/1,
    dropped_events/0,
    reset_dropped_events/0,
    %% Peripheral.VendorUsb (Android USB host; iOS returns :unsupported)
    vendor_usb_list_devices/1,
    vendor_usb_request_permission/1,
    vendor_usb_open/1,
    vendor_usb_bulk_write/3,
    vendor_usb_control_transfer/8,
    vendor_usb_start_reading/2,
    vendor_usb_stop_reading/1,
    vendor_usb_close/1,
    %% Bluetooth Classic (bt_*) was moved to the mob_bluetooth plugin in
    %% Wave 2. Callers should depend on {:mob_bluetooth, "~> ..."} and use
    %% `MobBluetooth.*` — the erl declarations that used to live here were
    %% removed in MOB-54 because they were never wired into iOS
    %% `nif_funcs[]`, so `:mob_nif.bt_*(...)` calls raised `nif_error` at
    %% runtime instead of the plugin surface's documented `:unsupported`
    %% shape.
    %% DNS — see Mob.DNS and guides/dns_on_ios.md
    resolve_ipv4/1
]).

%% The test-harness NIFs: what a release build refuses. iOS compiles them out
%% under MOB_RELEASE (ios/mob_nif.m's nif_funcs[] gates exactly these; `screenshot`
%% comes back with the `ios_release_screenshot` opt-in) and Android's release
%% build gates them at runtime (MOB-510), so in a shipped app each one raises or
%% returns an error. App code must not call them: `mix mob.release` (mob_dev)
%% reads this attribute from the compiled module, without loading it, and fails
%% a release whose own BEAMs call one (MOB-517). This is the one list of them:
%% keep it and the native gates in step (Mob.HarnessNifsTest checks iOS).
-harness_nifs([
    {ui_tree, 0},
    {ui_view_tree, 0},
    {ui_paint_debug, 0},
    {ui_debug, 0},
    {tap, 1},
    {ax_action, 2},
    {ax_action_at_xy, 3},
    {tap_xy, 2},
    {type_text, 1},
    {delete_backward, 0},
    {key_press, 1},
    {clear_text, 0},
    {long_press_xy, 3},
    {press_down_xy, 3},
    {press_move_xy, 2},
    {press_up_xy, 2},
    {swipe_xy, 4},
    {screenshot, 3},
    {sample_region, 4},
    {scroll_info, 1},
    {scroll_to, 3},
    {element_frames, 0},
    {native_stats, 0},
    {native_stats_enable, 1}
]).

-nifs([
    platform/0,
    color_scheme/0,
    log/1,
    log/2,
    set_transition/1,
    set_root/1,
    set_theme/1,
    register_tap/1,
    clear_taps/0,
    clear_taps/1,
    exit_app/0,
    safe_area/0,
    safe_area/1,
    size_class/0,
    size_class/1,
    reserved_regions/0,
    reserved_regions/1,
    hinge/0,
    hinge/1,
    hinge_subscribe/2,
    hinge_unsubscribe/0,
    scenes/0,
    scene_request/0,
    scene_multiple_supported/0,
    haptic/1,
    dismiss_keyboard/0,
    dismiss_keyboard/1,
    torch/1,
    clipboard_put/1,
    clipboard_get/0,
    share_text/1,
    share_file/3,
    open_url/1,
    open_settings/1,
    request_permission/1,
    files_pick/1,
    audio_start_recording/1,
    audio_stop_recording/0,
    audio_start_input_metering/0,
    audio_input_level/0,
    audio_stop_input_metering/0,
    audio_play/2,
    audio_play_at/3,
    audio_stop_playback/0,
    audio_set_volume/1,
    audio_output_status/0,
    audio_output_level/1,
    tts_speak/2,
    tts_stop/0,
    tts_voices/0,
    motion_start/2,
    motion_stop/0,
    take_launch_notification/0,
    take_launch_link/0,
    take_opened_document/0,
    battery_level/0,
    device_set_dispatcher/1,
    device_battery_state/0,
    device_thermal_state/0,
    device_network_state/0,
    device_low_power_mode/0,
    device_foreground/0,
    device_os_version/0,
    device_app_version/0,
    device_model/0,
    device_orientation/0,
    device_lock_orientation/1,
    device_keep_awake/1,
    ui_tree/0,
    ui_view_tree/0,
    capabilities/0,
    ui_paint_debug/0,
    ui_debug/0,
    screen_info/0,
    screen_info/1,
    tap/1,
    ax_action/2,
    ax_action_at_xy/3,
    tap_xy/2,
    type_text/1,
    delete_backward/0,
    key_press/1,
    clear_text/0,
    long_press_xy/3,
    swipe_xy/4,
    press_down_xy/3,
    press_move_xy/2,
    press_up_xy/2,
    screenshot/3,
    sample_region/4,
    scroll_info/1,
    scroll_to/3,
    element_frames/0,
    native_stats/0,
    native_stats_enable/1,
    dropped_events/0,
    reset_dropped_events/0,
    %% Post-mortem — iOS MetricKit ingest (drain-on-demand)
    post_mortem_ios_drain/0,
    %% Post-mortem — Android ApplicationExitInfo ingest (drain-on-demand)
    post_mortem_android_drain/0,
    %% Android: the app's on_start/0 has run (MOB-638)
    runtime_ready/0,
    %% Storage
    storage_dir/1,
    storage_exclude_from_backup/1,
    storage_excluded_from_backup/1,
    storage_save_to_photo_library/1,
    storage_save_to_media_store/2,
    storage_external_files_dir/1,
    %% Alerts / overlays
    alert_open/6,
    action_sheet_open/5,
    alert_answer/2,
    alert_dismiss/1,
    toast_show/2,
    %% WebView
    webview_eval_js/1,
    webview_eval_js/2,
    webview_post_message/1,
    webview_post_message/2,
    webview_can_go_back/0,
    webview_can_go_back/1,
    webview_go_back/0,
    webview_go_back/1,
    %% Native view components
    register_component/1,
    deregister_component/1,
    %% Peripheral.VendorUsb
    vendor_usb_list_devices/1,
    vendor_usb_request_permission/1,
    vendor_usb_open/1,
    vendor_usb_bulk_write/3,
    vendor_usb_control_transfer/8,
    vendor_usb_start_reading/2,
    vendor_usb_stop_reading/1,
    vendor_usb_close/1,
    %% Bluetooth Classic (bt_*) was moved to the mob_bluetooth plugin in
    %% Wave 2 — see the -export note above. Removed from -nifs here so
    %% load_nif no longer looks for symbols that don't exist in iOS
    %% nif_funcs[]. MOB-54.
    %% DNS — in-process getaddrinfo so iOS apps bypass BEAM's
    %% broken inet_gethost path. See `Mob.DNS` for the Elixir
    %% wrapper and `guides/dns_on_ios.md` for the why.
    resolve_ipv4/1
]).

-on_load(init/0).

init() -> erlang:load_nif("mob_nif", 0).

platform() -> erlang:nif_error(not_loaded).
color_scheme() -> erlang:nif_error(not_loaded).
log(_Msg) -> erlang:nif_error(not_loaded).
log(_Level, _Msg) -> erlang:nif_error(not_loaded).
set_transition(_Trans) -> erlang:nif_error(not_loaded).
set_root(_Json) -> erlang:nif_error(not_loaded).

%% set_theme(JsonBinary) — push resolved theme palette to the native side.
%% Lets Compose's MaterialTheme / SwiftUI environment follow runtime
%% Mob.Theme.set/1 calls instead of being baked into the host project's
%% MainActivity / app entry point. Called from Mob.Theme.set/1; the host
%% bridge consumes via MobBridge.setTheme(json) on Android (no-op on iOS,
%% which doesn't currently route Mob.Theme through native chrome).
set_theme(_Json) -> erlang:nif_error(not_loaded).
register_tap(_Pid) -> erlang:nif_error(not_loaded).
clear_taps() -> erlang:nif_error(not_loaded).
%% clear_taps(SceneId) — start building the next frame for the window scene
%% SceneId (a UISceneSession persistentIdentifier binary). Mob.Renderer calls it
%% instead of clear_taps/0 for a router bound to a scene; see
%% decisions/2026-10-02-one-router-per-window-scene.md.
clear_taps(_SceneId) -> erlang:nif_error(not_loaded).
exit_app() -> erlang:nif_error(not_loaded).
safe_area() -> erlang:nif_error(not_loaded).
%% safe_area(SceneId) — as safe_area/0, for that scene's window.
safe_area(_SceneId) -> erlang:nif_error(not_loaded).
%% {Horizontal, Vertical}, each compact | regular, for the app's window, or
%% no_window when there is none yet (iOS before a scene connects; Android
%% before an activity is attached). See Mob.SizeClass.
size_class() -> erlang:nif_error(not_loaded).
%% size_class(SceneId) — as size_class/0, for that scene's window.
size_class(_SceneId) -> erlang:nif_error(not_loaded).
%% The window's reserved regions (MOB-202): a list of
%% #{kind => division | occlusion, frame => {X, Y, W, H},
%%   margins => #{top, right, bottom, left}, active => boolean()},
%% inactive regions included, or no_window before the window has laid out
%% (iOS). On Android, one division per fold of the app's window (MOB-635);
%% [] on iOS before 27.1. See Mob.ReservedRegions.
reserved_regions() -> erlang:nif_error(not_loaded).
%% reserved_regions(SceneId) — as reserved_regions/0, for that scene's window
%% (iOS only).
reserved_regions(_SceneId) -> erlang:nif_error(not_loaded).
%% The window's hinge (MOB-243; Android MOB-635): {closed | partially_open |
%% fully_open, AngleRadians}, or nil with no hinge reading (no hinge, iOS
%% before 27.1, an Android foldable without a hinge-angle sensor or whose
%% window can't tell, no window yet). See Mob.Hinge.
hinge() -> erlang:nif_error(not_loaded).
%% hinge(SceneId) — as hinge/0, for that scene's window (iOS only).
hinge(_SceneId) -> erlang:nif_error(not_loaded).
%% hinge_subscribe(SceneId | nil, ThrottleMs) — send the calling process
%% {mob_hinge, Status, AngleRadians} for that window's hinge, the current
%% reading at once and then through a ThrottleMs throttle (>= 16). ok; on
%% Android {error, too_many_subscribers} past 256 live subscribers.
%% Mob.Screen.Server calls it for Mob.Hinge.
hinge_subscribe(_SceneId, _ThrottleMs) -> erlang:nif_error(not_loaded).
%% hinge_unsubscribe() — the calling process gets no more hinge readings. ok.
hinge_unsubscribe() -> erlang:nif_error(not_loaded).
%% [{SceneId, IsDefault}] for every attached window scene, oldest first. See
%% Mob.Scenes.
scenes() -> erlang:nif_error(not_loaded).
%% Ask the OS for a new window scene. ok | {error, unsupported}; an async
%% refusal arrives at the caller as {mob_scene, request_failed, Reason}.
scene_request() -> erlang:nif_error(not_loaded).
%% Whether this app and device can show more than one window scene.
scene_multiple_supported() -> erlang:nif_error(not_loaded).
haptic(_Type) -> erlang:nif_error(not_loaded).
dismiss_keyboard() -> erlang:nif_error(not_loaded).
dismiss_keyboard(_SceneId) -> erlang:nif_error(not_loaded).
torch(_State) -> erlang:nif_error(not_loaded).
clipboard_put(_Text) -> erlang:nif_error(not_loaded).
clipboard_get() -> erlang:nif_error(not_loaded).
share_text(_Text) -> erlang:nif_error(not_loaded).
share_file(_Path, _Mime, _Title) -> erlang:nif_error(not_loaded).
open_url(_Url) -> erlang:nif_error(not_loaded).
open_settings(_Target) -> erlang:nif_error(not_loaded).
request_permission(_Cap) -> erlang:nif_error(not_loaded).
files_pick(_MimeTypes) -> erlang:nif_error(not_loaded).
audio_start_recording(_OptsJson) -> erlang:nif_error(not_loaded).
audio_stop_recording() -> erlang:nif_error(not_loaded).
audio_start_input_metering() -> erlang:nif_error(not_loaded).
audio_input_level() -> erlang:nif_error(not_loaded).
audio_stop_input_metering() -> erlang:nif_error(not_loaded).
audio_play(_Path, _OptsJson) -> erlang:nif_error(not_loaded).
audio_play_at(_Path, _OptsJson, _AtWallMs) -> erlang:nif_error(not_loaded).
audio_stop_playback() -> erlang:nif_error(not_loaded).
audio_set_volume(_Volume) -> erlang:nif_error(not_loaded).
audio_output_status() -> erlang:nif_error(not_loaded).
audio_output_level(_Source) -> erlang:nif_error(not_loaded).
tts_speak(_Text, _OptsJson) -> erlang:nif_error(not_loaded).
tts_stop() -> erlang:nif_error(not_loaded).
tts_voices() -> erlang:nif_error(not_loaded).
motion_start(_Sensors, _Interval) -> erlang:nif_error(not_loaded).
motion_stop() -> erlang:nif_error(not_loaded).
take_launch_notification() -> erlang:nif_error(not_loaded).
%% take_launch_link/0 — pop the oldest URL native stored for the router
%% (Mob.Link) while it was not registered: a binary, or none.
take_launch_link() -> erlang:nif_error(not_loaded).
take_opened_document() -> erlang:nif_error(not_loaded).
%% post_mortem_ios_drain/0 — copy and clear the in-memory MetricKit payload
%% queue. iOS attaches a MXMetricManagerSubscriber lazily on the first call
%% and delivers payloads to it on a background queue thereafter; each call
%% here returns whatever has accumulated since the last drain. Returns a
%% list of #{kind => atom(), top_frame => #{binary => binary(), offset => integer()},
%% timestamp_ms => integer(), raw_json => binary()} maps, or [] when the
%% platform does not export MetricKit (Android, iOS < 14) or the queue is
%% empty. Called by Mob.PostMortem.IOS.sweep/0.
post_mortem_ios_drain() -> erlang:nif_error(not_loaded).
%% post_mortem_android_drain/0 — pull ApplicationExitInfo history since the
%% persisted last-seen marker. Returns a list of #{reason_code, pid,
%% timestamp_ms, process_name, description} maps, or [] on iOS, on
%% Android < 11 (API 30, where getHistoricalProcessExitReasons was added),
%% or when the marker filters everything out. Called by
%% Mob.PostMortem.Android.sweep/0.
post_mortem_android_drain() -> erlang:nif_error(not_loaded).
%% runtime_ready/0 — Android: the app's start/0 has run on_start/0, so a
%% background entry point waiting in MobRuntime.awaitReady can deliver into it
%% (MOB-638). ok. Not on iOS, where nothing waits. Called by
%% Mob.App.mark_ready/0.
runtime_ready() -> erlang:nif_error(not_loaded).
battery_level() -> erlang:nif_error(not_loaded).
device_set_dispatcher(_Pid) -> erlang:nif_error(not_loaded).
device_battery_state() -> erlang:nif_error(not_loaded).
device_thermal_state() -> erlang:nif_error(not_loaded).
device_network_state() -> erlang:nif_error(not_loaded).
device_low_power_mode() -> erlang:nif_error(not_loaded).
device_foreground() -> erlang:nif_error(not_loaded).
device_os_version() -> erlang:nif_error(not_loaded).
%% device_app_version() -> binary() | nil
%% Store-visible version: CFBundleShortVersionString / PackageInfo.versionName.
device_app_version() -> erlang:nif_error(not_loaded).
device_model() -> erlang:nif_error(not_loaded).
device_orientation() -> erlang:nif_error(not_loaded).
device_lock_orientation(_Orientation) -> erlang:nif_error(not_loaded).
device_keep_awake(_On) -> erlang:nif_error(not_loaded).
ui_tree() -> erlang:nif_error(not_loaded).
%% ui_view_tree() -> nested map (iOS) | JSON binary (Android) | {error, Reason}
%% Node shape: #{type, label, value, frame, bg_color, text_color, children}.
%% bg_color/text_color are the colours the view actually painted, as
%% 0xAARRGGBB integers (see guides/theming.md), or nil.
ui_view_tree() -> erlang:nif_error(not_loaded).
capabilities() -> erlang:nif_error(not_loaded).
%% ui_paint_debug() -> JSON binary censusing where colour lives in the native
%% view tree, grouped by view/layer class. Diagnostic for when ui_view_tree
%% reports nil colours — tells you which property the renderer actually set.
%% iOS only; Android has no implementation, so the stub raises there.
ui_paint_debug() -> erlang:nif_error(not_loaded).
ui_debug() -> erlang:nif_error(not_loaded).
screen_info() -> erlang:nif_error(not_loaded).
%% screen_info(SceneId) — as screen_info/0, for that scene's screen and window
%% (iOS, MOB-245); no_window for a scene native doesn't hold.
screen_info(_SceneId) -> erlang:nif_error(not_loaded).
tap(_Label) -> erlang:nif_error(not_loaded).
ax_action(_Match, _Action) -> erlang:nif_error(not_loaded).
ax_action_at_xy(_X, _Y, _Action) -> erlang:nif_error(not_loaded).
%% tap_xy(X, Y) -> ok | {error, Reason}
%% ok is only returned when the tap demonstrably reached the BEAM (a tap/focus/
%% change/submit/select event arrived within 300ms). Reason is one of
%% no_view_at_point | no_element_at_point (simulator) | no_effect | Probe.
%% See Mob.Test.tap_xy/3 for the per-platform capabilities behind those.
tap_xy(_X, _Y) -> erlang:nif_error(not_loaded).
type_text(_Text) -> erlang:nif_error(not_loaded).
delete_backward() -> erlang:nif_error(not_loaded).
key_press(_Key) -> erlang:nif_error(not_loaded).
clear_text() -> erlang:nif_error(not_loaded).
long_press_xy(_X, _Y, _Ms) -> erlang:nif_error(not_loaded).
swipe_xy(_X1, _Y1, _X2, _Y2) -> erlang:nif_error(not_loaded).
%% Held press (MOB-380): a finger that stays down across calls. Android
%% dispatches in-process MotionEvents; iOS returns {error, not_supported}.
%% press_down_xy(X, Y, MaxHoldMs) -> ok | {error, Reason}
press_down_xy(_X, _Y, _MaxHoldMs) -> erlang:nif_error(not_loaded).
press_move_xy(_X, _Y) -> erlang:nif_error(not_loaded).
press_up_xy(_X, _Y) -> erlang:nif_error(not_loaded).
%% In-process visual capture + scroll control (see Mob.Test).
%% screenshot(Format, Quality, Scale) -> Binary (PNG/JPEG bytes) | {error, Reason}
%%   Format :: png | jpeg, Quality :: 0..100 (jpeg), Scale :: float
%% scroll_info(Id) -> #{offset, content, viewport, max_offset, kind} | {error, Reason}
%% scroll_to(Id, X, Y) -> ok | {error, Reason}
screenshot(_Format, _Quality, _Scale) -> erlang:nif_error(not_loaded).
%% sample_region(X, Y, W, H) -> {ok, PixelW, PixelH, RGBA} | {error, Reason}
%%   X/Y/W/H are window points (the element_frames/0 space); RGBA is
%%   PixelW*PixelH*4 bytes of 8-bit RGBA at the native screen scale.
%%   Reason :: empty_region | offscreen | no_window | capture_failed.
%% Pixel sampling is the only reliable way to verify a drawn colour on iOS 26 —
%% see Mob.Test.sample_color/2. iOS only; the stub raises on Android.
sample_region(_X, _Y, _W, _H) -> erlang:nif_error(not_loaded).
scroll_info(_Id) -> erlang:nif_error(not_loaded).
scroll_to(_Id, _X, _Y) -> erlang:nif_error(not_loaded).
%% element_frames() -> JSON binary {"id":[x,y,w,h],...} of on-screen frames for
%% every rendered node that carries an :id (logical points iOS / dp Android).
%% Lets an agent locate + drive elements by id without a screenshot.
element_frames() -> erlang:nif_error(not_loaded).

%% native_stats() -> JSON binary of native frame timings, newest first:
%%   {"enabled":bool,"recorded":N,"dropped":M,
%%    "samples":[{"apply_us":F,"transition":S,"seq":N},...]}
%% Measures main-thread busy time applying a tree, which is the half
%% Mob.RenderStats cannot see. Off until native_stats_enable(true).
native_stats() -> erlang:nif_error(not_loaded).

%% native_stats_enable(true | false) -> ok
%% Enabling also clears the sample window, so a run never reports samples
%% from an earlier one.
native_stats_enable(_On) -> erlang:nif_error(not_loaded).

%% dropped_events() -> [{Kind, Reason, Count}]
%% Native events the bridge dropped instead of delivering, since boot or the
%% last reset, one entry per kind/reason with a nonzero count (MOB-512). Kind is
%% tap | press | long_press | double_tap | swipe | change | focus | blur |
%% submit | select | dismiss | compose | scroll | drag | pinch | rotate |
%% pointer_move | touch | component; Reason is stale_handle | no_handler |
%% throttled | no_slot. See Mob.Test.dropped_events/1.
dropped_events() -> erlang:nif_error(not_loaded).

%% reset_dropped_events() -> ok
reset_dropped_events() -> erlang:nif_error(not_loaded).
storage_dir(_Location) -> erlang:nif_error(not_loaded).
storage_exclude_from_backup(_Path) -> erlang:nif_error(not_loaded).
storage_excluded_from_backup(_Path) -> erlang:nif_error(not_loaded).
storage_save_to_photo_library(_Path) -> erlang:nif_error(not_loaded).
storage_save_to_media_store(_Path, _Type) -> erlang:nif_error(not_loaded).
storage_external_files_dir(_Type) -> erlang:nif_error(not_loaded).
alert_open(_Id, _Owner, _SceneId, _Title, _Message, _ButtonsJson) -> erlang:nif_error(not_loaded).
action_sheet_open(_Id, _Owner, _SceneId, _Title, _ButtonsJson) -> erlang:nif_error(not_loaded).
alert_answer(_Id, _ButtonIndex) -> erlang:nif_error(not_loaded).
alert_dismiss(_Id) -> erlang:nif_error(not_loaded).
toast_show(_Message, _Duration) -> erlang:nif_error(not_loaded).
webview_eval_js(_Code) -> erlang:nif_error(not_loaded).
webview_eval_js(_SceneId, _Code) -> erlang:nif_error(not_loaded).
webview_post_message(_Json) -> erlang:nif_error(not_loaded).
webview_post_message(_SceneId, _Json) -> erlang:nif_error(not_loaded).
webview_can_go_back() -> erlang:nif_error(not_loaded).
webview_can_go_back(_SceneId) -> erlang:nif_error(not_loaded).
webview_go_back() -> erlang:nif_error(not_loaded).
webview_go_back(_SceneId) -> erlang:nif_error(not_loaded).
register_component(_Pid) -> erlang:nif_error(not_loaded).
deregister_component(_Handle) -> erlang:nif_error(not_loaded).
%% Peripheral.VendorUsb
vendor_usb_list_devices(_FilterJson) -> erlang:nif_error(not_loaded).
vendor_usb_request_permission(_Ref) -> erlang:nif_error(not_loaded).
vendor_usb_open(_OptsJson) -> erlang:nif_error(not_loaded).
vendor_usb_bulk_write(_Session, _Bytes, _TimeoutMs) -> erlang:nif_error(not_loaded).
vendor_usb_control_transfer(
    _Session, _RequestType, _Request, _Value, _Index, _Data, _Length, _TimeoutMs
) ->
    erlang:nif_error(not_loaded).
vendor_usb_start_reading(_Session, _ChunkBytes) -> erlang:nif_error(not_loaded).
vendor_usb_stop_reading(_Session) -> erlang:nif_error(not_loaded).
vendor_usb_close(_Session) -> erlang:nif_error(not_loaded).
resolve_ipv4(_Host) -> erlang:nif_error(not_loaded).
