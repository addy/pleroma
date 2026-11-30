//! Shared Kamea types: cells, lines, provenance, the Entropy interface and
//! the Archon-to-square mapping. Pure: no I/O. Every module under kamea/ and
//! the wiring in core and server import this file. Owned by the Archon; see
//! docs/superpowers/specs/2026-11-27-quantum-kamea-design.md.

const std = @import("std");
const model = @import("../core/model.zig");

pub const min_order: u8 = 3;
pub const max_order: u8 = 9;
pub const max_cells: usize = @as(usize, max_order) * max_order;

/// A cell of an n by n square, 0-based, row-major.
pub const Cell = struct {
    row: u8,
    col: u8,

    pub fn index(c: Cell, n: u8) usize {
        return @as(usize, c.row) * n + c.col;
    }

    pub fn fromIndex(i: usize, n: u8) Cell {
        return .{ .row = @intCast(i / n), .col = @intCast(i % n) };
    }
};

/// A row, a column, the main diagonal (top left to bottom right) or the
/// anti-diagonal (top right to bottom left). Rows and columns are 0-based.
pub const Line = union(enum) {
    row: u8,
    col: u8,
    diag,
    anti,

    /// The n cells of the line, in order, written into buf.
    pub fn cells(l: Line, n: u8, buf: *[max_order]Cell) []Cell {
        for (0..n) |k| {
            const i: u8 = @intCast(k);
            buf[k] = switch (l) {
                .row => |r| .{ .row = r, .col = i },
                .col => |c| .{ .row = i, .col = c },
                .diag => .{ .row = i, .col = i },
                .anti => .{ .row = i, .col = n - 1 - i },
            };
        }
        return buf[0..n];
    }

    /// True when cell c lies on the line in an n by n square.
    pub fn contains(l: Line, n: u8, c: Cell) bool {
        return switch (l) {
            .row => |r| c.row == r,
            .col => |k| c.col == k,
            .diag => c.row == c.col,
            .anti => @as(u16, c.row) + c.col == n - 1,
        };
    }

    /// "row 1", "col 3", "diagonal" or "anti-diagonal": 1-based, for people.
    pub fn name(l: Line, buf: *[16]u8) []const u8 {
        return switch (l) {
            .row => |r| std.fmt.bufPrint(buf, "row {d}", .{@as(u16, r) + 1}) catch unreachable,
            .col => |c| std.fmt.bufPrint(buf, "col {d}", .{@as(u16, c) + 1}) catch unreachable,
            .diag => "diagonal",
            .anti => "anti-diagonal",
        };
    }

    /// The 2n + 2 lines of an n by n square: rows, then columns, then the two diagonals.
    pub fn all(n: u8, buf: *[2 * max_order + 2]Line) []Line {
        var k: usize = 0;
        for (0..n) |r| {
            buf[k] = .{ .row = @intCast(r) };
            k += 1;
        }
        for (0..n) |c| {
            buf[k] = .{ .col = @intCast(c) };
            k += 1;
        }
        buf[k] = .diag;
        buf[k + 1] = .anti;
        return buf[0 .. k + 2];
    }
};

/// Where a draw's bytes came from. Every draw is wholly one or the other.
pub const Provenance = enum { anu_qrng, os_fallback };

/// A source of entropy bytes. draw fills buf wholly from the quantum pool
/// (anu_qrng) or wholly from the OS CSPRNG (os_fallback), never a mix, and
/// never fails. The pool in kamea/qrng.zig implements it; tests use FixedEntropy.
pub const Entropy = struct {
    ctx: ?*anyopaque,
    drawFn: *const fn (ctx: ?*anyopaque, buf: []u8) Provenance,

    pub fn draw(e: Entropy, buf: []u8) Provenance {
        return e.drawFn(e.ctx, buf);
    }
};

/// A test Entropy: hands out bytes in order, wrapping around, with a fixed provenance.
pub const FixedEntropy = struct {
    bytes: []const u8,
    provenance: Provenance = .anu_qrng,
    pos: usize = 0,

    pub fn entropy(self: *FixedEntropy) Entropy {
        return .{ .ctx = self, .drawFn = drawImpl };
    }

    fn drawImpl(ctx: ?*anyopaque, buf: []u8) Provenance {
        const self: *FixedEntropy = @ptrCast(@alignCast(ctx.?));
        for (buf) |*b| {
            b.* = if (self.bytes.len == 0) 0 else self.bytes[self.pos % self.bytes.len];
            self.pos += 1;
        }
        return self.provenance;
    }
};

pub const Planet = enum { saturn, jupiter, mars, sun, venus, mercury, moon };

/// The order of an Archon's planetary square, by its pool name (any case):
/// Ialdabaoth 3, Iao 4, Sabaoth 5, Adonaios 6, Astaphaios 7, Ailoaios 8, Horaios 9.
pub fn orderFor(pool_name: []const u8) ?u8 {
    for (model.archon_pool, 0..) |p, i| {
        if (std.ascii.eqlIgnoreCase(p, pool_name)) return min_order + @as(u8, @intCast(i));
    }
    return null;
}

/// Saturn 3, Jupiter 4, Mars 5, Sun 6, Venus 7, Mercury 8, Moon 9.
pub fn planetFor(n: u8) Planet {
    std.debug.assert(n >= min_order and n <= max_order);
    return @enumFromInt(n - min_order);
}

/// The magic constant: every row, column and diagonal of an n by n square sums to it.
pub fn magic(n: u8) u32 {
    const m: u32 = n;
    return m * (m * m + 1) / 2;
}
