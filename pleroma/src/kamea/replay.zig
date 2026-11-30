//! The Codex replay: each Codex entry of an Archon's tree becomes a stroke on
//! its square, tracing Agrippa's number path as the traditional seals do, and
//! the latest strokes give the row and column balance and the harmony word.
//! Pure: no I/O. See docs/superpowers/specs/2026-11-27-quantum-kamea-design.md.

const std = @import("std");
const types = @import("types.zig");
const square = @import("square.zig");

const Square = square.Square;

/// Who wrote an entry; it picks the stroke's colour.
pub const AgentKind = enum { archon, claude, agy, custom };

/// The value entry number ordinal (0-based, in seq order) lands on: (ordinal mod n^2) + 1.
pub fn valueFor(n: u8, ordinal: usize) u8 {
    return @intCast(ordinal % (@as(usize, n) * n) + 1);
}

/// The cell of entry number ordinal.
pub fn cellFor(sq: Square, ordinal: usize) types.Cell {
    return square.cellOf(sq, valueFor(sq.n, ordinal));
}

/// A Codex kind's progress weight: result 2, decision 1, files 1, everything else 0.
pub fn weight(kind: []const u8) u32 {
    if (std.mem.eql(u8, kind, "result")) return 2;
    if (std.mem.eql(u8, kind, "decision") or std.mem.eql(u8, kind, "files")) return 1;
    return 0;
}

pub const Balance = struct {
    /// Progress weight per row and per column over the last n^2 entries. Past n they are 0.
    rows: [types.max_order]u32,
    cols: [types.max_order]u32,
    /// The share of progress entries (result, decision, files) among the last 2n
    /// entries, or among all of them when there are fewer. 0 when there are none.
    harmony: f64,
    word: HarmonyWord,

    pub const Word = HarmonyWord;
};

/// forming until the Archon tree has n entries other than genesis and oracle (the
/// Kamea's own), so a new Archon reads calm; else harmonic at harmony >= 0.4,
/// thrashing below 0.15, else drifting.
const HarmonyWord = enum { forming, harmonic, drifting, thrashing };

pub const Word = HarmonyWord;

/// kinds: the Codex kind tag names of the Archon tree's entries, in seq order.
pub fn balance(sq: Square, kinds: []const []const u8) Balance {
    const n = sq.n;
    var b: Balance = .{ .rows = @splat(0), .cols = @splat(0), .harmony = 0, .word = .forming };

    const window = @min(kinds.len, sq.len());
    for (kinds.len - window..kinds.len) |i| {
        const w = weight(kinds[i]);
        if (w == 0) continue;
        const c = cellFor(sq, i);
        b.rows[c.row] += w;
        b.cols[c.col] += w;
    }

    const recent = @min(kinds.len, 2 * @as(usize, n));
    var progress: usize = 0;
    for (kinds[kinds.len - recent ..]) |k| {
        if (weight(k) > 0) progress += 1;
    }
    if (recent > 0) b.harmony = @as(f64, @floatFromInt(progress)) / @as(f64, @floatFromInt(recent));

    var work: usize = 0;
    for (kinds) |k| {
        if (!std.mem.eql(u8, k, "genesis") and !std.mem.eql(u8, k, "oracle")) work += 1;
    }
    // Compared in integers, so 0.4 and 0.15 are exact thresholds.
    b.word = if (work < n)
        .forming
    else if (progress * 5 >= recent * 2)
        .harmonic
    else if (progress * 20 < recent * 3)
        .thrashing
    else
        .drifting;
    return b;
}
