//! Tests for serve. Most spawn the built exe's serve on its own data folder: start-up,
//! the single instance, restarts, a corrupt log, shutdown, --data, Rex on and off (agents
//! kept off), and the Kamea's key. sleepAeons, the Aeons' part of serve's stop, runs
//! in-process over FakeRex and a TestServer hub at the end. cleanStop's order (the
//! Launcher before sleepAeons) is tested over a real AgentStack in agents/stack_test.zig.

const std = @import("std");
const builtin = @import("builtin");
const testkit = @import("testkit.zig");
const serve = @import("serve.zig");
const hub_mod = @import("hub.zig");
const model = @import("../core/model.zig");
const state_mod = @import("../core/state.zig");
const FakeRex = @import("../rex/fake.zig").FakeRex;
const board_mod = @import("../rex/board.zig");
const sink_mod = @import("../rex/sink.zig");

const testing = std.testing;
const io = testing.io;
const gpa = testing.allocator;

const Tmp = testkit.ExeDir;
const Serve = testkit.ServeProc;
const fetch = testkit.fetch;

fn healthPid(arena: std.mem.Allocator, port: u16) !u32 {
    const r = try fetch(arena, port, .GET, "/v1/health", null, null);
    if (r.status != 200) return error.HealthNotOk;
    const Health = struct { ok: bool, version: []const u8, pid: u32 };
    return (try std.json.parseFromSliceLeaky(Health, arena, r.body, .{ .allocate = .alloc_always })).pid;
}

test "serve writes server.json and answers health" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var t = try Tmp.init();
    defer t.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var s = try Serve.start(&t, "serve.err");
    defer s.kill();
    const info = try t.waitServerJson(arena, null);
    try testing.expectEqual(s.pid(), info.pid);
    try testing.expectEqual(@as(usize, 64), info.admin_token.len);
    try testing.expectEqualStrings("0.1.0", info.version);
    try testing.expectEqual(info.pid, try healthPid(arena, info.port));
}

test "a second serve on the same folder says already running" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var t = try Tmp.init();
    defer t.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var first = try Serve.start(&t, "first.err");
    defer first.kill();
    const info = try t.waitServerJson(arena, null);
    const json_before = try t.read(arena, "data/server.json");

    var second = try Serve.start(&t, "second.err");
    defer second.kill();
    try testing.expectEqual(@as(u8, 3), try second.exitWithin(5000));
    const err_text = try second.stderr(&t, arena);
    try testing.expect(std.mem.find(u8, err_text, "already running") != null);

    // The refused start left the running server alone.
    try testing.expectEqualStrings(json_before, try t.read(arena, "data/server.json"));
    try testing.expectEqual(info.pid, try healthPid(arena, info.port));
}

test "serve keeps state across restarts" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var t = try Tmp.init();
    defer t.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var first = try Serve.start(&t, "first.err");
    defer first.kill();
    const info1 = try t.waitServerJson(arena, null);
    const summoned = try fetch(arena, info1.port, .POST, "/v1/command", info1.admin_token, "{\"command\":{\"summon\":{\"name\":\"Ialdabaoth\",\"goal\":\"g\",\"cwd\":\"C:\\\\w\"}}}");
    try testing.expectEqual(@as(u16, 200), summoned.status);
    // The launch-file sink runs after the reply; let it finish before the kill.
    try t.waitFile("data/launch/ialdabaoth.json");
    first.kill();

    var second = try Serve.start(&t, "second.err");
    defer second.kill();
    const info2 = try t.waitServerJson(arena, info1.pid);
    try testing.expect(!std.mem.eql(u8, info1.admin_token, info2.admin_token));

    const st = try fetch(arena, info2.port, .GET, "/v1/state", info2.admin_token, null);
    try testing.expectEqual(@as(u16, 200), st.status);
    const View = struct { archons: []const struct { id: []const u8 } };
    const view = try std.json.parseFromSliceLeaky(View, arena, st.body, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    try testing.expectEqual(@as(usize, 1), view.archons.len);
    try testing.expectEqualStrings("ialdabaoth", view.archons[0].id);
    try testing.expect(t.exists("data/launch/ialdabaoth.json"));

    // No token reaches the server log.
    const Launch = struct { token: []const u8 };
    const launch = try std.json.parseFromSliceLeaky(Launch, arena, try t.read(arena, "data/launch/ialdabaoth.json"), .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    const server_log = try t.read(arena, "data/pleroma.log");
    try testing.expect(std.mem.find(u8, server_log, "listening on 127.0.0.1:") != null);
    for ([_][]const u8{ info1.admin_token, info2.admin_token, launch.token }) |secret| {
        try testing.expect(std.mem.find(u8, server_log, secret) == null);
    }
}

test "serve refuses a corrupt log" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var t = try Tmp.init();
    defer t.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // A complete line (it ends in a newline), so it is corrupt rather than torn.
    const bad = "{\"v\":1,\"seq\":1\n";
    try t.tmp.dir.writeFile(io, .{ .sub_path = "data/events.jsonl", .data = bad });

    var s = try Serve.start(&t, "serve.err");
    defer s.kill();
    try testing.expectEqual(@as(u8, 4), try s.exitWithin(5000));
    const err_text = try s.stderr(&t, arena);
    try testing.expect(std.mem.find(u8, err_text, "line 1") != null);
    try testing.expect(std.mem.find(u8, err_text, "events.jsonl was left as it is") != null);
    try testing.expectEqualStrings(bad, try t.read(arena, "data/events.jsonl"));
    try testing.expect(!t.exists("data/server.json"));
}

