//! Android's fold, in mob's terms (MOB-635). Kept free of erts/JNI so
//! `zig test` runs it on the host. The generated app's MobFold.kt hands
//! native what Jetpack WindowManager and the hinge-angle sensor report; this
//! turns it into `assigns.reserved_regions` (Mob.ReservedRegions) and the
//! `Mob.Hinge` reading. The answers to the open questions of decision 9 in
//! decisions/2026-10-01-fold-aware-layouts.md are recorded in its MOB-635
//! addendum; in short:
//!
//! - Each FoldingFeature is one `:division`, `active` its `isSeparating`. So
//!   a flat fold of a flexible screen is an inactive division and a
//!   half-opened one active, as iPhone Duo's fold is; a hinge between two
//!   panels is always separating, so always active. `occlusionType` is not
//!   carried: a fully occluding hinge is the frame's width.
//! - A flexible screen's fold is a line (bounds zero wide or zero high). Its
//!   `frame` is the band `fold_margin_dp` either side of the line, all of it
//!   margin, which is the shape iPhone Duo reports for its fold (40 pt wide,
//!   20 pt margins either side). A hinge's bounds have a width: its `frame`
//!   is those bounds, no margins. Every band is clipped to the window, and a
//!   line on or outside the window's edge (one side of split screen) is no
//!   region at all (MOB-636; the decision record's MOB-636 addendum). The
//!   screen root and `<Arrangement>` keep clear of `frame`.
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

/// How far a fold that is a line reserves either side of it, in dp: iPhone
/// Duo's margin either side of its fold, in the units its 20 pt are in.
pub const fold_margin_dp: f64 = 20;

/// A `:division` region, window-relative in dp. `frame` (x, y, w, h)
/// includes the margins, as Apple's does.
pub const Region = struct {
    x: f64,
    y: f64,
    w: f64,
    h: f64,
    margins: Margins = .{},
    active: bool,
};

/// How much of each edge of a region's frame is margin, in dp.
pub const Margins = struct {
    top: f64 = 0,
    right: f64 = 0,
    bottom: f64 = 0,
    left: f64 = 0,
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
/// (pixels per dp), the units Mob.Test.element_frames/1 reports on Android,
/// clipped to the window (`window_w` × `window_h` pixels): a band never
/// extends outside the window frame. A fold that is a line (zero wide or zero
/// high, a flexible screen's) is widened by `fold_margin_dp` either side, all
/// of it margin, and the margins are what is left of that after clipping. A
/// line on or outside the window's edge separates nothing in this window, and
/// a band with nothing left inside it covers nothing: both are null, no
/// region at all. A band with a width (a hinge between two panels) is its
/// bounds, clipped, no margins. A window size of 0 is unknown (an app whose
/// MobFold.kt predates MOB-636 doesn't pass it): bands are clipped only at the
/// window's top and left edges, and only a line at x or y ≤ 0 is dropped.
pub fn region(fold: Fold, density: f64, window_w: i32, window_h: i32) ?Region {
    const d = if (density > 0) density else 1.0;
    const unbounded = std.math.inf(f64);
    const ww = if (window_w > 0) @as(f64, @floatFromInt(window_w)) / d else unbounded;
    const wh = if (window_h > 0) @as(f64, @floatFromInt(window_h)) / d else unbounded;
    const left = @as(f64, @floatFromInt(fold.left)) / d;
    const top = @as(f64, @floatFromInt(fold.top)) / d;
    const right = @as(f64, @floatFromInt(fold.right)) / d;
    const bottom = @as(f64, @floatFromInt(fold.bottom)) / d;
    const m = fold_margin_dp;
    var margins = Margins{};
    var x0 = left;
    var x1 = right;
    var y0 = top;
    var y1 = bottom;
    if (left == right and bottom > top) {
        if (left <= 0 or left >= ww) return null;
        x0 = @max(0, left - m);
        x1 = @min(ww, left + m);
        margins = .{ .left = left - x0, .right = x1 - left };
    } else if (top == bottom and right > left) {
        if (top <= 0 or top >= wh) return null;
        y0 = @max(0, top - m);
        y1 = @min(wh, top + m);
        margins = .{ .top = top - y0, .bottom = y1 - top };
    }
    x0 = @max(0, x0);
    y0 = @max(0, y0);
    x1 = @min(ww, x1);
    y1 = @min(wh, y1);
    if (x1 <= x0 or y1 <= y0) return null;
    return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0, .margins = margins, .active = fold.separating };
}

