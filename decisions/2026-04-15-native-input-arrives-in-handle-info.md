# Native input arrives in handle_info/2, not handle_event/3

- Date: 2026-04-15
- Status: accepted
- Recorded: 2026-12-29, reconstructed. "What the history shows" is from git; "Why"
  is Kevin's recollection, and no document from April states it.

## Context

Mob's screen API follows LiveView, where a click calls `handle_event/3`. Agents
and people coming from LiveView expect that here, and propose changing it.

### What the history shows

- `09d4320` (2026-04-04), the first plan: "Touch events delivered to
  `handle_event/3`".
- `e7a92c7` (2026-04-14): the NIFs send a tap to the screen process with
  `enif_send`, as `{:tap, tag}`.
- `95c0e6a` (2026-04-15): "Hardware APIs arrive as `handle_info` events, same as
  tap events."
- `003af64` (2026-04-15), which documents permissions, biometrics, location,
  photos, files, audio, motion, scanning and notifications: the README's example
  changes from `handle_event("tap", _params, socket)` to
  `handle_info({:tap, _tag}, socket)`, and says "Hardware APIs follow the same
  `handle_info` convention as UI events."

## Decision

Everything native tells a screen is a message to the screen's process, handled in
the screen's `handle_info/2`: taps, text changes, gestures, device results,
notifications and app lifecycle. On a screen, `handle_event/3` is for
`Mob.Screen.dispatch/3`, mostly in tests.

This is about screens. A native component's events go to its own process,
`Mob.ComponentServer`, which calls the component's `handle_event/3`.

### Why

LiveView's `handle_event/3` serves one predictable stream, the browser's events
over one WebSocket. A screen on a device hears from many sources, and the OS adds
more over time. An ordinary message leaves that open: a new source needs a new
message shape, not a new callback.

## Consequences

- One place to look, and one path to protect, for everything a screen hears.
- It differs from LiveView. `guides/coming_from_liveview.md` maps the two.
- The default `handle_info/2` ignores messages it doesn't know, so a mistyped tag
  does nothing, and the screen's code hears nothing about it. The framework still
  records the tap: on a screen that renders, its receipt reads `:inert`
  (`Mob.Agent.Receipt`).
  `handle_event/3` raises when unhandled.
- Exceptions since: `handle_async/3` (`2026-10-09-screen-async-tasks.md`), which
  `Mob.Screen.Server` calls when a task's result arrives, and `handle_back/1`
  (`2026-12-04-handle-back-callback.md`), which the router calls because it needs
  an answer.
