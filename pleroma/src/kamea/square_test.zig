//! Tests for square.zig: Agrippa's seven planetary squares, verification,
//! the 8 dihedral transforms and number walks.
//!
//! The seven tables below are copied from the Wikipedia article "Magic square",
//! section "Europe after 15th century", which transcribes the planetary squares
//! of Agrippa's De occulta philosophia, Book II, chapter 22:
//! https://en.wikipedia.org/wiki/Magic_square
//! (Peterson's transcription at https://www.esotericarchives.com/agrippa/agripp2b.htm
//! has the same chapter but prints the tables only as images.)

const std = @import("std");
const types = @import("types.zig");
const square = @import("square.zig");

const testing = std.testing;
const Square = square.Square;
const Transform = square.Transform;
const Cell = types.Cell;

/// Agrippa's tables, row-major, Saturn (3) to Moon (9), as the cited source prints them.
const tables = [7][]const u8{
    // Saturn
    &.{ 4, 9, 2, 3, 5, 7, 8, 1, 6 },
    // Jupiter
    &.{ 4, 14, 15, 1, 9, 7, 6, 12, 5, 11, 10, 8, 16, 2, 3, 13 },
    // Mars
    &.{
        11, 24, 7,  20, 3,
        4,  12, 25, 8,  16,
        17, 5,  13, 21, 9,
        10, 18, 1,  14, 22,
        23, 6,  19, 2,  15,
    },
    // Sun
    &.{
        6,  32, 3,  34, 35, 1,
        7,  11, 27, 28, 8,  30,
        19, 14, 16, 15, 23, 24,
        18, 20, 22, 21, 17, 13,
        25, 29, 10, 9,  26, 12,
        36, 5,  33, 4,  2,  31,
    },
    // Venus
    &.{
        22, 47, 16, 41, 10, 35, 4,
        5,  23, 48, 17, 42, 11, 29,
        30, 6,  24, 49, 18, 36, 12,
        13, 31, 7,  25, 43, 19, 37,
        38, 14, 32, 1,  26, 44, 20,
        21, 39, 8,  33, 2,  27, 45,
        46, 15, 40, 9,  34, 3,  28,
    },
    // Mercury
    &.{
        8,  58, 59, 5,  4,  62, 63, 1,
        49, 15, 14, 52, 53, 11, 10, 56,
        41, 23, 22, 44, 45, 19, 18, 48,
        32, 34, 35, 29, 28, 38, 39, 25,
        40, 26, 27, 37, 36, 30, 31, 33,
        17, 47, 46, 20, 21, 43, 42, 24,
        9,  55, 54, 12, 13, 51, 50, 16,
        64, 2,  3,  61, 60, 6,  7,  57,
    },
    // Moon
    &.{
        37, 78, 29, 70, 21, 62, 13, 54, 5,
        6,  38, 79, 30, 71, 22, 63, 14, 46,
        47, 7,  39, 80, 31, 72, 23, 55, 15,
        16, 48, 8,  40, 81, 32, 64, 24, 56,
        57, 17, 49, 9,  41, 73, 33, 65, 25,
        26, 58, 18, 50, 1,  42, 74, 34, 66,
        67, 27, 59, 10, 51, 2,  43, 75, 35,
        36, 68, 19, 60, 11, 52, 3,  44, 76,
        77, 28, 69, 20, 61, 12, 53, 4,  45,
    },
};

fn table(n: u8) []const u8 {
    return tables[n - types.min_order];
}

fn fromTable(n: u8) Square {
    var sq: Square = .{ .n = n };
    @memcpy(sq.cells[0 .. @as(usize, n) * n], table(n));
    return sq;
}

fn expectCells(want: []const u8, sq: Square) !void {
    try testing.expectEqualSlices(u8, want, sq.cells[0 .. @as(usize, sq.n) * sq.n]);
}

test "the cited tables are magic squares" {
    for (types.min_order..types.max_order + 1) |ni| {
        const n: u8 = @intCast(ni);
        try testing.expectEqual(@as(usize, n) * n, table(n).len);
        try testing.expect(square.verify(fromTable(n)));
    }
}