test "shutdown removes server.json first and exits 0" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var t = try Tmp.init();
    defer t.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var s = try Serve.start(&t, "serve.err");
    defer s.kill();
    const info = try t.waitServerJson(arena, null);
    const r = try fetch(arena, info.port, .POST, "/v1/shutdown", info.admin_token, null);
    try testing.expectEqual(@as(u16, 200), r.status);

    // Whenever the port has stopped answering, server.json must already be gone.
    var waited: u32 = 0;
    while (true) : (waited += 5) {
        if (waited > 5000) return error.Timeout;
        var probe = std.heap.ArenaAllocator.init(gpa);
        defer probe.deinit();
        const answering = if (healthPid(probe.allocator(), info.port)) |_| true else |_| false;
        if (!answering) {
            try testing.expect(!t.exists("data/server.json"));
            break;
        }
        try io.sleep(.fromMilliseconds(5), .awake);
    }
    try testing.expectEqual(@as(u8, 0), try s.exitWithin(5000));
    try testing.expect(!t.exists("data/server.json"));
    // A clean stop frees everything (the debug allocator reports leaks on stderr).
    const err_text = try s.stderr(&t, arena);
    try testing.expect(std.mem.find(u8, err_text, "leak") == null);
}

test "serve --data writes server.json in that folder" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var t = try Tmp.init();
    defer t.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // PLEROMA_DATA points at t.data; --data must win.
    const other = try std.fs.path.join(arena, &.{ t.root, "other-data" });
    var s = try Serve.startArgs(&t, "serve.err", &.{}, &.{}, &.{ "--data", other });
    defer s.kill();
    var info: @import("store.zig").ServerInfo = undefined;
    var waited: u32 = 0;
    while (true) : (waited += 20) {
        if (waited > 5000) return error.Timeout;
        if (@import("store.zig").readServerInfo(arena, io, other)) |i| {
            info = i;
            break;
        } else |_| {}
        try io.sleep(.fromMilliseconds(20), .awake);
    }
    try testing.expectEqual(s.pid(), info.pid);
    try testing.expect(!t.exists("data/server.json"));
    try testing.expect(t.exists("other-data/pleroma.log"));
    try testing.expectEqual(info.pid, try healthPid(arena, info.port));
}

// ---- Rex in serve (P3 Task 7) ---------------------------------------------------

const summon_body = "{\"command\":{\"summon\":{\"name\":\"Ialdabaoth\",\"goal\":\"g\",\"cwd\":\"C:\\\\w\"}}}";

/// fake/rex.cmd: appends its arguments to fake/rex-calls.txt and answers `new`
/// with a session. Returns its absolute path (in arena). It has no bin\rex-server.exe.
fn fakeRex(t: *Tmp, arena: std.mem.Allocator) ![]const u8 {
    try t.tmp.dir.createDirPath(io, "fake");
    const script = "@echo off\r\n" ++
        "echo %*>>\"%~dp0rex-calls.txt\"\r\n" ++
        "if \"%1\"==\"new\" echo {\"session_id\":\"session:fake\",\"initial_windows\":[{\"window_id\":\"window:fake0\",\"block_ids\":[\"block:fake0\"],\"revision\":1}]}\r\n" ++
        "exit /b 0\r\n";
    try t.tmp.dir.writeFile(io, .{ .sub_path = "fake/rex.cmd", .data = script });
    return std.fs.path.join(arena, &.{ t.root, "fake", "rex.cmd" });
}

