defmodule Mob.ReservedRegionsPropertyTest do
  # MOB-639. Mob.ReservedRegions' Elixir-side contract for any input. The
  # fold geometry itself (a band clipped to the window, the
  # active division) is android/jni/fold_mapping.zig, whose `zig test`
  # properties cover it; the layout that keeps clear of it is native.
  use ExUnit.Case, async: true
  use ExUnitProperties

  defmodule AnswerNif do
    @moduledoc false
    def reserved_regions, do: answer()
    def reserved_regions(_scene), do: answer()

    defp answer do
      case Process.get(:answer) do
        {:raise, :undef} -> :erlang.error(:undef)
        {:raise, :not_loaded} -> :erlang.nif_error(:not_loaded)
        answer -> answer
      end
    end
  end

  # Zero, negatives, huge integers and floats: a frame is window-relative
  # numbers and nothing more is promised about them.
  defp num do
    one_of([
      integer(),
      float(),
      member_of([0, 0.0, -1, 20.0, 2_147_483_647, -2_147_483_648, 10 ** 40, 1.0e300, -1.0e300])
    ])
  end

  defp region do
    fixed_map(%{
      kind: member_of([:division, :occlusion]),
      frame: tuple({num(), num(), num(), num()}),
      margins: fixed_map(%{top: num(), right: num(), bottom: num(), left: num()}),
      active: boolean()
    })
  end

  defp regions, do: list_of(region(), max_length: 6)

  # A region with exactly one thing wrong with it.
  defp malformed_region do
    bind(region(), fn r ->
      member_of([
        %{r | kind: :fold},
        %{r | kind: "division"},
        %{r | frame: Tuple.delete_at(r.frame, 3)},
        %{r | frame: put_elem(r.frame, 0, nil)},
        %{r | frame: Tuple.to_list(r.frame)},
        %{r | margins: Map.delete(r.margins, :left)},
        %{r | margins: Map.put(r.margins, :start, 0.0)},
        %{r | margins: %{r.margins | top: "0"}},
        %{r | active: nil},
        %{r | active: "true"},
        Map.delete(r, :active),
        Tuple.to_list(r.frame)
      ])
    end)
  end

  # A list of regions with one malformed entry somewhere in it.
  defp malformed_list do
    bind({regions(), malformed_region()}, fn {good, bad} ->
      map(integer(0..length(good)), &List.insert_at(good, &1, bad))
    end)
  end

  # Well-formed regions ending in a tail that is not a list: `[r1, r2 | tail]`.
  defp improper_list do
    map({list_of(region(), min_length: 1, max_length: 6), term()}, fn {good, tail} ->
      good ++ if(is_list(tail), do: {tail}, else: tail)
    end)
  end

  defp not_regions do
    one_of([
      malformed_list(),
      improper_list(),
      member_of([:no_window, nil, %{}, {}, "[]"]),
      term() |> filter(&(not is_list(&1)))
    ])
  end

  defp order_key(%{kind: kind, frame: {x, y, _w, _h}}),
    do: {if(kind == :division, do: 0, else: 1), y, x}

  property "valid?/1 is true for any list of well-formed regions" do
    check all regions <- regions() do
      assert Mob.ReservedRegions.valid?(regions)
    end
  end

  property "valid?/1 is false for anything else, and never raises" do
    check all value <- not_regions() do
      refute Mob.ReservedRegions.valid?(value)
    end
  end

  # The property's shrunk case. valid?/1 raised on it (Enum.all?/2 walks only
  # proper lists), so read/2 and a screen receiving it from native crashed
  # where both promise to drop a malformed answer.
  test "valid?/1 is false for well-formed regions ending in an improper tail" do
    region = %{
      kind: :division,
      frame: {0, 0, 0, 0},
      margins: %{top: 0, right: 0, bottom: 0, left: 0},
      active: false
    }

    refute Mob.ReservedRegions.valid?([region | false])
  end

  property "sort/1 puts divisions first, then each kind top to bottom and left to right, and only reorders" do
    check all regions <- regions() do
      sorted = Mob.ReservedRegions.sort(regions)

      assert Enum.frequencies(sorted) == Enum.frequencies(regions)
      assert Mob.ReservedRegions.valid?(sorted)

      for [a, b] <- Enum.chunk_every(sorted, 2, 1, :discard),
          do: assert(order_key(a) <= order_key(b))

      assert Mob.ReservedRegions.sort(sorted) == sorted
    end
  end

  property "read/2 gives the platform's regions in order, [] for any other answer, never a crash" do
    check all answer <-
                one_of([
                  regions(),
                  not_regions(),
                  member_of([{:raise, :undef}, {:raise, :not_loaded}])
                ]),
              scene <- one_of([constant(nil), string(:printable, max_length: 12)]) do
      Process.put(:answer, answer)
      read = Mob.ReservedRegions.read(AnswerNif, scene)

      assert Mob.ReservedRegions.valid?(read)

      if is_list(answer) and Mob.ReservedRegions.valid?(answer),
        do: assert(read == Mob.ReservedRegions.sort(answer)),
        else: assert(read == [])
    end
  end
end
