# Device support matrix

What runs where, why, and what happens if you point Mob at a device
below the floor.

`mix mob.deploy` checks targeted devices against the base floor and any
enabled feature requirements (such as Pythonx) before any build runs, so a
device the framework can't actually support fails fast with a clear error
rather than silently producing a build that crashes at install or runtime.
Since mob_dev 0.7.47 it does so in every project; before, only in projects
that enable such a feature. Set `MOB_FORCE_DEPLOY=1` to skip the check.

---

## The floor (every Mob app)

| Platform | ABIs | Minimum OS | Source of constraint |
|---|---|---|---|
| Android | `arm64-v8a`, `x86_64` (emulator), `armeabi-v7a` | API 28 / Android 9 | Mob ships pre-built BEAM/erts tarballs for each supported slice. Android emulators on x86_64 hosts require the `otp-android-x86_64-*` release asset; `armeabi-v7a` works for vanilla Mob apps but remains unsupported for Pythonx-enabled apps. |
| iOS | `arm64` (device, and the simulator on Apple Silicon Macs) | iOS 17 | Every iOS build targets iOS 17.0 (`arm64-apple-ios17.0`, `-miphoneos-version-min=17.0`, the simulator build `arm64-apple-ios17.0-simulator`), and the bundled OTP is arm64-only. There is no x86_64 simulator build, so an Intel Mac can't run a simulator build. Older iOS versions cannot run Mob. |

`MobDev.SupportMatrix.check_device/2`, called from `mix mob.deploy`,
checks every targeted device against the base floor together with any
enabled feature's requirements — including vanilla projects (since
mob_dev 0.7.47). On Android it checks both ABI and API level (28+). On iOS
it checks the OS major version (17+, enforced since mob_dev 0.7.47; earlier
versions said iOS 13 and never read an iOS version) for simulators
(`simctl`) and USB-connected physical devices (`ideviceinfo`); LAN-only iOS
devices and devices whose OS version or ABI could not be read pass through
without false positives.

---

## Per-feature additions

A feature inherits the base floor unless it tightens it further. Tightening
shows up in `MobDev.SupportMatrix.feature_requirements/1`.

### `pythonx` (embedded CPython)

| Platform | ABIs | Minimum OS | Source of constraint |
|---|---|---|---|
| Android | `arm64-v8a`, `x86_64` | API 28 | [Chaquopy](https://chaquo.com/chaquopy/) ships its prebuilt CPython distribution for `arm64-v8a` and `x86_64` only. **They dropped `armeabi-v7a` (32-bit ARM) several releases back.** Pythonx-enabled Mob apps cannot run on 32-bit Android phones, regardless of OS version. |
| iOS | `arm64` (device + sim) | iOS 17 (the base floor; BeeWare's own is iOS 13) | [BeeWare's `Python-Apple-support`](https://github.com/beeware/Python-Apple-support) framework targets iOS 13+, below Mob's own floor. |

Bundle size adds ~70 MB on iOS, ~30 MB on Android. See
[`mob_dev/guides/python_embedding.md`](https://github.com/GenericJam/mob_dev/blob/master/guides/python_embedding.md)
for the full pipeline.

---

## Why we don't try harder for older devices

The instinct is "people with low-income or older hardware deserve to
be considered, even if Google or Apple have abandoned them." That's
real, and the team agrees with it. For vanilla Mob apps, that means the
base runtime includes an `armeabi-v7a` slice alongside modern arm64 and
x86_64 emulator support.

Feature-specific native dependencies can still tighten the floor.
Pythonx is the current example: Chaquopy no longer ships a 32-bit
Android distribution, so Pythonx-enabled Mob apps require `arm64-v8a`
or `x86_64` even though vanilla Mob can run on `armeabi-v7a`.

The trade-off we make: declare the floor explicitly, validate it at the
earliest possible moment, and tell the user *which* of their devices
won't work and *why* — including which upstream vendor's decision is
the cause. They get the full picture before they invest time, instead
of a cryptic gradle error after a 5-minute build.

If you have hardware that falls below the floor and want to discuss
whether a path exists, open an issue. We'd rather hear the use case
than have it land in a confused-user category silently.

---

## What the user sees

When a targeted device's discovered properties fall below the base floor
or an enabled feature's requirements, `mix mob.deploy` halts before the
build with output like:

```
Device compatibility check failed.
  ✗ · moto e (Android 10)  [physical]  10.0.0.82:5555
      - pythonx requires Android arm64-v8a or x86_64; this device is
        armeabi-v7a. Pythonx on Android bundles Chaquopy's prebuilt
        CPython distribution. Chaquopy ships arm64-v8a and x86_64
        only — they dropped armeabi-v7a (32-bit ARM) several releases
        back. Apps that target Pythonx cannot run on 32-bit Android
        phones, regardless of OS version.

  See guides/support_matrix.md for the device floor, pick a different
  device with --device <id>, or set MOB_FORCE_DEPLOY=1 to skip this check.
```

Every reason names the upstream-vendor cause. Users with old hardware
deserve to know it's not us being cute with scope — it's that
Chaquopy/BeeWare/Apple have already drawn the line, and Mob is being
honest about which side of it the device sits on.

---

## Adding a feature with new requirements

Three places to keep in sync:

1. **`MobDev.SupportMatrix.feature_requirements/1`** — add a clause
   returning the platform-specific ABI/SDK constraints. Include a
   `:reason` string that names the upstream vendor whose constraint
   you're inheriting. The reason is what the user reads; make it
   honest, not generic.

2. **`MobDev.SupportMatrix.enabled_features/1`** — add a detection
   function that returns `true` when *this* project actually uses the
   feature. We infer from project artifacts (deps, generated files),
   not from a flag — so a user can't bypass validation by forgetting
   an option.

3. **This guide** — add a row to "Per-feature additions" so the
   constraint is documented alongside everything else, not buried in
   code.

Tests live in `test/mob_dev/support_matrix_test.exs`. Cover at minimum:
the happy path on a supported device, the failure path with the
expected upstream-vendor citation in the message, and the "discovery
didn't fill in abi/sdk" case (which should pass-through silently
rather than false-positive).
