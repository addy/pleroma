const std = @import("std");
const testing = std.testing;
const kamea_text = @import("kamea_text.zig");

fn fixture(arena: std.mem.Allocator) !std.json.ObjectMap {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(testing.io, "test/fixtures/kamea/contract-k.json", arena, .limited(1 << 20));
    const v = try std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{ .allocate = .alloc_always });
    return v.object.get("kamea").?.object;
}

const head =
    \\Ialdabaoth (ialdabaoth-2) · Saturn, order 3 · magic 15 · transform r90
    \\Genesis · anu_qrng · Attractor 9 at row 2, col 3 (z 2.31) · Void 1 at row 2, col 1 (z -1.98) · power 2.31
    \\Cast · os_fallback · Attractor 5 at row 2, col 2 (z 2.75) · Void 2 at row 3, col 3 (z -2.04) · power 2.75 · magic line row 2
    \\Reading · Attractor: Ship the smallest slice that proves the idea. · Void: Stop polishing what nobody reads.
    \\
    \\   8*   3*   4*
    \\   1*   5A   9*
    \\   6*   7*   2V
    \\
    \\* sigil · A Attractor · V Void
    \\Balance · rows 2 0 1 · cols 0 0 3 · harmony 0.40 · harmonic
;

test "contract K as text, with the sigil and the cast's Attractor and Void" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try testing.expectEqualStrings(head, try kamea_text.render(a, try fixture(a), false));
}

test "--replay adds one line per stroke" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const want = head ++ "\n\n" ++
        \\Strokes
        \\101 genesis Ialdabaoth → 1 (2, 1)
        \\107 decision Ialdabaoth → 2 (3, 3)
        \\130 note kamea-math → 3 (1, 2)
        \\152 result kamea-view → 4 (1, 3)
        \\160 oracle Ialdabaoth → 5 (2, 2)
    ;
    try testing.expectEqualStrings(want, try kamea_text.render(a, try fixture(a), true));
}

test "before a genesis there are no marks" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const body =
        \\{"archon":"iao","name":"Iao","planet":"jupiter","order":3,"magic":15,"square":[[4,9,2],[3,5,7],[8,1,6]],"transform":null,"genesis":null,"cast":null,"strokes":[],"balance":{"rows":[0,0,0],"cols":[0,0,0],"harmony":0,"word":"forming"}}
    ;
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, body, .{});
    const want =
        \\Iao (iao) · Jupiter, order 3 · magic 15
        \\No genesis yet: the plain square.
        \\
        \\   4    9    2
        \\   3    5    7
        \\   8    1    6
        \\
        \\Balance · rows 0 0 0 · cols 0 0 0 · harmony 0.00 · forming
        \\
        \\Strokes
        \\none yet
    ;
    try testing.expectEqualStrings(want, try kamea_text.render(a, v.object, true));
    try testing.expectError(error.BadReply, kamea_text.render(a, (try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"planet\":\"x\"}", .{})).object, false));
}
