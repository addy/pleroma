//! pleroma spike-headless-claude: a stand-in for claude -p with stream-json, for the runner's
//! tests. It prints one system init, then answers each user message on stdin, one at a time.
//! With --replay-user-messages among its arguments it echoes each message (isReplay) as it
//! takes it into a turn, as claude 2.1.332 does; without it, there is no echo.
//!
//!   any text          an assistant text "echo: <text>", then a successful result whose
//!                     total_cost_usd is 0.001 times the turns so far
//!   TOOL              first a tool_use Read whose file_path is 300 x's
//!   SLOW              its result after 500 ms
//!   BACKGROUND        a background task starts, then its result. 200 ms later, in claude's
//!                     order: the subagent's own task pair (owned_by_subagent), the task's
//!                     task_notification, the hand-back turn (an echo with an origin, an answer
//!                     and a billed result with that origin), then an empty result (num_turns 0,
//!                     no text, the same total) for the task notification
//!   BACKGROUND NEXT   the same task, but it ends during the next message's turn, before that
//!                     turn's result (case C). The hand-back turn and the empty result run after
//!                     that result, once the message after it has come (so it waits behind them)
//!   BACKGROUND MERGE  the same task; once the next message has come, the task ends and the
//!                     hand-back turn runs a Bash tool and takes that message into the turn at
//!                     its boundary: one result, with the hand-back's origin, answers both, and no
//!                     empty result follows
//!
//! BACKGROUND NEXT and BACKGROUND MERGE read the next message before their hand-back turn, so it
//! is outstanding there whatever the runner's timing. At the end of stdin the hand-back runs alone.
//!   FOREGROUND LATE   a foreground subagent starts and outlives its turn: the result, then 200 ms
//!                     later its task_notification, with no turn of its own (no real run showed
//!                     this; it is how a background end can come with no result)
//!   REFUSE            api_retry authentication_failed, then a 401 error result, at the same cost
//!   NOISE             a line that isn't JSON, then a result with no total_cost_usd
//!   EXIT <n>          exits with code n
//!
//! It exits 0 when stdin ends.

const std = @import("std");
const rt = @import("../rt.zig");

const Allocator = std.mem.Allocator;

pub fn cli(gpa: Allocator, args: []const []const u8) !u8 {
    const io = rt.io();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();

    var buf: [64 * 1024]u8 = undefined;
    var in = rt.stdin().readerStreaming(io, &buf);
    var f: Fake = .{ .io = io, .in = &in.interface };
    for (args) |a| {
        if (std.mem.eql(u8, a, "--replay-user-messages")) f.replay = true;
    }
    f.emit("{\"type\":\"system\",\"subtype\":\"init\",\"session_id\":\"fake-session\",\"model\":\"fake\",\"apiKeySource\":\"apiKeyHelper\"}");

    while (true) {
        _ = arena_state.reset(.retain_capacity);
        const text = (try f.nextMessage(arena_state.allocator())) orelse return 0;
        if (try f.answer(arena_state.allocator(), text)) |code| return code;
        if (f.eof) return 0;
    }
}

const task_started = "{\"type\":\"system\",\"subtype\":\"task_started\",\"task_id\":\"fake-task\",\"description\":\"background work\",\"is_backgrounded\":true,\"task_type\":\"local_agent\"}";
const owned_started = "{\"type\":\"system\",\"subtype\":\"task_started\",\"task_id\":\"fake-bash\",\"owned_by_subagent\":true,\"description\":\"the subagent's own Bash\",\"is_backgrounded\":false,\"parent_task_id\":\"fake-task\",\"task_type\":\"local_bash\"}";
const owned_ended = "{\"type\":\"system\",\"subtype\":\"task_notification\",\"task_id\":\"fake-bash\",\"owned_by_subagent\":true,\"status\":\"completed\"}";
const task_ended = "{\"type\":\"system\",\"subtype\":\"task_notification\",\"task_id\":\"fake-task\",\"status\":\"completed\"}";
const fg_started = "{\"type\":\"system\",\"subtype\":\"task_started\",\"task_id\":\"fake-fg\",\"description\":\"foreground work\",\"is_backgrounded\":false,\"task_type\":\"local_agent\"}";
const fg_ended = "{\"type\":\"system\",\"subtype\":\"task_notification\",\"task_id\":\"fake-fg\",\"status\":\"completed\"}";
const handback_origin = "{\"kind\":\"peer\",\"from\":\"fake-task\",\"handback\":true}";
const handback_echo = "{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":\"<agent-message from=\\\"fake-task\\\">[Subagent hand-back] the background work is done</agent-message>\"},\"parent_tool_use_id\":null,\"isReplay\":true,\"isSynthetic\":true,\"origin\":" ++ handback_origin ++ "}";

