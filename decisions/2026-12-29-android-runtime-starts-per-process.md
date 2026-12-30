# Android starts the runtime per process, not per activity
- Date: 2026-12-29
- Status: accepted

## Context

MOB-638, GenericJam/mob#315. A `mob_wake` job scheduled through WorkManager
ran fine while the app's process was alive. After Android reclaimed the
process (`adb shell am kill <pkg>` with the app in the background),
WorkManager started a fresh process for `SystemJobService` with no activity,
and the worker died with `UnsatisfiedLinkError` on its first native call.
Loading the app's library, setting the BEAM's environment, registering the
plugin bridges and starting the BEAM all happened in the generated
`MainActivity`, so a process that never created one had no runtime.

The same holds for any Android entry point that can run in a fresh process:
a WorkManager worker, an FCM service, a broadcast receiver.

## Decision

Starting the runtime belongs to the process; attaching an activity is
separate and happens on every activity create.

- `io.mob.plugin.MobRuntime`, generated into every app by mob_dev 0.7.47+
  next to `MobPluginBootstrap`, is the one entry point. `ensureStarted(context)`
  loads the app's library, runs the context-only setup
  (`MobPluginBootstrap.registerProcess()`, `mob_init_runtime`), and starts the
  BEAM once per process on its own thread with the application context.
  `attachActivity(activity)` hands an activity to the runtime and to plugins
  that implement `MobActivityAware`. `awaitReady(timeoutMs)` blocks until the
  app's `on_start/0` has returned. It lives in `io.mob.plugin` because a
  plugin's Kotlin can name that package and cannot name the app's.
- Readiness is `Mob.App.mark_ready/0`, which `use Mob.App`'s `start/0` calls
  after `on_start/0`: the point where a handler the app registers at start
  (`Mob.Wake.register/3`) exists. The plugins' OTP applications are up
  earlier, but delivering then would reach a handler table that is still
  missing the app's own entries. Native keeps the state (idle, starting,
  ready, failed; `android/jni/runtime_state.zig`), and `awaitReady` polls it,
  because a NIF thread cannot find app classes to call back into Kotlin.
- The one-start guard moves from Kotlin into native (`mob_start_beam` claims
  the start). An activity from an older template still starts the BEAM itself,
  and with a background start already done, that second call must be a no-op,
  not a second `erl_start` (which aborts the process).
- With no activity, native answers what an activity would: `safe_area/0` is
  `:no_window` (a placeholder the screen re-reads when the activity reports
  its size class on attaching), `device_foreground/0` is false until an
  activity resumes, and the calls that need only a Context use the
  application context (`g_app_context`).

## Consequences

- An activity created during or after a background start attaches to the
  same BEAM and shows the screen the app rendered without it.
- The activity's window-focus wait before `erl_start` (the hwui cold-start
  race in `mob_beam.zig`) only applies when an activity attached before the
  start. A background start has no window to wait for; an activity opened
  while one is under way draws its first frame alongside it.
- An app whose `on_start/0` never returns, or raises, never becomes ready;
  a waiting worker gives up at its timeout (mob_wake retries the job).
- Apps generated before mob_new 0.6.36 keep their own start path. With
  mob_dev 0.7.47+ they still get `MobRuntime`, so a plugin's background entry
  point works in them too; mob_dev warns that the activity should move to it.
- iOS needs none of this: `didFinishLaunchingWithOptions:` runs on every
  launch, background ones included, and boots the runtime there.
