//! Tests for rex/sink.zig over FakeRex and a TestServer hub. The poller's
//! intervals are huge, so pollOnce drives it; time comes from the ManualClock.

const std = @import("std");
const core = @import("../core/core.zig");
const model = @import("../core/model.zig");

// The role icons (Nerd Fonts 3.4.0): md-crown, md-owl, md-star_four_points.
const crown_icon = "\u{F01A5}";
const owl_icon = "\u{F03D2}";
const star_icon = "\u{F0AE2}";
const state_mod = @import("../core/state.zig");
const testkit = @import("../server/testkit.zig");
const rx = @import("rex.zig");
const FakeRex = @import("fake.zig").FakeRex;
const board_mod = @import("board.zig");
const sink_mod = @import("sink.zig");

const testing = std.testing;
const gpa = testing.allocator;
const io = testing.io;
const Allocator = std.mem.Allocator;
const State = state_mod.State;
const t0 = testkit.t0;

const Rig = struct {
    fake: FakeRex,
    board: board_mod.Board,
    ts: testkit.TestServer,
    sink: sink_mod.RexSink,
    arena_state: std.heap.ArenaAllocator,
    stopped: bool = false,
    /// The tab label the user is at (P6's front rule), or null when the user isn't at Rex.
    front_label: ?[]const u8 = null,

    fn init(self: *Rig) !void {
        self.fake = FakeRex.init(gpa);
        self.board = board_mod.Board.init(gpa);
        self.arena_state = std.heap.ArenaAllocator.init(gpa);
        self.front_label = null;
        self.sink = sink_mod.RexSink.init(gpa, &self.ts.hub, self.fake.rex(), &self.board, self.ts.mlog.log(), .{ .poll_ms = 1_000_000, .retry_ms = 1_000_000, .front = .{ .ctx = self, .labelFn = frontLabel } });
        try self.ts.startWith(&.{self.sink.sink()});
        try self.sink.start();
    }

    fn deinit(self: *Rig) void {
        if (!self.stopped) self.sink.stop();
        self.ts.stop();
        self.sink.deinit();
        self.board.deinit();
        self.fake.deinit();
        self.arena_state.deinit();
    }

    fn a(self: *Rig) Allocator {
        return self.arena_state.allocator();
    }

    fn frontLabel(ctx: ?*anyopaque, _: Allocator) ?[]const u8 {
        const self: *Rig = @ptrCast(@alignCast(ctx.?));
        return self.front_label;
    }

    /// Submits, then lets the hub's worker and the sink's worker finish.
    fn ok(self: *Rig, caller: @import("../core/routing.zig").Caller, cmd: core.Command) !void {
        try self.ts.ok(caller, cmd);
        self.sink.drain();
    }

    fn run(self: *Rig, effect: core.Effect) void {
        const s = self.sink.sink();
        s.run(s.ctx, &self.ts.hub, effect);
        self.sink.drain();
    }

    fn poll(self: *Rig, retry: bool) void {
        self.sink.pollOnce(retry);
        self.sink.drain();
    }

    fn at(self: *Rig, ms_after_t0: i64) void {
        self.ts.clock.now.store(t0 + ms_after_t0, .release);
    }

    fn open(self: *Rig, agent: []const u8) !rx.Tab {
        const tab = try self.sink.openAgentTab(self.a(), agent, "C:\\w", &.{"cmd"});
        self.sink.drain();
        self.ts.hub.drain();
        return tab;
    }

    fn agentState(self: *Rig, id: []const u8) !model.AgentState {
        return self.ts.hub.query(model.AgentState, self.a(), id, struct {
            fn f(agent: []const u8, _: Allocator, st: *const State) anyerror!model.AgentState {
                return st.get(agent).?.state;
            }
        }.f);
    }

    fn rexBlock(self: *Rig, id: []const u8) !?[]const u8 {
        return self.ts.hub.query(?[]const u8, self.a(), id, struct {
            fn f(agent: []const u8, ar: Allocator, st: *const State) anyerror!?[]const u8 {
                const b = st.get(agent).?.rex_block orelse return null;
                return try ar.dupe(u8, b);
            }
        }.f);
    }

    fn status(self: *Rig, block: []const u8, state: model.ProgramState) void {
        self.fake.setStatus(block, .{ .record = .{ .state = state } });
    }
};

fn title(arena: Allocator, role: model.Role, name: []const u8, kind: model.AgentKind, s: model.AgentState) ![]const u8 {
    return model.title(arena, role, name, kind, s);
}

test "create_session makes one session per Archon" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.ts.world();
    r.sink.drain();
    try testing.expectEqual(@as(usize, 1), r.fake.callCount("newSession"));
    try testing.expect(r.fake.hasCall("newSession Archon Sabaoth"));
    try testing.expectEqualStrings("session:1", (try r.sink.sessionOf(r.a(), "sabaoth")).?);
    r.run(.{ .create_session = .{ .archon = "sabaoth" } });
    try testing.expectEqual(@as(usize, 1), r.fake.callCount("newSession"));
}

test "a dead session is replaced, not trusted" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.ts.world();
    r.sink.drain();
    try r.fake.rex().killSession(r.a(), "session:1");
    r.run(.{ .create_session = .{ .archon = "sabaoth" } });
    try testing.expectEqualStrings("session:2", (try r.sink.sessionOf(r.a(), "sabaoth")).?);

    // openTab finding the session gone: forget it, make a new one, try once more.
    r.fake.failNext("openTab", error.NotFound);
    const tab = try r.open("sabaoth/fix-auth");
    try testing.expectEqualStrings("session:3", (try r.sink.sessionOf(r.a(), "sabaoth")).?);
    try testing.expect(r.fake.hasCall("openTab session:3"));
    try testing.expectEqualStrings(tab.block, (try r.rexBlock("sabaoth/fix-auth")).?);

    // A sink that knows only bindings tries each: the Archon's names a dead session, fix-auth's a live one.
    try r.ts.ok(.system, .{ .bind_rex = .{ .agent = "sabaoth", .session_id = "session:9", .window_id = "window:9", .block_id = "block:9" } });
    var other = sink_mod.RexSink.init(gpa, &r.ts.hub, r.fake.rex(), &r.board, r.ts.mlog.log(), .{ .poll_ms = 1_000_000, .retry_ms = 1_000_000 });
    defer other.deinit();
    try other.start();
    defer other.stop();
    _ = try other.openAgentTab(r.a(), "sabaoth/tests", "C:\\w", &.{"cmd"});
    try testing.expectEqual(@as(usize, 3), r.fake.callCount("newSession"));
    try testing.expectEqual(@as(usize, 2), r.fake.callCount("openTab session:3"));
}

test "a binding that names a dead session isn't trusted" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.ts.world();
    r.sink.drain();
    try r.ts.ok(.system, .{ .bind_rex = .{ .agent = "sabaoth", .session_id = "session:9", .window_id = "window:9", .block_id = "block:9" } });
    // A second sink never saw the create_session, so it has only the binding to go on.
    var other = sink_mod.RexSink.init(gpa, &r.ts.hub, r.fake.rex(), &r.board, r.ts.mlog.log(), .{ .poll_ms = 1_000_000, .retry_ms = 1_000_000 });
    defer other.deinit();
    try other.start();
    defer other.stop();
    _ = try other.openAgentTab(r.a(), "sabaoth/fix-auth", "C:\\w", &.{"cmd"});
    try testing.expectEqual(@as(usize, 2), r.fake.callCount("newSession Archon Sabaoth"));
    try testing.expect(r.fake.hasCall("openTab session:2"));
}

test "openAgentTab labels, binds, closes the initial tab once, and forwards a held status" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.ts.world();
    r.sink.drain();
    _ = try r.board.set("block:1", .{ .state = .idle }, t0);
    const tab = try r.open("sabaoth/fix-auth");
    try testing.expectEqualStrings("block:1", tab.block);
    const want = try std.fmt.allocPrint(r.a(), "openTab session:1 {s}", .{try title(r.a(), .familiar, "fix-auth", .claude, .working)});
    try testing.expect(r.fake.hasCall(want));
    try testing.expectEqualStrings("block:1", (try r.rexBlock("sabaoth/fix-auth")).?);
    try testing.expectEqual(model.AgentState.waiting, try r.agentState("sabaoth/fix-auth"));
    try testing.expectEqual(@as(usize, 1), r.fake.callCount("closeWindow session:1 window:1.0"));
    _ = try r.open("sabaoth/tests");
    try testing.expectEqual(@as(usize, 1), r.fake.callCount("closeWindow session:1 window:1.0"));
}

test "set_title renames bound tabs only" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.ts.world();
    // world() drains only the hub: fix-auth's 'working' title must run before his tab binds.
    r.sink.drain();
    _ = try r.open("sabaoth/fix-auth");
    try r.ok(.system, .{ .program_status = .{ .agent = "sabaoth/fix-auth", .status = .{ .state = .idle } } });
    const want = try std.fmt.allocPrint(r.a(), "rename session:1 window:1 {s}", .{try title(r.a(), .familiar, "fix-auth", .claude, .waiting)});
    try testing.expect(r.fake.hasCall(want));
    try r.ok(.system, .{ .program_status = .{ .agent = "sabaoth/tests", .status = .{ .state = .working } } });
    try testing.expectEqual(@as(usize, 1), r.fake.callCount("rename"));
}

test "set_title preserves custom harness glyph" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.ts.world();
    r.sink.drain();
    try r.ok(.{ .agent = "sabaoth" }, .{ .spawn = .{ .slug = "custom-agy", .agent = .custom, .harness = "agy" } });
    const tab = try r.open("sabaoth/custom-agy");
    try r.ok(.system, .{ .program_status = .{ .agent = "sabaoth/custom-agy", .status = .{ .state = .working } } });
    try r.ok(.system, .{ .program_status = .{ .agent = "sabaoth/custom-agy", .status = .{ .state = .idle } } });
    const want = try std.fmt.allocPrint(r.a(), "rename session:1 {s} {s}", .{
        tab.window,
        try model.titleWithGlyph(r.a(), .familiar, "custom-agy", .custom, "✦", .waiting),
    });
    try testing.expect(r.fake.hasCall(want));
}

