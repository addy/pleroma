//! pleroma doctor on a fake runner and a temporary home.

const std = @import("std");
const testing = std.testing;
const platform = @import("../platform.zig");
const config = @import("../config.zig");
const run = @import("../rex/run.zig");
const doctor = @import("doctor.zig");

const gpa = testing.allocator;
const io = testing.io;

const Fake = struct {
    /// Exes (by name) whose run fails with FileNotFound / Timeout.
    missing: []const []const u8 = &.{},
    hanging: []const []const u8 = &.{},
    git_out: []const u8 = "git version 2.51.0.windows.2\n",
    gh_out: []const u8 = "gh version 2.63.0 (2025-01-08)\nhttps://github.com/cli/cli/releases/tag/v2.63.0\n",
    rex_out: []const u8 = "rex 0.1.0-preview.25\napi: revision 24\n",
    runs: usize = 0,
    wrong_deadline: usize = 0,

    fn runner(self: *Fake) run.Runner {
        return .{ .ctx = self, .runFn = runFn };
    }

    fn named(list: []const []const u8, exe: []const u8) bool {
        for (list) |n| if (std.mem.eql(u8, n, exe)) return true;
        return false;
    }

    fn runFn(ctx: ?*anyopaque, _: std.mem.Allocator, argv: []const []const u8, _: ?[]const u8, timeout_ms: u32) anyerror!run.Result {
        const self: *Fake = @ptrCast(@alignCast(ctx.?));
        self.runs += 1;
        if (timeout_ms != 10_000) self.wrong_deadline += 1;
        const exe = argv[0];
        if (named(self.missing, exe)) return error.FileNotFound;
        if (named(self.hanging, exe)) return error.Timeout;
        const out: []const u8 = if (std.mem.eql(u8, exe, "C:\\fake\\rex.com")) self.rex_out else if (std.mem.eql(u8, exe, "C:\\fake\\claude.exe")) "2.1.0 (Claude Code)\n" else if (std.mem.eql(u8, exe, "C:\\fake\\git.exe")) self.git_out else if (std.mem.eql(u8, exe, "C:\\fake\\gh.exe")) self.gh_out else if (std.mem.eql(u8, exe, "zig")) "0.17.1\n" else "1.3.0\n";
        return .{ .code = 0, .stdout = out, .stderr = "" };
    }
};

const Rig = struct {
    tmp: testing.TmpDir = undefined,
    arena_state: std.heap.ArenaAllocator = undefined,
    root: []const u8 = "",
    cwd: []const u8 = "",
    fake: Fake = .{},
    serve_answers: bool = true,
    keys_running: bool = true,
    keys_supported: bool = true,
    archon_skill: []const u8 = "",
    harnesses: []const config.HarnessSpec = &.{},
    ui: config.UiConfig = .{},
    ui_exe: ?[]const u8 = null,
    /// The data folder doctor reads: <root>\data, which init doesn't create.
    data: []const u8 = "",
    /// 2026-11-27 18:40 UTC, in November at the rig's offset of 0.
    now_ms: i64 = 1795804800000,
    env: ?*const std.process.Environ.Map = null,
    /// 2026-11-27 18:40 UTC: a healthy pool with a key from the environment.
    qrng: doctor.Qrng = .{ .key = .env, .pool = .{ .status = .{ .bytes = 4096, .last_refill_ms = 1795804800000, .requests_today = 1, .requests_this_month = 3 } } },

    fn init(r: *Rig, ini: []const u8, skill: bool) !void {
        r.* = .{};
        r.arena_state = .init(gpa);
        r.tmp = testing.tmpDir(.{});
        r.root = try r.tmp.dir.realPathFileAlloc(io, ".", r.a());
        for ([_][]const u8{ "home", "local/Superlogical/Rex", "work", "other" }) |d| try r.tmp.dir.createDirPath(io, d);
        r.cwd = try std.fs.path.join(r.a(), &.{ r.root, "work" });
        r.data = try std.fs.path.join(r.a(), &.{ r.root, "data" });
        const q = try std.json.Stringify.valueAlloc(r.a(), r.cwd, .{});
        const qp = try std.json.Stringify.valueAlloc(r.a(), try std.fs.path.join(r.a(), &.{ r.root, "home", "projects" }), .{});
        try r.tmp.dir.writeFile(io, .{ .sub_path = "home/.claude.json", .data = try std.fmt.allocPrint(r.a(), "{{\"projects\":{{{s}:{{\"hasTrustDialogAccepted\":true}},{s}:{{\"hasTrustDialogAccepted\":true}}}}}}", .{ q, qp }) });
        try r.tmp.dir.writeFile(io, .{ .sub_path = "local/Superlogical/Rex/config.ini", .data = ini });
        if (skill) {
            try r.tmp.dir.createDirPath(io, "home/.claude/skills/i-have-adhd");
            try r.tmp.dir.writeFile(io, .{ .sub_path = "home/.claude/skills/i-have-adhd/SKILL.md", .data = "# skill" });
        }
    }

    fn deinit(r: *Rig) void {
        r.tmp.cleanup();
        r.arena_state.deinit();
    }

    fn a(r: *Rig) std.mem.Allocator {
        return r.arena_state.allocator();
    }

    fn checks(r: *Rig, cwd: []const u8) ![]const doctor.Check {
        return doctor.checks(r.a(), .{
            .runner = r.fake.runner(),
            .home = try std.fs.path.join(r.a(), &.{ r.root, "home" }),
            .local_app_data = try std.fs.path.join(r.a(), &.{ r.root, "local" }),
            .cwd = cwd,
            .rex = "C:\\fake\\rex.com",
            .claude = "C:\\fake\\claude.exe",
            .git = "C:\\fake\\git.exe",
            .gh = "C:\\fake\\gh.exe",
            .data = r.data,
            .serve_answers = r.serve_answers,
            .keys_running = r.keys_running,
            .keys_supported = r.keys_supported,
            .archon_skill = r.archon_skill,
            .harnesses = r.harnesses,
            .env = r.env,
            .ui = r.ui,
            .ui_exe = r.ui_exe,
            .qrng = r.qrng,
            .now_ms = r.now_ms,
        });
    }

    fn find(list: []const doctor.Check, name: []const u8) !doctor.Check {
        for (list) |c| if (std.mem.eql(u8, c.name, name)) return c;
        return error.NoSuchCheck;
    }
};

