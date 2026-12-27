//! Android's fold, in mob's terms (MOB-635). Kept free of erts/JNI so
//! `zig test` runs it on the host. The generated app's MobFold.kt hands
//! native what Jetpack WindowManager and the hinge-angle sensor report; this
//! turns it into `assigns.reserved_regions` (Mob.ReservedRegions) and the
//! `Mob.Hinge` reading. The answers to the open questions of decision 9 in
//! decisions/2026-10-01-fold-aware-layouts.md are recorded in its MOB-635
//! addendum; in short:
//!
//! - Each FoldingFeature is one `:division`, `frame` its bounds in dp, no
//!   margins, `active` its `isSeparating`. So a flat fold of a flexible
//!   screen is an inactive division and a half-opened one active, as iPhone
//!   Duo's fold is; a hinge between two panels is always separating, so
//!   always active. `occlusionType` is not carried: a fully occluding hinge
//!   is the frame's width (a flexible fold's bounds are zero wide).
//! - The hinge status is FoldingFeature.State (FLAT → `:fully_open`,
//!   HALF_OPENED → `:partially_open`), `:closed` when a window that fills a
//!   foldable's default display has no fold (the fold is on the inner panel,
//!   and a window filling the inner panel always reports it, so this is the
//!   cover display), and no reading at all otherwise (a window beside the
//!   fold in split screen, letterboxed, or on another display).
//! - The angle is the hinge-angle sensor's. A device without one has no
//!   hinge reading: `Mob.Hinge.current/1` is nil and nothing is sent, and its
//!   fold still reaches `assigns.reserved_regions`.

const std = @import("std");

/// One FoldingFeature as MobFold.kt packs it: bounds in window pixels.
pub const Fold = struct {
    left: i32,
    top: i32,
    right: i32,
    bottom: i32,
    separating: bool,
    half_opened: bool,
};

/// Ints per fold in the array MobFold.kt passes: left, top, right, bottom,
/// isSeparating (0/1), state == HALF_OPENED (0/1).
pub const ints_per_fold = 6;

/// At most this many folds are kept; a device with more reports the first.
pub const max_folds = 4;

/// A `:division` region, window-relative in dp. Margins are always zero.
pub const Region = struct {
    x: f64,
    y: f64,
    w: f64,
    h: f64,
    active: bool,
};

/// Mob.Hinge's statuses; the values match ios/mob_hinge_gate.h's callers.
pub const Status = enum(c_int) {
    closed = 1,
    partially_open = 2,
    fully_open = 3,

    pub fn atomName(self: Status) [:0]const u8 {
        return switch (self) {
            .closed => "closed",
            .partially_open => "partially_open",
            .fully_open => "fully_open",
        };
    }
};

pub const Reading = struct {
    status: Status,
    radians: f64,
};

/// Unpack MobFold.kt's array into `out`; returns how many folds it held, at
/// most `max_folds`. A trailing partial fold is ignored.
pub fn unpack(ints: []const i32, out: *[max_folds]Fold) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i + ints_per_fold <= ints.len and n < max_folds) : (i += ints_per_fold) {
        out[n] = .{
            .left = ints[i],
            .top = ints[i + 1],
            .right = ints[i + 2],
            .bottom = ints[i + 3],
            .separating = ints[i + 4] != 0,
            .half_opened = ints[i + 5] != 0,
        };
        n += 1;
    }
    return n;
}

/// The fold as a `:division`: its bounds divided by the display density
/// (pixels per dp), the units Mob.Test.element_frames/1 reports on Android.
pub fn region(fold: Fold, density: f64) Region {
    const d = if (density > 0) density else 1.0;
    return .{
        .x = @as(f64, @floatFromInt(fold.left)) / d,
        .y = @as(f64, @floatFromInt(fold.top)) / d,
        .w = @as(f64, @floatFromInt(fold.right - fold.left)) / d,
        .h = @as(f64, @floatFromInt(fold.bottom - fold.top)) / d,
        .active = fold.separating,
    };
}

/// The hinge status, or null when this window can't tell. `fills_display`:
/// the window covers the whole default display (not split screen, not
/// letterboxed, not a secondary display).
pub fn status(folds: []const Fold, fills_display: bool) ?Status {
    if (folds.len == 0) return if (fills_display) .closed else null;
    for (folds) |f| {
        if (f.half_opened) return .partially_open;
    }
    return .fully_open;
}

