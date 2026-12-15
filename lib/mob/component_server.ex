defmodule Mob.ComponentServer do
  @moduledoc false
  # GenServer wrapping a Mob.Component module. Each native_view instance on a
  # screen gets its own process. Started unlinked (isolated from the screen).

  use GenServer
  require Logger

  @default_nif :mob_nif

  # Sentinel for "no native handle assigned" — used both when the platform
  # doesn't render natively (:no_render, e.g. in tests) and when the native
  # component slot pool is exhausted (MOB-100). Slot 0 is a legitimate pool
  # index returned by :mob_nif.register_component/1, so it cannot double as
  # this sentinel the way it used to (that conflation leaked slot 0 forever).
  @no_handle -1

  @doc "Start a component process (not linked to the caller)."
  @spec start(keyword()) :: {:ok, pid()} | {:error, term()}
  def start(opts) do
    GenServer.start(__MODULE__, opts)
  end

  @doc "Get the current rendered props from the component."
  @spec render_props(pid()) :: map()
  def render_props(pid), do: GenServer.call(pid, :render_props)

  @doc "Get the persistent NIF handle allocated at mount time."
  @spec get_handle(pid()) :: integer()
  def get_handle(pid), do: GenServer.call(pid, :get_handle)

  @doc "Update the component with new props from the parent screen re-render."
  @spec update(pid(), map()) :: :ok
  def update(pid, props), do: GenServer.cast(pid, {:update, props})

  @doc "Deliver an event to the component programmatically; it reaches `handle_event/3` unchanged. Native component events arrive separately, as `{:component_event, ...}`, normalized to strings."
  @spec dispatch(pid(), term(), map()) :: :ok
  def dispatch(pid, event, payload), do: GenServer.cast(pid, {:event, event, payload})

  # ── GenServer ──────────────────────────────────────────────────────────────

  # MOB-310. Same as `Mob.Screen.Server`: every callback runs app code, so a
  # crash or a returned stop reason is redacted before it becomes this
  # process's exit reason, terminate/2 scrubs what proc_lib's crash report
  # reads, and the state and last message are redacted for OTP's crash report.
  # A component stops with its screen's exit reason, so that is redacted too.
  @impl GenServer
  def init(opts) do
    opts |> do_init() |> Mob.CrashReport.result()
  catch
    kind, reason -> Mob.CrashReport.reraise_init(kind, reason, __STACKTRACE__)
  end

  @impl GenServer
  def handle_call(request, from, state) do
    request |> do_handle_call(from, state) |> Mob.CrashReport.result()
  catch
    kind, reason -> Mob.CrashReport.reraise(kind, reason, __STACKTRACE__)
  end

  @impl GenServer
  def handle_cast(request, state) do
    request |> do_handle_cast(state) |> Mob.CrashReport.result()
  catch
    kind, reason -> Mob.CrashReport.reraise(kind, reason, __STACKTRACE__)
  end

  @impl GenServer
  def handle_info(message, state) do
    message |> do_handle_info(state) |> Mob.CrashReport.result()
  catch
    kind, reason -> Mob.CrashReport.reraise(kind, reason, __STACKTRACE__)
  end

  @impl GenServer
  def terminate(reason, state) do
    reason |> Mob.CrashReport.reason() |> do_terminate(state)
  catch
    # gen_server ignores what terminate/2 returns or throws.
    :throw, value -> value
    kind, crash -> Mob.CrashReport.reraise(kind, crash, __STACKTRACE__)
  after
    Mob.CrashReport.scrub_process()
  end

  @impl GenServer
  def format_status(status), do: Mob.CrashReport.format_status(status)

  defp do_init(opts) do
    # A component is isolated from its screen, but still needs graceful
    # termination so its native handle and user state are released.
    Process.flag(:trap_exit, true)

    module = opts[:module]
    id = opts[:id]
    screen_pid = opts[:screen_pid]
    screen_monitor = Process.monitor(screen_pid)
    props = opts[:props]
    platform = opts[:platform]
    nif = opts[:nif] || @default_nif

    # An alert the component shows is answered to its screen (MOB-610).
    socket =
      module |> Mob.Socket.new(platform: platform) |> Mob.Socket.put_mob(:screen_pid, screen_pid)

    case module.mount(props, socket) do
      {:ok, socket} ->
        Mob.ComponentRegistry.register(screen_pid, id, module, self())

        handle = register_native_handle(nif, platform, module, id)

        {:ok,
         %{
           module: module,
           socket: socket,
           screen_pid: screen_pid,
           id: id,
           handle: handle,
           nif: nif,
           screen_monitor: screen_monitor,
           rendered: nil
         }}

      {:error, reason} ->
        {:stop, reason}
    end
  end

  defp register_native_handle(_nif, :no_render, _module, _id), do: @no_handle

  # `mix mob.push` hot-deploys a new BEAM onto native code that wasn't
  # rebuilt (`mix mob.deploy --native` is a separate, opt-in step) — so a
  # native binary older than this fix can still be paired with this BEAM.
  # That old binary returns a bare int on success and enif_make_badarg(env)
  # (which raises ArgumentError at this call site) on pool exhaustion,
  # neither of which matches the current {:ok, _} / {:error, _} contract.
  # Degrade to no-handle instead of crashing the screen process over a
  # version-skew mismatch — the exact failure class this fix exists to
  # eliminate.
  defp register_native_handle(nif, _platform, module, id) do
    case nif.register_component(self()) do
      {:ok, handle} when is_integer(handle) ->
        handle

      {:error, :component_slots_exhausted} ->
        Logger.error(
          "[mob_component_server] native component slot pool exhausted — " <>
            "#{inspect(module)} id=#{inspect(id)} will not receive native events"
        )

        @no_handle

      other ->
        Logger.error(
          "[mob_component_server] unexpected register_component/1 return: " <>
            "#{inspect(other)} — #{inspect(module)} id=#{inspect(id)} will not " <>
            "receive native events (stale native binary? run mix mob.deploy --native)"
        )

        @no_handle
    end
  rescue
    ArgumentError ->
      Logger.error(
        "[mob_component_server] register_component/1 raised (stale native binary?) — " <>
          "#{inspect(module)} id=#{inspect(id)} will not receive native events " <>
          "(run mix mob.deploy --native to rebuild)"
      )

      @no_handle
  end

  # Map.put/Map.get for :rendered: a component started before it existed keeps
  # its state map across `mix mob.push`.
  defp do_handle_call(:render_props, _from, %{module: module, socket: socket} = state) do
    props = module.render(socket.assigns)
    {:reply, props, Map.put(state, :rendered, props)}
  end

  defp do_handle_call(:get_handle, _from, %{handle: handle} = state) do
    {:reply, handle, state}
  end

  defp do_handle_cast({:update, new_props}, %{module: module, socket: socket} = state) do
    case module.update(new_props, socket) do
      {:ok, new_socket} -> {:noreply, %{state | socket: new_socket}}
      _ -> {:noreply, state}
    end
  end

  defp do_handle_cast({:event, event, payload}, %{module: module, socket: socket} = state) do
    {:noreply, new_socket} = module.handle_event(event, payload, socket)
    notify_if_changed(new_socket, state)
  end

  defp do_handle_info(
         {:component_event, event, payload_json},
         %{module: module, socket: socket} = state
       ) do
    event = to_binary(event)
    payload = decode_payload(payload_json)

    {:noreply, new_socket} = module.handle_event(event, payload, socket)
    notify_if_changed(new_socket, state)
  end

  defp do_handle_info(
         {:DOWN, monitor, :process, screen_pid, _reason},
         %{screen_monitor: monitor, screen_pid: screen_pid} = state
       ) do
    {:stop, :shutdown, state}
  end

  # Preserve graceful termination for callers that deliberately link a
  # component process despite ComponentServer.start/1 itself being unlinked.
  defp do_handle_info({:EXIT, _from, reason}, state) do
    {:stop, reason, state}
  end

  defp do_handle_info(message, %{module: module, socket: socket} = state) do
    {:noreply, new_socket} = module.handle_info(message, socket)
    notify_if_changed(new_socket, state)
  end

  # The screen repaints on `{:component_changed, ...}` and commits the whole
  # native tree, so it is sent only when the props the native view would get
  # differ from the ones the screen last fetched. A native view emits an event
  # per key press or knob move, and most of them change nothing the view draws;
  # telling the screen anyway cost a full BEAM render plus a native commit and
  # recomposition per event. A change made while an earlier notice is still
  # unanswered is not missed: answering it fetches the props as they are then.
  #
  # Untouched assigns skip the comparison render: `render/1` is a function of
  # assigns. A render that reads anything else picks it up on the next screen
  # paint, not on a callback that changed no assign.
  defp notify_if_changed(new_socket, %{socket: socket} = state) do
    if new_socket.assigns !== socket.assigns and
         state.module.render(new_socket.assigns) !== Map.get(state, :rendered) do
      send(state.screen_pid, {:component_changed, state.id, state.module})
    end

    {:noreply, %{state | socket: new_socket}}
  end

  # The native contract is binaries (see mob_send_component_event on both
  # platforms). This stays TEMPORARILY so a hot-deployed BEAM doesn't crash
  # against an older native shell that still emits charlists — MOB-98.
  #
  # IO.iodata_to_binary/1, not List.to_string/1: the legacy charlist came
  # from ObjC's enif_make_string(env, cstr, ERL_NIF_LATIN1), which maps
  # codepoint N to byte N — the same as raw-byte iodata, NOT Unicode
  # codepoints. List.to_string/1 would UTF-8-encode any byte > 127 into two
  # bytes, corrupting non-ASCII legacy payloads instead of reproducing them.
  #
  # Never raises: this is the component-event boundary from native code, and
  # a malformed shape here (however unlikely) must not crash the component
  # process over a value it never asked for.
  @doc false
  @spec to_binary(term()) :: binary()
  def to_binary(value) when is_binary(value), do: value

  def to_binary(value) when is_list(value) do
    IO.iodata_to_binary(value)
  rescue
    ArgumentError -> log_unexpected_shape(value)
  end

  def to_binary(other), do: log_unexpected_shape(other)

  defp log_unexpected_shape(value) do
    Logger.warning(
      "[mob_component_server] expected a binary or charlist event/payload, got: #{inspect(value)}"
    )

    ""
  end

  # payload_json arrives as a binary (fixed native contract) or, from an
  # older native shell, a charlist — same compat window as to_binary/1
  # above. :json.decode/1 raises on genuinely malformed input rather than
  # returning an error tuple; both that and a validly-decoded non-map value
  # (e.g. a bare `"5"` or `"null"`) fall back to %{} rather than crashing
  # the component process over a bad event payload.
  @doc false
  @spec decode_payload(binary() | charlist()) :: map()
  def decode_payload(json) do
    case :json.decode(to_binary(json)) do
      map when is_map(map) -> map
      _ -> %{}
    end
  rescue
    ErlangError -> %{}
  end

  defp do_terminate(reason, %{
         module: module,
         socket: socket,
         screen_pid: screen_pid,
         id: id,
         handle: handle,
         nif: nif
       }) do
    Mob.ComponentRegistry.deregister(screen_pid, id, module, self())
    if handle >= 0, do: nif.deregister_component(handle)
    # MOB-610. An alert the component showed closes with it. First, so a
    # raising terminate/2 can't leave it up.
    Mob.Alert.__close_all__(socket, nif)
    module.terminate(reason, socket)
  end
end