test "close_tab waits for idle or the deadline" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.ts.world();
    _ = try r.open("sabaoth/fix-auth");
    _ = try r.board.set("block:1", .{ .state = .working }, t0);
    const before = r.fake.callCount("closeWindow session:1 window:1");
    try r.ok(.{ .agent = "sabaoth/fix-auth" }, .{ .done = .{ .summary = "migrated" } });
    r.poll(false);
    try testing.expectEqual(before, r.fake.callCount("closeWindow session:1 window:1"));
    _ = try r.board.set("block:1", .{ .state = .idle }, t0);
    r.poll(false);
    try testing.expectEqual(before + 1, r.fake.callCount("closeWindow session:1 window:1"));

    // The deadline: tests stays working, and 30 s later its tab closes anyway.
    _ = try r.open("sabaoth/tests");
    try r.ok(.system, .{ .program_status = .{ .agent = "sabaoth/tests", .status = .{ .state = .working } } });
    _ = try r.board.set("block:2", .{ .state = .working }, t0);
    try r.ok(.{ .agent = "sabaoth/tests" }, .{ .done = .{ .summary = "tests pass" } });
    r.poll(false);
    try testing.expect(!r.fake.hasCall("closeWindow session:1 window:2"));
    r.at(30_001);
    r.poll(false);
    try testing.expect(r.fake.hasCall("closeWindow session:1 window:2"));
}

test "a Familiar switched before its tab binds has the tab closed once it binds" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.ts.world();
    r.sink.drain();
    // Another tab first, so the session's initial window is already closed.
    _ = try r.open("sabaoth/fix-auth");
    const id = "sabaoth/paid";
    try r.ok(.{ .agent = "sabaoth" }, .{ .spawn = .{ .slug = "paid", .agent = .claude, .billing = .api } });
    try r.ok(.system, .{ .program_status = .{ .agent = id, .status = .{ .state = .working } } });
    // The runner's first turn report switches it while its tab is still opening.
    try r.ok(.system, .{ .switch_billing = .{ .agent = id, .reason = .budget, .detail = "the API budget for November is used up ($100.40 of $100)" } });
    const closes = r.fake.callCount("closeWindow");
    const tab = try r.open(id);
    r.sink.drain();
    const want = try std.fmt.allocPrint(r.a(), "closeWindow {s} {s}", .{ (try r.sink.sessionOf(r.a(), "sabaoth")).?, tab.window });
    try testing.expect(r.fake.hasCall(want));
    try testing.expectEqual(closes + 1, r.fake.callCount("closeWindow"));
}

test "close_session kills only a known session" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.ts.world();
    r.sink.drain();
    r.run(.{ .close_session = .{ .archon = "sabaoth", .wait_idle_ms = 0 } });
    try testing.expect(!r.fake.hasCall("killSession")); // Sabaoth is working
    r.run(.{ .close_session = .{ .archon = "iao", .wait_idle_ms = 0 } });
    try testing.expect(!r.fake.hasCall("killSession")); // no such Archon, no session
    try r.ok(.{ .agent = "sabaoth/fix-auth" }, .{ .done = .{ .summary = "x" } });
    try r.ok(.{ .agent = "sabaoth/tests" }, .{ .fail = .{ .reason = "y" } });
    try r.ok(.user, .{ .retire = .{ .archon = "sabaoth" } });
    r.poll(false);
    try testing.expect(r.fake.hasCall("killSession session:1"));
}

test "create_session cancels a pending close_session" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.ts.world();
    _ = try r.open("sabaoth");
    _ = try r.board.set("block:1", .{ .state = .working }, t0);
    r.run(.{ .close_session = .{ .archon = "sabaoth", .wait_idle_ms = 30_000 } });
    try testing.expectEqual(@as(usize, 1), r.sink.pending().closes);
    r.run(.{ .create_session = .{ .archon = "sabaoth" } });
    try testing.expectEqual(@as(usize, 0), r.sink.pending().closes);
    r.at(31_000);
    r.poll(false);
    try testing.expect(!r.fake.hasCall("killSession"));
}

test "typed lines wait for a quiet pane, in order" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.ts.world();
    _ = try r.open("sabaoth");
    r.status("block:1", .blocked);
    r.run(.{ .type_line = .{ .agent = "sabaoth", .text = "postgres" } });
    r.run(.{ .type_line = .{ .agent = "sabaoth", .text = "now" } });
    try testing.expect(!r.fake.hasCall("typeLine"));
    r.status("block:1", .working);
    r.poll(true);
    try testing.expect(!r.fake.hasCall("typeLine"));
    r.status("block:1", .idle);
    // One line per attempt: the pane may report working before the next.
    r.poll(true);
    try testing.expect(r.fake.hasCall("typeLine session:1 block:1 postgres"));
    try testing.expect(!r.fake.hasCall("typeLine session:1 block:1 now"));
    r.poll(true);
    const first = r.fake.callIndex("typeLine session:1 block:1 postgres") orelse return error.NotTyped;
    const second = r.fake.callIndex("typeLine session:1 block:1 now") orelse return error.NotTyped;
    try testing.expect(first < second);

    r.fake.setStatus("block:1", .unknown);
    r.run(.{ .type_line = .{ .agent = "sabaoth", .text = "later" } });
    r.fake.failNext("programStatus", error.RexFailed);
    r.poll(true);
    try testing.expect(!r.fake.hasCall("typeLine session:1 block:1 later"));
    r.at(10 * 60_000 + 1);
    r.poll(true);
    try testing.expect(!r.fake.hasCall("typeLine session:1 block:1 later"));
    try testing.expectEqual(@as(usize, 0), r.sink.pending().lines);
    try testing.expect(r.ts.mlog.contains("dropped a typed line for sabaoth"));

    _ = try r.open("sabaoth/fix-auth");
    try r.ok(.{ .agent = "sabaoth/fix-auth" }, .{ .done = .{ .summary = "x" } });
    r.status("block:2", .idle);
    r.run(.{ .type_line = .{ .agent = "sabaoth/fix-auth", .text = "too late" } });
    try testing.expectEqual(@as(usize, 0), r.sink.pending().lines);
    try testing.expect(!r.fake.hasCall("typeLine session:1 block:2"));
}

test "the quiet-pane rule asks Rex, not the board" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.ts.world();
    _ = try r.open("sabaoth");
    _ = try r.board.set("block:1", .{ .state = .idle }, t0);
    r.status("block:1", .blocked);
    r.run(.{ .type_line = .{ .agent = "sabaoth", .text = "yes" } });
    try testing.expect(!r.fake.hasCall("typeLine"));
}

test "no record isn't quiet while the board says working" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.ts.world();
    _ = try r.open("sabaoth");
    _ = try r.board.set("block:1", .{ .state = .working }, t0);
    r.run(.{ .type_line = .{ .agent = "sabaoth", .text = "one" } });
    try testing.expect(!r.fake.hasCall("typeLine"));
    _ = try r.board.set("block:1", .{ .state = .idle }, t0);
    r.poll(true);
    try testing.expect(r.fake.hasCall("typeLine session:1 block:1 one"));

    _ = try r.open("sabaoth/tests"); // still starting
    r.run(.{ .type_line = .{ .agent = "sabaoth/tests", .text = "two" } });
    r.poll(true);
    try testing.expect(!r.fake.hasCall("typeLine session:1 block:2"));
}

test "nudges skip asking Archons, busy panes, fresh idles and the tab the user is at" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.ts.world();
    _ = try r.open("sabaoth");
    try r.ok(.{ .agent = "sabaoth" }, .{ .ask = .{ .text = "Clerk or Auth.js?" } });
    try r.ok(.{ .agent = "sabaoth/fix-auth" }, .{ .send = .{ .to = "archon", .text = "schema migrated" } });
    r.status("block:1", .idle);
    _ = try r.board.set("block:1", .{ .state = .idle }, t0);
    r.at(60_000);
    r.poll(true);
    try testing.expect(!r.fake.hasCall("typeLine")); // asking
    try r.ok(.{ .agent = "sabaoth" }, .{ .set_state = .{ .state = .working } });

    r.status("block:1", .working);
    r.poll(true);
    try testing.expect(!r.fake.hasCall("typeLine")); // busy

    // The pane went working, then idle again at 60 s: the 10 s gate restarts there.
    r.status("block:1", .idle);
    _ = try r.board.set("block:1", .{ .state = .working }, t0 + 59_000);
    _ = try r.board.set("block:1", .{ .state = .idle }, t0 + 60_000);
    r.at(65_000);
    r.poll(true);
    try testing.expect(!r.fake.hasCall("typeLine")); // idle for only 5 s

    r.at(70_000);
    // The app attaches to every session (P5 facts), so being shown in it means nothing now.
    r.fake.setApps(&.{.{ .id = "client:b", .label = "B", .sessions = &.{"session:1"} }});
    r.fake.setActive("session:1", "window:1");
    r.front_label = crown_icon ++ " Sabaoth · waiting";
    r.poll(true);
    try testing.expect(!r.fake.hasCall("typeLine")); // the user is at its tab, and using it

    r.front_label = owl_icon ++ " fix-auth · working";
    r.poll(true);
    try testing.expect(r.fake.hasCall("typeLine session:1 block:1 📬 1 new message from fix-auth. Call pleroma_inbox."));

    // A Familiar has no idle gate: nudged at once.
    _ = try r.open("sabaoth/fix-auth");
    r.status("block:2", .idle);
    try r.ok(.{ .agent = "sabaoth" }, .{ .send = .{ .to = "fix-auth", .text = "keep the session" } });
    try testing.expect(r.fake.hasCall("typeLine session:1 block:2 📬 1 new message from Sabaoth."));
}

test "closing and closed agents are never nudged" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.ts.world();
    _ = try r.open("sabaoth/fix-auth");
    _ = try r.open("sabaoth/tests");
    r.status("block:1", .working);
    r.status("block:2", .idle);
    try r.ok(.user, .{ .pause = .{ .familiar = "fix-auth" } }); // pausing, with pleroma's pause mail
    // It reads the pause mail mid-turn; then its Archon's mail arrives.
    try r.ok(.{ .agent = "sabaoth/fix-auth" }, .{ .mark_read = .{ .through = r.ts.hub.seq() } });
    try r.ok(.{ .agent = "sabaoth" }, .{ .send = .{ .to = "fix-auth", .text = "keep the session" } });
    r.status("block:1", .idle);
    try r.ok(.system, .{ .gone = .{ .agent = "sabaoth/tests" } }); // tests: starting, so lost
    r.poll(true);
    try testing.expect(!r.fake.hasCall("typeLine"));
    try testing.expect(r.ts.mlog.contains("rex: held a nudge for sabaoth/fix-auth: it is pausing"));
}

test "a Familiar told to pause gets the pause notice typed once" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.ts.world();
    _ = try r.open("sabaoth/fix-auth");
    try r.ok(.{ .agent = "sabaoth/fix-auth" }, .{ .mark_read = .{ .through = r.ts.hub.seq() } });
    r.status("block:1", .idle);
    try r.ok(.{ .agent = "sabaoth" }, .{ .pause = .{ .familiar = "fix-auth" } });
    try testing.expectEqual(model.AgentState.pausing, try r.agentState("sabaoth/fix-auth"));
    try testing.expectEqual(@as(usize, 1), r.fake.callCount("typeLine session:1 block:1 📬 1 new message from Pleroma. Call pleroma_inbox."));
    r.at(30_000);
    r.poll(true);
    try testing.expectEqual(@as(usize, 1), r.fake.callCount("typeLine"));
}