fn waitContains(arena: std.mem.Allocator, t: *Tmp, sub_path: []const u8, needle: []const u8) !void {
    var waited: u32 = 0;
    while (waited < 5000) : (waited += 50) {
        if (t.read(arena, sub_path)) |text| {
            if (std.mem.find(u8, text, needle) != null) return;
        } else |_| {}
        try io.sleep(.fromMilliseconds(50), .awake);
    }
    return error.Timeout;
}

/// POST /v1/shutdown, then the exit code within ms, and no leak on stderr.
fn shutdown(arena: std.mem.Allocator, t: *Tmp, s: *Serve, info: @import("store.zig").ServerInfo, ms: u32) !void {
    const r = try fetch(arena, info.port, .POST, "/v1/shutdown", info.admin_token, null);
    try testing.expectEqual(@as(u16, 200), r.status);
    try testing.expectEqual(@as(u8, 0), try s.exitWithin(ms));
    try testing.expect(std.mem.find(u8, try s.stderr(t, arena), "leak") == null);
}

test "with PLEROMA_NO_REX=1 serve never runs rex" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var t = try Tmp.init();
    defer t.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fake = try fakeRex(&t, arena);

    var s = try Serve.startEnv(&t, "serve.err", &.{.{ "PLEROMA_REX", fake }}, &.{});
    defer s.kill();
    const info = try t.waitServerJson(arena, null);
    try testing.expectEqual(@as(u16, 200), (try fetch(arena, info.port, .POST, "/v1/command", info.admin_token, summon_body)).status);
    try io.sleep(.fromMilliseconds(1000), .awake);
    try testing.expect(!t.exists("fake/rex-calls.txt"));
    try testing.expect(std.mem.find(u8, try t.read(arena, "data/pleroma.log"), "rex: off (PLEROMA_NO_REX)") != null);
    try shutdown(arena, &t, &s, info, 5000);
}

test "serve drives the Rex sink" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var t = try Tmp.init();
    defer t.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fake = try fakeRex(&t, arena);

    var s = try Serve.startEnv(&t, "serve.err", &.{.{ "PLEROMA_REX", fake }}, &.{"PLEROMA_NO_REX"});
    defer s.kill();
    const info = try t.waitServerJson(arena, null);
    try testing.expectEqual(@as(u16, 200), (try fetch(arena, info.port, .POST, "/v1/command", info.admin_token, summon_body)).status);
    try waitContains(arena, &t, "fake/rex-calls.txt", "Archon Ialdabaoth");
    try testing.expect(std.mem.find(u8, try t.read(arena, "fake/rex-calls.txt"), "new") != null);
    try waitContains(arena, &t, "data/pleroma.log", "rex events: can't start");
    try testing.expect(std.mem.find(u8, try t.read(arena, "data/pleroma.log"), "rex: on (") != null);
    try shutdown(arena, &t, &s, info, 6000);
}

test "with Rex on, the test kit keeps agents off" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var t = try Tmp.init();
    defer t.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fake = try fakeRex(&t, arena);

    var s = try Serve.startEnv(&t, "serve.err", &.{.{ "PLEROMA_REX", fake }}, &.{"PLEROMA_NO_REX"});
    defer s.kill();
    const info = try t.waitServerJson(arena, null);
    try testing.expect(std.mem.find(u8, try t.read(arena, "data/pleroma.log"), "agents: off") != null);
    try shutdown(arena, &t, &s, info, 6000);
}

test "with rex.com missing serve keeps serving" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var t = try Tmp.init();
    defer t.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var s = try Serve.startEnv(&t, "serve.err", &.{}, &.{"PLEROMA_NO_REX"});
    defer s.kill();
    const info = try t.waitServerJson(arena, null);
    try testing.expectEqual(info.pid, try healthPid(arena, info.port));
    try testing.expectEqual(@as(u16, 200), (try fetch(arena, info.port, .POST, "/v1/command", info.admin_token, summon_body)).status);
    try testing.expectEqual(info.pid, try healthPid(arena, info.port));
    try shutdown(arena, &t, &s, info, 6000);
}

