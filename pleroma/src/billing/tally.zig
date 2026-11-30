//! The monthly tally: what API-billed Familiars spent, in <data>/api-spend.json,
//! {"v":1,"months":[{"month":"2026-11","spent_musd":1700000}],
//!  "agents":[{"id":"sabaoth/paid","last_musd":200000,"total_musd":1700000}]}.
//! Amounts are micro-dollars. The budget isn't here: it lives in config.json.
//!
//! A runner reports its conversation's running total_cost_usd. The tally adds
//! only what is new since the agent's last report: total - last, or all of
//! total when it is smaller (a new conversation). A --resume carries the total
//! over, so a relaunch adds nothing twice, and there is no per-launch baseline.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const money = @import("money.zig");
const log = @import("../log.zig");
const clock = @import("../server/clock.zig");
const store = @import("../server/store.zig");

pub const file_name = "api-spend.json";
pub const bad_name = file_name ++ ".bad";
/// Writes are at most this often, unless a report crosses the budget.
pub const debounce_ms: i64 = 5_000;

/// api-spend.json is read up to this size; past it, it counts as corrupt.
const max_bytes = 16 << 20;

pub const AgentSpend = struct { id: []const u8, last_musd: u64 = 0, total_musd: u64 = 0 };
pub const MonthSpend = struct { month: []const u8, spent_musd: u64 = 0 };
pub const File = struct { v: u32 = 1, months: []const MonthSpend = &.{}, agents: []const AgentSpend = &.{} };

/// What one report added.
pub const Added = struct {
    /// What was new in this report.
    delta_musd: u64,
    /// The agent's total over every month.
    agent_total_musd: u64,
    /// The month the report counted toward, and its spend after it.
    at: money.YearMonth,
    spent_musd: u64,
    /// The month was under the budget (or had no spend yet) before this
    /// report, and isn't after it.
    crossed: bool,
};

/// Reads api-spend.json without changing it, for doctor and pleroma
/// api-billing when serve isn't running. null when the file is missing, and
/// error.Corrupt when it can't be parsed.
pub fn load(arena: Allocator, io: std.Io, data: []const u8) !?File {
    const path = try std.fs.path.join(arena, &.{ data, file_name });
    const bytes = Dir.cwd().readFileAlloc(io, path, arena, .limited(max_bytes)) catch |err| switch (err) {
        error.FileNotFound => return null,
        error.StreamTooLong => return error.Corrupt,
        else => |e| return e,
    };
    const f = std.json.parseFromSliceLeaky(File, arena, bytes, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Corrupt,
    };
    for (f.months) |m| if (parseMonth(m.month) == null) return error.Corrupt;
    return f;
}

/// "2026-11" as a key, or null when it isn't one.
fn parseMonth(s: []const u8) ?[7]u8 {
    if (s.len != 7 or s[4] != '-') return null;
    for (s[0..4]) |c| if (!std.ascii.isDigit(c)) return null;
    const m = std.fmt.parseInt(u8, s[5..7], 10) catch return null;
    if (m < 1 or m > 12) return null;
    return s[0..7].*;
}

const Month = struct { key: [7]u8, spent_musd: u64 };
const Spend = struct { last_musd: u64, total_musd: u64 };