/// The window's hinge reading: its status and the sensor's angle, or null
/// without both. `angle_degrees` is null on a device with no hinge sensor (or
/// before its first event since the activity started). Android's sensor may
/// report up to 360° (a device that folds back on itself); mob's contract is
/// 0° closed to 180° fully open, so the angle is clamped to that range.
pub fn reading(folds: []const Fold, fills_display: bool, angle_degrees: ?f64) ?Reading {
    const degrees = angle_degrees orelse return null;
    const s = status(folds, fills_display) orelse return null;
    return .{ .status = s, .radians = std.math.clamp(degrees, 0.0, 180.0) * std.math.pi / 180.0 };
}

// ── Tests ───────────────────────────────────────────────────────────────────

const testing = std.testing;

// What the Pixel 9 Pro Fold emulator (API 36) reports for its inner display,
// 2076x2152 px at density 2.4375, held in portrait: a vertical fold down the
// middle, zero pixels wide.
const flat = Fold{ .left = 1038, .top = 0, .right = 1038, .bottom = 2152, .separating = false, .half_opened = false };
const half = Fold{ .left = 1038, .top = 0, .right = 1038, .bottom = 2152, .separating = true, .half_opened = true };

test "a flat fold is an inactive division, a half-opened one active, in dp" {
    const r = region(flat, 2.4375);
    try testing.expectApproxEqAbs(@as(f64, 425.846), r.x, 0.001);
    try testing.expectEqual(@as(f64, 0), r.y);
    try testing.expectEqual(@as(f64, 0), r.w);
    try testing.expectApproxEqAbs(@as(f64, 882.872), r.h, 0.001);
    try testing.expect(!r.active);
    try testing.expect(region(half, 2.4375).active);
}

test "a hinge between two panels is separating while flat: an active division its width wide" {
    const hinge = Fold{ .left = 1350, .top = 0, .right = 1434, .bottom = 1800, .separating = true, .half_opened = false };
    const r = region(hinge, 3.0);
    try testing.expectEqual(@as(f64, 450), r.x);
    try testing.expectEqual(@as(f64, 28), r.w);
    try testing.expect(r.active);
    try testing.expectEqual(Status.fully_open, status(&.{hinge}, true).?);
}

test "status: the fold's state, closed on a full-display window with no fold, else none" {
    try testing.expectEqual(Status.fully_open, status(&.{flat}, true).?);
    try testing.expectEqual(Status.partially_open, status(&.{half}, true).?);
    try testing.expectEqual(Status.partially_open, status(&.{ flat, half }, true).?);
    try testing.expectEqual(Status.closed, status(&.{}, true).?);
    // Split screen, letterboxed, or on another display: the window can't tell.
    try testing.expectEqual(@as(?Status, null), status(&.{}, false));
    // A fold in a window that doesn't fill the display is still the fold's state.
    try testing.expectEqual(Status.partially_open, status(&.{half}, false).?);
}

test "reading: needs the angle, converted to radians" {
    const r = reading(&.{half}, true, 90.0).?;
    try testing.expectEqual(Status.partially_open, r.status);
    try testing.expectApproxEqAbs(std.math.pi / 2.0, r.radians, 1e-12);
    try testing.expectEqual(@as(f64, std.math.pi), reading(&.{flat}, true, 180.0).?.radians);
    try testing.expectEqual(@as(?Reading, null), reading(&.{half}, true, null));
    try testing.expectEqual(@as(?Reading, null), reading(&.{}, false, 0.0));
    try testing.expectEqual(Status.closed, reading(&.{}, true, 0.0).?.status);
}

test "reading: an angle past 180 (a 360° hinge) is clamped to the contract's range" {
    try testing.expectEqual(@as(f64, std.math.pi), reading(&.{flat}, true, 270.0).?.radians);
    try testing.expectEqual(@as(f64, 0), reading(&.{}, true, -1.0).?.radians);
}

test "unpack: six ints a fold, at most max_folds, a partial tail ignored" {
    var out: [max_folds]Fold = undefined;
    const ints = [_]i32{ 1038, 0, 1038, 2152, 1, 1, 7, 7 };
    try testing.expectEqual(@as(usize, 1), unpack(&ints, &out));
    try testing.expectEqual(half, out[0]);

    var many: [ints_per_fold * (max_folds + 1)]i32 = @splat(0);
    try testing.expectEqual(@as(usize, max_folds), unpack(&many, &out));
    try testing.expectEqual(@as(usize, 0), unpack(&.{}, &out));
}

test "the status values are the atoms Mob.Hinge knows" {
    try testing.expectEqualStrings("closed", Status.closed.atomName());
    try testing.expectEqualStrings("partially_open", Status.partially_open.atomName());
    try testing.expectEqualStrings("fully_open", Status.fully_open.atomName());
}
