//! Tests for billing/module.zig, serve's half of the module: the runner's reports go into the
//! tally, and the module decides each switch. A TestServer's hub carries the switches out, with
//! a sink of its own recording whose tab each close_tab is for.

const std = @import("std");
const rt = @import("../rt.zig");
const core = @import("../core/core.zig");
const model = @import("../core/model.zig");
const state_mod = @import("../core/state.zig");
const hub_mod = @import("../server/hub.zig");
const testkit = @import("../server/testkit.zig");
const module = @import("module.zig");
const stream = @import("stream.zig");

const testing = std.testing;
const gpa = testing.allocator;
const t0 = testkit.t0;

const on = "{\"api_billing\":{\"enabled\":true}}";
const off_text = "API billing was turned off on this machine";

/// Records the agent of every close_tab the hub runs.
const Closes = struct {
    mutex: std.Io.Mutex = .init,
    agents: std.ArrayList([]u8) = .empty,

    fn sink(self: *Closes) hub_mod.Sink {
        return .{ .ctx = self, .run = run };
    }

    fn run(ctx: ?*anyopaque, hub: *hub_mod.Hub, effect: core.Effect) void {
        _ = hub;
        if (effect != .close_tab) return;
        const self: *Closes = @ptrCast(@alignCast(ctx.?));
        self.mutex.lockUncancelable(rt.io());
        defer self.mutex.unlock(rt.io());
        const id = gpa.dupe(u8, effect.close_tab.agent) catch @panic("oom");
        self.agents.append(gpa, id) catch @panic("oom");
    }

    fn deinit(self: *Closes) void {
        for (self.agents.items) |a| gpa.free(a);
        self.agents.deinit(gpa);
    }
};

/// What a test reads of an agent, copied out of the State under the hub's lock.
const Seen = struct {
    state: model.AgentState,
    billing: model.Billing,
    pending: bool,
    reason: ?model.SwitchReason,
    detail: ?[]const u8,
    fresh: bool,
};

fn seeAgent(id: []const u8, arena: std.mem.Allocator, st: *const state_mod.State) anyerror!Seen {
    const a = st.get(id) orelse return error.TestUnexpectedResult;
    return .{
        .state = a.state,
        .billing = a.billing,
        .pending = a.switchPending(),
        .reason = a.switch_reason,
        .detail = if (a.switch_detail) |d| try arena.dupe(u8, d) else null,
        .fresh = a.switch_fresh,
    };
}

/// A TestServer with Sabaoth's world, a data folder holding config.json, and a Module over it.
/// Initialise in place.
const Rig = struct {
    dir: testkit.ExeDir,
    env: std.process.Environ.Map,
    closes: Closes,
    ts: testkit.TestServer,
    m: module.Module,
    arena_state: std.heap.ArenaAllocator,

    fn init(r: *Rig, config_json: []const u8) !void {
        return r.initWith(config_json, null);
    }

    /// spend_json, when set, is the api-spend.json the Module finds at its start.
    fn initWith(r: *Rig, config_json: []const u8, spend_json: ?[]const u8) !void {
        r.dir = try testkit.ExeDir.init();
        r.env = std.process.Environ.Map.init(gpa);
        r.closes = .{};
        r.arena_state = .init(gpa);
        try r.writeConfig(config_json);
        if (spend_json) |s| try r.dir.tmp.dir.writeFile(rt.io(), .{ .sub_path = "data/api-spend.json", .data = s });
        try r.ts.startWith(&.{r.closes.sink()});
        // Room for every API Familiar a test spawns beside fix-auth and tests.
        r.ts.hub.opts.limits.familiars_per_archon = 12;
        try r.ts.world();
        r.m = module.Module.init(gpa, rt.io(), &r.env, r.dir.data, &r.ts.hub, r.ts.mlog.log(), -360);
    }

    fn deinit(r: *Rig) void {
        r.m.deinit();
        r.ts.stop();
        r.closes.deinit();
        r.arena_state.deinit();
        r.env.deinit();
        r.dir.deinit();
    }

    fn arena(r: *Rig) std.mem.Allocator {
        return r.arena_state.allocator();
    }

    fn writeConfig(r: *Rig, json: []const u8) !void {
        try r.dir.tmp.dir.writeFile(rt.io(), .{ .sub_path = "data/config.json", .data = json });
    }

    /// Sabaoth spawns slug on the API key (no preflight here), and it works.
    fn paid(r: *Rig, comptime slug: []const u8) ![]const u8 {
        const id = "sabaoth/" ++ slug;
        try r.ts.ok(.{ .agent = "sabaoth" }, .{ .spawn = .{ .slug = slug, .agent = .claude, .billing = .api } });
        try r.ts.ok(.system, .{ .program_status = .{ .agent = id, .status = .{ .state = .working } } });
        return id;
    }

    fn report(r: *Rig, id: []const u8, rep: stream.Report) !module.Reply {
        const reply = try r.m.report(r.arena(), t0, id, rep);
        r.ts.hub.drain();
        return reply;
    }

    fn turn(r: *Rig, id: []const u8) !module.Reply {
        return r.report(id, .turn);
    }

    /// A result whose conversation total is cost_musd.
    fn result(r: *Rig, id: []const u8, cost_musd: ?u64, background: bool) !module.Reply {
        return r.report(id, .{ .result = ok(cost_musd, background) });
    }

    fn see(r: *Rig, id: []const u8) !Seen {
        return r.ts.hub.query(Seen, r.arena(), id, seeAgent);
    }

    /// How many close_tabs the hub has run for id.
    fn closed(r: *Rig, id: []const u8) usize {
        r.ts.hub.drain();
        r.closes.mutex.lockUncancelable(rt.io());
        defer r.closes.mutex.unlock(rt.io());
        var n: usize = 0;
        for (r.closes.agents.items) |a| {
            if (std.mem.eql(u8, a, id)) n += 1;
        }
        return n;
    }

    /// id's total in the module's view; 0 when the tally doesn't list it.
    fn total(r: *Rig, id: []const u8) !u64 {
        const v = try r.m.view(r.arena(), t0);
        for (v.agents) |a| {
            if (std.mem.eql(u8, a.id, id)) return a.total_musd;
        }
        return 0;
    }

    /// Expects id moved to the subscription for reason with detail.
    fn expectSwitched(r: *Rig, id: []const u8, reason: model.SwitchReason, detail: []const u8) !void {
        const s = try r.see(id);
        try testing.expectEqual(model.Billing.subscription, s.billing);
        try testing.expectEqual(reason, s.reason.?);
        try testing.expectEqualStrings(detail, s.detail.?);
    }

    /// Points USERPROFILE/HOME at <tmp>/home, whose .claude/projects is where preflight looks for a
    /// transcript. Without it (the other tests), a switch's fresh falls back to the tally.
    fn useHome(r: *Rig) !void {
        try r.dir.tmp.dir.createDirPath(rt.io(), "home/.claude/projects/proj");
        const home = try std.fs.path.join(r.arena(), &.{ r.dir.root, "home" });
        try r.env.put("USERPROFILE", home);
        try r.env.put("HOME", home);
    }

    /// Writes session's transcript, as Claude Code keeps it.
    fn transcript(r: *Rig, session: []const u8) !void {
        const sub = try std.fmt.allocPrint(r.arena(), "home/.claude/projects/proj/{s}.jsonl", .{session});
        try r.dir.tmp.dir.writeFile(rt.io(), .{ .sub_path = sub, .data = "{}\n" });
    }

    /// id's Claude session id, from the State.
    fn sessionOf(r: *Rig, id: []const u8) ![]const u8 {
        return r.ts.hub.query([]const u8, r.arena(), id, struct {
            fn run(agent: []const u8, a: std.mem.Allocator, st: *const state_mod.State) anyerror![]const u8 {
                return a.dupe(u8, st.get(agent).?.session_id.?);
            }
        }.run);
    }

    fn expectApi(r: *Rig, id: []const u8) !void {
        try testing.expectEqual(model.Billing.api, (try r.see(id)).billing);
    }
};

