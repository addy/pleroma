//! The preflight against a real Hub and a tmpDir of fake home files.

const std = @import("std");
const testing = std.testing;
const platform = @import("../platform.zig");
const config = @import("../config.zig");
const core = @import("../core/core.zig");
const routing = @import("../core/routing.zig");
const kit = @import("../server/testkit.zig");
const pre = @import("preflight.zig");
const brief = @import("brief.zig");
const FakeGit = @import("git_test.zig").FakeGit;
const model = @import("../core/model.zig");
const state_mod = @import("../core/state.zig");
const ap = @import("../approvals/config.zig");
const gh = @import("../approvals/gh.zig");
const run = @import("../rex/run.zig");
const builtin = @import("builtin");

const gpa = testing.allocator;
const io = testing.io;
const sabaoth: routing.Caller = .{ .agent = "sabaoth" };
const git_exe = "C:\\fake\\git.exe";

const Rig = struct {
    srv: kit.TestServer = undefined,
    tmp: testing.TmpDir = undefined,
    arena_state: std.heap.ArenaAllocator = undefined,
    root: []const u8 = "",
    pf: pre.Preflight = undefined,
    /// The git runner behind pf.git: a test sets its calls (none by default) and ends with git.finish().
    git: FakeGit = .{ .calls = &.{} },

    fn init(r: *Rig) !void {
        return r.initWith(false);
    }

    /// With a billing Module over the data folder (off until config.json turns it on), wired
    /// into the preflight.
    fn initBilling(r: *Rig) !void {
        return r.initWith(true);
    }

    fn initWith(r: *Rig, billing: bool) !void {
        r.* = .{};
        r.arena_state = .init(gpa);
        errdefer r.arena_state.deinit();
        r.tmp = testing.tmpDir(.{});
        errdefer r.tmp.cleanup();
        const real = try r.tmp.dir.realPathFileAlloc(io, ".", r.a());
        r.root = real;
        for ([_][]const u8{ "sub", "inside", "outside", "home/.claude/projects/proj", "home/.claude/skills/i-have-adhd", "data/shared" }) |d| try r.tmp.dir.createDirPath(io, d);
        try r.tmp.dir.writeFile(io, .{ .sub_path = "home/.claude/skills/i-have-adhd/SKILL.md", .data = "# skill" });
        const homes: pre.Homes = .{
            .claude_json = try r.path("home/.claude.json"),
            .claude_projects = try r.path("home/.claude/projects"),
            .claude_skills = try r.path("home/.claude/skills"),
            .aeon_homes = try r.path("home/projects/pleroma-aeons"),
        };
        r.pf = pre.Preflight.init(gpa, homes, try r.path("data"), .{});
        r.pf.git = .{ .runner = r.git.runner(), .exe = git_exe };
        if (billing) {
            try r.srv.startOpts(.{ .billing_data = try r.path("data") });
            r.pf.billing = &r.srv.billing_module;
        } else try r.srv.start();
        // Sabaoth works in the tmp root.
        try r.srv.ok(.user, .{ .summon = .{ .name = "Sabaoth", .goal = "g", .cwd = r.root } });
        try r.srv.ok(sabaoth, .{ .spawn = .{ .slug = "fix-auth", .agent = .claude } });
    }

    fn deinit(r: *Rig) void {
        r.pf.deinit();
        r.srv.stop();
        r.tmp.cleanup();
        r.arena_state.deinit();
    }

    fn a(r: *Rig) std.mem.Allocator {
        return r.arena_state.allocator();
    }

    fn path(r: *Rig, rel: []const u8) ![]const u8 {
        const norm = try r.a().dupe(u8, rel);
        std.mem.replaceScalar(u8, norm, '\\', std.fs.path.sep);
        return std.fs.path.join(r.a(), &.{ r.root, norm });
    }

    fn quoted(r: *Rig, s: []const u8) ![]const u8 {
        return std.json.Stringify.valueAlloc(r.a(), s, .{});
    }

    /// ~/.claude.json trusting exactly dir.
    fn trustClaude(r: *Rig, dir: []const u8) !void {
        const text = try std.fmt.allocPrint(r.a(), "{{\"projects\":{{{s}:{{\"hasTrustDialogAccepted\":true}}}}}}", .{try r.quoted(dir)});
        try r.tmp.dir.writeFile(io, .{ .sub_path = "home/.claude.json", .data = text });
    }

    fn check(r: *Rig, caller: routing.Caller, cmd: *core.Command) !?routing.Refusal {
        return r.pf.check(r.a(), &r.srv.hub, caller, cmd);
    }

    fn message(r: *Rig, caller: routing.Caller, cmd: *core.Command) ![]const u8 {
        const ref = (try r.check(caller, cmd)) orelse return error.NotRefused;
        return ref.message;
    }

    /// config.json with the module on and this budget, then a reload.
    fn billingOn(r: *Rig, budget_usd: u32) !void {
        const text = try std.fmt.allocPrint(r.a(), "{{\"api_billing\":{{\"enabled\":true,\"budget_usd\":{d}}}}}", .{budget_usd});
        try r.tmp.dir.writeFile(io, .{ .sub_path = "data/config.json", .data = text });
        try r.srv.billing_module.reload(r.a(), kit.t0);
        try testing.expect(r.srv.billing_module.enabled());
    }

    fn writeKey(r: *Rig, bytes: []const u8) !void {
        try r.tmp.dir.writeFile(io, .{ .sub_path = "data/anthropic-api.key", .data = bytes });
    }

    fn noKeyText(r: *Rig) ![]const u8 {
        const key_path = try std.fs.path.join(r.a(), &.{ try r.path("data"), "anthropic-api.key" });
        return std.fmt.allocPrint(r.a(), "no API key; the user can put one in {s}", .{key_path});
    }

    fn sessionOf(r: *Rig, id: []const u8) []const u8 {
        r.srv.hub.drain();
        return r.srv.st.get(id).?.session_id.?;
    }
};

test "summon checks the folder and Claude's trust" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    var rel: core.Command = .{ .summon = .{ .goal = "g", .cwd = "sub" } };
    try testing.expectEqual(routing.Code.bad_input, (try r.check(.user, &rel)).?.code);
    try testing.expectEqualStrings("cwd: give an absolute path.", (try r.check(.user, &rel)).?.message);

    const missing = try r.path("nope");
    var m: core.Command = .{ .summon = .{ .goal = "g", .cwd = missing } };
    try testing.expectEqualStrings(try std.fmt.allocPrint(r.a(), "cwd: {s} isn't a folder.", .{missing}), try r.message(.user, &m));

    const sub = try r.path("sub");
    var untrusted: core.Command = .{ .summon = .{ .goal = "g", .cwd = sub } };
    const msg = try r.message(.user, &untrusted);
    try testing.expectEqualStrings(try std.fmt.allocPrint(r.a(), "Claude Code hasn't trusted {s} yet. Open Claude Code there once and accept the trust prompt, then summon again.", .{sub}), msg);

    try r.trustClaude(r.root);
    var ok: core.Command = .{ .summon = .{ .goal = "g", .cwd = try std.fmt.allocPrint(r.a(), "{s}{c}sub{c}", .{ r.root, std.fs.path.sep, std.fs.path.sep }) } };
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(.user, &ok));
    try testing.expectEqualStrings(sub, ok.summon.cwd);
}

test "summon allows missing skill by default, and checks it only when archon_skill is configured" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.trustClaude(r.root);
    try r.tmp.dir.deleteFile(io, "home/.claude/skills/i-have-adhd/SKILL.md");
    const sub = try r.path("sub");
    var c: core.Command = .{ .summon = .{ .goal = "g", .cwd = sub } };
    // Default off: succeeds without any skill installed.
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(.user, &c));

    // When archon_skill is configured, preflight checks it.
    r.pf.archon_skill_override = "i-have-adhd";
    const skills = try r.path("home/.claude/skills");
    try testing.expectEqualStrings(
        try std.fmt.allocPrint(r.a(), "The i-have-adhd skill isn't installed in {s}. Archons start with /i-have-adhd: install it (or unset PLEROMA_ARCHON_SKILL / archon_skill), then summon again.", .{skills}),
        try r.message(.user, &c),
    );
    try testing.expectEqual(routing.Code.bad_state, (try r.check(.user, &c)).?.code);
    // The fake Archon of PLEROMA_ARCHON_ARGV skips the skill check.
    r.pf.skip_skill = true;
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(.user, &c));
    r.pf.skip_skill = false;
    try r.tmp.dir.writeFile(io, .{ .sub_path = "home/.claude/skills/i-have-adhd/SKILL.md", .data = "# skill" });
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(.user, &c));
}

test "custom harness summon and spawn check config.json and executable availability" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try r.tmp.dir.createDirPath(io, "bin");
    try env.put("PATH", try r.path("bin"));
    r.pf.env = &env;

    const sub = try r.path("sub");
    var c: core.Command = .{ .summon = .{ .goal = "g", .cwd = sub, .agent = .custom, .harness = "copilot" } };
    try testing.expectEqualStrings("Harness 'copilot' isn't configured. Run: pleroma harness add copilot", try r.message(.user, &c));

    // Add copilot preset to <data>/config.json
    var cfg: config.Config = .{};
    try config.addPresetOrCustom(r.a(), &cfg, .{ .name = "copilot" });
    try config.save(r.a(), io, try r.path("data"), cfg);
    try testing.expect(std.mem.find(u8, try r.message(.user, &c), "was not found on PATH") != null);

    // Place fake copilot executable on PATH
    const bin_leaf = if (platform.is_windows) "bin/copilot.exe" else "bin/copilot";
    try r.tmp.dir.writeFile(io, .{ .sub_path = bin_leaf, .data = "fake" });
    if (!platform.is_windows) {
        const pz = try r.a().dupeSentinel(u8, try r.path(bin_leaf), 0);
        _ = std.c.chmod(pz.ptr, 0o755);
    }
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(.user, &c));
    var sp: core.Command = .{ .spawn = .{ .slug = "bot", .agent = .custom, .harness = "copilot", .cwd = "sub" } };
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &sp));
}

test ".. can't climb out of a trusted folder" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.trustClaude(try r.path("inside"));
    const outside = try r.path("outside");
    var c: core.Command = .{ .summon = .{ .goal = "g", .cwd = try std.fmt.allocPrint(r.a(), "{s}{c}inside{c}..{c}outside", .{ r.root, std.fs.path.sep, std.fs.path.sep, std.fs.path.sep }) } };
    const msg = try r.message(.user, &c);
    try testing.expectEqualStrings(try std.fmt.allocPrint(r.a(), "Claude Code hasn't trusted {s} yet. Open Claude Code there once and accept the trust prompt, then summon again.", .{outside}), msg);
}

test "a file error is a refusal" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.trustClaude(r.root);
    const dir = try r.path("sub");
    var c: core.Command = .{ .spawn = .{ .slug = "x", .agent = .claude, .brief_file = "sub" } };
    const msg = try r.message(sabaoth, &c);
    try testing.expectEqualStrings(try std.fmt.allocPrint(r.a(), "brief_file: can't read {s}.", .{dir}), msg);
}

test "spawn resolves and checks" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.trustClaude(r.root);
    try r.tmp.dir.writeFile(io, .{ .sub_path = "b.md", .data = "do it" });
    var c: core.Command = .{ .spawn = .{ .slug = "x", .agent = .claude, .cwd = "sub", .brief_file = "b.md" } };
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &c));
    try testing.expectEqualStrings(try r.path("sub"), c.spawn.cwd.?);
    try testing.expectEqualStrings(try r.path("b.md"), c.spawn.brief_file.?);

    // With no cwd the Archon's own folder is used.
    var d: core.Command = .{ .spawn = .{ .slug = "y", .agent = .claude } };
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &d));
    try testing.expectEqualStrings(r.root, d.spawn.cwd.?);

    var gone: core.Command = .{ .spawn = .{ .slug = "x", .agent = .claude, .brief_file = "nope.md" } };
    try testing.expectEqualStrings(try std.fmt.allocPrint(r.a(), "brief_file: can't read {s}.", .{try r.path("nope.md")}), try r.message(sabaoth, &gone));

    const big = try r.a().alloc(u8, brief.max_source_bytes + 1);
    @memset(big, 'x');
    try r.tmp.dir.writeFile(io, .{ .sub_path = "big.md", .data = big });
    var large: core.Command = .{ .spawn = .{ .slug = "x", .agent = .claude, .brief_file = "big.md" } };
    try testing.expectEqualStrings(try std.fmt.allocPrint(r.a(), "brief_file: {s} is larger than 64 KiB.", .{try r.path("big.md")}), try r.message(sabaoth, &large));

    // A Claude spawn into an untrusted folder, and a non-Archon caller left to core.
    try r.trustClaude(try r.path("inside"));
    var untrusted: core.Command = .{ .spawn = .{ .slug = "x", .agent = .claude, .cwd = "sub" } };
    try testing.expect(std.mem.startsWith(u8, try r.message(sabaoth, &untrusted), "Claude Code hasn't trusted "));
    var by_user: core.Command = .{ .spawn = .{ .slug = "x", .agent = .claude, .cwd = "sub" } };
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(.user, &by_user));
}

