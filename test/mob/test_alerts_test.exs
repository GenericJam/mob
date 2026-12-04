defmodule Mob.TestAlertsTest do
  # Mob.Test addresses the app's router by its registered name, :mob_screen.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Mob.Test.ProcessHelpers

  defmodule ScanScreen do
    use Mob.Screen

    def mount(%{test: test}, _session, socket), do: {:ok, Mob.Socket.assign(socket, :test, test)}

    def render(_assigns), do: %{type: :column, props: %{}, children: []}

    def handle_info({:tap, :close}, socket) do
      {:noreply,
       Mob.Alert.alert(socket,
         title: "Discard 2 pages?",
         buttons: [
           [label: "Discard", style: :destructive, action: :discard],
           [label: "Keep scanning", style: :cancel]
         ]
       )}
    end

    def handle_info({:tap, :review}, socket) do
      {:noreply,
       Mob.Socket.push_screen(socket, Mob.TestAlertsTest.ReviewScreen, %{
         test: socket.assigns.test
       })}
    end

    def handle_info({:alert, _answer} = message, socket) do
      send(socket.assigns.test, {:screen_got, __MODULE__, message})
      {:noreply, socket}
    end

    def handle_info(_message, socket), do: {:noreply, socket}
  end

  defmodule ReviewScreen do
    use Mob.Screen

    def mount(%{test: test}, _session, socket), do: {:ok, Mob.Socket.assign(socket, :test, test)}

    def render(_assigns), do: %{type: :column, props: %{}, children: []}

    def handle_info({:alert, _answer} = message, socket) do
      send(socket.assigns.test, {:screen_got, __MODULE__, message})
      {:noreply, socket}
    end

    def handle_info(_message, socket), do: {:noreply, socket}
  end

  defmodule DemoApp do
    @behaviour Mob.App
    import Mob.App
    def navigation(_), do: stack(:scan, root: Mob.TestAlertsTest.ScanScreen)
  end

  # The native layer as alert_answer drives it: pressing button `index`
  # completes the alert through the router, as a tap does.
  defmodule PressNif do
    def alert_answer(id, index) do
      action = Enum.at([:discard, :dismiss], index)
      send(:persistent_term.get(__MODULE__), {:mob_alert, id, action})
      :ok
    end
  end

  setup do
    ProcessHelpers.stop_if_running(Mob.Nav.Registry)
    {:ok, registry} = Mob.Nav.Registry.start_link(DemoApp)
    ProcessHelpers.stop_if_running(:mob_screen)
    {:ok, router} = Mob.Router.start_link(ScanScreen, %{test: self()}, name: :mob_screen)
    :persistent_term.put(PressNif, router)

    on_exit(fn ->
      :persistent_term.erase(PressNif)
      ProcessHelpers.stop_pid(router)
      ProcessHelpers.stop_pid(registry)
    end)

    {:ok, router: router}
  end

  defp settle(router) do
    :sys.get_state(router)
    :sys.get_state(Mob.Screen.get_screen_pid(router))
  end

  defp show_alert(router) do
    :ok = Mob.Test.tap(node(), :close)
    settle(router)
    [%{id: id}] = Mob.Test.alerts(node())
    id
  end

  test "alerts/1 lists the alert the screen showed, over RPC", %{router: router} do
    assert Mob.Test.alerts(node()) == []

    show_alert(router)

    assert [%{kind: :alert, screen: ScanScreen, title: "Discard 2 pages?", buttons: buttons}] =
             Mob.Test.alerts(node())

    assert Enum.map(buttons, &{&1.label, &1.action}) == [
             {"Discard", :discard},
             {"Keep scanning", :dismiss}
           ]
  end

  test "answering returns once the screen has the pressed button's action", %{router: router} do
    show_alert(router)

    assert :ok = Mob.Alert.__answer__(router, "Discard", PressNif)

    assert_received {:screen_got, ScanScreen, {:alert, :discard}}
    assert Mob.Test.alerts(node()) == []
  end

  test "an alert is answered once when a tap and an answer race", %{router: router} do
    id = show_alert(router)

    # The user's tap completes the alert while answer_alert presses a button.
    send(router, {:mob_alert, id, :dismiss})
    assert Mob.Alert.__answer__(router, "Discard", PressNif) in [:ok, {:error, :no_alert}]
    settle(router)

    assert_received {:screen_got, ScanScreen, {:alert, _first}}
    refute_received {:screen_got, _screen, _second}
  end

  test "two answers to one alert deliver one answer", %{router: router} do
    show_alert(router)

    results =
      [
        fn -> Mob.Alert.__answer__(router, "Discard", PressNif) end,
        fn -> Mob.Alert.__answer__(router, "Keep scanning", PressNif) end
      ]
      |> Enum.map(&Task.async/1)
      |> Task.await_many()

    assert :ok in results
    settle(router)

    assert_received {:screen_got, ScanScreen, {:alert, _first}}
    refute_received {:screen_got, _screen, _second}
  end

  test "an alert shown before a push is still listed, and its answer reaches the screen that showed it",
       %{router: router} do
    id = show_alert(router)
    :ok = Mob.Test.tap(node(), :review)
    settle(router)
    assert Mob.Test.screen(node()) == ReviewScreen

    assert [%{id: ^id, screen: ScanScreen}] = Mob.Test.alerts(node())

    assert :ok = Mob.Alert.__answer__(router, "Discard", PressNif)

    assert_received {:screen_got, ScanScreen, {:alert, :discard}}
    refute_received {:screen_got, ReviewScreen, _}
    assert Mob.Test.alerts(node()) == []
  end

  test "a completion for an alert no screen holds reaches no screen", %{router: router} do
    id = show_alert(router)
    :ok = Mob.Test.tap(node(), :review)
    settle(router)

    send(router, {:mob_alert, id + 1, :discard})
    settle(router)

    refute_received {:screen_got, _, _}
    assert [%{id: ^id}] = Mob.Test.alerts(node())
  end

  test "answer_alert/2 reports what it couldn't answer", %{router: router} do
    assert {:error, :no_alert} = Mob.Test.answer_alert(node(), "Discard")

    show_alert(router)

    assert {:error, {:no_button, "Keep", ["Discard", "Keep scanning"]}} =
             Mob.Test.answer_alert(node(), "Keep")

    # Off a device there is no native layer to press the button.
    capture_log(fn ->
      assert {:error, :not_loaded} = Mob.Test.answer_alert(node(), "Discard")
    end)

    refute_received {:screen_got, _, _}
    assert [%{title: "Discard 2 pages?"}] = Mob.Test.alerts(node())
  end
end
