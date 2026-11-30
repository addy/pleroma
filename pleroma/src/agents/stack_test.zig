//! Tests for agents/stack.zig: env wiring over FakeRex, a RexSink and a TestServer, the
//! Preflight on the HTTP path, the off switch, and the stop order.

const std = @import("std");
const model = @import("../core/model.zig");
const routing = @import("../core/routing.zig");
const testkit = @import("../server/testkit.zig");
const FakeRex = @import("../rex/fake.zig").FakeRex;
const board_mod = @import("../rex/board.zig");
const sink_mod = @import("../rex/sink.zig");
const agents = @import("stack.zig");
const serve = @import("../server/serve.zig");
const state_mod = @import("../core/state.zig");
const event = @import("../core/event.zig");

const testing = std.testing;
const gpa = testing.allocator;
const io = testing.io;
const Allocator = std.mem.Allocator;
const Map = std.process.Environ.Map;

const Rig = struct {
    tmp: testing.TmpDir = undefined,
    arena_state: std.heap.ArenaAllocator = undefined,
    root: []const u8 = "",
    env: Map = undefined,
    fake: FakeRex = undefined,
    board: board_mod.Board = undefined,
    ts: testkit.TestServer = undefined,
    rex_sink: sink_mod.RexSink = undefined,
    stack: agents.AgentStack = undefined,

    fn init(r: *Rig, extra: []const [2][]const u8) !void {
        r.* = .{};
        r.arena_state = .init(gpa);
        r.tmp = testing.tmpDir(.{});
        r.root = try r.tmp.dir.realPathFileAlloc(io, ".", r.a());
        for ([_][]const u8{ "data/launch", "data/shared/briefs", "home/.claude/skills/i-have-adhd", "untrusted" }) |d| try r.tmp.dir.createDirPath(io, d);
        try r.tmp.dir.writeFile(io, .{ .sub_path = "home/.claude/skills/i-have-adhd/SKILL.md", .data = "# skill" });
        try r.tmp.dir.writeFile(io, .{ .sub_path = "home/.claude.json", .data = "{\"projects\":{}}" });
        r.env = Map.init(gpa);
        try r.env.put("PLEROMA_EXE", "C:\\p\\pleroma.exe");
        try r.env.put("PLEROMA_CLAUDE", "C:\\c\\claude.exe");
        try r.env.put("PLEROMA_AGY", "C:\\g\\agy.exe");
        try r.env.put("USERPROFILE", try r.path("home"));
        try r.env.put("HOME", try r.path("home"));
        try r.env.put("LOCALAPPDATA", try r.path("local"));
        for (extra) |kv| try r.env.put(kv[0], kv[1]);
        r.fake = FakeRex.init(gpa);
        r.board = board_mod.Board.init(gpa);
        r.rex_sink = sink_mod.RexSink.init(gpa, &r.ts.hub, r.fake.rex(), &r.board, r.ts.mlog.log(), .{ .poll_ms = 1_000_000, .retry_ms = 1_000_000 });
        errdefer r.rex_sink.deinit();
        try r.stack.init(gpa, &r.ts.hub, &r.rex_sink, &r.env, try r.path("data"), r.ts.mlog.log());
        try r.ts.startWith(&.{ r.rex_sink.sink(), r.stack.launcher.sink() });
        r.ts.api.preflight = r.stack.preflight();
        try r.rex_sink.start();
        try r.stack.start();
    }

    fn deinit(r: *Rig) void {
        r.stack.stop();
        r.rex_sink.stop();
        r.ts.stop();
        r.stack.deinit();
        r.rex_sink.deinit();
        r.board.deinit();
        r.fake.deinit();
        r.env.deinit();
        r.tmp.cleanup();
        r.arena_state.deinit();
    }

    fn a(r: *Rig) Allocator {
        return r.arena_state.allocator();
    }

    fn path(r: *Rig, rel: []const u8) ![]const u8 {
        return std.fs.path.join(r.a(), &.{ r.root, rel });
    }

    fn settle(r: *Rig) void {
        for (0..2) |_| {
            r.ts.hub.drain();
            r.stack.launcher.drain();
            r.rex_sink.drain();
        }
    }
};

