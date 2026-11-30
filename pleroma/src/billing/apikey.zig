//! The API key: `<data>\anthropic-api.key`, and `pleroma api-key`, Claude Code's apiKeyHelper.
//!
//! The key travels only as `pleroma api-key`'s stdout. Nothing here logs it, puts it in an
//! error, or returns its bytes to a caller: keyPresent says only whether the file holds one.

const std = @import("std");
const rt = @import("../rt.zig");
const paths = @import("../paths.zig");

const Allocator = std.mem.Allocator;

pub const key_file = "anthropic-api.key";

/// The most of the key file anything here reads.
const max_key_bytes = 4096;

pub const not_set_text = "not set: create a key in the Claude Console with Scope set to a workspace, and put it in {s}";

const usage = "usage: pleroma api-key   (prints the API key from the data folder; takes no arguments)\n";

/// <data>\anthropic-api.key.
pub fn keyPath(arena: Allocator, data: []const u8) ![]const u8 {
    return std.fs.path.join(arena, &.{ data, key_file });
}

/// bytes without spaces, tabs, CR and LF at either end.
pub fn trim(bytes: []const u8) []const u8 {
    return std.mem.trim(u8, bytes, " \t\r\n");
}

/// What a key file's bytes hold, as pleroma api-key reads them: the key, trimmed, when it is one
/// line with no space or control character inside.
const Check = union(enum) { key: []const u8, empty, not_one_line };

fn check(bytes: []const u8) Check {
    const key = trim(bytes);
    if (key.len == 0) return .empty;
    for (key) |c| {
        if (c < 0x21) return .not_one_line;
    }
    return .{ .key = key };
}

/// True when <data>'s key file holds a key pleroma api-key would print (check). Returns none of
/// its bytes.
pub fn keyPresent(io: std.Io, data: []const u8) bool {
    var path_buf: [std.fs.max_path_bytes + key_file.len + 1]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&path_buf);
    const path = keyPath(fba.allocator(), data) catch return false;
    var buf: [max_key_bytes]u8 = undefined;
    defer std.crypto.secureZero(u8, &buf);
    const bytes = std.Io.Dir.cwd().readFile(io, path, &buf) catch return false;
    return check(bytes) == .key;
}

/// pleroma api-key: prints the key and one newline to stdout, and exits 0. On a failure it
/// exits 1 with one stderr line naming the file, and prints none of the file's bytes.
pub fn cli(gpa: Allocator, args: []const []const u8) !u8 {
    var err_buf: [512]u8 = undefined;
    var err_file = std.Io.File.stderr().writerStreaming(rt.io(), &err_buf);
    defer err_file.interface.flush() catch {};
    const err = &err_file.interface;

    if (args.len != 0) {
        err.writeAll(usage) catch {};
        return 2;
    }

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const path = try keyPath(arena, try paths.dataDir(arena, rt.env()));

    var buf: [max_key_bytes]u8 = undefined;
    defer std.crypto.secureZero(u8, &buf);
    const bytes = std.Io.Dir.cwd().readFile(rt.io(), path, &buf) catch |e| switch (e) {
        error.FileNotFound => {
            err.print("pleroma api-key: no API key in {s}.\n", .{path}) catch {};
            return 1;
        },
        else => {
            err.print("pleroma api-key: cannot read {s}: {t}.\n", .{ path, e }) catch {};
            return 1;
        },
    };
    const key = switch (check(bytes)) {
        .key => |k| k,
        .empty => {
            err.print("pleroma api-key: {s} is empty.\n", .{path}) catch {};
            return 1;
        },
        .not_one_line => {
            err.print("pleroma api-key: {s} must hold one line: the key.\n", .{path}) catch {};
            return 1;
        },
    };

    // No buffer, so the key is never copied into one; two writes, the key then the newline.
    var out = rt.stdout().writerStreaming(rt.io(), &.{});
    out.interface.writeAll(key) catch return out.err orelse error.WriteFailed;
    out.interface.writeAll("\n") catch return out.err orelse error.WriteFailed;
    return 0;
}
