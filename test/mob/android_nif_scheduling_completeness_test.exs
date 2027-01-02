# Source-contract test: NIF registration flags are a property of the native
# table, which Elixir cannot execute.
# credo:disable-for-this-file Jump.CredoChecks.VacuousTest
defmodule Mob.AndroidNifSchedulingCompletenessTest do
  @moduledoc """
  Every NIF registered in `android/jni/mob_nif.zig` is classified, so adding
  one without deciding how it schedules fails the build. The iOS table has the
  same check in `nif_scheduling_completeness_test.exs`; read its moduledoc for
  why a hand-kept list of the NIFs someone remembered is not enough.

  Android differs in where the bodies are. A NIF that calls into `MobBridge.kt`
  does its work in the app's copy of mob_new's template, not in this repo, so
  deciding means reading the Zig here and the Kotlin there. Waiting counts when
  it is on the UI thread, another thread, or a binder round-trip to a system
  service (`device_battery_state`, `device_app_version`).
  """
  use ExUnit.Case, async: true

  @android Path.expand("../../android/jni/mob_nif.zig", __DIR__)

  # Waits, so IO_BOUND: Android's default argv has one normal scheduler, and a
  # NIF that waits on it stops every process in the app.
  #
  # - The UI thread: the input and harness NIFs and the held press (see
  #   input_nif_scheduling_test.exs), clipboard_get, safe_area,
  #   webview_can_go_back.
  # - Binder round-trips: device_battery_state (BatteryManager twice),
  #   device_app_version (PackageManager), post_mortem_android_drain
  #   (ActivityManager, plus a marker file).
  # - Other threads or the system: audio_output_level (a Visualizer window),
  #   tts_voices (the first call waits for TextToSpeech to bind),
  #   vendor_usb_stop_reading (waits for the reads to stop), resolve_ipv4
  #   (getaddrinfo).
  # - storage_save_to_media_store: a MobBridge.kt from a mob_new template older
  #   than 0.7.2 copies the whole file inside the call, and an app keeps its
  #   bridge when it updates mob. See
  #   decisions/2026-12-31-media-store-saves-are-dirty-io.md.
  @waits ~w(
    audio_output_level clear_text clipboard_get delete_backward
    device_app_version device_battery_state long_press_xy
    post_mortem_android_drain press_down_xy press_move_xy press_up_xy
    resolve_ipv4 safe_area screen_info scroll_to storage_save_to_media_store
    swipe_xy tap tap_xy tts_voices type_text vendor_usb_stop_reading
    webview_can_go_back
  )

  # Works on the calling thread (tree walks, JSON, image encoding), so
  # CPU_BOUND. set_transition only stores an atom under the tap mutex, which
  # set_root holds while it builds a frame; it matches iOS.
  @cpu_heavy ~w(
    element_frames native_stats screenshot set_root set_transition ui_debug
    ui_tree ui_view_tree
  )

  # Returns promptly, so a normal scheduler. Their bodies are all in
  # mob_nif.zig and never call into MobBridge.kt: stubs (ax_action, key_press,
  # storage_save_to_photo_library, ...), reads of values the bridge pushed
  # earlier (device_network_state, device_orientation, hinge, the take_*
  # queues), short mutex sections (register_tap, clear_taps, components),
  # Build fields and the activity's Configuration (device_model, size_class).
  @returns_promptly ~w(
    ax_action ax_action_at_xy capabilities clear_taps deregister_component
    device_foreground device_low_power_mode device_model device_network_state
    device_orientation device_os_version device_set_dispatcher
    device_thermal_state dropped_events hinge hinge_subscribe hinge_unsubscribe
    key_press log platform post_mortem_ios_drain register_component register_tap
    reserved_regions reset_dropped_events runtime_ready size_class
    storage_exclude_from_backup storage_excluded_from_backup
    storage_save_to_photo_library take_launch_link take_launch_notification
    take_opened_document
  )

  # On a normal scheduler and calling into MobBridge.kt, but not yet audited
  # body by body the way the lists above were. Most only post to the UI thread
  # and return. Some make binder calls on the calling thread, which the rule
  # above says should be dirty, for example audio_output_status (AudioManager),
  # audio_input_level (MediaRecorder), motion_start (SensorManager), torch
  # (CameraManager), the vendor_usb ones that use UsbManager. Deciding those
  # changes scheduling for apps and gets its own change. This list may only
  # shrink: a new NIF goes in one of the lists above, after reading its body.
  @calls_bridge_not_audited ~w(
    action_sheet_open alert_answer alert_dismiss alert_open audio_input_level
    audio_output_status audio_play audio_play_at audio_set_volume
    audio_start_input_metering audio_start_recording audio_stop_input_metering
    audio_stop_playback audio_stop_recording clipboard_put color_scheme
    device_keep_awake device_lock_orientation dismiss_keyboard exit_app
    files_pick haptic motion_start motion_stop native_stats_enable open_settings
    open_url request_permission scroll_info set_theme share_file share_text
    storage_dir storage_external_files_dir toast_show torch tts_speak tts_stop
    vendor_usb_bulk_write vendor_usb_close vendor_usb_control_transfer
    vendor_usb_list_devices vendor_usb_open vendor_usb_request_permission
    vendor_usb_start_reading webview_eval_js webview_go_back
    webview_post_message
  )

  @lists [
    waits: @waits,
    cpu_heavy: @cpu_heavy,
    returns_promptly: @returns_promptly,
    calls_bridge_not_audited: @calls_bridge_not_audited
  ]

  setup_all do
    source = File.read!(@android)
    [_, table] = String.split(source, "const nif_funcs = [_]erts.ErlNifFunc{", parts: 2)
    [table | _] = String.split(table, "\n};", parts: 2)

    registrations =
      Regex.scan(
        ~r/\.\{ \.name = "(\w+)", \.arity = \d+, \.fptr = \w+, \.flags = ([\w.]+) \}/,
        table
      )

    # Each entry on its own line; one the regex missed would go unchecked.
    assert length(registrations) == length(Regex.scan(~r/\.\{ \.name = "/, table))

    flags =
      Enum.group_by(registrations, fn [_, name, _] -> name end, fn [_, _, flags] -> flags end)

    {:ok, flags: flags}
  end

  test "every registered Android NIF is classified, once", %{flags: flags} do
    classified = Enum.flat_map(@lists, fn {_, names} -> names end)
    assert classified -- Enum.uniq(classified) == [], "a NIF is in two lists"

    registered = MapSet.new(Map.keys(flags))
    unclassified = MapSet.difference(registered, MapSet.new(classified))

    assert MapSet.size(unclassified) == 0,
           """
           These Android NIFs are registered but not classified:

               #{unclassified |> Enum.sort() |> Enum.join(", ")}

           Read each body, in mob_nif.zig and, if it calls MobBridge, in
           mob_new's MobBridge.kt template, and add it to one of the lists in
           this file. One that waits on the UI thread, another thread or a
           binder call and stays on a normal scheduler stalls every process in
           the app.
           """

    stale = MapSet.difference(MapSet.new(classified), registered)

    assert MapSet.size(stale) == 0,
           "classified but no longer registered: #{stale |> Enum.sort() |> Enum.join(", ")}"
  end

  test "anything that waits is IO_BOUND", %{flags: flags} do
    for name <- @waits do
      assert flags[name] == ["erts.ERL_NIF_DIRTY_JOB_IO_BOUND"],
             "#{name} waits but is registered #{inspect(flags[name])}: it stalls every " <>
               "process in the app for as long as it waits"
    end
  end

  test "anything that computes is CPU_BOUND", %{flags: flags} do
    for name <- @cpu_heavy do
      assert flags[name] == ["erts.ERL_NIF_DIRTY_JOB_CPU_BOUND"],
             "#{name} is registered #{inspect(flags[name])}, expected CPU_BOUND"
    end
  end

  test "the rest stay on a normal scheduler", %{flags: flags} do
    # A dirty hop for a NIF that returns straight away buys nothing and queues
    # behind the one dirty IO scheduler. One in the unaudited list that is made
    # dirty moves to @waits, with its reason.
    for name <- @returns_promptly ++ @calls_bridge_not_audited,
        flag <- flags[name] do
      assert flag == "0", "#{name} is listed as on a normal scheduler but is #{flag}"
    end
  end
end
