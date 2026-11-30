const std = @import("std");
const board = @import("board.zig");

const testing = std.testing;

test "set reports only changes" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var b = board.Board.init(testing.allocator);
    defer b.deinit();
    try testing.expect(try b.set("b1", .{ .state = .working, .msg = "w" }, 100));
    try testing.expect(!try b.set("b1", .{ .state = .working, .msg = "w" }, 200));
    try testing.expectEqual(@as(i64, 100), (try b.get(arena, "b1")).?.since_ms);
    try testing.expect(try b.set("b1", .{ .state = .working, .msg = "other" }, 300));
    const e = (try b.get(arena, "b1")).?;
    try testing.expectEqual(@as(i64, 300), e.since_ms);
    try testing.expectEqualStrings("other", e.status.msg);
    try testing.expect(try b.set("b1", .{ .state = .blocked, .kind = .question, .msg = "other" }, 400));
    try testing.expect(try b.set("b1", .{ .state = .blocked, .kind = .permission, .msg = "other" }, 500));
    try testing.expect((try b.get(arena, "nope")) == null);
}

test "takeUnforwarded hands a status out once" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var b = board.Board.init(testing.allocator);
    defer b.deinit();
    _ = try b.set("b1", .{ .state = .done, .msg = "m" }, 1);
    const first = (try b.takeUnforwarded(arena, "b1")).?;
    try testing.expectEqual(.done, first.state);
    try testing.expectEqualStrings("m", first.msg);
    try testing.expect((try b.takeUnforwarded(arena, "b1")) == null);
    try testing.expect((try b.get(arena, "b1")).?.forwarded);
    _ = try b.set("b1", .{ .state = .idle }, 2);
    try testing.expectEqual(.idle, (try b.takeUnforwarded(arena, "b1")).?.state);
    try testing.expect((try b.takeUnforwarded(arena, "missing")) == null);
}

test "markAllUnforwarded makes statuses sendable again" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var b = board.Board.init(testing.allocator);
    defer b.deinit();
    _ = try b.set("b1", .{ .state = .done }, 1);
    _ = try b.set("b2", .{ .state = .idle }, 1);
    _ = try b.takeUnforwarded(arena, "b1");
    _ = try b.takeUnforwarded(arena, "b2");
    b.markAllUnforwarded();
    try testing.expect((try b.takeUnforwarded(arena, "b1")) != null);
    try testing.expect((try b.takeUnforwarded(arena, "b2")) != null);
    b.remove("b1");
    try testing.expect((try b.get(arena, "b1")) == null);
}

test "isWorking is true only for a working entry" {
    try testing.expect(!board.isWorking(null));
    try testing.expect(board.isWorking(.{ .status = .{ .state = .working }, .since_ms = 0, .forwarded = true }));
    try testing.expect(!board.isWorking(.{ .status = .{ .state = .idle }, .since_ms = 0, .forwarded = true }));
}

fn setMany(b: *board.Board, thread: usize) void {
    var key: [32]u8 = undefined;
    for (0..100) |i| {
        const k = std.fmt.bufPrint(&key, "t{d}-b{d}", .{ thread, i }) catch unreachable;
        _ = b.set(k, .{ .state = .working }, 1) catch unreachable;
        _ = b.set(k, .{ .state = .done, .msg = "end" }, 2) catch unreachable;
    }
}

test "concurrent sets keep every block" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var b = board.Board.init(testing.allocator);
    defer b.deinit();
    var threads: [4]std.Thread = undefined;
    for (&threads, 0..) |*t, n| t.* = try std.Thread.spawn(.{}, setMany, .{ &b, n });
    for (threads) |t| t.join();
    var key: [32]u8 = undefined;
    for (0..4) |n| for (0..100) |i| {
        const k = try std.fmt.bufPrint(&key, "t{d}-b{d}", .{ n, i });
        const e = (try b.get(arena, k)).?;
        try testing.expectEqual(.done, e.status.state);
        try testing.expectEqualStrings("end", e.status.msg);
    };
}
