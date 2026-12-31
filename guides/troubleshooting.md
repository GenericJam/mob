# Troubleshooting

## Start here: mix mob.doctor

Before diving into specific issues, run:

```bash
mix mob.doctor
```

This checks your entire environment in one go — required tools, `mob.exs`
configuration, the native build setup, OTP runtime caches, and connected
devices — and prints specific fix instructions for anything wrong. Most setup
problems are caught here.

```
=== Mob Doctor ===

Tools
  ✓ adb — /usr/bin/adb
  ✗ xcrun — required to build and run iOS simulator apps
      Install Xcode command-line tools:
      xcode-select --install

Project
  ✗ mob_dir — path not found: /Users/you/old/path/to/mob
      Set it in mob.local.exs (gitignored) — the path must exist on this machine

OTP Cache
  ✗ OTP iOS simulator — directory exists but no erts-* found — extraction was incomplete
      Remove the stale directory and re-download:
      rm -rf /Users/you/.mob/cache/otp-ios-sim-d199a49a
      mix mob.install

Devices
  ⚠ Android devices — none authorized
      Connect a device via USB (enable USB Debugging) or start an emulator.
      See: https://developer.android.com/studio/debug/dev-options

3 failure(s), 1 warning(s) — fix the issues above and re-run mix mob.doctor.
```

The sections below cover issues that `mix mob.doctor` doesn't catch — runtime
behaviour, distribution quirks, and platform-specific edge cases.

---

Common issues encountered during development and how to resolve them.

## Elixir or Hex version too old

**Symptom:** `mix deps.get` or `mix mob.install` fails with errors like
`no matching version found`, `invalid requirement`, or dependency resolution
failures that look unrelated to your code.

**Cause:** Mob requires Elixir 1.20 or later (`mob` declares
`elixir: "~> 1.20"`), on Erlang/OTP 29 to match the phone: the phone runs the
Elixir standard library from the machine you build on, and Elixir 1.19 does
not support OTP 29. Older versions of Hex (pre-2.0)
also have issues resolving some package requirements used by `mob_dev`.

**Check:**

```bash
mix mob.doctor   # shows Elixir, OTP, and Hex versions with ✓/✗
elixir --version
mix hex --version
```

**Fix — Hex** (fast, no version manager needed):

```bash
mix local.hex --force
```

**Fix — Elixir** (choose the method that matches how you installed it):

```bash
# mise
mise install elixir@latest && mise use elixir@latest

# asdf
asdf install elixir latest && asdf global elixir latest

# Homebrew
brew upgrade elixir

# Nix / nix-shell: update your shell.nix or flake.nix to use elixir_1_20

# Official installer: https://elixir-lang.org/install.html
```

After upgrading, re-fetch deps:

```bash
mix deps.get
mix mob.doctor   # confirm versions are green
```

---

## OTP cache: "No erts-* directory found"

**Symptom (mob_dev before 0.7.32):** `mix mob.deploy --native` fails with:

```
ERROR: No erts-* directory found in ~/.mob/cache/otp-ios-sim-73ba6e0f
       Have you built OTP for iOS simulator?
```

**Cause:** The OTP cache directory was created during a previous download attempt
that failed partway through (network error, SSL failure, or curl exiting non-zero).
Because the directory existed, later runs skipped the download, so the problem
persisted across restarts.

**Fixed in mob_dev 0.7.32:** a cached runtime is used only when it was extracted
from the tarball whose SHA-256 mob_dev pins. Anything else is removed and
downloaded again, and a failed download removes its partial directory. Upgrade
mob_dev. On an older mob_dev, remove the directory the error names and re-run
`mix mob.install`.

**If the download itself fails:** mob_dev downloads with the first `curl` on your
`PATH` and reports the curl error. On **Nix-managed macOS** setups, Nix provides
its own `curl` binary that uses a different CA certificate store than macOS system
curl, and the GitHub release download may fail with an SSL certificate error. Put
the system curl first for the download:

```bash
PATH=/usr/bin:$PATH mix mob.install
mix mob.doctor        # should show ✓ for the OTP rows
```

Don't download and extract the tarball by hand: a directory without mob_dev's
record of the pinned checksum is removed and downloaded again by the next build.

---

## iOS simulator: BEAM dies silently on a dist port collision

**Symptom (mob before 0.9.8):** the sim never reaches the app — it stays on the
home screen or shows the launcher spinner for a few hundred ms before the app
process exits. `mix mob.connect` may briefly see the node and then lose it.
There is no crash report. `Documents/beam_stdout.log` inside the sim's app
container shows:

