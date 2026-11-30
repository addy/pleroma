const std = @import("std");
const testing = std.testing;
const tally = @import("tally.zig");
const money = @import("money.zig");
const log = @import("../log.zig");

const gpa = testing.allocator;
const io = testing.io;

const offset: i16 = -360;
/// 2026-11-27 12:01 at UTC-6 (18:01 UTC).
const t0: i64 = 1795802460000;
/// 2026-12-01 03:00 at UTC-6.
const dec1: i64 = 1796094000000 + 6 * 3_600_000;
const budget: u64 = 100_000_000;
const paid = "sabaoth/paid";

/// A temporary data folder, with its absolute path, and a log to read back.
const Tmp = struct {
    tmp: testing.TmpDir,
    root: []u8,
    mem: log.MemoryLog,

    fn init() !Tmp {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const dir_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(dir_path);
        return .{ .tmp = tmp, .root = try std.fs.path.join(gpa, &.{ dir_path, "data" }), .mem = .init(gpa) };
    }

    fn deinit(self: *Tmp) void {
        self.mem.deinit();
        gpa.free(self.root);
        self.tmp.cleanup();
    }

    fn open(self: *Tmp) tally.Tally {
        return .init(gpa, io, self.root, self.mem.log(), offset);
    }

    fn put(self: *Tmp, name: []const u8, bytes: []const u8) !void {
        var dir = try std.Io.Dir.cwd().createDirPathOpen(io, self.root, .{});
        defer dir.close(io);
        const f = try dir.createFile(io, name, .{});
        defer f.close(io);
        try f.writeStreamingAll(io, bytes);
    }

    fn read(self: *Tmp, arena: std.mem.Allocator, name: []const u8) ![]u8 {
        var dir = try std.Io.Dir.cwd().openDir(io, self.root, .{});
        defer dir.close(io);
        return dir.readFileAlloc(io, name, arena, .limited(1 << 20));
    }

    fn spend(self: *Tmp, arena: std.mem.Allocator) !tally.File {
        return (try tally.load(arena, io, self.root)).?;
    }
};

test "a Familiar's totals add only what is new" {
    var tmp = try Tmp.init();
    defer tmp.deinit();
    var t = tmp.open();
    defer t.deinit();

    try testing.expectEqual(@as(u64, 1_000_000), (try t.add(t0, paid, 1_000_000, budget)).delta_musd);
    try testing.expectEqual(@as(u64, 0), (try t.add(t0 + 1, paid, 1_000_000, budget)).delta_musd);
    try testing.expectEqual(@as(u64, 500_000), (try t.add(t0 + 2, paid, 1_500_000, budget)).delta_musd);
    // A smaller total is a new conversation: all of it is new.
    const fresh = try t.add(t0 + 3, paid, 200_000, budget);
    try testing.expectEqual(@as(u64, 200_000), fresh.delta_musd);
    try testing.expectEqual(@as(u64, 1_700_000), fresh.agent_total_musd);
    try testing.expectEqual(@as(u64, 1_700_000), fresh.spent_musd);
    try testing.expectEqual(money.YearMonth{ .year = 2026, .month = 11 }, fresh.at);

    const other = try t.add(t0 + 4, "sabaoth/other", 300_000, budget);
    try testing.expectEqual(@as(u64, 300_000), other.delta_musd);
    try testing.expectEqual(@as(u64, 300_000), other.agent_total_musd);
    try testing.expectEqual(@as(u64, 2_000_000), other.spent_musd);
    try testing.expectEqual(@as(u64, 1_700_000), t.agentTotal(paid));
    try testing.expectEqual(@as(u64, 0), t.agentTotal("sabaoth/nobody"));

    const b = t.budgetAt(t0 + 5, budget);
    try testing.expectEqual(@as(u64, 2_000_000), b.spent_musd);
    try testing.expectEqual(budget, b.budget_musd);
    try testing.expectEqual(money.YearMonth{ .year = 2026, .month = 11 }, b.at);
}

test "a resume's carried-over total isn't counted twice" {
    var tmp = try Tmp.init();
    defer tmp.deinit();
    var t = tmp.open();
    defer t.deinit();

    _ = try t.add(t0, paid, 1_000_000, budget);
    // The resumed launch's total_cost_usd carries the conversation's spend over.
    const resumed = try t.add(t0 + 60_000, paid, 1_100_000, budget);
    try testing.expectEqual(@as(u64, 100_000), resumed.delta_musd);
    try testing.expectEqual(@as(u64, 1_100_000), resumed.agent_total_musd);
    try testing.expectEqual(@as(u64, 1_100_000), t.budgetAt(t0 + 60_000, budget).spent_musd);
}

