//! Maps Android BatteryManager readings to the `Mob.Device` battery contract
//! (`{:unplugged | :charging | :full | :unknown, 0..100 | -1}`), matching iOS.
//! Kept free of JNI/libc so `zig test` runs it on the host.

/// BatteryManager.BATTERY_PROPERTY_CAPACITY (API 21).
pub const property_capacity: i32 = 4;
/// BatteryManager.BATTERY_PROPERTY_STATUS (API 26; Mob's minSdk is 28).
pub const property_status: i32 = 6;

/// BatteryManager.BATTERY_STATUS_* → Mob battery-state atom name.
/// NOT_CHARGING almost always means "plugged in, charging paused" (adaptive
/// charging, charge limits, thermal hold); iOS reports a plugged-in, not-full
/// battery as `.charging`, so it maps to "charging" too.
pub fn stateAtom(status: i32) [*:0]const u8 {
    return switch (status) {
        2, 4 => "charging", // BATTERY_STATUS_CHARGING, NOT_CHARGING
        3 => "unplugged", // BATTERY_STATUS_DISCHARGING
        5 => "full", // BATTERY_STATUS_FULL
        else => "unknown", // BATTERY_STATUS_UNKNOWN, unsupported (MIN_VALUE)
    };
}

/// getIntProperty(CAPACITY) → percent, or -1 when the device doesn't report
/// it (Integer.MIN_VALUE) or the BatteryManager lookup failed.
pub fn percent(capacity: i32) i32 {
    return if (capacity >= 0 and capacity <= 100) capacity else -1;
}

const std = @import("std");

test "status mapping" {
    try std.testing.expectEqualStrings("charging", std.mem.span(stateAtom(2)));
    try std.testing.expectEqualStrings("unplugged", std.mem.span(stateAtom(3)));
    try std.testing.expectEqualStrings("charging", std.mem.span(stateAtom(4)));
    try std.testing.expectEqualStrings("full", std.mem.span(stateAtom(5)));
    try std.testing.expectEqualStrings("unknown", std.mem.span(stateAtom(1)));
    try std.testing.expectEqualStrings("unknown", std.mem.span(stateAtom(std.math.minInt(i32))));
}

test "percent bounds" {
    try std.testing.expectEqual(@as(i32, 0), percent(0));
    try std.testing.expectEqual(@as(i32, 57), percent(57));
    try std.testing.expectEqual(@as(i32, 100), percent(100));
    try std.testing.expectEqual(@as(i32, -1), percent(std.math.minInt(i32)));
    try std.testing.expectEqual(@as(i32, -1), percent(101));
}
