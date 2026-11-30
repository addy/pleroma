//! billing/stream.zig: stream-json lines, shaped like H1's and H3's, in; the log, OSC 7501
//! and the reports out.

const std = @import("std");
const stream = @import("stream.zig");
const osc7501 = @import("../osc7501.zig");

const testing = std.testing;
const gpa = testing.allocator;

const Msg = struct { json: []const u8, out: stream.Out };

const Fixture = struct {
    arena_state: std.heap.ArenaAllocator,
    s: stream.Stream = .{},

    fn init() Fixture {
        return .{ .arena_state = .init(gpa) };
    }
    fn deinit(f: *Fixture) void {
        f.arena_state.deinit();
    }
    fn line(f: *Fixture, text: []const u8) !stream.Out {
        return f.s.onLine(f.arena_state.allocator(), text);
    }
    fn send(f: *Fixture, text: []const u8) !Msg {
        const m = try f.s.userMessage(f.arena_state.allocator(), text);
        return .{ .json = m.json, .out = m.out };
    }
};

fn expectEmpty(out: stream.Out) !void {
    try testing.expectEqual(@as(usize, 0), out.log.len);
    try testing.expect(out.osc == null);
    try testing.expect(out.report == null);
    try testing.expect(out.turn_cost_musd == null);
}

fn expectResult(out: stream.Out) !stream.ResultReport {
    const r = out.report orelse return error.TestExpectedReport;
    return switch (r) {
        .result => |res| res,
        else => error.TestExpectedResult,
    };
}

const result_0123 =
    \\{"type":"result","subtype":"success","is_error":false,"result":"hi there","total_cost_usd":0.0123,"api_error_status":null,"terminal_reason":"completed","num_turns":1}
;
const result_0150 =
    \\{"type":"result","subtype":"success","is_error":false,"result":"ok","total_cost_usd":0.0150,"api_error_status":null,"terminal_reason":"completed","num_turns":1}
;

test "a turn's lines become a log, OSC and reports" {
    var f = Fixture.init();
    defer f.deinit();

    const m = try f.send("hi");
    try testing.expectEqualStrings("{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":\"hi\"}}\n", m.json);
    try testing.expectEqual(@as(usize, 1), m.out.log.len);
    try testing.expectEqualStrings("> hi", m.out.log[0]);
    try testing.expect(m.out.osc.? == .working);
    try testing.expect(m.out.report.? == .turn);
    try testing.expect(f.s.turn_running);

    // An init line shows nothing.
    try expectEmpty(try f.line("{\"type\":\"system\",\"subtype\":\"init\",\"session_id\":\"s\",\"model\":\"claude-haiku-5-5\"}"));

    const text = try f.line("{\"type\":\"assistant\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"hi there\"}]}}");
    try testing.expectEqual(@as(usize, 1), text.log.len);
    try testing.expectEqualStrings("hi there", text.log[0]);
    try testing.expect(text.osc == null and text.report == null);

    const xs: [300]u8 = @splat('x');
    const tool_line = try std.fmt.allocPrint(f.arena_state.allocator(), "{{\"type\":\"assistant\",\"message\":{{\"role\":\"assistant\",\"content\":[{{\"type\":\"tool_use\",\"id\":\"toolu_1\",\"name\":\"Read\",\"input\":{{\"file_path\":\"{s}\"}}}}]}}}}", .{&xs});
    const tool = try f.line(tool_line);
    try testing.expectEqual(@as(usize, 1), tool.log.len);
    const want_input = "{\"file_path\":\"" ++ xs[0 .. 100 - "{\"file_path\":\"".len];
    try testing.expectEqualStrings("  [Read] " ++ want_input, tool.log[0]);

    const res = try f.line(result_0123);
    try testing.expect(res.osc.? == .idle);
    const r = try expectResult(res);
    try testing.expectEqual(@as(?u64, 12_300), r.cost_musd);
    try testing.expect(!r.is_error);
    try testing.expect(!r.unprompted);
    try testing.expect(!r.background);
    try testing.expect(r.text == null);
    try testing.expectEqual(@as(?u64, 12_300), res.turn_cost_musd);
    try testing.expectEqual(@as(usize, 0), res.log.len);
    try testing.expect(!f.s.turn_running);

    _ = try f.send("next");
    const res2 = try f.line(result_0150);
    try testing.expectEqual(@as(?u64, 2_700), res2.turn_cost_musd);
    try testing.expectEqual(@as(?u64, 15_000), (try expectResult(res2)).cost_musd);

    const mail = try f.send("📬 1 new message");
    try testing.expectEqualStrings("{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":\"📬 1 new message\"}}\n", mail.json);
    try testing.expectEqualStrings("> 📬 1 new message", mail.out.log[0]);

    const bad = try f.send("a\xffb");
    try testing.expect(std.mem.indexOf(u8, bad.json, "\"a?b\"") != null);
}

