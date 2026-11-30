//! The server log: a Log handle the servers write to, a file-backed sink
//! (FileLog) and an in-memory one for tests (MemoryLog).
//!
//! A FileLog line is "<UTC ISO-8601 ms> <level> <message>\n", at most
//! line_max bytes: longer messages are cut, never dropped.

const std = @import("std");
const builtin = @import("builtin");
const rt = @import("rt.zig");

pub const Level = enum { debug, info, warn, err };

/// Largest message Log.write formats, and largest FileLog line.
pub const line_max = 1024;

/// A sink handle. The zero value discards everything.
pub const Log = struct {
    ctx: ?*anyopaque = null,
    writeFn: ?*const fn (ctx: ?*anyopaque, level: Level, msg: []const u8) void = null,

    /// Formats into a 1 KiB stack buffer, cutting longer messages; does nothing when writeFn is null.
    pub fn write(self: Log, level: Level, comptime fmt: []const u8, args: anytype) void {
        const f = self.writeFn orelse return;
        var buf: [line_max]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, fmt, args) catch &buf;
        f(self.ctx, level, msg);
    }
};

/// Appends to a file. Safe to share between threads; two FileLogs (or
/// processes) on one file do not overwrite each other, because the file is
/// opened for append only.
pub const FileLog = struct {
    io: std.Io,
    file: std.Io.File,
    mutex: std.Io.Mutex = .init,

    /// Opens or creates sub_path under dir for appending.
    pub fn open(io: std.Io, dir: std.Io.Dir, sub_path: []const u8) !FileLog {
        return .{ .io = io, .file = try openAppend(io, dir, sub_path) };
    }

    pub fn log(self: *FileLog) Log {
        return .{ .ctx = self, .writeFn = writeLine };
    }

    pub fn close(self: *FileLog) void {
        self.file.close(self.io);
    }

    fn writeLine(ctx: ?*anyopaque, level: Level, msg: []const u8) void {
        const self: *FileLog = @ptrCast(@alignCast(ctx.?));
        var buf: [line_max]u8 = undefined;
        var w: std.Io.Writer = .fixed(buf[0 .. buf.len - 1]);
        writeTimestamp(&w, std.Io.Clock.real.now(self.io).toMilliseconds()) catch unreachable;
        w.print(" {t} ", .{level}) catch unreachable;
        w.writeAll(msg[0..@min(msg.len, w.buffer.len - w.end)]) catch unreachable;
        w.writeByte('\n') catch {
            // The message filled the line: the cut message still ends in a newline.
            buf[buf.len - 1] = '\n';
            return self.append(&buf);
        };
        self.append(w.buffered());
    }

    fn append(self: *FileLog, line: []const u8) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        // A log that cannot be written has nowhere to report that.
        self.file.writeStreamingAll(self.io, line) catch {};
    }
};

fn writeTimestamp(w: *std.Io.Writer, unix_ms: i64) std.Io.Writer.Error!void {
    const ms: u64 = @intCast(@max(unix_ms, 0));
    const secs: std.time.epoch.EpochSeconds = .{ .secs = ms / 1000 };
    const year_day = secs.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day_secs = secs.getDaySeconds();
    try w.print("{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z", .{
        year_day.year,
        month_day.month.numeric(),
        month_day.day_index + 1,
        day_secs.getHoursIntoDay(),
        day_secs.getMinutesIntoHour(),
        day_secs.getSecondsIntoMinute(),
        ms % 1000,
    });
}

/// Opens with append access only (FILE_APPEND_DATA, no FILE_WRITE_DATA on
/// Windows), so the kernel writes at the end of file for every writer.
/// std.Io.Dir.createFile asks for generic write access, which includes
/// FILE_WRITE_DATA, so on Windows this calls NtCreateFile itself.
pub fn openAppend(io: std.Io, dir: std.Io.Dir, sub_path: []const u8) !std.Io.File {
    _ = io;
    if (builtin.os.tag != .windows) {
        if (sub_path.len == 0 or sub_path.len >= std.Io.Dir.max_path_bytes or std.mem.indexOfScalar(u8, sub_path, 0) != null) {
            return error.OpenLogFailed;
        }
        var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        @memcpy(path_buf[0..sub_path.len], sub_path);
        path_buf[sub_path.len] = 0;
        const flags: std.c.O = .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .CLOEXEC = true };
        const fd = while (true) {
            const rc = std.c.openat(dir.handle, @ptrCast(&path_buf), flags, @as(c_uint, 0o644));
            if (rc >= 0) break rc;
            if (std.c.errno(rc) == .INTR) continue;
            return error.OpenLogFailed;
        };
        return .{ .handle = fd, .flags = .{ .nonblocking = false } };
    }
    const windows = std.os.windows;
    const sub_path_w = try std.Io.Threaded.sliceToPrefixedFileW(dir.handle, sub_path, .{});
    const attr: windows.OBJECT.ATTRIBUTES = .{
        .RootDirectory = if (std.Io.Dir.path.isAbsoluteWindowsWtf16(sub_path_w.span())) null else dir.handle,
        .ObjectName = @constCast(&sub_path_w.string()),
    };
    const access: windows.ACCESS_MASK = .{
        .STANDARD = .{ .SYNCHRONIZE = true },
        .SPECIFIC = .{ .FILE = .{ .APPEND_DATA = true } },
    };
    var iosb: windows.IO_STATUS_BLOCK = undefined;
    var handle: windows.HANDLE = undefined;
    const status = windows.ntdll.NtCreateFile(
        &handle,
        access,
        &attr,
        &iosb,
        null,
        .{ .NORMAL = true },
        .VALID_FLAGS, // share access
        .OPEN_IF,
        .{ .NON_DIRECTORY_FILE = true, .IO = .SYNCHRONOUS_NONALERT },
        null,
        0,
    );
    if (status != .SUCCESS) return error.OpenLogFailed;
    return .{ .handle = handle, .flags = .{ .nonblocking = false } };
}

/// Keeps every line in memory, for tests.
pub const MemoryLog = struct {
    gpa: std.mem.Allocator,
    mutex: std.Io.Mutex = .init,
    text: std.ArrayList(u8) = .empty,

    pub fn init(gpa: std.mem.Allocator) MemoryLog {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *MemoryLog) void {
        self.text.deinit(self.gpa);
    }

    pub fn log(self: *MemoryLog) Log {
        return .{ .ctx = self, .writeFn = writeLine };
    }

    pub fn contains(self: *MemoryLog, needle: []const u8) bool {
        self.mutex.lockUncancelable(rt.io());
        defer self.mutex.unlock(rt.io());
        return std.mem.find(u8, self.text.items, needle) != null;
    }

    /// How many times needle occurs in the recorded text.
    pub fn count(self: *MemoryLog, needle: []const u8) usize {
        self.mutex.lockUncancelable(rt.io());
        defer self.mutex.unlock(rt.io());
        return std.mem.count(u8, self.text.items, needle);
    }

    fn writeLine(ctx: ?*anyopaque, level: Level, msg: []const u8) void {
        const self: *MemoryLog = @ptrCast(@alignCast(ctx.?));
        self.mutex.lockUncancelable(rt.io());
        defer self.mutex.unlock(rt.io());
        // Dropping a line on OutOfMemory is fine for a test sink.
        self.text.print(self.gpa, "{t} {s}\n", .{ level, msg }) catch {};
    }
};
