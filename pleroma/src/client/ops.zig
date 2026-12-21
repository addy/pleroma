//! One function per agent operation, shared by the MCP tools and the CLI. Each
//! returns the text the caller shows, a refusal message, or "unreachable".

const std = @import("std");
const core = @import("../core/core.zig");
const model = @import("../core/model.zig");
const client_mod = @import("client.zig");
const rt = @import("../rt.zig");
const money = @import("../billing/money.zig");
const gh = @import("../approvals/gh.zig");

const Allocator = std.mem.Allocator;
const Client = client_mod.Client;
const Reply = client_mod.Reply;
const Value = std.json.Value;

pub const Outcome = union(enum) { ok: []const u8, refused: []const u8, unreachable_server };

/// A billing given to spawn or resume while the API billing module is off.
pub const billing_off_text = "API billing is off on this machine. The user can turn it on with pleroma api-billing on.";

pub const SpawnArgs = struct {
    slug: []const u8,
    agent: model.AgentKind,
    harness: ?[]const u8 = null,
    model: ?[]const u8 = null,
    effort: ?model.Effort = null,
    worktree: bool = false,
    cwd: ?[]const u8 = null,
    brief_file: ?[]const u8 = null,
    verify: ?[]const u8 = null,
    verify_timeout_s: ?u32 = null,
    review: bool = false,
    billing: model.Billing = .subscription,
};

/// An accepted reply, or the outcome that ends the operation.
const Got = union(enum) { reply: Reply, end: Outcome };

fn settle(arena: Allocator, result: anyerror!Reply) !Got {
    const r = result catch |err| switch (err) {
        error.ServerUnreachable, error.Timeout => return .{ .end = .unreachable_server },
        else => return err,
    };
    if (client_mod.refusalOf(r)) |ref| return .{ .end = .{ .refused = ref.message } };
    if (r.status != 200) return .{ .end = .{ .refused = try std.fmt.allocPrint(arena, "The server answered {d}.", .{r.status}) } };
    return .{ .reply = r };
}

fn run(c: *const Client, arena: Allocator, cmd: core.Command) !Got {
    return settle(arena, c.command(arena, cmd));
}

/// A command whose only result is a fixed text.
fn runText(c: *const Client, arena: Allocator, cmd: core.Command, text: []const u8) !Outcome {
    return switch (try run(c, arena, cmd)) {
        .reply => .{ .ok = text },
        .end => |o| o,
    };
}

pub fn whoami(c: *const Client, arena: Allocator) !Outcome {
    const r = switch (try settle(arena, c.get(arena, "/v1/whoami"))) {
        .reply => |r| r,
        .end => |o| return o,
    };
    if (r.json != .object) return .{ .refused = "The server's answer wasn't understood." };
    const caller = str(r.json.object, "caller") orelse "";
    if (std.mem.eql(u8, caller, "user")) return .{ .ok = "You are the user." };
    if (std.mem.eql(u8, caller, "abraxas")) return .{ .ok = "You are Abraxas, Pleroma's external orchestration principal." };
    const ag = objectOf(r.json.object.get("agent")) orelse return .{ .refused = "The server's answer wasn't understood." };
    const name = str(ag, "name") orelse "?";
    const state_raw = str(ag, "state") orelse "?";
    const state = if (std.meta.stringToEnum(model.AgentState, state_raw)) |s| model.stateWord(s) else state_raw;
    const role = str(ag, "role") orelse "";
    if (std.mem.eql(u8, role, "aeon")) {
        const job = if (model.aeonById(str(ag, "id") orelse "")) |k| k.job else "?";
        return .{ .ok = try std.fmt.allocPrint(arena, "You are {s}, an Aeon ({s}). State: {s}.", .{ name, job, state }) };
    }
    if (std.mem.eql(u8, role, "archon")) {
        const text = try std.fmt.allocPrint(arena, "You are {s}, an Archon. Goal: {s}. State: {s}.", .{ name, str(ag, "goal") orelse "", state });
        // The API line, only while the module is on.
        const b = budgetOf(objectOf(r.json.object.get("api")) orelse return .{ .ok = text }) orelse return .{ .ok = text };
        return .{ .ok = try std.fmt.allocPrint(arena, "{s} {s}", .{ text, try money.whoamiText(arena, b) }) };
    }
    return .{ .ok = try std.fmt.allocPrint(arena, "You are {s}, a Familiar of {s} ({s}). State: {s}.", .{
        name, str(ag, "archon_name") orelse "?", str(ag, "kind") orelse "?", state,
    }) };
}