test "refusals are reported once per turn" {
    var f = Fixture.init();
    defer f.deinit();
    _ = try f.send("hi");

    const retry = "{\"type\":\"system\",\"subtype\":\"api_retry\",\"attempt\":1,\"max_retries\":10,\"retry_delay_ms\":500,\"error_status\":401,\"error\":\"authentication_failed\",\"retry_attempt\":1}";
    const first = try f.line(retry);
    try testing.expectEqual(@as(usize, 1), first.log.len);
    try testing.expectEqualStrings("· the API is refusing the key (authentication_failed)", first.log[0]);
    try testing.expectEqualStrings("authentication_failed", first.report.?.retry);
    try expectEmpty(try f.line(retry));
    try expectEmpty(try f.line(retry));

    try expectEmpty(try f.line("{\"type\":\"system\",\"subtype\":\"api_retry\",\"attempt\":1,\"error\":\"overloaded_error\",\"retry_attempt\":1}"));

    const failed = try f.line("{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":true,\"api_error_status\":401,\"terminal_reason\":\"api_error\",\"result\":\"Invalid API key · Fix external API key\",\"total_cost_usd\":0}");
    const r = try expectResult(failed);
    try testing.expect(r.is_error);
    try testing.expectEqual(@as(?u16, 401), r.api_error_status);
    try testing.expectEqualStrings("api_error", r.terminal_reason.?);
    try testing.expectEqualStrings("Invalid API key · Fix external API key", r.text.?);
    try testing.expectEqual(@as(?u64, 0), r.cost_musd);
    try testing.expectEqual(@as(usize, 1), failed.log.len);
    try testing.expectEqualStrings("· the turn failed: Invalid API key · Fix external API key", failed.log[0]);
    try testing.expect(failed.osc.? == .idle);

    // A new turn may report a refusal again.
    _ = try f.send("again");
    try testing.expect((try f.line(retry)).report != null);
}