test "a Familiar paused while starting gets no notice until its pane has reported" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.ts.world();
    _ = try r.open("sabaoth/tests"); // agy, still starting: no status record and no board entry
    try r.ok(.user, .{ .sleep = .{} }); // the emergency stop pauses every starting Familiar
    try testing.expectEqual(model.AgentState.pausing, try r.agentState("sabaoth/tests"));
    for ([_]i64{ 5_000, 15_000, 31_000 }) |ms| {
        r.at(ms);
        r.poll(true);
    }
    try testing.expect(!r.fake.hasCall("typeLine"));
    try testing.expect(r.ts.mlog.contains("rex: held a nudge for sabaoth/tests: no record and no board entry while it is pausing"));
    // Once the pane has reported, its record may go again (a tool run) and it is quiet.
    _ = try r.board.set("block:1", .{ .state = .idle }, t0 + 32_000);
    r.at(32_000);
    r.poll(true);
    try testing.expectEqual(@as(usize, 1), r.fake.callCount("typeLine session:1 block:1 📬 1 new message from Pleroma. Call pleroma_inbox."));
}

test "a nudge with nothing unread is dropped" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.ts.world();
    _ = try r.open("sabaoth/fix-auth");
    r.status("block:1", .blocked);
    try r.ok(.{ .agent = "sabaoth" }, .{ .send = .{ .to = "fix-auth", .text = "hi" } });
    try testing.expectEqual(@as(usize, 1), r.sink.pending().nudges);
    const last = r.ts.hub.seq();
    try r.ok(.{ .agent = "sabaoth/fix-auth" }, .{ .mark_read = .{ .through = last } });
    r.status("block:1", .idle);
    r.poll(true);
    try testing.expectEqual(@as(usize, 0), r.sink.pending().nudges);
    try testing.expect(!r.fake.hasCall("typeLine"));
}

test "a typed nudge counts as the hook's announcement, a failed one doesn't" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.ts.world();
    _ = try r.open("sabaoth/fix-auth");
    r.status("block:1", .idle);
    try r.ok(.{ .agent = "sabaoth" }, .{ .send = .{ .to = "fix-auth", .text = "one" } });
    try testing.expect(r.fake.hasCall("typeLine session:1 block:1"));
    try testing.expectEqualStrings("", try r.ts.hub.hook(r.a(), "sabaoth/fix-auth", .claude, .post_tool, .null));

    r.fake.failNext("typeLine", error.RexFailed);
    try r.ok(.{ .agent = "sabaoth" }, .{ .send = .{ .to = "fix-auth", .text = "two" } });
    try testing.expect(std.mem.find(u8, try r.ts.hub.hook(r.a(), "sabaoth/fix-auth", .claude, .post_tool, .null), "📬") != null);
}

test "a failing Rex call is logged and the worker goes on" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.ts.world();
    _ = try r.open("sabaoth/fix-auth");
    r.fake.failNext("rename", error.RexFailed);
    try r.ok(.system, .{ .program_status = .{ .agent = "sabaoth/fix-auth", .status = .{ .state = .idle } } });
    try testing.expect(r.ts.mlog.contains("rex rename"));
    try r.ok(.system, .{ .program_status = .{ .agent = "sabaoth/fix-auth", .status = .{ .state = .working } } });
    try testing.expect(r.fake.hasCall("rename session:1 window:1"));
}

test "stop returns promptly with work pending" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.ts.world();
    _ = try r.open("sabaoth/fix-auth");
    _ = try r.board.set("block:1", .{ .state = .working }, t0);
    r.status("block:1", .working);
    try r.ok(.{ .agent = "sabaoth/fix-auth" }, .{ .done = .{ .summary = "x" } });
    try r.ok(.{ .agent = "sabaoth/fix-auth" }, .{ .send = .{ .to = "archon", .text = "bye" } });
    try testing.expect(r.sink.pending().closes >= 1);
    const start = std.Io.Timestamp.now(io, .awake);
    r.sink.stop();
    r.stopped = true;
    try testing.expect(start.durationTo(std.Io.Timestamp.now(io, .awake)).toMilliseconds() < 1000);
}

test "effects after stop are dropped and freed" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.ts.world();
    _ = try r.open("sabaoth/fix-auth");
    // Titles queued while the world was built can run once the tab is bound, so a rename
    // may land after open() returns. Wait them out; only the rename after stop is under test.
    r.ts.hub.drain();
    r.sink.drain();
    const renames = r.fake.callCount("rename");
    r.sink.stop();
    r.stopped = true;
    const s = r.sink.sink();
    s.run(s.ctx, &r.ts.hub, .{ .set_title = .{ .agent = "sabaoth/fix-auth", .title = "x" } });
    try testing.expectEqual(renames, r.fake.callCount("rename"));
    try testing.expect(!r.fake.hasCall("rename session:1 window:1 x"));
}

test "the Archon's idle gate doesn't trust a stale board" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.ts.world();
    _ = try r.open("sabaoth");
    // The board is stuck on working from a minute ago; Rex now says idle.
    _ = try r.board.set("block:1", .{ .state = .working }, t0 - 60_000);
    r.status("block:1", .idle);
    try r.ok(.{ .agent = "sabaoth/fix-auth" }, .{ .send = .{ .to = "archon", .text = "schema migrated" } });
    try testing.expect(!r.fake.hasCall("typeLine")); // the board hasn't caught up: defer
    r.at(20_000);
    r.poll(true);
    try testing.expect(!r.fake.hasCall("typeLine"));
    // The board catches up: idle since 20 s. The 10 s gate counts from there.
    _ = try r.board.set("block:1", .{ .state = .idle }, t0 + 20_000);
    r.poll(true);
    try testing.expect(!r.fake.hasCall("typeLine"));
    r.at(29_999);
    r.poll(true);
    try testing.expect(!r.fake.hasCall("typeLine"));
    r.at(30_000);
    r.poll(true);
    try testing.expect(r.fake.hasCall("typeLine session:1 block:1 📬"));
}

test "a stop requested while a nudge is pending types nothing more" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.ts.world();
    _ = try r.open("sabaoth/fix-auth");
    r.status("block:1", .blocked);
    try r.ok(.{ .agent = "sabaoth" }, .{ .send = .{ .to = "fix-auth", .text = "hi" } });
    try testing.expectEqual(@as(usize, 1), r.sink.pending().nudges);
    r.sink.requestStop();
    r.status("block:1", .idle);
    r.poll(true);
    try testing.expect(!r.fake.hasCall("typeLine"));
    r.run(.{ .type_line = .{ .agent = "sabaoth/fix-auth", .text = "later" } });
    try testing.expect(!r.fake.hasCall("typeLine"));
}

test "a done Familiar's pending nudge is dropped, not typed" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.ts.world();
    _ = try r.open("sabaoth/fix-auth");
    r.status("block:1", .blocked);
    try r.ok(.{ .agent = "sabaoth" }, .{ .send = .{ .to = "fix-auth", .text = "hi" } });
    try testing.expectEqual(@as(usize, 1), r.sink.pending().nudges);
    try r.ok(.{ .agent = "sabaoth/fix-auth" }, .{ .done = .{ .summary = "x" } });
    r.status("block:1", .idle);
    r.poll(true);
    try testing.expect(!r.fake.hasCall("typeLine"));
}

test "a sleeping_requested Archon with no unread instruction isn't nudged" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.ts.world();
    _ = try r.open("sabaoth");
    r.status("block:1", .working);
    try r.ok(.user, .{ .sleep = .{ .archon = "sabaoth" } });
    try testing.expectEqual(model.AgentState.sleeping_requested, try r.agentState("sabaoth"));
    // It reads the sleep mail mid-turn; then a Familiar's mail arrives.
    try r.ok(.{ .agent = "sabaoth" }, .{ .mark_read = .{ .through = r.ts.hub.seq() } });
    try r.ok(.{ .agent = "sabaoth/fix-auth" }, .{ .send = .{ .to = "archon", .text = "schema migrated" } });
    r.status("block:1", .idle);
    _ = try r.board.set("block:1", .{ .state = .idle }, t0);
    for ([_]i64{ 20_000, 60_000, 90_000 }) |ms| {
        r.at(ms);
        r.poll(true);
    }
    try testing.expect(!r.fake.hasCall("typeLine"));
    try testing.expect(r.ts.mlog.contains("rex: held a nudge for sabaoth: it is sleeping_requested"));
}

/// Sabaoth bound, idle since t0 with nothing unread, then told to sleep by the user.
fn sleepIdleArchon(r: *Rig) !void {
    try r.ts.world();
    _ = try r.open("sabaoth");
    try r.ok(.{ .agent = "sabaoth" }, .{ .mark_read = .{ .through = r.ts.hub.seq() } });
    r.status("block:1", .idle);
    _ = try r.board.set("block:1", .{ .state = .idle }, t0);
    try r.ok(.user, .{ .sleep = .{ .archon = "sabaoth" } });
    try testing.expectEqual(model.AgentState.sleeping_requested, try r.agentState("sabaoth"));
}

test "an idle Archon told to sleep gets the notice typed once its idle gate passes" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try sleepIdleArchon(&r);
    try testing.expect(!r.fake.hasCall("typeLine"));
    r.at(9_999);
    r.poll(true);
    try testing.expect(!r.fake.hasCall("typeLine"));
    r.at(10_000);
    r.poll(true);
    try testing.expectEqual(@as(usize, 1), r.fake.callCount("typeLine session:1 block:1 📬 1 new message from Pleroma. Call pleroma_inbox."));
    r.at(30_000);
    r.poll(true);
    try testing.expectEqual(@as(usize, 1), r.fake.callCount("typeLine"));
}

test "an asking Archon told to sleep gets the notice typed once its idle gate passes" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.ts.world();
    _ = try r.open("sabaoth");
    try r.ok(.{ .agent = "sabaoth" }, .{ .mark_read = .{ .through = r.ts.hub.seq() } });
    try r.ok(.{ .agent = "sabaoth" }, .{ .ask = .{ .text = "Clerk or Auth.js?" } });
    r.status("block:1", .idle);
    _ = try r.board.set("block:1", .{ .state = .idle }, t0);
    try r.ok(.user, .{ .sleep = .{ .archon = "sabaoth" } }); // its ask is withdrawn first
    try testing.expectEqual(model.AgentState.sleeping_requested, try r.agentState("sabaoth"));
    r.at(9_999);
    r.poll(true);
    try testing.expect(!r.fake.hasCall("typeLine"));
    r.at(10_000);
    r.poll(true);
    try testing.expectEqual(@as(usize, 1), r.fake.callCount("typeLine session:1 block:1 📬 1 new message from Pleroma. Call pleroma_inbox."));
    r.at(30_000);
    r.poll(true);
    try testing.expectEqual(@as(usize, 1), r.fake.callCount("typeLine"));
}

