//! The Seal of Completion: a deterministic ASCII and SVG picture of an
//! Archon's square, its Genesis sigil and its Codex trajectory. Pure: no I/O.
//! The same SealInput always gives the same bytes. See
//! docs/superpowers/specs/2026-11-27-quantum-kamea-design.md.

const std = @import("std");
const types = @import("types.zig");
const square = @import("square.zig");
const replay = @import("replay.zig");

const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Cell = types.Cell;
const Square = square.Square;
const Transform = square.Transform;

/// One Codex entry drawn on the square: its cell, its Codex kind tag name
/// ("result", "note", ...) and who wrote it.
pub const SealStroke = struct {
    cell: Cell,
    kind: []const u8,
    agent_kind: replay.AgentKind,
};

pub const SealInput = struct {
    archon_name: []const u8,
    goal: ?[]const u8,
    summary: ?[]const u8,
    date: []const u8,
    /// The transformed square.
    square: Square,
    transform: Transform,
    /// The Genesis sigil, from the Attractor's cell to the Void's.
    sigil: []const Cell,
    /// In seq order; the trajectory joins consecutive strokes.
    strokes: []const SealStroke,
};

pub const obsidian = "#0B0D12";
pub const gold = "#D4A853";
pub const parchment = "#EAE4D3";
pub const ember = "#D97757";
pub const starlight = "#58B8F0";
pub const amethyst = "#B388EB";

/// Ember for claude, Starlight for agy, Amethyst for custom harnesses, Gold for the Archon.
pub fn agentColour(k: replay.AgentKind) []const u8 {
    return switch (k) {
        .archon => gold,
        .claude => ember,
        .agy => starlight,
        .custom => amethyst,
    };
}

fn agentLetter(k: replay.AgentKind) u8 {
    return switch (k) {
        .archon => 'a',
        .claude => 'c',
        .agy => 'g',
        .custom => 'x',
    };
}

const planet_names = [_][]const u8{ "Saturn", "Jupiter", "Mars", "Sun", "Venus", "Mercury", "Moon" };

/// "Saturn" for 3 ... "Moon" for 9.
pub fn planetName(n: u8) []const u8 {
    return planet_names[@intFromEnum(types.planetFor(n))];
}

/// The mark a Codex kind leaves on the seal.
pub const Mark = enum { dot, diamond, block, ring, triangle, star, hollow_diamond, cross };

pub fn markFor(kind: []const u8) Mark {
    const table = [_]struct { []const u8, Mark }{
        .{ "result", .dot },
        .{ "decision", .diamond },
        .{ "files", .block },
        .{ "note", .ring },
        .{ "checkpoint", .triangle },
        .{ "genesis", .star },
        .{ "oracle", .hollow_diamond },
    };
    for (table) |e| if (std.mem.eql(u8, kind, e[0])) return e[1];
    return .cross;
}

// ---- text: sanitise, wrap, escape -------------------------------------------

const replacement = "\u{FFFD}";

/// Valid UTF-8 with no control characters: invalid sequences become U+FFFD,
/// C0 and C1 controls (newlines too) become spaces. XML 1.0 rejects most
/// controls, and a newline would break the ASCII frame.
fn sanitize(arena: Allocator, s: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(arena, s.len);
    var i: usize = 0;
    while (i < s.len) {
        const b = s[i];
        if (b < 0x80) {
            try out.append(arena, if (b < 0x20 or b == 0x7f) ' ' else b);
            i += 1;
            continue;
        }
        const len = std.unicode.utf8ByteSequenceLength(b) catch 0;
        if (len == 0 or i + len > s.len) {
            try out.appendSlice(arena, replacement);
            i += 1;
            continue;
        }
        const seq = s[i..][0..len];
        const cp = std.unicode.utf8Decode(seq) catch {
            try out.appendSlice(arena, replacement);
            i += 1;
            continue;
        };
        if (cp <= 0x9f) {
            try out.append(arena, ' ');
        } else if (cp == 0xfffe or cp == 0xffff) {
            try out.appendSlice(arena, replacement);
        } else {
            try out.appendSlice(arena, seq);
        }
        i += len;
    }
    return out.items;
}

/// Codepoints in valid UTF-8.
fn width(s: []const u8) usize {
    return std.unicode.utf8CountCodepoints(s) catch s.len;
}

