//! Tests for seal.zig: the Seal of Completion in ASCII and SVG.

const std = @import("std");
const types = @import("types.zig");
const square = @import("square.zig");
const replay = @import("replay.zig");
const seal = @import("seal.zig");

const testing = std.testing;
const Cell = types.Cell;

/// Contract K's scene (test/fixtures/kamea/contract-k.json): Saturn turned r90,
/// the genesis sigil from 9 to 1 and the five strokes.
fn fixtureInput(sigil_buf: *[types.max_cells]Cell) seal.SealInput {
    const sq = square.apply(square.agrippa(3), .r90);
    const S = struct {
        const strokes = [_]seal.SealStroke{
            .{ .cell = .{ .row = 1, .col = 0 }, .kind = "genesis", .agent_kind = .archon },
            .{ .cell = .{ .row = 2, .col = 2 }, .kind = "decision", .agent_kind = .archon },
            .{ .cell = .{ .row = 0, .col = 1 }, .kind = "note", .agent_kind = .claude },
            .{ .cell = .{ .row = 0, .col = 2 }, .kind = "result", .agent_kind = .custom },
            .{ .cell = .{ .row = 1, .col = 1 }, .kind = "oracle", .agent_kind = .archon },
        };
    };
    return .{
        .archon_name = "Ialdabaoth",
        .goal = "Build the Quantum Kamea",
        .summary = "All four pillars landed: the squares, the pool, the view and the wiring.",
        .date = "2026-11-27",
        .square = sq,
        .transform = .r90,
        .sigil = square.numberWalk(sq, 9, 1, sigil_buf),
        .strokes = &S.strokes,
    };
}

const hostile = "</svg><script>alert(\"x\")</script> & 'q' <&>\"' \x01bell\nnewline \xff\xfe bad utf8 " ++
    "Unbrokenwordthatgoesonandonandonandonandonandonandonandonandonandonandonandonandonandonandonandonandonandon" ++
    " ünïcødé ✓ and a tail of ordinary words to wrap across several lines of the seal so the cap is reached " ++
    "one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen seventeen " ++
    "eighteen nineteen twenty twenty-one twenty-two twenty-three twenty-four twenty-five twenty-six end";

const kind_cycle = [_][]const u8{ "result", "decision", "files", "note", "checkpoint", "genesis", "oracle", "later" };

/// A busy input of order n: a transform from n, the walk from n^2 down to 1,
/// n^2 + 3 strokes cycling kinds and agents, and hostile goal and summary.
fn busyInput(n: u8, sigil_buf: *[types.max_cells]Cell, strokes: *[types.max_cells + 3]seal.SealStroke) seal.SealInput {
    const t = square.fromByte(n);
    const sq = square.apply(square.agrippa(n), t);
    const nn = @as(usize, n) * n;
    for (strokes[0 .. nn + 3], 0..) |*s, i| s.* = .{
        .cell = replay.cellFor(sq, i),
        .kind = kind_cycle[i % kind_cycle.len],
        .agent_kind = @enumFromInt(i % 3),
    };
    return .{
        .archon_name = "Iao <&> \"'",
        .goal = hostile,
        .summary = hostile,
        .date = "2026-11-27 <&>",
        .square = sq,
        .transform = t,
        .sigil = square.numberWalk(sq, @intCast(nn), 1, sigil_buf),
        .strokes = strokes[0 .. nn + 3],
    };
}

