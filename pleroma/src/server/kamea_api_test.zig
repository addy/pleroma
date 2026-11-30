//! GET /v1/kamea/{archon_id}: contract K against test/fixtures/kamea/contract-k.json
//! (the shape the UI's parseKamea reads), the values for a scene built with a
//! FixedEntropy, and who may read it.

const std = @import("std");
const testing = std.testing;
const kit = @import("testkit.zig");
const types = @import("../kamea/types.zig");
const square = @import("../kamea/square.zig");
const oracle = @import("../kamea/oracle.zig");

const gpa = testing.allocator;
const Value = std.json.Value;

/// The JSON type of v; every number kind is one type.
fn typeName(v: Value) []const u8 {
    return switch (v) {
        .null => "null",
        .bool => "bool",
        .integer, .float, .number_string => "number",
        .string => "string",
        .array => "array",
        .object => "object",
    };
}

/// got has the same field names and JSON types as want, recursively. A null on
/// either side matches anything (contract K's nullable fields); arrays compare
/// each element against want's first.
fn expectShape(path: []const u8, want: Value, got: Value) !void {
    if (want == .null or got == .null) return;
    if (!std.mem.eql(u8, typeName(want), typeName(got))) {
        std.debug.print("{s}: want {s}, got {s}\n", .{ path, typeName(want), typeName(got) });
        return error.ShapeMismatch;
    }
    var buf: [256]u8 = undefined;
    switch (want) {
        .object => |wo| {
            if (wo.count() != got.object.count()) {
                std.debug.print("{s}: want {d} fields, got {d}\n", .{ path, wo.count(), got.object.count() });
                return error.ShapeMismatch;
            }
            var it = wo.iterator();
            while (it.next()) |kv| {
                const sub = std.fmt.bufPrint(&buf, "{s}.{s}", .{ path, kv.key_ptr.* }) catch path;
                const g = got.object.get(kv.key_ptr.*) orelse {
                    std.debug.print("{s}: missing\n", .{sub});
                    return error.ShapeMismatch;
                };
                try expectShape(sub, kv.value_ptr.*, g);
            }
        },
        .array => |wa| {
            if (wa.items.len == 0) return;
            for (got.array.items, 0..) |g, i| {
                const sub = std.fmt.bufPrint(&buf, "{s}[{d}]", .{ path, i }) catch path;
                try expectShape(sub, wa.items[0], g);
            }
        },
        else => {},
    }
}

fn readFixture(arena: std.mem.Allocator) !Value {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(testing.io, "test/fixtures/kamea/contract-k.json", arena, .limited(1 << 20));
    return std.json.parseFromSliceLeaky(Value, arena, bytes, .{ .allocate = .alloc_always });
}

/// The fixture's scene on Saturn: genesis (r90), a decision by the Archon, a
/// note by kamea-math (claude), a result by kamea-view (custom), then the Archon's cast.
/// Every burst is zeros, so each cast lands on cell 0.
const Scene = struct {
    bytes: [1025]u8 = undefined,
    fixed: types.FixedEntropy = undefined,
    srv: kit.TestServer = undefined,
    arena_state: std.heap.ArenaAllocator = undefined,

    fn start(s: *Scene) !void {
        s.bytes = @splat(0);
        s.bytes[0] = 1; // r90
        s.fixed = .{ .bytes = &s.bytes, .provenance = .anu_qrng };
        s.arena_state = .init(gpa);
        try s.srv.startOpts(.{ .quantum = s.fixed.entropy() });
    }

    fn build(s: *Scene) !void {
        try s.srv.ok(.user, .{ .summon = .{ .name = "Ialdabaoth", .goal = "the Quantum Kamea", .cwd = "C:\\w" } });
        try s.srv.ok(.{ .agent = "ialdabaoth" }, .{ .codex_add = .{ .kind = .decision, .text = "use Agrippa's squares" } });
        try s.srv.ok(.{ .agent = "ialdabaoth" }, .{ .spawn = .{ .slug = "kamea-math", .agent = .claude } });
        try s.srv.ok(.{ .agent = "ialdabaoth" }, .{ .spawn = .{ .slug = "kamea-view", .agent = .custom, .harness = "codex" } });
        try s.srv.ok(.{ .agent = "ialdabaoth/kamea-math" }, .{ .codex_add = .{ .kind = .note, .text = "tables cited" } });
        try s.srv.ok(.{ .agent = "ialdabaoth/kamea-view" }, .{ .codex_add = .{ .kind = .result, .text = "the [k] view" } });
        s.fixed.bytes = s.bytes[1..]; // the cast: 1024 zeros
        s.fixed.pos = 0;
        try s.srv.ok(.{ .agent = "ialdabaoth" }, .{ .oracle = .{ .mode = .cast } });
    }

    fn stop(s: *Scene) void {
        s.srv.stop();
        s.arena_state.deinit();
    }

    fn a(s: *Scene) std.mem.Allocator {
        return s.arena_state.allocator();
    }

    fn get(s: *Scene, path: []const u8) !kit.TestServer.Reply {
        return s.srv.user(s.a(), .GET, path, null);
    }
};

