const std = @import("std");
const builtin = @import("builtin");
const platform = @import("../platform.zig");
const lines = @import("lines.zig");

const testing = std.testing;
const io = testing.io;
const is_win = builtin.os.tag == .windows;

/// Copies every line it is given. Only the reader calls onLine, and the test reads
/// `items` after runLines or wait() has returned.
const Collected = struct {
    gpa: std.mem.Allocator,
    items: std.ArrayList([]u8) = .empty,

    fn onLine(ctx: ?*anyopaque, line: []const u8) anyerror!void {
        const self: *Collected = @ptrCast(@alignCast(ctx.?));
        const copy = try self.gpa.dupe(u8, line);
        errdefer self.gpa.free(copy);
        try self.items.append(self.gpa, copy);
    }

    fn expectLines(self: *const Collected, want: []const []const u8) !void {
        try testing.expectEqual(want.len, self.items.items.len);
        for (want, self.items.items) |w, got| try testing.expectEqualStrings(w, got);
    }

    fn deinit(self: *Collected) void {
        for (self.items.items) |s| self.gpa.free(s);
        self.items.deinit(self.gpa);
    }
};

/// Counts lines from the reader thread while the test thread polls.
const Counter = struct {
    n: std.atomic.Value(usize) = .init(0),

    fn onLine(ctx: ?*anyopaque, line: []const u8) anyerror!void {
        _ = line;
        const self: *Counter = @ptrCast(@alignCast(ctx.?));
        _ = self.n.fetchAdd(1, .acq_rel);
    }
};

/// Writes bytes to name in a new tmpDir and returns its absolute path (in arena).
fn tmpFile(tmp: *testing.TmpDir, arena: std.mem.Allocator, name: []const u8, bytes: []const u8) ![]const u8 {
    try tmp.dir.writeFile(io, .{ .sub_path = name, .data = bytes });
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    return std.fs.path.join(arena, &.{ root, name });
}

test "max_line is exact, with LF and with CRLF" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{ "\n", "\r\n" }) |sep| {
        const a16: [16]u8 = @splat('a');
        const b17: [17]u8 = @splat('b');
        const bytes = try std.mem.concat(arena, u8, &.{ &a16, sep, &b17, sep });
        const path = try tmpFile(&tmp, arena, "lines.txt", bytes);
        var got: Collected = .{ .gpa = testing.allocator };
        defer got.deinit();
        const argv: []const []const u8 = if (is_win) &.{ "cmd", "/c", "type", path } else &.{ "/bin/cat", path };
        const stats = try lines.runLines(testing.allocator, argv, &got, Collected.onLine, .{ .max_line = 16 });
        try got.expectLines(&.{&a16});
        try testing.expectEqual(@as(usize, 1), stats.skipped_too_long);
    }
}

test "pid names the running child" {
    var counter: Counter = .{};
    const argv: []const []const u8 = if (is_win) &.{ "ping", "-n", "30", "127.0.0.1" } else &.{ "/bin/sleep", "30" };
    const lp = try lines.LineProcess.start(testing.allocator, argv, &counter, Counter.onLine, .{});
    // Stopped and reaped even when an expectation below fails.
    defer {
        lp.stop();
        _ = lp.wait() catch {};
    }
    const pid = lp.pid();
    try testing.expect(pid != 0);
    try testing.expect(platform.processAlive(pid));
}

fn failOnLine(ctx: ?*anyopaque, line: []const u8) anyerror!void {
    _ = ctx;
    _ = line;
    return error.Boom;
}

fn msSince(t0: std.Io.Clock.Timestamp) i64 {
    return t0.durationTo(std.Io.Clock.Timestamp.now(io, .awake)).raw.toMilliseconds();
}