test "a brief can't come from the data folder, except its shared folder" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.trustClaude(r.root);
    try r.tmp.dir.writeFile(io, .{ .sub_path = "data/server.json", .data = "{}" });
    try r.tmp.dir.writeFile(io, .{ .sub_path = "data/shared/x.md", .data = "do it" });
    try r.tmp.dir.writeFile(io, .{ .sub_path = "b.md", .data = "do it" });
    var token: core.Command = .{ .spawn = .{ .slug = "x", .agent = .claude, .brief_file = "data/server.json" } };
    const ref = (try r.check(sabaoth, &token)) orelse return error.NotRefused;
    try testing.expectEqual(routing.Code.bad_input, ref.code);
    try testing.expectEqualStrings(try std.fmt.allocPrint(r.a(), "brief_file: {s} is in Pleroma's data folder.", .{try std.fs.path.join(r.a(), &.{ r.root, "data", "server.json" })}), ref.message);
    var upper: core.Command = .{ .spawn = .{ .slug = "x", .agent = .claude, .brief_file = "DATA/Server.json" } };
    try testing.expect(std.mem.endsWith(u8, try r.message(sabaoth, &upper), "is in Pleroma's data folder."));

    var shared: core.Command = .{ .spawn = .{ .slug = "x", .agent = .claude, .brief_file = "data/shared/x.md" } };
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &shared));
    var outside: core.Command = .{ .spawn = .{ .slug = "x", .agent = .claude, .brief_file = "b.md" } };
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &outside));
}

test "a brief reached through a junction into the data folder is refused" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.trustClaude(r.root);
    try r.tmp.dir.writeFile(io, .{ .sub_path = "data/server.json", .data = "{}" });
    const link = try r.path("link");
    const made = std.process.run(gpa, io, .{ .argv = &.{ "cmd", "/c", "mklink", "/J", link, try r.path("data") } }) catch return error.SkipZigTest;
    defer gpa.free(made.stdout);
    defer gpa.free(made.stderr);
    if (made.term != .exited or made.term.exited != 0) return error.SkipZigTest;
    var c: core.Command = .{ .spawn = .{ .slug = "x", .agent = .claude, .brief_file = "link\\server.json" } };
    try testing.expectEqualStrings(try std.fmt.allocPrint(r.a(), "brief_file: {s} is in Pleroma's data folder.", .{try r.path("link\\server.json")}), try r.message(sabaoth, &c));
}

fn writeTranscript(r: *Rig, session: []const u8) !void {
    const sub = try std.fmt.allocPrint(r.a(), "home/.claude/projects/proj/{s}.jsonl", .{session});
    try r.tmp.dir.writeFile(io, .{ .sub_path = sub, .data = "{}\n" });
}

test "resume goes fresh without a transcript" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const session = r.sessionOf("sabaoth/fix-auth");
    var c: core.Command = .{ .@"resume" = .{ .familiar = "fix-auth" } };
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &c));
    try testing.expect(c.@"resume".fresh);

    try writeTranscript(&r, session);
    var d: core.Command = .{ .@"resume" = .{ .familiar = "fix-auth" } };
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &d));
    try testing.expect(!d.@"resume".fresh);
}

test "wake goes fresh without a transcript" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.srv.ok(.user, .{ .sleep = .{ .archon = "sabaoth" } });
    const session = r.sessionOf("sabaoth");
    var c: core.Command = .{ .wake = .{ .archon = "Sabaoth" } };
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(.user, &c));
    try testing.expect(c.wake.fresh);
    try writeTranscript(&r, session);
    var d: core.Command = .{ .wake = .{ .archon = "Sabaoth" } };
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(.user, &d));
    try testing.expect(!d.wake.fresh);
}

test "system and unknown pass" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    var s: core.Command = .{ .summon = .{ .goal = "g", .cwd = "relative" } };
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(.system, &s));
    try testing.expectEqualStrings("relative", s.summon.cwd);
    var u: core.Command = .{ .@"resume" = .{ .familiar = "nobody" } };
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &u));
    try testing.expect(!u.@"resume".fresh);
    var w: core.Command = .{ .wake = .{ .archon = "nobody" } };
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(.user, &w));
    try testing.expect(!w.wake.fresh);
}

const off_text = "API billing is off on this machine. The user can turn it on with pleroma api-billing on.";

fn apiSpawn(agent: @FieldType(@FieldType(core.Command, "spawn"), "agent")) core.Command {
    return .{ .spawn = .{ .slug = "paid", .agent = agent, .billing = .api } };
}

fn expectOff(r: *Rig, cmd: *core.Command) !void {
    const ref = (try r.check(sabaoth, cmd)) orelse return error.NotRefused;
    try testing.expectEqual(routing.Code.bad_state, ref.code);
    try testing.expectEqualStrings(off_text, ref.message);
}

test "an API spawn is refused with the module off, and goes on the subscription without a key or a budget" {
    var r: Rig = undefined;
    try r.initBilling();
    defer r.deinit();
    try r.trustClaude(r.root);
    const no_key = try r.noKeyText();

    // Off: not wired, and wired but off.
    const wired = r.pf.billing;
    r.pf.billing = null;
    var unwired = apiSpawn(.claude);
    try expectOff(&r, &unwired);
    r.pf.billing = wired;
    var off = apiSpawn(.claude);
    try expectOff(&r, &off);
    // A subscription spawn is untouched with the module off, and a client's api_unavailable is dropped.
    var sub_off: core.Command = .{ .spawn = .{ .slug = "x", .agent = .claude, .api_unavailable = "forged" } };
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &sub_off));
    try testing.expectEqual(model.Billing.subscription, sub_off.spawn.billing);
    try testing.expectEqual(@as(?[]const u8, null), sub_off.spawn.api_unavailable);

    try r.billingOn(100);
    // On, with no key file: accepted, on the subscription with the reason.
    var none = apiSpawn(.claude);
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &none));
    try testing.expectEqualStrings(no_key, none.spawn.api_unavailable.?);
    try testing.expectEqual(model.Billing.api, none.spawn.billing);
    // Core takes the reason: the Familiar is spawned on the subscription.
    try r.srv.ok(sabaoth, none);
    r.srv.hub.drain();
    try testing.expectEqual(model.Billing.subscription, r.srv.st.get("sabaoth/paid").?.billing);

    // A canary key: on the API. A client's api_unavailable is dropped.
    try r.writeKey("sk-ant-api03-canary-preflight-0000\r\n");
    var keyed: core.Command = .{ .spawn = .{ .slug = "paid", .agent = .claude, .billing = .api, .api_unavailable = "forged" } };
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &keyed));
    try testing.expectEqual(@as(?[]const u8, null), keyed.spawn.api_unavailable);

    // A key file of only a line break holds no key.
    try r.writeKey("\r\n");
    var blank = apiSpawn(.claude);
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &blank));
    try testing.expectEqualStrings(no_key, blank.spawn.api_unavailable.?);

    // A budget of 0 is used up from the start (t0 is in November).
    try r.writeKey("sk-ant-api03-canary-preflight-0000");
    try r.billingOn(0);
    var spent = apiSpawn(.claude);
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &spent));
    try testing.expectEqualStrings("the API budget for November is used up ($0.00 of $0)", spent.spawn.api_unavailable.?);

    // A subscription spawn is untouched with the module on.
    var sub_on: core.Command = .{ .spawn = .{ .slug = "x", .agent = .claude } };
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &sub_on));
    try testing.expectEqual(model.Billing.subscription, sub_on.spawn.billing);
    try testing.expectEqual(@as(?[]const u8, null), sub_on.spawn.api_unavailable);
}

test "a resume of an API Familiar checks the key, fresh or not" {
    var r: Rig = undefined;
    try r.initBilling();
    defer r.deinit();
    // The module stays off: a reload to off would move the API Familiar to the subscription.
    try r.srv.ok(sabaoth, .{ .spawn = .{ .slug = "paid", .agent = .claude, .billing = .api } });
    r.srv.hub.drain();
    try testing.expectEqual(model.Billing.api, r.srv.st.get("sabaoth/paid").?.billing);
    const no_key = try r.noKeyText();

    var c: core.Command = .{ .@"resume" = .{ .familiar = "paid" } };
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &c));
    try testing.expectEqualStrings(no_key, c.@"resume".api_unavailable.?);
    // The transcript check still runs after it.
    try testing.expect(c.@"resume".fresh);
    var f: core.Command = .{ .@"resume" = .{ .familiar = "paid", .fresh = true } };
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &f));
    try testing.expectEqualStrings(no_key, f.@"resume".api_unavailable.?);

    // A subscription Familiar's resume is untouched, and a client's api_unavailable is dropped.
    var s: core.Command = .{ .@"resume" = .{ .familiar = "fix-auth", .api_unavailable = "forged" } };
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &s));
    try testing.expectEqual(@as(?[]const u8, null), s.@"resume".api_unavailable);

    // With a key, the API Familiar resumes on the API.
    try r.writeKey("sk-ant-api03-canary-preflight-0000");
    var k: core.Command = .{ .@"resume" = .{ .familiar = "paid", .fresh = true } };
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &k));
    try testing.expectEqual(@as(?[]const u8, null), k.@"resume".api_unavailable);
    try r.tmp.dir.deleteFile(io, "data/anthropic-api.key");

    // The move by hand passes with the module off, wired or not, and needs no key.
    var by_hand: core.Command = .{ .@"resume" = .{ .familiar = "paid", .billing = .subscription } };
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &by_hand));
    try testing.expectEqual(@as(?[]const u8, null), by_hand.@"resume".api_unavailable);
    r.pf.billing = null;
    var unwired: core.Command = .{ .@"resume" = .{ .familiar = "paid", .billing = .subscription } };
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &unwired));
    try testing.expectEqual(@as(?[]const u8, null), unwired.@"resume".api_unavailable);
}

test "homesFromEnv builds the four paths" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    if (platform.is_windows) {
        try env.put("USERPROFILE", "C:\\Users\\alice");
        const h = try pre.homesFromEnv(arena_state.allocator(), &env);
        try testing.expectEqualStrings("C:\\Users\\alice\\.claude.json", h.claude_json);
        try testing.expectEqualStrings("C:\\Users\\alice\\.claude\\projects", h.claude_projects);
        try testing.expectEqualStrings("C:\\Users\\alice\\.claude\\skills", h.claude_skills);
        try testing.expectEqualStrings("C:\\Users\\alice\\projects\\pleroma-aeons", h.aeon_homes);
    } else {
        try env.put("HOME", "/Users/alice");
        const h = try pre.homesFromEnv(arena_state.allocator(), &env);
        try testing.expectEqualStrings("/Users/alice/.claude.json", h.claude_json);
        try testing.expectEqualStrings("/Users/alice/.claude/projects", h.claude_projects);
        try testing.expectEqualStrings("/Users/alice/.claude/skills", h.claude_skills);
        try testing.expectEqualStrings("/Users/alice/projects/pleroma-aeons", h.aeon_homes);
    }
}

/// The one rev-parse call a review spawn makes in cwd.
fn headCall(r: *Rig, reply: FakeGit.Reply) !FakeGit.Call {
    const argv = try r.a().dupe([]const u8, &.{ git_exe, "-C", r.root, "rev-parse", "--verify", "--quiet", "HEAD" });
    return .{ .argv = argv, .reply = reply };
}

test "a review spawn gets the folder's HEAD as its base" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.trustClaude(r.root);
    r.git.calls = &.{try headCall(&r, FakeGit.ok(0, "0123abcd\n", ""))};
    // A caller's own base is replaced by the folder's HEAD, trimmed.
    var c: core.Command = .{ .spawn = .{ .slug = "x", .agent = .claude, .review = true, .base = "zzz" } };
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &c));
    try testing.expectEqualStrings("0123abcd", c.spawn.base.?);
    try testing.expectEqualStrings(r.root, c.spawn.cwd.?);
    try r.git.finish();
}

test "a spawn without review has no base" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.trustClaude(r.root);
    var c: core.Command = .{ .spawn = .{ .slug = "x", .agent = .claude, .base = "zzz" } };
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &c));
    try testing.expectEqual(@as(?[]const u8, null), c.spawn.base);
    // Not the user's either: a client never sets it.
    var by_user: core.Command = .{ .spawn = .{ .slug = "x", .agent = .claude, .base = "zzz" } };
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(.user, &by_user));
    try testing.expectEqual(@as(?[]const u8, null), by_user.spawn.base);
    try r.git.finish();
}

