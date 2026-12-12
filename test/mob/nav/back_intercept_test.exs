defmodule Mob.Nav.BackInterceptTest do
  @moduledoc """
  MOB-611: a screen's `handle_back/1` decides what the system back gesture
  does. Before it, the router popped on every `{:mob, :back}`, so a screen with
  unsaved work could not ask "Discard 2 pages?" the way its own X button did.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  defmodule HomeScreen do
    use Mob.Screen

    @scan Mob.Nav.BackInterceptTest.ScanScreen

    def mount(_params, _session, socket), do: {:ok, socket}
    def render(_assigns), do: %{type: :text, props: %{text: "home"}, children: []}

    def handle_event("scan", params, socket),
      do: {:noreply, Mob.Socket.push_screen(socket, @scan, params)}
  end

  defmodule ScanScreen do
    use Mob.Screen

    @other Mob.Nav.BackInterceptTest.OtherScreen

    def mount(params, _session, socket) do
      {:ok, Mob.Socket.assign(socket, pages: Map.get(params, :pages, 0), confirming: false)}
    end

    def render(assigns),
      do: %{type: :text, props: %{text: "#{assigns.pages} pages"}, children: []}

    def handle_back(%{assigns: %{pages: 0}} = socket), do: {:pop, socket}
    def handle_back(%{assigns: %{pages: :crash}}), do: raise("handle_back crashed")

    def handle_back(%{assigns: %{pages: :elsewhere}} = socket),
      do: {:stay, Mob.Socket.push_screen(socket, @other)}

    def handle_back(socket), do: {:stay, Mob.Socket.assign(socket, :confirming, true)}

    def handle_event("discard", _, socket), do: {:noreply, Mob.Socket.pop_screen(socket)}
  end

  defmodule OtherScreen do
    use Mob.Screen

    def mount(_params, _session, socket), do: {:ok, socket}
    def render(_assigns), do: %{type: :text, props: %{text: "other"}, children: []}
  end

  setup do
    {:ok, router} = Mob.Screen.start_link(HomeScreen, %{})
    on_exit(fn -> Mob.Test.ProcessHelpers.stop_pid(router) end)
    %{router: router}
  end

  defp back(router) do
    send(router, {:mob, :back})
    :sys.get_state(router)
  end

  test "{:pop, socket} lets back pop the screen", %{router: router} do
    Mob.Screen.dispatch(router, "scan", %{pages: 0})
    back(router)

    assert Mob.Screen.get_current_module(router) == HomeScreen
  end

  test "{:stay, socket} keeps the screen and its new state", %{router: router} do
    Mob.Screen.dispatch(router, "scan", %{pages: 2})
    back(router)

    assert Mob.Screen.get_current_module(router) == ScanScreen
    assert Mob.Screen.get_socket(router).assigns.confirming
    assert [{HomeScreen, _socket}] = Mob.Screen.get_nav_history(router)

    # The screen's own confirmation then leaves.
    Mob.Screen.dispatch(router, "discard", %{})
    assert Mob.Screen.get_current_module(router) == HomeScreen
  end

  test "a navigation set with {:stay, socket} is applied", %{router: router} do
    Mob.Screen.dispatch(router, "scan", %{pages: :elsewhere})
    back(router)
    # The push reaches the router as a message after the back was handled.
    :sys.get_state(router)

    assert Mob.Screen.get_current_module(router) == OtherScreen
  end

  test "a crash in handle_back/1 keeps the screen", %{router: router} do
    Mob.Screen.dispatch(router, "scan", %{pages: :crash})

    capture_log(fn ->
      back(router)
      :sys.get_state(router)
    end)

    assert Process.alive?(router)
    assert Mob.Screen.get_current_module(router) == ScanScreen
  end

  test "a screen without handle_back/1 still pops", %{router: router} do
    Mob.Screen.dispatch(router, "scan", %{pages: :elsewhere})
    back(router)
    :sys.get_state(router)
    assert Mob.Screen.get_current_module(router) == OtherScreen

    back(router)
    assert Mob.Screen.get_current_module(router) == ScanScreen
  end
end