pub fn send(c: *const Client, arena: Allocator, to: []const u8, text: []const u8, reply_to: ?u64) !Outcome {
    return sendWithWake(c, arena, to, text, reply_to, false);
}

pub fn sendWithWake(c: *const Client, arena: Allocator, to: []const u8, text: []const u8, reply_to: ?u64, wake: bool) !Outcome {
    const r = switch (try run(c, arena, .{ .send = .{ .to = to, .text = text, .reply_to = reply_to, .wake = wake } })) {
        .reply => |r| r,
        .end => |o| return o,
    };
    const ev = findEvent(r, "mail_sent") orelse return .{ .ok = "Sent." };
    const id = str(ev.body, "to") orelse "";
    return .{ .ok = try std.fmt.allocPrint(arena, "Sent to {s} (mail {d}).", .{ nameOf(r, id), ev.seq }) };
}

/// A send with no recipient: the server answers the mail's sender.
pub fn reply(c: *const Client, arena: Allocator, mail: u64, text: []const u8) !Outcome {
    return send(c, arena, "", text, mail);
}

/// Delivery is at-least-once: the server is only ever asked to peek, and mail is
/// marked read after it came back. If that mark is lost the mail stays unread and
/// a later call shows it again (its number is shown, so a duplicate is harmless).
pub fn inbox(c: *const Client, arena: Allocator, peek: bool) !Outcome {
    const r = switch (try settle(arena, c.post(arena, "/v1/inbox", "{\"peek\":true}"))) {
        .reply => |r| r,
        .end => |o| return o,
    };
    const mail = arrayOf(r.json, "mail") orelse return .{ .refused = "The server's answer wasn't understood." };
    if (mail.len == 0) return .{ .ok = "No new messages." };
    var out: std.ArrayList(u8) = .empty;
    var last_seq: i64 = 0;
    for (mail, 0..) |m, i| {
        const obj = objectOf(m) orelse continue;
        const seq: i64 = if (obj.get("seq")) |s| (if (s == .integer) s.integer else 0) else 0;
        last_seq = @max(last_seq, seq);
        if (i > 0) try out.appendSlice(arena, "\n\n");
        try out.print(arena, "From {s} (mail {d}):\n{s}", .{ str(obj, "from_name") orelse str(obj, "from") orelse "?", seq, str(obj, "text") orelse "" });
    }
    if (!peek and last_seq > 0) {
        // The agent has the text now. A mark that fails leaves the mail unread.
        var quiet = c.*;
        quiet.capture = null;
        _ = quiet.command(arena, .{ .mark_read = .{ .through = @intCast(last_seq) } }) catch {};
    }
    return .{ .ok = out.items };
}

pub fn ask(c: *const Client, arena: Allocator, text: []const u8, choices: []const []const u8) !Outcome {
    const r = switch (try run(c, arena, .{ .ask = .{ .text = text, .choices = choices } })) {
        .reply => |r| r,
        .end => |o| return o,
    };
    const seq = if (findEvent(r, "ask_opened")) |ev| ev.seq else 0;
    return .{ .ok = try std.fmt.allocPrint(arena, "Asked the user (ask {d}). End your turn now, with this question as your last message.", .{seq}) };
}

pub fn setState(c: *const Client, arena: Allocator, state: model.AgentState) !Outcome {
    return runText(c, arena, .{ .set_state = .{ .state = state } }, try std.fmt.allocPrint(arena, "State: {s}.", .{model.stateWord(state)}));
}

