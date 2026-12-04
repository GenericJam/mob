defmodule Mob.ScreenCaseAlertTest do
  use Mob.ScreenCase, async: true

  # The CaraScan shape: closing with unsaved pages asks first.
  defmodule ScanScreen do
    use Mob.Screen

    def mount(_params, _session, socket) do
      {:ok, Mob.Socket.assign(socket, answers: [])}
    end

    def render(_assigns), do: %{type: :column, props: %{}, children: []}

    def handle_info({:tap, :close}, socket) do
      {:noreply,
       Mob.Alert.alert(socket,
         title: "Discard 2 pages?",
         message: "They haven't been saved.",
         buttons: [
           [label: "Discard", style: :destructive, action: :discard],
           [label: "Keep scanning", style: :cancel]
         ]
       )}
    end

    def handle_info({:tap, :share}, socket) do
      {:noreply,
       Mob.Alert.action_sheet(socket,
         title: "Share",
         buttons: [[label: "Copy link", action: "copy"], [label: "Cancel", style: :cancel]]
       )}
    end

    def handle_info({:alert, answer}, socket) do
      {:noreply, Mob.Socket.assign(socket, :answers, socket.assigns.answers ++ [answer])}
    end

    def handle_info(_message, socket), do: {:noreply, socket}
  end

  test "an alert the screen shows is listed with its buttons, with no device" do
    view = ScanScreen |> mount_screen() |> render_info({:tap, :close})

    assert alerts(view) == [
             %{
               kind: :alert,
               title: "Discard 2 pages?",
               message: "They haven't been saved.",
               buttons: [
                 %{label: "Discard", style: :destructive, action: :discard},
                 %{label: "Keep scanning", style: :cancel, action: :dismiss}
               ]
             }
           ]
  end

  test "an action sheet reports the atom native delivers for a string action" do
    view = ScanScreen |> mount_screen() |> render_info({:tap, :share})

    assert [%{kind: :action_sheet, title: "Share", message: nil, buttons: buttons}] = alerts(view)
    assert Enum.map(buttons, & &1.action) == [:copy, :dismiss]

    view = answer_alert(view, "Copy link")
    assert assigns(view).answers == [:copy]
  end

  test "answer_alert delivers the pressed button's action and closes the alert" do
    view = ScanScreen |> mount_screen() |> render_info({:tap, :close})

    view = answer_alert(view, "Keep scanning")

    assert assigns(view).answers == [:dismiss]
    assert alerts(view) == []
  end

  test "an alert shown over another is the one answered, and the one under it stays" do
    view =
      ScanScreen
      |> mount_screen()
      |> render_info({:tap, :close})
      |> render_info({:tap, :share})

    assert [%{title: "Share"}, %{title: "Discard 2 pages?"}] = alerts(view)

    view = answer_alert(view, "Cancel")
    assert [%{title: "Discard 2 pages?"}] = alerts(view)

    view = answer_alert(view, "Discard")
    assert assigns(view).answers == [:dismiss, :discard]
    assert alerts(view) == []
  end

  test "an answer delivered by hand closes the alert too" do
    view =
      ScanScreen
      |> mount_screen()
      |> render_info({:tap, :close})
      |> render_info({:alert, :discard})

    assert alerts(view) == []
  end

  test "answer_alert names the buttons there are when the label is wrong" do
    view = ScanScreen |> mount_screen() |> render_info({:tap, :close})

    assert_raise ArgumentError,
                 ~s|answer_alert(view, "Keep"): the alert in front has | <>
                   ~s|buttons ["Discard", "Keep scanning"]|,
                 fn ->
                   answer_alert(view, "Keep")
                 end
  end

  test "answer_alert with no alert open raises instead of delivering an answer" do
    view = mount_screen(ScanScreen)

    assert_raise ArgumentError, ~r/the screen has no alert open/, fn ->
      answer_alert(view, "Discard")
    end
  end
end
