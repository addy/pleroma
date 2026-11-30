//! Tests for oracle.zig: Engineering Oblique Strategies, lot and seed.

const std = @import("std");
const types = @import("types.zig");
const oracle = @import("oracle.zig");

const testing = std.testing;

test "81 distinct one-line strategies of at most 60 printable ASCII bytes" {
    try testing.expectEqual(@as(usize, 81), oracle.strategies.len);
    for (oracle.strategies, 0..) |s, i| {
        try testing.expect(s.len > 0 and s.len <= 60);
        for (s) |c| try testing.expect(c >= 0x20 and c < 0x7f);
        try testing.expect(std.ascii.isUpper(s[0]));
        try testing.expectEqual(@as(u8, '.'), s[s.len - 1]);
        for (oracle.strategies[i + 1 ..]) |t| try testing.expect(!std.ascii.eqlIgnoreCase(s, t));
    }
}

test "strategyFor maps 1..81 onto the list and wraps outside it" {
    try testing.expectEqualStrings(oracle.strategies[0], oracle.strategyFor(1));
    try testing.expectEqualStrings(oracle.strategies[80], oracle.strategyFor(81));
    try testing.expectEqualStrings(oracle.strategies[0], oracle.strategyFor(82));
    try testing.expectEqualStrings(oracle.strategies[80], oracle.strategyFor(0));
}

test "optionFor is (value - 1) mod n_options" {
    try testing.expectEqual(@as(usize, 0), oracle.optionFor(1, 3));
    try testing.expectEqual(@as(usize, 2), oracle.optionFor(3, 3));
    try testing.expectEqual(@as(usize, 0), oracle.optionFor(4, 3));
    try testing.expectEqual(@as(usize, 0), oracle.optionFor(81, 5));
    try testing.expectEqual(@as(usize, 2), oracle.optionFor(0, 3));
    try testing.expectEqual(@as(usize, 0), oracle.optionFor(9, 1));
}

test "lot draws by rejection: rejected bytes are skipped, not folded" {
    // n = 3: bytes below 255 are accepted; 255 is rejected.
    var f: types.FixedEntropy = .{ .bytes = &.{ 255, 255, 4 } };
    const l = oracle.lot(3, f.entropy());
    try testing.expectEqual(@as(usize, 1), l.index);
    try testing.expectEqual(types.Provenance.anu_qrng, l.provenance);
    try testing.expectEqual(@as(usize, 3), f.pos);
}

test "lot is exactly uniform over the accepted bytes" {
    for ([_]usize{ 2, 3, 5, 7, 10, 81, 100, 255, 256 }) |n| {
        var hits: [256]u32 = @splat(0);
        const limit = (256 / n) * n;
        for (0..limit) |b| {
            var f: types.FixedEntropy = .{ .bytes = &.{@intCast(b)} };
            const l = oracle.lot(n, f.entropy());
            try testing.expectEqual(b % n, l.index);
            hits[l.index] += 1;
        }
        for (hits[0..n]) |h| try testing.expectEqual(@as(u32, @intCast(256 / n)), h);
    }
}

test "lot over more than 256 options draws two bytes, big-endian" {
    // limit = floor(65536 / 300) * 300 = 65400: 0xFFFF is rejected, 0x012D = 301 gives 1.
    var f: types.FixedEntropy = .{ .bytes = &.{ 0xFF, 0xFF, 0x01, 0x2D } };
    const l = oracle.lot(300, f.entropy());
    try testing.expectEqual(@as(usize, 1), l.index);
    try testing.expectEqual(@as(usize, 4), f.pos);
}

test "lot with one option draws one byte; with none it draws nothing" {
    var f: types.FixedEntropy = .{ .bytes = &.{200}, .provenance = .anu_qrng };
    const one = oracle.lot(1, f.entropy());
    try testing.expectEqual(@as(usize, 0), one.index);
    try testing.expectEqual(types.Provenance.anu_qrng, one.provenance);
    try testing.expectEqual(@as(usize, 1), f.pos);
    var g: types.FixedEntropy = .{ .bytes = &.{200} };
    const none = oracle.lot(0, g.entropy());
    try testing.expectEqual(@as(usize, 0), none.index);
    try testing.expectEqual(types.Provenance.os_fallback, none.provenance);
    try testing.expectEqual(@as(usize, 0), g.pos);
}

test "lot always ends, even on entropy that only gives rejected bytes" {
    var f: types.FixedEntropy = .{ .bytes = &.{255} };
    const l = oracle.lot(3, f.entropy());
    try testing.expect(l.index < 3);
}

/// Gives os_fallback 255s first, then anu_qrng 7s.
const Switching = struct {
    calls: usize = 0,
    fn entropy(self: *Switching) types.Entropy {
        return .{ .ctx = self, .drawFn = drawImpl };
    }
    fn drawImpl(ctx: ?*anyopaque, buf: []u8) types.Provenance {
        const self: *Switching = @ptrCast(@alignCast(ctx.?));
        self.calls += 1;
        if (self.calls == 1) {
            @memset(buf, 255);
            return .os_fallback;
        }
        @memset(buf, 7);
        return .anu_qrng;
    }
};

test "lot reports the provenance of the draw it accepted" {
    var s: Switching = .{};
    const l = oracle.lot(3, s.entropy());
    try testing.expectEqual(@as(usize, 1), l.index);
    try testing.expectEqual(types.Provenance.anu_qrng, l.provenance);
    try testing.expectEqual(@as(usize, 2), s.calls);
}

test "balancedMatrix scales to (0, 1] and every line sums to magic(n) / n^2" {
    // The 3 by 3 magic square (any magic square will do as input).
    const sq = [_]u8{ 2, 7, 6, 9, 5, 1, 4, 3, 8 };
    var out: [9]f64 = undefined;
    oracle.balancedMatrix(&sq, 3, &out);
    const want = @as(f64, @floatFromInt(types.magic(3))) / 9.0;
    var lines_buf: [2 * types.max_order + 2]types.Line = undefined;
    for (types.Line.all(3, &lines_buf)) |line| {
        var cells_buf: [types.max_order]types.Cell = undefined;
        var sum: f64 = 0;
        for (line.cells(3, &cells_buf)) |c| sum += out[c.index(3)];
        try testing.expectApproxEqAbs(want, sum, 1e-12);
    }
    for (out) |v| try testing.expect(v > 0 and v <= 1);
    try testing.expectEqual(@as(f64, 1), out[3]);
}

test "seedHex is 32 drawn bytes in lowercase hex" {
    var bytes: [32]u8 = undefined;
    for (&bytes, 0..) |*b, i| b.* = @intCast(i * 8);
    var f: types.FixedEntropy = .{ .bytes = &bytes, .provenance = .os_fallback };
    const s = oracle.seedHex(f.entropy());
    try testing.expectEqualStrings("0008101820283038404850586068707880889098a0a8b0b8c0c8d0d8e0e8f0f8", &s.hex);
    try testing.expectEqual(types.Provenance.os_fallback, s.provenance);
}