test "review is refused outside a git work tree, or without git" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.trustClaude(r.root);

    r.git.calls = &.{try headCall(&r, FakeGit.ok(128, "", "fatal: not a git repository\n"))};
    var outside: core.Command = .{ .spawn = .{ .slug = "x", .agent = .claude, .review = true } };
    const ref = (try r.check(sabaoth, &outside)).?;
    try testing.expectEqual(routing.Code.bad_input, ref.code);
    try testing.expectEqualStrings(try std.fmt.allocPrint(r.a(), "review needs a git work tree with a commit, and {s} isn't one (git rev-parse: fatal: not a git repository). Give the Familiar a git worktree as its cwd.", .{r.root}), ref.message);
    try testing.expectEqual(@as(?[]const u8, null), outside.spawn.base);
    try r.git.finish();

    r.pf.git = null;
    var none: core.Command = .{ .spawn = .{ .slug = "x", .agent = .claude, .review = true } };
    const ref2 = (try r.check(sabaoth, &none)).?;
    try testing.expectEqual(routing.Code.bad_state, ref2.code);
    try testing.expectEqualStrings("review needs git, and serve has none: set PLEROMA_GIT to git.exe's path.", ref2.message);
}

test "a git that can't run is a bad_state refusal" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.trustClaude(r.root);
    r.git.calls = &.{try headCall(&r, .{ .err = error.FileNotFound })};
    var c: core.Command = .{ .spawn = .{ .slug = "x", .agent = .claude, .review = true } };
    const ref = (try r.check(sabaoth, &c)).?;
    try testing.expectEqual(routing.Code.bad_state, ref.code);
    try testing.expectEqualStrings("review needs git: git rev-parse: FileNotFound; set PLEROMA_GIT to git.exe's path.", ref.message);
    try r.git.finish();
}

test "a git that times out is refused with no PLEROMA_GIT hint" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.trustClaude(r.root);
    r.git.calls = &.{try headCall(&r, .{ .err = error.Timeout })};
    var c: core.Command = .{ .spawn = .{ .slug = "x", .agent = .claude, .review = true } };
    const ref = (try r.check(sabaoth, &c)).?;
    try testing.expectEqual(routing.Code.bad_state, ref.code);
    try testing.expectEqualStrings("review needs git: git rev-parse: Timeout.", ref.message);
    try r.git.finish();
}

test "a review spawn is refused for trust or billing before git is asked" {
    var r: Rig = undefined;
    try r.initBilling();
    defer r.deinit();
    // Claude hasn't trusted the folder: the trust refusal, and no git call.
    var untrusted: core.Command = .{ .spawn = .{ .slug = "x", .agent = .claude, .review = true } };
    try testing.expect(std.mem.startsWith(u8, try r.message(sabaoth, &untrusted), "Claude Code hasn't trusted "));
    // An API review spawn with the module off: the billing refusal, trusted or not.
    try r.trustClaude(r.root);
    var api: core.Command = .{ .spawn = .{ .slug = "x", .agent = .claude, .review = true, .billing = .api } };
    try expectOff(&r, &api);
    try r.git.finish();
}

test "ensureAeonHome makes the home and checks trust" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const home = try r.path("home\\projects\\pleroma-aeons\\horos");

    // Untrusted: the real path, and the folder stays.
    switch (try r.pf.ensureAeonHome(r.a(), "horos")) {
        .untrusted => |p| try testing.expectEqualStrings(home, p),
        else => return error.WrongVariant,
    }
    try r.tmp.dir.access(io, "home/projects/pleroma-aeons/horos", .{});

    // Trusted through an ancestor: .ok with that path, and no git repo is made. Again is the same.
    try r.trustClaude(try r.path("home\\projects"));
    for (0..2) |_| switch (try r.pf.ensureAeonHome(r.a(), "horos")) {
        .ok => |p| try testing.expectEqualStrings(home, p),
        else => return error.WrongVariant,
    };
    try testing.expectError(error.FileNotFound, r.tmp.dir.access(io, "home/projects/pleroma-aeons/horos/.git", .{}));

    // A deleted home is made again.
    try r.tmp.dir.deleteTree(io, "home/projects/pleroma-aeons/horos");
    switch (try r.pf.ensureAeonHome(r.a(), "horos")) {
        .ok => |p| try testing.expectEqualStrings(home, p),
        else => return error.WrongVariant,
    }
    try r.tmp.dir.access(io, "home/projects/pleroma-aeons/horos", .{});

    // A file where the home should be: failed, with today's text.
    try r.tmp.dir.deleteTree(io, "home/projects/pleroma-aeons/horos");
    try r.tmp.dir.writeFile(io, .{ .sub_path = "home/projects/pleroma-aeons/horos", .data = "x" });
    switch (try r.pf.ensureAeonHome(r.a(), "horos")) {
        .failed => |m| try testing.expect(std.mem.startsWith(u8, m, "Can't make ") or std.mem.endsWith(u8, m, " isn't a folder.")),
        else => return error.WrongVariant,
    }
}

test "wake horos makes his home and checks Claude's trust" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const home = try r.path("home\\projects\\pleroma-aeons\\horos");

    // Left alone: not the user, or not an Aeon.
    var by_agent: core.Command = .{ .wake_aeon = .{ .aeon = "horos" } };
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &by_agent));
    try testing.expectEqual(@as(?[]const u8, null), by_agent.wake_aeon.cwd);
    var zeus: core.Command = .{ .wake_aeon = .{ .aeon = "zeus" } };
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(.user, &zeus));
    try testing.expectEqual(@as(?[]const u8, null), zeus.wake_aeon.cwd);
    try testing.expectError(error.FileNotFound, r.tmp.dir.access(io, "home/projects/pleroma-aeons", .{}));

    // Untrusted: the refusal, and the folder stays so the user can open Claude there.
    var untrusted: core.Command = .{ .wake_aeon = .{ .aeon = "Horos" } };
    const ref = (try r.check(.user, &untrusted)).?;
    try testing.expectEqual(routing.Code.bad_state, ref.code);
    try testing.expectEqualStrings(try std.fmt.allocPrint(r.a(), "Claude Code hasn't trusted {s} yet. Open Claude Code there once and accept the trust prompt, then run pleroma wake horos again.", .{home}), ref.message);
    try r.tmp.dir.access(io, "home/projects/pleroma-aeons/horos", .{});

    // Trusted through an ancestor: the real path goes into the command, and no git repo is made.
    try r.trustClaude(try r.path("home\\projects"));
    var ok: core.Command = .{ .wake_aeon = .{ .aeon = "horos" } };
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(.user, &ok));
    try testing.expectEqualStrings(home, ok.wake_aeon.cwd.?);
    try testing.expectError(error.FileNotFound, r.tmp.dir.access(io, "home/projects/pleroma-aeons/horos/.git", .{}));

    // He exists: the cwd is cleared, core takes his own.
    try r.srv.horos();
    var exists: core.Command = .{ .wake_aeon = .{ .aeon = "horos", .cwd = "C:\\x" } };
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(.user, &exists));
    try testing.expectEqual(@as(?[]const u8, null), exists.wake_aeon.cwd);
}

// ---- the fingerprints a verdict and a resubmit carry ----------------------------------

const horos_home = "C:\\Users\\u\\projects\\pleroma-aeons\\horos";
const as_horos: routing.Caller = .{ .agent = "horos" };
const rev_id = "sabaoth/rev";

fn call(r: *Rig, argv: []const []const u8, reply: FakeGit.Reply) !FakeGit.Call {
    return .{ .argv = try r.a().dupe([]const u8, argv), .reply = reply };
}

/// The five calls Git.fingerprint makes on cwd, in order, with no untracked file (so the top is never opened).
fn fpCalls(r: *Rig, cwd: []const u8) ![]const FakeGit.Call {
    const out = try r.a().alloc(FakeGit.Call, 5);
    out[0] = try call(r, &.{ git_exe, "-C", cwd, "rev-parse", "--verify", "--quiet", "HEAD" }, FakeGit.ok(0, "abc123\n", ""));
    out[1] = try call(r, &.{ git_exe, "--no-optional-locks", "-C", cwd, "status", "--porcelain=v1", "-uall", "-z", "--", "." }, FakeGit.ok(0, " M a.txt\x00", ""));
    out[2] = try call(r, &.{ git_exe, "--no-optional-locks", "-C", cwd, "-c", "core.quotepath=off", "diff", "--binary", "--no-textconv", "--no-ext-diff", "--no-color", "HEAD", "--", "." }, FakeGit.ok(0, "the patch", ""));
    out[3] = try call(r, &.{ git_exe, "--no-optional-locks", "-C", cwd, "ls-files", "--others", "--exclude-standard", "--full-name", "-z" }, FakeGit.ok(0, "", ""));
    out[4] = try call(r, &.{ git_exe, "-C", cwd, "rev-parse", "--show-toplevel" }, FakeGit.ok(0, try std.fmt.allocPrint(r.a(), "{s}\n", .{cwd}), ""));
    return out;
}

/// What Git.fingerprint says about the fake's fpCalls on cwd: a second FakeGit with the same replies.
fn expectedFingerprint(r: *Rig, cwd: []const u8) ![]const u8 {
    var again: FakeGit = .{ .calls = try fpCalls(r, cwd) };
    const g: @import("git.zig").Git = .{ .runner = again.runner(), .exe = git_exe };
    var why: []const u8 = "";
    const fp = try g.fingerprint(r.a(), cwd, &why);
    try again.finish();
    return fp;
}

/// Sabaoth's review Familiar sabaoth/rev (cwd <tmp>\sub), submitted, packed at "f1" and under Horos's
/// review in round 1, his tab bound. srv.ok skips preflight, so the cwd and base are given here.
fn underReview(r: *Rig) !void {
    try r.srv.ok(sabaoth, .{ .spawn = .{ .slug = "rev", .agent = .claude, .cwd = try r.path("sub"), .review = true, .base = "b0b0" } });
    try r.srv.ok(.system, .{ .program_status = .{ .agent = rev_id, .status = .{ .state = .working } } });
    try r.srv.ok(.{ .agent = rev_id }, .{ .done = .{ .summary = "s1" } });
    try r.srv.ok(.system, .{ .packet_written = .{ .agent = rev_id, .round = 1, .aeon_home = horos_home, .fingerprint = "f1" } });
    try r.srv.ok(.system, .{ .bind_rex = .{ .agent = "horos", .session_id = "s1", .window_id = "w1", .block_id = "b1" } });
}

/// underReview, then Horos's fix "rename x" at "f1": the Familiar is reworking with a fix_fingerprint.
fn fixed(r: *Rig) !void {
    try underReview(r);
    try r.srv.ok(as_horos, .{ .verdict = .{ .verdict = .fix, .notes = "rename x", .fingerprint = "f1" } });
    r.srv.hub.drain();
    try testing.expectEqualStrings("f1", r.srv.st.get(rev_id).?.gate.?.fix_fingerprint.?);
}

test "Horos's verdict carries a fresh fingerprint" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try underReview(&r);
    const sub = try r.path("sub");
    const want = try expectedFingerprint(&r, sub);
    try testing.expectEqual(@as(usize, 64), want.len);

    // The fake's fingerprint.
    r.git = .{ .calls = try fpCalls(&r, sub) };
    var pass: core.Command = .{ .verdict = .{ .verdict = .pass } };
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(as_horos, &pass));
    try testing.expectEqualStrings(want, pass.verdict.fingerprint.?);
    // Pinned to the review the fingerprint was taken for: the Familiar's id.
    try testing.expectEqualStrings(rev_id, pass.verdict.familiar orelse return error.TestUnexpectedResult);
    try r.git.finish();

    // A Familiar Horos names himself is his: core checks it.
    r.git = .{ .calls = try fpCalls(&r, sub) };
    var named: core.Command = .{ .verdict = .{ .verdict = .pass, .familiar = "rev" } };
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(as_horos, &named));
    try testing.expectEqualStrings("rev", named.verdict.familiar.?);
    try testing.expectEqualStrings(want, named.verdict.fingerprint.?);
    try r.git.finish();

    // A caller's own is replaced.
    r.git = .{ .calls = try fpCalls(&r, sub) };
    var sent: core.Command = .{ .verdict = .{ .verdict = .fix, .notes = "n", .fingerprint = "zzz" } };
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(as_horos, &sent));
    try testing.expectEqualStrings(want, sent.verdict.fingerprint.?);
    try r.git.finish();
}

test "a verdict from anyone but a reviewing Aeon carries no fingerprint" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try underReview(&r);
    // An Archon's verdict, a user's, and a Familiar's: null, and git is never asked.
    for ([_]routing.Caller{ sabaoth, .user, .{ .agent = rev_id } }) |who| {
        var c: core.Command = .{ .verdict = .{ .verdict = .pass, .familiar = "rev", .fingerprint = "zzz" } };
        try testing.expectEqual(@as(?routing.Refusal, null), try r.check(who, &c));
        try testing.expectEqual(@as(?[]const u8, null), c.verdict.fingerprint);
        try testing.expectEqualStrings("rev", c.verdict.familiar.?);
    }
    // An Archon's verdict naming no Familiar is left for core to refuse.
    var none: core.Command = .{ .verdict = .{ .verdict = .pass } };
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &none));
    try testing.expectEqual(@as(?[]const u8, null), none.verdict.familiar);
    try r.git.finish();
}