pub fn spawn(c: *const Client, arena: Allocator, args: SpawnArgs) !Outcome {
    const r = switch (try run(c, arena, .{ .spawn = .{
        .slug = args.slug,
        .agent = args.agent,
        .harness = args.harness,
        .model = args.model,
        .effort = args.effort,
        .worktree = args.worktree,
        .cwd = args.cwd,
        .brief_file = args.brief_file,
        .verify = args.verify,
        .verify_timeout_s = args.verify_timeout_s,
        .review = args.review,
        .billing = args.billing,
    } })) {
        .reply => |r| r,
        .end => |o| return o,
    };
    return .{ .ok = try spawnText(arena, args.slug, r) };
}

/// The spawn's text from its familiar_spawned event: who pays, when the spawn asked for the API.
pub fn spawnText(arena: Allocator, slug: []const u8, r: Reply) ![]const u8 {
    const ev = findEvent(r, "familiar_spawned") orelse return std.fmt.allocPrint(arena, "Spawned {s} ({s}).", .{ slug, slug });
    const id = str(ev.body, "id") orelse slug;
    if (str(ev.body, "billing_note")) |note| return std.fmt.allocPrint(arena, "Spawned {s} on the subscription: {s}.", .{ slug, note });
    if (std.mem.eql(u8, str(ev.body, "billing") orelse "", "api")) return std.fmt.allocPrint(arena, "Spawned {s} ({s}) on the API key, headless.", .{ slug, id });
    return std.fmt.allocPrint(arena, "Spawned {s} ({s}).", .{ slug, id });
}

/// An "api" object of whoami, {month_name, spent_usd, budget_usd}, as a Budget; null when it can't be read.
fn budgetOf(api: std.json.ObjectMap) ?money.Budget {
    const name = str(api, "month_name") orelse return null;
    const month: u4 = for (1..13) |m| {
        if (std.mem.eql(u8, money.monthName(@intCast(m)), name)) break @intCast(m);
    } else return null;
    const spent = money.musdFromUsd(usdOf(api.get("spent_usd")) orelse return null) orelse return null;
    const budget = money.musdFromUsd(usdOf(api.get("budget_usd")) orelse return null) orelse return null;
    // Only the month's name is shown, so the year doesn't matter.
    return .{ .at = .{ .year = 0, .month = month }, .spent_musd = spent, .budget_musd = budget };
}

fn usdOf(v: ?Value) ?f64 {
    const x = v orelse return null;
    return switch (x) {
        .float => |f| f,
        .integer => |i| @floatFromInt(i),
        else => null,
    };
}

/// The user wakes an Aeon by name. A reply holding aeon_created says serve made him first.
pub fn wakeAeon(c: *const Client, arena: Allocator, name: []const u8) !Outcome {
    const r = switch (try run(c, arena, .{ .wake_aeon = .{ .aeon = name } })) {
        .reply => |r| r,
        .end => |o| return o,
    };
    const shown = if (model.aeonByName(name)) |k| k.name else name;
    if (findEvent(r, "aeon_created")) |ev| {
        return .{ .ok = try std.fmt.allocPrint(arena, "Created {s} in {s} and woke him.", .{ shown, str(ev.body, "cwd") orelse "?" }) };
    }
    return .{ .ok = try std.fmt.allocPrint(arena, "Waking {s}.", .{shown}) };
}

pub fn pause(c: *const Client, arena: Allocator, familiar: []const u8) !Outcome {
    return runText(c, arena, .{ .pause = .{ .familiar = familiar } }, try std.fmt.allocPrint(arena, "Pausing {s}.", .{familiar}));
}

/// billing: only .subscription, the move by hand of an API Familiar.
pub fn resumeFamiliar(c: *const Client, arena: Allocator, familiar: []const u8, fresh: bool, billing: ?model.Billing) !Outcome {
    const r = switch (try run(c, arena, .{ .@"resume" = .{ .familiar = familiar, .fresh = fresh, .billing = billing } })) {
        .reply => |r| r,
        .end => |o| return o,
    };
    if (findEvent(r, "billing_switched") != null) return .{ .ok = try std.fmt.allocPrint(arena, "Resuming {s}. It runs on the subscription now.", .{familiar}) };
    return .{ .ok = try std.fmt.allocPrint(arena, "Resuming {s}.", .{familiar}) };
}

