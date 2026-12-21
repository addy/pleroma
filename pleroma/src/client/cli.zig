//! The pleroma CLI: the user's commands, and a mirror of every agent tool for
//! agents that call the CLI instead of MCP. main.zig dispatches each subcommand
//! name here. With PLEROMA_AGENT set a command runs as that agent; otherwise as
//! the user, with the admin token from server.json.
//!
//! Every subcommand takes --json, which prints the server's reply as it came.
//! Otherwise it prints the ops text, or on a refusal "refused (<code>): <message>"
//! on stderr with exit 1. With no server.json it says Pleroma isn't running; with one that doesn't answer it says so; both exit 3.

const std = @import("std");
const rt = @import("../rt.zig");
const paths = @import("../paths.zig");
const config = @import("../config.zig");
const model = @import("../core/model.zig");
const core = @import("../core/core.zig");
const client_mod = @import("client.zig");
const ops = @import("ops.zig");
const kamea_text = @import("kamea_text.zig");
const billing_config = @import("../billing/config.zig");
const approvals_config = @import("../approvals/config.zig");

const Allocator = std.mem.Allocator;
const Client = client_mod.Client;
const Reply = client_mod.Reply;
const Outcome = ops.Outcome;

pub const exit_ok = 0;
pub const exit_refused = 1;
pub const exit_usage = 2;
pub const exit_no_server = 3;

const no_server = "Pleroma isn't running. Start it with pleroma up.";
const not_answering = "Pleroma's server isn't answering. If it isn't running, start it with pleroma up.";

/// Every subcommand main.zig hands to run.
pub const names = [_][]const u8{
    "status", "summon", "wake",  "sleep", "retire", "asks",  "answer", "dismiss", "pause", "resume",
    "codex",  "whoami", "send",  "reply", "inbox",  "ask",   "state",  "spawn",   "done",  "fail",
    "oracle", "kamea", "verdict", "approvals", "approve", "deny", "revoke",
};

pub const usage =
    \\  status                                         Archons, their states, and the open asks
    \\  summon [name] --goal G --cwd D [--agent A]     summon an Archon (claude|<harness>)
    \\  wake <archon>|<aeon> [--fresh] | sleep <archon>|<aeon> | sleep --all   wake or sleep Archons and Aeons
    \\  retire <archon> [--summary S]                  retire an Archon
    \\  asks | answer <ask> <text> | dismiss <ask>     the open asks
    \\  pause <familiar> | resume <familiar> [--fresh] [--subscription]
    \\  codex show <archon> [--last N]                 an Archon's Codex
    \\  kamea <archon> [--replay]                      an Archon's Kamea: the square, sigil, Attractor and Void
    \\  whoami
    \\  approvals [on|off]                             the open GitHub requests, or turn approvals on or off
    \\  approvals requests on|off                      let agents ask Pleroma to run gated actions, or block them and do those actions by hand
    \\  approve <ask>|--request N [--conditions ci,reviewed,mergeable|none] [--note T] | deny <ask>|--request N [--reason T] | revoke <request>|--request N
    \\  agent mirrors (with PLEROMA_AGENT set):
    \\    send <to> <text> [--reply-to N] | reply <mail> <text> | inbox [--peek]
    \\    ask <text> [--choice C]... | state <state> | done <summary> | fail <reason>
    \\    spawn <slug> [--agent claude|<harness>] [--model M] [--effort E]
    \\          [--worktree] [--cwd D] [--brief F] [--verify V] [--verify-timeout S] [--review] [--billing B]
    \\    pause <familiar> | resume <familiar> [--fresh] [--subscription]
    \\    verdict <familiar> pass|fix|fail [--notes N]
    \\    codex add <text> [--kind K] | codex show [--last N] | whoami
    \\    oracle cast|lot|seed [--option X]... [--question Q]
    \\  every one takes --json to print the server's reply
    \\
;

/// name is the subcommand; args are the arguments after it.
pub fn run(gpa: Allocator, name: []const u8, args: []const []const u8) !u8 {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const a = Args.parse(arena, args) catch |err| return usageError(name, err);
    var lazy: Lazy = .{ .arena = arena };
    const outcome = dispatch(&lazy, arena, name, a) catch |err| switch (err) {
        error.Usage, error.UnknownFlag, error.MissingValue, error.BadValue => return usageError(name, err),
        error.ServerNotRunning => return fail(exit_no_server, "{s}", .{no_server}),
        error.MissingToken => return fail(exit_usage, "pleroma {s}: PLEROMA_AGENT is set but PLEROMA_TOKEN isn't.", .{name}),
        else => |e| return e,
    };
    return finish(arena, a.json, outcome, lazy.captured, lazy.local_code);
}