test "a resubmit after Horos's fix carries a fingerprint, and any other done doesn't" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try fixed(&r);
    const sub = try r.path("sub");
    const want = try expectedFingerprint(&r, sub);

    r.git = .{ .calls = try fpCalls(&r, sub) };
    var again: core.Command = .{ .done = .{ .summary = "x is right" } };
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(.{ .agent = rev_id }, &again));
    try testing.expectEqualStrings(want, again.done.fingerprint.?);
    try r.git.finish();

    // A caller's own is replaced.
    r.git = .{ .calls = try fpCalls(&r, sub) };
    var sent: core.Command = .{ .done = .{ .summary = "x is right", .fingerprint = "zzz" } };
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(.{ .agent = rev_id }, &sent));
    try testing.expectEqualStrings(want, sent.done.fingerprint.?);
    try r.git.finish();

    // Not the Familiar itself: nothing, and git is never asked.
    r.git = .{ .calls = &.{} };
    var other: core.Command = .{ .done = .{ .summary = "s", .fingerprint = "zzz" } };
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(.user, &other));
    try testing.expectEqual(@as(?[]const u8, null), other.done.fingerprint);
    try r.git.finish();
}

test "a done with no gate, or no fix to dispute, carries no fingerprint" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    // sabaoth/fix-auth has no gate.
    var plain: core.Command = .{ .done = .{ .summary = "s", .fingerprint = "zzz" } };
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(.{ .agent = "sabaoth/fix-auth" }, &plain));
    try testing.expectEqual(@as(?[]const u8, null), plain.done.fingerprint);
    // A review Familiar before any fix has none to dispute.
    try underReview(&r);
    var first: core.Command = .{ .done = .{ .summary = "s", .fingerprint = "zzz" } };
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(.{ .agent = rev_id }, &first));
    try testing.expectEqual(@as(?[]const u8, null), first.done.fingerprint);
    // A system caller's command passes untouched.
    var sys: core.Command = .{ .done = .{ .summary = "s", .fingerprint = "zzz" } };
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(.system, &sys));
    try testing.expectEqualStrings("zzz", sys.done.fingerprint.?);
    try r.git.finish();
}

/// Each way the fingerprint's first git call can fail.
const failing = [_]FakeGit.Reply{ FakeGit.ok(128, "", "fatal: not a git repository"), .{ .err = error.FileNotFound } };

test "git failing leaves a verdict's fingerprint null" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try underReview(&r);
    const head = [_][]const u8{ git_exe, "-C", try r.path("sub"), "rev-parse", "--verify", "--quiet", "HEAD" };
    for (failing) |reply| {
        r.git = .{ .calls = &.{try call(&r, &head, reply)} };
        var v: core.Command = .{ .verdict = .{ .verdict = .pass, .fingerprint = "zzz" } };
        try testing.expectEqual(@as(?routing.Refusal, null), try r.check(as_horos, &v));
        try testing.expectEqual(@as(?[]const u8, null), v.verdict.fingerprint);
        // Still pinned: a stale verdict with no fingerprint would set the next review aside.
        try testing.expectEqualStrings(rev_id, v.verdict.familiar orelse return error.TestUnexpectedResult);
        try r.git.finish();
    }
    // No git wired.
    r.pf.git = null;
    var v: core.Command = .{ .verdict = .{ .verdict = .pass, .fingerprint = "zzz" } };
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(as_horos, &v));
    try testing.expectEqual(@as(?[]const u8, null), v.verdict.fingerprint);
    try testing.expectEqualStrings(rev_id, v.verdict.familiar orelse return error.TestUnexpectedResult);
}

test "a verdict whose review moved while preflight fingerprinted is refused, and the next review's is taken" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try underReview(&r);
    // sabaoth/next (cwd <tmp>\inside) queued behind rev, packed at its folder's real fingerprint.
    const next_id = "sabaoth/next";
    const inside = try r.path("inside");
    try r.srv.ok(sabaoth, .{ .spawn = .{ .slug = "next", .agent = .claude, .cwd = inside, .review = true, .base = "b0b0" } });
    try r.srv.ok(.system, .{ .program_status = .{ .agent = next_id, .status = .{ .state = .working } } });
    try r.srv.ok(.{ .agent = next_id }, .{ .done = .{ .summary = "s1" } });
    try r.srv.ok(.system, .{ .packet_written = .{ .agent = next_id, .round = 1, .aeon_home = horos_home, .fingerprint = try expectedFingerprint(&r, inside) } });
    try testing.expectEqualStrings(rev_id, r.srv.st.get("horos").?.aeon.?.reviewing.?);
    try testing.expectEqual(state_mod.ReviewStep.queued, r.srv.st.get(next_id).?.gate.?.review_step);

    // Preflight fingerprints rev for Horos's pass...
    r.git = .{ .calls = try fpCalls(&r, try r.path("sub")) };
    var stale: core.Command = .{ .verdict = .{ .verdict = .pass } };
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(as_horos, &stale));
    try r.git.finish();
    // ...while Sabaoth pauses rev, and Horos is given next.
    try r.srv.ok(sabaoth, .{ .pause = .{ .familiar = "rev" } });
    try testing.expectEqualStrings(next_id, r.srv.st.get("horos").?.aeon.?.reviewing.?);
    try testing.expectEqual(state_mod.ReviewStep.reviewing, r.srv.st.get(next_id).?.gate.?.review_step);

    // The stale verdict reaches core as /v1/command submits it after preflight: refused, nothing written.
    const lines = r.srv.appender.lines.items.len;
    switch (try r.srv.hub.submit(r.a(), as_horos, stale)) {
        .accepted => return error.TestUnexpectedResult,
        .refused => |ref| {
            try testing.expectEqual(routing.Code.bad_input, ref.code);
            try testing.expectEqualStrings("You're reviewing next, not sabaoth/rev.", ref.message);
        },
    }
    r.srv.hub.drain();
    try testing.expectEqual(lines, r.srv.appender.lines.items.len);
    const g = r.srv.st.get(next_id).?.gate.?;
    try testing.expectEqual(state_mod.ReviewStep.reviewing, g.review_step);
    try testing.expectEqual(@as(?model.EscalationReason, null), g.escalated);
    try testing.expectEqual(model.AgentState.in_review, r.srv.st.get(next_id).?.state);
    try testing.expectEqualStrings(next_id, r.srv.st.get("horos").?.aeon.?.reviewing.?);

    // Horos's own verdict on next, through preflight again: next passes the tree check and is done.
    r.git = .{ .calls = try fpCalls(&r, inside) };
    var fresh: core.Command = .{ .verdict = .{ .verdict = .pass } };
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(as_horos, &fresh));
    try r.git.finish();
    try r.srv.ok(as_horos, fresh);
    const next = r.srv.st.get(next_id).?;
    try testing.expectEqual(model.AgentState.done, next.state);
    if (next.gate) |ng| try testing.expectEqual(@as(?model.EscalationReason, null), ng.escalated);
    try testing.expectEqual(@as(?[]const u8, null), r.srv.st.get("horos").?.aeon.?.reviewing);
}

test "git failing leaves a resubmit's fingerprint null" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try fixed(&r);
    const head = [_][]const u8{ git_exe, "-C", try r.path("sub"), "rev-parse", "--verify", "--quiet", "HEAD" };
    for (failing) |reply| {
        r.git = .{ .calls = &.{try call(&r, &head, reply)} };
        var dn: core.Command = .{ .done = .{ .summary = "s", .fingerprint = "zzz" } };
        try testing.expectEqual(@as(?routing.Refusal, null), try r.check(.{ .agent = rev_id }, &dn));
        try testing.expectEqual(@as(?[]const u8, null), dn.done.fingerprint);
        try r.git.finish();
    }
    r.pf.git = null;
    var dn: core.Command = .{ .done = .{ .summary = "s", .fingerprint = "zzz" } };
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(.{ .agent = rev_id }, &dn));
    try testing.expectEqual(@as(?[]const u8, null), dn.done.fingerprint);
}

// ---- approval requests ----------------------------------------------------------

const gh_exe = "C:\\fake\\gh.exe";
const gh_login = [_][]const u8{ gh_exe, "api", "user", "--jq", ".login" };
const snap_head = "3f2a9c1d0e5b7a8c9f0e1d2c3b4a5f6e7d8c9b0a";
const comment_action = "{\"kind\":\"comment\",\"repo\":\"acme/widgets\",\"number\":12,\"body\":\"Fixed in 3f2a9c1.\\n\"}";
const merge_action = "{\"kind\":\"merge\",\"repo\":\"acme/widgets\",\"pr\":12,\"method\":\"squash\"}";
const pr_view = [_][]const u8{ gh_exe, "pr", "view", "12", "-R", "acme/widgets", "--json", "state,headRefOid,title,additions,deletions,statusCheckRollup,reviewDecision,latestReviews,mergeable,mergeStateStatus,baseRefName" };
const snapshot_json =
    \\{"state":"OPEN","headRefOid":"3f2a9c1d0e5b7a8c9f0e1d2c3b4a5f6e7d8c9b0a","title":"Retry uploads on 502","additions":84,"deletions":12,
    \\"statusCheckRollup":[{"__typename":"CheckRun","status":"IN_PROGRESS","conclusion":""},{"__typename":"CheckRun","status":"COMPLETED","conclusion":"SUCCESS"}],
    \\"reviewDecision":"","latestReviews":[],"mergeable":"MERGEABLE","mergeStateStatus":"BLOCKED","baseRefName":"main"}
;

/// Approvals on, with rules as config.json's approvals key (none: no config.json), and gh pinned
/// to gh_exe through env, which must outlive the test.
fn approvalsOn(r: *Rig, env: *std.process.Environ.Map, rules: ?[]const u8) !void {
    try ap.setSwitch(io, try r.path("data"), true);
    if (rules) |text| try r.tmp.dir.writeFile(io, .{ .sub_path = "data/config.json", .data = try std.fmt.allocPrint(r.a(), "{{\"approvals\":{s}}}", .{text}) });
    try env.put("PLEROMA_GH", gh_exe);
    r.pf.env = env;
}

/// An approval_request for action, filed as kind on repo, with nothing preflight owns set.
fn approvalRequest(kind: model.ApprovalKind, repo: []const u8, action: []const u8) core.Command {
    return .{ .approval_request = .{ .kind = kind, .repo = repo, .summary = "", .display = "", .action = action } };
}

/// The command's action, parsed back.
fn actionOf(r: *Rig, c: core.Command) !gh.Action {
    return gh.parseAction(r.a(), c.approval_request.action);
}

/// gh's token for work-login, and a call made with it as GH_TOKEN.
const auth_token = [_][]const u8{ gh_exe, "auth", "token", "--user", "work-login" };
const probe_token = "gho_probe";

fn tokenCall(r: *Rig) !FakeGit.Call {
    return call(r, &auth_token, FakeGit.ok(0, probe_token ++ "\n", ""));
}

fn pinned(r: *Rig, argv: []const []const u8, reply: FakeGit.Reply) !FakeGit.Call {
    var c = try call(r, argv, reply);
    c.token = probe_token;
    return c;
}

test "an approval request while approvals is off is refused, and nothing runs" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    var c = approvalRequest(.comment, "acme/widgets", comment_action);
    c.approval_request.rule = .free;
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &c));
    try testing.expectEqualStrings("Approvals is off.", c.approval_request.refused.?);
    try testing.expectEqual(@as(?model.ApprovalRule, null), c.approval_request.rule);
    try r.git.finish();
    switch (try r.srv.hub.submit(r.a(), sabaoth, c)) {
        .accepted => return error.TestUnexpectedResult,
        .refused => |ref| try testing.expectEqualStrings("Approvals is off.", ref.message),
    }
}

test "a request from anyone but an Archon is left to core, and nothing runs" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try approvalsOn(&r, &env, null);
    for ([_]routing.Caller{ .{ .agent = "sabaoth/fix-auth" }, .user }) |who| {
        var c = approvalRequest(.comment, "acme/widgets", comment_action);
        c.approval_request.rule = .free;
        try testing.expectEqual(@as(?routing.Refusal, null), try r.check(who, &c));
        try testing.expectEqual(@as(?model.ApprovalRule, null), c.approval_request.rule);
        switch (try r.srv.hub.submit(r.a(), who, c)) {
            .accepted => return error.TestUnexpectedResult,
            .refused => |ref| try testing.expect(std.mem.startsWith(u8, ref.message, "Only Archons make GitHub requests.")),
        }
    }
    try r.git.finish();
}

