//! Tests for rex/jump.zig: jumping to an agent's tab on a FakeRex.

const std = @import("std");
const core = @import("../core/core.zig");
const model = @import("../core/model.zig");
const state_mod = @import("../core/state.zig");
const testkit = @import("../server/testkit.zig");
const board_mod = @import("board.zig");
const fake_mod = @import("fake.zig");
const api = @import("../server/api.zig");
const jump = @import("jump.zig");

const testing = std.testing;
const gpa = testing.allocator;
const Allocator = std.mem.Allocator;
const State = state_mod.State;
const FakeRex = fake_mod.FakeRex;

const apps = [_]@import("rex.zig").AppClient{.{ .id = "client:7", .label = "Rex", .sessions = &.{"session:1"} }};

const Fixture = struct {
    ts: testkit.TestServer = undefined,
    fake: FakeRex = undefined,
    arena_state: std.heap.ArenaAllocator = undefined,
    rj: jump.RexJumper = undefined,
    window: []const u8 = "",

    /// Starts in place: a session, and fix-auth bound to a tab in it.
    fn start(self: *Fixture) !void {
        try self.ts.start();
        try self.ts.world();
        self.fake = FakeRex.init(gpa);
        self.arena_state = std.heap.ArenaAllocator.init(gpa);
        const arena = self.arena_state.allocator();
        const s = try self.fake.rex().newSession(arena, "Sabaoth");
        const tab = try self.fake.rex().openTab(arena, s.session, "fix-auth", "C:\\w", &.{"claude"});
        try self.ts.ok(.system, .{ .bind_rex = .{ .agent = "sabaoth/fix-auth", .session_id = s.session, .window_id = tab.window, .block_id = tab.block } });
        self.window = tab.window;
        self.rj = .{ .hub = &self.ts.hub, .rex = self.fake.rex(), .logger = self.ts.mlog.log() };
    }

    fn stop(self: *Fixture) void {
        self.arena_state.deinit();
        self.fake.deinit();
        self.ts.stop();
    }

    fn go(self: *Fixture, target: api.JumpTarget) !api.JumpResult {
        const j = self.rj.jumper();
        return j.jumpFn.?(j.ctx, self.arena_state.allocator(), &self.ts.hub, target);
    }
};

test "select shows the tab" {
    var f: Fixture = .{};
    try f.start();
    defer f.stop();
    f.fake.setApps(&apps);
    const r = try f.go(.{ .agent = "sabaoth/fix-auth" });
    try testing.expect(r.jumped);
    try testing.expectEqualStrings("session:1", r.session.?);
    try testing.expectEqualStrings("Showing fix-auth's tab.", r.message);
    const want = try std.fmt.allocPrint(f.arena_state.allocator(), "select client:7 session:1 {s}", .{f.window});
    try testing.expect(f.fake.hasCall(want));
}

test "a failed select focuses the tab and says why" {
    var f: Fixture = .{};
    try f.start();
    defer f.stop();
    f.fake.setApps(&apps);
    f.fake.setSelectFails(true);
    const r = try f.go(.{ .agent = "sabaoth/fix-auth" });
    try testing.expect(!r.jumped);
    try testing.expectEqualStrings("session:1", r.session.?);
    try testing.expect(std.mem.find(u8, r.message, "Remote Control") != null);
    try testing.expectEqualStrings("Rex didn't switch to it. Turn on Remote Control in Rex's settings to jump straight there. fix-auth's tab is now active in session Sabaoth.", r.message);
    const want = try std.fmt.allocPrint(f.arena_state.allocator(), "focusWindow session:1 {s}", .{f.window});
    try testing.expect(f.fake.hasCall(want));
}

test "without the app it names the session" {
    var f: Fixture = .{};
    try f.start();
    defer f.stop();
    const r = try f.go(.{ .agent = "sabaoth/fix-auth" });
    try testing.expect(!r.jumped);
    try testing.expectEqualStrings("session:1", r.session.?);
    try testing.expectEqualStrings("Rex's app isn't open. fix-auth's tab is in session Sabaoth.", r.message);
    try testing.expectEqual(@as(usize, 0), f.fake.callCount("select"));
    try testing.expectEqual(@as(usize, 1), f.fake.callCount("focusWindow"));
}

test "an unbound agent has no tab yet" {
    var f: Fixture = .{};
    try f.start();
    defer f.stop();
    const r = try f.go(.{ .agent = "sabaoth/tests" });
    try testing.expect(!r.jumped);
    try testing.expect(r.session == null);
    try testing.expectEqualStrings("tests has no tab yet.", r.message);
    const none = try f.go(.{ .agent = "sabaoth/nope" });
    try testing.expectEqualStrings("No agent sabaoth/nope.", none.message);
    const no_ask = try f.go(.{ .ask = 99 });
    try testing.expectEqualStrings("No ask 99.", no_ask.message);
    try testing.expect(!none.jumped and none.session == null and !no_ask.jumped and no_ask.session == null);
    try testing.expectEqual(@as(usize, 0), f.fake.callCount("focusWindow"));
}

test "Rex errors become messages, not errors" {
    var f: Fixture = .{};
    try f.start();
    defer f.stop();

    // appClients failing counts as no app.
    f.fake.failNext("appClients", error.RexFailed);
    const a = try f.go(.{ .agent = "sabaoth/fix-auth" });
    try testing.expect(!a.jumped);
    try testing.expectEqualStrings("Rex's app isn't open. fix-auth's tab is in session Sabaoth.", a.message);

    // sessionInfo failing names the session by its id.
    f.fake.failNext("sessionInfo", error.RexFailed);
    const b = try f.go(.{ .agent = "sabaoth/fix-auth" });
    try testing.expect(!b.jumped);
    try testing.expectEqualStrings("Rex's app isn't open. fix-auth's tab is in session session:1.", b.message);

    // focusWindow failing.
    f.fake.failNext("focusWindow", error.RexFailed);
    const c = try f.go(.{ .agent = "sabaoth/fix-auth" });
    try testing.expect(!c.jumped);
    try testing.expectEqualStrings("fix-auth's tab couldn't be focused. It is in session Sabaoth.", c.message);

    // A session Rex no longer has: the tab is gone.
    try f.fake.rex().killSession(f.arena_state.allocator(), "session:1");
    const d = try f.go(.{ .agent = "sabaoth/fix-auth" });
    try testing.expect(!d.jumped);
    try testing.expectEqualStrings("fix-auth's tab is gone.", d.message);
}

test "an ask jumps to its agent" {
    var f: Fixture = .{};
    try f.start();
    defer f.stop();
    f.fake.setApps(&apps);
    try f.ts.ok(.system, .{ .program_status = .{ .agent = "sabaoth/fix-auth", .status = .{ .state = .blocked, .kind = .permission } } });
    const seq = try f.ts.hub.query(u64, f.arena_state.allocator(), {}, struct {
        fn q(_: void, a: Allocator, st: *const State) anyerror!u64 {
            const open = try st.openAsks(a);
            return open[0].seq;
        }
    }.q);
    const r = try f.go(.{ .ask = seq });
    try testing.expect(r.jumped);
    const want = try std.fmt.allocPrint(f.arena_state.allocator(), "select client:7 session:1 {s}", .{f.window});
    try testing.expect(f.fake.hasCall(want));
}