test "background work and odd lines" {
    var f = Fixture.init();
    defer f.deinit();
    _ = try f.send("BACKGROUND");

    try expectEmpty(try f.line("{\"type\":\"system\",\"subtype\":\"task_started\",\"task_id\":\"a1\",\"description\":\"read big.txt\",\"is_backgrounded\":true,\"task_type\":\"local_agent\"}"));
    const first = try expectResult(try f.line(result_0123));
    try testing.expect(first.background);
    try testing.expect(!first.unprompted);

    try expectEmpty(try f.line("{\"type\":\"system\",\"subtype\":\"task_notification\",\"task_id\":\"a1\",\"status\":\"completed\"}"));
    // One more notification never takes the count below 0.
    try expectEmpty(try f.line("{\"type\":\"system\",\"subtype\":\"task_notification\",\"task_id\":\"a1\",\"status\":\"completed\"}"));
    try testing.expectEqual(@as(u32, 0), f.s.background);
    const late = try f.line(result_0150);
    const second = try expectResult(late);
    try testing.expect(second.unprompted);
    try testing.expect(!second.background);
    try testing.expectEqual(@as(?u64, 2_700), late.turn_cost_musd);

    try expectEmpty(try f.line("not json"));
    try expectEmpty(try f.line("[1]"));
    try expectEmpty(try f.line(""));
    try expectEmpty(try f.line("{\"type\":\"assistant\"}"));

    _ = try f.send("NOISE");
    const no_cost = try f.line("{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":false,\"result\":\"x\"}");
    try testing.expectEqual(@as(?u64, null), (try expectResult(no_cost)).cost_musd);
    try testing.expectEqual(@as(?u64, null), no_cost.turn_cost_musd);
    try testing.expect(no_cost.osc.? == .idle);

    // A whole-number total parses as an integer.
    _ = try f.send("int");
    const int_cost = try f.line("{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":false,\"result\":\"x\",\"total_cost_usd\":1}");
    try testing.expectEqual(@as(?u64, 1_000_000), (try expectResult(int_cost)).cost_musd);

    // A smaller total is a new conversation: the turn cost is the total itself.
    _ = try f.send("new");
    const smaller = try f.line(result_0123);
    try testing.expectEqual(@as(?u64, 12_300), smaller.turn_cost_musd);

    _ = try f.send("bad bytes");
    const bad = try f.line("{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":true,\"result\":\"no \xff here\",\"total_cost_usd\":0.0123}");
    try testing.expectEqualStrings("no ? here", (try expectResult(bad)).text.?);
    try testing.expectEqualStrings("· the turn failed: no ? here", bad.log[0]);
}

test "a long error text is cut to 1024 bytes at a UTF-8 boundary" {
    var f = Fixture.init();
    defer f.deinit();
    const a = f.arena_state.allocator();
    _ = try f.send("hi");
    var text: std.ArrayList(u8) = .empty;
    try text.appendNTimes(a, 'a', 1023);
    try text.appendSlice(a, "é and more");
    const line = try std.fmt.allocPrint(a, "{{\"type\":\"result\",\"is_error\":true,\"result\":\"{s}\"}}", .{text.items});
    const out = try f.line(line);
    const r = try expectResult(out);
    try testing.expectEqual(@as(usize, 1023), r.text.?.len);
    // The log keeps the whole text.
    try testing.expect(std.mem.endsWith(u8, out.log[0], "é and more"));
}

test "validUtf8 turns each bad byte into ?" {
    const a = testing.allocator;
    const same = try stream.validUtf8(a, "plain · 📬");
    defer a.free(same);
    try testing.expectEqualStrings("plain · 📬", same);
    const fixed = try stream.validUtf8(a, "a\xffb\xc3");
    defer a.free(fixed);
    try testing.expectEqualStrings("a?b?", fixed);
}

// ---- real orders, from claude 2.1.332's stream-json -----------------------------
// Each fixture holds lines cut from a real run (its first line says which). "> " lines are what
// the runner sent, as userMessage; the rest are claude's stdout, fed to onLine.

const order_task14 = @embedFile("order_task14.jsonl");
const order_queued = @embedFile("order_queued.jsonl");
const order_case_c = @embedFile("order_case_c.jsonl");
const order_merged = @embedFile("order_merged.jsonl");

/// One result line of a replay: its text, and what the Stream made of it.
const Res = struct {
    text: []const u8,
    /// null: the line gave no report.
    report: ?stream.ResultReport,
    osc: ?osc7501.State,
    turn_cost_musd: ?u64,
    log_len: usize,
};

const Replay = struct {
    results: []const Res,
    /// Every OSC state the replay set, in order, joined by spaces.
    osc: []const u8,

    /// The result whose text starts with prefix.
    fn get(r: Replay, prefix: []const u8) !Res {
        for (r.results) |x| if (std.mem.startsWith(u8, x.text, prefix)) return x;
        return error.TestNoSuchResult;
    }
};

const ReplayOpts = struct {
    /// A message the runner never sends: it is left out, and so are its echo and every line after.
    drop: ?[]const u8 = null,
};

