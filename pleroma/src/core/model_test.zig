const std = @import("std");
const m = @import("model.zig");

const t = std.testing;

// The role icons (Nerd Fonts 3.4.0): md-crown, md-owl, md-star_four_points.
const crown_icon = "\u{F01A5}";
const owl_icon = "\u{F03D2}";
const star_icon = "\u{F0AE2}";

test "title formats each role" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try t.expectEqualStrings(crown_icon ++ " Sabaoth · asking", try m.title(a, .archon, "Sabaoth", .claude, .asking));
    try t.expectEqualStrings(owl_icon ++ " fix-auth · working", try m.title(a, .familiar, "fix-auth", .claude, .working));
    try t.expectEqualStrings(crown_icon ++ " Iao · sleeping requested", try m.title(a, .archon, "Iao", .claude, .sleeping_requested));
    try t.expectEqualStrings(crown_icon ++ " Sabaoth ◈ · working", try m.title(a, .archon, "Sabaoth", .custom, .working));
    try t.expectEqualStrings(owl_icon ++ " bot ◎ · working", try m.titleWithGlyph(a, .familiar, "bot", .custom, "◎", .working));
}

test "billedTitle marks an API Familiar with $" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try t.expectEqualStrings(owl_icon ++ " fix-auth $ · working", try m.billedTitle(a, .familiar, "fix-auth", .claude, .api, .working));
    try t.expectEqualStrings(owl_icon ++ " bot ◈ $ · waiting", try m.billedTitle(a, .familiar, "bot", .custom, .api, .waiting));
    try t.expectEqualStrings(
        try m.title(a, .familiar, "fix-auth", .claude, .working),
        try m.billedTitle(a, .familiar, "fix-auth", .claude, .subscription, .working),
    );
}

test "validateSlug accepts plain slugs" {
    for ([_][]const u8{ "fix-auth", "a", "t2", "abcdefghijklmnopqrstuvwx" }) |s| {
        try m.validateSlug(s);
    }
}

test "validateSlug refuses unsafe names" {
    const E = m.SlugError;
    const cases = [_]struct { []const u8, E }{
        .{ "", E.Empty },
        .{ "abcdefghijklmnopqrstuvwxy", E.TooLong },
        .{ "Fix", E.BadChar },
        .{ "CON", E.BadChar },
        .{ "a/b", E.BadChar },
        .{ "a\\b", E.BadChar },
        .{ "../x", E.BadChar },
        .{ "x.", E.BadChar },
        .{ "a b", E.BadChar },
        .{ "é", E.BadChar },
        .{ "-x", E.BadEdge },
        .{ "x-", E.BadEdge },
        .{ "archon", E.Reserved },
        .{ "user", E.Reserved },
        .{ "pleroma", E.Reserved },
        .{ "system", E.Reserved },
        .{ "index", E.Reserved },
        .{ "sabaoth", E.Reserved },
        .{ "con", E.Reserved },
        .{ "nul", E.Reserved },
        .{ "com1", E.Reserved },
        .{ "lpt9", E.Reserved },
    };
    for (cases) |c| try t.expectError(c[1], m.validateSlug(c[0]));
}

test "poolName is case-insensitive" {
    try t.expectEqualStrings("Sabaoth", m.poolName("sabaoth").?);
    try t.expectEqualStrings("Iao", m.poolName("IAO").?);
    try t.expectEqual(@as(?[]const u8, null), m.poolName("Barbelo"));
    try t.expectEqual(@as(?[]const u8, null), m.poolName(""));
}

test "ids" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try t.expectEqualStrings("sabaoth", try m.archonId(a, "Sabaoth", 1));
    try t.expectEqualStrings("sabaoth-2", try m.archonId(a, "Sabaoth", 2));
    try t.expectEqualStrings("sabaoth-2/fix-auth", try m.familiarId(a, "sabaoth-2", "fix-auth"));
}

test "in_review is a live Familiar state that keeps its token" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    try t.expect(m.validFor(.in_review, .familiar));
    try t.expect(!m.validFor(.in_review, .archon));
    try t.expect(m.isLiveFamiliar(.in_review));
    try t.expect(!m.expectsExit(.in_review));
    try t.expect(!m.isFinal(.in_review));
    try t.expectEqualStrings("in review", m.stateWord(.in_review));
    try t.expectEqualStrings(owl_icon ++ " fix-auth · in review", try m.title(arena_state.allocator(), .familiar, "fix-auth", .claude, .in_review));
}