/// A small XML well-formedness check: one root, balanced tags, quoted
/// attributes, and every & the start of one of the five entities.
fn expectWellFormed(xml: []const u8) !void {
    var stack: [64][]const u8 = undefined;
    var depth: usize = 0;
    var roots: usize = 0;
    var i: usize = 0;
    if (std.mem.startsWith(u8, xml, "<?xml")) i = (std.mem.indexOf(u8, xml, "?>") orelse return error.BadProlog) + 2;
    while (i < xml.len) {
        const ch = xml[i];
        if (ch == '&') {
            try expectEntity(xml[i..]);
            i += 1;
        } else if (ch == '>') {
            return error.StrayGt;
        } else if (ch == '<') {
            i += 1;
            if (i < xml.len and xml[i] == '/') {
                i += 1;
                const start = i;
                while (i < xml.len and xml[i] != '>') i += 1;
                if (i >= xml.len) return error.Unterminated;
                if (depth == 0) return error.Unbalanced;
                depth -= 1;
                try testing.expectEqualStrings(stack[depth], xml[start..i]);
                i += 1;
            } else {
                const start = i;
                while (i < xml.len and (std.ascii.isAlphanumeric(xml[i]) or xml[i] == '-' or xml[i] == ':')) i += 1;
                const name = xml[start..i];
                if (name.len == 0) return error.EmptyName;
                var self_closing = false;
                while (true) {
                    if (i >= xml.len) return error.Unterminated;
                    const c = xml[i];
                    if (c == '"') {
                        i += 1;
                        while (i < xml.len and xml[i] != '"') : (i += 1) {
                            if (xml[i] == '<') return error.LtInAttribute;
                            if (xml[i] == '&') try expectEntity(xml[i..]);
                        }
                        if (i >= xml.len) return error.Unterminated;
                        i += 1;
                    } else if (c == '\'') {
                        return error.SingleQuotedAttribute;
                    } else if (c == '<') {
                        return error.LtInTag;
                    } else if (c == '/' and i + 1 < xml.len and xml[i + 1] == '>') {
                        self_closing = true;
                        i += 2;
                        break;
                    } else if (c == '>') {
                        i += 1;
                        break;
                    } else {
                        i += 1;
                    }
                }
                if (depth == 0) roots += 1;
                if (!self_closing) {
                    stack[depth] = name;
                    depth += 1;
                }
            }
        } else {
            if (depth == 0 and !std.ascii.isWhitespace(ch)) return error.TextOutsideRoot;
            if (ch < 0x20 and ch != '\n' and ch != '\t' and ch != '\r') return error.ControlChar;
            i += 1;
        }
    }
    try testing.expectEqual(@as(usize, 0), depth);
    try testing.expectEqual(@as(usize, 1), roots);
    try testing.expect(std.unicode.utf8ValidateSlice(xml));
}

fn expectEntity(s: []const u8) !void {
    for ([_][]const u8{ "&amp;", "&lt;", "&gt;", "&quot;", "&apos;" }) |e| {
        if (std.mem.startsWith(u8, s, e)) return;
    }
    return error.BareAmpersand;
}

/// Every attribute value is checked: no NaN, no infinity, no -0.00, no exponent.
fn expectNoBadNumbers(out: []const u8) !void {
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, out, i, "=\"")) |at| {
        const end = std.mem.indexOfScalarPos(u8, out, at + 2, '"') orelse return error.Unterminated;
        const value = out[at + 2 .. end];
        for ([_][]const u8{ "nan", "NaN", "inf", "-0.00", "e+", "e-0" }) |bad| {
            if (std.mem.indexOf(u8, value, bad) != null) {
                std.debug.print("found {s} in {s}\n", .{ bad, value });
                return error.BadNumber;
            }
        }
        i = end + 1;
    }
}

test "SVG of every order is well-formed, escaped, stable and NaN-free" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (types.min_order..types.max_order + 1) |ni| {
        var sb: [types.max_cells]Cell = undefined;
        var st: [types.max_cells + 3]seal.SealStroke = undefined;
        const in = busyInput(@intCast(ni), &sb, &st);
        const svg = try seal.renderSvg(arena, in);
        try expectWellFormed(svg);
        try expectNoBadNumbers(svg);
        try testing.expect(std.mem.indexOf(u8, svg, "<script") == null);
        try testing.expect(std.mem.indexOf(u8, svg, "&lt;/svg&gt;&lt;script&gt;") != null);
        try testing.expect(std.mem.indexOf(u8, svg, "&amp; &apos;q&apos; &lt;&amp;&gt;&quot;&apos;") != null);
        try testing.expect(std.mem.indexOf(u8, svg, "Iao &lt;&amp;&gt; &quot;&apos;") != null);
        try testing.expect(std.mem.indexOf(u8, svg, "viewBox=\"0 0 600 960\"") != null);
        try testing.expect(std.mem.endsWith(u8, svg, "</svg>\n"));
        // One trajectory segment per consecutive pair of strokes.
        try testing.expectEqual(in.strokes.len - 1, std.mem.count(u8, svg, "class=\"seg\""));
        try testing.expectEqualStrings(svg, try seal.renderSvg(arena, in));
    }
}

