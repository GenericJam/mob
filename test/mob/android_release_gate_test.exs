# credo:disable-for-this-file Jump.CredoChecks.VacuousTest
#
# Source-level: the gate lives in the Android launcher and NIF load, which only
# run inside an app. The decision itself (mob_release.zig) has host `zig test`s.
defmodule Mob.AndroidReleaseGateTest do
  @moduledoc """
  MOB-510: an Android release (non-debuggable) build runs with `MOB_RELEASE=1`
  and binds no test harness, the runtime counterpart of iOS's `#if !MOB_RELEASE`.
  """
  use ExUnit.Case, async: true

  @beam File.read!(Path.expand("../../android/jni/mob_beam.zig", __DIR__))
  @nif File.read!(Path.expand("../../android/jni/mob_nif.zig", __DIR__))

  @gate_open ~s|if (release.harnessEnabled(jni.getenv("MOB_RELEASE"))) {|

  # Bridge fields behind harness NIFs. Same set iOS compiles out of release,
  # screenshot and native_stats (render_stats*) included.
  @harness ~w(ui_tree ui_view_tree screenshot scroll_info scroll_to element_frames
              tap_xy tap_by_label type_text delete_backward clear_text long_press_xy
              swipe_xy press_down_xy press_move_xy press_up_xy render_stats
              render_stats_enable)

  # Public: bound in release too. screen_info is public API (MOB-517).
  @public ~w(screen_info orientation_lock keep_awake)

  defp split_on_gate do
    [before, rest] = String.split(@nif, @gate_open, parts: 2)
    [gated, after_gate] = String.split(rest, "} else {", parts: 2)
    {gated, before <> after_gate}
  end

  defp cached(source),
    do:
      ~r/cacheOptional\(jenv, "[A-Za-z]+", "[^"]*", &Bridge\.([a-z_]+)\)/
      |> Regex.scan(source)
      |> Enum.map(&List.last/1)

  test "every harness bridge method is bound only inside the release gate" do
    {gated, ungated} = split_on_gate()

    assert Enum.sort(cached(gated)) == Enum.sort(@harness)

    assert cached(ungated) -- @harness == cached(ungated),
           "a harness method is also bound outside the gate"
  end

  test "public bridge methods are bound in every build" do
    {gated, ungated} = split_on_gate()

    for field <- @public do
      assert field in cached(ungated), "#{field} must be bound in release builds"
      refute field in cached(gated), "#{field} must not be behind the harness gate"
    end
  end

  test "capabilities reports every harness probe from a gated bridge method" do
    [_, body] = String.split(@nif, "export fn nif_capabilities(", parts: 2)
    [body | _] = String.split(body, "\n}\n", parts: 2)

    reported = ~r/Bridge\.([a-z_]+) != null/ |> Regex.scan(body) |> Enum.map(&List.last/1)

    # Everything capabilities reads from the Bridge is either gated or one of
    # the methods that ship in every build; nothing else can claim true in
    # release.
    assert reported -- (@harness ++ @public ++ ["alert_answer"]) == []
    assert "screen_info" in reported
  end

  # The NIFs iOS compiles out of release (its `#if !MOB_RELEASE` nif_funcs
  # entries) that Android implements.
  @harness_nifs ~w(ui_tree ui_view_tree ui_debug tap ax_action ax_action_at_xy tap_xy
                   type_text delete_backward key_press clear_text long_press_xy
                   press_down_xy press_move_xy press_up_xy swipe_xy screenshot
                   scroll_info scroll_to element_frames native_stats native_stats_enable)

  test "every harness NIF reaches the JVM only through a gated bridge method" do
    for name <- @harness_nifs do
      [_, body] = String.split(@nif, "export fn nif_#{name}(", parts: 2)
      [body | _] = String.split(body, "\n}\n", parts: 2)

      used =
        ~r/Bridge\.([a-z_]+)/
        |> Regex.scan(body)
        |> Enum.map(&List.last/1)
        |> Enum.uniq()
        |> List.delete("cls")

      assert used -- @harness == [], "nif_#{name} uses ungated #{inspect(used -- @harness)}"

      for field <- used do
        # press_move_xy/press_up_xy hand the method to pressAt, which bails
        # on a null one itself.
        assert body =~ "if (Bridge.#{field} == null) return notLoaded(env);" or
                 (body =~ "return pressAt(env, argv, Bridge.#{field});" and
                    @nif =~
                      ~r/fn pressAt\([^)]*method: jni\.JMethodID,\n\) erts\.ERL_NIF_TERM \{\n\s*if \(method == null\) return notLoaded\(env\);/),
               "nif_#{name} must bail when Bridge.#{field} is unbound"
      end
    end
  end

  test "the launcher sets MOB_RELEASE=1 from FLAG_DEBUGGABLE before the BEAM starts" do
    [init_bridge, start_beam] = String.split(@beam, "export fn mob_start_beam(", parts: 2)
    [_, init_bridge] = String.split(init_bridge, "export fn mob_init_bridge(", parts: 2)

    assert init_bridge =~ ~s|jni.getFieldID(env, app_info_cls, "flags", "I")|

    assert init_bridge =~
             ~r/if \(release\.isReleaseBuild\(jni\.getIntField\(env, app_info, flags_fid\)\)\) \{\n\s*if \(release\.harnessEnabled\(jni\.getenv\("MOB_RELEASE"\)\)\) _ = jni\.setenv\("MOB_RELEASE", "1", 1\);/

    refute start_beam =~ "MOB_RELEASE", "MOB_RELEASE must be decided in mob_init_bridge only"
  end
end