test "a sleeping Archon's notice isn't typed again while it writes its checkpoint" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try sleepIdleArchon(&r);
    r.at(10_000);
    r.poll(true);
    try testing.expectEqual(@as(usize, 1), r.fake.callCount("typeLine session:1 block:1 📬 1 new message from Pleroma. Call pleroma_inbox."));
    // It reads its inbox and starts the checkpoint; a Familiar's mail arrives meanwhile.
    r.at(11_000);
    r.status("block:1", .working);
    _ = try r.board.set("block:1", .{ .state = .working }, t0 + 11_000);
    try r.ok(.{ .agent = "sabaoth" }, .{ .mark_read = .{ .through = r.ts.hub.seq() } });
    try r.ok(.{ .agent = "sabaoth/fix-auth" }, .{ .send = .{ .to = "archon", .text = "schema migrated" } });
    // Its pane goes quiet for well past the 10 s gate.
    r.status("block:1", .idle);
    _ = try r.board.set("block:1", .{ .state = .idle }, t0 + 15_000);
    for ([_]i64{ 20_000, 30_000, 60_000, 90_000 }) |ms| {
        r.at(ms);
        r.poll(true);
    }
    try testing.expectEqual(@as(usize, 1), r.fake.callCount("typeLine"));
    try r.ok(.{ .agent = "sabaoth" }, .{ .codex_add = .{ .kind = .checkpoint, .text = "where we are" } });
    try testing.expectEqual(model.AgentState.sleeping, try r.agentState("sabaoth"));
    r.poll(true);
    try testing.expectEqual(@as(usize, 1), r.fake.callCount("typeLine"));
}

test "a hook that takes the sleep notice doesn't let new mail type the instruction again" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try sleepIdleArchon(&r);
    r.at(10_000);
    r.poll(true);
    try testing.expectEqual(@as(usize, 1), r.fake.callCount("typeLine session:1 block:1 📬 1 new message from Pleroma. Call pleroma_inbox."));
    // A hook call takes the notice, but the sleep mail stays unread; then a Familiar's mail arrives.
    r.at(11_000);
    _ = try r.ts.hub.hook(r.a(), "sabaoth", .claude, .post_tool, .null);
    try r.ok(.{ .agent = "sabaoth/fix-auth" }, .{ .send = .{ .to = "archon", .text = "schema migrated" } });
    _ = try r.board.set("block:1", .{ .state = .idle }, t0 + 12_000);
    for ([_]i64{ 30_000, 60_000, 90_000 }) |ms| {
        r.at(ms);
        r.poll(true);
    }
    try testing.expectEqual(@as(usize, 1), r.fake.callCount("typeLine"));
    try testing.expect(r.ts.mlog.contains("rex: sabaoth took its nudge"));
    try testing.expect(r.ts.mlog.contains("rex: held a nudge for sabaoth: it is sleeping_requested"));
}

test "a sleep notice a hook announced isn't typed into the idle Archon" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.ts.world();
    _ = try r.open("sabaoth");
    try r.ok(.{ .agent = "sabaoth" }, .{ .mark_read = .{ .through = r.ts.hub.seq() } });
    r.status("block:1", .working);
    _ = try r.board.set("block:1", .{ .state = .working }, t0);
    try r.ok(.user, .{ .sleep = .{ .archon = "sabaoth" } }); // mid-turn
    try testing.expectEqual(model.AgentState.sleeping_requested, try r.agentState("sabaoth"));
    // Its PostToolUse hook announces the sleep mail, which it leaves unread; then its turn ends.
    r.at(1_000);
    try testing.expect(std.mem.find(u8, try r.ts.hub.hook(r.a(), "sabaoth", .claude, .post_tool, .null), "📬") != null);
    r.status("block:1", .idle);
    _ = try r.board.set("block:1", .{ .state = .idle }, t0 + 2_000);
    for ([_]i64{ 15_000, 30_000, 60_000, 90_000 }) |ms| {
        r.at(ms);
        r.poll(true);
    }
    try testing.expect(!r.fake.hasCall("typeLine"));
    try testing.expect(r.ts.mlog.contains("rex: held a nudge for sabaoth: it is sleeping_requested"));
}

test "no record isn't quiet while the board says blocked" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.ts.world();
    _ = try r.open("sabaoth");
    _ = try r.board.set("block:1", .{ .state = .blocked }, t0);
    r.run(.{ .type_line = .{ .agent = "sabaoth", .text = "one" } });
    try testing.expect(!r.fake.hasCall("typeLine"));
    _ = try r.board.set("block:1", .{ .state = .idle }, t0);
    r.poll(true);
    try testing.expect(r.fake.hasCall("typeLine session:1 block:1 one"));
}

test "close_session kills every session known for a retired Archon" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.ts.world();
    _ = try r.open("sabaoth"); // session:1
    const s2 = try r.fake.rex().newSession(r.a(), "Archon Sabaoth");
    const tab2 = try r.fake.rex().openTab(r.a(), s2.session, "t", "C:\\w", &.{"cmd"});
    try r.ts.ok(.system, .{ .bind_rex = .{ .agent = "sabaoth/tests", .session_id = s2.session, .window_id = tab2.window, .block_id = tab2.block } });
    try r.ok(.{ .agent = "sabaoth/fix-auth" }, .{ .done = .{ .summary = "x" } });
    try r.ok(.{ .agent = "sabaoth/tests" }, .{ .fail = .{ .reason = "y" } });
    try r.ok(.user, .{ .retire = .{ .archon = "sabaoth" } });
    r.poll(false);
    try testing.expect(r.fake.hasCall("killSession session:1"));
    try testing.expect(r.fake.hasCall(try std.fmt.allocPrint(r.a(), "killSession {s}", .{s2.session})));
}

test "close_session keeps a bound session whose label the user changed" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.ts.world();
    _ = try r.open("sabaoth"); // session:1, remembered
    const ours = try r.fake.rex().newSession(r.a(), "Archon Sabaoth"); // session:2, bound only
    const theirs = try r.fake.rex().newSession(r.a(), "Archon Sabaoth"); // session:3, bound only
    const tab2 = try r.fake.rex().openTab(r.a(), ours.session, "t", "C:\\w", &.{"cmd"});
    try r.ts.ok(.system, .{ .bind_rex = .{ .agent = "sabaoth/tests", .session_id = ours.session, .window_id = tab2.window, .block_id = tab2.block } });
    const tab3 = try r.fake.rex().openTab(r.a(), theirs.session, "t", "C:\\w", &.{"cmd"});
    try r.ts.ok(.system, .{ .bind_rex = .{ .agent = "sabaoth/fix-auth", .session_id = theirs.session, .window_id = tab3.window, .block_id = tab3.block } });
    r.fake.setLabel(theirs.session, "renamed by the user");
    try r.ok(.{ .agent = "sabaoth/fix-auth" }, .{ .done = .{ .summary = "x" } });
    try r.ok(.{ .agent = "sabaoth/tests" }, .{ .fail = .{ .reason = "y" } });
    try r.ok(.user, .{ .retire = .{ .archon = "sabaoth" } });
    r.poll(false);
    try testing.expect(r.fake.hasCall("killSession session:1"));
    try testing.expect(r.fake.hasCall("killSession session:2"));
    try testing.expect(!r.fake.hasCall("killSession session:3"));
    try testing.expect(r.ts.mlog.contains("rex: kept session session:3 of sabaoth: its label changed"));
}

test "a bound session whose label the user changed isn't adopted" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.ts.world();
    _ = try r.open("sabaoth"); // session:1, remembered, and Sabaoth bound in it
    r.fake.setLabel("session:1", "renamed by the user");
    _ = try r.open("sabaoth/fix-auth");
    try testing.expectEqual(@as(usize, 2), r.fake.callCount("newSession Archon Sabaoth"));
    try testing.expect(r.fake.hasCall("openTab session:2"));
    try testing.expectEqual(@as(usize, 1), r.fake.callCount("openTab session:1"));
    const kept = try r.sink.persisted(r.a());
    try testing.expectEqual(@as(usize, 1), kept.len);
    try testing.expectEqualStrings("session:2", kept[0].session);
    try testing.expect(r.ts.mlog.contains("rex: skipped session session:1 for sabaoth: its label changed"));
}


// ---- persisted sessions and the label prefix (P4 Task 6) ------------------------------

/// A TestServer with no sinks registered, FakeRex, and a sessions file in a tmpDir. Sinks are
/// made by the test, so a "restart" is a second sink over the same hub and file.
const PRig = struct {
    tmp: testing.TmpDir = undefined,
    arena_state: std.heap.ArenaAllocator = undefined,
    file: []const u8 = "",
    fake: FakeRex = undefined,
    board: board_mod.Board = undefined,
    ts: testkit.TestServer = undefined,

    fn init(r: *PRig, registered: ?*sink_mod.RexSink) !void {
        r.* = .{};
        r.arena_state = .init(gpa);
        r.tmp = testing.tmpDir(.{});
        const root = try r.tmp.dir.realPathFileAlloc(io, ".", r.a());
        r.file = try std.fs.path.join(r.a(), &.{ root, "rex-sessions.json" });
        r.fake = FakeRex.init(gpa);
        r.board = board_mod.Board.init(gpa);
        if (registered) |s| try r.ts.startWith(&.{s.sink()}) else try r.ts.start();
    }

    fn deinit(r: *PRig) void {
        r.ts.stop();
        r.board.deinit();
        r.fake.deinit();
        r.tmp.cleanup();
        r.arena_state.deinit();
    }

    fn a(r: *PRig) Allocator {
        return r.arena_state.allocator();
    }

    fn sink(r: *PRig, prefix: []const u8) sink_mod.RexSink {
        return sink_mod.RexSink.init(gpa, &r.ts.hub, r.fake.rex(), &r.board, r.ts.mlog.log(), .{ .poll_ms = 1_000_000, .retry_ms = 1_000_000, .label_prefix = prefix, .sessions_file = r.file });
    }

    fn fileText(r: *PRig) []const u8 {
        return r.tmp.dir.readFileAlloc(io, "rex-sessions.json", r.a(), .limited(1 << 20)) catch "";
    }
};

test "prefix labels new sessions" {
    var r: PRig = undefined;
    var s: sink_mod.RexSink = undefined;
    try r.init(&s);
    defer r.deinit();
    s = r.sink("pleroma-test-");
    try s.start();
    defer s.deinit();
    defer s.stop();
    try r.ts.ok(.user, .{ .summon = .{ .name = "Sabaoth", .goal = "g", .cwd = "C:\\w" } });
    s.drain();
    try testing.expect(r.fake.hasCall("newSession pleroma-test-Archon Sabaoth"));
    try testing.expect(std.mem.find(u8, r.fileText(), "pleroma-test-Archon Sabaoth") != null);
}

