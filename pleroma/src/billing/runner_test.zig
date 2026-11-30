//! pleroma headless: the pure parts (the argv, typed lines, UTF-16), then the built exe run as
//! "pleroma headless -- <pleroma_exe> spike-headless-claude -- hello", with piped stdin, stdout in
//! a file and a tmp PLEROMA_DATA. Serve is either absent (offline) or a stub on net/http.zig.
//! The fake claude answers one message at a time, so a test that needs a background result
//! before the next message writes that message only once the stub has seen the result (see test 4).
//! BACKGROUND NEXT and BACKGROUND MERGE instead read the next message before their hand-back turn,
//! so that message is outstanding there whatever the runner's timing.

const std = @import("std");
const build_options = @import("build_options");
const rt = @import("../rt.zig");
const http = @import("../net/http.zig");
const testkit = @import("../server/testkit.zig");
const runner = @import("runner.zig");

const testing = std.testing;
const gpa = testing.allocator;

// ---- the pure parts ------------------------------------------------------------

test "split drops the final -- and prompt, and refuses anything else" {
    const got = try runner.split(&.{ "--", "claude", "--model", "x", "--", "do it" });
    try testing.expectEqual(@as(usize, 3), got.claude.len);
    try testing.expectEqualStrings("claude", got.claude[0]);
    try testing.expectEqualStrings("x", got.claude[2]);
    try testing.expectEqualStrings("do it", got.prompt);

    try testing.expectError(error.Usage, runner.split(&.{}));
    try testing.expectError(error.Usage, runner.split(&.{ "claude", "--", "p" }));
    try testing.expectError(error.Usage, runner.split(&.{ "--", "--", "p" }));
    try testing.expectError(error.Usage, runner.split(&.{ "--", "claude" }));
    try testing.expectError(error.Usage, runner.split(&.{ "--", "claude", "p" }));

    try testing.expectEqual(@as(usize, 7), runner.stream_flags.len);
    try testing.expectEqualStrings("-p", runner.stream_flags[0]);
    try testing.expectEqualStrings("--verbose", runner.stream_flags[5]);
    // claude's echo of each message says which result ends its turn (billing/stream.zig).
    try testing.expectEqualStrings("--replay-user-messages", runner.stream_flags[runner.stream_flags.len - 1]);
}

test "typed lines split at CR, LF or CRLF, are trimmed, and empty ones dropped" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var lb: runner.LineBuffer = .{};
    defer lb.deinit(gpa);

    const one = try lb.push(gpa, a, "one\r\ntw");
    try testing.expectEqual(@as(usize, 1), one.len);
    try testing.expectEqualStrings("one", one[0]);

    const more = try lb.push(gpa, a, "o\rthree\n\n  \n four \r");
    try testing.expectEqual(@as(usize, 3), more.len);
    try testing.expectEqualStrings("two", more[0]);
    try testing.expectEqualStrings("three", more[1]);
    try testing.expectEqualStrings("four", more[2]);

    try testing.expectEqual(@as(usize, 0), (try lb.push(gpa, a, " tail")).len);
    try testing.expectEqualStrings("tail", (try lb.finish(a)).?);
    try testing.expect((try lb.finish(a)) == null);
}

test "console UTF-16 becomes UTF-8, and a lone surrogate becomes ?" {
    var u: runner.Utf16 = .{};
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    // 📬 is D83D DCEC; the pair is split across two reads.
    try u.convert(gpa, &out, &.{ 'a', 0x00B7, 0xD83D });
    try u.convert(gpa, &out, &.{0xDCEC});
    try testing.expectEqualStrings("a·📬", out.items);

    out.clearRetainingCapacity();
    try u.convert(gpa, &out, &.{ 0xDCEC, 'x', 0xD83D, 'b' });
    try testing.expectEqualStrings("?x?b", out.items);
}

