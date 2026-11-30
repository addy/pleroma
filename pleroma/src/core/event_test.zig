const std = @import("std");
const event = @import("event.zig");

const ts: i64 = 1795802460000;
const hash = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad";

const golden = [_][]const u8{
    \\{"v":1,"seq":1,"ts":1795802460000,"ev":{"archon_summoned":{"id":"sabaoth","name":"Sabaoth","goal":"ship the login redesign","cwd":"C:\\work\\app"}}}
    ,
    \\{"v":1,"seq":2,"ts":1795802460000,"ev":{"launched":{"agent":"sabaoth","token_hash":"ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad","session_id":"0f8fad5b-d9cb-469f-a165-70867728950e","mode":"start"}}}
    ,
    \\{"v":1,"seq":3,"ts":1795802460000,"ev":{"familiar_spawned":{"id":"sabaoth/tests","archon":"sabaoth","slug":"tests","agent":"custom","worktree":false,"cwd":"C:\\work\\app","harness":"copilot"}}}
    ,
    \\{"v":1,"seq":4,"ts":1795802460000,"ev":{"launched":{"agent":"sabaoth/tests","token_hash":"ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad","mode":"resume"}}}
    ,
    \\{"v":1,"seq":5,"ts":1795802460000,"ev":{"state_changed":{"agent":"sabaoth","from":"working","to":"asking","cause":"ask_opened"}}}
    ,
    \\{"v":1,"seq":6,"ts":1795802460000,"ev":{"legacy_noop":{}}}
    ,
    \\{"v":1,"seq":7,"ts":1795802460000,"ev":{"mail_sent":{"from":"sabaoth/tests","to":"sabaoth","text":"line one\nline two 📬","instruction":false}}}
    ,
    \\{"v":1,"seq":8,"ts":1795802460000,"ev":{"mail_sent":{"from":"pleroma","to":"sabaoth/tests","text":"hi","reply_to":7,"instruction":true}}}
    ,
    \\{"v":1,"seq":9,"ts":1795802460000,"ev":{"mail_read":{"agent":"sabaoth","through":7}}}
    ,
    \\{"v":1,"seq":10,"ts":1795802460000,"ev":{"ask_opened":{"archon":"sabaoth","agent":"sabaoth","kind":"question","text":"Which auth provider?","choices":["Clerk","Auth.js"]}}}
    ,
    \\{"v":1,"seq":11,"ts":1795802460000,"ev":{"ask_closed":{"ask":10,"how":"answered","answer":"Clerk"}}}
    ,
    \\{"v":1,"seq":12,"ts":1795802460000,"ev":{"codex_added":{"agent":"sabaoth/tests","archon":"sabaoth","kind":"checkpoint","text":"done | half\n# not a heading"}}}
    ,
    \\{"v":1,"seq":13,"ts":1795802460000,"ev":{"long_run_reported":{"agent":"sabaoth/tests"}}}
    ,
    \\{"v":1,"seq":14,"ts":1795802460000,"ev":{"mail_withdrawn":{"mail":8}}}
    ,
    \\{"v":1,"seq":15,"ts":1795802460000,"ev":{"rex_bound":{"agent":"sabaoth/tests","session_id":"session:1","window_id":"window:2","block_id":"block:3"}}}
    ,
    \\{"v":1,"seq":16,"ts":1795802460000,"ev":{"familiar_spawned":{"id":"sabaoth/gated","archon":"sabaoth","slug":"gated","agent":"claude","worktree":false,"cwd":"C:\\work\\gated","verify":"echo \"a b\" && exit /b 7","verify_timeout_s":600}}}
    ,
    \\{"v":1,"seq":17,"ts":1795802460000,"ev":{"review_submitted":{"agent":"sabaoth/gated","round":1,"summary":"migrated"}}}
    ,
    \\{"v":1,"seq":18,"ts":1795802460000,"ev":{"verify_started":{"agent":"sabaoth/gated","round":1}}}
    ,
    \\{"v":1,"seq":19,"ts":1795802460000,"ev":{"verify_finished":{"agent":"sabaoth/gated","round":1,"exit_code":7,"timed_out":false,"output_tail":"\"a b\""}}}
    ,
    \\{"v":1,"seq":20,"ts":1795802460000,"ev":{"review_escalated":{"agent":"sabaoth/gated","round":1,"reason":"verify_limit"}}}
    ,
    \\{"v":1,"seq":21,"ts":1795802460000,"ev":{"review_finished":{"agent":"sabaoth/gated","round":1,"verdict":"fix","by":"sabaoth","notes":"use the full zig path"}}}
    ,
    \\{"v":1,"seq":22,"ts":1795802460000,"ev":{"review_cancelled":{"agent":"sabaoth/gated","round":2,"why":"paused"}}}
    ,
    \\{"v":1,"seq":23,"ts":1795802460000,"ev":{"familiar_spawned":{"id":"sabaoth/paid","archon":"sabaoth","slug":"paid","agent":"claude","worktree":false,"cwd":"C:\\work\\paid","billing":"api"}}}
    ,
    \\{"v":1,"seq":24,"ts":1795802460000,"ev":{"familiar_spawned":{"id":"sabaoth/broke","archon":"sabaoth","slug":"broke","agent":"claude","worktree":false,"cwd":"C:\\work\\broke","billing_note":"the API budget for November is used up ($100.40 of $100)"}}}
    ,
    \\{"v":1,"seq":25,"ts":1795802460000,"ev":{"billing_switched":{"agent":"sabaoth/paid","reason":"api_refused","detail":"the API refused the key: Credit balance is too low"}}}
    ,
    \\{"v":1,"seq":26,"ts":1795802460000,"ev":{"aeon_created":{"id":"horos","name":"Horos","cwd":"C:\\Users\\u\\projects\\pleroma-aeons\\horos"}}}
    ,
    \\{"v":1,"seq":27,"ts":1795802460000,"ev":{"state_changed":{"agent":"horos","from":"working","to":"sleeping","cause":"server_stop"}}}
    ,
};