pub const RetireWait = struct { poll_ms: u32 = 1000, wait_ms: u32 = 150_000 };

const FamiliarView = struct { name: []const u8, state: []const u8 };
const ArchonView = struct { id: []const u8, name: []const u8, state: []const u8, familiars: []const FamiliarView };

/// The Archon in GET /v1/state by id or by name, ignoring case; null when the view has none (a retired one has left it).
fn findArchon(c: *const Client, arena: Allocator, key: []const u8) !union(enum) { archon: ?ArchonView, end: Outcome } {
    const r = switch (try settle(arena, c.get(arena, "/v1/state"))) {
        .reply => |r| r,
        .end => |o| return .{ .end = o },
    };
    const View = struct { archons: []const ArchonView };
    const v = std.json.parseFromSliceLeaky(View, arena, r.body, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch
        return .{ .end = .{ .refused = "The server's answer wasn't understood." } };
    for (v.archons) |a| {
        if (std.ascii.eqlIgnoreCase(a.id, key) or std.ascii.eqlIgnoreCase(a.name, key)) return .{ .archon = a };
    }
    return .{ .archon = null };
}

/// Code of a refusal retireArchon made itself, for the CLI's --json: conflict for live Familiars, else bad_state.
pub fn retireRefusalCode(message: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, message, "Pause or finish these first")) "conflict" else "bad_state";
}

/// The user's retire: refuses with live Familiars, sleeps an open Archon and waits for it to
/// be sleeping (its checkpoint written), then retires. The intermediate requests aren't captured.
pub fn retireArchon(c: *const Client, arena: Allocator, archon: []const u8, summary: ?[]const u8, wait: RetireWait) !Outcome {
    var quiet = c.*;
    quiet.capture = null;
    const found = switch (try findArchon(&quiet, arena, archon)) {
        .archon => |a| a,
        .end => |o| return o,
    };
    if (found) |a| {
        var live: std.ArrayList(u8) = .empty;
        for (a.familiars) |f| {
            const s = std.meta.stringToEnum(model.AgentState, f.state) orelse continue;
            if (!model.isLiveFamiliar(s)) continue;
            if (live.items.len > 0) try live.appendSlice(arena, ", ");
            try live.appendSlice(arena, f.name);
        }
        if (live.items.len > 0) return .{ .refused = try std.fmt.allocPrint(arena, "Pause or finish these first: {s}.", .{live.items}) };

        const open = std.meta.stringToEnum(model.AgentState, a.state) orelse .done;
        const must_sleep = switch (open) {
            .working, .waiting, .idle, .asking => true,
            else => false,
        };
        if (must_sleep) switch (try run(&quiet, arena, .{ .sleep = .{ .archon = a.id } })) {
            .reply => {},
            .end => |o| return o,
        };
        if (must_sleep or open == .sleeping_requested) {
            var waited: u32 = 0;
            while (true) {
                try rt.io().sleep(.fromMilliseconds(wait.poll_ms), .awake);
                waited +|= wait.poll_ms;
                const now = switch (try findArchon(&quiet, arena, a.id)) {
                    .archon => |x| x,
                    .end => |o| return o,
                };
                const cur = now orelse return .{ .refused = try std.fmt.allocPrint(arena, "{s} was retired meanwhile.", .{a.name}) };
                if (std.mem.eql(u8, cur.state, "sleeping")) break;
                if (std.mem.eql(u8, cur.state, "retired")) return .{ .refused = try std.fmt.allocPrint(arena, "{s} was retired meanwhile.", .{a.name}) };
                if (waited >= wait.wait_ms) {
                    const word = if (std.meta.stringToEnum(model.AgentState, cur.state)) |s| model.stateWord(s) else cur.state;
                    return .{ .refused = try std.fmt.allocPrint(arena, "{s} didn't write its checkpoint in time; it is {s}. Try pleroma retire again.", .{ a.name, word }) };
                }
            }
        }
    }
    return runText(c, arena, .{ .retire = .{ .archon = archon, .summary = summary } }, try std.fmt.allocPrint(arena, "Retiring {s}.", .{archon}));
}