test "every check passes on a healthy machine (no skill required by default)" {
    var r: Rig = undefined;
    try r.init("[client]\nremote_control = true # on\n", false);
    defer r.deinit();
    const list = try r.checks(r.cwd);
    const names = [_][]const u8{ "rex", "claude", "remote control", "zig", "bun", "claude trust", "git", "aeon home", "qrng key", "qrng pool", "ui", "api billing", "approvals", "serve", "keys" };
    try testing.expectEqual(names.len, list.len);
    for (names, list) |n, c| {
        try testing.expectEqualStrings(n, c.name);
        try testing.expectEqual(doctor.Status.ok, c.status);
    }
    try testing.expectEqualStrings("rex 0.1.0-preview.25 (api revision 24)", list[0].detail);
    try testing.expect(!doctor.anyFailed(list));
    const text = try doctor.formatText(r.a(), list);
    try testing.expect(std.mem.startsWith(u8, text, "ok   rex: rex 0.1.0-preview.25 (api revision 24)\nok   claude: 2.1.0 (Claude Code)\n"));
    const json = try doctor.formatJson(r.a(), list);
    try testing.expect(std.mem.startsWith(u8, json, "{\"checks\":[{\"name\":\"rex\",\"status\":\"ok\",\"detail\":\"rex 0.1.0-preview.25 (api revision 24)\"},"));
    try testing.expectEqual(@as(usize, 0), r.fake.wrong_deadline);
}

test "zero agents found fails with clear harness guidance; custom harness alone passes and skips claude trust" {
    var r: Rig = undefined;
    try r.init("[client]\nremote_control = true\n", false);
    defer r.deinit();
    r.fake.missing = &.{"C:\\fake\\claude.exe"};
    const list = try r.checks(r.cwd);
    try testing.expect(doctor.anyFailed(list));
    const ag = try Rig.find(list, "agents");
    try testing.expectEqual(doctor.Status.fail, ag.status);
    try testing.expect(std.mem.find(u8, ag.detail, "pleroma harness add copilot") != null);
    try testing.expectEqual(@as(usize, 0), r.fake.wrong_deadline);

    // With a working custom harness on PATH, zero builtins still passes and claude trust is skipped.
    try r.tmp.dir.createDirPath(io, "bin");
    const bin_leaf = if (platform.is_windows) "bin/copilot.exe" else "bin/copilot";
    try r.tmp.dir.writeFile(io, .{ .sub_path = bin_leaf, .data = "fake" });
    if (!platform.is_windows) {
        const pz = try r.a().dupeSentinel(u8, try std.fs.path.join(r.a(), &.{ r.root, bin_leaf }), 0);
        _ = std.c.chmod(pz.ptr, 0o755);
    }
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("PATH", try std.fs.path.join(r.a(), &.{ r.root, "bin" }));
    r.env = &env;
    r.harnesses = &.{config.findPreset("copilot").?};
    const list2 = try r.checks(r.cwd);
    try testing.expect(!doctor.anyFailed(list2));
    try testing.expectEqual(doctor.Status.ok, (try Rig.find(list2, "claude")).status);
    try testing.expectEqualStrings("not installed — optional", (try Rig.find(list2, "claude")).detail);
    try testing.expectError(error.NoSuchCheck, Rig.find(list2, "claude trust"));
    try testing.expectEqual(doctor.Status.ok, (try Rig.find(list2, "harness copilot")).status);
}