const Fake = struct {
    io: std.Io,
    in: *std.Io.Reader,
    turns: u32 = 0,
    /// --replay-user-messages was given.
    replay: bool = false,
    /// A BACKGROUND NEXT task ends during the next message's turn.
    pending: bool = false,
    eof: bool = false,

    fn emit(f: *Fake, line: []const u8) void {
        const out = rt.stdout();
        out.writeStreamingAll(f.io, line) catch {};
        out.writeStreamingAll(f.io, "\n") catch {};
    }

    fn total(f: *Fake) f64 {
        return @as(f64, @floatFromInt(f.turns)) * 0.001;
    }

    fn sleep(f: *Fake, ms: i64) void {
        f.io.sleep(.fromMilliseconds(ms), .awake) catch {};
    }

    /// The next user message's text, copied into arena; null at the end of stdin.
    fn nextMessage(f: *Fake, arena: Allocator) !?[]const u8 {
        while (true) {
            const line = f.in.takeDelimiter('\n') catch |err| switch (err) {
                error.StreamTooLong => continue,
                error.ReadFailed => null,
            } orelse {
                f.eof = true;
                return null;
            };
            const text = contentOf(arena, line) orelse continue;
            return try arena.dupe(u8, text);
        }
    }

    /// claude's echo of a message it has taken into a turn, with --replay-user-messages.
    fn echo(f: *Fake, arena: Allocator, text: []const u8) !void {
        if (!f.replay) return;
        f.emit(try std.json.Stringify.valueAlloc(arena, .{
            .type = "user",
            .message = .{ .role = "user", .content = text },
            .parent_tool_use_id = null,
            .session_id = "fake-session",
            .isReplay = true,
        }, .{}));
    }

    fn say(f: *Fake, arena: Allocator, text: []const u8) !void {
        const json = try std.json.Stringify.valueAlloc(arena, text, .{});
        f.emit(try std.fmt.allocPrint(arena, "{{\"type\":\"assistant\",\"message\":{{\"role\":\"assistant\",\"content\":[{{\"type\":\"text\",\"text\":{s}}}]}}}}", .{json}));
    }

    /// An exit code for EXIT <n>, else null.
    fn answer(f: *Fake, arena: Allocator, text: []const u8) !?u8 {
        if (std.mem.startsWith(u8, text, "EXIT ")) {
            return std.fmt.parseInt(u8, std.mem.trim(u8, text[5..], " "), 10) catch 1;
        }
        if (std.mem.eql(u8, text, "REFUSE")) {
            f.emit("{\"type\":\"system\",\"subtype\":\"api_retry\",\"attempt\":1,\"max_retries\":10,\"retry_delay_ms\":500,\"error_status\":401,\"error\":\"authentication_failed\",\"retry_attempt\":1}");
            // claude echoes a refused message only when it gives up, just before the error.
            try f.echo(arena, text);
            f.emit(try std.fmt.allocPrint(arena, "{{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":true,\"num_turns\":1,\"api_error_status\":401,\"terminal_reason\":\"api_error\",\"result\":\"Invalid API key · Fix external API key\",\"total_cost_usd\":{d}}}", .{f.total()}));
            return null;
        }
        f.turns += 1;
        try f.echo(arena, text);
        const background = std.mem.startsWith(u8, text, "BACKGROUND");
        const noise = std.mem.eql(u8, text, "NOISE");
        const late = std.mem.eql(u8, text, "FOREGROUND LATE");
        if (late) f.emit(fg_started);
        if (std.mem.eql(u8, text, "TOOL")) {
            const xs: [300]u8 = @splat('x');
            f.emit("{\"type\":\"assistant\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"tool_use\",\"id\":\"toolu_fake\",\"name\":\"Read\",\"input\":{\"file_path\":\"" ++ xs ++ "\"}}]}}");
        }
        if (background) f.emit(task_started);
        if (noise) f.emit("not json");
        try f.say(arena, try std.mem.concat(arena, u8, &.{ "echo: ", text }));
        if (std.mem.eql(u8, text, "SLOW")) f.sleep(500);
        // A BACKGROUND NEXT task ends now, before this turn's result.
        const ending = f.pending;
        if (ending) {
            f.pending = false;
            f.emit(owned_started);
            f.emit(owned_ended);
            f.emit(task_ended);
        }
        if (noise) {
            f.emit("{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":false,\"num_turns\":1,\"result\":\"noise\",\"terminal_reason\":\"completed\"}");
        } else {
            f.emit(try f.success(arena, "done", null, 1));
        }
        if (ending) {
            // The message after this one waits behind the hand-back turn and the empty result.
            const next = try f.nextMessage(arena);
            try f.handback(arena);
            if (next) |n| return f.answer(arena, n);
            return null;
        }
        if (late) {
            f.sleep(200);
            f.emit(fg_ended);
        } else if (std.mem.eql(u8, text, "BACKGROUND NEXT")) {
            f.pending = true;
        } else if (std.mem.eql(u8, text, "BACKGROUND MERGE")) {
            const next = try f.nextMessage(arena);
            f.emit(owned_started);
            f.emit(owned_ended);
            f.emit(task_ended);
            try f.merged(arena, next);
        } else if (background) {
            f.sleep(200);
            f.emit(owned_started);
            f.emit(owned_ended);
            f.emit(task_ended);
            try f.handback(arena);
        }
        return null;
    }

    /// The hand-back turn, then the empty turn for the task notification.
    fn handback(f: *Fake, arena: Allocator) !void {
        f.turns += 1;
        f.emit(handback_echo);
        try f.say(arena, "echo: the background work is done");
        f.emit(try f.success(arena, "echo: the background work is done", handback_origin, 1));
        f.emit(try std.fmt.allocPrint(arena, "{{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":false,\"num_turns\":0,\"result\":\"\",\"total_cost_usd\":{d},\"origin\":{{\"kind\":\"task-notification\",\"producer\":\"session-task\"}}}}", .{f.total()}));
    }

    /// The hand-back turn runs a Bash tool, and takes next (if any) into the turn at that boundary.
    fn merged(f: *Fake, arena: Allocator, next: ?[]const u8) !void {
        f.turns += 1;
        f.emit(handback_echo);
        f.emit("{\"type\":\"assistant\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"tool_use\",\"id\":\"toolu_fake_bash\",\"name\":\"Bash\",\"input\":{\"command\":\"echo checked\"}}]}}");
        if (next) |n| try f.echo(arena, n);
        const answered = next orelse "the background work is done";
        try f.say(arena, try std.mem.concat(arena, u8, &.{ "echo: ", answered }));
        f.emit(try f.success(arena, answered, handback_origin, 2));
    }

    fn success(f: *Fake, arena: Allocator, text: []const u8, origin: ?[]const u8, num_turns: u32) ![]const u8 {
        const json = try std.json.Stringify.valueAlloc(arena, text, .{});
        const tail = if (origin) |o| try std.mem.concat(arena, u8, &.{ ",\"origin\":", o }) else "";
        return std.fmt.allocPrint(arena, "{{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":false,\"num_turns\":{d},\"result\":{s},\"total_cost_usd\":{d},\"api_error_status\":null,\"terminal_reason\":\"completed\"{s}}}", .{ num_turns, json, f.total(), tail });
    }
};

/// The text of a stream-json user message, or null for anything else.
fn contentOf(arena: Allocator, line: []const u8) ?[]const u8 {
    const v = std.json.parseFromSliceLeaky(std.json.Value, arena, std.mem.trimEnd(u8, line, "\r"), .{}) catch return null;
    if (v != .object) return null;
    const msg = v.object.get("message") orelse return null;
    if (msg != .object) return null;
    const content = msg.object.get("content") orelse return null;
    return if (content == .string) content.string else null;
}
