defmodule Mob.SafeAreaAndroidTest do
  use ExUnit.Case, async: false

  # mob_new #155. `ensure_safe_area/2` used to return early for every platform
  # but iOS, so an Android screen kept the insets it read at mount for the rest
  # of its life. Insets do change under a living screen: rotating a phone moves
  # the camera cutout from the top to a side, and a tab root that mounts later
  # reads the new shape while the one that mounted earlier keeps the old one.
  #
  # Android reports a rotation as `{:mob_size_class, h, v}` (it is the hook every
  # generated app calls on a configuration change), and it does so even when the
  # class did not move, which is the usual case on a tablet.

  defmodule Screen do
    @moduledoc false
    use Mob.Screen

    def mount(_p, _s, socket), do: {:ok, Mob.Socket.assign(socket, :n, 0)}

    def handle_info(:repaint, socket),
      do: {:noreply, Mob.Socket.assign(socket, :n, System.unique_integer([:positive]))}

    def handle_info(_other, socket), do: {:noreply, socket}

    def render(assigns),
      do: %{
        type: :text,
        props: %{text: "#{assigns.n} #{inspect(assigns.safe_area)}"},
        children: []
      }
  end

  defmodule Nif do
    @moduledoc false
    use Agent

    def start(insets), do: Agent.start_link(fn -> {0, insets} end, name: __MODULE__)

    def set_insets(insets), do: Agent.update(__MODULE__, fn {reads, _} -> {reads, insets} end)

    def safe_area, do: Agent.get_and_update(__MODULE__, fn {n, i} -> {i, {n + 1, i}} end)
    def reads, do: Agent.get(__MODULE__, fn {n, _} -> n end)

    def size_class, do: {:compact, :regular}
    def platform, do: :android
    def take_launch_notification, do: :none
    def take_launch_link, do: :none
    def unquote(:"$handle_undefined_function")(_f, _a), do: :ok
  end

  @portrait {47.0, 0.0, 24.0, 0.0}
  @landscape {0.0, 47.0, 24.0, 0.0}

  setup do
    Mob.Test.ProcessHelpers.stop_if_running(Nif)
    {:ok, _} = Nif.start(@portrait)

    {:ok, pid} = Mob.Router.start_root(Screen, %{}, nif: Nif)
    on_exit(fn -> Mob.Test.ProcessHelpers.stop_root(pid) end)
    %{pid: pid}
  end

  defp settle(pid) do
    pid |> Mob.Router.get_screen_pid() |> :sys.get_state()
    Mob.Router.get_socket(pid)
  end

  test "mounts with the insets the platform reports", %{pid: pid} do
    assert Mob.Router.get_socket(pid).assigns.safe_area ==
             %{top: 47.0, right: 0.0, bottom: 24.0, left: 0.0}
  end

  test "a rotation that leaves the size class alone still re-reads the insets", %{pid: pid} do
    Nif.set_insets(@landscape)

    # The class the screen already holds: nothing but the insets moved.
    send(pid, {:mob_size_class, :compact, :regular})

    assert settle(pid).assigns.safe_area == %{top: 0.0, right: 47.0, bottom: 24.0, left: 0.0},
           "the Android screen kept the insets it read at mount"
  end

  test "a confirmed reading is not re-read on plain paints", %{pid: pid} do
    # Each read is a hop to the UI thread; only a configuration change earns one.
    send(pid, :repaint)
    settle(pid)
    reads = Nif.reads()

    send(pid, :repaint)
    send(pid, :repaint)
    settle(pid)

    assert Nif.reads() == reads
  end
end
