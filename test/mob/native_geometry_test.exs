# These source-contract tests guard native iOS behaviour that Elixir cannot execute.
# credo:disable-for-this-file Jump.CredoChecks.VacuousTest
defmodule Mob.NativeGeometryTest do
  use ExUnit.Case, async: true

  import Mob.Test.NativeSource

  @ios Path.expand("../../ios", __DIR__)

  defp objc, do: code_only(File.read!(Path.join(@ios, "mob_nif.m")), :objc)
  defp count(hay, needle), do: length(:binary.matches(hay, needle))

  # MOB-628: on iPhone Duo UIScreen.mainScreen is always the outer panel, so
  # every geometry read has to go through the window scene's screen. The two
  # reads left are the pre-window fallback (no scene to ask yet) and
  # color_scheme's, which is appearance, not geometry.
  test "mainScreen is read only before a window exists and for the colour scheme" do
    code = objc()
    helper = region(code, "static UIScreen *mob_scene_screen(UIWindowScene *scene) {", "\n}\n")
    scheme = region(code, "static ERL_NIF_TERM nif_color_scheme(", "\n}\n")

    assert count(helper, "mainScreen") == 1
    assert helper =~ "scene ? scene.screen : [UIScreen mainScreen]"
    assert count(scheme, "mainScreen") == 1
    assert count(code, "mainScreen") == 2, "a geometry read went back to UIScreen.mainScreen"
  end

  test "screen_info, the view tree root and touch injection read the window scene's screen" do
    code = objc()

    assert region(code, "static ERL_NIF_TERM nif_screen_info(", "\n}\n") =~
             "mob_scene_screen(scene)"

    assert region(code, "static ERL_NIF_TERM nif_ui_view_tree(", "\n}\n") =~
             "mob_scene_screen(rootScene ?: mob_default_window_scene())"

    assert region(code, "static BOOL mob_send_touch_phase(", "\n}\n") =~
             "mob_scene_screen(window.windowScene)"
  end

  # MOB-629: a rotation that keeps the size class (Duo's inner display, iPad)
  # moves the safe area without a size-class change, so the root controller
  # reports the pair on every safe-area change; the BEAM re-reads the insets on
  # a repeated pair.
  test "a safe-area change reports the size class to the BEAM" do
    swift = code_only(File.read!(Path.join(@ios, "MobViewModel.swift")))

    did_change =
      region(swift, "override public func viewSafeAreaInsetsDidChange() {", "\n    }\n")

    assert did_change =~ "mobReportGeometryChange()"

    report = region(swift, "private func mobReportGeometryChange() {", "\n    }\n")
    # Not before the controller shows its own scene's model, or the report
    # reaches another window's router.
    assert index_of(report, "guard mobSceneModelAdopted") <
             index_of(report, "mob_notify_size_class")

    assert report =~ "mobWithSceneId(rootView.model.sceneId)"
  end
end