fn ok(cost_musd: ?u64, background: bool) stream.ResultReport {
    return .{
        .cost_musd = cost_musd,
        .is_error = false,
        .api_error_status = null,
        .terminal_reason = null,
        .text = null,
        .background = background,
        .unprompted = false,
    };
}

/// A result no message started: a background delivery's turn, which the runner reports apart.
fn unprompted(cost_musd: ?u64, background: bool) stream.ResultReport {
    var r = ok(cost_musd, background);
    r.unprompted = true;
    return r;
}

fn failed(cost_musd: ?u64, status: u16, text: []const u8) stream.ResultReport {
    return .{
        .cost_musd = cost_musd,
        .is_error = true,
        .api_error_status = status,
        .terminal_reason = null,
        .text = text,
        .background = false,
        .unprompted = false,
    };
}

fn expectSwitching(reply: module.Reply, why: []const u8) !void {
    try testing.expect(reply.switching);
    try testing.expectEqualStrings(why, reply.why.?);
}

fn expectNotSwitching(reply: module.Reply) !void {
    try testing.expect(!reply.switching);
    try testing.expect(reply.why == null);
}

/// A Familiar's runner: its own Stream, with each report going to the module, as runner.zig
/// sends them.
const Runner = struct {
    r: *Rig,
    id: []const u8,
    s: stream.Stream = .{},

    /// The next message: its turn report, then the message itself unless the reply says switching.
    fn say(self: *Runner, text: []const u8) !module.Reply {
        const reply = try self.r.turn(self.id);
        if (!reply.switching) _ = try self.s.userMessage(self.r.arena(), text);
        return reply;
    }

    /// One line of claude's stdout: the reply to its report, or null when it gave none.
    fn line(self: *Runner, json: []const u8) !?module.Reply {
        const out = try self.s.onLine(self.r.arena(), json);
        const rep = out.report orelse return null;
        return try self.r.report(self.id, rep);
    }
};

fn reported(reply: ?module.Reply) !module.Reply {
    return reply orelse error.TestExpectedReport;
}

/// claude's result line for a turn: its text, the conversation's total, and the origin of a turn
/// no message started.
fn resultLine(r: *Rig, text: []const u8, total_usd: []const u8, origin: ?[]const u8) ![]const u8 {
    return std.fmt.allocPrint(r.arena(), "{{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":false,\"num_turns\":1,\"result\":\"{s}\",\"total_cost_usd\":{s}{s}{s}}}", .{ text, total_usd, if (origin != null) ",\"origin\":" else "", origin orelse "" });
}

/// claude's echo of a message it takes into a turn.
fn echoLine(r: *Rig, text: []const u8) ![]const u8 {
    return std.fmt.allocPrint(r.arena(), "{{\"type\":\"user\",\"message\":{{\"role\":\"user\",\"content\":\"{s}\"}},\"parent_tool_use_id\":null,\"isReplay\":true}}", .{text});
}

const subagent_started = "{\"type\":\"system\",\"subtype\":\"task_started\",\"task_id\":\"a-sub\",\"description\":\"read big.txt\",\"is_backgrounded\":true,\"task_type\":\"local_agent\"}";
const subagent_ended = "{\"type\":\"system\",\"subtype\":\"task_notification\",\"task_id\":\"a-sub\",\"status\":\"completed\"}";
const fg_subagent_started = "{\"type\":\"system\",\"subtype\":\"task_started\",\"task_id\":\"a-fg\",\"description\":\"check the build\",\"is_backgrounded\":false,\"task_type\":\"local_agent\"}";
const fg_subagent_ended = "{\"type\":\"system\",\"subtype\":\"task_notification\",\"task_id\":\"a-fg\",\"status\":\"completed\"}";
/// A dev server run in the background: it never ends, so no notification ever comes for it.
const server_started = "{\"type\":\"system\",\"subtype\":\"task_started\",\"task_id\":\"b-dev\",\"tool_use_id\":\"toolu_dev\",\"description\":\"Run the dev server\",\"is_backgrounded\":true,\"task_type\":\"local_bash\"}";
const handback_origin = "{\"kind\":\"peer\",\"from\":\"a-sub\",\"handback\":true}";
const handback_echo = "{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":\"<agent-message from=\\\"a-sub\\\">[Subagent hand-back] KIWI</agent-message>\"},\"parent_tool_use_id\":null,\"isReplay\":true,\"isSynthetic\":true,\"origin\":" ++ handback_origin ++ "}";
const notification_echo = "{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":\"<task-notification>done</task-notification>\"},\"parent_tool_use_id\":null,\"isReplay\":true,\"origin\":{\"kind\":\"task-notification\",\"producer\":\"session-task\"}}";
/// The empty turn claude may run for a task notification: num_turns 0, no text, the same total.
const empty_result = "{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":false,\"num_turns\":0,\"result\":\"\",\"total_cost_usd\":0.001,\"origin\":{\"kind\":\"task-notification\",\"producer\":\"session-task\"}}";

