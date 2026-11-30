//! Agrippa's seven planetary squares (De occulta philosophia II.22), their
//! verification, the 8 dihedral transforms and number walks. Pure: no I/O.
//! See docs/superpowers/specs/2026-11-27-quantum-kamea-design.md.

const std = @import("std");
const types = @import("types.zig");

const Cell = types.Cell;

/// An n by n square, row-major. Cells past n*n stay zero, so whole squares compare equal.
pub const Square = struct {
    n: u8,
    cells: [types.max_cells]u8 = @splat(0),

    pub fn get(sq: Square, row: u8, col: u8) u8 {
        return sq.cells[@as(usize, row) * sq.n + col];
    }

    pub fn set(sq: *Square, row: u8, col: u8, value: u8) void {
        sq.cells[@as(usize, row) * sq.n + col] = value;
    }

    /// n*n, the number of cells in use.
    pub fn len(sq: Square) usize {
        return @as(usize, sq.n) * sq.n;
    }

    pub fn eql(a: Square, b: Square) bool {
        return a.n == b.n and std.mem.eql(u8, &a.cells, &b.cells);
    }
};

/// True when the square holds 1..n^2 once each and every row, column and both
/// diagonals sum to magic(n). Orders outside 3..9 are never valid.
pub fn verify(sq: Square) bool {
    const n = sq.n;
    if (n < types.min_order or n > types.max_order) return false;
    const nn = sq.len();
    var seen: [types.max_cells + 1]bool = @splat(false);
    for (sq.cells[0..nn]) |v| {
        if (v == 0 or v > nn or seen[v]) return false;
        seen[v] = true;
    }
    const m = types.magic(n);
    var lines: [2 * types.max_order + 2]types.Line = undefined;
    var buf: [types.max_order]Cell = undefined;
    for (types.Line.all(n, &lines)) |l| {
        var sum: u32 = 0;
        for (l.cells(n, &buf)) |c| sum += sq.get(c.row, c.col);
        if (sum != m) return false;
    }
    return true;
}

/// Agrippa's square of order n (3 Saturn ... 9 Moon), as he printed it. The odd
/// orders and 4 and 8 are built by his methods; 6, the Sun, is his table.
pub fn agrippa(n: u8) Square {
    std.debug.assert(n >= types.min_order and n <= types.max_order);
    return switch (n) {
        3, 5, 7, 9 => stepping(n),
        4, 8 => diagonalComplement(n),
        6 => sun(),
        else => unreachable,
    };
}

/// Agrippa's stepping method for odd n: 1 goes just below the centre, each next
/// number one step down and right (wrapping at the edges); when that cell is
/// taken, the number goes two cells straight down instead.
pub fn stepping(n: u8) Square {
    std.debug.assert(n % 2 == 1 and n <= types.max_order);
    var sq: Square = .{ .n = n };
    var r: u8 = n / 2 + 1;
    var c: u8 = n / 2;
    for (1..sq.len() + 1) |v| {
        sq.set(r, c, @intCast(v));
        const nr = (r + 1) % n;
        const nc = (c + 1) % n;
        if (sq.get(nr, nc) != 0) {
            r = (r + 2) % n;
        } else {
            r = nr;
            c = nc;
        }
    }
    return sq;
}

/// The diagonal-complement method for n a multiple of 4: write 1..n^2 row by
/// row from right to left; numbers on the diagonals of each 4 by 4 block stay,
/// every other number x becomes n^2 + 1 - x.
pub fn diagonalComplement(n: u8) Square {
    std.debug.assert(n % 4 == 0 and n <= types.max_order);
    var sq: Square = .{ .n = n };
    const nn = sq.len();
    for (0..n) |ri| for (0..n) |ci| {
        const base = ri * n + (n - 1 - ci) + 1;
        const on_diag = ri % 4 == ci % 4 or ri % 4 + ci % 4 == 3;
        sq.set(@intCast(ri), @intCast(ci), @intCast(if (on_diag) base else nn + 1 - base));
    };
    return sq;
}

/// The Sun's square as Agrippa published it.
fn sun() Square {
    const t = [36]u8{
        6,  32, 3,  34, 35, 1,
        7,  11, 27, 28, 8,  30,
        19, 14, 16, 15, 23, 24,
        18, 20, 22, 21, 17, 13,
        25, 29, 10, 9,  26, 12,
        36, 5,  33, 4,  2,  31,
    };
    var sq: Square = .{ .n = 6 };
    @memcpy(sq.cells[0..36], &t);
    return sq;
}

