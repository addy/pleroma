const std = @import("std");
const testing = std.testing;
const config = @import("config.zig");
const model = @import("../core/model.zig");

const gpa = testing.allocator;
const io = testing.io;

/// A temporary data folder, with its absolute path.
const Tmp = struct {
    tmp: testing.TmpDir,
    root: []u8,

    fn init() !Tmp {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const dir_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(dir_path);
        return .{ .tmp = tmp, .root = try std.fs.path.join(gpa, &.{ dir_path, "data" }) };
    }

    fn deinit(self: *Tmp) void {
        gpa.free(self.root);
        self.tmp.cleanup();
    }

    fn put(self: *Tmp, name: []const u8, bytes: []const u8) !void {
        var dir = try std.Io.Dir.cwd().createDirPathOpen(io, self.root, .{});
        defer dir.close(io);
        const f = try dir.createFile(io, name, .{});
        defer f.close(io);
        try f.writeStreamingAll(io, bytes);
    }

    fn exists(self: *Tmp, name: []const u8) bool {
        var dir = std.Io.Dir.cwd().openDir(io, self.root, .{}) catch return false;
        defer dir.close(io);
        const f = dir.openFile(io, name, .{}) catch return false;
        f.close(io);
        return true;
    }
};

const rules_json =
    \\{"approvals": {"repos": {
    \\  "acme/*": {"merge": "approve", "push": "approve", "release": "approve", "comment": "approve", "api": "approve",
    \\             "conditions": ["ci", "reviewed"], "protected": ["main", "release/*"], "account": "work-login"},
    \\  "acme/sandbox": {"comment": "free"}},
    \\ "deny_tools": ["mcp__github__merge_pull_request"], "poll_s": 5}}
;

test "no marker is off, whatever config.json says" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var tmp = try Tmp.init();
    defer tmp.deinit();
    try tmp.put("config.json", rules_json);
    const cfg = config.load(arena_state.allocator(), io, tmp.root);
    try testing.expectEqual(false, cfg.on);
    try testing.expectEqual(false, cfg.fail_closed);
    try testing.expectEqual(@as(usize, 0), cfg.repos.len);
}

test "marker on reads the rules, clamping poll_s" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = try Tmp.init();
    defer tmp.deinit();
    try tmp.put("config.json", rules_json);
    try tmp.put(config.marker_name, "on\n");
    const cfg = config.load(a, io, tmp.root);
    try testing.expect(cfg.on);
    try testing.expect(!cfg.fail_closed);
    try testing.expectEqual(@as(usize, 2), cfg.repos.len);
    try testing.expectEqual(@as(u32, 15), cfg.poll_s);
    try testing.expectEqualStrings("mcp__github__merge_pull_request", cfg.deny_tools[0]);
    const r = try config.resolve(a, cfg, "acme/widgets");
    try testing.expectEqual(model.ApprovalRule.approve, r.api);
    try testing.expectEqualSlices(model.Condition, &.{ .ci, .reviewed }, r.conditions);
    try testing.expectEqualStrings("work-login", r.account.?);
    try testing.expectEqualStrings("release/*", r.protected[1]);
}

test "marker on with no config.json is on and all free" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = try Tmp.init();
    defer tmp.deinit();
    try tmp.put(config.marker_name, "on\n");
    const cfg = config.load(a, io, tmp.root);
    try testing.expect(cfg.on and !cfg.fail_closed);
    try testing.expectEqual(model.ApprovalRule.free, (try config.resolve(a, cfg, "me/x")).merge);
}

test "marker on, unparseable config fails closed" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = try Tmp.init();
    defer tmp.deinit();
    try tmp.put(config.marker_name, "on\n");
    try tmp.put("config.json", "{nope");
    const cfg = config.load(a, io, tmp.root);
    try testing.expect(cfg.on);
    try testing.expect(cfg.fail_closed);
    try testing.expect(cfg.problem != null);
    const r = try config.resolve(a, cfg, "me/x");
    inline for (.{ r.merge, r.push, r.release, r.comment, r.api, r.gh }) |rule| try testing.expectEqual(model.ApprovalRule.approve, rule);
    try testing.expectEqualSlices(model.Condition, &.{ .ci, .reviewed, .mergeable }, r.conditions);
}