test "remote control reads [client] only, and is off by default" {
    const cases = [_]struct { ini: []const u8, on: bool }{
        .{ .ini = "", .on = false },
        .{ .ini = "[server]\nremote_control = true\n", .on = false },
        .{ .ini = "[client]\nremote_control = true\n", .on = true },
        .{ .ini = "[client]\nremote_control = true\nremote_control = false\n", .on = false },
        .{ .ini = "client.remote_control = true\n[server]\nx = 1\n", .on = true },
        .{ .ini = "[*]\nclient.remote_control = true ; yes\n", .on = true },
        .{ .ini = "[client]\n# remote_control = true\n", .on = false },
    };
    for (cases) |c| {
        var r: Rig = undefined;
        try r.init(c.ini, false);
        defer r.deinit();
        const rc = try Rig.find(try r.checks(r.cwd), "remote control");
        try testing.expectEqual(if (c.on) doctor.Status.ok else doctor.Status.warn, rc.status);
        if (!c.on) try testing.expect(std.mem.startsWith(u8, rc.detail, "off: a jump focuses the tab"));
    }
}

test "configured archon_skill fails when missing and passes when installed" {
    var r: Rig = undefined;
    try r.init("", false);
    defer r.deinit();
    r.archon_skill = "i-have-adhd";
    const list = try r.checks(r.cwd);
    const c = try Rig.find(list, "i-have-adhd");
    try testing.expectEqual(doctor.Status.fail, c.status);
    try testing.expect(std.mem.startsWith(u8, c.detail, "Archons start with /i-have-adhd"));
    try testing.expect(doctor.anyFailed(list));
    // A project skill counts.
    try r.tmp.dir.createDirPath(io, "work/.claude/skills/i-have-adhd");
    try r.tmp.dir.writeFile(io, .{ .sub_path = "work/.claude/skills/i-have-adhd/SKILL.md", .data = "x" });
    try testing.expectEqual(doctor.Status.ok, (try Rig.find(try r.checks(r.cwd), "i-have-adhd")).status);
}

test "trust is checked for the given folder" {
    var r: Rig = undefined;
    try r.init("", false);
    defer r.deinit();
    const other = try std.fs.path.join(r.a(), &.{ r.root, "other" });
    const list = try r.checks(other);
    const c = try Rig.find(list, "claude trust");
    try testing.expectEqual(doctor.Status.warn, c.status);
    try testing.expectEqualStrings(try std.fmt.allocPrint(r.a(), "Claude doesn't trust {s}: summons and Claude spawns there are refused until you open claude there once and accept", .{other}), c.detail);
    const inside = try std.fs.path.join(r.a(), &.{ r.cwd, "deeper" });
    try testing.expectEqual(doctor.Status.ok, (try Rig.find(try r.checks(inside), "claude trust")).status);
}

test "the api revision is its digits only" {
    var r: Rig = undefined;
    try r.init("", false);
    defer r.deinit();
    r.fake.rex_out = "rex 0.1.0-preview.25\napi: revision 24 (supports 0 to 24)\n";
    const c = try Rig.find(try r.checks(r.cwd), "rex");
    try testing.expectEqual(doctor.Status.ok, c.status);
    try testing.expectEqualStrings("rex 0.1.0-preview.25 (api revision 24)", c.detail);
    r.fake.rex_out = "rex 0.1.0\napi: revision unknown\n";
    try testing.expectEqualStrings("rex 0.1.0", (try Rig.find(try r.checks(r.cwd), "rex")).detail);
}