test "sessions survive a restart" {
    var r: PRig = undefined;
    var s: sink_mod.RexSink = undefined;
    try r.init(&s);
    defer r.deinit();
    s = r.sink("");
    try s.start();
    defer s.deinit();
    defer s.stop();
    try r.ts.ok(.user, .{ .summon = .{ .name = "Sabaoth", .goal = "g", .cwd = "C:\\w" } });
    s.drain();
    try testing.expectEqual(@as(usize, 1), r.fake.callCount("newSession"));

    var again = r.sink("");
    defer again.deinit();
    try again.loadSessions();
    _ = try again.openAgentTab(r.a(), "sabaoth", "C:\\w", &.{"cmd"});
    try testing.expectEqual(@as(usize, 1), r.fake.callCount("newSession"));
    try testing.expect(r.fake.hasCall("openTab session:1"));
}

test "a changed label isn't reused" {
    var r: PRig = undefined;
    var s: sink_mod.RexSink = undefined;
    try r.init(&s);
    defer r.deinit();
    s = r.sink("");
    try s.start();
    defer s.deinit();
    defer s.stop();
    try r.ts.ok(.user, .{ .summon = .{ .name = "Sabaoth", .goal = "g", .cwd = "C:\\w" } });
    s.drain();
    r.fake.setLabel("session:1", "somebody else");

    var again = r.sink("");
    defer again.deinit();
    try again.loadSessions();
    _ = try again.openAgentTab(r.a(), "sabaoth", "C:\\w", &.{"cmd"});
    try testing.expectEqual(@as(usize, 2), r.fake.callCount("newSession"));
    try testing.expect(std.mem.find(u8, r.fileText(), "\"session:1\"") == null);
    try testing.expect(std.mem.find(u8, r.fileText(), "\"session:2\"") != null);
}

/// Writes rex-sessions.json naming one session per (archon, label) pair, each made in FakeRex.
fn persist(r: *PRig, entries: []const [2][]const u8) ![]const []const u8 {
    var ids: std.ArrayList([]const u8) = .empty;
    var json: std.ArrayList(u8) = .empty;
    try json.appendSlice(r.a(), "{\"sessions\":[");
    for (entries, 0..) |e, i| {
        const made = try r.fake.rex().newSession(r.a(), e[1]);
        try ids.append(r.a(), made.session);
        if (i > 0) try json.append(r.a(), ',');
        try json.print(r.a(), "{{\"archon\":\"{s}\",\"session\":\"{s}\",\"label\":\"{s}\",\"initial_window\":null}}", .{ e[0], made.session, e[1] });
    }
    try json.appendSlice(r.a(), "]}");
    try r.tmp.dir.writeFile(io, .{ .sub_path = "rex-sessions.json", .data = json.items });
    return ids.items;
}

test "boot kills a retired Archon's persisted session" {
    var r: PRig = undefined;
    try r.init(null);
    defer r.deinit();
    try r.ts.ok(.user, .{ .summon = .{ .name = "Sabaoth", .goal = "g", .cwd = "C:\\w" } });
    try r.ts.ok(.user, .{ .retire = .{ .archon = "sabaoth" } });
    try r.ts.ok(.user, .{ .summon = .{ .name = "Iao", .goal = "g", .cwd = "C:\\w" } });
    const ids = try persist(&r, &.{ .{ "sabaoth", "Archon Sabaoth" }, .{ "iao", "Archon Iao" }, .{ "ghost", "Archon Ghost" } });
    r.fake.setLabel(ids[2], "renamed by the user");
    var s = r.sink("");
    defer s.deinit();
    try s.loadSessions();
    var stop: std.atomic.Value(bool) = .init(false);
    s.cleanupPersisted(&stop);

    try testing.expect(r.fake.hasCall(try std.fmt.allocPrint(r.a(), "killSession {s}", .{ids[0]})));
    // A live Archon's session, and one whose label changed, are left alone.
    try testing.expectEqual(@as(usize, 1), r.fake.callCount("killSession"));
    const text = r.fileText();
    try testing.expect(std.mem.find(u8, text, ids[0]) == null);
    try testing.expect(std.mem.find(u8, text, ids[1]) != null);
    try testing.expect(std.mem.find(u8, text, ids[2]) == null);
}

const WakeHook = struct {
    ts: *testkit.TestServer,
    fn run(ctx: ?*anyopaque) void {
        const h: *WakeHook = @ptrCast(@alignCast(ctx.?));
        h.ts.ok(.user, .{ .wake = .{ .archon = "sabaoth" } }) catch @panic("wake refused");
    }
};

test "boot re-checks before the kill" {
    var r: PRig = undefined;
    try r.init(null);
    defer r.deinit();
    try r.ts.ok(.user, .{ .summon = .{ .name = "Sabaoth", .goal = "g", .cwd = "C:\\w" } });
    try r.ts.ok(.user, .{ .sleep = .{ .archon = "sabaoth" } });
    try r.ts.ok(.{ .agent = "sabaoth" }, .{ .codex_add = .{ .kind = .checkpoint, .text = "cp" } });
    _ = try persist(&r, &.{.{ "sabaoth", "Archon Sabaoth" }});
    var s = r.sink("");
    defer s.deinit();
    try s.loadSessions();
    var hook: WakeHook = .{ .ts = &r.ts };
    r.fake.onNextCall("sessionInfo", &hook, WakeHook.run);
    var stop: std.atomic.Value(bool) = .init(false);
    s.cleanupPersisted(&stop);
    try testing.expectEqual(@as(usize, 0), r.fake.callCount("killSession"));
}

test "boot stops at a Rex error" {
    var r: PRig = undefined;
    try r.init(null);
    defer r.deinit();
    try r.ts.ok(.user, .{ .summon = .{ .name = "Sabaoth", .goal = "g", .cwd = "C:\\w" } });
    try r.ts.ok(.user, .{ .retire = .{ .archon = "sabaoth" } });
    try r.ts.ok(.user, .{ .summon = .{ .name = "Iao", .goal = "g", .cwd = "C:\\w" } });
    try r.ts.ok(.user, .{ .retire = .{ .archon = "iao" } });
    _ = try persist(&r, &.{ .{ "sabaoth", "Archon Sabaoth" }, .{ "iao", "Archon Iao" } });
    var s = r.sink("");
    defer s.deinit();
    try s.loadSessions();
    r.fake.failNext("sessionInfo", error.RexFailed);
    var stop: std.atomic.Value(bool) = .init(false);
    s.cleanupPersisted(&stop);
    try testing.expectEqual(@as(usize, 1), r.fake.callCount("sessionInfo"));
    try testing.expectEqual(@as(usize, 0), r.fake.callCount("killSession"));
}

test "close_session checks the label" {
    var r: PRig = undefined;
    var s: sink_mod.RexSink = undefined;
    try r.init(&s);
    defer r.deinit();
    s = r.sink("");
    try s.start();
    defer s.deinit();
    defer s.stop();
    try r.ts.ok(.user, .{ .summon = .{ .name = "Sabaoth", .goal = "g", .cwd = "C:\\w" } });
    s.drain();
    r.fake.setLabel("session:1", "somebody else");
    try r.ts.ok(.user, .{ .retire = .{ .archon = "sabaoth" } });
    s.drain();
    try testing.expectEqual(@as(usize, 0), r.fake.callCount("killSession"));
    try testing.expect(std.mem.find(u8, r.fileText(), "\"session:1\"") == null);
}

test "the initial window is saved" {
    var r: PRig = undefined;
    var s: sink_mod.RexSink = undefined;
    try r.init(&s);
    defer r.deinit();
    s = r.sink("");
    try s.start();
    defer s.deinit();
    defer s.stop();
    try r.ts.ok(.user, .{ .summon = .{ .name = "Sabaoth", .goal = "g", .cwd = "C:\\w" } });
    s.drain();
    try testing.expect(std.mem.find(u8, r.fileText(), "\"initial_window\":\"window:1.0\"") != null);
    _ = try s.openAgentTab(r.a(), "sabaoth", "C:\\w", &.{"cmd"});
    try testing.expect(std.mem.find(u8, r.fileText(), "\"initial_window\":null") != null);
}

test "typed nudges and lines are logged with the pane's status" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.ts.world();
    _ = try r.open("sabaoth");
    _ = try r.open("sabaoth/fix-auth");
    r.status("block:2", .idle);
    try r.ok(.{ .agent = "sabaoth" }, .{ .send = .{ .to = "fix-auth", .text = "one" } });
    try testing.expect(r.fake.hasCall("typeLine session:1 block:2"));
    try testing.expect(r.ts.mlog.contains("debug rex: typed a nudge for sabaoth/fix-auth (pane idle, board none): 📬 1 new message from Sabaoth."));

    // No record: the board decides, and the line says so.
    _ = try r.board.set("block:1", .{ .state = .idle }, t0);
    r.run(.{ .type_line = .{ .agent = "sabaoth", .text = "postgres" } });
    try testing.expect(r.fake.hasCall("typeLine session:1 block:1 postgres"));
    try testing.expect(r.ts.mlog.contains("debug rex: typed a line for sabaoth (no record, board idle): postgres"));
}

test "a held nudge or line is logged once per reason" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.ts.world();
    _ = try r.open("sabaoth");
    _ = try r.open("sabaoth/fix-auth");
    r.status("block:2", .working);
    try r.ok(.{ .agent = "sabaoth" }, .{ .send = .{ .to = "fix-auth", .text = "one" } });
    r.poll(true);
    r.poll(true);
    try testing.expectEqual(@as(usize, 1), r.ts.mlog.count("debug rex: held a nudge for sabaoth/fix-auth: pane working"));
    r.status("block:2", .blocked);
    r.poll(true);
    r.poll(true);
    try testing.expectEqual(@as(usize, 1), r.ts.mlog.count("rex: held a nudge for sabaoth/fix-auth: pane blocked"));
    r.fake.failNext("programStatus", error.RexFailed);
    r.poll(true);
    try testing.expect(r.ts.mlog.contains("rex: held a nudge for sabaoth/fix-auth: the status call failed"));
    r.status("block:2", .idle);
    r.poll(true);
    try testing.expect(r.fake.hasCall("typeLine session:1 block:2"));

    // A new nudge starts over: the same reason is logged again. (fix-auth takes the first by reading.)
    try r.ok(.{ .agent = "sabaoth/fix-auth" }, .{ .mark_read = .{ .through = r.ts.hub.seq() } });
    r.status("block:2", .working);
    try r.ok(.{ .agent = "sabaoth" }, .{ .send = .{ .to = "fix-auth", .text = "two" } });
    try testing.expectEqual(@as(usize, 2), r.ts.mlog.count("rex: held a nudge for sabaoth/fix-auth: pane working"));

    r.status("block:1", .working);
    r.run(.{ .type_line = .{ .agent = "sabaoth", .text = "postgres" } });
    r.poll(true);
    try testing.expectEqual(@as(usize, 1), r.ts.mlog.count("debug rex: held a line for sabaoth: pane working"));
    r.fake.setStatus("block:1", .none);
    _ = try r.board.set("block:1", .{ .state = .working }, t0);
    r.poll(true);
    try testing.expect(r.ts.mlog.contains("rex: held a line for sabaoth: no record and the board says working"));
}