test "agrippa(n) is Agrippa's table for every planet" {
    for (types.min_order..types.max_order + 1) |ni| {
        const n: u8 = @intCast(ni);
        const sq = square.agrippa(n);
        try testing.expectEqual(n, sq.n);
        try expectCells(table(n), sq);
        try testing.expect(square.verify(sq));
        // The unused tail stays zero, so whole squares compare equal.
        for (sq.cells[@as(usize, n) * n ..]) |v| try testing.expectEqual(@as(u8, 0), v);
        try testing.expect(sq.eql(fromTable(n)));
    }
}

test "the odd orders come from Agrippa's stepping method" {
    for ([_]u8{ 3, 5, 7, 9 }) |n| try expectCells(table(n), square.stepping(n));
}

test "orders 4 and 8 come from the diagonal-complement method" {
    for ([_]u8{ 4, 8 }) |n| try expectCells(table(n), square.diagonalComplement(n));
}

test "LUX builds a magic 6 that is not Agrippa's Sun" {
    const lux = square.lux(6);
    try testing.expect(square.verify(lux));
    try testing.expect(!lux.eql(square.agrippa(6)));
}

test "get reads row-major" {
    const mars = square.agrippa(5);
    try testing.expectEqual(@as(u8, 11), mars.get(0, 0));
    try testing.expectEqual(@as(u8, 3), mars.get(0, 4));
    try testing.expectEqual(@as(u8, 1), mars.get(3, 2));
    try testing.expectEqual(@as(u8, 15), mars.get(4, 4));
}

test "verify rejects broken squares" {
    var sq = square.agrippa(3);
    std.mem.swap(u8, &sq.cells[0], &sq.cells[1]);
    try testing.expect(!square.verify(sq)); // rows still hold 1..9, but sums break
    var dup = square.agrippa(4);
    dup.cells[0] = dup.cells[1];
    try testing.expect(!square.verify(dup));
    var zero = square.agrippa(5);
    zero.cells[3] = 0;
    try testing.expect(!square.verify(zero));
    var big = square.agrippa(3);
    big.cells[4] = 10;
    try testing.expect(!square.verify(big));
    try testing.expect(!square.verify(.{ .n = 2 }));
    try testing.expect(!square.verify(.{ .n = 10 }));
    // A Latin-style square with the right sums but repeated entries.
    var rep: Square = .{ .n = 3 };
    @memcpy(rep.cells[0..9], &[_]u8{ 5, 5, 5, 5, 5, 5, 5, 5, 5 });
    try testing.expect(!square.verify(rep));
}

test "transform ids follow the contract: byte & 7" {
    const want = [_]Transform{ .id, .r90, .r180, .r270, .mirror_h, .mirror_v, .transpose, .anti_transpose };
    for (want, 0..) |t, i| {
        try testing.expectEqual(@as(u3, @intCast(i)), @intFromEnum(t));
        try testing.expectEqual(t, square.fromByte(@intCast(i + 8 * (i % 3))));
    }
    try testing.expectEqualStrings("r90", square.transformName(.r90));
    try testing.expectEqualStrings("anti_transpose", square.transformName(.anti_transpose));
    try testing.expectEqualStrings("id", square.transformName(.id));
}

test "r90 of Saturn is contract K's square" {
    // test/fixtures/kamea/contract-k.json: transform {id 1, "r90"}.
    try expectCells(&.{ 8, 3, 4, 1, 5, 9, 6, 7, 2 }, square.apply(square.agrippa(3), .r90));
}

test "each transform moves the cells as named" {
    const sat = square.agrippa(3); // 4 9 2 / 3 5 7 / 8 1 6
    try expectCells(&.{ 4, 9, 2, 3, 5, 7, 8, 1, 6 }, square.apply(sat, .id));
    try expectCells(&.{ 6, 1, 8, 7, 5, 3, 2, 9, 4 }, square.apply(sat, .r180));
    try expectCells(&.{ 2, 7, 6, 9, 5, 1, 4, 3, 8 }, square.apply(sat, .r270));
    try expectCells(&.{ 2, 9, 4, 7, 5, 3, 6, 1, 8 }, square.apply(sat, .mirror_h));
    try expectCells(&.{ 8, 1, 6, 3, 5, 7, 4, 9, 2 }, square.apply(sat, .mirror_v));
    try expectCells(&.{ 4, 3, 8, 9, 5, 1, 2, 7, 6 }, square.apply(sat, .transpose));
    try expectCells(&.{ 6, 7, 2, 1, 5, 9, 8, 3, 4 }, square.apply(sat, .anti_transpose));
}