test "report bodies carry the cost serve tallies" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const money = @import("money.zig");

    try testing.expectEqualStrings("{\"event\":\"turn\"}", try runner.reportBody(a, .turn));
    try testing.expectEqualStrings("{\"event\":\"retry\",\"error\":\"authentication_failed\"}", try runner.reportBody(a, .{ .retry = "authentication_failed" }));

    const body = try runner.reportBody(a, .{ .result = .{ .cost_musd = 12_300, .is_error = true, .api_error_status = 401, .terminal_reason = "api_error", .text = "Invalid API key", .background = false, .unprompted = true } });
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, body, .{});
    const o = v.object;
    try testing.expectEqualStrings("result", o.get("event").?.string);
    const cost: f64 = switch (o.get("cost_usd").?) {
        .float => |f| f,
        .integer => |i| @floatFromInt(i),
        else => return error.TestExpectedNumber,
    };
    try testing.expectEqual(@as(?u64, 12_300), money.musdFromUsd(cost));
    try testing.expect(o.get("is_error").?.bool);
    try testing.expectEqual(@as(i64, 401), o.get("api_error_status").?.integer);
    try testing.expectEqualStrings("api_error", o.get("terminal_reason").?.string);
    try testing.expectEqualStrings("Invalid API key", o.get("text").?.string);
    try testing.expect(!o.get("background").?.bool);
    try testing.expect(o.get("unprompted").?.bool);

    const none = try runner.reportBody(a, .{ .result = .{ .cost_musd = null, .is_error = false, .api_error_status = null, .terminal_reason = null, .text = null, .background = true, .unprompted = false } });
    try testing.expect(std.mem.indexOf(u8, none, "\"cost_usd\":null") != null);
    try testing.expect(std.mem.indexOf(u8, none, "\"text\":null") != null);
}

// ---- the built exe -------------------------------------------------------------

const io = testing.io;

const agent_id = "sabaoth/paid";
const agent_token = "tok-paid";

const Proc = struct {
    child: std.process.Child,

    fn write(p: *Proc, bytes: []const u8) !void {
        try p.child.stdin.?.writeStreamingAll(io, bytes);
    }

    fn closeStdin(p: *Proc) void {
        if (p.child.stdin) |f| {
            f.close(io);
            p.child.stdin = null;
        }
    }

    /// Closes stdin and waits up to ms for the exit code; kills the runner on a timeout.
    fn finish(p: *Proc, ms: u32) !u8 {
        p.closeStdin();
        return testkit.waitExitWithin(&p.child, ms) catch |err| {
            if (err == error.Timeout) p.child.kill(io);
            return err;
        };
    }
};

/// Starts the runner on d with stdout in <name> and stderr in <name>.err. The environment is
/// the test's own with Pleroma's agent identity replaced by sabaoth/paid's, and PLEROMA_DATA
/// at d's data folder, so no report can reach the user's serve.
fn start(d: *testkit.ExeDir, name: []const u8) !Proc {
    var env = try rt.env().clone(gpa);
    defer env.deinit();
    for ([_][]const u8{ "PLEROMA_AGENT", "PLEROMA_TOKEN", "PLEROMA_ROLE" }) |k| _ = env.swapRemove(k);
    try env.put("PLEROMA_DATA", d.data);
    try env.put("PLEROMA_NO_REX", "1");
    try env.put("PLEROMA_REX", d.no_rex);
    try env.put("PLEROMA_AGENT", agent_id);
    try env.put("PLEROMA_TOKEN", agent_token);

    var err_buf: [64]u8 = undefined;
    const err_name = try std.fmt.bufPrint(&err_buf, "{s}.err", .{name});
    const out_file = try d.tmp.dir.createFile(io, name, .{});
    defer out_file.close(io);
    const err_file = try d.tmp.dir.createFile(io, err_name, .{});
    defer err_file.close(io);
    const exe = build_options.pleroma_exe;
    const child = try std.process.spawn(io, .{
        .argv = &.{ exe, "headless", "--", exe, "spike-headless-claude", "--", "hello" },
        .environ_map = &env,
        .stdin = .pipe,
        .stdout = .{ .file = out_file },
        .stderr = .{ .file = err_file },
    });
    return .{ .child = child };
}

