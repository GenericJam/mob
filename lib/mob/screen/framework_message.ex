defmodule Mob.Screen.FrameworkMessage do
  @moduledoc false

  # Calls `screen.handle_info(message, socket)` for a message the framework
  # sends unprompted to every live screen: `{:mob_size_class_changed, _}`
  # (MOB-204) and `{:mob_reserved_regions_changed, _}` (MOB-202). The socket
  # already holds the new value when this runs.
  #
  # The framework sends these on every rotation or fold. `use Mob.Screen`
  # injects a catch-all handle_info, but a screen that overrides
  # handle_info/2 without one has no clause for them, and dying would cost
  # every such screen its state each time the device turned. So "no clause for
  # this message" is not a crash: the socket keeps the new assign. Only a head
  # mismatch on exactly this message counts — the top frame is the screen's own
  # handle_info/2 called with it. Anything raised from inside a clause's body
  # still propagates.
  @spec deliver(module(), term(), Mob.Socket.t()) :: {:noreply, Mob.Socket.t()}
  def deliver(screen, message, socket) do
    screen.handle_info(message, socket)
  catch
    :error, :function_clause ->
      case __STACKTRACE__ do
        [{^screen, :handle_info, [^message, _socket], _location} | _] ->
          {:noreply, socket}

        stacktrace ->
          :erlang.raise(:error, :function_clause, stacktrace)
      end
  end
end
