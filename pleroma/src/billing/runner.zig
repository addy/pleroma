//! pleroma headless -- <claude argv...> -- <prompt>: runs an API Familiar's claude -p with
//! stream-json in and out, and shows a readable log in its tab.
//!
//! - The prompt goes as the first user message; each line typed into the tab is the next one,
//!   one per turn, first in first out. A line typed during a turn waits for its result.
//! - OSC 7501 says working when a message is sent, or when claude takes up a background task's
//!   delivery with nothing outstanding, and idle at a result once nothing is outstanding
//!   (billing/stream.zig); never blocked, since -p denies rather than prompts.
//! - Each turn, result and refusal goes to serve as POST /v1/billing/report, as the agent,
//!   with a 2 s bound. The turn report goes before its message, and a switching reply holds
//!   it: from then on every line is dropped.
//! - Three threads: the reader (claude's stdout), the console (typed lines) and the main
//!   loop (sending). One mutex guards the Stream, the queue and stdout.
//! - When claude's stdout ends, the runner waits for it and exits with its code. When its own
//!   stdin ends, it closes claude's stdin once no turn runs and the queue is empty.

const std = @import("std");
const builtin = @import("builtin");
const rt = @import("../rt.zig");
const osc7501 = @import("../osc7501.zig");
const client_mod = @import("../client/client.zig");
const money = @import("money.zig");
const stream = @import("stream.zig");

const Allocator = std.mem.Allocator;

/// Appended to claude's argv. --replay-user-messages makes claude echo each message when it takes
/// it into a turn, which tells stream.zig which result ends that message's turn.
pub const stream_flags = [_][]const u8{ "-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose", "--replay-user-messages" };
pub const report_path = "/v1/billing/report";
pub const report_timeout_ms: u32 = 2000;

const offline_text = "tally offline";
const not_sent_text = "· not sent: Pleroma is moving this Familiar to the subscription";
const usage = "usage: pleroma headless -- <claude argv...> -- <prompt>   (Pleroma launches it)\n";

/// The longest line of claude's stdout the runner reads; a longer one is skipped.
const max_claude_line = 16 << 20;
/// The longest typed line kept; the rest of it is dropped.
const max_typed_line = 1 << 20;

pub const Split = struct { claude: []const []const u8, prompt: []const u8 };

/// args are "--", claude's argv as the recipe builds it, then "--" and the prompt.
pub fn split(args: []const []const u8) error{Usage}!Split {
    if (args.len < 4) return error.Usage;
    if (!std.mem.eql(u8, args[0], "--")) return error.Usage;
    if (!std.mem.eql(u8, args[args.len - 2], "--")) return error.Usage;
    const claude = args[1 .. args.len - 2];
    if (std.mem.eql(u8, claude[0], "--")) return error.Usage;
    return .{ .claude = claude, .prompt = args[args.len - 1] };
}

/// Typed bytes in, whole lines out: split at CR or LF (so CRLF too), trimmed of spaces and
/// tabs, and empty ones dropped.
pub const LineBuffer = struct {
    pending: std.ArrayList(u8) = .empty,

    pub fn deinit(self: *LineBuffer, gpa: Allocator) void {
        self.pending.deinit(gpa);
    }

    /// The lines chunk completes, allocated in arena. The rest waits for the next chunk.
    pub fn push(self: *LineBuffer, gpa: Allocator, arena: Allocator, chunk: []const u8) ![]const []const u8 {
        var lines: std.ArrayList([]const u8) = .empty;
        for (chunk) |c| {
            if (c == '\r' or c == '\n') {
                if (try self.take(arena)) |l| try lines.append(arena, l);
            } else if (self.pending.items.len < max_typed_line) {
                try self.pending.append(gpa, c);
            }
        }
        return lines.items;
    }

    /// The last line, which no line end followed, at the end of input.
    pub fn finish(self: *LineBuffer, arena: Allocator) !?[]const u8 {
        return self.take(arena);
    }

    fn take(self: *LineBuffer, arena: Allocator) !?[]const u8 {
        defer self.pending.clearRetainingCapacity();
        const t = std.mem.trim(u8, self.pending.items, " \t");
        if (t.len == 0) return null;
        return try arena.dupe(u8, t);
    }
};