test "a turn's cost goes into the tally, and the reply carries the line" {
    var r: Rig = undefined;
    try r.init(on);
    defer r.deinit();
    const paid = try r.paid("paid");

    const t = try r.turn(paid);
    try testing.expectEqualStrings("Nov $0.00 of $100", t.line);
    try expectNotSwitching(t);
    const res = try r.result(paid, 12_300, false);
    try testing.expectEqualStrings("Nov $0.01 of $100", res.line);
    try expectNotSwitching(res);
    try testing.expectEqual(@as(u64, 12_300), try r.total(paid));

    const v = try r.m.view(r.arena(), t0);
    try testing.expect(v.enabled);
    try testing.expectEqual(@import("config.zig").Source.config, v.source);
    try testing.expect(!v.key);
    try testing.expectEqual(@as(u64, 12_300), v.budget.spent_musd);
    try testing.expectEqual(@as(u64, 100_000_000), v.budget.budget_musd);
    try testing.expectEqual(@as(u4, 11), v.budget.at.month);

    // A subscription Familiar, an Archon and an unknown agent get no line and add nothing.
    for ([_][]const u8{ "sabaoth/fix-auth", "sabaoth", "sabaoth/ghost" }) |id| {
        try testing.expectEqualStrings("", (try r.turn(id)).line);
        const other = try r.result(id, 12_300, false);
        try testing.expectEqualStrings("", other.line);
        try expectNotSwitching(other);
        try testing.expectEqual(@as(u64, 0), try r.total(id));
    }
    try testing.expectEqual(@as(u64, 12_300), (try r.m.view(r.arena(), t0)).budget.spent_musd);
    try testing.expectEqual(model.Billing.subscription, (try r.see("sabaoth/fix-auth")).billing);
    try r.expectApi(paid);
}

test "a refusal switches at once" {
    var r: Rig = undefined;
    try r.init(on);
    defer r.deinit();
    const paid = try r.paid("paid");
    const scoped = try r.paid("scoped");
    const busy = try r.paid("busy");

    _ = try r.turn(paid);
    _ = try r.result(paid, 10_000, false);
    _ = try r.turn(paid);
    const auth = try r.report(paid, .{ .retry = "authentication_failed" });
    try expectSwitching(auth, "the API refused the key: authentication_failed");
    try r.expectSwitched(paid, .api_refused, "the API refused the key: authentication_failed");
    try testing.expectEqual(@as(usize, 1), r.closed(paid));
    // It had a billed turn, so its relaunch resumes the conversation.
    try testing.expect(!(try r.see(paid)).fresh);

    // Its first turn is refused, with no cost reported: no conversation worth resuming.
    _ = try r.turn(scoped);
    const sc = try r.report(scoped, .{ .result = failed(null, 400, "This API key is not scoped to a workspace") });
    try expectSwitching(sc, "the API refused the key: This API key is not scoped to a workspace");
    try r.expectSwitched(scoped, .api_refused, "the API refused the key: This API key is not scoped to a workspace");
    try testing.expectEqual(@as(usize, 1), r.closed(scoped));
    try testing.expect((try r.see(scoped)).fresh);

    // The detail is one line: it goes into the Archon's mail and the relaunch prompt.
    const multi = try r.paid("multi");
    _ = try r.turn(multi);
    const ml = try r.report(multi, .{ .result = failed(1_000, 400, "Your credit balance is too low.\nAdd funds.\r\n") });
    const one_line = "the API refused the key: Your credit balance is too low. Add funds.";
    try expectSwitching(ml, one_line);
    try r.expectSwitched(multi, .api_refused, one_line);

    // An overload or a retry that isn't a refusal doesn't switch.
    _ = try r.turn(busy);
    try expectNotSwitching(try r.report(busy, .{ .retry = "rate_limit" }));
    try expectNotSwitching(try r.report(busy, .{ .result = failed(2_000, 529, "Overloaded") }));
    try r.expectApi(busy);
    try testing.expectEqual(@as(usize, 0), r.closed(busy));
    try testing.expectEqual(@as(u64, 2_000), try r.total(busy));
}

const budget_002 = "{\"api_billing\":{\"enabled\":true,\"budget_usd\":0.02}}";
const used_002 = "the API budget for November is used up ($0.02 of $0.02)";

test "the budget switches each Familiar at the end of its turn, never mid-turn" {
    var r: Rig = undefined;
    try r.init(budget_002);
    defer r.deinit();
    const a = try r.paid("a");
    const b = try r.paid("b");
    const c = try r.paid("c");
    const d = try r.paid("d");

    _ = try r.turn(b);
    _ = try r.result(b, 5_000, false);
    _ = try r.turn(c);
    _ = try r.turn(d);
    _ = try r.result(d, 0, true);

    _ = try r.turn(a);
    const crossing = try r.result(a, 16_000, false);
    try expectSwitching(crossing, used_002);
    try testing.expectEqualStrings("Nov $0.02 of $0.02 · budget used up", crossing.line);
    try r.expectSwitched(a, .budget, used_002);
    try testing.expectEqual(@as(usize, 1), r.closed(a));
    // b was idle: the sweep closes its tab.
    try r.expectSwitched(b, .budget, used_002);
    try testing.expectEqual(@as(usize, 1), r.closed(b));
    try testing.expect(!(try r.see(b)).fresh);
    // c is mid-turn, and d's background work runs.
    try r.expectApi(c);
    try r.expectApi(d);
    try testing.expectEqual(@as(usize, 0), r.closed(c));
    try testing.expectEqual(@as(usize, 0), r.closed(d));

    try expectSwitching(try r.result(c, 0, false), used_002);
    try r.expectSwitched(c, .budget, used_002);
    try testing.expectEqual(@as(usize, 1), r.closed(c));

    try expectNotSwitching(try r.result(d, 0, true));
    try r.expectApi(d);
    try expectSwitching(try r.result(d, 0, false), used_002);
    try r.expectSwitched(d, .budget, used_002);
    try testing.expectEqual(@as(usize, 1), r.closed(d));
}