test "an approvals key that isn't an object fails closed" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var tmp = try Tmp.init();
    defer tmp.deinit();
    try tmp.put(config.marker_name, "on\n");
    try tmp.put("config.json", "{\"approvals\": 3}");
    const cfg = config.load(arena_state.allocator(), io, tmp.root);
    try testing.expect(cfg.fail_closed);
    try testing.expect(cfg.problem != null);
}

test "a marker that can't be checked fails closed; only a missing one is off" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    // Decided through the helper: an unreadable marker can't be made portably.
    try testing.expect(config.markerVerdict(a, "data/approvals.on", null) == null);
    const missing = config.markerVerdict(a, "data/approvals.on", error.FileNotFound).?;
    try testing.expect(!missing.on and !missing.fail_closed);
    const denied = config.markerVerdict(a, "data/approvals.on", error.AccessDenied).?;
    try testing.expect(denied.on and denied.fail_closed);
    try testing.expect(std.mem.indexOf(u8, denied.problem.?, "data/approvals.on") != null);
}

test "an invalid rule value fails closed" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var tmp = try Tmp.init();
    defer tmp.deinit();
    try tmp.put(config.marker_name, "on\n");
    try tmp.put("config.json", "{\"approvals\": {\"repos\": {\"acme/*\": {\"merge\": \"maybe\"}}}}");
    const cfg = config.load(arena_state.allocator(), io, tmp.root);
    try testing.expect(cfg.fail_closed);
}

test "unlisted repos are free" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = try Tmp.init();
    defer tmp.deinit();
    try tmp.put(config.marker_name, "on\n");
    try tmp.put("config.json", rules_json);
    const cfg = config.load(a, io, tmp.root);
    const r = try config.resolve(a, cfg, "me/x");
    inline for (.{ r.merge, r.push, r.release, r.comment, r.api, r.gh }) |rule| try testing.expectEqual(model.ApprovalRule.free, rule);
    try testing.expectEqual(@as(usize, 0), r.conditions.len);
    try testing.expectEqual(@as(usize, 0), r.protected.len);
    try testing.expect(r.account == null);
}

test "more specific patterns override single fields" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = try Tmp.init();
    defer tmp.deinit();
    try tmp.put(config.marker_name, "on\n");
    try tmp.put("config.json", rules_json);
    const cfg = config.load(a, io, tmp.root);
    const sb = try config.resolve(a, cfg, "acme/sandbox");
    try testing.expectEqual(model.ApprovalRule.free, sb.comment);
    try testing.expectEqual(model.ApprovalRule.approve, sb.merge);
    const w = try config.resolve(a, cfg, "ACME/widgets");
    try testing.expectEqual(model.ApprovalRule.approve, w.comment);
}

test "equal specificity keeps file order" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const cfg: config.Config = .{ .on = true, .repos = &.{
        .{ .pattern = "acme/a*", .merge = .approve },
        .{ .pattern = "acme/*b", .merge = .free },
    } };
    try testing.expectEqual(model.ApprovalRule.free, (try config.resolve(a, cfg, "acme/ab")).merge);
}

test "protectedUnion always has main and master" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const none = try config.protectedUnion(a, .{});
    try testing.expectEqual(@as(usize, 2), none.len);
    try testing.expectEqualStrings("main", none[0]);
    try testing.expectEqualStrings("master", none[1]);
    const cfg: config.Config = .{ .repos = &.{
        .{ .pattern = "a/*", .protected = &.{ "main", "release/*" } },
        .{ .pattern = "b/*", .protected = &.{"release/*"} },
    } };
    const u = try config.protectedUnion(a, cfg);
    try testing.expectEqual(@as(usize, 3), u.len);
    try testing.expectEqualStrings("release/*", u[2]);
}

