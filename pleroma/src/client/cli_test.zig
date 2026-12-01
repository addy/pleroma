//! Spawns the built exe's CLI commands against a serve started by the test.

const std = @import("std");
const builtin = @import("builtin");
const testkit = @import("../server/testkit.zig");
const http = @import("../net/http.zig");
const rt = @import("../rt.zig");
const cli = @import("cli.zig");

const testing = std.testing;
const gpa = testing.allocator;

fn expectHas(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.find(u8, haystack, needle) == null) {
        std.debug.print("missing \"{s}\" in:\n{s}\n", .{ needle, haystack });
        return error.TestExpectedSubstring;
    }
}

test "summon, status and asks from the CLI" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var d = try testkit.ExeDir.init();
    defer d.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var serve = try testkit.ServeProc.start(&d, "serve.err");
    defer serve.kill();
    _ = try d.waitServerJson(arena, null);

    const summoned = try testkit.runExe(arena, &d, &.{ "summon", "Sabaoth", "--goal", "g", "--cwd", "C:\\w" }, .{});
    try testing.expectEqual(@as(u8, 0), summoned.code);
    try testing.expectEqualStrings("Summoned Sabaoth (sabaoth).\n", summoned.out);

    const st = try testkit.runExe(arena, &d, &.{"status"}, .{});
    try testing.expectEqual(@as(u8, 0), st.code);
    try expectHas(st.out, "\u{F01A5} Sabaoth \u{00B7} working");

    const asks = try testkit.runExe(arena, &d, &.{"asks"}, .{});
    try testing.expectEqual(@as(u8, 0), asks.code);
    try testing.expectEqualStrings("No open asks.\n", asks.out);
}

test "a refusal exits 1 with the code" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var d = try testkit.ExeDir.init();
    defer d.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var serve = try testkit.ServeProc.start(&d, "serve.err");
    defer serve.kill();
    _ = try d.waitServerJson(arena, null);

    const r = try testkit.runExe(arena, &d, &.{ "send", "x", "y" }, .{});
    try testing.expectEqual(@as(u8, 1), r.code);
    try expectHas(r.err, "refused (forbidden)");
    try testing.expectEqualStrings("", r.out);
}

test "no server exits 3" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var d = try testkit.ExeDir.init();
    defer d.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const r = try testkit.runExe(arena, &d, &.{"status"}, .{});
    try testing.expectEqual(@as(u8, 3), r.code);
    try expectHas(r.err, "Pleroma isn't running. Start it with pleroma up.");
}

test "--json prints the reply" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var d = try testkit.ExeDir.init();
    defer d.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var serve = try testkit.ServeProc.start(&d, "serve.err");
    defer serve.kill();
    _ = try d.waitServerJson(arena, null);

    const r = try testkit.runExe(arena, &d, &.{ "whoami", "--json" }, .{});
    try testing.expectEqual(@as(u8, 0), r.code);
    const Who = struct { ok: bool, caller: []const u8 };
    const who = try std.json.parseFromSliceLeaky(Who, arena, r.out, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    try testing.expect(who.ok);
    try testing.expectEqualStrings("user", who.caller);
}

test "bad arguments exit 2 with the usage" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var d = try testkit.ExeDir.init();
    defer d.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var serve = try testkit.ServeProc.start(&d, "serve.err");
    defer serve.kill();
    _ = try d.waitServerJson(arena, null);

    const unknown = try testkit.runExe(arena, &d, &.{ "status", "--nope" }, .{});
    try testing.expectEqual(@as(u8, 2), unknown.code);
    try expectHas(unknown.err, "usage:");
    const missing = try testkit.runExe(arena, &d, &.{ "summon", "--goal", "g" }, .{});
    try testing.expectEqual(@as(u8, 2), missing.code);
}

test "a server.json that nobody answers is a different message, exit 3" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var d = try testkit.ExeDir.init();
    defer d.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // A port nobody listens on: bind one, then close it.
    const addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var l = try addr.listen(testing.io, .{});
    const port = l.socket.address.getPort();
    l.deinit(testing.io);
    const text = try std.fmt.allocPrint(arena, "{{\"port\":{d},\"pid\":1,\"admin_token\":\"a\",\"version\":\"0.0.0\",\"started_ms\":1}}", .{port});
    try d.tmp.dir.writeFile(testing.io, .{ .sub_path = "data/server.json", .data = text });
    const r = try testkit.runExe(arena, &d, &.{"status"}, .{});
    try testing.expectEqual(@as(u8, 3), r.code);
    try expectHas(r.err, "Pleroma's server isn't answering. If it isn't running, start it with pleroma up.");
    try testing.expect(std.mem.find(u8, r.err, "Pleroma isn't running") == null);
}