/// Whole-request timeout for the two commands that make serve's preflight take a git
/// fingerprint inside the request (done's resubmit, Horos's verdict): up to 5 git calls of
/// 30 s each plus reading every untracked file, so twice the git calls' worst case. A serve that
/// isn't running still fails fast (connection refused), so this only lengthens the wait on a live one.
pub const fingerprint_timeout_ms: u32 = 300_000;

pub fn done(c: *const Client, arena: Allocator, summary: []const u8) !Outcome {
    var long = c.*;
    long.timeout_ms = @max(c.timeout_ms, fingerprint_timeout_ms);
    const r = switch (try run(&long, arena, .{ .done = .{ .summary = summary } })) {
        .reply => |r| r,
        .end => |o| return o,
    };
    if (findEvent(r, "review_submitted") != null) return .{ .ok = "Submitted for review. End your turn; mail will come if fixes are needed." };
    return .{ .ok = "Recorded. End your turn now." };
}

pub const VerdictArgs = struct { verdict: model.Verdict, familiar: ?[]const u8 = null, notes: ?[]const u8 = null };

/// An Archon's decision on a Familiar held in review, or Horos's on the review he was given
/// (no familiar named: core knows which, and refuses a fail first).
pub fn verdict(c: *const Client, arena: Allocator, args: VerdictArgs) !Outcome {
    const text = if (args.familiar) |fam| switch (args.verdict) {
        .pass => try std.fmt.allocPrint(arena, "Passed {s}; its tab closes.", .{fam}),
        .fix => try std.fmt.allocPrint(arena, "Sent {s} back with your notes.", .{fam}),
        .fail => try std.fmt.allocPrint(arena, "Failed {s}; its tab closes.", .{fam}),
    } else switch (args.verdict) {
        .pass => "Recorded your pass. End your turn.",
        .fix => "Recorded your fix notes. End your turn.",
        .fail => "Recorded your verdict. End your turn.",
    };
    var long = c.*;
    long.timeout_ms = @max(c.timeout_ms, fingerprint_timeout_ms);
    return runText(&long, arena, .{ .verdict = .{ .verdict = args.verdict, .notes = args.notes, .familiar = args.familiar } }, text);
}

/// An Archon asks Pleroma to run a gated GitHub action. serve's preflight reads the repo
/// of a push or a tag from its folder's remote, and sets the summary, the rule and the rest;
/// what is sent here is only the action. Preflight runs gh and git inside the request, so it
/// has the raised timeout: a timeout followed by a retry would file the request twice.
pub fn request(c: *const Client, arena: Allocator, action: gh.Action) !Outcome {
    var long = c.*;
    long.timeout_ms = @max(c.timeout_ms, fingerprint_timeout_ms);
    const cmd: core.Command = .{ .approval_request = .{
        .kind = std.meta.activeTag(action),
        .repo = switch (action) {
            .push, .tag => "",
            inline else => |a| a.repo,
        },
        .summary = try gh.summaryLine(arena, action, null, null),
        .display = try gh.displayText(arena, action, null, null),
        .action = try gh.actionJson(arena, action),
    } };
    const r = switch (try run(&long, arena, cmd)) {
        .reply => |r| r,
        .end => |o| return o,
    };
    const found = findEvent(r, "approval_requested") orelse return .{ .refused = "The server's answer wasn't understood." };
    if (str(found.body, "rule")) |rule| {
        if (std.mem.eql(u8, rule, "free")) return .{ .ok = try std.fmt.allocPrint(arena, "Pleroma is running it now; the result comes by mail (request {d}).", .{found.seq}) };
    }
    return .{ .ok = try std.fmt.allocPrint(arena, "Asked the user to approve (request {d}). Keep working; the result comes by mail. Don't try it another way.", .{found.seq}) };
}

