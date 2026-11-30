//! Approvals' switch and rules. The switch is the marker file <data>/approvals.on,
//! written by `pleroma approvals on`; the rules are the approvals key of
//! <data>/config.json. Only that key is read. With the marker present, a config.json
//! that can't be parsed, or an approvals key that isn't valid, fails closed: every kind
//! needs approval in every repo, and requests are off. Without the marker nothing is
//! read and nothing changes. Only setRequests writes config.json, and only
//! approvals.requests.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const Value = std.json.Value;
const model = @import("../core/model.zig");
const store = @import("../server/store.zig");

pub const marker_name = "approvals.on";
pub const file_name = "config.json";

/// config.json is read up to this size; past it, it counts as unreadable.
const max_bytes = 1 << 20;

/// The kinds a rule sets, fewer than the kinds of request: see kindOf.
pub const Kind = enum { merge, push, release, comment, api, gh };

/// One `repos` entry: a pattern and the fields it sets. A null field is left to
/// less specific patterns.
pub const RepoRule = struct {
    pattern: []const u8,
    merge: ?model.ApprovalRule = null,
    push: ?model.ApprovalRule = null,
    release: ?model.ApprovalRule = null,
    comment: ?model.ApprovalRule = null,
    api: ?model.ApprovalRule = null,
    gh: ?model.ApprovalRule = null,
    conditions: ?[]const model.Condition = null,
    protected: ?[]const []const u8 = null,
    /// Check names (exact or '*' globs, any case) that conditions leave out of the ci count.
    ignore_checks: ?[]const []const u8 = null,
    account: ?[]const u8 = null,
};

pub const Config = struct {
    on: bool = false,
    repos: []const RepoRule = &.{},
    deny_tools: []const []const u8 = &.{},
    poll_s: u32 = 60,
    allow_ungated_harnesses: bool = false,
    /// Whether agents can ask Pleroma to run gated actions. Off is gate-only mode: agents
    /// are blocked and the user does those actions by hand. A failed-closed config is off.
    requests: bool = true,
    /// The marker is present but the rules can't be trusted: every kind needs approval.
    fail_closed: bool = false,
    /// Why the rules failed closed, naming config.json's path; null when they didn't.
    problem: ?[]const u8 = null,
    /// Things in the rules that look like mistakes but were read anyway; doctor shows them.
    warnings: []const []const u8 = &.{},
};

/// What applies to one repo once every matching rule is merged.
pub const Resolved = struct {
    merge: model.ApprovalRule,
    push: model.ApprovalRule,
    release: model.ApprovalRule,
    comment: model.ApprovalRule,
    api: model.ApprovalRule,
    gh: model.ApprovalRule,
    conditions: []const model.Condition,
    protected: []const []const u8,
    ignore_checks: []const []const u8,
    account: ?[]const u8,
};

const all_conditions = [_]model.Condition{ .ci, .reviewed, .mergeable };
const always_protected = [_][]const u8{ "main", "master" };
const poll_min = 15;
const poll_max = 3600;

/// The switch and rules for data. Never fails: without the marker the result is
/// off, and with it a bad config.json gives fail_closed with problem set.
pub fn load(arena: Allocator, io: std.Io, data: []const u8) Config {
    const marker = std.fs.path.join(arena, &.{ data, marker_name }) catch
        return .{ .on = true, .fail_closed = true, .problem = "out of memory reading config.json" };
    const probe: ?anyerror = if (Dir.cwd().openFile(io, marker, .{})) |m| blk: {
        m.close(io);
        break :blk null;
    } else |err| err;
    if (markerVerdict(arena, marker, probe)) |done| return done;
    return fromFile(arena, io, data);
}

/// What the result of opening the marker decides: null when it is there (go on to
/// read the rules), off when it is not there, and fail-closed on any other error,
/// since a marker we can't check may well be present.
pub fn markerVerdict(arena: Allocator, marker: []const u8, err: ?anyerror) ?Config {
    const e = err orelse return null;
    if (e == error.FileNotFound) return .{};
    return closedFmt(arena, "{s} can't be checked ({t})", .{ marker, e });
}