test "arguments are checked before the server is looked for" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var d = try testkit.ExeDir.init();
    defer d.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // No server.json here at all.
    const wake = try testkit.runExe(arena, &d, &.{"wake"}, .{});
    try testing.expectEqual(@as(u8, 2), wake.code);
    try expectHas(wake.err, "usage:");
    const bad = try testkit.runExe(arena, &d, &.{ "status", "--nope" }, .{});
    try testing.expectEqual(@as(u8, 2), bad.code);
    // With good arguments it is still "isn't running", exit 3.
    const ok = try testkit.runExe(arena, &d, &.{ "wake", "Sabaoth" }, .{});
    try testing.expectEqual(@as(u8, 3), ok.code);
    try expectHas(ok.err, "Pleroma isn't running. Start it with pleroma up.");
}

test "retire --json on a local refusal" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var d = try testkit.ExeDir.init();
    defer d.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var serve = try testkit.ServeProc.start(&d, "serve.err");
    defer serve.kill();
    _ = try d.waitServerJson(arena, null);

    try testing.expectEqual(@as(u8, 0), (try testkit.runExe(arena, &d, &.{ "summon", "Sabaoth", "--goal", "g", "--cwd", d.root }, .{})).code);
    const archon = try readToken(arena, &d, "data/launch/sabaoth.json");
    const as_archon = [_][2][]const u8{ .{ "PLEROMA_AGENT", "sabaoth" }, .{ "PLEROMA_TOKEN", archon }, .{ "PLEROMA_ROLE", "archon" } };
    try testing.expectEqual(@as(u8, 0), (try testkit.runExe(arena, &d, &.{ "spawn", "fix-auth", "--agent", "claude" }, .{ .env = &as_archon })).code);

    const r = try testkit.runExe(arena, &d, &.{ "retire", "sabaoth", "--json" }, .{});
    try testing.expectEqual(@as(u8, 1), r.code);
    const Out = struct { ok: bool, code: []const u8, message: []const u8 };
    const v = try std.json.parseFromSliceLeaky(Out, arena, std.mem.trim(u8, r.out, "\r\n"), .{});
    try testing.expect(!v.ok);
    try testing.expectEqualStrings("conflict", v.code);
    try testing.expectEqualStrings("Pause or finish these first: fix-auth.", v.message);
    try expectHas(r.err, "refused (conflict)");

    // An Archon can't retire itself through the CLI either.
    const self_ret = try testkit.runExe(arena, &d, &.{ "retire", "--summary", "done" }, .{ .env = &as_archon });
    try testing.expectEqual(@as(u8, 1), self_ret.code);
    try expectHas(self_ret.err, "refused (forbidden): Only the user retires Archons.");
}

test "relative paths become absolute" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var d = try testkit.ExeDir.init();
    defer d.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var serve = try testkit.ServeProc.start(&d, "serve.err");
    defer serve.kill();
    _ = try d.waitServerJson(arena, null);

    try testing.expectEqual(@as(u8, 0), (try testkit.runExe(arena, &d, &.{ "summon", "Sabaoth", "--goal", "g", "--cwd", "." }, .{ .cwd = d.root })).code);
    const archon = try readToken(arena, &d, "data/launch/sabaoth.json");
    const as_archon = [_][2][]const u8{ .{ "PLEROMA_AGENT", "sabaoth" }, .{ "PLEROMA_TOKEN", archon }, .{ "PLEROMA_ROLE", "archon" } };
    const r = try testkit.runExe(arena, &d, &.{ "spawn", "x", "--agent", "claude", "--cwd", "sub", "--brief", "b.md" }, .{ .env = &as_archon, .cwd = d.root });
    try testing.expectEqual(@as(u8, 0), r.code);

    const events = try d.read(arena, "data/events.jsonl");
    const cwd = try std.fs.path.join(arena, &.{ d.root, "sub" });
    const brief = try std.fs.path.join(arena, &.{ d.root, "b.md" });
    try expectHas(events, try std.fmt.allocPrint(arena, "\"cwd\":{f}", .{std.json.fmt(cwd, .{})}));
    try expectHas(events, try std.fmt.allocPrint(arena, "\"brief_file\":{f}", .{std.json.fmt(brief, .{})}));
    // The Archon's own cwd, given as ".", was made absolute too.
    try expectHas(events, try std.fmt.allocPrint(arena, "\"archon_summoned\":{{\"id\":\"sabaoth\",\"name\":\"Sabaoth\",\"goal\":\"g\",\"cwd\":{f}", .{std.json.fmt(d.root, .{})}));
}

