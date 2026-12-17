defmodule Mob.ScreenCaseReservedRegionsTest do
  # MOB-202. A screen that lays out around iPhone Duo's fold must be testable
  # in-BEAM in every pose, and see a change exactly as it would on device.
  use Mob.ScreenCase, async: true

  @fold %{
    kind: :division,
    frame: {455.5, 0.0, 40.0, 669.0},
    margins: %{top: 0.0, right: 20.0, bottom: 0.0, left: 20.0},
    active: true
  }

  @bar %{
    kind: :occlusion,
    frame: {867.0, 0.0, 84.0, 124.0},
    margins: %{top: 0.0, right: 0.0, bottom: 0.0, left: 0.0},
    active: true
  }

  defmodule Screen do
    @moduledoc false
    use Mob.Screen

    # Reads the assign in mount, which only works if it is set before mount.
    def mount(_p, _s, socket),
      do: {:ok, Mob.Socket.assign(socket, :mounted_with, socket.assigns.reserved_regions)}

    def handle_info({:mob_reserved_regions_changed, new}, socket),
      do: {:noreply, Mob.Socket.assign(socket, :told, new)}

    def handle_info(_other, socket), do: {:noreply, socket}

    def render(assigns) do
      if Enum.any?(assigns.reserved_regions, &(&1.kind == :division and &1.active)) do
        %{type: :row, props: %{id: "two_pages"}, children: []}
      else
        %{type: :column, props: %{id: "one_page"}, children: []}
      end
    end
  end

  defmodule NoClauseScreen do
    @moduledoc false
    use Mob.Screen

    def mount(_p, _s, socket), do: {:ok, socket}
    def handle_info(:only_this, socket), do: {:noreply, socket}
    def render(_assigns), do: %{type: :column, props: %{}, children: []}
  end

  test "mount_screen gives the socket no reserved regions by default" do
    view = mount_screen(Screen)

    assert assigns(view).reserved_regions == []
    assert assigns(view).mounted_with == []
    assert find(view, :column, id: "one_page")
  end

  test "mount_screen takes the regions to mount with, in the assign's order" do
    view = mount_screen(Screen, %{}, %{}, reserved_regions: [@bar, @fold])

    assert assigns(view).mounted_with == [@fold, @bar]
    assert find(view, :row, id: "two_pages")
  end

  test "mount_screen rejects malformed regions" do
    assert_raise ArgumentError, fn ->
      mount_screen(Screen, %{}, %{}, reserved_regions: [{:division, {0, 0, 40, 669}}])
    end
  end

  test "change_reserved_regions updates the assign and tells the screen" do
    view = Screen |> mount_screen() |> change_reserved_regions([@fold])

    assert assigns(view).reserved_regions == [@fold]
    assert assigns(view).told == [@fold]
    assert find(view, :row, id: "two_pages")
  end

  test "change_reserved_regions to what the screen already holds does not tell it" do
    view =
      Screen
      |> mount_screen(%{}, %{}, reserved_regions: [@fold, @bar])
      |> change_reserved_regions([@bar, @fold])

    refute Map.has_key?(assigns(view), :told)
  end

  test "change_reserved_regions rejects malformed regions" do
    view = mount_screen(Screen)

    assert_raise ArgumentError, fn -> change_reserved_regions(view, [%{@fold | kind: :hinge}]) end
  end

  test "change_reserved_regions on a screen with no clause for it keeps the new value" do
    view = NoClauseScreen |> mount_screen() |> change_reserved_regions([@fold])

    assert assigns(view).reserved_regions == [@fold]
  end
end
