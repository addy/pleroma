//! The Launcher (P4 call 7): turns launch effects into Rex tabs.
//!
//! sink().run only copies {agent, mode, token hash} into the Launcher's queue; the token itself
//! is never kept. One worker thread runs each job: a snapshot of the agent, the gate, the
//! adapter files, the brief, the agy workspace copy, the argv, then openAgentTab with retries.
//! A launch that can't get a tab becomes gone, so its agent is lost, never stuck starting.
//! start() first runs the boot rule (unbound agents that expect a process become gone) and one
//! sweep of the agy workspace copies, on the caller's thread, before HTTP serves.

const std = @import("std");
const rt = @import("../rt.zig");
const core = @import("../core/core.zig");
const model = @import("../core/model.zig");
const identity = @import("../core/identity.zig");
const state_mod = @import("../core/state.zig");
const codex = @import("../core/codex.zig");
const hub_mod = @import("../server/hub.zig");
const store = @import("../server/store.zig");
const clock = @import("../server/clock.zig");
const log = @import("../log.zig");
const rx = @import("../rex/rex.zig");
const sink_mod = @import("../rex/sink.zig");
const reconcile = @import("../rex/reconcile.zig");
const recipe = @import("recipe.zig");
const brief = @import("brief.zig");
const files = @import("files.zig");
const configs = @import("configs.zig");
const roles = @import("roles.zig");
const trust = @import("trust.zig");
const config = @import("../config.zig");
const verify = @import("../server/verify.zig");

const Allocator = std.mem.Allocator;
const State = state_mod.State;
const Hub = hub_mod.Hub;
const Log = log.Log;
const Mutex = std.Io.Mutex;
const Condition = std.Io.Condition;

pub const Opener = struct {
    ctx: ?*anyopaque,
    openFn: *const fn (ctx: ?*anyopaque, arena: Allocator, agent_id: []const u8, cwd: []const u8, argv: []const []const u8) anyerror!rx.Tab,
};

/// openAgentTab through a RexSink.
pub fn rexOpener(sink: *sink_mod.RexSink) Opener {
    return .{ .ctx = sink, .openFn = struct {
        fn open(ctx: ?*anyopaque, arena: Allocator, agent_id: []const u8, cwd: []const u8, argv: []const []const u8) anyerror!rx.Tab {
            const s: *sink_mod.RexSink = @ptrCast(@alignCast(ctx.?));
            return s.openAgentTab(arena, agent_id, cwd, argv);
        }
    }.open };
}

pub const Options = struct {
    /// Delay before each open attempt (call 7).
    attempts_ms: []const u32 = &.{ 0, 2000, 5000 },
    sweep_ms: u32 = 30_000,
    /// PLEROMA_ARCHON_ARGV (call 6).
    archon_argv: ?[]const []const u8 = null,
    /// Keep a workspace copy this long after its last agy Familiar left the live states (call 1).
    keep_ms: i64 = 60_000,
    /// Optional environment override for config resolution (defaults to rt.env()).
    env: ?*const std.process.Environ.Map = null,
};

/// How often a sleeping worker checks the stop flag.
const slice_ms = 50;

/// prompt: an owned copy of Effect.launch.prompt, "" for the recipe's own.
const Job = struct {
    agent: []u8,
    mode: model.LaunchMode,
    hash: identity.TokenHash,
    prompt: []u8,

    fn free(job: Job, gpa: Allocator) void {
        gpa.free(job.agent);
        gpa.free(job.prompt);
    }
};

/// What a job needs to know about its agent, copied out of the State.
const Snap = struct {
    a: recipe.Agent,
    state: model.AgentState,
    token_hash: ?identity.TokenHash,
    bound: bool,
    goal: []const u8,
    brief_file: ?[]const u8,
    archon_name: []const u8,
    tail: []const u8,
    /// An Aeon on a review: where his review.md is, and what it is about.
    review: ?brief.AeonReview = null,
};