/// Prints an outcome and gives the exit code. local_code is the code of a refusal the CLI's
/// operation made itself, when no server reply carries one.
fn finish(arena: Allocator, json: bool, outcome: Outcome, captured: ?Reply, local_code: ?[]const u8) !u8 {
    if (outcome == .unreachable_server) return fail(exit_no_server, "{s}", .{not_answering});
    if (json) {
        if (captured) |r| {
            try printOut("{s}\n", .{r.body});
        } else if (local_code) |code| {
            const text = try std.json.Stringify.valueAlloc(arena, .{ .ok = false, .code = code, .message = outcome.refused }, .{});
            try printOut("{s}\n", .{text});
        }
    }
    switch (outcome) {
        .ok => |text| {
            if (!json) try printOut("{s}\n", .{text});
            return exit_ok;
        },
        .refused => |message| {
            const code = if (captured) |r| if (client_mod.refusalOf(r)) |ref| ref.code else "error" else local_code orelse "error";
            std.debug.print("refused ({s}): {s}\n", .{ code, message });
            return exit_refused;
        },
        .unreachable_server => unreachable,
    }
}

/// The client is made on first use, after the arguments have been checked, so a
/// usage error never depends on whether a server is running.
const Lazy = struct {
    arena: Allocator,
    client: ?Client = null,
    captured: ?Reply = null,
    /// The code of a refusal made by the CLI's own operation (retire's checks), not read from a reply.
    local_code: ?[]const u8 = null,

    fn get(self: *Lazy) !*const Client {
        if (self.client == null) {
            var c = try Client.fromEnv(self.arena, rt.io(), rt.env());
            c.capture = &self.captured;
            self.client = c;
        }
        return &self.client.?;
    }
};

/// Whether PLEROMA_AGENT is set, as Client.fromEnv reads it.
fn agentSet() bool {
    const v = rt.env().get("PLEROMA_AGENT") orelse return false;
    return v.len > 0;
}

