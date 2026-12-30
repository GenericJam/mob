defmodule Mob.Event.ThrottlePropertyTest do
  # MOB-639. Mob.Event.Throttle's documented contract for any options. It only
  # parses the config; the rate itself is enforced natively (the hinge and
  # touch gates have `zig test`s; scroll, drag, pinch, rotate and pointer
  # moves are throttled by the platform renderers).
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Mob.Event.Throttle

  @kinds [:scroll, :drag, :pinch, :rotate, :pointer_move]
  @keys [:throttle_ms, :debounce_ms, :delta_threshold, :leading, :trailing]
  # Option name => config key.
  @options [
    throttle: :throttle_ms,
    debounce: :debounce_ms,
    delta: :delta_threshold,
    leading: :leading,
    trailing: :trailing
  ]

  defp ms, do: one_of([integer(0..10_000), member_of([0, 1, 16, 33, 2_147_483_647, 10 ** 20])])

  defp valid_value(:throttle), do: ms()
  defp valid_value(:debounce), do: ms()

  defp valid_value(:delta),
    do: one_of([integer(0..100), float(min: 0.0, max: 1.0e6), member_of([0, 0.0, 0.01])])

  defp valid_value(flag) when flag in [:leading, :trailing], do: boolean()

  defp invalid_value(option) when option in [:throttle, :debounce],
    do:
      one_of([
        integer(-10_000..-1),
        float(),
        string(:printable, max_length: 4),
        boolean(),
        member_of([:fast, [], %{}])
      ])

  defp invalid_value(:delta),
    do:
      one_of([
        integer(-10_000..-1),
        float(max: -1.0e-9),
        string(:printable, max_length: 4),
        boolean(),
        member_of([:fast, []])
      ])

  defp invalid_value(flag) when flag in [:leading, :trailing],
    do:
      one_of([integer(), string(:printable, max_length: 4), member_of([:yes, 0, 1, "true", []])])

  # Any subset of the options, each with a valid value.
  defp valid_opts do
    @options
    |> Keyword.keys()
    |> Enum.map(fn option ->
      one_of([constant([]), map(valid_value(option), &[{option, &1}])])
    end)
    |> fixed_list()
    |> map(&List.flatten/1)
  end

  property "parse/2 gives a complete config: each option given wins, each one left out is the kind's default" do
    check all kind <- member_of(@kinds), opts <- valid_opts() do
      config = Throttle.parse(kind, opts)
      default = Throttle.default_for(kind)

      assert config |> Map.keys() |> Enum.sort() == Enum.sort(@keys)

      for {option, key} <- @options do
        expected = Keyword.get(opts, option, default[key])
        assert config[key] === expected, "#{key}: #{inspect(config[key])} != #{inspect(expected)}"
      end
    end
  end

  property "parse/2 raises ArgumentError naming the option for any invalid value" do
    check all kind <- member_of(@kinds),
              opts <- valid_opts(),
              option <- member_of(Keyword.keys(@options)),
              bad <- invalid_value(option) do
      opts = Keyword.put(opts, option, bad)

      error = assert_raise ArgumentError, fn -> Throttle.parse(kind, opts) end
      assert error.message =~ Atom.to_string(option)
    end
  end

  # What the renderer uses it for: options that only restate the kind's
  # defaults (or none) are the default and need not cross the NIF; any option
  # that differs from its default is not.
  property "default?/2 holds for parsed options exactly when each one given equals its default" do
    check all kind <- member_of(@kinds),
              opts <- one_of([valid_opts(), defaults_given(kind)]) do
      default = Throttle.default_for(kind)

      restates_defaults =
        Enum.all?(opts, fn {option, value} -> value == default[@options[option]] end)

      assert Throttle.default?(kind, Throttle.parse(kind, opts)) == restates_defaults
    end
  end

  # Some of the kind's own defaults, passed explicitly.
  defp defaults_given(kind) do
    default = Throttle.default_for(kind)
    pairs = for {option, key} <- @options, do: {option, default[key]}
    map(list_of(member_of(pairs), max_length: 5), &Enum.uniq_by(&1, fn {option, _} -> option end))
  end
end
