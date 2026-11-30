const std = @import("std");
const osc = @import("osc7501.zig");

const testing = std.testing;

test "osc blocked question" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const s = try osc.format(arena.allocator(), .{ .state = .blocked, .kind = .question, .msg = "hi" });
    try testing.expectEqualStrings("\x1b]7501;state=blocked:kind=question:app=pleroma:msg=aGk=\x1b\\", s);
}

test "osc idle without app" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const s = try osc.format(arena.allocator(), .{ .state = .idle, .app = null });
    try testing.expectEqualStrings("\x1b]7501;state=idle\x1b\\", s);
}

test "osc rejects control chars in msg" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(error.ControlCharacter, osc.format(arena.allocator(), .{ .state = .working, .msg = "a\nb" }));
    try testing.expectError(error.ControlCharacter, osc.format(arena.allocator(), .{ .state = .working, .msg = "a\x7fb" }));
}

test "osc emits every field in order" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const s = try osc.format(arena.allocator(), .{ .state = .@"error", .kind = .auth, .app = "x", .id = "a1", .msg = "\u{e9}" });
    try testing.expectEqualStrings("\x1b]7501;state=error:kind=auth:app=x:id=a1:msg=w6k=\x1b\\", s);
}

test "osc rejects separators and control chars in app and id" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectError(error.ReservedCharacter, osc.format(a, .{ .state = .idle, .id = "a:b" }));
    try testing.expectError(error.ReservedCharacter, osc.format(a, .{ .state = .idle, .app = "a;b" }));
    try testing.expectError(error.ControlCharacter, osc.format(a, .{ .state = .idle, .app = "a\x1bb" }));
    try testing.expectError(error.ControlCharacter, osc.format(a, .{ .state = .idle, .id = "a\x07" }));
}

test "--hold-ms parses" {
    const a = try osc.parseArgs(&.{ "--state", "blocked", "--kind", "permission", "--msg", "live", "--hold-ms", "8000" });
    try testing.expectEqual(osc.State.blocked, a.report.state);
    try testing.expectEqual(@as(u32, 8000), a.hold_ms);
    try testing.expectEqual(@as(u32, 0), (try osc.parseArgs(&.{ "--state", "idle" })).hold_ms);
    try testing.expectError(error.Usage, osc.parseArgs(&.{ "--state", "idle", "--hold-ms", "soon" }));
    try testing.expectError(error.Usage, osc.parseArgs(&.{"--kind"}));
}
