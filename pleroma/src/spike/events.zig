//! pleroma spike-events --out <file> [--seconds N]
//!
//! Runs "<rexPath> events --json --all" and writes each line it prints, plus LF, to
//! <file> (truncated first). Every line is flushed as it arrives, so the file only ever
//! holds whole lines. Stops after N seconds (default 60), or sooner if rex exits, then
//! prints the Stats to stdout as one JSON line.

const std = @import("std");
const rt = @import("../rt.zig");
const paths = @import("../paths.zig");
const lines = @import("../proc/lines.zig");

const usage =
    \\usage: pleroma spike-events --out <file> [--seconds N]
    \\
;

const Recorder = struct {
    w: *std.Io.File.Writer,

    fn onLine(ctx: ?*anyopaque, line: []const u8) anyerror!void {
        const self: *Recorder = @ptrCast(@alignCast(ctx.?));
        const w = &self.w.interface;
        w.writeAll(line) catch return self.w.err orelse error.WriteFailed;
        w.writeByte('\n') catch return self.w.err orelse error.WriteFailed;
        w.flush() catch return self.w.err orelse error.WriteFailed;
    }
};

pub fn cli(gpa: std.mem.Allocator, args: []const []const u8) !u8 {
    var out_path: ?[]const u8 = null;
    var seconds: u32 = 60;
    var i: usize = 0;
    while (i < args.len) : (i += 2) {
        if (i + 1 >= args.len) return usageError();
        const flag = args[i];
        const value = args[i + 1];
        if (std.mem.eql(u8, flag, "--out")) {
            out_path = value;
        } else if (std.mem.eql(u8, flag, "--seconds")) {
            seconds = std.fmt.parseInt(u32, value, 10) catch return usageError();
        } else return usageError();
    }
    const path = out_path orelse return usageError();

    const io = rt.io();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const rex = try paths.rexPath(arena_state.allocator(), rt.env());

    var file = try std.Io.Dir.cwd().createFile(io, path, .{});
    defer file.close(io);
    var buf: [4096]u8 = undefined;
    var file_writer = file.writer(io, &buf);
    var recorder: Recorder = .{ .w = &file_writer };

    const lp = try lines.LineProcess.start(gpa, &.{ rex, "events", "--json", "--all" }, &recorder, Recorder.onLine, .{});
    const ended = lp.waitOutputEnd(.{ .duration = .{ .raw = .fromSeconds(seconds), .clock = .awake } }) catch |err| {
        lp.stop();
        _ = lp.wait() catch {};
        return err;
    };
    if (!ended) lp.stop();
    const stats = try lp.wait();

    const json = try std.json.Stringify.valueAlloc(arena_state.allocator(), stats, .{});
    var out_buf: [256]u8 = undefined;
    var stdout = rt.stdout().writerStreaming(io, &out_buf);
    stdout.interface.print("{s}\n", .{json}) catch return stdout.err orelse error.WriteFailed;
    stdout.interface.flush() catch return stdout.err orelse error.WriteFailed;
    return 0;
}

fn usageError() u8 {
    std.debug.print("{s}", .{usage});
    return 2;
}
