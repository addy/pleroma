//! The last program status Rex reported for each block.
//! Thread-safe; owns copies of the block ids and msgs it stores.
const std = @import("std");
const rt = @import("../rt.zig");
const model = @import("../core/model.zig");

const Allocator = std.mem.Allocator;

pub const Entry = struct { status: model.ProgramStatus, since_ms: i64, forwarded: bool };

pub const Board = struct {
    gpa: Allocator,
    mutex: std.Io.Mutex = .init,
    /// Keys and each entry's msg are owned by `gpa`.
    map: std.StringHashMapUnmanaged(Entry) = .empty,

    pub fn init(gpa: Allocator) Board {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Board) void {
        var it = self.map.iterator();
        while (it.next()) |kv| {
            self.gpa.free(kv.value_ptr.status.msg);
            self.gpa.free(kv.key_ptr.*);
        }
        self.map.deinit(self.gpa);
    }

    /// Stores a block's status. True when it differs from the stored one in state, kind or msg;
    /// then since_ms = now_ms and forwarded = false. An equal status changes nothing.
    pub fn set(self: *Board, block: []const u8, status: model.ProgramStatus, now_ms: i64) !bool {
        const io = rt.io();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const msg = try self.gpa.dupe(u8, status.msg);
        errdefer self.gpa.free(msg);
        const stored: model.ProgramStatus = .{ .state = status.state, .kind = status.kind, .msg = msg };
        if (self.map.getPtr(block)) |e| {
            if (e.status.state == status.state and e.status.kind == status.kind and std.mem.eql(u8, e.status.msg, status.msg)) {
                self.gpa.free(msg);
                return false;
            }
            self.gpa.free(e.status.msg);
            e.* = .{ .status = stored, .since_ms = now_ms, .forwarded = false };
            return true;
        }
        const key = try self.gpa.dupe(u8, block);
        errdefer self.gpa.free(key);
        try self.map.put(self.gpa, key, .{ .status = stored, .since_ms = now_ms, .forwarded = false });
        return true;
    }

    /// The entry, its msg copied into `arena`.
    pub fn get(self: *Board, arena: Allocator, block: []const u8) !?Entry {
        const io = rt.io();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const e = self.map.get(block) orelse return null;
        var out = e;
        out.status.msg = try arena.dupe(u8, e.status.msg);
        return out;
    }

    /// The status when it hasn't been forwarded yet, which marks it forwarded.
    pub fn takeUnforwarded(self: *Board, arena: Allocator, block: []const u8) !?model.ProgramStatus {
        const io = rt.io();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const e = self.map.getPtr(block) orelse return null;
        if (e.forwarded) return null;
        var out = e.status;
        out.msg = try arena.dupe(u8, e.status.msg);
        e.forwarded = true;
        return out;
    }

    pub fn remove(self: *Board, block: []const u8) void {
        const io = rt.io();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.map.fetchRemove(block)) |kv| {
            self.gpa.free(kv.value.status.msg);
            self.gpa.free(kv.key);
        }
    }

    /// After a watcher restart, every entry counts as not forwarded (call 7).
    pub fn markAllUnforwarded(self: *Board) void {
        const io = rt.io();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        var it = self.map.valueIterator();
        while (it.next()) |e| e.forwarded = false;
    }
};

/// True when the entry's status is working: an idle wait isn't over and a nudge must wait.
pub fn isWorking(entry: ?Entry) bool {
    const e = entry orelse return false;
    return e.status.state == .working;
}