test "the Archon's nudge gates are logged" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.ts.world();
    _ = try r.open("sabaoth");
    r.status("block:1", .idle);
    _ = try r.board.set("block:1", .{ .state = .working }, t0);
    try r.ok(.{ .agent = "sabaoth/fix-auth" }, .{ .send = .{ .to = "archon", .text = "schema migrated" } });
    try testing.expect(r.ts.mlog.contains("rex: held a nudge for sabaoth: the board still says working"));
    _ = try r.board.set("block:1", .{ .state = .idle }, t0);
    r.at(5_000);
    r.poll(true);
    try testing.expect(r.ts.mlog.contains("rex: held a nudge for sabaoth: idle for less than 10 s"));
    r.at(20_000);
    r.front_label = "◆ Sabaoth · idle"; // titled before the icon change: still its tab
    r.poll(true);
    try testing.expect(r.ts.mlog.contains("rex: held a nudge for sabaoth: its tab is in front, and in use"));
    r.front_label = null;
    r.poll(true);
    try testing.expect(r.fake.hasCall("typeLine session:1 block:1"));
}

test "dropped nudges are logged with the reason" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.ts.world();
    _ = try r.open("sabaoth/fix-auth");
    r.status("block:1", .blocked);
    try r.ok(.{ .agent = "sabaoth" }, .{ .send = .{ .to = "fix-auth", .text = "hi" } });
    try r.ok(.{ .agent = "sabaoth/fix-auth" }, .{ .mark_read = .{ .through = r.ts.hub.seq() } });
    r.poll(true);
    try testing.expect(r.ts.mlog.contains("debug rex: dropped the nudge for sabaoth/fix-auth: nothing is unread"));

    try r.ok(.{ .agent = "sabaoth" }, .{ .send = .{ .to = "fix-auth", .text = "again" } });
    try r.ok(.{ .agent = "sabaoth/fix-auth" }, .{ .done = .{ .summary = "x" } });
    r.poll(true);
    try testing.expect(r.ts.mlog.contains("debug rex: dropped the nudge for sabaoth/fix-auth: it is done"));
}

fn promptAsks(r: *Rig, agent: []const u8) !usize {
    return r.ts.hub.query(usize, r.a(), agent, struct {
        fn f(id: []const u8, ar: Allocator, st: *const State) anyerror!usize {
            var n: usize = 0;
            for (try st.openAsks(ar)) |k| {
                if (k.kind == .prompt and std.mem.eql(u8, k.agent, id)) n += 1;
            }
            return n;
        }
    }.f);
}

fn promptAskText(r: *Rig, agent: []const u8) ![]const u8 {
    return r.ts.hub.query([]const u8, r.a(), agent, struct {
        fn f(id: []const u8, ar: Allocator, st: *const State) anyerror![]const u8 {
            for (try st.openAsks(ar)) |k| {
                if (k.kind == .prompt and std.mem.eql(u8, k.agent, id)) return try ar.dupe(u8, k.text);
            }
            return "";
        }
    }.f);
}

test "a nudge the agent doesn't take raises a stuck ask, and nothing more is typed" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.ts.world();
    _ = try r.open("sabaoth/fix-auth");
    r.status("block:1", .idle);
    try r.ok(.{ .agent = "sabaoth" }, .{ .send = .{ .to = "fix-auth", .text = "one" } });
    const one_seq = r.ts.hub.seq();
    try testing.expectEqual(@as(usize, 1), r.fake.callCount("typeLine"));
    try r.ok(.{ .agent = "sabaoth" }, .{ .send = .{ .to = "fix-auth", .text = "two" } });
    try testing.expectEqual(@as(usize, 1), r.fake.callCount("typeLine"));
    try testing.expect(r.ts.mlog.contains("rex: held a nudge for sabaoth/fix-auth: an earlier nudge isn't taken yet"));
    r.run(.{ .type_line = .{ .agent = "sabaoth/fix-auth", .text = "x" } });
    try testing.expectEqual(@as(usize, 1), r.fake.callCount("typeLine"));
    try testing.expect(r.ts.mlog.contains("rex: held a line for sabaoth/fix-auth: an earlier nudge isn't taken yet"));

    r.at(119_999);
    r.poll(true);
    try testing.expectEqual(@as(usize, 0), try promptAsks(&r, "sabaoth/fix-auth"));
    r.at(120_000);
    r.poll(true);
    try testing.expectEqual(@as(usize, 1), try promptAsks(&r, "sabaoth/fix-auth"));
    try testing.expect(std.mem.find(u8, try promptAskText(&r, "sabaoth/fix-auth"), "didn't take a typed mail notice") != null);
    try testing.expect(r.ts.mlog.contains("warn rex: sabaoth/fix-auth didn't take the nudge typed 120 s ago"));
    try testing.expectEqual(@as(usize, 1), r.fake.callCount("typeLine"));
    r.poll(true);
    try testing.expectEqual(@as(usize, 1), try promptAsks(&r, "sabaoth/fix-auth"));
    try testing.expectEqual(@as(usize, 1), r.fake.callCount("typeLine"));

    // A non-blocked status closes the ask; the hold outlives it.
    try r.ok(.system, .{ .program_status = .{ .agent = "sabaoth/fix-auth", .status = .{ .state = .idle } } });
    try testing.expectEqual(@as(usize, 0), try promptAsks(&r, "sabaoth/fix-auth"));
    r.poll(true);
    try testing.expectEqual(@as(usize, 1), r.fake.callCount("typeLine"));

    // Taken at last: the held line goes, then a nudge for "two".
    try r.ok(.{ .agent = "sabaoth/fix-auth" }, .{ .mark_read = .{ .through = one_seq } });
    r.poll(true);
    try testing.expect(r.fake.hasCall("typeLine session:1 block:1 x"));
    try testing.expectEqual(@as(usize, 3), r.fake.callCount("typeLine"));
}

test "reading the mail acknowledges a nudge" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.ts.world();
    _ = try r.open("sabaoth/fix-auth");
    r.status("block:1", .idle);
    try r.ok(.{ .agent = "sabaoth" }, .{ .send = .{ .to = "fix-auth", .text = "one" } });
    try r.ok(.{ .agent = "sabaoth/fix-auth" }, .{ .mark_read = .{ .through = r.ts.hub.seq() } });
    r.poll(true);
    try testing.expect(r.ts.mlog.contains("debug rex: sabaoth/fix-auth took its nudge"));
    try r.ok(.{ .agent = "sabaoth" }, .{ .send = .{ .to = "fix-auth", .text = "two" } });
    try testing.expectEqual(@as(usize, 2), r.fake.callCount("typeLine"));
    try r.ok(.{ .agent = "sabaoth/fix-auth" }, .{ .mark_read = .{ .through = r.ts.hub.seq() } });
    r.at(240_000);
    r.poll(true);
    try testing.expectEqual(@as(usize, 0), try promptAsks(&r, "sabaoth/fix-auth"));
}

test "a hook call after the type acknowledges a nudge" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.ts.world();
    _ = try r.open("sabaoth/fix-auth");
    r.status("block:1", .idle);
    try r.ok(.{ .agent = "sabaoth" }, .{ .send = .{ .to = "fix-auth", .text = "one" } });
    r.at(1_000);
    _ = try r.ts.hub.hook(r.a(), "sabaoth/fix-auth", .claude, .post_tool, .null);
    r.at(120_000);
    r.poll(true);
    try testing.expectEqual(@as(usize, 0), try promptAsks(&r, "sabaoth/fix-auth"));
    try testing.expect(r.ts.mlog.contains("rex: sabaoth/fix-auth took its nudge"));
    try r.ok(.{ .agent = "sabaoth" }, .{ .send = .{ .to = "fix-auth", .text = "two" } });
    try testing.expectEqual(@as(usize, 2), r.fake.callCount("typeLine"));
}

test "an agent that leaves the live states drops its unacknowledged nudge" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.ts.world();
    _ = try r.open("sabaoth/fix-auth");
    r.status("block:1", .idle);
    try r.ok(.{ .agent = "sabaoth" }, .{ .send = .{ .to = "fix-auth", .text = "one" } });
    try r.ok(.{ .agent = "sabaoth/fix-auth" }, .{ .done = .{ .summary = "x" } });
    r.at(120_000);
    r.poll(true);
    try testing.expectEqual(@as(usize, 0), try promptAsks(&r, "sabaoth/fix-auth"));
    try testing.expect(!r.ts.mlog.contains("didn't take the nudge"));
    try testing.expectEqual(@as(usize, 0), r.sink.pending().sent);
}

fn openPromptAskSeq(r: *Rig, agent: []const u8) !?u64 {
    return r.ts.hub.query(?u64, r.a(), agent, struct {
        fn f(id: []const u8, ar: Allocator, st: *const State) anyerror!?u64 {
            var got: ?u64 = null;
            for (try st.openAsks(ar)) |k| {
                if (k.kind == .prompt and std.mem.eql(u8, k.agent, id)) got = k.seq;
            }
            return got;
        }
    }.f);
}

test "a dismissed nudge ask lifts the hold and types once more" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.ts.world();
    _ = try r.open("sabaoth/fix-auth");
    r.status("block:1", .idle);
    try r.ok(.{ .agent = "sabaoth" }, .{ .send = .{ .to = "fix-auth", .text = "one" } });
    try r.ok(.{ .agent = "sabaoth" }, .{ .send = .{ .to = "fix-auth", .text = "two" } });
    try testing.expectEqual(@as(usize, 1), r.fake.callCount("typeLine"));
    r.at(120_000);
    r.poll(true);
    const seq = (try openPromptAskSeq(&r, "sabaoth/fix-auth")) orelse return error.NoAsk;
    try r.ok(.user, .{ .dismiss = .{ .ask = seq } });
    r.poll(true);
    try testing.expect(r.ts.mlog.contains("rex: sabaoth/fix-auth's nudge ask was dismissed"));
    try testing.expectEqual(@as(usize, 2), r.fake.callCount("typeLine"));
    try testing.expect(r.fake.hasCall("typeLine session:1 block:1 📬 2 new messages from Sabaoth."));
    // A fresh timer for the new nudge.
    r.at(239_999);
    r.poll(true);
    try testing.expectEqual(@as(usize, 0), try promptAsks(&r, "sabaoth/fix-auth"));
    r.at(240_000);
    r.poll(true);
    try testing.expectEqual(@as(usize, 1), try promptAsks(&r, "sabaoth/fix-auth"));
}

