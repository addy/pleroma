const std = @import("std");
const platform = @import("platform.zig");

const testing = std.testing;

test "platform constants match target OS" {
    if (platform.is_windows) {
        try testing.expectEqualStrings(".exe", platform.exe_suffix);
        try testing.expectEqualStrings("pleroma.exe", platform.pleroma_exe_name);
        try testing.expectEqualStrings("pleroma-ui.exe", platform.ui_exe_name);
    } else {
        try testing.expectEqualStrings("", platform.exe_suffix);
        try testing.expectEqualStrings("pleroma", platform.pleroma_exe_name);
        try testing.expectEqualStrings("pleroma-ui", platform.ui_exe_name);
    }
}

test "currentPid is nonzero and processAlive reports self alive" {
    const pid = platform.currentPid();
    try testing.expect(pid != 0);
    try testing.expect(platform.processAlive(pid));
    try testing.expect(!platform.processAlive(0));
}

test "processIdentity returns self executable and creation time" {
    if (!platform.is_windows and !platform.is_macos) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const id = platform.processIdentity(arena_state.allocator(), platform.currentPid()) orelse return error.TestUnexpectedResult;
    try testing.expect(id.image.len > 0);
    try testing.expect(id.created_ms > 0);
}

test "homeDir reads OS home variable and ignores empty" {
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try testing.expect(platform.homeDir(&env) == null);
    const key = if (platform.is_windows) "USERPROFILE" else "HOME";
    try env.put(key, "");
    try testing.expect(platform.homeDir(&env) == null);
    try env.put(key, if (platform.is_windows) "C:\\Users\\test" else "/Users/test");
    try testing.expectEqualStrings(if (platform.is_windows) "C:\\Users\\test" else "/Users/test", platform.homeDir(&env).?);
}

test "ignoreSigpipe and restoreSigpipeDefault succeed" {
    platform.ignoreSigpipe();
    platform.restoreSigpipeDefault();
}

test "terminateAndWait kills a spawned child" {
    const argv: []const []const u8 = if (platform.is_windows)
        &.{ "ping", "-n", "30", "127.0.0.1" }
    else
        &.{ "/bin/sleep", "30" };
    var child = try std.process.spawn(testing.io, .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer child.kill(testing.io);

    const pid: u32 = if (platform.is_windows) blk: {
        const testkit = @import("server/testkit.zig");
        break :blk testkit.GetProcessId(child.id.?);
    } else @intCast(child.id.?);

    try testing.expect(platform.processAlive(pid));
    try testing.expect(platform.terminateAndWait(testing.io, pid, 5000));
    _ = try child.wait(testing.io);
    try testing.expect(!platform.processAlive(pid));
}