pub const Launcher = struct {
    gpa: Allocator,
    hub: *Hub,
    opener: Opener,
    exes: recipe.Exes,
    /// Owned copies.
    data: []const u8,
    shared: []const u8,
    logger: Log,
    opts: Options,

    stopping: std.atomic.Value(bool) = .init(false),
    worker: ?std.Thread = null,

    q_mutex: Mutex = .init,
    q_cond: Condition = .init,
    idle_cond: Condition = .init,
    queue: std.ArrayList(Job) = .empty,
    busy: bool = false,
    /// Set under q_mutex as the worker returns, with idle_cond broadcast: stopFor waits on it.
    exited: bool = false,

    /// Guards agy-workspaces.json: the worker and sweepOnce both touch it.
    ws_mutex: Mutex = .init,

    pub fn init(gpa: Allocator, hub: *Hub, opener: Opener, exes: recipe.Exes, data: []const u8, logger: Log, opts: Options) !Launcher {
        const data_copy = try gpa.dupe(u8, data);
        errdefer gpa.free(data_copy);
        const shared = try std.fs.path.join(gpa, &.{ data, "shared" });
        return .{ .gpa = gpa, .hub = hub, .opener = opener, .exes = exes, .data = data_copy, .shared = shared, .logger = logger, .opts = opts };
    }

    /// Call after stop (or when start was never called).
    pub fn deinit(self: *Launcher) void {
        for (self.queue.items) |job| job.free(self.gpa);
        self.queue.deinit(self.gpa);
        self.gpa.free(self.data);
        self.gpa.free(self.shared);
    }

    pub fn sink(self: *Launcher) hub_mod.Sink {
        return .{ .ctx = self, .run = runEffect };
    }

    /// On the caller's thread: the unbound rule (call 7) and one sweep; then starts the worker.
    /// serve calls it before HTTP serves, so no new launch can race the boot rule.
    pub fn start(self: *Launcher) !void {
        self.boot();
        self.sweepOnce();
        self.worker = try std.Thread.spawn(.{}, workerLoop, .{self});
    }

    /// Raises the stop flag; run() drops effects from then on, and a job in flight ends at its
    /// next check with no delete and no gone.
    pub fn requestStop(self: *Launcher) void {
        const io = rt.io();
        self.stopping.store(true, .release);
        self.q_mutex.lockUncancelable(io);
        self.q_cond.broadcast(io);
        self.idle_cond.broadcast(io);
        self.q_mutex.unlock(io);
    }

    /// As stop, for at most max_ms on the awake clock: raises the stop flag, waits for the worker
    /// to finish its job in flight and exit, and joins it. False when it was still running then
    /// (an open held up in Rex): the worker is left for stop() to join.
    pub fn stopFor(self: *Launcher, max_ms: u32) bool {
        self.requestStop();
        const t = self.worker orelse return true;
        const io = rt.io();
        const deadline = monoMs() + max_ms;
        {
            self.q_mutex.lockUncancelable(io);
            defer self.q_mutex.unlock(io);
            while (!self.exited) {
                const left = deadline - monoMs();
                if (left <= 0) return false;
                self.idle_cond.waitTimeout(io, &self.q_mutex, .{ .duration = .{ .raw = .fromMilliseconds(left), .clock = .awake } }) catch {};
            }
        }
        t.join();
        self.worker = null;
        return true;
    }

    /// Raises the stop flag if needed and joins the worker. Safe after a stopFor that gave up.
    pub fn stop(self: *Launcher) void {
        self.requestStop();
        if (self.worker) |t| t.join();
        self.worker = null;
    }

    /// Tests: waits until every queued job ran.
    pub fn drain(self: *Launcher) void {
        const io = rt.io();
        self.q_mutex.lockUncancelable(io);
        defer self.q_mutex.unlock(io);
        while ((self.queue.items.len > 0 or self.busy) and self.worker != null and !self.isStopping()) self.idle_cond.waitUncancelable(io, &self.q_mutex);
    }

    /// Tests: jobs waiting in the queue.
    pub fn queued(self: *Launcher) usize {
        const io = rt.io();
        self.q_mutex.lockUncancelable(io);
        defer self.q_mutex.unlock(io);
        return self.queue.items.len;
    }

    /// One sweep of the agy workspace copies (call 1), on the caller's thread.
    pub fn sweepOnce(self: *Launcher) void {
        const io = rt.io();
        self.ws_mutex.lockUncancelable(io);
        defer self.ws_mutex.unlock(io);
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const list = files.loadWorkspaces(a, io, self.data) catch |err| return self.logger.write(.warn, "launch: can't read agy-workspaces.json: {t}", .{err});
        if (list.len == 0) return;
        const Q = struct { list: []const []const u8, now: i64, keep_ms: i64 };
        const keep = self.hub.query([]const bool, a, Q{ .list = list, .now = self.now(), .keep_ms = self.opts.keep_ms }, struct {
            fn f(q: Q, ar: Allocator, st: *const State) anyerror![]const bool {
                const out = try ar.alloc(bool, q.list.len);
                for (q.list, out) |cwd, *k| {
                    k.* = false;
                    for (st.agents()) |ag| {
                        if (ag.kind != .agy or !trust.samePath(ag.cwd, cwd)) continue;
                        const live = switch (ag.role) {
                            .familiar => model.isLiveFamiliar(ag.state),
                            .archon => model.isLiveArchon(ag.state),
                            .aeon => model.isLiveAeon(ag.state),
                        };
                        if (live or q.now - ag.state_since_ms < q.keep_ms) {
                            k.* = true;
                            break;
                        }
                    }
                }
                return out;
            }
        }.f) catch |err| return self.logger.write(.warn, "launch: sweep: {t}", .{err});
        var left: std.ArrayList([]const u8) = .empty;
        for (list, keep) |cwd, k| {
            if (k) {
                left.append(a, cwd) catch return;
                continue;
            }
            if (files.removeWorkspacePlugin(io, cwd)) {
                self.logger.write(.info, "launch: removed the agy plugin copy in {s}", .{cwd});
            } else |err| switch (err) {
                error.FileNotFound => {},
                else => {
                    self.logger.write(.warn, "launch: can't remove the agy plugin copy in {s}: {t}", .{ cwd, err });
                    left.append(a, cwd) catch return;
                },
            }
        }
        if (left.items.len == list.len) return;
        files.saveWorkspaces(a, io, self.data, left.items) catch |err| self.logger.write(.warn, "launch: can't write agy-workspaces.json: {t}", .{err});
    }

    // ---- the boot rule -----------------------------------------------------

    fn boot(self: *Launcher) void {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const ids = self.hub.query([]const []const u8, a, {}, struct {
            fn f(_: void, ar: Allocator, st: *const State) anyerror![]const []const u8 {
                var out: std.ArrayList([]const u8) = .empty;
                for (st.agents()) |ag| {
                    if (reconcile.expectsProcess(ag.role, ag.state) and ag.rex_block == null) try out.append(ar, try ar.dupe(u8, ag.id));
                }
                return out.items;
            }
        }.f) catch |err| return self.logger.write(.err, "launch: boot rule: {t}", .{err});
        for (ids) |id| {
            store.deleteLaunch(rt.io(), self.data, id);
            const res = self.hub.submit(a, .system, bootGone(id)) catch |err| {
                self.logger.write(.err, "launch: boot rule for {s}: submitting gone failed: {t}", .{ id, err });
                continue;
            };
            switch (res) {
                .accepted => self.logger.write(.warn, "launch: {s} had no tab at boot; marked gone", .{id}),
                .refused => |r| self.logger.write(.err, "launch: boot rule for {s}: gone was refused: {s}", .{ id, r.message }),
            }
        }
    }

    // ---- the queue -----------------------------------------------------------

    fn runEffect(ctx: ?*anyopaque, hub: *Hub, effect: core.Effect) void {
        _ = hub;
        const self: *Launcher = @ptrCast(@alignCast(ctx.?));
        if (effect != .launch) return;
        const l = effect.launch;
        if (self.isStopping()) return self.logger.write(.debug, "launch: stopped; dropped the launch of {s}", .{l.agent});
        const agent = self.gpa.dupe(u8, l.agent) catch return self.logger.write(.err, "launch: out of memory queueing {s}", .{l.agent});
        const prompt = self.gpa.dupe(u8, l.prompt) catch {
            self.gpa.free(agent);
            return self.logger.write(.err, "launch: out of memory queueing {s}", .{l.agent});
        };
        const job: Job = .{ .agent = agent, .mode = l.mode, .hash = identity.hash(&l.token), .prompt = prompt };
        const io = rt.io();
        self.q_mutex.lockUncancelable(io);
        defer self.q_mutex.unlock(io);
        if (self.isStopping()) {
            job.free(self.gpa);
            return;
        }
        self.queue.append(self.gpa, job) catch {
            job.free(self.gpa);
            return self.logger.write(.err, "launch: out of memory queueing {s}", .{l.agent});
        };
        self.q_cond.signal(io);
    }

    fn workerLoop(self: *Launcher) void {
        const io = rt.io();
        var since_sweep: i64 = 0;
        var last = monoMs();
        while (true) {
            self.q_mutex.lockUncancelable(io);
            while (self.queue.items.len == 0 and !self.isStopping()) {
                const t = monoMs();
                since_sweep += t - last;
                last = t;
                // sweep_ms 0 turns the timer off (only start's sweep runs).
                if (self.opts.sweep_ms == 0) {
                    self.q_cond.waitUncancelable(io, &self.q_mutex);
                    continue;
                }
                if (since_sweep >= self.opts.sweep_ms) break;
                const wait_ms: i64 = @as(i64, self.opts.sweep_ms) - since_sweep;
                self.q_cond.waitTimeout(io, &self.q_mutex, .{ .duration = .{ .raw = .fromMilliseconds(@max(1, wait_ms)), .clock = .awake } }) catch {};
            }
            if (self.isStopping()) {
                self.exited = true;
                self.idle_cond.broadcast(io);
                self.q_mutex.unlock(io);
                return;
            }
            const job: ?Job = if (self.queue.items.len > 0) self.queue.orderedRemove(0) else null;
            self.busy = true;
            self.q_mutex.unlock(io);

            if (job) |j| {
                self.runJob(j);
                j.free(self.gpa);
            } else {
                since_sweep = 0;
                self.sweepOnce();
            }

            self.q_mutex.lockUncancelable(io);
            self.busy = false;
            if (self.queue.items.len == 0) self.idle_cond.broadcast(io);
            self.q_mutex.unlock(io);
            const t = monoMs();
            since_sweep += t - last;
            last = t;
        }
    }

    // ---- one launch ---------------------------------------------------------

    fn runJob(self: *Launcher, job: Job) void {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        if (self.isStopping()) return;

        var snap = (self.snapshot(a, job.agent) catch |err| return self.logger.write(.err, "launch: {s}: {t}", .{ job.agent, err })) orelse
            return self.logger.write(.warn, "launch: dropped {s}: no such agent", .{job.agent});
        if (!self.gate(snap, job)) return;
        if (job.prompt.len > 0) snap.a.prompt = job.prompt;

        const argv = self.prepare(a, snap, job.mode) catch |err| return self.fail(a, job, err);

        for (self.opts.attempts_ms, 1..) |delay, n| {
            if (!self.pause(delay)) return;
            if (n > 1) {
                // A pause, sleep or newer launch can land between attempts.
                const now_snap = (self.snapshot(a, job.agent) catch |err| return self.logger.write(.err, "launch: {s}: {t}", .{ job.agent, err })) orelse return;
                if (!self.gate(now_snap, job)) return;
            }
            const tab = self.opener.openFn(self.opener.ctx, a, job.agent, snap.a.cwd, argv) catch |err| {
                if (err == error.Stopping or self.isStopping()) return;
                self.logger.write(.warn, "launch: {s} attempt {d} failed: {t}", .{ job.agent, n, err });
                if (n == self.opts.attempts_ms.len) return self.fail(a, job, err);
                continue;
            };
            return self.logger.write(.info, "launch: {s} opened in {s} ({t})", .{ job.agent, tab.window, job.mode });
        }
    }

    /// The gate (call 7): true when this job may open a tab. A drop because a pause or sleep got
    /// there first deletes the launch file; a newer launch or an existing tab keeps it.
    fn gate(self: *Launcher, snap: Snap, job: Job) bool {
        const same = if (snap.token_hash) |h| std.mem.eql(u8, &h, &job.hash) else false;
        if (!same) {
            self.logger.write(.info, "launch: dropped {s}: a newer launch replaced it", .{job.agent});
            return false;
        }
        if (snap.bound) {
            self.logger.write(.info, "launch: dropped {s}: it already has a tab", .{job.agent});
            return false;
        }
        const ready = switch (snap.a.role) {
            .familiar => snap.state == .starting,
            .archon => snap.state == .working,
            .aeon => snap.state == .starting,
        };
        if (!ready) {
            store.deleteLaunch(rt.io(), self.data, job.agent);
            self.logger.write(.info, "launch: dropped {s}: it is {s}", .{ job.agent, model.stateWord(snap.state) });
            return false;
        }
        return true;
    }

    /// The adapter files, the brief (start and fresh), the agy record and copy; then the argv.
    fn prepare(self: *Launcher, a: Allocator, snap: Snap, mode: model.LaunchMode) ![]const []const u8 {
        const io = rt.io();
        const dirs: recipe.Dirs = .{ .data = self.data, .shared = self.shared };
        const env = self.opts.env orelse rt.env();
        const cfg = config.loadBestEffort(a, io, self.data);
        const custom_spec: ?config.HarnessSpec = if (snap.a.kind == .custom)
            (config.findHarness(cfg, snap.a.harness orelse "") orelse return error.MissingHarness)
        else
            null;
        try files.writeAdapters(a, io, self.data, self.shared, self.exes.pleroma);
        try self.writeReviewSettings(a, snap);
        if (mode != .@"resume") {
            const fresh = mode == .fresh;
            const codex_path = try recipe.codexPath(a, dirs, snap.a);
            const inline_role: ?[]const u8 = if (custom_spec) |spec|
                (if (!config.usesPlaceholder(spec, mode, "{role_file}"))
                    (if (snap.a.role == .archon) roles.archon else roles.familiar)
                else
                    null)
            else
                null;
            const bytes = switch (snap.a.role) {
                .archon => try brief.archonBriefWithRole(a, snap.a.name, snap.goal, snap.a.cwd, codex_path, snap.tail, fresh, inline_role),
                .familiar => blk: {
                    const source: ?[]const u8 = if (snap.brief_file) |p| files.readSource(a, io, p) catch |err| src: {
                        self.logger.write(.warn, "launch: {s}: can't read its brief file: {t}", .{ snap.a.id, err });
                        break :src null;
                    } else null;
                    break :blk try brief.familiarBriefWithRole(a, snap.a.name, snap.archon_name, snap.a.cwd, codex_path, source, snap.tail, fresh, inline_role);
                },
                .aeon => try brief.aeonBrief(a, model.aeonById(snap.a.id) orelse return error.UnknownAeon, snap.a.cwd, codex_path, snap.tail, snap.review),
            };
            _ = try files.writeBrief(a, io, self.shared, snap.a.id, bytes);
        }
        if (snap.a.kind == .agy) {
            try self.record(a, snap.a.cwd);
            try files.writeWorkspacePlugin(io, snap.a.cwd, try configs.agyPluginFiles(a, self.exes.pleroma));
        }
        const archon_skill = config.resolveArchonSkill(env, cfg);
        const agy_prefix = config.resolveAgyModelPrefix(env, cfg);
        return recipe.argvWith(a, self.exes, dirs, snap.a, mode, self.opts.archon_argv, .{
            .archon_skill = if (archon_skill.len > 0) archon_skill else null,
            .agy_model_prefix = agy_prefix,
            .custom_harness = custom_spec,
        });
    }

    /// Horos's review settings, when this launch may read the author's folder: his settings with that
    /// folder after shared. Every mode's argv names the file, so resume writes it too. The file is left
    /// in place after the review: the next folder launch rewrites it (writeIfChanged), and a packet-only
    /// launch never reads it (its argv names aeon-settings.json).
    fn writeReviewSettings(self: *Launcher, a: Allocator, snap: Snap) !void {
        if (snap.a.role != .aeon) return;
        const folder = snap.a.author_dir orelse return;
        var dir = try std.Io.Dir.cwd().createDirPathOpen(rt.io(), self.data, .{});
        defer dir.close(rt.io());
        const sub = try std.fmt.allocPrint(a, "adapters/claude/aeon-{s}-review.json", .{snap.a.id});
        const bytes = try configs.claudeSettingsWith(a, .aeon, self.exes.pleroma, self.shared, &.{folder});
        _ = try files.writeIfChanged(rt.io(), dir, sub, bytes);
    }

    /// Adds cwd to agy-workspaces.json before its copy is written (call 1).
    fn record(self: *Launcher, a: Allocator, cwd: []const u8) !void {
        const io = rt.io();
        self.ws_mutex.lockUncancelable(io);
        defer self.ws_mutex.unlock(io);
        const list = try files.loadWorkspaces(a, io, self.data);
        for (list) |have| if (trust.samePath(have, cwd)) return;
        const more = try a.alloc([]const u8, list.len + 1);
        @memcpy(more[0..list.len], list);
        more[list.len] = cwd;
        try files.saveWorkspaces(a, io, self.data, more);
    }

    /// A final failure: the launch file goes (no token left on disk) and the agent becomes gone,
    /// unless the server is stopping or the agent's token hash no longer matches this job's. The
    /// check and the gone aren't atomic: a launch landing in between is a microseconds-wide race.
    fn fail(self: *Launcher, a: Allocator, job: Job, err: anyerror) void {
        if (self.isStopping()) return;
        const again = (self.snapshot(a, job.agent) catch |e| {
            return self.logger.write(.err, "launch: {s} failed: {t}; its state can't be read: {t}", .{ job.agent, err, e });
        }) orelse return;
        const same = if (again.token_hash) |h| std.mem.eql(u8, &h, &job.hash) else false;
        if (!same) return self.logger.write(.info, "launch: {s} failed: {t}; a newer launch replaced it", .{ job.agent, err });
        store.deleteLaunch(rt.io(), self.data, job.agent);
        const res = self.hub.submit(a, .system, .{ .gone = .{ .agent = job.agent } }) catch |e| {
            return self.logger.write(.err, "launch: {s} failed: {t}; submitting gone failed: {t}", .{ job.agent, err, e });
        };
        switch (res) {
            .accepted => self.logger.write(.warn, "launch: {s} failed: {t}; marked gone", .{ job.agent, err }),
            .refused => |r| self.logger.write(.err, "launch: {s} failed: {t}; gone was refused: {s}", .{ job.agent, err, r.message }),
        }
    }

    fn snapshot(self: *Launcher, a: Allocator, id: []const u8) !?Snap {
        const Q = struct { id: []const u8, offset: i16, shared: []const u8 };
        return self.hub.query(?Snap, a, Q{ .id = id, .offset = clock.resolveOffset(null), .shared = self.shared }, struct {
            fn f(q: Q, ar: Allocator, st: *const State) anyerror!?Snap {
                const ag = st.get(q.id) orelse return null;
                // An Aeon has no Archon: his brief names his own Codex and tail.
                const archon_id = ag.ownerArchon() orelse ag.id;
                const archon = st.get(archon_id) orelse return null;
                const review = try aeonReview(ar, st, ag, q.shared);
                return .{
                    .a = .{
                        .id = try ar.dupe(u8, ag.id),
                        .role = ag.role,
                        .name = try ar.dupe(u8, ag.name),
                        .kind = ag.kind,
                        .harness = if (ag.harness) |h| try ar.dupe(u8, h) else null,
                        .archon_id = try ar.dupe(u8, archon_id),
                        .level = ag.level,
                        .model = if (ag.model) |m| try ar.dupe(u8, m) else null,
                        .effort = ag.effort,
                        .worktree = ag.worktree,
                        .cwd = try ar.dupe(u8, ag.cwd),
                        .session_id = if (ag.session_id) |s| try ar.dupe(u8, s) else null,
                        .conversation_id = if (ag.conversation_id) |c| try ar.dupe(u8, c) else null,
                        .billing = ag.billing,
                        .review = if (review) |rv| rv.path else null,
                        .author_dir = try reviewFolder(ar, st, ag),
                    },
                    .state = ag.state,
                    .token_hash = ag.token_hash,
                    .bound = ag.rex_block != null,
                    .goal = try ar.dupe(u8, archon.goal orelse ""),
                    .brief_file = if (ag.brief_file) |b| try ar.dupe(u8, b) else null,
                    .archon_name = try ar.dupe(u8, archon.name),
                    .tail = try tailBody(ar, st, archon_id, q.offset),
                    .review = review,
                };
            }
        }.f);
    }

    /// Sleeps ms in slices; false when stopping.
    fn pause(self: *Launcher, ms: u32) bool {
        var left = ms;
        while (left > 0) {
            if (self.isStopping()) return false;
            const step: u32 = @min(left, slice_ms);
            std.Io.sleep(rt.io(), .fromMilliseconds(step), .awake) catch return false;
            left -= step;
        }
        return !self.isStopping();
    }

    fn now(self: *Launcher) i64 {
        return self.hub.clock.nowFn(self.hub.clock.ctx);
    }

    fn isStopping(self: *const Launcher) bool {
        return self.stopping.load(.acquire);
    }
};