test "doctor ends with serve and keys, and reports macOS keys as ok" {
    var r: Rig = undefined;
    try r.init("", false);
    defer r.deinit();
    r.serve_answers = false;
    r.keys_running = false;
    var list = try r.checks(r.cwd);
    const serve_c = try Rig.find(list, "serve");
    try testing.expectEqual(doctor.Status.warn, serve_c.status);
    try testing.expectEqualStrings(try std.fmt.allocPrint(r.a(), "not running for {s}: pleroma up starts it", .{r.data}), serve_c.detail);
    const keys_c = try Rig.find(list, "keys");
    try testing.expectEqual(doctor.Status.warn, keys_c.status);
    try testing.expectEqualStrings("not running: Ctrl+Shift+J does nothing until pleroma up starts it", keys_c.detail);
    try testing.expect(!doctor.anyFailed(list));

    r.serve_answers = true;
    r.keys_running = true;
    list = try r.checks(r.cwd);
    try testing.expectEqual(doctor.Status.ok, (try Rig.find(list, "serve")).status);
    try testing.expectEqualStrings(try std.fmt.allocPrint(r.a(), "answers for {s}", .{r.data}), (try Rig.find(list, "serve")).detail);
    try testing.expectEqual(doctor.Status.ok, (try Rig.find(list, "keys")).status);
    try testing.expectEqualStrings("running", (try Rig.find(list, "keys")).detail);

    r.keys_running = false;
    r.keys_supported = false;
    list = try r.checks(r.cwd);
    const mac_keys = try Rig.find(list, "keys");
    try testing.expectEqual(doctor.Status.ok, mac_keys.status);
    try testing.expect(std.mem.find(u8, mac_keys.detail, "not used on macOS") != null);
}

test "the qrng lines: missing key is ok (OS CSPRNG), never a fail" {
    var r: Rig = undefined;
    try r.init("[client]\nremote_control = true\n", false);
    defer r.deinit();
    const Case = struct { q: doctor.Qrng, key: []const u8, key_status: doctor.Status, pool: []const u8, pool_status: doctor.Status };
    const cases = [_]Case{
        .{ .q = r.qrng, .key = "present (env)", .key_status = .ok, .pool = "4096 of 32768 bytes, last refill 2026-11-27 18:40", .pool_status = .ok },
        .{ .q = .{ .key = .file, .pool = .{ .status = .{ .bytes = 0, .last_refill_ms = null, .requests_today = 0, .requests_this_month = 0 } } }, .key = "present (file)", .key_status = .ok, .pool = "0 of 32768 bytes, last refill never", .pool_status = .ok },
        .{ .q = .{ .key = .none, .pool = .missing }, .key = "not configured (using OS CSPRNG; optional ANU key in PLEROMA_ANU_QRNG_KEY or <data>/anu-qrng.key)", .key_status = .ok, .pool = "0 of 32768 bytes, last refill never", .pool_status = .ok },
        .{ .q = .{ .key = .unreadable, .pool = .corrupt }, .key = "anu-qrng.key can't be read: os_fallback", .key_status = .warn, .pool = "qrng-pool.bin is corrupt: serve starts it empty", .pool_status = .warn },
        .{ .q = .{ .key = .none, .pool = .unreadable, .utc_offset_min = -360 }, .key = "not configured (using OS CSPRNG; optional ANU key in PLEROMA_ANU_QRNG_KEY or <data>/anu-qrng.key)", .key_status = .ok, .pool = "qrng-pool.bin can't be read", .pool_status = .warn },
    };
    for (cases) |c| {
        r.qrng = c.q;
        const list = try r.checks(r.cwd);
        const key = try Rig.find(list, "qrng key");
        try testing.expectEqualStrings(c.key, key.detail);
        try testing.expectEqual(c.key_status, key.status);
        const pool = try Rig.find(list, "qrng pool");
        try testing.expectEqualStrings(c.pool, pool.detail);
        try testing.expectEqual(c.pool_status, pool.status);
        try testing.expect(!doctor.anyFailed(list));
    }
    r.qrng.pool = .{ .status = .{ .bytes = 1, .last_refill_ms = 1795804800000, .requests_today = 1, .requests_this_month = 1 } };
    r.qrng.utc_offset_min = -360;
    try testing.expectEqualStrings("1 of 32768 bytes, last refill 2026-11-27 12:40", (try Rig.find(try r.checks(r.cwd), "qrng pool")).detail);
}

