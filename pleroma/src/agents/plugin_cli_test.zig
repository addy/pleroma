//! pleroma agy-plugin, run as the built exe.

const std = @import("std");
const builtin = @import("builtin");
const testkit = @import("../server/testkit.zig");
const configs = @import("configs.zig");

const testing = std.testing;
const gpa = testing.allocator;
const io = testing.io;

const fake_exe = "C:\\p\\pleroma.exe";
const fake_agy = "C:\\fake\\agy.exe";

fn expectHas(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.find(u8, haystack, needle) == null) {
        std.debug.print("missing \"{s}\" in:\n{s}\n", .{ needle, haystack });
        return error.TestExpectedSubstring;
    }
}

fn expectPluginAt(arena: std.mem.Allocator, d: *testkit.ExeDir, sub: []const u8) !void {
    for (try configs.agyPluginFiles(arena, fake_exe)) |f| {
        const path = try std.fs.path.join(arena, &.{ sub, f.name });
        try testing.expectEqualStrings(f.bytes, try d.read(arena, path));
    }
}

test "agy-plugin writes the plugin" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var d = try testkit.ExeDir.init();
    defer d.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const out = try std.fs.path.join(arena, &.{ d.root, "p" });

    const r = try testkit.runExe(arena, &d, &.{ "agy-plugin", "--out", out }, .{ .env = &.{ .{ "PLEROMA_EXE", fake_exe }, .{ "PLEROMA_AGY", fake_agy } } });
    try testing.expectEqual(@as(u8, 0), r.code);
    try expectPluginAt(arena, &d, "p");
    const want = try std.fmt.allocPrint(arena, "Wrote the Pleroma agy plugin to {s}. Install it once with:\n  \"{s}\" plugin install \"{s}\"\n", .{ out, fake_agy, out });
    try testing.expectEqualStrings(want, r.out);
}

test "agy-plugin defaults to the data folder" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var d = try testkit.ExeDir.init();
    defer d.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const r = try testkit.runExe(arena, &d, &.{"agy-plugin"}, .{ .env = &.{ .{ "PLEROMA_EXE", fake_exe }, .{ "PLEROMA_AGY", fake_agy } } });
    try testing.expectEqual(@as(u8, 0), r.code);
    try expectPluginAt(arena, &d, "data\\adapters\\agy\\pleroma");
}

test "agy-plugin --install runs agy" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var d = try testkit.ExeDir.init();
    defer d.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try d.tmp.dir.writeFile(io, .{ .sub_path = "fake-agy.cmd", .data = "@echo off\r\necho agy got: %*\r\nexit /b 0\r\n" });
    const agy = try std.fs.path.join(arena, &.{ d.root, "fake-agy.cmd" });
    const out = try std.fs.path.join(arena, &.{ d.root, "p" });

    const r = try testkit.runExe(arena, &d, &.{ "agy-plugin", "--out", out, "--install" }, .{ .env = &.{ .{ "PLEROMA_EXE", fake_exe }, .{ "PLEROMA_AGY", agy } } });
    if (r.code != 0) std.debug.print("stdout: {s}\nstderr: {s}\n", .{ r.out, r.err });
    try testing.expectEqual(@as(u8, 0), r.code);
    try expectHas(r.out, "plugin install");
    try expectHas(r.out, out);
    try expectPluginAt(arena, &d, "p");
}

test "agy-plugin --install passes agy's exit code on" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var d = try testkit.ExeDir.init();
    defer d.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try d.tmp.dir.writeFile(io, .{ .sub_path = "bad-agy.cmd", .data = "@echo off\r\nexit /b 7\r\n" });
    const agy = try std.fs.path.join(arena, &.{ d.root, "bad-agy.cmd" });

    const r = try testkit.runExe(arena, &d, &.{ "agy-plugin", "--install" }, .{ .env = &.{ .{ "PLEROMA_EXE", fake_exe }, .{ "PLEROMA_AGY", agy } } });
    try testing.expectEqual(@as(u8, 7), r.code);
}

test "agy-plugin refuses an exe path a hook command can't hold" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var d = try testkit.ExeDir.init();
    defer d.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const r = try testkit.runExe(arena, &d, &.{"agy-plugin"}, .{ .env = &.{ .{ "PLEROMA_EXE", "C:\\100%\\pleroma.exe" }, .{ "PLEROMA_AGY", fake_agy } } });
    try testing.expectEqual(@as(u8, 2), r.code);
    try expectHas(r.err, "pleroma agy-plugin: the exe path C:\\100%\\pleroma.exe can't go in a hook command.");
    try testing.expect(!d.exists("data/adapters"));
}