fn fromFile(arena: Allocator, io: std.Io, data: []const u8) Config {
    const path = std.fs.path.join(arena, &.{ data, file_name }) catch return closed("out of memory reading config.json");
    const bytes = Dir.cwd().readFileAlloc(io, path, arena, .limited(max_bytes)) catch |err| switch (err) {
        error.FileNotFound => return .{ .on = true },
        else => return closedFmt(arena, "{s} can't be read ({t})", .{ path, err }),
    };
    const root = std.json.parseFromSliceLeaky(Value, arena, bytes, .{}) catch
        return closedFmt(arena, "{s} isn't valid JSON", .{path});
    if (root != .object) return closedFmt(arena, "{s} isn't a JSON object", .{path});
    const ap = root.object.get("approvals") orelse return .{ .on = true };
    if (ap != .object) return closedFmt(arena, "approvals in {s} isn't an object", .{path});

    var cfg: Config = .{ .on = true };
    var warns: std.ArrayList([]const u8) = .empty;
    parseApprovals(arena, ap.object, &cfg, &warns) catch |err| switch (err) {
        error.OutOfMemory => return closed("out of memory reading config.json"),
        error.Invalid => return closedFmt(arena, "approvals in {s} is invalid: {s}", .{ path, what }),
    };
    cfg.warnings = warns.items;
    return cfg;
}

/// What parseApprovals found wrong; a static string, so no allocation on the way out.
threadlocal var what: []const u8 = "";

fn closed(problem: []const u8) Config {
    return .{ .on = true, .fail_closed = true, .requests = false, .problem = problem };
}

fn closedFmt(arena: Allocator, comptime fmt: []const u8, args: anytype) Config {
    return closed(std.fmt.allocPrint(arena, fmt, args) catch "config.json is bad");
}

const ParseError = error{ OutOfMemory, Invalid };

fn invalid(why: []const u8) ParseError {
    what = why;
    return error.Invalid;
}

const approvals_keys = [_][]const u8{ "repos", "deny_tools", "poll_s", "allow_ungated_harnesses", "requests" };
const rule_keys = [_][]const u8{ "merge", "push", "release", "comment", "api", "gh", "conditions", "protected", "ignore_checks", "account" };

fn known(keys: []const []const u8, key: []const u8) bool {
    for (keys) |k| if (std.mem.eql(u8, k, key)) return true;
    return false;
}

fn warn(arena: Allocator, warns: *std.ArrayList([]const u8), comptime fmt: []const u8, args: anytype) ParseError!void {
    try warns.append(arena, try std.fmt.allocPrint(arena, fmt, args));
}

fn parseApprovals(arena: Allocator, obj: std.json.ObjectMap, cfg: *Config, warns: *std.ArrayList([]const u8)) ParseError!void {
    var keys = obj.iterator();
    while (keys.next()) |e| {
        if (!known(&approvals_keys, e.key_ptr.*)) try warn(arena, warns, "approvals has an unknown key \"{s}\" (ignored)", .{e.key_ptr.*});
    }
    if (obj.get("repos")) |v| {
        if (v != .object) return invalid("repos isn't an object");
        var rules: std.ArrayList(RepoRule) = .empty;
        var it = v.object.iterator();
        while (it.next()) |e| {
            if (e.value_ptr.* != .object) return invalid("a repos entry isn't an object");
            try rules.append(arena, try parseRule(arena, e.key_ptr.*, e.value_ptr.object, warns));
        }
        cfg.repos = rules.items;
    }
    if (obj.get("deny_tools")) |v| cfg.deny_tools = try strings(arena, v, "deny_tools isn't a list of names");
    if (obj.get("poll_s")) |v| {
        const n: i64 = switch (v) {
            .integer => |i| i,
            .float => |f| if (std.math.isFinite(f)) @intFromFloat(std.math.clamp(f, 0, poll_max)) else return invalid("poll_s isn't a number"),
            else => return invalid("poll_s isn't a number"),
        };
        cfg.poll_s = @intCast(std.math.clamp(n, poll_min, poll_max));
    }
    if (obj.get("allow_ungated_harnesses")) |v| {
        if (v != .bool) return invalid("allow_ungated_harnesses isn't true or false");
        cfg.allow_ungated_harnesses = v.bool;
    }
    if (obj.get("requests")) |v| {
        // Anything but true or false fails closed, and a failed-closed config has requests
        // off, so a typo in gate-only mode can't re-enable the request tools.
        if (v != .bool) return invalid("requests isn't true or false");
        cfg.requests = v.bool;
    }
}

