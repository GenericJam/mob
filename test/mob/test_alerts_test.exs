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

    def handle_info({:alert, _answer} = message, socket) do
      send(socket.assigns.test, {:screen_got, message})
      {:noreply, socket}
    end

    def handle_info(_message, socket), do: {:noreply, socket}
  end

  # The native layer's alert_dismiss, reporting which window it was asked for.
  defmodule DismissNif do
    def alert_dismiss do
      send(:persistent_term.get(__MODULE__), {:dismissed, :default_window})
      :ok
    end

    def alert_dismiss(scene) do
      send(:persistent_term.get(__MODULE__), {:dismissed, scene})
      :ok
    end
  end

  # An Android app whose MobBridge.kt predates alert_dismiss.
  defmodule OldBridgeNif do
    def alert_dismiss, do: {:error, :not_loaded}
  end

  setup do
    :persistent_term.put(DismissNif, self())
    on_exit(fn -> :persistent_term.erase(DismissNif) end)
    :ok
  end

  defp start_router do
    ProcessHelpers.stop_if_running(:mob_screen)
    {:ok, router} = Mob.Router.start_link(ScanScreen, %{test: self()}, name: :mob_screen)
    on_exit(fn -> ProcessHelpers.stop_pid(router) end)
    router
  end

  defp show_alert(router) do
    :ok = Mob.Test.tap(node(), :close)
    :sys.get_state(router)
    :sys.get_state(Mob.Screen.get_screen_pid(router))
  end

  test "alerts/1 lists the alert the current screen showed, over RPC" do
    router = start_router()
    assert Mob.Test.alerts(node()) == []

    show_alert(router)

    assert [%{kind: :alert, title: "Discard 2 pages?", buttons: buttons}] =
             Mob.Test.alerts(node())

    assert Enum.map(buttons, &{&1.label, &1.action}) == [
             {"Discard", :discard},
             {"Keep scanning", :dismiss}
           ]
  end

  test "answering closes the native alert, then delivers the button's action" do
    router = start_router()
    show_alert(router)

    assert :ok = Mob.Alert.__answer__(router, "Discard", DismissNif)

    assert_receive {:dismissed, :default_window}
    assert_receive {:screen_got, {:alert, :discard}}
    assert Mob.Test.alerts(node()) == []
  end

  test "a screen in another window has its own window's alert closed" do
    {:ok, screen} =
      Mob.Screen.Server.start_link(
        module: ScanScreen,
        params: %{test: self()},
        owner: self(),
        scene: "B"
      )

    on_exit(fn -> ProcessHelpers.stop_pid(screen) end)
    send(screen, {:tap, :close})

    assert :ok = Mob.Alert.__answer__(screen, "Keep scanning", DismissNif)

    assert_receive {:dismissed, "B"}
    assert_receive {:screen_got, {:alert, :dismiss}}
  end

  test "an app that can't close the native alert gets no answer delivered" do
    router = start_router()
    show_alert(router)

    assert {:error, :not_loaded} = Mob.Alert.__answer__(router, "Discard", OldBridgeNif)

    # Off a device there is no native layer at all: the same answer, over RPC.
    capture_log(fn ->
      assert {:error, :not_loaded} = Mob.Test.answer_alert(node(), "Discard")
    end)

    refute_received {:screen_got, _}
    assert [%{title: "Discard 2 pages?"}] = Mob.Test.alerts(node())
  end

  test "answer_alert/2 reports a wrong label or a missing alert without touching native" do
    router = start_router()

    assert {:error, :no_alert} = Mob.Test.answer_alert(node(), "Discard")

    show_alert(router)

    assert {:error, {:no_button, "Keep", ["Discard", "Keep scanning"]}} =
             Mob.Test.answer_alert(node(), "Keep")

    refute_received {:dismissed, _}
    refute_received {:screen_got, _}
  end
end
