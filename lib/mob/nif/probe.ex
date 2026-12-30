defmodule Mob.Nif.Probe do
  @moduledoc """
  Gates calls into `:mob_nif` so a BEAM without the native library (host
  tests, IEx on a laptop) tries to load it once instead of on every call.

  Calling a function in a module that isn't loaded makes the code server load
  it, and `mob_nif`'s `on_load` then fails, logs a warning and purges the
  module again. Unguarded, every `Mob.Theme`, `Mob.Device` or `Mob.DNS` call
  on the host repeated that load and logged that warning. `call/2` remembers
  the outcome in a `:persistent_term` status shared by every caller:

    * `:unknown` — nothing has been tried yet; the next call probes.
    * `:available` — calls go straight to the NIF.
    * `:unavailable` — while `:mob_nif` is not loaded, calls skip it and
      return the caller's fallback without touching the code server. Once a
      later native code load makes the module visible, the next call probes
      again, so availability recovers.

  Probes are serialised through this locally registered process, so
  concurrent first calls share one load attempt. Not `:global.trans/3`: it
  backs off by sleeping under contention, which stalls concurrent first calls
  on render paths, and it releases on the node name captured at acquire time,
  so `Mob.Dist` starting distribution during a probe leaves the lock held for
  good and every later probe blocks (MOB-311). Started on first use and
  unlinked, like `Mob.DNS.Seeder`, because `mob` has no supervision tree of
  its own.
  """

  use GenServer

  @status {__MODULE__, :status}

  @typedoc """
  Why `call/2` did not return the NIF's answer: `:not_loaded` when the call
  was skipped because `:mob_nif` isn't loaded, or `{kind, reason, stacktrace}`
  when the call ran and raised, threw or exited.
  """
  @type failure :: :not_loaded | {:error | :throw | :exit, term(), Exception.stacktrace()}

  @doc """
  Runs `call` (which calls into `:mob_nif`) unless the NIF is known to be
  unavailable. When the call is skipped or fails, the NIF is marked
  unavailable and `on_unavailable` is given the `t:failure/0` and returns the
  result instead (a fallback value, or a re-raise).
  """
  @spec call((-> result), (failure() -> result)) :: result when result: term()
  def call(call, on_unavailable) do
    case :persistent_term.get(@status, :unknown) do
      :available -> invoke(call, on_unavailable, false)
      :unavailable -> recover(call, on_unavailable)
      :unknown -> probe(call, on_unavailable)
    end
  end

  defp invoke(call, on_unavailable, mark_available?) do
    result = call.()
    if mark_available?, do: :persistent_term.put(@status, :available)
    result
  catch
    kind, reason -> unavailable(on_unavailable, {kind, reason, __STACKTRACE__})
  end

  defp unavailable(on_unavailable, failure) do
    :persistent_term.put(@status, :unavailable)
    on_unavailable.(failure)
  end

  defp recover(call, on_unavailable) do
    if :code.is_loaded(:mob_nif) == false,
      do: on_unavailable.(:not_loaded),
      else: probe(call, on_unavailable)
  end

  # The probe body runs in this process and returns how to finish, so the
  # caller's `on_unavailable` (which may re-raise) runs in the caller.
  defp probe(call, on_unavailable) do
    outcome =
      run(fn ->
        case :persistent_term.get(@status, :unknown) do
          :available -> {:call, call}
          :unavailable -> recover_without_lock(call)
          :unknown -> attempt(call)
        end
      end)

    case outcome do
      {:ok, result} -> result
      {:call, call} -> invoke(call, on_unavailable, false)
      {:failed, failure} -> on_unavailable.(failure)
    end
  end

  defp recover_without_lock(call) do
    if :code.is_loaded(:mob_nif) == false, do: {:failed, :not_loaded}, else: attempt(call)
  end

  defp attempt(call) do
    result = call.()
    :persistent_term.put(@status, :available)
    {:ok, result}
  catch
    kind, reason ->
      :persistent_term.put(@status, :unavailable)
      {:failed, {kind, reason, __STACKTRACE__}}
  end

  # A caller that dies while queued holds nothing. Every probe body catches
  # everything, so it cannot take this process down. `:noproc` means `start/0`
  # handed back a process that died before the call reached it; one retry
  # against a fresh one (a probe re-checks the status it acts on).
  defp run(probe, retries \\ 1) do
    {:ok, pid} = start()
    GenServer.call(pid, {:run, probe}, :infinity)
  catch
    :exit, {:noproc, _} when retries > 0 -> run(probe, retries - 1)
  end

  @doc false
  @spec start() :: {:ok, pid()}
  def start do
    case GenServer.start(__MODULE__, [], name: __MODULE__) do
      {:ok, pid} -> {:ok, pid}
      {:error, {:already_started, pid}} -> {:ok, pid}
    end
  end

  @impl GenServer
  def init(_opts), do: {:ok, %{}}

  @impl GenServer
  def handle_call({:run, probe}, _from, state), do: {:reply, probe.(), state}
end