fn int(v: Value) i64 {
    return v.integer;
}

test "GET /v1/kamea has contract K's shape and the scene's values" {
    var s: Scene = .{};
    try s.start();
    defer s.stop();
    try s.build();

    const r = try s.get("/v1/kamea/ialdabaoth");
    try testing.expectEqual(@as(u16, 200), r.status);
    const got = try std.json.parseFromSliceLeaky(Value, s.a(), r.body, .{ .allocate = .alloc_always });
    const want = try readFixture(s.a());
    try expectShape("$", want, got);

    const k = got.object.get("kamea").?.object;
    const wk = want.object.get("kamea").?.object;
    try testing.expectEqualStrings("ialdabaoth", k.get("archon").?.string);
    try testing.expectEqualStrings("Ialdabaoth", k.get("name").?.string);
    try testing.expectEqualStrings("saturn", k.get("planet").?.string);
    try testing.expectEqual(@as(i64, 3), int(k.get("order").?));
    try testing.expectEqual(@as(i64, 15), int(k.get("magic").?));
    // The fixture's square is Saturn under r90, as here.
    for (wk.get("square").?.array.items, k.get("square").?.array.items) |wrow, grow| {
        for (wrow.array.items, grow.array.items) |w, g| try testing.expectEqual(int(w), int(g));
    }
    try testing.expectEqual(@as(i64, 1), int(k.get("transform").?.object.get("id").?));
    try testing.expectEqualStrings("r90", k.get("transform").?.object.get("name").?.string);

    // Genesis: zeros put every sample on cell 0 (value 8); the Void is cell 1 (3).
    const g = k.get("genesis").?.object;
    try testing.expectEqualStrings("anu_qrng", g.get("provenance").?.string);
    try testing.expectEqual(@as(i64, 1024), int(g.get("samples").?));
    try testing.expectEqual(@as(i64, 8), int(g.get("attractor").?.object.get("value").?));
    try testing.expectEqual(@as(i64, 0), int(g.get("attractor").?.object.get("row").?));
    try testing.expectEqual(@as(i64, 3), int(g.get("void").?.object.get("value").?));
    try testing.expectEqual(@as(i64, 1), int(g.get("void").?.object.get("col").?));
    try testing.expectEqual(@as(f64, 90.51), g.get("attractor").?.object.get("z").?.float);
    try testing.expectEqualStrings("row 1", g.get("magic_line").?.string);
    // The sigil walks 8, 7, 6, 5, 4, 3: (0,0) (2,1) (2,0) (1,1) (0,2) (0,1).
    const want_sigil = [_][2]i64{ .{ 0, 0 }, .{ 2, 1 }, .{ 2, 0 }, .{ 1, 1 }, .{ 0, 2 }, .{ 0, 1 } };
    const sig = g.get("sigil").?.array.items;
    try testing.expectEqual(want_sigil.len, sig.len);
    for (want_sigil, sig) |w, c| {
        try testing.expectEqual(w[0], int(c.array.items[0]));
        try testing.expectEqual(w[1], int(c.array.items[1]));
    }

    const c = k.get("cast").?.object;
    try testing.expectEqualStrings("cast", c.get("mode").?.string);
    try testing.expectEqual(@as(i64, 8), int(c.get("attractor").?.object.get("value").?));
    try testing.expectEqualStrings(oracle.strategyFor(8), c.get("reading").?.object.get("attractor").?.string);
    try testing.expectEqualStrings(oracle.strategyFor(3), c.get("reading").?.object.get("void").?.string);

    // The strokes and balance reproduce the fixture's: the same kinds, writers and square.
    const ws = wk.get("strokes").?.array.items;
    const gs = k.get("strokes").?.array.items;
    try testing.expectEqual(ws.len, gs.len);
    for (ws, gs) |w, st| {
        inline for (.{ "ordinal", "row", "col", "value" }) |f| try testing.expectEqual(int(w.object.get(f).?), int(st.object.get(f).?));
        inline for (.{ "kind", "agent_kind", "agent_name" }) |f| try testing.expectEqualStrings(w.object.get(f).?.string, st.object.get(f).?.string);
    }
    try testing.expectEqualStrings("ialdabaoth/kamea-view", gs[3].object.get("agent").?.string);
    try testing.expectEqual(int(g.get("seq").?) + 1, int(gs[0].object.get("seq").?));
    const wb = wk.get("balance").?.object;
    const gb = k.get("balance").?.object;
    inline for (.{ "rows", "cols" }) |f| {
        for (wb.get(f).?.array.items, gb.get(f).?.array.items) |w, x| try testing.expectEqual(int(w), int(x));
    }
    try testing.expectEqual(wb.get("harmony").?.float, gb.get("harmony").?.float);
    try testing.expectEqualStrings("harmonic", gb.get("word").?.string);
}