fn lines() [golden.len]event.Line {
    return .{
        .{ .v = 1, .seq = 1, .ts = ts, .ev = .{ .archon_summoned = .{ .id = "sabaoth", .name = "Sabaoth", .goal = "ship the login redesign", .cwd = "C:\\work\\app" } } },
        .{ .v = 1, .seq = 2, .ts = ts, .ev = .{ .launched = .{ .agent = "sabaoth", .token_hash = hash, .session_id = "0f8fad5b-d9cb-469f-a165-70867728950e", .mode = .start } } },
        .{ .v = 1, .seq = 3, .ts = ts, .ev = .{ .familiar_spawned = .{ .id = "sabaoth/tests", .archon = "sabaoth", .slug = "tests", .agent = .custom, .harness = "copilot", .cwd = "C:\\work\\app" } } },
        .{ .v = 1, .seq = 4, .ts = ts, .ev = .{ .launched = .{ .agent = "sabaoth/tests", .token_hash = hash, .mode = .@"resume" } } },
        .{ .v = 1, .seq = 5, .ts = ts, .ev = .{ .state_changed = .{ .agent = "sabaoth", .from = .working, .to = .asking, .cause = .ask_opened } } },
        .{ .v = 1, .seq = 6, .ts = ts, .ev = .{ .legacy_noop = .{} } },
        .{ .v = 1, .seq = 7, .ts = ts, .ev = .{ .mail_sent = .{ .from = "sabaoth/tests", .to = "sabaoth", .text = "line one\nline two 📬" } } },
        .{ .v = 1, .seq = 8, .ts = ts, .ev = .{ .mail_sent = .{ .from = "pleroma", .to = "sabaoth/tests", .text = "hi", .reply_to = 7, .instruction = true } } },
        .{ .v = 1, .seq = 9, .ts = ts, .ev = .{ .mail_read = .{ .agent = "sabaoth", .through = 7 } } },
        .{ .v = 1, .seq = 10, .ts = ts, .ev = .{ .ask_opened = .{ .archon = "sabaoth", .agent = "sabaoth", .kind = .question, .text = "Which auth provider?", .choices = &.{ "Clerk", "Auth.js" } } } },
        .{ .v = 1, .seq = 11, .ts = ts, .ev = .{ .ask_closed = .{ .ask = 10, .how = .answered, .answer = "Clerk" } } },
        .{ .v = 1, .seq = 12, .ts = ts, .ev = .{ .codex_added = .{ .agent = "sabaoth/tests", .archon = "sabaoth", .kind = .checkpoint, .text = "done | half\n# not a heading" } } },
        .{ .v = 1, .seq = 13, .ts = ts, .ev = .{ .long_run_reported = .{ .agent = "sabaoth/tests" } } },
        .{ .v = 1, .seq = 14, .ts = ts, .ev = .{ .mail_withdrawn = .{ .mail = 8 } } },
        .{ .v = 1, .seq = 15, .ts = ts, .ev = .{ .rex_bound = .{ .agent = "sabaoth/tests", .session_id = "session:1", .window_id = "window:2", .block_id = "block:3" } } },
        .{ .v = 1, .seq = 16, .ts = ts, .ev = .{ .familiar_spawned = .{ .id = "sabaoth/gated", .archon = "sabaoth", .slug = "gated", .agent = .claude, .cwd = "C:\\work\\gated", .verify = "echo \"a b\" && exit /b 7", .verify_timeout_s = 600 } } },
        .{ .v = 1, .seq = 17, .ts = ts, .ev = .{ .review_submitted = .{ .agent = "sabaoth/gated", .round = 1, .summary = "migrated" } } },
        .{ .v = 1, .seq = 18, .ts = ts, .ev = .{ .verify_started = .{ .agent = "sabaoth/gated", .round = 1 } } },
        .{ .v = 1, .seq = 19, .ts = ts, .ev = .{ .verify_finished = .{ .agent = "sabaoth/gated", .round = 1, .exit_code = 7, .output_tail = "\"a b\"" } } },
        .{ .v = 1, .seq = 20, .ts = ts, .ev = .{ .review_escalated = .{ .agent = "sabaoth/gated", .round = 1, .reason = .verify_limit } } },
        .{ .v = 1, .seq = 21, .ts = ts, .ev = .{ .review_finished = .{ .agent = "sabaoth/gated", .round = 1, .verdict = .fix, .by = "sabaoth", .notes = "use the full zig path" } } },
        .{ .v = 1, .seq = 22, .ts = ts, .ev = .{ .review_cancelled = .{ .agent = "sabaoth/gated", .round = 2, .why = .paused } } },
        .{ .v = 1, .seq = 23, .ts = ts, .ev = .{ .familiar_spawned = .{ .id = "sabaoth/paid", .archon = "sabaoth", .slug = "paid", .agent = .claude, .cwd = "C:\\work\\paid", .billing = .api } } },
        .{ .v = 1, .seq = 24, .ts = ts, .ev = .{ .familiar_spawned = .{ .id = "sabaoth/broke", .archon = "sabaoth", .slug = "broke", .agent = .claude, .cwd = "C:\\work\\broke", .billing_note = "the API budget for November is used up ($100.40 of $100)" } } },
        .{ .v = 1, .seq = 25, .ts = ts, .ev = .{ .billing_switched = .{ .agent = "sabaoth/paid", .reason = .api_refused, .detail = "the API refused the key: Credit balance is too low" } } },
        .{ .v = 1, .seq = 26, .ts = ts, .ev = .{ .aeon_created = .{ .id = "horos", .name = "Horos", .cwd = "C:\\Users\\u\\projects\\pleroma-aeons\\horos" } } },
        .{ .v = 1, .seq = 27, .ts = ts, .ev = .{ .state_changed = .{ .agent = "horos", .from = .working, .to = .sleeping, .cause = .server_stop } } },
    };
}

