const std = @import("std");
const front = @import("front.zig");
const testing = std.testing;

// The role icons (Nerd Fonts 3.4.0): md-crown, md-owl, md-star_four_points.
const crown_icon = "\u{F01A5}";
const owl_icon = "\u{F03D2}";
const star_icon = "\u{F0AE2}";

test "isArchonTab matches the Archon's own tab title only" {
    try testing.expect(front.isArchonTab(crown_icon ++ " Sabaoth · asking", "Sabaoth"));
    try testing.expect(front.isArchonTab(crown_icon ++ " Sabaoth · waiting", "Sabaoth"));
    try testing.expect(!front.isArchonTab(owl_icon ++ " Sabaoth · working", "Sabaoth")); // a Familiar's icon
    try testing.expect(!front.isArchonTab(star_icon ++ " Sabaoth · working", "Sabaoth")); // an Aeon's icon
    try testing.expect(!front.isArchonTab(crown_icon ++ " Sabaoth-2 · idle", "Sabaoth"));
    try testing.expect(!front.isArchonTab(crown_icon ++ " Iao · idle", "Sabaoth"));
    try testing.expect(!front.isArchonTab(crown_icon ++ "Sabaoth · idle", "Sabaoth")); // no space after the icon
    try testing.expect(!front.isArchonTab("Sabaoth", "Sabaoth"));
    try testing.expect(!front.isArchonTab("", "Sabaoth"));
}

test "isArchonTab still knows a tab titled before the icon change" {
    try testing.expect(front.isArchonTab("◆ Sabaoth · waiting", "Sabaoth"));
    try testing.expect(!front.isArchonTab("◆ Iao · waiting", "Sabaoth"));
    try testing.expect(!front.isArchonTab("◇ Sabaoth · working", "Sabaoth")); // an old Familiar tab
}

test "labelOfTitle drops the app's suffix" {
    try testing.expectEqualStrings("◆ Sabaoth · waiting", front.labelOfTitle("◆ Sabaoth · waiting - Rex"));
    try testing.expectEqualStrings("notes", front.labelOfTitle("notes"));
    try testing.expectEqualStrings("", front.labelOfTitle(" - Rex"));
}

test "recent input survives the tick counter wrapping" {
    try testing.expect(front.recent(10_000, 9_000, 30_000));
    try testing.expect(front.recent(10_000, 10_000, 30_000));
    try testing.expect(!front.recent(50_000, 10_000, 30_000));
    try testing.expect(front.recent(500, std.math.maxInt(u32) - 499, 30_000)); // wrapped: 1000 ms
    try testing.expect(!front.recent(500, 40_000, 30_000)); // wrapped the other way: long ago
}

test "an empty Front never reports a tab in use" {
    const f: front.Front = .{};
    try testing.expect(f.inUse(testing.allocator) == null);
}
