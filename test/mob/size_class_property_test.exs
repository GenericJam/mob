defmodule Mob.SizeClassPropertyTest do
  # MOB-639. Mob.SizeClass's contract for any answer the platform gives. The
  # breakpoints that turn a window's size into a class are native (UIKit's
  # traits; on Android the generated app's Material breakpoints), not here.
  use ExUnit.Case, async: true
  use ExUnitProperties

  @classes [:compact, :regular]

  # Answers what the test process put under :answer: a value, or a raise as
  # an old native library (`:undef`) or a library that did not load does.
  defmodule AnswerNif do
    @moduledoc false
    def size_class, do: answer()
    def size_class(_scene), do: answer()

    defp answer do
      case Process.get(:answer) do
        {:raise, :undef} -> :erlang.error(:undef)
        {:raise, :not_loaded} -> :erlang.nif_error(:not_loaded)
        answer -> answer
      end
    end
  end

  defmodule Screen do
    @moduledoc false
    use Mob.Screen

    def mount(_params, _session, socket), do: {:ok, socket}

    # Records what it was told and what the assign held when it was.
    def handle_info({:mob_size_class_changed, new}, socket),
      do: {:noreply, Mob.Socket.assign(socket, :told, {new, socket.assigns.size_class})}

    def render(_assigns), do: %{type: :column, props: %{}, children: []}
  end

  defp class, do: member_of(@classes)
  defp size_class, do: tuple({class(), class()})

  # Near misses as well as size classes: what a native bug or an older
  # platform could hand over.
  defp axis_like,
    do:
      one_of([
        class(),
        member_of([:unspecified, :unknown, nil, "compact", 0, 1.0]),
        atom(:alphanumeric)
      ])

  defp answer do
    one_of([
      size_class(),
      tuple({axis_like(), axis_like()}),
      member_of([:no_window, {:raise, :undef}, {:raise, :not_loaded}, {:compact}, []]),
      term()
    ])
  end

  property "valid?/1 holds exactly for the four {horizontal, vertical} pairs of :compact and :regular" do
    check all value <- answer() do
      expected = match?({h, v} when h in @classes and v in @classes, value)
      assert Mob.SizeClass.valid?(value) == expected
    end
  end

  property "read/2 gives every platform answer exactly one size class, never a crash" do
    check all answer <- answer(),
              scene <- one_of([constant(nil), string(:printable, max_length: 12)]) do
      Process.put(:answer, answer)
      read = Mob.SizeClass.read(AnswerNif, scene)

      assert Mob.SizeClass.valid?(read)
      # The platform's own answer when it is one, the placeholder otherwise.
      if Mob.SizeClass.valid?(answer),
        do: assert(read == answer),
        else: assert(read == Mob.SizeClass.placeholder())
    end
  end

  property "apply_change/3 is :unchanged exactly when the socket holds the class; otherwise the screen is told, with the assign already new" do
    check all held <- one_of([constant(:unset), size_class()]),
              new <- size_class() do
      socket = Mob.Socket.new(Screen)
      socket = if held == :unset, do: socket, else: Mob.Socket.assign(socket, :size_class, held)

      case Mob.SizeClass.apply_change(Screen, socket, new) do
        :unchanged ->
          assert held == new

        {:noreply, changed} ->
          refute held == new
          assert changed.assigns.size_class == new
          assert changed.assigns.told == {new, new}
      end
    end
  end
end