/// The division the screen root and `<Arrangement>` keep clear of: the first
/// active one in Mob.ReservedRegions' order (top to bottom, then left to
/// right), which is the one `Enum.find(regions, & &1.active)` gives a screen.
/// Null while none is active (the device flat, or no fold).
pub fn activeDivision(regions: []const Region) ?Region {
    var found: ?Region = null;
    for (regions) |r| {
        if (!r.active) continue;
        if (found) |f| {
            if (r.y > f.y or (r.y == f.y and r.x >= f.x)) continue;
        }
        found = r;
    }
    return found;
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
    const r = region(flat, 2.4375, 2076, 2152).?;
    try testing.expect(!r.active);
    try testing.expect(region(half, 2.4375, 2076, 2152).?.active);
}

test "a fold that is a line is the band 20 dp either side of it, all margin, as Duo's is" {
    // Vertical: the line at x 425.846 dp, 882.872 dp long.
    const r = region(half, 2.4375, 2076, 2152).?;
    try testing.expectApproxEqAbs(@as(f64, 405.846), r.x, 0.001);
    try testing.expectEqual(@as(f64, 0), r.y);
    try testing.expectEqual(@as(f64, 40), r.w);
    try testing.expectApproxEqAbs(@as(f64, 882.872), r.h, 0.001);
    try testing.expectEqual(Margins{ .left = 20, .right = 20 }, r.margins);

    // Horizontal: the same device rotated.
    const rotated = Fold{ .left = 0, .top = 1038, .right = 2152, .bottom = 1038, .separating = true, .half_opened = true };
    const h = region(rotated, 2.4375, 2152, 2076).?;
    try testing.expectEqual(@as(f64, 0), h.x);
    try testing.expectApproxEqAbs(@as(f64, 405.846), h.y, 0.001);
    try testing.expectApproxEqAbs(@as(f64, 882.872), h.w, 0.001);
    try testing.expectEqual(@as(f64, 40), h.h);
    try testing.expectEqual(Margins{ .top = 20, .bottom = 20 }, h.margins);
}

test "a hinge between two panels is separating while flat: an active division its width wide, no margins" {
    const hinge = Fold{ .left = 1350, .top = 0, .right = 1434, .bottom = 1800, .separating = true, .half_opened = false };
    const r = region(hinge, 3.0, 2784, 1800).?;
    try testing.expectEqual(@as(f64, 450), r.x);
    try testing.expectEqual(@as(f64, 28), r.w);
    try testing.expectEqual(@as(f64, 600), r.h);
    try testing.expectEqual(Margins{}, r.margins);
    try testing.expect(r.active);
    try testing.expectEqual(Status.fully_open, status(&.{hinge}, true).?);
}

test "a line on or outside the window's edge separates nothing here: no region" {
    // A window 1000 x 2000 px at density 2 (500 x 1000 dp).
    const at_left = Fold{ .left = 0, .top = 0, .right = 0, .bottom = 2000, .separating = true, .half_opened = true };
    const at_right = Fold{ .left = 1000, .top = 0, .right = 1000, .bottom = 2000, .separating = true, .half_opened = true };
    const beyond = Fold{ .left = 1200, .top = 0, .right = 1200, .bottom = 2000, .separating = true, .half_opened = true };
    const at_top = Fold{ .left = 0, .top = 0, .right = 1000, .bottom = 0, .separating = true, .half_opened = true };
    const at_bottom = Fold{ .left = 0, .top = 2000, .right = 1000, .bottom = 2000, .separating = true, .half_opened = true };
    try testing.expectEqual(@as(?Region, null), region(at_left, 2.0, 1000, 2000));
    try testing.expectEqual(@as(?Region, null), region(at_right, 2.0, 1000, 2000));
    try testing.expectEqual(@as(?Region, null), region(beyond, 2.0, 1000, 2000));
    try testing.expectEqual(@as(?Region, null), region(at_top, 2.0, 1000, 2000));
    try testing.expectEqual(@as(?Region, null), region(at_bottom, 2.0, 1000, 2000));
}

