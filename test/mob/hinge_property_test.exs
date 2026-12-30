defmodule Mob.HingePropertyTest do
  # MOB-639. Mob.Hinge's Elixir-side contract for any input. The throttle
  # natively applied before a reading reaches the BEAM is
  # android/jni/hinge_gate.zig, whose `zig test` property covers it.
  use ExUnit.Case, async: true
  use ExUnitProperties

  @statuses [:closed, :partially_open, :fully_open]

  defmodule AnswerNif do
    @moduledoc false
    def hinge, do: answer()
    def hinge(_scene), do: answer()

    defp answer do
      case Process.get(:answer) do
        {:raise, :undef} -> :erlang.error(:undef)
        {:raise, :not_loaded} -> :erlang.nif_error(:not_loaded)
        answer -> answer
      end
    end
  end

  # A hinge angle in radians; huge magnitudes too, since a native bug must not
  # crash the screen.
  defp radians do
    one_of([
      float(min: 0.0, max: :math.pi()),
      float(),
      member_of([0.0, -0.0, :math.pi(), 1.0e300, -1.0e300, 1.0e301, 1.7976931348623157e308]),
      term()
    ])
  end

  property "from_native/2 turns a status and radians into a reading in degrees, and rejects anything else, never a crash" do
    check all status <- one_of([member_of(@statuses), term()]),
              radians <- radians() do
      case Mob.Hinge.from_native(status, radians) do
        {:ok, hinge} ->
          assert status in @statuses and is_float(radians) and abs(radians) <= 1.0e300
          assert Mob.Hinge.valid?(hinge)
          assert hinge.status == status
          assert_in_delta hinge.angle * :math.pi() / 180.0, radians, abs(radians) * 1.0e-12

        :error ->
          refute status in @statuses and is_float(radians) and abs(radians) <= 1.0e300
      end
    end
  end

  # The property's shrunk case: a status and radians whose degrees overflow
  # raised ArithmeticError, which kills the screen it is sent to.
  test "from_native/2 rejects radians too large to be an angle" do
    assert Mob.Hinge.from_native(:closed, 1.7976931348623157e308) == :error
  end

  property "from_native/2 keeps 0..π to 0..180 degrees, in order" do
    check all a <- float(min: 0.0, max: :math.pi()),
              b <- float(min: 0.0, max: :math.pi()) do
      {:ok, %{angle: da}} = Mob.Hinge.from_native(:partially_open, a)
      {:ok, %{angle: db}} = Mob.Hinge.from_native(:partially_open, b)
      assert da >= 0.0 and da <= 180.0
      if a < b, do: assert(da <= db)
    end
  end

  property "read/2 gives a reading or nil for any answer, never a crash" do
    check all answer <-
                one_of([
                  tuple({member_of(@statuses), radians()}),
                  tuple({term(), term()}),
                  member_of([nil, :no_hinge, {:raise, :undef}, {:raise, :not_loaded}]),
                  term()
                ]),
              scene <- one_of([constant(nil), string(:printable, max_length: 12)]) do
      Process.put(:answer, answer)

      case Mob.Hinge.read(AnswerNif, scene) do
        nil ->
          refute match?({s, r} when s in @statuses and is_float(r) and abs(r) <= 1.0e300, answer)

        hinge ->
          assert Mob.Hinge.valid?(hinge)
      end
    end
  end

  property "subscribe/2 takes exactly the integers 16..60_000 as :throttle, and raises ArgumentError for any other" do
    check all throttle <-
                one_of([
                  integer(0..70_000),
                  integer(),
                  member_of([15, 16, 60_000, 60_001, -16, 16.0, nil, "16", :fast]),
                  term()
                ]) do
      socket = Mob.Socket.new(__MODULE__)

      if is_integer(throttle) and throttle in 16..60_000 do
        subscribed = Mob.Hinge.subscribe(socket, throttle: throttle)
        assert Mob.Hinge.subscribed?(subscribed)
        assert subscribed.__mob__.hinge == %{throttle_ms: throttle}
      else
        assert_raise ArgumentError, fn -> Mob.Hinge.subscribe(socket, throttle: throttle) end
      end
    end
  end
end
