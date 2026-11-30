//! Tests for rex/watcher.zig: events into hub commands, a real child replaying
//! lines (cmd /c type), restarts, the resync gate and stopping.

const std = @import("std");
const builtin = @import("builtin");
const rt = @import("../rt.zig");
const core = @import("../core/core.zig");
const model = @import("../core/model.zig");
const state_mod = @import("../core/state.zig");
const testkit = @import("../server/testkit.zig");
const events = @import("events.zig");
const board_mod = @import("board.zig");
const watcher = @import("watcher.zig");

const testing = std.testing;
const gpa = testing.allocator;
const io = testing.io;
const Allocator = std.mem.Allocator;
const State = state_mod.State;
const Board = board_mod.Board;
const win = std.os.windows;

// The fixture's terminal tab: its session, window and block.
const S = "session:01a21bd2-5364-79f0-9aa6-e50187532ea9";
const W = "window:01a21bd2-53c1-7096-954b-5e54ef85be59";
const B = "block:01a21bd2-53a7-7a75-aa34-c871ce47220e";

fn bind(ts: *testkit.TestServer, agent: []const u8, session: []const u8, window: []const u8, block: []const u8) !void {
    try ts.ok(.system, .{ .bind_rex = .{ .agent = agent, .session_id = session, .window_id = window, .block_id = block } });
}

const Q = struct { board: *Board, ev: events.Event, now: i64 };

fn commands(ts: *testkit.TestServer, arena: Allocator, board: *Board, ev: events.Event) ![]const core.Command {
    return ts.hub.query([]const core.Command, arena, Q{ .board = board, .ev = ev, .now = testkit.t0 }, struct {
        fn f(q: Q, a: Allocator, st: *const State) anyerror![]const core.Command {
            return watcher.commandsFor(a, st, q.board, q.ev, q.now);
        }
    }.f);
}

fn stateOf(ts: *testkit.TestServer, id: []const u8) !model.AgentState {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    return ts.hub.query(model.AgentState, arena_state.allocator(), id, struct {
        fn f(agent: []const u8, _: Allocator, st: *const State) anyerror!model.AgentState {
            return st.get(agent).?.state;
        }
    }.f);
}

fn waitState(ts: *testkit.TestServer, id: []const u8, want: model.AgentState, ms: u32) !void {
    var waited: u32 = 0;
    while (waited < ms) : (waited += 20) {
        if (try stateOf(ts, id) == want) return;
        try io.sleep(.fromMilliseconds(20), .awake);
    }
    return error.Timeout;
}

