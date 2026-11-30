//! The data folder: the single-instance lock, the durable event log, server.json,
//! launch files and Codex files. See "Reference: the data folder" in the P2 plan.
//!
//! The log has one writer (the Hub, under its lock), so it is written at a tracked
//! offset rather than in append mode.

const std = @import("std");
const platform = @import("../platform.zig");
const event = @import("../core/event.zig");
const model = @import("../core/model.zig");
const state_mod = @import("../core/state.zig");

const Allocator = std.mem.Allocator;
const State = state_mod.State;

pub const OpenDiag = struct {
    /// Physical line that stopped the open, when CorruptLog or NewerLog.
    bad_line: ?usize = null,
    /// Bytes of a torn last line that were cut off.
    truncated_bytes: usize = 0,
    /// A missing final newline was written.
    added_newline: bool = false,
    /// Lines applied.
    lines: usize = 0,
    /// The last applied line's ts, 0 for an empty log.
    last_ts: i64 = 0,
};

pub const ServerInfo = struct { port: u16, pid: u32, admin_token: []const u8, version: []const u8, started_ms: i64 };
pub const Launch = struct { agent: []const u8, token: []const u8, role: model.Role, kind: model.AgentKind };
/// rel_path is relative to shared/, as codex.relPath gives.
pub const CodexFile = struct { rel_path: []const u8, bytes: []const u8 };

pub const OpenError = error{ AlreadyRunning, CorruptLog, NewerLog };

const log_name = "events.jsonl";
const lock_name = "server.lock";
const info_name = "server.json";

