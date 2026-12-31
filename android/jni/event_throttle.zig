//! Throttle and delta gating for scroll, drag, pinch, rotate and pointer
//! moves, kept free of erts/JNI so `zig test` can run it on the host. The state
//! lives in a tap-table slot, and every render builds a new table, so set_root
//! carries it over with `inherit`. ios/mob_nif.m applies the same rule
//! (mob_throttle_check and nif_set_root).
//!
//! `slot` is a pointer to anything with TapHandle's throttle fields.

/// Values of `throttle_configured`.
pub const unconfigured: c_int = 0;
pub const configured: c_int = 1;
/// The last render's config, until this one has sent its own. MobBridge.kt
/// sends configs after composing the tree, which is after the table swap; the
/// events in between carry the last render's handles.
pub const inherited: c_int = 2;

/// Carry a handler's throttle state into the table of the next render. Without
/// it each render lets the next sample through, so a screen that renders in
/// response to an event is never throttled.
pub fn inherit(slot: anytype, prior: anytype) void {
    slot.last_emit_ns = prior.last_emit_ns;
    slot.last_x = prior.last_x;
    slot.last_y = prior.last_y;
    slot.seq = prior.seq;
    if (prior.throttle_configured != unconfigured) {
        slot.throttle_configured = inherited;
        slot.throttle_ms = prior.throttle_ms;
        slot.delta_threshold = prior.delta_threshold;
    }
}

/// Whether a sample at (x, y) is sent; a sent one becomes the new reference
/// point. `current` is whether its handle is the committed render's own: that
/// render has then been composed, so a config still inherited is one it no
/// longer asks for. The defaults apply to a slot with no config; a configured
/// one gets what the app asked for, including 0 (raw) for either field.
pub fn due(slot: anytype, current: bool, now_ns: i64, x: f64, y: f64, default_throttle_ms: i32, default_delta: f64) bool {
    if (current and slot.throttle_configured == inherited) slot.throttle_configured = unconfigured;
    const has_config = slot.throttle_configured != unconfigured;
    const throttle_ms: i32 = if (has_config) slot.throttle_ms else default_throttle_ms;
    const delta: f64 = if (has_config) slot.delta_threshold else default_delta;

    if (slot.last_emit_ns > 0) {
        if (throttle_ms > 0 and @divTrunc(now_ns - slot.last_emit_ns, 1_000_000) < throttle_ms) return false;
        if (@abs(x - slot.last_x) + @abs(y - slot.last_y) < delta) return false;
    }

    slot.last_emit_ns = now_ns;
    slot.last_x = x;
    slot.last_y = y;
    slot.seq +%= 1;
    return true;
}

const testing = @import("std").testing;
const ms = 1_000_000;

const TestSlot = struct {
    throttle_configured: c_int = unconfigured,
    throttle_ms: c_int = 0,
    delta_threshold: f64 = 0,
    last_emit_ns: i64 = 0,
    last_x: f64 = 0,
    last_y: f64 = 0,
    seq: u64 = 0,
};

fn config(throttle_ms: c_int, delta: f64) TestSlot {
    return .{ .throttle_configured = configured, .throttle_ms = throttle_ms, .delta_threshold = delta };
}

fn dueAt(slot: *TestSlot, at_ms: i64, x: f64) bool {
    return due(slot, true, at_ms * ms, x, 0, 16, 1);
}

test "the first sample is sent, then one per interval" {
    var s = config(100, 0);
    try testing.expect(dueAt(&s, 1000, 1));
    try testing.expect(!dueAt(&s, 1099, 2));
    try testing.expect(dueAt(&s, 1100, 3));
    try testing.expectEqual(@as(u64, 2), s.seq);
}

test "a sample under delta is dropped however late, measured from the last sent one" {
    var s = config(0, 5);
    try testing.expect(dueAt(&s, 1, 10));
    try testing.expect(!dueAt(&s, 900, 14));
    try testing.expect(dueAt(&s, 901, 15));
}

test "a configured 0 is raw; an unconfigured slot takes the defaults" {
    var raw = config(0, 0);
    try testing.expect(dueAt(&raw, 1, 1));
    try testing.expect(dueAt(&raw, 1, 1));
    var plain = TestSlot{};
    try testing.expect(dueAt(&plain, 1, 1));
    try testing.expect(!dueAt(&plain, 16, 9));
    try testing.expect(dueAt(&plain, 17, 9));
}

test "a render after every sent event doesn't let the next sample through" {
    // Samples every 16 ms for a second; the handler renders on each one it gets.
    var slot = config(100, 0);
    var sent: usize = 0;
    var t: i64 = 1;
    while (t < 1000) : (t += 16) {
        if (!due(&slot, false, t * ms, @floatFromInt(t), 0, 16, 1)) continue;
        sent += 1;
        var next = TestSlot{};
        inherit(&next, &slot);
        slot = next;
    }
    try testing.expectEqual(@as(usize, 9), sent);
    try testing.expectEqual(@as(u64, 9), slot.seq);
}

test "a config the new render doesn't send again ends once its own handle is used" {
    const prior = config(500, 0);
    var s = TestSlot{};
    inherit(&s, &prior);
    s.last_emit_ns = 1000 * ms;
    // The tree isn't composed yet: events still carry the old handle.
    try testing.expect(!due(&s, false, 1100 * ms, 50, 0, 16, 1));
    try testing.expect(due(&s, true, 1100 * ms, 50, 0, 16, 1));
}

test "an unconfigured slot stays unconfigured across a render" {
    const prior = TestSlot{ .last_emit_ns = 5 };
    var s = TestSlot{};
    inherit(&s, &prior);
    try testing.expectEqual(unconfigured, s.throttle_configured);
    try testing.expectEqual(@as(i64, 5), s.last_emit_ns);
}
