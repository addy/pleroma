//! The Rex sink: applies the core's Rex effects through the Rex interface
//! (P3 "Reference: the Rex sink", calls 2, 3, 9-12, 16).
//!
//! run() only copies an effect into the sink's own queue. One worker thread makes
//! every Rex call, in order. A poller thread moves due closes onto the worker, and
//! every retry_ms queues a retry of the pending nudges and typed lines. Time comes
//! from hub.clock.
//!
//! Three mutexes: the job queue, the pending closes, nudges and lines, and the
//! sessions map (held across ensureSession's Rex calls). run() takes only the
//! queue mutex, so the Hub's worker never waits on a Rex call.

const std = @import("std");
const rt = @import("../rt.zig");
const core = @import("../core/core.zig");
const model = @import("../core/model.zig");
const state_mod = @import("../core/state.zig");
const hub_mod = @import("../server/hub.zig");
const log = @import("../log.zig");
const rx = @import("rex.zig");
const board_mod = @import("board.zig");
const store = @import("../server/store.zig");
const reconcile = @import("reconcile.zig");
const front_mod = @import("front.zig");
const config = @import("../config.zig");

const Allocator = std.mem.Allocator;
const State = state_mod.State;
const Hub = hub_mod.Hub;
const Board = board_mod.Board;
const Log = log.Log;
const Mutex = std.Io.Mutex;
const Condition = std.Io.Condition;

pub const Options = struct {
    poll_ms: u32 = 250,
    retry_ms: u32 = 5000,
    archon_idle_ms: i64 = 10_000,
    line_ttl_ms: i64 = 10 * 60_000,
    /// How long a typed nudge may go untaken before it raises a stuck ask (P6 Task 1).
    nudge_ack_ms: i64 = 120_000,
    /// The tab the user is at (P6). The default never reports one.
    front: front_mod.Front = .{},
    /// Put in front of every session label (P4 call 10): "pleroma-test-" in the live scripts.
    label_prefix: []const u8 = "",
    /// Absolute path of rex-sessions.json; null keeps the sessions map in memory only.
    sessions_file: ?[]const u8 = null,
};

/// One remembered session, as rex-sessions.json holds it.
pub const Persisted = struct { archon: []const u8, session: []const u8, label: []const u8, initial_window: ?[]const u8 = null };

/// Counts of pending work, for tests.
pub const Pending = struct { closes: usize, nudges: usize, lines: usize, sent: usize };

/// How often a sleeping thread checks the stop flag.
const slice_ms = 50;

const Close = struct {
    what: enum { tab, session },
    /// The Archon a session close belongs to; empty for a tab.
    archon: []const u8,
    session: []const u8,
    /// The window a tab close closes; empty for a session.
    window: []const u8,
    /// The blocks that must stop working first.
    blocks: []const []const u8,
    deadline_ms: i64,
};

const PendingClose = struct { arena: std.heap.ArenaAllocator, close: Close };

const Job = struct {
    arena: std.heap.ArenaAllocator,
    kind: union(enum) { effect: core.Effect, retry, close: Close },
};

/// label: the one Pleroma gave the session; an adopted bound session has it too (P4 call 10).
const SessionRec = struct { session: []u8, initial_window: ?[]u8, label: []u8 };

const Line = struct { agent: []u8, text: []u8, queued_ms: i64, held: Held = .{} };

/// A typed nudge the agent hasn't shown it took yet (P6 Task 1): when, for mail through which seq,
/// at which hook count, into which block (owned). raised: its nudge_missed went; ask: the ask it opened.
const Sent = struct { typed_ms: i64, through: u64, hooks: u64, block: []u8, raised: bool = false, ask: ?u64 = null };

/// A pending nudge: when it was first queued, and the last hold reason logged for it.
const NudgeRec = struct { first_seen: i64, held: Held = .{} };

/// The last hold reason logged for a pending nudge or line, so each change is logged once.
const Held = struct {
    buf: [96]u8 = undefined,
    len: usize = 0,

    /// Stores reason (cut to fit). True when it differs from the stored one.
    fn set(self: *Held, reason: []const u8) bool {
        const r = reason[0..@min(reason.len, self.buf.len)];
        if (std.mem.eql(u8, self.buf[0..self.len], r)) return false;
        @memcpy(self.buf[0..r.len], r);
        self.len = r.len;
        return true;
    }
};

/// The quiet-pane answer (call 9), named for the log.
const Pane = struct {
    quiet: bool,
    buf: [96]u8 = undefined,
    len: usize = 0,

    fn make(quiet: bool, comptime fmt: []const u8, args: anytype) Pane {
        var p: Pane = .{ .quiet = quiet };
        const text: []const u8 = std.fmt.bufPrint(&p.buf, fmt, args) catch p.buf[0..];
        p.len = text.len;
        return p;
    }

    fn what(self: *const Pane) []const u8 {
        return self.buf[0..self.len];
    }
};

/// Formats a log reason into buf, cut to fit.
fn why(buf: []u8, comptime fmt: []const u8, args: anytype) []const u8 {
    return std.fmt.bufPrint(buf, fmt, args) catch buf;
}

/// What the sink needs to know about one agent, copied out of the State.
const Info = struct {
    role: model.Role,
    state: model.AgentState,
    name: []const u8,
    kind: model.AgentKind,
    harness: ?[]const u8 = null,
    /// The Archon whose session holds the agent's tab: its own id for an Archon, null for an
    /// Aeon, whose tab is in the Pleroma session.
    archon: ?[]const u8,
    session: ?[]const u8,
    window: ?[]const u8,
    block: ?[]const u8,
    billing: model.Billing,
};

