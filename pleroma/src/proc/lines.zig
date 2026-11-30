//! Child-process line reader. runLines runs a child to the end and hands each line of
//! its stdout to a callback. LineProcess does the same on a reader thread, for
//! long-running children such as "rex events --json --all".
//!
//! - The child's stdin is the NUL device and its stderr is inherited. Only stdout is read.
//! - A line ends at LF. One CR before the LF is stripped. A last line with no LF is
//!   still delivered; blank lines are delivered too.
//! - A line longer than Options.max_line bytes (after stripping the CR) is skipped and
//!   counted in Stats.skipped_too_long. No more than max_line + 2 bytes of it are held.
//! - on_line is called on the reading thread (the caller's for runLines, the reader
//!   thread for LineProcess), one line at a time. The slice is valid only during the call.
//!   If it returns an error, the child is killed and that error is returned.
//! - gpa must be thread-safe for LineProcess: the reader thread allocates the line buffer.

const std = @import("std");
const builtin = @import("builtin");
const rt = @import("../rt.zig");

pub const LineFn = *const fn (ctx: ?*anyopaque, line: []const u8) anyerror!void;
pub const Options = struct { max_line: usize = 1 << 20 };
/// exit_code is null when the child had no exit code of its own: LineProcess.stop()
/// killed it, or the OS reported no code.
pub const Stats = struct { lines: usize, skipped_too_long: usize, exit_code: ?u8 };

const Counts = struct { lines: usize = 0, skipped_too_long: usize = 0 };

const read_buffer_len = 16 * 1024;

/// Runs argv to the end, calling on_line for each line of its stdout.
pub fn runLines(gpa: std.mem.Allocator, argv: []const []const u8, ctx: ?*anyopaque, on_line: LineFn, opts: Options) !Stats {
    const io = rt.io();
    var child = try spawn(io, argv);
    // Kills the child if anything below fails. A no-op once wait() has reaped it.
    defer child.kill(io);

    var counts: Counts = .{};
    try pump(gpa, io, child.stdout.?, ctx, on_line, opts, &counts);
    const term = try child.wait(io);
    return .{ .lines = counts.lines, .skipped_too_long = counts.skipped_too_long, .exit_code = exitCode(term) };
}

/// A child whose stdout is read on a reader thread until it ends or stop() is called.
///
/// Call wait() exactly once, also after stop(): it frees the LineProcess. stop(), wait()
/// and waitOutputEnd() are not safe to call concurrently with each other; call them
/// from the thread that owns the LineProcess.
pub const LineProcess = struct {
    gpa: std.mem.Allocator,
    child: std.process.Child,
    ctx: ?*anyopaque,
    on_line: LineFn,
    opts: Options,
    /// Written by the reader thread, read by the owner once the reader is joined.
    counts: Counts = .{},
    reader: std.Io.Future(anyerror!void) = undefined,
    /// Set by the reader thread as it returns, for whatever reason.
    reader_done: std.Io.Event = .unset,
    joined: bool = false,
    reader_result: anyerror!void = {},
    exit_code: ?u8 = null,

    pub fn start(gpa: std.mem.Allocator, argv: []const []const u8, ctx: ?*anyopaque, on_line: LineFn, opts: Options) !*LineProcess {
        const io = rt.io();
        const self = try gpa.create(LineProcess);
        errdefer gpa.destroy(self);
        self.* = .{ .gpa = gpa, .child = try spawn(io, argv), .ctx = ctx, .on_line = on_line, .opts = opts };
        errdefer self.child.kill(io);
        self.reader = try io.concurrent(readTask, .{ self, self.child.stdout.? });
        return self;
    }

    /// Ends the child early: cancels the reader, which joins it, then kills the child.
    /// Only this LineProcess's own child is killed, never its descendants. Lines the
    /// child wrote that the reader had not taken yet are dropped. The reader is canceled
    /// rather than drained, so a descendant that keeps the pipe open cannot hold stop()
    /// up. Afterwards Stats.exit_code is null.
    ///
    /// Idempotent. The LineProcess stays allocated until wait().
    pub fn stop(self: *LineProcess) void {
        const io = rt.io();
        const old = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(old);
        self.join(.cancel);
        // kill() is idempotent and uncancelable: it terminates the process, waits for
        // it to end, and closes its handles, including the stdout pipe the reader used.
        self.child.kill(io);
    }

    /// The child's process id, for logs and tests.
    pub fn pid(self: *const LineProcess) u32 {
        const id = self.child.id orelse return 0;
        if (builtin.os.tag == .windows) return win32.GetProcessId(id);
        return @intCast(id);
    }

    /// Blocks until the reader has finished (the child closed its stdout, normally by
    /// exiting, or on_line failed) or until timeout passes. Returns whether the reader
    /// has finished. Does not reap the child: call wait() afterwards.
    pub fn waitOutputEnd(self: *LineProcess, timeout: std.Io.Timeout) std.Io.Cancelable!bool {
        self.reader_done.waitTimeout(rt.io(), timeout) catch |err| switch (err) {
            error.Timeout => return false,
            error.Canceled => |e| return e,
        };
        return true;
    }

    /// Waits for the child's output to end and for the child to exit, then frees the
    /// LineProcess and returns its Stats. If on_line failed, kills the child and returns
    /// that error.
    pub fn wait(self: *LineProcess) !Stats {
        const io = rt.io();
        defer self.gpa.destroy(self);
        // A no-op once the child has been reaped.
        errdefer self.child.kill(io);

        self.join(.await);
        self.reader_result catch |err| switch (err) {
            error.Canceled => {}, // stop() ended the reader.
            else => return err,
        };
        if (self.child.id != null) self.exit_code = exitCode(try self.child.wait(io));
        return .{
            .lines = self.counts.lines,
            .skipped_too_long = self.counts.skipped_too_long,
            .exit_code = self.exit_code,
        };
    }

    fn join(self: *LineProcess, how: enum { await, cancel }) void {
        if (self.joined) return;
        const io = rt.io();
        self.reader_result = switch (how) {
            .await => self.reader.await(io),
            .cancel => self.reader.cancel(io),
        };
        self.joined = true;
    }

    fn readTask(self: *LineProcess, out: std.Io.File) anyerror!void {
        const io = rt.io();
        defer self.reader_done.set(io);
        return pump(self.gpa, io, out, self.ctx, self.on_line, self.opts, &self.counts);
    }
};

