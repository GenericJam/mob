//! When a hinge reading is sent to one subscribed screen (MOB-243, Android
//! MOB-635). Kept free of erts/JNI so `zig test` runs it on the host.
//! ios/mob_hinge_gate.h is the same rule for iOS; the two must agree. The rule
//! is decision 5 of decisions/2026-10-01-fold-aware-layouts.md:
//!
//! - A status change is sent at once. It is never held back or merged.
//! - Readings with the status unchanged (the angle moving) are sent at most
//!   once per throttle interval: the first at once, the rest held, and the
//!   newest held reading sent when the interval is up (the trailing edge), so
//!   the screen always ends on the angle the hinge stopped at. A held reading
//!   replaced by a newer one is a throttled drop.
//! - A reading equal to the last one sent is not sent again.

/// The fastest a screen can ask for, and the default: 16 ms, 60 Hz in mob's
/// throttle terms (Mob.Event.Throttle's :drag).
pub const min_throttle_ms: i32 = 16;

pub const Verdict = enum {
    /// Send this reading now.
    send,
    /// Held; call `due` after `Offer.wait_ns`.
    hold,
    /// The screen already has it.
    same,
};

pub const Offer = struct {
    verdict: Verdict,
    /// For `hold`: how long until the held reading is due.
    wait_ns: i64 = 0,
    /// A held reading was thrown away for this one (count it as a throttled drop).
    superseded: bool = false,
};

pub const Reading = struct {
    status: c_int,
    angle: f64,

    fn eql(a: Reading, b: Reading) bool {
        return a.status == b.status and a.angle == b.angle;
    }
};

pub const Due = union(enum) {
    /// The held reading, due now; it counts as sent.
    send: Reading,
    /// A reading is held and due in this many ns.
    wait: i64,
    /// Nothing held (or the held one turned out equal to the last one sent).
    none,
};

pub const Gate = struct {
    throttle_ns: i64,
    last: ?Reading = null,
    last_ns: i64 = 0,
    pending: ?Reading = null,

    pub fn init(throttle_ms: i32) Gate {
        return .{ .throttle_ns = @as(i64, throttle_ms) * 1_000_000 };
    }

    fn isLast(self: *const Gate, r: Reading) bool {
        const last = self.last orelse return false;
        return last.eql(r);
    }

    fn markSent(self: *Gate, now_ns: i64, r: Reading) void {
        self.last = r;
        self.last_ns = now_ns;
        self.pending = null;
    }

    /// When the held reading falls due, or null when none is held.
    pub fn dueAt(self: *const Gate) ?i64 {
        if (self.pending == null) return null;
        return self.last_ns + self.throttle_ns;
    }

    /// Offer the reading `r` taken at `now_ns`.
    pub fn offer(self: *Gate, now_ns: i64, r: Reading) Offer {
        if (self.pending == null and self.isLast(r)) return .{ .verdict = .same };
        const superseded = self.pending != null;
        const last = self.last orelse {
            self.markSent(now_ns, r);
            return .{ .verdict = .send, .superseded = superseded };
        };
        if (r.status != last.status or now_ns - self.last_ns >= self.throttle_ns) {
            // Back where it was while a reading was held: the held one is
            // stale and the screen already has this one.
            if (self.isLast(r)) {
                self.pending = null;
                return .{ .verdict = .same, .superseded = superseded };
            }
            self.markSent(now_ns, r);
            return .{ .verdict = .send, .superseded = superseded };
        }
        self.pending = r;
        return .{
            .verdict = .hold,
            .wait_ns = self.throttle_ns - (now_ns - self.last_ns),
            .superseded = superseded,
        };
    }

    /// The trailing edge, at `now_ns`.
    pub fn due(self: *Gate, now_ns: i64) Due {
        const held = self.pending orelse return .none;
        const elapsed = now_ns - self.last_ns;
        if (elapsed < self.throttle_ns) return .{ .wait = self.throttle_ns - elapsed };
        if (self.isLast(held)) {
            self.pending = null;
            return .none;
        }
        self.markSent(now_ns, held);
        return .{ .send = held };
    }
};

// ── Tests: test/native/hinge_gate_test.c's cases, against this port ─────────

const testing = @import("std").testing;

fn ms(n: i64) i64 {
    return n * 1_000_000;
}

const closed: c_int = 1;
const partially_open: c_int = 2;
const fully_open: c_int = 3;

fn at(status: c_int, angle: f64) Reading {
    return .{ .status = status, .angle = angle };
}

