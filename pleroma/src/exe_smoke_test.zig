//! Spawns the built pleroma.exe. build.zig passes its path through build_options.

const std = @import("std");
const build_options = @import("build_options");

const testing = std.testing;

test "the built exe runs" {
    const result = try std.process.run(testing.allocator, testing.io, .{
        .argv = &.{ build_options.pleroma_exe, "version" },
    });
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);
    try testing.expectEqualStrings("pleroma 0.1.0\n", result.stdout);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
}

// ---- the canary (Task 13) ------------------------------------------------------

const builtin = @import("builtin");
const testkit = @import("server/testkit.zig");
const files = @import("agents/files.zig");
const recipe = @import("agents/recipe.zig");

/// The canary in neither hay's whole nor its head ("sk-ant-api03-CANARY") nor its tail (the hex).
fn expectNoKey(what: []const u8, hay: []const u8, key: []const u8) !void {
    const tail = key[key.len - 16 ..];
    for ([_][]const u8{ key, "CANARY", tail }) |needle| {
        if (std.mem.find(u8, hay, needle) != null) {
            std.debug.print("the key (\"{s}\") is in {s}:\n{s}\n", .{ needle, what, hay });
            return error.TestKeyLeaked;
        }
    }
}

fn expectRan(what: []const u8, r: testkit.ExeResult, key: []const u8) !void {
    try expectNoKey(what, r.out, key);
    try expectNoKey(what, r.err, key);
}

fn expectHas(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.find(u8, haystack, needle) == null) {
        std.debug.print("missing \"{s}\" in:\n{s}\n", .{ needle, haystack });
        return error.TestExpectedSubstring;
    }
}

/// One request to the spawned serve as an agent (Authorization and X-Pleroma-Agent).
fn fetchAs(arena: std.mem.Allocator, port: u16, method: std.http.Method, path: []const u8, agent: []const u8, token: []const u8, body: ?[]const u8) !testkit.TestServer.Reply {
    var client: std.http.Client = .{ .allocator = testing.allocator, .io = testing.io };
    defer client.deinit();
    var out: std.Io.Writer.Allocating = .init(arena);
    const res = try client.fetch(.{
        .location = .{ .url = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}{s}", .{ port, path }) },
        .method = method,
        .payload = body,
        .extra_headers = &.{
            .{ .name = "Authorization", .value = try std.fmt.allocPrint(arena, "Bearer {s}", .{token}) },
            .{ .name = "X-Pleroma-Agent", .value = agent },
        },
        .response_writer = &out.writer,
        .keep_alive = false,
    });
    return .{ .status = @backingInt(res.status), .body = out.written() };
}

fn readToken(arena: std.mem.Allocator, d: *testkit.ExeDir, sub_path: []const u8) ![]const u8 {
    try d.waitFile(sub_path);
    const L = struct { token: []const u8 };
    return (try std.json.parseFromSliceLeaky(L, arena, try d.read(arena, sub_path), .{ .ignore_unknown_fields = true, .allocate = .alloc_always })).token;
}

/// The session id of the Familiar's last launched event in events.jsonl.
fn sessionOf(arena: std.mem.Allocator, d: *testkit.ExeDir, agent: []const u8) ![]const u8 {
    const Line = struct { ev: struct { launched: ?struct { agent: []const u8, session_id: ?[]const u8 = null } = null } };
    var found: ?[]const u8 = null;
    var it = std.mem.splitScalar(u8, try d.read(arena, "data/events.jsonl"), '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        const l = std.json.parseFromSliceLeaky(Line, arena, line, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch continue;
        const la = l.ev.launched orelse continue;
        if (std.mem.eql(u8, la.agent, agent)) if (la.session_id) |s| {
            found = s;
        };
    }
    return found orelse error.NoLaunch;
}

/// Reads every file under the tmpDir but the key file, and fails on any that holds the key.
/// Returns the paths it read, relative to the tmpDir with forward slashes.
fn scanTree(arena: std.mem.Allocator, d: *testkit.ExeDir, key: []const u8) ![]const []const u8 {
    var root = try d.tmp.dir.openDir(testing.io, ".", .{ .iterate = true });
    defer root.close(testing.io);
    var walker = try root.walk(testing.allocator);
    defer walker.deinit();
    var seen: std.ArrayList([]const u8) = .empty;
    while (try walker.next(testing.io)) |entry| {
        if (entry.kind != .file) continue;
        const rel = try arena.dupe(u8, entry.path);
        std.mem.replaceScalar(u8, rel, '\\', '/');
        if (std.mem.eql(u8, rel, "data/anthropic-api.key")) continue;
        const bytes = try entry.dir.readFileAlloc(testing.io, entry.basename, arena, .limited(64 << 20));
        try expectNoKey(rel, bytes, key);
        try seen.append(arena, rel);
    }
    return seen.items;
}

