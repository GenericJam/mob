defmodule Mob.ScreenCaseHingeTest do
  # MOB-243. An effect driven by iPhone Duo's hinge must be testable in-BEAM,
  # and a screen that didn't subscribe must see nothing, as on device.
  use Mob.ScreenCase, async: true

  defmodule ShutterScreen do
    @moduledoc false
    use Mob.Screen

    def mount(_p, _s, socket),
      do: {:ok, socket |> Mob.Hinge.subscribe() |> Mob.Socket.assign(:aperture, 0.0)}

    def handle_info({:mob_hinge_change, %{angle: angle}}, socket),
      do: {:noreply, Mob.Socket.assign(socket, :aperture, angle / 180.0)}

    def handle_info(_other, socket), do: {:noreply, socket}

    def render(assigns),
      do: %{type: :text, props: %{text: "aperture #{assigns.aperture}"}, children: []}
  end

  defmodule PlainScreen do
    @moduledoc false
    use Mob.Screen

    def mount(_p, _s, socket), do: {:ok, Mob.Socket.assign(socket, :told, [])}

    def handle_info(message, socket),
      do: {:noreply, Mob.Socket.assign(socket, :told, [message | socket.assigns.told])}

    def render(_assigns), do: %{type: :text, props: %{text: "x"}, children: []}
  end

  test "a subscribed screen gets each change, in degrees" do
    view = mount_screen(ShutterScreen)
    assert Mob.Hinge.subscribed?(view.socket)

    view = change_hinge(view, %{status: :partially_open, angle: 90.0})
    assert assigns(view).aperture == 0.5
    assert text(view) =~ "aperture 0.5"

    view = change_hinge(view, %{status: :fully_open, angle: 180.0})
    assert assigns(view).aperture == 1.0
  end

  test "a screen that didn't subscribe gets nothing" do
    view = mount_screen(PlainScreen)
    refute Mob.Hinge.subscribed?(view.socket)

    assert change_hinge(view, %{status: :partially_open, angle: 90.0}) == view
    assert assigns(view).told == []
  end

  test "a reading not in the message's shape is refused" do
    view = mount_screen(ShutterScreen)

    for bad <- [
          %{status: :partially_open, angle: 90},
          %{status: :unknown, angle: 90.0},
          %{status: :open, angle: 180.0},
          {:partially_open, 90.0}
        ] do
      assert_raise ArgumentError, ~r/hinge must be/, fn -> change_hinge(view, bad) end
    end
  end
end