test "the tally survives a restart, and a corrupt file never stops it" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = try Tmp.init();
    defer tmp.deinit();

    // Restart.
    {
        var t = tmp.open();
        defer t.deinit();
        _ = try t.add(t0, paid, 1_000_000, budget);
        _ = try t.add(t0 + 1_000, paid, 1_500_000, budget);
        t.flush();
    }
    try testing.expectEqualStrings(
        "{\"v\":1,\"months\":[{\"month\":\"2026-11\",\"spent_musd\":1500000}],\"agents\":[{\"id\":\"sabaoth/paid\",\"last_musd\":1500000,\"total_musd\":1500000}]}",
        try tmp.read(a, tally.file_name),
    );
    {
        var t = tmp.open();
        defer t.deinit();
        try testing.expectEqual(@as(u64, 1_500_000), t.agentTotal(paid));
        try testing.expectEqual(@as(u64, 1_500_000), t.budgetAt(t0 + 2_000, budget).spent_musd);
        const next = try t.add(t0 + 2_000, paid, 1_600_000, budget);
        try testing.expectEqual(@as(u64, 100_000), next.delta_musd);
        try testing.expectEqual(@as(u64, 1_600_000), next.spent_musd);
    }

    // Debounce: the first add writes, one a second later waits, one 5 s later writes.
    try std.Io.Dir.cwd().deleteTree(io, tmp.root);
    {
        var t = tmp.open();
        defer t.deinit();
        _ = try t.add(t0, paid, 1_000_000, budget);
        try testing.expectEqual(@as(u64, 1_000_000), (try tmp.spend(a)).months[0].spent_musd);
        _ = try t.add(t0 + 1_000, paid, 1_200_000, budget);
        try testing.expectEqual(@as(u64, 1_000_000), (try tmp.spend(a)).months[0].spent_musd);
        _ = try t.add(t0 + 1_000 + tally.debounce_ms, paid, 1_300_000, budget);
        const f = try tmp.spend(a);
        try testing.expectEqual(@as(u64, 1_300_000), f.months[0].spent_musd);
        try testing.expectEqual(@as(u64, 1_300_000), f.agents[0].last_musd);
        // Nothing unwritten: flush leaves the file alone.
        t.flush();
        try testing.expectEqual(@as(u64, 1_300_000), (try tmp.spend(a)).months[0].spent_musd);
    }

    // Corrupt: kept as .bad (replacing an older one), a warning, and $0.
    try tmp.put(tally.file_name ++ ".bad", "older");
    try tmp.put(tally.file_name, "{not json");
    try testing.expectError(error.Corrupt, tally.load(a, io, tmp.root));
    {
        var t = tmp.open();
        defer t.deinit();
        try testing.expectEqual(@as(u64, 0), t.budgetAt(t0, budget).spent_musd);
        try testing.expectEqual(@as(u64, 0), t.agentTotal(paid));
        try testing.expectEqualStrings("{not json", try tmp.read(a, tally.file_name ++ ".bad"));
        try testing.expectError(error.FileNotFound, tmp.read(a, tally.file_name));
        const path = try std.fs.path.join(a, &.{ tmp.root, tally.file_name });
        const line = try std.fmt.allocPrint(a, "warn api tally: {s} was corrupt; kept it as api-spend.json.bad and started from $0", .{path});
        try testing.expect(tmp.mem.contains(line));
        // It counts from $0, and writes a good file again.
        const first = try t.add(t0, paid, 400_000, budget);
        try testing.expectEqual(@as(u64, 400_000), first.delta_musd);
        try testing.expectEqual(@as(u64, 400_000), (try tmp.spend(a)).months[0].spent_musd);
    }

    // A missing file is empty, and load says so with null.
    try std.Io.Dir.cwd().deleteTree(io, tmp.root);
    try testing.expectEqual(@as(?tally.File, null), try tally.load(a, io, tmp.root));
    var t = tmp.open();
    defer t.deinit();
    try testing.expectEqual(@as(u64, 0), t.budgetAt(t0, budget).spent_musd);
}

test "December starts at $0, and November is kept" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = try Tmp.init();
    defer tmp.deinit();
    var t = tmp.open();
    defer t.deinit();

    _ = try t.add(t0, paid, 1_000_000, budget);
    const dec = try t.add(dec1, paid, 1_250_000, budget);
    try testing.expectEqual(money.YearMonth{ .year = 2026, .month = 12 }, dec.at);
    try testing.expectEqual(@as(u64, 250_000), dec.spent_musd);
    try testing.expectEqual(@as(u64, 1_250_000), dec.agent_total_musd);

    const db = t.budgetAt(dec1, budget);
    try testing.expectEqual(money.YearMonth{ .year = 2026, .month = 12 }, db.at);
    try testing.expectEqual(@as(u64, 250_000), db.spent_musd);
    try testing.expectEqual(@as(u64, 1_000_000), t.budgetAt(t0, budget).spent_musd);

    t.flush();
    const f = try tmp.spend(a);
    try testing.expectEqual(@as(usize, 2), f.months.len);
    try testing.expectEqualStrings("2026-11", f.months[0].month);
    try testing.expectEqual(@as(u64, 1_000_000), f.months[0].spent_musd);
    try testing.expectEqualStrings("2026-12", f.months[1].month);
    try testing.expectEqual(@as(u64, 250_000), f.months[1].spent_musd);
}

test "crossing the budget is reported once, and written at once" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = try Tmp.init();
    defer tmp.deinit();
    const small: u64 = 2_000_000;
    {
        var t = tmp.open();
        defer t.deinit();
        try testing.expectEqual(false, (try t.add(t0, paid, 1_900_000, small)).crossed);
        const over = try t.add(t0 + 1_000, paid, 2_100_000, small);
        try testing.expectEqual(true, over.crossed);
        try testing.expectEqual(@as(u64, 2_100_000), over.spent_musd);
        // Written within the debounce, with no flush.
        try testing.expectEqual(@as(u64, 2_100_000), (try tmp.spend(a)).months[0].spent_musd);
        try testing.expectEqual(false, (try t.add(t0 + 2_000, paid, 2_200_000, small)).crossed);
        try testing.expect(t.budgetAt(t0 + 2_000, small).over());
    }

    try std.Io.Dir.cwd().deleteTree(io, tmp.root);
    var t = tmp.open();
    defer t.deinit();
    try testing.expectEqual(false, (try t.add(t0, paid, 0, 0)).crossed);
    try testing.expectEqual(true, (try t.add(t0 + 1, paid, 1, 0)).crossed);
    try testing.expectEqual(false, (try t.add(t0 + 2, paid, 2, 0)).crossed);
}