test "the 8 transforms give 8 distinct magic squares for every order" {
    for (types.min_order..types.max_order + 1) |ni| {
        const base = square.agrippa(@intCast(ni));
        var out: [8]Square = undefined;
        for (std.enums.values(Transform), 0..) |t, i| {
            out[i] = square.apply(base, t);
            try testing.expect(square.verify(out[i]));
        }
        for (0..8) |i| for (i + 1..8) |j| try testing.expect(!out[i].eql(out[j]));
    }
}

test "transforms compose as the dihedral group" {
    for (types.min_order..types.max_order + 1) |ni| {
        const b = square.agrippa(@intCast(ni));
        const a = square.apply;
        try testing.expect(a(a(b, .r90), .r90).eql(a(b, .r180)));
        try testing.expect(a(a(b, .r90), .r270).eql(b));
        try testing.expect(a(a(b, .r180), .r180).eql(b));
        try testing.expect(a(a(b, .mirror_h), .mirror_v).eql(a(b, .r180)));
        try testing.expect(a(a(b, .transpose), .r90).eql(a(b, .mirror_h)));
        try testing.expect(a(a(b, .anti_transpose), .anti_transpose).eql(b));
    }
}

test "associative orders: complement is r180, so it adds no ninth transform" {
    // Computed, not assumed: an n-square is associative when every pair of cells
    // symmetric about the centre sums to n^2 + 1. Agrippa's built squares are;
    // his published Sun is not (32 at row 0 col 1, 2 at row 5 col 4: 34, not 37).
    var assoc: [7]bool = undefined;
    for (types.min_order..types.max_order + 1) |ni| {
        const n: u8 = @intCast(ni);
        const sq = square.agrippa(n);
        assoc[n - types.min_order] = square.isAssociative(sq);
        const comp = square.complement(sq);
        try testing.expect(square.verify(comp));
        try testing.expectEqual(square.isAssociative(sq), comp.eql(square.apply(sq, .r180)));
    }
    try testing.expectEqualSlices(bool, &.{ true, true, true, false, true, true, true }, &assoc);
}

test "cellOf finds every value" {
    for (types.min_order..types.max_order + 1) |ni| {
        const n: u8 = @intCast(ni);
        const sq = square.apply(square.agrippa(n), .r270);
        for (1..@as(usize, n) * n + 1) |v| {
            const c = square.cellOf(sq, @intCast(v));
            try testing.expectEqual(@as(u8, @intCast(v)), sq.get(c.row, c.col));
        }
    }
}

test "numberWalk gives contract K's genesis and cast sigils" {
    const sq = square.apply(square.agrippa(3), .r90);
    var buf: [types.max_cells]Cell = undefined;
    const genesis = square.numberWalk(sq, 9, 1, &buf);
    const want_g = [_]Cell{
        .{ .row = 1, .col = 2 }, .{ .row = 0, .col = 0 }, .{ .row = 2, .col = 1 },
        .{ .row = 2, .col = 0 }, .{ .row = 1, .col = 1 }, .{ .row = 0, .col = 2 },
        .{ .row = 0, .col = 1 }, .{ .row = 2, .col = 2 }, .{ .row = 1, .col = 0 },
    };
    try testing.expectEqualSlices(Cell, &want_g, genesis);
    const cast = square.numberWalk(sq, 5, 2, &buf);
    const want_c = [_]Cell{ .{ .row = 1, .col = 1 }, .{ .row = 0, .col = 2 }, .{ .row = 0, .col = 1 }, .{ .row = 2, .col = 2 } };
    try testing.expectEqualSlices(Cell, &want_c, cast);
}

test "numberWalk ascends, and from == to is one cell" {
    const sq = square.agrippa(9);
    var buf: [types.max_cells]Cell = undefined;
    const one = square.numberWalk(sq, 41, 41, &buf);
    try testing.expectEqual(@as(usize, 1), one.len);
    try testing.expectEqual(Cell{ .row = 4, .col = 4 }, one[0]);
    const all = square.numberWalk(sq, 1, 81, &buf);
    try testing.expectEqual(@as(usize, 81), all.len);
    for (all, 1..) |c, v| try testing.expectEqual(@as(u8, @intCast(v)), sq.get(c.row, c.col));
}