fn replay(f: *Fixture, fixture: []const u8, opts: ReplayOpts) !Replay {
    const a = f.arena_state.allocator();
    var results: std.ArrayList(Res) = .empty;
    var osc: std.ArrayList(u8) = .empty;
    var dropped = false;
    var it = std.mem.splitScalar(u8, fixture, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (std.mem.startsWith(u8, line, "> ")) {
            if (opts.drop) |d| if (std.mem.eql(u8, d, line[2..])) {
                dropped = true;
                continue;
            };
            try addOsc(a, &osc, (try f.send(line[2..])).out.osc);
            continue;
        }
        const v = try std.json.parseFromSliceLeaky(std.json.Value, a, line, .{});
        if (dropped and isEchoOf(v, opts.drop.?)) break;
        const out = try f.line(line);
        try addOsc(a, &osc, out.osc);
        const kind = v.object.get("type").?.string;
        if (!std.mem.eql(u8, kind, "result")) continue;
        try results.append(a, .{
            .text = if (v.object.get("result")) |t| t.string else "",
            .report = if (out.report) |r| r.result else null,
            .osc = out.osc,
            .turn_cost_musd = out.turn_cost_musd,
            .log_len = out.log.len,
        });
    }
    return .{ .results = results.items, .osc = osc.items };
}

fn addOsc(a: std.mem.Allocator, list: *std.ArrayList(u8), state: ?osc7501.State) !void {
    const s = state orelse return;
    if (list.items.len != 0) try list.append(a, ' ');
    try list.appendSlice(a, @tagName(s));
}

fn isEchoOf(v: std.json.Value, text: []const u8) bool {
    if (!std.mem.eql(u8, v.object.get("type").?.string, "user")) return false;
    const content = v.object.get("message").?.object.get("content").?;
    return content == .string and std.mem.eql(u8, content.string, text);
}

const Want = struct { unprompted: bool, background: bool };

/// r was reported as want says, with OSC idle exactly when no message is outstanding after it.
fn expectReported(r: Res, want: Want, idle: bool) !void {
    const rep = r.report orelse {
        std.debug.print("no report for the result \"{s}\"\n", .{r.text});
        return error.TestExpectedReport;
    };
    errdefer std.debug.print("the result \"{s}\": unprompted {}, background {}, osc {?}\n", .{ r.text, rep.unprompted, rep.background, r.osc });
    try testing.expectEqual(want.unprompted, rep.unprompted);
    try testing.expectEqual(want.background, rep.background);
    if (idle) try testing.expect(r.osc.? == .idle) else try testing.expect(r.osc == null);
}

/// The empty num_turns 0 result no message started: no report, no log, no OSC.
fn expectSilent(r: Res) !void {
    try testing.expect(r.report == null);
    try testing.expect(r.osc == null);
    try testing.expectEqual(@as(usize, 0), r.log_len);
}

test "Task 14's order: the hand-back's answer and the empty result don't end pong's turn" {
    // No echoes here (no --replay-user-messages): pong's own result is told by its having no origin.
    var f = Fixture.init();
    defer f.deinit();
    const r = try replay(&f, order_task14, .{});
    try testing.expectEqual(@as(usize, 5), r.results.len);
    try expectReported(try r.get("started"), .{ .unprompted = false, .background = true }, true);
    try expectReported(try r.get("ping"), .{ .unprompted = false, .background = true }, true);
    // pong was sent as the hand-back turn began: that turn's answer is the background's.
    try expectReported(try r.get("line 1000"), .{ .unprompted = true, .background = false }, false);
    try expectSilent(r.results[3]);
    try expectReported(try r.get("pong"), .{ .unprompted = false, .background = false }, true);
    try testing.expect(!f.s.turn_running);
    // The turn costs add up to the last total, the empty result's included.
    var sum: u64 = 0;
    for (r.results) |x| sum += x.turn_cost_musd orelse 0;
    try testing.expectEqual(@as(?u64, 14_432), (try r.get("pong")).report.?.cost_musd);
    try testing.expectEqual(@as(u64, 14_432), sum);
}