/// Each needle appears in hay, each after the one before.
fn expectInOrder(hay: []const u8, needles: []const []const u8) !void {
    var at: usize = 0;
    for (needles) |n| {
        const i = std.mem.indexOfPos(u8, hay, at, n) orelse {
            std.debug.print("missing, after byte {d}: \"{s}\"\n--- the log ---\n{s}\n---\n", .{ at, n, hay });
            return error.TestExpectedInOrder;
        };
        at = i + n.len;
    }
}

/// The OSC 7501 states in out, in order, joined by spaces.
fn oscStates(arena: std.mem.Allocator, out: []const u8) ![]const u8 {
    const lead = "\x1b]7501;state=";
    var list: std.ArrayList(u8) = .empty;
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, out, at, lead)) |i| {
        const s = i + lead.len;
        const e = std.mem.indexOfAnyPos(u8, out, s, ":\x1b") orelse out.len;
        if (list.items.len != 0) try list.append(arena, ' ');
        try list.appendSlice(arena, out[s..e]);
        at = e;
    }
    return list.items;
}

test "the runner logs each turn and reports OSC, with serve offline" {
    var d = try testkit.ExeDir.init();
    defer d.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var p = try start(&d, "run.out");
    defer p.child.kill(io);
    try p.write("second 📬\n");
    const code = try p.finish(20_000);
    const out = try d.read(a, "run.out");
    try testing.expectEqual(@as(u8, 0), code);
    try expectInOrder(out, &.{
        "> hello",
        "echo: hello",
        "· turn ended · $0.0010 · tally offline\n",
        "> second 📬",
        "echo: second 📬",
        "· turn ended · $0.0010 · tally offline\n",
        "· claude exited (0)",
    });
    try testing.expectEqualStrings("working idle working idle", try oscStates(a, out));
}

test "a line typed during a turn waits for its result" {
    var d = try testkit.ExeDir.init();
    defer d.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var p = try start(&d, "run.out");
    defer p.child.kill(io);
    try p.write("SLOW\nnext\n");
    const code = try p.finish(20_000);
    const out = try d.read(a, "run.out");
    try testing.expectEqual(@as(u8, 0), code);
    try expectInOrder(out, &.{ "> SLOW", "echo: SLOW", "· turn ended", "> next", "echo: next", "· turn ended" });
    try testing.expectEqualStrings("working idle working idle working idle", try oscStates(a, out));
}

test "odd lines, a long tool input and claude's exit code" {
    var d = try testkit.ExeDir.init();
    defer d.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var p = try start(&d, "run.out");
    defer p.child.kill(io);
    try p.write("TOOL\nNOISE\nEXIT 3\n");
    const code = try p.finish(20_000);
    const out = try d.read(a, "run.out");
    try testing.expectEqual(@as(u8, 3), code);
    const lead = "{\"file_path\":\"";
    const xs: [100 - lead.len]u8 = @splat('x');
    try expectInOrder(out, &.{
        "> TOOL",
        "  [Read] " ++ lead ++ xs ++ "\n",
        "echo: TOOL",
        "> NOISE",
        "· turn ended · tally offline\n",
        "> EXIT 3",
        "· claude exited (3)",
    });
    try testing.expect(std.mem.indexOf(u8, out, "not json") == null);
}