pub const RexSink = struct {
    gpa: Allocator,
    hub: *Hub,
    rex: rx.Rex,
    board: *Board,
    logger: Log,
    opts: Options,

    stopping: std.atomic.Value(bool) = .init(false),
    worker: ?std.Thread = null,
    poller: ?std.Thread = null,

    q_mutex: Mutex = .init,
    q_cond: Condition = .init,
    idle_cond: Condition = .init,
    queue: std.ArrayList(*Job) = .empty,
    busy: bool = false,
    retry_queued: bool = false,

    p_mutex: Mutex = .init,
    closes: std.ArrayList(*PendingClose) = .empty,
    nudges: std.StringHashMapUnmanaged(NudgeRec) = .empty,
    lines: std.ArrayList(Line) = .empty,
    /// Typed nudges not taken yet, by agent: nothing more is typed into those panes.
    sent: std.StringHashMapUnmanaged(Sent) = .empty,

    s_mutex: Mutex = .init,
    sessions: std.StringHashMapUnmanaged(SessionRec) = .empty,

    pub fn init(gpa: Allocator, hub: *Hub, rex: rx.Rex, board: *Board, logger: Log, opts: Options) RexSink {
        return .{ .gpa = gpa, .hub = hub, .rex = rex, .board = board, .logger = logger, .opts = opts };
    }

    /// Call after stop (or when start was never called).
    pub fn deinit(self: *RexSink) void {
        for (self.queue.items) |job| self.freeJob(job);
        self.queue.deinit(self.gpa);
        self.clearPending();
        self.closes.deinit(self.gpa);
        self.nudges.deinit(self.gpa);
        self.lines.deinit(self.gpa);
        self.sent.deinit(self.gpa);
        var it = self.sessions.iterator();
        while (it.next()) |e| {
            self.gpa.free(e.key_ptr.*);
            self.freeRec(e.value_ptr.*);
        }
        self.sessions.deinit(self.gpa);
    }

    pub fn sink(self: *RexSink) hub_mod.Sink {
        return .{ .ctx = self, .run = runEffect };
    }

    pub fn start(self: *RexSink) !void {
        self.worker = try std.Thread.spawn(.{}, workerLoop, .{self});
        self.poller = try std.Thread.spawn(.{}, pollerLoop, .{self});
    }

    /// Only raises the stop flag, so the sink makes no further Rex call while the rest of the
    /// stack is still stopping. stop() does the joining.
    pub fn requestStop(self: *RexSink) void {
        self.stopping.store(true, .release);
    }

    /// Drops pending waits and retries, and joins both threads. A Rex call in flight
    /// finishes first, within its deadline.
    pub fn stop(self: *RexSink) void {
        const io = rt.io();
        self.stopping.store(true, .release);
        self.q_mutex.lockUncancelable(io);
        self.q_cond.broadcast(io);
        self.idle_cond.broadcast(io);
        self.q_mutex.unlock(io);
        if (self.worker) |t| t.join();
        if (self.poller) |t| t.join();
        self.worker = null;
        self.poller = null;
        self.p_mutex.lockUncancelable(io);
        self.clearPending();
        self.p_mutex.unlock(io);
    }

    /// Waits until the worker has run every job queued so far.
    pub fn drain(self: *RexSink) void {
        const io = rt.io();
        self.q_mutex.lockUncancelable(io);
        defer self.q_mutex.unlock(io);
        while ((self.queue.items.len > 0 or self.busy) and !self.isStopping()) self.idle_cond.waitUncancelable(io, &self.q_mutex);
    }

    /// As drain, for at most max_ms: false when jobs were still left then, or when the sink is
    /// stopping with jobs left (they won't run).
    pub fn drainFor(self: *RexSink, max_ms: u32) bool {
        const io = rt.io();
        const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + max_ms;
        self.q_mutex.lockUncancelable(io);
        defer self.q_mutex.unlock(io);
        while ((self.queue.items.len > 0 or self.busy) and !self.isStopping()) {
            const left = deadline - std.Io.Clock.awake.now(io).toMilliseconds();
            if (left <= 0) return false;
            self.idle_cond.waitTimeout(io, &self.q_mutex, .{ .duration = .{ .raw = .fromMilliseconds(left), .clock = .awake } }) catch {};
        }
        return self.queue.items.len == 0 and !self.busy;
    }

    pub fn pending(self: *RexSink) Pending {
        const io = rt.io();
        self.p_mutex.lockUncancelable(io);
        defer self.p_mutex.unlock(io);
        return .{ .closes = self.closes.items.len, .nudges = self.nudges.count(), .lines = self.lines.items.len, .sent = self.sent.count() };
    }

    /// The poller's work, once: due closes onto the worker, and a retry when retry is true.
    pub fn pollOnce(self: *RexSink, retry: bool) void {
        if (self.isStopping()) return;
        const io = rt.io();
        const now_ms = self.now();
        var due: std.ArrayList(*PendingClose) = .empty;
        defer due.deinit(self.gpa);
        {
            self.p_mutex.lockUncancelable(io);
            defer self.p_mutex.unlock(io);
            var i: usize = 0;
            while (i < self.closes.items.len) {
                const pc = self.closes.items[i];
                if (now_ms >= pc.close.deadline_ms or !self.anyWorking(pc.close.blocks)) {
                    due.append(self.gpa, pc) catch break;
                    _ = self.closes.orderedRemove(i);
                } else i += 1;
            }
        }
        for (due.items) |pc| {
            const job = self.gpa.create(Job) catch {
                pc.arena.deinit();
                self.gpa.destroy(pc);
                continue;
            };
            job.* = .{ .arena = pc.arena, .kind = .{ .close = pc.close } };
            self.gpa.destroy(pc);
            _ = self.enqueue(job);
        }
        if (retry) self.queueRetry();
    }

    /// P4's way in, from any thread. Opens the agent's tab labelled with its current title: in
    /// its Archon's session (ensured, its initial shell tab closed after its first agent tab), or
    /// for an Aeon in the Pleroma session. Then binds the tab, and forwards a status the board
    /// already holds for it.
    pub fn openAgentTab(self: *RexSink, arena: Allocator, agent_id: []const u8, cwd: []const u8, argv: []const []const u8) !rx.Tab {
        try self.live();
        const inf = (try self.info(arena, agent_id)) orelse return error.NoSuchAgent;
        const glyph = self.glyphFor(arena, inf);
        const label = try model.billedTitleWithGlyph(arena, inf.role, inf.name, inf.kind, glyph, inf.billing, inf.state);
        const opened: Opened = if (inf.archon) |archon|
            try self.openInArchonSession(arena, archon, label, cwd, argv)
        else
            try self.openInPleromaSession(arena, label, cwd, argv);
        const session = opened.session;
        const tab = opened.tab;
        _ = try self.hub.submit(arena, .system, .{ .bind_rex = .{ .agent = agent_id, .session_id = session, .window_id = tab.window, .block_id = tab.block } });
        if (try self.board.takeUnforwarded(arena, tab.block)) |status| {
            _ = try self.hub.submit(arena, .system, .{ .program_status = .{ .agent = agent_id, .status = status } });
        }
        return tab;
    }

    const Opened = struct { session: []const u8, tab: rx.Tab };

    fn openInArchonSession(self: *RexSink, arena: Allocator, archon: []const u8, label: []const u8, cwd: []const u8, argv: []const []const u8) !Opened {
        var session = try self.ensureSession(arena, archon);
        try self.live();
        const tab = self.rex.openTab(arena, session, label, cwd, argv) catch |err| switch (err) {
            error.NotFound => blk: {
                self.forgetSession(archon, session);
                session = try self.ensureSession(arena, archon);
                try self.live();
                break :blk try self.rex.openTab(arena, session, label, cwd, argv);
            },
            else => return err,
        };
        self.closeInitialWindow(arena, archon, session);
        return .{ .session = session, .tab = tab };
    }

    /// An Aeon's tab: in the Pleroma session, found again by its label (once more after a
    /// NotFound). A session made just now has its shell window closed after the tab opens.
    fn openInPleromaSession(self: *RexSink, arena: Allocator, label: []const u8, cwd: []const u8, argv: []const []const u8) !Opened {
        var made = try self.pleromaSession(arena);
        try self.live();
        const tab = self.rex.openTab(arena, made.session, label, cwd, argv) catch |err| switch (err) {
            error.NotFound => blk: {
                made = try self.pleromaSession(arena);
                try self.live();
                break :blk try self.rex.openTab(arena, made.session, label, cwd, argv);
            },
            else => return err,
        };
        if (made.initial_window) |w| if (!self.isStopping()) {
            self.rex.closeWindow(arena, made.session, w) catch |err| self.fail("closeWindow", err);
        };
        return .{ .session = made.session, .tab = tab };
    }

    /// "<label_prefix>Pleroma": the session that holds the UI tab and every Aeon's tab. Copied into a.
    pub fn pleromaSessionLabel(self: *RexSink, a: Allocator) ![]const u8 {
        return std.fmt.allocPrint(a, "{s}{s}", .{ self.opts.label_prefix, rx.pleroma_session_label });
    }

    /// Whether label is pleromaSessionLabel's answer, without allocating.
    fn isPleromaSessionLabel(self: *const RexSink, label: []const u8) bool {
        const prefix = self.opts.label_prefix;
        return std.mem.startsWith(u8, label, prefix) and std.mem.eql(u8, label[prefix.len..], rx.pleroma_session_label);
    }

    /// The Pleroma session, asked of Rex at each call (there is no cache): the first listed with
    /// its label, with no initial window to close; else a new one. It never enters the sessions
    /// map and needs no s_mutex: only the Launcher's worker opens tabs, so two calls can't race.
    fn pleromaSession(self: *RexSink, a: Allocator) !rx.SessionNew {
        const label = try self.pleromaSessionLabel(a);
        try self.live();
        for (try self.rex.listSessions(a)) |s| {
            if (std.mem.eql(u8, s.label, label)) return .{ .session = s.id, .initial_window = null };
        }
        try self.live();
        const made = try self.rex.newSession(a, label);
        self.logger.write(.info, "rex: created the Pleroma session {s}", .{made.session});
        return made;
    }

    /// The Archon's session (call 3) as this sink knows it, without asking Rex; or null.
    pub fn sessionOf(self: *RexSink, arena: Allocator, archon_id: []const u8) !?[]const u8 {
        const io = rt.io();
        {
            self.s_mutex.lockUncancelable(io);
            defer self.s_mutex.unlock(io);
            if (self.sessions.get(archon_id)) |rec| return try arena.dupe(u8, rec.session);
        }
        const bound = try self.boundSessions(arena, archon_id);
        return if (bound.len > 0) bound[0] else null;
    }

    /// Pleroma's label for one of archon's sessions (P4 call 10): the remembered label when the
    /// map holds that session, else the one ensureSession gives a new session. Copied into a.
    pub fn pleromaLabel(self: *RexSink, a: Allocator, archon_id: []const u8, session: []const u8) ![]const u8 {
        if (try self.rememberedLabel(a, archon_id, session)) |label| return label;
        return self.newLabel(a, archon_id);
    }

    /// pleromaLabel, for reconcile.cleanup's kills at boot.
    pub fn labels(self: *RexSink) reconcile.Labels {
        return .{ .ctx = self, .labelFn = labelErased };
    }

    fn labelErased(ctx: ?*anyopaque, a: Allocator, archon_id: []const u8, session: []const u8) anyerror![]const u8 {
        const self: *RexSink = @ptrCast(@alignCast(ctx.?));
        return self.pleromaLabel(a, archon_id, session);
    }

    /// Reads sessions_file into the map. A missing file is empty; one that doesn't parse is
    /// logged and ignored. Call before start.
    pub fn loadSessions(self: *RexSink) !void {
        const path = self.opts.sessions_file orelse return;
        const io = rt.io();
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 20)) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return self.logger.write(.warn, "rex: can't read {s}: {t}", .{ path, err }),
        };
        const File = struct { sessions: []const Persisted };
        const parsed = std.json.parseFromSliceLeaky(File, a, bytes, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch {
            return self.logger.write(.warn, "rex: ignored {s}: it doesn't parse", .{path});
        };
        self.s_mutex.lockUncancelable(io);
        defer self.s_mutex.unlock(io);
        for (parsed.sessions) |p| try self.rememberLocked(p.archon, p.session, p.initial_window, p.label);
    }

    /// The remembered sessions, copied into arena.
    pub fn persisted(self: *RexSink, arena: Allocator) ![]const Persisted {
        const io = rt.io();
        self.s_mutex.lockUncancelable(io);
        defer self.s_mutex.unlock(io);
        var out: std.ArrayList(Persisted) = .empty;
        var it = self.sessions.iterator();
        while (it.next()) |e| {
            try out.append(arena, .{
                .archon = try arena.dupe(u8, e.key_ptr.*),
                .session = try arena.dupe(u8, e.value_ptr.session),
                .label = try arena.dupe(u8, e.value_ptr.label),
                .initial_window = if (e.value_ptr.initial_window) |w| try arena.dupe(u8, w) else null,
            });
        }
        return out.items;
    }

    /// Boot only (P4 call 10): kills each remembered session whose Archon is unknown, retired,
    /// or sleeping with no live Familiars, when sessionInfo's label equals the remembered one,
    /// re-checking the Archon right before the kill (HTTP is already serving). Forgets a session
    /// Rex calls NotFound or whose label differs. Checks stop before every Rex call, and stops
    /// at the first Rex error that isn't NotFound.
    pub fn cleanupPersisted(self: *RexSink, stop_flag: *const std.atomic.Value(bool)) void {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const list = self.persisted(a) catch |err| return self.logger.write(.err, "rex: boot sessions: {t}", .{err});
        for (list) |p| {
            if (stop_flag.load(.acquire) or self.isStopping()) return;
            if (!(self.killable(a, p.archon) catch false)) continue;
            const si = self.rex.sessionInfo(a, p.session) catch |err| switch (err) {
                error.NotFound => {
                    self.forgetSession(p.archon, p.session);
                    continue;
                },
                else => return self.fail("sessionInfo", err),
            };
            if (!std.mem.eql(u8, si.label, p.label)) {
                self.logger.write(.info, "rex: forgot session {s} for {s}: its label changed", .{ p.session, p.archon });
                self.forgetSession(p.archon, p.session);
                continue;
            }
            if (stop_flag.load(.acquire) or self.isStopping()) return;
            if (!(self.killable(a, p.archon) catch false)) continue;
            self.rex.killSession(a, p.session) catch |err| return self.fail("killSession", err);
            self.forgetSession(p.archon, p.session);
            self.logger.write(.info, "rex: killed leftover session {s} of {s}", .{ p.session, p.archon });
        }
    }

    /// An Archon whose remembered session may go at boot: unknown, retired, or asleep with no live
    /// Familiars. A known agent that isn't an Archon (an Aeon, in the Pleroma session) never is.
    pub fn killable(self: *RexSink, a: Allocator, archon_id: []const u8) !bool {
        return self.hub.query(bool, a, archon_id, struct {
            fn f(id: []const u8, _: Allocator, st: *const State) anyerror!bool {
                const archon = st.get(id) orelse return true;
                return switch (archon.role) {
                    .archon => switch (archon.state) {
                        .retired => true,
                        .sleeping => st.liveFamiliars(id) == 0,
                        else => false,
                    },
                    .familiar, .aeon => false,
                };
            }
        }.f);
    }

    /// The remembered session, then every distinct session bound on the Archon or its Familiars.
    fn knownSessions(self: *RexSink, a: Allocator, archon_id: []const u8) ![]const []const u8 {
        const io = rt.io();
        var out: std.ArrayList([]const u8) = .empty;
        {
            self.s_mutex.lockUncancelable(io);
            defer self.s_mutex.unlock(io);
            if (self.sessions.get(archon_id)) |rec| try out.append(a, try a.dupe(u8, rec.session));
        }
        for (try self.boundSessions(a, archon_id)) |s| {
            for (out.items) |seen| {
                if (std.mem.eql(u8, seen, s)) break;
            } else try out.append(a, s);
        }
        return out.items;
    }

    // ---- threads ---------------------------------------------------------

    fn runEffect(ctx: ?*anyopaque, hub: *Hub, effect: core.Effect) void {
        _ = hub;
        const self: *RexSink = @ptrCast(@alignCast(ctx.?));
        if (self.isStopping()) {
            self.logger.write(.debug, "rex: stopped; dropped {t}", .{effect});
            return;
        }
        switch (effect) {
            .launch, .refresh_codex, .write_seal, .run_verify, .cancel_verify, .write_packet, .run_approval => return,
            else => {},
        }
        const job = self.gpa.create(Job) catch return self.logger.write(.err, "rex: out of memory queueing {t}", .{effect});
        job.* = .{ .arena = .init(self.gpa), .kind = .retry };
        const copy = copyEffect(job.arena.allocator(), effect) catch {
            self.freeJob(job);
            return self.logger.write(.err, "rex: out of memory queueing {t}", .{effect});
        };
        job.kind = .{ .effect = copy };
        _ = self.enqueue(job);
    }

    /// False when the job was dropped (stopping, or out of memory).
    fn enqueue(self: *RexSink, job: *Job) bool {
        const io = rt.io();
        self.q_mutex.lockUncancelable(io);
        defer self.q_mutex.unlock(io);
        if (self.isStopping()) {
            self.freeJob(job);
            return false;
        }
        self.queue.append(self.gpa, job) catch {
            self.freeJob(job);
            return false;
        };
        self.q_cond.signal(io);
        return true;
    }

    fn queueRetry(self: *RexSink) void {
        const io = rt.io();
        {
            self.q_mutex.lockUncancelable(io);
            defer self.q_mutex.unlock(io);
            if (self.retry_queued) return;
            self.retry_queued = true;
        }
        const queued = blk: {
            const job = self.gpa.create(Job) catch break :blk false;
            job.* = .{ .arena = .init(self.gpa), .kind = .retry };
            break :blk self.enqueue(job);
        };
        // A retry that never queued must not block the next one.
        if (!queued) self.resetRetryQueued();
    }

    fn resetRetryQueued(self: *RexSink) void {
        const io = rt.io();
        self.q_mutex.lockUncancelable(io);
        defer self.q_mutex.unlock(io);
        self.retry_queued = false;
    }

    fn workerLoop(self: *RexSink) void {
        const io = rt.io();
        while (true) {
            self.q_mutex.lockUncancelable(io);
            while (self.queue.items.len == 0 and !self.isStopping()) self.q_cond.waitUncancelable(io, &self.q_mutex);
            if (self.isStopping()) {
                self.q_mutex.unlock(io);
                return;
            }
            const job = self.queue.orderedRemove(0);
            if (job.kind == .retry) self.retry_queued = false;
            self.busy = true;
            self.q_mutex.unlock(io);

            self.runJob(job);
            self.freeJob(job);

            self.q_mutex.lockUncancelable(io);
            self.busy = false;
            if (self.queue.items.len == 0) self.idle_cond.broadcast(io);
            self.q_mutex.unlock(io);
        }
    }

    fn pollerLoop(self: *RexSink) void {
        var since_retry: u64 = 0;
        while (!self.isStopping()) {
            var left: u32 = self.opts.poll_ms;
            while (left > 0 and !self.isStopping()) {
                const step: u32 = @min(left, slice_ms);
                std.Io.sleep(rt.io(), .fromMilliseconds(step), .awake) catch return;
                left -= step;
            }
            if (self.isStopping()) return;
            since_retry += self.opts.poll_ms;
            const retry = since_retry >= self.opts.retry_ms;
            if (retry) since_retry = 0;
            self.pollOnce(retry);
        }
    }

    fn runJob(self: *RexSink, job: *Job) void {
        const a = job.arena.allocator();
        switch (job.kind) {
            .effect => |e| self.applyEffect(a, e) catch |err| self.logger.write(.warn, "rex: {t} failed: {t}", .{ e, err }),
            .retry => self.retryAll(a),
            .close => |c| self.doClose(a, c),
        }
    }

    // ---- effects ---------------------------------------------------------

    fn applyEffect(self: *RexSink, a: Allocator, effect: core.Effect) !void {
        switch (effect) {
            .create_session => |e| {
                self.cancelSessionClose(e.archon);
                _ = self.ensureSession(a, e.archon) catch |err| return self.fail("newSession", err);
            },
            .set_title => |e| {
                const inf = (try self.info(a, e.agent)) orelse return;
                const s = inf.session orelse return;
                const w = inf.window orelse return;
                try self.live();
                // core emits default "◈" for custom harnesses; preserve the configured harness glyph
                // (e.g. "✦" for agy, "❖" for proteus) while keeping custom titles in tests intact.
                const title = blk: {
                    if (inf.kind == .custom) {
                        if (self.glyphFor(a, inf)) |g| {
                            if (g.len > 0 and !std.mem.eql(u8, g, "◈")) {
                                if (std.mem.find(u8, e.title, " ◈")) |pos| {
                                    break :blk try std.fmt.allocPrint(a, "{s} {s}{s}", .{ e.title[0..pos], g, e.title[pos + " ◈".len ..] });
                                }
                            }
                        }
                    }
                    break :blk e.title;
                };
                self.rex.rename(a, s, w, title) catch |err| return self.fail("rename", err);
            },
            .close_tab => |e| {
                // Ids carried from when the close was made (a relaunch, an Aeon's sleep, a bind to a
                // sleeping Aeon): the agent's binding may be gone by now, or a new tab's.
                if (e.window.len > 0) return self.doClose(a, .{ .what = .tab, .archon = "", .session = e.session, .window = e.window, .blocks = &.{}, .deadline_ms = self.now() });
                const inf = (try self.info(a, e.agent)) orelse return;
                const s = inf.session orelse return;
                const w = inf.window orelse return;
                const blocks: []const []const u8 = if (inf.block) |b| &.{b} else &.{};
                try self.addClose(.{ .what = .tab, .archon = "", .session = s, .window = w, .blocks = blocks, .deadline_ms = self.now() + e.wait_idle_ms }, e.wait_idle_ms == 0, a);
            },
            .close_session => |e| {
                // Every session known for the Archon, not just the first; each kill still needs mayKill.
                for (try self.knownSessions(a, e.archon)) |s| {
                    const blocks = try self.blocksIn(a, s);
                    try self.addClose(.{ .what = .session, .archon = e.archon, .session = s, .window = "", .blocks = blocks, .deadline_ms = self.now() + e.wait_idle_ms }, e.wait_idle_ms == 0, a);
                }
            },
            .type_line => |e| {
                const inf = (try self.info(a, e.agent)) orelse return;
                if (closedOrLost(inf.state)) return self.logger.write(.debug, "rex: dropped a typed line for {s}: it is {t}", .{ e.agent, inf.state });
                try self.addLine(e.agent, e.text);
                self.attemptLines(a, e.agent);
            },
            .notify_mail => |e| {
                try self.addNudge(e.agent);
                self.attemptNudge(a, e.agent);
            },
            .launch, .refresh_codex, .write_seal, .run_verify, .cancel_verify, .write_packet, .run_approval => {},
        }
    }

    fn addClose(self: *RexSink, close: Close, now_too: bool, a: Allocator) !void {
        if (now_too) return self.doClose(a, close);
        const pc = try self.gpa.create(PendingClose);
        pc.* = .{ .arena = .init(self.gpa), .close = undefined };
        errdefer {
            pc.arena.deinit();
            self.gpa.destroy(pc);
        }
        const pa = pc.arena.allocator();
        const blocks = try pa.alloc([]const u8, close.blocks.len);
        for (close.blocks, blocks) |b, *d| d.* = try pa.dupe(u8, b);
        pc.close = .{
            .what = close.what,
            .archon = try pa.dupe(u8, close.archon),
            .session = try pa.dupe(u8, close.session),
            .window = try pa.dupe(u8, close.window),
            .blocks = blocks,
            .deadline_ms = close.deadline_ms,
        };
        const io = rt.io();
        self.p_mutex.lockUncancelable(io);
        defer self.p_mutex.unlock(io);
        try self.closes.append(self.gpa, pc);
    }

    fn doClose(self: *RexSink, a: Allocator, close: Close) void {
        if (self.isStopping()) return;
        switch (close.what) {
            .tab => self.rex.closeWindow(a, close.session, close.window) catch |err| self.fail("closeWindow", err),
            .session => {
                // P4 call 10: every kill needs the session to still have Pleroma's label, remembered
                // or bound only. A session whose label the user changed is the user's.
                const want = self.pleromaLabel(a, close.archon, close.session) catch |err| return self.fail("pleromaLabel", err);
                const si = self.rex.sessionInfo(a, close.session) catch |err| switch (err) {
                    error.NotFound => return self.forgetSession(close.archon, close.session),
                    else => return self.fail("sessionInfo", err),
                };
                if (!std.mem.eql(u8, si.label, want)) {
                    self.logger.write(.info, "rex: kept session {s} of {s}: its label changed", .{ close.session, close.archon });
                    return self.forgetSession(close.archon, close.session);
                }
                // Call 12: never kill a session a woken Archon is using again.
                const ok = self.mayKill(a, close.archon) catch false;
                if (!ok) return self.logger.write(.debug, "rex: kept session {s}: {s} isn't closed", .{ close.session, close.archon });
                if (self.isStopping()) return;
                self.rex.killSession(a, close.session) catch |err| return self.fail("killSession", err);
                self.forgetSession(close.archon, close.session);
            },
        }
    }

    fn cancelSessionClose(self: *RexSink, archon: []const u8) void {
        const io = rt.io();
        self.p_mutex.lockUncancelable(io);
        defer self.p_mutex.unlock(io);
        var i: usize = 0;
        while (i < self.closes.items.len) {
            const pc = self.closes.items[i];
            if (pc.close.what == .session and std.mem.eql(u8, pc.close.archon, archon)) {
                _ = self.closes.orderedRemove(i);
                pc.arena.deinit();
                self.gpa.destroy(pc);
            } else i += 1;
        }
    }

    // ---- typed lines and nudges ---------------------------------------------

    fn addLine(self: *RexSink, agent: []const u8, text: []const u8) !void {
        const agent_copy = try self.gpa.dupe(u8, agent);
        errdefer self.gpa.free(agent_copy);
        const text_copy = try self.gpa.dupe(u8, text);
        errdefer self.gpa.free(text_copy);
        const io = rt.io();
        self.p_mutex.lockUncancelable(io);
        defer self.p_mutex.unlock(io);
        try self.lines.append(self.gpa, .{ .agent = agent_copy, .text = text_copy, .queued_ms = self.now() });
    }

    fn addNudge(self: *RexSink, agent: []const u8) !void {
        const io = rt.io();
        self.p_mutex.lockUncancelable(io);
        defer self.p_mutex.unlock(io);
        if (self.nudges.contains(agent)) return;
        const key = try self.gpa.dupe(u8, agent);
        errdefer self.gpa.free(key);
        try self.nudges.put(self.gpa, key, .{ .first_seen = self.now() });
    }

    fn dropNudge(self: *RexSink, agent: []const u8) void {
        const io = rt.io();
        self.p_mutex.lockUncancelable(io);
        defer self.p_mutex.unlock(io);
        if (self.nudges.fetchRemove(agent)) |kv| self.gpa.free(kv.key);
    }

    fn retryAll(self: *RexSink, a: Allocator) void {
        const io = rt.io();
        var agents: std.ArrayList([]const u8) = .empty;
        var nudge_agents: std.ArrayList([]const u8) = .empty;
        {
            self.p_mutex.lockUncancelable(io);
            defer self.p_mutex.unlock(io);
            for (self.lines.items) |l| {
                for (agents.items) |seen| {
                    if (std.mem.eql(u8, seen, l.agent)) break;
                } else agents.append(a, a.dupe(u8, l.agent) catch continue) catch {};
            }
            var it = self.nudges.keyIterator();
            while (it.next()) |k| nudge_agents.append(a, a.dupe(u8, k.*) catch continue) catch {};
        }
        self.checkSent(a);
        for (agents.items) |agent| self.attemptLines(a, agent);
        for (nudge_agents.items) |agent| self.attemptNudge(a, agent);
    }

    /// Each typed nudge, in this order: forgotten once taken, once its agent is gone or closed, or
    /// once it has a new tab. Past nudge_ack_ms it raises a nudge_missed ask and stays, since a dialog
    /// may have eaten it, so the hold stays too. Then the ask leads: dismissed by the user lifts the
    /// hold and types the pending nudge once more, right away; closed any other way raises a new one.
    fn checkSent(self: *RexSink, a: Allocator) void {
        const io = rt.io();
        var agents: std.ArrayList([]const u8) = .empty;
        {
            self.p_mutex.lockUncancelable(io);
            defer self.p_mutex.unlock(io);
            var it = self.sent.keyIterator();
            while (it.next()) |k| agents.append(a, a.dupe(u8, k.*) catch continue) catch {};
        }
        for (agents.items) |agent| {
            if (self.isStopping()) return;
            const inf = (self.info(a, agent) catch |err| {
                self.fail("info", err);
                continue;
            }) orelse {
                self.dropSent(agent);
                continue;
            };
            if (!self.untaken(a, agent, inf.block)) continue;
            if (closedOrLost(inf.state)) {
                self.dropSent(agent);
                continue;
            }
            const rec = blk: {
                self.p_mutex.lockUncancelable(io);
                defer self.p_mutex.unlock(io);
                break :blk (self.sent.get(agent) orelse continue);
            };
            if (rec.raised) {
                const seq = rec.ask orelse self.openPromptAsk(a, agent);
                switch (if (seq) |s| self.askState(a, s) else .closed) {
                    .open => {
                        if (rec.ask == null) self.setRaised(agent, seq);
                        continue;
                    },
                    .dismissed => {
                        self.dropSent(agent);
                        self.logger.write(.debug, "rex: {s}'s nudge ask was dismissed; nudges and lines may be typed there again", .{agent});
                        // The pending notice is typed once more, in this pass: with one unread mail
                        // nothing else is queued for it, and the hooks won't repeat what was announced.
                        self.addNudge(agent) catch |err| {
                            self.logger.write(.warn, "rex: can't queue {s}'s nudge again: {t}", .{ agent, err });
                            continue;
                        };
                        self.attemptNudge(a, agent);
                        continue;
                    },
                    .closed => {
                        self.raise(a, agent);
                        self.logger.write(.debug, "rex: {s}'s nudge ask closed, but the nudge isn't taken: raised it again", .{agent});
                        continue;
                    },
                }
            }
            if (self.now() - rec.typed_ms < self.opts.nudge_ack_ms) continue;
            self.raise(a, agent);
            self.logger.write(.warn, "rex: {s} didn't take the nudge typed {d} s ago; it may be showing a dialog, so nothing more is typed there until it does", .{ agent, @divTrunc(self.now() - rec.typed_ms, 1000) });
        }
    }

    /// Submits nudge_missed and marks the entry raised, with the ask it opened (or one already open).
    fn raise(self: *RexSink, a: Allocator, agent: []const u8) void {
        _ = self.hub.submit(a, .system, .{ .nudge_missed = .{ .agent = agent } }) catch |err| self.fail("nudge_missed", err);
        self.setRaised(agent, self.openPromptAsk(a, agent));
    }

    fn setRaised(self: *RexSink, agent: []const u8, ask: ?u64) void {
        const io = rt.io();
        self.p_mutex.lockUncancelable(io);
        defer self.p_mutex.unlock(io);
        const r = self.sent.getPtr(agent) orelse return;
        r.raised = true;
        r.ask = ask;
    }

    const AskState = enum { open, dismissed, closed };

    fn askState(self: *RexSink, a: Allocator, seq: u64) AskState {
        return self.hub.query(AskState, a, seq, struct {
            fn f(s: u64, _: Allocator, st: *const State) anyerror!AskState {
                const k = st.askBySeq(s) orelse return .closed;
                const how = k.closed orelse return .open;
                return if (how == .dismissed) .dismissed else .closed;
            }
        }.f) catch .open;
    }

    /// The newest open prompt ask on the agent, or null.
    fn openPromptAsk(self: *RexSink, a: Allocator, agent: []const u8) ?u64 {
        return self.hub.query(?u64, a, agent, struct {
            fn f(id: []const u8, ar: Allocator, st: *const State) anyerror!?u64 {
                var got: ?u64 = null;
                for (try st.openAsks(ar)) |k| {
                    if (k.kind == .prompt and std.mem.eql(u8, k.agent, id)) got = k.seq;
                }
                return got;
            }
        }.f) catch null;
    }

    /// True while the agent hasn't taken the last nudge typed into block. A taken one, or one typed
    /// into another tab, is forgotten.
    fn untaken(self: *RexSink, a: Allocator, agent: []const u8, block: ?[]const u8) bool {
        const rec = blk: {
            const io = rt.io();
            self.p_mutex.lockUncancelable(io);
            defer self.p_mutex.unlock(io);
            const r = self.sent.get(agent) orelse return false;
            break :blk .{ .through = r.through, .hooks = r.hooks, .same_tab = if (block) |b| std.mem.eql(u8, b, r.block) else false };
        };
        if (!rec.same_tab) {
            self.dropSent(agent);
            self.logger.write(.debug, "rex: {s} has a new tab; its unacknowledged nudge is dropped", .{agent});
            return false;
        }
        const taken = self.hub.nudgeTaken(a, agent, rec.through, rec.hooks) catch |err| {
            self.fail("nudgeTaken", err);
            return true;
        };
        if (!taken) return true;
        self.dropSent(agent);
        self.logger.write(.debug, "rex: {s} took its nudge", .{agent});
        return false;
    }

    fn addSent(self: *RexSink, agent: []const u8, block: []const u8, nudge: Hub.Nudge) void {
        const io = rt.io();
        self.p_mutex.lockUncancelable(io);
        defer self.p_mutex.unlock(io);
        const block_copy = self.gpa.dupe(u8, block) catch return self.logger.write(.warn, "rex: can't track {s}'s nudge: out of memory", .{agent});
        const rec: Sent = .{ .typed_ms = self.now(), .through = nudge.newest_seq, .hooks = nudge.hooks, .block = block_copy };
        if (self.sent.getPtr(agent)) |r| {
            self.gpa.free(r.block);
            r.* = rec;
            return;
        }
        const key = self.gpa.dupe(u8, agent) catch {
            self.gpa.free(block_copy);
            return self.logger.write(.warn, "rex: can't track {s}'s nudge: out of memory", .{agent});
        };
        self.sent.put(self.gpa, key, rec) catch {
            self.gpa.free(key);
            self.gpa.free(block_copy);
            self.logger.write(.warn, "rex: can't track {s}'s nudge: out of memory", .{agent});
        };
    }

    fn dropSent(self: *RexSink, agent: []const u8) void {
        const io = rt.io();
        self.p_mutex.lockUncancelable(io);
        defer self.p_mutex.unlock(io);
        if (self.sent.fetchRemove(agent)) |kv| {
            self.gpa.free(kv.value.block);
            self.gpa.free(kv.key);
        }
    }

    /// Types this agent's first queued line if its pane is quiet (calls 9 and 11). One line per
    /// attempt: the pane may report working before the next, so the rest go on the next retry or effect.
    /// A hold is logged once per change of reason, and each typed line once, at debug.
    fn attemptLines(self: *RexSink, a: Allocator, agent: []const u8) void {
        while (!self.isStopping()) {
            const line = self.firstLine(a, agent) orelse return;
            if (self.now() - line.queued_ms > self.opts.line_ttl_ms) {
                self.removeFirstLine(agent);
                self.logger.write(.warn, "rex: dropped a typed line for {s} after 10 min", .{agent});
                continue;
            }
            const inf = (self.info(a, agent) catch |err| return self.fail("info", err)) orelse return self.dropLines(agent);
            if (closedOrLost(inf.state)) return self.dropLines(agent);
            if (self.untaken(a, agent, inf.block)) return self.holdLine(agent, "an earlier nudge isn't taken yet");
            const s = inf.session orelse return self.holdLine(agent, "it has no tab yet");
            const b = inf.block orelse return self.holdLine(agent, "it has no tab yet");
            const p = self.pane(a, inf, s, b);
            if (!p.quiet) return self.holdLine(agent, p.what());
            if (self.isStopping()) return;
            self.rex.typeLine(a, s, b, line.text) catch |err| return self.fail("typeLine", err);
            self.logger.write(.debug, "rex: typed a line for {s} ({s}, board {s}): {s}", .{ agent, p.what(), self.boardState(a, b), line.text });
            self.removeFirstLine(agent);
            return;
        }
    }

    /// Types the mail notice when every gate of call 10 is open. A hold is logged once per
    /// change of reason; a drop and a typed nudge are logged too, all at debug.
    fn attemptNudge(self: *RexSink, a: Allocator, agent: []const u8) void {
        if (self.isStopping()) return;
        const first_seen = blk: {
            const io = rt.io();
            self.p_mutex.lockUncancelable(io);
            defer self.p_mutex.unlock(io);
            const rec = self.nudges.get(agent) orelse return;
            break :blk rec.first_seen;
        };
        var buf: [96]u8 = undefined;
        const inf = (self.info(a, agent) catch |err| return self.fail("info", err)) orelse return self.dropNudgeBecause(agent, "it isn't known");
        if (closedOrLost(inf.state)) return self.dropNudgeBecause(agent, why(&buf, "it is {t}", .{inf.state}));
        const nudge = (self.hub.nudgeText(a, agent) catch |err| return self.fail("nudgeText", err)) orelse return self.dropNudgeBecause(agent, "nothing is unread");
        if (self.untaken(a, agent, inf.block)) return self.holdNudge(agent, "an earlier nudge isn't taken yet");
        if (!nudgeable(inf, nudge.instruction)) return self.holdNudge(agent, why(&buf, "it is {t}", .{inf.state}));
        const s = inf.session orelse return self.holdNudge(agent, "it has no tab yet");
        const b = inf.block orelse return self.holdNudge(agent, "it has no tab yet");
        const p = self.pane(a, inf, s, b);
        if (!p.quiet) return self.holdNudge(agent, p.what());
        if (inf.role == .archon) {
            // The idle gate counts from when the board saw the pane go quiet. A board that still says
            // working or blocked is stale against the answer pane() just got: wait for it to catch up.
            const entry = self.board.get(a, b) catch return self.holdNudge(agent, "the board can't be read");
            const since = if (entry) |e| switch (e.status.state) {
                .idle, .done, .@"error" => e.since_ms,
                else => return self.holdNudge(agent, why(&buf, "the board still says {t}", .{e.status.state})),
            } else first_seen;
            if (self.now() - since < self.opts.archon_idle_ms) return self.holdNudge(agent, why(&buf, "idle for less than {d} s", .{@divTrunc(self.opts.archon_idle_ms, 1000)}));
            // The user's call (P6): wait only while the user is at this Archon's tab and using it.
            if (self.opts.front.inUse(a)) |label| {
                if (front_mod.isArchonTab(label, inf.name)) return self.holdNudge(agent, "its tab is in front, and in use");
            }
        }
        if (self.isStopping()) return;
        self.rex.typeLine(a, s, b, nudge.text) catch |err| {
            self.fail("typeLine", err);
            // rex.com is killed at its deadline, which can follow a write that went through. Only
            // NotFound says nothing was typed; otherwise hold the pane as if it were typed. The
            // nudge stays pending and unannounced, so a dismissed ask or a hook can still carry it.
            if (err != error.NotFound) self.addSent(agent, b, nudge);
            return;
        };
        self.logger.write(.debug, "rex: typed a nudge for {s} ({s}, board {s}): {s}", .{ agent, p.what(), self.boardState(a, b), nudge.text });
        self.hub.markAnnounced(agent, nudge.newest_seq) catch |err| self.logger.write(.warn, "rex: can't mark {s}'s nudge announced: {t}", .{ agent, err });
        self.dropNudge(agent);
        self.addSent(agent, b, nudge);
    }

    /// Logs why the pending nudge waits, once per change of reason.
    fn holdNudge(self: *RexSink, agent: []const u8, reason: []const u8) void {
        const changed = blk: {
            const io = rt.io();
            self.p_mutex.lockUncancelable(io);
            defer self.p_mutex.unlock(io);
            const rec = self.nudges.getPtr(agent) orelse break :blk false;
            break :blk rec.held.set(reason);
        };
        if (changed) self.logger.write(.debug, "rex: held a nudge for {s}: {s}", .{ agent, reason });
    }

    /// Logs why the agent's first queued line waits, once per change of reason.
    fn holdLine(self: *RexSink, agent: []const u8, reason: []const u8) void {
        const changed = blk: {
            const io = rt.io();
            self.p_mutex.lockUncancelable(io);
            defer self.p_mutex.unlock(io);
            for (self.lines.items) |*l| {
                if (std.mem.eql(u8, l.agent, agent)) break :blk l.held.set(reason);
            }
            break :blk false;
        };
        if (changed) self.logger.write(.debug, "rex: held a line for {s}: {s}", .{ agent, reason });
    }

    fn dropNudgeBecause(self: *RexSink, agent: []const u8, reason: []const u8) void {
        self.logger.write(.debug, "rex: dropped the nudge for {s}: {s}", .{ agent, reason });
        self.dropNudge(agent);
    }

    /// Call 9: idle, done or error; or no record while the board isn't working or
    /// blocked and the agent isn't starting. A pausing agent with no record also needs a
    /// board entry: it may have been paused while starting, before its pane ever reported.
    /// Anything else, a failure included, isn't.
    /// The answer is named for the log.
    fn pane(self: *RexSink, a: Allocator, inf: Info, session: []const u8, block: []const u8) Pane {
        if (self.isStopping()) return .make(false, "stopping", .{});
        const answer = self.rex.programStatus(a, session, block) catch |err| return .make(false, "the status call failed: {t}", .{err});
        return switch (answer) {
            .record => |r| .make(r.state == .idle or r.state == .done or r.state == .@"error", "pane {t}", .{r.state}),
            .unknown => .make(false, "pane in a state Pleroma doesn't know", .{}),
            .none => blk: {
                if (inf.state == .starting) break :blk .make(false, "no record while it is starting", .{});
                const entry = self.board.get(a, block) catch break :blk .make(false, "no record and the board can't be read", .{});
                const e = entry orelse {
                    if (inf.state == .pausing) break :blk .make(false, "no record and no board entry while it is pausing", .{});
                    break :blk .make(true, "no record", .{});
                };
                break :blk switch (e.status.state) {
                    .working, .blocked => .make(false, "no record and the board says {t}", .{e.status.state}),
                    else => .make(true, "no record", .{}),
                };
            },
        };
    }

    /// The board's state for block, for the log: "none" without an entry.
    fn boardState(self: *RexSink, a: Allocator, block: []const u8) []const u8 {
        const e = (self.board.get(a, block) catch return "unreadable") orelse return "none";
        return @tagName(e.status.state);
    }

    fn firstLine(self: *RexSink, a: Allocator, agent: []const u8) ?struct { text: []const u8, queued_ms: i64 } {
        const io = rt.io();
        self.p_mutex.lockUncancelable(io);
        defer self.p_mutex.unlock(io);
        for (self.lines.items) |l| {
            if (std.mem.eql(u8, l.agent, agent)) return .{ .text = a.dupe(u8, l.text) catch return null, .queued_ms = l.queued_ms };
        }
        return null;
    }

    fn removeFirstLine(self: *RexSink, agent: []const u8) void {
        const io = rt.io();
        self.p_mutex.lockUncancelable(io);
        defer self.p_mutex.unlock(io);
        for (self.lines.items, 0..) |l, i| {
            if (std.mem.eql(u8, l.agent, agent)) {
                self.freeLine(self.lines.orderedRemove(i));
                return;
            }
        }
    }

    fn dropLines(self: *RexSink, agent: []const u8) void {
        const io = rt.io();
        self.p_mutex.lockUncancelable(io);
        defer self.p_mutex.unlock(io);
        var i: usize = 0;
        while (i < self.lines.items.len) {
            if (std.mem.eql(u8, self.lines.items[i].agent, agent)) self.freeLine(self.lines.orderedRemove(i)) else i += 1;
        }
    }

    // ---- sessions --------------------------------------------------------

    /// Call 3: the remembered session while Rex still gives it the label Pleroma gave it; else a
    /// bound one whose label is "<label_prefix>Archon <Name>"; else a new session with that label.
    /// A session whose label the user changed is the user's (P4 call 10): it is never adopted.
    fn ensureSession(self: *RexSink, a: Allocator, archon_id: []const u8) ![]const u8 {
        const io = rt.io();
        self.s_mutex.lockUncancelable(io);
        defer self.s_mutex.unlock(io);
        try self.live();
        if (self.sessions.get(archon_id)) |rec| {
            // Reused only while Rex still gives it the label Pleroma gave it (P4 call 10).
            if (self.rex.sessionInfo(a, rec.session)) |si| {
                if (std.mem.eql(u8, si.label, rec.label)) return try a.dupe(u8, rec.session);
                self.logger.write(.info, "rex: forgot session {s} for {s}: its label changed", .{ rec.session, archon_id });
                self.forgetLocked(archon_id);
            } else |err| switch (err) {
                error.NotFound => self.forgetLocked(archon_id),
                else => return err,
            }
        }
        const label = try self.newLabel(a, archon_id);
        for (try self.boundSessions(a, archon_id)) |candidate| {
            try self.live();
            if (self.rex.sessionInfo(a, candidate)) |si| {
                if (std.mem.eql(u8, si.label, label)) {
                    try self.rememberLocked(archon_id, candidate, null, label);
                    return candidate;
                }
                self.logger.write(.info, "rex: skipped session {s} for {s}: its label changed", .{ candidate, archon_id });
            } else |err| switch (err) {
                error.NotFound => continue,
                else => return err,
            }
        }
        try self.live();
        const made = try self.rex.newSession(a, label);
        try self.rememberLocked(archon_id, made.session, made.initial_window, label);
        self.logger.write(.info, "rex: created session {s} for {s}", .{ made.session, archon_id });
        return made.session;
    }

    /// Closes the session's initial shell tab once its first agent tab is open (call 2).
    fn closeInitialWindow(self: *RexSink, a: Allocator, archon_id: []const u8, session: []const u8) void {
        const io = rt.io();
        self.s_mutex.lockUncancelable(io);
        defer self.s_mutex.unlock(io);
        const rec = self.sessions.getPtr(archon_id) orelse return;
        if (!std.mem.eql(u8, rec.session, session)) return;
        const initial = rec.initial_window orelse return;
        rec.initial_window = null;
        self.saveLocked();
        defer self.gpa.free(initial);
        if (self.isStopping()) return;
        self.rex.closeWindow(a, session, initial) catch |err| self.fail("closeWindow", err);
    }

    fn forgetSession(self: *RexSink, archon_id: []const u8, session: []const u8) void {
        const io = rt.io();
        self.s_mutex.lockUncancelable(io);
        defer self.s_mutex.unlock(io);
        const rec = self.sessions.get(archon_id) orelse return;
        if (std.mem.eql(u8, rec.session, session)) self.forgetLocked(archon_id);
    }

    fn forgetLocked(self: *RexSink, archon_id: []const u8) void {
        if (self.sessions.fetchRemove(archon_id)) |kv| {
            self.gpa.free(kv.key);
            self.freeRec(kv.value);
            self.saveLocked();
        }
    }

    /// Rewrites sessions_file from the map. Call with the sessions mutex held. A failed write is
    /// logged: the map in memory stays right, and the next change tries again.
    fn saveLocked(self: *RexSink) void {
        const path = self.opts.sessions_file orelse return;
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        var list: std.ArrayList(Persisted) = .empty;
        var it = self.sessions.iterator();
        while (it.next()) |e| {
            list.append(a, .{ .archon = e.key_ptr.*, .session = e.value_ptr.session, .label = e.value_ptr.label, .initial_window = e.value_ptr.initial_window }) catch return;
        }
        const bytes = std.json.Stringify.valueAlloc(a, .{ .sessions = list.items }, .{}) catch return;
        const io = rt.io();
        const dir_path = std.fs.path.dirname(path) orelse return;
        var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{}) catch |err| return self.logger.write(.warn, "rex: can't save {s}: {t}", .{ path, err });
        defer dir.close(io);
        store.writeAtomic(io, dir, std.fs.path.basename(path), bytes) catch |err| self.logger.write(.warn, "rex: can't save {s}: {t}", .{ path, err });
    }

    /// The Pleroma session is never remembered: nothing may kill it as a leftover.
    fn rememberLocked(self: *RexSink, archon_id: []const u8, session: []const u8, initial: ?[]const u8, label: []const u8) !void {
        if (self.isPleromaSessionLabel(label)) return self.logger.write(.info, "rex: the Pleroma session is never remembered", .{});
        self.forgetLocked(archon_id);
        const key = try self.gpa.dupe(u8, archon_id);
        errdefer self.gpa.free(key);
        const s = try self.gpa.dupe(u8, session);
        errdefer self.gpa.free(s);
        const w: ?[]u8 = if (initial) |i| try self.gpa.dupe(u8, i) else null;
        errdefer if (w) |x| self.gpa.free(x);
        const l = try self.gpa.dupe(u8, label);
        errdefer self.gpa.free(l);
        try self.sessions.put(self.gpa, key, .{ .session = s, .initial_window = w, .label = l });
        self.saveLocked();
    }

    /// "<label_prefix>Archon <Name>": the label ensureSession gives a new session for archon.
    fn newLabel(self: *RexSink, a: Allocator, archon_id: []const u8) ![]const u8 {
        const inf = (try self.info(a, archon_id)) orelse return error.NoSuchAgent;
        return std.fmt.allocPrint(a, "{s}Archon {s}", .{ self.opts.label_prefix, inf.name });
    }

    /// The remembered label of archon's session, when the map holds that session; copied into a.
    fn rememberedLabel(self: *RexSink, a: Allocator, archon_id: []const u8, session: []const u8) !?[]const u8 {
        const io = rt.io();
        self.s_mutex.lockUncancelable(io);
        defer self.s_mutex.unlock(io);
        const rec = self.sessions.get(archon_id) orelse return null;
        if (!std.mem.eql(u8, rec.session, session)) return null;
        return try a.dupe(u8, rec.label);
    }

    // ---- queries on the hub --------------------------------------------------

    fn info(self: *RexSink, a: Allocator, id: []const u8) !?Info {
        return self.hub.query(?Info, a, id, struct {
            fn f(agent_id: []const u8, ar: Allocator, st: *const State) anyerror!?Info {
                const ag = st.get(agent_id) orelse return null;
                return .{
                    .role = ag.role,
                    .state = ag.state,
                    .name = try ar.dupe(u8, ag.name),
                    .kind = ag.kind,
                    .harness = if (ag.harness) |h| try ar.dupe(u8, h) else null,
                    .archon = if (ag.ownerArchon()) |o| try ar.dupe(u8, o) else null,
                    .session = if (ag.rex_session) |s| try ar.dupe(u8, s) else null,
                    .window = if (ag.rex_window) |w| try ar.dupe(u8, w) else null,
                    .block = if (ag.rex_block) |b| try ar.dupe(u8, b) else null,
                    .billing = ag.billing,
                };
            }
        }.f);
    }

    /// The distinct sessions bound on the Archon, then on its Familiars.
    fn boundSessions(self: *RexSink, a: Allocator, archon_id: []const u8) ![]const []const u8 {
        return self.hub.query([]const []const u8, a, archon_id, struct {
            fn f(id: []const u8, ar: Allocator, st: *const State) anyerror![]const []const u8 {
                var out: std.ArrayList([]const u8) = .empty;
                const archon = st.get(id) orelse return out.items;
                if (archon.rex_session) |s| try out.append(ar, try ar.dupe(u8, s));
                for (try st.familiarsOf(ar, id)) |fam| {
                    const s = fam.rex_session orelse continue;
                    for (out.items) |seen| {
                        if (std.mem.eql(u8, seen, s)) break;
                    } else try out.append(ar, try ar.dupe(u8, s));
                }
                return out.items;
            }
        }.f);
    }

    /// Every block bound in a session.
    fn blocksIn(self: *RexSink, a: Allocator, session: []const u8) ![]const []const u8 {
        return self.hub.query([]const []const u8, a, session, struct {
            fn f(s: []const u8, ar: Allocator, st: *const State) anyerror![]const []const u8 {
                var out: std.ArrayList([]const u8) = .empty;
                for (st.agents()) |ag| {
                    const as = ag.rex_session orelse continue;
                    const b = ag.rex_block orelse continue;
                    if (std.mem.eql(u8, as, s)) try out.append(ar, try ar.dupe(u8, b));
                }
                return out.items;
            }
        }.f);
    }

    /// Call 12: the Archon is retired, or sleeping with no live Familiars.
    fn mayKill(self: *RexSink, a: Allocator, archon_id: []const u8) !bool {
        return self.hub.query(bool, a, archon_id, struct {
            fn f(id: []const u8, _: Allocator, st: *const State) anyerror!bool {
                const archon = st.get(id) orelse return false;
                return switch (archon.state) {
                    .retired => true,
                    .sleeping => st.liveFamiliars(id) == 0,
                    else => false,
                };
            }
        }.f);
    }

    // ---- small helpers ---------------------------------------------------

    fn anyWorking(self: *RexSink, blocks: []const []const u8) bool {
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        for (blocks) |b| {
            const e = self.board.get(scratch.allocator(), b) catch return true;
            if (board_mod.isWorking(e)) return true;
        }
        return false;
    }

    fn now(self: *RexSink) i64 {
        return self.hub.clock.nowFn(self.hub.clock.ctx);
    }

    fn glyphFor(self: *const RexSink, arena: Allocator, inf: Info) ?[]const u8 {
        if (inf.kind != .custom) return null;
        const hname = inf.harness orelse return null;
        if (self.opts.sessions_file) |sf| {
            if (std.fs.path.dirname(sf)) |data_dir| {
                const cfg = config.loadBestEffort(arena, rt.io(), data_dir);
                if (config.findHarness(cfg, hname)) |spec| return spec.glyph;
            }
        }
        if (config.findPreset(hname)) |p| return p.glyph;
        return null;
    }

    fn isStopping(self: *const RexSink) bool {
        return self.stopping.load(.acquire);
    }

    fn live(self: *const RexSink) !void {
        if (self.isStopping()) return error.Stopping;
    }

    fn fail(self: *RexSink, method: []const u8, err: anyerror) void {
        self.logger.write(.warn, "rex {s}: {t}", .{ method, err });
    }

    fn freeJob(self: *RexSink, job: *Job) void {
        job.arena.deinit();
        self.gpa.destroy(job);
    }

    fn freeRec(self: *RexSink, rec: SessionRec) void {
        self.gpa.free(rec.session);
        if (rec.initial_window) |w| self.gpa.free(w);
        self.gpa.free(rec.label);
    }

    fn freeLine(self: *RexSink, line: Line) void {
        self.gpa.free(line.agent);
        self.gpa.free(line.text);
    }

    /// Call with p_mutex held, or after the threads are joined.
    fn clearPending(self: *RexSink) void {
        for (self.closes.items) |pc| {
            pc.arena.deinit();
            self.gpa.destroy(pc);
        }
        self.closes.clearRetainingCapacity();
        var it = self.nudges.keyIterator();
        while (it.next()) |k| self.gpa.free(k.*);
        self.nudges.clearRetainingCapacity();
        for (self.lines.items) |l| self.freeLine(l);
        self.lines.clearRetainingCapacity();
        var sit = self.sent.iterator();
        while (sit.next()) |e| {
            self.gpa.free(e.value_ptr.block);
            self.gpa.free(e.key_ptr.*);
        }
        self.sent.clearRetainingCapacity();
    }
};