fn statusLine(arena: Allocator, block: []const u8, state: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{{\"type\":\"session_event\",\"payload\":{{\"session_id\":\"{s}\",\"event\":{{\"type\":\"block_event\",\"payload\":{{\"block_id\":\"{s}\",\"creator_name\":\"com.superlogical.terminal\",\"name\":\"program_status_changed\",\"payload\":{{\"id\":\"\",\"record\":{{\"state\":\"{s}\",\"app\":\"pleroma\",\"msg\":\"\"}},\"reason\":\"report\"}}}}}}}}}}", .{ S, block, state });
}

fn closedLine(arena: Allocator, block: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{{\"type\":\"session_event\",\"payload\":{{\"session_id\":\"{s}\",\"event\":{{\"type\":\"block_closed\",\"payload\":{{\"block_id\":\"{s}\"}}}}}}}}", .{ S, block });
}

/// Writes bytes to a file in tmp; returns its absolute path (in arena).
fn tmpFile(tmp: *testing.TmpDir, arena: Allocator, bytes: []const u8) ![]const u8 {
    try tmp.dir.writeFile(io, .{ .sub_path = "events.jsonl", .data = bytes });
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    return std.fs.path.join(arena, &.{ root, "events.jsonl" });
}

/// Counts on_start calls; optionally sleeps, then records whether fix-auth was still not lost.
const Starter = struct {
    ts: *testkit.TestServer,
    count: std.atomic.Value(u32) = .init(0),
    sleep_ms: u32 = 0,
    saw_not_lost: std.atomic.Value(bool) = .init(false),

    fn onStart(self: *Starter) watcher.OnStart {
        return .{ .ctx = self, .run = run };
    }

    fn run(ctx: ?*anyopaque) void {
        const self: *Starter = @ptrCast(@alignCast(ctx.?));
        if (self.sleep_ms > 0) {
            io.sleep(.fromMilliseconds(self.sleep_ms), .awake) catch {};
            const st = stateOf(self.ts, "sabaoth/fix-auth") catch return;
            self.saw_not_lost.store(st != .lost, .release);
        }
        _ = self.count.fetchAdd(1, .acq_rel);
    }
};

fn unreadText(ts: *testkit.TestServer, arena: Allocator, id: []const u8) ![]const u8 {
    return ts.hub.query([]const u8, arena, id, struct {
        fn f(agent: []const u8, a: Allocator, st: *const State) anyerror![]const u8 {
            var out: std.ArrayList(u8) = .empty;
            for (try st.unread(a, agent)) |m| {
                try out.appendSlice(a, m.text);
                try out.append(a, '\n');
            }
            return out.items;
        }
    }.f);
}

test "commandsFor forwards a bound block's status once" {
    var ts: testkit.TestServer = undefined;
    try ts.start();
    defer ts.stop();
    try ts.world();
    try bind(&ts, "sabaoth/fix-auth", S, W, B);
    var board = Board.init(gpa);
    defer board.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const working: events.Event = .{ .status = .{ .session = S, .block = B, .status = .{ .state = .working } } };
    const first = try commands(&ts, arena, &board, working);
    try testing.expectEqual(@as(usize, 1), first.len);
    try testing.expectEqualStrings("sabaoth/fix-auth", first[0].program_status.agent);
    try testing.expectEqual(model.ProgramState.working, first[0].program_status.status.state);
    try testing.expectEqual(@as(usize, 0), (try commands(&ts, arena, &board, working)).len);

    const unbound: events.Event = .{ .status = .{ .session = S, .block = "block:unbound", .status = .{ .state = .idle } } };
    try testing.expectEqual(@as(usize, 0), (try commands(&ts, arena, &board, unbound)).len);
    try testing.expect((try board.get(arena, "block:unbound")) != null);
}

test "closed blocks, windows and sessions become gone" {
    var ts: testkit.TestServer = undefined;
    try ts.start();
    defer ts.stop();
    try ts.world();
    try bind(&ts, "sabaoth/fix-auth", S, W, B);
    try bind(&ts, "sabaoth", S, "window:arch", "block:arch");
    var board = Board.init(gpa);
    defer board.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    _ = try board.set(B, .{ .state = .working }, testkit.t0);
    const by_block = try commands(&ts, arena, &board, .{ .block_closed = .{ .session = S, .block = B } });
    try testing.expectEqual(@as(usize, 1), by_block.len);
    try testing.expectEqualStrings("sabaoth/fix-auth", by_block[0].gone.agent);
    try testing.expect((try board.get(arena, B)) == null);

    const by_window = try commands(&ts, arena, &board, .{ .window_closed = .{ .session = S, .window = W } });
    try testing.expectEqual(@as(usize, 1), by_window.len);
    try testing.expectEqualStrings("sabaoth/fix-auth", by_window[0].gone.agent);

    const by_session = try commands(&ts, arena, &board, .{ .session_destroyed = .{ .session = S } });
    try testing.expectEqual(@as(usize, 2), by_session.len);
    var seen_archon = false;
    var seen_familiar = false;
    for (by_session) |c| {
        if (std.mem.eql(u8, c.gone.agent, "sabaoth")) seen_archon = true;
        if (std.mem.eql(u8, c.gone.agent, "sabaoth/fix-auth")) seen_familiar = true;
    }
    try testing.expect(seen_archon and seen_familiar);
}

test "the fixture through a real child reaches the hub" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var ts: testkit.TestServer = undefined;
    try ts.start();
    defer ts.stop();
    try ts.world();
    try bind(&ts, "sabaoth/fix-auth", S, W, B);
    var board = Board.init(gpa);
    defer board.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fixture = try std.Io.Dir.cwd().readFileAlloc(io, "test/fixtures/rex/events.jsonl", arena, .limited(1 << 20));
    const path = try tmpFile(&tmp, arena, fixture);

    var starter: Starter = .{ .ts = &ts };
    var w = watcher.Watcher.init(gpa, &ts.hub, &board, ts.mlog.log(), .{ .events_argv = &.{ "cmd", "/c", "type", path }, .restart_min_ms = 60_000 }, starter.onStart());
    try w.start();
    var stopped = false;
    defer if (!stopped) w.stop();
    try waitState(&ts, "sabaoth/fix-auth", .lost, 5000);
    w.stop();
    stopped = true;

    try testing.expectEqual(@as(u32, 1), w.starts());
    try testing.expectEqual(@as(u32, 1), starter.count.load(.acquire));
    var opened_prompt = false;
    for (ts.appender.lines.items) |l| {
        if (std.mem.find(u8, l, "\"ask_opened\"") != null and std.mem.find(u8, l, "\"prompt\"") != null) opened_prompt = true;
    }
    try testing.expect(opened_prompt);
    try testing.expect(std.mem.find(u8, try unreadText(&ts, arena, "sabaoth"), "fix-auth's process ended unexpectedly.") != null);
}

test "a bad line never stops the watcher" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var ts: testkit.TestServer = undefined;
    try ts.start();
    defer ts.stop();
    try ts.world();
    try bind(&ts, "sabaoth/fix-auth", S, W, B);
    var board = Board.init(gpa);
    defer board.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const junk: [257]u8 = @splat('x');
    const bytes = try std.mem.concat(arena, u8, &.{ "garbage\n", &junk, "\n", try closedLine(arena, B), "\n" });
    const path = try tmpFile(&tmp, arena, bytes);

    var w = watcher.Watcher.init(gpa, &ts.hub, &board, ts.mlog.log(), .{ .events_argv = &.{ "cmd", "/c", "type", path }, .max_line = 256, .restart_min_ms = 60_000 }, null);
    try w.start();
    defer w.stop();
    try waitState(&ts, "sabaoth/fix-auth", .lost, 5000);
}

