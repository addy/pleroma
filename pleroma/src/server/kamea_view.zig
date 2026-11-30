//! An Archon's Kamea as the server shows it: contract K for GET /v1/kamea/{id}
//! and the Seal of Completion's input, both built from the State. Pure: no I/O.
//! See docs/superpowers/specs/2026-11-27-quantum-kamea-design.md, "Contract K".

const std = @import("std");
const model = @import("../core/model.zig");
const state_mod = @import("../core/state.zig");
const types = @import("../kamea/types.zig");
const square = @import("../kamea/square.zig");
const replay = @import("../kamea/replay.zig");
const seal = @import("../kamea/seal.zig");

const Allocator = std.mem.Allocator;
const State = state_mod.State;
const Agent = state_mod.Agent;
const Square = square.Square;

/// The Archon's square as its genesis transformed it: Agrippa's square of its
/// order, with transform null (and the square plain) before any genesis.
pub const Board = struct {
    archon: *const Agent,
    n: u8,
    sq: Square,
    transform: ?square.Transform,
    genesis: ?*const state_mod.Genesis,
};

/// null when id names no Archon (a Familiar, or nobody).
pub fn board(st: *const State, archon_id: []const u8) ?Board {
    const a = st.get(archon_id) orelse return null;
    if (a.role != .archon) return null;
    const n = types.orderFor(a.name) orelse return null;
    const g = st.genesisOf(a.id);
    const t: ?square.Transform = if (g) |x| x.ev.transform else null;
    return .{ .archon = a, .n = n, .sq = square.apply(square.agrippa(n), t orelse .id), .transform = t, .genesis = g };
}

/// Who wrote an entry: archon for the Archon itself, else its Familiar's kind.
pub fn agentKind(st: *const State, b: Board, agent_id: []const u8) replay.AgentKind {
    if (std.mem.eql(u8, agent_id, b.archon.id)) return .archon;
    const a = st.get(agent_id) orelse return .claude;
    return switch (a.kind) {
        .claude => .claude,
        .agy => .agy,
        .custom => .custom,
    };
}

/// The cells of the walk from value from to value to (both on the square).
pub fn sigil(arena: Allocator, sq: Square, from: u8, to: u8) ![]const types.Cell {
    var buf: [types.max_cells]types.Cell = undefined;
    return arena.dupe(types.Cell, square.numberWalk(sq, from, to, &buf));
}

// ---- contract K ------------------------------------------------------------------

/// z and power to two decimals: the log keeps them whole.
fn round2(x: f64) f64 {
    return @round(x * 100) / 100;
}

const KCell = struct { row: u8, col: u8, value: u8, z: f64 };
const KGenesis = struct {
    seq: u64,
    provenance: types.Provenance,
    samples: u32,
    attractor: KCell,
    void: KCell,
    power: f64,
    magic_line: ?[]const u8,
    sigil: []const [2]u16,
};
const KReading = struct { attractor: []const u8, void: []const u8 };
const KCast = struct {
    seq: u64,
    mode: model.OracleMode,
    provenance: types.Provenance,
    samples: u32,
    attractor: KCell,
    void: KCell,
    power: f64,
    magic_line: ?[]const u8,
    sigil: []const [2]u16,
    reading: ?KReading,
};
const KStroke = struct {
    seq: u64,
    ts: i64,
    kind: model.CodexKind,
    agent: []const u8,
    agent_name: []const u8,
    agent_kind: replay.AgentKind,
    ordinal: usize,
    row: u8,
    col: u8,
    value: u8,
};
const KBalance = struct { rows: []const u32, cols: []const u32, harmony: f64, word: replay.Word };
const KTransform = struct { id: u8, name: []const u8 };
const Kamea = struct {
    archon: []const u8,
    name: []const u8,
    planet: types.Planet,
    order: u8,
    magic: u32,
    square: []const []const u16,
    transform: ?KTransform,
    genesis: ?KGenesis,
    cast: ?KCast,
    strokes: []const KStroke,
    balance: KBalance,
};

fn kcell(sq: Square, value: u8, z: f64) KCell {
    const c = square.cellOf(sq, value);
    return .{ .row = c.row, .col = c.col, .value = value, .z = round2(z) };
}

fn pairs(arena: Allocator, cells: []const types.Cell) ![]const [2]u16 {
    const out = try arena.alloc([2]u16, cells.len);
    for (cells, out) |c, *o| o.* = .{ c.row, c.col };
    return out;
}

