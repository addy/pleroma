const std = @import("std");
const rex = @import("rex.zig");
const FakeRex = @import("fake.zig").FakeRex;

const testing = std.testing;

test "a Rex value forwards to its implementation" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake = FakeRex.init(testing.allocator);
    defer fake.deinit();
    const r = fake.rex();

    const s = try r.newSession(arena, "Archon Ada");
    try testing.expectEqualStrings("session:1", s.session);
    try testing.expectEqualStrings("window:1.0", s.initial_window.?);
    try testing.expect(fake.hasCall("newSession Archon Ada"));

    const t1 = try r.openTab(arena, s.session, "Fam", "C:/w", &.{ "claude", "--x" });
    const t2 = try r.openTab(arena, s.session, "Fam2", "C:/w", &.{"claude"});
    try testing.expectEqualStrings("window:1", t1.window);
    try testing.expectEqualStrings("block:1", t1.block);
    try testing.expectEqualStrings("window:2", t2.window);
    try testing.expectEqualStrings("block:2", t2.block);
    try testing.expect(fake.hasCall("openTab session:1 Fam C:/w claude --x"));
    try testing.expectEqual(@as(usize, 2), fake.callCount("openTab"));

    try r.rename(arena, s.session, t1.window, "New");
    try testing.expect(fake.hasCall("rename session:1 window:1 New"));
    try testing.expect(try r.processAlive(arena, s.session, t1.block));

    try r.closeWindow(arena, s.session, t1.window);
    try testing.expect(fake.hasCall("closeWindow session:1 window:1"));
    try testing.expectError(error.NotFound, r.processAlive(arena, s.session, t1.block));
    try testing.expect(try r.processAlive(arena, s.session, t2.block));

    fake.setStatus(t2.block, .{ .record = .{ .state = .working } });
    const st = try r.programStatus(arena, s.session, t2.block);
    try testing.expectEqual(@import("../core/model.zig").ProgramState.working, st.record.state);

    fake.failNext("typeLine", error.RexFailed);
    try testing.expectError(error.RexFailed, r.typeLine(arena, s.session, t2.block, "hi"));
    try r.typeLine(arena, s.session, t2.block, "hi");

    try r.killSession(arena, s.session);
    try testing.expectError(error.NotFound, r.sessionInfo(arena, s.session));
    try testing.expectError(error.NotFound, r.processAlive(arena, s.session, t2.block));
}
