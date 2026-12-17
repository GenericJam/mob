defmodule Mob.DeviceScreenInfoTest do
  # Mob.Device.screen_info/1 picks the NIF arity from the socket's scene
  # (MOB-628, MOB-245). The NIF needs a device; the choice does not.
  use ExUnit.Case, async: true

  defmodule Screen do
    use Mob.Screen
    def mount(_params, _session, socket), do: {:ok, socket}
    def render(_assigns), do: %{type: :text, props: %{text: "hi"}, children: []}
  end

  defmodule FakeNif do
    @moduledoc false
    def screen_info, do: %{window: :starting}
    def screen_info("gone"), do: :no_window
    def screen_info(scene), do: %{window: scene}
  end

  defp socket(scene) do
    Screen
    |> Mob.Socket.new(platform: :no_render)
    |> Mob.Socket.put_mob(:scene, scene)
  end

  test "a screen with no scene of its own reads the starting window" do
    assert Mob.Device.__screen_info__(socket(nil), FakeNif) == %{window: :starting}
  end

  test "a screen bound to a window scene reads that window" do
    assert Mob.Device.__screen_info__(socket("S2"), FakeNif) == %{window: "S2"}
  end

  test "a bound screen whose window has gone gets :no_window" do
    assert Mob.Device.__screen_info__(socket("gone"), FakeNif) == :no_window
  end
end
