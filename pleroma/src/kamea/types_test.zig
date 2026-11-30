const std = @import("std");
const types = @import("types.zig");
const model = @import("../core/model.zig");

const testing = std.testing;

test "orderFor follows the pool: Ialdabaoth 3 to Horaios 9" {
    try testing.expectEqual(@as(?u8, 3), types.orderFor("Ialdabaoth"));
    try testing.expectEqual(@as(?u8, 4), types.orderFor("iao"));
    try testing.expectEqual(@as(?u8, 9), types.orderFor("HORAIOS"));
    try testing.expectEqual(@as(?u8, null), types.orderFor("Abraxas"));
    for (model.archon_pool, 0..) |p, i| try testing.expectEqual(@as(?u8, @intCast(3 + i)), types.orderFor(p));
}

test "magic constants of the seven planetary squares" {
    const want = [_]u32{ 15, 34, 65, 111, 175, 260, 369 };
    for (want, 3..) |m, n| try testing.expectEqual(m, types.magic(@intCast(n)));
    try testing.expectEqual(types.Planet.saturn, types.planetFor(3));
    try testing.expectEqual(types.Planet.moon, types.planetFor(9));
}

test "Line.cells, contains and all" {
    var buf: [types.max_order]types.Cell = undefined;
    const anti_line: types.Line = .anti;
    const diag_line: types.Line = .diag;
    const anti = anti_line.cells(3, &buf);
    try testing.expectEqual(@as(usize, 3), anti.len);
    try testing.expectEqual(types.Cell{ .row = 0, .col = 2 }, anti[0]);
    try testing.expectEqual(types.Cell{ .row = 2, .col = 0 }, anti[2]);
    const row: types.Line = .{ .row = 1 };
    for (row.cells(4, &buf)) |c| try testing.expect(row.contains(4, c));
    try testing.expect(!diag_line.contains(4, .{ .row = 0, .col = 1 }));
    var lines: [2 * types.max_order + 2]types.Line = undefined;
    try testing.expectEqual(@as(usize, 20), types.Line.all(9, &lines).len);
    var nb: [16]u8 = undefined;
    try testing.expectEqualStrings("row 2", row.name(&nb));
    try testing.expectEqualStrings("anti-diagonal", anti_line.name(&nb));
}

test "Cell index round-trips" {
    for (0..81) |i| try testing.expectEqual(i, types.Cell.fromIndex(i, 9).index(9));
}

test "FixedEntropy wraps and keeps its provenance" {
    var f: types.FixedEntropy = .{ .bytes = &.{ 1, 2, 3 }, .provenance = .os_fallback };
    var out: [5]u8 = undefined;
    try testing.expectEqual(types.Provenance.os_fallback, f.entropy().draw(&out));
    try testing.expectEqualSlices(u8, &.{ 1, 2, 3, 1, 2 }, &out);
}