```
Protocol 'inet_tcp': register/listen error: eaddrinuse
```

**Cause:** iOS simulators share the Mac's network stack, so a simulator app's
dist port competes with every other listener on `127.0.0.1`: other simulator
apps and `adb forward` tunnels for Android devices. Without `MOB_DIST_PORT`
(icon tap, `xcrun simctl launch`, agent-device relaunch) every simulator app
used to listen on 9101, so the second one launched that way failed to bind,
and the boot script exited, taking the app process with it.

**Fixed in mob 0.9.8 (MOB-139):** a launch without `MOB_DIST_PORT` takes the first free port from the
one mob_dev would assign (`9100 + crc32("<app>@<udid>") rem 800`). A pinned
port that is taken (`mix mob.deploy --dist-port N`, or
`SIMCTL_CHILD_MOB_DIST_PORT=N`) is not handed to the BEAM: the app stays on
the startup error screen with "Distribution can't start: port N
(MOB_DIST_PORT) is already in use", and the system log carries the same line
as `[MobBeam] ERROR: …`.

**Fix:** find the holder and either stop it or pick another port:

```bash
lsof -nP -iTCP:N -sTCP:LISTEN
epmd -names
mix mob.deploy --device <ios-sim-udid> --dist-port <free port>
```

`mix mob.deploy` and `mix mob.connect` already skip ports registered in EPMD
and other devices' adb forwards; a collision there means a listener neither
of those shows.

---

## iPhone: a second mob app stops with "another mob app on this phone holds EPMD port 4369"

**Symptom:** a mob app on a physical iPhone stays on the startup error screen
with "Distribution can't start: another mob app on this phone holds EPMD port
4369", and `Documents/mob_diag_dist_port.txt` says the same. mob before 0.9.35
showed "port 9101 (default) is already in use" in the same situation, or the
app quit with no crash report.

**Cause:** a phone runs one mob development app with distribution at a time.
Each one starts an in-process EPMD on port 4369, and iOS suspends whichever
app is in the background, its EPMD thread with it. A suspended EPMD still
holds the port but never answers, so a second app can't register with it,
and it can't start its own either: OTP's EPMD answers "address in use" with
`exit(0)`.

**Fix:** quit the other mob app from the app switcher and relaunch, or launch
with `mix mob.deploy` / `mix mob.connect`, which stop the other mob apps they
installed on that phone and name them. When several agents share one iPhone,
each launch stops the previous agent's app, so take turns.

---

## A screen feels slow: measuring the render pipeline

Before changing anything, measure. `Mob.RenderStats` records where a frame's
time actually goes, and it is off by default because it is not free.

Enable it on the device from a connected session (`mix mob.connect`), drive the
app, then read the summary:

```elixir
# node: the device node name `mix mob.connect` printed
:rpc.call(node, Mob.RenderStats, :enable, [])
# ... drive the app ...
:rpc.call(node, Mob.RenderStats, :summary, [])
```

`summary/0` reports p50, p95 and max per stage, with the sample size `n`
alongside, because stages do not share a population. `frames/0` returns the raw
records, newest first, when a percentile hides what you are looking for.

### What the stages mean

| stage | what it covers |
|---|---|
| `render_us` | your `render/1` |
| `expand_us` | `Mob.Composite`, `Mob.List` and `Mob.Component` expansion |
| `reconcile_us` | the component reconcile pass |
| `prepare_us` | the renderer's tree walk: prop resolution, theme tokens, one `register_tap` per handler prop |
| `register_tap_us` | the `register_tap` calls alone — **nested inside `prepare_us`**, so adding the two double-counts |
| `encode_us` | `:json.encode` |
| `set_root_us` | handing the tree to native |

A frame spans two processes: the screen runs `render/1`, expansion and
reconcile, then hands off to `Mob.Sender`, which runs prepare, encode and
`set_root`. Frames the sender drops — superseded by a newer tree, or belonging
to a screen that is no longer active — are recorded with `committed: false`
rather than discarded, because BEAM-side work that gets thrown away is worth
knowing about. `summary/0` reports the two populations separately for that
reason.

Do not compare `total_us` against a frame budget. See the moduledoc for why.

### The native half

`set_root_us` closes when the tree reaches the main thread, **not** when it is
on screen. Everything the platform then does to build, lay out and display it
happens after that measurement closed, and on a navigation that is usually the
larger half of the frame.

