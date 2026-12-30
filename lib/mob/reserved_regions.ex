defmodule Mob.ReservedRegions do
  @moduledoc """
  The parts of the window that hardware or the system has reserved: the fold
  of a foldable (a *division*) and cameras or a status bar drawn over the
  display (an *occlusion*).

  Every screen socket carries them as `assigns.reserved_regions`, a list of
  maps. The framework sets it before `mount/3` and keeps it current; a screen
  never asks for it. It is `[]` wherever the platform reports none: an
  Android device without a fold, a closed Android foldable, and iOS before
  27.1. On iOS 27.1 and later an iPhone reports what it has: an iPhone 17
  (iOS 27.3 simulator) lists its status bar and Dynamic Island as
  occlusions, and iPhone Duo adds its fold. An Android foldable reports its
  fold while the app's window spans it.

      assigns.reserved_regions
      #=> [
      #     %{kind: :division, frame: {455.5, 0.0, 40.0, 669.0},
      #       margins: %{top: 0.0, right: 20.0, bottom: 0.0, left: 20.0}, active: true},
      #     %{kind: :occlusion, frame: {867.0, 0.0, 84.0, 124.0},
      #       margins: %{top: 0.0, right: 0.0, bottom: 0.0, left: 0.0}, active: true}
      #   ]

  Each region is:

    * `:kind` — `:division`, the fold: content that straddles it is split by
      the crease. `:occlusion`, hardware or system UI covering part of the
      window: the camera, or iPhone Duo's vertical status bar.
    * `:frame` — `{x, y, width, height}` relative to the window, in points on
      iOS (dp on Android), the units `Mob.Test.element_frames/1` reports, so
      the two compare directly. It includes the margins. Android reports the
      fold of a flexible screen, which is a line, as the band 20 dp either
      side of it, all of it margin: the shape of iPhone Duo's fold.
    * `:margins` — how much of each edge of `frame` is margin rather than the
      reserved area itself: room Apple keeps clear for interactive content.
      Shaped like `assigns.safe_area`.
    * `:active` — whether the region is in effect now. iPhone Duo's fold is a
      division that is active only while the device is partly folded; fully
      open it is still reported, inactive. An Android foldable's fold is the
      same. The inner camera is an inactive occlusion until a capture session
      uses it.

  Inactive regions are included so a screen can make structural choices that
  should not change while the device moves, such as an even number of grid
  columns either side of the fold. Layout that keeps content clear should use
  the active ones only:

      def render(assigns) do
        fold =
          Enum.find(assigns.reserved_regions, &(&1.kind == :division and &1.active))

        # ...
      end

  The list is ordered: divisions first, then occlusions, each top to bottom
  and then left to right.

  Reserved regions are never merged into `assigns.safe_area`: safe area is
  four edge insets, and a fold is a band through the middle of the window
  (`decisions/2026-10-01-fold-aware-layouts.md`, decision 3).

  ## Changes

  When the regions change — folding, unfolding, the fold becoming active as
  the device is partly folded, a rotation, a camera occlusion becoming active —
  every live screen gets the new list in `assigns.reserved_regions` and then
  `handle_info({:mob_reserved_regions_changed, regions}, socket)`. The clause
  is optional, as for `{:mob_size_class_changed, _}`: a screen that only reads
  the assign in `render/1` is repainted without one, and a screen with no
  clause for the message is not crashed by it.

  ## The root keeps clear of an active fold

  A screen whose root is a `:column`, `:row` or `:box` has the root's direct
  children kept off an active division's `frame` without doing anything, and
  an `<Arrangement>` puts its two views either side of it. A screen that
  means to paint across the crease (a game, a canvas, full-bleed media, a
  camera viewfinder) sets `respect_fold: false` on its root. The rules are in
  the screen lifecycle guide. On iOS this is mob's renderer (and Apple's
  arrangement view); on Android it is the generated app's Compose renderer
  (`MobFoldLayout.kt`, mob_new 0.6.35 and later), which keeps clear of the
  same `frame` screens see here.

  ## Platforms

    * **iOS** — `UIView.reservedRegions(kind:options:)` on the window's root
      view, with inactive regions included, from iOS 27.1. On older iOS, and in
      an app built with an SDK before 27.1, the list is always `[]`.
    * **Android** — Jetpack WindowManager's `FoldingFeature`s for the app's
      window, which the generated app's `MobFold.kt` reports (mob_new 0.6.34
      and later; an app generated earlier holds `[]` until it adds the edits
      in mob_new's changelog, and needs a native rebuild). Each fold is one
      `:division`, and `active` is the feature's `isSeparating`, so a
      flexible screen's fold is inactive while flat and active while half
      open, and a hinge between two panels is always active. A fold that is
      a line (a flexible screen's) has `frame` 20 dp either side of it and
      `margins` of 20 on those two sides; a hinge with a width has its
      bounds in dp as `frame` and no margins. A Pixel 9 Pro Fold (emulator,
      held so the fold is vertical) reports `%{kind: :division, frame:
      {405.8, 0.0, 40.0, 882.9}, margins: %{top: 0.0, right: 20.0, bottom:
      0.0, left: 20.0}, ...}` (from mob 0.9.48; 0.9.47 reported the line
      itself, `{425.8, 0.0, 0.0, 882.9}`, with no margins). Folded, the
      cover display has no fold and the list is `[]`. Every frame is clipped
      to the window (mob_new 0.6.35's `MobFold.kt` passes its size): a fold
      line near the window's edge keeps the part of its band inside the
      window, with the margins cut to match, and a fold line on or outside
      the edge, which separates nothing in this window, is left out. So a
      window beside the fold (one side of split screen) holds `[]` whether
      Android reports the fold at its edge or not at all. Occlusions are
      never reported: a camera cutout stays in `assigns.safe_area`.

  Before iOS has a window (a prewarmed or background launch) screens hold `[]`;
  the root view reports the real value as soon as it lays out, which arrives
  as an ordinary change.
  """

  @typedoc "`:division` (the fold) or `:occlusion` (hardware or system UI over the display)."
  @type kind :: :division | :occlusion

  @typedoc "`{x, y, width, height}`, window-relative."
  @type frame :: {number(), number(), number(), number()}

  @typedoc "Per-edge margins, shaped like `assigns.safe_area`."
  @type margins :: %{top: number(), right: number(), bottom: number(), left: number()}

  @typedoc "One reserved region."
  @type region :: %{kind: kind(), frame: frame(), margins: margins(), active: boolean()}

  @typedoc "Every reserved region of the window, in `sort/1`'s order."
  @type t :: [region()]

  @doc "True for a well-formed list of regions."
  @spec valid?(term()) :: boolean()
  # Walked by hand rather than with Enum.all?/2, which raises on an improper
  # list: whatever native sends, a malformed answer is false, never a crash.
  def valid?([]), do: true
  def valid?([region | rest]), do: region?(region) and valid?(rest)
  def valid?(_other), do: false

  defp region?(%{kind: kind, frame: {x, y, w, h}, margins: margins, active: active})
       when kind in [:division, :occlusion] and is_boolean(active) and is_number(x) and
              is_number(y) and is_number(w) and is_number(h) and map_size(margins) == 4 do
    Enum.all?([:top, :right, :bottom, :left], &is_number(Map.get(margins, &1)))
  end

  defp region?(_other), do: false

  @doc """
  Put `regions` in the order the assign holds: divisions first, then
  occlusions, each top to bottom and then left to right.
  """
  @spec sort(t()) :: t()
  def sort(regions) do
    Enum.sort_by(regions, fn %{kind: kind, frame: {x, y, _w, _h}} ->
      {if(kind == :division, do: 0, else: 1), y, x}
    end)
  end

  @doc false
  # Ask the platform, through `nif` (`:mob_nif` on device, a stub in tests).
  #
  # Anything other than a list of regions is "no answer yet", never a crash on
  # the mount path: `:no_window` from iOS before the window has laid out; and
  # an exception when the loaded native library predates reserved_regions/0 —
  # a hot-pushed mob on an app whose native layer was not rebuilt — or when a
  # test stub does not define it. `scene` is the window scene a bound router's
  # screen lives in (MOB-245).
  @spec read(module(), String.t() | nil) :: t()
  def read(nif, scene \\ nil) do
    answer = if scene, do: nif.reserved_regions(scene), else: nif.reserved_regions()
    if valid?(answer), do: sort(answer), else: []
  catch
    :error, reason when reason in [:undef, :not_loaded] -> []
  end

  @doc false
  # Give `screen`'s socket the window's new regions: write the assign, then
  # call `handle_info({:mob_reserved_regions_changed, new}, socket)`.
  # `:unchanged` when the socket already holds `new`, so a repeated report
  # costs neither a callback nor a paint.
  @spec apply_change(module(), Mob.Socket.t(), t()) :: {:noreply, Mob.Socket.t()} | :unchanged
  def apply_change(screen, socket, new) do
    if socket.assigns[:reserved_regions] == new do
      :unchanged
    else
      socket = Mob.Socket.assign(socket, :reserved_regions, new)
      Mob.Screen.FrameworkMessage.deliver(screen, {:mob_reserved_regions_changed, new}, socket)
    end
  end
end