/// The byte length of the first k codepoints of valid UTF-8.
fn prefixLen(s: []const u8, k: usize) usize {
    var i: usize = 0;
    var cps: usize = 0;
    while (i < s.len and cps < k) : (cps += 1) i += std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
    return @min(i, s.len);
}

/// Sanitises text and wraps it into lines of at most cols codepoints, breaking
/// at spaces and hard-breaking longer words. Past max_lines the last line is
/// cut and ends in ellipsis.
fn wrap(arena: Allocator, raw: []const u8, cols: usize, max_lines: usize, ellipsis: []const u8) Allocator.Error![]const []const u8 {
    const text = try sanitize(arena, raw);
    var lines: std.ArrayList([]const u8) = .empty;
    var cur: std.ArrayList(u8) = .empty;
    var cur_w: usize = 0;
    var it = std.mem.tokenizeScalar(u8, text, ' ');
    while (it.next()) |first| {
        var word = first;
        while (word.len > 0) {
            const ww = width(word);
            if (cur_w > 0 and cur_w + 1 + ww <= cols) {
                try cur.append(arena, ' ');
                try cur.appendSlice(arena, word);
                cur_w += 1 + ww;
                word = "";
            } else if (cur_w > 0) {
                try lines.append(arena, try cur.toOwnedSlice(arena));
                cur_w = 0;
            } else if (ww <= cols) {
                try cur.appendSlice(arena, word);
                cur_w = ww;
                word = "";
            } else {
                const cut = prefixLen(word, cols);
                try lines.append(arena, word[0..cut]);
                word = word[cut..];
            }
        }
    }
    if (cur_w > 0) try lines.append(arena, try cur.toOwnedSlice(arena));
    if (lines.items.len > max_lines) {
        const last = lines.items[max_lines - 1];
        const keep = prefixLen(last, cols - width(ellipsis));
        lines.items[max_lines - 1] = try std.mem.concat(arena, u8, &.{ last[0..keep], ellipsis });
        lines.items.len = max_lines;
    }
    return lines.items;
}

/// Writes s with & < > " ' as XML entities.
fn writeEscaped(w: *Writer, s: []const u8) Writer.Error!void {
    for (s) |c| switch (c) {
        '&' => try w.writeAll("&amp;"),
        '<' => try w.writeAll("&lt;"),
        '>' => try w.writeAll("&gt;"),
        '"' => try w.writeAll("&quot;"),
        '\'' => try w.writeAll("&apos;"),
        else => try w.writeByte(c),
    };
}

// ---- geometry, in hundredths of a viewBox unit -------------------------------

const view_w: i64 = 60000;
const view_h: i64 = 96000;
const grid_x: i64 = 6000;
const grid_y: i64 = 14000;
const grid_span: i64 = 48000;

const Pt = struct { x: i64, y: i64 };

/// A coordinate in hundredths, printed with exactly two decimals.
fn writeNum(w: *Writer, v: i64) Writer.Error!void {
    const a = @abs(v);
    if (v < 0) try w.writeByte('-');
    try w.print("{d}.{d:0>2}", .{ a / 100, a % 100 });
}

fn attr(w: *Writer, name: []const u8, v: i64) Writer.Error!void {
    try w.print(" {s}=\"", .{name});
    try writeNum(w, v);
    try w.writeByte('"');
}

fn writePt(w: *Writer, p: Pt) Writer.Error!void {
    try writeNum(w, p.x);
    try w.writeByte(',');
    try writeNum(w, p.y);
}

const Layout = struct {
    n: u8,
    cell: i64,

    fn init(n: u8) Layout {
        return .{ .n = n, .cell = @divTrunc(grid_span, n) };
    }

    fn span(l: Layout) i64 {
        return l.cell * l.n;
    }

    fn centre(l: Layout, c: Cell) Pt {
        return .{ .x = grid_x + c.col * l.cell + @divTrunc(l.cell, 2), .y = grid_y + c.row * l.cell + @divTrunc(l.cell, 2) };
    }

    /// Where a stroke's mark sits: up and right of the centre, clear of the number.
    fn markAt(l: Layout, c: Cell) Pt {
        const p = l.centre(c);
        const off = @divTrunc(l.cell * 30, 100);
        return .{ .x = p.x + off, .y = p.y - off };
    }

    fn inside(l: Layout, c: Cell) bool {
        return c.row < l.n and c.col < l.n;
    }
};