fn dispatch(l: *Lazy, arena: Allocator, name: []const u8, a: Args) !Outcome {
    const is_agent = agentSet();
    const eql = std.mem.eql;
    if (eql(u8, name, "whoami")) {
        try a.only(&.{}, 0);
        return ops.whoami(try l.get(), arena);
    }
    if (eql(u8, name, "status")) {
        try a.only(&.{}, 0);
        return status(try l.get(), arena);
    }
    if (eql(u8, name, "asks")) {
        try a.only(&.{}, 0);
        return asks(try l.get(), arena);
    }
    if (eql(u8, name, "summon")) {
        try a.only(&.{ "goal", "cwd", "agent" }, null);
        if (a.pos.len > 1) return error.Usage;
        const agent_raw = a.value("agent") orelse defaultAgentFromConfig(arena);
        const spec = try parseAgentSpec(agent_raw);
        return summon(try l.get(), arena, if (a.pos.len == 1) a.pos[0] else null, try a.need("goal"), try absolute(arena, try a.need("cwd")), spec.kind, spec.harness);
    }
    if (eql(u8, name, "wake")) {
        try a.only(&.{"fresh"}, 1);
        // --fresh is for Archons.
        if (model.aeonByName(a.pos[0]) != null) {
            if (a.flag("fresh")) return error.Usage;
            return ops.wakeAeon(try l.get(), arena, a.pos[0]);
        }
        return userCommand(try l.get(), arena, .{ .wake = .{ .archon = a.pos[0], .fresh = a.flag("fresh") } }, try std.fmt.allocPrint(arena, "Waking {s}.", .{a.pos[0]}));
    }
    if (eql(u8, name, "sleep")) {
        try a.only(&.{"all"}, null);
        if (a.flag("all")) {
            if (a.pos.len != 0) return error.Usage;
            return userCommand(try l.get(), arena, .{ .sleep = .{} }, "Sleeping every Archon and Aeon, and pausing every Familiar.");
        }
        if (a.pos.len != 1) return error.Usage;
        if (model.aeonByName(a.pos[0])) |k| {
            return userCommand(try l.get(), arena, .{ .sleep_aeon = .{ .aeon = a.pos[0] } }, try std.fmt.allocPrint(arena, "Sleeping {s}.", .{k.name}));
        }
        return userCommand(try l.get(), arena, .{ .sleep = .{ .archon = a.pos[0] } }, try std.fmt.allocPrint(arena, "Sleeping {s}.", .{a.pos[0]}));
    }
    if (eql(u8, name, "retire")) {
        try a.only(&.{"summary"}, null);
        if (is_agent) {
            if (a.pos.len > 1) return error.Usage;
            return userCommand(try l.get(), arena, .{ .retire = .{ .archon = if (a.pos.len == 1) a.pos[0] else "", .summary = a.value("summary") } }, "");
        }
        if (a.pos.len != 1) return error.Usage;
        const outcome = try ops.retireArchon(try l.get(), arena, a.pos[0], a.value("summary"), .{});
        if (outcome == .refused and l.captured == null) l.local_code = ops.retireRefusalCode(outcome.refused);
        return outcome;
    }
    if (eql(u8, name, "answer")) {
        try a.only(&.{}, 2);
        const n = try parseNum(u64, a.pos[0]);
        return userCommand(try l.get(), arena, .{ .answer = .{ .ask = n, .text = a.pos[1] } }, try std.fmt.allocPrint(arena, "Answered ask {d}.", .{n}));
    }
    if (eql(u8, name, "dismiss")) {
        try a.only(&.{}, 1);
        const n = try parseNum(u64, a.pos[0]);
        return userCommand(try l.get(), arena, .{ .dismiss = .{ .ask = n } }, try std.fmt.allocPrint(arena, "Dismissed ask {d}.", .{n}));
    }
    if (eql(u8, name, "pause")) {
        try a.only(&.{}, 1);
        return ops.pause(try l.get(), arena, a.pos[0]);
    }
    if (eql(u8, name, "resume")) {
        try a.only(&.{ "fresh", "subscription" }, 1);
        return ops.resumeFamiliar(try l.get(), arena, a.pos[0], a.flag("fresh"), if (a.flag("subscription")) .subscription else null);
    }
    if (eql(u8, name, "codex")) {
        if (a.pos.len == 0) return error.Usage;
        const last: ?u32 = if (a.value("last")) |v| try parseNum(u32, v) else null;
        if (eql(u8, a.pos[0], "show")) {
            try a.only(&.{"last"}, null);
            if (is_agent) {
                if (a.pos.len != 1) return error.Usage;
                return ops.codexShow(try l.get(), arena, last);
            }
            if (a.pos.len != 2) return error.Usage;
            return codexOf(try l.get(), arena, a.pos[1], last);
        }
        if (eql(u8, a.pos[0], "add")) {
            try a.only(&.{"kind"}, 2);
            const kind = if (a.value("kind")) |k| try parseEnum(model.CodexKind, k) else .note;
            // genesis and oracle are Pleroma's own kinds.
            if (!kind.agentWritable()) return error.BadValue;
            return ops.codexAdd(try l.get(), arena, kind, a.pos[1]);
        }
        return error.Usage;
    }
    if (eql(u8, name, "send")) {
        try a.only(&.{"reply-to"}, 2);
        const reply_to: ?u64 = if (a.value("reply-to")) |v| try parseNum(u64, v) else null;
        return ops.send(try l.get(), arena, a.pos[0], a.pos[1], reply_to);
    }
    if (eql(u8, name, "reply")) {
        try a.only(&.{}, 2);
        return ops.reply(try l.get(), arena, try parseNum(u64, a.pos[0]), a.pos[1]);
    }
    if (eql(u8, name, "inbox")) {
        try a.only(&.{"peek"}, 0);
        return ops.inbox(try l.get(), arena, a.flag("peek"));
    }
    if (eql(u8, name, "ask")) {
        try a.only(&.{"choice"}, 1);
        return ops.ask(try l.get(), arena, a.pos[0], try a.values(arena, "choice"));
    }
    if (eql(u8, name, "state")) {
        try a.only(&.{}, 1);
        return ops.setState(try l.get(), arena, try parseEnum(model.AgentState, a.pos[0]));
    }
    if (eql(u8, name, "done")) {
        try a.only(&.{}, 1);
        return ops.done(try l.get(), arena, a.pos[0]);
    }
    if (eql(u8, name, "fail")) {
        try a.only(&.{}, 1);
        return ops.fail(try l.get(), arena, a.pos[0]);
    }
    if (eql(u8, name, "oracle")) {
        try a.only(&.{ "option", "question" }, 1);
        const mode = try parseEnum(model.OracleMode, a.pos[0]);
        return ops.oracle(try l.get(), arena, mode, try a.values(arena, "option"), a.value("question"));
    }
    if (eql(u8, name, "kamea")) {
        try a.only(&.{"replay"}, 1);
        return kameaOf(try l.get(), arena, a.pos[0], a.flag("replay"));
    }
    if (eql(u8, name, "spawn")) {
        try a.only(&.{ "agent", "model", "effort", "worktree", "cwd", "brief", "verify", "verify-timeout", "review", "billing" }, 1);
        const agent_raw = a.value("agent") orelse defaultFamiliarFromConfig(arena);
        const spec = try parseAgentSpec(agent_raw);
        const billing = if (a.value("billing")) |v| try parseEnum(model.Billing, v) else model.Billing.subscription;
        // With the module off here, an API spawn is refused before anything is sent.
        if (billing == .api and !apiBillingOn(arena)) {
            l.local_code = "bad_state";
            return .{ .refused = ops.billing_off_text };
        }
        return ops.spawn(try l.get(), arena, .{
            .slug = a.pos[0],
            .agent = spec.kind,
            .harness = spec.harness,
            .model = a.value("model"),
            .effort = if (a.value("effort")) |v| try parseEnum(model.Effort, v) else null,
            .worktree = a.flag("worktree"),
            .cwd = if (a.value("cwd")) |p| try absolute(arena, p) else null,
            .brief_file = if (a.value("brief")) |p| try absolute(arena, p) else null,
            .verify = a.value("verify"),
            .verify_timeout_s = if (a.value("verify-timeout")) |v| try parseNum(u32, v) else null,
            .review = a.flag("review"),
            .billing = billing,
        });
    }
    if (eql(u8, name, "verdict")) {
        try a.only(&.{"notes"}, 2);
        return ops.verdict(try l.get(), arena, .{ .verdict = try parseEnum(model.Verdict, a.pos[1]), .familiar = a.pos[0], .notes = a.value("notes") });
    }
    if (eql(u8, name, "approvals")) {
        try a.only(&.{}, null);
        if (a.pos.len == 2 and eql(u8, a.pos[0], "requests")) {
            const on = if (eql(u8, a.pos[1], "on")) true else if (eql(u8, a.pos[1], "off")) false else return error.Usage;
            if (is_agent) {
                l.local_code = "forbidden";
                return .{ .refused = "Only the user turns requests on or off." };
            }
            return setRequests(l, arena, on);
        }
        if (a.pos.len > 1) return error.Usage;
        if (a.pos.len == 0) return if (is_agent) ops.requests(try l.get(), arena, false) else ops.openRequests(try l.get(), arena);
        const on = if (eql(u8, a.pos[0], "on")) true else if (eql(u8, a.pos[0], "off")) false else return error.Usage;
        // An agent never turns its own gate off.
        if (is_agent) {
            l.local_code = "forbidden";
            return .{ .refused = "Only the user turns approvals on or off." };
        }
        return setApprovals(l, arena, on);
    }
    if (eql(u8, name, "approve")) {
        try a.only(&.{ "conditions", "note", "request" }, null);
        const which = try askOrRequest(a);
        const conditions = if (a.value("conditions")) |v| try parseConditions(arena, v) else null;
        return userCommand(try l.get(), arena, .{ .approval_decide = .{ .ask = which.ask, .request = which.request, .approve = true, .conditions = conditions, .note = nonBlank(a.value("note")) } }, try std.fmt.allocPrint(arena, "Approved {f}.", .{which}));
    }
    if (eql(u8, name, "deny")) {
        try a.only(&.{ "reason", "request" }, null);
        const which = try askOrRequest(a);
        return userCommand(try l.get(), arena, .{ .approval_decide = .{ .ask = which.ask, .request = which.request, .approve = false, .reason = nonBlank(a.value("reason")) } }, try std.fmt.allocPrint(arena, "Denied {f}.", .{which}));
    }
    if (eql(u8, name, "revoke")) {
        try a.only(&.{"request"}, null);
        if (a.value("request") != null and a.pos.len > 0) return error.Usage;
        if (a.value("request") == null and a.pos.len != 1) return error.Usage;
        const request = try parseNum(u64, a.value("request") orelse a.pos[0]);
        return userCommand(try l.get(), arena, .{ .approval_withdraw = .{ .request = request } }, try std.fmt.allocPrint(arena, "Revoked request {d}.", .{request}));
    }
    return error.Usage;
}