test "matches globs, ignoring ASCII case" {
    try testing.expect(config.matches("acme/*", "Acme/widgets"));
    try testing.expect(config.matches("*", "me/x"));
    try testing.expect(config.matches("a*c*e", "abcde"));
    try testing.expect(!config.matches("acme/*", "other/widgets"));
    try testing.expect(!config.matches("acme", "acme/x"));
    try testing.expect(config.matches("me/scratch", "me/scratch"));
}

test "kindOf folds request kinds into rule kinds" {
    try testing.expectEqual(config.Kind.comment, config.kindOf(.review));
    try testing.expectEqual(config.Kind.release, config.kindOf(.tag));
    try testing.expectEqual(config.Kind.push, config.kindOf(.push));
    try testing.expectEqual(config.Kind.merge, config.kindOf(.merge));
    try testing.expectEqual(config.Kind.api, config.kindOf(.api));
    try testing.expectEqual(config.Kind.gh, config.kindOf(.gh));
}

test "the gh kind is a rule like the others" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = try Tmp.init();
    defer tmp.deinit();
    const cfg = try loadJson(a, &tmp, "{\"approvals\":{\"repos\":{\"acme/*\":{\"gh\":\"approve\",\"merge\":\"approve\"},\"acme/sandbox\":{\"gh\":\"free\"}}}}");
    try testing.expect(!cfg.fail_closed);
    // A known key: no warning, and the pattern's other kinds keep their rules.
    try testing.expectEqual(@as(usize, 0), cfg.warnings.len);
    const w = try config.resolve(a, cfg, "acme/widgets");
    try testing.expectEqual(model.ApprovalRule.approve, w.gh);
    try testing.expectEqual(model.ApprovalRule.free, w.comment);
    // The more specific pattern overrides it, and leaves the merge rule it doesn't set.
    const sb = try config.resolve(a, cfg, "acme/sandbox");
    try testing.expectEqual(model.ApprovalRule.free, sb.gh);
    try testing.expectEqual(model.ApprovalRule.approve, sb.merge);
    try testing.expectEqual(model.ApprovalRule.free, (try config.resolve(a, cfg, "me/scratch")).gh);
    // A bad value fails closed, as for any kind.
    try tmp.put("config.json", "{\"approvals\":{\"repos\":{\"acme/*\":{\"gh\":\"yes\"}}}}");
    const bad = config.load(a, io, tmp.root);
    try testing.expect(bad.fail_closed);
    try testing.expectEqual(model.ApprovalRule.approve, (try config.resolve(a, bad, "me/scratch")).gh);
}

test "setSwitch writes and removes the marker" {
    var tmp = try Tmp.init();
    defer tmp.deinit();
    try config.setSwitch(io, tmp.root, true);
    try testing.expect(tmp.exists(config.marker_name));
    try config.setSwitch(io, tmp.root, false);
    try testing.expect(!tmp.exists(config.marker_name));
    try config.setSwitch(io, tmp.root, false);
}

test "other config keys survive" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var tmp = try Tmp.init();
    defer tmp.deinit();
    try tmp.put("config.json", rules_json);
    try config.setSwitch(io, tmp.root, true);
    _ = config.load(arena_state.allocator(), io, tmp.root);
    try config.setSwitch(io, tmp.root, false);
    var dir = try std.Io.Dir.cwd().openDir(io, tmp.root, .{});
    defer dir.close(io);
    const bytes = try dir.readFileAlloc(io, "config.json", arena_state.allocator(), .limited(1 << 20));
    try testing.expectEqualStrings(rules_json, bytes);
}