test "serve makes a relative --data absolute" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var t = try Tmp.init();
    defer t.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // testing.tmpDir's sub_path is relative to the working folder, which the child shares.
    const rel = try std.fs.path.join(arena, &.{ ".zig-cache", "tmp", &t.tmp.sub_path, "rel-data" });
    const abs = try std.fs.path.join(arena, &.{ t.root, "rel-data" });
    var s = try Serve.startArgs(&t, "serve.err", &.{}, &.{}, &.{ "--data", rel });
    defer s.kill();
    var info: @import("store.zig").ServerInfo = undefined;
    var waited: u32 = 0;
    while (true) : (waited += 20) {
        if (waited > 5000) return error.Timeout;
        if (@import("store.zig").readServerInfo(arena, io, abs)) |i| {
            info = i;
            break;
        } else |_| {}
        try io.sleep(.fromMilliseconds(20), .awake);
    }
    // The folder serve uses (and hands its agent tabs as PLEROMA_DATA) is absolute.
    const server_log = try t.read(arena, "rel-data/pleroma.log");
    const at = std.mem.find(u8, server_log, "data in ") orelse return error.NoDataLine;
    const rest = server_log[at + "data in ".len ..];
    const shown = std.mem.trimEnd(u8, rest[0 .. std.mem.findScalar(u8, rest, '\n') orelse rest.len], "\r");
    try testing.expect(std.fs.path.isAbsolute(shown));
    try testing.expect(std.mem.endsWith(u8, shown, "rel-data"));
    try shutdown(arena, &t, &s, info, 6000);
}

// ---- the Quantum Kamea in serve -------------------------------------------------

test "serve's summon casts an os_fallback genesis, and the key never shows" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var t = try Tmp.init();
    defer t.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // A key in the environment, with the network off (the test kit's PLEROMA_NO_QRNG=1).
    const canary = "CANARY-KEY-DO-NOT-LEAK-7f3e";
    var s = try Serve.startEnv(&t, "serve.err", &.{.{ "PLEROMA_ANU_QRNG_KEY", canary }}, &.{});
    defer s.kill();
    const info = try t.waitServerJson(arena, null);
    const r = try fetch(arena, info.port, .POST, "/v1/command", info.admin_token, "{\"command\":{\"summon\":{\"name\":\"Sabaoth\",\"goal\":\"g\",\"cwd\":\"C:\\\\w\"}}}");
    try testing.expectEqual(@as(u16, 200), r.status);
    try testing.expect(std.mem.find(u8, r.body, "\"kamea_genesis\"") != null);
    try testing.expect(std.mem.find(u8, r.body, "\"provenance\":\"os_fallback\"") != null);
    try waitContains(arena, &t, "data/shared/codex/sabaoth/archon.md", "genesis · Genesis: Mars, order 5 · transform ");
    try testing.expect(std.mem.find(u8, try t.read(arena, "data/shared/codex/sabaoth/archon.md"), "· os_fallback") != null);

    const server_log = try t.read(arena, "data/pleroma.log");
    try testing.expect(std.mem.find(u8, server_log, "qrng: key present (env), network off, pool open") != null);
    try testing.expect(std.mem.find(u8, server_log, "csprng seed: os_fallback") != null);
    try shutdown(arena, &t, &s, info, 5000);
    for ([_][]const u8{ "data/pleroma.log", "data/events.jsonl", "data/server.json", "serve.err", "data/shared/codex/sabaoth/archon.md" }) |p| {
        const text = t.read(arena, p) catch continue;
        try testing.expect(std.mem.find(u8, text, canary) == null);
    }
}

test "serve reads the key file and says so" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var t = try Tmp.init();
    defer t.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const canary = "CANARY-FILE-KEY-DO-NOT-LEAK";
    try t.tmp.dir.writeFile(io, .{ .sub_path = "data/anu-qrng.key", .data = canary ++ "\r\n" });

    var s = try Serve.start(&t, "serve.err");
    defer s.kill();
    const info = try t.waitServerJson(arena, null);
    const server_log = try t.read(arena, "data/pleroma.log");
    try testing.expect(std.mem.find(u8, server_log, "qrng: key present (file), network off, pool open") != null);
    try shutdown(arena, &t, &s, info, 5000);
    try testing.expect(std.mem.find(u8, try t.read(arena, "data/pleroma.log"), canary) == null);
    try testing.expect(std.mem.find(u8, try s.stderr(&t, arena), canary) == null);
}