test "a line near the window's edge keeps the part of its band inside the window" {
    // The line at x 5 dp: the band 0..25, 5 dp of margin left of it, 20 right.
    const near_left = Fold{ .left = 10, .top = 0, .right = 10, .bottom = 2000, .separating = true, .half_opened = true };
    const l = region(near_left, 2.0, 1000, 2000).?;
    try testing.expectEqual(@as(f64, 0), l.x);
    try testing.expectEqual(@as(f64, 25), l.w);
    try testing.expectEqual(Margins{ .left = 5, .right = 20 }, l.margins);

    // The line at W - 5 dp (495): the band 475..500.
    const near_right = Fold{ .left = 990, .top = 0, .right = 990, .bottom = 2000, .separating = true, .half_opened = true };
    const r = region(near_right, 2.0, 1000, 2000).?;
    try testing.expectEqual(@as(f64, 475), r.x);
    try testing.expectEqual(@as(f64, 25), r.w);
    try testing.expectEqual(Margins{ .left = 20, .right = 5 }, r.margins);

    // A line longer than the window is cut to it.
    const long = Fold{ .left = 500, .top = -400, .right = 500, .bottom = 2400, .separating = true, .half_opened = true };
    const c = region(long, 2.0, 1000, 2000).?;
    try testing.expectEqual(@as(f64, 0), c.y);
    try testing.expectEqual(@as(f64, 1000), c.h);
}

test "a hinge is clipped to the window, and one wholly outside it is no region" {
    const partly = Fold{ .left = 960, .top = 0, .right = 1060, .bottom = 2000, .separating = true, .half_opened = false };
    const p = region(partly, 2.0, 1000, 2000).?;
    try testing.expectEqual(@as(f64, 480), p.x);
    try testing.expectEqual(@as(f64, 20), p.w);
    try testing.expectEqual(Margins{}, p.margins);

    const outside = Fold{ .left = 1100, .top = 0, .right = 1200, .bottom = 2000, .separating = true, .half_opened = false };
    try testing.expectEqual(@as(?Region, null), region(outside, 2.0, 1000, 2000));
}

test "an unknown window size (an older MobFold.kt) clips only at the top and left edges" {
    const r = region(half, 2.4375, 0, 0).?;
    try testing.expectApproxEqAbs(@as(f64, 405.846), r.x, 0.001);
    try testing.expectEqual(@as(f64, 40), r.w);
    try testing.expectEqual(Margins{ .left = 20, .right = 20 }, r.margins);
    // Near the left edge it is still clipped there; on it, still dropped.
    const near_left = Fold{ .left = 10, .top = 0, .right = 10, .bottom = 2000, .separating = true, .half_opened = true };
    try testing.expectEqual(@as(f64, 25), region(near_left, 2.0, 0, 0).?.w);
    const at_left = Fold{ .left = 0, .top = 0, .right = 0, .bottom = 2000, .separating = true, .half_opened = true };
    try testing.expectEqual(@as(?Region, null), region(at_left, 2.0, 0, 0));
}

