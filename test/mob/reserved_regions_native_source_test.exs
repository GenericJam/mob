# These source-contract tests guard native behaviour that Elixir cannot execute.
# credo:disable-for-this-file Jump.CredoChecks.VacuousTest
defmodule Mob.ReservedRegionsNativeSourceTest do
  # MOB-202. The reserved-region API is iOS 27.1 and exists only in the iOS
  # 27.1 SDK. mob keeps its iOS 17 floor and still builds with Xcode 27.0 and
  # 26.x (decision 8 of decisions/2026-10-01-fold-aware-layouts.md), so every
  # use is behind mob_dev's compile-time SDK define (MOB_IOS_SDK_27_1, mob_dev
  # decisions/2026-12-17-ios-sdk-defines-from-mob-dev.md) AND a runtime
  # availability check. Without the define the code doesn't compile on an
  # older SDK; without the runtime check it crashes on iOS 26.
  use ExUnit.Case, async: true

  alias Mob.Test.NativeSource

  @ios Path.expand("../../ios", __DIR__)

  # The 27.1 symbols the Swift side names.
  @symbols ["reservedRegions(kind:", "UIView.ReservedRegion"]

  defp swift_sources do
    @ios
    |> Path.join("*.swift")
    |> Path.wildcard()
    |> Map.new(&{Path.basename(&1), &1 |> File.read!() |> NativeSource.code_only()})
  end

  # The lines from the innermost `#if` enclosing `line_no` down to it, or nil
  # when no `#if` encloses it.
  defp enclosing_if(lines, line_no) do
    lines
    |> Enum.take(line_no)
    |> Enum.with_index()
    |> Enum.reverse()
    |> Enum.reduce_while(0, fn {line, index}, depth ->
      trimmed = String.trim(line)

      cond do
        String.starts_with?(trimmed, "#endif") -> {:cont, depth + 1}
        String.starts_with?(trimmed, "#if") and depth == 0 -> {:halt, {index, trimmed}}
        String.starts_with?(trimmed, "#if") -> {:cont, depth - 1}
        true -> {:cont, depth}
      end
    end)
    |> case do
      {index, directive} ->
        {directive, lines |> Enum.slice(index..(line_no - 1)) |> Enum.join("\n")}

      _depth ->
        nil
    end
  end

  test "every iOS 27.1 reserved-region call is behind the SDK define and an availability check" do
    uses =
      for {file, source} <- swift_sources(),
          lines = String.split(source, "\n"),
          {line, index} <- Enum.with_index(lines, 1),
          Enum.any?(@symbols, &String.contains?(line, &1)) do
        {file, index, lines}
      end

    assert uses != [], "no reserved-region use found: the reading moved or was renamed"

    for {file, line_no, lines} <- uses do
      assert {"#if MOB_IOS_SDK_27_1", block} = enclosing_if(lines, line_no),
             "#{file}:#{line_no} uses 27.1 API outside `#if MOB_IOS_SDK_27_1`"

      assert block =~ "#available(iOS 27.1, *)" or block =~ "@available(iOS 27.1, *)",
             "#{file}:#{line_no} uses 27.1 API without `#available(iOS 27.1, *)`"
    end
  end

  test "without the SDK or before iOS 27.1 the window has no regions" do
    source = swift_sources() |> Map.fetch!("MobViewModel.swift")

    reader =
      NativeSource.region(
        source,
        "private func mobReadReservedRegions() -> [MobReservedRegion] {",
        "private func mobReportGeometryChange() {"
      )

    assert reader =~ ~r/#if MOB_IOS_SDK_27_1\n.*if #available\(iOS 27\.1, \*\) \{/s
    assert reader =~ ~r/#endif\n\s+return \[\]\n\s+\}/
  end

  test "Objective-C never names the 27.1 API: it encodes what Swift read" do
    nif = @ios |> Path.join("mob_nif.m") |> File.read!() |> NativeSource.code_only(:objc)

    refute nif =~ "reservedRegionsOfKind"
    refute nif =~ "UIViewReservedRegion"
    # A detached (kept) scene has no window, so no answer, as size_class/1.
    assert nif =~
             "UIWindowScene *scene = mob_window_scene_for(sceneId);\n" <>
               "      if (scene.windows.firstObject)\n" <>
               "          regions = mob_scene_model_for_scene(scene).reservedRegionsReport;"

    assert nif =~ ~s({"reserved_regions", 0, nif_reserved_regions, ERL_NIF_DIRTY_JOB_IO_BOUND},)
    assert nif =~ ~s({"reserved_regions", 1, nif_reserved_regions, ERL_NIF_DIRTY_JOB_IO_BOUND},)
  end

  # Half-opening Duo changes only the fold's `active` flag: no size, inset or
  # trait changes, so nothing but a layout pass that re-reads the regions
  # notices. UIKit lays the view out again when regions it was asked for from
  # a layout method change.
  test "the hosting controller re-reads the regions on every layout pass and reports a change" do
    source = swift_sources() |> Map.fetch!("MobViewModel.swift")

    layout =
      NativeSource.region(
        source,
        "override public func viewDidLayoutSubviews() {",
        "}"
      )

    assert layout =~ "mobReportReservedRegions()"

    report =
      NativeSource.region(
        source,
        "private func mobReportReservedRegions() {",
        "private func mobReadReservedRegions()"
      )

    assert report =~ "model.reservedRegions == regions"
    assert report =~ "mob_notify_reserved_regions($0, report)"
  end

  # Decision 4: the root honours only an ACTIVE division. The fold of a flat
  # device is reported (inactive) and must change nothing.
  test "the screen root is given only the active division, in its slot's coordinates" do
    sources = swift_sources()
    model = Map.fetch!(sources, "MobViewModel.swift")
    root = Map.fetch!(sources, "MobRootView.swift")

    assert model =~
             "reservedRegions.first { $0.kind == .division && $0.active }?.frame"

    assert root =~ ".environment(\\.mobScreenFold, model.activeDivision.map { division in"
    # The space sits on the slot's filling frame, not on the root itself: a
    # root that hugs the trailing edge in RTL must be measured where it sits.
    assert root =~
             Regex.compile!(
               "\\.frame\\(maxWidth: \\.infinity, maxHeight: \\.infinity, alignment: \\.topLeading\\)\\s*" <>
                 "\\.coordinateSpace\\(\\.named\\(mobScreenSlotSpace\\)\\)"
             )

    assert root =~ "MobBox(node: node, clipRadius: clipRadius, foldRoot: screenRoot)"

    assert Map.fetch!(sources, "MobFoldRoot.swift") =~
             "case .spacer, .scroll, .lazyList: return true"
  end

  test "respect_fold reaches the node" do
    nif = @ios |> Path.join("mob_nif.m") |> File.read!() |> NativeSource.code_only(:objc)
    node = @ios |> Path.join("MobNode.m") |> File.read!() |> NativeSource.code_only(:objc)

    assert nif =~ ~s([MOB_PROP_respect_fold] = @"respect_fold")
    assert nif =~ "node.respectFold = [respectFold boolValue];"
    assert node =~ "_respectFold = YES;"
  end
end