test "spawn --verify and verdict from the CLI" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var d = try testkit.ExeDir.init();
    defer d.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var serve = try testkit.ServeProc.start(&d, "serve.err");
    defer serve.kill();
    _ = try d.waitServerJson(arena, null);

    try testing.expectEqual(@as(u8, 0), (try testkit.runExe(arena, &d, &.{ "summon", "Sabaoth", "--goal", "g", "--cwd", "." }, .{ .cwd = d.root })).code);
    const archon = try readToken(arena, &d, "data/launch/sabaoth.json");
    const as_archon = [_][2][]const u8{ .{ "PLEROMA_AGENT", "sabaoth" }, .{ "PLEROMA_TOKEN", archon }, .{ "PLEROMA_ROLE", "archon" } };

    const r = try testkit.runExe(arena, &d, &.{ "spawn", "gated", "--agent", "claude", "--cwd", "sub", "--verify", "exit /b 0", "--verify-timeout", "900" }, .{ .env = &as_archon, .cwd = d.root });
    try testing.expectEqual(@as(u8, 0), r.code);
    const events = try d.read(arena, "data/events.jsonl");
    try expectHas(events, "\"verify\":\"exit /b 0\"");
    try expectHas(events, "\"verify_timeout_s\":900");

    // It is working on nothing yet, so it isn't held in review.
    const v = try testkit.runExe(arena, &d, &.{ "verdict", "gated", "fix", "--notes", "x" }, .{ .env = &as_archon, .cwd = d.root });
    try testing.expectEqual(@as(u8, 1), v.code);
    try expectHas(v.err, "refused (bad_state)");

    const bad = try testkit.runExe(arena, &d, &.{ "verdict", "gated", "maybe" }, .{ .env = &as_archon, .cwd = d.root });
    try testing.expectEqual(@as(u8, 2), bad.code);
}

fn readToken(arena: std.mem.Allocator, d: *testkit.ExeDir, sub_path: []const u8) ![]const u8 {
    try d.waitFile(sub_path);
    const L = struct { token: []const u8 };
    return (try std.json.parseFromSliceLeaky(L, arena, try d.read(arena, sub_path), .{ .ignore_unknown_fields = true, .allocate = .alloc_always })).token;
}

test "codex add refuses the genesis and oracle kinds" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var d = try testkit.ExeDir.init();
    defer d.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{ "genesis", "oracle" }) |k| {
        const r = try testkit.runExe(arena, &d, &.{ "codex", "add", "forged", "--kind", k }, .{});
        try testing.expectEqual(@as(u8, 2), r.code);
        try expectHas(r.err, "a value it can't read");
    }
}

