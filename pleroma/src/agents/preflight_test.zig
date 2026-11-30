//! The preflight against a real Hub, a tmpDir of fake home files, and a fake agy runner.

const std = @import("std");
const testing = std.testing;
const platform = @import("../platform.zig");
const config = @import("../config.zig");
const rt = @import("../rt.zig");
const core = @import("../core/core.zig");
const routing = @import("../core/routing.zig");
const kit = @import("../server/testkit.zig");
const run = @import("../rex/run.zig");
const pre = @import("preflight.zig");
const brief = @import("brief.zig");
const FakeGit = @import("git_test.zig").FakeGit;
const model = @import("../core/model.zig");
const state_mod = @import("../core/state.zig");

const gpa = testing.allocator;
const io = testing.io;
const sabaoth: routing.Caller = .{ .agent = "sabaoth" };
const git_exe = "C:\\fake\\git.exe";

const FakeAgy = struct {
    answer: []const u8 = "[]",
    code: u8 = 0,
    calls: std.atomic.Value(usize) = .init(0),

    fn runner(self: *FakeAgy) run.Runner {
        return .{ .ctx = self, .runFn = runFn };
    }

    fn runFn(ctx: ?*anyopaque, _: std.mem.Allocator, argv: []const []const u8, _: ?[]const u8, timeout_ms: u32) anyerror!run.Result {
        const self: *FakeAgy = @ptrCast(@alignCast(ctx.?));
        _ = self.calls.fetchAdd(1, .acq_rel);
        if (argv.len != 4 or !std.mem.eql(u8, argv[0], "C:\\fake\\agy.exe") or !std.mem.eql(u8, argv[1], "plugin") or timeout_ms != 5000) return error.BadArgv;
        return .{ .code = self.code, .stdout = self.answer, .stderr = "" };
    }

    fn count(self: *FakeAgy) usize {
        return self.calls.load(.acquire);
    }
};

const Rig = struct {
    srv: kit.TestServer = undefined,
    tmp: testing.TmpDir = undefined,
    arena_state: std.heap.ArenaAllocator = undefined,
    root: []const u8 = "",
    agy: FakeAgy = .{},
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
        for ([_][]const u8{ "sub", "inside", "outside", "home/.claude/projects/proj", "home/brain", "home/.claude/skills/i-have-adhd", "data/shared" }) |d| try r.tmp.dir.createDirPath(io, d);
        try r.tmp.dir.writeFile(io, .{ .sub_path = "home/.claude/skills/i-have-adhd/SKILL.md", .data = "# skill" });
        const homes: pre.Homes = .{
            .claude_json = try r.path("home/.claude.json"),
            .claude_projects = try r.path("home/.claude/projects"),
            .claude_skills = try r.path("home/.claude/skills"),
            .agy_settings = try r.path("home/agy-settings.json"),
            .agy_brain = try r.path("home/brain"),
            .aeon_homes = try r.path("home/projects/pleroma-aeons"),
        };
        r.pf = pre.Preflight.init(gpa, homes, try r.path("data"), "C:\\fake\\agy.exe", r.agy.runner(), .{});
        r.pf.git = .{ .runner = r.git.runner(), .exe = git_exe };
        if (billing) {
            try r.srv.startOpts(.{ .billing_data = try r.path("data") });
            r.pf.billing = &r.srv.billing_module;
        } else try r.srv.start();
        // Sabaoth works in the tmp root.
        try r.srv.ok(.user, .{ .summon = .{ .name = "Sabaoth", .goal = "g", .cwd = r.root } });
        try r.srv.ok(sabaoth, .{ .spawn = .{ .slug = "fix-auth", .agent = .claude } });
        try r.srv.ok(sabaoth, .{ .spawn = .{ .slug = "tests", .agent = .agy } });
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

    fn trustAgy(r: *Rig, dir: []const u8) !void {
        const text = try std.fmt.allocPrint(r.a(), "{{\"trustedWorkspaces\":[{s}]}}", .{try r.quoted(dir)});
        try r.tmp.dir.writeFile(io, .{ .sub_path = "home/agy-settings.json", .data = text });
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

test "agy spawn needs trust and the plugin" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const sub = try r.path("sub");
    var c: core.Command = .{ .spawn = .{ .slug = "x", .agent = .agy, .cwd = "sub" } };
    try testing.expectEqualStrings(try std.fmt.allocPrint(r.a(), "agy hasn't trusted {s} yet. Ask the user to open agy there once and trust the folder, then spawn again.", .{sub}), try r.message(sabaoth, &c));

    try r.trustAgy(sub);
    const no_answer = "The Pleroma agy plugin isn't installed. Ask the user to run pleroma agy-plugin --install, then spawn again.";
    try testing.expectEqualStrings(no_answer, try r.message(sabaoth, &c));
    try testing.expectEqual(@as(usize, 0), r.agy.count());

    r.pf.refreshPlugin();
    try testing.expectEqualStrings(
        "The Pleroma agy plugin isn't installed (checked 0 s ago). Ask the user to run pleroma agy-plugin --install, then spawn again.",
        try r.message(sabaoth, &c),
    );

    r.agy.answer = "[{\"name\":\"pleroma\"}]";
    r.pf.refreshPlugin();
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &c));
    try testing.expectEqual(@as(usize, 2), r.agy.count());

    // A failed listing counts as not installed.
    r.agy.code = 1;
    r.pf.refreshPlugin();
    try testing.expect(std.mem.indexOf(u8, try r.message(sabaoth, &c), "isn't installed (checked") != null);
}