test "a dismissed nudge ask types the notice again when only one mail is unread" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.ts.world();
    _ = try r.open("sabaoth/fix-auth");
    r.status("block:1", .idle);
    // Run 4's shape: one mail, its typed notice eaten by a dialog, nothing else pending.
    try r.ok(.{ .agent = "sabaoth" }, .{ .send = .{ .to = "fix-auth", .text = "one" } });
    try testing.expectEqual(@as(usize, 1), r.fake.callCount("typeLine"));
    try testing.expectEqual(@as(usize, 0), r.sink.pending().nudges);
    r.at(120_000);
    r.poll(true);
    const seq = (try openPromptAskSeq(&r, "sabaoth/fix-auth")) orelse return error.NoAsk;
    try r.ok(.user, .{ .dismiss = .{ .ask = seq } });
    // One pass: the hold lifts and the pending notice is typed again.
    r.poll(true);
    try testing.expectEqual(@as(usize, 2), r.fake.callCount("typeLine"));
    try testing.expectEqual(@as(usize, 2), r.fake.callCount("typeLine session:1 block:1 📬 1 new message from Sabaoth."));
    try testing.expectEqual(@as(usize, 1), r.sink.pending().sent);
    r.poll(true);
    try testing.expectEqual(@as(usize, 2), r.fake.callCount("typeLine"));
}

test "a typeLine that fails may still have typed, so the nudge is held" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.ts.world();
    _ = try r.open("sabaoth/fix-auth");
    r.status("block:1", .idle);
    // rex.com killed at its deadline can follow a write that went through.
    r.fake.failNext("typeLine", error.Timeout);
    try r.ok(.{ .agent = "sabaoth" }, .{ .send = .{ .to = "fix-auth", .text = "one" } });
    try testing.expectEqual(@as(usize, 1), r.fake.callCount("typeLine"));
    try testing.expect(r.ts.mlog.contains("rex typeLine: Timeout"));
    r.poll(true);
    try testing.expectEqual(@as(usize, 1), r.fake.callCount("typeLine"));
    try testing.expect(r.ts.mlog.contains("rex: held a nudge for sabaoth/fix-auth: an earlier nudge isn't taken yet"));
    try testing.expectEqual(@as(usize, 1), r.sink.pending().sent);
    try testing.expectEqual(@as(usize, 1), r.sink.pending().nudges);
    // The stuck ask follows as for a typed one; dismissing it types the notice once more.
    r.at(120_000);
    r.poll(true);
    const seq = (try openPromptAskSeq(&r, "sabaoth/fix-auth")) orelse return error.NoAsk;
    try r.ok(.user, .{ .dismiss = .{ .ask = seq } });
    r.poll(true);
    try testing.expectEqual(@as(usize, 2), r.fake.callCount("typeLine"));
    try testing.expectEqual(@as(usize, 0), r.sink.pending().nudges);
}

test "a typeLine that finds no block typed nothing, so the nudge is retried" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.ts.world();
    _ = try r.open("sabaoth/fix-auth");
    r.status("block:1", .idle);
    r.fake.failNext("typeLine", error.NotFound);
    try r.ok(.{ .agent = "sabaoth" }, .{ .send = .{ .to = "fix-auth", .text = "one" } });
    try testing.expectEqual(@as(usize, 1), r.fake.callCount("typeLine"));
    try testing.expectEqual(@as(usize, 0), r.sink.pending().sent);
    r.poll(true);
    try testing.expectEqual(@as(usize, 2), r.fake.callCount("typeLine"));
    try testing.expectEqual(@as(usize, 1), r.sink.pending().sent);
}

test "a nudge ask closed by a status is raised again" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.ts.world();
    _ = try r.open("sabaoth/fix-auth");
    r.status("block:1", .idle);
    try r.ok(.{ .agent = "sabaoth" }, .{ .send = .{ .to = "fix-auth", .text = "one" } });
    r.at(120_000);
    r.poll(true);
    const first = (try openPromptAskSeq(&r, "sabaoth/fix-auth")) orelse return error.NoAsk;
    try r.ok(.system, .{ .program_status = .{ .agent = "sabaoth/fix-auth", .status = .{ .state = .idle } } });
    try testing.expectEqual(@as(usize, 0), try promptAsks(&r, "sabaoth/fix-auth"));
    r.poll(true);
    const second = (try openPromptAskSeq(&r, "sabaoth/fix-auth")) orelse return error.NoAsk;
    try testing.expect(second != first);
    try testing.expectEqual(@as(usize, 1), r.fake.callCount("typeLine"));
}

test "a new tab drops the old tab's unacknowledged nudge" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.ts.world();
    _ = try r.open("sabaoth/fix-auth");
    r.status("block:1", .idle);
    try r.ok(.{ .agent = "sabaoth" }, .{ .send = .{ .to = "fix-auth", .text = "one" } });
    // A resume opens a new tab: block:2.
    _ = try r.open("sabaoth/fix-auth");
    r.status("block:2", .idle);
    try r.ok(.{ .agent = "sabaoth" }, .{ .send = .{ .to = "fix-auth", .text = "two" } });
    try testing.expect(r.ts.mlog.contains("rex: sabaoth/fix-auth has a new tab"));
    try testing.expect(r.fake.hasCall("typeLine session:1 block:2"));
}

test "a failed verify reaches an idle Familiar in review with one nudge" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.ts.world();
    try r.ok(.{ .agent = "sabaoth" }, .{ .spawn = .{ .slug = "gated", .agent = .claude, .cwd = "C:\\work\\gated", .verify = "exit /b 1" } });
    _ = try r.open("sabaoth/gated");
    r.status("block:1", .idle);
    try r.ok(.{ .agent = "sabaoth/gated" }, .{ .set_state = .{ .state = .working } });
    try r.ok(.{ .agent = "sabaoth/gated" }, .{ .done = .{ .summary = "migrated" } });
    try testing.expectEqual(model.AgentState.in_review, try r.agentState("sabaoth/gated"));
    try r.ok(.{ .agent = "sabaoth" }, .{ .send = .{ .to = "gated", .text = "one more thing" } });
    r.poll(true);
    try testing.expect(!r.fake.hasCall("typeLine"));
    try r.ok(.system, .{ .verify_finished = .{ .agent = "sabaoth/gated", .round = 1, .exit_code = 1, .output_tail = "x" } });
    r.poll(true);
    try testing.expectEqual(@as(usize, 1), r.fake.callCount("typeLine"));
    try testing.expect(r.fake.hasCall("typeLine session:1 block:1 📬 2 new messages from Sabaoth, Pleroma. Call pleroma_inbox."));
}

test "an Archon's fix reaches an idle Familiar with one nudge" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.ts.world();
    try r.ok(.{ .agent = "sabaoth" }, .{ .spawn = .{ .slug = "gated", .agent = .claude, .cwd = "C:\\work\\gated", .verify = "exit /b 1" } });
    _ = try r.open("sabaoth/gated");
    r.status("block:1", .idle);
    try r.ok(.{ .agent = "sabaoth/gated" }, .{ .set_state = .{ .state = .working } });
    var round: u32 = 1;
    while (round <= 3) : (round += 1) {
        try r.ok(.{ .agent = "sabaoth/gated" }, .{ .done = .{ .summary = "migrated" } });
        try r.ok(.system, .{ .verify_finished = .{ .agent = "sabaoth/gated", .round = round, .exit_code = 1, .output_tail = "x" } });
        r.poll(true);
        if (round < 3) {
            // It takes the nudge by reading its mail, then works again.
            try r.ok(.{ .agent = "sabaoth/gated" }, .{ .mark_read = .{ .through = r.ts.hub.seq() } });
            try r.ok(.{ .agent = "sabaoth/gated" }, .{ .set_state = .{ .state = .working } });
        }
    }
    try testing.expectEqual(model.AgentState.in_review, try r.agentState("sabaoth/gated"));
    const before = r.fake.callCount("typeLine");
    try r.ok(.{ .agent = "sabaoth" }, .{ .verdict = .{ .verdict = .fix, .notes = "use the full zig path", .familiar = "gated" } });
    r.poll(true);
    try testing.expectEqual(model.AgentState.working, try r.agentState("sabaoth/gated"));
    try testing.expectEqual(before + 1, r.fake.callCount("typeLine"));
    try testing.expect(r.fake.hasCall("typeLine session:1 block:1 📬 1 new message from Sabaoth. Call pleroma_inbox."));
}

test "an API Familiar's tab is labelled with $" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.ts.world();
    r.sink.drain();
    try r.ok(.{ .agent = "sabaoth" }, .{ .spawn = .{ .slug = "paid", .agent = .claude, .billing = .api } });
    _ = try r.open("sabaoth/paid");
    try testing.expect(r.fake.hasCall("openTab session:1 " ++ owl_icon ++ " paid $ \u{00B7} starting C:\\w"));
}

// ---- Aeons in the Pleroma session (A2 Task 4) ----------------------------------

fn rexSession(r: *Rig, id: []const u8) !?[]const u8 {
    return r.ts.hub.query(?[]const u8, r.a(), id, struct {
        fn f(agent: []const u8, ar: Allocator, st: *const State) anyerror!?[]const u8 {
            const s = st.get(agent).?.rex_session orelse return null;
            return try ar.dupe(u8, s);
        }
    }.f);
}

/// The Pleroma session (session:1) with its UI tab (window:1), as pleroma up leaves them.
fn pleromaSessionWithUi(fake: *FakeRex, a: Allocator) !rx.Tab {
    const made = try fake.rex().newSession(a, "Pleroma");
    return fake.rex().openTab(a, made.session, "Pleroma · UI", "C:\\w", &.{"ui"});
}

test "an Aeon's tab opens in the Pleroma session, found by its label" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    _ = try pleromaSessionWithUi(&r.fake, r.a());
    try r.ts.horos();
    r.sink.drain();
    _ = try r.open("horos");
    try testing.expect(r.fake.hasCall("openTab session:1 " ++ star_icon ++ " Horos · starting"));
    try testing.expectEqual(@as(usize, 1), r.fake.callCount("newSession"));
    try testing.expect(!r.fake.hasCall("newSession Archon"));
    // A session found, not made, has no shell window of Pleroma's to close.
    try testing.expectEqual(@as(usize, 0), r.fake.callCount("closeWindow"));
    try testing.expectEqual(@as(usize, 0), (try r.sink.persisted(r.a())).len);
    try testing.expectEqualStrings("session:1", (try rexSession(&r, "horos")).?);
}