test "oracle and kamea from the CLI" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var d = try testkit.ExeDir.init();
    defer d.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var serve = try testkit.ServeProc.start(&d, "serve.err");
    defer serve.kill();
    _ = try d.waitServerJson(arena, null);

    const summoned = try testkit.runExe(arena, &d, &.{ "summon", "Sabaoth", "--goal", "g", "--cwd", "C:\\w" }, .{});
    try testing.expectEqual(@as(u8, 0), summoned.code);
    try d.waitFile("data/launch/sabaoth.json");
    const Launch = struct { token: []const u8 };
    const launch = try std.json.parseFromSliceLeaky(Launch, arena, try d.read(arena, "data/launch/sabaoth.json"), .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    const as_archon = [_][2][]const u8{ .{ "PLEROMA_AGENT", "sabaoth" }, .{ "PLEROMA_TOKEN", launch.token } };

    const lot = try testkit.runExe(arena, &d, &.{ "oracle", "lot", "--option", "left", "--option", "right", "--question", "Which way?" }, .{ .env = &as_archon });
    try testing.expectEqual(@as(u8, 0), lot.code);
    try expectHas(lot.out, "Which way?\nLot: \"");
    try expectHas(lot.out, " of 2) · os_fallback\n");
    const cast = try testkit.runExe(arena, &d, &.{ "oracle", "cast", "--json" }, .{ .env = &as_archon });
    try testing.expectEqual(@as(u8, 0), cast.code);
    try expectHas(cast.out, "\"oracle\":{\"mode\":\"cast\",\"provenance\":\"os_fallback\"");
    const bad = try testkit.runExe(arena, &d, &.{ "oracle", "dice" }, .{ .env = &as_archon });
    try testing.expectEqual(@as(u8, 2), bad.code);

    const k = try testkit.runExe(arena, &d, &.{ "kamea", "sabaoth" }, .{});
    try testing.expectEqual(@as(u8, 0), k.code);
    try expectHas(k.out, "Sabaoth (sabaoth) · Mars, order 5 · magic 65 · transform ");
    try expectHas(k.out, "Genesis · os_fallback · Attractor ");
    try expectHas(k.out, "Cast · os_fallback · Attractor ");
    try expectHas(k.out, "Balance · rows ");
    try testing.expect(std.mem.find(u8, k.out, "Strokes") == null);
    const rep = try testkit.runExe(arena, &d, &.{ "kamea", "sabaoth", "--replay" }, .{});
    try testing.expectEqual(@as(u8, 0), rep.code);
    try expectHas(rep.out, "\nStrokes\n");
    try expectHas(rep.out, " genesis Sabaoth → 1 (");
    try expectHas(rep.out, " oracle Sabaoth → 2 (");
    const js = try testkit.runExe(arena, &d, &.{ "kamea", "sabaoth", "--json" }, .{});
    try testing.expectEqual(@as(u8, 0), js.code);
    try expectHas(js.out, "{\"ok\":true,\"kamea\":{\"archon\":\"sabaoth\"");
    const missing = try testkit.runExe(arena, &d, &.{ "kamea", "nobody" }, .{});
    try testing.expectEqual(@as(u8, 1), missing.code);
    try expectHas(missing.err, "refused (no_such_agent): No Archon nobody.");
    const as_agent = try testkit.runExe(arena, &d, &.{ "kamea", "sabaoth" }, .{ .env = &as_archon });
    try testing.expectEqual(@as(u8, 1), as_agent.code);
    try expectHas(as_agent.err, "refused (forbidden)");
}

const billing_off_text = "API billing is off on this machine. The user can turn it on with pleroma api-billing on.";

test "spawn --billing and resume --subscription parse, and --billing api is refused before any request with the module off" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const neutral = [_][2][]const u8{.{ "PLEROMA_API_BILLING", "" }};
    {
        // No serve and no config.json: refused here, not "isn't running".
        var d = try testkit.ExeDir.init();
        defer d.deinit();
        const as_archon = [_][2][]const u8{ .{ "PLEROMA_API_BILLING", "" }, .{ "PLEROMA_AGENT", "sabaoth" }, .{ "PLEROMA_TOKEN", "t" }, .{ "PLEROMA_ROLE", "archon" } };
        const r = try testkit.runExe(arena, &d, &.{ "spawn", "x", "--agent", "claude", "--billing", "api" }, .{ .env = &as_archon });
        try testing.expectEqual(@as(u8, 1), r.code);
        try expectHas(r.err, "refused (bad_state): " ++ billing_off_text);
        const js = try testkit.runExe(arena, &d, &.{ "spawn", "x", "--agent", "claude", "--billing", "api", "--json" }, .{ .env = &as_archon });
        try testing.expectEqual(@as(u8, 1), js.code);
        try expectHas(js.out, "\"code\":\"bad_state\"");
        // A bad value is a usage error.
        const bad = try testkit.runExe(arena, &d, &.{ "spawn", "x", "--agent", "claude", "--billing", "card" }, .{ .env = &as_archon });
        try testing.expectEqual(@as(u8, 2), bad.code);
        // --billing subscription goes on to look for the server.
        const sub = try testkit.runExe(arena, &d, &.{ "spawn", "x", "--agent", "claude", "--billing", "subscription" }, .{ .env = &as_archon });
        try testing.expectEqual(@as(u8, 3), sub.code);
    }

    var d = try testkit.ExeDir.init();
    defer d.deinit();
    try d.tmp.dir.writeFile(testing.io, .{ .sub_path = "data/config.json", .data = "{\"api_billing\":{\"enabled\":true}}" });
    var serve = try testkit.ServeProc.startEnv(&d, "serve.err", &neutral, &.{});
    defer serve.kill();
    _ = try d.waitServerJson(arena, null);
    try testing.expectEqual(@as(u8, 0), (try testkit.runExe(arena, &d, &.{ "summon", "Sabaoth", "--goal", "g", "--cwd", "C:\\w" }, .{ .env = &neutral })).code);
    const archon = try readToken(arena, &d, "data/launch/sabaoth.json");
    const as_archon = [_][2][]const u8{ .{ "PLEROMA_API_BILLING", "" }, .{ "PLEROMA_AGENT", "sabaoth" }, .{ "PLEROMA_TOKEN", archon }, .{ "PLEROMA_ROLE", "archon" } };

    const paid = try testkit.runExe(arena, &d, &.{ "spawn", "paid", "--agent", "claude", "--billing", "api" }, .{ .env = &as_archon });
    try testing.expectEqual(@as(u8, 0), paid.code);
    try testing.expectEqualStrings("Spawned paid (sabaoth/paid) on the API key, headless.\n", paid.out);
    try expectHas(try d.read(arena, "data/events.jsonl"), "\"billing\":\"api\"");

    // --subscription reaches core: paid is starting, so this resume is refused there, not as usage.
    const res = try testkit.runExe(arena, &d, &.{ "resume", "paid", "--subscription", "--json" }, .{ .env = &as_archon });
    try testing.expectEqual(@as(u8, 1), res.code);
    try expectHas(res.err, "refused (bad_state)");
    try expectHas(res.out, "can't resume it now");
}