/// The console's UTF-16 to UTF-8. A surrogate pair split across two reads is joined; a lone
/// surrogate becomes '?'.
pub const Utf16 = struct {
    high: ?u16 = null,

    pub fn convert(self: *Utf16, gpa: Allocator, out: *std.ArrayList(u8), units: []const u16) !void {
        for (units) |u| {
            if (self.high) |h| {
                self.high = null;
                if (isLow(u)) {
                    const cp: u21 = 0x10000 + (@as(u21, h - 0xD800) << 10) + (u - 0xDC00);
                    try appendCodepoint(gpa, out, cp);
                    continue;
                }
                try out.append(gpa, '?');
            }
            if (isHigh(u)) {
                self.high = u;
            } else if (isLow(u)) {
                try out.append(gpa, '?');
            } else {
                try appendCodepoint(gpa, out, u);
            }
        }
    }

    fn isHigh(u: u16) bool {
        return u >= 0xD800 and u <= 0xDBFF;
    }
    fn isLow(u: u16) bool {
        return u >= 0xDC00 and u <= 0xDFFF;
    }
    fn appendCodepoint(gpa: Allocator, out: *std.ArrayList(u8), cp: u21) !void {
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &buf) catch unreachable; // surrogates never get here
        try out.appendSlice(gpa, buf[0..n]);
    }
};

// ---- the runner ----------------------------------------------------------------

/// Thread-safe: the reader and console threads allocate too.
const gpa_shared = std.heap.smp_allocator;

const Reply = struct { line: ?[]const u8 = null, switching: bool = false, why: []const u8 = "" };

const Shared = struct {
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    s: stream.Stream = .{},
    /// Typed lines not sent yet, owned by gpa_shared.
    queue: std.ArrayList([]u8) = .empty,
    queue_head: usize = 0,
    input_done: bool = false,
    claude_done: bool = false,
    /// A message was sent, and its result isn't handled yet (reported and printed).
    busy: bool = false,
    /// serve said it is moving this Familiar to the subscription.
    switching: bool = false,

    fn lock(sh: *Shared) void {
        sh.mutex.lockUncancelable(sh.io);
    }
    fn unlock(sh: *Shared) void {
        sh.mutex.unlock(sh.io);
    }
    fn wake(sh: *Shared) void {
        sh.cond.broadcast(sh.io);
    }

    /// Writes bytes to stdout. Call with the mutex held. A failed write is dropped: the
    /// log is for a person, and claude must go on.
    fn emit(sh: *Shared, bytes: []const u8) void {
        rt.stdout().writeStreamingAll(sh.io, bytes) catch {};
    }

    fn emitLine(sh: *Shared, line: []const u8) void {
        sh.emit(line);
        sh.emit("\n");
    }

    /// The log lines, then the OSC. Call with the mutex held.
    fn emitOut(sh: *Shared, arena: Allocator, out: stream.Out) void {
        for (out.log) |l| sh.emitLine(l);
        if (out.osc) |state| sh.emitOsc(arena, state);
    }

    fn emitOsc(sh: *Shared, arena: Allocator, state: osc7501.State) void {
        const seq = osc7501.format(arena, .{ .state = state }) catch return;
        sh.emit(seq);
    }

    /// Call with the mutex held.
    fn startSwitch(sh: *Shared, why: []const u8) void {
        if (sh.switching) return;
        sh.switching = true;
        sh.emit("· moving to the subscription: ");
        sh.emitLine(why);
    }

    fn enqueue(sh: *Shared, line: []const u8) void {
        const owned = gpa_shared.dupe(u8, line) catch return;
        sh.lock();
        defer sh.unlock();
        sh.queue.append(gpa_shared, owned) catch {
            gpa_shared.free(owned);
            return;
        };
        sh.wake();
    }
};

/// POST /v1/billing/report as the agent. Anything but a 200 with a JSON object is offline.
/// The client is made per report, so a serve restarted on a new port is found again.
fn sendReport(arena: Allocator, io: std.Io, report: stream.Report) Reply {
    const body = reportBody(arena, report) catch return .{};
    var client = client_mod.Client.fromEnv(arena, io, rt.env()) catch return .{};
    client.timeout_ms = report_timeout_ms;
    const reply = client.post(arena, report_path, body) catch return .{};
    if (reply.status != 200 or reply.json != .object) return .{};
    const o = reply.json.object;
    var out: Reply = .{ .line = "" };
    if (o.get("line")) |l| if (l == .string) {
        out.line = l.string;
    };
    if (o.get("switching")) |s| out.switching = s == .bool and s.bool;
    if (o.get("why")) |w| if (w == .string) {
        out.why = w.string;
    };
    return out;
}

