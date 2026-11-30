const std = @import("std");
const brief = @import("brief.zig");
const model = @import("../core/model.zig");

const testing = std.testing;

const archon_head =
    \\# Brief: Archon Sabaoth
    \\
    \\**Goal:** Ship auth
    \\
    \\**Working folder:** C:\w
    \\
    \\**Your Codex:** C:\D\shared\codex\sabaoth\archon.md
    \\
    \\
;
const archon_body = "Plan the goal, spawn Familiars for substantial work, and ask the user with pleroma_ask when they must decide or when the goal is met. Only the user retires you.\n\n## Codex so far\n\n";
const archon_note = "**Note:** Your earlier conversation couldn't be resumed. Read your Codex first: it has your decisions, what each Familiar was doing, and your last checkpoint.\n\n";
const cp = "C:\\D\\shared\\codex\\sabaoth\\archon.md";

test "archon brief" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const plain = try brief.archonBrief(a, "Sabaoth", "Ship auth", "C:\\w", cp, "", false);
    try testing.expectEqualStrings(archon_head ++ archon_body ++ "(nothing yet)\n", plain);
    const fresh = try brief.archonBrief(a, "Sabaoth", "Ship auth", "C:\\w", cp, "", true);
    try testing.expectEqualStrings(archon_head ++ archon_note ++ archon_body ++ "(nothing yet)\n", fresh);
    const tail = try brief.archonBrief(a, "Sabaoth", "Ship auth", "C:\\w", cp, "- 10:00 note x\n", false);
    try testing.expectEqualStrings(archon_head ++ archon_body ++ "- 10:00 note x\n", tail);
}

test "familiar brief" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const head = "# Brief: Familiar fix-auth\n\n**Your Archon:** Sabaoth\n\n**Working folder:** C:\\w\n\n**Your Codex:** C:\\c.md\n\n";
    const note = "**Note:** You are continuing earlier work: your last conversation couldn't be resumed. Read your Codex first.\n\n";
    const src = "Fix the login.\n\n- keep it small";
    const got = try brief.familiarBrief(a, "fix-auth", "Sabaoth", "C:\\w", "C:\\c.md", src, "- 10:00 note x\n", false);
    try testing.expectEqualStrings(head ++ "## Task\n\n" ++ src ++ "\n\n## Your Archon's Codex so far\n\n- 10:00 note x\n", got);
    const none = try brief.familiarBrief(a, "fix-auth", "Sabaoth", "C:\\w", "C:\\c.md", null, "", true);
    try testing.expectEqualStrings(head ++ note ++ "## Task\n\n" ++ brief.no_brief ++ "\n\n## Your Archon's Codex so far\n\n(nothing yet)\n", none);
    const nl = try brief.familiarBrief(a, "fix-auth", "Sabaoth", "C:\\w", "C:\\c.md", "task\n", "", false);
    try testing.expect(std.mem.indexOf(u8, nl, "## Task\n\ntask\n\n## Your Archon's") != null);
}

test "briefs embed inline role and CLI/MCP guidance when provided" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ab = try brief.archonBriefWithRole(a, "Sabaoth", "Ship", "C:\\w", cp, "", false, "# Role: Archon");
    try testing.expect(std.mem.indexOf(u8, ab, "# Role: Archon") != null);
    try testing.expect(std.mem.indexOf(u8, ab, "pleroma inbox") != null);
    const fb = try brief.familiarBriefWithRole(a, "bot", "Sabaoth", "C:\\w", "C:\\c.md", "Do X", "", false, "# Role: Familiar");
    try testing.expect(std.mem.indexOf(u8, fb, "# Role: Familiar") != null);
    try testing.expect(std.mem.indexOf(u8, fb, "pleroma done") != null);
}

test "an Aeon's brief" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const got = try brief.aeonBrief(arena.allocator(), model.aeons[0], "C:\\h", "C:\\D\\shared\\codex\\aeons\\horos.md", "", null);
    try testing.expectEqualStrings(
        \\# Brief: Aeon Horos
        \\
        \\**Your job:** Verifier
        \\
        \\**Working folder:** C:\h
        \\
        \\**Your Codex:** C:\D\shared\codex\aeons\horos.md
        \\
        \\No review is waiting. Read your Codex, then end your turn. Pleroma starts you again when there is work.
        \\
        \\## Your Codex so far
        \\
        \\(nothing yet)
        \\
    , got);
}

test "an Aeon's brief names his review" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const got = try brief.aeonBrief(arena.allocator(), model.aeons[0], "C:\\h", "C:\\c.md", "", .{ .path = "P", .label = "Sabaoth's rev, round 1" });
    try testing.expect(std.mem.indexOf(u8, got, "**Your review:** P (Sabaoth's rev, round 1). Read it and start.") != null);
    try testing.expect(std.mem.indexOf(u8, got, "No review is waiting") == null);
}
