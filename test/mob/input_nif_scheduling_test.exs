# Source-contract test: NIF registration flags are a property of the native
# tables, which Elixir cannot execute. Guards MOB-160.
# credo:disable-for-this-file Jump.CredoChecks.VacuousTest
defmodule Mob.InputNifSchedulingTest do
  use ExUnit.Case, async: true

  @root Path.expand("../..", __DIR__)

  # Every one of these blocks a scheduler waiting on the platform UI thread.
  # See decisions/2026-09-05-input-nifs-are-dirty-io.md.
  # `tap_by_label` is deliberately absent: it appears in the capabilities
  # atom list but has no registration entry on either platform.
  @blocking_input_nifs ~w(
    tap tap_xy long_press_xy swipe_xy
    type_text delete_backward clear_text
  )

  # iOS-only, and the asymmetry is real rather than an oversight: iOS's
  # nif_key_press dispatch_syncs to the main queue, while Android's is a
  # hardcoded :not_implemented stub that never touches the UI thread. iOS also
  # blocks in its accessibility lookups — nif_ax_action_at_xy sleeps up to
  # 4 x 50ms retrying — where Android has no AX path at all.
  @ios_only_blocking ~w(key_press ax_action ax_action_at_xy)

  # The rest of the harness and device surface that waits on the UI thread
  # (MOB-164). These were left on a normal scheduler when the input NIFs were
  # flagged, which made the rule stated in
  # decisions/2026-09-05-input-nifs-are-dirty-io.md false of its own codebase:
  # three of the Android ones waited on a latch with no timeout at all.
  #
  # `device_battery_state` waits on the main queue on iOS and on two binder
  # round-trips to the battery service on Android (MOB-456).
  @blocking_both ~w(screen_info scroll_to clipboard_get webview_can_go_back safe_area
                    device_battery_state)

  # MOB-380's held press: each call waits on the main looper (and on any
  # gesture holding the gesture mutex). iOS's are stubs that return
  # :not_supported, so they stay on a normal scheduler there.
  @android_only_blocking ~w(press_down_xy press_move_xy press_up_xy)

  # iOS blocks on these; Android answers them without touching the UI thread,
  # so flagging them there would buy a scheduler hop and nothing.
  #
  # `audio_stop_playback` and `audio_set_volume` are deliberately absent. They
  # look like they block — both contain `dispatch_sync` — but it is nested
  # inside a `dispatch_async` block, so it runs on the main thread and never
  # on the scheduler. Flagging them by grepping for the token is exactly the
  # mistake this file exists to prevent, and it was made here first.
  @ios_only_ui_thread ~w(scroll_info color_scheme set_theme
                         device_foreground device_orientation battery_level)

  describe "Android" do
    setup do
      %{source: File.read!(Path.join(@root, "android/jni/mob_nif.zig"))}
    end

    test "every blocking input NIF is registered dirty IO-bound", %{source: source} do
      for name <- @blocking_input_nifs ++ @blocking_both ++ @android_only_blocking do
        entry = registration(source, ~r/\.\{ \.name = "#{name}", .*?\}/s)

        assert entry =~ "ERL_NIF_DIRTY_JOB_IO_BOUND",
               """
               #{name} is registered on a normal scheduler.

               Android's default argv is `-S 1:1` — one normal scheduler — so a
               NIF that waits on the main thread stops every process on the
               device for as long as it waits. A long press holds for its full
               duration by design.

                   #{entry}
               """
      end
    end

    test "saving to the media store is dirty IO-bound", %{source: source} do
      # A MobBridge.kt from an older mob_new template copies the whole file
      # inside the call, and an app keeps its bridge when it updates mob. See
      # decisions/2026-12-31-media-store-saves-are-dirty-io.md.
      entry = registration(source, ~r/\.\{ \.name = "storage_save_to_media_store", .*?\}/s)
      assert entry =~ "ERL_NIF_DIRTY_JOB_IO_BOUND", entry
    end

    test "the app's own default argv still has exactly one normal scheduler" do
      # If this ever changes, the reasoning above gets weaker, not wrong —
      # but the decision record should be revisited rather than silently drift.
      # Matched loosely: the spacing is `zig fmt` column alignment computed
      # from the longest key in that struct, so renaming a neighbouring flag
      # would otherwise fail this test with a message about scheduler counts
      # that had not changed.
      beam = File.read!(Path.join(@root, "android/jni/mob_beam.zig"))
      assert beam =~ ~r/"-S",\s+"1:1"/
    end

    test "key_press is NOT dirty, because Android's is a stub" do
      # Guards the inverse claim. A dirty scheduler hop to return an atom is
      # pure overhead, and flagging it would make the rule above ("it is dirty
      # because it waits") false of one of its own members.
      source = File.read!(Path.join(@root, "android/jni/mob_nif.zig"))
      entry = registration(source, ~r/\.\{ \.name = "key_press", .*?\}/s)

      assert entry =~ ".flags = 0",
             "Android's nif_key_press returns :not_implemented without touching " <>
               "the UI thread; it has nothing to wait for.\n\n    #{entry}"
    end
  end

  describe "iOS" do
    setup do
      %{source: File.read!(Path.join(@root, "ios/mob_nif.m"))}
    end

    test "every blocking input NIF is registered dirty IO-bound", %{source: source} do
      for name <-
            @blocking_input_nifs ++
              @ios_only_blocking ++
              @blocking_both ++
              @ios_only_ui_thread do
        entry = registration(source, ~r/\{"#{name}", \d+, nif_\w+, [^}]*\}/)

        assert entry =~ "ERL_NIF_DIRTY_JOB_IO_BOUND",
               """
               #{name} is registered on a normal scheduler.

               nif_long_press_xy sleeps for the caller's full duration via
               [NSThread sleepForTimeInterval:], and the rest dispatch_sync to
               the main queue.

                   #{entry}
               """
      end
    end
  end

  # Matches the registration entry, not merely the name: the name also appears
  # in the capabilities list and in doc comments, and asserting against those
  # would pass no matter what the flags said.
  defp registration(source, regex) do
    case Regex.run(regex, source) do
      [entry] -> entry
      nil -> flunk("no NIF registration entry matched #{inspect(regex.source)}")
    end
  end
end