test "a message queued behind the empty result ends at its own result, and the hand-back turn reads working" {
    var f = Fixture.init();
    defer f.deinit();
    const r = try replay(&f, order_queued, .{});
    try testing.expectEqual(@as(usize, 5), r.results.len);
    try expectReported(try r.get("started"), .{ .unprompted = false, .background = true }, true);
    try expectReported(r.results[1], .{ .unprompted = false, .background = true }, true);
    // Nothing was outstanding when the hand-back turn ran: its echo says working, its result idle.
    try expectReported(try r.get("KIWI"), .{ .unprompted = true, .background = false }, true);
    // pong went just before the empty result, which no message started.
    try expectSilent(r.results[3]);
    try expectReported(try r.get("pong"), .{ .unprompted = false, .background = false }, true);
    try testing.expectEqualStrings("working idle working idle working idle working idle", r.osc);
}

test "case C: the hand-back turn runs between ping's result and pong's" {
    // The task's notification lands during ping's tool-free turn, so ping's result comes after it;
    // the hand-back turn still runs after that result, ahead of pong.
    var f = Fixture.init();
    defer f.deinit();
    const r = try replay(&f, order_case_c, .{});
    try testing.expectEqual(@as(usize, 5), r.results.len);
    try expectReported(try r.get("started"), .{ .unprompted = false, .background = true }, true);
    // The hand-back is still to come.
    try expectReported(try r.get("1 2 3"), .{ .unprompted = false, .background = true }, true);
    try expectReported(try r.get("MANGO"), .{ .unprompted = true, .background = false }, false);
    try expectSilent(r.results[3]);
    try expectReported(try r.get("pong"), .{ .unprompted = false, .background = false }, true);
    try testing.expectEqualStrings("working idle working idle working idle", r.osc);
}

test "case C with nothing sent after ping: no idle result says background false before the hand-back's" {
    var f = Fixture.init();
    defer f.deinit();
    const r = try replay(&f, order_case_c, .{ .drop = "Reply with the single word pong." });
    try testing.expectEqual(@as(usize, 4), r.results.len);
    for (r.results) |x| {
        if (std.mem.startsWith(u8, x.text, "MANGO")) break;
        if (x.report) |rep| try testing.expect(rep.background);
    }
    try expectReported(try r.get("1 2 3"), .{ .unprompted = false, .background = true }, true);
    try expectReported(try r.get("MANGO"), .{ .unprompted = true, .background = false }, true);
    try expectSilent(r.results[3]);
    // The hand-back turn reads working from its echo to its result.
    try testing.expectEqualStrings("working idle working idle working idle", r.osc);
}

test "a message merged into the hand-back turn ends with that turn's result" {
    // One result, with the hand-back's origin, ends both: pong's echo inside the turn says so.
    var f = Fixture.init();
    defer f.deinit();
    const r = try replay(&f, order_merged, .{});
    try testing.expectEqual(@as(usize, 2), r.results.len);
    try expectReported(try r.get("started"), .{ .unprompted = false, .background = true }, true);
    try expectReported(try r.get("pong"), .{ .unprompted = false, .background = false }, true);
    try testing.expect(!f.s.turn_running);
    try testing.expectEqualStrings("working idle working idle", r.osc);
}

