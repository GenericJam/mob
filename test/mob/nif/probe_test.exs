defmodule Mob.Nif.ProbeTest do
  # The probe status is a node-wide `:persistent_term`, so each scenario runs
  # in a fresh BEAM where `mob_nif` has never been loaded.
  use ExUnit.Case, async: false

  # MOB-583: Mob.Device and Mob.DNS called :mob_nif on every call, so each
  # one re-ran the failing on_load and logged its warning.
  test "Device, DNS and Theme calls on the host attempt the NIF load once" do
    script = ~S'''
    Application.ensure_all_started(:ex_unit)
    import ExUnit.CaptureLog

    # on_load failures are logged by the process that ran on_load, possibly
    # after the call returned, so count reports as they arrive.
    defmodule OnLoadSpy do
      def log(%{msg: msg}, %{config: %{to: pid}}) do
        if inspect(msg) =~ "on_load function for module", do: send(pid, :on_load_failed)
      end
    end

    :ok = :logger.add_handler(:on_load_spy, OnLoadSpy, %{config: %{to: self()}})
    :persistent_term.erase({Mob.Nif.Probe, :status})

    raises_undef = fn call ->
      try do
        call.()
        raise "expected UndefinedFunctionError"
      rescue
        UndefinedFunctionError -> :ok
      end
    end

    capture_log(fn ->
      for _ <- 1..3 do
        :ok = raises_undef.(&Mob.Device.battery_level/0)
        :ok = raises_undef.(&Mob.Device.model/0)
        :ok = raises_undef.(fn -> Mob.Device.open_url("https://example.com/") end)
        {:error, :nif_not_loaded} = Mob.DNS.resolve("api.example.com")
        %{"a.example.com" => {:error, :nif_not_loaded}} = Mob.DNS.preresolve(["a.example.com"])
        :light = Mob.Theme.color_scheme()
      end

      :ok = receive do: (:on_load_failed -> :ok), after: (5_000 -> :never_logged)
      :ok = receive do: (:on_load_failed -> :logged_twice), after: (500 -> :ok)
    end)

    :unavailable = :persistent_term.get({Mob.Nif.Probe, :status})
    IO.puts("single_load_ok")
    '''

    assert_isolated_success(script, "single_load_ok")
  end

  test "a loaded NIF's own errors reach Device callers and don't stick" do
    script = ~S'''
    Code.compile_string("""
    defmodule :mob_nif do
      def device_model, do: :persistent_term.get(:mob583_model) || raise(ArgumentError, "bad")
    end
    """)

    :persistent_term.erase({Mob.Nif.Probe, :status})
    :persistent_term.put(:mob583_model, nil)

    :ok =
      try do
        Mob.Device.model()
      rescue
        ArgumentError -> :ok
      end

    :persistent_term.put(:mob583_model, ~c"Pixel 8")
    "Pixel 8" = Mob.Device.model()
    :available = :persistent_term.get({Mob.Nif.Probe, :status})
    IO.puts("passthrough_ok")
    '''

    assert_isolated_success(script, "passthrough_ok")
  end

  defp assert_isolated_success(script, marker) do
    {output, status} =
      System.cmd("mix", ["run", "--no-compile", "--no-start", "-e", script],
        env: [{"MIX_ENV", "test"}],
        stderr_to_stdout: true
      )

    assert status == 0, output
    assert output =~ marker
  end
end
