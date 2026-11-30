//! Runs the built exe's `pleroma api-key` against a tmp data folder holding a canary key.

const std = @import("std");
const build_options = @import("build_options");
const rt = @import("../rt.zig");
const testkit = @import("../server/testkit.zig");
const apikey = @import("apikey.zig");

const testing = std.testing;
const io = testing.io;
const gpa = testing.allocator;

const canary = "sk-ant-api03-CANARY-0123456789abcdef";

const Result = struct { code: u8, out: []const u8, err: []const u8 };

/// Runs "pleroma api-key <extra...>" with PLEROMA_DATA = data, and stdout and stderr in files of tmp.
fn runApiKey(arena: std.mem.Allocator, tmp: *testing.TmpDir, data: []const u8, extra: []const []const u8) !Result {
    var env = try rt.env().clone(gpa);
    defer env.deinit();
    try env.put("PLEROMA_DATA", data);

    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ build_options.pleroma_exe, "api-key" });
    try argv.appendSlice(arena, extra);

    const out_file = try tmp.dir.createFile(io, "key.out", .{});
    defer out_file.close(io);
    const err_file = try tmp.dir.createFile(io, "key.err", .{});
    defer err_file.close(io);
    var child = try std.process.spawn(io, .{
        .argv = argv.items,
        .environ_map = &env,
        .stdin = .ignore,
        .stdout = .{ .file = out_file },
        .stderr = .{ .file = err_file },
    });
    defer child.kill(io);
    const code = try testkit.waitExitWithin(&child, 8000);
    return .{
        .code = code,
        .out = try tmp.dir.readFileAlloc(io, "key.out", arena, .limited(1 << 20)),
        .err = try tmp.dir.readFileAlloc(io, "key.err", arena, .limited(1 << 20)),
    };
}

const Data = struct {
    tmp: testing.TmpDir,
    arena_state: std.heap.ArenaAllocator,
    /// The data folder, an absolute path inside tmp.
    path: []const u8,

    fn init() !Data {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        errdefer arena_state.deinit();
        try tmp.dir.createDirPath(io, "data");
        const path = try tmp.dir.realPathFileAlloc(io, "data", arena_state.allocator());
        return .{ .tmp = tmp, .arena_state = arena_state, .path = path };
    }

    fn deinit(d: *Data) void {
        d.arena_state.deinit();
        d.tmp.cleanup();
    }

    fn arena(d: *Data) std.mem.Allocator {
        return d.arena_state.allocator();
    }

    fn writeKey(d: *Data, bytes: []const u8) !void {
        try d.tmp.dir.writeFile(io, .{ .sub_path = "data/" ++ apikey.key_file, .data = bytes });
    }

    fn run(d: *Data, extra: []const []const u8) !Result {
        return runApiKey(d.arena(), &d.tmp, d.path, extra);
    }
};

test "api-key prints the trimmed key and nothing else" {
    var d = try Data.init();
    defer d.deinit();
    try d.writeKey(canary ++ "\r\n");
    const r = try d.run(&.{});
    try testing.expectEqual(@as(u8, 0), r.code);
    try testing.expectEqualStrings(canary ++ "\n", r.out);
    try testing.expectEqualStrings("", r.err);
}

test "api-key says where the key goes, and prints none of a bad file" {
    var d = try Data.init();
    defer d.deinit();

    // No file.
    {
        const r = try d.run(&.{});
        try testing.expectEqual(@as(u8, 1), r.code);
        try testing.expectEqualStrings("", r.out);
        try testing.expect(std.mem.indexOf(u8, r.err, "no API key in") != null);
        try testing.expect(std.mem.indexOf(u8, r.err, d.path) != null);
    }
    // Empty once trimmed.
    {
        try d.writeKey("\r\n");
        const r = try d.run(&.{});
        try testing.expectEqual(@as(u8, 1), r.code);
        try testing.expectEqualStrings("", r.out);
        try testing.expect(std.mem.indexOf(u8, r.err, "is empty") != null);
    }
    // Two lines.
    {
        try d.writeKey("sk-ant-api03-CANARY\nsecond");
        const r = try d.run(&.{});
        try testing.expectEqual(@as(u8, 1), r.code);
        try testing.expectEqualStrings("", r.out);
        try testing.expect(std.mem.indexOf(u8, r.err, "must hold one line") != null);
        try testing.expect(std.mem.indexOf(u8, r.err, "CANARY") == null);
    }
    // An argument is a usage error.
    {
        try d.writeKey(canary);
        const r = try d.run(&.{"extra"});
        try testing.expectEqual(@as(u8, 2), r.code);
        try testing.expectEqualStrings("", r.out);
        try testing.expect(std.mem.indexOf(u8, r.err, "CANARY") == null);
    }
}

test "keyPresent" {
    var d = try Data.init();
    defer d.deinit();
    try testing.expect(!apikey.keyPresent(io, d.path));
    try d.writeKey("\r\n");
    try testing.expect(!apikey.keyPresent(io, d.path));
    try d.writeKey(canary ++ "\r\n");
    try testing.expect(apikey.keyPresent(io, d.path));
}

test "keyPresent refuses what api-key refuses: two lines, or a space inside" {
    // Doctor and preflight read keyPresent; the API would refuse such a key at the first turn.
    var d = try Data.init();
    defer d.deinit();
    try d.writeKey("sk-ant-api03-DUMMY\r\nsecond\r\n");
    try testing.expect(!apikey.keyPresent(io, d.path));
    try d.writeKey("sk-ant-api03 DUMMY");
    try testing.expect(!apikey.keyPresent(io, d.path));
    try d.writeKey("sk-ant-api03-DUMMY\tx\r\n");
    try testing.expect(!apikey.keyPresent(io, d.path));
    // Spaces, tabs, CR and LF at the ends are trimmed, as api-key trims them.
    try d.writeKey(" \tsk-ant-api03-DUMMY\r\n");
    try testing.expect(apikey.keyPresent(io, d.path));
}

test "trim drops spaces, tabs, CR and LF at both ends only" {
    try testing.expectEqualStrings("a b", apikey.trim(" \t\r\na b\r\n\t "));
    try testing.expectEqualStrings("", apikey.trim("\r\n"));
}

test "keyPath is <data>/anthropic-api.key" {
    var d = try Data.init();
    defer d.deinit();
    const p = try apikey.keyPath(d.arena(), d.path);
    const want = try std.fs.path.join(d.arena(), &.{ d.path, "anthropic-api.key" });
    try testing.expectEqualStrings(want, p);
}