test "env picks the exes" {
    var r: Rig = undefined;
    try r.init(&.{});
    defer r.deinit();
    try r.ts.ok(.user, .{ .summon = .{ .name = "Sabaoth", .goal = "g", .cwd = r.root } });
    r.settle();
    const tabs = try r.fake.openTabs(r.a());
    try testing.expectEqual(@as(usize, 1), tabs.len);
    const data_arg = try std.fmt.allocPrint(r.a(), "PLEROMA_DATA={s}", .{try r.path("data")});
    const want = [_][]const u8{ "C:\\p\\pleroma.exe", "exec", "--env", data_arg, "sabaoth", "--", "C:\\c\\claude.exe" };
    for (want, 0..) |w, i| try testing.expectEqualStrings(w, tabs[0].argv[i]);

    // git: PLEROMA_GIT, else Windows <ProgramFiles>\Git\cmd\git.exe or POSIX fallback.
    var env = Map.init(gpa);
    defer env.deinit();
    try env.put("PLEROMA_EXE", "C:\\p\\pleroma.exe");
    try env.put("PLEROMA_CLAUDE", "C:\\c\\claude.exe");
    try env.put("PLEROMA_AGY", "C:\\g\\agy.exe");
    try env.put("PLEROMA_GIT", "D:\\tools\\git.exe");
    try env.put("ProgramFiles", "C:\\PF");
    try testing.expectEqualStrings("D:\\tools\\git.exe", (try agents.exesFromEnv(r.a(), &env)).git);
    if (@import("builtin").os.tag == .windows) {
        try env.put("PLEROMA_GIT", "");
        try testing.expectEqualStrings("C:\\PF\\Git\\cmd\\git.exe", (try agents.exesFromEnv(r.a(), &env)).git);
        try testing.expect(env.swapRemove("PLEROMA_GIT"));
        try testing.expectEqualStrings("C:\\PF\\Git\\cmd\\git.exe", (try agents.exesFromEnv(r.a(), &env)).git);
        try testing.expect(env.swapRemove("ProgramFiles"));
        try testing.expectEqualStrings("C:\\Program Files\\Git\\cmd\\git.exe", (try agents.exesFromEnv(r.a(), &env)).git);
    }
}

test "archon argv from env" {
    var r: Rig = undefined;
    try r.init(&.{.{ "PLEROMA_ARCHON_ARGV", "[\"cmd\",\"/k\"]" }});
    defer r.deinit();
    try r.ts.ok(.user, .{ .summon = .{ .name = "Sabaoth", .goal = "g", .cwd = r.root } });
    r.settle();
    const argv = (try r.fake.openTabs(r.a()))[0].argv;
    try testing.expectEqualStrings("--", argv[argv.len - 3]);
    try testing.expectEqualStrings("cmd", argv[argv.len - 2]);
    try testing.expectEqualStrings("/k", argv[argv.len - 1]);
}

test "a bad PLEROMA_ARCHON_ARGV is refused" {
    var env = Map.init(gpa);
    defer env.deinit();
    try env.put("PLEROMA_ARCHON_ARGV", "cmd");
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    try testing.expectError(error.BadArchonArgv, agents.archonArgv(arena_state.allocator(), &env));
    try env.put("PLEROMA_ARCHON_ARGV", "[\"cmd\",3]");
    try testing.expectError(error.BadArchonArgv, agents.archonArgv(arena_state.allocator(), &env));
    try env.put("PLEROMA_ARCHON_ARGV", "[\"cmd\",\"/k\"]");
    const ok = (try agents.archonArgv(arena_state.allocator(), &env)).?;
    try testing.expectEqual(@as(usize, 2), ok.len);
}

test "preflight on the API" {
    var r: Rig = undefined;
    try r.init(&.{});
    defer r.deinit();
    const cwd = try r.path("untrusted");
    const body = try std.json.Stringify.valueAlloc(r.a(), .{ .command = .{ .summon = .{ .goal = "g", .cwd = cwd } } }, .{});
    const reply = try r.ts.user(r.a(), .POST, "/v1/command", body);
    try testing.expect(reply.status != 200);
    try testing.expect(std.mem.find(u8, reply.body, "Claude Code hasn't trusted") != null);
}