test "a turn after the budget is used up is held" {
    // serve restarted with November's spend over the budget: no turn memory is left.
    var r: Rig = undefined;
    try r.initWith(
        "{\"api_billing\":{\"enabled\":true,\"budget_usd\":0.01}}",
        "{\"v\":1,\"months\":[{\"month\":\"2026-11\",\"spent_musd\":20000}],\"agents\":[{\"id\":\"sabaoth/paid\",\"last_musd\":20000,\"total_musd\":20000}]}",
    );
    defer r.deinit();
    const paid = try r.paid("paid");
    try r.ts.ok(.system, .{ .program_status = .{ .agent = paid, .status = .{ .state = .idle } } });
    try testing.expectEqual(model.AgentState.waiting, (try r.see(paid)).state);

    const used = "the API budget for November is used up ($0.02 of $0.01)";
    const t = try r.turn(paid);
    try expectSwitching(t, used);
    try testing.expectEqualStrings("Nov $0.02 of $0.01 · budget used up", t.line);
    try r.expectSwitched(paid, .budget, used);
    try testing.expectEqual(@as(usize, 1), r.closed(paid));
    try testing.expect(!(try r.see(paid)).fresh);
    const mem = r.m.turns.get(paid);
    try testing.expect(mem == null or !mem.?.running);
}

const budget_001 = "{\"api_billing\":{\"enabled\":true,\"budget_usd\":0.01}}";
const used_001 = "the API budget for November is used up ($0.02 of $0.01)";

test "the sweep flips reviewed, paused and lost Familiars, and waits on unknown ones" {
    var r: Rig = undefined;
    try r.init(budget_001);
    defer r.deinit();
    const a = try r.paid("a");

    try r.ts.ok(.{ .agent = "sabaoth" }, .{ .spawn = .{ .slug = "rev", .agent = .claude, .cwd = "C:\\work\\app\\.worktrees\\rev", .verify = "zig build test", .billing = .api } });
    const rev = "sabaoth/rev";
    try r.ts.ok(.system, .{ .program_status = .{ .agent = rev, .status = .{ .state = .working } } });
    try r.ts.ok(.{ .agent = rev }, .{ .done = .{ .summary = "migrated the schema" } });
    const pau = try r.paid("pau");
    try r.ts.ok(.user, .{ .pause = .{ .familiar = pau } });
    try r.ts.ok(.{ .agent = pau }, .{ .codex_add = .{ .kind = .checkpoint, .text = "half done" } });
    const pin = try r.paid("pin");
    try r.ts.ok(.user, .{ .pause = .{ .familiar = pin } });
    const los = try r.paid("los");
    try r.ts.ok(.system, .{ .gone = .{ .agent = los } });
    const wai = try r.paid("wai");
    try r.ts.ok(.system, .{ .program_status = .{ .agent = wai, .status = .{ .state = .idle } } });

    try testing.expectEqual(model.AgentState.in_review, (try r.see(rev)).state);
    try testing.expectEqual(model.AgentState.paused, (try r.see(pau)).state);
    try testing.expectEqual(model.AgentState.pausing, (try r.see(pin)).state);
    try testing.expectEqual(model.AgentState.lost, (try r.see(los)).state);
    try testing.expectEqual(model.AgentState.waiting, (try r.see(wai)).state);
    const flips = [_][]const u8{ rev, pau, pin, los };
    var before: [flips.len]usize = undefined;
    for (flips, &before) |id, *n| n.* = r.closed(id);

    _ = try r.turn(a);
    try expectSwitching(try r.result(a, 20_000, false), used_001);
    for (flips, before) |id, n| {
        try r.expectSwitched(id, .budget, used_001);
        try testing.expect((try r.see(id)).pending);
        try testing.expectEqual(n, r.closed(id));
    }
    try testing.expectEqual(model.AgentState.in_review, (try r.see(rev)).state);
    try testing.expectEqual(model.AgentState.paused, (try r.see(pau)).state);

    // Serve hasn't heard from wai since it started: its next report switches it.
    try r.expectApi(wai);
    try testing.expectEqual(@as(usize, 0), r.closed(wai));
    try expectSwitching(try r.turn(wai), used_001);
    try r.expectSwitched(wai, .budget, used_001);
    try testing.expectEqual(@as(usize, 1), r.closed(wai));
}

test "turning the module off switches every API Familiar" {
    var r: Rig = undefined;
    try r.init(on);
    defer r.deinit();
    const idle = try r.paid("idle");
    const busy = try r.paid("busy");
    _ = try r.turn(idle);
    _ = try r.result(idle, 1_000, false);
    _ = try r.turn(busy);
    try testing.expect(r.m.enabled());

    try r.writeConfig("{\"api_billing\":{\"enabled\":false}}");
    try r.m.reload(r.arena(), t0);
    try testing.expect(!r.m.enabled());
    try r.expectSwitched(idle, .module_off, off_text);
    try testing.expectEqual(@as(usize, 1), r.closed(idle));
    try r.expectApi(busy);
    try testing.expectEqual(@as(usize, 0), r.closed(busy));

    const res = try r.result(busy, 3_000, false);
    try expectSwitching(res, off_text);
    try r.expectSwitched(busy, .module_off, off_text);
    try testing.expectEqual(@as(usize, 1), r.closed(busy));
    // The process still spent it.
    try testing.expectEqual(@as(u64, 3_000), try r.total(busy));
}

