//! Tests for replay.zig: the Codex replay, from strokes to balance.

const std = @import("std");
const types = @import("types.zig");
const square = @import("square.zig");
const replay = @import("replay.zig");

const testing = std.testing;
const Cell = types.Cell;

test "valueFor is (ordinal mod n^2) + 1" {
    try testing.expectEqual(@as(u8, 1), replay.valueFor(3, 0));
    try testing.expectEqual(@as(u8, 9), replay.valueFor(3, 8));
    try testing.expectEqual(@as(u8, 1), replay.valueFor(3, 9));
    try testing.expectEqual(@as(u8, 5), replay.valueFor(3, 13));
    try testing.expectEqual(@as(u8, 81), replay.valueFor(9, 80));
    try testing.expectEqual(@as(u8, 1), replay.valueFor(9, 81 * 1000));
}

test "cellFor places contract K's strokes" {
    // test/fixtures/kamea/contract-k.json: ordinals 0..4 on Saturn turned r90.
    const sq = square.apply(square.agrippa(3), .r90);
    const want = [_]Cell{ .{ .row = 1, .col = 0 }, .{ .row = 2, .col = 2 }, .{ .row = 0, .col = 1 }, .{ .row = 0, .col = 2 }, .{ .row = 1, .col = 1 } };
    for (want, 0..) |c, i| try testing.expectEqual(c, replay.cellFor(sq, i));
    // Ordinal 9 wraps back onto value 1.
    try testing.expectEqual(want[0], replay.cellFor(sq, 9));
}

test "weights: result 2, decision 1, files 1, the rest 0" {
    try testing.expectEqual(@as(u32, 2), replay.weight("result"));
    try testing.expectEqual(@as(u32, 1), replay.weight("decision"));
    try testing.expectEqual(@as(u32, 1), replay.weight("files"));
    for ([_][]const u8{ "note", "checkpoint", "genesis", "oracle", "later", "" }) |k| try testing.expectEqual(@as(u32, 0), replay.weight(k));
}

test "balance of contract K's five strokes" {
    const sq = square.apply(square.agrippa(3), .r90);
    const b = replay.balance(sq, &.{ "genesis", "decision", "note", "result", "oracle" });
    try testing.expectEqualSlices(u32, &.{ 2, 0, 1, 0, 0, 0, 0, 0, 0 }, &b.rows);
    try testing.expectEqualSlices(u32, &.{ 0, 0, 3, 0, 0, 0, 0, 0, 0 }, &b.cols);
    try testing.expectEqual(@as(f64, 0.4), b.harmony);
    try testing.expectEqual(replay.Word.harmonic, b.word);
}

test "no entries: zero harmony, forming, no NaN" {
    const b = replay.balance(square.agrippa(5), &.{});
    try testing.expectEqual(@as(f64, 0), b.harmony);
    try testing.expect(!std.math.isNan(b.harmony));
    try testing.expectEqual(replay.Word.forming, b.word);
    for (b.rows) |w| try testing.expectEqual(@as(u32, 0), w);
}

test "fewer than n entries is forming, whatever they are" {
    const b = replay.balance(square.agrippa(4), &.{ "result", "result", "result" });
    try testing.expectEqual(replay.Word.forming, b.word);
    try testing.expectEqual(@as(f64, 1), b.harmony);
    const b4 = replay.balance(square.agrippa(4), &.{ "result", "result", "result", "result" });
    try testing.expectEqual(replay.Word.harmonic, b4.word);
}

test "rows and columns weigh only the last n^2 entries" {
    // 3 results, then 9 notes: the results fall out of the window.
    const notes: [9][]const u8 = @splat("note");
    const kinds = [_][]const u8{ "result", "result", "result" } ++ notes;
    const b = replay.balance(square.agrippa(3), &kinds);
    for (b.rows) |w| try testing.expectEqual(@as(u32, 0), w);
    for (b.cols) |w| try testing.expectEqual(@as(u32, 0), w);
    try testing.expectEqual(@as(f64, 0), b.harmony);
    try testing.expectEqual(replay.Word.thrashing, b.word);
}

test "a full window of results weighs 2n per line" {
    for (types.min_order..types.max_order + 1) |ni| {
        const n: u8 = @intCast(ni);
        var kinds: [types.max_cells + 5][]const u8 = undefined;
        const total = @as(usize, n) * n + 5;
        for (kinds[0..total]) |*k| k.* = "result";
        const b = replay.balance(square.agrippa(n), kinds[0..total]);
        for (0..types.max_order) |i| {
            const want: u32 = if (i < n) 2 * @as(u32, n) else 0;
            try testing.expectEqual(want, b.rows[i]);
            try testing.expectEqual(want, b.cols[i]);
        }
        try testing.expectEqual(replay.Word.harmonic, b.word);
    }
}

test "the window keeps absolute ordinals" {
    // 10 entries on a 3-square: the window is ordinals 1..9, so the result at
    // ordinal 9 lands on value 1 and the one at ordinal 0 is dropped.
    const sq = square.agrippa(3); // value 1 at row 2 col 1; value 2 at row 0 col 2
    var kinds: [10][]const u8 = @splat("note");
    kinds[0] = "result";
    kinds[9] = "result";
    kinds[1] = "decision";
    const b = replay.balance(sq, &kinds);
    try testing.expectEqualSlices(u32, &.{ 1, 0, 2 }, b.rows[0..3]);
    try testing.expectEqualSlices(u32, &.{ 0, 2, 1 }, b.cols[0..3]);
}

test "harmony counts the last 2n entries: harmonic, drifting, thrashing" {
    const sq = square.agrippa(5); // 2n = 10
    var kinds: [14][]const u8 = @splat("note");
    // 4 decisions in the first 4 entries fall outside the last 10.
    for (kinds[0..4]) |*k| k.* = "decision";
    try testing.expectEqual(replay.Word.thrashing, replay.balance(sq, &kinds).word);
    kinds[13] = "files"; // 1 of 10
    try testing.expectEqual(replay.Word.thrashing, replay.balance(sq, &kinds).word);
    kinds[12] = "result"; // 2 of 10
    var b = replay.balance(sq, &kinds);
    try testing.expectEqual(@as(f64, 0.2), b.harmony);
    try testing.expectEqual(replay.Word.drifting, b.word);
    kinds[11] = "decision"; // 3 of 10
    try testing.expectEqual(replay.Word.drifting, replay.balance(sq, &kinds).word);
    kinds[10] = "result"; // 4 of 10: exactly 0.4
    b = replay.balance(sq, &kinds);
    try testing.expectEqual(@as(f64, 0.4), b.harmony);
    try testing.expectEqual(replay.Word.harmonic, b.word);
}

test "a new Archon with only genesis, oracle and a few notes is forming, not thrashing" {
    const sq = square.agrippa(3);
    try testing.expectEqual(replay.Word.forming, replay.balance(sq, &.{ "genesis", "note", "note" }).word);
    try testing.expectEqual(replay.Word.forming, replay.balance(sq, &.{ "genesis", "oracle", "oracle", "oracle", "note", "note" }).word);
    // Once it has n entries of its own, the harmony counts as before.
    try testing.expectEqual(replay.Word.thrashing, replay.balance(sq, &.{ "genesis", "note", "note", "note" }).word);
}

test "AgentKind tags" {
    try testing.expectEqualStrings("archon", @tagName(replay.AgentKind.archon));
    try testing.expectEqualStrings("claude", @tagName(replay.AgentKind.claude));
    try testing.expectEqualStrings("custom", @tagName(replay.AgentKind.custom));
}