/// serve's /v1/billing/report, recording each body. It answers switching to the
/// switch_on_turn'th turn report.
const Stub = struct {
    server: http.Server,
    task: ?std.Io.Future(@typeInfo(@TypeOf(http.Server.serve)).@"fn".return_type.?) = null,
    mutex: std.Io.Mutex = .init,
    bodies: std.ArrayList([]u8) = .empty,
    bad_identity: usize = 0,
    turns: usize = 0,
    switch_on_turn: ?usize = null,
    why: []const u8 = "",

    fn start(self: *Stub, d: *testkit.ExeDir) !void {
        self.* = .{ .server = http.Server.init(gpa, .{}), .switch_on_turn = self.switch_on_turn, .why = self.why };
        try self.server.route(.POST, "/v1/billing/report", handle, self);
        const port = try self.server.listen();
        self.task = try rt.io().concurrent(http.Server.serve, .{&self.server});
        var buf: [256]u8 = undefined;
        const text = try std.fmt.bufPrint(&buf, "{{\"port\":{d},\"pid\":4242,\"admin_token\":\"admin\",\"version\":\"0.0.0\",\"started_ms\":1}}", .{port});
        try d.tmp.dir.writeFile(io, .{ .sub_path = "data/server.json", .data = text });
    }

    fn stop(self: *Stub) void {
        if (self.task) |*t| {
            self.server.stop();
            t.await(rt.io()) catch {};
        }
        self.server.deinit();
        for (self.bodies.items) |b| gpa.free(b);
        self.bodies.deinit(gpa);
    }

    fn count(self: *Stub) usize {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.bodies.items.len;
    }

    /// Waits up to 10 s for n bodies.
    fn waitFor(self: *Stub, n: usize) !void {
        var waited: u32 = 0;
        while (waited < 10_000) : (waited += 20) {
            if (self.count() >= n) return;
            try io.sleep(.fromMilliseconds(20), .awake);
        }
        return error.Timeout;
    }

    fn handle(ctx: ?*anyopaque, arena: std.mem.Allocator, req: *const http.Request, res: *http.Response) anyerror!void {
        const self: *Stub = @ptrCast(@alignCast(ctx.?));
        var switching = false;
        {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            try self.bodies.append(gpa, try gpa.dupe(u8, req.body));
            const who = req.header("X-Pleroma-Agent") orelse "";
            const auth = req.header("Authorization") orelse "";
            if (!std.mem.eql(u8, who, agent_id) or !std.mem.eql(u8, auth, "Bearer " ++ agent_token)) self.bad_identity += 1;
            if (std.mem.eql(u8, req.body, "{\"event\":\"turn\"}")) {
                self.turns += 1;
                if (self.switch_on_turn) |n| switching = n == self.turns;
            }
        }
        if (switching) {
            const body = try std.json.Stringify.valueAlloc(arena, .{ .ok = true, .line = "Nov $100.40 of $100 · budget used up", .switching = true, .why = self.why }, .{});
            return res.json(200, body);
        }
        return res.json(200, "{\"ok\":true,\"line\":\"Nov $0.00 of $100\",\"switching\":false,\"why\":null}");
    }
};

/// Whether body is a result report matching want's fields.
const ResultWant = struct { background: ?bool = null, unprompted: ?bool = null, is_error: ?bool = null };

fn isResult(arena: std.mem.Allocator, body: []const u8, want: ResultWant) bool {
    const v = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{}) catch return false;
    if (v != .object) return false;
    const o = v.object;
    const ev = o.get("event") orelse return false;
    if (ev != .string or !std.mem.eql(u8, ev.string, "result")) return false;
    inline for (.{ "background", "unprompted", "is_error" }) |field| {
        if (@field(want, field)) |w| {
            const got = o.get(field) orelse return false;
            if (got != .bool or got.bool != w) return false;
        }
    }
    return true;
}