/// The body of GET /v1/kamea/{archon_id}: {"ok":true,"kamea":{...}}, or null
/// when archon_id names no Archon.
pub fn contractK(arena: Allocator, st: *const State, archon_id: []const u8) !?[]const u8 {
    const b = board(st, archon_id) orelse return null;
    const n = b.n;
    const rows = try arena.alloc([]const u16, n);
    for (rows, 0..) |*r, i| {
        const row = try arena.alloc(u16, n);
        for (row, 0..) |*v, j| v.* = b.sq.get(@intCast(i), @intCast(j));
        r.* = row;
    }

    const genesis: ?KGenesis = if (b.genesis) |g| .{
        .seq = g.seq,
        .provenance = g.ev.provenance,
        .samples = g.ev.samples,
        .attractor = kcell(b.sq, g.ev.attractor.value, g.ev.attractor.z),
        .void = kcell(b.sq, g.ev.void.value, g.ev.void.z),
        .power = round2(g.ev.power),
        .magic_line = g.ev.magic_line,
        .sigil = try pairs(arena, try sigil(arena, b.sq, g.ev.attractor.value, g.ev.void.value)),
    } else null;
    const cast: ?KCast = if (st.castOf(b.archon.id)) |c| .{
        .seq = c.seq,
        .mode = c.ev.mode,
        .provenance = c.ev.provenance,
        .samples = c.ev.samples,
        .attractor = kcell(b.sq, c.ev.attractor.value, c.ev.attractor.z),
        .void = kcell(b.sq, c.ev.void.value, c.ev.void.z),
        .power = round2(c.ev.power),
        .magic_line = c.ev.magic_line,
        .sigil = try pairs(arena, try sigil(arena, b.sq, c.ev.attractor.value, c.ev.void.value)),
        .reading = .{ .attractor = c.ev.reading_attractor, .void = c.ev.reading_void },
    } else null;

    const entries = try st.codexOf(arena, b.archon.id);
    const first = entries.len -| b.sq.len();
    const strokes = try arena.alloc(KStroke, entries.len - first);
    for (strokes, first..) |*s, ordinal| {
        const e = entries[ordinal];
        const cell = replay.cellFor(b.sq, ordinal);
        s.* = .{
            .seq = e.seq,
            .ts = e.ts,
            .kind = e.kind,
            .agent = e.agent,
            .agent_name = if (st.get(e.agent)) |a| a.name else e.agent,
            .agent_kind = agentKind(st, b, e.agent),
            .ordinal = ordinal,
            .row = cell.row,
            .col = cell.col,
            .value = replay.valueFor(n, ordinal),
        };
    }
    const kinds = try arena.alloc([]const u8, entries.len);
    for (entries, kinds) |e, *k| k.* = @tagName(e.kind);
    const bal = replay.balance(b.sq, kinds);

    const k: Kamea = .{
        .archon = b.archon.id,
        .name = b.archon.name,
        .planet = types.planetFor(n),
        .order = n,
        .magic = types.magic(n),
        .square = rows,
        .transform = if (b.transform) |t| .{ .id = @intFromEnum(t), .name = square.transformName(t) } else null,
        .genesis = genesis,
        .cast = cast,
        .strokes = strokes,
        .balance = .{ .rows = try arena.dupe(u32, bal.rows[0..n]), .cols = try arena.dupe(u32, bal.cols[0..n]), .harmony = bal.harmony, .word = bal.word },
    };
    return try std.json.Stringify.valueAlloc(arena, .{ .ok = true, .kamea = k }, .{});
}

// ---- the Seal ----------------------------------------------------------------------

/// The Seal of Completion's input for an Archon: its transformed square, the
/// genesis sigil (empty without a genesis) and every Codex entry of its tree as
/// a stroke. date is already formatted; summary is the retire summary, if any.
pub fn sealInput(arena: Allocator, st: *const State, archon_id: []const u8, summary: ?[]const u8, date: []const u8) !?seal.SealInput {
    const b = board(st, archon_id) orelse return null;
    const sig: []const types.Cell = if (b.genesis) |g| try sigil(arena, b.sq, g.ev.attractor.value, g.ev.void.value) else &.{};
    const entries = try st.codexOf(arena, b.archon.id);
    const strokes = try arena.alloc(seal.SealStroke, entries.len);
    for (entries, strokes, 0..) |e, *s, ordinal| s.* = .{
        .cell = replay.cellFor(b.sq, ordinal),
        .kind = @tagName(e.kind),
        .agent_kind = agentKind(st, b, e.agent),
    };
    return .{
        .archon_name = b.archon.name,
        .goal = b.archon.goal,
        .summary = summary,
        .date = date,
        .square = b.sq,
        .transform = b.transform orelse .id,
        .sigil = sig,
        .strokes = strokes,
    };
}