test "status lists an Archon and an Aeon together" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var d = try testkit.ExeDir.init();
    defer d.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var ts: testkit.TestServer = undefined;
    try ts.start();
    defer ts.stop();
    try ts.horos();
    try ts.ok(.user, .{ .summon = .{ .name = "Sabaoth", .goal = "g", .cwd = "C:\\w" } });
    ts.hub.drain();
    var data = try d.tmp.dir.openDir(testing.io, "data", .{});
    defer data.close(testing.io);
    try ts.writeServerJson(data);

    const st = try testkit.runExe(arena, &d, &.{"status"}, .{});
    try testing.expectEqual(@as(u8, 0), st.code);
    try testing.expectEqualStrings("\u{F01A5} Sabaoth \u{00B7} working\n\u{F0AE2} Horos \u{00B7} starting\n", st.out);
}

test "an Aeon from the CLI: sleep, wake, status and asks" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var d = try testkit.ExeDir.init();
    defer d.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var ts: testkit.TestServer = undefined;
    try ts.start();
    defer ts.stop();
    try ts.horos();
    var data = try d.tmp.dir.openDir(testing.io, "data", .{});
    defer data.close(testing.io);
    try ts.writeServerJson(data);

    const slept = try testkit.runExe(arena, &d, &.{ "sleep", "horos" }, .{});
    try testing.expectEqual(@as(u8, 0), slept.code);
    try testing.expectEqualStrings("Sleeping Horos.\n", slept.out);
    ts.hub.drain();
    const woke = try testkit.runExe(arena, &d, &.{ "wake", "horos" }, .{});
    try testing.expectEqual(@as(u8, 0), woke.code);
    try testing.expectEqualStrings("Waking Horos.\n", woke.out);
    const fresh = try testkit.runExe(arena, &d, &.{ "wake", "horos", "--fresh" }, .{});
    try testing.expectEqual(@as(u8, 2), fresh.code);

    const st = try testkit.runExe(arena, &d, &.{"status"}, .{});
    try testing.expectEqual(@as(u8, 0), st.code);
    try expectHas(st.out, "No Archons.\n\u{F0AE2} Horos \u{00B7} starting");

    try ts.ok(.system, .{ .program_status = .{ .agent = "horos", .status = .{ .state = .blocked } } });
    ts.hub.drain();
    const asks = try testkit.runExe(arena, &d, &.{"asks"}, .{});
    try testing.expectEqual(@as(u8, 0), asks.code);
    try expectHas(asks.out, " \u{00B7} Horos (Aeon) \u{00B7} prompt: Horos is stuck at a question prompt");
    try testing.expect(std.mem.find(u8, asks.out, "Archon") == null);
}