test "reports reach serve, and a switching reply holds the next message" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    // The bodies, and the tally line.
    {
        var d = try testkit.ExeDir.init();
        defer d.deinit();
        var stub: Stub = undefined;
        stub.switch_on_turn = null;
        stub.why = "";
        try stub.start(&d);
        defer stub.stop();

        var p = try start(&d, "run.out");
        defer p.child.kill(io);
        try p.write("BACKGROUND\n");
        // hello's turn and result, then BACKGROUND's turn, its result and the unprompted one.
        // REFUSE goes only after those, as the fake claude answers one message at a time.
        try stub.waitFor(5);
        try p.write("REFUSE\n");
        const code = try p.finish(20_000);
        try testing.expectEqual(@as(u8, 0), code);
        const out = try d.read(a, "run.out");

        stub.mutex.lockUncancelable(io);
        defer stub.mutex.unlock(io);
        try testing.expectEqual(@as(usize, 0), stub.bad_identity);
        const bodies = stub.bodies.items;
        const Want = union(enum) { exact: []const u8, result: ResultWant };
        const wants = [_]Want{
            .{ .exact = "{\"event\":\"turn\"}" },
            .{ .result = .{ .background = true, .unprompted = false } },
            .{ .result = .{ .background = false, .unprompted = true } },
            .{ .exact = "{\"event\":\"turn\"}" },
            .{ .exact = "{\"event\":\"retry\",\"error\":\"authentication_failed\"}" },
            .{ .result = .{ .is_error = true } },
        };
        var at: usize = 0;
        for (wants) |w| {
            while (at < bodies.len) : (at += 1) {
                const hit = switch (w) {
                    .exact => |e| std.mem.eql(u8, bodies[at], e),
                    .result => |r| isResult(a, bodies[at], r),
                };
                if (hit) break;
            }
            if (at == bodies.len) {
                for (bodies) |b| std.debug.print("body: {s}\n", .{b});
                return error.TestExpectedBody;
            }
            at += 1;
        }
        const failed = bodies[at - 1];
        try testing.expect(std.mem.indexOf(u8, failed, "\"api_error_status\":401") != null);
        try testing.expect(std.mem.indexOf(u8, failed, "\"terminal_reason\":\"api_error\"") != null);
        try testing.expect(std.mem.indexOf(u8, failed, "\"text\":\"Invalid API key · Fix external API key\"") != null);

        // Each turn-ended line ends with the stub's line.
        var ended: usize = 0;
        var it = std.mem.splitScalar(u8, out, '\n');
        while (it.next()) |raw| {
            const line = std.mem.trimEnd(u8, raw, "\r");
            if (std.mem.indexOf(u8, line, "turn ended") == null) continue;
            ended += 1;
            try testing.expect(std.mem.endsWith(u8, line, " · Nov $0.00 of $100"));
        }
        try testing.expectEqual(@as(usize, 4), ended);
        // The hand-back's turn is billed; the empty result after it shows nothing.
        try expectInOrder(out, &.{ "· background turn ended · $0.0010 · Nov $0.00 of $100", "· the API is refusing the key (authentication_failed)", "· the turn failed: Invalid API key · Fix external API key" });
    }

    // The hold.
    {
        var d = try testkit.ExeDir.init();
        defer d.deinit();
        var stub: Stub = undefined;
        stub.switch_on_turn = 2;
        stub.why = "the API budget for November is used up ($100.40 of $100)";
        try stub.start(&d);
        defer stub.stop();

        var p = try start(&d, "run.out");
        defer p.child.kill(io);
        try p.write("second\nthird\n");
        const code = try p.finish(20_000);
        try testing.expectEqual(@as(u8, 0), code);
        const out = try d.read(a, "run.out");
        try expectInOrder(out, &.{
            "echo: hello",
            "· moving to the subscription: the API budget for November is used up ($100.40 of $100)\n",
            "· not sent: Pleroma is moving this Familiar to the subscription\n",
            "· not sent: Pleroma is moving this Familiar to the subscription\n",
            "· claude exited (0)",
        });
        try testing.expect(std.mem.indexOf(u8, out, "echo: second") == null);
        try testing.expect(std.mem.indexOf(u8, out, "echo: third") == null);
        stub.mutex.lockUncancelable(io);
        defer stub.mutex.unlock(io);
        try testing.expectEqual(@as(usize, 2), stub.turns);
    }
}

/// The stub's bodies matched in order against wants; fails with every body printed.
fn expectBodies(a: std.mem.Allocator, bodies: []const []u8, wants: []const BodyWant) !void {
    var at: usize = 0;
    for (wants) |w| {
        while (at < bodies.len) : (at += 1) {
            const hit = switch (w) {
                .exact => |e| std.mem.eql(u8, bodies[at], e),
                .result => |r| isResult(a, bodies[at], r),
            };
            if (hit) break;
        }
        if (at == bodies.len) {
            for (bodies) |b| std.debug.print("body: {s}\n", .{b});
            return error.TestExpectedBody;
        }
        at += 1;
    }
}

const BodyWant = union(enum) { exact: []const u8, result: ResultWant };

