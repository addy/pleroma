const std = @import("std");
const rt = @import("rt.zig");

test "rt.io falls back to the test runner's Io" {
    try rt.io().sleep(.fromMilliseconds(1), .awake);
}

test "rt.env falls back to the test runner's environment" {
    const env = rt.env();
    try std.testing.expect(env.count() > 0);
    // Windows keys are case-insensitive; every Windows process has Path/PATH.
    try std.testing.expect(env.get("PATH") != null);
}

test "rt.stdout and rt.stdin keep the std handles" {
    try std.testing.expectEqual(std.Io.File.stdout().handle, rt.stdout().handle);
    try std.testing.expectEqual(std.Io.File.stdin().handle, rt.stdin().handle);
}

test "rt.set caches the stdio files" {
    const before = rt.stdio_queries;
    rt.set(std.testing.io, rt.env());
    defer rt.clearForTest();
    const want = if (@import("builtin").os.tag == .windows) before + 2 else before;
    try std.testing.expectEqual(want, rt.stdio_queries);
    const out = rt.stdout();
    const in = rt.stdin();
    try std.testing.expectEqual(std.Io.File.stdout().handle, out.handle);
    try std.testing.expectEqual(std.Io.File.stdin().handle, in.handle);
    try std.testing.expectEqual(want, rt.stdio_queries);
}
