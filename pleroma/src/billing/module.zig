//! Serve's half of the API billing module. The runner's reports (turn, result, retry) go into
//! the tally, and the module decides when an API Familiar moves to the subscription. Core
//! carries each switch out through switch_billing; it never sees the budget (Ruling 4).
//!
//! - A refusal switches at once. The budget and the switch being off switch a Familiar only at
//!   the end of its turn and its background work, never mid-turn (Rulings 12-15).
//! - Every switch sets fresh when a --resume would fail: Claude Code keeps no transcript for the
//!   Familiar's session (preflight's own check). Only when that can't be checked (no USERPROFILE,
//!   or no session id) does the tally decide: no spend, no conversation (Ruling 30).
//! - The turn memory isn't persisted: after a restart, an idle Familiar waits for its next report.
//!   Serve's start sweeps once, as a reload does (sweepAtStart): a resume checks only the key.
//! - A sweep closes a live Familiar's tab only on turn memory from its current launch.
//!
//! Lock order: the module's mutex guards the config and the turn memory, and is never held while
//! the module calls the hub. It may take the tally's mutex (budgetAt), never the reverse. The hub
//! never calls the module.

const std = @import("std");
const Allocator = std.mem.Allocator;
const model = @import("../core/model.zig");
const identity = @import("../core/identity.zig");
const state_mod = @import("../core/state.zig");
const hub_mod = @import("../server/hub.zig");
const log = @import("../log.zig");
const apikey = @import("apikey.zig");
const config = @import("config.zig");
const money = @import("money.zig");
const rules = @import("rules.zig");
const tally = @import("tally.zig");
const stream = @import("stream.zig");
const preflight = @import("../agents/preflight.zig");

pub const Reply = struct { line: []const u8, switching: bool = false, why: ?[]const u8 = null };
pub const View = struct { enabled: bool, source: config.Source, key: bool, budget: money.Budget, agents: []const tally.AgentSpend };

pub const off_text = "API billing was turned off on this machine";

/// Why a Familiar moves to the subscription.
const Why = struct { reason: model.SwitchReason, detail: []const u8 };

/// The switch and the budget, as config.json (and PLEROMA_API_BILLING) gave them.
const Cfg = struct { enabled: bool, budget_musd: u64, source: config.Source };

/// What serve knows of an API Familiar's turns since serve started, for one launch.
const Turn = struct {
    /// The launch the memory is for: a new launch (a resume after a pause or a loss) is a new
    /// runner, and none of the old one's turns, background work or hold carries over.
    launch: ?identity.TokenHash = null,
    /// A turn was reported, and the result that ends it hasn't come.
    running: bool = false,
    /// The last result said background work still runs, or its deliveries are still to come.
    background: bool = false,
    /// A turn reported over the budget (or with the switch off) while background work ran. The
    /// runner holds every line from then on, so the switch comes at the end of that work, for
    /// this reason, even if the budget is raised meanwhile. The detail is owned by gpa.
    held: ?struct { reason: model.SwitchReason, detail: []u8 } = null,
};

/// What report reads of the reporting agent.
const Seen = struct {
    id: []const u8,
    /// The running process's launch.
    launch: ?identity.TokenHash,
    state: model.AgentState,
    pending: bool,
    detail: []const u8,
};

/// A Familiar whose running process was launched on the API, copied into arena; null for any
/// other agent.
fn seeAgent(id: []const u8, arena: Allocator, st: *const state_mod.State) anyerror!?Seen {
    const a = st.get(id) orelse return null;
    if (a.role != .familiar or a.launched_billing != .api) return null;
    return .{
        .id = try arena.dupe(u8, a.id),
        .launch = a.token_hash,
        .state = a.state,
        .pending = a.switchPending(),
        .detail = try arena.dupe(u8, a.switch_detail orelse ""),
    };
}

const Live = struct { id: []const u8, state: model.AgentState, launch: ?identity.TokenHash };

/// Every Familiar whose next launch is on the API and that isn't finished.
fn apiFamiliars(_: void, arena: Allocator, st: *const state_mod.State) anyerror![]const Live {
    var out: std.ArrayList(Live) = .empty;
    for (st.agents()) |a| {
        if (a.role != .familiar or a.billing != .api or a.state == .done or a.state == .failed) continue;
        try out.append(arena, .{ .id = try arena.dupe(u8, a.id), .state = a.state, .launch = a.token_hash });
    }
    return out.items;
}

/// A Claude agent's session id, copied into arena; null when it has none.
fn sessionOf(id: []const u8, arena: Allocator, st: *const state_mod.State) anyerror!?[]const u8 {
    const a = st.get(id) orelse return null;
    if (a.kind != .claude) return null;
    const s = a.session_id orelse return null;
    return try arena.dupe(u8, s);
}

