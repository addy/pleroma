//! pleroma agy-plugin [--out DIR] [--install]: writes the Pleroma agy plugin, and
//! with --install has agy install it.

const std = @import("std");
const rt = @import("../rt.zig");
const paths = @import("../paths.zig");
const config = @import("../config.zig");
const configs = @import("configs.zig");
const files = @import("files.zig");
const run = @import("../rex/run.zig");

const Allocator = std.mem.Allocator;

const usage = "usage: pleroma agy-plugin [--out DIR] [--install]\n";
const install_timeout_ms = 60_000;

pub fn cli(gpa: Allocator, args: []const []const u8) !u8 {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const env = rt.env();

    var out: ?[]const u8 = null;
    var install = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--install")) {
            install = true;
        } else if (std.mem.eql(u8, args[i], "--out") and i + 1 < args.len) {
            i += 1;
            out = args[i];
        } else {
            std.debug.print("{s}", .{usage});
            return 2;
        }
    }

    const io = rt.io();
    const data_opt: ?[]const u8 = paths.dataDir(arena, env) catch null;
    const dir_path = out orelse blk: {
        const data = data_opt orelse return fail("pleroma agy-plugin: can't find the data folder; set PLEROMA_DATA.");
        break :blk try std.fs.path.join(arena, &.{ data, "adapters", "agy", "pleroma" });
    };
    const cfg: config.Config = if (data_opt) |d| config.loadBestEffort(arena, io, d) else .{};
    const exe = try exePath(arena, env);
    const list = configs.agyPluginFiles(arena, exe) catch |err| switch (err) {
        error.UnsafePath => {
            std.debug.print("pleroma agy-plugin: the exe path {s} can't go in a hook command.\n", .{exe});
            return 2;
        },
        else => |e| return e,
    };
    const agy = paths.agyPath(arena, io, env, cfg.agy) catch return fail("pleroma agy-plugin: can't find agy; set PLEROMA_AGY.");

    var dir = try std.Io.Dir.cwd().createDirPathOpen(io, dir_path, .{});
    defer dir.close(io);
    for (list) |f| _ = try files.writeIfChanged(io, dir, f.name, f.bytes);

    if (!install) {
        try print("Wrote the Pleroma agy plugin to {s}. Install it once with:\n  \"{s}\" plugin install \"{s}\"\n", .{ dir_path, agy, dir_path });
        return 0;
    }
    var runner: run.ProcessRunner = .{};
    const result = runner.runner().run(arena, &.{ agy, "plugin", "install", dir_path }, null, install_timeout_ms) catch |err| {
        std.debug.print("pleroma agy-plugin: can't run {s}: {t}\n", .{ agy, err });
        return 1;
    };
    if (result.stdout.len > 0) try print("{s}", .{result.stdout});
    if (result.stderr.len > 0) std.debug.print("{s}", .{result.stderr});
    return result.code;
}

fn fail(msg: []const u8) u8 {
    std.debug.print("{s}\n", .{msg});
    return 2;
}

/// PLEROMA_EXE, else the running exe.
fn exePath(arena: Allocator, env: *const std.process.Environ.Map) ![]const u8 {
    if (env.get("PLEROMA_EXE")) |p| if (p.len > 0) return p;
    return std.process.executablePathAlloc(rt.io(), arena);
}

fn print(comptime fmt: []const u8, args: anytype) !void {
    var buf: [4096]u8 = undefined;
    var stdout = rt.stdout().writerStreaming(rt.io(), &buf);
    stdout.interface.print(fmt, args) catch return stdout.err orelse error.WriteFailed;
    stdout.interface.flush() catch return stdout.err orelse error.WriteFailed;
}
