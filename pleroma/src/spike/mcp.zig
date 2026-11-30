//! pleroma spike-mcp [--log <file>] [--channel] [--max-line N]
//!
//! An MCP stdio server with two probe tools, used by the P0 MCP and channel
//! probes:
//!   echo          {text: string} -> the text
//!   whoami_probe  {} -> {"pid":..,"env_agent":<PLEROMA_AGENT or null>,"meta":<_meta or null>}
//! --log <file>   appends every inbound line to <file>, in OS append mode so
//!                several servers can share one file.
//! --max-line N   the longest inbound line accepted, in bytes.
//! --channel      advertises the claude/channel capability. With --log, once a
//!                second, if <file>.push exists, its text is sent as
//!                notifications/claude/channel {"content":<text>} and the file
//!                is deleted.

const std = @import("std");
const platform = @import("../platform.zig");
const rt = @import("../rt.zig");
const mcp = @import("../mcp/server.zig");
const log_mod = @import("../log.zig");

const Allocator = std.mem.Allocator;

const usage = "usage: pleroma spike-mcp [--log <file>] [--channel] [--max-line N]\n";

const echo_schema =
    \\{"type":"object","properties":{"text":{"type":"string"}},"required":["text"]}
;
const whoami_schema =
    \\{"type":"object","properties":{}}
;

/// Largest .push file sent; a bigger one is left in place and reported on stderr.
const max_push_bytes = 4 << 20;

/// args are the arguments after "spike-mcp".
pub fn cli(gpa: std.mem.Allocator, args: []const []const u8) !u8 {
    var log_path: ?[]const u8 = null;
    var channel = false;
    var max_line: usize = mcp.max_line_bytes;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--log")) {
            i += 1;
            if (i == args.len) return usageError();
            log_path = args[i];
        } else if (std.mem.eql(u8, a, "--max-line")) {
            i += 1;
            if (i == args.len) return usageError();
            max_line = std.fmt.parseInt(usize, args[i], 10) catch return usageError();
        } else if (std.mem.eql(u8, a, "--channel")) {
            channel = true;
        } else return usageError();
    }

    const io = rt.io();

    var server = mcp.Server.init(gpa, .{ .channel = channel, .max_line = max_line });
    defer server.deinit();
    try server.addTool(.{
        .name = "echo",
        .description = "Returns the text argument unchanged.",
        .input_schema_json = echo_schema,
        .func = echo,
    });
    try server.addTool(.{
        .name = "whoami_probe",
        .description = "Reports this server's pid, its PLEROMA_AGENT variable and the call's _meta.",
        .input_schema_json = whoami_schema,
        .func = whoami,
    });

    var log: ?LogTap = null;
    if (log_path) |path| {
        log = try LogTap.open(gpa, io, path);
        server.inbound_tap = .{ .ctx = &log.?, .func = LogTap.tap };
    }
    defer if (log) |*l| l.close();

    var pusher: Pusher = undefined;
    var push_task: ?std.Io.Future(void) = null;
    if (channel) if (log_path) |path| {
        pusher = try Pusher.init(gpa, &server, path);
        push_task = try io.concurrent(Pusher.run, .{&pusher});
    };
    // Runs before the log and server are torn down.
    defer if (push_task) |*task| {
        task.cancel(io);
        pusher.deinit();
    };

    try server.serveStdio();
    return 0;
}

fn usageError() u8 {
    std.debug.print("{s}", .{usage});
    return 2;
}

fn echo(ctx: ?*anyopaque, arena: Allocator, call: mcp.ToolCall) anyerror!mcp.ToolResult {
    _ = ctx;
    _ = arena;
    const text = call.arguments.object.get("text") orelse
        return .{ .text = "echo: missing string argument \"text\"", .is_error = true };
    if (text != .string) return .{ .text = "echo: argument \"text\" must be a string", .is_error = true };
    return .{ .text = text.string };
}

