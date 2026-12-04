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
  return, until the answer arrives, so return that socket from your callback.
  Off a device, where the native layer isn't loaded, they only record. Tests
  read the record with `Mob.ScreenCase.alerts/1` or `Mob.Test.alerts/1`, and
  press a button with `Mob.ScreenCase.answer_alert/2` or
  `Mob.Test.answer_alert/2`.
  """

  @typedoc "A button of an open alert, as `Mob.Test.alerts/1` reports it."
  @type button :: %{label: String.t(), style: atom(), action: atom()}

  @typedoc """
  An alert or action sheet still showing. `:message` is `nil` for an action
  sheet, which has none.
  """
  @type open :: %{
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
  def alert(socket, opts) do
    title = to_string(opts[:title] || "")
    message = to_string(opts[:message] || "")
    buttons = opts[:buttons] || [[label: "OK", style: :cancel]]

    if native_loaded?() do
      json = encode_buttons(buttons)

      case Mob.Scene.of(socket) do
        nil -> :mob_nif.alert_show(title, message, json)
        scene -> :mob_nif.alert_show(scene, title, message, json)
      end
    end

    record(socket, :alert, title, message, buttons)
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

    if native_loaded?() do
      json = encode_buttons(buttons)

      case Mob.Scene.of(socket) do
        nil -> :mob_nif.action_sheet_show(title, json)
        scene -> :mob_nif.action_sheet_show(scene, title, json)
      end
    end

    record(socket, :action_sheet, title, nil, buttons)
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

  # Newest first: an alert shown while another is open is presented on top of
  # it, so the head is the one in front, and the one an answer is for.
  defp record(socket, kind, title, message, buttons) do
    open = %{kind: kind, title: title, message: message, buttons: describe_buttons(buttons)}
    Mob.Socket.put_mob(socket, :alerts, [open | __open__(socket)])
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
  # The alerts and action sheets `socket`'s screen has open, the one in front
  # first.
  @spec __open__(Mob.Socket.t()) :: [open()]
  def __open__(%Mob.Socket{__mob__: mob}), do: Map.get(mob, :alerts, [])

  @doc false
  # The answer `{:alert, _}` arrived: the alert in front has closed. An answer
  # with nothing recorded (an alert shown before this socket existed, or a
  # test's `send_message/2`) changes nothing.
  @spec __answered__(Mob.Socket.t()) :: Mob.Socket.t()
  def __answered__(socket) do
    case __open__(socket) do
      [_answered | rest] -> Mob.Socket.put_mob(socket, :alerts, rest)
      [] -> socket
    end
  end

  @doc false
  # The action pressing `label` on the alert in front delivers.
  @spec __action__([open()], String.t()) ::
          {:ok, atom()} | {:error, :no_alert | {:no_button, String.t(), [String.t()]}}
  def __action__([], _label), do: {:error, :no_alert}

  def __action__([%{buttons: buttons} | _], label) do
    label = to_string(label)

    case Enum.find(buttons, &(&1.label == label)) do
      %{action: action} -> {:ok, action}
      nil -> {:error, {:no_button, label, Enum.map(buttons, & &1.label)}}
    end
  end

  @doc false
  # `Mob.Test.answer_alert/3`, run on the device in one call: take the native
  # alert in front down without delivering anything, then deliver the pressed
  # button's action to the screen as the native one would. `nif` is injectable
  # for host tests.
  @spec __answer__(GenServer.server(), String.t(), module()) ::
          :ok | {:error, term()}
  def __answer__(owner, label, nif \\ :mob_nif) do
    # nil while the screen restarts after a crash; it has nothing open then.
    socket = GenServer.call(owner, :get_socket)
    open = if socket, do: __open__(socket), else: []

    with {:ok, action} <- __action__(open, label),
         :ok <- dismiss(nif, Mob.Scene.of(socket)) do
      send(owner, {:alert, action})
      :ok
    end
  end

  defp dismiss(nif, nil), do: nif.alert_dismiss()
  defp dismiss(nif, scene), do: nif.alert_dismiss(scene)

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