test "encode matches each golden line" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for (lines(), golden) |line, want| {
        try std.testing.expectEqualStrings(want, try event.encode(arena.allocator(), line));
    }
}

test "decode then encode gives the same line" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for (golden) |want| {
        const line = try event.decode(arena.allocator(), want);
        try std.testing.expectEqualStrings(want, try event.encode(arena.allocator(), line));
    }
}

test "encoded lines never contain a raw newline or CR" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const line: event.Line = .{ .v = 1, .seq = 1, .ts = ts, .ev = .{ .mail_sent = .{ .from = "a", .to = "b", .text = "x\r\ny\nz\r" } } };
    const out = try event.encode(arena.allocator(), line);
    try std.testing.expect(std.mem.indexOfAny(u8, out, "\r\n") == null);
    const back = try event.decode(arena.allocator(), out);
    try std.testing.expectEqualStrings("x\r\ny\nz\r", back.ev.mail_sent.text);
}

test "decode refuses an unknown event type" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.UnknownField, event.decode(arena.allocator(),
        \\{"v":1,"seq":1,"ts":0,"ev":{"archon_exploded":{}}}
    ));
}

test "decode refuses a newer format version" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.UnsupportedVersion, event.decode(arena.allocator(),
        \\{"v":2,"seq":1,"ts":0,"ev":{"future_thing":{"x":1}}}
    ));
    const v2 = try std.mem.replaceOwned(u8, arena.allocator(), golden[12], "\"v\":1", "\"v\":2");
    try std.testing.expectError(error.UnsupportedVersion, event.decode(arena.allocator(), v2));
}

