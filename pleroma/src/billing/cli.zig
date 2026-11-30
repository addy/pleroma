//! The billing module's one entry from main.zig: the commands it owns.

const std = @import("std");
const rt = @import("../rt.zig");
const paths = @import("../paths.zig");
const clock = @import("../server/clock.zig");
const store = @import("../server/store.zig");
const client_mod = @import("../client/client.zig");
const apikey = @import("apikey.zig");
const config = @import("config.zig");
const money = @import("money.zig");
const tally = @import("tally.zig");
const runner = @import("runner.zig");
const fake_claude = @import("fake_claude.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

const names = [_][]const u8{ "api-key", "headless", "spike-headless-claude", "api-billing" };

/// True for a command the billing module runs.
pub fn handles(cmd: []const u8) bool {
    for (names) |n| if (std.mem.eql(u8, cmd, n)) return true;
    return false;
}

/// Runs a command handles() accepted. args are the arguments after the command name.
pub fn run(gpa: Allocator, cmd: []const u8, args: []const []const u8) !u8 {
    if (std.mem.eql(u8, cmd, "api-key")) return apikey.cli(gpa, args);
    if (std.mem.eql(u8, cmd, "headless")) return runner.cli(gpa, args);
    if (std.mem.eql(u8, cmd, "spike-headless-claude")) return fake_claude.cli(gpa, args);
    if (std.mem.eql(u8, cmd, "api-billing")) return apiBilling(gpa, args);
    unreachable;
}

// ---- texts shared with doctor ---------------------------------------------------

/// "config.json" or "PLEROMA_API_BILLING": where the switch came from.
pub fn sourceText(s: config.Source) []const u8 {
    return switch (s) {
        .env => config.env_var,
        .config, .default => config.file_name,
    };
}

/// This month's spend in api-spend.json, read without serve.
pub const Spent = union(enum) { musd: u64, corrupt, unreadable: anyerror };

/// What api-spend.json in data holds for the month ym; a missing file is $0.
pub fn spentIn(arena: Allocator, io: std.Io, data: []const u8, ym: money.YearMonth) Spent {
    const f = (tally.load(arena, io, data) catch |err| switch (err) {
        error.Corrupt => return .corrupt,
        else => |e| return .{ .unreadable = e },
    }) orelse return .{ .musd = 0 };
    var key_buf: [7]u8 = undefined;
    const key = money.monthKey(&key_buf, ym);
    var sum: u64 = 0;
    for (f.months) |m| {
        if (std.mem.eql(u8, m.month, key)) sum +|= m.spent_musd;
    }
    return .{ .musd = sum };
}

/// The text for a tally that can't be read, naming its path.
pub fn spentProblem(arena: Allocator, data: []const u8, s: Spent) ![]const u8 {
    const path = try std.fs.path.join(arena, &.{ data, tally.file_name });
    return switch (s) {
        .musd => unreachable,
        .corrupt => std.fmt.allocPrint(arena, "{s} can't be read; serve keeps it as {s} and starts from $0", .{ path, tally.bad_name }),
        .unreadable => |err| std.fmt.allocPrint(arena, "{s} can't be read ({t})", .{ path, err }),
    };
}

/// "$12.40 of $100", then ": used up, so API Familiars move to the subscription" when over;
/// month_suffix goes between the two, as doctor's " (November)".
pub fn budgetText(arena: Allocator, b: money.Budget, month_suffix: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{s} of {s}{s}{s}", .{
        try money.usd(arena, b.spent_musd),
        try money.budgetUsd(arena, b.budget_musd),
        month_suffix,
        if (b.over()) ": used up, so API Familiars move to the subscription" else "",
    });
}

/// "api key: " and the text for a key that isn't there.
fn keyLine(arena: Allocator, data: []const u8, present: bool) ![]const u8 {
    if (present) return "api key: found";
    return std.fmt.allocPrint(arena, "api key: " ++ apikey.not_set_text, .{try apikey.keyPath(arena, data)});
}

// ---- pleroma api-billing ----------------------------------------------------------

const usage = "usage: pleroma api-billing [on|off|budget <usd>] [--data D]\n";

const Action = union(enum) { status, on, off, budget: u64 };

