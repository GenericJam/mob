# A handler's throttle state survives a render

- Date: 2026-12-31
- Status: accepted
- Completes: `2026-09-02-throttle-config-targets-the-building-table.md` and
  `2026-09-03-skip-the-repaint-when-the-tree-is-unchanged.md`

## Context

Each render builds a new tap table, and `clear_taps` zeroes its slots,
`last_emit_ns` included. The throttle reads 0 as "nothing sent yet" and lets the
sample through. The two records above found this, and skipping the repaint of an
unchanged tree fixed it for handlers that change nothing. A handler that shows
what it received still changes the tree every time, so every event reset its own
throttle. On a moto g power (2021), a pinch asking for `throttle: 100` and a
rotation asking for `throttle: 200` each got every sample, about 33 ms apart.

## Decision

`set_root` already compares each slot with the previous table's and carries
`identity_start_generation` over when pid and tag are the same. It now carries
`last_emit_ns`, `last_x`, `last_y` and `seq` too.

The config differs per platform:

- iOS sets it on the new slot while deserialising the props, before the swap.
  Nothing to carry.
- Android's `MobBridge.kt` sends it after composing the tree, which is after the
  swap. Samples in between arrive on the previous render's handle and would be
  gated by the defaults. The slot therefore starts with the previous config,
  marked `inherited`. A sample on the committed render's own handle means that
  tree is composed: a config still marked `inherited` is then one the new tree
  doesn't have, and the defaults apply.

Android's rule moved to `android/jni/event_throttle.zig`, which `zig test` runs
on the host.

## Consequences

- `seq` counts a handler's sent samples across renders instead of restarting.
- A node whose slot changes, because a handler above it came or went, starts
  over, as its route does. That lets one extra sample through.
- Phase boundaries still bypass the throttle and don't touch its state.