test "decode fails on a torn line" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.UnexpectedEndOfInput, event.decode(arena.allocator(), golden[0][0..40]));
}

test "decode refuses a line without a version" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const bare = try std.mem.replaceOwned(u8, arena.allocator(), golden[12], "\"v\":1,", "");
    try std.testing.expectError(error.MissingField, event.decode(arena.allocator(), bare));
}

test "decoded strings don't point into the input" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const copy = try std.testing.allocator.dupe(u8, golden[6]);
    defer std.testing.allocator.free(copy);
    const line = try event.decode(arena.allocator(), copy);
    @memset(copy, 'Z');
    try std.testing.expectEqualStrings("line one\nline two 📬", line.ev.mail_sent.text);
}


// ---- Quantum Kamea events --------------------------------------------------

const genesis_golden =
    \\{"v":1,"seq":16,"ts":1795802460000,"ev":{"kamea_genesis":{"archon":"ialdabaoth","provenance":"anu_qrng","transform":"r90","samples":1017,"attractor":{"value":9,"z":2.5},"void":{"value":1,"z":-2},"power":2.5,"magic_line":"row 2","name_drawn":true}}}
;
const cast_golden =
    \\{"v":1,"seq":17,"ts":1795802460000,"ev":{"kamea_cast":{"archon":"ialdabaoth","agent":"ialdabaoth/scout","mode":"cast","provenance":"os_fallback","samples":1017,"attractor":{"value":5,"z":3},"void":{"value":2,"z":-1.5},"power":3,"question":"Which store?","reading_attractor":"sqlite","reading_void":"postgres"}}}
;

