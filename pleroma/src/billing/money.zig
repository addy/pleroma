//! Amounts, months and the texts that show them. Pure: no I/O and no clock.
//! Amounts are micro-dollars (u64, 1 USD = 1000000).

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const musd_per_usd: u64 = 1_000_000;
pub const default_budget_musd: u64 = 100 * musd_per_usd;
pub const max_budget_musd: u64 = 1_000_000 * musd_per_usd;

pub const YearMonth = struct { year: u16, month: u4 };

pub const Budget = struct {
    at: YearMonth,
    spent_musd: u64,
    budget_musd: u64,

    /// A budget of 0 is always over.
    pub fn over(self: Budget) bool {
        return self.spent_musd >= self.budget_musd;
    }
};

/// The calendar month at now_ms in the zone at offset_min. A time before 1970
/// once the offset is applied reads as January 1970.
pub fn monthOf(now_ms: i64, offset_min: i16) YearMonth {
    const local_ms = now_ms +| @as(i64, offset_min) * std.time.ms_per_min;
    const secs: u64 = if (local_ms < 0) 0 else @intCast(@divFloor(local_ms, std.time.ms_per_s));
    const es: std.time.epoch.EpochSeconds = .{ .secs = secs };
    const year_day = es.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    return .{ .year = year_day.year, .month = month_day.month.numeric() };
}

/// "2026-11".
pub fn monthKey(buf: *[7]u8, ym: YearMonth) []const u8 {
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}", .{ @min(ym.year, 9999), ym.month }) catch unreachable;
}

const month_names = [12][]const u8{
    "January", "February", "March",     "April",   "May",      "June",
    "July",    "August",   "September", "October", "November", "December",
};

/// "November"; "?" for a month outside 1-12.
pub fn monthName(m: u4) []const u8 {
    if (m < 1 or m > 12) return "?";
    return month_names[m - 1];
}

/// "Nov"; "?" for a month outside 1-12.
pub fn monthAbbrev(m: u4) []const u8 {
    if (m < 1 or m > 12) return "?";
    return month_names[m - 1][0..3];
}

/// "$12.40": rounded to the nearest cent.
pub fn usd(arena: Allocator, musd: u64) ![]const u8 {
    const cents = (musd +| 5_000) / 10_000;
    return std.fmt.allocPrint(arena, "${d}.{d:0>2}", .{ cents / 100, cents % 100 });
}

/// "$0.0123": rounded to the nearest ten-thousandth, for a turn's cost.
pub fn usd4(arena: Allocator, musd: u64) ![]const u8 {
    const tt = (musd +| 50) / 100;
    return std.fmt.allocPrint(arena, "${d}.{d:0>4}", .{ tt / 10_000, tt % 10_000 });
}

/// "$100" for a whole dollar amount, else as usd.
pub fn budgetUsd(arena: Allocator, musd: u64) ![]const u8 {
    if (musd % musd_per_usd == 0) return std.fmt.allocPrint(arena, "${d}", .{musd / musd_per_usd});
    return usd(arena, musd);
}

/// A cost in USD as micro-dollars; null for NaN, infinity, a negative value,
/// or more than 1000000 USD.
pub fn musdFromUsd(v: f64) ?u64 {
    if (!std.math.isFinite(v) or v < 0 or v > 1_000_000) return null;
    return @intFromFloat(@round(v * 1e6));
}

/// "the API budget for November is used up ($100.40 of $100)".
pub fn budgetUsedText(arena: Allocator, b: Budget) ![]const u8 {
    return std.fmt.allocPrint(arena, "the API budget for {s} is used up ({s} of {s})", .{
        monthName(b.at.month), try usd(arena, b.spent_musd), try budgetUsd(arena, b.budget_musd),
    });
}

/// "Nov $12.40 of $100", plus " · budget used up" when over.
pub fn tallyText(arena: Allocator, b: Budget) ![]const u8 {
    return std.fmt.allocPrint(arena, "{s} {s} of {s}{s}", .{
        monthAbbrev(b.at.month),
        try usd(arena, b.spent_musd),
        try budgetUsd(arena, b.budget_musd),
        if (b.over()) " · budget used up" else "",
    });
}

/// "API: $12.40 of $100 used in November."
pub fn whoamiText(arena: Allocator, b: Budget) ![]const u8 {
    return std.fmt.allocPrint(arena, "API: {s} of {s} used in {s}.", .{
        try usd(arena, b.spent_musd), try budgetUsd(arena, b.budget_musd), monthName(b.at.month),
    });
}