/// A server that records each command body and answers it with an empty success.
const Recorder = struct {
    server: http.Server,
    bodies: std.ArrayList([]const u8) = .empty,
    task: ?std.Io.Future(@typeInfo(@TypeOf(http.Server.serve)).@"fn".return_type.?) = null,
    port: u16 = 0,

    fn start(s: *Recorder) !void {
        s.* = .{ .server = http.Server.init(gpa, .{}) };
        try s.server.route(.POST, "/v1/command", commandH, s);
        try s.server.route(.GET, "/v1/approvals", approvalsH, s);
        try s.server.route(.GET, "/v1/asks", asksH, s);
        s.port = try s.server.listen();
        s.task = try rt.io().concurrent(http.Server.serve, .{&s.server});
    }

    fn stop(s: *Recorder) void {
        if (s.task) |*t| {
            s.server.stop();
            t.await(rt.io()) catch {};
        }
        s.server.deinit();
        for (s.bodies.items) |b| gpa.free(b);
        s.bodies.deinit(gpa);
    }

    fn commandH(ctx: ?*anyopaque, _: std.mem.Allocator, req: *const http.Request, res: *http.Response) anyerror!void {
        const s: *Recorder = @ptrCast(@alignCast(ctx.?));
        try s.bodies.append(gpa, try gpa.dupe(u8, req.body));
        try res.json(200, "{\"ok\":true,\"events\":[],\"names\":{}}");
    }

    fn approvalsH(_: ?*anyopaque, _: std.mem.Allocator, _: *const http.Request, res: *http.Response) anyerror!void {
        try res.json(200, "{\"ok\":true,\"requests\":[{\"seq\":41,\"archon\":\"sabaoth\",\"archon_name\":\"Sabaoth\",\"kind\":\"merge\",\"repo\":\"acme/widgets\",\"summary\":\"Merge acme/widgets #12\",\"display\":\"Merge acme/widgets #12\\n  squash\",\"status\":\"pending\",\"head\":null,\"conditions\":[],\"ask\":40,\"detail\":\"CI pending\",\"login\":null},{\"seq\":30,\"archon\":\"sabaoth\",\"archon_name\":\"Sabaoth\",\"kind\":\"push\",\"repo\":\"acme/widgets\",\"summary\":\"Push\",\"status\":\"done\",\"head\":null,\"conditions\":[],\"ask\":null,\"detail\":null,\"login\":null}]}");
    }

    fn asksH(_: ?*anyopaque, _: std.mem.Allocator, _: *const http.Request, res: *http.Response) anyerror!void {
        try res.json(200, "{\"ok\":true,\"asks\":[{\"seq\":40,\"archon\":\"sabaoth\",\"archon_name\":\"Sabaoth\",\"agent\":\"sabaoth\",\"agent_name\":\"Sabaoth\",\"kind\":\"approval\",\"text\":\"Merge acme/widgets #12\",\"choices\":[],\"request\":41},{\"seq\":44,\"archon\":\"sabaoth\",\"archon_name\":\"Sabaoth\",\"agent\":\"sabaoth\",\"agent_name\":\"Sabaoth\",\"kind\":\"question\",\"text\":\"Which store?\",\"choices\":[]}]}");
    }
};

/// Points the data folder's server.json at port, as pleroma up would.
fn pointAt(arena: std.mem.Allocator, d: *testkit.ExeDir, port: u16) !void {
    const text = try std.fmt.allocPrint(arena, "{{\"port\":{d},\"pid\":1,\"admin_token\":\"a\",\"version\":\"0.0.0\",\"started_ms\":1}}", .{port});
    try d.tmp.dir.writeFile(testing.io, .{ .sub_path = "data/server.json", .data = text });
}

