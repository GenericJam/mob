defmodule Mob.Hinge do
  @moduledoc """
  A foldable's hinge (iPhone Duo, an Android foldable), for effects that
  follow the fold: parallax, a cover animation, a pitch bend while the device
  is half open, a shutter that opens as the fold widens.

  **Not for layout.** Apple: "Hinge data is observed live, and is ideal for
  driving interactions or effects. For layout, use the arrangement and region
  APIs." In mob those are `<Arrangement>`, `assigns.reserved_regions`
  (`Mob.ReservedRegions`) and `assigns.size_class`. That is why there is no
  hinge assign: a screen that wants the angle for an effect keeps it itself.

  ## Subscribe

  A screen opts in, usually in `mount/3`, and from then on gets every change
  of its window's hinge:

      def mount(_params, _session, socket) do
        {:ok, socket |> Mob.Hinge.subscribe() |> Mob.Socket.assign(:fold, nil)}
      end

      def handle_info({:mob_hinge_change, %{status: status, angle: angle}}, socket) do
        {:noreply, Mob.Socket.assign(socket, :fold, {status, angle})}
      end

  The message is `{:mob_hinge_change, %{status: status, angle: degrees}}`:

    * `:status` — `:closed`, `:partially_open` or `:fully_open`.
    * `:angle` — the angle between the two halves in degrees, a float: `0.0`
      closed, `180.0` fully open. The iPhone Duo simulator's half-open pose
      reads about `134`, the Android emulator's `90`.

  Don't infer the status from the angle: the platform decides it, and it lags
  the angle (on the iPhone Duo simulator, opening turns `:partially_open` at
  about 20°, closing turns `:closed` at about 85°; on the Pixel 9 Pro Fold
  emulator, `:fully_open` starts at about 150°).

  The first message arrives as soon as the subscription reaches the window,
  with the hinge as it is, so a screen doesn't wait for it to move. After
  that one arrives for each change. Only subscribed screens get anything,
  and only from the window they are in: the other screens of the app are
  never woken by the hinge. `unsubscribe/1` stops the messages; a screen that
  stops is unsubscribed.

  A subscription belongs to the screen's process, not to what is on show. A
  screen covered by a pushed screen, or in a tab that isn't selected, keeps
  getting messages and keeps re-rendering for them (frames nobody sees). A
  screen that only wants the hinge while it is visible unsubscribes when it
  pushes or is covered, and subscribes again when it is back.

  ## Rate

  UIKit reports the hinge "while the hinge is moving, at a pace the system
  sets"; Android's hinge-angle sensor reports each change (the app asks for
  one every 16 ms at most, which a device may exceed). Each subscription has
  its own throttle, applied natively before anything reaches the BEAM:

    * A status change is sent at once. It is never held back or merged.
    * Angle changes are sent at most once per `:throttle` milliseconds
      (default and minimum `16`, 60 Hz), and the newest is sent when the
      interval is up, so the last message always holds the angle the hinge
      stopped at.

  A slower effect can ask for less: `Mob.Hinge.subscribe(socket, throttle:
  100)` is at most 10 angle messages a second. Readings the throttle drops
  are counted under `:hinge` in `Mob.Test.dropped_events/1`.

  ## No hinge

  A device without a hinge never sends anything: subscribing does nothing
  there, and `current/1` returns `nil`. That is every iPhone but iPhone Duo,
  iOS before 27.1, an app built with an SDK before iOS 27.1 or without
  mob_dev's SDK defines, every Android device that isn't a foldable, and an
  Android app generated before mob_new 0.6.34 that hasn't added its
  `MobFold.kt` edits.

  UIKit also has an `unknown` status, which SwiftUI's hinge doesn't: mob
  sends nothing for such a reading, and the screen keeps the last one it got.

  ## Android

  Android has no single hinge reading with both a status and an angle. mob
  builds one from two APIs:

    * **The status** is Jetpack WindowManager's `FoldingFeature.State` for
      the app's window: `FLAT` is `:fully_open`, `HALF_OPENED`
      `:partially_open`. WindowManager has no closed state, so `:closed` is
      mob's inference: the app's window fills the default display and has
      no fold, which on a book-style foldable means the cover display. It is
      best effort: an app that asks to run on the cover display of an open
      device (rear-display mode) would read `:closed` too. A window that has
      no fold and doesn't fill the display (one side of split screen,
      letterboxed, an external display) can't tell, and has no reading.
    * **The angle** is the hinge-angle sensor's (`Sensor.TYPE_HINGE_ANGLE`).
      A foldable without one has no reading at all: `current/1` is `nil` and
      nothing is sent, though its fold still reaches
      `assigns.reserved_regions`. The angle is clamped to 0–180°. The
      reading is forgotten while the app is in the background, so the first
      one after it returns waits until both the sensor and WindowManager
      have reported again.

  ## Testing

  `Mob.ScreenCase.change_hinge/2` delivers a change to a screen that
  subscribed, as native would after its throttle. On the iPhone Duo
  simulator, fold the device and read the screen's assigns over
  distribution (`Mob.Test.assigns/1`).

  The design is decision 5 of `decisions/2026-10-01-fold-aware-layouts.md`.
  """

  require Logger

  @typedoc "Where the hinge is."
  @type status :: :closed | :partially_open | :fully_open

  @typedoc "One hinge reading: its status and the angle in degrees."
  @type t :: %{status: status(), angle: float()}

  @statuses [:closed, :partially_open, :fully_open]
  @min_throttle_ms 16
  # Well inside the NIF's int; a slower hinge effect isn't an effect.
  @max_throttle_ms 60_000
  # Far past any hinge (0..π), and small enough that degrees can't overflow.
  @max_radians 1.0e300

  @doc """
  Subscribe the screen to its window's hinge and return the socket. Call it
  from the screen's callbacks (`mount/3` usually); the screen then gets
  `{:mob_hinge_change, hinge}` for every change, the first one at once.

  Options:

    * `:throttle` — the least time between two angle messages, in
      milliseconds, from `#{@min_throttle_ms}` (the default, 60 Hz) to
      `#{@max_throttle_ms}` (one a minute). Status changes are never
      throttled.

  Subscribing again replaces the options. Does nothing on a device without a
  hinge.

  On Android at most 256 screens can be subscribed at once. A subscription
  past that is refused and logged, is not retried, and that screen gets no
  messages.
  """
  @spec subscribe(Mob.Socket.t(), keyword()) :: Mob.Socket.t()
  def subscribe(%Mob.Socket{} = socket, opts \\ []) do
    throttle = opts |> Keyword.validate!(throttle: @min_throttle_ms) |> Keyword.fetch!(:throttle)

    unless is_integer(throttle) and throttle in @min_throttle_ms..@max_throttle_ms do
      raise ArgumentError,
            "throttle must be an integer from #{@min_throttle_ms} to #{@max_throttle_ms} (ms), " <>
              "got: #{inspect(throttle)}"
    end

    Mob.Socket.put_mob(socket, :hinge, %{throttle_ms: throttle})
  end

  @doc """
  Stop the screen's hinge messages and return the socket. A message already
  on its way when the screen unsubscribes is dropped, not delivered.
  """
  @spec unsubscribe(Mob.Socket.t()) :: Mob.Socket.t()
  def unsubscribe(%Mob.Socket{} = socket), do: Mob.Socket.put_mob(socket, :hinge, nil)

  @doc "True when the socket's screen is subscribed to the hinge."
  @spec subscribed?(Mob.Socket.t()) :: boolean()
  def subscribed?(%Mob.Socket{__mob__: mob}), do: is_map(Map.get(mob, :hinge))

  @doc """
  The hinge of the socket's window now, or `nil` when there is no reading:
  a device without a hinge, iOS before 27.1, an Android foldable without a
  hinge-angle sensor or whose window can't tell (see "Android" above), or a
  window that has not appeared yet (a screen mounting during launch). With no
  socket, the app's default window.

      Mob.Hinge.current(socket)
      #=> %{status: :partially_open, angle: 133.8}

  To follow the hinge, subscribe instead: the first message carries the
  current reading.
  """
  @spec current(Mob.Socket.t() | nil) :: t() | nil
  def current(socket \\ nil)
  def current(nil), do: read(:mob_nif, nil)
  def current(%Mob.Socket{__mob__: mob}), do: read(:mob_nif, Map.get(mob, :scene))

  @doc false
  # Ask the platform through `nif` (`:mob_nif` on device, a stub in tests).
  # Anything but a reading is no reading, never a crash: an exception when
  # the native library predates hinge/0 (a hot-pushed mob on an app whose
  # native layer was not rebuilt) or the stub doesn't define it.
  @spec read(module(), String.t() | nil) :: t() | nil
  def read(nif, scene) do
    case if(scene, do: nif.hinge(scene), else: nif.hinge()) do
      {status, angle} ->
        case from_native(status, angle) do
          {:ok, hinge} -> hinge
          :error -> nil
        end

      _no_reading ->
        nil
    end
  catch
    :error, reason when reason in [:undef, :not_loaded] -> nil
  end

  @doc false
  # Native's reading, the angle in radians, as the message carries it. A
  # magnitude past @max_radians is no angle at all, and its conversion to
  # degrees would overflow and raise (MOB-639).
  @spec from_native(term(), term()) :: {:ok, t()} | :error
  def from_native(status, radians)
      when status in @statuses and is_float(radians) and radians >= -@max_radians and
             radians <= @max_radians,
      do: {:ok, %{status: status, angle: radians * 180.0 / :math.pi()}}

  def from_native(_status, _radians), do: :error

  @doc false
  @spec valid?(term()) :: boolean()
  def valid?(%{status: status, angle: angle} = hinge)
      when status in @statuses and is_float(angle) and map_size(hinge) == 2,
      do: true

  def valid?(_other), do: false

  @doc false
  # Point native's subscription for the calling process at `wanted`:
  # `{scene, throttle_ms}` or `nil` for none. Mob.Screen.Server calls it after
  # each callback whose socket subscribed, unsubscribed or moved to another
  # window. A native library without the hinge NIFs has no hinge to follow.
  @spec observe(module(), {String.t() | nil, pos_integer()} | nil) :: :ok
  def observe(nif, nil) do
    nif.hinge_unsubscribe()
    :ok
  catch
    :error, reason when reason in [:undef, :not_loaded] -> :ok
  end

  def observe(nif, {scene, throttle_ms}) do
    case nif.hinge_subscribe(scene, throttle_ms) do
      {:error, reason} ->
        Logger.warning("[mob] hinge: this screen gets no hinge messages: #{inspect(reason)}")

      _ok ->
        :ok
    end

    :ok
  catch
    :error, reason when reason in [:undef, :not_loaded] -> :ok
  end
end