/// An Archon withdraws one of its open requests.
pub fn withdraw(c: *const Client, arena: Allocator, request_seq: u64) !Outcome {
    return runText(c, arena, .{ .approval_withdraw = .{ .request = request_seq } }, try std.fmt.allocPrint(arena, "Withdrew request {d}.", .{request_seq}));
}

/// The requests the server lists for the caller, one line each. show_archon names whose
/// each is, for the user's list.
pub fn requests(c: *const Client, arena: Allocator, show_archon: bool) !Outcome {
    return requestLines(c, arena, show_archon, false);
}

/// The user's list of requests still open (pending, waiting, queued or running).
pub fn openRequests(c: *const Client, arena: Allocator) !Outcome {
    return requestLines(c, arena, true, true);
}

fn requestLines(c: *const Client, arena: Allocator, show_archon: bool, open_only: bool) !Outcome {
    const r = switch (try settle(arena, c.get(arena, "/v1/approvals"))) {
        .reply => |r| r,
        .end => |o| return o,
    };
    const list = arrayOf(r.json, "requests") orelse return .{ .refused = "The server's answer wasn't understood." };
    var out: std.ArrayList(u8) = .empty;
    for (list) |item| {
        const o = objectOf(item) orelse continue;
        const status = str(o, "status") orelse continue;
        if (open_only) {
            const s = std.meta.stringToEnum(model.ApprovalStatus, status) orelse continue;
            if (!model.approvalOpen(s)) continue;
        }
        if (out.items.len > 0) try out.append(arena, '\n');
        try out.print(arena, "request {d}", .{int(o, "seq")});
        if (show_archon and openStatus(status)) if (askOf(o)) |n| try out.print(arena, " \u{00B7} ask {d}", .{n});
        if (show_archon) try out.print(arena, " \u{00B7} {s}", .{str(o, "archon_name") orelse "?"});
        try out.print(arena, " \u{00B7} {s} \u{00B7} {s}", .{ status, str(o, "summary") orelse "" });
        if (str(o, "detail")) |d| if (d.len > 0) try out.print(arena, " ({s})", .{d});
        if (openStatus(status)) if (str(o, "display")) |text| try appendIndented(arena, &out, text);
    }
    if (out.items.len == 0) return .{ .ok = if (open_only) "No open requests." else "No requests." };
    return .{ .ok = out.items };
}

fn openStatus(status: []const u8) bool {
    const s = std.meta.stringToEnum(model.ApprovalStatus, status) orelse return false;
    return model.approvalOpen(s);
}

fn askOf(o: std.json.ObjectMap) ?u64 {
    const v = o.get("ask") orelse return null;
    return if (v == .integer and v.integer >= 0) @intCast(v.integer) else null;
}

/// Each line of text on a line of its own, indented four spaces.
pub fn appendIndented(arena: Allocator, out: *std.ArrayList(u8), text: []const u8) !void {
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, text, "\r\n"), '\n');
    while (it.next()) |line| try out.print(arena, "\n    {s}", .{std.mem.trimEnd(u8, line, "\r")});
}

/// Request seq's display text, for each open request that has one.
pub const Display = struct { seq: u64, text: []const u8 };

pub fn displays(c: *const Client, arena: Allocator) []const Display {
    const r = (settle(arena, c.get(arena, "/v1/approvals")) catch return &.{});
    const got = switch (r) {
        .reply => |x| x,
        .end => return &.{},
    };
    var out: std.ArrayList(Display) = .empty;
    for (arrayOf(got.json, "requests") orelse return &.{}) |item| {
        const o = objectOf(item) orelse continue;
        const text = str(o, "display") orelse continue;
        if (text.len == 0) continue;
        out.append(arena, .{ .seq = @intCast(@max(int(o, "seq"), 0)), .text = text }) catch return &.{};
    }
    return out.items;
}

pub fn fail(c: *const Client, arena: Allocator, reason: []const u8) !Outcome {
    return runText(c, arena, .{ .fail = .{ .reason = reason } }, "Recorded. End your turn now.");
}

pub fn codexAdd(c: *const Client, arena: Allocator, kind: model.CodexKind, text: []const u8) !Outcome {
    return runText(c, arena, .{ .codex_add = .{ .kind = kind, .text = text } }, "Recorded in the Codex.");
}