test "a caller's rule, login, head, conditions, summary, display and refused are replaced; kind and repo follow the action" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try approvalsOn(&r, &env, "{\"repos\":{\"acme/*\":{\"comment\":\"approve\",\"account\":\"work-login\"}}}");
    // It claims a free review of me/scratch; the action is a comment on acme/widgets.
    var c = approvalRequest(.review, "me/scratch", comment_action);
    c.approval_request.rule = .free;
    c.approval_request.login = "someone";
    c.approval_request.head = "abcdef1";
    c.approval_request.conditions = &.{.ci};
    c.approval_request.summary = "harmless";
    c.approval_request.display = "harmless";
    c.approval_request.refused = "nope";
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &c));
    const q = c.approval_request;
    try testing.expectEqual(model.ApprovalKind.comment, q.kind);
    try testing.expectEqualStrings("acme/widgets", q.repo);
    try testing.expectEqual(@as(?model.ApprovalRule, .approve), q.rule);
    try testing.expectEqualStrings("work-login", q.login.?);
    try testing.expectEqual(@as(?[]const u8, null), q.head);
    try testing.expectEqual(@as(usize, 0), q.conditions.len);
    try testing.expectEqual(@as(?[]const u8, null), q.refused);
    try testing.expectEqualStrings("comment on acme/widgets#12 as @work-login", q.summary);
    try testing.expectEqualStrings("comment on acme/widgets#12 as @work-login\n\nFixed in 3f2a9c1.\n", q.display);
    try r.git.finish();
    // Core files it under the config's rule: an approval ask, not a run.
    try r.srv.ok(sabaoth, c);
    const req = r.srv.st.requests.items[0];
    try testing.expectEqual(model.ApprovalRule.approve, req.rule);
    try testing.expectEqual(model.ApprovalStatus.pending, req.status);
}

test "pleroma_api takes its repo from the path, not from the repo argument" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try approvalsOn(&r, &env, "{\"repos\":{\"acme/*\":{\"api\":\"approve\",\"account\":\"work-login\"}}}");

    var c = approvalRequest(.api, "me/scratch", "{\"kind\":\"api\",\"repo\":\"me/scratch\",\"method\":\"POST\",\"path\":\"repos/acme/widgets/labels\",\"fields\":[{\"key\":\"name\",\"value\":\"bug\"}]}");
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &c));
    try testing.expectEqualStrings("acme/widgets", c.approval_request.repo);
    try testing.expectEqual(@as(?model.ApprovalRule, .approve), c.approval_request.rule);
    try testing.expectEqualStrings("work-login", c.approval_request.login.?);
    try testing.expectEqualStrings("gh api POST repos/acme/widgets/labels on acme/widgets with 1 field as @work-login", c.approval_request.summary);
    // The stored action names the repo the path writes to.
    try testing.expectEqualStrings("acme/widgets", (try actionOf(&r, c)).api.repo);
    try r.git.finish();

    // The other way round: free in me/scratch, whatever repo it names. No account, so gh says who.
    r.git = .{ .calls = &.{try call(&r, &gh_login, FakeGit.ok(0, "me-login\n", ""))} };
    var mine = approvalRequest(.api, "acme/widgets", "{\"kind\":\"api\",\"repo\":\"acme/widgets\",\"method\":\"POST\",\"path\":\"repos/me/scratch/labels\"}");
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &mine));
    try testing.expectEqualStrings("me/scratch", mine.approval_request.repo);
    try testing.expectEqual(@as(?model.ApprovalRule, .free), mine.approval_request.rule);
    try testing.expectEqualStrings("me-login", mine.approval_request.login.?);
    try r.git.finish();
}

test "a pleroma_api path outside repos/ needs approval in any repo" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    // me/* is free and pinned to an account; neither reaches a call that isn't me/scratch's.
    try approvalsOn(&r, &env, "{\"repos\":{\"me/*\":{\"account\":\"work-login\"}}}");
    for ([_][]const u8{ "graphql", "user/repos", "orgs/acme/repos", "repositories/123/labels", "Repos/acme/widgets/labels", "repos/acme" }) |path| {
        r.git = .{ .calls = &.{try call(&r, &gh_login, FakeGit.ok(0, "me-login\n", ""))} };
        const action = try std.fmt.allocPrint(r.a(), "{{\"kind\":\"api\",\"repo\":\"me/scratch\",\"method\":\"POST\",\"path\":\"{s}\",\"fields\":[{{\"key\":\"query\",\"value\":\"mutation {{ x }}\"}}]}}", .{path});
        var c = approvalRequest(.api, "me/scratch", action);
        try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &c));
        try testing.expectEqual(@as(?model.ApprovalRule, .approve), c.approval_request.rule);
        try testing.expectEqualStrings("the GitHub API", c.approval_request.repo);
        // gh's own login, not the account of the repo the caller named.
        try testing.expectEqualStrings("me-login", c.approval_request.login.?);
        try testing.expectEqualStrings(try std.fmt.allocPrint(r.a(), "gh api POST {s} on the GitHub API with 1 field as @me-login", .{path}), c.approval_request.summary);
        try r.git.finish();
        // Core files it as preflight filled it: the GitHub API's, waiting on the user.
        const before = r.srv.st.requests.items.len;
        try r.srv.ok(sabaoth, c);
        try testing.expectEqual(before + 1, r.srv.st.requests.items.len);
        const filed = r.srv.st.requests.items[before];
        try testing.expectEqualStrings("the GitHub API", filed.repo);
        try testing.expectEqual(model.ApprovalRule.approve, filed.rule);
        try testing.expectEqual(model.ApprovalStatus.pending, filed.status);
        try testing.expectEqualStrings("me-login", filed.login.?);
    }
    // A percent-encoding could hide a "..": refused before anything runs.
    r.git = .{ .calls = &.{} };
    var enc = approvalRequest(.api, "me/scratch", "{\"kind\":\"api\",\"repo\":\"me/scratch\",\"method\":\"DELETE\",\"path\":\"repos/me/scratch/%2e%2e/%2e%2e/acme/widgets\"}");
    const ref = (try r.check(sabaoth, &enc)).?;
    try testing.expectEqual(routing.Code.bad_input, ref.code);
    try testing.expectEqualStrings("action: an API path can't hold a %; write it out plainly.", ref.message);
    try r.git.finish();
}

test "an action that can't go into a command is refused before anything runs" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try approvalsOn(&r, &env, null);
    const bad_values = [_][]const u8{
        "{\"kind\":\"merge\",\"repo\":\"-R/x\",\"pr\":12,\"method\":\"squash\"}",
        "{\"kind\":\"push\",\"cwd\":\"C:\\\\w\",\"branch\":\"--delete\"}",
        "{\"kind\":\"api\",\"repo\":\"me/scratch\",\"method\":\"POST\",\"path\":\"repos/acme/widgets/../../x\"}",
        "{\"kind\":\"api\",\"repo\":\"me/scratch\",\"method\":\"POST\",\"path\":\"repos/-x/widgets/labels\"}",
    };
    for (bad_values) |action| {
        var c = approvalRequest(.merge, "acme/widgets", action);
        const ref = (try r.check(sabaoth, &c)).?;
        try testing.expectEqual(routing.Code.bad_input, ref.code);
        try testing.expectEqualStrings("action: a repo, branch, tag, remote, sha, method, path or field name isn't valid.", ref.message);
    }
    for ([_][]const u8{ "{", "{\"kind\":\"launch\"}", "{\"kind\":\"merge\",\"repo\":\"acme/widgets\"}" }) |action| {
        var c = approvalRequest(.merge, "acme/widgets", action);
        const ref = (try r.check(sabaoth, &c)).?;
        try testing.expectEqual(routing.Code.bad_input, ref.code);
        try testing.expect(std.mem.startsWith(u8, ref.message, "action: it isn't a valid action ("));
    }
    // A push from a relative folder would run in serve's.
    var rel = approvalRequest(.push, "acme/widgets", "{\"kind\":\"push\",\"cwd\":\"sub\",\"branch\":\"feat/x\"}");
    try testing.expectEqualStrings("action: cwd must be an absolute path.", (try r.check(sabaoth, &rel)).?.message);
    try r.git.finish();
}

test "a merge request takes its head and the PR's title and size from gh" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try approvalsOn(&r, &env, "{\"repos\":{\"acme/*\":{\"merge\":\"approve\",\"conditions\":[\"ci\",\"reviewed\"],\"account\":\"work-login\"}}}");
    r.git = .{ .calls = &.{ try tokenCall(&r), try pinned(&r, &pr_view, FakeGit.ok(0, snapshot_json, "")) } };
    var c = approvalRequest(.merge, "acme/widgets", merge_action);
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &c));
    try r.git.finish();
    const q = c.approval_request;
    try testing.expectEqualStrings(snap_head, q.head.?);
    try testing.expectEqualStrings("squash acme/widgets#12 into main \"Retry uploads on 502\" (+84/-12) as @work-login", q.summary);
    try testing.expect(std.mem.startsWith(u8, q.display, "squash acme/widgets#12 into main \"Retry uploads on 502\" (+84/-12) as @work-login\nPR state: open, head 3f2a9c1d0e5b7a8c9f0e1d2c3b4a5f6e7d8c9b0a\n"));
    // The base it merges into is pinned with the request, for the poller to watch.
    try testing.expectEqualStrings("main", (try actionOf(&r, c)).merge.base.?);
    try testing.expectEqualSlices(model.Condition, &.{ .ci, .reviewed }, q.conditions);
    try testing.expectEqual(@as(?model.ApprovalRule, .approve), q.rule);
    try testing.expectEqualStrings("work-login", q.login.?);
    try r.srv.ok(sabaoth, c);
    try testing.expectEqualStrings(snap_head, r.srv.st.requests.items[0].head.?);
}

test "a gh or git failure refuses the request with its first stderr line" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    // No account: gh's reads go as its active account (a pinned one's are tested on their own).
    try approvalsOn(&r, &env, "{\"repos\":{\"acme/*\":{\"merge\":\"approve\"}}}");
    const Case = struct { action: []const u8, argv: []const []const u8, reply: FakeGit.Reply, want: []const u8 };
    const repo_dir = r.root;
    const get_url = [_][]const u8{ git_exe, "-C", repo_dir, "remote", "get-url", "--push", "--all", "origin" };
    const push_action = try std.fmt.allocPrint(r.a(), "{{\"kind\":\"push\",\"cwd\":{s},\"branch\":\"feat/x\"}}", .{try r.quoted(repo_dir)});
    const cases = [_]Case{
        .{ .action = merge_action, .argv = &pr_view, .reply = FakeGit.ok(1, "", "\nGraphQL: Could not resolve to a PullRequest with the number of 12. (repository.pullRequest)\nmore\n"), .want = "gh pr view: GraphQL: Could not resolve to a PullRequest with the number of 12. (repository.pullRequest)" },
        .{ .action = merge_action, .argv = &pr_view, .reply = .{ .err = error.FileNotFound }, .want = "gh pr view: FileNotFound; set PLEROMA_GH to gh's path" },
        .{ .action = merge_action, .argv = &pr_view, .reply = FakeGit.ok(4, "", ""), .want = "gh pr view: exit 4" },
        .{ .action = merge_action, .argv = &pr_view, .reply = FakeGit.ok(0, "not json", ""), .want = "gh pr view: its output isn't a PR's state." },
        // me/scratch has no account: gh says who, or why it can't.
        .{ .action = "{\"kind\":\"comment\",\"repo\":\"me/scratch\",\"number\":3,\"body\":\"hi\"}", .argv = &gh_login, .reply = FakeGit.ok(4, "", "To get started with GitHub CLI, please run:  gh auth login\r\n"), .want = "gh api user: To get started with GitHub CLI, please run:  gh auth login" },
        .{ .action = push_action, .argv = &get_url, .reply = FakeGit.ok(2, "", "error: No such remote 'origin'\n"), .want = "git remote get-url: error: No such remote 'origin'" },
    };
    for (cases) |k| {
        r.git = .{ .calls = &.{try call(&r, k.argv, k.reply)} };
        var c = approvalRequest(.merge, "acme/widgets", k.action);
        try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &c));
        try testing.expectEqualStrings(k.want, c.approval_request.refused orelse return error.TestUnexpectedResult);
        try r.git.finish();
        switch (try r.srv.hub.submit(r.a(), sabaoth, c)) {
            .accepted => return error.TestUnexpectedResult,
            .refused => |ref| try testing.expectEqualStrings(k.want, ref.message),
        }
    }
    // stderr that isn't UTF-8, or is long, is made valid and cut at 300 bytes.
    const xs: [400]u8 = @splat('x');
    const noise = try std.fmt.allocPrint(r.a(), "\xff{s}\n", .{&xs});
    r.git = .{ .calls = &.{try call(&r, &pr_view, FakeGit.ok(1, "", noise))} };
    var noisy = approvalRequest(.merge, "acme/widgets", merge_action);
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &noisy));
    const said = noisy.approval_request.refused.?;
    try testing.expectEqual(@as(usize, 300), said.len);
    try testing.expect(std.unicode.utf8ValidateSlice(said));
    try testing.expect(std.mem.startsWith(u8, said, "gh pr view: \u{FFFD}xxx"));
    try r.git.finish();
    // A GitHub url whose repo name isn't plain.
    r.git = .{ .calls = &.{try call(&r, &get_url, FakeGit.ok(0, "git@github.com:acme/-x.git\n", ""))} };
    var odd = approvalRequest(.push, "acme/widgets", push_action);
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &odd));
    try testing.expectEqualStrings(try std.fmt.allocPrint(r.a(), "origin in {s} isn't a GitHub remote (git@github.com:acme/-x.git).", .{repo_dir}), odd.approval_request.refused.?);
    try r.git.finish();
    // A remote that isn't GitHub's.
    r.git = .{ .calls = &.{try call(&r, &get_url, FakeGit.ok(0, "https://example.com/acme/widgets.git\n", ""))} };
    var elsewhere = approvalRequest(.push, "acme/widgets", push_action);
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &elsewhere));
    try testing.expectEqualStrings(try std.fmt.allocPrint(r.a(), "origin in {s} isn't a GitHub remote (https://example.com/acme/widgets.git).", .{repo_dir}), elsewhere.approval_request.refused.?);
    try r.git.finish();
    // No git wired: nothing can run.
    r.pf.git = null;
    var none = approvalRequest(.merge, "acme/widgets", merge_action);
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &none));
    try testing.expectEqualStrings("Approvals needs git and gh, and serve has no git: set PLEROMA_GIT to git.exe's path.", none.approval_request.refused.?);
}