fn writeMark(w: *Writer, class: []const u8, mark: Mark, p: Pt, s: i64, colour: []const u8) Writer.Error!void {
    switch (mark) {
        .dot, .ring => {
            try w.print("<circle class=\"{s}\"", .{class});
            try attr(w, "cx", p.x);
            try attr(w, "cy", p.y);
            try attr(w, "r", s);
            if (mark == .dot) {
                try w.print(" fill=\"{s}\"/>\n", .{colour});
            } else {
                try w.print(" fill=\"none\" stroke=\"{s}\" stroke-width=\"1.50\"/>\n", .{colour});
            }
        },
        .block => {
            try w.print("<rect class=\"{s}\"", .{class});
            try attr(w, "x", p.x - s);
            try attr(w, "y", p.y - s);
            try attr(w, "width", 2 * s);
            try attr(w, "height", 2 * s);
            try w.print(" fill=\"{s}\"/>\n", .{colour});
        },
        .diamond, .hollow_diamond, .triangle, .star => {
            var pts: [8]Pt = undefined;
            const k: usize = switch (mark) {
                .diamond, .hollow_diamond => blk: {
                    pts[0..4].* = .{ .{ .x = p.x, .y = p.y - s }, .{ .x = p.x + s, .y = p.y }, .{ .x = p.x, .y = p.y + s }, .{ .x = p.x - s, .y = p.y } };
                    break :blk 4;
                },
                .triangle => blk: {
                    const d = @divTrunc(s * 80, 100);
                    pts[0..3].* = .{ .{ .x = p.x, .y = p.y - s }, .{ .x = p.x + s, .y = p.y + d }, .{ .x = p.x - s, .y = p.y + d } };
                    break :blk 3;
                },
                else => blk: {
                    const i = @divTrunc(s * 28, 100);
                    pts = .{
                        .{ .x = p.x, .y = p.y - s }, .{ .x = p.x + i, .y = p.y - i },
                        .{ .x = p.x + s, .y = p.y }, .{ .x = p.x + i, .y = p.y + i },
                        .{ .x = p.x, .y = p.y + s }, .{ .x = p.x - i, .y = p.y + i },
                        .{ .x = p.x - s, .y = p.y }, .{ .x = p.x - i, .y = p.y - i },
                    };
                    break :blk 8;
                },
            };
            try w.print("<polygon class=\"{s}\" points=\"", .{class});
            for (pts[0..k], 0..) |q, j| {
                if (j > 0) try w.writeByte(' ');
                try writePt(w, q);
            }
            if (mark == .hollow_diamond) {
                try w.print("\" fill=\"none\" stroke=\"{s}\" stroke-width=\"1.50\"/>\n", .{colour});
            } else {
                try w.print("\" fill=\"{s}\"/>\n", .{colour});
            }
        },
        .cross => {
            try w.print("<path class=\"{s}\" d=\"M", .{class});
            try writeNum(w, p.x - s);
            try w.writeByte(' ');
            try writeNum(w, p.y - s);
            try w.writeByte('L');
            try writeNum(w, p.x + s);
            try w.writeByte(' ');
            try writeNum(w, p.y + s);
            try w.writeByte('M');
            try writeNum(w, p.x + s);
            try w.writeByte(' ');
            try writeNum(w, p.y - s);
            try w.writeByte('L');
            try writeNum(w, p.x - s);
            try w.writeByte(' ');
            try writeNum(w, p.y + s);
            try w.print("\" fill=\"none\" stroke=\"{s}\" stroke-width=\"1.50\"/>\n", .{colour});
        },
    }
}

fn writeLine(w: *Writer, class: ?[]const u8, a: Pt, b: Pt, stroke: ?[]const u8) Writer.Error!void {
    try w.writeAll("<line");
    if (class) |c| try w.print(" class=\"{s}\"", .{c});
    try attr(w, "x1", a.x);
    try attr(w, "y1", a.y);
    try attr(w, "x2", b.x);
    try attr(w, "y2", b.y);
    if (stroke) |s| try w.print(" stroke=\"{s}\"", .{s});
    try w.writeAll("/>\n");
}

fn writeText(w: *Writer, x: i64, y: i64, size: i64, fill: []const u8, anchor: ?[]const u8, text: []const u8) Writer.Error!void {
    try w.writeAll("<text");
    try attr(w, "x", x);
    try attr(w, "y", y);
    try attr(w, "font-size", size);
    try w.print(" fill=\"{s}\"", .{fill});
    if (anchor) |a| try w.print(" text-anchor=\"{s}\"", .{a});
    try w.writeByte('>');
    try writeEscaped(w, text);
    try w.writeAll("</text>\n");
}