test "an events child that exits is restarted and resynced" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var ts: testkit.TestServer = undefined;
    try ts.start();
    defer ts.stop();
    try ts.world();
    try bind(&ts, "sabaoth/fix-auth", S, W, B);
    var board = Board.init(gpa);
    defer board.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const path = try tmpFile(&tmp, arena, try std.mem.concat(arena, u8, &.{ try statusLine(arena, B, "working"), "\n" }));

    var starter: Starter = .{ .ts = &ts };
    var w = watcher.Watcher.init(gpa, &ts.hub, &board, ts.mlog.log(), .{ .events_argv = &.{ "cmd", "/c", "type", path }, .restart_min_ms = 50, .restart_max_ms = 100 }, starter.onStart());
    try w.start();
    var waited: u32 = 0;
    while (w.starts() < 3 and waited < 4000) : (waited += 20) try io.sleep(.fromMilliseconds(20), .awake);
    try io.sleep(.fromMilliseconds(200), .awake);
    w.stop();
    try testing.expect(w.starts() >= 3);
    try testing.expectEqual(w.starts(), starter.count.load(.acquire));
    try testing.expect(w.forwarded() >= w.starts() - 1);
}

test "lines wait for the resync" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var ts: testkit.TestServer = undefined;
    try ts.start();
    defer ts.stop();
    try ts.world();
    try bind(&ts, "sabaoth/fix-auth", S, W, B);
    var board = Board.init(gpa);
    defer board.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const path = try tmpFile(&tmp, arena, try std.mem.concat(arena, u8, &.{ try closedLine(arena, B), "\n" }));

    var starter: Starter = .{ .ts = &ts, .sleep_ms = 300 };
    var w = watcher.Watcher.init(gpa, &ts.hub, &board, ts.mlog.log(), .{ .events_argv = &.{ "cmd", "/c", "type", path }, .restart_min_ms = 60_000 }, starter.onStart());
    try w.start();
    defer w.stop();
    try waitState(&ts, "sabaoth/fix-auth", .lost, 5000);
    try testing.expectEqual(@as(u32, 1), starter.count.load(.acquire));
    try testing.expect(starter.saw_not_lost.load(.acquire));
}