/// Call 10: the agents a nudge may reach. An Archon told to sleep, or a Familiar told to pause,
/// is reached only to announce that instruction, once (toldToCheckpoint).
fn nudgeable(inf: Info, instruction: bool) bool {
    return switch (inf.role) {
        .archon => inf.state == .working or inf.state == .waiting or inf.state == .idle or toldToCheckpoint(inf, instruction),
        .familiar => inf.state == .working or inf.state == .waiting or inf.state == .blocked or toldToCheckpoint(inf, instruction),
        .aeon => false,
    };
}

/// A sleeping_requested Archon or a pausing Familiar whose unread mail holds an instruction that
/// no notice has announced yet (Hub.Nudge.instruction): new mail alone can't type it again.
fn toldToCheckpoint(inf: Info, instruction: bool) bool {
    const closing: model.AgentState = if (inf.role == .archon) .sleeping_requested else .pausing;
    return instruction and inf.state == closing;
}

/// Closed or lost: lines and nudges for these agents are dropped.
fn closedOrLost(s: model.AgentState) bool {
    return switch (s) {
        .paused, .sleeping, .done, .failed, .retired, .lost => true,
        else => false,
    };
}

/// Copies every string in an effect into arena.
fn copyEffect(arena: Allocator, e: core.Effect) !core.Effect {
    switch (e) {
        inline else => |payload, tag| {
            var copy = payload;
            inline for (@typeInfo(@TypeOf(payload)).@"struct".field_names) |name| {
                if (@FieldType(@TypeOf(payload), name) == []const u8) {
                    @field(copy, name) = try arena.dupe(u8, @field(payload, name));
                }
            }
            return @unionInit(core.Effect, @tagName(tag), copy);
        },
    }
}