const summary_cols = 64;
const goal_lines = 2;
const summary_lines = 6;

pub fn renderSvg(arena: Allocator, in: SealInput) ![]u8 {
    var aw: Writer.Allocating = .init(arena);
    writeSvg(&aw.writer, arena, in) catch return error.OutOfMemory;
    return aw.written();
}

fn writeSvg(w: *Writer, arena: Allocator, in: SealInput) !void {
    const n = in.square.n;
    std.debug.assert(n >= types.min_order and n <= types.max_order);
    const lay = Layout.init(n);
    const name = try sanitize(arena, in.archon_name);

    try w.writeAll("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n");
    try w.writeAll("<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 600 960\" width=\"600\" height=\"960\" font-family=\"Georgia, serif\">\n");
    try w.writeAll("<title>Seal of Completion: ");
    try writeEscaped(w, name);
    try w.writeAll("</title>\n");
    try w.writeAll("<rect");
    try attr(w, "width", view_w);
    try attr(w, "height", view_h);
    try w.print(" fill=\"{s}\"/>\n", .{obsidian});

    // Header: the name, then planet, order, magic constant and transform.
    try writeText(w, 30000, 4800, 2600, gold, "middle", "SEAL OF COMPLETION");
    try writeText(w, 30000, 8400, 2200, parchment, "middle", name);
    const facts = try std.fmt.allocPrint(arena, "{s} · order {d} · magic {d} · {s}", .{ planetName(n), n, types.magic(n), square.transformName(in.transform) });
    try writeText(w, 30000, 11200, 1400, parchment, "middle", facts);

    // The grid, in Burnished Gold.
    const span = lay.span();
    try w.print("<g class=\"grid\" fill=\"none\" stroke=\"{s}\">\n", .{gold});
    try w.writeAll("<rect");
    try attr(w, "x", grid_x);
    try attr(w, "y", grid_y);
    try attr(w, "width", span);
    try attr(w, "height", span);
    try w.writeAll(" stroke-width=\"2.00\"/>\n");
    for (1..n) |k| {
        const d = @as(i64, @intCast(k)) * lay.cell;
        try writeLine(w, null, .{ .x = grid_x + d, .y = grid_y }, .{ .x = grid_x + d, .y = grid_y + span }, null);
        try writeLine(w, null, .{ .x = grid_x, .y = grid_y + d }, .{ .x = grid_x + span, .y = grid_y + d }, null);
    }
    try w.writeAll("</g>\n");

    // The numbers, in Parchment.
    const fs = @divTrunc(lay.cell * 36, 100);
    try w.print("<g class=\"numbers\" fill=\"{s}\" text-anchor=\"middle\"", .{parchment});
    try attr(w, "font-size", fs);
    try w.writeAll(">\n");
    for (0..n) |r| for (0..n) |c| {
        const cell: Cell = .{ .row = @intCast(r), .col = @intCast(c) };
        const p = lay.centre(cell);
        try w.writeAll("<text");
        try attr(w, "x", p.x);
        try attr(w, "y", p.y + @divTrunc(fs * 35, 100));
        try w.print(">{d}</text>\n", .{in.square.get(cell.row, cell.col)});
    };
    try w.writeAll("</g>\n");

    // The Genesis sigil: a Gold polyline, a circle at its start, a bar at its end.
    var sig: std.ArrayList(Pt) = .empty;
    for (in.sigil) |c| if (lay.inside(c)) try sig.append(arena, lay.centre(c));
    if (sig.items.len > 0) {
        try w.print("<g class=\"sigil\" fill=\"none\" stroke=\"{s}\" stroke-width=\"3.00\" stroke-linecap=\"round\" stroke-linejoin=\"round\">\n", .{gold});
        if (sig.items.len >= 2) {
            try w.writeAll("<polyline points=\"");
            for (sig.items, 0..) |p, j| {
                if (j > 0) try w.writeByte(' ');
                try writePt(w, p);
            }
            try w.writeAll("\"/>\n");
        }
        const start = sig.items[0];
        try w.writeAll("<circle class=\"sigil-start\"");
        try attr(w, "cx", start.x);
        try attr(w, "cy", start.y);
        try attr(w, "r", @divTrunc(lay.cell * 12, 100));
        try w.writeAll("/>\n");
        const end = sig.items[sig.items.len - 1];
        // The bar is square to the last segment; horizontal for a one-cell sigil.
        var ux: f64 = 1;
        var uy: f64 = 0;
        if (sig.items.len >= 2) {
            const prev = sig.items[sig.items.len - 2];
            const dx: f64 = @floatFromInt(end.x - prev.x);
            const dy: f64 = @floatFromInt(end.y - prev.y);
            const len = @sqrt(dx * dx + dy * dy);
            if (len > 0) {
                ux = -dy / len;
                uy = dx / len;
            }
        }
        const h: f64 = @floatFromInt(@divTrunc(lay.cell * 15, 100));
        const bx: i64 = @intFromFloat(@round(ux * h));
        const by: i64 = @intFromFloat(@round(uy * h));
        try writeLine(w, "sigil-end", .{ .x = end.x - bx, .y = end.y - by }, .{ .x = end.x + bx, .y = end.y + by }, null);
        try w.writeAll("</g>\n");
    }

    // The Codex trajectory: a segment per consecutive pair, in the later stroke's colour.
    var strokes: std.ArrayList(SealStroke) = .empty;
    for (in.strokes) |s| if (lay.inside(s.cell)) try strokes.append(arena, s);
    const ms = @divTrunc(lay.cell * 9, 100);
    if (strokes.items.len > 0) {
        try w.writeAll("<g class=\"trajectory\" fill=\"none\" stroke-width=\"2.00\" stroke-linecap=\"round\" opacity=\"0.85\">\n");
        for (strokes.items[1..], 1..) |s, j| {
            try writeLine(w, "seg", lay.markAt(strokes.items[j - 1].cell), lay.markAt(s.cell), agentColour(s.agent_kind));
        }
        try w.writeAll("</g>\n<g class=\"marks\">\n");
        for (strokes.items) |s| try writeMark(w, "mark", markFor(s.kind), lay.markAt(s.cell), ms, agentColour(s.agent_kind));
        try w.writeAll("</g>\n");
    }

    // The legend: agent colours, then the mark of each Codex kind.
    const legend_y = grid_y + span + 3200;
    try w.writeAll("<g class=\"legend\">\n");
    const agents = [_]replay.AgentKind{ .archon, .claude, .agy };
    for (agents, 0..) |a, k| {
        const x = grid_x + @as(i64, @intCast(k)) * 12000;
        try writeLine(w, null, .{ .x = x, .y = legend_y - 400 }, .{ .x = x + 2400, .y = legend_y - 400 }, agentColour(a));
        try writeText(w, x + 3200, legend_y, 1200, parchment, null, @tagName(a));
    }
    try w.writeAll("</g>\n<g class=\"legend\" stroke-width=\"2.00\">\n");
    const kinds = [_][]const u8{ "result", "decision", "files", "note", "checkpoint", "genesis", "oracle", "other" };
    for (kinds, 0..) |kind, k| {
        const x = grid_x + @as(i64, @intCast(k % 4)) * 12000;
        const y = legend_y + 2600 + @as(i64, @intCast(k / 4)) * 2200;
        try writeMark(w, "legend-mark", markFor(kind), .{ .x = x + 500, .y = y - 400 }, 500, parchment);
        try writeText(w, x + 1400, y, 1100, parchment, null, kind);
    }
    try w.writeAll("</g>\n");

    // The date, the goal and the summary.
    var y = legend_y + 8400;
    try writeText(w, grid_x, y, 1400, parchment, null, try sanitize(arena, in.date));
    y += 2800;
    if (in.goal) |g| {
        const lines = try wrap(arena, try std.mem.concat(arena, u8, &.{ "Goal: ", g }), summary_cols, goal_lines, "…");
        for (lines) |line| {
            try writeText(w, grid_x, y, 1400, gold, null, line);
            y += 2000;
        }
        y += 800;
    }
    if (in.summary) |s| {
        for (try wrap(arena, s, summary_cols, summary_lines, "…")) |line| {
            try writeText(w, grid_x, y, 1400, parchment, null, line);
            y += 2000;
        }
    }
    try w.writeAll("</svg>\n");
}