test "doctor never prints the key" {
    var r: Rig = undefined;
    try r.init("", false);
    defer r.deinit();
    const canary = "CANARY-KEY-DO-NOT-LEAK-doctor";
    try r.tmp.dir.createDirPath(io, "data");
    try r.tmp.dir.writeFile(io, .{ .sub_path = "data/anu-qrng.key", .data = canary ++ "\n" });
    const data = try std.fs.path.join(r.a(), &.{ r.root, "data" });
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();

    r.qrng = doctor.readQrng(r.a(), &env, data, 0);
    try testing.expectEqual(doctor.Qrng.KeyState.file, r.qrng.key);
    try testing.expect(r.qrng.pool == .missing);
    for ([_]bool{ false, true }) |from_env| {
        if (from_env) {
            try env.put("PLEROMA_ANU_QRNG_KEY", canary);
            r.qrng = doctor.readQrng(r.a(), &env, data, 0);
            try testing.expectEqual(doctor.Qrng.KeyState.env, r.qrng.key);
        }
        const list = try r.checks(r.cwd);
        for ([_][]const u8{ try doctor.formatText(r.a(), list), try doctor.formatJson(r.a(), list) }) |out| {
            try testing.expect(std.mem.find(u8, out, canary) == null);
            try testing.expect(std.mem.find(u8, out, "qrng key") != null);
        }
    }
}

test "doctor ui check is always ok across core-only, bundled, custom, and headless modes" {
    var r: Rig = undefined;
    try r.init("[client]\nremote_control = true\n", false);
    defer r.deinit();

    // auto without bundled exe -> core-only
    r.ui = .{ .mode = .auto };
    r.ui_exe = null;
    var u = try Rig.find(try r.checks(r.cwd), "ui");
    try testing.expectEqual(doctor.Status.ok, u.status);
    try testing.expectEqualStrings("core-only (optional: build ui/ or run 'pleroma ui set <cmd>')", u.detail);

    // auto with bundled exe
    r.ui_exe = "/usr/local/bin/pleroma-ui";
    u = try Rig.find(try r.checks(r.cwd), "ui");
    try testing.expectEqual(doctor.Status.ok, u.status);
    try testing.expectEqualStrings("bundled pleroma-ui (/usr/local/bin/pleroma-ui)", u.detail);

    // custom command without and with web_dir
    r.ui = .{ .mode = .command, .command = &.{ "ladybird-rex", "--url", "{ui_url}" } };
    u = try Rig.find(try r.checks(r.cwd), "ui");
    try testing.expectEqual(doctor.Status.ok, u.status);
    try testing.expectEqualStrings("custom (ladybird-rex)", u.detail);

    r.ui.web_dir = "/srv/pleroma-web";
    u = try Rig.find(try r.checks(r.cwd), "ui");
    try testing.expectEqual(doctor.Status.ok, u.status);
    try testing.expectEqualStrings("custom (ladybird-rex), web_dir /srv/pleroma-web", u.detail);

    // headless none
    r.ui = .{ .mode = .none };
    u = try Rig.find(try r.checks(r.cwd), "ui");
    try testing.expectEqual(doctor.Status.ok, u.status);
    try testing.expectEqualStrings("disabled (headless)", u.detail);
}

