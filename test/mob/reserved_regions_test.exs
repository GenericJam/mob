defmodule Mob.ReservedRegionsTest do
  use ExUnit.Case, async: false

  # MOB-202. Every screen socket carries the window's reserved regions — the
  # fold (a division) and the cameras and status bar drawn over the display
  # (occlusions) — as `assigns.reserved_regions`, read from the platform at
  # mount and kept current by `{:mob_reserved_regions, regions}`, which iOS
  # sends to the window's router whenever they change. Screens hear about a
  # change as `handle_info({:mob_reserved_regions_changed, regions}, socket)`.
  # The shape is decision 3 of decisions/2026-10-01-fold-aware-layouts.md.

  @insets %{top: 0.0, right: 0.0, bottom: 0.0, left: 0.0}
  @fold_margins %{top: 0.0, right: 20.0, bottom: 0.0, left: 20.0}

  # iPhone Duo, open in orientation A, as the simulator reports it: the fold
  # inactive, the inner camera inactive, the vertical status bar active.
  @open [
    %{kind: :occlusion, frame: {867.0, 0.0, 84.0, 124.0}, margins: @insets, active: true},
    %{kind: :division, frame: {455.5, 0.0, 40.0, 669.0}, margins: @fold_margins, active: false},
    %{kind: :occlusion, frame: {446.5, 8.0, 58.0, 37.0}, margins: @insets, active: false}
  ]

  # The same, half-open: only the fold's `active` differs.
  @half_open Enum.map(@open, fn
               %{kind: :division} = fold -> %{fold | active: true}
               other -> other
             end)

  defmodule Screen do
    @moduledoc false
    use Mob.Screen

    def mount(params, _s, socket) do
      {:ok, Mob.Socket.assign(socket, label: Map.get(params, :label, "root"), seen: [])}
    end

    # Records what the screen was told, and what its socket held when it was:
    # the assign must already be the new value when the callback runs.
    def handle_info({:mob_reserved_regions_changed, new}, socket) do
      {:noreply,
       Mob.Socket.assign(
         socket,
         :seen,
         socket.assigns.seen ++ [{new, socket.assigns.reserved_regions}]
       )}
    end

    def handle_info({:push, label}, socket),
      do: {:noreply, Mob.Socket.push_screen(socket, __MODULE__, %{label: label})}

    def handle_info(_other, socket), do: {:noreply, socket}

    def render(assigns) do
      folded = Enum.any?(assigns.reserved_regions, &(&1.kind == :division and &1.active))
      %{type: :text, props: %{text: "#{assigns.label} folded=#{folded}"}, children: []}
    end
  end

  # Overrides handle_info/2 without a catch-all, so it has no clause for the
  # reserved-regions message.
  defmodule NoClauseScreen do
    @moduledoc false
    use Mob.Screen

    def mount(_p, _s, socket), do: {:ok, Mob.Socket.assign(socket, :ticks, 0)}

    def handle_info(:tick, socket),
      do: {:noreply, Mob.Socket.assign(socket, :ticks, socket.assigns.ticks + 1)}

    def render(_assigns), do: %{type: :text, props: %{text: "x"}, children: []}
  end

  # Its clause matches, then fails inside: a real crash, not a missing clause.
  defmodule BrokenClauseScreen do
    @moduledoc false
    use Mob.Screen

    def mount(_p, _s, socket), do: {:ok, socket}

    def handle_info({:mob_reserved_regions_changed, [_one]}, socket), do: {:noreply, socket}

    def handle_info({:mob_reserved_regions_changed, regions}, socket),
      do: {:noreply, Mob.Socket.assign(socket, :count, only_one(regions))}

    def handle_info(_other, socket), do: {:noreply, socket}

    defp only_one([_]), do: 1

    def render(_assigns), do: %{type: :text, props: %{text: "x"}, children: []}
  end

  defmodule Nif do
    @moduledoc false
    use Agent

    # `answers` maps a scene (nil for the default window) to what
    # reserved_regions answers for it.
    def start(answers, platform \\ :ios),
      do: Agent.start_link(fn -> {answers, platform} end, name: __MODULE__)

    def reserved_regions, do: answer(nil)
    def reserved_regions(scene), do: answer(scene)

    defp answer(scene),
      do: Agent.get(__MODULE__, fn {answers, _} -> Map.fetch!(answers, scene) end)

    def platform, do: Agent.get(__MODULE__, fn {_, platform} -> platform end)
    def size_class, do: {:regular, :regular}
    def size_class(_scene), do: {:regular, :regular}
    def safe_area, do: {0.0, 84.0, 34.0, 0.0}
    def safe_area(_scene), do: {0.0, 84.0, 34.0, 0.0}
    def take_launch_notification, do: :none
    def take_launch_link, do: :none
    def unquote(:"$handle_undefined_function")(_f, _a), do: :ok
  end

  setup do
    Mob.Test.ProcessHelpers.stop_if_running(Nif)
    :ok
  end

  defp start_root(module \\ Screen) do
    {:ok, pid} = Mob.Router.start_root(module, %{}, nif: Nif)
    on_exit(fn -> Mob.Test.ProcessHelpers.stop_root(pid) end)
    pid
  end

  # `get_screen_pid/1` is a call to the router, so the router has handled (and
  # forwarded) everything sent to it before; syncing with the screen then
  # queues behind what was forwarded.
  defp settle(pid) do
    pid |> Mob.Router.get_screen_pid() |> :sys.get_state()
    Mob.Router.get_socket(pid)
  end

  describe "at mount" do
    test "the socket holds the platform's regions, divisions first" do
      {:ok, _} = Nif.start(%{nil => @open})
      pid = start_root()

      regions = settle(pid).assigns.reserved_regions

      assert Enum.map(regions, &{&1.kind, &1.frame}) == [
               {:division, {455.5, 0.0, 40.0, 669.0}},
               {:occlusion, {867.0, 0.0, 84.0, 124.0}},
               {:occlusion, {446.5, 8.0, 58.0, 37.0}}
             ]

      assert Enum.all?(regions, &(&1 in @open))
    end

    test "they are kept apart from the safe area" do
      {:ok, _} = Nif.start(%{nil => @open})
      socket = start_root() |> settle()

      assert socket.assigns.safe_area == %{top: 0.0, right: 84.0, bottom: 34.0, left: 0.0}
      assert socket.assigns.reserved_regions == Mob.ReservedRegions.sort(@open)
    end

    test "before the window has laid out, the socket holds [] rather than no key" do
      {:ok, _} = Nif.start(%{nil => :no_window})
      pid = start_root()

      assert settle(pid).assigns.reserved_regions == []
    end

    test "a native library without reserved_regions/0 degrades to []" do
      # What a hot-pushed mob meets on an app whose native layer predates
      # reserved_regions/0: on the host, :mob_nif's library is not loaded.
      defmodule OldNif do
        @moduledoc false
        def safe_area, do: {0.0, 0.0, 0.0, 0.0}
      end

      assert Mob.ReservedRegions.read(OldNif) == []
      assert Mob.ReservedRegions.read(:mob_nif) == []
    end

    test "a malformed answer is not trusted" do
      {:ok, _} = Nif.start(%{nil => [{:division, {455.5, 0.0, 40.0, 669.0}}]})
      pid = start_root()

      assert settle(pid).assigns.reserved_regions == []
    end
  end

  describe "a change reported by native" do
    test "updates the assign, then tells the screen with the assign already set" do
      {:ok, _} = Nif.start(%{nil => @open})
      pid = start_root()

      send(pid, {:mob_reserved_regions, @half_open})
      socket = settle(pid)

      expected = Mob.ReservedRegions.sort(@half_open)
      assert socket.assigns.reserved_regions == expected
      assert socket.assigns.seen == [{expected, expected}]
    end

    test "corrects a screen that mounted before the window laid out" do
      {:ok, _} = Nif.start(%{nil => :no_window})
      pid = start_root()

      send(pid, {:mob_reserved_regions, @open})

      assert settle(pid).assigns.reserved_regions == Mob.ReservedRegions.sort(@open)
    end

    test "repaints the screen with the new value" do
      {:ok, _} = Nif.start(%{nil => @open})
      pid = start_root()

      send(pid, {:mob_reserved_regions, @half_open})
      settle(pid)

      assert Mob.Screen.Server.tree(Mob.Router.get_screen_pid(pid)).props.text ==
               "root folded=true"
    end

    test "regions the screen already holds are not delivered again, in any order" do
      {:ok, _} = Nif.start(%{nil => @open})
      pid = start_root()

      send(pid, {:mob_reserved_regions, Enum.reverse(@open)})
      send(pid, {:mob_reserved_regions, @half_open})
      send(pid, {:mob_reserved_regions, @half_open})

      assert [{_, _}] = settle(pid).assigns.seen
    end

    test "closing the device clears them" do
      {:ok, _} = Nif.start(%{nil => @half_open})
      pid = start_root()

      send(pid, {:mob_reserved_regions, []})

      assert settle(pid).assigns.reserved_regions == []
    end

    test "reaches screens below the top of the stack, not only the visible one" do
      {:ok, _} = Nif.start(%{nil => @open})
      pid = start_root()

      send(pid, {:push, "second"})
      assert settle(pid).assigns.label == "second"

      send(pid, {:mob_reserved_regions, @half_open})
      settle(pid)

      [{Screen, below}] = Mob.Router.get_nav_history(pid)
      assert below.assigns.label == "root"
      assert below.assigns.reserved_regions == Mob.ReservedRegions.sort(@half_open)
    end

    test "a malformed report is dropped and the screen keeps what it had" do
      {:ok, _} = Nif.start(%{nil => @open})
      pid = start_root()
      screen = Mob.Router.get_screen_pid(pid)

      ExUnit.CaptureLog.capture_log(fn ->
        send(pid, {:mob_reserved_regions, [%{kind: :hinge}]})
        # Well-formed regions with an improper tail crashed the screen until
        # MOB-639's property found it.
        send(pid, {:mob_reserved_regions, [hd(@half_open) | false]})
        socket = settle(pid)
        assert socket.assigns.reserved_regions == Mob.ReservedRegions.sort(@open)
      end)

      assert Mob.Router.get_screen_pid(pid) == screen
    end

    test "a screen with no clause for the message keeps running with the new value" do
      {:ok, _} = Nif.start(%{nil => @open})
      pid = start_root(NoClauseScreen)
      screen = Mob.Router.get_screen_pid(pid)

      send(pid, {:mob_reserved_regions, @half_open})
      send(pid, :tick)
      socket = settle(pid)

      assert Mob.Router.get_screen_pid(pid) == screen, "the screen was restarted"
      assert socket.assigns.reserved_regions == Mob.ReservedRegions.sort(@half_open)
      assert socket.assigns.ticks == 1, "the screen lost its state"
    end

    test "a crash inside a matching clause is still a crash" do
      {:ok, _} = Nif.start(%{nil => @open})
      pid = start_root(BrokenClauseScreen)
      screen = Mob.Router.get_screen_pid(pid)
      ref = Process.monitor(screen)

      ExUnit.CaptureLog.capture_log(fn ->
        send(pid, {:mob_reserved_regions, @half_open})
        assert_receive {:DOWN, ^ref, :process, ^screen, _reason}, 1_000
      end)
    end
  end

  test "a router moved to another window scene re-reads that window's regions" do
    {:ok, _} = Nif.start(%{nil => [], "scene-2" => @half_open})
    pid = start_root()
    assert settle(pid).assigns.reserved_regions == []

    send(pid, {:mob_scene_bind, "scene-2"})

    assert settle(pid).assigns.reserved_regions == Mob.ReservedRegions.sort(@half_open)
  end

  describe "Android (MOB-635)" do
    @zig Path.expand("../../android/jni/mob_nif.zig", __DIR__)

    # What the Pixel 9 Pro Fold emulator reports, half open and held so the
    # fold is vertical: a FoldingFeature zero pixels wide, in dp, widened to
    # 20 dp of margin either side (MOB-636), the shape of Duo's fold.
    @android_fold %{
      kind: :division,
      frame: {405.84615384615387, 0.0, 40.0, 882.8717948717949},
      margins: @fold_margins,
      active: true
    }

    # android/jni/fold_mapping.zig's `zig test` blocks pin the mapping from a
    # FoldingFeature to a division; these pin the NIF's wiring around it.
    test "the NIF answers the window's folds, and a change is sent to the router" do
      source = File.read!(@zig)

      reader =
        Mob.Test.NativeSource.region(source, "export fn nif_reserved_regions(", "/// hinge/0")

      assert reader =~ "const regions = foldRegionsLocked(&buf);"
      assert reader =~ "return regionsTerm(env, regions);"

      notify =
        Mob.Test.NativeSource.region(
          source,
          "pub export fn mob_notify_window_layout(",
          "/// A hinge-angle sensor event"
        )

      assert notify =~ "const changed = !sameRegions(old_regions, new_regions);"
      assert notify =~ "if (changed) sendRegionsToRouter(new_regions);"
      # The old entry point passes window size 0 (unknown: clipped only at the
      # top and left edges); the sized one clips each region to the window
      # (MOB-636).
      assert notify =~
               "mob_notify_window_layout_sized(folds, int_count, density, fills_display, 0, 0);"

      assert notify =~ "g_window_w = window_w;"
      assert source =~ "fold_mapping.region(fold, g_fold_density, g_window_w, g_window_h)"

      # The renderer's band (MOB-636) is the same region screens get.
      active =
        Mob.Test.NativeSource.region(
          source,
          "pub export fn mob_active_division(",
          "/// reserved_regions/0"
        )

      assert active =~ "fold_mapping.activeDivision(foldRegionsLocked(&buf))"
      assert active =~ "out.* = .{ d.x, d.y, d.w, d.h };"

      term = Mob.Test.NativeSource.region(source, "fn regionsTerm(", "fn sendRegionsToRouter(")
      assert term =~ "erts.enif_make_double(env, r.margins.left)"
      assert term =~ ~s|erts.atom(env, "division")|

      for key <- ~w(kind frame margins active top right bottom left) do
        assert term =~ ~s|erts.atom(env, "#{key}")|
      end

      assert source =~
               ~s|erts.makeTuple(env, .{ erts.atom(env, "mob_reserved_regions"), regionsTerm(env, regions) })|

      assert source =~
               ~s(.{ .name = "reserved_regions", .arity = 0, .fptr = nif_reserved_regions, .flags = 0 },)
    end

    test "an Android fold, a band of margin either side of the line, reaches the screen" do
      {:ok, _} = Nif.start(%{nil => []})
      pid = start_root()
      settle(pid)

      send(pid, {:mob_reserved_regions, [@android_fold]})

      socket = settle(pid)
      assert socket.assigns.reserved_regions == [@android_fold]
      assert socket.assigns.seen == [{[@android_fold], [@android_fold]}]
    end
  end

  test "valid?/1 accepts the documented shape and nothing looser" do
    assert Mob.ReservedRegions.valid?(@open)
    assert Mob.ReservedRegions.valid?([])

    refute Mob.ReservedRegions.valid?([%{kind: :division, frame: {0, 0, 1, 1}, active: true}])
    refute Mob.ReservedRegions.valid?([%{hd(@open) | kind: :hinge}])
    refute Mob.ReservedRegions.valid?([%{hd(@open) | active: nil}])
    refute Mob.ReservedRegions.valid?([%{hd(@open) | margins: %{top: 0.0}}])
    refute Mob.ReservedRegions.valid?(:no_window)
  end

  # ── Restore from a persisted dump ─────────────────────────────────────────

  defmodule Repo do
    use Ecto.Repo, otp_app: :mob_reserved_regions_test, adapter: Ecto.Adapters.SQLite3
  end

  @create_table """
  CREATE TABLE IF NOT EXISTS mob_screen_states (
    key      TEXT    PRIMARY KEY NOT NULL,
    vsn      INTEGER NOT NULL DEFAULT 0,
    data     BLOB    NOT NULL,
    updated_at INTEGER NOT NULL
  )
  """

  # Persisted with the default dump_state/1, which dumps every assign,
  # reserved regions included.
  defmodule Persisted do
    @moduledoc false
    use Mob.Screen, vsn: 1

    def mount(_p, _s, socket), do: {:ok, socket}
    def handle_info(_other, socket), do: {:noreply, socket}
    def render(_assigns), do: %{type: :text, props: %{text: "x"}, children: []}
  end

  test "a persisted screen relaunched on a closed device holds no fold" do
    db = System.tmp_dir!() <> "/mob_reserved_regions_#{System.unique_integer([:positive])}.db"
    Application.put_env(:mob_reserved_regions_test, Repo, database: db, pool_size: 1)
    Application.put_env(:mob, :repo, Repo)
    start_supervised!(Repo)
    Repo.query!(@create_table, [])

    on_exit(fn ->
      Application.delete_env(:mob, :repo)
      Application.delete_env(:mob_reserved_regions_test, Repo)
      File.rm(db)
    end)

    assert run_with(@half_open, & &1.assigns.reserved_regions) ==
             Mob.ReservedRegions.sort(@half_open)

    assert run_with([], & &1.assigns.reserved_regions) == []
  end

  # Run Persisted with the NIF answering `regions`, hand its settled socket to
  # `fun`, then stop it and wait for its terminate/2 dump.
  defp run_with(regions, fun) do
    Mob.Test.ProcessHelpers.stop_if_running(Nif)
    {:ok, _} = Nif.start(%{nil => regions})
    {:ok, pid} = Mob.Router.start_root(Persisted, %{}, nif: Nif)
    result = fun.(settle(pid))

    screen = Mob.Router.get_screen_pid(pid)
    ref = Process.monitor(screen)
    Mob.Test.ProcessHelpers.stop_root(pid)
    assert_receive {:DOWN, ^ref, :process, ^screen, _}, 2_000
    result
  end
end