test "ASCII of every order is framed, clean and stable" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (types.min_order..types.max_order + 1) |ni| {
        const n: u8 = @intCast(ni);
        var sb: [types.max_cells]Cell = undefined;
        var st: [types.max_cells + 3]seal.SealStroke = undefined;
        const in = busyInput(n, &sb, &st);
        const txt = try seal.renderAscii(arena, in);
        try testing.expect(std.unicode.utf8ValidateSlice(txt));
        for (txt) |c| try testing.expect(c >= 0x20 or c == '\n');
        try testing.expect(std.mem.endsWith(u8, txt, "\n"));
        // n + 1 border lines of n cells each.
        const border = "+" ++ "-----+";
        var want_border: [1 + 6 * types.max_order]u8 = undefined;
        want_border[0] = '+';
        for (0..n) |k| @memcpy(want_border[1 + 6 * k ..][0..6], border[1..]);
        try testing.expectEqual(@as(usize, n) + 1, std.mem.count(u8, txt, want_border[0 .. 1 + 6 * @as(usize, n)]));
        try testing.expect(std.mem.indexOf(u8, txt, "Iao <&>") != null);
        try testing.expectEqualStrings(txt, try seal.renderAscii(arena, in));
    }
}

test "edge inputs: no goal or summary, 0 or 1 stroke, sigil of 0 or 1 cell" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var sb: [types.max_cells]Cell = undefined;
    var in = fixtureInput(&sb);
    in.goal = null;
    in.summary = null;

    in.strokes = &.{};
    in.sigil = &.{};
    var svg = try seal.renderSvg(arena, in);
    try expectWellFormed(svg);
    try testing.expectEqual(@as(usize, 0), std.mem.count(u8, svg, "class=\"seg\""));
    try testing.expectEqual(@as(usize, 0), std.mem.count(u8, svg, "<polyline"));
    try testing.expect(std.mem.indexOf(u8, svg, "points=\"\"") == null);
    try testing.expect(std.mem.indexOf(u8, svg, "Goal") == null);
    _ = try seal.renderAscii(arena, in);

    const one = [_]seal.SealStroke{.{ .cell = .{ .row = 2, .col = 2 }, .kind = "result", .agent_kind = .claude }};
    in.strokes = &one;
    in.sigil = sb[0..1];
    svg = try seal.renderSvg(arena, in);
    try expectWellFormed(svg);
    try expectNoBadNumbers(svg);
    try testing.expectEqual(@as(usize, 0), std.mem.count(u8, svg, "class=\"seg\""));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, svg, "class=\"mark\""));
    try testing.expectEqual(@as(usize, 0), std.mem.count(u8, svg, "<polyline"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, svg, "class=\"sigil-start\""));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, svg, "class=\"sigil-end\""));
    const txt = try seal.renderAscii(arena, in);
    try testing.expect(std.mem.indexOf(u8, txt, "Goal") == null);
}

test "cells outside the square are skipped" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var sb: [types.max_cells]Cell = undefined;
    var in = fixtureInput(&sb);
    const off = [_]seal.SealStroke{
        .{ .cell = .{ .row = 0, .col = 0 }, .kind = "note", .agent_kind = .custom },
        .{ .cell = .{ .row = 7, .col = 0 }, .kind = "note", .agent_kind = .custom },
        .{ .cell = .{ .row = 1, .col = 1 }, .kind = "note", .agent_kind = .custom },
    };
    in.strokes = &off;
    const bad_sigil = [_]Cell{ .{ .row = 0, .col = 0 }, .{ .row = 0, .col = 9 } };
    in.sigil = &bad_sigil;
    const svg = try seal.renderSvg(arena, in);
    try expectWellFormed(svg);
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, svg, "class=\"mark\""));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, svg, "class=\"seg\""));
    _ = try seal.renderAscii(arena, in);
}

test "the segment takes the later stroke's agent colour" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var sb: [types.max_cells]Cell = undefined;
    var in = fixtureInput(&sb);
    const two = [_]seal.SealStroke{
        .{ .cell = .{ .row = 0, .col = 0 }, .kind = "note", .agent_kind = .archon },
        .{ .cell = .{ .row = 1, .col = 1 }, .kind = "note", .agent_kind = .custom },
    };
    in.strokes = &two;
    const svg = try seal.renderSvg(arena, in);
    const at = std.mem.indexOf(u8, svg, "class=\"seg\"").?;
    const line_end = std.mem.indexOfScalarPos(u8, svg, at, '\n').?;
    try testing.expect(std.mem.indexOf(u8, svg[at..line_end], "#B388EB") != null);
}

test "golden 3x3 ASCII seal" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var sb: [types.max_cells]Cell = undefined;
    try testing.expectEqualStrings(golden_ascii, try seal.renderAscii(arena_state.allocator(), fixtureInput(&sb)));
}