test "state classes" {
    for (std.enums.values(m.AgentState)) |s| {
        const live = switch (s) {
            .starting, .working, .waiting, .blocked, .in_review, .pausing => true,
            else => false,
        };
        const exit = switch (s) {
            .pausing, .paused, .sleeping_requested, .sleeping, .done, .failed, .retired => true,
            else => false,
        };
        const final = switch (s) {
            .done, .failed, .retired => true,
            else => false,
        };
        try t.expectEqual(live, m.isLiveFamiliar(s));
        try t.expectEqual(exit, m.expectsExit(s));
        try t.expectEqual(final, m.isFinal(s));
        try t.expect(m.validFor(s, .archon) or m.validFor(s, .familiar));
    }
    try t.expect(m.validFor(.lost, .archon) and m.validFor(.lost, .familiar));
    try t.expect(m.validFor(.asking, .archon) and !m.validFor(.asking, .familiar));
    try t.expect(m.validFor(.paused, .familiar) and !m.validFor(.paused, .archon));
}

test "checkText" {
    try t.expectError(error.EmptyText, m.checkText(" \n\t", 100));
    var big: [65_537]u8 = @splat('a');
    try t.expectError(error.TextTooLong, m.checkText(&big, 65_536));
    try m.checkText(big[0..65_536], 65_536);
    try t.expectError(error.InvalidUtf8, m.checkText("\xff", 100));
    try m.checkText("émoji 📬", 100);
}

test "checkLine" {
    try m.checkLine("C:\\work\\app", 4096);
    for ([_][]const u8{ "a\tb", "a\nb", "\x1b[31m", "a\x7fb" }) |s| {
        try t.expectError(error.ControlChar, m.checkLine(s, 4096));
    }
    try t.expectError(error.EmptyText, m.checkLine("", 4096));
    var big: [4097]u8 = @splat('a');
    try t.expectError(error.TextTooLong, m.checkLine(&big, 4096));
}

test "samePath and pathWithin ignore case, slash kind and a trailing separator" {
    try t.expect(m.samePath("C:\\a\\b", "c:/A/B/"));
    try t.expect(m.pathWithin("C:\\a\\b\\c", "C:\\a\\b"));
    try t.expect(m.pathWithin("C:\\a", "C:\\a\\"));
    try t.expect(!m.pathWithin("C:\\a\\bc", "C:\\a\\b"));
    try t.expect(!m.pathWithin("C:\\a", "C:\\a\\b"));
    try t.expect(m.samePath("/", "/"));
    try t.expect(!m.samePath("/", ""));
    try t.expect(m.pathWithin("/Users/alice/repo", "/"));
    try t.expect(m.pathWithin("/", "/"));
}

test "Limits holds Horos's review caps" {
    const l: m.Limits = .{};
    try t.expectEqual(@as(u32, 2), l.horos_fixes_max);
    try t.expectEqual(@as(u32, 1), l.horos_relaunches_max);
}

test "the Aeon list and what an Aeon may be" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try t.expectEqualStrings("Horos", m.aeonById("horos").?.name);
    try t.expectEqualStrings("Verifier", m.aeonById("horos").?.job);
    try t.expectEqualStrings("horos", m.aeonByName("HOROS").?.id);
    try t.expectEqualStrings("horos", m.aeonByName("Horos").?.id);
    try t.expect(m.aeonById("Horos") == null);
    try t.expect(m.aeonByName("horaios") == null);
    try t.expectError(error.Reserved, m.validateSlug("horos"));
    for (std.enums.values(m.AgentState)) |s| {
        const valid = switch (s) {
            .starting, .working, .idle, .sleeping, .lost => true,
            else => false,
        };
        const live = switch (s) {
            .starting, .working, .idle => true,
            else => false,
        };
        try t.expectEqual(valid, m.validFor(s, .aeon));
        try t.expectEqual(live, m.isLiveAeon(s));
        if (valid) try t.expect(!m.isFinal(s));
    }
    try t.expectEqualStrings(star_icon ++ " Horos · working", try m.title(a, .aeon, "Horos", .claude, .working));
    try t.expectEqualStrings(star_icon ++ " Horos ◈ · idle", try m.title(a, .aeon, "Horos", .custom, .idle));
}