/// on_boot and on_start in order: on_start records whether on_boot had finished.
const BootProbe = struct {
    boots: std.atomic.Value(u32) = .init(0),
    starts: std.atomic.Value(u32) = .init(0),
    boot_first: std.atomic.Value(bool) = .init(false),

    fn onBoot(self: *BootProbe) watcher.OnStart {
        return .{ .ctx = self, .run = bootRun };
    }

    fn onStart(self: *BootProbe) watcher.OnStart {
        return .{ .ctx = self, .run = startRun };
    }

    fn bootRun(ctx: ?*anyopaque) void {
        const self: *BootProbe = @ptrCast(@alignCast(ctx.?));
        io.sleep(.fromMilliseconds(100), .awake) catch {};
        _ = self.boots.fetchAdd(1, .acq_rel);
    }

    fn startRun(ctx: ?*anyopaque) void {
        const self: *BootProbe = @ptrCast(@alignCast(ctx.?));
        if (self.starts.fetchAdd(1, .acq_rel) == 0) self.boot_first.store(self.boots.load(.acquire) == 1, .release);
    }
};

test "on_boot runs once, before the first on_start" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var ts: testkit.TestServer = undefined;
    try ts.start();
    defer ts.stop();
    var board = Board.init(gpa);
    defer board.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const path = try tmpFile(&tmp, arena, "{}\n");

    var probe: BootProbe = .{};
    var w = watcher.Watcher.init(gpa, &ts.hub, &board, ts.mlog.log(), .{ .events_argv = &.{ "cmd", "/c", "type", path }, .restart_min_ms = 50, .restart_max_ms = 100 }, probe.onStart());
    w.on_boot = probe.onBoot();
    try w.start();
    var waited: u32 = 0;
    while (probe.starts.load(.acquire) < 2 and waited < 5000) : (waited += 20) try io.sleep(.fromMilliseconds(20), .awake);
    w.stop();
    try testing.expect(probe.starts.load(.acquire) >= 2); // it restarted, and still booted once
    try testing.expectEqual(@as(u32, 1), probe.boots.load(.acquire));
    try testing.expect(probe.boot_first.load(.acquire));
}

test "restartDelayMs doubles to the cap" {
    try testing.expectEqual(@as(u32, 500), watcher.restartDelayMs(0, 500, 30_000));
    try testing.expectEqual(@as(u32, 1000), watcher.restartDelayMs(1, 500, 30_000));
    try testing.expectEqual(@as(u32, 16_000), watcher.restartDelayMs(5, 500, 30_000));
    try testing.expectEqual(@as(u32, 30_000), watcher.restartDelayMs(6, 500, 30_000));
    try testing.expectEqual(@as(u32, 30_000), watcher.restartDelayMs(40, 500, 30_000));
}

extern "kernel32" fn OpenProcess(access: win.DWORD, inherit: win.BOOL, pid: win.DWORD) callconv(.winapi) ?win.HANDLE;
extern "kernel32" fn WaitForSingleObject(handle: win.HANDLE, ms: win.DWORD) callconv(.winapi) win.DWORD;

test "stop kills the child" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var ts: testkit.TestServer = undefined;
    try ts.start();
    defer ts.stop();
    var board = Board.init(gpa);
    defer board.deinit();
    var w = watcher.Watcher.init(gpa, &ts.hub, &board, ts.mlog.log(), .{ .events_argv = &.{ "ping", "-n", "30", "127.0.0.1" }, .restart_min_ms = 60_000 }, null);
    try w.start();
    var waited: u32 = 0;
    while (w.childPid() == null and waited < 3000) : (waited += 20) try io.sleep(.fromMilliseconds(20), .awake);
    const pid = w.childPid() orelse return error.NoChild;
    const t0 = std.Io.Timestamp.now(io, .awake);
    w.stop();
    try testing.expect(t0.durationTo(std.Io.Timestamp.now(io, .awake)).toMilliseconds() < 1500);
    if (OpenProcess(0x00100000, .FALSE, pid)) |h| {
        defer win.CloseHandle(h);
        try testing.expectEqual(@as(win.DWORD, 0), WaitForSingleObject(h, 0));
    }
}
