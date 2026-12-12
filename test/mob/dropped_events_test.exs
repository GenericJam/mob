# MOB-512: native events the bridge drops are counted per kind and reason, and
# Mob.Test.dropped_events/1 reads them. The counting itself runs on the host
# under `zig test android/jni/event_drops.zig` and test/native/event_drops_test.c;
# these pin what crosses into Elixir.
defmodule Mob.DroppedEventsTest do
  use ExUnit.Case, async: true

  @zig File.read!(Path.expand("../../android/jni/event_drops.zig", __DIR__))
  @header File.read!(Path.expand("../../ios/mob_event_drops.h", __DIR__))

  defp zig_enum(name) do
    [_, body] = String.split(@zig, "pub const #{name} = enum(u8) {", parts: 2)
    [body, _] = String.split(body, "};", parts: 2)
    Regex.scan(~r/^\s*([a-z_]+),/m, body) |> Enum.map(fn [_, field] -> field end)
  end

  defp header_names(array) do
    [_, body] = String.split(@header, "#{array}[", parts: 2)
    [_, body] = String.split(body, "= {", parts: 2)
    [body, _] = String.split(body, "};", parts: 2)
    Regex.scan(~r/"([a-z_]+)"/, body) |> Enum.map(fn [_, name] -> name end)
  end

  defp header_enum(name) do
    [body, _] = String.split(@header, "} #{name};", parts: 2)

    body
    |> String.split("typedef enum {")
    |> List.last()
    |> then(&Regex.scan(~r/^\s*(MOB_DROP_[A-Z_]+),?\s*$/m, &1))
    |> Enum.map(fn [_, c] -> c end)
  end

  # The atoms dropped_events/0 returns come from these lists, by index on iOS
  # and by enum field name on Android. A kind added to one platform only, or
  # in a different place, reports another kind's drops under its name.
  test "both platforms report the same kinds and reasons, in the same order" do
    kinds = zig_enum("Kind")
    reasons = zig_enum("Reason")

    assert "tap" in kinds and "drag" in kinds and "component" in kinds
    assert reasons == ~w(stale_handle no_handler throttled no_slot)

    assert header_names("mob_drop_kind_names") == kinds
    assert header_names("mob_drop_reason_names") == reasons

    # The iOS enum constants index those arrays; they must line up name for name.
    assert header_enum("MobDropKind") ==
             Enum.map(kinds, &("MOB_DROP_" <> String.upcase(&1))) ++ ["MOB_DROP_KIND_COUNT"]

    assert header_enum("MobDropReason") ==
             Enum.map(reasons, &("MOB_DROP_" <> String.upcase(&1))) ++
               ["MOB_DROP_REASON_COUNT"]
  end

  describe "Mob.Test.normalize_dropped_events/1" do
    test "nests the flat NIF list by kind, then reason" do
      assert Mob.Test.normalize_dropped_events([
               {:tap, :stale_handle, 3},
               {:tap, :no_handler, 1},
               {:drag, :throttled, 40}
             ]) == %{tap: %{stale_handle: 3, no_handler: 1}, drag: %{throttled: 40}}
    end

    test "no drops is an empty map" do
      assert Mob.Test.normalize_dropped_events([]) == %{}
    end

    test "an app whose native code predates the counters says so" do
      assert Mob.Test.normalize_dropped_events({:badrpc, {:EXIT, {:undef, []}}}) ==
               {:error, :not_loaded}

      assert Mob.Test.normalize_dropped_events({:badrpc, :nodedown}) ==
               {:error, {:badrpc, :nodedown}}
    end
  end
end