pub fn reportBody(arena: Allocator, report: stream.Report) ![]const u8 {
    return switch (report) {
        .turn => "{\"event\":\"turn\"}",
        .retry => |e| std.json.Stringify.valueAlloc(arena, .{ .event = "retry", .@"error" = e }, .{}),
        .result => |r| std.json.Stringify.valueAlloc(arena, .{
            .event = "result",
            .cost_usd = if (r.cost_musd) |m| @as(f64, @floatFromInt(m)) / @as(f64, @floatFromInt(money.musd_per_usd)) else null,
            .is_error = r.is_error,
            .api_error_status = r.api_error_status,
            .terminal_reason = r.terminal_reason,
            .text = r.text,
            .background = r.background,
            .unprompted = r.unprompted,
        }, .{}),
    };
}

/// The reader thread: claude's stdout, line by line, until it ends.
fn readerMain(sh: *Shared, out: std.Io.File) void {
    defer {
        sh.lock();
        sh.claude_done = true;
        sh.wake();
        sh.unlock();
    }
    var buf: [64 * 1024]u8 = undefined;
    var file_reader = out.readerStreaming(sh.io, &buf);
    const r = &file_reader.interface;
    var line: std.Io.Writer.Allocating = .init(gpa_shared);
    defer line.deinit();
    const limit: std.Io.Limit = .limited(max_claude_line + 2);
    while (true) {
        line.clearRetainingCapacity();
        _ = r.streamDelimiterLimit(&line.writer, '\n', limit) catch |err| switch (err) {
            error.StreamTooLong => {
                _ = r.discardDelimiterInclusive('\n') catch return;
                continue;
            },
            error.ReadFailed, error.WriteFailed => return,
        };
        const at_end = if (r.takeByte()) |_| false else |_| true;
        var text = line.written();
        if (std.mem.endsWith(u8, text, "\r")) text = text[0 .. text.len - 1];
        if (text.len != 0) handleLine(sh, text);
        if (at_end) return;
    }
}

fn handleLine(sh: *Shared, line: []const u8) void {
    var arena_state = std.heap.ArenaAllocator.init(gpa_shared);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    sh.lock();
    const out = sh.s.onLine(arena, line) catch {
        sh.unlock();
        return;
    };
    sh.emitOut(arena, out);
    sh.unlock();

    const report = out.report orelse return;
    const reply = sendReport(arena, sh.io, report);

    sh.lock();
    defer sh.unlock();
    switch (report) {
        .result => |r| {
            var w: std.Io.Writer.Allocating = .init(arena);
            const what = if (out.work_ended) "· background work ended" else if (r.unprompted) "· background turn ended" else "· turn ended";
            w.writer.writeAll(what) catch {};
            if (out.turn_cost_musd) |c| {
                if (money.usd4(arena, c)) |amount| w.writer.print(" · {s}", .{amount}) catch {} else |_| {}
            }
            w.writer.print(" · {s}", .{reply.line orelse offline_text}) catch {};
            sh.emitLine(w.written());
            if (!r.unprompted) sh.busy = false;
        },
        .retry, .turn => {},
    }
    if (reply.switching) sh.startSwitch(reply.why);
    sh.wake();
}

/// The console thread: typed lines into the queue, until stdin ends.
fn consoleMain(sh: *Shared) void {
    var lb: LineBuffer = .{};
    defer lb.deinit(gpa_shared);
    var arena_state = std.heap.ArenaAllocator.init(gpa_shared);
    defer arena_state.deinit();

    const in = rt.stdin();
    if (builtin.os.tag == .windows and win32.isConsole(in.handle)) {
        var u: Utf16 = .{};
        var utf8: std.ArrayList(u8) = .empty;
        defer utf8.deinit(gpa_shared);
        var units: [1024]u16 = undefined;
        while (true) {
            var n: std.os.windows.DWORD = 0;
            if (win32.ReadConsoleW(in.handle, &units, units.len, &n, null) == .FALSE or n == 0) break;
            utf8.clearRetainingCapacity();
            u.convert(gpa_shared, &utf8, units[0..n]) catch break;
            pushLines(sh, &lb, arena_state.allocator(), utf8.items);
            _ = arena_state.reset(.retain_capacity);
        }
    } else {
        var buf: [4096]u8 = undefined;
        while (true) {
            const n = in.readStreaming(sh.io, &.{&buf}) catch break;
            if (n == 0) break;
            pushLines(sh, &lb, arena_state.allocator(), buf[0..n]);
            _ = arena_state.reset(.retain_capacity);
        }
    }
    if (lb.finish(arena_state.allocator()) catch null) |last| sh.enqueue(last);
    sh.lock();
    sh.input_done = true;
    sh.wake();
    sh.unlock();
}

fn pushLines(sh: *Shared, lb: *LineBuffer, arena: Allocator, bytes: []const u8) void {
    const lines = lb.push(gpa_shared, arena, bytes) catch return;
    for (lines) |l| sh.enqueue(l);
}

