//! The events watcher: runs `rex-server.exe events --json --all` and turns its
//! lines into hub commands for bound agents (P3 calls 4-7):
//! - a status change becomes program_status, forwarded once per change;
//! - a closed block, window or session becomes gone.
//!
//! One thread owns every LineProcess. Each round marks the board's statuses
//! unsent, starts the child, runs on_start (the resync) while on_line waits at a
//! gate, opens the gate, and waits for the child in short slices so stop() is
//! noticed. When the child ends, it waits out the backoff and goes again.

const std = @import("std");
const rt = @import("../rt.zig");
const core = @import("../core/core.zig");
const state_mod = @import("../core/state.zig");
const hub_mod = @import("../server/hub.zig");
const log = @import("../log.zig");
const lines = @import("../proc/lines.zig");
const events = @import("events.zig");
const board_mod = @import("board.zig");

const Allocator = std.mem.Allocator;
const State = state_mod.State;
const Hub = hub_mod.Hub;
const Board = board_mod.Board;
const Log = log.Log;

pub const Options = struct {
    events_argv: []const []const u8,
    max_line: usize = 1 << 20,
    restart_min_ms: u32 = 500,
    restart_max_ms: u32 = 30_000,
    /// A child that ran this long resets the backoff.
    stable_ms: u32 = 60_000,
};

/// Called after each child start, before any of its lines is handled (call 7): the resync.
/// Also the shape of on_boot, which runs once before the first child start.
pub const OnStart = struct { ctx: ?*anyopaque, run: *const fn (ctx: ?*anyopaque) void };

/// How often the watcher thread checks the stop flag while it waits.
const slice_ms = 50;