fn parseRule(arena: Allocator, raw_pattern: []const u8, obj: std.json.ObjectMap, warns: *std.ArrayList([]const u8)) ParseError!RepoRule {
    // A pattern with no '/' can only mean an owner: read it as owner/*.
    var pattern = raw_pattern;
    if (std.mem.findScalar(u8, pattern, '/') == null) {
        pattern = try std.fmt.allocPrint(arena, "{s}/*", .{raw_pattern});
        try warn(arena, warns, "repo pattern \"{s}\" has no '/': read as \"{s}\"", .{ raw_pattern, pattern });
    }
    var r: RepoRule = .{ .pattern = pattern };
    r.merge = try ruleOf(obj, "merge");
    r.push = try ruleOf(obj, "push");
    r.release = try ruleOf(obj, "release");
    r.comment = try ruleOf(obj, "comment");
    r.api = try ruleOf(obj, "api");
    r.gh = try ruleOf(obj, "gh");
    if (obj.get("conditions")) |v| {
        if (v != .array) return invalid("conditions isn't a list");
        const out = try arena.alloc(model.Condition, v.array.items.len);
        for (v.array.items, out) |item, *c| {
            if (item != .string) return invalid("a condition isn't ci, reviewed or mergeable");
            c.* = std.meta.stringToEnum(model.Condition, item.string) orelse
                return invalid("a condition isn't ci, reviewed or mergeable");
        }
        r.conditions = out;
    }
    if (obj.get("protected")) |v| r.protected = try strings(arena, v, "protected isn't a list of branch patterns");
    if (obj.get("ignore_checks")) |v| r.ignore_checks = try strings(arena, v, "ignore_checks isn't a list of check names");
    if (obj.get("account")) |v| {
        if (v != .string) return invalid("account isn't a string");
        r.account = v.string;
        if (v.string.len > 0 and v.string[0] == '@') {
            r.account = v.string[1..];
            try warn(arena, warns, "account \"{s}\" in \"{s}\" starts with '@': read as \"{s}\"", .{ v.string, pattern, v.string[1..] });
        }
    }
    // A key we don't know may be a misspelt rule, so the pattern's actions need approval.
    var it = obj.iterator();
    while (it.next()) |e| {
        if (known(&rule_keys, e.key_ptr.*)) continue;
        try warn(arena, warns, "\"{s}\" has an unknown key \"{s}\": every action it covers needs approval", .{ pattern, e.key_ptr.* });
        r.merge = .approve;
        r.push = .approve;
        r.release = .approve;
        r.comment = .approve;
        r.api = .approve;
        r.gh = .approve;
    }
    return r;
}

fn ruleOf(obj: std.json.ObjectMap, name: []const u8) ParseError!?model.ApprovalRule {
    const v = obj.get(name) orelse return null;
    if (v == .string) if (std.meta.stringToEnum(model.ApprovalRule, v.string)) |rule| return rule;
    return invalid("a rule isn't \"free\" or \"approve\"");
}

fn strings(arena: Allocator, v: Value, why: []const u8) ParseError![]const []const u8 {
    if (v != .array) return invalid(why);
    const out = try arena.alloc([]const u8, v.array.items.len);
    for (v.array.items, out) |item, *s| {
        if (item != .string) return invalid(why);
        s.* = item.string;
    }
    return out;
}

/// Turns the marker on or off: creates <data>/approvals.on (and data), or removes
/// it. Removing a marker that isn't there is not an error.
pub fn setSwitch(io: std.Io, data: []const u8, on: bool) !void {
    var dir = try Dir.cwd().createDirPathOpen(io, data, .{});
    defer dir.close(io);
    if (on) {
        try store.writeAtomic(io, dir, marker_name, "on\n");
    } else {
        dir.deleteFile(io, marker_name) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
    }
}