const real_git = if (builtin.os.tag == .windows) "C:\\Program Files\\Git\\cmd\\git.exe" else "/usr/bin/git";

/// Runs the real git in dir with a fixed identity; the call must exit 0. Its trimmed stdout.
fn gitMust(r: *Rig, pr: *run.ProcessRunner, dir: []const u8, args: []const []const u8) ![]const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(r.a(), &.{ real_git, "-C", dir, "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false", "-c", "tag.gpgsign=false" });
    try argv.appendSlice(r.a(), args);
    const res = try pr.runner().run(r.a(), argv.items, null, 30_000);
    if (res.code != 0) std.debug.print("git {s} exited {d}: {s}\n", .{ args[0], res.code, res.stderr });
    try testing.expectEqual(@as(u8, 0), res.code);
    return std.mem.trim(u8, res.stdout, " \t\r\n");
}

test "a push or a tag in a real repo takes its repo from the remote and its head from git" {
    // Skipped on a machine without Git for Windows.
    const probe = std.Io.Dir.openFileAbsolute(io, real_git, .{}) catch return error.SkipZigTest;
    probe.close(io);
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    // An account for acme/*, so gh is never asked (gh_exe doesn't exist: a call would refuse).
    try approvalsOn(&r, &env, "{\"repos\":{\"acme/*\":{\"push\":\"approve\",\"release\":\"approve\",\"account\":\"work-login\"}}}");
    var pr: run.ProcessRunner = .{};
    r.pf.git = .{ .runner = pr.runner(), .exe = real_git };

    try r.tmp.dir.createDirPath(io, "repo");
    const repo = try r.path("repo");
    _ = try gitMust(&r, &pr, repo, &.{ "init", "-q" });
    try r.tmp.dir.writeFile(io, .{ .sub_path = "repo/a.txt", .data = "a\n" });
    _ = try gitMust(&r, &pr, repo, &.{ "add", "-A" });
    _ = try gitMust(&r, &pr, repo, &.{ "commit", "-q", "-m", "base" });
    _ = try gitMust(&r, &pr, repo, &.{ "tag", "v1.0.0" });
    try r.tmp.dir.writeFile(io, .{ .sub_path = "repo/a.txt", .data = "b\n" });
    _ = try gitMust(&r, &pr, repo, &.{ "commit", "-q", "-a", "-m", "next" });
    _ = try gitMust(&r, &pr, repo, &.{ "remote", "add", "origin", "git@github.com:acme/widgets.git" });
    const head = try gitMust(&r, &pr, repo, &.{ "rev-parse", "HEAD" });
    const tagged = try gitMust(&r, &pr, repo, &.{ "rev-parse", "v1.0.0^{commit}" });
    try testing.expect(!std.mem.eql(u8, head, tagged));

    // feat/x is the base commit; HEAD (on the default branch) is the next one.
    _ = try gitMust(&r, &pr, repo, &.{ "branch", "feat/x", "v1.0.0" });
    // It names HEAD's sha too: a caller's sha is dropped, and the branch's own goes out.
    var push = approvalRequest(.push, "me/scratch", try std.fmt.allocPrint(r.a(), "{{\"kind\":\"push\",\"cwd\":{s},\"branch\":\"feat/x\",\"sha\":\"{s}\"}}", .{ try r.quoted(repo), head }));
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &push));
    try testing.expectEqual(@as(?[]const u8, null), push.approval_request.refused);
    try testing.expectEqualStrings("acme/widgets", push.approval_request.repo);
    try testing.expectEqualStrings(tagged, push.approval_request.head.?);
    try testing.expectEqual(@as(?model.ApprovalRule, .approve), push.approval_request.rule);
    try testing.expectEqualStrings("work-login", push.approval_request.login.?);
    // The stored action pins the commit, so a later commit on the branch isn't what goes out.
    try testing.expectEqualStrings(tagged, (try actionOf(&r, push)).push.sha.?);
    try testing.expectEqualStrings(try std.fmt.allocPrint(r.a(), "push {s} to feat/x on acme/widgets", .{tagged}), push.approval_request.summary);
    // No origin/feat/x here: the dialog says it is a new branch.
    try testing.expect(std.mem.indexOf(u8, push.approval_request.display, "New branch") != null);

    // Once origin/feat/x is known, the dialog lists the commits that go out.
    _ = try gitMust(&r, &pr, repo, &.{ "update-ref", "refs/remotes/origin/feat/x", tagged });
    _ = try gitMust(&r, &pr, repo, &.{ "branch", "-f", "feat/x", head });
    var ahead = approvalRequest(.push, "me/scratch", try std.fmt.allocPrint(r.a(), "{{\"kind\":\"push\",\"cwd\":{s},\"branch\":\"feat/x\"}}", .{try r.quoted(repo)}));
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &ahead));
    try testing.expectEqual(@as(?[]const u8, null), ahead.approval_request.refused);
    try testing.expectEqualStrings(head, ahead.approval_request.head.?);
    const listed = ahead.approval_request.display;
    try testing.expect(std.mem.indexOf(u8, listed, "1 commit not on origin/feat/x:\n") != null);
    try testing.expect(std.mem.indexOf(u8, listed, " next\n") != null);
    try testing.expect(std.mem.indexOf(u8, listed, " base\n") == null);

    // A branch the repo doesn't have isn't pushed from HEAD instead.
    var nope = approvalRequest(.push, "me/scratch", try std.fmt.allocPrint(r.a(), "{{\"kind\":\"push\",\"cwd\":{s},\"branch\":\"nope\"}}", .{try r.quoted(repo)}));
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &nope));
    try testing.expectEqualStrings(try std.fmt.allocPrint(r.a(), "{s} has no branch nope: Pleroma pushes the local branch of that name.", .{repo}), nope.approval_request.refused.?);
    // It goes to the url read now, not to whatever origin names by then.
    try testing.expectEqualStrings("git@github.com:acme/widgets.git", (try actionOf(&r, push)).push.url.?);
    // A caller's url is never what runs, even one that would be refused.
    for ([_][]const u8{ "git@github.com:me/scratch.git", "--upload-pack=calc" }) |theirs| {
        var claimed = approvalRequest(.push, "me/scratch", try std.fmt.allocPrint(r.a(), "{{\"kind\":\"push\",\"cwd\":{s},\"branch\":\"feat/x\",\"url\":\"{s}\"}}", .{ try r.quoted(repo), theirs }));
        try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &claimed));
        try testing.expectEqual(@as(?[]const u8, null), claimed.approval_request.refused);
        try testing.expectEqualStrings("git@github.com:acme/widgets.git", (try actionOf(&r, claimed)).push.url.?);
    }

    var tag = approvalRequest(.tag, "me/scratch", try std.fmt.allocPrint(r.a(), "{{\"kind\":\"tag\",\"cwd\":{s},\"tag\":\"v1.0.0\"}}", .{try r.quoted(repo)}));
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &tag));
    try testing.expectEqual(@as(?[]const u8, null), tag.approval_request.refused);
    try testing.expectEqualStrings("acme/widgets", tag.approval_request.repo);
    try testing.expectEqualStrings(tagged, tag.approval_request.head.?);
    try testing.expectEqual(@as(?model.ApprovalRule, .approve), tag.approval_request.rule);
    try testing.expectEqualStrings("git@github.com:acme/widgets.git", (try actionOf(&r, tag)).tag.url.?);
    try testing.expectEqualStrings("push tag v1.0.0 to acme/widgets", tag.approval_request.summary);
    // The dialog shows the commit the tag points at.
    try testing.expect(std.mem.indexOf(u8, tag.approval_request.display, try std.fmt.allocPrint(r.a(), "Commit: {s}\n", .{tagged})) != null);
    // A caller's url on a tag is never what runs either, even one that would be refused.
    for ([_][]const u8{ "git@github.com:me/scratch.git", "--upload-pack=calc" }) |theirs| {
        var claimed = approvalRequest(.tag, "me/scratch", try std.fmt.allocPrint(r.a(), "{{\"kind\":\"tag\",\"cwd\":{s},\"tag\":\"v1.0.0\",\"url\":\"{s}\"}}", .{ try r.quoted(repo), theirs }));
        try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &claimed));
        try testing.expectEqual(@as(?[]const u8, null), claimed.approval_request.refused);
        try testing.expectEqualStrings("git@github.com:acme/widgets.git", (try actionOf(&r, claimed)).tag.url.?);
    }

    // Where the push lands decides, not where the remote fetches from.
    _ = try gitMust(&r, &pr, repo, &.{ "remote", "add", "split", "git@github.com:me/scratch.git" });
    _ = try gitMust(&r, &pr, repo, &.{ "remote", "set-url", "--push", "split", "git@github.com:acme/widgets.git" });
    const split_action = try std.fmt.allocPrint(r.a(), "{{\"kind\":\"push\",\"cwd\":{s},\"remote\":\"split\",\"branch\":\"feat/x\"}}", .{try r.quoted(repo)});
    var split = approvalRequest(.push, "me/scratch", split_action);
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &split));
    try testing.expectEqual(@as(?[]const u8, null), split.approval_request.refused);
    try testing.expectEqualStrings("acme/widgets", split.approval_request.repo);
    try testing.expectEqual(@as(?model.ApprovalRule, .approve), split.approval_request.rule);
    try testing.expectEqualStrings("git@github.com:acme/widgets.git", (try actionOf(&r, split)).push.url.?);
    // A remote that pushes to two repos at once is refused.
    _ = try gitMust(&r, &pr, repo, &.{ "remote", "set-url", "--push", "--add", "split", "https://github.com/me/scratch" });
    var both = approvalRequest(.push, "me/scratch", split_action);
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &both));
    try testing.expectEqualStrings(try std.fmt.allocPrint(r.a(), "split in {s} pushes to more than one repo (acme/widgets and me/scratch).", .{repo}), both.approval_request.refused.?);

    // A tag that isn't there is git's refusal.
    var missing = approvalRequest(.tag, "acme/widgets", try std.fmt.allocPrint(r.a(), "{{\"kind\":\"tag\",\"cwd\":{s},\"tag\":\"v9\"}}", .{try r.quoted(repo)}));
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &missing));
    try testing.expect(std.mem.startsWith(u8, missing.approval_request.refused.?, "git rev-parse: "));
}

test "custom harnesses are refused while approvals is on, unless config allows them" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try approvalsOn(&r, &env, null);
    var c: core.Command = .{ .summon = .{ .goal = "g", .cwd = try r.path("sub"), .agent = .custom, .harness = "copilot" } };
    try testing.expectEqualStrings("Approvals is on and copilot can't be gated.", try r.message(.user, &c));
    try testing.expectEqual(routing.Code.bad_state, (try r.check(.user, &c)).?.code);
    var sp: core.Command = .{ .spawn = .{ .slug = "bot", .agent = .custom, .harness = "copilot", .cwd = "sub" } };
    try testing.expectEqualStrings("Approvals is on and copilot can't be gated.", try r.message(sabaoth, &sp));
    // Allowed: the harness checks go on as before.
    try r.tmp.dir.writeFile(io, .{ .sub_path = "data/config.json", .data = "{\"approvals\":{\"allow_ungated_harnesses\":true}}" });
    try testing.expectEqualStrings("Harness 'copilot' isn't configured. Run: pleroma harness add copilot", try r.message(.user, &c));
    // A config that can't be read fails closed: refused again.
    try r.tmp.dir.writeFile(io, .{ .sub_path = "data/config.json", .data = "{not json" });
    try testing.expectEqualStrings("Approvals is on and copilot can't be gated.", try r.message(.user, &c));
}