pub const Store = struct {
    gpa: Allocator,
    io: std.Io,
    /// Absolute data folder path, owned.
    root: []const u8,
    dir: std.Io.Dir,
    lock: std.Io.File,
    log: std.Io.File,
    /// Length of events.jsonl: where the next append goes.
    log_len: u64,

    /// Creates the folder layout, takes server.lock (AlreadyRunning if held), and replays
    /// events.jsonl (a missing file is an empty log) into state.
    /// A torn tail is truncated to diag's valid_bytes, and a missing final "\n" is written.
    /// CorruptLine gives CorruptLog and UnsupportedVersion gives NewerLog, both with
    /// diag.bad_line set and the file untouched.
    pub fn open(gpa: Allocator, io: std.Io, root: []const u8, state: *State, diag: *OpenDiag) !Store {
        diag.* = .{};
        const root_copy = try gpa.dupe(u8, root);
        errdefer gpa.free(root_copy);
        var dir = try std.Io.Dir.cwd().createDirPathOpen(io, root, .{});
        errdefer dir.close(io);
        try dir.createDirPath(io, "launch");
        if (!platform.is_windows) {
            if (dir.openDir(io, "launch", .{})) |launch_dir| {
                defer launch_dir.close(io);
                _ = std.c.fchmod(launch_dir.handle, 0o700);
            } else |_| {}
        }
        try dir.createDirPath(io, "shared/codex");
        try dir.createDirPath(io, "shared/briefs");

        // The lock is taken in a second call on Windows, so the file must not be truncated.
        const lock = dir.createFile(io, lock_name, .{ .truncate = false, .lock = .exclusive, .lock_nonblocking = true }) catch |err| switch (err) {
            error.WouldBlock => return error.AlreadyRunning,
            else => |e| return e,
        };
        errdefer lock.close(io);

        const log = try dir.createFile(io, log_name, .{ .read = true, .truncate = false });
        errdefer log.close(io);

        const len = try log.length(io);
        var self: Store = .{ .gpa = gpa, .io = io, .root = root_copy, .dir = dir, .lock = lock, .log = log, .log_len = len };
        if (len == 0) return self;

        const bytes = try gpa.alloc(u8, len);
        defer gpa.free(bytes);
        if (try log.readPositionalAll(io, bytes, 0) != len) return error.UnexpectedEndOfLog;

        var rd: state_mod.ReplayDiag = .{};
        state.replay(bytes, &rd) catch |err| {
            diag.bad_line = rd.bad_line;
            diag.lines = rd.lines;
            return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.UnsupportedVersion => error.NewerLog,
                else => error.CorruptLog,
            };
        };
        diag.lines = rd.lines;
        diag.last_ts = try lastTs(gpa, bytes[0..rd.valid_bytes]);
        if (rd.torn_tail) {
            try log.setLength(io, rd.valid_bytes);
            diag.truncated_bytes = len - rd.valid_bytes;
            self.log_len = rd.valid_bytes;
        } else if (rd.needs_newline) {
            try log.writePositionalAll(io, "\n", len);
            diag.added_newline = true;
            self.log_len = len + 1;
        }
        return self;
    }

    /// Encodes each line plus "\n" and writes them in one call. No fsync.
    /// On a failed write it cuts the file back to its length before the call (best effort),
    /// so a half-written command doesn't survive to the next start.
    pub fn append(self: *Store, scratch: Allocator, lines: []const event.Line) !void {
        var buf: std.ArrayList(u8) = .empty;
        for (lines) |l| {
            try buf.appendSlice(scratch, try event.encode(scratch, l));
            try buf.append(scratch, '\n');
        }
        self.log.writePositionalAll(self.io, buf.items, self.log_len) catch |err| {
            self.log.setLength(self.io, self.log_len) catch {};
            return err;
        };
        self.log_len += buf.items.len;
    }

    pub fn writeServerInfo(self: *Store, info: ServerInfo) !void {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const bytes = try std.json.Stringify.valueAlloc(arena_state.allocator(), info, .{});
        try writeAtomicMode(self.io, self.dir, info_name, bytes, 0o600);
    }

    pub fn removeServerInfo(self: *Store) void {
        self.dir.deleteFile(self.io, info_name) catch {};
    }

    pub fn writeLaunch(self: *Store, scratch: Allocator, launch: Launch) !void {
        const name = try launchFileName(scratch, launch.agent);
        const sub = try std.fmt.allocPrint(scratch, "launch/{s}", .{name});
        const bytes = try std.json.Stringify.valueAlloc(scratch, launch, .{});
        try writeAtomicMode(self.io, self.dir, sub, bytes, 0o600);
    }

    /// Writes shared/<rel_path> for each file, creating directories.
    pub fn writeCodex(self: *Store, files: []const CodexFile) !void {
        var shared = try self.dir.openDir(self.io, "shared", .{});
        defer shared.close(self.io);
        for (files) |f| {
            try checkRelPath(f.rel_path);
            if (std.fs.path.dirname(f.rel_path)) |d| try shared.createDirPath(self.io, d);
            try writeAtomic(self.io, shared, f.rel_path, f.bytes);
        }
    }

    /// Releases the lock.
    pub fn close(self: *Store) void {
        self.log.close(self.io);
        self.lock.close(self.io);
        self.dir.close(self.io);
        self.gpa.free(self.root);
        self.* = undefined;
    }
};

/// error.FileNotFound when no server.
pub fn readServerInfo(arena: Allocator, io: std.Io, root: []const u8) !ServerInfo {
    var dir = try std.Io.Dir.cwd().openDir(io, root, .{});
    defer dir.close(io);
    const bytes = try dir.readFileAlloc(io, info_name, arena, .limited(64 * 1024));
    return std.json.parseFromSliceLeaky(ServerInfo, arena, bytes, .{ .ignore_unknown_fields = true });
}

/// Reads launch/<name> and deletes it. error.FileNotFound when there is none.
pub fn takeLaunch(arena: Allocator, io: std.Io, root: []const u8, agent_id: []const u8) !Launch {
    const name = try launchFileName(arena, agent_id);
    var dir = try std.Io.Dir.cwd().openDir(io, root, .{});
    defer dir.close(io);
    var launch_dir = try dir.openDir(io, "launch", .{});
    defer launch_dir.close(io);
    const bytes = try launch_dir.readFileAlloc(io, name, arena, .limited(64 * 1024));
    const launch = try std.json.parseFromSliceLeaky(Launch, arena, bytes, .{ .ignore_unknown_fields = true });
    try launch_dir.deleteFile(io, name);
    return launch;
}