test "a switched Familiar's late result is still counted, and told to stop" {
    var r: Rig = undefined;
    try r.init("{\"api_billing\":{\"enabled\":true,\"budget_usd\":0.025}}");
    defer r.deinit();
    const paid = try r.paid("paid");
    const other = try r.paid("other");
    _ = try r.turn(other);
    _ = try r.result(other, 1_000, false);

    _ = try r.turn(paid);
    _ = try r.result(paid, 10_000, false);
    _ = try r.turn(paid);
    const refused = "the API refused the key: billing_error";
    try expectSwitching(try r.report(paid, .{ .retry = "billing_error" }), refused);
    try testing.expectEqual(@as(usize, 1), r.closed(paid));

    // Before its gone, its last result arrives: it is counted, and crosses the budget.
    const late = try r.result(paid, 30_000, false);
    try expectSwitching(late, refused);
    try testing.expectEqual(@as(u64, 30_000), try r.total(paid));
    try testing.expectEqual(@as(u64, 31_000), (try r.m.view(r.arena(), t0)).budget.spent_musd);
    try r.expectSwitched(paid, .api_refused, refused);
    try testing.expectEqual(@as(usize, 1), r.closed(paid));
    try expectSwitching(try r.turn(paid), refused);
    try testing.expectEqual(@as(usize, 1), r.closed(paid));
    // The crossing sweeps the others.
    try r.expectSwitched(other, .budget, "the API budget for November is used up ($0.03 of $0.03)");
    try testing.expectEqual(@as(usize, 1), r.closed(other));
}

test "a turn sent while background work runs ends at its own result, not the background's" {
    // The runner tells a background delivery's result apart (unprompted), whichever comes first.
    var r: Rig = undefined;
    try r.init(budget_001);
    defer r.deinit();
    const a = try r.paid("a");
    const x = try r.paid("x");
    const y = try r.paid("y");
    const z = try r.paid("z");
    const w = try r.paid("w");
    for ([_][]const u8{ x, z, w }) |id| {
        _ = try r.turn(id);
        _ = try r.result(id, 1_000, true);
        try expectNotSwitching(try r.turn(id));
    }
    _ = try r.turn(y);
    _ = try r.result(y, 1_000, true);

    _ = try r.turn(a);
    try expectSwitching(try r.result(a, 20_000, false), used_001);
    try r.expectApi(x);
    try r.expectApi(y);
    try r.expectApi(z);
    try r.expectApi(w);

    const used = "the API budget for November is used up ($0.02 of $0.01)";
    // w: claude merged the delivery into w's turn, so one result, w's own, ends both.
    try expectSwitching(try r.result(w, 1_000, false), used);
    try r.expectSwitched(w, .budget, used);
    try testing.expectEqual(@as(usize, 1), r.closed(w));

    // x: the background's result comes first; x's turn still runs.
    try expectNotSwitching(try r.report(x, .{ .result = unprompted(1_000, false) }));
    try r.expectApi(x);
    try testing.expectEqual(@as(usize, 0), r.closed(x));
    try expectSwitching(try r.result(x, 1_000, false), used);
    try r.expectSwitched(x, .budget, used);
    try testing.expectEqual(@as(usize, 1), r.closed(x));

    // y is idle: the background's result ends the last of its work.
    try expectSwitching(try r.report(y, .{ .result = unprompted(1_000, false) }), used);
    try r.expectSwitched(y, .budget, used);
    try testing.expectEqual(@as(usize, 1), r.closed(y));

    // z: its own result comes first, while the background work still runs; the background's
    // result then ends both.
    try expectNotSwitching(try r.result(z, 1_000, true));
    try r.expectApi(z);
    try expectSwitching(try r.report(z, .{ .result = unprompted(1_000, false) }), used);
    try r.expectSwitched(z, .budget, used);
    try testing.expectEqual(@as(usize, 1), r.closed(z));
}

test "the budget crosses on the hand-back's answer, and pong's turn switches only at its own result" {
    // Task 14's order: ping is sent while a background task runs, pong as the task ends. claude
    // runs the hand-back turn first, then pong's.
    var r: Rig = undefined;
    try r.init(budget_002);
    defer r.deinit();
    const p = try r.paid("p");
    const idle = try r.paid("idle");
    _ = try r.turn(idle);
    _ = try r.result(idle, 1_000, false);

    _ = try r.turn(p);
    try expectNotSwitching(try r.result(p, 5_000, true));
    _ = try r.turn(p);
    try expectNotSwitching(try r.result(p, 6_000, true));
    try expectNotSwitching(try r.turn(p));

    // The hand-back's answer crosses the budget: the sweep takes the idle one, not p.
    const crossing = try r.report(p, .{ .result = unprompted(19_000, false) });
    try expectNotSwitching(crossing);
    try testing.expectEqualStrings("Nov $0.02 of $0.02 · budget used up", crossing.line);
    try r.expectSwitched(idle, .budget, "the API budget for November is used up ($0.02 of $0.02)");
    try r.expectApi(p);
    try testing.expectEqual(@as(usize, 0), r.closed(p));

    const used = "the API budget for November is used up ($0.02 of $0.02)";
    try expectSwitching(try r.result(p, 19_500, false), used);
    try r.expectSwitched(p, .budget, used);
    try testing.expectEqual(@as(usize, 1), r.closed(p));
    try testing.expectEqual(@as(u64, 19_500), try r.total(p));
}