/// What a report decides, before the hub is called.
const Decision = union(enum) {
    none,
    /// Reply switching with this detail; the switch itself waits.
    hold: []const u8,
    switch_now: Why,
};

/// detail with each run of control characters as one space, and no space at its end: it goes
/// into the Archon's mail and the relaunch prompt.
fn oneLine(arena: Allocator, detail: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var gap = false;
    for (detail) |c| {
        if (c < 0x20 or c == 0x7f) {
            gap = true;
            continue;
        }
        if (gap and out.items.len > 0 and out.items[out.items.len - 1] != ' ') try out.append(arena, ' ');
        gap = false;
        try out.append(arena, c);
    }
    return std.mem.trimEnd(u8, out.items, " ");
}

pub const Module = struct {
    gpa: Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    /// Borrowed, as the Tally borrows it: it must outlive the Module.
    data: []const u8,
    hub: *hub_mod.Hub,
    logger: log.Log,
    tally: tally.Tally,
    /// Guards cfg and turns.
    mutex: std.Io.Mutex = .init,
    cfg: Cfg,
    /// Keyed by agent id; the keys are owned.
    turns: std.StringHashMapUnmanaged(Turn) = .empty,

    /// Reads config.json and api-spend.json; never fails. Place the Module where it stays before
    /// any thread uses it, and don't copy it after.
    pub fn init(gpa: Allocator, io: std.Io, env: *const std.process.Environ.Map, data: []const u8, hub: *hub_mod.Hub, logger: log.Log, offset_min: ?i16) Module {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        return .{
            .gpa = gpa,
            .io = io,
            .env = env,
            .data = data,
            .hub = hub,
            .logger = logger,
            .tally = tally.Tally.init(gpa, io, data, logger, offset_min),
            .cfg = loadConfig(arena_state.allocator(), io, env, data, logger),
        };
    }

    pub fn deinit(self: *Module) void {
        var it = self.turns.iterator();
        while (it.next()) |e| {
            self.gpa.free(e.key_ptr.*);
            if (e.value_ptr.held) |h| self.gpa.free(h.detail);
        }
        self.turns.deinit(self.gpa);
        self.tally.deinit();
        self.* = undefined;
    }

    pub fn enabled(self: *Module) bool {
        return self.current().enabled;
    }

    /// This month's spend against the budget.
    pub fn budget(self: *Module, now_ms: i64) money.Budget {
        return self.tally.budgetAt(now_ms, self.current().budget_musd);
    }

    /// One runner report from agent_id. An agent that isn't a Familiar running on the API gets
    /// an empty line, and nothing changes. A result's cost is counted first, even from a
    /// Familiar already switching or finished; a switching one is told so again.
    pub fn report(self: *Module, arena: Allocator, now_ms: i64, agent_id: []const u8, r: stream.Report) !Reply {
        const seen = (try self.hub.query(?Seen, arena, agent_id, seeAgent)) orelse return .{ .line = "" };
        const id = seen.id;

        // The process spent it, whatever happens next.
        var crossed = false;
        if (r == .result) {
            if (r.result.cost_musd) |total| {
                const added = try self.tally.add(now_ms, id, total, self.current().budget_musd);
                crossed = added.crossed;
            }
        }

        const decision: Decision = if (seen.pending)
            .{ .hold = seen.detail }
        else if (seen.state == .done or seen.state == .failed)
            .none
        else
            try self.decide(arena, now_ms, id, seen.launch, r);
        const why: ?[]const u8 = switch (decision) {
            .none => null,
            .hold => |d| d,
            .switch_now => |w| try self.switchTo(arena, id, w),
        };

        if (crossed) {
            if (try self.mustSwitch(arena, now_ms)) |w| try self.sweepExcept(arena, w, id);
        }
        return .{ .line = try money.tallyText(arena, self.budget(now_ms)), .switching = why != null, .why = why };
    }

    /// Reads config.json again. Turning the switch off moves every API Familiar; so does a
    /// budget the month's spend is now over (a lowered one, or the switch turned on over it).
    pub fn reload(self: *Module, arena: Allocator, now_ms: i64) !void {
        const next = loadConfig(arena, self.io, self.env, self.data, self.logger);
        const was = blk: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            const was = self.cfg;
            self.cfg = next;
            break :blk was;
        };
        if (was.enabled and !next.enabled) return self.sweep(arena, now_ms, .module_off, off_text);
        if (next.enabled) {
            const b = self.budget(now_ms);
            if (b.over()) return self.sweep(arena, now_ms, .budget, try money.budgetUsedText(arena, b));
        }
    }

    /// Moves every API Familiar that can move now: one in review, pausing, paused or lost only
    /// flips, and a live one that serve knows is idle in its current launch, with no background
    /// work, has its tab closed. The rest move at their next report.
    pub fn sweep(self: *Module, arena: Allocator, now_ms: i64, reason: model.SwitchReason, detail: []const u8) !void {
        _ = now_ms;
        return self.sweepExcept(arena, .{ .reason = reason, .detail = detail }, null);
    }

    /// Serve's start, once its hub and agents are up: the sweep a reload makes. With the switch
    /// off, or the month over the budget, every API Familiar moves (one serve hasn't heard from
    /// since it started moves at its next report). A resume checks only the key, so a paused one
    /// would otherwise relaunch on it. Never fails: a problem is logged.
    pub fn sweepAtStart(self: *Module, now_ms: i64) void {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const why = (self.mustSwitch(arena, now_ms) catch |err| {
            self.logger.write(.err, "api billing: the sweep at start failed: {t}", .{err});
            return;
        }) orelse return;
        self.sweepExcept(arena, why, null) catch |err| self.logger.write(.err, "api billing: the sweep at start failed: {t}", .{err});
    }

    pub fn view(self: *Module, arena: Allocator, now_ms: i64) !View {
        const c = self.current();
        return .{
            .enabled = c.enabled,
            .source = c.source,
            .key = apikey.keyPresent(self.io, self.data),
            .budget = self.tally.budgetAt(now_ms, c.budget_musd),
            .agents = try self.spend(arena),
        };
    }

    /// Writes the tally's unwritten changes, as at serve's stop.
    pub fn flush(self: *Module) void {
        self.tally.flush();
    }

    // ---- inside -------------------------------------------------------------

    fn current(self: *Module) Cfg {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.cfg;
    }

    /// Why every API Familiar must move now, or null while it may stay. Call with the mutex held.
    fn mustSwitchLocked(self: *Module, arena: Allocator, now_ms: i64) !?Why {
        if (!self.cfg.enabled) return .{ .reason = .module_off, .detail = off_text };
        const b = self.tally.budgetAt(now_ms, self.cfg.budget_musd);
        if (b.over()) return .{ .reason = .budget, .detail = try money.budgetUsedText(arena, b) };
        return null;
    }

    fn mustSwitch(self: *Module, arena: Allocator, now_ms: i64) !?Why {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.mustSwitchLocked(arena, now_ms);
    }

    /// Updates id's turn memory for r and decides, in one hold of the mutex, so no turn starts
    /// between the check and the mark.
    fn decide(self: *Module, arena: Allocator, now_ms: i64, id: []const u8, launch: ?identity.TokenHash, r: stream.Report) !Decision {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const t = try self.turnOf(id, launch);
        const must = try self.mustSwitchLocked(arena, now_ms);
        switch (r) {
            .turn => {
                if (t.held) |h| return .{ .hold = try arena.dupe(u8, h.detail) };
                if (must) |w| {
                    // The message never goes; background work still running ends first.
                    if (!t.background) return .{ .switch_now = w };
                    t.held = .{ .reason = w.reason, .detail = try self.gpa.dupe(u8, w.detail) };
                    return .{ .hold = w.detail };
                }
                t.running = true;
                return .none;
            },
            .retry => |err| {
                if (try rules.retryRefusal(arena, err)) |d| return .{ .switch_now = .{ .reason = .api_refused, .detail = d } };
                if (t.held) |h| return .{ .hold = try arena.dupe(u8, h.detail) };
                return .none;
            },
            .result => |res| {
                // A background delivery's result (unprompted) never ends the turn that runs: the
                // runner tells them apart by claude's echo of each message (billing/stream.zig).
                if (!res.unprompted) t.running = false;
                t.background = res.background;
                if (try rules.resultRefusal(arena, .{ .is_error = res.is_error, .api_error_status = res.api_error_status, .text = res.text orelse "" })) |d|
                    return .{ .switch_now = .{ .reason = .api_refused, .detail = d } };
                const idle = !t.running and !t.background;
                if (t.held) |h| {
                    if (idle) return .{ .switch_now = .{ .reason = h.reason, .detail = try arena.dupe(u8, h.detail) } };
                    return .{ .hold = try arena.dupe(u8, h.detail) };
                }
                if (must) |w| if (idle) return .{ .switch_now = w };
                return .none;
            },
        }
    }

    /// id's turn memory for launch, made on the launch's first report. Call with the mutex held.
    fn turnOf(self: *Module, id: []const u8, launch: ?identity.TokenHash) !*Turn {
        const gop = try self.turns.getOrPut(self.gpa, id);
        if (!gop.found_existing) {
            gop.key_ptr.* = self.gpa.dupe(u8, id) catch |err| {
                self.turns.removeByPtr(gop.key_ptr);
                return err;
            };
            gop.value_ptr.* = .{ .launch = launch };
        } else if (!std.meta.eql(gop.value_ptr.launch, launch)) {
            if (gop.value_ptr.held) |h| self.gpa.free(h.detail);
            gop.value_ptr.* = .{ .launch = launch };
        }
        return gop.value_ptr;
    }

    fn sweepExcept(self: *Module, arena: Allocator, why: Why, except: ?[]const u8) !void {
        const live = try self.hub.query([]const Live, arena, {}, apiFamiliars);
        var picked: std.ArrayList([]const u8) = .empty;
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            for (live) |f| {
                if (except) |e| if (std.mem.eql(u8, e, f.id)) continue;
                // A live tab closes now only on what its running process reported. Memory from an
                // earlier launch says nothing of the new runner, whose tab may not be open yet:
                // that one moves at its next report (the runner reports each turn before sending it).
                const now = switch (f.state) {
                    .in_review, .pausing, .paused, .lost => true,
                    .starting, .working, .waiting, .blocked => if (self.turns.get(f.id)) |t| std.meta.eql(t.launch, f.launch) and !t.running and !t.background else false,
                    else => false,
                };
                if (now) try picked.append(arena, f.id);
            }
        }
        for (picked.items) |id| _ = try self.switchTo(arena, id, why);
    }

    /// Submits id's switch. Returns the detail to reply with when the State holds a switch for
    /// id, or null when it doesn't: a runner told it is switching holds every line, so it must
    /// never be told that with no switch to close its tab.
    fn switchTo(self: *Module, arena: Allocator, id: []const u8, why: Why) !?[]const u8 {
        const detail = try oneLine(arena, why.detail);
        const fresh = try self.noConversation(arena, id);
        switch (try self.hub.submit(arena, .system, .{ .switch_billing = .{ .agent = id, .reason = why.reason, .detail = detail, .fresh = fresh } })) {
            .accepted => |a| if (!std.mem.eql(u8, a.events_json, "[]")) {
                self.logger.write(.info, "api billing: {s} moves to the subscription ({t}{s}): {s}", .{ id, why.reason, if (fresh) ", fresh" else "", detail });
                return detail;
            },
            .refused => |r| self.logger.write(.err, "api billing: switch_billing for {s} was refused ({t}): {s}", .{ id, r.code, r.message }),
        }
        // Nothing moved now; it may have moved already.
        const s = (try self.hub.query(?Seen, arena, id, seeAgent)) orelse return null;
        return if (s.pending) s.detail else null;
    }

    /// A relaunch with --resume would fail: Claude Code keeps no transcript for id's session, by
    /// the check preflight makes for a resume, under serve's USERPROFILE. When that can't be
    /// checked (no USERPROFILE, or no session id), no spend in the tally means no conversation.
    fn noConversation(self: *Module, arena: Allocator, id: []const u8) !bool {
        if (try self.hub.query(?[]const u8, arena, id, sessionOf)) |session| {
            const homes: ?preflight.Homes = preflight.homesFromEnv(arena, self.env) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => null,
            };
            if (homes) |h| return !preflight.claudeTranscript(arena, self.io, h.claude_projects, session);
        }
        return self.tally.agentTotal(id) == 0;
    }

    /// Every agent's spend, copied into arena. The Tally has no listing; its mutex guards it.
    fn spend(self: *Module, arena: Allocator) ![]const tally.AgentSpend {
        self.tally.mutex.lockUncancelable(self.io);
        defer self.tally.mutex.unlock(self.io);
        const out = try arena.alloc(tally.AgentSpend, self.tally.agents.count());
        for (self.tally.agents.keys(), self.tally.agents.values(), out) |k, v, *o| {
            o.* = .{ .id = try arena.dupe(u8, k), .last_musd = v.last_musd, .total_musd = v.total_musd };
        }
        return out;
    }
};

/// The switch and budget, keeping no pointer into arena. A problem is logged, and the defaults
/// (off) apply, with PLEROMA_API_BILLING on top.
fn loadConfig(arena: Allocator, io: std.Io, env: *const std.process.Environ.Map, data: []const u8, logger: log.Log) Cfg {
    const c = config.load(arena, io, env, data);
    if (c.problem) |p| logger.write(.warn, "api billing: {s}; using the defaults", .{p});
    return .{ .enabled = c.enabled, .budget_musd = c.budget_musd, .source = c.source };
}