/// The tally serve keeps. Its own mutex guards it, since the routes call it
/// from several threads.
pub const Tally = struct {
    gpa: Allocator,
    io: std.Io,
    /// Borrowed: it must outlive the Tally.
    data: []const u8,
    logger: log.Log,
    /// null reads clock.resolveOffset(null) at each call; tests fix it.
    offset_min: ?i16,
    mutex: std.Io.Mutex = .init,
    /// In first-seen order.
    months: std.ArrayList(Month) = .empty,
    /// In first-seen order; the keys are owned.
    agents: std.StringArrayHashMapUnmanaged(Spend) = .empty,
    /// There are changes the file doesn't hold yet.
    dirty: bool = false,
    /// When add last wrote the file; null before its first write.
    last_write_ms: ?i64 = null,

    /// Loads the file; never fails. A missing file is an empty tally. One that
    /// can't be parsed is kept as api-spend.json.bad, with a warning, and the
    /// tally starts from $0.
    pub fn init(gpa: Allocator, io: std.Io, data: []const u8, logger: log.Log, offset_min: ?i16) Tally {
        var self: Tally = .{ .gpa = gpa, .io = io, .data = data, .logger = logger, .offset_min = offset_min };
        self.loadFile();
        return self;
    }

    pub fn deinit(self: *Tally) void {
        for (self.agents.keys()) |k| self.gpa.free(k);
        self.agents.deinit(self.gpa);
        self.months.deinit(self.gpa);
        self.* = undefined;
    }

    fn loadFile(self: *Tally) void {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const path = std.fs.path.join(a, &.{ self.data, file_name }) catch file_name;
        const f = (load(a, self.io, self.data) catch |err| switch (err) {
            error.Corrupt => return self.keepCorrupt(path),
            else => {
                self.logger.write(.err, "api tally: {s} can't be read ({t}); started from $0", .{ path, err });
                return;
            },
        }) orelse return;
        self.fill(f) catch {
            self.clear();
            self.logger.write(.err, "api tally: out of memory loading {s}; started from $0", .{path});
        };
    }

    fn fill(self: *Tally, f: File) !void {
        for (f.months) |m| {
            const key = parseMonth(m.month).?;
            const slot = try self.monthSlot(key);
            slot.spent_musd = m.spent_musd;
        }
        for (f.agents) |ag| {
            const slot = try self.agentSlot(ag.id);
            slot.* = .{ .last_musd = ag.last_musd, .total_musd = ag.total_musd };
        }
    }

    fn clear(self: *Tally) void {
        for (self.agents.keys()) |k| self.gpa.free(k);
        self.agents.clearRetainingCapacity();
        self.months.clearRetainingCapacity();
    }

    fn keepCorrupt(self: *Tally, path: []const u8) void {
        var dir = Dir.cwd().openDir(self.io, self.data, .{}) catch |err| {
            self.logger.write(.err, "api tally: {s} was corrupt and couldn't be kept as {s} ({t}); started from $0", .{ path, bad_name, err });
            return;
        };
        defer dir.close(self.io);
        dir.rename(file_name, dir, bad_name, self.io) catch |err| {
            self.logger.write(.err, "api tally: {s} was corrupt and couldn't be kept as {s} ({t}); started from $0", .{ path, bad_name, err });
            return;
        };
        self.logger.write(.warn, "api tally: {s} was corrupt; kept it as {s} and started from $0", .{ path, bad_name });
    }

    fn monthSlot(self: *Tally, key: [7]u8) !*Month {
        for (self.months.items) |*m| if (std.mem.eql(u8, &m.key, &key)) return m;
        try self.months.append(self.gpa, .{ .key = key, .spent_musd = 0 });
        return &self.months.items[self.months.items.len - 1];
    }

    fn agentSlot(self: *Tally, id: []const u8) !*Spend {
        const gop = try self.agents.getOrPut(self.gpa, id);
        if (!gop.found_existing) {
            gop.key_ptr.* = self.gpa.dupe(u8, id) catch |err| {
                self.agents.swapRemoveAt(gop.index);
                return err;
            };
            gop.value_ptr.* = .{ .last_musd = 0, .total_musd = 0 };
        }
        return gop.value_ptr;
    }

    fn monthAt(self: *Tally, now_ms: i64) money.YearMonth {
        return money.monthOf(now_ms, clock.resolveOffset(self.offset_min));
    }

    fn spentIn(self: *Tally, ym: money.YearMonth) u64 {
        var key: [7]u8 = undefined;
        _ = money.monthKey(&key, ym);
        for (self.months.items) |m| if (std.mem.eql(u8, &m.key, &key)) return m.spent_musd;
        return 0;
    }

    /// Takes a report of agent_id's conversation total. Writes the file at
    /// once when the month crosses the budget, or when debounce_ms have passed
    /// since the last write; else it waits for a later add or flush.
    pub fn add(self: *Tally, now_ms: i64, agent_id: []const u8, total_musd: u64, budget_musd: u64) !Added {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const ym = self.monthAt(now_ms);
        var key: [7]u8 = undefined;
        _ = money.monthKey(&key, ym);
        // Both slots before any change, so an OutOfMemory changes nothing.
        const agent = try self.agentSlot(agent_id);
        const month = try self.monthSlot(key);

        const delta = if (total_musd >= agent.last_musd) total_musd - agent.last_musd else total_musd;
        const changed = delta != 0 or agent.last_musd != total_musd;
        agent.last_musd = total_musd;
        agent.total_musd +|= delta;
        const before = month.spent_musd;
        month.spent_musd +|= delta;
        const after = month.spent_musd;
        const crossed = delta > 0 and after >= budget_musd and (before < budget_musd or before == 0);
        const added: Added = .{
            .delta_musd = delta,
            .agent_total_musd = agent.total_musd,
            .at = ym,
            .spent_musd = after,
            .crossed = crossed,
        };

        if (changed) self.dirty = true;
        if (self.dirty) {
            const due = if (self.last_write_ms) |last| now_ms -| last >= debounce_ms else true;
            if (crossed or due) {
                if (self.writeLocked()) self.last_write_ms = now_ms;
            }
        }
        return added;
    }

    /// This month's spend against budget_musd.
    pub fn budgetAt(self: *Tally, now_ms: i64, budget_musd: u64) money.Budget {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const ym = self.monthAt(now_ms);
        return .{ .at = ym, .spent_musd = self.spentIn(ym), .budget_musd = budget_musd };
    }

    /// The agent's total over every month; 0 for one never reported.
    pub fn agentTotal(self: *Tally, id: []const u8) u64 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return if (self.agents.get(id)) |s| s.total_musd else 0;
    }

    /// Writes the file when it has unwritten changes, as at serve's stop. A
    /// failure is logged, and the changes stay to write.
    pub fn flush(self: *Tally) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.dirty) _ = self.writeLocked();
    }

    /// Writes the file; true when it did. The caller holds the mutex.
    fn writeLocked(self: *Tally) bool {
        self.writeFile() catch |err| {
            self.logger.write(.err, "api tally: can't write {s} in {s} ({t}); will try again", .{ file_name, self.data, err });
            return false;
        };
        self.dirty = false;
        return true;
    }

    fn writeFile(self: *Tally) !void {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();

        const months = try a.alloc(MonthSpend, self.months.items.len);
        for (self.months.items, months) |*m, *out| out.* = .{ .month = &m.key, .spent_musd = m.spent_musd };
        const agents = try a.alloc(AgentSpend, self.agents.count());
        for (self.agents.keys(), self.agents.values(), agents) |id, s, *out|
            out.* = .{ .id = id, .last_musd = s.last_musd, .total_musd = s.total_musd };

        const bytes = try std.json.Stringify.valueAlloc(a, File{ .months = months, .agents = agents }, .{});
        var dir = try Dir.cwd().createDirPathOpen(self.io, self.data, .{});
        defer dir.close(self.io);
        try store.writeAtomic(self.io, dir, file_name, bytes);
    }
};