test "agy summon needs agy trust and plugin, not Claude trust or i-have-adhd" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.tmp.dir.deleteFile(io, "home/.claude/skills/i-have-adhd/SKILL.md");
    const sub = try r.path("sub");
    var c: core.Command = .{ .summon = .{ .goal = "g", .cwd = sub, .agent = .agy, .level = .xhigh } };
    try testing.expectEqualStrings(try std.fmt.allocPrint(r.a(), "agy hasn't trusted {s} yet. Open agy there once and trust the folder, then summon again.", .{sub}), try r.message(.user, &c));

    try r.trustAgy(sub);
    try testing.expectEqualStrings("The Pleroma agy plugin isn't installed. Run pleroma agy-plugin --install, then summon again.", try r.message(.user, &c));

    r.agy.answer = "[{\"name\":\"pleroma\"}]";
    r.pf.refreshPlugin();
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(.user, &c));
    try testing.expectEqualStrings(sub, c.summon.cwd);
}

test "a refusal pokes the refresher" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.trustAgy(try r.path("sub"));
    try r.pf.start();
    var waited: u32 = 0;
    while (r.agy.count() < 1 and waited < 2000) : (waited += 10) try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    try testing.expect(r.agy.count() >= 1);
    // Let the first listing's answer land, then refuse.
    try std.Io.sleep(io, .fromMilliseconds(50), .awake);
    const before = r.agy.count();
    var c: core.Command = .{ .spawn = .{ .slug = "x", .agent = .agy, .cwd = "sub" } };
    _ = try r.message(sabaoth, &c);
    waited = 0;
    while (r.agy.count() <= before and waited < 1000) : (waited += 10) try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    try testing.expect(r.agy.count() > before);
    r.pf.stop();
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

    try r.srv.ok(.{ .agent = "sabaoth/tests" }, .{ .bind_conversation = .{ .conversation_id = "c-1" } });
    var e: core.Command = .{ .@"resume" = .{ .familiar = "tests" } };
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &e));
    try testing.expect(e.@"resume".fresh);
    try r.tmp.dir.createDirPath(io, "home/brain/c-1");
    var f: core.Command = .{ .@"resume" = .{ .familiar = "tests" } };
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &f));
    try testing.expect(!f.@"resume".fresh);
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

    // Off: not wired, and wired but off. An agy spawn is refused too, before core's own text.
    const wired = r.pf.billing;
    r.pf.billing = null;
    var unwired = apiSpawn(.claude);
    try expectOff(&r, &unwired);
    r.pf.billing = wired;
    var off = apiSpawn(.claude);
    try expectOff(&r, &off);
    var off_agy = apiSpawn(.agy);
    try expectOff(&r, &off_agy);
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

    // An agy spawn is left to core, which refuses it with its own text.
    try r.trustAgy(r.root);
    r.agy.answer = "[{\"name\":\"pleroma\"}]";
    r.pf.refreshPlugin();
    var on_agy = apiSpawn(.agy);
    try testing.expectEqual(@as(?routing.Refusal, null), try r.check(sabaoth, &on_agy));
    try testing.expectEqual(@as(?[]const u8, null), on_agy.spawn.api_unavailable);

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

test "homesFromEnv builds the six paths" {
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
        try testing.expectEqualStrings("C:\\Users\\alice\\.gemini\\antigravity-cli\\settings.json", h.agy_settings);
        try testing.expectEqualStrings("C:\\Users\\alice\\.gemini\\antigravity-cli\\brain", h.agy_brain);
        try testing.expectEqualStrings("C:\\Users\\alice\\projects\\pleroma-aeons", h.aeon_homes);
    } else {
        try env.put("HOME", "/Users/alice");
        const h = try pre.homesFromEnv(arena_state.allocator(), &env);
        try testing.expectEqualStrings("/Users/alice/.claude.json", h.claude_json);
        try testing.expectEqualStrings("/Users/alice/.claude/projects", h.claude_projects);
        try testing.expectEqualStrings("/Users/alice/.claude/skills", h.claude_skills);
        try testing.expectEqualStrings("/Users/alice/.gemini/antigravity-cli/settings.json", h.agy_settings);
        try testing.expectEqualStrings("/Users/alice/.gemini/antigravity-cli/brain", h.agy_brain);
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