pub fn codexShow(c: *const Client, arena: Allocator, last: ?u32) !Outcome {
    return codexShowFor(c, arena, null, last);
}

pub fn codexShowFor(c: *const Client, arena: Allocator, archon: ?[]const u8, last: ?u32) !Outcome {
    const path = if (archon) |a|
        (if (last) |n| try std.fmt.allocPrint(arena, "/v1/codex?archon={s}&last={d}", .{ a, n }) else try std.fmt.allocPrint(arena, "/v1/codex?archon={s}", .{a}))
    else
        (if (last) |n| try std.fmt.allocPrint(arena, "/v1/codex?last={d}", .{n}) else "/v1/codex");
    const r = switch (try settle(arena, c.get(arena, path))) {
        .reply => |r| r,
        .end => |o| return o,
    };
    const md = if (objectOf(r.json)) |o| str(o, "markdown") else null;
    return .{ .ok = md orelse return .{ .refused = "The server's answer wasn't understood." } };
}

pub fn rawGet(c: *const Client, arena: Allocator, path: []const u8) !Outcome {
    const r = switch (try settle(arena, c.get(arena, path))) {
        .reply => |r| r,
        .end => |o| return o,
    };
    return .{ .ok = r.body };
}

pub fn summon(c: *const Client, arena: Allocator, name: ?[]const u8, goal: []const u8, cwd: []const u8, agent_slug: ?[]const u8) !Outcome {
    const cmd: core.Command = if (agent_slug) |s| blk: {
        if (std.mem.eql(u8, s, "claude")) break :blk .{ .summon = .{ .name = name, .goal = goal, .cwd = cwd, .agent = .claude } };
        break :blk .{ .summon = .{ .name = name, .goal = goal, .cwd = cwd, .agent = .custom, .harness = s } };
    } else .{ .summon = .{ .name = name, .goal = goal, .cwd = cwd } };
    const r = switch (try run(c, arena, cmd)) {
        .reply => |r| r,
        .end => |o| return o,
    };
    const ev = findEvent(r, "archon_summoned") orelse return .{ .ok = "Summoned." };
    const id = str(ev.body, "id") orelse "?";
    const shown = str(ev.body, "name") orelse id;
    return .{ .ok = try std.fmt.allocPrint(arena, "Summoned {s} ({s}).", .{ shown, id }) };
}

pub fn wakeTarget(c: *const Client, arena: Allocator, target: []const u8, fresh: bool) !Outcome {
    if (model.aeonByName(target) != null) return wakeAeon(c, arena, target);
    return runText(c, arena, .{ .wake = .{ .archon = target, .fresh = fresh } }, try std.fmt.allocPrint(arena, "Waking {s}.", .{target}));
}

pub fn sleepTarget(c: *const Client, arena: Allocator, target: ?[]const u8) !Outcome {
    if (target) |t| {
        if (model.aeonByName(t) != null) {
            return runText(c, arena, .{ .sleep_aeon = .{ .aeon = t } }, try std.fmt.allocPrint(arena, "Putting {s} to sleep.", .{t}));
        }
        return runText(c, arena, .{ .sleep = .{ .archon = t } }, try std.fmt.allocPrint(arena, "Putting {s} to sleep.", .{t}));
    }
    return runText(c, arena, .{ .sleep = .{ .archon = null } }, "Putting all Archons, Familiars, and Aeons to sleep.");
}

/// Consults the oracle on the caller's Archon's square and phrases the reading.
pub fn oracle(c: *const Client, arena: Allocator, mode: model.OracleMode, options: []const []const u8, question: ?[]const u8) !Outcome {
    const r = switch (try run(c, arena, .{ .oracle = .{ .mode = mode, .options = options, .question = question } })) {
        .reply => |r| r,
        .end => |o| return o,
    };
    const reading = if (objectOf(r.json)) |o| objectOf(o.get("oracle")) else null;
    return .{ .ok = try oracleText(arena, reading orelse return .{ .refused = "The server's answer wasn't understood." }, options.len) };
}

