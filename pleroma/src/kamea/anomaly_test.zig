//! Tests for anomaly.zig: the Randonautica cast over an n by n square.

const std = @import("std");
const types = @import("types.zig");
const anomaly = @import("anomaly.zig");

const testing = std.testing;

fn zOf(c: u32, samples: u32, n: u8) f64 {
    const p = 1.0 / @as(f64, @floatFromInt(@as(u32, n) * n));
    const np = @as(f64, @floatFromInt(samples)) * p;
    return (@as(f64, @floatFromInt(c)) - np) / @sqrt(np * (1 - p));
}

test "no bytes: no samples, every z is 0, no magic line" {
    const c = anomaly.cast(3, &.{});
    try testing.expectEqual(@as(u32, 0), c.samples);
    try testing.expectEqual(@as(f64, 0), c.power);
    try testing.expectEqual(@as(f64, 0), c.attractor.z);
    try testing.expectEqual(types.Cell{ .row = 0, .col = 0 }, c.attractor.cell);
    try testing.expectEqual(types.Cell{ .row = 0, .col = 0 }, c.void.cell);
    try testing.expect(c.magic_line == null);
}

test "bytes at or above floor(256/n^2)*n^2 are rejected" {
    // n = 3: 28 * 9 = 252, so 252..255 are rejected; 9 and 18 land on cell 0.
    const c = anomaly.cast(3, &.{ 0, 9, 18, 252, 253, 254, 255, 251 });
    try testing.expectEqual(@as(u32, 4), c.samples);
    try testing.expectEqual(@as(u32, 3), c.counts[0]);
    try testing.expectEqual(@as(u32, 1), c.counts[251 % 9]);
    try testing.expectEqual(@as(u32, 3), c.n);
}

test "n = 4 and n = 8 accept every byte (the limit is 256)" {
    var all: [256]u8 = undefined;
    for (&all, 0..) |*b, i| b.* = @intCast(i);
    for ([_]u8{ 4, 8 }) |n| {
        const c = anomaly.cast(n, &all);
        try testing.expectEqual(@as(u32, 256), c.samples);
        const per: u32 = 256 / (@as(u32, n) * n);
        for (c.counts[0 .. @as(usize, n) * n]) |k| try testing.expectEqual(per, k);
        // A perfectly even field has no anomaly.
        try testing.expectApproxEqAbs(@as(f64, 0), c.power, 1e-12);
    }
}

test "binomial z, attractor, void and power" {
    // n = 3: cell 4 gets 5 hits, cell 7 none, the rest 1 each.
    const bytes = [_]u8{ 0, 1, 2, 3, 4, 4, 4, 4, 4, 5, 6, 8 };
    const c = anomaly.cast(3, &bytes);
    try testing.expectEqual(@as(u32, 12), c.samples);
    try testing.expectEqual(types.Cell{ .row = 1, .col = 1 }, c.attractor.cell);
    try testing.expectEqual(@as(u32, 5), c.attractor.count);
    try testing.expectApproxEqAbs(zOf(5, 12, 3), c.attractor.z, 1e-12);
    try testing.expectEqual(types.Cell{ .row = 2, .col = 1 }, c.void.cell);
    try testing.expectEqual(@as(u32, 0), c.void.count);
    try testing.expectApproxEqAbs(zOf(0, 12, 3), c.void.z, 1e-12);
    try testing.expectApproxEqAbs(@max(@abs(c.attractor.z), @abs(c.void.z)), c.power, 1e-12);
}

test "ties go to the lower cell index" {
    // Cells 2 and 6 both get 3 hits; cells 0 and 5 both get none.
    const bytes = [_]u8{ 2, 2, 2, 6, 6, 6, 1, 3, 4, 7, 8 };
    const c = anomaly.cast(3, &bytes);
    try testing.expectEqual(types.Cell{ .row = 0, .col = 2 }, c.attractor.cell);
    try testing.expectEqual(types.Cell{ .row = 0, .col = 0 }, c.void.cell);
}