// ---- final review fixes (core) ----------------------------------------------------

test "preflight's gh reads act as the rule's pinned account, never gh's active one" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try approvalsOn(&r, &env, "{\"repos\":{\"acme/*\":{\"merge\":\"approve\",\"account\":\"work-login\"}}}");
    r.git = .{ .calls = &.{ try tokenCall(&r), try pinned(&r, &pr_view, FakeGit.ok(0, snapshot_json, "")) } };
    var c = approvalRequest(.merge, "acme/widgets", merge_action);
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &c));
    try r.git.finish();
    try testing.expectEqual(@as(?[]const u8, null), c.approval_request.refused);
    try testing.expectEqualStrings("work-login", c.approval_request.login.?);
    try testing.expectEqualStrings(snap_head, c.approval_request.head.?);

    // No token for the account: refused, and gh isn't asked as anyone else.
    r.git = .{ .calls = &.{try call(&r, &auth_token, FakeGit.ok(1, "", "no oauth token found for github.com account work-login\n"))} };
    var d = approvalRequest(.merge, "acme/widgets", merge_action);
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &d));
    try r.git.finish();
    try testing.expectEqualStrings("gh has no token for @work-login: no oauth token found for github.com account work-login", d.approval_request.refused.?);
}

test "a merge request pins the PR's base, whatever base the caller names" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try approvalsOn(&r, &env, "{\"repos\":{\"acme/*\":{\"merge\":\"approve\"}}}");
    r.git = .{ .calls = &.{ try call(&r, &pr_view, FakeGit.ok(0, snapshot_json, "")), try call(&r, &gh_login, FakeGit.ok(0, "me-login\n", "")) } };
    var c = approvalRequest(.merge, "acme/widgets", "{\"kind\":\"merge\",\"repo\":\"acme/widgets\",\"pr\":12,\"method\":\"squash\",\"base\":\"release/old\"}");
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &c));
    try r.git.finish();
    try testing.expectEqualStrings("main", (try actionOf(&r, c)).merge.base.?);
    try testing.expect(std.mem.indexOf(u8, c.approval_request.summary, "into main") != null);

    // A PR whose base gh doesn't name can't be pinned: refused.
    const no_base = "{\"state\":\"OPEN\",\"headRefOid\":\"3f2a9c1d0e5b7a8c9f0e1d2c3b4a5f6e7d8c9b0a\",\"title\":\"t\"}";
    r.git = .{ .calls = &.{try call(&r, &pr_view, FakeGit.ok(0, no_base, ""))} };
    var d = approvalRequest(.merge, "acme/widgets", merge_action);
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &d));
    try r.git.finish();
    try testing.expectEqualStrings("gh pr view: the PR names no base branch.", d.approval_request.refused.?);
}

test "a push takes the named branch's commit, resolves a short lease, and lists what goes out" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try approvalsOn(&r, &env, "{\"repos\":{\"acme/*\":{\"push\":\"approve\",\"account\":\"work-login\"}}}");
    const dir = r.root;
    const branch_sha = "1111111111111111111111111111111111111111";
    const remote_sha = "2222222222222222222222222222222222222222";
    const lease_full = "3333333333333333333333333333333333333333";
    const range = remote_sha ++ ".." ++ branch_sha;
    const get_url = [_][]const u8{ git_exe, "-C", dir, "remote", "get-url", "--push", "--all", "origin" };
    const branch_rev = [_][]const u8{ git_exe, "-C", dir, "rev-parse", "--verify", "refs/heads/feat/x^{commit}" };
    const tracking = [_][]const u8{ git_exe, "-C", dir, "rev-parse", "--verify", "--quiet", "refs/remotes/origin/feat/x^{commit}" };
    var log_out: std.ArrayList(u8) = .empty;
    for (0..20) |i| try log_out.print(r.a(), "{x:0>7} commit {d}\n", .{ i, i });
    r.git = .{ .calls = &.{
        try call(&r, &get_url, FakeGit.ok(0, "git@github.com:acme/widgets.git\n", "")),
        try call(&r, &branch_rev, FakeGit.ok(0, branch_sha ++ "\n", "")),
        try call(&r, &.{ git_exe, "-C", dir, "rev-parse", "--verify", "3333333^{commit}" }, FakeGit.ok(0, lease_full ++ "\n", "")),
        try call(&r, &tracking, FakeGit.ok(0, remote_sha ++ "\n", "")),
        try call(&r, &.{ git_exe, "-C", dir, "rev-list", "--count", range }, FakeGit.ok(0, "25\n", "")),
        try call(&r, &.{ git_exe, "-C", dir, "log", "--no-color", "--format=%h %s", "-n", "20", range }, FakeGit.ok(0, log_out.items, "")),
    } };
    var c = approvalRequest(.push, "acme/widgets", try std.fmt.allocPrint(r.a(), "{{\"kind\":\"push\",\"cwd\":{s},\"branch\":\"feat/x\",\"sha\":\"abcdef1\",\"lease\":\"3333333\"}}", .{try r.quoted(dir)}));
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &c));
    try r.git.finish();
    const q = c.approval_request;
    try testing.expectEqual(@as(?[]const u8, null), q.refused);
    try testing.expectEqualStrings(branch_sha, q.head.?);
    const p = (try actionOf(&r, c)).push;
    try testing.expectEqualStrings(branch_sha, p.sha.?);
    try testing.expectEqualStrings(lease_full, p.lease.?);
    try testing.expect(std.mem.indexOf(u8, q.display, "25 commits not on origin/feat/x:\n0000000 commit 0\n") != null);
    try testing.expect(std.mem.indexOf(u8, q.display, "0000013 commit 19\nand 5 more\n") != null);

    // A full lease is taken as it is; no origin/feat/x makes a new branch.
    r.git = .{ .calls = &.{
        try call(&r, &get_url, FakeGit.ok(0, "git@github.com:acme/widgets.git\n", "")),
        try call(&r, &branch_rev, FakeGit.ok(0, branch_sha ++ "\n", "")),
        try call(&r, &tracking, FakeGit.ok(1, "", "")),
    } };
    var fresh = approvalRequest(.push, "acme/widgets", try std.fmt.allocPrint(r.a(), "{{\"kind\":\"push\",\"cwd\":{s},\"branch\":\"feat/x\",\"lease\":\"{s}\"}}", .{ try r.quoted(dir), lease_full }));
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &fresh));
    try r.git.finish();
    try testing.expectEqual(@as(?[]const u8, null), fresh.approval_request.refused);
    try testing.expectEqualStrings(lease_full, (try actionOf(&r, fresh)).push.lease.?);
    try testing.expect(std.mem.indexOf(u8, fresh.approval_request.display, "New branch") != null);

    // A short lease the repo can't resolve is refused.
    r.git = .{ .calls = &.{
        try call(&r, &get_url, FakeGit.ok(0, "git@github.com:acme/widgets.git\n", "")),
        try call(&r, &branch_rev, FakeGit.ok(0, branch_sha ++ "\n", "")),
        try call(&r, &.{ git_exe, "-C", dir, "rev-parse", "--verify", "4444444^{commit}" }, FakeGit.ok(128, "", "fatal: Needed a single revision\n")),
    } };
    var bad_lease = approvalRequest(.push, "acme/widgets", try std.fmt.allocPrint(r.a(), "{{\"kind\":\"push\",\"cwd\":{s},\"branch\":\"feat/x\",\"lease\":\"4444444\"}}", .{try r.quoted(dir)}));
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &bad_lease));
    try r.git.finish();
    try testing.expectEqualStrings(try std.fmt.allocPrint(r.a(), "lease: 4444444 isn't a commit in {s}; give the full id of the commit the remote branch is at.", .{dir}), bad_lease.approval_request.refused.?);
}

test "a release is made at the commit its target names now, read as the pinned account" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try approvalsOn(&r, &env, "{\"repos\":{\"acme/*\":{\"release\":\"approve\",\"account\":\"work-login\"}}}");
    const commits = [_][]const u8{ gh_exe, "api", "repos/acme/widgets/commits/main", "--jq", ".sha" };
    r.git = .{ .calls = &.{ try tokenCall(&r), try pinned(&r, &commits, FakeGit.ok(0, snap_head ++ "\n", "")) } };
    const release_action = "{\"kind\":\"release\",\"repo\":\"acme/widgets\",\"tag\":\"v1.2.0\",\"target\":\"main\",\"title\":\"One\",\"notes\":\"n\",\"target_ref\":\"theirs\"}";
    var c = approvalRequest(.release, "acme/widgets", release_action);
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &c));
    try r.git.finish();
    try testing.expectEqual(@as(?[]const u8, null), c.approval_request.refused);
    const rel = (try actionOf(&r, c)).release;
    try testing.expectEqualStrings(snap_head, rel.target);
    try testing.expectEqualStrings("main", rel.target_ref.?);
    try testing.expect(std.mem.indexOf(u8, c.approval_request.display, "Target: " ++ snap_head ++ " (main)\n") != null);

    // A target GitHub can't find, or a reply that isn't a commit id, refuses the request.
    r.git = .{ .calls = &.{ try tokenCall(&r), try pinned(&r, &commits, FakeGit.ok(1, "", "gh: No commit found for SHA: main (HTTP 422)\n")) } };
    var missing = approvalRequest(.release, "acme/widgets", release_action);
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &missing));
    try r.git.finish();
    try testing.expectEqualStrings("gh api commits: gh: No commit found for SHA: main (HTTP 422)", missing.approval_request.refused.?);
    r.git = .{ .calls = &.{ try tokenCall(&r), try pinned(&r, &commits, FakeGit.ok(0, "null\n", "")) } };
    var odd = approvalRequest(.release, "acme/widgets", release_action);
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &odd));
    try r.git.finish();
    try testing.expectEqualStrings("gh api commits: main isn't a commit in acme/widgets.", odd.approval_request.refused.?);
}

/// An API action as JSON: method and path, and one field when query is given.
fn apiAction(r: *Rig, method: []const u8, path: []const u8, query: ?[]const u8) ![]const u8 {
    if (query) |q| return std.fmt.allocPrint(r.a(), "{{\"kind\":\"api\",\"repo\":\"acme/widgets\",\"method\":\"{s}\",\"path\":\"{s}\",\"fields\":[{{\"key\":\"query\",\"value\":{s}}}]}}", .{ method, path, try r.quoted(q) });
    return std.fmt.allocPrint(r.a(), "{{\"kind\":\"api\",\"repo\":\"acme/widgets\",\"method\":\"{s}\",\"path\":\"{s}\"}}", .{ method, path });
}

test "pleroma_api can't merge, and a comment, review or release through it takes the stricter rule" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try approvalsOn(&r, &env, "{\"repos\":{\"acme/*\":{\"api\":\"free\",\"comment\":\"approve\",\"release\":\"approve\",\"merge\":\"approve\",\"account\":\"work-login\"}}}");
    const Merge = struct { method: []const u8, path: []const u8, query: ?[]const u8 = null };
    const merges = [_]Merge{
        .{ .method = "PUT", .path = "repos/acme/widgets/pulls/12/merge" },
        .{ .method = "PUT", .path = "Repos/acme/widgets/pulls/12/merge" },
        .{ .method = "PUT", .path = "repos/acme/widgets/pulls/12/merge/" },
        .{ .method = "POST", .path = "repos/acme/widgets/merges" },
        .{ .method = "POST", .path = "graphql", .query = "mutation { mergePullRequest(input: {pullRequestId: \"x\"}) { clientMutationId } }" },
    };
    for (merges) |m| {
        var c = approvalRequest(.api, "acme/widgets", try apiAction(&r, m.method, m.path, m.query));
        const ref = (try r.check(sabaoth, &c)) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(routing.Code.bad_input, ref.code);
        try testing.expectEqualStrings("action: that API call merges; ask with pleroma_merge, which pins the head the user approves.", ref.message);
    }
    try r.git.finish();

    const Ruled = struct { method: []const u8, path: []const u8, want: model.ApprovalRule };
    const ruled = [_]Ruled{
        .{ .method = "POST", .path = "repos/acme/widgets/issues/12/comments", .want = .approve },
        .{ .method = "PATCH", .path = "repos/acme/widgets/issues/comments/99", .want = .approve },
        .{ .method = "POST", .path = "repos/acme/widgets/pulls/12/reviews", .want = .approve },
        .{ .method = "PATCH", .path = "repos/acme/widgets/releases/7", .want = .approve },
        .{ .method = "POST", .path = "repos/acme/widgets/labels", .want = .free },
        .{ .method = "GET", .path = "repos/acme/widgets/pulls/12/merge", .want = .free },
        .{ .method = "GET", .path = "repos/acme/widgets/issues/12/comments", .want = .free },
    };
    for (ruled) |k| {
        var c = approvalRequest(.api, "acme/widgets", try apiAction(&r, k.method, k.path, null));
        try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &c));
        if (c.approval_request.rule != k.want) std.debug.print("{s} {s}\n", .{ k.method, k.path });
        try testing.expectEqual(@as(?model.ApprovalRule, k.want), c.approval_request.rule);
    }
    // A '#' could cut the path short once gh builds the URL: refused before anything runs.
    var frag = approvalRequest(.api, "acme/widgets", try apiAction(&r, "PUT", "repos/acme/widgets/pulls/12/merge#x", null));
    const frag_ref = (try r.check(sabaoth, &frag)) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(routing.Code.bad_input, frag_ref.code);
    try testing.expectEqualStrings("action: an API path can't hold a #; write it out plainly.", frag_ref.message);
    // The id-based route merges too.
    var by_id = approvalRequest(.api, "acme/widgets", try apiAction(&r, "PUT", "repositories/123/pulls/12/merge", null));
    try testing.expectEqualStrings("action: that API call merges; ask with pleroma_merge, which pins the head the user approves.", ((try r.check(sabaoth, &by_id)) orelse return error.TestUnexpectedResult).message);
    // The api rule still holds when it is the stricter one.
    try r.tmp.dir.writeFile(io, .{ .sub_path = "data/config.json", .data = "{\"approvals\":{\"repos\":{\"acme/*\":{\"api\":\"approve\",\"comment\":\"free\",\"account\":\"work-login\"}}}}" });
    var strict = approvalRequest(.api, "acme/widgets", try apiAction(&r, "POST", "repos/acme/widgets/issues/12/comments", null));
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &strict));
    try testing.expectEqual(@as(?model.ApprovalRule, .approve), strict.approval_request.rule);
    try r.git.finish();
}