/// The review an Aeon is on: his review.md in the round's folder, and a label like "Sabaoth's fix-auth,
/// round 2". Null when he reviews nothing, or when that Familiar, its Archon or its round can't be found.
fn aeonReview(arena: Allocator, st: *const State, ag: *const state_mod.Agent, shared: []const u8) !?brief.AeonReview {
    const rec = ag.aeon orelse return null;
    const reviewing = rec.reviewing orelse return null;
    if (rec.round == 0) return null;
    const fam = st.get(reviewing) orelse return null;
    const owner = st.get(fam.ownerArchon() orelse return null) orelse return null;
    const dir = try verify.roundDir(arena, shared, reviewing, rec.round);
    return .{
        .path = try std.fs.path.join(arena, &.{ dir, "review.md" }),
        .label = try std.fmt.allocPrint(arena, "{s}'s {s}, round {d}", .{ owner.name, fam.name, rec.round }),
    };
}

/// The author's folder an Aeon's launch may read: the reviewed Familiar's cwd when his own record's
/// author_dir is set (the stall retry clears it, not the Familiar's gate); null otherwise.
fn reviewFolder(arena: Allocator, st: *const State, ag: *const state_mod.Agent) !?[]const u8 {
    const rec = ag.aeon orelse return null;
    if (!rec.author_dir) return null;
    const fam = st.get(rec.reviewing orelse return null) orelse return null;
    return try arena.dupe(u8, fam.cwd);
}

/// The Archon's Codex tail for a brief: codex.renderTail's entries without its own heading
/// (the brief has one), or "" when the Codex is empty (the brief then says so).
fn tailBody(arena: Allocator, st: *const State, archon_id: []const u8, offset: i16) ![]const u8 {
    if ((try st.codexOf(arena, archon_id)).len == 0) return "";
    const text = try codex.renderTail(arena, st, archon_id, 20, offset);
    const cut = std.mem.find(u8, text, "\n\n") orelse return text;
    return text[cut + 2 ..];
}

fn monoMs() i64 {
    return std.Io.Clock.awake.now(rt.io()).toMilliseconds();
}

/// The gone boot sends: resync, so it never relaunches a reviewing Aeon (it could race up's UI step).
pub fn bootGone(id: []const u8) core.Command {
    return .{ .gone = .{ .agent = id, .resync = true } };
}