test "ignore_checks is parsed and a more specific rule overrides it" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = try Tmp.init();
    defer tmp.deinit();
    try tmp.put(config.marker_name, "on\n");
    try tmp.put("config.json",
        \\{"approvals": {"repos": {
        \\  "acme/*": {"ignore_checks": ["preview-*", "Lint"]},
        \\  "acme/widgets": {"ignore_checks": ["preview-deploy"]}}}}
    );
    const cfg = config.load(a, io, tmp.root);
    try testing.expect(!cfg.fail_closed);
    const other = try config.resolve(a, cfg, "acme/gadgets");
    try testing.expectEqual(@as(usize, 2), other.ignore_checks.len);
    try testing.expectEqualStrings("preview-*", other.ignore_checks[0]);
    const widgets = try config.resolve(a, cfg, "acme/widgets");
    try testing.expectEqual(@as(usize, 1), widgets.ignore_checks.len);
    try testing.expectEqualStrings("preview-deploy", widgets.ignore_checks[0]);
    const unlisted = try config.resolve(a, cfg, "me/scratch");
    try testing.expectEqual(@as(usize, 0), unlisted.ignore_checks.len);
}

test "an ignore_checks that isn't a list of names fails closed" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const bad = [_][]const u8{
        "{\"approvals\": {\"repos\": {\"acme/*\": {\"ignore_checks\": \"preview-*\"}}}}",
        "{\"approvals\": {\"repos\": {\"acme/*\": {\"ignore_checks\": [\"ok\", 3]}}}}",
    };
    for (bad) |json| {
        var tmp = try Tmp.init();
        defer tmp.deinit();
        try tmp.put(config.marker_name, "on\n");
        try tmp.put("config.json", json);
        const cfg = config.load(a, io, tmp.root);
        try testing.expect(cfg.fail_closed);
        try testing.expect(std.mem.indexOf(u8, cfg.problem.?, "ignore_checks") != null);
        const r = try config.resolve(a, cfg, "acme/widgets");
        try testing.expectEqual(@as(usize, 0), r.ignore_checks.len);
    }
}

fn loadJson(a: std.mem.Allocator, tmp: *Tmp, json: []const u8) !config.Config {
    try tmp.put(config.marker_name, "on\n");
    try tmp.put("config.json", json);
    return config.load(a, io, tmp.root);
}

fn hasWarning(cfg: config.Config, needle: []const u8) bool {
    for (cfg.warnings) |w| if (std.mem.indexOf(u8, w, needle) != null) return true;
    return false;
}

test "an unknown key in a repo rule makes that pattern approve everything and warns" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = try Tmp.init();
    defer tmp.deinit();
    const cfg = try loadJson(a, &tmp, "{\"approvals\":{\"repos\":{\"acme/*\":{\"merg\":\"approve\",\"comment\":\"free\"},\"me/ok\":{\"push\":\"approve\"}}}}");
    try testing.expect(!cfg.fail_closed);
    const r = try config.resolve(a, cfg, "acme/widgets");
    inline for (.{ r.merge, r.push, r.release, r.comment, r.api, r.gh }) |rule| try testing.expectEqual(model.ApprovalRule.approve, rule);
    try testing.expect(hasWarning(cfg, "merg"));
    try testing.expect(hasWarning(cfg, "acme/*"));
    // Another pattern is untouched.
    const o = try config.resolve(a, cfg, "me/ok");
    try testing.expectEqual(model.ApprovalRule.free, o.merge);
    try testing.expectEqual(model.ApprovalRule.approve, o.push);
}

test "a pattern without a slash reads as owner/* and warns" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = try Tmp.init();
    defer tmp.deinit();
    const cfg = try loadJson(a, &tmp, "{\"approvals\":{\"repos\":{\"acme\":{\"merge\":\"approve\"}}}}");
    try testing.expectEqual(model.ApprovalRule.approve, (try config.resolve(a, cfg, "acme/widgets")).merge);
    try testing.expectEqual(model.ApprovalRule.free, (try config.resolve(a, cfg, "other/widgets")).merge);
    try testing.expect(hasWarning(cfg, "acme/*"));
}

test "a leading @ on an account is stripped, with a warning" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = try Tmp.init();
    defer tmp.deinit();
    const cfg = try loadJson(a, &tmp, "{\"approvals\":{\"repos\":{\"acme/*\":{\"account\":\"@work\"}}}}");
    try testing.expectEqualStrings("work", (try config.resolve(a, cfg, "acme/x")).account.?);
    try testing.expect(hasWarning(cfg, "@work"));
}