/// Writes or removes the approvals marker in the data folder: no server is needed, and
/// a running serve reads it again at the next launch or wake of an agent.
fn setApprovals(l: *Lazy, arena: Allocator, on: bool) !Outcome {
    const data = try paths.absolute(arena, rt.io(), try paths.dataDir(arena, rt.env()));
    approvals_config.setSwitch(rt.io(), data, on) catch |err| {
        l.local_code = "error";
        return .{ .refused = try std.fmt.allocPrint(arena, "Can't write the approvals marker in {s}: {t}.", .{ data, err }) };
    };
    return .{ .ok = try std.fmt.allocPrint(arena, "Approvals is {s}. Agents pick it up when they next launch or wake: sleep and wake running ones.", .{if (on) "on" else "off"}) };
}

/// Writes approvals.requests in config.json, keeping every other key: no server is needed,
/// and a running serve reads it again at the next launch or wake of an agent.
fn setRequests(l: *Lazy, arena: Allocator, on: bool) !Outcome {
    const data = try paths.absolute(arena, rt.io(), try paths.dataDir(arena, rt.env()));
    approvals_config.setRequests(arena, rt.io(), data, on) catch |err| {
        l.local_code = "error";
        return .{ .refused = switch (err) {
            error.BadConfig => try std.fmt.allocPrint(arena, "config.json in {s} isn't a JSON object with an object for approvals; fix it first.", .{data}),
            else => try std.fmt.allocPrint(arena, "Can't write config.json in {s}: {t}.", .{ data, err }),
        } };
    };
    return .{ .ok = if (on)
        "Requests are on: agents ask Pleroma to run gated actions, and you approve them. Agents pick this up at their next launch or wake."
    else
        "Requests are off: agents are blocked from gated actions and you do them by hand. Agents pick this up at their next launch or wake." };
}

