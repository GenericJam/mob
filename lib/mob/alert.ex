defmodule Mob.Alert do
  @moduledoc """
  Native alert dialogs, action sheets, and toast messages.

  All functions return the socket so they can be pipelined. Return it from
  your callback: it records the open alert for tests (see "Testing" below).

  ## Alert

  Centered modal dialog for confirmations and errors. Maps to
  `UIAlertController(.alert)` on iOS and `AlertDialog` on Android.

      def handle_event("delete", _params, socket) do
        Mob.Alert.alert(socket,
          title: "Delete item?",
          message: "This cannot be undone.",
          buttons: [
            [label: "Delete", style: :destructive, action: :confirmed_delete],
            [label: "Cancel", style: :cancel]
          ]
        )
      end

      def handle_info({:alert, :confirmed_delete}, socket) do
        {:noreply, do_delete(socket)}
      end

  ## Action sheet

  Bottom-anchored list for choosing between actions. Maps to
  `UIAlertController(.actionSheet)` on iOS and a list dialog on Android.

      Mob.Alert.action_sheet(socket,
        title: "Share photo",
        buttons: [
          [label: "Save to Photos", action: :save],
          [label: "Copy link",      action: :copy],
          [label: "Cancel",         style: :cancel]
        ]
      )

  ## Toast

  Ephemeral status message. No button, no callback.

      Mob.Alert.toast(socket, "Saved!", duration: :short)

  iOS renders a floating label overlay (no native equivalent).
  Android uses `Toast`.

  ## Button options

  | Key | Values | Default |
  |-----|--------|---------|
  | `:label` | string | `""` |
  | `:style` | `:default`, `:cancel`, `:destructive` | `:default` |
  | `:action` | atom delivered as `{:alert, atom}` | `:dismiss` |

  Cancel-style buttons send `{:alert, :dismiss}` when tapped unless you
  specify a different `:action`.

  ## Testing

  `alert/2` and `action_sheet/2` record what they showed on the socket they
  return, until it closes. The answer arrives whether or not you keep that
  socket, but tests only see alerts whose socket the screen kept, so return
  it from your callback. Off a device, where the native layer isn't loaded,
  they only record. Tests read the record with `Mob.ScreenCase.alerts/1` or
  `Mob.Test.alerts/1`, and press a button with `Mob.ScreenCase.answer_alert/2`
  or `Mob.Test.answer_alert/2`.

  ## Which screen gets the answer

  The screen whose socket showed the alert: its own `handle_info/2`, or the
  screen a task was handed the socket by, or the screen a component belongs
  to. It gets the answer even after it has pushed another screen on top. An
  alert the screen kept on its socket closes, unanswered, when that screen
  stops (it is popped, say), and a component's when the component stops.

  Only the screen on top may navigate. A screen that gets an answer after it
  has moved on (another screen is pushed over it, say, which happens easily
  with an alert a task showed) can't push or pop from that `handle_info/2`:
  the router drops navigation from a screen that isn't on top. If the screen
  has stopped, the answer goes to the window's current screen instead.
  """

  @typedoc "A button of an open alert, as `Mob.Test.alerts/1` reports it."
  @type button :: %{label: String.t(), style: atom(), action: atom()}

  @typedoc """
  An alert or action sheet still showing. `:screen` is the screen module that
  showed it, which is the one its answer goes to. `:message` is `nil` for an
  action sheet, which has none. `:id` is unique to this alert.
  """
  @type open :: %{
          id: pos_integer(),
          screen: module(),
          kind: :alert | :action_sheet,
          title: String.t(),
          message: String.t() | nil,
          buttons: [button()]
        }

  @doc """
  Show a centered alert dialog.

  Result arrives as `{:alert, action_atom}` in `handle_info/2`.
  Dismissing the dialog without tapping a button (e.g. Android back gesture)
  sends `{:alert, :dismiss}`.

  In an app with several windows (`Mob.Scene`) the alert appears in the
  window of the screen that showed it, and the result comes back there.
  """
  @spec alert(Mob.Socket.t(), keyword()) :: Mob.Socket.t()
  def alert(socket, opts), do: __alert__(socket, opts, :mob_nif)

  @doc false
  # `alert/2` with the native layer injectable, for tests.
  @spec __alert__(Mob.Socket.t(), keyword(), module()) :: Mob.Socket.t()
  def __alert__(socket, opts, nif) do
    title = to_string(opts[:title] || "")
    message = to_string(opts[:message] || "")
    buttons = opts[:buttons] || [[label: "OK", style: :cancel]]

    present(socket, :alert, title, message, buttons, nif, fn id, owner, scene, json ->
      nif.alert_open(id, owner, scene, title, message, json)
    end)
  end

  @doc """
  Show a bottom-anchored action sheet.

  Result arrives as `{:alert, action_atom}` in `handle_info/2`. Shown in the
  screen's own window, like `alert/2`.
  """
  @spec action_sheet(Mob.Socket.t(), keyword()) :: Mob.Socket.t()
  def action_sheet(socket, opts) do
    title = to_string(opts[:title] || "")
    buttons = opts[:buttons] || []

    present(socket, :action_sheet, title, nil, buttons, :mob_nif, fn id, owner, scene, json ->
      :mob_nif.action_sheet_open(id, owner, scene, title, json)
    end)
  end

  @doc """
  Show a brief ephemeral toast message. No callback.

  Options:
    - `:duration` — `:short` (default, ~2 s) or `:long` (~4 s)
  """
  @spec toast(Mob.Socket.t(), String.t(), keyword()) :: Mob.Socket.t()
  def toast(socket, message, opts \\ []) do
    duration = if opts[:duration] == :long, do: "long", else: "short"
    if native_loaded?(), do: :mob_nif.toast_show(to_string(message), duration)
    socket
  end

  # Not `Code.ensure_loaded?/1`: off a device, every load attempt runs
  # mob_nif's on_load, which fails and logs a warning per call. On a device the
  # module is always loaded by the time a screen runs: `Mob.Screen.Server`
  # reads the safe area through it before calling `mount/3`.
  defp native_loaded?, do: :erlang.module_loaded(:mob_nif)

  # Each alert gets an id the native layer keeps with it, along with the pid
  # of the screen it belongs to. Every way it closes (a tap, back, an
  # out-of-band dismissal, `Mob.Test.answer_alert/2`) races through one native
  # completion that claims the id, so the first one is the only one, and it
  # is sent to that screen as `{:mob_alert, id, action}`. The screen is the
  # one whose socket this is: its own, a copy a task was handed, or one of its
  # components'. So the answer arrives even when the socket `alert/2` returns
  # is dropped; only `alerts/1` needs it kept. Monotonic, so the newest alert,
  # the one in front, has the highest id.
  defp present(socket, kind, title, message, buttons, nif, open) do
    id = System.unique_integer([:positive, :monotonic])

    shown =
      if nif != :mob_nif or native_loaded?(),
        do: open.(id, socket.__mob__[:screen_pid], Mob.Scene.of(socket), encode_buttons(buttons))

    case shown do
      tracked when tracked in [nil, :ok] ->
        alert = %{
          id: id,
          screen: socket.__mob__.screen,
          kind: kind,
          title: title,
          message: message,
          buttons: describe_buttons(buttons)
        }

        Mob.Socket.put_mob(socket, :alerts, [alert | __open__(socket)])

      # `:untracked`: an Android app whose MobBridge.kt predates alert_open
      # showed it the old way, and answers with a bare `{:alert, action}` that
      # names no alert, so there is nothing to keep. An error: not shown.
      _untracked_or_not_shown ->
        socket
    end
  end

  # What the native layer delivers for each button: the action goes through
  # `to_string/1` into JSON and comes back as an atom of that name.
  defp describe_buttons(buttons) do
    Enum.map(buttons, fn btn ->
      %{
        label: to_string(btn[:label] || ""),
        style: btn[:style] || :default,
        action: String.to_atom(to_string(btn[:action] || :dismiss))
      }
    end)
  end

  @doc false
  # The alerts and action sheets `socket`'s screen has open, newest first.
  @spec __open__(Mob.Socket.t()) :: [open()]
  def __open__(%Mob.Socket{__mob__: mob}), do: Map.get(mob, :alerts, [])

  @doc false
  # Alert `id` completed. `:error` when this screen doesn't track it as open
  # (it completed already, or the socket predates tracking); the caller decides
  # whether the completion still reaches the screen.
  @spec __close__(Mob.Socket.t(), pos_integer()) :: {:ok, Mob.Socket.t()} | :error
  def __close__(socket, id) do
    {closed, open} = Enum.split_with(__open__(socket), &(&1.id == id))
    if closed == [], do: :error, else: {:ok, Mob.Socket.put_mob(socket, :alerts, open)}
  end

  @doc false
  # The screen or component that showed these alerts is stopping: close them
  # unanswered, so no dialog is left up for something that is gone. `nif` is
  # the stopping process's native layer; off a device it has no alerts.
  @spec __close_all__(Mob.Socket.t(), module()) :: :ok
  def __close_all__(socket, nif) do
    if function_exported?(nif, :alert_dismiss, 1),
      do: Enum.each(__open__(socket), &nif.alert_dismiss(&1.id))

    :ok
  end

  @doc false
  # The alert in front (newest first in `open`) and its button `label`: its
  # index in the buttons as shown, and the action it delivers.
  @spec __button__([open()], String.t()) ::
          {:ok, open(), non_neg_integer(), atom()}
          | {:error, :no_alert | {:no_button, String.t(), [String.t()]}}
  def __button__([], _label), do: {:error, :no_alert}

  def __button__([%{buttons: buttons} = front | _], label) do
    label = to_string(label)

    case Enum.find_index(buttons, &(&1.label == label)) do
      nil -> {:error, {:no_button, label, Enum.map(buttons, & &1.label)}}
      index -> {:ok, front, index, Enum.at(buttons, index).action}
    end
  end

  @doc false
  # Every alert open in `router`'s window, whichever of its screens showed it
  # (the one on screen, one under it in the stack, a parked tab), newest first.
  @spec __window__(GenServer.server()) :: [open()]
  def __window__(router) do
    router
    |> GenServer.call(:__entries__)
    |> Enum.flat_map(fn {_module, pid} -> if is_pid(pid), do: screen_alerts(pid), else: [] end)
    |> Enum.sort_by(& &1.id, :desc)
  end

  # A screen mid-restart has nothing open: its alerts closed when it stopped.
  defp screen_alerts(pid) do
    __open__(Mob.Screen.Server.socket(pid))
  catch
    :exit, _stopped -> []
  end

  @doc false
  # `Mob.Test.answer_alert/3`, run on the device in one call. The native layer
  # presses the button: it claims the alert, closes it, then delivers that
  # button's action through the same path a tap does, so a tap racing this, or
  # a second answer, finds it claimed. Returns once the alert's screen has the
  # answer (or someone else's: a tap that won). `nif` is injectable for tests.
  @spec __answer__(GenServer.server(), String.t(), module(), timeout()) ::
          :ok | {:error, term()}
  def __answer__(router, label, nif \\ :mob_nif, timeout \\ 5_000) do
    with {:ok, %{id: id}, index, _action} <- __button__(__window__(router), label),
         :ok <- nif.alert_answer(id, index) do
      await_closed(router, id, System.monotonic_time(:millisecond) + timeout)
    end
  end

  defp await_closed(router, id, deadline) do
    cond do
      not Enum.any?(__window__(router), &(&1.id == id)) ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        {:error, :timeout}

      true ->
        Process.sleep(10)
        await_closed(router, id, deadline)
    end
  end

  @doc false
  @spec encode_buttons([keyword()]) :: binary()
  def encode_buttons(buttons) do
    buttons
    |> Enum.map(fn btn ->
      %{
        "label" => to_string(btn[:label] || ""),
        "style" => to_string(btn[:style] || :default),
        "action" => to_string(btn[:action] || :dismiss)
      }
    end)
    |> :json.encode()
    |> IO.iodata_to_binary()
  end
end
