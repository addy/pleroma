const std = @import("std");
const testing = std.testing;
const money = @import("money.zig");

const gpa = testing.allocator;

test "amounts read as dollars and cents" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try testing.expectEqualStrings("$12.40", try money.usd(a, 12_400_000));
    try testing.expectEqualStrings("$0.00", try money.usd(a, 0));
    try testing.expectEqualStrings("$0.00", try money.usd(a, 4_999));
    try testing.expectEqualStrings("$0.01", try money.usd(a, 5_000));
    try testing.expectEqualStrings("$100.40", try money.usd(a, 100_399_999));
    try testing.expectEqualStrings("$0.0123", try money.usd4(a, 12_300));
    try testing.expectEqualStrings("$0.0000", try money.usd4(a, 49));
    try testing.expectEqualStrings("$100", try money.budgetUsd(a, 100_000_000));
    try testing.expectEqualStrings("$100.50", try money.budgetUsd(a, 100_500_000));
}

test "musdFromUsd refuses what isn't a cost" {
    try testing.expectEqual(@as(?u64, 1_230_000), money.musdFromUsd(1.23));
    try testing.expectEqual(@as(?u64, 0), money.musdFromUsd(0));
    try testing.expectEqual(@as(?u64, null), money.musdFromUsd(-0.01));
    try testing.expectEqual(@as(?u64, null), money.musdFromUsd(std.math.nan(f64)));
    try testing.expectEqual(@as(?u64, null), money.musdFromUsd(std.math.inf(f64)));
    try testing.expectEqual(@as(?u64, null), money.musdFromUsd(1_000_001));
}

test "the month is the local calendar month" {
    try testing.expectEqual(money.YearMonth{ .year = 2026, .month = 11 }, money.monthOf(1795802460000, -360));
    // 2026-12-01 03:00 UTC is still November 30 at -06:00.
    try testing.expectEqual(money.YearMonth{ .year = 2026, .month = 11 }, money.monthOf(1796094000000, -360));
    try testing.expectEqual(money.YearMonth{ .year = 2026, .month = 12 }, money.monthOf(1796094000000, 0));
    var buf: [7]u8 = undefined;
    try testing.expectEqualStrings("2026-11", money.monthKey(&buf, .{ .year = 2026, .month = 11 }));
    try testing.expectEqualStrings("2026-12", money.monthKey(&buf, .{ .year = 2026, .month = 12 }));
    try testing.expectEqualStrings("November", money.monthName(11));
    try testing.expectEqualStrings("Dec", money.monthAbbrev(12));
}

test "over, and the texts" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const nov: money.YearMonth = .{ .year = 2026, .month = 11 };
    try testing.expect((money.Budget{ .at = nov, .spent_musd = 100_000_000, .budget_musd = 100_000_000 }).over());
    try testing.expect(!(money.Budget{ .at = nov, .spent_musd = 99_999_999, .budget_musd = 100_000_000 }).over());
    try testing.expect((money.Budget{ .at = nov, .spent_musd = 0, .budget_musd = 0 }).over());

    const b: money.Budget = .{ .at = nov, .spent_musd = 100_400_000, .budget_musd = 100_000_000 };
    try testing.expectEqualStrings("the API budget for November is used up ($100.40 of $100)", try money.budgetUsedText(a, b));
    try testing.expectEqualStrings("Nov $100.40 of $100 · budget used up", try money.tallyText(a, b));

    const some: money.Budget = .{ .at = nov, .spent_musd = 12_400_000, .budget_musd = 100_000_000 };
    try testing.expectEqualStrings("Nov $12.40 of $100", try money.tallyText(a, some));
    try testing.expectEqualStrings("API: $12.40 of $100 used in November.", try money.whoamiText(a, some));
}
