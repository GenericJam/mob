# These source-contract tests guard native behaviour that Elixir cannot execute.
# credo:disable-for-this-file Jump.CredoChecks.VacuousTest
defmodule Mob.ArrangementNativeSourceTest do
  # MOB-203. Apple's ArrangementView is iOS 27.1 API that exists only in the
  # iOS 27.1 SDK. mob keeps its iOS 17 floor and still builds with Xcode 27.0
  # and 26.x (decision 8 of decisions/2026-10-01-fold-aware-layouts.md), so
  # every use is behind mob_dev's compile-time SDK define (MOB_IOS_SDK_27_1)
  # AND an availability check, and everything else gets the fallback in
  # ios/MobArrangementLayout.swift (laid out by test/native/arrangement_layout_test.swift).
  use ExUnit.Case, async: true

  alias Mob.Test.NativeSource

  @ios Path.expand("../../ios", __DIR__)

  # The 27.1 symbols, and mob's wrapper around them.
  @symbols [~r/\bArrangementView\b/, ~r/\barrangementViewStyle\(/, ~r/\bMobSystemArrangement\b/]

  defp swift_sources do
    @ios
    |> Path.join("*.swift")
    |> Path.wildcard()
    |> Map.new(&{Path.basename(&1), &1 |> File.read!() |> NativeSource.code_only()})
  end

  defp objc(file), do: @ios |> Path.join(file) |> File.read!() |> NativeSource.code_only(:objc)

  test "every use of Apple's arrangement is behind the SDK define and an availability check" do
    uses =
      for {file, source} <- swift_sources(),
          lines = String.split(source, "\n"),
          {line, index} <- Enum.with_index(lines, 1),
          Enum.any?(@symbols, &Regex.match?(&1, line)) do
        {file, index, lines}
      end

    assert Enum.any?(uses, fn {file, _, _} -> file == "MobArrangement.swift" end),
           "no ArrangementView use found: the wrapper moved or was renamed"

    for {file, line_no, lines} <- uses do
      assert {"#if MOB_IOS_SDK_27_1", block} = NativeSource.enclosing_if(lines, line_no),
             "#{file}:#{line_no} uses 27.1 API outside `#if MOB_IOS_SDK_27_1`"

      assert block =~ "#available(iOS 27.1, *)" or block =~ "@available(iOS 27.1, *)",
             "#{file}:#{line_no} uses 27.1 API without an iOS 27.1 availability check"
    end
  end

  test "without the SDK or before iOS 27.1 an arrangement is the fallback" do
    body =
      swift_sources()
      |> Map.fetch!("MobArrangement.swift")
      |> NativeSource.region("struct MobArrangementView: View {", "private func fallback(")

    assert body =~
             ~r/#if MOB_IOS_SDK_27_1\s+if #available\(iOS 27\.1, \*\) \{\s+MobSystemArrangement\(/

    assert body =~
             ~r/\} else \{\s+fallback\(children\)\s+\}\s+#else\s+fallback\(children\)\s+#endif/
  end

  test "the fallback takes the window's size class, the pair the screen sees as size_class" do
    sources = swift_sources()
    arrangement = Map.fetch!(sources, "MobArrangement.swift")

    assert arrangement =~ "@Environment(\\.horizontalSizeClass) private var horizontalSizeClass"
    assert arrangement =~ "@Environment(\\.verticalSizeClass) private var verticalSizeClass"
    assert arrangement =~ "horizontalRegular: horizontalSizeClass == .regular"
    assert arrangement =~ "verticalRegular: verticalSizeClass == .regular"

    # The same environment pair MobRootView reports as `assigns.size_class`.
    assert Map.fetch!(sources, "MobRootView.swift") =~
             ".onChange(of: MobSizeClassPair(horizontalSizeClass, verticalSizeClass), initial: true)"
  end

  test "the node, its props and its renderer are wired" do
    assert objc("mob_nif.m") =~
             ~s{else if ([type isEqualToString:@"arrangement"])\n        node.nodeType = MobNodeTypeArrangement;}

    assert objc("mob_nif.m") =~ ~s([MOB_PROP_style] = @"style")
    assert objc("mob_nif.m") =~ ~s([MOB_PROP_axes] = @"axes")
    assert objc("mob_nif.m") =~ "node.arrangementStyle = arrangementStyle;"
    assert objc("mob_nif.m") =~ "node.arrangementAxes = arrangementAxes;"
    assert objc("MobNode.m") =~ ~s(_arrangementStyle = @"automatic";)

    # A root arrangement gets no fold host: it is handed neither `screenRoot`
    # nor `foldRoot`, unlike a root Column, Row or Box.
    assert swift_sources() |> Map.fetch!("MobRootView.swift") =~
             "case .arrangement: MobArrangementView(node: node)"
  end
end