test "golden 3x3 SVG seal" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var sb: [types.max_cells]Cell = undefined;
    try testing.expectEqualStrings(golden_svg, try seal.renderSvg(arena_state.allocator(), fixtureInput(&sb)));
}

// Inline, not fixture files: a CRLF checkout (core.autocrlf) would rewrite a
// file's line endings, but a multiline literal's lines always end in \n.
const golden_ascii =
    \\SEAL OF COMPLETION
    \\Ialdabaoth
    \\Saturn - order 3 - magic 15 - transform r90
    \\2026-11-27
    \\
    \\+-----+-----+-----+
    \\|  8* |  3*c|  4*x|
    \\+-----+-----+-----+
    \\|  1#a|  5*a|  9o |
    \\+-----+-----+-----+
    \\|  6* |  7* |  2*a|
    \\+-----+-----+-----+
    \\
    \\Sigil (o start, * path, # end):
    \\  9 -> 8 -> 7 -> 6 -> 5 -> 4 -> 3 -> 2 -> 1
    \\Strokes (value kind/agent; a archon, c claude, x custom):
    \\  1 genesis/a -> 2 decision/a -> 3 note/c -> 4 result/x -> 5 oracle/a
    \\Goal: Build the Quantum Kamea
    \\Summary:
    \\  All four pillars landed: the squares, the pool, the view and the
    \\  wiring.
    \\
;
const golden_svg =
    \\<?xml version="1.0" encoding="UTF-8"?>
    \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 600 960" width="600" height="960" font-family="Georgia, serif">
    \\<title>Seal of Completion: Ialdabaoth</title>
    \\<rect width="600.00" height="960.00" fill="#0B0D12"/>
    \\<text x="300.00" y="48.00" font-size="26.00" fill="#D4A853" text-anchor="middle">SEAL OF COMPLETION</text>
    \\<text x="300.00" y="84.00" font-size="22.00" fill="#EAE4D3" text-anchor="middle">Ialdabaoth</text>
    \\<text x="300.00" y="112.00" font-size="14.00" fill="#EAE4D3" text-anchor="middle">Saturn · order 3 · magic 15 · r90</text>
    \\<g class="grid" fill="none" stroke="#D4A853">
    \\<rect x="60.00" y="140.00" width="480.00" height="480.00" stroke-width="2.00"/>
    \\<line x1="220.00" y1="140.00" x2="220.00" y2="620.00"/>
    \\<line x1="60.00" y1="300.00" x2="540.00" y2="300.00"/>
    \\<line x1="380.00" y1="140.00" x2="380.00" y2="620.00"/>
    \\<line x1="60.00" y1="460.00" x2="540.00" y2="460.00"/>
    \\</g>
    \\<g class="numbers" fill="#EAE4D3" text-anchor="middle" font-size="57.60">
    \\<text x="140.00" y="240.16">8</text>
    \\<text x="300.00" y="240.16">3</text>
    \\<text x="460.00" y="240.16">4</text>
    \\<text x="140.00" y="400.16">1</text>
    \\<text x="300.00" y="400.16">5</text>
    \\<text x="460.00" y="400.16">9</text>
    \\<text x="140.00" y="560.16">6</text>
    \\<text x="300.00" y="560.16">7</text>
    \\<text x="460.00" y="560.16">2</text>
    \\</g>
    \\<g class="sigil" fill="none" stroke="#D4A853" stroke-width="3.00" stroke-linecap="round" stroke-linejoin="round">
    \\<polyline points="460.00,380.00 140.00,220.00 300.00,540.00 140.00,540.00 300.00,380.00 460.00,220.00 300.00,220.00 460.00,540.00 140.00,380.00"/>
    \\<circle class="sigil-start" cx="460.00" cy="380.00" r="19.20"/>
    \\<line class="sigil-end" x1="129.27" y1="401.47" x2="150.73" y2="358.53"/>
    \\</g>
    \\<g class="trajectory" fill="none" stroke-width="2.00" stroke-linecap="round" opacity="0.85">
    \\<line class="seg" x1="188.00" y1="332.00" x2="508.00" y2="492.00" stroke="#D4A853"/>
    \\<line class="seg" x1="508.00" y1="492.00" x2="348.00" y2="172.00" stroke="#D97757"/>
    \\<line class="seg" x1="348.00" y1="172.00" x2="508.00" y2="172.00" stroke="#B388EB"/>
    \\<line class="seg" x1="508.00" y1="172.00" x2="348.00" y2="332.00" stroke="#D4A853"/>
    \\</g>
    \\<g class="marks">
    \\<polygon class="mark" points="188.00,317.60 192.03,327.97 202.40,332.00 192.03,336.03 188.00,346.40 183.97,336.03 173.60,332.00 183.97,327.97" fill="#D4A853"/>
    \\<polygon class="mark" points="508.00,477.60 522.40,492.00 508.00,506.40 493.60,492.00" fill="#D4A853"/>
    \\<circle class="mark" cx="348.00" cy="172.00" r="14.40" fill="none" stroke="#D97757" stroke-width="1.50"/>
    \\<circle class="mark" cx="508.00" cy="172.00" r="14.40" fill="#B388EB"/>
    \\<polygon class="mark" points="348.00,317.60 362.40,332.00 348.00,346.40 333.60,332.00" fill="none" stroke="#D4A853" stroke-width="1.50"/>
    \\</g>
    \\<g class="legend">
    \\<line x1="60.00" y1="648.00" x2="84.00" y2="648.00" stroke="#D4A853"/>
    \\<text x="92.00" y="652.00" font-size="12.00" fill="#EAE4D3">archon</text>
    \\<line x1="180.00" y1="648.00" x2="204.00" y2="648.00" stroke="#D97757"/>
    \\<text x="212.00" y="652.00" font-size="12.00" fill="#EAE4D3">claude</text>
    \\<line x1="300.00" y1="648.00" x2="324.00" y2="648.00" stroke="#B388EB"/>
    \\<text x="332.00" y="652.00" font-size="12.00" fill="#EAE4D3">custom</text>
    \\</g>
    \\<g class="legend" stroke-width="2.00">
    \\<circle class="legend-mark" cx="65.00" cy="674.00" r="5.00" fill="#EAE4D3"/>
    \\<text x="74.00" y="678.00" font-size="11.00" fill="#EAE4D3">result</text>
    \\<polygon class="legend-mark" points="185.00,669.00 190.00,674.00 185.00,679.00 180.00,674.00" fill="#EAE4D3"/>
    \\<text x="194.00" y="678.00" font-size="11.00" fill="#EAE4D3">decision</text>
    \\<rect class="legend-mark" x="300.00" y="669.00" width="10.00" height="10.00" fill="#EAE4D3"/>
    \\<text x="314.00" y="678.00" font-size="11.00" fill="#EAE4D3">files</text>
    \\<circle class="legend-mark" cx="425.00" cy="674.00" r="5.00" fill="none" stroke="#EAE4D3" stroke-width="1.50"/>
    \\<text x="434.00" y="678.00" font-size="11.00" fill="#EAE4D3">note</text>
    \\<polygon class="legend-mark" points="65.00,691.00 70.00,700.00 60.00,700.00" fill="#EAE4D3"/>
    \\<text x="74.00" y="700.00" font-size="11.00" fill="#EAE4D3">checkpoint</text>
    \\<polygon class="legend-mark" points="185.00,691.00 186.40,694.60 190.00,696.00 186.40,697.40 185.00,701.00 183.60,697.40 180.00,696.00 183.60,694.60" fill="#EAE4D3"/>
    \\<text x="194.00" y="700.00" font-size="11.00" fill="#EAE4D3">genesis</text>
    \\<polygon class="legend-mark" points="305.00,691.00 310.00,696.00 305.00,701.00 300.00,696.00" fill="none" stroke="#EAE4D3" stroke-width="1.50"/>
    \\<text x="314.00" y="700.00" font-size="11.00" fill="#EAE4D3">oracle</text>
    \\<path class="legend-mark" d="M420.00 691.00L430.00 701.00M430.00 691.00L420.00 701.00" fill="none" stroke="#EAE4D3" stroke-width="1.50"/>
    \\<text x="434.00" y="700.00" font-size="11.00" fill="#EAE4D3">other</text>
    \\</g>
    \\<text x="60.00" y="736.00" font-size="14.00" fill="#EAE4D3">2026-11-27</text>
    \\<text x="60.00" y="764.00" font-size="14.00" fill="#D4A853">Goal: Build the Quantum Kamea</text>
    \\<text x="60.00" y="792.00" font-size="14.00" fill="#EAE4D3">All four pillars landed: the squares, the pool, the view and the</text>
    \\<text x="60.00" y="812.00" font-size="14.00" fill="#EAE4D3">wiring.</text>
    \\</svg>
    \\
;