test "kamea_genesis and kamea_cast encode and decode" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const g: event.Line = .{ .v = 1, .seq = 16, .ts = ts, .ev = .{ .kamea_genesis = .{
        .archon = "ialdabaoth",
        .provenance = .anu_qrng,
        .transform = .r90,
        .samples = 1017,
        .attractor = .{ .value = 9, .z = 2.5 },
        .void = .{ .value = 1, .z = -2 },
        .power = 2.5,
        .magic_line = "row 2",
        .name_drawn = true,
    } } };
    try std.testing.expectEqualStrings(genesis_golden, try event.encode(a, g));
    const c: event.Line = .{ .v = 1, .seq = 17, .ts = ts, .ev = .{ .kamea_cast = .{
        .archon = "ialdabaoth",
        .agent = "ialdabaoth/scout",
        .mode = .cast,
        .provenance = .os_fallback,
        .samples = 1017,
        .attractor = .{ .value = 5, .z = 3 },
        .void = .{ .value = 2, .z = -1.5 },
        .power = 3,
        .question = "Which store?",
        .reading_attractor = "sqlite",
        .reading_void = "postgres",
    } } };
    try std.testing.expectEqualStrings(cast_golden, try event.encode(a, c));

    // Null optionals are dropped on encode and come back as null.
    const back = try event.decode(a, cast_golden);
    try std.testing.expect(back.ev.kamea_cast.magic_line == null);
    try std.testing.expectEqualStrings("Which store?", back.ev.kamea_cast.question.?);
    try std.testing.expectEqual(@as(f64, -1.5), back.ev.kamea_cast.void.z);
    const gb = try event.decode(a, genesis_golden);
    try std.testing.expectEqual(@import("../kamea/square.zig").Transform.r90, gb.ev.kamea_genesis.transform);
    try std.testing.expectEqualStrings("row 2", gb.ev.kamea_genesis.magic_line.?);
    try std.testing.expect(gb.ev.kamea_genesis.name_drawn);
}

test "a genesis line without the optional fields decodes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const bare =
        \\{"v":1,"seq":3,"ts":1795802460000,"ev":{"kamea_genesis":{"archon":"iao","provenance":"os_fallback","transform":"id","samples":0,"attractor":{"value":1,"z":0},"void":{"value":1,"z":0},"power":0}}}
    ;
    const l = try event.decode(arena.allocator(), bare);
    try std.testing.expect(l.ev.kamea_genesis.magic_line == null);
    try std.testing.expect(!l.ev.kamea_genesis.name_drawn);
}

test "the new Codex kinds round-trip" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]@import("model.zig").CodexKind{ .genesis, .oracle }) |k| {
        const l: event.Line = .{ .v = 1, .seq = 1, .ts = ts, .ev = .{ .codex_added = .{ .agent = "iao", .archon = "iao", .kind = k, .text = "t" } } };
        const back = try event.decode(a, try event.encode(a, l));
        try std.testing.expectEqual(k, back.ev.codex_added.kind);
    }
}

test "legacy v1 agy and conversation_bound lines decode cleanly for historical replay" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const old_archon =
        \\{"v":1,"seq":1,"ts":1795802460000,"ev":{"archon_summoned":{"id":"iao","name":"Iao","goal":"legacy","cwd":"C:\\work\\app","agent":"agy","level":"xhigh"}}}
    ;
    const dec_archon = try event.decode(a, old_archon);
    try std.testing.expectEqual(@as(?@import("model.zig").AgentKind, .custom), dec_archon.ev.archon_summoned.agent);

    const old_fam =
        \\{"v":1,"seq":2,"ts":1795802460000,"ev":{"familiar_spawned":{"id":"iao/old","archon":"iao","slug":"old","agent":"agy","level":"high","worktree":false,"cwd":"C:\\work\\app"}}}
    ;
    const dec_fam = try event.decode(a, old_fam);
    try std.testing.expectEqual(@import("model.zig").AgentKind.custom, dec_fam.ev.familiar_spawned.agent);

    const old_conv =
        \\{"v":1,"seq":3,"ts":1795802460000,"ev":{"conversation_bound":{"agent":"iao/old","conversation_id":"c-123"}}}
    ;
    const dec_conv = try event.decode(a, old_conv);
    try std.testing.expect(dec_conv.ev == .legacy_noop);
}