/// A value core would refuse as blank is left out.
fn nonBlank(v: ?[]const u8) ?[]const u8 {
    const text = v orelse return null;
    return if (std.mem.trim(u8, text, " \t\r\n").len == 0) null else text;
}

/// "ci,reviewed,mergeable" in any subset, or "none" for no conditions at all.
fn parseConditions(arena: Allocator, text: []const u8) ![]const model.Condition {
    if (std.mem.eql(u8, text, "none")) return &.{};
    var out: std.ArrayList(model.Condition) = .empty;
    var parts = std.mem.splitScalar(u8, text, ',');
    while (parts.next()) |p| try out.append(arena, try parseEnum(model.Condition, p));
    return out.items;
}

/// The API billing module's switch, as config.json and PLEROMA_API_BILLING give it to this process.
fn apiBillingOn(arena: Allocator) bool {
    const data = paths.dataDir(arena, rt.env()) catch return false;
    return billing_config.load(arena, rt.io(), rt.env(), data).enabled;
}

/// path made absolute against the process's working folder. Not resolved on disk: a missing
/// path still goes to the server, whose preflight refuses it.
fn absolute(arena: Allocator, path: []const u8) ![]const u8 {
    if (path.len == 0 or std.fs.path.isAbsolute(path)) return path;
    const here = try std.process.currentPathAlloc(rt.io(), arena);
    return std.fs.path.resolveAlloc(arena, &.{ here, path });
}

// ---- the user's commands ------------------------------------------------------

/// The same reply handling as ops: unreachable, refused with core's message, or the text.
fn settle(arena: Allocator, result: anyerror!Reply) !union(enum) { reply: Reply, end: Outcome } {
    const r = result catch |err| switch (err) {
        error.ServerUnreachable, error.Timeout => return .{ .end = .unreachable_server },
        else => return err,
    };
    if (client_mod.refusalOf(r)) |ref| return .{ .end = .{ .refused = ref.message } };
    if (r.status != 200) return .{ .end = .{ .refused = try std.fmt.allocPrint(arena, "The server answered {d}.", .{r.status}) } };
    return .{ .reply = r };
}