/// A sweep: one reading every `step_ms` for `duration_ms`, the angle growing,
/// the status fixed. Returns how many readings were sent at once plus at the
/// trailing edges, each fired when it falls due as mob_nif.zig's timer does,
/// and how many held readings a newer one replaced.
fn sweep(throttle_ms: i32, step_ms: i64, duration_ms: i64) struct { sent: i64, dropped: i64 } {
    var gate = Gate.init(throttle_ms);
    var sent: i64 = 0;
    var dropped: i64 = 0;
    var due_at: ?i64 = null;
    var t: i64 = 0;
    while (t <= duration_ms) : (t += step_ms) {
        const now = ms(t);
        if (due_at) |d| {
            if (now >= d) switch (gate.due(d)) {
                .send => {
                    sent += 1;
                    due_at = null;
                },
                .wait => |w| due_at = d + w,
                .none => due_at = null,
            };
        }
        const o = gate.offer(now, at(partially_open, 0.01 * @as(f64, @floatFromInt(t + 1))));
        if (o.superseded) dropped += 1;
        switch (o.verdict) {
            .send => sent += 1,
            .hold => if (due_at == null) {
                due_at = now + o.wait_ns;
            },
            .same => {},
        }
    }
    if (due_at) |d| {
        if (gate.due(d) == .send) sent += 1;
    }
    return .{ .sent = sent, .dropped = dropped };
}

test "the first reading goes at once; a repeat is not sent" {
    var gate = Gate.init(16);
    const first = gate.offer(ms(1000), at(closed, 0.0));
    try testing.expectEqual(Verdict.send, first.verdict);
    try testing.expect(!first.superseded);
    try testing.expectEqual(Verdict.same, gate.offer(ms(1100), at(closed, 0.0)).verdict);
}

test "a status change is never held; angle moves are held to the trailing edge" {
    var gate = Gate.init(16);
    _ = gate.offer(ms(1000), at(closed, 0.0));
    _ = gate.offer(ms(1100), at(closed, 0.0));
    try testing.expectEqual(Verdict.send, gate.offer(ms(1101), at(partially_open, 0.5)).verdict);

    const held = gate.offer(ms(1105), at(partially_open, 0.6));
    try testing.expectEqual(Verdict.hold, held.verdict);
    try testing.expectEqual(ms(12), held.wait_ns);
    try testing.expect(!held.superseded);

    const newer = gate.offer(ms(1110), at(partially_open, 0.7));
    try testing.expectEqual(Verdict.hold, newer.verdict);
    try testing.expect(newer.superseded);
    try testing.expectEqual(ms(7), newer.wait_ns);
    try testing.expectEqual(@as(?i64, ms(1117)), gate.dueAt());

    try testing.expectEqual(Due{ .wait = ms(5) }, gate.due(ms(1112)));
    try testing.expectEqual(Due{ .send = at(partially_open, 0.7) }, gate.due(ms(1117)));
    try testing.expectEqual(@as(Due, .none), gate.due(ms(1200)));
    try testing.expectEqual(@as(?i64, null), gate.dueAt());

    try testing.expectEqual(Verdict.send, gate.offer(ms(1133), at(partially_open, 0.8)).verdict);

    _ = gate.offer(ms(1140), at(partially_open, 0.9));
    const change = gate.offer(ms(1141), at(fully_open, 3.14));
    try testing.expectEqual(Verdict.send, change.verdict);
    try testing.expect(change.superseded);
    try testing.expectEqual(@as(Due, .none), gate.due(ms(1300)));
}

test "a hinge that moves away and back within the interval sends nothing more" {
    var gate = Gate.init(16);
    _ = gate.offer(ms(0), at(partially_open, 1.0));
    _ = gate.offer(ms(4), at(partially_open, 1.1));
    _ = gate.offer(ms(8), at(partially_open, 1.0));
    try testing.expectEqual(@as(Due, .none), gate.due(ms(16)));
}

test "back to the last reading sent after the interval: not sent, the held one dropped" {
    var gate = Gate.init(16);
    _ = gate.offer(ms(0), at(partially_open, 1.0));
    _ = gate.offer(ms(4), at(partially_open, 1.1));
    const back = gate.offer(ms(17), at(partially_open, 1.0));
    try testing.expectEqual(Verdict.same, back.verdict);
    try testing.expect(back.superseded);
    try testing.expectEqual(@as(Due, .none), gate.due(ms(40)));
}

test "a slower screen holds for its own interval" {
    var gate = Gate.init(100);
    _ = gate.offer(ms(0), at(partially_open, 1.0));
    const held = gate.offer(ms(50), at(partially_open, 1.1));
    try testing.expectEqual(Verdict.hold, held.verdict);
    try testing.expectEqual(ms(50), held.wait_ns);
}