test "an Archon from before the Kamea has the plain square and nulls" {
    var srv: kit.TestServer = undefined;
    try srv.start();
    defer srv.stop();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try srv.ok(.user, .{ .summon = .{ .name = "Iao", .goal = "g", .cwd = "C:\\w" } });

    const r = try srv.user(a, .GET, "/v1/kamea/iao", null);
    try testing.expectEqual(@as(u16, 200), r.status);
    const got = try std.json.parseFromSliceLeaky(Value, a, r.body, .{ .allocate = .alloc_always });
    try expectShape("$", try readFixture(a), got);
    const k = got.object.get("kamea").?.object;
    try testing.expectEqualStrings("jupiter", k.get("planet").?.string);
    try testing.expect(k.get("transform").? == .null);
    try testing.expect(k.get("genesis").? == .null);
    try testing.expect(k.get("cast").? == .null);
    try testing.expectEqual(@as(usize, 0), k.get("strokes").?.array.items.len);
    const plain = square.agrippa(4);
    const rows = k.get("square").?.array.items;
    try testing.expectEqual(@as(usize, 4), rows.len);
    for (rows, 0..) |row, i| for (row.array.items, 0..) |v, j| try testing.expectEqual(@as(i64, plain.get(@intCast(i), @intCast(j))), v.integer);
    const bal = k.get("balance").?.object;
    try testing.expectEqual(@as(usize, 4), bal.get("rows").?.array.items.len);
    try testing.expectEqualStrings("forming", bal.get("word").?.string);
}

test "only the user reads the Kamea; an unknown Archon is 404" {
    var s: Scene = .{};
    try s.start();
    defer s.stop();
    try s.build();

    const agent = try s.srv.as(s.a(), "ialdabaoth", .GET, "/v1/kamea/ialdabaoth", null);
    try testing.expectEqual(@as(u16, 403), agent.status);
    const familiar = try s.srv.as(s.a(), "ialdabaoth/kamea-math", .GET, "/v1/kamea/ialdabaoth", null);
    try testing.expectEqual(@as(u16, 403), familiar.status);
    try testing.expectEqual(@as(u16, 401), (try s.srv.request(s.a(), .GET, "/v1/kamea/ialdabaoth", null, null, &.{}, null)).status);
    const missing = try s.get("/v1/kamea/nobody");
    try testing.expectEqual(@as(u16, 404), missing.status);
    try testing.expect(std.mem.find(u8, missing.body, "\"code\":\"no_such_agent\"") != null);
    // A Familiar's id names no Archon; its slash is one encoded segment.
    try testing.expectEqual(@as(u16, 404), (try s.get("/v1/kamea/ialdabaoth%2Fkamea-math")).status);
    try testing.expectEqual(@as(u16, 404), (try s.get("/v1/kamea/ialdabaoth/kamea-math")).status);
    // The id is percent-decoded.
    try testing.expectEqual(@as(u16, 200), (try s.get("/v1/kamea/%69aldabaoth")).status);
}

