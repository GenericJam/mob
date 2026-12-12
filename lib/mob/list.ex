defmodule Mob.List do
  @moduledoc """
  Data-driven list component.

  A `type: :list` node in your render tree is shorthand for a scrollable list
  backed by Elixir data. Mob expands it into a `lazy_list` before rendering,
  wrapping each row in a tappable container.

  ## Basic usage

  The default renderer turns each item into a text row. No setup needed:

      %{
        type:  :list,
        props: %{id: :my_list, items: assigns.names},
        children: []
      }

  Handle selections in `handle_info/2`:

      def handle_info({:select, :my_list, index}, socket) do
        item = Enum.at(socket.assigns.names, index)
        {:noreply, Mob.Socket.assign(socket, :selected, item)}
      end

  Give items an `:id` when they carry live data. A row's tag includes a hash
  of its item's `:id` (or of the whole item, when it has no `:id`), so a tap
  that straddles a render still lands when the item is the same, and is
  dropped when a different item has moved into that row. Without an `:id`, a
  row whose fields change every render (a progress value) gets a new tag each
  render, and a tap straddling one is dropped.

  ## Custom renderer

  Register a renderer in `mount/3` to control how each item looks:

      def mount(_params, _session, socket) do
        socket =
          socket
          |> Mob.Socket.assign(:items, load_items())
          |> Mob.List.put_renderer(:my_list, fn %{name: name, subtitle: sub} ->
            %{
              type: :column,
              props: %{padding: 12},
              children: [
                %{type: :text, props: %{text: name,  text_size: :base}, children: []},
                %{type: :text, props: %{text: sub,   text_size: :sm, text_color: :gray_500}, children: []}
              ]
            }
          end)
        {:ok, socket}
      end

  ## Default renderer rules

  When no custom renderer is registered:
  - Binary → text row with the string
  - `%{label: _}` → text row with the label
  - `%{text: _}`  → text row with the text
  - Anything else → `inspect/1` fallback
  """

  @doc """
  Register a custom item renderer for a list.

  `id` must match the `:id` prop on the `type: :list` node.
  `renderer` is a 1-arity function that receives one item and returns a node map.

  Call this from `mount/3` or `handle_info/2` — it is stored in `socket.__mob__`
  and picked up at render time.
  """
  @spec put_renderer(Mob.Socket.t(), atom(), (term() -> map())) :: Mob.Socket.t()
  def put_renderer(socket, id, renderer) when is_atom(id) and is_function(renderer, 1) do
    existing = Map.get(socket.__mob__, :list_renderers, %{})
    Mob.Socket.put_mob(socket, :list_renderers, Map.put(existing, id, renderer))
  end

  @doc """
  The default item renderer. Handles binaries, maps with `:label`/`:text`, and
  falls back to `inspect/1` for anything else.
  """
  @spec default_renderer(term()) :: map()
  def default_renderer(item) when is_binary(item) do
    text_row(item)
  end

  def default_renderer(%{label: label}) do
    text_row(to_string(label))
  end

  def default_renderer(%{text: text}) do
    text_row(to_string(text))
  end

  def default_renderer(item) do
    text_row(inspect(item))
  end

  @doc """
  Walk a render tree and expand all `type: :list` nodes into `lazy_list` nodes.

  Called internally by `Mob.Screen` before passing the tree to `Mob.Renderer`.
  `renderers` is the `list_renderers` map from `socket.__mob__`. `pid` is the
  screen process (used as the tap target for row-select events).
  """
  @spec expand(map(), map(), pid()) :: map()
  def expand(%{type: :list, props: props} = _node, renderers, pid) do
    id = Map.fetch!(props, :id)
    items = Map.get(props, :items, [])
    renderer = Map.get(renderers, id, &default_renderer/1)

    children =
      items
      |> Enum.with_index()
      |> Enum.map(fn {item, index} ->
        row = renderer.(item)

        # The tag carries a hash of the item's identity as well as its index.
        # Native taps resolve by identity: a handle from an earlier render is
        # still delivered while its slot holds the same pid and tag (MOB-509).
        # With the index alone, a list that changed under the finger would keep
        # row 3's tag while showing another item there, and a tap aimed at the
        # old item would select the new one. The hash changes the tag, so that
        # tap is dropped instead. Mob.Screen strips it before handle_info.
        %{
          type: :box,
          props: %{on_tap: {pid, {:list, id, :select, index, row_key(item)}}},
          children: [row]
        }
      end)

    # Items become children; retain :id and pass through other props (e.g. on_end_reached).
    list_props = Map.drop(props, [:items])
    %{type: :lazy_list, props: list_props, children: children}
  end

  # Other keys of the node (a native view's `:__mob_expanded__`) are kept.
  def expand(%{type: _, props: _, children: children} = node, renderers, pid),
    do: %{node | children: Enum.map(children, &expand(&1, renderers, pid))}

  def expand(node, _renderers, _pid), do: node

  # ── Private ──────────────────────────────────────────────────────────────────

  # An item with a non-nil `:id` is identified by it, so a row whose other
  # fields change every render (a progress value, a live timestamp) keeps its
  # tag and stays tappable; anything else by its whole value.
  defp row_key(%{id: item_id}) when not is_nil(item_id), do: :erlang.phash2(item_id)
  defp row_key(item), do: :erlang.phash2(item)

  defp text_row(text) do
    %{
      type: :text,
      props: %{text: text, text_size: :base, text_color: :on_surface, padding: 16},
      children: []
    }
  end
end
