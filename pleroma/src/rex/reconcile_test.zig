//! Tests for rex/reconcile.zig on a FakeRex: resync of live agents and the boot cleanup.

const std = @import("std");
const core = @import("../core/core.zig");
const model = @import("../core/model.zig");
const state_mod = @import("../core/state.zig");
const testkit = @import("../server/testkit.zig");
const board_mod = @import("board.zig");
const fake_mod = @import("fake.zig");
const reconcile = @import("reconcile.zig");
const sink_mod = @import("sink.zig");

const testing = std.testing;
const gpa = testing.allocator;
const Allocator = std.mem.Allocator;
const State = state_mod.State;
const Board = board_mod.Board;
const FakeRex = fake_mod.FakeRex;

const Tab = struct { session: []const u8, window: []const u8, block: []const u8 };

/// Opens a tab on the fake in session and binds the agent to it.
fn bindTab(ts: *testkit.TestServer, fake: *FakeRex, arena: Allocator, agent: []const u8, session: []const u8) !Tab {
    const tab = try fake.rex().openTab(arena, session, agent, "C:\\w", &.{"claude"});
    try ts.ok(.system, .{ .bind_rex = .{ .agent = agent, .session_id = session, .window_id = tab.window, .block_id = tab.block } });
    return .{ .session = session, .window = tab.window, .block = tab.block };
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

const no_stop = std.atomic.Value(bool).init(false);

/// reconcile.cleanup with the Rex sink's label rule, from a sink that is never started.
fn bootCleanup(ts: *testkit.TestServer, fake: *FakeRex, stop: *const std.atomic.Value(bool)) reconcile.Report {
    var board = Board.init(gpa);
    defer board.deinit();
    var sink = sink_mod.RexSink.init(gpa, &ts.hub, fake.rex(), &board, ts.mlog.log(), .{});
    defer sink.deinit();
    return reconcile.cleanup(gpa, &ts.hub, fake.rex(), sink.labels(), ts.mlog.log(), stop);
}

test "resync: a dead or missing process is gone" {
    var ts: testkit.TestServer = undefined;
    try ts.start();
    defer ts.stop();
    try ts.world();
    var fake = FakeRex.init(gpa);
    defer fake.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const s = try fake.rex().newSession(arena, "Sabaoth");
    const fix = try bindTab(&ts, &fake, arena, "sabaoth/fix-auth", s.session);
    const tests = try bindTab(&ts, &fake, arena, "sabaoth/tests", s.session);
    fake.setAlive(fix.block, false);
    try fake.rex().closeWindow(arena, tests.session, tests.window);

    var board = Board.init(gpa);
    defer board.deinit();
    const rep = reconcile.resync(gpa, &ts.hub, fake.rex(), &board, ts.mlog.log(), &no_stop, false);
    ts.hub.drain();
    try testing.expectEqual(@as(u32, 2), rep.gone);
    try testing.expectEqual(model.AgentState.lost, try stateOf(&ts, "sabaoth/fix-auth"));
    try testing.expectEqual(model.AgentState.lost, try stateOf(&ts, "sabaoth/tests"));
    try testing.expect(ts.mlog.contains("rex: resync: 2 gone, 0 resynced, 0 closed, 0 killed, 0 skipped"));
}

test "resync: a reviewing Horos whose process is gone keeps his review in the queue" {
    var ts: testkit.TestServer = undefined;
    try ts.start();
    defer ts.stop();
    try ts.world();
    // A review Familiar, done, with its packet written: Horos holds its review.
    try ts.ok(.{ .agent = "sabaoth" }, .{ .spawn = .{ .slug = "rev", .agent = .claude, .cwd = "C:\\work\\app-rev", .review = true, .base = "b0b0" } });
    try ts.ok(.system, .{ .program_status = .{ .agent = "sabaoth/rev", .status = .{ .state = .working } } });
    try ts.ok(.{ .agent = "sabaoth/rev" }, .{ .done = .{ .summary = "s1" } });
    try ts.ok(.system, .{ .packet_written = .{ .agent = "sabaoth/rev", .round = 1, .aeon_home = testkit.horos_home } });
    ts.hub.drain();
    try testing.expectEqual(model.AgentState.starting, try stateOf(&ts, "horos"));

    var fake = FakeRex.init(gpa);
    defer fake.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const s = try fake.rex().newSession(arena, "Sabaoth");
    const horos = try bindTab(&ts, &fake, arena, "horos", s.session);
    fake.setAlive(horos.block, false);

    var board = Board.init(gpa);
    defer board.deinit();
    const rep = reconcile.resync(gpa, &ts.hub, fake.rex(), &board, ts.mlog.log(), &no_stop, false);
    ts.hub.drain();
    try testing.expectEqual(@as(u32, 1), rep.gone);
    // Not relaunched (that would leave him starting): lost, and the review waits in the queue.
    try testing.expectEqual(model.AgentState.lost, try stateOf(&ts, "horos"));
    var arena2 = std.heap.ArenaAllocator.init(gpa);
    defer arena2.deinit();
    const Q = struct { queued: usize, reviewing_null: bool };
    const q = try ts.hub.query(Q, arena2.allocator(), {}, struct {
        fn f(_: void, ar: Allocator, st: *const State) anyerror!Q {
            return .{ .queued = (try st.reviewQueue(ar)).len, .reviewing_null = st.get("horos").?.aeon.?.reviewing == null };
        }
    }.f);
    try testing.expectEqual(@as(usize, 1), q.queued);
    try testing.expect(q.reviewing_null);
}

test "resync: a live process is resent after markAllUnforwarded" {
    var ts: testkit.TestServer = undefined;
    try ts.start();
    defer ts.stop();
    try ts.world();
    var fake = FakeRex.init(gpa);
    defer fake.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const s = try fake.rex().newSession(arena, "Sabaoth");
    const fix = try bindTab(&ts, &fake, arena, "sabaoth/fix-auth", s.session);

    var board = Board.init(gpa);
    defer board.deinit();
    _ = try board.set(fix.block, .{ .state = .idle }, testkit.t0);
    try testing.expect((try board.takeUnforwarded(arena, fix.block)) != null);
    board.markAllUnforwarded();
    fake.setStatus(fix.block, .{ .record = .{ .state = .idle } });

    const rep = reconcile.resync(gpa, &ts.hub, fake.rex(), &board, ts.mlog.log(), &no_stop, false);
    ts.hub.drain();
    try testing.expectEqual(@as(u32, 1), rep.resynced);
    try testing.expectEqual(@as(u32, 0), rep.gone);
    try testing.expectEqual(model.AgentState.waiting, try stateOf(&ts, "sabaoth/fix-auth"));
    // Forwarded now: a second resync sends nothing.
    const again = reconcile.resync(gpa, &ts.hub, fake.rex(), &board, ts.mlog.log(), &no_stop, false);
    try testing.expectEqual(@as(u32, 0), again.resynced);
}

test "resync leaves unbound, closed and lost agents alone" {
    var ts: testkit.TestServer = undefined;
    try ts.start();
    defer ts.stop();
    try ts.world();
    var fake = FakeRex.init(gpa);
    defer fake.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const s = try fake.rex().newSession(arena, "Sabaoth");
    // fix-auth is done with its tab still open; tests is bound, then lost; Sabaoth is unbound.
    _ = try bindTab(&ts, &fake, arena, "sabaoth/fix-auth", s.session);
    try ts.ok(.{ .agent = "sabaoth/fix-auth" }, .{ .done = .{ .summary = "ok" } });
    _ = try bindTab(&ts, &fake, arena, "sabaoth/tests", s.session);
    try ts.ok(.system, .{ .gone = .{ .agent = "sabaoth/tests" } });
    const sab_before = try stateOf(&ts, "sabaoth");

    var board = Board.init(gpa);
    defer board.deinit();
    const rep = reconcile.resync(gpa, &ts.hub, fake.rex(), &board, ts.mlog.log(), &no_stop, false);
    ts.hub.drain();
    try testing.expectEqual(reconcile.Report{}, rep);
    try testing.expectEqual(@as(usize, 0), fake.callCount("processAlive"));
    try testing.expectEqual(@as(usize, 0), fake.callCount("programStatus"));
    try testing.expectEqual(@as(usize, 0), fake.callCount("closeWindow"));
    try testing.expectEqual(model.AgentState.done, try stateOf(&ts, "sabaoth/fix-auth"));
    try testing.expectEqual(model.AgentState.lost, try stateOf(&ts, "sabaoth/tests"));
    try testing.expectEqual(sab_before, try stateOf(&ts, "sabaoth"));
}

test "cleanup closes finished agents' leftover tabs" {
    var ts: testkit.TestServer = undefined;
    try ts.start();
    defer ts.stop();
    try ts.world();
    var fake = FakeRex.init(gpa);
    defer fake.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const s = try fake.rex().newSession(arena, "Sabaoth");
    const fix = try bindTab(&ts, &fake, arena, "sabaoth/fix-auth", s.session);
    try ts.ok(.{ .agent = "sabaoth/fix-auth" }, .{ .done = .{ .summary = "ok" } });

    const rep = bootCleanup(&ts, &fake, &no_stop);
    try testing.expectEqual(@as(u32, 1), rep.closed);
    try testing.expect(fake.hasCall(try std.fmt.allocPrint(arena, "closeWindow {s} {s}", .{ fix.session, fix.window })));
    try testing.expect(ts.mlog.contains("rex: cleanup: 0 gone, 0 resynced, 1 closed, 0 killed, 0 skipped"));

    const again = bootCleanup(&ts, &fake, &no_stop);
    try testing.expectEqual(@as(u32, 0), again.closed);
    try testing.expectEqual(@as(usize, 1), fake.callCount("closeWindow"));
}

test "cleanup kills a retired Archon's sessions" {
    var ts: testkit.TestServer = undefined;
    try ts.start();
    defer ts.stop();
    try ts.world();
    var fake = FakeRex.init(gpa);
    defer fake.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const s1 = try fake.rex().newSession(arena, "Archon Sabaoth");
    const s2 = try fake.rex().newSession(arena, "Archon Sabaoth");
    // Sabaoth and fix-auth share session 1; tests sits in session 2, which Rex has already lost.
    _ = try bindTab(&ts, &fake, arena, "sabaoth", s1.session);
    _ = try bindTab(&ts, &fake, arena, "sabaoth/fix-auth", s1.session);
    _ = try bindTab(&ts, &fake, arena, "sabaoth/tests", s2.session);
    try ts.ok(.{ .agent = "sabaoth/fix-auth" }, .{ .done = .{ .summary = "ok" } });
    try ts.ok(.{ .agent = "sabaoth/tests" }, .{ .fail = .{ .reason = "no" } });
    try ts.ok(.user, .{ .retire = .{ .archon = "sabaoth" } });
    try testing.expectEqual(model.AgentState.retired, try stateOf(&ts, "sabaoth"));
    try fake.rex().killSession(arena, s2.session);

    const rep = bootCleanup(&ts, &fake, &no_stop);
    try testing.expectEqual(@as(u32, 1), rep.killed);
    try testing.expect(fake.hasCall("killSession session:1"));
    // The one killSession for session:2 is the test's own.
    try testing.expectEqual(@as(usize, 2), fake.callCount("killSession"));
    try testing.expectEqual(@as(usize, 2), fake.callCount("sessionInfo"));
}

test "cleanup keeps a retired Archon's session whose label the user changed" {
    var ts: testkit.TestServer = undefined;
    try ts.start();
    defer ts.stop();
    try ts.world();
    var fake = FakeRex.init(gpa);
    defer fake.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const s1 = try fake.rex().newSession(arena, "Archon Sabaoth");
    const s2 = try fake.rex().newSession(arena, "Archon Sabaoth");
    _ = try bindTab(&ts, &fake, arena, "sabaoth", s1.session);
    _ = try bindTab(&ts, &fake, arena, "sabaoth/tests", s2.session);
    fake.setLabel(s2.session, "my own work");
    try ts.ok(.{ .agent = "sabaoth/fix-auth" }, .{ .done = .{ .summary = "ok" } });
    try ts.ok(.{ .agent = "sabaoth/tests" }, .{ .fail = .{ .reason = "no" } });
    try ts.ok(.user, .{ .retire = .{ .archon = "sabaoth" } });

    const rep = bootCleanup(&ts, &fake, &no_stop);
    try testing.expectEqual(@as(u32, 1), rep.killed);
    try testing.expect(fake.hasCall("killSession session:1"));
    try testing.expectEqual(@as(usize, 1), fake.callCount("killSession"));
    try testing.expect(ts.mlog.contains("rex: kept session session:2 of sabaoth: its label changed"));
}

test "a Rex error skips the agent" {
    var ts: testkit.TestServer = undefined;
    try ts.start();
    defer ts.stop();
    try ts.world();
    var fake = FakeRex.init(gpa);
    defer fake.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const s = try fake.rex().newSession(arena, "Sabaoth");
    _ = try bindTab(&ts, &fake, arena, "sabaoth/fix-auth", s.session);
    fake.failNext("processAlive", error.RexFailed);

    var board = Board.init(gpa);
    defer board.deinit();
    const rep = reconcile.resync(gpa, &ts.hub, fake.rex(), &board, ts.mlog.log(), &no_stop, false);
    ts.hub.drain();
    try testing.expectEqual(@as(u32, 1), rep.skipped);
    try testing.expectEqual(@as(u32, 0), rep.gone);
    try testing.expectEqual(model.AgentState.working, try stateOf(&ts, "sabaoth/fix-auth"));
}

test "a set stop flag makes no Rex calls" {
    var ts: testkit.TestServer = undefined;
    try ts.start();
    defer ts.stop();
    try ts.world();
    var fake = FakeRex.init(gpa);
    defer fake.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const s = try fake.rex().newSession(arena, "Sabaoth");
    _ = try bindTab(&ts, &fake, arena, "sabaoth/fix-auth", s.session);
    _ = try bindTab(&ts, &fake, arena, "sabaoth/tests", s.session);
    try ts.ok(.{ .agent = "sabaoth/tests" }, .{ .fail = .{ .reason = "no" } });
    const before = fake.calls.items.len;

    var stop = std.atomic.Value(bool).init(true);
    var board = Board.init(gpa);
    defer board.deinit();
    try testing.expectEqual(reconcile.Report{}, reconcile.resync(gpa, &ts.hub, fake.rex(), &board, ts.mlog.log(), &stop, false));
    try testing.expectEqual(reconcile.Report{}, bootCleanup(&ts, &fake, &stop));
    try testing.expectEqual(before, fake.calls.items.len);
}

test "cleanup kills a sleeping Archon's sessions when no Familiar is live" {
    var ts: testkit.TestServer = undefined;
    try ts.start();
    defer ts.stop();
    try ts.world();
    var fake = FakeRex.init(gpa);
    defer fake.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const s1 = try fake.rex().newSession(arena, "Archon Sabaoth");
    const s2 = try fake.rex().newSession(arena, "Archon Sabaoth");
    _ = try bindTab(&ts, &fake, arena, "sabaoth", s1.session);
    _ = try bindTab(&ts, &fake, arena, "sabaoth/fix-auth", s1.session);
    _ = try bindTab(&ts, &fake, arena, "sabaoth/tests", s2.session);
    try ts.ok(.{ .agent = "sabaoth/fix-auth" }, .{ .done = .{ .summary = "ok" } });
    try ts.ok(.{ .agent = "sabaoth/tests" }, .{ .fail = .{ .reason = "no" } });
    try ts.ok(.user, .{ .sleep = .{ .archon = "sabaoth" } });
    try ts.ok(.{ .agent = "sabaoth" }, .{ .codex_add = .{ .kind = .checkpoint, .text = "checkpoint" } });
    try testing.expectEqual(model.AgentState.sleeping, try stateOf(&ts, "sabaoth"));

    const rep = bootCleanup(&ts, &fake, &no_stop);
    try testing.expectEqual(@as(u32, 2), rep.killed);
    try testing.expect(fake.hasCall("killSession session:1"));
    try testing.expect(fake.hasCall("killSession session:2"));
}

test "cleanup kills nothing for a sleeping Archon with a live Familiar" {
    var ts: testkit.TestServer = undefined;
    try ts.start();
    defer ts.stop();
    try ts.world();
    var fake = FakeRex.init(gpa);
    defer fake.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const s1 = try fake.rex().newSession(arena, "Archon Sabaoth");
    _ = try bindTab(&ts, &fake, arena, "sabaoth", s1.session);
    _ = try bindTab(&ts, &fake, arena, "sabaoth/fix-auth", s1.session);
    try ts.ok(.{ .agent = "sabaoth/tests" }, .{ .fail = .{ .reason = "no" } });
    try ts.ok(.user, .{ .sleep = .{ .archon = "sabaoth" } });
    try ts.ok(.{ .agent = "sabaoth" }, .{ .codex_add = .{ .kind = .checkpoint, .text = "checkpoint" } });
    // fix-auth is still live (pausing or working) whatever the Archon's state.
    const live = try ts.hub.query(u32, arena, {}, struct {
        fn f(_: void, _: Allocator, st: *const State) anyerror!u32 {
            return st.liveFamiliars("sabaoth");
        }
    }.f);
    try testing.expectEqual(@as(u32, 1), live);
    try testing.expectEqual(model.AgentState.sleeping, try stateOf(&ts, "sabaoth"));

    const rep = bootCleanup(&ts, &fake, &no_stop);
    try testing.expectEqual(@as(u32, 0), rep.killed);
    try testing.expectEqual(@as(usize, 0), fake.callCount("killSession"));
}

test "cleanup stops at the first Rex error" {
    var ts: testkit.TestServer = undefined;
    try ts.start();
    defer ts.stop();
    try ts.world();
    var fake = FakeRex.init(gpa);
    defer fake.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const s = try fake.rex().newSession(arena, "Sabaoth");
    _ = try bindTab(&ts, &fake, arena, "sabaoth/fix-auth", s.session);
    _ = try bindTab(&ts, &fake, arena, "sabaoth/tests", s.session);
    try ts.ok(.{ .agent = "sabaoth/fix-auth" }, .{ .done = .{ .summary = "ok" } });
    try ts.ok(.{ .agent = "sabaoth/tests" }, .{ .fail = .{ .reason = "no" } });
    fake.failNext("processAlive", error.RexFailed);
    const before = fake.calls.items.len;

    const rep = bootCleanup(&ts, &fake, &no_stop);
    try testing.expectEqual(@as(u32, 1), rep.skipped);
    try testing.expectEqual(@as(u32, 0), rep.closed);
    // One failed call, and nothing after it.
    try testing.expectEqual(before + 1, fake.calls.items.len);
    try testing.expect(ts.mlog.contains("the rest waits for the next boot"));
}

const Racer = struct {
    ts: *testkit.TestServer,
    cmd: core.Command,
    caller: @import("../core/routing.zig").Caller,

    fn fire(ctx: ?*anyopaque) void {
        const self: *Racer = @ptrCast(@alignCast(ctx.?));
        self.ts.ok(self.caller, self.cmd) catch @panic("racing command refused");
    }
};

test "cleanup closes nothing for an agent that came back since the snapshot" {
    var ts: testkit.TestServer = undefined;
    try ts.start();
    defer ts.stop();
    try ts.world();
    var fake = FakeRex.init(gpa);
    defer fake.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const s = try fake.rex().newSession(arena, "Sabaoth");
    _ = try bindTab(&ts, &fake, arena, "sabaoth/tests", s.session);
    try ts.ok(.user, .{ .pause = .{ .familiar = "sabaoth/tests" } });
    try ts.ok(.system, .{ .gone = .{ .agent = "sabaoth/tests" } });
    try testing.expectEqual(model.AgentState.paused, try stateOf(&ts, "sabaoth/tests"));
    // While cleanup asks whether the tab is alive, the user resumes the Familiar.
    var racer: Racer = .{ .ts = &ts, .cmd = .{ .@"resume" = .{ .familiar = "sabaoth/tests" } }, .caller = .user };
    fake.onNextCall("processAlive", &racer, Racer.fire);

    const rep = bootCleanup(&ts, &fake, &no_stop);
    try testing.expectEqual(@as(u32, 0), rep.closed);
    try testing.expectEqual(@as(usize, 0), fake.callCount("closeWindow"));
}

test "cleanup kills nothing for an Archon that woke since the snapshot" {
    var ts: testkit.TestServer = undefined;
    try ts.start();
    defer ts.stop();
    try ts.world();
    var fake = FakeRex.init(gpa);
    defer fake.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const s1 = try fake.rex().newSession(arena, "Archon Sabaoth");
    _ = try bindTab(&ts, &fake, arena, "sabaoth", s1.session);
    try ts.ok(.{ .agent = "sabaoth/fix-auth" }, .{ .done = .{ .summary = "ok" } });
    try ts.ok(.{ .agent = "sabaoth/tests" }, .{ .fail = .{ .reason = "no" } });
    try ts.ok(.user, .{ .sleep = .{ .archon = "sabaoth" } });
    try ts.ok(.{ .agent = "sabaoth" }, .{ .codex_add = .{ .kind = .checkpoint, .text = "checkpoint" } });
    try testing.expectEqual(model.AgentState.sleeping, try stateOf(&ts, "sabaoth"));
    var racer: Racer = .{ .ts = &ts, .cmd = .{ .wake = .{ .archon = "sabaoth" } }, .caller = .user };
    fake.onNextCall("sessionInfo", &racer, Racer.fire);

    const rep = bootCleanup(&ts, &fake, &no_stop);
    try testing.expectEqual(@as(u32, 0), rep.killed);
    try testing.expectEqual(@as(usize, 0), fake.callCount("killSession"));
}

test "an in_review Familiar expects a process" {
    try std.testing.expect(reconcile.expectsProcess(.familiar, .in_review));
    try std.testing.expect(!reconcile.expectsProcess(.archon, .in_review));
}

test "an Aeon expects a process while starting, working or idle" {
    for (std.enums.values(model.AgentState)) |s| {
        const want = s == .starting or s == .working or s == .idle;
        try std.testing.expectEqual(want, reconcile.expectsProcess(.aeon, s));
    }
}

test "cleanup closes a sleeping Aeon's leftover tab and nothing else in the Pleroma session" {
    var ts: testkit.TestServer = undefined;
    try ts.start();
    defer ts.stop();
    try ts.horos();
    var fake = FakeRex.init(gpa);
    defer fake.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const s = try fake.rex().newSession(arena, "Pleroma");
    const horos = try bindTab(&ts, &fake, arena, "horos", s.session);
    const ui = try fake.rex().openTab(arena, s.session, "Pleroma · UI", "C:\\w", &.{"ui"});
    // No Rex sink here, so his tab is still open and bound, as after a crash.
    try ts.ok(.user, .{ .sleep_aeon = .{ .aeon = "horos" } });
    try testing.expectEqual(model.AgentState.sleeping, try stateOf(&ts, "horos"));

    const rep = bootCleanup(&ts, &fake, &no_stop);
    try testing.expectEqual(@as(u32, 1), rep.closed);
    try testing.expectEqual(@as(u32, 0), rep.killed);
    try testing.expect(fake.hasCall(try std.fmt.allocPrint(arena, "closeWindow {s} {s}", .{ horos.session, horos.window })));
    try testing.expectEqual(@as(usize, 1), fake.callCount("closeWindow"));
    try testing.expectEqual(@as(usize, 0), fake.callCount("killSession"));
    const windows = try fake.rex().listWindows(arena, s.session);
    try testing.expectEqual(@as(usize, 1), windows.len);
    try testing.expectEqualStrings(ui.window, windows[0].id);
}

/// Horos's review and queue, as the hub knows them.
const ReviewView = struct { reviewing: ?[]const u8, queued: usize, horos: model.AgentState };

fn reviewView(ts: *testkit.TestServer, arena: Allocator) !ReviewView {
    return ts.hub.query(ReviewView, arena, {}, struct {
        fn f(_: void, ar: Allocator, st: *const State) anyerror!ReviewView {
            const h = st.get("horos").?;
            const r: ?[]const u8 = if (h.aeon.?.reviewing) |id| try ar.dupe(u8, id) else null;
            return .{ .reviewing = r, .queued = (try st.reviewQueue(ar)).len, .horos = h.state };
        }
    }.f);
}

test "resync: the boot pass leaves the next review for up's wake, a reconnect pass gives it to the live Horos" {
    for ([_]bool{ false, true }) |reconnect| {
        var ts: testkit.TestServer = undefined;
        try ts.start();
        defer ts.stop();
        try ts.world();
        // rev-a under Horos's review, rev-b queued behind it.
        const ids = [_][]const u8{ "sabaoth/rev-a", "sabaoth/rev-b" };
        const slugs = [_][]const u8{ "rev-a", "rev-b" };
        const cwds = [_][]const u8{ "C:\\work\\q-a", "C:\\work\\q-b" };
        for (ids, slugs, cwds) |id, slug, cwd| {
            try ts.ok(.{ .agent = "sabaoth" }, .{ .spawn = .{ .slug = slug, .agent = .claude, .cwd = cwd, .review = true, .base = "b0b0" } });
            try ts.ok(.system, .{ .program_status = .{ .agent = id, .status = .{ .state = .working } } });
            try ts.ok(.{ .agent = id }, .{ .done = .{ .summary = "s1" } });
        }
        try ts.ok(.system, .{ .packet_written = .{ .agent = ids[0], .round = 1, .aeon_home = testkit.horos_home } });
        try ts.ok(.system, .{ .packet_written = .{ .agent = ids[1], .round = 1, .aeon_home = testkit.horos_home } });

        var fake = FakeRex.init(gpa);
        defer fake.deinit();
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const s = try fake.rex().newSession(arena, "Sabaoth");
        const a = try bindTab(&ts, &fake, arena, ids[0], s.session);
        _ = try bindTab(&ts, &fake, arena, "horos", s.session);
        try ts.ok(.system, .{ .program_status = .{ .agent = "horos", .status = .{ .state = .working } } });
        const before = try reviewView(&ts, arena);
        try testing.expectEqualStrings(ids[0], before.reviewing.?);
        try testing.expectEqual(@as(usize, 1), before.queued);
        // rev-a's process is gone; Horos's is alive.
        fake.setAlive(a.block, false);

        var board = Board.init(gpa);
        defer board.deinit();
        _ = reconcile.resync(gpa, &ts.hub, fake.rex(), &board, ts.mlog.log(), &no_stop, reconnect);
        ts.hub.drain();
        try testing.expectEqual(model.AgentState.lost, try stateOf(&ts, ids[0]));
        const after = try reviewView(&ts, arena);
        if (reconnect) {
            // The same pass gives rev-b to Horos: he is relaunched for it.
            try testing.expectEqualStrings(ids[1], after.reviewing.?);
            try testing.expectEqual(@as(usize, 0), after.queued);
            try testing.expectEqual(model.AgentState.starting, after.horos);
        } else {
            // The boot pass launches nothing: rev-b waits for up's wake.
            try testing.expect(after.reviewing == null);
            try testing.expectEqual(@as(usize, 1), after.queued);
            try testing.expectEqual(model.AgentState.working, after.horos);
        }
    }
}