test "approve, deny and revoke send their commands" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var d = try testkit.ExeDir.init();
    defer d.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rec: Recorder = undefined;
    try rec.start();
    defer rec.stop();
    try pointAt(arena, &d, rec.port);

    const cases = [_]struct { args: []const []const u8, want: []const u8, out: []const u8 }{
        .{ .args = &.{ "approve", "41" }, .want = "{\"command\":{\"approval_decide\":{\"ask\":41,\"approve\":true}}}", .out = "Approved ask 41.\n" },
        .{ .args = &.{ "approve", "41", "--conditions", "ci,mergeable" }, .want = "{\"command\":{\"approval_decide\":{\"ask\":41,\"approve\":true,\"conditions\":[\"ci\",\"mergeable\"]}}}", .out = "Approved ask 41.\n" },
        .{ .args = &.{ "approve", "41", "--conditions", "none", "--note", "ship it" }, .want = "{\"command\":{\"approval_decide\":{\"ask\":41,\"approve\":true,\"conditions\":[],\"note\":\"ship it\"}}}", .out = "Approved ask 41.\n" },
        // A blank note or reason is left out: core refuses one.
        .{ .args = &.{ "approve", "41", "--note", "" }, .want = "{\"command\":{\"approval_decide\":{\"ask\":41,\"approve\":true}}}", .out = "Approved ask 41.\n" },
        .{ .args = &.{ "deny", "41" }, .want = "{\"command\":{\"approval_decide\":{\"ask\":41,\"approve\":false}}}", .out = "Denied ask 41.\n" },
        .{ .args = &.{ "deny", "41", "--reason", "wrong branch" }, .want = "{\"command\":{\"approval_decide\":{\"ask\":41,\"approve\":false,\"reason\":\"wrong branch\"}}}", .out = "Denied ask 41.\n" },
        .{ .args = &.{ "deny", "41", "--reason", "" }, .want = "{\"command\":{\"approval_decide\":{\"ask\":41,\"approve\":false}}}", .out = "Denied ask 41.\n" },
        .{ .args = &.{ "approve", "--request", "41" }, .want = "{\"command\":{\"approval_decide\":{\"request\":41,\"approve\":true}}}", .out = "Approved request 41.\n" },
        .{ .args = &.{ "deny", "--request", "41", "--reason", "no" }, .want = "{\"command\":{\"approval_decide\":{\"request\":41,\"approve\":false,\"reason\":\"no\"}}}", .out = "Denied request 41.\n" },
        .{ .args = &.{ "revoke", "--request", "43" }, .want = "{\"command\":{\"approval_withdraw\":{\"request\":43}}}", .out = "Revoked request 43.\n" },
        .{ .args = &.{ "revoke", "43" }, .want = "{\"command\":{\"approval_withdraw\":{\"request\":43}}}", .out = "Revoked request 43.\n" },
    };
    for (cases, 0..) |c, i| {
        const r = try testkit.runExe(arena, &d, c.args, .{});
        try testing.expectEqual(@as(u8, 0), r.code);
        try testing.expectEqualStrings(c.out, r.out);
        try testing.expectEqual(i + 1, rec.bodies.items.len);
        try testing.expectEqualStrings(c.want, rec.bodies.items[i]);
    }
}

test "the agent usage text doesn't list approvals" {
    const at = std.mem.find(u8, cli.usage, "agent mirrors").?;
    try testing.expect(std.mem.find(u8, cli.usage[at..], "approvals") == null);
    // The user's own lines still do.
    try testing.expect(std.mem.find(u8, cli.usage[0..at], "approvals [on|off]") != null);
}

test "approve and deny check their arguments before the server is looked for" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var d = try testkit.ExeDir.init();
    defer d.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const bad = [_][]const []const u8{
        &.{ "approve", "41", "--conditions", "ci,bogus" },
        &.{ "approve", "41", "--conditions", "" },
        &.{ "approve", "soon" },
        &.{ "approve" },
        &.{ "approve", "41", "--reason", "x" },
        &.{ "deny", "41", "--conditions", "ci" },
        &.{ "revoke" },
        &.{ "revoke", "x" },
        &.{ "approve", "41", "--request", "41" },
        &.{ "approve", "--request", "x" },
        &.{ "deny", "--request" },
    };
    for (bad) |args| {
        const r = try testkit.runExe(arena, &d, args, .{});
        try testing.expectEqual(@as(u8, 2), r.code);
        try expectHas(r.err, "usage:");
    }
}

test "approvals lists the open requests" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var d = try testkit.ExeDir.init();
    defer d.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rec: Recorder = undefined;
    try rec.start();
    defer rec.stop();
    try pointAt(arena, &d, rec.port);
    const r = try testkit.runExe(arena, &d, &.{"approvals"}, .{});
    try testing.expectEqual(@as(u8, 0), r.code);
    try testing.expectEqualStrings("request 41 \u{00B7} ask 40 \u{00B7} Sabaoth \u{00B7} pending \u{00B7} Merge acme/widgets #12 (CI pending)\n    Merge acme/widgets #12\n      squash\n", r.out);
}