test "an Archon from before the Kamea that casts: no genesis, its cast, and the last n² strokes" {
    const state_mod = @import("../core/state.zig");
    const event = @import("../core/event.zig");
    const kamea_view = @import("kamea_view.zig");
    const kamea_text = @import("../client/kamea_text.zig");
    var st = state_mod.State.init(gpa);
    defer st.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var seq: u64 = 1;
    const apply = struct {
        fn f(s: *state_mod.State, n: *u64, ev: event.Event) !void {
            try s.apply(.{ .v = event.format_version, .seq = n.*, .ts = kit.t0 + @as(i64, @intCast(n.*)) * 1000, .ev = ev });
            n.* += 1;
        }
    }.f;
    try apply(&st, &seq, .{ .archon_summoned = .{ .id = "ialdabaoth", .name = "Ialdabaoth", .goal = "g", .cwd = "C:\\w" } });
    // Eleven entries on a 9-cell square: the strokes are the last 9, ordinals 2..10.
    const kinds = [_]@import("../core/model.zig").CodexKind{ .note, .decision, .result, .note, .files, .note, .checkpoint, .result, .note, .decision, .note };
    for (kinds) |k| try apply(&st, &seq, .{ .codex_added = .{ .agent = "ialdabaoth", .archon = "ialdabaoth", .kind = k, .text = "t" } });
    // Saturn untransformed: 4 9 2 / 3 5 7 / 8 1 6. Attractor 4 at (0,0), Void 9 at (0,1).
    try apply(&st, &seq, .{ .kamea_cast = .{
        .archon = "ialdabaoth",
        .agent = "ialdabaoth",
        .mode = .cast,
        .provenance = .os_fallback,
        .samples = 1008,
        .attractor = .{ .value = 4, .z = 2.345 },
        .void = .{ .value = 9, .z = -1.5 },
        .power = 2.345,
        .reading_attractor = "go small",
        .reading_void = "stop polishing",
    } });

    const body = (try kamea_view.contractK(a, &st, "ialdabaoth")).?;
    const got = try std.json.parseFromSliceLeaky(Value, a, body, .{ .allocate = .alloc_always });
    try expectShape("$", try readFixture(a), got);
    const k = got.object.get("kamea").?.object;
    try testing.expect(k.get("genesis").? == .null);
    try testing.expect(k.get("transform").? == .null);
    const c = k.get("cast").?.object;
    try testing.expectEqual(@as(u64, seq - 1), @as(u64, @intCast(c.get("seq").?.integer)));
    try testing.expectEqual(@as(i64, 0), int(c.get("attractor").?.object.get("col").?));
    try testing.expectEqual(@as(i64, 1), int(c.get("void").?.object.get("col").?));
    try testing.expectEqual(@as(f64, 2.35), c.get("attractor").?.object.get("z").?.float);
    // The cast's sigil walks 4 to 9 on the plain square.
    try testing.expectEqual(@as(usize, 6), c.get("sigil").?.array.items.len);
    const strokes = k.get("strokes").?.array.items;
    try testing.expectEqual(@as(usize, 9), strokes.len);
    for (strokes, 2..) |s, ordinal| {
        try testing.expectEqual(@as(i64, @intCast(ordinal)), int(s.object.get("ordinal").?));
        try testing.expectEqual(@as(i64, @intCast(ordinal % 9 + 1)), int(s.object.get("value").?));
        try testing.expectEqual(@as(i64, @intCast(ordinal + 2)), int(s.object.get("seq").?));
        try testing.expectEqualStrings("archon", s.object.get("agent_kind").?.string);
    }
    try testing.expectEqualStrings(@tagName(kinds[2]), strokes[0].object.get("kind").?.string);

    const text = try kamea_text.render(a, k, true);
    try testing.expect(std.mem.find(u8, text, "No genesis yet: the plain square.\nCast · os_fallback · Attractor 4 at row 1, col 1 (z 2.35)") != null);
    try testing.expect(std.mem.find(u8, text, "\n   4A   9V   2\n") != null);
    try testing.expect(std.mem.find(u8, text, "\nA Attractor · V Void\n") != null);
    try testing.expect(std.mem.find(u8, text, "* sigil") == null);
    try testing.expect(std.mem.find(u8, text, "\n12 note Ialdabaoth → 2 (1, 3)") != null);
}

test "an Aeon has no Kamea" {
    var s: Scene = .{};
    try s.start();
    defer s.stop();
    try s.srv.horos();
    const r = try s.get("/v1/kamea/horos");
    try testing.expectEqual(@as(u16, 404), r.status);
    try testing.expect(std.mem.find(u8, r.body, "\"code\":\"no_such_agent\"") != null);
}