test "the API lines: off, on, used up, and never the key" {
    var r: Rig = undefined;
    try r.init("", true);
    defer r.deinit();
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    r.env = &env;

    // Off: one line, with no folder to read.
    var list = try r.checks(r.cwd);
    var c = try Rig.find(list, "api billing");
    try testing.expectEqual(doctor.Status.ok, c.status);
    try testing.expectEqualStrings("off", c.detail);
    try testing.expectError(error.NoSuchCheck, Rig.find(list, "api key"));
    try testing.expectError(error.NoSuchCheck, Rig.find(list, "api budget"));
    // The API lines come before serve's.
    try testing.expectEqualStrings("api billing", list[11].name);

    // On, with a canary key and $12.40 spent in the rig's month (and some in another).
    const canary = "CANARY-KEY-DO-NOT-LEAK-doctor-api";
    try r.tmp.dir.createDirPath(io, "data");
    try r.tmp.dir.writeFile(io, .{ .sub_path = "data/config.json", .data = "{\"api_billing\":{\"enabled\":true}}" });
    try r.tmp.dir.writeFile(io, .{ .sub_path = "data/anthropic-api.key", .data = canary ++ "\n" });
    try r.tmp.dir.writeFile(io, .{ .sub_path = "data/api-spend.json", .data = "{\"v\":1,\"months\":[{\"month\":\"2026-10\",\"spent_musd\":99000000},{\"month\":\"2026-11\",\"spent_musd\":12400000}],\"agents\":[]}" });
    list = try r.checks(r.cwd);
    const want = [_][2][]const u8{ .{ "api billing", "on (config.json)" }, .{ "api key", "found" }, .{ "api budget", "$12.40 of $100 (November)" } };
    for (want, 11..) |w, i| {
        try testing.expectEqualStrings(w[0], list[i].name);
        try testing.expectEqual(doctor.Status.ok, list[i].status);
        try testing.expectEqualStrings(w[1], list[i].detail);
    }
    try testing.expectEqualStrings("approvals", list[14].name);
    try testing.expectEqualStrings("serve", list[15].name);
    for ([_][]const u8{ try doctor.formatText(r.a(), list), try doctor.formatJson(r.a(), list) }) |out| {
        try testing.expect(std.mem.find(u8, out, "CANARY") == null);
        try testing.expect(std.mem.find(u8, out, "api key") != null);
    }

    // The environment's override is named.
    try env.put("PLEROMA_API_BILLING", "1");
    try testing.expectEqualStrings("on (PLEROMA_API_BILLING)", (try Rig.find(try r.checks(r.cwd), "api billing")).detail);
    try env.put("PLEROMA_API_BILLING", "0");
    try testing.expectEqualStrings("off", (try Rig.find(try r.checks(r.cwd), "api billing")).detail);
    _ = env.swapRemove("PLEROMA_API_BILLING");

    // Used up.
    try r.tmp.dir.writeFile(io, .{ .sub_path = "data/api-spend.json", .data = "{\"v\":1,\"months\":[{\"month\":\"2026-11\",\"spent_musd\":100400000}],\"agents\":[]}" });
    c = try Rig.find(try r.checks(r.cwd), "api budget");
    try testing.expectEqual(doctor.Status.warn, c.status);
    try testing.expectEqualStrings("$100.40 of $100 (November): used up, so API Familiars move to the subscription", c.detail);

    // No key: the path to put one in.
    try r.tmp.dir.deleteFile(io, "data/anthropic-api.key");
    c = try Rig.find(try r.checks(r.cwd), "api key");
    try testing.expectEqual(doctor.Status.warn, c.status);
    const key_path = try std.fs.path.join(r.a(), &.{ r.data, "anthropic-api.key" });
    try testing.expectEqualStrings(try std.fmt.allocPrint(r.a(), "not set: create a key in the Claude Console with Scope set to a workspace, and put it in {s}", .{key_path}), c.detail);

    // A corrupt tally.
    try r.tmp.dir.writeFile(io, .{ .sub_path = "data/api-spend.json", .data = "{\"v\":1,\"months\":[{\"month\":\"Nov\"}]}" });
    c = try Rig.find(try r.checks(r.cwd), "api budget");
    try testing.expectEqual(doctor.Status.warn, c.status);
    const spend_path = try std.fs.path.join(r.a(), &.{ r.data, "api-spend.json" });
    try testing.expectEqualStrings(try std.fmt.allocPrint(r.a(), "{s} can't be read; serve keeps it as api-spend.json.bad and starts from $0", .{spend_path}), c.detail);

    // A config.json problem.
    try r.tmp.dir.writeFile(io, .{ .sub_path = "data/config.json", .data = "{\"api_billing\":true}" });
    list = try r.checks(r.cwd);
    c = try Rig.find(list, "api billing");
    try testing.expectEqual(doctor.Status.warn, c.status);
    try testing.expect(std.mem.find(u8, c.detail, "api_billing in ") != null);
    try testing.expect(!doctor.anyFailed(list));
}

test "git is checked" {
    var r: Rig = undefined;
    try r.init("", true);
    defer r.deinit();
    const ok = try Rig.find(try r.checks(r.cwd), "git");
    try testing.expectEqual(doctor.Status.ok, ok.status);
    try testing.expectEqualStrings("git version 2.51.0.windows.2", ok.detail);
    r.fake.missing = &.{"C:\\fake\\git.exe"};
    const warn = try Rig.find(try r.checks(r.cwd), "git");
    try testing.expectEqual(doctor.Status.warn, warn.status);
    try testing.expectEqualStrings("review spawns are refused until git runs (git not found: C:\\fake\\git.exe; set PLEROMA_GIT)", warn.detail);
}