test "an exe path a hook command can't hold is logged at startup" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try tmp.dir.createDirPath(io, "data");
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var env = Map.init(gpa);
    defer env.deinit();
    try env.put("PLEROMA_CLAUDE", "C:\\c\\claude.exe");
    try env.put("PLEROMA_AGY", "C:\\g\\agy.exe");
    try env.put("USERPROFILE", try std.fs.path.join(a, &.{ root, "home" }));
    try env.put("HOME", try std.fs.path.join(a, &.{ root, "home" }));
    try env.put("LOCALAPPDATA", try std.fs.path.join(a, &.{ root, "local" }));
    // The test server starts first, so a line logged by init lands in its log.
    var ts: testkit.TestServer = undefined;
    try ts.start();
    defer ts.stop();
    var fake = FakeRex.init(gpa);
    defer fake.deinit();
    var board = board_mod.Board.init(gpa);
    defer board.deinit();
    var rex_sink = sink_mod.RexSink.init(gpa, &ts.hub, fake.rex(), &board, ts.mlog.log(), .{});
    defer rex_sink.deinit();
    const data = try std.fs.path.join(a, &.{ root, "data" });
    const unsafe = "agents: the exe path C:\\p%x\\pleroma.exe can't go in a hook command, so every launch will fail";

    try env.put("PLEROMA_EXE", "C:\\p\\pleroma.exe");
    {
        var stack: agents.AgentStack = undefined;
        try stack.init(gpa, &ts.hub, &rex_sink, &env, data, ts.mlog.log());
        defer stack.deinit();
        try testing.expect(!ts.mlog.contains("can't go in a hook command"));
    }
    // Agents stay on: init succeeds, and only the log says why every launch will fail.
    try env.put("PLEROMA_EXE", "C:\\p%x\\pleroma.exe");
    var stack: agents.AgentStack = undefined;
    try stack.init(gpa, &ts.hub, &rex_sink, &env, data, ts.mlog.log());
    defer stack.deinit();
    try testing.expect(ts.mlog.contains(unsafe));
}

test "the no-agents switch" {
    var env = Map.init(gpa);
    defer env.deinit();
    try testing.expect(agents.enabled(&env));
    try env.put("PLEROMA_NO_AGENTS", "1");
    try testing.expect(!agents.enabled(&env));
    try env.put("PLEROMA_NO_AGENTS", "0");
    try testing.expect(agents.enabled(&env));
}

const Gate = struct {
    entered: std.atomic.Value(bool) = .init(false),
    release: std.atomic.Value(bool) = .init(false),
    fn hold(ctx: ?*anyopaque) void {
        const g: *Gate = @ptrCast(@alignCast(ctx.?));
        g.entered.store(true, .release);
        while (!g.release.load(.acquire)) io.sleep(.fromMilliseconds(5), .awake) catch {};
    }
};

fn stopIt(s: *agents.AgentStack, done: *std.atomic.Value(bool)) void {
    s.stop();
    done.store(true, .release);
}

test "stop gives up mid-open" {
    var r: Rig = undefined;
    try r.init(&.{});
    defer r.deinit();
    try r.ts.ok(.user, .{ .summon = .{ .name = "Sabaoth", .goal = "g", .cwd = r.root } });
    r.settle();
    // x's open reaches ensureSession, which asks Rex about the remembered session: hold it there.
    var gate: Gate = .{};
    r.fake.onNextCall("sessionInfo", &gate, Gate.hold);
    try r.ts.ok(.{ .agent = "sabaoth" }, .{ .spawn = .{ .slug = "x", .agent = .claude } });
    var waited: u32 = 0;
    while (!gate.entered.load(.acquire)) : (waited += 5) {
        if (waited > 5000) return error.Timeout;
        try io.sleep(.fromMilliseconds(5), .awake);
    }
    var done: std.atomic.Value(bool) = .init(false);
    const t = try std.Thread.spawn(.{}, stopIt, .{ &r.stack, &done });
    try io.sleep(.fromMilliseconds(50), .awake);
    try testing.expect(!done.load(.acquire));
    const calls = r.fake.callCount("");
    const released = std.Io.Clock.awake.now(io).toMilliseconds();
    gate.release.store(true, .release);
    t.join();
    try testing.expect(std.Io.Clock.awake.now(io).toMilliseconds() - released < 1000);
    try testing.expectEqual(calls, r.fake.callCount(""));
    for (try r.fake.openTabs(r.a())) |tab| try testing.expect(tab.argv.len < 5 or !std.mem.eql(u8, tab.argv[4], "sabaoth/x"));
}