test "only the main agent's subagents count: its Bash and a subagent's own tasks don't" {
    // Real task lines (probe a): a foreground sleep in the main agent, and a subagent's own Bash.
    // A Bash run in the background (a dev server, a watcher) may never end, so no Bash holds a
    // switch: the switch closes the tab, which ends it, as a pause would.
    var f = Fixture.init();
    defer f.deinit();
    _ = try f.send("one");
    try expectEmpty(try f.line("{\"type\":\"system\",\"subtype\":\"task_started\",\"task_id\":\"bbmr2dwbn\",\"tool_use_id\":\"toolu_01Rd6ZySHa2Dq1KXzu4fK5jw\",\"description\":\"Sleep for 6 seconds in the foreground\",\"is_backgrounded\":false,\"task_type\":\"local_bash\"}"));
    try expectEmpty(try f.line("{\"type\":\"system\",\"subtype\":\"task_started\",\"task_id\":\"bmkyxi06p\",\"owned_by_subagent\":true,\"tool_use_id\":\"toolu_01LTZ5TaUk3SvqR1Y8rBTGxe\",\"description\":\"Sleep for 4 seconds\",\"is_backgrounded\":false,\"parent_task_id\":\"a9d1e901e12473776\",\"task_type\":\"local_bash\"}"));
    try expectEmpty(try f.line(dev_server_started));
    // A task of no known type isn't a subagent either.
    try expectEmpty(try f.line("{\"type\":\"system\",\"subtype\":\"task_started\",\"task_id\":\"x1\",\"description\":\"something new\",\"is_backgrounded\":true}"));
    try testing.expectEqual(@as(u32, 0), f.s.background);
    try expectEmpty(try f.line("{\"type\":\"system\",\"subtype\":\"task_notification\",\"task_id\":\"bbmr2dwbn\",\"tool_use_id\":\"toolu_01Rd6ZySHa2Dq1KXzu4fK5jw\",\"status\":\"completed\",\"summary\":\"Sleep for 6 seconds in the foreground\"}"));
    try expectEmpty(try f.line("{\"type\":\"system\",\"subtype\":\"task_notification\",\"task_id\":\"bmkyxi06p\",\"owned_by_subagent\":true,\"tool_use_id\":\"toolu_01LTZ5TaUk3SvqR1Y8rBTGxe\",\"status\":\"completed\",\"summary\":\"Sleep for 4 seconds\"}"));
    const r = try expectResult(try f.line(result_0123));
    try testing.expect(!r.background);
    try testing.expect(!r.unprompted);

    // A foreground subagent counts while it runs, in case it outlives its turn, and its end
    // awaits no delivery.
    _ = try f.send("two");
    try expectEmpty(try f.line(fg_agent_started));
    try testing.expectEqual(@as(u32, 1), f.s.background);
    try expectEmpty(try f.line(fg_agent_ended));
    try testing.expectEqual(@as(u32, 0), f.s.background);
    try testing.expect(!f.s.delivering);
    try testing.expect(!(try expectResult(try f.line(result_0150))).background);
}

const fg_agent_started = "{\"type\":\"system\",\"subtype\":\"task_started\",\"task_id\":\"afg\",\"description\":\"check the build\",\"is_backgrounded\":false,\"task_type\":\"local_agent\"}";
const fg_agent_ended = "{\"type\":\"system\",\"subtype\":\"task_notification\",\"task_id\":\"afg\",\"status\":\"completed\"}";
const bg_agent_started = "{\"type\":\"system\",\"subtype\":\"task_started\",\"task_id\":\"abg\",\"description\":\"read big.txt\",\"is_backgrounded\":true,\"task_type\":\"local_agent\"}";
const bg_agent_ended = "{\"type\":\"system\",\"subtype\":\"task_notification\",\"task_id\":\"abg\",\"status\":\"completed\"}";
/// A dev server run in the background (no real run had one; shaped like the foreground sleep).
const dev_server_started = "{\"type\":\"system\",\"subtype\":\"task_started\",\"task_id\":\"bdev\",\"tool_use_id\":\"toolu_dev\",\"description\":\"Run the dev server\",\"is_backgrounded\":true,\"task_type\":\"local_bash\"}";
const notification_echo = "{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":\"<task-notification>done</task-notification>\"},\"parent_tool_use_id\":null,\"isReplay\":true,\"origin\":{\"kind\":\"task-notification\",\"producer\":\"session-task\"}}";
const empty_0150 = "{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":false,\"num_turns\":0,\"result\":\"\",\"total_cost_usd\":0.0150,\"origin\":{\"kind\":\"task-notification\",\"producer\":\"session-task\"}}";