/// The reply's "oracle" object as text: a cast's Attractor and Void readings,
/// a lot's choice, or a seed and its matrix, each with its provenance.
pub fn oracleText(arena: Allocator, o: std.json.ObjectMap, n_options: usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const provenance = str(o, "provenance") orelse "?";
    const mode = str(o, "mode") orelse "";
    if (str(o, "question")) |q| try out.print(arena, "{s}\n", .{q});
    if (std.mem.eql(u8, mode, "cast")) {
        inline for (.{ "Attractor", "Void" }, .{ "attractor", "void" }) |label, key| {
            const cell = objectOf(o.get(key)) orelse return "The server's answer wasn't understood.";
            try out.print(arena, "{s} {d} at row {d}, col {d} (z {d:.2}): {s}\n", .{
                label,
                int(cell, "value"),
                int(cell, "row") + 1,
                int(cell, "col") + 1,
                num(cell, "z"),
                str(cell, "reading") orelse "",
            });
        }
        try out.print(arena, "power {d:.2}", .{num(o, "power")});
        if (str(o, "magic_line")) |l| try out.print(arena, " · magic line {s}", .{l});
        try out.print(arena, " · {s}", .{provenance});
    } else if (std.mem.eql(u8, mode, "lot")) {
        try out.print(arena, "Lot: \"{s}\" (option {d} of {d}) · {s}", .{ str(o, "choice") orelse "?", int(o, "index") + 1, n_options, provenance });
    } else if (std.mem.eql(u8, mode, "seed")) {
        try out.print(arena, "Seed {s} · {s}", .{ str(o, "seed") orelse "?", provenance });
        const rows = o.get("matrix") orelse return out.items;
        if (rows != .array) return out.items;
        try out.print(arena, "\nBalanced matrix ({d}x{d}):", .{ rows.array.items.len, rows.array.items.len });
        for (rows.array.items) |row| {
            if (row != .array) continue;
            try out.append(arena, '\n');
            for (row.array.items, 0..) |x, i| {
                if (i > 0) try out.append(arena, ' ');
                try out.print(arena, "{d:.4}", .{numOf(x)});
            }
        }
    } else return "The server's answer wasn't understood.";
    return out.items;
}

fn numOf(v: Value) f64 {
    return switch (v) {
        .float => |f| f,
        .integer => |i| @floatFromInt(i),
        else => 0,
    };
}

fn num(obj: std.json.ObjectMap, key: []const u8) f64 {
    return numOf(obj.get(key) orelse return 0);
}

fn int(obj: std.json.ObjectMap, key: []const u8) i64 {
    const v = obj.get(key) orelse return 0;
    return if (v == .integer) v.integer else 0;
}

// ---- reading replies ------------------------------------------------------------

const Found = struct { seq: u64, body: std.json.ObjectMap };

/// The first accepted log line holding event tag.
fn findEvent(r: Reply, tag: []const u8) ?Found {
    const lines = arrayOf(r.json, "events") orelse return null;
    for (lines) |l| {
        const line = objectOf(l) orelse continue;
        const ev = objectOf(line.get("ev")) orelse continue;
        const body = objectOf(ev.get(tag)) orelse continue;
        const seq = line.get("seq") orelse continue;
        if (seq != .integer or seq.integer < 0) continue;
        return .{ .seq = @intCast(seq.integer), .body = body };
    }
    return null;
}

fn nameOf(r: Reply, id: []const u8) []const u8 {
    const names = if (objectOf(r.json)) |o| objectOf(o.get("names")) else null;
    if (names) |n| if (str(n, id)) |name| return name;
    return id;
}

fn objectOf(v: ?Value) ?std.json.ObjectMap {
    const x = v orelse return null;
    return if (x == .object) x.object else null;
}

fn arrayOf(v: Value, key: []const u8) ?[]const Value {
    const o = objectOf(v) orelse return null;
    const a = o.get(key) orelse return null;
    return if (a == .array) a.array.items else null;
}

fn str(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return if (v == .string) v.string else null;
}