fn horosState(r: *Rig) !model.AgentState {
    return r.ts.hub.query(model.AgentState, r.a(), @as([]const u8, "horos"), struct {
        fn f(id: []const u8, _: Allocator, st: *const state_mod.State) anyerror!model.AgentState {
            return st.get(id).?.state;
        }
    }.f);
}

/// Where Horos's rex_bound and his state_changed to sleeping with cause server_stop sit in the
/// event log: their seqs, or null when absent. Read under the hub's lock, which appends under it.
const Order = struct { bound: ?u64 = null, slept: ?u64 = null };

fn horosOrder(r: *Rig) !Order {
    return r.ts.hub.query(Order, r.a(), &r.ts.appender, struct {
        fn f(app: *testkit.RecordingAppender, ar: Allocator, _: *const state_mod.State) anyerror!Order {
            var o: Order = .{};
            for (app.lines.items) |bytes| {
                const line = try event.decode(ar, bytes);
                switch (line.ev) {
                    .rex_bound => |e| if (o.bound == null and std.mem.eql(u8, e.agent, "horos")) {
                        o.bound = line.seq;
                    },
                    .state_changed => |e| if (std.mem.eql(u8, e.agent, "horos") and e.to == .sleeping and e.cause == .server_stop) {
                        o.slept = line.seq;
                    },
                    else => {},
                }
            }
            return o;
        }
    }.f);
}

/// serve's clean stop, then its defers' agents stop, which raises the Rex sink's stop flag.
fn cleanStopThenStop(r: *Rig) void {
    serve.cleanStop(&r.ts.hub, &r.rex_sink, &r.stack, r.ts.mlog.log());
    r.stack.stop();
}

test "serve's clean stop lets an Aeon's open in flight bind, then closes his tab while Rex is live" {
    var r: Rig = undefined;
    try r.init(&.{});
    defer r.deinit();
    // The Pleroma session (session:1) with its UI tab (window:1), made before the hold is armed.
    const made = try r.fake.rex().newSession(r.a(), "Pleroma");
    const ui = try r.fake.rex().openTab(r.a(), made.session, "Pleroma · UI", "C:\\w", &.{"ui"});
    try testing.expectEqualStrings("window:1", ui.window);
    var gate: Gate = .{};
    defer gate.release.store(true, .release);
    r.fake.onNextCall("openTab", &gate, Gate.hold);
    try r.ts.horos();
    var waited: u32 = 0;
    while (!gate.entered.load(.acquire)) : (waited += 5) {
        if (waited > 5000) return error.Timeout;
        try io.sleep(.fromMilliseconds(5), .awake);
    }

    const t = try std.Thread.spawn(.{}, cleanStopThenStop, .{&r});
    var joined = false;
    defer if (!joined) {
        gate.release.store(true, .release);
        t.join();
    };
    waited = 0;
    while (!r.stack.launcher.stopping.load(.acquire)) : (waited += 5) {
        if (waited > 5000) return error.Timeout;
        try io.sleep(.fromMilliseconds(5), .awake);
    }
    // The clean stop has begun with his open in flight: let it finish.
    gate.release.store(true, .release);
    t.join();
    joined = true;

    // The Launcher's stop waited for the open, so his tab bound before stop_aeons slept him.
    const order = try horosOrder(&r);
    try testing.expect(order.bound != null);
    try testing.expect(order.slept != null);
    try testing.expect(order.bound.? < order.slept.?);
    try testing.expectEqual(@as(usize, 1), r.fake.callCount("closeWindow session:1 window:2"));
    try testing.expectEqual(@as(usize, 0), r.fake.callCount("closeWindow session:1 window:1"));
    try testing.expectEqual(model.AgentState.sleeping, try horosState(&r));
}