test "an unprompted result never ends the turn that runs, whatever its background" {
    // The empty result Task 14 saw ended pong's turn early (Review Focus 1). Over the budget, and
    // with the module turned off.
    var r: Rig = undefined;
    try r.init(budget_001);
    defer r.deinit();
    const a = try r.paid("a");
    const p = try r.paid("p");
    const q = try r.paid("q");
    _ = try r.turn(p);
    _ = try r.result(p, 1_000, false);
    _ = try r.turn(p);
    _ = try r.turn(q);

    _ = try r.turn(a);
    try expectSwitching(try r.result(a, 20_000, false), used_001);
    const used = "the API budget for November is used up ($0.02 of $0.01)";
    for (0..2) |_| try expectNotSwitching(try r.report(p, .{ .result = unprompted(1_000, false) }));
    try r.expectApi(p);
    try testing.expectEqual(@as(usize, 0), r.closed(p));
    try expectSwitching(try r.result(p, 1_000, false), used);
    try r.expectSwitched(p, .budget, used);

    try r.writeConfig("{\"api_billing\":{\"enabled\":false}}");
    try r.m.reload(r.arena(), t0);
    try expectNotSwitching(try r.report(q, .{ .result = unprompted(null, false) }));
    try r.expectApi(q);
    try testing.expectEqual(@as(usize, 0), r.closed(q));
    try expectSwitching(try r.result(q, null, false), off_text);
    try r.expectSwitched(q, .module_off, off_text);
    try testing.expectEqual(@as(usize, 1), r.closed(q));
}

test "case C: ping's result waits on the hand-back, and pong is held until that turn ends" {
    // The task ends during ping's turn: the runner reports ping's result with background true,
    // since the hand-back turn is still to run. Over the budget, pong's turn is held.
    var r: Rig = undefined;
    try r.init(budget_001);
    defer r.deinit();
    const a = try r.paid("a");
    const c = try r.paid("c");
    _ = try r.turn(c);
    _ = try r.result(c, 1_000, true);
    _ = try r.turn(c);

    _ = try r.turn(a);
    try expectSwitching(try r.result(a, 20_000, false), used_001);
    const used = "the API budget for November is used up ($0.02 of $0.01)";
    try expectNotSwitching(try r.result(c, 2_000, true));
    try r.expectApi(c);
    try testing.expectEqual(@as(usize, 0), r.closed(c));

    try expectSwitching(try r.turn(c), used);
    try r.expectApi(c);
    try testing.expectEqual(@as(usize, 0), r.closed(c));
    try expectSwitching(try r.report(c, .{ .result = unprompted(3_000, false) }), used);
    try r.expectSwitched(c, .budget, used);
    try testing.expectEqual(@as(usize, 1), r.closed(c));
    try testing.expectEqual(@as(u64, 3_000), try r.total(c));
}

test "a turn over the budget while background work runs is held until that work ends" {
    var r: Rig = undefined;
    try r.init(budget_001);
    defer r.deinit();
    const a = try r.paid("a");
    const bg = try r.paid("bg");
    _ = try r.turn(bg);
    _ = try r.result(bg, 1_000, true);

    _ = try r.turn(a);
    _ = try r.result(a, 20_000, false);
    const used = "the API budget for November is used up ($0.02 of $0.01)";

    // The message is held, and the tab stays open for the background work.
    try expectSwitching(try r.turn(bg), used);
    try r.expectApi(bg);
    try testing.expectEqual(@as(usize, 0), r.closed(bg));

    // The runner holds every line from now on, so the hold outlives a raised budget.
    try r.writeConfig(on);
    try r.m.reload(r.arena(), t0);
    try expectSwitching(try r.result(bg, 1_000, true), used);
    try r.expectApi(bg);
    try expectSwitching(try r.result(bg, 1_000, false), used);
    try r.expectSwitched(bg, .budget, used);
    try testing.expectEqual(@as(usize, 1), r.closed(bg));
}

test "a resumed Familiar's turns are its new process's, not the old one's" {
    // A hold, or background work, belongs to the process that reported it. Once that process is
    // paused and the Familiar resumed on the API, the new runner's first turn starts afresh.
    var r: Rig = undefined;
    try r.init(budget_001);
    defer r.deinit();
    const a = try r.paid("a");
    const held = try r.paid("held");
    const bg = try r.paid("bg");
    for ([_][]const u8{ held, bg }) |id| {
        _ = try r.turn(id);
        _ = try r.result(id, 1_000, true);
    }
    _ = try r.turn(a);
    _ = try r.result(a, 20_000, false);
    const used = "the API budget for November is used up ($0.02 of $0.01)";
    try expectSwitching(try r.turn(held), used);
    try r.expectApi(held);
    try r.expectApi(bg);

    for ([_][]const u8{ held, bg }) |id| {
        try r.ts.ok(.user, .{ .pause = .{ .familiar = id } });
        try r.ts.ok(.{ .agent = id }, .{ .codex_add = .{ .kind = .checkpoint, .text = "half done" } });
        try testing.expectEqual(model.AgentState.paused, (try r.see(id)).state);
        try r.ts.ok(.{ .agent = "sabaoth" }, .{ .@"resume" = .{ .familiar = id } });
        try testing.expectEqual(model.AgentState.starting, (try r.see(id)).state);
        try r.expectApi(id);
        const before = r.closed(id);
        try expectSwitching(try r.turn(id), used);
        try r.expectSwitched(id, .budget, used);
        try testing.expectEqual(before + 1, r.closed(id));
    }
}

test "a reload that lowers the budget below the month's spend switches idle API Familiars" {
    var r: Rig = undefined;
    try r.init(on);
    defer r.deinit();
    const p = try r.paid("p");
    _ = try r.turn(p);
    _ = try r.result(p, 50_000, false);
    try r.m.reload(r.arena(), t0);
    try r.expectApi(p);

    try r.writeConfig(budget_001);
    try r.m.reload(r.arena(), t0);
    try r.expectSwitched(p, .budget, "the API budget for November is used up ($0.05 of $0.01)");
    try testing.expectEqual(@as(usize, 1), r.closed(p));
}