test "verify_finished's output_capped is written only when set" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const capped =
        \\{"v":1,"seq":19,"ts":1795802460000,"ev":{"verify_finished":{"agent":"sabaoth/gated","round":1,"timed_out":false,"output_tail":"x","output_capped":true}}}
    ;
    const l: event.Line = .{ .v = 1, .seq = 19, .ts = ts, .ev = .{ .verify_finished = .{ .agent = "sabaoth/gated", .round = 1, .output_tail = "x", .output_capped = true } } };
    try std.testing.expectEqualStrings(capped, try event.encode(a, l));
    try std.testing.expectEqual(@as(?bool, true), (try event.decode(a, capped)).ev.verify_finished.output_capped);
    // A line without it, as every line before it, reads as not capped and is written back the same.
    const old = try event.decode(a, golden[18]);
    try std.testing.expect(old.ev.verify_finished.output_capped == null);
    try std.testing.expectEqualStrings(golden[18], try event.encode(a, old));
}

test "a verify result passes only on exit 0 without a timeout" {
    try std.testing.expect((event.VerifyFinished{ .agent = "a", .round = 1, .exit_code = 0, .output_tail = "" }).passed());
    try std.testing.expect(!(event.VerifyFinished{ .agent = "a", .round = 1, .exit_code = 7, .output_tail = "" }).passed());
    try std.testing.expect(!(event.VerifyFinished{ .agent = "a", .round = 1, .exit_code = 0, .timed_out = true, .output_tail = "" }).passed());
    try std.testing.expect(!(event.VerifyFinished{ .agent = "a", .round = 1, .output_tail = "" }).passed());
    try std.testing.expect(!(event.VerifyFinished{ .agent = "a", .round = 1, .exit_code = 0, .output_tail = "", .output_capped = true }).passed());
}

// ---- A3's review events ------------------------------------------------------

const review_golden = [_][]const u8{
    \\{"v":1,"seq":25,"ts":1795802460000,"ev":{"base_recorded":{"agent":"sabaoth/gated","base":"9fceb02d0ae598e95dc970b74767f19372d61af8"}}}
    ,
    \\{"v":1,"seq":26,"ts":1795802460000,"ev":{"packet_requested":{"agent":"sabaoth/gated","round":1}}}
    ,
    \\{"v":1,"seq":27,"ts":1795802460000,"ev":{"review_queued":{"agent":"sabaoth/gated","round":1}}}
    ,
    \\{"v":1,"seq":28,"ts":1795802460000,"ev":{"review_started":{"agent":"sabaoth/gated","round":1,"aeon":"horos","lost":1}}}
    ,
    \\{"v":1,"seq":29,"ts":1795802460000,"ev":{"review_started":{"agent":"sabaoth/gated","round":2,"aeon":"horos"}}}
    ,
};

test "the review events round-trip, and a spawn without review encodes as before" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (review_golden) |want| {
        try std.testing.expectEqualStrings(want, try event.encode(a, try event.decode(a, want)));
    }
    try std.testing.expectEqualStrings("9fceb02d0ae598e95dc970b74767f19372d61af8", (try event.decode(a, review_golden[0])).ev.base_recorded.base);
    try std.testing.expectEqual(@as(u32, 1), (try event.decode(a, review_golden[1])).ev.packet_requested.round);
    try std.testing.expectEqual(@as(u32, 1), (try event.decode(a, review_golden[2])).ev.review_queued.round);
    try std.testing.expectEqual(@as(?u32, 1), (try event.decode(a, review_golden[3])).ev.review_started.lost);

    // A review_started with lost null has no "lost" key.
    const fresh = try event.decode(a, review_golden[4]);
    try std.testing.expect(fresh.ev.review_started.lost == null);
    try std.testing.expectEqualStrings("horos", fresh.ev.review_started.aeon);
    const started: event.Line = .{ .v = 1, .seq = 29, .ts = ts, .ev = .{ .review_started = .{ .agent = "sabaoth/gated", .round = 2, .aeon = "horos" } } };
    const out = try event.encode(a, started);
    try std.testing.expectEqualStrings(review_golden[4], out);
    try std.testing.expect(std.mem.find(u8, out, "\"lost\"") == null);

    // A spawn without review is written byte for byte as before.
    for ([_][]const u8{ golden[2], golden[15] }) |old| {
        const l = try event.decode(a, old);
        try std.testing.expect(l.ev.familiar_spawned.review == null);
        const again = try event.encode(a, l);
        try std.testing.expectEqualStrings(old, again);
        try std.testing.expect(std.mem.find(u8, again, "\"review\"") == null);
    }
    const reviewed: event.Line = .{ .v = 1, .seq = 30, .ts = ts, .ev = .{ .familiar_spawned = .{ .id = "sabaoth/rev", .archon = "sabaoth", .slug = "rev", .agent = .claude, .cwd = "C:\\work\\rev", .review = true } } };
    const spawned = try event.encode(a, reviewed);
    try std.testing.expectEqualStrings(
        \\{"v":1,"seq":30,"ts":1795802460000,"ev":{"familiar_spawned":{"id":"sabaoth/rev","archon":"sabaoth","slug":"rev","agent":"claude","worktree":false,"cwd":"C:\\work\\rev","review":true}}}
    , spawned);
    try std.testing.expect(std.mem.endsWith(u8, spawned, "\"review\":true}}}"));
    try std.testing.expectEqual(@as(?bool, true), (try event.decode(a, spawned)).ev.familiar_spawned.review);
}

