# Source-contract tests: `grayscale` and `tint` on :image are applied by SwiftUI,
# which the host suite cannot run.
# credo:disable-for-this-file Jump.CredoChecks.VacuousTest
defmodule Mob.NativeImageColorsTest do
  use ExUnit.Case, async: true

  alias Mob.Test.NativeSource

  @ios Path.expand("../../ios", __DIR__)

  defp source(file, language),
    do: @ios |> Path.join(file) |> File.read!() |> NativeSource.code_only(language)

  test "iOS reads both props, numbers only" do
    nif = source("mob_nif.m", :objc)

    assert nif =~ ~s([MOB_PROP_grayscale] = @"grayscale")
    assert nif =~ ~s([MOB_PROP_tint] = @"tint")

    # An unresolved colour name arrives as a string and reads as 0: a clear
    # tint, which would multiply the picture away.
    assert nif =~
             ~r/id tint = pv\[MOB_PROP_tint\];\s+if \(\[tint isKindOfClass:\[NSNumber class\]\]\)\s+node\.imageTint = color_from_argb/
  end

  test "a plain image colours the loaded picture, not its placeholder" do
    image =
      "MobRootView.swift"
      |> source(:swift)
      |> NativeSource.region("private struct MobImage: View {", "public struct MobRootView: View")

    assert image =~
             "image.resizable().aspectRatio(contentMode: contentMode).mobImageColors(node)"

    assert image =~
             ~r/Image\(uiImage: uiImage\)\s+\.resizable\(\)\s+\.aspectRatio\(contentMode: contentMode\)\s+\.mobImageColors\(node\)/

    # The URL's picture and the local file's: nothing else.
    assert [_, _] = Regex.scan(~r/mobImageColors/, image)

    # Grey first, then the tint: the other way round the tint is greyed too.
    assert source("MobZoomableImage.swift", :swift) =~
             ~r/view\.grayscale\(1\).*view\.colorMultiply\(Color\(tint\)\)/s
  end

  test "a zoomable image is coloured from its first frame, its placeholder never" do
    swift = source("MobZoomableImage.swift", :swift)

    zoomable =
      NativeSource.region(swift, "struct MobZoomableImage: View {", "extension View {")

    # Not gated on `loaded`, which arrives a frame after the picture: a night
    # mode would flash the original. The placeholder sits outside the effects.
    assert zoomable =~
             ~r/\.grayscale\(node\.imageGrayscale \? 1 : 0\)\s+\.colorMultiply\(node\.imageTint\.map \{ Color\(\$0\) \} \?\? \.white\)\s+\.background\(picture == nil \? Color\(node\.placeholderColor/

    # A branch would change the view's identity and lose the zoom.
    refute zoomable =~ ".ifLet("

    # The scroll view is inside the effects, so it draws no placeholder, and it
    # says when a picture goes away (a deleted file) so the background returns.
    scroll_view =
      NativeSource.region(swift, "final class MobZoomScrollView", "func layoutSubviews")

    assert scroll_view =~ "backgroundColor = .clear"
    refute scroll_view =~ "placeholder"
    assert scroll_view =~ "onLoad?(nil)"
  end
end