```elixir
:rpc.call(node, Mob.RenderStats, :native_enable, [])
# ... drive the app ...
:rpc.call(node, Mob.RenderStats, :native_summary, [])
```

`native_summary/0` groups by transition, because a `"none"` sample re-renders
into an existing view tree while `"push"`, `"pop"` and `"reset"` rebuild it. On
a small screen the two differ by several milliseconds, and pooling them gives a
median that describes neither.

Read `apply_us` as an **upper bound** on that frame's native cost, not an
attribution: it is main-thread busy time from the tree being applied to the run
loop going idle, so anything else queued on the main thread in that window is
inside the number.

`dropped` tells you how many samples scrolled out of the fixed-size native ring
buffer. When it is above zero, the percentiles describe the tail of your run
rather than all of it.

**Availability.** It returns `{:error, :unsupported}` on the host, in an iOS
**release** build (the reading NIFs sit inside the same guard as the rest of the
test harness, so profile a debug build), and on an Android app whose generated
`MobBridge.kt` predates the frame-timing methods (`Mob.Test.capabilities/1`
reports it as `native_stats`; regenerate the app).

### Cost

`time/2` reads a `:persistent_term`; `accumulate/2` reads the process
dictionary. Neither allocates a record when disabled. The cost that remains is
dominated by `accumulate/2`, which wraps every `register_tap` call — 615 times
on a 200-row screen, not once per frame — and is paid on every frame, enabled
or not. Measured at roughly 4 µs per dense frame on a development Mac and
plausibly 20-40 µs on a phone. Against a 27 ms frame that is under 0.2%.

## The app misbehaves but the logs show nothing