test "a review_queued's fingerprint and grant round-trip, and one without them encodes as before" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const with =
        \\{"v":1,"seq":30,"ts":1795802460000,"ev":{"review_queued":{"agent":"sabaoth/gated","round":2,"fingerprint":"f1","author_dir":true}}}
    ;
    const l = try event.decode(a, with);
    try std.testing.expectEqualStrings("f1", l.ev.review_queued.fingerprint.?);
    try std.testing.expectEqual(@as(?bool, true), l.ev.review_queued.author_dir);
    try std.testing.expectEqualStrings(with, try event.encode(a, l));

    // A3a's line has neither, and is written byte for byte as before.
    const old = try event.decode(a, review_golden[2]);
    try std.testing.expect(old.ev.review_queued.fingerprint == null);
    try std.testing.expect(old.ev.review_queued.author_dir == null);
    const again = try event.encode(a, old);
    try std.testing.expectEqualStrings(review_golden[2], again);
    try std.testing.expect(std.mem.find(u8, again, "\"fingerprint\"") == null);
    try std.testing.expect(std.mem.find(u8, again, "\"author_dir\"") == null);
    const requeue: event.Line = .{ .v = 1, .seq = 27, .ts = ts, .ev = .{ .review_queued = .{ .agent = "sabaoth/gated", .round = 1 } } };
    try std.testing.expectEqualStrings(review_golden[2], try event.encode(a, requeue));
}

test "a review_started's author_dir and review_taken round-trip, and an A3a review_started encodes as before" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const with =
        \\{"v":1,"seq":31,"ts":1795802460000,"ev":{"review_started":{"agent":"sabaoth/gated","round":1,"aeon":"horos","lost":1,"author_dir":true}}}
    ;
    const l = try event.decode(a, with);
    try std.testing.expectEqual(@as(?bool, true), l.ev.review_started.author_dir);
    try std.testing.expectEqual(@as(?u32, 1), l.ev.review_started.lost);
    try std.testing.expectEqualStrings(with, try event.encode(a, l));

    const taken =
        \\{"v":1,"seq":32,"ts":1795802460000,"ev":{"review_taken":{"agent":"sabaoth/gated","round":1}}}
    ;
    const t = try event.decode(a, taken);
    try std.testing.expectEqualStrings("sabaoth/gated", t.ev.review_taken.agent);
    try std.testing.expectEqual(@as(u32, 1), t.ev.review_taken.round);
    try std.testing.expectEqualStrings(taken, try event.encode(a, t));
    const made: event.Line = .{ .v = 1, .seq = 32, .ts = ts, .ev = .{ .review_taken = .{ .agent = "sabaoth/gated", .round = 1 } } };
    try std.testing.expectEqualStrings(taken, try event.encode(a, made));

    // A3a's lines have no author_dir, and are written byte for byte as before.
    for ([_][]const u8{ review_golden[3], review_golden[4] }) |old| {
        const o = try event.decode(a, old);
        try std.testing.expect(o.ev.review_started.author_dir == null);
        const again = try event.encode(a, o);
        try std.testing.expectEqualStrings(old, again);
        try std.testing.expect(std.mem.find(u8, again, "\"author_dir\"") == null);
    }

    // New tags are only ever appended, so every older line decodes to the same tag.
    const tags = std.meta.tags(std.meta.Tag(event.Event));
    try std.testing.expectEqual(std.meta.Tag(event.Event).review_taken, tags[tags.len - 4]);
    try std.testing.expectEqual(std.meta.Tag(event.Event).review_started, tags[tags.len - 5]);
}