test "Horos's home: not in a git repo, and trusted" {
    var r: Rig = undefined;
    try r.init("", true);
    defer r.deinit();
    const projects = try std.fs.path.join(r.a(), &.{ r.root, "home", "projects" });
    const horos = try std.fs.path.join(r.a(), &.{ projects, "pleroma-aeons", "horos" });
    // a .git above it, inside the home: fail
    try r.tmp.dir.createDirPath(io, "home/projects/.git");
    const bad = try Rig.find(try r.checks(r.cwd), "aeon home");
    try testing.expectEqual(doctor.Status.fail, bad.status);
    try testing.expectEqualStrings(try std.fmt.allocPrint(r.a(), "{s} is inside the git repo at {s}, where Claude asks to trust a new folder, so Horos couldn't start. Horos's home must not be in a git repo.", .{ horos, projects }), bad.detail);
    try r.tmp.dir.deleteDir(io, "home/projects/.git");
    // trusted, not made yet
    const fresh = try Rig.find(try r.checks(r.cwd), "aeon home");
    try testing.expectEqual(doctor.Status.ok, fresh.status);
    try testing.expectEqualStrings(try std.fmt.allocPrint(r.a(), "{s} (made at the first review)", .{horos}), fresh.detail);
    // made
    try r.tmp.dir.createDirPath(io, "home/projects/pleroma-aeons/horos");
    const made = try Rig.find(try r.checks(r.cwd), "aeon home");
    try testing.expectEqual(doctor.Status.ok, made.status);
    try testing.expectEqualStrings(horos, made.detail);
    // no trust
    const q = try std.json.Stringify.valueAlloc(r.a(), r.cwd, .{});
    try r.tmp.dir.writeFile(io, .{ .sub_path = "home/.claude.json", .data = try std.fmt.allocPrint(r.a(), "{{\"projects\":{{{s}:{{\"hasTrustDialogAccepted\":true}}}}}}", .{q}) });
    const warn = try Rig.find(try r.checks(r.cwd), "aeon home");
    try testing.expectEqual(doctor.Status.warn, warn.status);
    try testing.expectEqualStrings(try std.fmt.allocPrint(r.a(), "Claude doesn't trust {s}: the first review is refused until you open Claude Code there once and accept", .{horos}), warn.detail);
}

/// Every check named name, in order.
fn checksNamed(arena: std.mem.Allocator, list: []const doctor.Check, name: []const u8) ![]const doctor.Check {
    var out: std.ArrayList(doctor.Check) = .empty;
    for (list) |c| if (std.mem.eql(u8, c.name, name)) try out.append(arena, c);
    return out.items;
}

test "the approvals lines: off, on with rules, a config problem, and gh missing" {
    var r: Rig = undefined;
    try r.init("", true);
    defer r.deinit();

    // Off: one line, and gh is not run.
    var list = try r.checks(r.cwd);
    var c = try Rig.find(list, "approvals");
    try testing.expectEqual(doctor.Status.ok, c.status);
    try testing.expectEqualStrings("off", c.detail);
    try testing.expectError(error.NoSuchCheck, Rig.find(list, "gh"));
    try testing.expectEqualStrings("api billing", list[11].name);
    try testing.expectEqualStrings("approvals", list[12].name);
    try testing.expectEqualStrings("serve", list[13].name);

    // On with two rules: the count, then gh's path and version.
    try r.tmp.dir.createDirPath(io, "data");
    try r.tmp.dir.writeFile(io, .{ .sub_path = "data/approvals.on", .data = "on\n" });
    try r.tmp.dir.writeFile(io, .{ .sub_path = "data/config.json", .data = "{\"approvals\":{\"repos\":{\"acme/*\":{\"merge\":\"approve\"},\"me/scratch\":{\"push\":\"free\"}}}}" });
    list = try r.checks(r.cwd);
    var found = try checksNamed(r.a(), list, "approvals");
    try testing.expectEqual(@as(usize, 1), found.len);
    try testing.expectEqual(doctor.Status.ok, found[0].status);
    try testing.expectEqualStrings("on (2 repo rules)", found[0].detail);
    c = try Rig.find(list, "gh");
    try testing.expectEqual(doctor.Status.ok, c.status);
    try testing.expectEqualStrings("C:\\fake\\gh.exe (2.63.0)", c.detail);
    try testing.expectEqualStrings("approvals", list[12].name);
    try testing.expectEqualStrings("gh", list[13].name);
    try testing.expect(!doctor.anyFailed(list));

    // The count is of config.json's rules, whatever its number.
    try r.tmp.dir.writeFile(io, .{ .sub_path = "data/config.json", .data = "{\"approvals\":{\"repos\":{\"acme/*\":{\"merge\":\"approve\"}}}}" });
    try testing.expectEqualStrings("on (1 repo rules)", (try Rig.find(try r.checks(r.cwd), "approvals")).detail);

    // gh that doesn't run: a warning that says what stops working.
    r.fake.missing = &.{"C:\\fake\\gh.exe"};
    c = try Rig.find(try r.checks(r.cwd), "gh");
    try testing.expectEqual(doctor.Status.warn, c.status);
    try testing.expectEqualStrings("approved actions can't run until gh does (gh not found: C:\\fake\\gh.exe; set PLEROMA_GH)", c.detail);
    r.fake.missing = &.{};

    // A config problem: the line says every action needs approval.
    try r.tmp.dir.writeFile(io, .{ .sub_path = "data/config.json", .data = "{\"approvals\":true}" });
    list = try r.checks(r.cwd);
    found = try checksNamed(r.a(), list, "approvals");
    try testing.expectEqual(@as(usize, 2), found.len);
    // A failed-closed config has requests off.
    try testing.expectEqualStrings("on (gate only \u{2014} requests off)", found[0].detail);
    try testing.expectEqual(doctor.Status.warn, found[1].status);
    try testing.expect(std.mem.startsWith(u8, found[1].detail, "config problem: approvals in "));
    try testing.expect(std.mem.endsWith(u8, found[1].detail, "; every action needs approval"));
    try testing.expect(!doctor.anyFailed(list));
}