test "runLines reads three lines" {
    var got: Collected = .{ .gpa = testing.allocator };
    defer got.deinit();
    const argv: []const []const u8 = if (is_win)
        &.{ "cmd.exe", "/c", "echo a&echo b&echo c" }
    else
        &.{ "/bin/sh", "-c", "printf 'a\\nb\\nc\\n'" };
    const stats = try lines.runLines(testing.allocator, argv, &got, Collected.onLine, .{});
    try got.expectLines(&.{ "a", "b", "c" });
    try testing.expectEqual(@as(usize, 3), stats.lines);
    try testing.expectEqual(@as(usize, 0), stats.skipped_too_long);
    try testing.expectEqual(@as(?u8, 0), stats.exit_code);
}

test "runLines reports exit code" {
    var got: Collected = .{ .gpa = testing.allocator };
    defer got.deinit();
    const argv: []const []const u8 = if (is_win)
        &.{ "cmd.exe", "/c", "exit", "3" }
    else
        &.{ "/bin/sh", "-c", "exit 3" };
    const stats = try lines.runLines(testing.allocator, argv, &got, Collected.onLine, .{});
    try testing.expectEqual(@as(?u8, 3), stats.exit_code);
    try testing.expectEqual(@as(usize, 0), stats.lines);
    try got.expectLines(&.{});
}

test "runLines skips a line longer than max_line" {
    var got: Collected = .{ .gpa = testing.allocator };
    defer got.deinit();
    const argv: []const []const u8 = if (is_win)
        &.{ "powershell", "-NoProfile", "-Command", "'x'*5000; 'after'" }
    else
        &.{ "/bin/sh", "-c", "head -c 5000 /dev/zero | tr '\\0' 'x'; printf '\\nafter\\n'" };
    const stats = try lines.runLines(testing.allocator, argv, &got, Collected.onLine, .{ .max_line = 1024 });
    try testing.expectEqual(@as(usize, 1), stats.skipped_too_long);
    try got.expectLines(&.{"after"});
    try testing.expectEqual(@as(usize, 1), stats.lines);
    try testing.expectEqual(@as(?u8, 0), stats.exit_code);
}

test "runLines keeps blank lines and a last line without a newline" {
    var got: Collected = .{ .gpa = testing.allocator };
    defer got.deinit();
    const argv: []const []const u8 = if (is_win)
        &.{ "cmd.exe", "/c", "echo a&echo.&<nul set /p =b" }
    else
        &.{ "/bin/sh", "-c", "printf 'a\\n\\nb'" };
    const stats = try lines.runLines(testing.allocator, argv, &got, Collected.onLine, .{});
    try got.expectLines(&.{ "a", "", "b" });
    try testing.expectEqual(@as(usize, 3), stats.lines);
}

test "runLines kills the child and returns the error when on_line fails" {
    const t0 = std.Io.Clock.Timestamp.now(io, .awake);
    const argv: []const []const u8 = if (is_win)
        &.{ "ping", "-t", "127.0.0.1" }
    else
        &.{ "/bin/sh", "-c", "while true; do echo tick; sleep 1; done" };
    try testing.expectError(error.Boom, lines.runLines(testing.allocator, argv, null, failOnLine, .{}));
    try testing.expect(msSince(t0) < 10_000);
}

test "LineProcess.stop ends a never-ending child" {
    var seen: Counter = .{};
    const argv: []const []const u8 = if (is_win)
        &.{ "ping", "-t", "127.0.0.1" }
    else
        &.{ "/bin/sh", "-c", "while true; do echo tick; sleep 1; done" };
    const lp = try lines.LineProcess.start(testing.allocator, argv, &seen, Counter.onLine, .{});

    // Wait for the first line, for at most 10 s.
    const deadline = std.Io.Clock.Timestamp.fromNow(io, .{ .raw = .fromSeconds(10), .clock = .awake });
    while (seen.n.load(.acquire) == 0) {
        if (deadline.durationFromNow(io).raw.nanoseconds <= 0) break;
        try io.sleep(.fromMilliseconds(20), .awake);
    }

    const t0 = std.Io.Clock.Timestamp.now(io, .awake);
    lp.stop();
    const stop_ms = msSince(t0);
    lp.stop(); // idempotent
    const stats = try lp.wait();

    try testing.expect(seen.n.load(.acquire) >= 1);
    try testing.expect(stop_ms < 2000);
    try testing.expectEqual(seen.n.load(.acquire), stats.lines);
    try testing.expectEqual(@as(?u8, null), stats.exit_code); // killed, so no exit code of its own
}