const approval_golden = [_][]const u8{
    \\{"v":1,"seq":30,"ts":1795802460000,"ev":{"approval_requested":{"archon":"sabaoth","requester":"sabaoth/tests","kind":"merge","repo":"acme/widgets","summary":"merge #12","display":"gh pr merge 12 --squash","action":"{\"pr\":12}","rule":"approve","login":"@work-login","head":"abc123","conditions":["ci","reviewed"]}}}
    ,
    \\{"v":1,"seq":31,"ts":1795802460000,"ev":{"approval_decided":{"request":30,"approved":true,"conditions":["ci"],"note":"after lunch"}}}
    ,
    \\{"v":1,"seq":32,"ts":1795802460000,"ev":{"approval_decided":{"request":30,"approved":false,"conditions":[],"reason":"not today"}}}
    ,
    \\{"v":1,"seq":33,"ts":1795802460000,"ev":{"approval_moved":{"request":30,"to":"waiting","detail":"ci_failed","head":"def456"}}}
    ,
    \\{"v":1,"seq":34,"ts":1795802460000,"ev":{"ask_opened":{"archon":"sabaoth","agent":"sabaoth/tests","kind":"approval","text":"merge #12?","choices":[],"request":30}}}
    ,
};

fn approvalLines() [approval_golden.len]event.Line {
    return .{
        .{ .v = 1, .seq = 30, .ts = ts, .ev = .{ .approval_requested = .{ .archon = "sabaoth", .requester = "sabaoth/tests", .kind = .merge, .repo = "acme/widgets", .summary = "merge #12", .display = "gh pr merge 12 --squash", .action = "{\"pr\":12}", .rule = .approve, .login = "@work-login", .head = "abc123", .conditions = &.{ .ci, .reviewed } } } },
        .{ .v = 1, .seq = 31, .ts = ts, .ev = .{ .approval_decided = .{ .request = 30, .approved = true, .conditions = &.{.ci}, .note = "after lunch" } } },
        .{ .v = 1, .seq = 32, .ts = ts, .ev = .{ .approval_decided = .{ .request = 30, .approved = false, .reason = "not today" } } },
        .{ .v = 1, .seq = 33, .ts = ts, .ev = .{ .approval_moved = .{ .request = 30, .to = .waiting, .detail = "ci_failed", .head = "def456" } } },
        .{ .v = 1, .seq = 34, .ts = ts, .ev = .{ .ask_opened = .{ .archon = "sabaoth", .agent = "sabaoth/tests", .kind = .approval, .text = "merge #12?", .request = 30 } } },
    };
}

test "approval events encode to their golden lines and decode back" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (approvalLines(), approval_golden) |line, want| {
        try std.testing.expectEqualStrings(want, try event.encode(a, line));
        try std.testing.expectEqualStrings(want, try event.encode(a, try event.decode(a, want)));
    }
}

test "an ask_opened line from before requests decodes with no request" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const old = try event.decode(arena.allocator(), golden[9]);
    try std.testing.expectEqual(@as(?u64, null), old.ev.ask_opened.request);
}
