defmodule Mob.HingeTest do
  use ExUnit.Case, async: false

  # MOB-243. A screen that subscribes (Mob.Hinge.subscribe/2) is registered
  # with native for its window's hinge, native sends it
  # {:mob_hinge, status, radians} through the subscription's throttle, and the
  # screen gets {:mob_hinge_change, %{status:, angle: degrees}}. Nothing reaches
  # a screen that didn't subscribe, and nothing is sent on a device without a
  # hinge. Decision 5 of decisions/2026-10-01-fold-aware-layouts.md as amended
  # for MOB-243.

  # The Duo simulator's half-open reading.
  @half_open_rad 2.245

  defmodule Screen do
    @moduledoc false
    use Mob.Screen

    def mount(params, _s, socket) do
      socket = Mob.Socket.assign(socket, seen: [])

      socket =
        case Map.get(params, :subscribe) do
          nil -> socket
          opts -> Mob.Hinge.subscribe(socket, opts)
        end

      {:ok, socket}
    end

    def handle_info({:mob_hinge_change, hinge}, socket),
      do: {:noreply, Mob.Socket.assign(socket, :seen, socket.assigns.seen ++ [hinge])}

    def handle_info(:unsubscribe, socket), do: {:noreply, Mob.Hinge.unsubscribe(socket)}

    def handle_info({:subscribe, opts}, socket),
      do: {:noreply, Mob.Hinge.subscribe(socket, opts)}

    def handle_info(_other, socket), do: {:noreply, socket}

    def render(assigns) do
      %{type: :text, props: %{text: "#{length(assigns.seen)} readings"}, children: []}
    end
  end

  # Records every hinge call native would get, with the calling process: the
  # subscription belongs to whoever calls hinge_subscribe/2.
  defmodule Nif do
    @moduledoc false
    use Agent

    def start(hinge \\ nil, platform \\ :ios),
      do:
        Agent.start_link(fn -> %{hinge: hinge, platform: platform, calls: []} end,
          name: __MODULE__
        )

    def calls, do: Agent.get(__MODULE__, &Enum.reverse(&1.calls))

    # A screen stopping after its test (on_exit) can find the agent gone.
    defp record(call) do
      caller = self()
      Agent.update(__MODULE__, &%{&1 | calls: [{caller, call} | &1.calls]})
    catch
      :exit, _gone -> :ok
    end

    def hinge_subscribe(scene, throttle_ms) do
      record({:subscribe, scene, throttle_ms})
      :ok
    end

    def hinge_unsubscribe do
      record(:unsubscribe)
      :ok
    end

    def hinge, do: Agent.get(__MODULE__, & &1.hinge)
    def hinge(scene), do: Agent.get(__MODULE__, &Map.get(&1.hinge || %{}, scene))

    def platform, do: Agent.get(__MODULE__, & &1.platform)
    def size_class, do: {:regular, :regular}
    def size_class(_scene), do: {:regular, :regular}
    def safe_area, do: {0.0, 84.0, 34.0, 0.0}
    def safe_area(_scene), do: {0.0, 84.0, 34.0, 0.0}
    def reserved_regions, do: []
    def reserved_regions(_scene), do: []
    def take_launch_notification, do: :none
    def take_launch_link, do: :none
    def unquote(:"$handle_undefined_function")(_f, _a), do: :ok
  end

  setup do
    Mob.Test.ProcessHelpers.stop_if_running(Nif)
    :ok
  end

  defp start_root(params) do
    {:ok, pid} = Mob.Router.start_root(Screen, params, nif: Nif)
    on_exit(fn -> Mob.Test.ProcessHelpers.stop_root(pid) end)
    pid
  end

  defp screen_state(pid), do: pid |> Mob.Router.get_screen_pid() |> :sys.get_state()

  defp seen(pid), do: screen_state(pid).socket.assigns.seen

  describe "subscribing" do
    test "registers the screen's own process with native, at 60 Hz by default" do
      {:ok, _} = Nif.start()
      pid = start_root(%{subscribe: []})
      screen = Mob.Router.get_screen_pid(pid)
      screen_state(pid)

      assert Nif.calls() == [{screen, {:subscribe, nil, 16}}]
    end

    test "passes a slower throttle through" do
      {:ok, _} = Nif.start()
      pid = start_root(%{subscribe: [throttle: 100]})
      screen_state(pid)

      assert [{_, {:subscribe, nil, 100}}] = Nif.calls()
    end

    test "a screen that doesn't subscribe never registers" do
      {:ok, _} = Nif.start()
      pid = start_root(%{})
      screen_state(pid)

      assert Nif.calls() == []
    end

    test "re-subscribing with the same options registers once" do
      {:ok, _} = Nif.start()
      pid = start_root(%{subscribe: []})
      send(Mob.Router.get_screen_pid(pid), {:subscribe, []})
      screen_state(pid)

      assert [{_, {:subscribe, nil, 16}}] = Nif.calls()
    end

    test "a throttle faster than 60 Hz or slower than a minute, or an unknown option, is refused" do
      socket = Mob.Socket.new(Screen)

      assert_raise ArgumentError, ~r/from 16 to 60000/, fn ->
        Mob.Hinge.subscribe(socket, throttle: 8)
      end

      assert_raise ArgumentError, ~r/from 16 to 60000/, fn ->
        Mob.Hinge.subscribe(socket, throttle: 16.0)
      end

      # Over the NIF's int it would crash the screen after its callback.
      assert_raise ArgumentError, ~r/from 16 to 60000/, fn ->
        Mob.Hinge.subscribe(socket, throttle: 2_147_483_648)
      end

      assert_raise ArgumentError, fn -> Mob.Hinge.subscribe(socket, rate: 60) end
    end

    test "unsubscribing tells native, and a stopping screen unsubscribes" do
      {:ok, _} = Nif.start()
      pid = start_root(%{subscribe: []})
      screen = Mob.Router.get_screen_pid(pid)

      send(screen, :unsubscribe)
      screen_state(pid)
      assert Nif.calls() == [{screen, {:subscribe, nil, 16}}, {screen, :unsubscribe}]

      send(screen, {:subscribe, []})
      screen_state(pid)
      ref = Process.monitor(screen)
      Mob.Test.ProcessHelpers.stop_root(pid)
      assert_receive {:DOWN, ^ref, :process, ^screen, _}, 2_000

      assert List.last(Nif.calls()) == {screen, :unsubscribe}
    end

    test "a router moved to another window scene re-subscribes to that window" do
      {:ok, _} = Nif.start()
      pid = start_root(%{subscribe: []})

      send(pid, {:mob_scene_bind, "scene-2"})
      Mob.Router.get_socket(pid)
      screen_state(pid)

      assert [{_, {:subscribe, nil, 16}}, {_, {:subscribe, "scene-2", 16}}] = Nif.calls()
    end
  end

  describe "a reading from native" do
    test "reaches a subscribed screen as status and degrees" do
      {:ok, _} = Nif.start()
      pid = start_root(%{subscribe: []})
      screen = Mob.Router.get_screen_pid(pid)

      send(screen, {:mob_hinge, :closed, 0.0})
      send(screen, {:mob_hinge, :partially_open, @half_open_rad})
      send(screen, {:mob_hinge, :fully_open, :math.pi()})

      assert [
               %{status: :closed, angle: closed},
               %{status: :partially_open, angle: half},
               %{status: :fully_open, angle: open}
             ] = seen(pid)

      assert closed === 0.0
      assert_in_delta half, 128.63, 0.01
      assert open == 180.0
    end

    test "repaints the screen" do
      {:ok, _} = Nif.start()
      pid = start_root(%{subscribe: []})
      screen = Mob.Router.get_screen_pid(pid)

      send(screen, {:mob_hinge, :partially_open, @half_open_rad})
      screen_state(pid)

      assert Mob.Screen.Server.tree(screen).props.text == "1 readings"
    end

    test "is dropped by a screen that never subscribed" do
      {:ok, _} = Nif.start()
      pid = start_root(%{})

      send(Mob.Router.get_screen_pid(pid), {:mob_hinge, :partially_open, @half_open_rad})

      assert seen(pid) == []
    end

    test "is dropped once the screen has unsubscribed, even if already on its way" do
      {:ok, _} = Nif.start()
      pid = start_root(%{subscribe: []})
      screen = Mob.Router.get_screen_pid(pid)

      send(screen, :unsubscribe)
      send(screen, {:mob_hinge, :partially_open, @half_open_rad})

      assert seen(pid) == []
    end

    test "a malformed reading is dropped and the screen keeps running" do
      {:ok, _} = Nif.start()
      pid = start_root(%{subscribe: []})
      screen = Mob.Router.get_screen_pid(pid)

      ExUnit.CaptureLog.capture_log(fn ->
        send(screen, {:mob_hinge, :unknown, 1.0})
        send(screen, {:mob_hinge, :closed, "0"})
        assert seen(pid) == []
      end)

      assert Mob.Router.get_screen_pid(pid) == screen
    end
  end

  describe "current/1" do
    test "is the reading in degrees" do
      {:ok, _} = Nif.start({:partially_open, @half_open_rad})

      assert %{status: :partially_open, angle: angle} = Mob.Hinge.read(Nif, nil)
      assert_in_delta angle, 128.63, 0.01
    end

    test "reads the socket's window" do
      {:ok, _} = Nif.start(%{"scene-2" => {:fully_open, :math.pi()}})

      assert Mob.Hinge.read(Nif, "scene-2") == %{status: :fully_open, angle: 180.0}
    end

    test "is nil without a hinge, and for anything native doesn't answer with a reading" do
      {:ok, _} = Nif.start(nil)
      assert Mob.Hinge.read(Nif, nil) == nil

      Agent.update(Nif, &%{&1 | hinge: {:unknown, 1.0}})
      assert Mob.Hinge.read(Nif, nil) == nil
    end

    test "a native library without the hinge NIFs has no hinge" do
      defmodule OldNif do
        @moduledoc false
      end

      assert Mob.Hinge.read(OldNif, nil) == nil
      assert Mob.Hinge.read(:mob_nif, nil) == nil
      assert Mob.Hinge.current() == nil
      assert Mob.Hinge.observe(OldNif, {nil, 16}) == :ok
      assert Mob.Hinge.observe(:mob_nif, nil) == :ok
    end

    test "a subscription native refuses is logged, not silent" do
      defmodule FullNif do
        @moduledoc false
        def hinge_subscribe(_scene, _throttle), do: {:error, :too_many_subscribers}
      end

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert Mob.Hinge.observe(FullNif, {nil, 16}) == :ok
        end)

      assert log =~ "[mob] hinge: this screen gets no hinge messages: :too_many_subscribers"
    end
  end

  describe "Android (MOB-635)" do
    @zig Path.expand("../../android/jni/mob_nif.zig", __DIR__)

    # android/jni/hinge_gate.zig (the throttle, iOS's mob_hinge_gate.h rule)
    # and fold_mapping.zig (the status and angle) have their own `zig test`
    # blocks; these pin that every reading goes through them, to subscribers
    # only.
    test "hinge/0 answers the window's reading, built by fold_mapping" do
      source = File.read!(@zig)

      reading = Mob.Test.NativeSource.region(source, "fn hingeReadingLocked(", "fn sameReading(")
      # After the activity stops, a reading waits for both the sensor and the
      # window layout to report again.
      assert reading =~ "if (!g_layout_fresh) return null;"

      assert reading =~
               "fold_mapping.reading(g_folds[0..g_fold_count], g_fills_display, g_hinge_degrees)"

      reader =
        Mob.Test.NativeSource.region(source, "export fn nif_hinge(", "/// hinge_subscribe(")

      assert reader =~ "const reading = hingeReadingLocked();"
      assert reader =~ ~s|const r = reading orelse return erts.atom(env, "nil");|
    end

    test "every reading goes through each subscriber's own throttle, to subscribers only" do
      source = File.read!(@zig)

      offer =
        Mob.Test.NativeSource.region(
          source,
          "fn offerHingeLocked(",
          "/// Offer the window's new reading to every subscriber"
        )

      assert offer =~ "const offer = sub.gate.offer(now, gateReading(r));"
      assert offer =~ "if (offer.superseded) event_drops.record(.hinge, .throttled);"
      assert offer =~ ".hold => armHingeFlushLocked(now + offer.wait_ns),"

      all =
        Mob.Test.NativeSource.region(source, "fn offerHingeToAllLocked(", "fn forgetHingeLocked(")

      assert all =~ "if (!sub.used) continue;"

      flush = Mob.Test.NativeSource.region(source, "fn flushHinge(", "fn regionsTerm(")
      assert flush =~ "switch (sub.gate.due(now))"
      assert flush =~ "setHingeTimerLocked(next);"

      deliver =
        Mob.Test.NativeSource.region(
          source,
          "fn deliverHinge(",
          "/// Make sure the trailing edge"
        )

      assert deliver =~ ~s|erts.atom(env, "mob_hinge")|

      subscribe =
        Mob.Test.NativeSource.region(
          source,
          "export fn nif_hinge_subscribe(",
          "fn freeHingeSlotLocked("
        )

      assert subscribe =~ "throttle_ms < hinge_gate.min_throttle_ms"
      assert subscribe =~ "forgetHingeLocked(pid);"
      assert subscribe =~ "hinge_gate.Gate.init(throttle_ms)"

      unsubscribe =
        Mob.Test.NativeSource.region(source, "export fn nif_hinge_unsubscribe(", "\n}\n")

      assert unsubscribe =~ "forgetHingeLocked(pid);"

      for entry <- [
            ~s(.{ .name = "hinge", .arity = 0, .fptr = nif_hinge, .flags = 0 },),
            ~s(.{ .name = "hinge_subscribe", .arity = 2, .fptr = nif_hinge_subscribe, .flags = 0 },),
            ~s(.{ .name = "hinge_unsubscribe", .arity = 0, .fptr = nif_hinge_unsubscribe, .flags = 0 },)
          ] do
        assert source =~ entry
      end
    end
  end

  # ── A screen started before a hot push of this field ──────────────────────

  defmodule Repo do
    use Ecto.Repo, otp_app: :mob_hinge_test, adapter: Ecto.Adapters.SQLite3
  end

  defmodule Persisted do
    @moduledoc false
    use Mob.Screen, vsn: 1

    def mount(_p, _s, socket), do: {:ok, Mob.Socket.assign(socket, :count, 41)}
    def handle_info(:bump, socket), do: {:noreply, Mob.Socket.assign(socket, :count, 42)}
    def handle_info(_other, socket), do: {:noreply, socket}
    def render(assigns), do: %{type: :text, props: %{text: "#{assigns.count}"}, children: []}
  end

  # A screen process that was running when a mob with the :hinge field was
  # hot-pushed holds a struct without the key. Every callback, its terminate
  # and its state dump must still work.
  test "a screen without the :hinge field survives a hot reload and still dumps its state" do
    db = System.tmp_dir!() <> "/mob_hinge_#{System.unique_integer([:positive])}.db"
    Application.put_env(:mob_hinge_test, Repo, database: db, pool_size: 1)
    Application.put_env(:mob, :repo, Repo)
    start_supervised!(Repo)

    Repo.query!(
      "CREATE TABLE IF NOT EXISTS mob_screen_states (key TEXT PRIMARY KEY NOT NULL, " <>
        "vsn INTEGER NOT NULL DEFAULT 0, data BLOB NOT NULL, updated_at INTEGER NOT NULL)",
      []
    )

    on_exit(fn ->
      Application.delete_env(:mob, :repo)
      Application.delete_env(:mob_hinge_test, Repo)
      File.rm(db)
    end)

    {:ok, _} = Nif.start()
    {:ok, pid} = Mob.Router.start_root(Persisted, %{}, nif: Nif)
    screen = Mob.Router.get_screen_pid(pid)

    :sys.replace_state(screen, &Map.delete(&1, :hinge))
    refute Map.has_key?(:sys.get_state(screen), :hinge)

    Mob.Screen.Server.hot_reload(screen)
    send(screen, :bump)
    assert :sys.get_state(screen).socket.assigns.count == 42
    assert Mob.Router.get_screen_pid(pid) == screen, "the screen crashed and was restarted"

    # Only terminate/2's dump can write the row now.
    Mob.ScreenState.delete(Persisted, Mob.Socket.new(Persisted))
    ref = Process.monitor(screen)
    Mob.Test.ProcessHelpers.stop_root(pid)
    assert_receive {:DOWN, ^ref, :process, ^screen, _}, 2_000

    assert {:ok, 1, %{count: 42}} = Mob.ScreenState.load(Persisted, Mob.Socket.new(Persisted))
  end

  test "valid?/1 accepts the message's shape and nothing looser" do
    assert Mob.Hinge.valid?(%{status: :closed, angle: 0.0})
    assert Mob.Hinge.valid?(%{status: :fully_open, angle: 180.0})

    refute Mob.Hinge.valid?(%{status: :closed, angle: 0})
    refute Mob.Hinge.valid?(%{status: :unknown, angle: 0.0})
    refute Mob.Hinge.valid?(%{status: :closed, angle: 0.0, radians: 0.0})
    refute Mob.Hinge.valid?(nil)
  end
end
