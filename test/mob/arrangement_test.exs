defmodule Mob.ArrangementTest do
  # MOB-203: `<Arrangement>`, two views (primary, then secondary) that adapt to
  # the window and the fold. The renderer's checks and encoding are in
  # Mob.RendererTest; native placement only a device run (and
  # test/native/arrangement_layout_test.swift for the fallback) can verify.
  use Mob.ScreenCase, async: false

  import Mob.Sigil

  # A list/detail screen: the list is the primary view, the detail the
  # secondary, and each has a button.
  defmodule ListDetailScreen do
    use Mob.Screen

    def mount(_params, _session, socket),
      do: {:ok, Mob.Socket.assign(socket, selected: nil, saved: 0)}

    def render(assigns) do
      ~MOB"""
      <Arrangement style={:split}>
        <Column id="list">
          <Button text="Second" on_tap={{self(), {:pick, 2}}} />
        </Column>
        <Column id="detail">
          <Text text={"Item #{inspect(assigns.selected)}"} />
          <Button text="Save" on_tap={{self(), :save}} />
        </Column>
      </Arrangement>
      """
    end

    def handle_info({:tap, {:pick, n}}, socket),
      do: {:noreply, Mob.Socket.assign(socket, :selected, n)}

    def handle_info({:tap, :save}, socket),
      do: {:noreply, Mob.Socket.assign(socket, :saved, socket.assigns.saved + 1)}
  end

  test "arrangement is a renderable type on both platforms" do
    assert :arrangement in renderable_types()
  end

  test "the sigil builds an arrangement node with its two views in order" do
    view = mount_screen(ListDetailScreen)
    tree = tree(view)

    assert %{type: :arrangement, props: %{style: :split}} = tree
    assert [%{props: %{id: "list"}}, %{props: %{id: "detail"}}] = tree.children
    assert_renderable(view)
  end

  test "Mob.UI.arrangement/3 builds the same node as the sigil" do
    primary = %{type: :text, props: %{text: "a"}, children: []}
    secondary = %{type: :text, props: %{text: "b"}, children: []}

    assert Mob.UI.arrangement(primary, secondary, style: "overlay", axes: "vertical") ==
             %{
               type: :arrangement,
               props: %{style: :overlay, axes: :vertical},
               children: [primary, secondary]
             }

    assert Mob.UI.arrangement(primary, secondary).props == %{style: :automatic}
  end

  test "Mob.UI.arrangement/3 rejects what the renderer rejects" do
    leaf = %{type: :spacer, props: %{}, children: []}

    assert_raise ArgumentError, ~r/axes: needs style: :split or :overlay/, fn ->
      Mob.UI.arrangement(leaf, leaf, axes: :horizontal)
    end

    assert_raise ArgumentError, ~r/style must be one of/, fn ->
      Mob.UI.arrangement(leaf, leaf, style: :side_by_side)
    end
  end

  describe "a tap in the secondary view, through the renderer and the screen process" do
    # Stands in for the native layer: keeps what register_tap/1 was given and
    # every committed tree, and replays a tap the way mob_send_tap does,
    # {:tap, tag} to the stored target.
    defmodule RecordingNif do
      def start, do: Agent.start(fn -> %{taps: [], roots: []} end, name: __MODULE__)

      def platform, do: :ios
      def safe_area, do: {0.0, 0.0, 0.0, 0.0}
      def take_launch_notification, do: :none
      def take_launch_link, do: :none
      def set_transition(_), do: :ok

      def clear_taps do
        Agent.update(__MODULE__, &%{&1 | taps: []})
        :ok
      end

      def register_tap(target) do
        Agent.get_and_update(__MODULE__, fn s ->
          {length(s.taps), %{s | taps: s.taps ++ [target]}}
        end)
      end

      def set_root(json) do
        Agent.update(__MODULE__, &%{&1 | roots: [json | &1.roots]})
        :ok
      end

      def last_root, do: __MODULE__ |> Agent.get(&hd(&1.roots)) |> :json.decode()

      def fire_tap(handle) do
        case Agent.get(__MODULE__, &Enum.at(&1.taps, handle)) do
          {pid, tag} -> send(pid, {:tap, tag})
          pid when is_pid(pid) -> send(pid, {:tap, :ok})
        end
      end
    end

    setup do
      for name <- [
            Mob.Nav.Registry,
            Mob.Sender,
            Mob.Listener,
            Mob.ComponentRegistry,
            RecordingNif
          ],
          pid = Process.whereis(name) do
        Mob.Test.ProcessHelpers.stop_pid(pid)
      end

      {:ok, components} = Mob.ComponentRegistry.start_link()
      {:ok, recording} = RecordingNif.start()
      {:ok, router} = Mob.Router.start_root(ListDetailScreen, %{}, nif: RecordingNif)

      on_exit(fn ->
        Mob.Test.ProcessHelpers.stop_all([router, components])

        for name <- [Mob.Sender, Mob.Listener], pid = Process.whereis(name) do
          Mob.Test.ProcessHelpers.stop_pid(pid)
        end

        Mob.Test.ProcessHelpers.stop_pid(recording)
      end)

      :ok
    end

    # The on_tap handle native was given for the button `text` in view `index`
    # of the committed arrangement.
    defp handle_in_view(index, text) do
      Mob.Test.settle(node())

      %{"type" => "arrangement", "children" => views} = RecordingNif.last_root()
      %{"children" => children} = Enum.at(views, index)
      %{"props" => %{"on_tap" => handle}} = Enum.find(children, &(&1["props"]["text"] == text))
      handle
    end

    test "reaches the screen that rendered it, as one in the primary view does" do
      node = node()

      RecordingNif.fire_tap(handle_in_view(1, "Save"))
      Mob.Test.settle(node)
      assert Mob.Test.assigns(node).saved == 1

      RecordingNif.fire_tap(handle_in_view(0, "Second"))
      Mob.Test.settle(node)
      assert Mob.Test.assigns(node).selected == 2

      # The detail view re-rendered with the selection, and its tap still
      # reaches the screen.
      RecordingNif.fire_tap(handle_in_view(1, "Save"))
      Mob.Test.settle(node)
      assert Mob.Test.assigns(node).saved == 2
      assert Mob.Test.screen(node) == ListDetailScreen
    end
  end
end
