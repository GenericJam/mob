# Back interception is a `handle_back/1` callback the router asks
- Date: 2026-12-04
- Status: accepted

## Context

MOB-611. `Mob.Router` handled `{:mob, :back}` itself and popped, so a screen
with unsaved work (CaraScan's Scan screen) could not ask "Discard 2 pages?" on
the system back gesture the way it does on its own close button.

Neither platform navigates natively on back. Android's Compose `BackHandler`
(enabled whenever a tree is showing) calls `nativeHandleBack`, and iOS's
`UIScreenEdgePanGestureRecognizer` on the hosting controller calls
`mob_handle_back` when the swipe ends. Mob draws its own stack; there is no
`UINavigationController` with an interactive pop to disable. Both only send
`{:mob, :back}` to the window's router, so the decision belongs in the router
and needs no native change.

The two candidate shapes were an optional screen callback,
`handle_back(socket) :: {:pop, socket} | {:stay, socket}`, and a screen option
(`back: :intercept`) that delivers `{:mob, :back_requested}` to `handle_info/2`
and leaves the screen to navigate.

## Decision

The callback. The router calls the current screen synchronously
(`Mob.Screen.Server.back/1`) when its module exports `handle_back/1`, and on
`:pop` runs its usual back: pop, the first stack at the root of another one,
or leaving the app at the root.

- A veto keeps that default in one place. With the message, the screen would
  have to re-implement it to let back through, and it cannot: `pop_screen/1`
  at a root does nothing, and switching to the first stack or leaving the app
  are the router's.
- The answer and the screen's new state come back in one call, so nothing can
  run between "the screen said stay" and "the router stayed".
- Opting in is defining the function, like `handle_async/3`; no option to
  forget or keep in sync with the code.

A WebView with history still goes back within the page first, without asking:
that doesn't leave the screen. A crash in `handle_back/1` counts as `:stay`:
the router doesn't pop on an answer it never got. The crashed screen restarts
like any other, which remounts it, so assigns it doesn't persist are lost; a
screen that keeps crashing is given up on after the router's restart limit
(`@max_restarts` in `@restart_window_ms`), and that pops it.
`Mob.ScreenCase.render_back/1` uses the same
`Mob.Screen.__back__/2` as the device and reports `:pop` as the `{:pop}`
navigation `pop_screen/1` records.

## Consequences

- The router blocks on the screen for the length of `handle_back/1`, like it
  does for `dispatch/3`. It should decide quickly and show any confirmation
  asynchronously (`Mob.Alert`). A synchronous router call from inside it
  can't be answered until it returns: `Mob.Screen.get_socket/1` and the other
  getters time out after 5 s and crash the screen (which counts as `:stay`),
  and `Mob.Screen.dispatch/3`, which has no timeout, hangs the window.
- A screen that navigates from `handle_back/1` returns `{:stay, socket}` with
  the navigation set on it; with `{:pop, socket}` the router pops first and
  then ignores a navigation from a screen that is no longer current.