fn whoami(ctx: ?*anyopaque, arena: Allocator, call: mcp.ToolCall) anyerror!mcp.ToolResult {
    _ = ctx;
    const Probe = struct { pid: u32, env_agent: ?[]const u8, meta: ?std.json.Value };
    const probe: Probe = .{
        .pid = platform.currentPid(),
        .env_agent = rt.env().get("PLEROMA_AGENT"),
        .meta = call.meta,
    };
    return .{ .text = try std.json.Stringify.valueAlloc(arena, probe, .{}) };
}

/// Appends each inbound line to the --log file. The file is open for append
/// only and each line goes out in one write, so servers sharing a file never
/// split or overwrite each other's lines.
const LogTap = struct {
    gpa: Allocator,
    io: std.Io,
    file: std.Io.File,
    scratch: std.ArrayList(u8) = .empty,

    fn open(gpa: Allocator, io: std.Io, path: []const u8) !LogTap {
        const file = try log_mod.openAppend(io, std.Io.Dir.cwd(), path);
        return .{ .gpa = gpa, .io = io, .file = file };
    }

    fn tap(ctx: ?*anyopaque, line: []const u8) void {
        const self: *LogTap = @ptrCast(@alignCast(ctx.?));
        self.scratch.clearRetainingCapacity();
        self.scratch.ensureTotalCapacity(self.gpa, line.len + 1) catch return self.warn(error.OutOfMemory);
        self.scratch.appendSliceAssumeCapacity(line);
        self.scratch.appendAssumeCapacity('\n');
        self.file.writeStreamingAll(self.io, self.scratch.items) catch |err| self.warn(err);
    }

    fn warn(self: *LogTap, err: anyerror) void {
        _ = self;
        std.log.warn("spike-mcp: writing the --log file failed: {t}", .{err});
    }

    fn close(self: *LogTap) void {
        self.scratch.deinit(self.gpa);
        self.file.close(self.io);
    }
};

/// The --channel push task: polls <log>.push once a second.
const Pusher = struct {
    gpa: Allocator,
    server: *mcp.Server,
    push_path: []const u8,
    /// The .push file is renamed here before reading. A writer that still holds
    /// it open makes the rename fail on Windows, so a half-written file is
    /// retried next tick instead of being sent.
    claim_path: []const u8,

    fn init(gpa: Allocator, server: *mcp.Server, log_path: []const u8) !Pusher {
        const push_path = try std.fmt.allocPrint(gpa, "{s}.push", .{log_path});
        errdefer gpa.free(push_path);
        const claim_path = try std.fmt.allocPrint(gpa, "{s}.push.sending", .{log_path});
        return .{ .gpa = gpa, .server = server, .push_path = push_path, .claim_path = claim_path };
    }

    fn deinit(self: *Pusher) void {
        self.gpa.free(self.push_path);
        self.gpa.free(self.claim_path);
    }

    /// Runs until canceled. The sleep is the only cancelation point: pushOnce
    /// runs cancel-protected, so a cancel that lands mid-push cannot be swallowed
    /// by one of its catch blocks (which would leave cancel() waiting forever).
    fn run(self: *Pusher) void {
        const io = rt.io();
        while (true) {
            io.sleep(.fromSeconds(1), .awake) catch return; // canceled: shutting down
            const old = io.swapCancelProtection(.blocked);
            defer _ = io.swapCancelProtection(old);
            self.pushOnce(io) catch |err| std.log.warn("spike-mcp: channel push failed: {t}", .{err});
        }
    }

    fn pushOnce(self: *Pusher, io: std.Io) !void {
        const cwd = std.Io.Dir.cwd();
        cwd.rename(self.push_path, cwd, self.claim_path, io) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        const text = cwd.readFileAlloc(io, self.claim_path, self.gpa, .limited(max_push_bytes)) catch |err| {
            // Put it back so it is not lost; the next tick reports again.
            cwd.rename(self.claim_path, cwd, self.push_path, io) catch {};
            return err;
        };
        defer self.gpa.free(text);
        cwd.deleteFile(io, self.claim_path) catch {};

        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const params = try std.json.Stringify.valueAlloc(arena, .{ .content = text }, .{});
        try self.server.sendLine(try mcp.notificationLine(arena, "notifications/claude/channel", params));
    }
};
