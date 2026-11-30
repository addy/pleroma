//! What serve owns when Rex is on (P3 Task 7): the process runner, the rex.com
//! client, the Board, the Rex sink, the Jumper and the events watcher, with one
//! stop flag that resync and cleanup check before every Rex call. Boot cleanup
//! runs on the watcher thread, once, before its first child start.

const std = @import("std");
const platform = @import("../platform.zig");
const paths = @import("../paths.zig");
const config = @import("../config.zig");
const rt = @import("../rt.zig");
const log = @import("../log.zig");
const hub_mod = @import("../server/hub.zig");
const api = @import("../server/api.zig");
const run = @import("run.zig");
const cli = @import("cli.zig");
const board_mod = @import("board.zig");
const sink_mod = @import("sink.zig");
const front_mod = @import("front.zig");
const watcher_mod = @import("watcher.zig");
const reconcile = @import("reconcile.zig");
const jump = @import("jump.zig");

const Allocator = std.mem.Allocator;
const Map = std.process.Environ.Map;
const Hub = hub_mod.Hub;
const Log = log.Log;

/// False when PLEROMA_NO_REX is "1".
pub fn enabled(env: *const Map) bool {
    const v = env.get("PLEROMA_NO_REX") orelse return true;
    return !std.mem.eql(u8, v, "1");
}

/// {rexServerPath, "events", "--json", "--all"} (P3 call 1).
pub fn eventsArgv(arena: Allocator, env: *const Map) ![]const []const u8 {
    const argv = try arena.alloc([]const u8, 4);
    argv[0] = try paths.rexServerPath(arena, env);
    argv[1] = "events";
    argv[2] = "--json";
    argv[3] = "--all";
    return argv;
}

pub const Stack = struct {
    gpa: Allocator,
    hub: *Hub,
    logger: Log,
    arena: std.heap.ArenaAllocator,
    /// The rex.com path, for serve's log line.
    rex_path: []const u8,
    runner: run.ProcessRunner = .{},
    cli: cli.RexCli,
    board: board_mod.Board,
    sink: sink_mod.RexSink,
    jumper_impl: jump.RexJumper,
    watcher: watcher_mod.Watcher,
    /// The tab the user is at, for the Archon nudge gate (P6).
    front_impl: front_mod.Win32Front = .{ .rex_exe = "" },
    stop_flag: std.atomic.Value(bool) = .init(false),

    /// In place: the parts point at each other.
    /// data is the data folder serve was given; rex-sessions.json lives there.
    pub fn init(self: *Stack, gpa: Allocator, hub: *Hub, env: *const Map, data: []const u8, logger: Log) !void {
        self.* = .{
            .gpa = gpa,
            .hub = hub,
            .logger = logger,
            .arena = .init(gpa),
            .rex_path = "",
            .cli = undefined,
            .board = .init(gpa),
            .sink = undefined,
            .jumper_impl = undefined,
            .watcher = undefined,
        };
        errdefer {
            self.board.deinit();
            self.arena.deinit();
        }
        const a = self.arena.allocator();
        const cfg = config.loadBestEffort(a, rt.io(), data);
        self.rex_path = try paths.rexPathWith(a, rt.io(), env, cfg.rex);
        const argv = try a.alloc([]const u8, 4);
        argv[0] = try paths.rexServerPathFor(a, rt.io(), self.rex_path);
        argv[1] = "events";
        argv[2] = "--json";
        argv[3] = "--all";
        self.cli = .{ .runner = self.runner.runner(), .rex_path = self.rex_path, .log = logger };
        const rex = self.cli.rex();
        const prefix = try a.dupe(u8, env.get("PLEROMA_REX_LABEL_PREFIX") orelse "");
        const sessions_file = try std.fs.path.join(a, &.{ data, "rex-sessions.json" });
        self.front_impl = .{ .rex_exe = try paths.rexAppPath(a, self.rex_path) };
        self.sink = sink_mod.RexSink.init(gpa, hub, rex, &self.board, logger, .{ .label_prefix = prefix, .sessions_file = sessions_file, .front = self.front_impl.front() });
        try self.sink.loadSessions();
        self.jumper_impl = .{ .hub = hub, .rex = rex, .logger = logger };
        self.watcher = watcher_mod.Watcher.init(gpa, hub, &self.board, logger, .{ .events_argv = argv }, .{ .ctx = self, .run = onStart });
        self.watcher.on_boot = .{ .ctx = self, .run = onBoot };
    }

    /// Registers the Rex sink. Call before hub.start(), after P2's sinks.
    pub fn register(self: *Stack) !void {
        try self.hub.addSink(self.sink.sink());
    }

    pub fn jumper(self: *Stack) api.Jumper {
        return self.jumper_impl.jumper();
    }

    /// Starts the sink and the watcher. Boot cleanup runs on the watcher thread (call 17), so
    /// a hung Rex never delays the API. Call after hub.start().
    pub fn start(self: *Stack) !void {
        try self.sink.start();
        try self.watcher.start();
    }

    /// Raises every stop flag first so no thread starts another Rex call, then stops the
    /// watcher (and its child), then the sink.
    pub fn stop(self: *Stack) void {
        self.stop_flag.store(true, .release);
        self.sink.requestStop();
        self.watcher.stop();
        self.sink.stop();
    }

    /// After stop and after hub.stop().
    pub fn deinit(self: *Stack) void {
        self.sink.deinit();
        self.board.deinit();
        self.arena.deinit();
    }

    fn onBoot(ctx: ?*anyopaque) void {
        const self: *Stack = @ptrCast(@alignCast(ctx.?));
        _ = reconcile.cleanup(self.gpa, self.hub, self.cli.rex(), self.sink.labels(), self.logger, &self.stop_flag);
        // P4 call 10: sessions this server made that no agent was bound to yet.
        self.sink.cleanupPersisted(&self.stop_flag);
    }

    fn onStart(ctx: ?*anyopaque) void {
        const self: *Stack = @ptrCast(@alignCast(ctx.?));
        _ = reconcile.resync(self.gpa, self.hub, self.cli.rex(), &self.board, self.logger, &self.stop_flag, self.watcher.starts() > 1);
    }
};
