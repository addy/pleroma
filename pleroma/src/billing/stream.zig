//! One line of claude's stream-json in; what the runner shows and reports out. Pure: no I/O.
//!
//! A line that isn't JSON, or isn't an object, shows and reports nothing. Bytes that aren't
//! UTF-8 become '?' before the line is parsed, since std.json refuses them.
//!
//! Which turn a result ends (claude 2.1.332, seen in Task 14's run and the t14b probes):
//! - claude queues what arrives while it works: the runner's messages, and the deliveries of a
//!   background task that ended (a subagent's hand-back, then a task notification). It runs each
//!   in a turn of its own, or merges it into the running turn at a tool boundary.
//! - With --replay-user-messages, claude echoes a message (a "user" line with isReplay) when it
//!   takes it into a turn, so the next result ends that message's turn. A result with no
//!   "origin" ends it too, echo or not: every turn a message started has none. Any other result
//!   is a background turn's, and the message stays outstanding.
//! - Only the main agent's subagents (task_type local_agent) count as background work, which
//!   holds a switch. A Bash run in the background (a dev server, a watcher) may never end, and
//!   the switch's close ends it, as a pause would; a subagent's own tasks aren't counted either.
//! - A background task's task_notification means its deliveries are still to run. Background
//!   work counts as running until a turn has taken them: a result with an origin, a result after
//!   an echo with an origin, or any result no message started.
//! - Serve keeps the background of the last result report. When background work ends on a line
//!   with no result to report (a foreground subagent's notification, the empty turn below), the
//!   stream reports a result of its own: no message started it, no background, no cost.
//! - After a hand-back, claude may run the task notification as an empty turn: num_turns 0, no
//!   text, the same total. When no message started it, it shows nothing, and reports only the
//!   end of background work it may bring (above).
//! - OSC 7501 says working when a message is sent, and when a delivery's echo comes with nothing
//!   outstanding; idle at a result when nothing is outstanding.