// ---- ASCII ---------------------------------------------------------------------

const ascii_cols = 72;

pub fn renderAscii(arena: Allocator, in: SealInput) ![]u8 {
    var aw: Writer.Allocating = .init(arena);
    writeAscii(&aw.writer, arena, in) catch return error.OutOfMemory;
    return aw.written();
}

/// Writes tokens joined by sep, wrapped at ascii_cols with every line indented.
fn writeJoined(w: *Writer, tokens: []const []const u8, sep: []const u8, indent: []const u8) Writer.Error!void {
    var col: usize = 0;
    for (tokens, 0..) |t, j| {
        const tw = width(t);
        if (j == 0) {
            try w.writeAll(indent);
            col = indent.len;
        } else if (col + sep.len + tw > ascii_cols) {
            try w.print("{s}\n{s}", .{ std.mem.trimEnd(u8, sep, " "), indent });
            col = indent.len;
        } else {
            try w.writeAll(sep);
            col += sep.len;
        }
        try w.writeAll(t);
        col += tw;
    }
    if (tokens.len > 0) try w.writeByte('\n');
}

fn writeAscii(w: *Writer, arena: Allocator, in: SealInput) !void {
    const n = in.square.n;
    std.debug.assert(n >= types.min_order and n <= types.max_order);
    const lay = Layout.init(n);

    try w.writeAll("SEAL OF COMPLETION\n");
    try w.print("{s}\n", .{try sanitize(arena, in.archon_name)});
    try w.print("{s} - order {d} - magic {d} - transform {s}\n", .{ planetName(n), n, types.magic(n), square.transformName(in.transform) });
    try w.print("{s}\n\n", .{try sanitize(arena, in.date)});

    // Per cell: the sigil mark (o start, * path, # end) and the latest stroke's agent.
    var sig_mark: [types.max_cells]u8 = @splat(' ');
    var agent_mark: [types.max_cells]u8 = @splat(' ');
    var sig_values: std.ArrayList([]const u8) = .empty;
    var first: ?usize = null;
    var last: usize = 0;
    for (in.sigil) |c| {
        if (!lay.inside(c)) continue;
        const i = c.index(n);
        sig_mark[i] = '*';
        if (first == null) first = i;
        last = i;
        try sig_values.append(arena, try std.fmt.allocPrint(arena, "{d}", .{in.square.get(c.row, c.col)}));
    }
    if (first) |f| {
        sig_mark[last] = '#';
        sig_mark[f] = 'o';
    }
    var stroke_tokens: std.ArrayList([]const u8) = .empty;
    for (in.strokes) |s| {
        if (!lay.inside(s.cell)) continue;
        agent_mark[s.cell.index(n)] = agentLetter(s.agent_kind);
        try stroke_tokens.append(arena, try std.fmt.allocPrint(arena, "{d} {s}/{c}", .{
            in.square.get(s.cell.row, s.cell.col), try sanitize(arena, s.kind), agentLetter(s.agent_kind),
        }));
    }

    for (0..n) |r| {
        try w.writeByte('+');
        for (0..n) |_| try w.writeAll("-----+");
        try w.writeAll("\n|");
        for (0..n) |c| {
            const i = r * n + c;
            try w.print(" {d:>2}{c}{c}|", .{ in.square.cells[i], sig_mark[i], agent_mark[i] });
        }
        try w.writeByte('\n');
    }
    try w.writeByte('+');
    for (0..n) |_| try w.writeAll("-----+");
    try w.writeAll("\n\n");

    if (sig_values.items.len > 0) {
        try w.writeAll("Sigil (o start, * path, # end):\n");
        try writeJoined(w, sig_values.items, " -> ", "  ");
    } else {
        try w.writeAll("Sigil: none\n");
    }
    if (stroke_tokens.items.len > 0) {
        try w.writeAll("Strokes (value kind/agent; a archon, c claude, g agy):\n");
        try writeJoined(w, stroke_tokens.items, " -> ", "  ");
    } else {
        try w.writeAll("Strokes: none\n");
    }
    if (in.goal) |g| {
        const lines = try wrap(arena, g, ascii_cols - 6, std.math.maxInt(usize), "...");
        for (lines, 0..) |line, j| try w.print("{s}{s}\n", .{ if (j == 0) "Goal: " else "      ", line });
    }
    if (in.summary) |s| {
        const lines = try wrap(arena, s, ascii_cols - 2, std.math.maxInt(usize), "...");
        if (lines.len > 0) try w.writeAll("Summary:\n");
        for (lines) |line| try w.print("  {s}\n", .{line});
    }
}