fn userCommand(c: *const Client, arena: Allocator, cmd: core.Command, text: []const u8) !Outcome {
    return switch (try settle(arena, c.command(arena, cmd))) {
        .reply => .{ .ok = text },
        .end => |o| o,
    };
}

const AgentSpec = struct { kind: model.AgentKind, harness: ?[]const u8 = null };

fn parseAgentSpec(raw: []const u8) error{BadValue}!AgentSpec {
    if (std.mem.eql(u8, raw, "claude")) return .{ .kind = .claude };
    if (raw.len == 0 or std.mem.eql(u8, raw, "custom")) return error.BadValue;
    config.validateHarnessName(raw) catch return error.BadValue;
    return .{ .kind = .custom, .harness = raw };
}

fn defaultAgentFromConfig(arena: Allocator) []const u8 {
    const env = rt.env();
    const data_dir = paths.dataDir(arena, env) catch return config.resolveDefaultAgent(env, .{});
    const cfg = config.loadBestEffort(arena, rt.io(), data_dir);
    return config.resolveDefaultAgent(env, cfg);
}

fn defaultFamiliarFromConfig(arena: Allocator) []const u8 {
    const env = rt.env();
    const data_dir = paths.dataDir(arena, env) catch return config.resolveDefaultFamiliar(env, .{});
    const cfg = config.loadBestEffort(arena, rt.io(), data_dir);
    return config.resolveDefaultFamiliar(env, cfg);
}