test "the first Aeon tab makes the Pleroma session and closes its shell window" {
    {
        var r: Rig = undefined;
        try r.init();
        defer r.deinit();
        try r.ts.horos();
        r.sink.drain();
        _ = try r.open("horos");
        try testing.expect(r.fake.hasCall("newSession Pleroma"));
        try testing.expectEqual(@as(usize, 1), r.fake.callCount("closeWindow session:1 window:1.0"));
        try testing.expect(r.ts.mlog.contains("rex: created the Pleroma session session:1"));
        try testing.expectEqual(@as(usize, 0), (try r.sink.persisted(r.a())).len);
    }
    {
        var r: PRig = undefined;
        var s: sink_mod.RexSink = undefined;
        try r.init(&s);
        defer r.deinit();
        s = r.sink("pleroma-test-");
        try s.start();
        defer s.deinit();
        defer s.stop();
        // Sabaoth's session writes the sessions file, so there is a file to read.
        try r.ts.ok(.user, .{ .summon = .{ .name = "Sabaoth", .goal = "g", .cwd = "C:\\w" } });
        s.drain();
        try r.ts.horos();
        s.drain();
        _ = try s.openAgentTab(r.a(), "horos", "C:\\w", &.{"cmd"});
        s.drain();
        try testing.expect(r.fake.hasCall("newSession pleroma-test-Pleroma"));
        const text = r.fileText();
        try testing.expect(std.mem.find(u8, text, "pleroma-test-Archon Sabaoth") != null);
        try testing.expect(std.mem.find(u8, text, "pleroma-test-Pleroma") == null);
        try testing.expect(std.mem.find(u8, text, "horos") == null);
    }
}

test "a relaunch closes the old tab by its carried ids, never the new one" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const ui = try pleromaSessionWithUi(&r.fake, r.a());
    try testing.expectEqualStrings("window:1", ui.window);
    try r.ts.horos();
    r.sink.drain();
    const first = try r.open("horos");
    try testing.expectEqualStrings("window:2", first.window);

    try r.ok(.system, .{ .gone = .{ .agent = "horos" } });
    const before = r.fake.callCount("closeWindow session:1 window:2");
    try r.ok(.user, .{ .wake_aeon = .{ .aeon = "horos" } });
    try testing.expectEqual(before + 1, r.fake.callCount("closeWindow session:1 window:2"));

    const second = try r.open("horos");
    try testing.expectEqualStrings("window:3", second.window);
    try testing.expectEqual(@as(usize, 0), r.fake.callCount("closeWindow session:1 window:3"));
    try testing.expectEqual(@as(usize, 0), r.fake.callCount("closeWindow session:1 window:1"));
}

test "boot cleanup never kills the Pleroma session or its UI tab" {
    var r: PRig = undefined;
    try r.init(null);
    defer r.deinit();
    const ui = try pleromaSessionWithUi(&r.fake, r.a());
    try r.tmp.dir.writeFile(io, .{ .sub_path = "rex-sessions.json", .data = "{\"sessions\":[{\"archon\":\"ghost\",\"session\":\"session:1\",\"label\":\"Pleroma\"},{\"archon\":\"horos\",\"session\":\"session:1\",\"label\":\"Pleroma\"}]}" });
    try r.ts.world();
    try r.ts.ok(.system, .{ .program_status = .{ .agent = "sabaoth", .status = .{ .state = .working } } });
    try r.ts.horos();
    var s = r.sink("");
    defer s.deinit();
    try s.loadSessions();
    try testing.expectEqual(@as(usize, 0), (try s.persisted(r.a())).len);
    try testing.expect(r.ts.mlog.contains("rex: the Pleroma session is never remembered"));

    var stop: std.atomic.Value(bool) = .init(false);
    s.cleanupPersisted(&stop);
    try testing.expectEqual(@as(usize, 0), r.fake.callCount("killSession"));
    const windows = try r.fake.rex().listWindows(r.a(), "session:1");
    try testing.expectEqual(@as(usize, 1), windows.len);
    try testing.expectEqualStrings(ui.window, windows[0].id);

    try testing.expect(!try s.killable(r.a(), "horos"));
    try testing.expect(try s.killable(r.a(), "ghost"));
    try testing.expectEqual(model.AgentState.working, try r.ts.hub.query(model.AgentState, r.a(), @as([]const u8, "sabaoth"), struct {
        fn f(id: []const u8, _: Allocator, st: *const State) anyerror!model.AgentState {
            return st.get(id).?.state;
        }
    }.f));
    try testing.expect(!try s.killable(r.a(), "sabaoth"));
    // A sleeping Aeon is no Archon asleep with no Familiars: his session is still not one to kill.
    try r.ts.ok(.user, .{ .sleep_aeon = .{ .aeon = "horos" } });
    try testing.expect(!try s.killable(r.a(), "horos"));
}

/// Holds the Rex sink's worker inside a FakeRex call until released.
const Hold = struct {
    entered: std.atomic.Value(bool) = .init(false),
    release: std.atomic.Value(bool) = .init(false),

    fn hold(ctx: ?*anyopaque) void {
        const g: *Hold = @ptrCast(@alignCast(ctx.?));
        g.entered.store(true, .release);
        while (!g.release.load(.acquire)) io.sleep(.fromMilliseconds(5), .awake) catch {};
    }

    fn waitEntered(g: *Hold) !void {
        var waited: u32 = 0;
        while (!g.entered.load(.acquire)) : (waited += 5) {
            if (waited > 5000) return error.Timeout;
            try io.sleep(.fromMilliseconds(5), .awake);
        }
    }
};

test "an Aeon's sleep closes the tab he had, though its close runs after a wake and a new tab" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    var gate: Hold = .{};
    defer gate.release.store(true, .release);
    _ = try pleromaSessionWithUi(&r.fake, r.a());
    try r.ts.horos();
    r.sink.drain();
    const first = try r.open("horos");
    try testing.expectEqualStrings("window:2", first.window);

    // The worker is held in his sleep's rename (its set_title), so the close_tab queues behind it
    // while he wakes and his new tab binds. Rig.ok and Rig.open would wait for the held worker.
    r.fake.onNextCall("rename", &gate, Hold.hold);
    try r.ts.ok(.user, .{ .sleep_aeon = .{ .aeon = "horos" } });
    try gate.waitEntered();
    try r.ts.ok(.user, .{ .wake_aeon = .{ .aeon = "horos" } });
    const second = try r.sink.openAgentTab(r.a(), "horos", "C:\\w", &.{"cmd"});
    r.ts.hub.drain();
    try testing.expectEqualStrings("window:3", second.window);
    try testing.expectEqual(@as(usize, 0), r.fake.callCount("closeWindow"));

    gate.release.store(true, .release);
    r.sink.drain();
    r.ts.hub.drain();
    r.sink.drain();
    try testing.expectEqual(@as(usize, 1), r.fake.callCount("closeWindow session:1 window:2"));
    try testing.expectEqual(@as(usize, 0), r.fake.callCount("closeWindow session:1 window:3"));
    try testing.expectEqual(@as(usize, 0), r.fake.callCount("closeWindow session:1 window:1"));
}

test "drainFor gives up at its limit while a Rex call holds the worker" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    var gate: Hold = .{};
    defer gate.release.store(true, .release);
    _ = try pleromaSessionWithUi(&r.fake, r.a());
    try r.ts.horos();
    r.sink.drain();
    _ = try r.open("horos");
    // His first status renames his tab: hold the worker there.
    r.fake.onNextCall("rename", &gate, Hold.hold);
    try r.ts.ok(.system, .{ .program_status = .{ .agent = "horos", .status = .{ .state = .working } } });
    try gate.waitEntered();

    const started = std.Io.Clock.awake.now(io).toMilliseconds();
    try testing.expect(!r.sink.drainFor(50));
    const took = std.Io.Clock.awake.now(io).toMilliseconds() - started;
    try testing.expect(took >= 45 and took < 2000);
    gate.release.store(true, .release);
    try testing.expect(r.sink.drainFor(5000));
    try testing.expect(r.fake.hasCall("rename session:1 window:2"));
}

test "drainFor answers false when the sink is stopping with work left" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    var gate: Hold = .{};
    defer gate.release.store(true, .release);
    _ = try pleromaSessionWithUi(&r.fake, r.a());
    try r.ts.horos();
    r.sink.drain();
    _ = try r.open("horos");
    // His first status renames his tab: hold the worker there, with his next title queued behind it.
    r.fake.onNextCall("rename", &gate, Hold.hold);
    try r.ts.ok(.system, .{ .program_status = .{ .agent = "horos", .status = .{ .state = .working } } });
    try gate.waitEntered();
    try r.ts.ok(.system, .{ .program_status = .{ .agent = "horos", .status = .{ .state = .idle } } });
    r.sink.requestStop();

    const started = std.Io.Clock.awake.now(io).toMilliseconds();
    try testing.expect(!r.sink.drainFor(5000));
    try testing.expect(std.Io.Clock.awake.now(io).toMilliseconds() - started < 1000);
}

test "an Aeon's sleep closes the tab he had, though its close runs after a wake and before his new tab" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    var gate: Hold = .{};
    defer gate.release.store(true, .release);
    _ = try pleromaSessionWithUi(&r.fake, r.a());
    try r.ts.horos();
    r.sink.drain();
    const first = try r.open("horos");
    try testing.expectEqualStrings("window:2", first.window);

    // The worker is held in his sleep's rename (its set_title), so the close_tab queues behind it
    // while he wakes, and the wake's launched clears his binding. Rig.ok would wait for the held worker.
    r.fake.onNextCall("rename", &gate, Hold.hold);
    try r.ts.ok(.user, .{ .sleep_aeon = .{ .aeon = "horos" } });
    try gate.waitEntered();
    try r.ts.ok(.user, .{ .wake_aeon = .{ .aeon = "horos" } });
    try testing.expect((try r.rexBlock("horos")) == null);
    try testing.expectEqual(@as(usize, 0), r.fake.callCount("closeWindow"));

    // The close runs before his new tab opens: it closes the old tab by the ids it carries.
    gate.release.store(true, .release);
    r.sink.drain();
    r.ts.hub.drain();
    r.sink.drain();
    try testing.expectEqual(@as(usize, 1), r.fake.callCount("closeWindow session:1 window:2"));

    const second = try r.open("horos");
    try testing.expectEqualStrings("window:3", second.window);
    r.sink.drain();
    r.ts.hub.drain();
    r.sink.drain();
    try testing.expectEqual(@as(usize, 1), r.fake.callCount("closeWindow session:1 window:2"));
    try testing.expectEqual(@as(usize, 0), r.fake.callCount("closeWindow session:1 window:3"));
    try testing.expectEqual(@as(usize, 0), r.fake.callCount("closeWindow session:1 window:1"));
}
