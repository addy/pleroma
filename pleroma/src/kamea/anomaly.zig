//! The Randonautica cast: a burst of entropy bytes thrown at an n by n square,
//! read as one binomial trial per accepted byte. Pure: no I/O.
//!
//! A byte b is a sample of cell b mod n² when b < floor(256/n²)·n², so every
//! cell is equally likely; other bytes are rejected. Each cell's count c of N
//! accepted samples has z = (c − Np)/√(Np(1−p)) with p = 1/n². The Attractor is
//! the cell with the highest z, the Void the lowest (ties to the lower index),
//! and power is the largest |z|. When the three highest cells share a row,
//! column or diagonal, that line is the magic line: its numbers sum to magic(n).
//! See docs/superpowers/specs/2026-11-27-quantum-kamea-design.md.

const std = @import("std");
const types = @import("types.zig");

/// Bytes in a genesis cast.
pub const default_burst = 1024;

pub const Anomaly = struct {
    cell: types.Cell,
    count: u32,
    z: f64,
};

pub const Cast = struct {
    n: u8,
    /// Accepted bytes.
    samples: u32,
    /// Hits per cell, row-major; entries past n² are 0.
    counts: [types.max_cells]u32,
    attractor: Anomaly,
    void: Anomaly,
    /// max |z| over the cells.
    power: f64,
    /// The line holding all of the top-3 cells by z, or null. Always null with no samples.
    magic_line: ?types.Line,
};

/// Casts bytes onto an n by n square (n in 3..9). With no accepted byte every z is 0.
pub fn cast(n: u8, bytes: []const u8) Cast {
    std.debug.assert(n >= types.min_order and n <= types.max_order);
    const cells: usize = @as(usize, n) * n;
    // u16: for n = 4 and 8 the limit is 256, every byte.
    const limit: u16 = @intCast((256 / cells) * cells);

    var counts: [types.max_cells]u32 = @splat(0);
    var samples: u32 = 0;
    for (bytes) |b| {
        if (b >= limit) continue;
        counts[b % cells] += 1;
        samples += 1;
    }

    var z: [types.max_cells]f64 = @splat(0);
    if (samples > 0) {
        const p = 1.0 / @as(f64, @floatFromInt(cells));
        const np = @as(f64, @floatFromInt(samples)) * p;
        const sd = @sqrt(np * (1 - p));
        for (0..cells) |i| z[i] = (@as(f64, @floatFromInt(counts[i])) - np) / sd;
    }

    var hi: usize = 0;
    var lo: usize = 0;
    for (1..cells) |i| {
        if (z[i] > z[hi]) hi = i;
        if (z[i] < z[lo]) lo = i;
    }

    return .{
        .n = n,
        .samples = samples,
        .counts = counts,
        .attractor = .{ .cell = .fromIndex(hi, n), .count = counts[hi], .z = z[hi] },
        .void = .{ .cell = .fromIndex(lo, n), .count = counts[lo], .z = z[lo] },
        .power = @max(@abs(z[hi]), @abs(z[lo])),
        .magic_line = if (samples == 0) null else magicLine(n, z[0..cells]),
    };
}

/// The line through the three highest cells by z (ties to the lower index), or null.
fn magicLine(n: u8, z: []const f64) ?types.Line {
    var top: [3]usize = undefined;
    for (&top, 0..) |*slot, k| {
        var best: ?usize = null;
        for (z, 0..) |v, i| {
            if (std.mem.findScalar(usize, top[0..k], i) != null) continue;
            if (best == null or v > z[best.?]) best = i;
        }
        slot.* = best.?;
    }
    var buf: [2 * types.max_order + 2]types.Line = undefined;
    // Two lines share at most one cell, so at most one line holds all three.
    for (types.Line.all(n, &buf)) |l| {
        if (l.contains(n, .fromIndex(top[0], n)) and l.contains(n, .fromIndex(top[1], n)) and l.contains(n, .fromIndex(top[2], n))) return l;
    }
    return null;
}

/// The chance that three cells picked at random lie on one line:
/// (2n + 2) · C(n, 3) / C(n², 3).
pub fn chanceLineHit(n: u8) f64 {
    const lines: f64 = @floatFromInt(2 * @as(u32, n) + 2);
    return lines * choose3(n) / choose3(@as(u32, n) * n);
}

fn choose3(m: u32) f64 {
    const x: f64 = @floatFromInt(m);
    return x * (x - 1) * (x - 2) / 6;
}