fn summon(c: *const Client, arena: Allocator, name: ?[]const u8, goal: []const u8, cwd: []const u8, agent: model.AgentKind, harness: ?[]const u8) !Outcome {
    const r = switch (try settle(arena, c.command(arena, .{ .summon = .{ .name = name, .goal = goal, .cwd = cwd, .agent = agent, .harness = harness } }))) {
        .reply => |r| r,
        .end => |o| return o,
    };
    const Summoned = struct { id: []const u8, name: []const u8 };
    const Body = struct { events: []const struct { ev: struct { archon_summoned: ?Summoned = null } } };
    const body = std.json.parseFromSliceLeaky(Body, arena, r.body, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return .{ .ok = "Summoned." };
    for (body.events) |e| if (e.ev.archon_summoned) |s| return .{ .ok = try std.fmt.allocPrint(arena, "Summoned {s} ({s}).", .{ s.name, s.id }) };
    return .{ .ok = "Summoned." };
}

const AskView = struct { seq: u64, archon: []const u8 = "", archon_name: []const u8, agent_name: []const u8, kind: []const u8, text: []const u8, choices: []const []const u8, request: ?u64 = null };

fn status(c: *const Client, arena: Allocator) !Outcome {
    const r = switch (try settle(arena, c.get(arena, "/v1/state"))) {
        .reply => |r| r,
        .end => |o| return o,
    };
    const View = struct {
        archons: []const struct { name: []const u8, kind: []const u8 = "claude", glyph: ?[]const u8 = null, state: []const u8, familiars: []const struct { state: []const u8 } },
        aeons: []const struct { name: []const u8, kind: []const u8 = "claude", state: []const u8 } = &.{},
        asks: []const AskView,
    };
    const v = std.json.parseFromSliceLeaky(View, arena, r.body, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch
        return .{ .refused = "The server's answer wasn't understood." };
    var out: std.ArrayList(u8) = .empty;
    if (v.archons.len == 0) try out.appendSlice(arena, "No Archons.");
    for (v.archons, 0..) |archon, i| {
        if (i > 0) try out.append(arena, '\n');
        const mark: []const u8 = if (std.mem.eql(u8, archon.kind, "custom"))
            try std.fmt.allocPrint(arena, " {s}", .{if (archon.glyph) |g| (if (g.len > 0) g else config.default_custom_glyph) else config.default_custom_glyph})
        else
            "";
        try out.print(arena, model.archon_icon ++ " {s}{s} \u{00B7} {s}", .{ archon.name, mark, word(archon.state) });
        var live: usize = 0;
        for (archon.familiars) |f| {
            if (std.meta.stringToEnum(model.AgentState, f.state)) |s| if (model.isLiveFamiliar(s)) {
                live += 1;
            };
        }
        if (live > 0) try out.print(arena, " \u{00B7} {d} familiar{s}", .{ live, if (live == 1) "" else "s" });
    }
    for (v.aeons) |aeon| {
        try out.append(arena, '\n');
        try out.print(arena, model.aeon_icon ++ " {s} \u{00B7} {s}", .{ aeon.name, word(aeon.state) });
    }
    if (v.asks.len > 0) {
        try out.appendSlice(arena, "\n\nOpen asks:");
        for (v.asks) |k| try out.print(arena, "\n{s}", .{try askLine(arena, k)});
    }
    return .{ .ok = out.items };
}

fn asks(c: *const Client, arena: Allocator) !Outcome {
    const r = switch (try settle(arena, c.get(arena, "/v1/asks"))) {
        .reply => |r| r,
        .end => |o| return o,
    };
    const View = struct { asks: []const AskView };
    const v = std.json.parseFromSliceLeaky(View, arena, r.body, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch
        return .{ .refused = "The server's answer wasn't understood." };
    if (v.asks.len == 0) return .{ .ok = "No open asks." };
    var out: std.ArrayList(u8) = .empty;
    var shown: ?[]const ops.Display = null;
    for (v.asks, 0..) |k, i| {
        if (i > 0) try out.append(arena, '\n');
        try out.appendSlice(arena, try askLine(arena, k));
        if (k.request) |req| {
            if (shown == null) shown = ops.displays(c, arena);
            for (shown.?) |d| if (d.seq == req) try ops.appendIndented(arena, &out, d.text);
        }
    }
    return .{ .ok = out.items };
}

/// "ask 7 · Sabaoth · question: Which store? [postgres / sqlite]"; the asker is named when it isn't the Archon.
fn askLine(arena: Allocator, k: AskView) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "ask {d} \u{00B7} {s}", .{ k.seq, k.archon_name });
    // An Aeon files his own asks, under his own id.
    const aeon_ask = model.aeonById(k.archon) != null;
    if (aeon_ask) try out.appendSlice(arena, " (Aeon)");
    if (!aeon_ask and !std.mem.eql(u8, k.agent_name, k.archon_name)) try out.print(arena, " ({s})", .{k.agent_name});
    try out.print(arena, " \u{00B7} {s}: {s}", .{ k.kind, k.text });
    if (k.choices.len > 0) {
        try out.appendSlice(arena, " [");
        for (k.choices, 0..) |ch, i| {
            if (i > 0) try out.appendSlice(arena, " / ");
            try out.appendSlice(arena, ch);
        }
        try out.append(arena, ']');
    }
    return out.items;
}

fn codexOf(c: *const Client, arena: Allocator, archon: []const u8, last: ?u32) !Outcome {
    var path: std.Io.Writer.Allocating = .init(arena);
    try path.writer.writeAll("/v1/codex?archon=");
    try std.Uri.Component.percentEncode(&path.writer, archon, isUnreserved);
    if (last) |n| try path.writer.print("&last={d}", .{n});
    const r = switch (try settle(arena, c.get(arena, path.written()))) {
        .reply => |r| r,
        .end => |o| return o,
    };
    if (r.json == .object) if (r.json.object.get("markdown")) |md| if (md == .string) return .{ .ok = md.string };
    return .{ .refused = "The server's answer wasn't understood." };
}

/// GET /v1/kamea/<archon> as text (kamea_text).
fn kameaOf(c: *const Client, arena: Allocator, archon: []const u8, replay: bool) !Outcome {
    var path: std.Io.Writer.Allocating = .init(arena);
    try path.writer.writeAll("/v1/kamea/");
    try std.Uri.Component.percentEncode(&path.writer, archon, isUnreserved);
    const r = switch (try settle(arena, c.get(arena, path.written()))) {
        .reply => |r| r,
        .end => |o| return o,
    };
    const k = if (r.json == .object) r.json.object.get("kamea") else null;
    if (k) |v| if (v == .object) {
        return .{ .ok = kamea_text.render(arena, v.object, replay) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.BadReply => return .{ .refused = "The server's answer wasn't understood." },
        } };
    };
    return .{ .refused = "The server's answer wasn't understood." };
}

fn isUnreserved(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '.' or ch == '_' or ch == '~';
}

fn word(raw: []const u8) []const u8 {
    return if (std.meta.stringToEnum(model.AgentState, raw)) |s| model.stateWord(s) else raw;
}

// ---- arguments ---------------------------------------------------------------

