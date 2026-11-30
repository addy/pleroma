//! Tests for log.zig.

const std = @import("std");
const log = @import("log.zig");

const testing = std.testing;
const io = testing.io;

/// A directory under .zig-cache that the test owns; remove it with cleanup.
fn scratch(name: []const u8) !std.Io.Dir {
    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(io, name) catch {};
    return cwd.createDirPathOpen(io, name, .{});
}

fn readAll(dir: std.Io.Dir, sub_path: []const u8) ![]u8 {
    return dir.readFileAlloc(io, sub_path, testing.allocator, .limited(1 << 20));
}

/// True for "YYYY-MM-DDTHH:MM:SS.mmmZ" followed by a space.
fn hasTimestamp(line: []const u8) bool {
    const shape = "dddd-dd-ddTdd:dd:dd.dddZ ";
    if (line.len < shape.len) return false;
    for (shape, line[0..shape.len]) |s, c| {
        if (s == 'd') {
            if (!std.ascii.isDigit(c)) return false;
        } else if (s != c) return false;
    }
    return true;
}

test "FileLog appends timestamped lines" {
    var dir = try scratch(".zig-cache/log-test-append");
    defer dir.close(io);
    {
        var f = try log.FileLog.open(io, dir, "server.log");
        defer f.close();
        f.log().write(.info, "one", .{});
    }
    {
        var f = try log.FileLog.open(io, dir, "server.log");
        defer f.close();
        f.log().write(.warn, "two", .{});
    }
    const text = try readAll(dir, "server.log");
    defer testing.allocator.free(text);
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, text, "\n"), '\n');
    const want = [_][]const u8{ " info one", " warn two" };
    for (want) |suffix| {
        const line = lines.next() orelse return error.TooFewLines;
        try testing.expect(hasTimestamp(line));
        try testing.expect(std.mem.endsWith(u8, line, suffix));
        try testing.expectEqual(24 + suffix.len, line.len);
    }
    try testing.expectEqual(null, lines.next());
}

test "MemoryLog records and Log formats" {
    var m = log.MemoryLog.init(testing.allocator);
    defer m.deinit();
    m.log().write(.info, "x={d}", .{7});
    try testing.expect(m.contains("x=7"));
    try testing.expect(!m.contains("x=8"));
    // A zero Log does nothing.
    const none: log.Log = .{};
    none.write(.err, "ignored {d}", .{1});
}

test "long messages are cut, not dropped" {
    var dir = try scratch(".zig-cache/log-test-long");
    defer dir.close(io);
    var f = try log.FileLog.open(io, dir, "server.log");
    defer f.close();
    const big = try testing.allocator.alloc(u8, 5000);
    defer testing.allocator.free(big);
    @memset(big, 'q');
    f.log().write(.info, "{s}", .{big});
    const text = try readAll(dir, "server.log");
    defer testing.allocator.free(text);
    try testing.expect(text.len > 100);
    try testing.expect(text.len <= 1024);
    try testing.expect(std.mem.endsWith(u8, text, "q\n"));
}

fn writeMany(f: *log.FileLog, tag: u8) void {
    const l = f.log();
    for (0..200) |i| l.write(.info, "{c} line {d:0>4} {s}", .{ tag, i, "0123456789012345678901234567890123456789" });
}

test "two FileLogs on one file both keep their lines" {
    var dir = try scratch(".zig-cache/log-test-two");
    defer dir.close(io);
    var a = try log.FileLog.open(io, dir, "server.log");
    defer a.close();
    var b = try log.FileLog.open(io, dir, "server.log");
    defer b.close();
    const ta = try std.Thread.spawn(.{}, writeMany, .{ &a, 'a' });
    const tb = try std.Thread.spawn(.{}, writeMany, .{ &b, 'b' });
    ta.join();
    tb.join();
    const text = try readAll(dir, "server.log");
    defer testing.allocator.free(text);
    var count: usize = 0;
    var a_count: usize = 0;
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, text, "\n"), '\n');
    while (lines.next()) |line| {
        try testing.expect(hasTimestamp(line));
        try testing.expect(std.mem.indexOf(u8, line, " info ") == 24);
        if (std.mem.startsWith(u8, line[30..], "a line")) a_count += 1;
        count += 1;
    }
    try testing.expectEqual(400, count);
    try testing.expectEqual(200, a_count);
}

test "MemoryLog counts a needle" {
    var m = log.MemoryLog.init(testing.allocator);
    defer m.deinit();
    const l = m.log();
    l.write(.info, "held a nudge", .{});
    l.write(.debug, "held a nudge", .{});
    l.write(.info, "typed", .{});
    try testing.expectEqual(@as(usize, 2), m.count("held a nudge"));
    try testing.expectEqual(@as(usize, 1), m.count("debug held"));
    try testing.expectEqual(@as(usize, 0), m.count("dropped"));
}