pub const Watcher = struct {
    gpa: Allocator,
    hub: *Hub,
    board: *Board,
    logger: Log,
    opts: Options,
    on_start: ?OnStart,
    /// Runs once on the watcher thread, before the first round marks the board or starts a child (boot cleanup).
    on_boot: ?OnStart = null,

    thread: ?std.Thread = null,
    stopping: std.atomic.Value(bool) = .init(false),
    starts_n: std.atomic.Value(u32) = .init(0),
    forwarded_n: std.atomic.Value(u32) = .init(0),
    /// 0 while no child runs.
    pid_v: std.atomic.Value(u32) = .init(0),
    /// on_line waits here until the round's resync is done; set while stopping too.
    gate: std.Io.Event = .unset,
    fatal_logged: std.atomic.Value(bool) = .init(false),

    pub fn init(gpa: Allocator, hub: *Hub, board: *Board, logger: Log, opts: Options, on_start: ?OnStart) Watcher {
        return .{ .gpa = gpa, .hub = hub, .board = board, .logger = logger, .opts = opts, .on_start = on_start };
    }

    pub fn start(self: *Watcher) !void {
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    /// Sets the stop flag and joins the thread, which stops its own child.
    pub fn stop(self: *Watcher) void {
        self.stopping.store(true, .release);
        self.gate.set(rt.io());
        if (self.thread) |t| t.join();
        self.thread = null;
    }

    pub fn starts(self: *const Watcher) u32 {
        return self.starts_n.load(.acquire);
    }

    pub fn childPid(self: *const Watcher) ?u32 {
        const p = self.pid_v.load(.acquire);
        return if (p == 0) null else p;
    }

    pub fn forwarded(self: *const Watcher) u32 {
        return self.forwarded_n.load(.acquire);
    }

    fn isStopping(self: *const Watcher) bool {
        return self.stopping.load(.acquire);
    }

    fn run(self: *Watcher) void {
        const io = rt.io();
        var failures: u32 = 0;
        if (self.on_boot) |o| if (!self.isStopping()) o.run(o.ctx);
        while (!self.isStopping()) {
            self.board.markAllUnforwarded();
            self.gate.reset();
            const lp = lines.LineProcess.start(self.gpa, self.opts.events_argv, self, onLine, .{ .max_line = self.opts.max_line }) catch |err| {
                const delay = restartDelayMs(failures, self.opts.restart_min_ms, self.opts.restart_max_ms);
                failures +|= 1;
                self.logger.write(.warn, "rex events: can't start: {t}, retrying in {d} ms", .{ err, delay });
                self.pause(delay);
                continue;
            };
            _ = self.starts_n.fetchAdd(1, .acq_rel);
            self.pid_v.store(lp.pid(), .release);
            self.logger.write(.info, "rex events: started pid {d}", .{lp.pid()});
            const started = std.Io.Timestamp.now(io, .awake);

            if (self.on_start) |o| o.run(o.ctx);
            self.gate.set(io);

            while (true) {
                if (self.isStopping()) {
                    lp.stop();
                    break;
                }
                const ended = lp.waitOutputEnd(.{ .duration = .{ .raw = .fromMilliseconds(slice_ms), .clock = .awake } }) catch false;
                if (ended) break;
            }
            const stats = lp.wait() catch |err| blk: {
                self.logger.write(.warn, "rex events: {t}", .{err});
                break :blk lines.Stats{ .lines = 0, .skipped_too_long = 0, .exit_code = null };
            };
            self.pid_v.store(0, .release);
            if (self.isStopping()) return;

            const ran_ms = started.durationTo(std.Io.Timestamp.now(io, .awake)).toMilliseconds();
            if (ran_ms >= self.opts.stable_ms) failures = 0;
            const delay = restartDelayMs(failures, self.opts.restart_min_ms, self.opts.restart_max_ms);
            failures +|= 1;
            if (stats.exit_code) |code| {
                self.logger.write(.warn, "rex events: exited ({d}), restarting in {d} ms", .{ code, delay });
            } else {
                self.logger.write(.warn, "rex events: exited (killed), restarting in {d} ms", .{delay});
            }
            if (stats.skipped_too_long > 0) self.logger.write(.warn, "rex events: skipped {d} over-long lines", .{stats.skipped_too_long});
            self.pause(delay);
        }
    }

    /// Sleeps ms in slices, returning early once stopping.
    fn pause(self: *Watcher, ms: u32) void {
        var left: u32 = ms;
        while (left > 0 and !self.isStopping()) {
            const step: u32 = @min(left, slice_ms);
            std.Io.sleep(rt.io(), .fromMilliseconds(step), .awake) catch return;
            left -= step;
        }
    }

    /// Never returns an error: LineProcess would kill the child (call 6).
    fn onLine(ctx: ?*anyopaque, line: []const u8) anyerror!void {
        const self: *Watcher = @ptrCast(@alignCast(ctx.?));
        self.gate.wait(rt.io()) catch return; // canceled: stop() is ending the reader
        if (self.isStopping()) return;
        self.handle(line) catch |err| self.logger.write(.warn, "rex events: a line failed: {t}", .{err});
    }

    fn handle(self: *Watcher, line: []const u8) !void {
        if (self.hub.isFatal()) {
            if (!self.fatal_logged.swap(true, .acq_rel)) self.logger.write(.warn, "rex events: the hub is fatal; statuses aren't forwarded", .{});
            return;
        }
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const ev = events.parse(arena, line);
        if (ev == .other) return;
        const Q = struct { board: *Board, ev: events.Event, now: i64 };
        const now = self.hub.clock.nowFn(self.hub.clock.ctx);
        const cmds = try self.hub.query([]const core.Command, arena, Q{ .board = self.board, .ev = ev, .now = now }, struct {
            fn f(q: Q, a: Allocator, st: *const State) anyerror![]const core.Command {
                return commandsFor(a, st, q.board, q.ev, q.now);
            }
        }.f);
        for (cmds) |cmd| {
            switch (try self.hub.submit(arena, .system, cmd)) {
                .accepted => {},
                .refused => |r| self.logger.write(.debug, "rex events: {t} refused: {s}", .{ cmd, r.message }),
            }
            if (cmd == .program_status) _ = self.forwarded_n.fetchAdd(1, .acq_rel);
        }
    }
};

/// One event into the commands it means for bound agents (calls 4 and 5), updating the board.
pub fn commandsFor(arena: Allocator, st: *const State, board: *Board, ev: events.Event, now_ms: i64) ![]const core.Command {
    var out: std.ArrayList(core.Command) = .empty;
    switch (ev) {
        .status => |s| {
            _ = try board.set(s.block, s.status, now_ms);
            const agent = st.agentByBlock(s.block) orelse return out.items;
            if (try board.takeUnforwarded(arena, s.block)) |status| {
                try out.append(arena, .{ .program_status = .{ .agent = try arena.dupe(u8, agent.id), .status = status } });
            }
        },
        .block_closed => |c| {
            board.remove(c.block);
            if (st.agentByBlock(c.block)) |agent| try out.append(arena, .{ .gone = .{ .agent = try arena.dupe(u8, agent.id) } });
        },
        .window_closed => |c| {
            for (st.agents()) |agent| {
                const w = agent.rex_window orelse continue;
                if (!std.mem.eql(u8, w, c.window)) continue;
                if (agent.rex_block) |b| board.remove(b);
                try out.append(arena, .{ .gone = .{ .agent = try arena.dupe(u8, agent.id) } });
            }
        },
        .session_destroyed => |c| {
            for (st.agents()) |agent| {
                const s = agent.rex_session orelse continue;
                if (!std.mem.eql(u8, s, c.session)) continue;
                if (agent.rex_block) |b| board.remove(b);
                try out.append(arena, .{ .gone = .{ .agent = try arena.dupe(u8, agent.id) } });
            }
        },
        .other => {},
    }
    return out.items;
}

/// min_ms << failures, capped at max_ms.
pub fn restartDelayMs(failures: u32, min_ms: u32, max_ms: u32) u32 {
    if (failures >= 32) return max_ms;
    const shifted: u64 = @as(u64, min_ms) << @intCast(failures);
    return @intCast(@min(shifted, max_ms));
}
