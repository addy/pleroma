//! The spec's integration test (testing item 3): one serve and a fresh data folder;
//! the user summons, the Archon spawns, a Familiar's run under exec reaches the
//! server through the hook and the CLI mirrors, a crash is reported, and no token
//! leaks into the server log or the event log (Review Focus 5).

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const testkit = @import("server/testkit.zig");

const testing = std.testing;
const gpa = testing.allocator;
const io = testing.io;

const Launch = struct { agent: []const u8, token: []const u8, role: []const u8, kind: []const u8 };

fn readLaunch(arena: std.mem.Allocator, d: *testkit.ExeDir, sub_path: []const u8) !Launch {
    try d.waitFile(sub_path);
    return std.json.parseFromSliceLeaky(Launch, arena, try d.read(arena, sub_path), .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
}

fn expectOk(r: testkit.ExeResult) !void {
    if (r.code != 0) std.debug.print("exit {d}\nstdout: {s}\nstderr: {s}\n", .{ r.code, r.out, r.err });
    try testing.expectEqual(@as(u8, 0), r.code);
}

fn expectHas(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.find(u8, haystack, needle) == null) {
        std.debug.print("missing \"{s}\" in:\n{s}\n", .{ needle, haystack });
        return error.TestExpectedSubstring;
    }
}

/// A Familiar's state from GET /v1/state.
fn familiarState(arena: std.mem.Allocator, port: u16, admin: []const u8, id: []const u8) ![]const u8 {
    const r = try testkit.fetch(arena, port, .GET, "/v1/state", admin, null);
    const View = struct { archons: []const struct { familiars: []const struct { id: []const u8, state: []const u8 } } };
    const v = try std.json.parseFromSliceLeaky(View, arena, r.body, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    for (v.archons) |a| for (a.familiars) |f| if (std.mem.eql(u8, f.id, id)) return f.state;
    return error.NoSuchFamiliar;
}

/// Waits up to 5 s for sub_path to contain needle (the Codex sink runs after the reply).
fn waitContains(arena: std.mem.Allocator, d: *testkit.ExeDir, sub_path: []const u8, needle: []const u8) !void {
    var waited: u32 = 0;
    while (waited < 5000) : (waited += 20) {
        if (d.read(arena, sub_path)) |text| {
            if (std.mem.find(u8, text, needle) != null) return;
        } else |_| {}
        try io.sleep(.fromMilliseconds(20), .awake);
    }
    return error.Timeout;
}

test "end to end: summon, spawn, a Familiar under exec, a crash, no leaked tokens" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var d = try testkit.ExeDir.init();
    defer d.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const run = testkit.runExe;

    var serve = try testkit.ServeProc.start(&d, "serve.err");
    defer serve.kill();
    const info = try d.waitServerJson(arena, null);

    // 1. The user summons Sabaoth.
    try expectOk(try run(arena, &d, &.{ "summon", "Sabaoth", "--goal", "g", "--cwd", d.root }, .{}));
    // The Kamea: serve always has entropy, so the summon cast a genesis; the test kit's
    // PLEROMA_NO_QRNG=1 makes it os_fallback.
    try waitContains(arena, &d, "data/shared/codex/sabaoth/archon.md", "genesis · Genesis: Mars, order 5 · transform ");
    try expectHas(try d.read(arena, "data/events.jsonl"), "\"kamea_genesis\":{\"archon\":\"sabaoth\",\"provenance\":\"os_fallback\"");

    // 2. The Archon's token comes from its launch file; as Sabaoth, spawn fix-auth.
    const archon = try readLaunch(arena, &d, "data/launch/sabaoth.json");
    const as_archon = [_][2][]const u8{ .{ "PLEROMA_AGENT", "sabaoth" }, .{ "PLEROMA_TOKEN", archon.token }, .{ "PLEROMA_ROLE", "archon" } };
    try expectOk(try run(arena, &d, &.{ "spawn", "fix-auth", "--agent", "claude" }, .{ .env = &as_archon }));
    const familiar = try readLaunch(arena, &d, "data/launch/sabaoth~fix-auth.json");

    // 3. Mail for the hook to announce, and the Familiar's script.
    try expectOk(try run(arena, &d, &.{ "send", "fix-auth", "please migrate the schema" }, .{ .env = &as_archon }));
    const script =
        \\@echo off
        \\"%PLEROMA_EXE%" hook claude post-tool < nul > "%~dp0hook-out.txt"
        \\"%PLEROMA_EXE%" send archon "schema migrated" || exit /b 11
        \\"%PLEROMA_EXE%" codex add "kept the session" --kind decision || exit /b 12
        \\"%PLEROMA_EXE%" done "migrated the schema" || exit /b 13
        \\
    ;
    try d.tmp.dir.writeFile(io, .{ .sub_path = "fake-familiar.cmd", .data = script });
    const script_path = try std.fs.path.join(arena, &.{ d.root, "fake-familiar.cmd" });
    const with_exe = [_][2][]const u8{.{ "PLEROMA_EXE", build_options.pleroma_exe }};

    // 4. exec runs it as fix-auth.
    try expectOk(try run(arena, &d, &.{ "exec", "sabaoth/fix-auth", "--", "cmd", "/c", script_path }, .{ .env = &with_exe }));
    try testing.expect(!d.exists("data/launch/sabaoth~fix-auth.json"));

    // 5. The hook reached the server rather than failing open, and the mirrors landed.
    try expectHas(try d.read(arena, "hook-out.txt"), "\u{1F4EC} 1 new message from Sabaoth");
    const inbox = try run(arena, &d, &.{ "inbox", "--peek" }, .{ .env = &as_archon });
    try expectOk(inbox);
    try expectHas(inbox.out, "schema migrated");
    try expectHas(inbox.out, "Done: migrated the schema");
    try testing.expectEqualStrings("done", try familiarState(arena, info.port, info.admin_token, "sabaoth/fix-auth"));
    try waitContains(arena, &d, "data/shared/codex/sabaoth/fix-auth.md", "kept the session");
    try expectHas(try d.read(arena, "data/pleroma.log"), "sabaoth/fix-auth exited with code 0");

    // 6. A crash: exec passes the code on, the Familiar is lost, and Sabaoth is told.
    try expectOk(try run(arena, &d, &.{ "spawn", "crash", "--agent", "claude" }, .{ .env = &as_archon }));
    const crash = try readLaunch(arena, &d, "data/launch/sabaoth~crash.json");
    const crashed = try run(arena, &d, &.{ "exec", "sabaoth/crash", "--", "cmd", "/c", "exit", "3" }, .{});
    try testing.expectEqual(@as(u8, 3), crashed.code);
    try testing.expectEqualStrings("lost", try familiarState(arena, info.port, info.admin_token, "sabaoth/crash"));
    const inbox2 = try run(arena, &d, &.{ "inbox", "--peek" }, .{ .env = &as_archon });
    try expectOk(inbox2);
    try expectHas(inbox2.out, "crash's process ended unexpectedly.");

    // 7. No plain token in the server log or the event log.
    const server_log = try d.read(arena, "data/pleroma.log");
    const events = try d.read(arena, "data/events.jsonl");
    for ([_][]const u8{ info.admin_token, archon.token, familiar.token, crash.token }) |secret| {
        try testing.expect(std.mem.find(u8, server_log, secret) == null);
        try testing.expect(std.mem.find(u8, events, secret) == null);
    }
}
