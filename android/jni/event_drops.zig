//! Native events the bridge dropped instead of delivering (MOB-512), counted by
//! kind and reason. Kept free of erts/JNI so `zig test` can run it on the host.
//! ios/mob_event_drops.h is the same table for iOS; the names and their order
//! must agree, since `:mob_nif.dropped_events/0` reports them as atoms on both.
//!
//! The counters are process-wide and only ever grow (until `reset`), so a test
//! reads them before and after driving the UI and compares.

const std = @import("std");

/// What was dropped. Several native senders share one kind: every
/// `scroll_*`/`top_reached`/`scrolled_past` semantic event is `scroll`, every
/// swipe direction is `swipe`, press_in and press_out are `press`.
pub const Kind = enum(u8) {
    tap,
    press,
    long_press,
    double_tap,
    swipe,
    change,
    focus,
    blur,
    submit,
    select,
    dismiss,
    compose,
    scroll,
    drag,
    pinch,
    rotate,
    pointer_move,
    touch,
    component,
    /// A hinge reading a screen's throttle dropped (MOB-243). Android sends
    /// no hinge readings yet, so it never counts one.
    hinge,
};

/// Why it was dropped.
///
/// * `stale_handle`: the handle (or touch token) no longer resolves. It was
///   minted by an earlier render and its slot now holds another pid or tag, or
///   the node has left the tree.
/// * `no_handler`: the handle is the "no handler" sentinel (<= 0), which
///   register_tap hands out when its table is full.
/// * `throttled`: a high-frequency sample the node's throttle/delta gate
///   discarded by design.
/// * `no_slot`: every press/touch slot was in use.
pub const Reason = enum(u8) {
    stale_handle,
    no_handler,
    throttled,
    no_slot,
};

pub const kind_count = @typeInfo(Kind).@"enum".field_names.len;
pub const reason_count = @typeInfo(Reason).@"enum".field_names.len;

// usize, not u64: armeabi-v7a has no 64-bit atomics. 2^32 drops is over a year
// of throttled samples at 120 Hz, and a wrap only skews a before/after delta.
var counts: [kind_count][reason_count]usize = @splat(@splat(0));

/// The reason a handle that did not resolve was dropped for.
pub fn unresolved(handle: i32) Reason {
    return if (handle <= 0) .no_handler else .stale_handle;
}

/// Count one drop. Lock-free: senders call this from the UI thread and from
/// gesture callbacks, sometimes while holding the tap mutex.
pub fn record(kind: Kind, reason: Reason) void {
    _ = @atomicRmw(usize, &counts[@backingInt(kind)][@backingInt(reason)], .Add, 1, .monotonic);
}

pub fn count(kind: Kind, reason: Reason) usize {
    return @atomicLoad(usize, &counts[@backingInt(kind)][@backingInt(reason)], .monotonic);
}

pub fn reset() void {
    for (&counts) |*row| {
        for (row) |*cell| @atomicStore(usize, cell, 0, .monotonic);
    }
}

test "drops are counted per kind and reason, independently" {
    reset();
    record(.tap, .stale_handle);
    record(.tap, .stale_handle);
    record(.drag, .throttled);
    record(.tap, .no_handler);

    try std.testing.expectEqual(@as(usize, 2), count(.tap, .stale_handle));
    try std.testing.expectEqual(@as(usize, 1), count(.tap, .no_handler));
    try std.testing.expectEqual(@as(usize, 1), count(.drag, .throttled));
    try std.testing.expectEqual(@as(usize, 0), count(.drag, .stale_handle));
    try std.testing.expectEqual(@as(usize, 0), count(.hinge, .no_slot));
}

test "reset zeroes every counter, including the last kind and reason" {
    record(.hinge, .no_slot);
    record(.tap, .stale_handle);
    reset();
    for (0..kind_count) |k| {
        for (0..reason_count) |r| {
            try std.testing.expectEqual(@as(usize, 0), count(@fromBackingInt(@intCast(k)), @fromBackingInt(@intCast(r))));
        }
    }
}

test "a non-positive handle is the no-handler sentinel, anything else is stale" {
    try std.testing.expectEqual(Reason.no_handler, unresolved(-1));
    try std.testing.expectEqual(Reason.no_handler, unresolved(0));
    try std.testing.expectEqual(Reason.stale_handle, unresolved(1));
    try std.testing.expectEqual(Reason.stale_handle, unresolved(std.math.maxInt(i32)));
}