test "LineProcess.stop does not wait for a grandchild that holds the pipe" {
    // Child spawns a grandchild that inherits the pipe and runs ~4-5 s more.
    // Killing the child leaves the grandchild holding the pipe open, so stop() must not wait for EOF.
    var seen: Counter = .{};
    const argv: []const []const u8 = if (is_win)
        &.{ "cmd.exe", "/c", "ping -n 5 127.0.0.1" }
    else
        &.{ "/bin/sh", "-c", "echo ready; /bin/sleep 5" };
    const lp = try lines.LineProcess.start(testing.allocator, argv, &seen, Counter.onLine, .{});
    const deadline = std.Io.Clock.Timestamp.fromNow(io, .{ .raw = .fromSeconds(10), .clock = .awake });
    while (seen.n.load(.acquire) == 0) {
        if (deadline.durationFromNow(io).raw.nanoseconds <= 0) break;
        try io.sleep(.fromMilliseconds(20), .awake);
    }
    const t0 = std.Io.Clock.Timestamp.now(io, .awake);
    lp.stop();
    const stop_ms = msSince(t0);
    _ = try lp.wait();
    try testing.expect(seen.n.load(.acquire) >= 1);
    try testing.expect(stop_ms < 2000);
}

test "LineProcess.wait returns the stats of a child that exits by itself" {
    var got: Collected = .{ .gpa = testing.allocator };
    defer got.deinit();
    const argv: []const []const u8 = if (is_win)
        &.{ "cmd.exe", "/c", "echo x&exit 4" }
    else
        &.{ "/bin/sh", "-c", "echo x; exit 4" };
    const lp = try lines.LineProcess.start(testing.allocator, argv, &got, Collected.onLine, .{});
    try testing.expect(try lp.waitOutputEnd(.{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } }));
    const stats = try lp.wait();
    try got.expectLines(&.{"x"});
    try testing.expectEqual(@as(usize, 1), stats.lines);
    try testing.expectEqual(@as(?u8, 4), stats.exit_code);
}

test "LineProcess.stop after the child has exited by itself" {
    var got: Collected = .{ .gpa = testing.allocator };
    defer got.deinit();
    const argv: []const []const u8 = if (is_win)
        &.{ "cmd.exe", "/c", "echo x&exit 4" }
    else
        &.{ "/bin/sh", "-c", "echo x; exit 4" };
    const lp = try lines.LineProcess.start(testing.allocator, argv, &got, Collected.onLine, .{});
    try testing.expect(try lp.waitOutputEnd(.{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } }));
    try io.sleep(.fromMilliseconds(200), .awake); // let child finish exiting
    lp.stop();
    const stats = try lp.wait();
    try got.expectLines(&.{"x"});
    try testing.expectEqual(@as(usize, 1), stats.lines);
    try testing.expectEqual(@as(?u8, null), stats.exit_code);
}

test "LineProcess.wait kills the child and returns the error when on_line fails" {
    const argv: []const []const u8 = if (is_win)
        &.{ "ping", "-t", "127.0.0.1" }
    else
        &.{ "/bin/sh", "-c", "while true; do echo tick; sleep 1; done" };
    const lp = try lines.LineProcess.start(testing.allocator, argv, null, failOnLine, .{});
    try testing.expect(try lp.waitOutputEnd(.{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } }));
    try testing.expectError(error.Boom, lp.wait());
}
