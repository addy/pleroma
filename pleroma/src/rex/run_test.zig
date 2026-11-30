const std = @import("std");
const builtin = @import("builtin");
const platform = @import("../platform.zig");
const rt = @import("../rt.zig");
const run = @import("run.zig");

const testing = std.testing;
const is_win = builtin.os.tag == .windows;

fn runWith(pr: *run.ProcessRunner, arena: std.mem.Allocator, argv: []const []const u8, stdin: ?[]const u8, timeout_ms: u32) !run.Result {
    return pr.runner().run(arena, argv, stdin, timeout_ms);
}

fn nowMs() i96 {
    return std.Io.Timestamp.now(rt.io(), .awake).toMilliseconds();
}

fn pingPids(arena: std.mem.Allocator) ![]const []const u8 {
    var pr: run.ProcessRunner = .{};
    const res = try runWith(&pr, arena, &.{ "tasklist", "/FI", "IMAGENAME eq PING.EXE", "/FO", "CSV", "/NH" }, null, 10_000);
    var out: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, res.stdout, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (!std.mem.startsWith(u8, line, "\"PING.EXE\",\"")) continue;
        const rest = line["\"PING.EXE\",\"".len..];
        const end = std.mem.indexOfScalar(u8, rest, '"') orelse continue;
        try out.append(arena, try arena.dupe(u8, rest[0..end]));
    }
    return out.items;
}

fn hasNewPid(before: []const []const u8, after: []const []const u8) bool {
    for (after) |pid| {
        var existed = false;
        for (before) |b| {
            if (std.mem.eql(u8, pid, b)) {
                existed = true;
                break;
            }
        }
        if (!existed) return true;
    }
    return false;
}

test "a child's stdout and exit code come back" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var pr: run.ProcessRunner = .{};
    const argv: []const []const u8 = if (is_win)
        &.{ "cmd", "/c", "echo hi& exit 3" }
    else
        &.{ "/bin/sh", "-c", "echo hi; exit 3" };
    const res = try runWith(&pr, arena_state.allocator(), argv, null, 10_000);
    try testing.expectEqual(@as(u8, 3), res.code);
    try testing.expectEqualStrings("hi", std.mem.trim(u8, res.stdout, " \r\n"));
}

test "stdin reaches the child" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var pr: run.ProcessRunner = .{};
    const argv: []const []const u8 = if (is_win) &.{ "findstr", "^" } else &.{"/bin/cat"};
    const res = try runWith(&pr, arena_state.allocator(), argv, "one\ntwo\n", 10_000);
    try testing.expectEqual(@as(u8, 0), res.code);
    try testing.expect(std.mem.indexOf(u8, res.stdout, "one") != null);
    try testing.expect(std.mem.indexOf(u8, res.stdout, "two") != null);
}

test "stderr is captured apart" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var pr: run.ProcessRunner = .{};
    const argv: []const []const u8 = if (is_win)
        &.{ "cmd", "/c", "echo oops 1>&2" }
    else
        &.{ "/bin/sh", "-c", "echo oops >&2" };
    const res = try runWith(&pr, arena_state.allocator(), argv, null, 10_000);
    try testing.expectEqualStrings("oops", std.mem.trim(u8, res.stderr, " \r\n"));
    try testing.expectEqual(@as(usize, 0), res.stdout.len);
}

test "a child past its deadline is killed" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var pr: run.ProcessRunner = .{};
    const start = nowMs();
    const argv: []const []const u8 = if (is_win)
        &.{ "ping", "-n", "30", "127.0.0.1" }
    else
        &.{ "/bin/sleep", "30" };
    try testing.expectError(error.Timeout, runWith(&pr, arena_state.allocator(), argv, null, 300));
    try testing.expect(nowMs() - start < 2000);
}

test "output past max_output is cut and the child still finishes" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var pr: run.ProcessRunner = .{ .max_output = 16 };
    const argv: []const []const u8 = if (is_win)
        &.{ "cmd", "/c", "echo 0123456789012345678901234567890123456789" }
    else
        &.{ "/bin/sh", "-c", "echo 0123456789012345678901234567890123456789" };
    const res = try runWith(&pr, arena_state.allocator(), argv, null, 10_000);
    try testing.expectEqual(@as(u8, 0), res.code);
    try testing.expectEqual(@as(usize, 16), res.stdout.len);
}

test "a timed-out child's own children die too" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var pr: run.ProcessRunner = .{};
    const start = nowMs();
    if (is_win) {
        const before = try pingPids(arena);
        try testing.expectError(error.Timeout, runWith(&pr, arena, &.{ "cmd", "/c", "ping -n 30 127.0.0.1" }, null, 300));
        try testing.expect(nowMs() - start < 2000);
        // The Job's kill is asynchronous in the kernel; give it a moment.
        var left = true;
        var tries: usize = 0;
        while (tries < 30) : (tries += 1) {
            left = hasNewPid(before, try pingPids(arena));
            if (!left) break;
            try rt.io().sleep(.fromMilliseconds(100), .awake);
        }
        try testing.expect(!left);
    } else {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(rt.io(), ".", arena);
        const pid_path = try std.fs.path.join(arena, &.{ root, "grand.pid" });
        const script = try std.fmt.allocPrint(arena, "/bin/sleep 30 & echo $! > \"{s}\"; wait", .{pid_path});
        try testing.expectError(error.Timeout, runWith(&pr, arena, &.{ "/bin/sh", "-c", script }, null, 400));
        try testing.expect(nowMs() - start < 2000);
        if (tmp.dir.readFileAlloc(rt.io(), "grand.pid", arena, .limited(64))) |raw| {
            const trimmed = std.mem.trim(u8, raw, " \r\n");
            if (trimmed.len > 0) {
                const grand_pid = try std.fmt.parseInt(u32, trimmed, 10);
                var tries: usize = 0;
                while (tries < 20 and platform.processAlive(grand_pid)) : (tries += 1) {
                    try rt.io().sleep(.fromMilliseconds(50), .awake);
                }
                try testing.expect(!platform.processAlive(grand_pid));
            }
        } else |_| {}
    }
}

test "a script file runs as argv[0]" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = rt.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const script = if (is_win) blk: {
        try tmp.dir.writeFile(io, .{ .sub_path = "fake.cmd", .data = "@echo off\r\necho got %1\r\nexit /b 4\r\n" });
        break :blk try std.fs.path.join(arena, &.{ root, "fake.cmd" });
    } else blk: {
        try tmp.dir.writeFile(io, .{ .sub_path = "fake.sh", .data = "#!/bin/sh\necho got \"$1\"\nexit 4\n" });
        const p = try std.fs.path.join(arena, &.{ root, "fake.sh" });
        const pz = try arena.dupeSentinel(u8, p, 0);
        _ = std.c.chmod(pz.ptr, 0o755);
        break :blk p;
    };
    var pr: run.ProcessRunner = .{};
    const res = try runWith(&pr, arena, &.{ script, "hello" }, null, 10_000);
    try testing.expectEqual(@as(u8, 4), res.code);
    try testing.expectEqualStrings("got hello", std.mem.trim(u8, res.stdout, " \r\n"));
}

test "a status whose low byte is 0 isn't success" {
    if (!is_win) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var pr: run.ProcessRunner = .{};
    const res = try runWith(&pr, arena_state.allocator(), &.{ "cmd", "/c", "exit 256" }, null, 10_000);
    try testing.expectEqual(@as(u8, 1), res.code);
}