/// pleroma api-billing [on|off|budget <usd>] [--data D]: the switch's status, or a change to
/// config.json, which a running serve is then asked to read again.
fn apiBilling(gpa: Allocator, args: []const []const u8) !u8 {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = rt.io();
    const env = rt.env();

    var pos: std.ArrayList([]const u8) = .empty;
    var data_arg: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--data")) {
            i += 1;
            if (i == args.len) return usageError();
            data_arg = args[i];
        } else if (std.mem.startsWith(u8, args[i], "--")) {
            return usageError();
        } else try pos.append(arena, args[i]);
    }
    const action: Action = blk: {
        if (pos.items.len == 0) break :blk .status;
        const verb = pos.items[0];
        if (std.mem.eql(u8, verb, "budget") and pos.items.len == 2) break :blk .{ .budget = parseBudget(pos.items[1]) orelse {
            std.debug.print("pleroma api-billing: budget must be 0 to 1000000 USD.\n", .{});
            return 2;
        } };
        if (pos.items.len != 1) return usageError();
        if (std.mem.eql(u8, verb, "on")) break :blk .on;
        if (std.mem.eql(u8, verb, "off")) break :blk .off;
        return usageError();
    };

    // An agent never acts as the user (Client.fromEnv's rule): it may read the status from the
    // files, but it neither changes the switch nor reaches serve with the admin token.
    const as_agent = if (env.get("PLEROMA_AGENT")) |a| a.len != 0 else false;
    if (as_agent and action != .status) {
        std.debug.print("pleroma api-billing: only the user changes API billing; an agent can only read its status.\n", .{});
        return 1;
    }

    const data = try paths.absolute(arena, io, data_arg orelse try paths.dataDir(arena, env));
    const changed = action != .status;
    const wrote = switch (action) {
        .status => {},
        .on => config.setEnabled(arena, io, data, true),
        .off => config.setEnabled(arena, io, data, false),
        .budget => |musd| config.setBudget(arena, io, data, musd),
    };
    wrote catch |err| {
        const path = try std.fs.path.join(arena, &.{ data, config.file_name });
        switch (err) {
            error.BadConfig => std.debug.print("{s} isn't a JSON object; fix it by hand first.\n", .{path}),
            else => std.debug.print("pleroma api-billing: can't write {s}: {t}.\n", .{ path, err }),
        }
        return 1;
    };

    // serve's own status when it answers, after it read config.json again.
    const local = config.load(arena, io, env, data);
    var out: std.ArrayList(u8) = .empty;
    const from_serve = if (as_agent) false else if (try serveStatus(arena, io, data, changed)) |s| try statusFromServe(arena, &out, data, s, local) else false;
    if (!from_serve) try statusFromFiles(arena, io, &out, data, local);
    if (local.source == .env) try out.print(arena, "{s}={s} overrides config.json where it is set.\n", .{ config.env_var, env.get(config.env_var).? });

    var buf: [1024]u8 = undefined;
    var stdout = rt.stdout().writerStreaming(io, &buf);
    stdout.interface.writeAll(out.items) catch return stdout.err orelse error.WriteFailed;
    stdout.interface.flush() catch return stdout.err orelse error.WriteFailed;
    return 0;
}

fn usageError() u8 {
    std.debug.print("{s}", .{usage});
    return 2;
}

/// A budget in USD, 0 to 1000000, as micro-dollars; null for anything else.
fn parseBudget(text: []const u8) ?u64 {
    const v = std.fmt.parseFloat(f64, text) catch return null;
    const musd = money.musdFromUsd(v) orelse return null;
    return if (musd > money.max_budget_musd) null else musd;
}

/// serve's GET /v1/billing, or its POST /v1/billing/reload when reload is set, as the user
/// with the admin token in data's server.json (as doctor reaches it: --data may differ from
/// PLEROMA_DATA). null when no serve answers with a status.
fn serveStatus(arena: Allocator, io: std.Io, data: []const u8, reload: bool) !?std.json.ObjectMap {
    const info = store.readServerInfo(arena, io, data) catch return null;
    const c: client_mod.Client = .{ .port = info.port, .identity = .{ .user = info.admin_token } };
    const r = (if (reload) c.post(arena, "/v1/billing/reload", "{}") else c.get(arena, "/v1/billing")) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (r.status != 200 or r.json != .object) return null;
    const enabled = r.json.object.get("enabled") orelse return null;
    if (enabled != .bool) return null;
    return r.json.object;
}

/// The status lines from serve's reply; false when the reply can't be read.
fn statusFromServe(arena: Allocator, out: *std.ArrayList(u8), data: []const u8, s: std.json.ObjectMap, local: config.Config) !bool {
    if (!s.get("enabled").?.bool) {
        try offLine(arena, out, local);
        return true;
    }
    const source = std.meta.stringToEnum(config.Source, strOf(s.get("source")) orelse return false) orelse return false;
    const key = s.get("key") orelse return false;
    if (key != .bool) return false;
    const month_name = strOf(s.get("month_name")) orelse return false;
    const spent = money.musdFromUsd(numOf(s.get("spent_usd")) orelse return false) orelse return false;
    const budget = money.musdFromUsd(numOf(s.get("budget_usd")) orelse return false) orelse return false;
    try out.print(arena, "api billing: on ({s})\n{s}\n", .{ sourceText(source), try keyLine(arena, data, key.bool) });
    const b: money.Budget = .{ .at = .{ .year = 0, .month = 1 }, .spent_musd = spent, .budget_musd = budget };
    try out.print(arena, "{s}: {s}\n", .{ month_name, try budgetText(arena, b, "") });
    return true;
}

/// The status lines from config.json, the key file and api-spend.json, when serve doesn't answer.
fn statusFromFiles(arena: Allocator, io: std.Io, out: *std.ArrayList(u8), data: []const u8, cfg: config.Config) !void {
    if (!cfg.enabled) return offLine(arena, out, cfg);
    try out.print(arena, "api billing: on ({s})\n{s}\n", .{ sourceText(cfg.source), try keyLine(arena, data, apikey.keyPresent(io, data)) });
    const ym = money.monthOf(clock.nowMs(), clock.resolveOffset(null));
    const spent = spentIn(arena, io, data, ym);
    const text = switch (spent) {
        .musd => |musd| try budgetText(arena, .{ .at = ym, .spent_musd = musd, .budget_musd = cfg.budget_musd }, ""),
        else => try spentProblem(arena, data, spent),
    };
    try out.print(arena, "{s}: {s}\n", .{ money.monthName(ym.month), text });
}

/// "api billing: off", with config.json's problem when it has one.
fn offLine(arena: Allocator, out: *std.ArrayList(u8), cfg: config.Config) !void {
    if (cfg.problem) |p| return out.print(arena, "api billing: off ({s})\n", .{p});
    try out.appendSlice(arena, "api billing: off\n");
}

fn strOf(v: ?Value) ?[]const u8 {
    const x = v orelse return null;
    return if (x == .string) x.string else null;
}

fn numOf(v: ?Value) ?f64 {
    const x = v orelse return null;
    return switch (x) {
        .float => |f| f,
        .integer => |n| @floatFromInt(n),
        else => null,
    };
}