/// Deletes launch/<name> under root if it is there. Never fails.
pub fn deleteLaunch(io: std.Io, root: []const u8, agent_id: []const u8) void {
    var buf: [256]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    const name = launchFileName(fba.allocator(), agent_id) catch return;
    var dir = std.Io.Dir.cwd().openDir(io, root, .{}) catch return;
    defer dir.close(io);
    var launch_dir = dir.openDir(io, "launch", .{}) catch return;
    defer launch_dir.close(io);
    launch_dir.deleteFile(io, name) catch {};
}

/// "sabaoth/fix-auth" -> "sabaoth~fix-auth.json". error.InvalidAgentId unless the id is one or two
/// segments of [a-z0-9-] joined by a single '/'.
pub fn launchFileName(arena: Allocator, agent_id: []const u8) ![]u8 {
    var segments: usize = 0;
    var it = std.mem.splitScalar(u8, agent_id, '/');
    while (it.next()) |seg| {
        segments += 1;
        if (segments > 2 or seg.len == 0) return error.InvalidAgentId;
        for (seg) |c| switch (c) {
            'a'...'z', '0'...'9', '-' => {},
            else => return error.InvalidAgentId,
        };
    }
    const out = try arena.alloc(u8, agent_id.len + ".json".len);
    for (agent_id, 0..) |c, i| out[i] = if (c == '/') '~' else c;
    @memcpy(out[agent_id.len..], ".json");
    return out;
}

/// A Codex path comes from the core, but a path that climbs out of shared/ is never written.
fn checkRelPath(rel: []const u8) !void {
    if (rel.len == 0 or rel[0] == '/' or std.mem.findAny(u8, rel, "\\:") != null) return error.InvalidPath;
    var it = std.mem.splitScalar(u8, rel, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, "..") or std.mem.eql(u8, seg, ".")) return error.InvalidPath;
    }
}

/// Writes sub_path.tmp, then renames it over sub_path; the .tmp never outlives an error.
pub fn writeAtomic(io: std.Io, dir: std.Io.Dir, sub_path: []const u8, bytes: []const u8) !void {
    return writeAtomicMode(io, dir, sub_path, bytes, null);
}

/// As writeAtomic, with posix_mode (such as 0o600) set on the file where the OS has modes.
pub fn writeAtomicMode(io: std.Io, dir: std.Io.Dir, sub_path: []const u8, bytes: []const u8, posix_mode: ?u16) !void {
    var tmp_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp = std.fmt.bufPrint(&tmp_buf, "{s}.tmp", .{sub_path}) catch return error.NameTooLong;
    errdefer dir.deleteFile(io, tmp) catch {};
    {
        const f = try dir.createFile(io, tmp, .{});
        defer f.close(io);
        if (!platform.is_windows) {
            if (posix_mode) |m| _ = std.c.fchmod(f.handle, @intCast(m));
        }
        try f.writeStreamingAll(io, bytes);
    }
    try dir.rename(tmp, dir, sub_path, io);
}

/// The ts of the last non-empty line in log (a prefix ending at a line end).
fn lastTs(gpa: Allocator, log: []const u8) !i64 {
    var end = log.len;
    while (end > 0) {
        const start = if (std.mem.findScalarLast(u8, log[0 .. end - 1], '\n')) |i| i + 1 else 0;
        const text = std.mem.trim(u8, log[start..end], "\r\n");
        if (text.len > 0) {
            var arena_state = std.heap.ArenaAllocator.init(gpa);
            defer arena_state.deinit();
            return (try event.decode(arena_state.allocator(), text)).ts;
        }
        end = start;
    }
    return 0;
}