test "rates: 120 Hz input reaches a 16 ms screen about 60 times a second, every reading accounted" {
    const fast = sweep(16, 8, 1000);
    try testing.expect(fast.sent >= 59 and fast.sent <= 64);
    try testing.expectEqual(@as(i64, 126), fast.sent + fast.dropped);

    const sixty = sweep(16, 17, 1000);
    try testing.expectEqual(@as(i64, 59), sixty.sent);
    try testing.expectEqual(@as(i64, 0), sixty.dropped);

    const slow = sweep(100, 8, 1000);
    try testing.expect(slow.sent >= 10 and slow.sent <= 12);
}

// ── Property (MOB-639) ──────────────────────────────────────────────────────
// Random readings at random times through one gate, the trailing edge fired as
// mob_nif.zig's timer does (sometimes late), checked against the rule at the
// top of this file. A failure prints the step; rerun the `test --seed=0x…`
// command `zig test` prints to replay that seed.

const std = @import("std");

const Sent = struct { ns: i64, r: Reading };

fn checkSend(gate: *const Gate, prev: ?Sent, now: i64, r: Reading) !Sent {
    if (prev) |p| {
        // Never the reading the screen already has.
        if (p.r.eql(r)) return error.SentRepeat;
        // Angle moves at most once per interval; only a status change skips it.
        if (p.r.status == r.status and now - p.ns < gate.throttle_ns) return error.SentTooSoon;
    }
    return .{ .ns = now, .r = r };
}

test "property: status changes go at once, angle moves at most once an interval, and the screen ends on the newest reading" {
    var prng = std.Random.DefaultPrng.init(testing.random_seed);
    const rand = prng.random();
    for (0..200) |run| {
        const throttle_ms: i32 = switch (rand.uintLessThan(u8, 3)) {
            0 => min_throttle_ms,
            1 => 60_000,
            else => rand.intRangeAtMost(i32, min_throttle_ms, 500),
        };
        var gate = Gate.init(throttle_ms);
        var sent: ?Sent = null;
        var newest: ?Reading = null;
        var timer: ?i64 = null;
        var now: i64 = rand.intRangeAtMost(i64, 0, ms(10_000));

        const steps = rand.intRangeAtMost(usize, 1, 60);
        for (0..steps) |step| {
            errdefer std.debug.print("\nfailing case: run {d}, step {d}, throttle {d} ms\n", .{ run, step, throttle_ms });
            // Time moves on by 0 (a burst), a fraction of the interval, or more.
            now += switch (rand.uintLessThan(u8, 4)) {
                0 => 0,
                1 => rand.intRangeAtMost(i64, 0, gate.throttle_ns),
                2 => rand.intRangeAtMost(i64, 0, ms(5)),
                else => rand.intRangeAtMost(i64, gate.throttle_ns, 3 * gate.throttle_ns),
            };
            // The trailing edge fires first when it fell due before this reading.
            if (timer) |t| if (t <= now) {
                const fired = if (rand.boolean()) t else rand.intRangeAtMost(i64, t, now);
                switch (gate.due(fired)) {
                    .send => |r| {
                        sent = try checkSend(&gate, sent, fired, r);
                        timer = null;
                    },
                    .wait => |w| {
                        if (w <= 0) return error.WaitNotPositive;
                        timer = fired + w;
                    },
                    .none => timer = null,
                }
            };

            // Few statuses and angles, so repeats and returns happen.
            const r = Reading{ .status = rand.intRangeAtMost(c_int, 1, 3), .angle = @floatFromInt(rand.uintLessThan(u8, 4)) };
            const status_changed = if (sent) |s| s.r.status != r.status else true;
            const o = gate.offer(now, r);
            newest = r;
            switch (o.verdict) {
                .send => sent = try checkSend(&gate, sent, now, r),
                .hold => {
                    if (status_changed) return error.StatusChangeHeld;
                    if (o.wait_ns <= 0 or o.wait_ns > gate.throttle_ns) return error.WaitOutOfRange;
                    if (timer == null) timer = now + o.wait_ns;
                },
                .same => if (!sent.?.r.eql(r)) return error.SameButNotLast,
            }
        }

        // Quiet: the timer fires, and the screen holds the newest reading.
        if (gate.dueAt()) |d| switch (gate.due(d)) {
            .send => |r| sent = try checkSend(&gate, sent, d, r),
            .wait => return error.NotDueAtDueAt,
            .none => {},
        };
        if (!sent.?.r.eql(newest.?)) {
            std.debug.print("\nfailing case: run {d}, throttle {d} ms: ended on {any}, newest {any}\n", .{ run, throttle_ms, sent.?.r, newest.? });
            return error.LastReadingLost;
        }
    }
}

test "the floor is 16 ms" {
    try testing.expectEqual(ms(16), Gate.init(min_throttle_ms).throttle_ns);
}