test "asks shows what each approval ask is about" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var d = try testkit.ExeDir.init();
    defer d.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rec: Recorder = undefined;
    try rec.start();
    defer rec.stop();
    try pointAt(arena, &d, rec.port);
    const r = try testkit.runExe(arena, &d, &.{"asks"}, .{});
    try testing.expectEqual(@as(u8, 0), r.code);
    try expectHas(r.out, "ask 40 \u{00B7} Sabaoth \u{00B7} approval: Merge acme/widgets #12\n    Merge acme/widgets #12\n      squash\n");
    try expectHas(r.out, "ask 44 \u{00B7} Sabaoth \u{00B7} question: Which store?");
}

test "approvals on and off write the marker with no server running" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var d = try testkit.ExeDir.init();
    defer d.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expect(!d.exists("data/approvals.on"));
    const on = try testkit.runExe(arena, &d, &.{ "approvals", "on" }, .{});
    try testing.expectEqual(@as(u8, 0), on.code);
    try testing.expectEqualStrings("Approvals is on. Agents pick it up when they next launch or wake: sleep and wake running ones.\n", on.out);
    try testing.expect(d.exists("data/approvals.on"));

    const off = try testkit.runExe(arena, &d, &.{ "approvals", "off" }, .{});
    try testing.expectEqual(@as(u8, 0), off.code);
    try testing.expectEqualStrings("Approvals is off. Agents pick it up when they next launch or wake: sleep and wake running ones.\n", off.out);
    try testing.expect(!d.exists("data/approvals.on"));
    // Off again is not an error.
    try testing.expectEqual(@as(u8, 0), (try testkit.runExe(arena, &d, &.{ "approvals", "off" }, .{})).code);

    const bad = try testkit.runExe(arena, &d, &.{ "approvals", "maybe" }, .{});
    try testing.expectEqual(@as(u8, 2), bad.code);
}

test "an agent doesn't turn approvals on or off" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var d = try testkit.ExeDir.init();
    defer d.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const r = try testkit.runExe(arena, &d, &.{ "approvals", "on" }, .{ .env = &.{ .{ "PLEROMA_AGENT", "sabaoth" }, .{ "PLEROMA_TOKEN", "t" } } });
    try testing.expectEqual(@as(u8, 1), r.code);
    try expectHas(r.err, "Only the user turns approvals on or off.");
    try testing.expect(!d.exists("data/approvals.on"));
}

test "approvals requests off and on write the key and keep the others" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var d = try testkit.ExeDir.init();
    defer d.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try d.tmp.dir.writeFile(testing.io, .{ .sub_path = "data/config.json", .data = "{\"api_billing\":{\"enabled\":true},\"approvals\":{\"poll_s\":30}}" });

    const off = try testkit.runExe(arena, &d, &.{ "approvals", "requests", "off" }, .{});
    try testing.expectEqual(@as(u8, 0), off.code);
    try testing.expectEqualStrings("Requests are off: agents are blocked from gated actions and you do them by hand. Agents pick this up at their next launch or wake.\n", off.out);
    var cfg = try d.read(arena, "data/config.json");
    try expectHas(cfg, "\"requests\": false");
    try expectHas(cfg, "api_billing");
    try expectHas(cfg, "\"poll_s\": 30");

    const on = try testkit.runExe(arena, &d, &.{ "approvals", "requests", "on" }, .{});
    try testing.expectEqual(@as(u8, 0), on.code);
    try expectHas(on.out, "Requests are on");
    cfg = try d.read(arena, "data/config.json");
    try expectHas(cfg, "\"requests\": true");

    try testing.expectEqual(@as(u8, 2), (try testkit.runExe(arena, &d, &.{ "approvals", "requests", "maybe" }, .{})).code);
    const agent = try testkit.runExe(arena, &d, &.{ "approvals", "requests", "off" }, .{ .env = &.{ .{ "PLEROMA_AGENT", "sabaoth" }, .{ "PLEROMA_TOKEN", "t" } } });
    try testing.expectEqual(@as(u8, 1), agent.code);
    try expectHas(agent.err, "Only the user");
    try expectHas(try d.read(arena, "data/config.json"), "\"requests\": true");
}