test "magic_line: the one line holding the top three cells" {
    {
        // Row 2 (index 1): cells 3, 4, 5.
        const c = anomaly.cast(3, &.{ 3, 3, 3, 4, 4, 4, 5, 5, 5, 0, 1, 2, 6, 7, 8 });
        try testing.expectEqual(types.Line{ .row = 1 }, c.magic_line.?);
    }
    {
        // The anti-diagonal: cells 2, 4, 6.
        const c = anomaly.cast(3, &.{ 2, 2, 4, 4, 6, 6, 0, 1, 3, 5, 7, 8 });
        try testing.expectEqual(types.Line.anti, c.magic_line.?);
    }
    {
        // Column 1 of a 5-square: cells 0, 5 and 20; the tie for third place
        // (cells 20 and 21) goes to cell 20.
        const c = anomaly.cast(5, &.{ 0, 0, 0, 5, 5, 5, 20, 20, 21, 21 });
        try testing.expectEqual(types.Line{ .col = 0 }, c.magic_line.?);
    }
    {
        // Cells 0, 1 and 5 share no line.
        const c = anomaly.cast(3, &.{ 0, 0, 1, 1, 5, 5, 2, 3, 4, 6, 7, 8 });
        try testing.expect(c.magic_line == null);
    }
}

test "a default burst is deterministic and counts every accepted byte" {
    var burst: [anomaly.default_burst]u8 = undefined;
    for (&burst, 0..) |*b, i| b.* = @truncate(i *% 37 +% 11);
    for (types.min_order..types.max_order + 1) |nn| {
        const n: u8 = @intCast(nn);
        const cells: u32 = @as(u32, n) * n;
        const limit = (256 / cells) * cells;
        var want: u32 = 0;
        for (burst) |b| {
            if (b < limit) want += 1;
        }
        const a = anomaly.cast(n, &burst);
        const b = anomaly.cast(n, &burst);
        try testing.expectEqual(want, a.samples);
        try testing.expectEqualDeep(a, b);
        var sum: u32 = 0;
        for (a.counts) |k| sum += k;
        try testing.expectEqual(want, sum);
    }
}

fn choose(n: u64, k: u64) u64 {
    var r: u64 = 1;
    for (0..k) |i| r = r * (n - i) / (i + 1);
    return r;
}

test "chanceLineHit is the exact share of 3-cell sets on one line, per order" {
    for (types.min_order..types.max_order + 1) |nn| {
        const n: u8 = @intCast(nn);
        const cells: usize = @as(usize, n) * n;
        var lines_buf: [2 * types.max_order + 2]types.Line = undefined;
        const lines = types.Line.all(n, &lines_buf);
        // Count by brute force every 3-subset of cells that lies on a line.
        var hits: u64 = 0;
        for (0..cells) |a| for (a + 1..cells) |b| for (b + 1..cells) |c| {
            const ca = types.Cell.fromIndex(a, n);
            const cb = types.Cell.fromIndex(b, n);
            const cc = types.Cell.fromIndex(c, n);
            for (lines) |l| {
                if (l.contains(n, ca) and l.contains(n, cb) and l.contains(n, cc)) {
                    hits += 1;
                    break;
                }
            }
        };
        const exact = @as(f64, @floatFromInt(hits)) / @as(f64, @floatFromInt(choose(cells, 3)));
        try testing.expectApproxEqAbs(exact, anomaly.chanceLineHit(n), 1e-15);
        // And the closed form lines * C(n,3) / C(n^2,3).
        const closed = @as(f64, @floatFromInt((2 * @as(u64, n) + 2) * choose(n, 3))) / @as(f64, @floatFromInt(choose(cells, 3)));
        try testing.expectApproxEqAbs(closed, anomaly.chanceLineHit(n), 1e-15);
    }
    // Saturn: 8 lines * 1 / 84.
    try testing.expectApproxEqAbs(8.0 / 84.0, anomaly.chanceLineHit(3), 1e-15);
}
