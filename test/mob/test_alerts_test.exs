defmodule Mob.TestAlertsTest do
  # Mob.Test addresses the app's router by its registered name, :mob_screen.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Mob.Test.ProcessHelpers

  # The native layer, as far as Mob.Alert sees it: alert_open keeps the alert
  # under its id with the screen it belongs to, and every completion (a tap,
  # alert_answer) claims the id first, then sends {:mob_alert, id, action} to
  # that screen. Its table belongs to the test process.
  defmodule FakeNative do
    def start, do: :ets.new(__MODULE__, [:named_table, :public])

    def alert_open(id, owner, _scene, _title, _message, json) do
      actions = json |> :json.decode() |> Enum.map(&String.to_atom(&1["action"]))
      :ets.insert(__MODULE__, {id, owner, actions})
      :ok
    end

    def alert_answer(id, index), do: complete(id, &Enum.at(&1, index))

    def tap(id, action), do: complete(id, fn _actions -> action end)

    def alert_dismiss(id), do: complete(id, fn _actions -> nil end)

    def open_ids, do: __MODULE__ |> :ets.tab2list() |> Enum.map(&elem(&1, 0))

    defp complete(id, pick) do
      case :ets.take(__MODULE__, id) do
        [{^id, owner, actions}] -> send(owner, {:mob_alert, id, pick.(actions)})
        [] -> :claimed_already
      end

      :ok
    end
  end

  defmodule ScanScreen do
    use Mob.Screen

    @discard [
      title: "Discard 2 pages?",
      buttons: [
        [label: "Discard", style: :destructive, action: :discard],
        [label: "Keep scanning", style: :cancel]
      ]
    ]

    def mount(%{test: test}, _session, socket), do: {:ok, Mob.Socket.assign(socket, :test, test)}

    def render(_assigns), do: %{type: :column, props: %{}, children: []}

    def handle_info({:tap, :close}, socket),
      do: {:noreply, Mob.Alert.__alert__(socket, @discard, Mob.TestAlertsTest.FakeNative)}

    # The pattern `alert/2`'s docs used to show: the returned socket dropped.
    def handle_info({:tap, :close_quietly}, socket) do
      Mob.Alert.__alert__(socket, @discard, Mob.TestAlertsTest.FakeNative)
      {:noreply, socket}
    end

    def handle_info({:tap, :close_later}, socket) do
      Task.start(fn -> Mob.Alert.__alert__(socket, @discard, Mob.TestAlertsTest.FakeNative) end)
      {:noreply, socket}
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

  defmodule AskingComponent do
    use Mob.Component

    def mount(_props, socket), do: {:ok, socket}

    def render(_assigns), do: %{}

    def handle_event("ask", _payload, socket) do
      opts = [title: "Delete?", buttons: [[label: "Delete", action: :delete]]]
      {:noreply, Mob.Alert.__alert__(socket, opts, Mob.TestAlertsTest.FakeNative)}
    end
  end

  defmodule RaisingComponent do
    use Mob.Component

    def mount(_props, socket), do: {:ok, socket}

    def render(_assigns), do: %{}

    def handle_event("ask", _payload, socket) do
      opts = [title: "Delete?", buttons: [[label: "Delete", action: :delete]]]
      {:noreply, Mob.Alert.__alert__(socket, opts, Mob.TestAlertsTest.FakeNative)}
    end

    def terminate(_reason, _socket), do: raise("hostile terminate")
  end

  defmodule PersistedScreen do
    use Mob.Screen, persist: true

    def mount(_params, _session, socket), do: {:ok, socket}

    def render(_assigns), do: %{type: :column, props: %{}, children: []}

    def handle_info({:tap, :close}, socket) do
      opts = [title: "Discard?", buttons: [[label: "Discard", action: :discard]]]
      {:noreply, Mob.Alert.__alert__(socket, opts, Mob.TestAlertsTest.FakeNative)}
    end
  end

  defmodule UnreachableRepo do
    def query!(_sql, _params), do: raise("database unreachable")
  end

  defmodule DemoApp do
    @behaviour Mob.App
    import Mob.App
    def navigation(_), do: stack(:scan, root: Mob.TestAlertsTest.ScanScreen)
  end

  setup do
    FakeNative.start()
    ProcessHelpers.stop_if_running(Mob.Nav.Registry)
    {:ok, registry} = Mob.Nav.Registry.start_link(DemoApp)
    ProcessHelpers.stop_if_running(:mob_screen)
    {:ok, router} = Mob.Router.start_link(ScanScreen, %{test: self()}, name: :mob_screen)

    on_exit(fn ->
      ProcessHelpers.stop_pid(router)
      ProcessHelpers.stop_pid(registry)
    end)

    {:ok, router: router}
  end

  defp settle(router) do
    :sys.get_state(router)
    :sys.get_state(Mob.Screen.get_screen_pid(router))
  end

  defp tap_tag(router, tag) do
    :ok = Mob.Test.tap(node(), tag)
    settle(router)
  end

  defp show_alert(router) do
    tap_tag(router, :close)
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

    assert :ok = Mob.Alert.__answer__(router, "Discard", FakeNative)

    assert_received {:screen_got, ScanScreen, {:alert, :discard}}
    assert Mob.Test.alerts(node()) == []
  end

  test "an alert is answered once when a tap and an answer race", %{router: router} do
    id = show_alert(router)

    # The user's tap completes it while answer_alert presses a button.
    FakeNative.tap(id, :dismiss)
    assert Mob.Alert.__answer__(router, "Discard", FakeNative) in [:ok, {:error, :no_alert}]
    settle(router)

    assert_received {:screen_got, ScanScreen, {:alert, :dismiss}}
    refute_received {:screen_got, _screen, _second}
  end

  test "two answers to one alert deliver one answer", %{router: router} do
    show_alert(router)

    results =
      [
        fn -> Mob.Alert.__answer__(router, "Discard", FakeNative) end,
        fn -> Mob.Alert.__answer__(router, "Keep scanning", FakeNative) end
      ]
      |> Enum.map(&Task.async/1)
      |> Task.await_many()

    assert Enum.all?(results, &(&1 in [:ok, {:error, :no_alert}]))
    settle(router)

    assert_received {:screen_got, ScanScreen, {:alert, _first}}
    refute_received {:screen_got, _screen, _second}
  end

  test "an alert shown before a push is still listed, and its answer reaches the screen that showed it",
       %{router: router} do
    id = show_alert(router)
    tap_tag(router, :review)
    assert Mob.Test.screen(node()) == ReviewScreen

    assert [%{id: ^id, screen: ScanScreen}] = Mob.Test.alerts(node())

    assert :ok = Mob.Alert.__answer__(router, "Discard", FakeNative)

    assert_received {:screen_got, ScanScreen, {:alert, :discard}}
    refute_received {:screen_got, ReviewScreen, _}
    assert Mob.Test.alerts(node()) == []
  end

  describe "the answer reaches the screen however the alert was shown" do
    test "from a callback that dropped the socket alert/2 returned", %{router: router} do
      tap_tag(router, :close_quietly)
      assert Mob.Test.alerts(node()) == []

      [id] = FakeNative.open_ids()
      FakeNative.tap(id, :discard)

      assert_receive {:screen_got, ScanScreen, {:alert, :discard}}
    end

    test "from a task the screen handed its socket to", %{router: router} do
      tap_tag(router, :close_later)
      assert_eventually(fn -> FakeNative.open_ids() != [] end)

      [id] = FakeNative.open_ids()
      FakeNative.tap(id, :dismiss)

      assert_receive {:screen_got, ScanScreen, {:alert, :dismiss}}
    end

    test "from one of the screen's components", %{router: router} do
      {:ok, _} = ProcessHelpers.ensure_component_registry()

      {:ok, component} =
        Mob.ComponentServer.start(
          module: AskingComponent,
          id: :asker,
          screen_pid: Mob.Screen.get_screen_pid(router),
          props: %{},
          platform: :no_render
        )

      on_exit(fn -> ProcessHelpers.stop_pid(component) end)

      send(component, {:component_event, "ask", "{}"})
      Mob.ComponentServer.render_props(component)

      [id] = FakeNative.open_ids()
      FakeNative.tap(id, :delete)

      assert_receive {:screen_got, ScanScreen, {:alert, :delete}}
    end

    test "a component's open alert closes, unanswered, when the component stops",
         %{router: router} do
      {:ok, _} = ProcessHelpers.ensure_component_registry()

      {:ok, component} =
        Mob.ComponentServer.start(
          module: AskingComponent,
          id: :asker,
          screen_pid: Mob.Screen.get_screen_pid(router),
          props: %{},
          platform: :no_render,
          nif: FakeNative
        )

      send(component, {:component_event, "ask", "{}"})
      Mob.ComponentServer.render_props(component)
      assert [_open] = FakeNative.open_ids()

      ProcessHelpers.stop_pid(component)
      settle(router)

      assert FakeNative.open_ids() == []
      refute_received {:screen_got, _, _}
    end
  end

  test "a component's alert closes even when its terminate/2 raises", %{router: router} do
    {:ok, _} = ProcessHelpers.ensure_component_registry()

    {:ok, component} =
      Mob.ComponentServer.start(
        module: RaisingComponent,
        id: :raiser,
        screen_pid: Mob.Screen.get_screen_pid(router),
        props: %{},
        platform: :no_render,
        nif: FakeNative
      )

    send(component, {:component_event, "ask", "{}"})
    Mob.ComponentServer.render_props(component)
    assert [_open] = FakeNative.open_ids()

    ref = Process.monitor(component)

    capture_log(fn ->
      Process.exit(component, :shutdown)
      assert_receive {:DOWN, ^ref, :process, ^component, _crashed}
    end)

    assert FakeNative.open_ids() == []
  end

  describe "native's fallback when the owning screen has stopped" do
    test "goes to the screen on top", %{router: router} do
      send(router, {:mob_alert_fallback, 7, :discard})
      assert_receive {:screen_got, ScanScreen, {:alert, :discard}}
    end

    test "received before the router has seen the screen exit, waits for its replacement",
         %{router: router} do
      old = Mob.Screen.get_screen_pid(router)
      ref = Process.monitor(old)

      # The fallback is queued ahead of the EXIT: the router still names the
      # dead screen as current when it reads it.
      :sys.suspend(router)
      send(router, {:mob_alert_fallback, 7, :discard})

      capture_log(fn ->
        Process.exit(old, :kill)
        assert_receive {:DOWN, ^ref, :process, ^old, :killed}
        :sys.resume(router)
        assert_receive {:screen_got, ScanScreen, {:alert, :discard}}
      end)

      assert Mob.Screen.get_screen_pid(router) != old
    end

    test "sent to a screen that dies before reading it, goes to its replacement, once",
         %{router: router} do
      first = Mob.Screen.get_screen_pid(router)
      first_ref = Process.monitor(first)

      # Alive when the router sends it the answer, dead before reading it.
      :sys.suspend(first)
      send(router, {:mob_alert_fallback, 7, :discard})
      :sys.get_state(router)

      capture_log(fn ->
        Process.exit(first, :kill)
        assert_receive {:DOWN, ^first_ref, :process, ^first, :killed}
        assert_receive {:screen_got, ScanScreen, {:alert, :discard}}
      end)

      second = Mob.Screen.get_screen_pid(router)
      assert second != first
      assert :sys.get_state(router).alert_fallbacks == []

      # Acknowledged, so the next restart doesn't send it again.
      second_ref = Process.monitor(second)

      capture_log(fn ->
        Process.exit(second, :kill)
        assert_receive {:DOWN, ^second_ref, :process, ^second, :killed}
        settle(router)
      end)

      refute_received {:screen_got, _, _}
    end

    test "sent to a screen popped before reading it, goes to the screen on top, once",
         %{router: router} do
      tap_tag(router, :review)
      review = Mob.Screen.get_screen_pid(router)

      # Popped while it holds the answer unread. The router unlinked it to
      # stop it, so no EXIT tells it the answer went nowhere.
      :sys.suspend(review)
      send(router, {:mob_alert_fallback, 7, :discard})
      :ok = GenServer.call(router, {:navigate, {:pop}})
      refute Process.alive?(review)

      assert_receive {:screen_got, ScanScreen, {:alert, :discard}}
      settle(router)
      assert :sys.get_state(router).alert_fallbacks == []
      refute_received {:screen_got, _, _}
    end
  end

  test "a screen's alert closes even when its state dump raises" do
    previous_repo = Application.fetch_env(:mob, :repo)

    {:ok, screen} =
      Mob.Screen.Server.start_link(
        module: PersistedScreen,
        owner: self(),
        nif: FakeNative,
        restore_persisted_state: false
      )

    Process.unlink(screen)
    send(screen, {:tap, :close})
    :sys.get_state(screen)
    assert [_open] = FakeNative.open_ids()

    Application.put_env(:mob, :repo, UnreachableRepo)

    try do
      capture_log(fn -> catch_exit(GenServer.stop(screen)) end)
    after
      case previous_repo do
        {:ok, repo} -> Application.put_env(:mob, :repo, repo)
        :error -> Application.delete_env(:mob, :repo)
      end
    end

    assert FakeNative.open_ids() == []
  end

  test "an alert that couldn't be shown closes without an answer", %{router: router} do
    id = show_alert(router)

    # What native sends when it has no window to show it in.
    send(Mob.Screen.get_screen_pid(router), {:mob_alert, id, nil})
    settle(router)

    assert Mob.Test.alerts(node()) == []
    refute_received {:screen_got, _, _}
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

  defp assert_eventually(check, tries \\ 50) do
    cond do
      check.() ->
        :ok

      tries == 0 ->
        flunk("condition never held")

      true ->
        Process.sleep(10)
        assert_eventually(check, tries - 1)
    end
  end
end
