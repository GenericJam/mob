# These source-contract tests guard native behaviour that Elixir cannot execute.
# credo:disable-for-this-file Jump.CredoChecks.VacuousTest
defmodule Mob.HingeNativeSourceTest do
  # MOB-243. The hinge API is iOS 27.1 and exists only in the iOS 27.1 SDK.
  # mob keeps its iOS 17 floor and still builds with Xcode 27.0 and 26.x
  # (decision 8 of decisions/2026-10-01-fold-aware-layouts.md), so every use
  # is behind mob_dev's compile-time SDK define (MOB_IOS_SDK_27_1) AND a
  # runtime availability check. The throttle itself (ios/mob_hinge_gate.h)
  # runs on the host in test/native/hinge_gate_test.c; these pin that every
  # reading goes through it, to subscribed screens only.
  use ExUnit.Case, async: true

  alias Mob.Test.NativeSource

  @ios Path.expand("../../ios", __DIR__)

  @symbols ["UIHingeInteraction", "UIHinge"]

  defp swift_sources do
    @ios
    |> Path.join("*.swift")
    |> Path.wildcard()
    |> Map.new(&{Path.basename(&1), &1 |> File.read!() |> NativeSource.code_only()})
  end

  defp nif, do: @ios |> Path.join("mob_nif.m") |> File.read!() |> NativeSource.code_only(:objc)

  test "every iOS 27.1 hinge use is behind the SDK define and an availability check" do
    uses =
      for {file, source} <- swift_sources(),
          lines = String.split(source, "\n"),
          {line, index} <- Enum.with_index(lines, 1),
          Enum.any?(@symbols, &String.contains?(line, &1)) do
        {file, index, lines}
      end

    assert uses != [], "no hinge use found: the observation moved or was renamed"

    for {file, line_no, lines} <- uses do
      assert {"#if MOB_IOS_SDK_27_1", block} = NativeSource.enclosing_if(lines, line_no),
             "#{file}:#{line_no} uses 27.1 API outside `#if MOB_IOS_SDK_27_1`"

      assert block =~ "#available(iOS 27.1, *)" or block =~ "@available(iOS 27.1, *)",
             "#{file}:#{line_no} uses 27.1 API without an iOS 27.1 availability check"
    end
  end

  test "Objective-C never names the 27.1 API" do
    refute nif() =~ "UIHinge"
  end

  test "every window's root controller observes the hinge and reports each reading" do
    model = swift_sources() |> Map.fetch!("MobViewModel.swift")

    load = NativeSource.region(model, "override public func viewDidLoad() {", "\n    }")
    assert load =~ "mobObserveHinge()"

    observe = NativeSource.region(model, "private func mobObserveHinge() {", "#endif")

    assert observe =~
             ~r/if #available\(iOS 27\.1, \*\) \{\s+view\.addInteraction\(UIHingeInteraction \{ \[weak self\] _, update in\s+self\?\.mobReportHinge\(update\.hinge\)/
  end

  # UIKit's `unknown` has no counterpart in SwiftUI's DeviceHinge or in
  # Mob.Hinge's statuses: such a reading sends nothing.
  test "an unknown status is dropped, a nil hinge clears the window's reading" do
    model = swift_sources() |> Map.fetch!("MobViewModel.swift")

    report =
      NativeSource.region(model, "private func mobReportHinge(_ hinge: UIHinge?) {", "#endif")

    assert report =~ "mob_notify_hinge(scene, .none, 0)"
    assert report =~ "case .closed: status = .closed"
    assert report =~ "case .partiallyOpen: status = .partiallyOpen"
    assert report =~ "case .fullyOpen: status = .fullyOpen"

    assert report =~
             ~r/default: return\s+\}\s+mob_notify_hinge\(scene, status, Double\(hinge\.angle\)\)/

    refute report =~ ".unknown"

    notify = NativeSource.region(nif(), "void mob_notify_hinge(", "static void mob_hinge_forget(")
    assert notify =~ "[g_hinge_readings removeObjectForKey:scene];"
  end

  test "a reading goes only to the screens subscribed to its window, each through its throttle" do
    source = nif()

    notify =
      NativeSource.region(source, "void mob_notify_hinge(", "static void mob_hinge_forget(")

    assert notify =~
             "for (MobHingeSubscriber *sub in [g_hinge_subscribers copy])\n" <>
               "        if (mob_window_scene_for(sub.sceneId) == scene)\n" <>
               "            mob_hinge_offer(sub, (int)status, angle);"

    refute notify =~ "mob_send_window_message"
    refute notify =~ "enif_send"

    offer =
      NativeSource.region(source, "static void mob_hinge_offer(", "void mob_notify_hinge(")

    assert offer =~ "mob_hinge_gate_offer(&sub->gate, (int64_t)mob_now_ns(),"

    assert offer =~
             "if (superseded)\n        mob_drop_record(MOB_DROP_HINGE, MOB_DROP_THROTTLED);"

    assert offer =~ "if (verdict == MOB_HINGE_SEND)\n        mob_hinge_send(sub, status, angle);"

    assert offer =~
             "else if (verdict == MOB_HINGE_HOLD)\n        mob_hinge_schedule_flush(sub, wait_ns);"

    # The trailing edge: the held reading is sent once due, never early.
    flush =
      NativeSource.region(
        source,
        "static void mob_hinge_schedule_flush(",
        "static void mob_hinge_offer("
      )

    assert flush =~
             "dispatch_after(dispatch_time(DISPATCH_TIME_NOW, wait_ns), dispatch_get_main_queue()"

    assert flush =~
             "if (mob_hinge_gate_due(&sub->gate, (int64_t)mob_now_ns(), &status, &angle, &wait))"

    assert flush =~ "mob_hinge_schedule_flush(sub, wait);"

    send =
      NativeSource.region(
        source,
        "static BOOL mob_hinge_send(",
        "static void mob_hinge_schedule_flush("
      )

    assert send =~ ~s|enif_make_atom(env, "mob_hinge")|
    assert send =~ "enif_send(NULL, &sub->pid, env, msg)"
  end

  test "subscribing sets the screen's throttle, no faster than 60 Hz, and sends the current reading" do
    subscribe =
      NativeSource.region(
        nif(),
        "static ERL_NIF_TERM nif_hinge_subscribe(",
        "static ERL_NIF_TERM nif_hinge_unsubscribe("
      )

    assert subscribe =~ "throttle_ms < MOB_HINGE_MIN_THROTTLE_MS"
    assert subscribe =~ "sub->gate = mob_hinge_gate_init(throttle_ms);"
    assert subscribe =~ "mob_hinge_forget(&pid);"
    assert subscribe =~ "if (reading)\n          mob_hinge_offer(sub,"

    # Elixir refuses below the same floor before native ever sees it.
    header = @ios |> Path.join("mob_hinge_gate.h") |> File.read!()
    [_, floor] = Regex.run(~r/#define MOB_HINGE_MIN_THROTTLE_MS (\d+)/, header)

    assert_raise ArgumentError, fn ->
      Mob.Hinge.subscribe(Mob.Socket.new(__MODULE__), throttle: String.to_integer(floor) - 1)
    end

    assert %{throttle_ms: ms} =
             Mob.Socket.new(__MODULE__)
             |> Mob.Hinge.subscribe()
             |> Map.fetch!(:__mob__)
             |> Map.fetch!(:hinge)

    assert ms == String.to_integer(floor)
  end

  test "the NIFs are registered" do
    source = nif()

    for entry <- [
          ~s({"hinge", 0, nif_hinge, ERL_NIF_DIRTY_JOB_IO_BOUND},),
          ~s({"hinge", 1, nif_hinge, ERL_NIF_DIRTY_JOB_IO_BOUND},),
          ~s({"hinge_subscribe", 2, nif_hinge_subscribe, 0},),
          ~s({"hinge_unsubscribe", 0, nif_hinge_unsubscribe, 0},)
        ] do
      assert source =~ entry
    end
  end
end