/// Sets approvals.requests in <data>/config.json, keeping every other key. error.BadConfig
/// when config.json isn't a JSON object or approvals isn't one; it is then left as it is.
pub fn setRequests(arena: Allocator, io: std.Io, data: []const u8, on: bool) !void {
    var dir = try Dir.cwd().createDirPathOpen(io, data, .{});
    defer dir.close(io);
    var root: Value = .{ .object = .empty };
    if (dir.readFileAlloc(io, file_name, arena, .limited(max_bytes))) |bytes| {
        root = std.json.parseFromSliceLeaky(Value, arena, bytes, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.BadConfig,
        };
        if (root != .object) return error.BadConfig;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => |e| return e,
    }
    const ap = try root.object.getOrPut(arena, "approvals");
    if (!ap.found_existing) ap.value_ptr.* = .{ .object = .empty };
    if (ap.value_ptr.* != .object) return error.BadConfig;
    try ap.value_ptr.object.put(arena, "requests", .{ .bool = on });

    var out: std.Io.Writer.Allocating = .init(arena);
    try std.json.Stringify.value(root, .{ .whitespace = .indent_2 }, &out.writer);
    try out.writer.writeByte('\n');
    try store.writeAtomic(io, dir, file_name, out.written());
}

/// What applies to repo: every matching pattern, least specific first (ties in file
/// order), each overriding the fields it sets. Unlisted repos are all free. A
/// failed-closed config needs approval for every kind and offers every condition.
pub fn resolve(arena: Allocator, cfg: Config, repo: []const u8) !Resolved {
    if (cfg.fail_closed) return .{
        .merge = .approve,
        .push = .approve,
        .release = .approve,
        .comment = .approve,
        .api = .approve,
        .gh = .approve,
        .conditions = &all_conditions,
        .protected = &.{},
        .ignore_checks = &.{},
        .account = null,
    };
    var hits: std.ArrayList(RepoRule) = .empty;
    for (cfg.repos) |r| {
        if (!matches(r.pattern, repo)) continue;
        // Insertion sort by specificity; stable, so ties keep file order.
        var at = hits.items.len;
        while (at > 0 and specificity(hits.items[at - 1].pattern) > specificity(r.pattern)) at -= 1;
        try hits.insert(arena, at, r);
    }
    var out: Resolved = .{
        .merge = .free,
        .push = .free,
        .release = .free,
        .comment = .free,
        .api = .free,
        .gh = .free,
        .conditions = &.{},
        .protected = &.{},
        .ignore_checks = &.{},
        .account = null,
    };
    for (hits.items) |r| {
        if (r.merge) |v| out.merge = v;
        if (r.push) |v| out.push = v;
        if (r.release) |v| out.release = v;
        if (r.comment) |v| out.comment = v;
        if (r.api) |v| out.api = v;
        if (r.gh) |v| out.gh = v;
        if (r.conditions) |v| out.conditions = v;
        if (r.protected) |v| out.protected = v;
        if (r.ignore_checks) |v| out.ignore_checks = v;
        if (r.account) |v| out.account = v;
    }
    return out;
}

/// Every rule's protected patterns plus main and master, without repeats.
pub fn protectedUnion(arena: Allocator, cfg: Config) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (always_protected) |p| try out.append(arena, p);
    for (cfg.repos) |r| for (r.protected orelse &.{}) |p| {
        const seen = for (out.items) |q| {
            if (std.mem.eql(u8, p, q)) break true;
        } else false;
        if (!seen) try out.append(arena, p);
    };
    return out.items;
}

fn specificity(pattern: []const u8) usize {
    var n: usize = 0;
    for (pattern) |c| {
        if (c != '*') n += 1;
    }
    return n;
}

/// Whether repo fits pattern: '*' stands for any run of characters, and ASCII case
/// doesn't matter.
pub fn matches(pattern: []const u8, repo: []const u8) bool {
    var p: usize = 0;
    var s: usize = 0;
    var star: ?usize = null;
    var mark: usize = 0;
    while (s < repo.len) {
        if (p < pattern.len and pattern[p] == '*') {
            star = p;
            p += 1;
            mark = s;
        } else if (p < pattern.len and std.ascii.toLower(pattern[p]) == std.ascii.toLower(repo[s])) {
            p += 1;
            s += 1;
        } else if (star) |st| {
            p = st + 1;
            mark += 1;
            s = mark;
        } else return false;
    }
    while (p < pattern.len and pattern[p] == '*') p += 1;
    return p == pattern.len;
}

/// The rule kind a request kind falls under.
pub fn kindOf(k: model.ApprovalKind) Kind {
    return switch (k) {
        .comment, .review => .comment,
        .release, .tag => .release,
        .push => .push,
        .merge => .merge,
        .api => .api,
        .gh => .gh,
    };
}