/// Conway's LUX method for singly-even n (n = 4m + 2; within 3..9 only 6).
/// A procedural extra: agrippa(6) is the published table, not this.
pub fn lux(n: u8) Square {
    std.debug.assert(n % 4 == 2 and n <= types.max_order);
    const k: u8 = n / 2; // the odd order of the letter square
    const m: u8 = (n - 2) / 4;
    // Siamese square of order k: 1 at top middle, up and right, else down.
    var odd: Square = .{ .n = k };
    var r: u8 = 0;
    var c: u8 = k / 2;
    for (1..odd.len() + 1) |v| {
        odd.set(r, c, @intCast(v));
        const nr = (r + k - 1) % k;
        const nc = (c + 1) % k;
        if (odd.get(nr, nc) != 0) {
            r = (r + 1) % k;
        } else {
            r = nr;
            c = nc;
        }
    }
    const Letter = enum { l, u, x };
    var sq: Square = .{ .n = n };
    for (0..k) |bi| for (0..k) |bj| {
        var letter: Letter = if (bi <= m) .l else if (bi == m + 1) .u else .x;
        if (bj == k / 2 and bi == m) letter = .u;
        if (bj == k / 2 and bi == m + 1) letter = .l;
        const base: u8 = 4 * (odd.get(@intCast(bi), @intCast(bj)) - 1);
        // The 2 by 2 block, as top left, top right, bottom left, bottom right.
        const order: [4]u8 = switch (letter) {
            .l => .{ 4, 1, 2, 3 },
            .u => .{ 1, 4, 2, 3 },
            .x => .{ 1, 4, 3, 2 },
        };
        const r0: u8 = @intCast(2 * bi);
        const c0: u8 = @intCast(2 * bj);
        sq.set(r0, c0, base + order[0]);
        sq.set(r0, c0 + 1, base + order[1]);
        sq.set(r0 + 1, c0, base + order[2]);
        sq.set(r0 + 1, c0 + 1, base + order[3]);
    };
    return sq;
}

/// The 8 dihedral symmetries of the square, ids 0..7. Rotations are clockwise;
/// mirror_h reverses the columns, mirror_v the rows. Drawn as byte & 7.
pub const Transform = enum(u3) { id, r90, r180, r270, mirror_h, mirror_v, transpose, anti_transpose };

/// The transform a drawn byte picks: byte & 7.
pub fn fromByte(b: u8) Transform {
    return @enumFromInt(@as(u3, @truncate(b)));
}

/// The tag name, such as "r90" or "mirror_h".
pub fn transformName(t: Transform) []const u8 {
    return @tagName(t);
}

pub fn apply(sq: Square, t: Transform) Square {
    var out: Square = .{ .n = sq.n };
    const e = sq.n - 1;
    for (0..sq.n) |ri| for (0..sq.n) |ci| {
        const r: u8 = @intCast(ri);
        const c: u8 = @intCast(ci);
        // Where out[r][c] comes from in sq.
        const src: Cell = switch (t) {
            .id => .{ .row = r, .col = c },
            .r90 => .{ .row = e - c, .col = r },
            .r180 => .{ .row = e - r, .col = e - c },
            .r270 => .{ .row = c, .col = e - r },
            .mirror_h => .{ .row = r, .col = e - c },
            .mirror_v => .{ .row = e - r, .col = c },
            .transpose => .{ .row = c, .col = r },
            .anti_transpose => .{ .row = e - c, .col = e - r },
        };
        out.set(r, c, sq.get(src.row, src.col));
    };
    return out;
}

/// Each x becomes n^2 + 1 - x. Not one of the transforms: for an associative
/// square it equals r180.
pub fn complement(sq: Square) Square {
    var out: Square = .{ .n = sq.n };
    const top: u8 = @intCast(sq.len() + 1);
    for (0..sq.len()) |i| out.cells[i] = top - sq.cells[i];
    return out;
}

/// True when every two cells symmetric about the centre sum to n^2 + 1.
pub fn isAssociative(sq: Square) bool {
    const nn = sq.len();
    for (0..nn) |i| {
        if (@as(usize, sq.cells[i]) + sq.cells[nn - 1 - i] != nn + 1) return false;
    }
    return true;
}

/// The cell holding value. value must be in 1..n^2 of a verified square.
pub fn cellOf(sq: Square, value: u8) Cell {
    for (sq.cells[0..sq.len()], 0..) |v, i| {
        if (v == value) return Cell.fromIndex(i, sq.n);
    }
    @panic("kamea: value not in square");
}

/// The cells of the values from, from±1, ..., to (both ends included), in
/// order, written into buf. The Genesis sigil is the walk from the Attractor's
/// value to the Void's value.
pub fn numberWalk(sq: Square, from: u8, to: u8, buf: *[types.max_cells]Cell) []Cell {
    var k: usize = 0;
    var v = from;
    while (true) {
        buf[k] = cellOf(sq, v);
        k += 1;
        if (v == to) break;
        if (from < to) v += 1 else v -= 1;
    }
    return buf[0..k];
}