test "doctor lists approvals config warnings and dropped deny_tools entries" {
    var r: Rig = undefined;
    try r.init("", true);
    defer r.deinit();
    try r.tmp.dir.createDirPath(io, "data");
    try r.tmp.dir.writeFile(io, .{ .sub_path = "data/approvals.on", .data = "on\n" });
    try r.tmp.dir.writeFile(io, .{ .sub_path = "data/config.json", .data = "{\"approvals\":{\"deny_tools\":[\"mcp__github__merge_pull_request\",\"Bash(rm *)\"],\"repos\":{\"acme\":{\"mergee\":\"approve\",\"account\":\"@me\"}},\"typo\":1}}" });
    const list = try r.checks(r.cwd);
    const found = try checksNamed(r.a(), list, "approvals");
    var joined: std.ArrayList(u8) = .empty;
    for (found[1..]) |c| {
        try testing.expectEqual(doctor.Status.warn, c.status);
        try joined.appendSlice(r.a(), c.detail);
        try joined.append(r.a(), '\n');
    }
    for ([_][]const u8{ "typo", "acme/*", "mergee", "@me", "Bash(rm *)" }) |needle| {
        try testing.expect(std.mem.indexOf(u8, joined.items, needle) != null);
    }
    try testing.expect(std.mem.indexOf(u8, joined.items, "mcp__github__merge_pull_request") == null);
    try testing.expect(!doctor.anyFailed(list));
}

test "doctor warns when config.json can't be parsed" {
    var r: Rig = undefined;
    try r.init("", true);
    defer r.deinit();
    try r.tmp.dir.createDirPath(io, "data");
    try r.tmp.dir.writeFile(io, .{ .sub_path = "data/config.json", .data = "{nope" });
    const list = try r.checks(r.cwd);
    const c = try Rig.find(list, "config");
    try testing.expectEqual(doctor.Status.warn, c.status);
    try testing.expect(std.mem.indexOf(u8, c.detail, "agent_env") != null);
    try testing.expect(!doctor.anyFailed(list));
    // A healthy config adds no line.
    try r.tmp.dir.writeFile(io, .{ .sub_path = "data/config.json", .data = "{}" });
    try testing.expectError(error.NoSuchCheck, Rig.find(try r.checks(r.cwd), "config"));
}

test "the approvals line says gate only while requests are off" {
    var r: Rig = undefined;
    try r.init("", true);
    defer r.deinit();
    try r.tmp.dir.createDirPath(io, "data");
    try r.tmp.dir.writeFile(io, .{ .sub_path = "data/approvals.on", .data = "on\n" });
    try r.tmp.dir.writeFile(io, .{ .sub_path = "data/config.json", .data = "{\"approvals\":{\"requests\":false}}" });
    const c = try Rig.find(try r.checks(r.cwd), "approvals");
    try testing.expectEqual(doctor.Status.ok, c.status);
    try testing.expectEqualStrings("on (gate only \u{2014} requests off)", c.detail);
}