// ---- sleepAeons: serve's stop puts the Aeons to sleep (A2 Task 6) ---------------
// These run in-process, over FakeRex and a TestServer hub, not the built exe.

const AeonState = struct { state: model.AgentState, server_slept: bool };

fn aeonState(hub: *hub_mod.Hub, a: std.mem.Allocator, id: []const u8) !AeonState {
    return hub.query(AeonState, a, id, struct {
        fn f(agent: []const u8, _: std.mem.Allocator, st: *const state_mod.State) anyerror!AeonState {
            const rec = st.get(agent).?;
            return .{ .state = rec.state, .server_slept = rec.aeon.?.server_slept };
        }
    }.f);
}

/// FakeRex, a Board, a TestServer started with the Rex sink, and the sink started,
/// as rex/sink_test.zig's Rig builds them. Initialise in place.
const AeonRig = struct {
    fake: FakeRex,
    board: board_mod.Board,
    ts: testkit.TestServer,
    sink: sink_mod.RexSink,
    arena_state: std.heap.ArenaAllocator,

    fn init(self: *AeonRig) !void {
        self.fake = FakeRex.init(gpa);
        self.board = board_mod.Board.init(gpa);
        self.arena_state = std.heap.ArenaAllocator.init(gpa);
        self.sink = sink_mod.RexSink.init(gpa, &self.ts.hub, self.fake.rex(), &self.board, self.ts.mlog.log(), .{ .poll_ms = 1_000_000, .retry_ms = 1_000_000 });
        try self.ts.startWith(&.{self.sink.sink()});
        try self.sink.start();
    }

    fn deinit(self: *AeonRig) void {
        self.sink.stop();
        self.ts.stop();
        self.sink.deinit();
        self.board.deinit();
        self.fake.deinit();
        self.arena_state.deinit();
    }

    fn a(self: *AeonRig) std.mem.Allocator {
        return self.arena_state.allocator();
    }
};

test "sleepAeons sleeps an awake Aeon and closes his tab before serve stops" {
    {
        var r: AeonRig = undefined;
        try r.init();
        defer r.deinit();
        // The Pleroma session (session:1) with its UI tab (window:1), as pleroma up leaves them.
        const made = try r.fake.rex().newSession(r.a(), "Pleroma");
        const ui = try r.fake.rex().openTab(r.a(), made.session, "Pleroma · UI", "C:\\w", &.{"ui"});
        try testing.expectEqualStrings("window:1", ui.window);
        try r.ts.horos();
        r.sink.drain();
        const tab = try r.sink.openAgentTab(r.a(), "horos", "C:\\w", &.{"cmd"});
        r.sink.drain();
        r.ts.hub.drain();
        try testing.expect(r.fake.hasCall("openTab session:1"));
        try testing.expectEqualStrings("window:2", tab.window);
        try r.ts.ok(.system, .{ .program_status = .{ .agent = "horos", .status = .{ .state = .working } } });
        r.sink.drain();
        try testing.expectEqual(model.AgentState.working, (try aeonState(&r.ts.hub, r.a(), "horos")).state);

        const before = r.fake.callCount("closeWindow session:1 window:2");
        serve.sleepAeons(&r.ts.hub, &r.sink, r.ts.mlog.log());
        // No drain of the test's own: sleepAeons has drained the hub and the sink, and the sink
        // is still running (deinit stops it), so the close reached Rex before any stop.
        try testing.expectEqual(before + 1, r.fake.callCount("closeWindow session:1 window:2"));
        try testing.expectEqual(@as(usize, 0), r.fake.callCount("killSession"));
        try testing.expectEqual(@as(usize, 0), r.fake.callCount("closeWindow session:1 window:1"));
        const h = try aeonState(&r.ts.hub, r.a(), "horos");
        try testing.expectEqual(model.AgentState.sleeping, h.state);
        try testing.expect(h.server_slept);
    }
    // Rex off: no Rex sink, so only the hub is drained; Horos still sleeps for the serve stop.
    var ts: testkit.TestServer = undefined;
    try ts.start();
    defer ts.stop();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    try ts.horos();
    serve.sleepAeons(&ts.hub, null, ts.mlog.log());
    const h = try aeonState(&ts.hub, arena_state.allocator(), "horos");
    try testing.expectEqual(model.AgentState.sleeping, h.state);
    try testing.expect(h.server_slept);
}