test "a switch is fresh when the session has no transcript, whatever the tally holds" {
    // Ruling 30: fresh means a --resume would fail. A Familiar with spend from an earlier
    // conversation is resumed fresh: its new session has no transcript yet, so a switch on its
    // first turn must relaunch it from its brief. A --resume of the new id would find nothing.
    var r: Rig = undefined;
    try r.init(on);
    defer r.deinit();
    try r.useHome();
    const p = try r.paid("p");
    const first = try r.sessionOf(p);
    try r.transcript(first);
    _ = try r.turn(p);
    _ = try r.result(p, 10_000, false);
    try r.ts.ok(.user, .{ .pause = .{ .familiar = p } });
    try r.ts.ok(.{ .agent = p }, .{ .codex_add = .{ .kind = .checkpoint, .text = "half done" } });
    try r.ts.ok(.{ .agent = "sabaoth" }, .{ .@"resume" = .{ .familiar = p, .fresh = true } });
    try testing.expect(!std.mem.eql(u8, first, try r.sessionOf(p)));
    try testing.expectEqual(@as(u64, 10_000), try r.total(p));

    _ = try r.turn(p);
    const refused = "the API refused the key: authentication_failed";
    try expectSwitching(try r.report(p, .{ .retry = "authentication_failed" }), refused);
    try r.expectSwitched(p, .api_refused, refused);
    try testing.expect((try r.see(p)).fresh);
}

test "a switch resumes the conversation when its transcript is there, whatever the tally holds" {
    // api-spend.json was corrupt at serve's start, so the tally starts from $0. A Familiar in
    // review that a reload to off flips still has its conversation to resume.
    var r: Rig = undefined;
    try r.initWith(on, "not json");
    defer r.deinit();
    try r.useHome();
    try r.ts.ok(.{ .agent = "sabaoth" }, .{ .spawn = .{ .slug = "rev", .agent = .claude, .cwd = "C:\\work\\app\\.worktrees\\rev", .verify = "zig build test", .billing = .api } });
    const rev = "sabaoth/rev";
    try r.ts.ok(.system, .{ .program_status = .{ .agent = rev, .status = .{ .state = .working } } });
    try r.ts.ok(.{ .agent = rev }, .{ .done = .{ .summary = "migrated the schema" } });
    try testing.expectEqual(model.AgentState.in_review, (try r.see(rev)).state);
    try r.transcript(try r.sessionOf(rev));
    try testing.expectEqual(@as(u64, 0), try r.total(rev));

    try r.writeConfig("{\"api_billing\":{\"enabled\":false}}");
    try r.m.reload(r.arena(), t0);
    try r.expectSwitched(rev, .module_off, off_text);
    try testing.expect(!(try r.see(rev)).fresh);

    // A first turn refused with nothing billed: its transcript is there too, so it resumes.
    const scoped = try r.paid("scoped");
    try r.transcript(try r.sessionOf(scoped));
    try r.writeConfig(on);
    try r.m.reload(r.arena(), t0);
    _ = try r.turn(scoped);
    _ = try r.report(scoped, .{ .result = failed(null, 400, "This API key is not scoped to a workspace") });
    try r.expectSwitched(scoped, .api_refused, "the API refused the key: This API key is not scoped to a workspace");
    try testing.expect(!(try r.see(scoped)).fresh);
}

test "serve's start sweeps once: the switch off or the budget over moves a paused API Familiar" {
    // A resume checks only the key, so a paused API Familiar would otherwise relaunch on it.
    const spend_002 = "{\"v\":1,\"months\":[{\"month\":\"2026-11\",\"spent_musd\":20000}],\"agents\":[{\"id\":\"sabaoth/gone\",\"last_musd\":20000,\"total_musd\":20000}]}";
    const Case = struct { config: []const u8, moved: ?model.SwitchReason, detail: []const u8 };
    const cases = [_]Case{
        .{ .config = "{\"api_billing\":{\"enabled\":false}}", .moved = .module_off, .detail = off_text },
        .{ .config = budget_001, .moved = .budget, .detail = used_001 },
        .{ .config = on, .moved = null, .detail = "" },
    };
    for (cases) |c| {
        var r: Rig = undefined;
        try r.initWith(c.config, spend_002);
        defer r.deinit();
        const pau = try r.paid("pau");
        try r.ts.ok(.user, .{ .pause = .{ .familiar = pau } });
        try r.ts.ok(.{ .agent = pau }, .{ .codex_add = .{ .kind = .checkpoint, .text = "half done" } });
        try testing.expectEqual(model.AgentState.paused, (try r.see(pau)).state);
        const wai = try r.paid("wai");
        try r.ts.ok(.system, .{ .program_status = .{ .agent = wai, .status = .{ .state = .idle } } });
        const closes = r.closed(pau);

        r.m.sweepAtStart(t0);
        if (c.moved) |reason| {
            try r.expectSwitched(pau, reason, c.detail);
            try testing.expect((try r.see(pau)).pending);
        } else {
            try r.expectApi(pau);
            try testing.expect(!(try r.see(pau)).pending);
        }
        try testing.expectEqual(closes, r.closed(pau));
        // Serve hasn't heard from wai since it started: its next report decides.
        try r.expectApi(wai);
        try testing.expectEqual(@as(usize, 0), r.closed(wai));
    }
}

test "the sweep closes a live tab only on its current launch's turn memory" {
    // Memory from an earlier launch says nothing of the new runner, whose tab may not be open yet.
    var r: Rig = undefined;
    try r.init(budget_001);
    defer r.deinit();
    const a = try r.paid("a");
    const re = try r.paid("re");
    _ = try r.turn(re);
    _ = try r.result(re, 1_000, false);
    try r.ts.ok(.user, .{ .pause = .{ .familiar = re } });
    try r.ts.ok(.{ .agent = re }, .{ .codex_add = .{ .kind = .checkpoint, .text = "half done" } });
    try r.ts.ok(.{ .agent = "sabaoth" }, .{ .@"resume" = .{ .familiar = re } });
    try testing.expectEqual(model.AgentState.starting, (try r.see(re)).state);
    const before = r.closed(re);

    _ = try r.turn(a);
    try expectSwitching(try r.result(a, 20_000, false), used_001);
    try r.expectApi(re);
    try testing.expectEqual(before, r.closed(re));

    // The new runner's first report switches it.
    try expectSwitching(try r.turn(re), used_001);
    try r.expectSwitched(re, .budget, used_001);
    try testing.expectEqual(before + 1, r.closed(re));
}