const bool_flags = [_][]const u8{ "json", "all", "fresh", "peek", "worktree", "replay", "review", "subscription" };

/// Positionals, and --flags: a boolean flag stands alone, any other takes the next
/// argument as its value and may repeat (--choice).
const Args = struct {
    pos: []const []const u8,
    flags: []const Flag,
    json: bool,

    const Flag = struct { name: []const u8, value: ?[]const u8 };

    fn parse(arena: Allocator, args: []const []const u8) !Args {
        var pos: std.ArrayList([]const u8) = .empty;
        var flags: std.ArrayList(Flag) = .empty;
        var json = false;
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (!std.mem.startsWith(u8, arg, "--") or arg.len == 2) {
                try pos.append(arena, arg);
                continue;
            }
            const name = arg[2..];
            if (std.mem.eql(u8, name, "json")) {
                json = true;
                continue;
            }
            if (isBool(name)) {
                try flags.append(arena, .{ .name = name, .value = null });
                continue;
            }
            i += 1;
            if (i == args.len) return error.MissingValue;
            try flags.append(arena, .{ .name = name, .value = args[i] });
        }
        return .{ .pos = pos.items, .flags = flags.items, .json = json };
    }

    fn isBool(name: []const u8) bool {
        for (bool_flags) |b| if (std.mem.eql(u8, b, name)) return true;
        return false;
    }

    /// error.UnknownFlag for a flag not in allowed; error.Usage unless there are exactly n positionals (null: any).
    fn only(self: Args, allowed: []const []const u8, n: ?usize) !void {
        outer: for (self.flags) |f| {
            for (allowed) |name| if (std.mem.eql(u8, name, f.name)) continue :outer;
            return error.UnknownFlag;
        }
        if (n) |want| if (self.pos.len != want) return error.Usage;
    }

    fn flag(self: Args, name: []const u8) bool {
        for (self.flags) |f| if (std.mem.eql(u8, f.name, name)) return true;
        return false;
    }

    fn value(self: Args, name: []const u8) ?[]const u8 {
        for (self.flags) |f| if (std.mem.eql(u8, f.name, name)) return f.value;
        return null;
    }

    fn need(self: Args, name: []const u8) ![]const u8 {
        return self.value(name) orelse error.MissingValue;
    }

    /// Every value of a repeatable flag, in order.
    fn values(self: Args, arena: Allocator, name: []const u8) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        for (self.flags) |f| if (std.mem.eql(u8, f.name, name)) try out.append(arena, f.value.?);
        return out.items;
    }
};

/// What a decision is about: an ask number given bare, or --request N (never both).
const Which = struct {
    ask: ?u64 = null,
    request: ?u64 = null,

    pub fn format(self: Which, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.request) |n| return w.print("request {d}", .{n});
        return w.print("ask {d}", .{self.ask.?});
    }
};

fn askOrRequest(a: Args) !Which {
    if (a.value("request")) |raw| {
        if (a.pos.len != 0) return error.Usage;
        return .{ .request = try parseNum(u64, raw) };
    }
    if (a.pos.len != 1) return error.Usage;
    return .{ .ask = try parseNum(u64, a.pos[0]) };
}

fn parseNum(comptime T: type, text: []const u8) !T {
    return std.fmt.parseInt(T, text, 10) catch error.BadValue;
}

fn parseEnum(comptime E: type, text: []const u8) !E {
    return std.meta.stringToEnum(E, text) orelse error.BadValue;
}

// ---- output ------------------------------------------------------------------

fn usageError(name: []const u8, err: anyerror) u8 {
    const why = switch (err) {
        error.UnknownFlag => "an unknown flag",
        error.MissingValue => "a flag without its value",
        error.BadValue => "a value it can't read",
        else => "the wrong arguments",
    };
    std.debug.print("pleroma {s}: {s}.\nusage:\n{s}", .{ name, why, usage });
    return exit_usage;
}

fn fail(code: u8, comptime fmt: []const u8, args: anytype) u8 {
    std.debug.print(fmt ++ "\n", args);
    return code;
}

fn printOut(comptime fmt: []const u8, args: anytype) !void {
    var buf: [4096]u8 = undefined;
    var stdout = rt.stdout().writerStreaming(rt.io(), &buf);
    stdout.interface.print(fmt, args) catch return stdout.err orelse error.WriteFailed;
    stdout.interface.flush() catch return stdout.err orelse error.WriteFailed;
}
