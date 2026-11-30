//! Tests for server/clock.zig: the wall clock and the Codex time zone (call 19).

const std = @import("std");
const clock = @import("clock.zig");

const testing = std.testing;
const Map = std.process.Environ.Map;

test "utcOffsetMinutes honours the override" {
    var env = Map.init(testing.allocator);
    defer env.deinit();
    try env.put("PLEROMA_TZ_OFFSET", "-360");
    try testing.expectEqual(@as(i16, -360), clock.utcOffsetMinutes(&env));
}

test "a malformed override falls back to the machine's offset" {
    var empty = Map.init(testing.allocator);
    defer empty.deinit();
    var env = Map.init(testing.allocator);
    defer env.deinit();
    try env.put("PLEROMA_TZ_OFFSET", "soon");
    try testing.expectEqual(clock.utcOffsetMinutes(&empty), clock.utcOffsetMinutes(&env));
    try env.put("PLEROMA_TZ_OFFSET", "99999");
    try testing.expectEqual(clock.utcOffsetMinutes(&empty), clock.utcOffsetMinutes(&env));
}

test "the offset adds the daylight bias" {
    try testing.expectEqual(@as(i16, -300), clock.offsetFrom(360, 0, -60, clock.TIME_ZONE_ID_DAYLIGHT));
    try testing.expectEqual(@as(i16, -360), clock.offsetFrom(360, 0, -60, clock.TIME_ZONE_ID_STANDARD));
    try testing.expectEqual(@as(i16, -360), clock.offsetFrom(360, 0, -60, clock.TIME_ZONE_ID_UNKNOWN));
    try testing.expectEqual(@as(i16, 0), clock.offsetFrom(360, 0, -60, clock.TIME_ZONE_ID_INVALID));
}

test "nowMs is the wall clock, and clock() reads it" {
    const before = clock.nowMs();
    try testing.expect(before > 1_767_225_600_000); // 2026-01-01
    const c = clock.clock();
    const read = c.nowFn(c.ctx);
    try testing.expect(read >= before and read - before < 1000);
}

test "resolveOffset is a fixed value, or the machine's current offset when null" {
    try testing.expectEqual(@as(i16, -360), clock.resolveOffset(-360));
    try testing.expectEqual(@as(i16, 0), clock.resolveOffset(0));
    try testing.expectEqual(clock.utcOffsetMinutes(@import("../rt.zig").env()), clock.resolveOffset(null));
}