test "a background Bash never holds a switch: its turn's end switches, and a held one goes at its subagent's end" {
    // A dev server run in the background never sends a notification. Only a subagent holds a
    // switch; the switch closes the tab, which ends the server, as a pause would.
    var r: Rig = undefined;
    try r.init(budget_001);
    defer r.deinit();
    const a = try r.paid("a");
    var p: Runner = .{ .r = &r, .id = try r.paid("p") };
    var q: Runner = .{ .r = &r, .id = try r.paid("q") };

    try expectNotSwitching(try p.say("start the dev server"));
    try testing.expect(try p.line(server_started) == null);
    try expectNotSwitching(try q.say("start a subagent and the dev server"));
    try testing.expect(try q.line(subagent_started) == null);
    try testing.expect(try q.line(server_started) == null);
    try expectNotSwitching(try reported(try q.line(try resultLine(&r, "started", "0.001", null))));

    // a crosses the budget while p's turn runs and q's subagent works.
    _ = try r.turn(a);
    try expectSwitching(try r.result(a, 20_000, false), used_001);
    try r.expectApi(p.id);
    try r.expectApi(q.id);

    // p's turn ends with the server still running: it switches there.
    try expectSwitching(try reported(try p.line(try resultLine(&r, "the server runs", "0.001", null))), used_001);
    try r.expectSwitched(p.id, .budget, used_001);
    try testing.expectEqual(@as(usize, 1), r.closed(p.id));

    // q's mail is held while its subagent works; the subagent's hand-back ends the hold.
    try expectSwitching(try q.say("📬 1 new message"), used_001);
    try r.expectApi(q.id);
    try testing.expect(try q.line(subagent_ended) == null);
    try testing.expect(try q.line(handback_echo) == null);
    try expectSwitching(try reported(try q.line(try resultLine(&r, "KIWI", "0.002", handback_origin))), used_001);
    try r.expectSwitched(q.id, .budget, used_001);
    try testing.expectEqual(@as(usize, 1), r.closed(q.id));
}

test "a held Familiar switches when its background ends with no result to say so" {
    // A task's only delivery can run as an empty num_turns 0 turn, and a foreground subagent can
    // end after its turn's result. Neither line is a result the runner reports, so the stream
    // reports the change itself.
    var r: Rig = undefined;
    try r.init(budget_001);
    defer r.deinit();
    const a = try r.paid("a");
    var e: Runner = .{ .r = &r, .id = try r.paid("e") };
    var f: Runner = .{ .r = &r, .id = try r.paid("f") };

    try expectNotSwitching(try e.say("start a subagent"));
    try testing.expect(try e.line(subagent_started) == null);
    try expectNotSwitching(try reported(try e.line(try resultLine(&r, "started", "0.001", null))));
    try expectNotSwitching(try f.say("run a subagent in the foreground"));
    try testing.expect(try f.line(fg_subagent_started) == null);
    try expectNotSwitching(try reported(try f.line(try resultLine(&r, "waiting on it", "0.001", null))));

    _ = try r.turn(a);
    try expectSwitching(try r.result(a, 20_000, false), used_001);
    try expectSwitching(try e.say("📬 1 new message"), used_001);
    try expectSwitching(try f.say("📬 1 new message"), used_001);
    try r.expectApi(e.id);
    try r.expectApi(f.id);

    // e: the notification, then its delivery as an empty turn.
    try testing.expect(try e.line(subagent_ended) == null);
    try testing.expect(try e.line(notification_echo) == null);
    try expectSwitching(try reported(try e.line(empty_result)), used_001);
    try r.expectSwitched(e.id, .budget, used_001);
    try testing.expectEqual(@as(usize, 1), r.closed(e.id));

    // f: its subagent's notification.
    try expectSwitching(try reported(try f.line(fg_subagent_ended)), used_001);
    try r.expectSwitched(f.id, .budget, used_001);
    try testing.expectEqual(@as(usize, 1), r.closed(f.id));
}

test "a report that background work ended never ends the turn that runs" {
    var r: Rig = undefined;
    try r.init(budget_001);
    defer r.deinit();
    const a = try r.paid("a");
    var p: Runner = .{ .r = &r, .id = try r.paid("p") };
    var g: Runner = .{ .r = &r, .id = try r.paid("g") };

    try expectNotSwitching(try p.say("start a subagent"));
    try testing.expect(try p.line(subagent_started) == null);
    try expectNotSwitching(try reported(try p.line(try resultLine(&r, "started", "0.001", null))));
    try expectNotSwitching(try g.say("run a subagent in the foreground"));
    try testing.expect(try g.line(fg_subagent_started) == null);
    try expectNotSwitching(try reported(try g.line(try resultLine(&r, "waiting on it", "0.001", null))));
    // Each sends its next message while the budget still holds: those turns run.
    try expectNotSwitching(try p.say("four"));
    try expectNotSwitching(try g.say("five"));

    _ = try r.turn(a);
    try expectSwitching(try r.result(a, 20_000, false), used_001);
    try r.expectApi(p.id);
    try r.expectApi(g.id);

    // p's task ends, and claude runs its delivery as an empty turn before four's.
    try testing.expect(try p.line(subagent_ended) == null);
    try expectNotSwitching(try reported(try p.line(empty_result)));
    try r.expectApi(p.id);
    try testing.expectEqual(@as(usize, 0), r.closed(p.id));
    // g's foreground subagent ends during five's turn.
    try expectNotSwitching(try reported(try g.line(fg_subagent_ended)));
    try r.expectApi(g.id);
    try testing.expectEqual(@as(usize, 0), r.closed(g.id));

    // Each message's own result ends its turn, and the switch comes there.
    try testing.expect(try p.line(try echoLine(&r, "four")) == null);
    try expectSwitching(try reported(try p.line(try resultLine(&r, "four done", "0.002", null))), used_001);
    try r.expectSwitched(p.id, .budget, used_001);
    try testing.expectEqual(@as(usize, 1), r.closed(p.id));
    try testing.expect(try g.line(try echoLine(&r, "five")) == null);
    try expectSwitching(try reported(try g.line(try resultLine(&r, "five done", "0.002", null))), used_001);
    try r.expectSwitched(g.id, .budget, used_001);
    try testing.expectEqual(@as(usize, 1), r.closed(g.id));
}