fn spawn(io: std.Io, argv: []const []const u8) std.process.SpawnError!std.process.Child {
    return std.process.spawn(io, .{ .argv = argv, .stdin = .ignore, .stdout = .pipe, .stderr = .inherit });
}

fn exitCode(term: std.process.Child.Term) ?u8 {
    return switch (term) {
        .exited => |code| code,
        else => null,
    };
}

/// Reads lines from out until it ends. Returns error.Canceled if the read was canceled.
fn pump(gpa: std.mem.Allocator, io: std.Io, out: std.Io.File, ctx: ?*anyopaque, on_line: LineFn, opts: Options, counts: *Counts) anyerror!void {
    var buf: [read_buffer_len]u8 = undefined;
    var file_reader = out.readerStreaming(io, &buf);
    const r = &file_reader.interface;

    var line: std.Io.Writer.Allocating = .init(gpa);
    defer line.deinit();

    // streamDelimiterLimit reports StreamTooLong once it has taken `limit` bytes without
    // reaching the delimiter, so this keeps up to max_line + 1 bytes: a full line and its CR.
    const limit: std.Io.Limit = .limited(opts.max_line +| 2);
    while (true) {
        line.clearRetainingCapacity();
        _ = r.streamDelimiterLimit(&line.writer, '\n', limit) catch |err| switch (err) {
            error.StreamTooLong => {
                counts.skipped_too_long += 1;
                _ = r.discardDelimiterInclusive('\n') catch |e| switch (e) {
                    error.EndOfStream => return,
                    error.ReadFailed => return readError(&file_reader),
                };
                continue;
            },
            error.ReadFailed => return readError(&file_reader),
            error.WriteFailed => return error.OutOfMemory,
        };
        // Next comes the LF, or the end of the stream.
        const at_end = if (r.takeByte()) |_| false else |err| switch (err) {
            error.EndOfStream => true,
            error.ReadFailed => return readError(&file_reader),
        };
        var text = line.written();
        if (at_end and text.len == 0) return;
        if (std.mem.endsWith(u8, text, "\r")) text = text[0 .. text.len - 1];
        if (text.len > opts.max_line) {
            counts.skipped_too_long += 1;
        } else {
            try deliver(io, ctx, on_line, text);
            counts.lines += 1;
        }
        if (at_end) return;
    }
}

/// A cancel request (LineProcess.stop) should land on the pipe read, not inside the
/// callback, so a callback that writes a file never stops halfway through a line.
fn deliver(io: std.Io, ctx: ?*anyopaque, on_line: LineFn, text: []const u8) anyerror!void {
    const old = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(old);
    return on_line(ctx, text);
}

fn readError(file_reader: *const std.Io.File.Reader) anyerror {
    return file_reader.err orelse error.ReadFailed;
}

const win32 = struct {
    extern "kernel32" fn GetProcessId(process: std.os.windows.HANDLE) callconv(.winapi) std.os.windows.DWORD;
};