/// pleroma headless. Ends the process itself (std.process.exit) with claude's exit code, so a
/// console thread still blocked on a read never holds it up.
pub fn cli(gpa: Allocator, args: []const []const u8) !u8 {
    _ = gpa;
    const parts = split(args) catch {
        std.Io.File.stderr().writeStreamingAll(rt.io(), usage) catch {};
        return 2;
    };
    const io = rt.io();

    if (builtin.os.tag == .windows) _ = win32.SetConsoleOutputCP(65001);
    rt.stdout().enableAnsiEscapeCodes(io) catch {};

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa_shared);
    try argv.appendSlice(gpa_shared, parts.claude);
    try argv.appendSlice(gpa_shared, &stream_flags);

    var child = std.process.spawn(io, .{
        .argv = argv.items,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .inherit,
    }) catch |err| {
        var b: [512]u8 = undefined;
        const msg = std.fmt.bufPrint(&b, "· cannot start {s}: {t}\n", .{ parts.claude[0], err }) catch "· cannot start claude\n";
        rt.stdout().writeStreamingAll(io, msg) catch {};
        return 1;
    };
    defer child.kill(io);

    var sh: Shared = .{ .io = io };
    try sh.queue.append(gpa_shared, try gpa_shared.dupe(u8, parts.prompt));

    const reader = try std.Thread.spawn(.{}, readerMain, .{ &sh, child.stdout.? });
    const console = try std.Thread.spawn(.{}, consoleMain, .{&sh});
    console.detach();

    mainLoop(&sh, &child);
    reader.join();

    const term: ?std.process.Child.Term = child.wait(io) catch null;
    const code: u8 = if (term) |t| switch (t) {
        .exited => |c| c,
        else => 1,
    } else 1;
    {
        var arena_state = std.heap.ArenaAllocator.init(gpa_shared);
        defer arena_state.deinit();
        sh.lock();
        defer sh.unlock();
        if (sh.s.turn_running) sh.emitOsc(arena_state.allocator(), .idle);
        var b: [64]u8 = undefined;
        sh.emitLine(std.fmt.bufPrint(&b, "· claude exited ({d})", .{code}) catch "· claude exited");
    }
    std.process.exit(code);
}

/// Sends queued lines one per turn until claude's stdout ends.
fn mainLoop(sh: *Shared, child: *std.process.Child) void {
    while (true) {
        var arena_state = std.heap.ArenaAllocator.init(gpa_shared);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        sh.lock();
        const text: []u8 = while (true) {
            if (sh.claude_done) {
                sh.unlock();
                return;
            }
            if (!sh.busy) {
                if (sh.queue_head < sh.queue.items.len) {
                    const t = sh.queue.items[sh.queue_head];
                    sh.queue_head += 1;
                    break t;
                }
                if (sh.input_done) {
                    if (child.stdin) |f| {
                        f.close(sh.io);
                        child.stdin = null;
                    }
                }
            }
            sh.cond.waitUncancelable(sh.io, &sh.mutex);
        };
        if (sh.switching) {
            sh.emitLine(not_sent_text);
            sh.unlock();
            gpa_shared.free(text);
            continue;
        }
        sh.unlock();
        defer gpa_shared.free(text);

        const reply = sendReport(arena, sh.io, .turn);

        sh.lock();
        if (reply.switching) sh.startSwitch(reply.why);
        if (sh.switching) {
            sh.emitLine(not_sent_text);
            sh.unlock();
            continue;
        }
        const msg = sh.s.userMessage(arena, text) catch {
            sh.unlock();
            continue;
        };
        sh.emit("\n");
        sh.emitOut(arena, msg.out);
        sh.busy = true;
        sh.unlock();

        // A claude that has gone can't take it; its stdout's end ends the loop.
        if (child.stdin) |f| f.writeStreamingAll(sh.io, msg.json) catch {};
    }
}

const win32 = struct {
    const win = std.os.windows;
    fn isConsole(handle: win.HANDLE) bool {
        var mode: win.DWORD = 0;
        return GetConsoleMode(handle, &mode) != .FALSE;
    }

    extern "kernel32" fn GetConsoleMode(handle: win.HANDLE, mode: *win.DWORD) callconv(.winapi) win.BOOL;
    extern "kernel32" fn ReadConsoleW(handle: win.HANDLE, buffer: [*]u16, to_read: win.DWORD, read: *win.DWORD, control: ?*anyopaque) callconv(.winapi) win.BOOL;
    extern "kernel32" fn SetConsoleOutputCP(code_page: win.UINT) callconv(.winapi) win.BOOL;
};
