const std = @import("std");
const events = @import("events.zig");
const rt = @import("../rt.zig");

const testing = std.testing;

fn statusLine(buf: []u8, state: []const u8, extra: []const u8) ![]const u8 {
    return std.fmt.bufPrint(buf,
        \\{{"type":"session_event","payload":{{"session_id":"S","event":{{"type":"block_event","payload":{{"block_id":"B","creator_name":"com.superlogical.terminal","name":"program_status_changed","payload":{{"id":"","record":{{"state":"{s}","app":"pleroma"{s}}},"reason":"report"}}}}}}}}}}
    , .{ state, extra });
}

test "the fixture parses to the expected events" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const data = try std.Io.Dir.cwd().readFileAlloc(rt.io(), "test/fixtures/rex/events.jsonl", arena, .limited(1 << 20));
    var status: usize = 0;
    var block_closed: usize = 0;
    var window_closed: usize = 0;
    var destroyed: usize = 0;
    var other: usize = 0;
    var states: [4]@import("../core/model.zig").ProgramState = undefined;
    var kinds: [4]?@import("../core/model.zig").ProgramKind = undefined;
    var it = std.mem.splitScalar(u8, data, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, "\r ");
        if (line.len == 0) continue;
        switch (events.parse(arena, line)) {
            .status => |s| {
                if (status < 4) {
                    states[status] = s.status.state;
                    kinds[status] = s.status.kind;
                }
                status += 1;
            },
            .block_closed => block_closed += 1,
            .window_closed => window_closed += 1,
            .session_destroyed => destroyed += 1,
            .other => other += 1,
        }
    }
    try testing.expectEqual(@as(usize, 4), status);
    try testing.expectEqual(@as(usize, 2), block_closed);
    try testing.expectEqual(@as(usize, 1), window_closed);
    try testing.expectEqual(@as(usize, 1), destroyed);
    try testing.expectEqual(@as(usize, 51), other);
    try testing.expectEqual(.working, states[0]);
    try testing.expectEqual(.blocked, states[1]);
    try testing.expectEqual(@as(?@import("../core/model.zig").ProgramKind, .question), kinds[1]);
    try testing.expectEqual(.idle, states[2]);
    try testing.expectEqual(.done, states[3]);
}

test "lines it can't use are other" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expect(events.parse(arena, "not json") == .other);
    try testing.expect(events.parse(arena, "{}") == .other);
    try testing.expect(events.parse(arena, "{\"type\":\"session_event\"}") == .other);
    var buf: [512]u8 = undefined;
    try testing.expect(events.parse(arena, try statusLine(&buf, "sleepy", "")) == .other);
    switch (events.parse(arena, try statusLine(&buf, "blocked", ",\"kind\":\"weird\""))) {
        .status => |s| {
            try testing.expectEqual(.blocked, s.status.state);
            try testing.expect(s.status.kind == null);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "a status keeps its msg" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var buf: [512]u8 = undefined;
    switch (events.parse(arena, try statusLine(&buf, "blocked", ",\"kind\":\"permission\",\"msg\":\"approve Write: x\""))) {
        .status => |s| {
            try testing.expectEqualStrings("S", s.session);
            try testing.expectEqualStrings("B", s.block);
            try testing.expectEqualStrings("approve Write: x", s.status.msg);
            try testing.expectEqual(@as(?@import("../core/model.zig").ProgramKind, .permission), s.status.kind);
        },
        else => return error.TestUnexpectedResult,
    }
}
