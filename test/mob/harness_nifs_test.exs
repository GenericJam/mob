defmodule Mob.HarnessNifsTest do
  @moduledoc """
  `mob_nif`'s `-harness_nifs` attribute: the one list of NIFs a release build
  refuses. `mix mob.release` (mob_dev) reads it from the compiled module to fail
  a release whose app code calls one (MOB-517), so it must name exactly what iOS
  compiles out under `MOB_RELEASE`: a NIF missing from it ships a launch crash
  unflagged, and a public NIF in it blocks a release that works.
  """
  use ExUnit.Case, async: true

  @ios File.read!(Path.expand("../../ios/mob_nif.m", __DIR__))

  defp harness_nifs do
    {:ok, {:mob_nif, [attributes: attrs]}} =
      :beam_lib.chunks(:code.which(:mob_nif), [:attributes])

    attrs |> Keyword.fetch!(:harness_nifs) |> MapSet.new()
  end

  defp block(source, from, to) do
    [_, rest] = String.split(source, from, parts: 2)
    [body | _] = String.split(rest, to, parts: 2)
    body
  end

  # Each `{"name", arity, nif_…}` entry of iOS's nif_funcs[], with the
  # conditions of the `#if` branches enclosing it (an `#else` or `#elif`
  # branch is `:else`: it does not hold its `#if`'s condition).
  defp ios_registrations do
    @ios
    |> block("static ErlNifFunc nif_funcs[] = {", "\n};")
    |> String.split("\n")
    |> Enum.reduce({[], []}, fn line, {acc, stack} ->
      cond do
        m = Regex.run(~r/^\s*#\s*(if|ifdef|ifndef)\s+(.*)$/, line) ->
          [_, directive, condition] = m
          {acc, [condition(directive, condition) | stack]}

        Regex.match?(~r/^\s*#\s*(else|elif)\b/, line) ->
          {acc, [:else | Enum.drop(stack, 1)]}

        Regex.match?(~r/^\s*#\s*endif/, line) ->
          {acc, Enum.drop(stack, 1)}

        m = Regex.run(~r/^\s*\{"([a-z_0-9]+)",\s*(\d+),\s*nif_/, line) ->
          [_, name, arity] = m
          {[{{String.to_atom(name), String.to_integer(arity)}, stack} | acc], stack}

        true ->
          {acc, stack}
      end
    end)
    |> elem(0)
  end

  defp condition("if", condition), do: condition
  defp condition("ifdef", name), do: "defined(#{name})"
  defp condition("ifndef", name), do: "!#{name}"

  test "names exactly the NIFs iOS compiles out of release builds" do
    gated =
      for {nif, conditions} <- ios_registrations(),
          Enum.any?(conditions, &(is_binary(&1) and &1 =~ "!MOB_RELEASE")),
          into: MapSet.new(),
          do: nif

    assert MapSet.size(gated) > 0, "parsed no gated registrations: the parser is stale"

    assert harness_nifs() == gated,
           "-harness_nifs and iOS's release gate differ: " <>
             "only in -harness_nifs #{inspect(MapSet.difference(harness_nifs(), gated))}, " <>
             "only gated #{inspect(MapSet.difference(gated, harness_nifs()))}"
  end

  test "screen_info ships in release builds (MOB-517)" do
    refute MapSet.member?(harness_nifs(), {:screen_info, 0})
    refute MapSet.member?(harness_nifs(), {:screen_info, 1})

    # screen_info/1 is the per-window form (MOB-628), public like /0.
    assert [{{:screen_info, 0}, []}, {{:screen_info, 1}, []}] =
             ios_registrations()
             |> Enum.filter(&match?({{:screen_info, _}, _}, &1))
             |> Enum.sort(),
           "screen_info must be registered outside every #if"

    caps = block(@ios, "static ERL_NIF_TERM nif_capabilities(", "\n}\n")
    assert caps =~ ~s|{"screen_info", 1},|
  end
end