fn expectSeen(seen: []const []const u8, prefix: []const u8) !void {
    for (seen) |p| if (std.mem.startsWith(u8, p, prefix)) return;
    std.debug.print("no file under \"{s}\" was scanned; scanned:\n", .{prefix});
    for (seen) |p| std.debug.print("  {s}\n", .{p});
    return error.TestExpectedFile;
}

test "the API key reaches only api-key's stdout" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const io = testing.io;
    var d = try testkit.ExeDir.init();
    defer d.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const run = testkit.runExe;

    // 1. The canary key and the switch, in the data folder.
    var prng = std.Random.DefaultPrng.init(testing.random_seed);
    var hex: [16]u8 = undefined;
    for (&hex) |*c| c.* = "0123456789abcdef"[prng.random().int(u4)];
    const key = try std.fmt.allocPrint(a, "sk-ant-api03-CANARY-{s}", .{&hex});
    try d.tmp.dir.writeFile(io, .{ .sub_path = "data/anthropic-api.key", .data = try std.mem.concat(a, u8, &.{ key, "\r\n" }) });
    try d.tmp.dir.writeFile(io, .{ .sub_path = "data/config.json", .data = "{\"api_billing\":{\"enabled\":true}}" });

    // The switch comes from config.json alone, never from this shell's PLEROMA_API_BILLING.
    const neutral = [_][2][]const u8{.{ "PLEROMA_API_BILLING", "" }};
    // Doctor finds no real claude, agy or home: it reads only the tmpDir.
    const no_claude = try std.fs.path.join(a, &.{ d.root, "no-claude", "claude.exe" });
    const no_agy = try std.fs.path.join(a, &.{ d.root, "no-agy", "agy.exe" });
    const home = try std.fs.path.join(a, &.{ d.root, "home" });
    const local = try std.fs.path.join(a, &.{ d.root, "local" });
    const doctor_env = [_][2][]const u8{ .{ "PLEROMA_API_BILLING", "" }, .{ "PLEROMA_CLAUDE", no_claude }, .{ "PLEROMA_AGY", no_agy }, .{ "USERPROFILE", home }, .{ "LOCALAPPDATA", local } };

    // 2. serve, agents off, and through its API an Archon, an API Familiar and its reports.
    var serve = try testkit.ServeProc.startEnv(&d, "serve.err", &neutral, &.{});
    defer serve.kill();
    const info = try d.waitServerJson(a, null);

    const summoned = try run(a, &d, &.{ "summon", "Sabaoth", "--goal", "g", "--cwd", d.root }, .{ .env = &neutral });
    try expectRan("summon", summoned, key);
    try testing.expectEqual(@as(u8, 0), summoned.code);
    const archon = try readToken(a, &d, "data/launch/sabaoth.json");
    const as_archon = [_][2][]const u8{ .{ "PLEROMA_API_BILLING", "" }, .{ "PLEROMA_AGENT", "sabaoth" }, .{ "PLEROMA_TOKEN", archon }, .{ "PLEROMA_ROLE", "archon" } };

    const spawned = try run(a, &d, &.{ "spawn", "paid", "--agent", "claude", "--billing", "api" }, .{ .env = &as_archon });
    try expectRan("spawn", spawned, key);
    try testing.expectEqualStrings("Spawned paid (sabaoth/paid) on the API key, headless.\n", spawned.out);
    const paid = try readToken(a, &d, "data/launch/sabaoth~paid.json");
    const as_paid = [_][2][]const u8{ .{ "PLEROMA_API_BILLING", "" }, .{ "PLEROMA_AGENT", "sabaoth/paid" }, .{ "PLEROMA_TOKEN", paid }, .{ "PLEROMA_ROLE", "familiar" } };

    const turn = try fetchAs(a, info.port, .POST, "/v1/billing/report", "sabaoth/paid", paid, "{\"event\":\"turn\"}");
    try expectNoKey("the turn report's reply", turn.body, key);
    try testing.expectEqual(@as(u16, 200), turn.status);
    const result = try fetchAs(a, info.port, .POST, "/v1/billing/report", "sabaoth/paid", paid,
        \\{"event":"result","cost_usd":0.0123,"is_error":false,"api_error_status":null,"terminal_reason":"completed","text":"done","background":false,"unprompted":false}
    );
    try expectNoKey("the result report's reply", result.body, key);
    try testing.expectEqual(@as(u16, 200), result.status);
    try expectHas(result.body, " of $100");

    const state = try testkit.fetch(a, info.port, .GET, "/v1/state", info.admin_token, null);
    try expectNoKey("GET /v1/state", state.body, key);
    try expectHas(state.body, "\"billing\":\"api\"");
    try expectHas(state.body, "\"key\":true");
    const bill = try testkit.fetch(a, info.port, .GET, "/v1/billing", info.admin_token, null);
    try expectNoKey("GET /v1/billing", bill.body, key);
    try expectHas(bill.body, "\"enabled\":true");
    try expectHas(bill.body, "\"key\":true");
    for ([_]struct { []const u8, []const u8 }{ .{ "sabaoth", archon }, .{ "sabaoth/paid", paid } }) |who| {
        const w = try fetchAs(a, info.port, .GET, "/v1/whoami", who[0], who[1], null);
        try expectNoKey("GET /v1/whoami", w.body, key);
        try testing.expectEqual(@as(u16, 200), w.status);
    }
    const whoami = try run(a, &d, &.{"whoami"}, .{ .env = &as_archon });
    try expectRan("whoami", whoami, key);
    try expectHas(whoami.out, "API: $0.01 of $100 used in ");

    // 3. The exe's own commands. api-key runs before headless, so exe.out ends with no key.
    const doctor = try run(a, &d, &.{ "doctor", "--json", "--data", d.data }, .{ .env = &doctor_env, .cwd = d.root });
    try expectRan("doctor --json", doctor, key);
    try expectHas(doctor.out, "{\"name\":\"api key\",\"status\":\"ok\",\"detail\":\"found\"}");
    const status = try run(a, &d, &.{ "api-billing", "--data", d.data }, .{ .env = &neutral });
    try expectRan("api-billing", status, key);
    try expectHas(status.out, "api key: found\n");

    const printed = try run(a, &d, &.{"api-key"}, .{ .env = &neutral });
    try testing.expectEqual(@as(u8, 0), printed.code);
    try testing.expectEqualStrings(try std.mem.concat(a, u8, &.{ key, "\n" }), printed.out);
    try expectNoKey("api-key's stderr", printed.err, key);

    const exe = build_options.pleroma_exe;
    const headless = try run(a, &d, &.{ "headless", "--", exe, "spike-headless-claude", "--", "hi" }, .{ .env = &as_paid, .stdin = "", .wait_ms = 20_000 });
    try expectRan("headless", headless, key);
    try testing.expectEqual(@as(u8, 0), headless.code);
    try expectHas(headless.out, "echo: hi");
    try expectHas(headless.out, " of $100");

    // While serve runs: server.json, the log and the launch files are there.
    try expectSeen(try scanTree(a, &d, key), "data/server.json");

    const stop = try testkit.fetch(a, info.port, .POST, "/v1/shutdown", info.admin_token, null);
    try testing.expectEqual(@as(u16, 200), stop.status);
    try testing.expectEqual(@as(u8, 0), try serve.exitWithin(6000));
    try expectNoKey("serve's stderr", try serve.stderr(&d, a), key);

    // 4. The launch files: the adapters with this exe, and the Familiar's argv.
    const shared = try std.fs.path.join(a, &.{ d.data, "shared" });
    try files.writeAdapters(a, io, d.data, shared, exe);
    const fam: recipe.Agent = .{ .id = "sabaoth/paid", .role = .familiar, .name = "paid", .kind = .claude, .archon_id = "sabaoth", .cwd = d.root, .session_id = try sessionOf(a, &d, "sabaoth/paid"), .billing = .api };
    const exes: recipe.Exes = .{ .pleroma = exe, .claude = no_claude, .agy = no_agy };
    const dirs: recipe.Dirs = .{ .data = d.data, .shared = shared };
    for ([_]@import("core/model.zig").LaunchMode{ .start, .@"resume" }) |mode| {
        const argv = try recipe.argv(a, exes, dirs, fam, mode, null);
        var saw_headless = false;
        for (argv) |arg| {
            try expectNoKey("the Familiar's argv", arg, key);
            if (std.mem.eql(u8, arg, "headless")) saw_headless = true;
        }
        try testing.expect(saw_headless);
    }

    // 5. Nothing under the tmpDir but the key file holds the key, serve's flush included.
    const seen = try scanTree(a, &d, key);
    for ([_][]const u8{ "data/events.jsonl", "data/api-spend.json", "data/config.json", "data/pleroma.log", "data/adapters/claude/familiar-api-settings.json", "data/adapters/roles/archon.md", "data/launch/", "data/shared/", "serve.err" }) |p| try expectSeen(seen, p);
    try expectHas(try d.read(a, "data/api-spend.json"), "sabaoth/paid");
    // The launch files are the module-on ones.
    try expectHas(try d.read(a, "data/adapters/roles/archon.md"), "## API billing");
}