A tap does nothing, a screen hangs, or something restarts behind a screen
that looks fine, and `Mob.Test.assigns/1` and the logs you read don't say
why. Record the node while you reproduce it with Insider: start a session,
mark the moment, act on the device, then read the digest of what came after
(errors, crash and supervisor reports, restart loops). Run `mix mob.insider`
(mob_dev 0.7.37 or later) for the commands. It works on dev builds deployed
with `mix mob.deploy` to an iOS simulator or an Android emulator or phone,
not on release builds or a physical iPhone. See
[Observing a running app with Insider](agentic_coding.md#observing-a-running-app-with-insider).

## Distribution in production

In development, `Mob.Dist.ensure_started/1` runs so `mix mob.connect` can
reach the app. In production the picture is different but not simply "turn it
off" — it depends on whether you want OTA BEAM updates.

**No OTA updates:** gate distribution on environment and leave it off in prod.
A shipped app doesn't start mob's development distribution anyway: an iOS
release build (`mix mob.release`) has no dist flags or EPMD and
`Mob.Dist.ensure_started/1` returns without starting anything, and on Android
it waits for the Mac's EPMD through `adb reverse` and gives up when that
doesn't answer within 10 s. To
leave the call out entirely:

```elixir
# lib/my_app/application.ex
if Application.get_env(:my_app, :env) == :dev do
  Mob.Dist.ensure_started(node: :"my_app_android@127.0.0.1")
end
```

Development nodes are protected by a private per-app cookie that `mob_dev`
generates and hands to the app at deploy/connect time (Android: a file in the
app's private storage; iOS: the launch environment or a file next to the app's
BEAMs). Don't embed a cookie in application source; `:mob_secret`, which
generated apps used to pass, is public and ignored.

**With OTA BEAM updates:** distribution needs to be live, but only during the
update session. The recommended pattern is on-demand: the app polls your server
over HTTP for an update manifest, starts EPMD + distribution only when an
update is available, connects to your update server's BEAM node to receive new
BEAMs via `:code.load_binary`, then shuts distribution back down. Because the
phone initiates the outbound connection, no inbound ports need to be open and
the cookie can be rotated per session via the manifest.

**Your own distribution transport (e.g. TLS):** `-proto_dist`,
`-ssl_dist_optfile` and similar flags are Erlang init arguments, which
`mob_beam_flags` (emulator flags, written only by `mix mob.deploy`) can't
carry. Write them from the app with `Mob.InitArgs.write/1`; the launcher
passes them at the next launch, in release builds too. On Android still start
distribution at runtime; on iOS an init argument list with `-name`/`-sname`
replaces mob's own dist flags. Details in `Mob.Dist` and `Mob.InitArgs`.

---

## `mix mob.connect` finds no nodes

**Check in order:**

1. **Is the app running on the device?**
   ```bash
   mix mob.devices   # confirms device is visible to adb / xcrun
   ```

2. **Android: did distribution start on the device?**
   Check logcat for `Mob.Dist: distribution started`. `Mob.Dist: no EPMD on
   port 4369 after 10s -- skipping dist` means the app started while the
   `adb reverse` tunnel was down: re-run `mix mob.connect`, which sets it up
   and restarts the app. If neither line appears, the
   `Mob.Dist.ensure_started/1` call wasn't reached.

3. **Do cookies match?**
   `mix mob.connect` manages the app's private cookie automatically, and
   `mix mob.deploy` writes it next to the app's BEAMs (`mob_dist_cookie`), so a
   relaunch from the home screen or `xcrun simctl launch` keeps it. An app
   with no valid cookie file runs with a random cookie: an iOS app built from
   Xcode or last deployed by mob_dev 0.7.7 or older, a physical iPhone only
   hot-loaded since a mob_dev 0.7.7 deploy (deploy once with `--native`), or
   an Android app no `mix mob.deploy` / `mix mob.connect` has written a cookie
   for yet.
   Let `mix mob.connect` restart it. On iOS the system log says which cookie
   the app used (`[MobBeam] dist cookie: …`). A custom cookie in your app's
   `Mob.Dist.ensure_started/1` call must be passed as `--cookie`.

4. **iOS: is the simulator booted?**
   ```bash
   xcrun simctl list devices | grep Booted
   ```

5. **Android: are the adb tunnels up?**
   ```bash
   adb reverse --list   # should show tcp:4369 tcp:4369
   adb forward --list   # should show tcp:<port> tcp:<port>, the app's dist port (9100–9899)
   ```
   If missing, re-run `mix mob.connect` — it sets these up automatically on
   each run.

---

## Hot-push succeeds but changes don't appear

`nl(MyApp.SomeScreen)` returns `{:ok, [...]}` but the running screen still
shows old behaviour.

**Cause:** Loading new code doesn't make a screen run `render/1` again. The
screen keeps showing its last frame until it handles its next message, and only
then runs the new version of the module.

**Fix:** Trigger any event on the screen (a tap, a `Mob.Test.tap/2`) so it
handles a message with the new code. For layout changes, navigate away and back
so `render/1` is called fresh.

`mix mob.deploy` does this for you: after a hot load over distribution it tells
the screen to repaint. For a clean restart, run `mix mob.connect --no-iex`,
which restarts the app.

---

## Path-dependency mob: on-device `mob_nif:log` undef / stale beams

**Symptom:** You depend on mob as a local **path dependency**
(`{:mob, path: "../mob", override: true}`) to test an unreleased framework
change on a device. The app crash-loops at boot — logcat shows the bootstrap's
first `mob_nif:log/1` (or `mob_nif:platform/0`) call returning **`undef`**, even
though the on-device `mob_nif.beam` is present and exports the function and the
native `.so` loaded without a `load_nif` error.

**Cause:** The path-dep's beams in `_build` were stale or only partially
recompiled, so `mix mob.deploy` pushed an `mob` that disagreed with the boot
script — `mob_nif` wasn't loaded when boot first called it. A coherently-built
mob (the published Hex package, or a path-dep recompiled as its own step) boots
fine from the identical app, which is how you tell this apart from a real
framework regression.

**Fix:** Recompile the path-dep explicitly *before* deploying, then deploy:

```bash
mix deps.compile mob --force
mix mob.deploy --native --device <serial>
```

Also compile with the toolchain whose Elixir matches the on-device runtime
(`mob.exs`'s `elixir_lib`) — building candidate `.exs` with a different Elixir
(e.g. an `-rc` vs the final OTP build) emits `:elixir_quote` calls the device
stdlib lacks, a *separate* on-device `undef`. For the committed project, prefer
the Hex package and use the path-dep only as a transient verification vehicle.

---

## Android: app crashes on first distribution startup

**Symptom:** App starts successfully, then crashes 3–5 seconds later. Logcat
shows a signal abort or mutex error.

**Cause:** On Android, starting Erlang distribution too early (before the hwui
thread pool is fully initialised) causes a `pthread_mutex_lock on destroyed
mutex` SIGABRT. This is why `Mob.Dist.ensure_started/1` defers `Node.start/2`
by 3 seconds on Android.

**Fix:** Make sure you are calling `Mob.Dist.ensure_started/1` and not calling
`Node.start/2` directly. If it still crashes, increase the defer delay:

```elixir
Mob.Dist.ensure_started(node: :"my_app_android@127.0.0.1", delay: 5000)
```

---

## iOS simulator: node connects but RPC calls fail

**Symptom:** `Node.connect/1` returns `true`, `Node.list/0` shows the device
node, but `:rpc.call/4` returns `{:badrpc, :nodedown}` or hangs.

**Cause:** The iOS simulator shares the Mac's network stack, so EPMD
registration works. But if the dist port is blocked by the macOS firewall, the
actual distribution channel can't be established even though EPMD sees the
node. (A port that is already taken no longer gets this far: the app shows
"Distribution can't start: port N … is already in use" on its startup error
screen instead.)

**Fix:** Find the node's port and check what listens on it:

```bash
epmd -names                # name <app>_ios_<udid8> at port N
lsof -nP -iTCP:N -sTCP:LISTEN
```

Pin a different port with `mix mob.deploy --dist-port <N>`, or launch with
`SIMCTL_CHILD_MOB_DIST_PORT=<N>`.

---

## iOS: `Req` / `Finch` / `Mint` request fails with nxdomain on device

**Symptom:** HTTPS calls that work everywhere else (host, simulator, Android)
fail on a physical iOS device. Errors look like `nxdomain`, `:einval`, or a
generic "lookup failed."

**Cause:** BEAM's `inet_gethost` helper is spawned via `execve`, which iOS's
app sandbox forbids. Every hostname lookup through `:inet` fails immediately.
On Android the helper ships as `libinet_gethost.so`, which SELinux allows to
exec, so lookups usually work; on some physical Android devices they return
`nxdomain` all the same, and the same fix applies (see `Mob.DNS`).

Your app's `start/0` (defined by `use Mob.App`) already switches the lookup chain to `[:file]` on iOS so
distribution and local-loopback TCP work without setup. That doesn't help
public-internet hostnames though — you still need to opt into one of the
DNS strategies below to talk to Req / Finch / Mint endpoints.

**Fix:** Call `Mob.DNS.resolve/1` once per backend before your first request,
typically in your app's `on_start/0`:

```elixir
Mob.DNS.preresolve([
  "api.example.com",
  "auth.example.com"
])
```

After that, Req / Finch / Mint / `:httpc` / `gen_tcp` all work normally.

See the [DNS on iOS guide](dns_on_ios.md) for the full story, including why
manual resolution rather than automatic interception, what to do if the IP
changes mid-session, and which libraries (NIFs that do their own
`getaddrinfo`) don't need this fix.

---

## `Mob.Canvas` draw ops appear shifted, cropped, or in the wrong place

**Symptom:** Lines, rectangles, or other Canvas draw operations land at
the wrong screen coordinates. Bounding boxes drawn over a
`<CameraPreview>` are noticeably offset (typically down-and-right on
high-density Android devices, or off by some scale factor) and may
extend outside the visible canvas area.

**Cause:** The app's Android `MobBridge.kt` Canvas renderer is interpreting
coordinates as raw pixels (or as dp with no viewport scaling) instead
of treating the Canvas's declared `width` / `height` props as a
logical viewport. The intended contract is documented in
`Mob.Canvas`'s `@moduledoc`: a draw op at `(width / 2, height / 2)`
lands in the dead centre of the rendered canvas regardless of actual
pixel size or device density. `MobBridge.kt` is generated once per app
and never re-rendered, so a `MobCanvas` written by hand (mob_new
templates have generated one since 0.1.33) can still be a 1 coord =
1 pixel renderer.

**Fix:** Copy `MobCanvas`, `drawCanvasOp` and `canvasFloat` from a
current mob_new template into your app's `MobBridge.kt`: they size the
canvas to its declared `width` / `height` in dp and convert every
coordinate from dp to pixels. Or apply the viewport-scaling recipe
documented in `Mob.Canvas`'s `@moduledoc` ("Implementing the renderer"
section). Short version: inside `Canvas { ... }`, compute

```kotlin
val sx = if (width  > 0f) size.width  / width  else 1f
val sy = if (height > 0f) size.height / height else 1f
```

and multiply every x-coord / width by `sx` and every y-coord / height
by `sy` inside `drawCanvasOp`. Scalar sizes (stroke widths, circle
radii, text sizes) use the average `(sx + sy) / 2` so they don't
squash when the viewport is non-square.

On iOS mob draws the Canvas itself (`MobRootView.swift` in the mob
package), in points, so there is nothing to port.