test "unknown keys directly under approvals warn and change nothing" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = try Tmp.init();
    defer tmp.deinit();
    const cfg = try loadJson(a, &tmp, "{\"approvals\":{\"repo\":{},\"poll_s\":30}}");
    try testing.expect(!cfg.fail_closed);
    try testing.expectEqual(@as(u32, 30), cfg.poll_s);
    try testing.expect(hasWarning(cfg, "repo"));
}

test "a clean config has no warnings" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var tmp = try Tmp.init();
    defer tmp.deinit();
    const cfg = try loadJson(arena_state.allocator(), &tmp, rules_json);
    try testing.expectEqual(@as(usize, 0), cfg.warnings.len);
}

test "requests is on unless config.json says false; a bad value fails closed with requests off" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = try Tmp.init();
    defer tmp.deinit();
    try tmp.put(config.marker_name, "on\n");

    try testing.expect(config.load(a, io, tmp.root).requests);
    try tmp.put("config.json", "{\"approvals\":{\"poll_s\":30}}");
    try testing.expect(config.load(a, io, tmp.root).requests);
    try tmp.put("config.json", "{\"approvals\":{\"requests\":true}}");
    var cfg = config.load(a, io, tmp.root);
    try testing.expect(cfg.requests and !cfg.fail_closed);
    try tmp.put("config.json", "{\"approvals\":{\"requests\":false}}");
    cfg = config.load(a, io, tmp.root);
    try testing.expect(!cfg.requests and cfg.on and !cfg.fail_closed);
    try testing.expectEqual(@as(usize, 0), cfg.warnings.len);

    try tmp.put("config.json", "{\"approvals\":{\"requests\":\"off\"}}");
    cfg = config.load(a, io, tmp.root);
    try testing.expect(cfg.fail_closed and !cfg.requests);
    try testing.expect(std.mem.find(u8, cfg.problem.?, "requests isn't true or false") != null);

    // Every other fail-closed config has requests off too.
    try tmp.put("config.json", "{not json");
    cfg = config.load(a, io, tmp.root);
    try testing.expect(cfg.fail_closed and !cfg.requests);
    try tmp.put("config.json", "{\"approvals\":{\"poll_s\":\"x\"}}");
    cfg = config.load(a, io, tmp.root);
    try testing.expect(cfg.fail_closed and !cfg.requests);
    try tmp.put("config.json", "[1]");
    cfg = config.load(a, io, tmp.root);
    try testing.expect(cfg.fail_closed and !cfg.requests);
}

test "setRequests writes approvals.requests and keeps every other key" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = try Tmp.init();
    defer tmp.deinit();

    try config.setRequests(a, io, tmp.root, false);
    try tmp.put(config.marker_name, "on\n");
    try testing.expect(!config.load(a, io, tmp.root).requests);

    try tmp.put("config.json", "{\"api_billing\":{\"enabled\":true},\"approvals\":{\"poll_s\":30,\"deny_tools\":[\"x\"]}}");
    try config.setRequests(a, io, tmp.root, false);
    const cfg = config.load(a, io, tmp.root);
    try testing.expect(!cfg.requests and !cfg.fail_closed);
    try testing.expectEqual(@as(u32, 30), cfg.poll_s);
    try testing.expectEqualStrings("x", cfg.deny_tools[0]);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(a, &.{ tmp.root, "config.json" }), a, .limited(1 << 20));
    try testing.expect(std.mem.find(u8, bytes, "api_billing") != null);

    try config.setRequests(a, io, tmp.root, true);
    try testing.expect(config.load(a, io, tmp.root).requests);

    // A config.json that isn't an object is left as it is.
    try tmp.put("config.json", "[1]");
    try testing.expectError(error.BadConfig, config.setRequests(a, io, tmp.root, false));
}