test "pleroma_gh takes the gh rule of the repo it names, and refuses a command it doesn't run" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try approvalsOn(&r, &env, "{\"repos\":{\"acme/*\":{\"gh\":\"approve\",\"api\":\"free\",\"account\":\"work-login\"}}}");

    // Filed under another kind and repo: preflight sets both from the action. The pinned
    // account acts, so gh isn't asked who it is.
    const close = "{\"kind\":\"gh\",\"repo\":\"acme/widgets\",\"args\":[\"pr\",\"close\",\"12\",\"--delete-branch\"]}";
    var c = approvalRequest(.api, "me/scratch", close);
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &c));
    try testing.expectEqual(model.ApprovalKind.gh, c.approval_request.kind);
    try testing.expectEqualStrings("acme/widgets", c.approval_request.repo);
    try testing.expectEqual(@as(?model.ApprovalRule, .approve), c.approval_request.rule);
    try testing.expectEqualStrings("work-login", c.approval_request.login.?);
    try testing.expectEqualStrings("gh pr close 12 --delete-branch -R acme/widgets as @work-login", c.approval_request.summary);
    try testing.expectEqual(@as(usize, 0), c.approval_request.conditions.len);
    try testing.expect(c.approval_request.head == null);
    const stored = try actionOf(&r, c);
    try testing.expectEqualStrings("acme/widgets", stored.gh.repo);
    try testing.expectEqual(@as(usize, 4), stored.gh.args.len);
    try r.git.finish();

    // A repo no rule names is free, and gh says who acts.
    r.git = .{ .calls = &.{try call(&r, &gh_login, FakeGit.ok(0, "me-login\n", ""))} };
    var mine = approvalRequest(.gh, "me/scratch", "{\"kind\":\"gh\",\"repo\":\"me/scratch\",\"args\":[\"run\",\"rerun\",\"4242\",\"--failed\"]}");
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &mine));
    try testing.expectEqual(@as(?model.ApprovalRule, .free), mine.approval_request.rule);
    try testing.expectEqualStrings("me-login", mine.approval_request.login.?);
    try testing.expectEqualStrings("gh run rerun 4242 --failed -R me/scratch as @me-login", mine.approval_request.summary);
    try r.git.finish();

    // Only the five commands, and nothing that names another repo: refused before anything runs.
    const refused = [_][]const u8{
        "{\"kind\":\"gh\",\"repo\":\"me/scratch\",\"args\":[\"pr\",\"merge\",\"12\"]}",
        "{\"kind\":\"gh\",\"repo\":\"me/scratch\",\"args\":[\"pr\",\"close\",\"12\",\"-R\",\"acme/widgets\"]}",
        "{\"kind\":\"gh\",\"repo\":\"me/scratch\",\"args\":[\"pr\",\"close\",\"https://github.com/acme/widgets/pull/12\"]}",
        "{\"kind\":\"gh\",\"repo\":\"me/scratch\",\"args\":[\"pr\",\"close\",\"--comment\"]}",
        "{\"kind\":\"gh\",\"repo\":\"me/scratch\",\"args\":[\"pr\",\"close\",\"-d\"]}",
        "{\"kind\":\"gh\",\"repo\":\"me/scratch\",\"args\":[\"workflow\",\"run\",\"ci.yml\",\"-F\",\"notes=@notes.md\"]}",
    };
    for (refused) |action| {
        var bad = approvalRequest(.gh, "me/scratch", action);
        const ref = (try r.check(sabaoth, &bad)) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(routing.Code.bad_input, ref.code);
        try testing.expect(std.mem.find(u8, ref.message, "pleroma_gh runs") != null);
    }
    try r.git.finish();
}

test "a pleroma_gh close that comments takes the comment rule too, and an API call that does a gh command the gh rule too" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try approvalsOn(&r, &env, "{\"repos\":{\"acme/*\":{\"gh\":\"free\",\"comment\":\"approve\",\"account\":\"work-login\"}}}");
    const Ruled = struct { args: []const u8, want: model.ApprovalRule };
    const closes = [_]Ruled{
        .{ .args = "\"pr\",\"close\",\"12\",\"--delete-branch\"", .want = .free },
        .{ .args = "\"run\",\"rerun\",\"4242\"", .want = .free },
        .{ .args = "\"pr\",\"close\",\"12\",\"--comment\",\"Superseded by #13.\"", .want = .approve },
        .{ .args = "\"pr\",\"close\",\"12\",\"--comment=bye\"", .want = .approve },
        .{ .args = "\"pr\",\"close\",\"-c\",\"bye\",\"12\"", .want = .approve },
        .{ .args = "\"pr\",\"close\",\"-dcbye\",\"12\"", .want = .approve },
    };
    for (closes) |k| {
        var c = approvalRequest(.gh, "acme/widgets", try std.fmt.allocPrint(r.a(), "{{\"kind\":\"gh\",\"repo\":\"acme/widgets\",\"args\":[{s}]}}", .{k.args}));
        try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &c));
        if (c.approval_request.rule != k.want) std.debug.print("{s}\n", .{k.args});
        try testing.expectEqual(@as(?model.ApprovalRule, k.want), c.approval_request.rule);
    }
    // The dialog ends with the comment, in full.
    var shown = approvalRequest(.gh, "acme/widgets", "{\"kind\":\"gh\",\"repo\":\"acme/widgets\",\"args\":[\"pr\",\"close\",\"12\",\"--comment\",\"Superseded by #13.\"]}");
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &shown));
    try testing.expect(std.mem.endsWith(u8, shown.approval_request.display, "\n\nSuperseded by #13."));

    // The API calls that do what the gh commands do take the stricter of the api and gh rules.
    try r.tmp.dir.writeFile(io, .{ .sub_path = "data/config.json", .data = "{\"approvals\":{\"repos\":{\"acme/*\":{\"api\":\"free\",\"gh\":\"approve\",\"account\":\"work-login\"}}}}" });
    const Call = struct { method: []const u8, path: []const u8, want: model.ApprovalRule };
    const calls = [_]Call{
        .{ .method = "POST", .path = "repos/acme/widgets/actions/runs/4242/rerun", .want = .approve },
        .{ .method = "POST", .path = "repos/acme/widgets/actions/runs/4242/rerun-failed-jobs", .want = .approve },
        .{ .method = "POST", .path = "repos/acme/widgets/actions/jobs/77/rerun", .want = .approve },
        .{ .method = "POST", .path = "repos/acme/widgets/actions/runs/4242/cancel", .want = .approve },
        .{ .method = "POST", .path = "repos/acme/widgets/actions/runs/4242/force-cancel", .want = .approve },
        .{ .method = "POST", .path = "repos/acme/widgets/actions/workflows/ci.yml/dispatches", .want = .approve },
        .{ .method = "PATCH", .path = "repos/acme/widgets/pulls/12", .want = .approve },
        .{ .method = "PUT", .path = "repos/acme/widgets/pulls/12/update-branch", .want = .approve },
        .{ .method = "POST", .path = "repos/acme/widgets/labels", .want = .free },
        .{ .method = "GET", .path = "repos/acme/widgets/actions/runs/4242", .want = .free },
    };
    for (calls) |k| {
        var c = approvalRequest(.api, "acme/widgets", try apiAction(&r, k.method, k.path, null));
        try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &c));
        if (c.approval_request.rule != k.want) std.debug.print("{s} {s}\n", .{ k.method, k.path });
        try testing.expectEqual(@as(?model.ApprovalRule, k.want), c.approval_request.rule);
    }
    // Closing a PR as an issue too. (GraphQL is the GitHub API's, which always asks.)
    var issue_close = approvalRequest(.api, "acme/widgets", "{\"kind\":\"api\",\"repo\":\"acme/widgets\",\"method\":\"PATCH\",\"path\":\"repos/acme/widgets/issues/12\",\"fields\":[{\"key\":\"state\",\"value\":\"closed\"}]}");
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &issue_close));
    try testing.expectEqual(@as(?model.ApprovalRule, .approve), issue_close.approval_request.rule);
    var issue_title = approvalRequest(.api, "acme/widgets", "{\"kind\":\"api\",\"repo\":\"acme/widgets\",\"method\":\"PATCH\",\"path\":\"repos/acme/widgets/issues/12\",\"fields\":[{\"key\":\"title\",\"value\":\"x\"}]}");
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &issue_title));
    try testing.expectEqual(@as(?model.ApprovalRule, .free), issue_title.approval_request.rule);
    // The api rule still holds when it is the stricter one.
    try r.tmp.dir.writeFile(io, .{ .sub_path = "data/config.json", .data = "{\"approvals\":{\"repos\":{\"acme/*\":{\"api\":\"approve\",\"gh\":\"free\",\"account\":\"work-login\"}}}}" });
    var strict = approvalRequest(.api, "acme/widgets", try apiAction(&r, "POST", "repos/acme/widgets/actions/runs/4242/rerun", null));
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &strict));
    try testing.expectEqual(@as(?model.ApprovalRule, .approve), strict.approval_request.rule);
    try r.git.finish();
}

test "a custom harness's Archon or Familiar isn't woken or resumed while approvals is on" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.srv.ok(.user, .{ .summon = .{ .name = "Iao", .goal = "g", .cwd = r.root, .agent = .custom, .harness = "copilot" } });
    try r.srv.ok(.user, .{ .sleep = .{ .archon = "iao" } });
    try r.srv.ok(sabaoth, .{ .spawn = .{ .slug = "bot", .agent = .custom, .harness = "codex" } });
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try approvalsOn(&r, &env, null);
    for ([_]bool{ false, true }) |fresh| {
        var w: core.Command = .{ .wake = .{ .archon = "Iao", .fresh = fresh } };
        try testing.expectEqualStrings("Approvals is on and copilot can't be gated.", try r.message(.user, &w));
        var rs: core.Command = .{ .@"resume" = .{ .familiar = "bot", .fresh = fresh } };
        try testing.expectEqualStrings("Approvals is on and codex can't be gated.", try r.message(sabaoth, &rs));
    }
    // Claude Code agents wake and resume as before.
    var sab: core.Command = .{ .wake = .{ .archon = "Sabaoth", .fresh = true } };
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(.user, &sab));
    var fam: core.Command = .{ .@"resume" = .{ .familiar = "fix-auth", .fresh = true } };
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &fam));
    // Allowed by config: woken and resumed.
    try r.tmp.dir.writeFile(io, .{ .sub_path = "data/config.json", .data = "{\"approvals\":{\"allow_ungated_harnesses\":true}}" });
    var w2: core.Command = .{ .wake = .{ .archon = "Iao" } };
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(.user, &w2));
    var rs2: core.Command = .{ .@"resume" = .{ .familiar = "bot" } };
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &rs2));
    try r.git.finish();
}

test "an approval request while requests are off is refused, and nothing runs" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try approvalsOn(&r, &env, "{\"requests\":false}");
    var c = approvalRequest(.comment, "acme/widgets", comment_action);
    c.approval_request.rule = .free;
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &c));
    try testing.expectEqualStrings("Requests are off on this machine: the user does GitHub actions by hand.", c.approval_request.refused.?);
    try testing.expectEqual(@as(?model.ApprovalRule, null), c.approval_request.rule);
    try r.git.finish();
}