test "activeDivision: the first active one, top to bottom then left to right; none while flat" {
    try testing.expectEqual(@as(?Region, null), activeDivision(&.{}));
    try testing.expectEqual(@as(?Region, null), activeDivision(&.{region(flat, 2.4375, 2076, 2152).?}));
    const a = Region{ .x = 500, .y = 0, .w = 40, .h = 800, .active = true };
    const b = Region{ .x = 100, .y = 0, .w = 40, .h = 800, .active = true };
    const c = Region{ .x = 0, .y = 300, .w = 900, .h = 40, .active = true };
    const off = Region{ .x = 0, .y = 0, .w = 40, .h = 800, .active = false };
    try testing.expectEqual(b, activeDivision(&.{ off, a, b }).?);
    try testing.expectEqual(b, activeDivision(&.{ c, a, b }).?);
    try testing.expectEqual(c, activeDivision(&.{ c, off }).?);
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

// ── Properties (MOB-639) ────────────────────────────────────────────────────
// Each runs `property_runs` generated cases from the test runner's seed. A
// failure prints the case; rerun the `test --seed=0x…` command `zig test`
// prints to replay that seed.

const property_runs = 500;

// Edge values a quarter of the time, so every run sees plenty of them.
const edge_coords = [_]i32{ 0, 1, -1, 10, 999, 1000, 1001, 1038, 2152, std.math.maxInt(i32), std.math.minInt(i32) };
const edge_densities = [_]f64{ 1.0, 2.0, 2.4375, 2.625, 3.0, 0.75, 0.0, -1.0, std.math.inf(f64), std.math.nan(f64) };

fn genCoord(r: std.Random) i32 {
    return switch (r.uintLessThan(u8, 4)) {
        0 => edge_coords[r.uintLessThan(usize, edge_coords.len)],
        1 => r.int(i32),
        else => r.intRangeAtMost(i32, -500, 3000),
    };
}

fn genDensity(r: std.Random) f64 {
    return if (r.boolean()) edge_densities[r.uintLessThan(usize, edge_densities.len)] else 0.5 + r.float(f64) * 4.0;
}

// A window of 0 (or less) is an unknown size.
fn genWindow(r: std.Random) i32 {
    return switch (r.uintLessThan(u8, 4)) {
        0 => 0,
        1 => genCoord(r),
        else => r.intRangeAtMost(i32, 1, 3000),
    };
}

// A line (a flexible screen's fold, vertical or horizontal) half the time,
// otherwise any bounds: a hinge, a point, inverted bounds.
fn genFold(r: std.Random) Fold {
    const a = genCoord(r);
    const b = genCoord(r);
    const c = genCoord(r);
    return switch (r.uintLessThan(u8, 3)) {
        0 => .{ .left = a, .top = b, .right = a, .bottom = c, .separating = r.boolean(), .half_opened = r.boolean() },
        1 => .{ .left = b, .top = a, .right = c, .bottom = a, .separating = r.boolean(), .half_opened = r.boolean() },
        else => .{ .left = a, .top = b, .right = c, .bottom = genCoord(r), .separating = r.boolean(), .half_opened = r.boolean() },
    };
}

fn printCase(fold: Fold, density: f64, w: i32, h: i32) void {
    std.debug.print("\nfailing case: region(.{{ .left = {d}, .top = {d}, .right = {d}, .bottom = {d}, .separating = {}, .half_opened = {} }}, {d}, {d}, {d})\n", .{ fold.left, fold.top, fold.right, fold.bottom, fold.separating, fold.half_opened, density, w, h });
}

// Floating-point slack for sums like x + w against the window's edge.
fn near(a: f64, b: f64) bool {
    return @abs(a - b) <= 1e-9 * @max(1.0, @max(@abs(a), @abs(b)));
}

fn le(a: f64, b: f64) bool {
    return a <= b or near(a, b);
}

/// region/4's contract (its doc comment and Mob.ReservedRegions'): a band
/// never extends outside the window frame; a line's margins are what is left
/// of fold_margin_dp either side of it, and the line sits at x + left margin
/// (y + top margin); a hinge is its bounds clipped, no margins; content kept
/// clear of the frame is clear of the fold itself; `active` is the fold's
/// isSeparating.
fn checkRegion(fold: Fold, density: f64, window_w: i32, window_h: i32) !void {
    const d = if (density > 0) density else 1.0;
    const inf = std.math.inf(f64);
    const ww = if (window_w > 0) @as(f64, @floatFromInt(window_w)) / d else inf;
    const wh = if (window_h > 0) @as(f64, @floatFromInt(window_h)) / d else inf;
    const left = @as(f64, @floatFromInt(fold.left)) / d;
    const top = @as(f64, @floatFromInt(fold.top)) / d;
    const right = @as(f64, @floatFromInt(fold.right)) / d;
    const bottom = @as(f64, @floatFromInt(fold.bottom)) / d;
    const vertical_line = left == right and bottom > top;
    const horizontal_line = top == bottom and right > left;

    // The fold's own extent inside the window, which the frame must cover.
    const in_x0 = @max(0, left);
    const in_x1 = @min(ww, right);
    const in_y0 = @max(0, top);
    const in_y1 = @min(wh, bottom);

    const maybe = region(fold, density, window_w, window_h);
    const r = maybe orelse {
        // Dropped only when it separates nothing in this window: a line on or
        // outside the window's edge or wholly beyond its ends, or bounds
        // with nothing inside the window.
        if (vertical_line) {
            if (left > 0 and left < ww and in_y1 > in_y0) return error.LineInsideWindowDropped;
        } else if (horizontal_line) {
            if (top > 0 and top < wh and in_x1 > in_x0) return error.LineInsideWindowDropped;
        } else if (in_x1 > in_x0 and in_y1 > in_y0) {
            return error.HingeInsideWindowDropped;
        }
        return;
    };

    if (r.active != fold.separating) return error.ActiveIsNotSeparating;

    // Inside the window, and not empty.
    if (!(r.w > 0 and r.h > 0)) return error.EmptyRegion;
    if (r.x < 0 or r.y < 0) return error.OutsideWindow;
    if (!le(r.x + r.w, ww) or !le(r.y + r.h, wh)) return error.OutsideWindow;

    const m = r.margins;
    if (m.top < 0 or m.right < 0 or m.bottom < 0 or m.left < 0) return error.NegativeMargin;

    if (vertical_line) {
        if (m.top != 0 or m.bottom != 0) return error.WrongMarginAxis;
        if (!le(m.left, fold_margin_dp) or !le(m.right, fold_margin_dp)) return error.MarginTooWide;
        if (!near(m.left + m.right, r.w)) return error.FrameIsNotAllMargin;
        if (!near(r.x + m.left, left)) return error.LineNotAtMargin;
        // A line well inside the window keeps its whole band.
        if (left >= fold_margin_dp and left + fold_margin_dp <= ww and !(near(m.left, fold_margin_dp) and near(m.right, fold_margin_dp)))
            return error.BandCutInsideWindow;
    } else if (horizontal_line) {
        if (m.left != 0 or m.right != 0) return error.WrongMarginAxis;
        if (!le(m.top, fold_margin_dp) or !le(m.bottom, fold_margin_dp)) return error.MarginTooWide;
        if (!near(m.top + m.bottom, r.h)) return error.FrameIsNotAllMargin;
        if (!near(r.y + m.top, top)) return error.LineNotAtMargin;
        if (top >= fold_margin_dp and top + fold_margin_dp <= wh and !(near(m.top, fold_margin_dp) and near(m.bottom, fold_margin_dp)))
            return error.BandCutInsideWindow;
    } else {
        if (!std.meta.eql(m, Margins{})) return error.HingeHasMargins;
    }

    // Content kept clear of the frame is clear of the fold: the frame covers
    // the fold's extent inside the window (for a line, the line itself).
    if (vertical_line) {
        if (!(le(r.x, left) and le(left, r.x + r.w))) return error.FrameMissesFold;
    } else if (!(le(r.x, in_x0) and le(in_x1, r.x + r.w))) return error.FrameMissesFold;
    if (horizontal_line) {
        if (!(le(r.y, top) and le(top, r.y + r.h))) return error.FrameMissesFold;
    } else if (!(le(r.y, in_y0) and le(in_y1, r.y + r.h))) return error.FrameMissesFold;
}

test "property: a region stays inside the window, covers its fold, and is dropped only when it separates nothing" {
    var prng = std.Random.DefaultPrng.init(testing.random_seed);
    const r = prng.random();
    for (0..property_runs) |_| {
        const fold = genFold(r);
        const density = genDensity(r);
        const w = genWindow(r);
        const h = genWindow(r);
        checkRegion(fold, density, w, h) catch |err| {
            printCase(fold, density, w, h);
            return err;
        };
    }
}

test "property: activeDivision is the first active region in Mob.ReservedRegions' order, none without one" {
    var prng = std.Random.DefaultPrng.init(testing.random_seed);
    const r = prng.random();
    for (0..property_runs) |_| {
        var buf: [max_folds]Region = undefined;
        const n = r.uintAtMost(usize, max_folds);
        for (buf[0..n]) |*reg| {
            // Few distinct coordinates, so ties in y and x happen.
            reg.* = .{
                .x = @floatFromInt(r.uintLessThan(u8, 3) * 100),
                .y = @floatFromInt(r.uintLessThan(u8, 3) * 100),
                .w = 40,
                .h = @floatFromInt(r.intRangeAtMost(u16, 1, 900)),
                .active = r.boolean(),
            };
        }
        const regions = buf[0..n];

        // The oracle: Mob.ReservedRegions.sort/1 is a stable sort by {y, x},
        // and a screen takes `Enum.find(regions, & &1.active)`.
        var sorted: [max_folds]Region = undefined;
        @memcpy(sorted[0..n], regions);
        std.sort.insertion(Region, sorted[0..n], {}, struct {
            fn lessThan(_: void, a: Region, b: Region) bool {
                return a.y < b.y or (a.y == b.y and a.x < b.x);
            }
        }.lessThan);
        var expected: ?Region = null;
        for (sorted[0..n]) |reg| {
            if (reg.active) {
                expected = reg;
                break;
            }
        }

        const got = activeDivision(regions);
        if (!std.meta.eql(expected, got)) {
            std.debug.print("\nfailing case: activeDivision({any})\n", .{regions});
            return error.WrongActiveDivision;
        }
    }
}

test "the status values are the atoms Mob.Hinge knows" {
    try testing.expectEqualStrings("closed", Status.closed.atomName());
    try testing.expectEqualStrings("partially_open", Status.partially_open.atomName());
    try testing.expectEqualStrings("fully_open", Status.fully_open.atomName());
}
