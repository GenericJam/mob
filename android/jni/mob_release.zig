//! Release-build detection for Android (MOB-510), kept free of erts/JNI so
//! `zig test` can run it on the host.
//!
//! iOS knows at compile time: `mix mob.release` builds with -DMOB_RELEASE. On
//! Android, debug and release APKs link the same `lib<app>.so` (`mix mob.release
//! --android` runs the `mix mob.deploy --native` build), so the launcher decides
//! at runtime from the APK itself. A release APK is non-debuggable, and it has
//! to be: `mix mob.deploy` pushes BEAMs with `run-as`, which only works on a
//! debuggable app. mob_init_runtime exports MOB_RELEASE=1 for a non-debuggable
//! app before the BEAM starts. Mob.Dist.release_mode?/0 then keeps
//! distribution and EPMD off, and nifLoad leaves the test harness unbound.

const std = @import("std");

/// android.content.pm.ApplicationInfo.FLAG_DEBUGGABLE.
pub const FLAG_DEBUGGABLE: i32 = 1 << 1;

/// Whether an app with these ApplicationInfo.flags is a release build.
pub fn isReleaseBuild(app_info_flags: i32) bool {
    return app_info_flags & FLAG_DEBUGGABLE == 0;
}

/// Whether the test harness may be bound, given getenv("MOB_RELEASE"). Uses
/// the same rule as Mob.Dist.release_mode?/0: only the exact value "1" counts
/// as release, so the BEAM and the NIF never disagree.
pub fn harnessEnabled(mob_release: ?[*:0]const u8) bool {
    const v = mob_release orelse return true;
    return !std.mem.eql(u8, std.mem.span(v), "1");
}

const testing = std.testing;

test "a non-debuggable app is a release build" {
    try testing.expect(isReleaseBuild(0));
    // FLAG_HAS_CODE | FLAG_ALLOW_BACKUP | FLAG_HARDWARE_ACCELERATED and others
    // that a shipped app carries don't make it debuggable.
    try testing.expect(isReleaseBuild(@as(i32, 0x2000_0000) | (1 << 2) | (1 << 15)));
}

test "a debuggable app is not, whatever else is set" {
    try testing.expect(!isReleaseBuild(FLAG_DEBUGGABLE));
    try testing.expect(!isReleaseBuild(FLAG_DEBUGGABLE | (1 << 2) | (1 << 15)));
    try testing.expect(!isReleaseBuild(-1));
}

test "the harness is on unless MOB_RELEASE is exactly 1" {
    try testing.expect(harnessEnabled(null));
    try testing.expect(harnessEnabled(""));
    try testing.expect(harnessEnabled("0"));
    try testing.expect(harnessEnabled("true"));
    try testing.expect(harnessEnabled("10"));
    try testing.expect(!harnessEnabled("1"));
}