test "case C: a task that ends during ping's turn holds background until its hand-back, and pong's turn waits" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var d = try testkit.ExeDir.init();
    defer d.deinit();
    var stub: Stub = undefined;
    stub.switch_on_turn = null;
    stub.why = "";
    try stub.start(&d);
    defer stub.stop();

    var p = try start(&d, "run.out");
    defer p.child.kill(io);
    try p.write("BACKGROUND NEXT\nping\npong\n");
    const code = try p.finish(20_000);
    try testing.expectEqual(@as(u8, 0), code);
    const out = try d.read(a, "run.out");

    stub.mutex.lockUncancelable(io);
    defer stub.mutex.unlock(io);
    const turn: BodyWant = .{ .exact = "{\"event\":\"turn\"}" };
    try expectBodies(a, stub.bodies.items, &.{
        turn, .{ .result = .{ .unprompted = false } }, // hello
        turn, .{ .result = .{ .background = true, .unprompted = false } }, // BACKGROUND NEXT
        turn, .{ .result = .{ .background = true, .unprompted = false } }, // ping: the hand-back is to come
        turn, .{ .result = .{ .background = false, .unprompted = true } }, // pong is sent; the hand-back's turn runs first
        .{ .result = .{ .background = false, .unprompted = false } }, // pong's own
    });
    try testing.expectEqual(@as(usize, 9), stub.bodies.items.len);
    try expectInOrder(out, &.{ "> ping", "echo: ping", "· turn ended", "> pong", "· background turn ended", "echo: pong", "· turn ended" });
    // No idle at the hand-back's result: pong was outstanding.
    try testing.expectEqualStrings("working idle working idle working idle working idle", try oscStates(a, out));
}

test "a message merged into the hand-back turn ends with that turn's result" {
    // claude takes pong into the running hand-back turn at its tool boundary: one result, with
    // the hand-back's origin, ends both. Only pong's echo tells the runner so; without it the
    // runner would wait for a result that never comes.
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var d = try testkit.ExeDir.init();
    defer d.deinit();

    var p = try start(&d, "run.out");
    defer p.child.kill(io);
    try p.write("BACKGROUND MERGE\npong\n");
    const code = try p.finish(20_000);
    try testing.expectEqual(@as(u8, 0), code);
    const out = try d.read(a, "run.out");
    try expectInOrder(out, &.{ "> BACKGROUND MERGE", "· turn ended", "> pong", "  [Bash]", "echo: pong", "· turn ended · $0.0010 · tally offline\n", "· claude exited (0)" });
    try testing.expect(std.mem.indexOf(u8, out, "background turn ended") == null);
    try testing.expectEqualStrings("working idle working idle working idle", try oscStates(a, out));
}

test "background work that ends with no turn is reported by itself, and shows so" {
    // A foreground subagent outlives its turn: its notification comes with no result, so the
    // runner tells serve that background work ended, with no cost, as a result no message started.
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var d = try testkit.ExeDir.init();
    defer d.deinit();
    var stub: Stub = undefined;
    stub.switch_on_turn = null;
    stub.why = "";
    try stub.start(&d);
    defer stub.stop();

    var p = try start(&d, "run.out");
    defer p.child.kill(io);
    try p.write("FOREGROUND LATE\n");
    const code = try p.finish(20_000);
    try testing.expectEqual(@as(u8, 0), code);
    const out = try d.read(a, "run.out");

    stub.mutex.lockUncancelable(io);
    defer stub.mutex.unlock(io);
    const turn: BodyWant = .{ .exact = "{\"event\":\"turn\"}" };
    try expectBodies(a, stub.bodies.items, &.{
        turn, .{ .result = .{ .unprompted = false } }, // hello
        turn, .{ .result = .{ .background = true, .unprompted = false } }, // FOREGROUND LATE
        .{ .result = .{ .background = false, .unprompted = true, .is_error = false } }, // its subagent's end
    });
    try testing.expectEqual(@as(usize, 5), stub.bodies.items.len);
    try testing.expect(std.mem.indexOf(u8, stub.bodies.items[4], "\"cost_usd\":null") != null);
    try expectInOrder(out, &.{ "> FOREGROUND LATE", "echo: FOREGROUND LATE", "· turn ended · $0.0010 · Nov $0.00 of $100\n", "· background work ended · Nov $0.00 of $100\n", "· claude exited (0)" });
    try testing.expect(std.mem.indexOf(u8, out, "background turn ended") == null);
}