const std = @import("std");
const osc7501 = @import("../osc7501.zig");
const money = @import("money.zig");
const rules = @import("rules.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

/// The most of an error result's text that goes in a report.
pub const max_text_bytes = 1024;
/// The most of a tool's input, as JSON, that goes in the log.
pub const max_tool_input_bytes = 100;

pub const ResultReport = struct {
    cost_musd: ?u64,
    is_error: bool,
    api_error_status: ?u16,
    terminal_reason: ?[]const u8,
    /// Set only when is_error: the result text, cut to max_text_bytes at a UTF-8 boundary.
    text: ?[]const u8,
    background: bool,
    unprompted: bool,
};

pub const Report = union(enum) { turn, result: ResultReport, retry: []const u8 };

pub const Out = struct {
    log: []const []const u8 = &.{},
    osc: ?osc7501.State = null,
    report: ?Report = null,
    turn_cost_musd: ?u64 = null,
    /// report is the stream's own: background work ended, and no turn did (work_ended_report).
    work_ended: bool = false,
};

/// The result the stream reports when background work ends with no result to say so. No message
/// started it, so it never ends a running turn, and with no cost it adds nothing to the tally.
pub const work_ended_report: ResultReport = .{
    .cost_musd = null,
    .is_error = false,
    .api_error_status = null,
    .terminal_reason = null,
    .text = null,
    .background = false,
    .unprompted = true,
};

pub const Message = struct { json: []const u8, out: Out };

/// The most tasks the Stream tells apart at once. More are counted, and end at any notification
/// no kept task matches (an uncounted Bash's too), with no delivery awaited.
pub const max_tasks = 32;

const Task = struct { id: u64, backgrounded: bool };

pub const Stream = struct {
    /// A message was sent, and the result that ends its turn hasn't come.
    turn_running: bool = false,
    /// claude has taken that message into a turn (its echo came): the next result ends it.
    taken: bool = false,
    /// The main agent's subagents (task_type local_agent) that have started and not ended. A
    /// subagent's own tasks (owned_by_subagent) and any Bash aren't counted. A foreground one
    /// (is_backgrounded false) is, in case it outlives its turn, but its end awaits no delivery.
    background: u32 = 0,
    /// A background task ended, and no turn has taken its deliveries yet.
    delivering: bool = false,
    /// A delivery was echoed into the turn now running, so its result ends the delivering.
    delivery_taken: bool = false,
    last_total_musd: u64 = 0,
    retried: bool = false,
    /// The counted tasks, their ids hashed; the first task_count are live.
    tasks: [max_tasks]Task = undefined,
    task_count: u8 = 0,
    /// Tasks counted in background beyond max_tasks, whose ids aren't kept.
    untold: u32 = 0,
    /// The background the last result report gave serve.
    told_background: bool = false,

    /// The stream-json user message for text, and a newline. Bytes of text that aren't UTF-8
    /// become '?' first. Logs "> <text>", sets OSC working and reports a turn.
    pub fn userMessage(self: *Stream, arena: Allocator, text: []const u8) !Message {
        const clean = try validUtf8(arena, text);
        const json = try std.json.Stringify.valueAlloc(arena, .{
            .type = "user",
            .message = .{ .role = "user", .content = clean },
        }, .{});
        const log = try arena.alloc([]const u8, 1);
        log[0] = try std.mem.concat(arena, u8, &.{ "> ", clean });
        self.turn_running = true;
        self.taken = false;
        self.retried = false;
        return .{
            .json = try std.mem.concat(arena, u8, &.{ json, "\n" }),
            .out = .{ .log = log, .osc = .working, .report = .turn },
        };
    }

    pub fn onLine(self: *Stream, arena: Allocator, line: []const u8) !Out {
        var out = try self.parse(arena, line);
        if (out.report) |r| switch (r) {
            .result => |res| self.told_background = res.background,
            .turn, .retry => {},
        };
        // Serve hears every change of background to false, a result or not.
        if (out.report == null and self.told_background and !self.backgroundRuns()) {
            self.told_background = false;
            out.report = .{ .result = work_ended_report };
            out.work_ended = true;
        }
        return out;
    }

    /// Background work runs, or its deliveries are still to come.
    fn backgroundRuns(self: *const Stream) bool {
        return self.background > 0 or self.delivering;
    }

    fn parse(self: *Stream, arena: Allocator, line: []const u8) !Out {
        const clean = try validUtf8(arena, line);
        const v = std.json.parseFromSliceLeaky(Value, arena, clean, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .{},
        };
        if (v != .object) return .{};
        const kind = str(v.object, "type") orelse return .{};
        if (std.mem.eql(u8, kind, "assistant")) return assistant(arena, v.object);
        if (std.mem.eql(u8, kind, "system")) return self.system(arena, v.object);
        if (std.mem.eql(u8, kind, "result")) return self.result(arena, v.object);
        if (std.mem.eql(u8, kind, "user")) return self.echo(v.object);
        return .{};
    }

    /// An echo of a message claude has taken into a turn. Other user lines (tool results) and
    /// a subagent's own messages show and report nothing.
    fn echo(self: *Stream, o: std.json.ObjectMap) Out {
        if (!flag(o, "isReplay")) return .{};
        if (o.get("parent_tool_use_id")) |p| if (p != .null) return .{};
        if (has(o, "origin") or flag(o, "isSynthetic")) {
            // A background task's delivery: a turn of claude's own, unless a message is outstanding.
            self.delivery_taken = true;
            return if (self.turn_running) .{} else .{ .osc = .working };
        }
        if (self.turn_running) self.taken = true;
        return .{};
    }

    fn taskStarted(self: *Stream, o: std.json.ObjectMap) void {
        if (flag(o, "owned_by_subagent")) return;
        const kind = str(o, "task_type") orelse return;
        if (!std.mem.eql(u8, kind, "local_agent")) return;
        self.background +|= 1;
        if (self.task_count < max_tasks) {
            const fg = if (o.get("is_backgrounded")) |b| b == .bool and !b.bool else false;
            self.tasks[self.task_count] = .{ .id = taskHash(o), .backgrounded = !fg };
            self.task_count += 1;
        } else {
            self.untold +|= 1;
        }
    }

    /// A notification for a counted task ends it; a background task's deliveries are then
    /// awaited. One no counted task matches (counted twice) changes nothing.
    fn taskEnded(self: *Stream, o: std.json.ObjectMap) void {
        if (flag(o, "owned_by_subagent")) return;
        const h = taskHash(o);
        for (self.tasks[0..self.task_count], 0..) |t, i| {
            if (t.id != h) continue;
            self.task_count -= 1;
            self.tasks[i] = self.tasks[self.task_count];
            self.background -|= 1;
            if (t.backgrounded) self.delivering = true;
            return;
        }
        if (self.untold > 0) {
            self.untold -= 1;
            self.background -|= 1;
        }
    }

    fn system(self: *Stream, arena: Allocator, o: std.json.ObjectMap) !Out {
        const sub = str(o, "subtype") orelse return .{};
        if (std.mem.eql(u8, sub, "task_started")) {
            self.taskStarted(o);
        } else if (std.mem.eql(u8, sub, "task_notification")) {
            self.taskEnded(o);
        } else if (std.mem.eql(u8, sub, "api_retry")) {
            const err = str(o, "error") orelse return .{};
            if (self.retried or !isRetryRefusal(err)) return .{};
            self.retried = true;
            const log = try arena.alloc([]const u8, 1);
            log[0] = try std.fmt.allocPrint(arena, "· the API is refusing the key ({s})", .{err});
            return .{ .log = log, .report = .{ .retry = err } };
        }
        return .{};
    }

    fn result(self: *Stream, arena: Allocator, o: std.json.ObjectMap) !Out {
        const total = costOf(o.get("total_cost_usd"));
        var turn_cost: ?u64 = null;
        if (total) |t| {
            // As the tally counts it: a smaller total is a new conversation.
            turn_cost = if (t >= self.last_total_musd) t - self.last_total_musd else t;
            self.last_total_musd = t;
        }
        const is_error = if (o.get("is_error")) |b| b == .bool and b.bool else false;
        const reason = str(o, "terminal_reason");
        var text: ?[]const u8 = null;
        var log: []const []const u8 = &.{};
        if (is_error) {
            const full = str(o, "result") orelse "";
            text = cut(full, max_text_bytes);
            const l = try arena.alloc([]const u8, 1);
            l[0] = if (full.len != 0)
                try std.fmt.allocPrint(arena, "· the turn failed: {s}", .{full})
            else
                try std.fmt.allocPrint(arena, "· the turn failed ({s})", .{reason orelse "no text"});
            log = l;
        }
        // The outstanding message's turn ends here when claude took it, or when no background
        // delivery started this turn.
        const origin = has(o, "origin");
        const prompted = self.turn_running and (self.taken or !origin);
        if (prompted) {
            self.turn_running = false;
            self.taken = false;
        }
        const echoed = self.delivery_taken;
        if (echoed or origin or !prompted) self.delivering = false;
        self.delivery_taken = false;
        // A delivery's echo set working when nothing was outstanding: end it even here.
        if (!prompted and !is_error and emptyTurn(o)) return .{ .osc = if (echoed and !self.turn_running) .idle else null };
        const report: ResultReport = .{
            .cost_musd = total,
            .is_error = is_error,
            .api_error_status = statusOf(o.get("api_error_status")),
            .terminal_reason = reason,
            .text = text,
            .background = self.backgroundRuns(),
            .unprompted = !prompted,
        };
        // A message still outstanding keeps the tab working.
        const osc: ?osc7501.State = if (self.turn_running) null else .idle;
        return .{ .log = log, .osc = osc, .report = .{ .result = report }, .turn_cost_musd = turn_cost };
    }
};

fn assistant(arena: Allocator, o: std.json.ObjectMap) !Out {
    const msg = o.get("message") orelse return .{};
    if (msg != .object) return .{};
    const content = msg.object.get("content") orelse return .{};
    if (content != .array) return .{};
    var log: std.ArrayList([]const u8) = .empty;
    for (content.array.items) |block| {
        if (block != .object) continue;
        const kind = str(block.object, "type") orelse continue;
        if (std.mem.eql(u8, kind, "text")) {
            const text = str(block.object, "text") orelse continue;
            if (text.len != 0) try log.append(arena, text);
        } else if (std.mem.eql(u8, kind, "tool_use")) {
            const name = str(block.object, "name") orelse "?";
            const input = if (block.object.get("input")) |in| try std.json.Stringify.valueAlloc(arena, in, .{}) else "";
            try log.append(arena, try std.fmt.allocPrint(arena, "  [{s}] {s}", .{ name, cut(input, max_tool_input_bytes) }));
        }
    }
    return .{ .log = log.items };
}

fn isRetryRefusal(err: []const u8) bool {
    for (rules.retry_errors) |e| if (std.mem.eql(u8, e, err)) return true;
    return false;
}

/// The empty turn claude may run after a hand-back: no turns, no text.
fn emptyTurn(o: std.json.ObjectMap) bool {
    const n = o.get("num_turns") orelse return false;
    if (n != .integer or n.integer != 0) return false;
    const text = str(o, "result") orelse return false;
    return text.len == 0;
}

fn taskHash(o: std.json.ObjectMap) u64 {
    return std.hash.Wyhash.hash(0, str(o, "task_id") orelse "");
}

fn flag(o: std.json.ObjectMap, key: []const u8) bool {
    const v = o.get(key) orelse return false;
    return v == .bool and v.bool;
}

/// key is there and isn't null.
fn has(o: std.json.ObjectMap, key: []const u8) bool {
    const v = o.get(key) orelse return false;
    return v != .null;
}

fn str(o: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = o.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

/// A cost in USD as micro-dollars: a float, a whole number, or a number too long for either.
fn costOf(v: ?Value) ?u64 {
    const val = v orelse return null;
    return switch (val) {
        .float => |f| money.musdFromUsd(f),
        .integer => |i| if (i < 0) null else money.musdFromUsd(@floatFromInt(i)),
        .number_string => |s| money.musdFromUsd(std.fmt.parseFloat(f64, s) catch return null),
        else => null,
    };
}

fn statusOf(v: ?Value) ?u16 {
    const val = v orelse return null;
    if (val != .integer) return null;
    return std.math.cast(u16, val.integer);
}

/// bytes with each byte that isn't part of valid UTF-8 replaced by '?'. Always a new slice.
pub fn validUtf8(gpa: Allocator, bytes: []const u8) ![]u8 {
    const out = try gpa.alloc(u8, bytes.len);
    var i: usize = 0;
    while (i < bytes.len) {
        const b = bytes[i];
        if (b < 0x80) {
            out[i] = b;
            i += 1;
            continue;
        }
        const n: usize = std.unicode.utf8ByteSequenceLength(b) catch 0;
        if (n == 0 or i + n > bytes.len) {
            out[i] = '?';
            i += 1;
            continue;
        }
        if (std.unicode.utf8Decode(bytes[i .. i + n])) |_| {
            @memcpy(out[i .. i + n], bytes[i .. i + n]);
            i += n;
        } else |_| {
            out[i] = '?';
            i += 1;
        }
    }
    return out;
}

/// text's first max bytes at most, never ending inside a UTF-8 sequence.
fn cut(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    var n = max;
    while (n > 0 and (text[n] & 0xC0) == 0x80) n -= 1;
    return text[0..n];
}