/// The stream's own report that background work ended: a result no message started, with no
/// cost, and no log or turn cost.
fn expectBackgroundEnded(out: stream.Out) !void {
    const r = try expectResult(out);
    try testing.expect(out.work_ended);
    try testing.expect(r.unprompted);
    try testing.expect(!r.background);
    try testing.expect(!r.is_error);
    try testing.expectEqual(@as(?u64, null), r.cost_musd);
    try testing.expectEqual(@as(?u16, null), r.api_error_status);
    try testing.expect(r.terminal_reason == null and r.text == null);
    try testing.expectEqual(@as(usize, 0), out.log.len);
    try testing.expectEqual(@as(?u64, null), out.turn_cost_musd);
}

test "background work that ends with no result to say so is reported by itself" {
    // Serve keeps the background of the last result report. A foreground subagent that outlives
    // its turn ends at its notification, and a task's only delivery can run as an empty turn:
    // neither is a result the runner reports.
    var f = Fixture.init();
    defer f.deinit();
    _ = try f.send("one");
    try expectEmpty(try f.line(fg_agent_started));
    try testing.expect((try expectResult(try f.line(result_0123))).background);
    const fg = try f.line(fg_agent_ended);
    try expectBackgroundEnded(fg);
    try testing.expect(fg.osc == null);
    // Said once: a line that changes nothing reports nothing.
    try expectEmpty(try f.line(fg_agent_ended));

    // The notification leaves the delivery to come; the empty turn takes it.
    _ = try f.send("two");
    try expectEmpty(try f.line(bg_agent_started));
    try testing.expect((try expectResult(try f.line(result_0150))).background);
    try expectEmpty(try f.line(bg_agent_ended));
    const echo = try f.line(notification_echo);
    try testing.expect(echo.osc.? == .working and echo.report == null);
    const empty = try f.line(empty_0150);
    try expectBackgroundEnded(empty);
    try testing.expect(empty.osc.? == .idle);

    // With a message outstanding, the tab stays working and the message's turn still runs.
    _ = try f.send("three");
    try expectEmpty(try f.line(bg_agent_started));
    try testing.expect((try expectResult(try f.line(result_0150))).background);
    _ = try f.send("four");
    try expectEmpty(try f.line(bg_agent_ended));
    const early = try f.line(empty_0150);
    try expectBackgroundEnded(early);
    try testing.expect(early.osc == null);
    try testing.expect(f.s.turn_running);
    try expectEmpty(try f.line("{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":\"four\"},\"parent_tool_use_id\":null,\"isReplay\":true}"));
    const own = try f.line(result_0150);
    const r = try expectResult(own);
    try testing.expect(!r.unprompted and !r.background);
    try testing.expect(!own.work_ended);
    try testing.expect(own.osc.? == .idle);
}

test "an error result is never silent, whatever its num_turns" {
    var f = Fixture.init();
    defer f.deinit();
    const out = try f.line("{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":true,\"num_turns\":0,\"result\":\"\",\"total_cost_usd\":0,\"origin\":{\"kind\":\"task-notification\"}}");
    const r = try expectResult(out);
    try testing.expect(r.is_error);
    try testing.expect(r.unprompted);
    try testing.expect(out.osc.? == .idle);
}

test "a delivery's echo, then an empty result, leaves the tab idle" {
    // Nothing is outstanding: the echo says working, so the silent result must say idle.
    var f = Fixture.init();
    defer f.deinit();
    _ = try f.send("hi");
    _ = try f.line(result_0123);
    const echo = try f.line("{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":\"<task-notification>done</task-notification>\"},\"parent_tool_use_id\":null,\"isReplay\":true,\"origin\":{\"kind\":\"task-notification\",\"producer\":\"session-task\"}}");
    try testing.expect(echo.osc.? == .working);
    try testing.expect(echo.report == null);
    const empty = try f.line("{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":false,\"num_turns\":0,\"result\":\"\",\"total_cost_usd\":0.0123,\"origin\":{\"kind\":\"task-notification\",\"producer\":\"session-task\"}}");
    try testing.expect(empty.osc.? == .idle);
    try testing.expect(empty.report == null);
    try testing.expectEqual(@as(usize, 0), empty.log.len);
}
