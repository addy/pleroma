//! The shared operations against an in-process Hub and API.

const std = @import("std");
const testkit = @import("../server/testkit.zig");
const model = @import("../core/model.zig");
const client_mod = @import("client.zig");
const ops = @import("ops.zig");
const http = @import("../net/http.zig");
const rt = @import("../rt.zig");
const core = @import("../core/core.zig");
const routing = @import("../core/routing.zig");
const gh = @import("../approvals/gh.zig");

const testing = std.testing;
const gpa = testing.allocator;

fn clientFor(ts: *testkit.TestServer, arena: std.mem.Allocator, id: []const u8) !client_mod.Client {
    ts.hub.drain();
    const tok = ts.sink.token(id);
    return .{ .port = ts.port, .identity = .{ .agent = .{ .id = id, .token = try arena.dupe(u8, &tok) } } };
}

fn expectOk(want: []const u8, got: ops.Outcome) !void {
    switch (got) {
        .ok => |text| try testing.expectEqualStrings(want, text),
        .refused => |m| {
            std.debug.print("refused: {s}\n", .{m});
            return error.TestUnexpectedResult;
        },
        .unreachable_server => return error.TestUnexpectedResult,
    }
}

fn expectOkPrefix(want: []const u8, got: ops.Outcome) ![]const u8 {
    switch (got) {
        .ok => |text| {
            try testing.expect(std.mem.startsWith(u8, text, want));
            return text;
        },
        else => return error.TestUnexpectedResult,
    }
}

test "ops phrase their results" {
    var ts: testkit.TestServer = undefined;
    try ts.start();
    defer ts.stop();
    try ts.world();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const fam = try clientFor(&ts, a, "sabaoth/fix-auth");
    const arc = try clientFor(&ts, a, "sabaoth");

    try expectOk("You are fix-auth, a Familiar of Sabaoth (claude). State: working.", try ops.whoami(&fam, a));
    try expectOk("You are Sabaoth, an Archon. Goal: ship the login redesign. State: working.", try ops.whoami(&arc, a));

    // send names the recipient and the mail number; inbox shows the same number.
    const sent = try expectOkPrefix("Sent to Sabaoth (mail ", try ops.send(&fam, a, "archon", "tests are green", null));
    const seq_text = sent["Sent to Sabaoth (mail ".len .. sent.len - 2];
    try testing.expectEqualStrings(").", sent[sent.len - 2 ..]);
    const peeked = try std.fmt.allocPrint(a, "From fix-auth (mail {s}):\ntests are green", .{seq_text});
    try expectOk(peeked, try ops.inbox(&arc, a, true));
    try expectOk(peeked, try ops.inbox(&arc, a, false));
    try expectOk("No new messages.", try ops.inbox(&arc, a, false));

    // reply goes back to the sender with no address.
    const seq = try std.fmt.parseInt(u64, seq_text, 10);
    _ = try expectOkPrefix("Sent to fix-auth (mail ", try ops.reply(&arc, a, seq, "thanks"));
    const got = try expectOkPrefix("From Sabaoth (mail ", try ops.inbox(&fam, a, false));
    try testing.expect(std.mem.endsWith(u8, got, "thanks"));

    // Two messages are joined by a blank line.
    _ = try ops.send(&fam, a, "archon", "one", null);
    _ = try ops.send(&fam, a, "archon", "two", null);
    const both = try expectOkPrefix("From fix-auth (mail ", try ops.inbox(&arc, a, false));
    try testing.expect(std.mem.indexOf(u8, both, "):\none\n\nFrom fix-auth (mail ") != null);

    try expectOk("State: waiting.", try ops.setState(&fam, a, .waiting));
    try expectOk("State: working.", try ops.setState(&fam, a, .working));

    try expectOk("Recorded in the Codex.", try ops.codexAdd(&fam, a, .decision, "use sqlite"));
    const md = try expectOkPrefix("", try ops.codexShow(&fam, a, 5));
    try testing.expect(std.mem.indexOf(u8, md, "use sqlite") != null);
    _ = try expectOkPrefix("", try ops.codexShow(&fam, a, null));

    _ = try expectOkPrefix("Asked the user (ask ", try ops.ask(&arc, a, "Which database?", &.{ "sqlite", "postgres" }));

    try expectOk("Spawned lint (sabaoth/lint).", try ops.spawn(&arc, a, .{ .slug = "lint", .agent = .claude }));
    try expectOk("Pausing fix-auth.", try ops.pause(&arc, a, "fix-auth"));
    // Once its process is gone it is paused, and can be resumed.
    try ts.ok(.system, .{ .gone = .{ .agent = "sabaoth/fix-auth" } });
    try expectOk("Resuming fix-auth.", try ops.resumeFamiliar(&arc, a, "fix-auth", false, null));

    try ts.ok(.system, .{ .program_status = .{ .agent = "sabaoth/lint", .status = .{ .state = .working } } });
    try expectOk("Recorded. End your turn now.", try ops.fail(&(try clientFor(&ts, a, "sabaoth/lint")), a, "gave up"));
}

test "done phrases its result for each Familiar" {
    var ts: testkit.TestServer = undefined;
    try ts.start();
    defer ts.stop();
    try ts.world();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try ts.ok(.system, .{ .program_status = .{ .agent = "sabaoth/tests", .status = .{ .state = .working } } });
    try expectOk("Recorded. End your turn now.", try ops.done(&(try clientFor(&ts, a, "sabaoth/fix-auth")), a, "ok"));
    try expectOk("Recorded. End your turn now.", try ops.done(&(try clientFor(&ts, a, "sabaoth/tests")), a, "ok"));
}

test "a gated done says it was submitted" {
    var ts: testkit.TestServer = undefined;
    try ts.start();
    defer ts.stop();
    try ts.world();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try ts.ok(.{ .agent = "sabaoth" }, .{ .spawn = .{ .slug = "gated", .agent = .claude, .cwd = "C:\\work\\gated", .verify = "exit /b 0" } });
    try ts.ok(.system, .{ .program_status = .{ .agent = "sabaoth/gated", .status = .{ .state = .working } } });

    try expectOk("Submitted for review. End your turn; mail will come if fixes are needed.", try ops.done(&(try clientFor(&ts, a, "sabaoth/gated")), a, "ok"));
    try expectOk("Recorded. End your turn now.", try ops.done(&(try clientFor(&ts, a, "sabaoth/fix-auth")), a, "ok"));
}

test "verdict phrases each outcome" {
    var ts: testkit.TestServer = undefined;
    try ts.start();
    defer ts.stop();
    try ts.world();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const arc = try clientFor(&ts, a, "sabaoth");
    try ts.ok(.{ .agent = "sabaoth" }, .{ .spawn = .{ .slug = "gated", .agent = .claude, .cwd = "C:\\work\\gated", .verify = "exit /b 0" } });
    try ts.ok(.system, .{ .program_status = .{ .agent = "sabaoth/gated", .status = .{ .state = .working } } });
    const gated = try clientFor(&ts, a, "sabaoth/gated");

    // Three failures in a row escalate to the Archon.
    var round: u32 = 1;
    while (round <= 3) : (round += 1) {
        _ = try ops.done(&gated, a, "migrated");
        try ts.ok(.system, .{ .verify_finished = .{ .agent = "sabaoth/gated", .round = round, .exit_code = 1, .output_tail = "x" } });
    }
    try expectOk("Sent gated back with your notes.", try ops.verdict(&arc, a, .{ .verdict = .fix, .familiar = "gated", .notes = "use the full zig path" }));

    // The fix grants one more round: its failure goes straight back to the Archon.
    _ = try ops.done(&gated, a, "migrated");
    try ts.ok(.system, .{ .verify_finished = .{ .agent = "sabaoth/gated", .round = 4, .exit_code = 1, .output_tail = "x" } });
    try expectOk("Passed gated; its tab closes.", try ops.verdict(&arc, a, .{ .verdict = .pass, .familiar = "gated" }));

    // fix-auth is working, not held in review.
    switch (try ops.verdict(&arc, a, .{ .verdict = .fix, .familiar = "fix-auth", .notes = "x" })) {
        .refused => {},
        else => return error.TestUnexpectedResult,
    }
}

test "a refusal comes back as refused with core's message" {
    var ts: testkit.TestServer = undefined;
    try ts.start();
    defer ts.stop();
    try ts.world();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const fam = try clientFor(&ts, a, "sabaoth/fix-auth");

    switch (try ops.ask(&fam, a, "May I?", &.{})) {
        .refused => |m| try testing.expect(std.mem.indexOf(u8, m, "pleroma_send") != null),
        else => return error.TestUnexpectedResult,
    }
    switch (try ops.send(&fam, a, "user", "hi", null)) {
        .refused => {},
        else => return error.TestUnexpectedResult,
    }
}

test "no server is unreachable_server" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    // Port 1 has no listener.
    const c: client_mod.Client = .{ .port = 1, .identity = .{ .agent = .{ .id = "sabaoth", .token = "t" } } };
    try testing.expect((try ops.whoami(&c, a)) == .unreachable_server);
    try testing.expect((try ops.send(&c, a, "archon", "x", null)) == .unreachable_server);
    try testing.expect((try ops.inbox(&c, a, false)) == .unreachable_server);
    try testing.expect((try ops.done(&c, a, "x")) == .unreachable_server);
}

/// A canned server that records each request body and answers /v1/inbox with two mails.
const Stub = struct {
    server: http.Server,
    inbox_bodies: std.ArrayList([]const u8) = .empty,
    command_bodies: std.ArrayList([]const u8) = .empty,
    command_status: u16 = 200,
    /// What /v1/command answers when command_status is 200.
    command_reply: []const u8 = "{\"ok\":true,\"events\":[],\"names\":{}}",
    /// What GET /v1/approvals answers.
    approvals_reply: []const u8 = "{\"ok\":true,\"requests\":[]}",
    /// How long /v1/command thinks before answering.
    command_delay_ms: u32 = 0,
    task: ?std.Io.Future(@typeInfo(@TypeOf(http.Server.serve)).@"fn".return_type.?) = null,
    port: u16 = 0,

    fn start(s: *Stub) !void {
        s.* = .{ .server = http.Server.init(gpa, .{}) };
        try s.server.route(.POST, "/v1/inbox", inboxH, s);
        try s.server.route(.POST, "/v1/command", commandH, s);
        try s.server.route(.GET, "/v1/approvals", approvalsH, s);
        s.port = try s.server.listen();
        s.task = try rt.io().concurrent(http.Server.serve, .{&s.server});
    }

    fn stop(s: *Stub) void {
        if (s.task) |*t| {
            s.server.stop();
            t.await(rt.io()) catch {};
        }
        s.server.deinit();
        for (s.inbox_bodies.items) |b| gpa.free(b);
        for (s.command_bodies.items) |b| gpa.free(b);
        s.inbox_bodies.deinit(gpa);
        s.command_bodies.deinit(gpa);
    }

    fn inboxH(ctx: ?*anyopaque, _: std.mem.Allocator, req: *const http.Request, res: *http.Response) anyerror!void {
        const s: *Stub = @ptrCast(@alignCast(ctx.?));
        try s.inbox_bodies.append(gpa, try gpa.dupe(u8, req.body));
        try res.json(200, "{\"ok\":true,\"mail\":[{\"seq\":7,\"ts\":1,\"from\":\"a\",\"from_name\":\"A\",\"text\":\"one\",\"reply_to\":null},{\"seq\":9,\"ts\":1,\"from\":\"a\",\"from_name\":\"A\",\"text\":\"two\",\"reply_to\":null}]}");
    }

    fn approvalsH(ctx: ?*anyopaque, _: std.mem.Allocator, _: *const http.Request, res: *http.Response) anyerror!void {
        const s: *Stub = @ptrCast(@alignCast(ctx.?));
        try res.json(200, s.approvals_reply);
    }

    fn commandH(ctx: ?*anyopaque, _: std.mem.Allocator, req: *const http.Request, res: *http.Response) anyerror!void {
        const s: *Stub = @ptrCast(@alignCast(ctx.?));
        try s.command_bodies.append(gpa, try gpa.dupe(u8, req.body));
        if (s.command_delay_ms > 0) try rt.io().sleep(.fromMilliseconds(s.command_delay_ms), .awake);
        if (s.command_status == 200) return res.json(200, s.command_reply);
        return res.json(s.command_status, "{\"ok\":false,\"code\":\"bad_input\",\"message\":\"no\"}");
    }
};

test "done and verdict wait out a slow fingerprint; other commands keep the client's timeout" {
    var stub: Stub = undefined;
    try stub.start();
    defer stub.stop();
    stub.command_delay_ms = 300;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const c: client_mod.Client = .{ .port = stub.port, .timeout_ms = 50, .identity = .{ .agent = .{ .id = "sabaoth", .token = "t" } } };

    try testing.expect((try ops.done(&c, a, "x")) == .ok);
    try testing.expect((try ops.verdict(&c, a, .{ .verdict = .pass })) == .ok);
    try testing.expect((try ops.fail(&c, a, "x")) == .unreachable_server);
}

test "inbox always peeks, then marks read through the last mail it returned" {
    var stub: Stub = undefined;
    try stub.start();
    defer stub.stop();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const c: client_mod.Client = .{ .port = stub.port, .identity = .{ .agent = .{ .id = "sabaoth", .token = "t" } } };

    const got = try expectOkPrefix("From A (mail 7):\none\n\nFrom A (mail 9):\ntwo", try ops.inbox(&c, a, false));
    _ = got;
    try testing.expectEqual(@as(usize, 1), stub.inbox_bodies.items.len);
    try testing.expectEqualStrings("{\"peek\":true}", stub.inbox_bodies.items[0]);
    try testing.expectEqual(@as(usize, 1), stub.command_bodies.items.len);
    try testing.expect(std.mem.indexOf(u8, stub.command_bodies.items[0], "\"mark_read\":{\"through\":9}") != null);

    // A peek marks nothing.
    _ = try ops.inbox(&c, a, true);
    try testing.expectEqual(@as(usize, 2), stub.inbox_bodies.items.len);
    try testing.expectEqual(@as(usize, 1), stub.command_bodies.items.len);
}

test "inbox still returns the mail when the mark is refused or lost" {
    var stub: Stub = undefined;
    try stub.start();
    defer stub.stop();
    stub.command_status = 400;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const c: client_mod.Client = .{ .port = stub.port, .identity = .{ .agent = .{ .id = "sabaoth", .token = "t" } } };
    _ = try expectOkPrefix("From A (mail 7)", try ops.inbox(&c, a, false));
    try testing.expectEqual(@as(usize, 1), stub.command_bodies.items.len);
}

test "inbox leaves nothing unread after delivery through a real server" {
    var ts: testkit.TestServer = undefined;
    try ts.start();
    defer ts.stop();
    try ts.world();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const fam = try clientFor(&ts, a, "sabaoth/fix-auth");
    const arc = try clientFor(&ts, a, "sabaoth");
    _ = try ops.send(&fam, a, "archon", "x", null);
    _ = try expectOkPrefix("From fix-auth", try ops.inbox(&arc, a, false));
    try expectOk("No new messages.", try ops.inbox(&arc, a, true));
}

// ---- the user's retire ------------------------------------------------------------

fn userClient(ts: *testkit.TestServer) client_mod.Client {
    return .{ .port = ts.port, .identity = .{ .user = &ts.admin_token } };
}

const Delayed = struct {
    ts: *testkit.TestServer,
    delay_ms: u32,
    caller: routing.Caller,
    cmd: core.Command,

    fn run(self: Delayed) void {
        rt.io().sleep(.fromMilliseconds(self.delay_ms), .awake) catch return;
        self.ts.ok(self.caller, self.cmd) catch |err| std.debug.print("delayed command failed: {t}\n", .{err});
    }
};

fn summonOnly(ts: *testkit.TestServer) !void {
    try ts.start();
    try ts.ok(.user, .{ .summon = .{ .name = "Sabaoth", .goal = "g", .cwd = "C:\\w" } });
}

fn stateOf(ts: *testkit.TestServer, a: std.mem.Allocator, id: []const u8) !model.AgentState {
    return ts.hub.query(model.AgentState, a, id, struct {
        fn run(want: []const u8, _: std.mem.Allocator, st: *const @import("../core/state.zig").State) anyerror!model.AgentState {
            return st.get(want).?.state;
        }
    }.run);
}

/// The whole event log, one line per event.
fn logText(ts: *testkit.TestServer, a: std.mem.Allocator) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (ts.appender.lines.items) |l| {
        try out.appendSlice(a, l);
        try out.append(a, '\n');
    }
    return out.items;
}

fn countOf(hay: []const u8, needle: []const u8) usize {
    return std.mem.count(u8, hay, needle);
}

const checkpoint: core.Command = .{ .codex_add = .{ .kind = .checkpoint, .text = "where I stopped" } };
const fast: ops.RetireWait = .{ .poll_ms = 20, .wait_ms = 5000 };

fn expectRefused(want: []const u8, got: ops.Outcome) !void {
    switch (got) {
        .refused => |m| try testing.expectEqualStrings(want, m),
        else => {
            std.debug.print("expected a refusal, got {any}\n", .{got});
            return error.TestUnexpectedResult;
        },
    }
}

test "retire sleeps first" {
    var ts: testkit.TestServer = undefined;
    try summonOnly(&ts);
    defer ts.stop();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const c = userClient(&ts);
    const t = try std.Thread.spawn(.{}, Delayed.run, .{Delayed{ .ts = &ts, .delay_ms = 200, .caller = .{ .agent = "sabaoth" }, .cmd = checkpoint }});
    defer t.join();

    try expectOk("Retiring sabaoth.", try ops.retireArchon(&c, a, "sabaoth", "done for now", fast));
    ts.hub.drain();
    const text = try logText(&ts, a);
    const req = std.mem.find(u8, text, "\"to\":\"sleeping_requested\"") orelse return error.TestUnexpectedResult;
    const slept = std.mem.findPos(u8, text, req, "\"to\":\"sleeping\"") orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.findPos(u8, text, slept, "\"to\":\"retired\"") != null);
}

test "retire refuses with live Familiars" {
    var ts: testkit.TestServer = undefined;
    try summonOnly(&ts);
    defer ts.stop();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try ts.ok(.{ .agent = "sabaoth" }, .{ .spawn = .{ .slug = "fix-auth", .agent = .claude } });
    const c = userClient(&ts);

    try expectRefused("Pause or finish these first: fix-auth.", try ops.retireArchon(&c, a, "Sabaoth", null, fast));
    try testing.expectEqual(model.AgentState.working, try stateOf(&ts, a, "sabaoth"));
}

test "retire times out" {
    var ts: testkit.TestServer = undefined;
    try summonOnly(&ts);
    defer ts.stop();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const c = userClient(&ts);

    try expectRefused(
        "Sabaoth didn't write its checkpoint in time; it is sleeping requested. Try pleroma retire again.",
        try ops.retireArchon(&c, a, "sabaoth", null, .{ .poll_ms = 20, .wait_ms = 100 }),
    );
    try testing.expectEqual(model.AgentState.sleeping_requested, try stateOf(&ts, a, "sabaoth"));
}

test "retire of a sleeping Archon skips the sleep" {
    var ts: testkit.TestServer = undefined;
    try summonOnly(&ts);
    defer ts.stop();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try ts.ok(.user, .{ .sleep = .{ .archon = "sabaoth" } });
    try ts.ok(.{ .agent = "sabaoth" }, checkpoint);
    try testing.expectEqual(model.AgentState.sleeping, try stateOf(&ts, a, "sabaoth"));
    const c = userClient(&ts);

    try expectOk("Retiring sabaoth.", try ops.retireArchon(&c, a, "sabaoth", null, fast));
    ts.hub.drain();
    try testing.expectEqual(@as(usize, 1), countOf(try logText(&ts, a), "\"instruction\":true"));
    try testing.expectEqual(model.AgentState.retired, try stateOf(&ts, a, "sabaoth"));
}

test "retire waits for a requested sleep" {
    var ts: testkit.TestServer = undefined;
    try summonOnly(&ts);
    defer ts.stop();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try ts.ok(.user, .{ .sleep = .{ .archon = "sabaoth" } });
    const c = userClient(&ts);
    const t = try std.Thread.spawn(.{}, Delayed.run, .{Delayed{ .ts = &ts, .delay_ms = 200, .caller = .{ .agent = "sabaoth" }, .cmd = checkpoint }});
    defer t.join();

    try expectOk("Retiring SABAOTH.", try ops.retireArchon(&c, a, "SABAOTH", null, fast));
    ts.hub.drain();
    try testing.expectEqual(@as(usize, 1), countOf(try logText(&ts, a), "\"instruction\":true"));
}

test "retired meanwhile" {
    var ts: testkit.TestServer = undefined;
    try summonOnly(&ts);
    defer ts.stop();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try ts.ok(.user, .{ .sleep = .{ .archon = "sabaoth" } });
    const c = userClient(&ts);
    const t = try std.Thread.spawn(.{}, Delayed.run, .{Delayed{ .ts = &ts, .delay_ms = 150, .caller = .user, .cmd = .{ .retire = .{ .archon = "sabaoth" } } }});
    defer t.join();

    try expectRefused("Sabaoth was retired meanwhile.", try ops.retireArchon(&c, a, "sabaoth", null, fast));
}

test "retire of an unknown Archon gets core's refusal" {
    var ts: testkit.TestServer = undefined;
    try summonOnly(&ts);
    defer ts.stop();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const c = userClient(&ts);
    switch (try ops.retireArchon(&c, a, "nobody", null, fast)) {
        .refused => {},
        else => return error.TestUnexpectedResult,
    }
}

test "the oracle's reading, phrased" {
    const types = @import("../kamea/types.zig");
    const oracle_mod = @import("../kamea/oracle.zig");
    var bytes: [1025]u8 = @splat(0);
    bytes[0] = 1; // r90
    var fixed: types.FixedEntropy = .{ .bytes = &bytes };
    var ts: testkit.TestServer = undefined;
    try ts.startOpts(.{ .quantum = fixed.entropy() });
    defer ts.stop();
    try ts.ok(.user, .{ .summon = .{ .name = "Ialdabaoth", .goal = "g", .cwd = "C:\\w" } });
    try ts.ok(.{ .agent = "ialdabaoth" }, .{ .spawn = .{ .slug = "scout", .agent = .claude } });
    fixed.bytes = bytes[1..]; // zeros from here on
    fixed.pos = 0;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const scout = try clientFor(&ts, a, "ialdabaoth/scout");

    const cast = try std.fmt.allocPrint(a, "Which store?\nAttractor 8 at row 1, col 1 (z 90.51): {s}\nVoid 3 at row 1, col 2 (z -11.31): {s}\npower 90.51 · magic line row 1 · anu_qrng", .{ oracle_mod.strategyFor(8), oracle_mod.strategyFor(3) });
    try expectOk(cast, try ops.oracle(&scout, a, .cast, &.{}, "Which store?"));
    try expectOk("Lot: \"postgres\" (option 1 of 3) · anu_qrng", try ops.oracle(&scout, a, .lot, &.{ "postgres", "sqlite", "files" }, null));
    try expectOk(
        "Seed 0000000000000000000000000000000000000000000000000000000000000000 · anu_qrng\nBalanced matrix (3x3):\n0.8889 0.3333 0.4444\n0.1111 0.5556 1.0000\n0.6667 0.7778 0.2222",
        try ops.oracle(&scout, a, .seed, &.{}, null),
    );
    switch (try ops.oracle(&scout, a, .lot, &.{"only"}, null)) {
        .refused => |m| try testing.expectEqualStrings("A lot needs 2 or more options.", m),
        else => return error.TestUnexpectedResult,
    }
}

// ---- billing --------------------------------------------------------------------

fn replyOf(a: std.mem.Allocator, body: []const u8) !client_mod.Reply {
    return .{ .status = 200, .body = body, .json = try std.json.parseFromSliceLeaky(std.json.Value, a, body, .{ .allocate = .alloc_always }) };
}

test "spawn and resume say who pays" {
    var ts: testkit.TestServer = undefined;
    try ts.start();
    defer ts.stop();
    try ts.world();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const arc = try clientFor(&ts, a, "sabaoth");

    try expectOk("Spawned paid (sabaoth/paid) on the API key, headless.", try ops.spawn(&arc, a, .{ .slug = "paid", .agent = .claude, .billing = .api }));
    try expectOk("Spawned plain (sabaoth/plain).", try ops.spawn(&arc, a, .{ .slug = "plain", .agent = .claude }));

    // Preflight's note: the spawn went on the subscription.
    const noted = try replyOf(a, "{\"ok\":true,\"events\":[{\"seq\":9,\"ts\":1,\"ev\":{\"familiar_spawned\":{\"id\":\"sabaoth/broke\",\"billing_note\":\"no API key; the user can put one in C:\\\\D\\\\anthropic-api.key\"}}}],\"names\":{}}");
    try testing.expectEqualStrings("Spawned broke on the subscription: no API key; the user can put one in C:\\D\\anthropic-api.key.", try ops.spawnText(a, "broke", noted));
    const api = try replyOf(a, "{\"ok\":true,\"events\":[{\"seq\":9,\"ts\":1,\"ev\":{\"familiar_spawned\":{\"id\":\"sabaoth/x\",\"billing\":\"api\"}}}],\"names\":{}}");
    try testing.expectEqualStrings("Spawned x (sabaoth/x) on the API key, headless.", try ops.spawnText(a, "x", api));
    const plain = try replyOf(a, "{\"ok\":true,\"events\":[],\"names\":{}}");
    try testing.expectEqualStrings("Spawned y (y).", try ops.spawnText(a, "y", plain));

    // The move by hand of a paused API Familiar says so.
    try ts.ok(.system, .{ .program_status = .{ .agent = "sabaoth/paid", .status = .{ .state = .working } } });
    try expectOk("Pausing paid.", try ops.pause(&arc, a, "paid"));
    try ts.ok(.system, .{ .gone = .{ .agent = "sabaoth/paid" } });
    try expectOk("Resuming paid. It runs on the subscription now.", try ops.resumeFamiliar(&arc, a, "paid", false, .subscription));
    ts.hub.drain();
    try testing.expectEqual(model.Billing.subscription, ts.st.get("sabaoth/paid").?.billing);

    // A subscription Familiar's resume is today's text.
    try ts.ok(.system, .{ .program_status = .{ .agent = "sabaoth/plain", .status = .{ .state = .working } } });
    try expectOk("Pausing plain.", try ops.pause(&arc, a, "plain"));
    try ts.ok(.system, .{ .gone = .{ .agent = "sabaoth/plain" } });
    try expectOk("Resuming plain.", try ops.resumeFamiliar(&arc, a, "plain", false, .subscription));
}

test "an Archon's whoami shows the API line with the module on" {
    for ([_]bool{ true, false }) |on| {
        var dir = try testkit.ExeDir.init();
        defer dir.deinit();
        try dir.tmp.dir.writeFile(rt.io(), .{ .sub_path = "data/config.json", .data = if (on) "{\"api_billing\":{\"enabled\":true}}" else "{\"api_billing\":{\"enabled\":false}}" });
        var ts: testkit.TestServer = undefined;
        try ts.startOpts(.{ .billing_data = dir.data });
        defer ts.stop();
        try ts.world();
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const arc = try clientFor(&ts, a, "sabaoth");
        const fam = try clientFor(&ts, a, "sabaoth/fix-auth");

        const today = "You are Sabaoth, an Archon. Goal: ship the login redesign. State: working.";
        if (on) {
            try expectOk(today ++ " API: $0.00 of $100 used in November.", try ops.whoami(&arc, a));
        } else {
            try expectOk(today, try ops.whoami(&arc, a));
        }
        // A Familiar's whoami has no API line either way.
        try expectOk("You are fix-auth, a Familiar of Sabaoth (claude). State: working.", try ops.whoami(&fam, a));
    }
}

// Main's client, before API billing, sent exactly these bodies. A serve from then parses
// /v1/command without ignore_unknown_fields, so a new client must send the same bytes
// for a spawn or resume that sets no billing (a new exe talking to the old serve after install).
const main_spawn_body = "{\"command\":{\"spawn\":{\"slug\":\"old\",\"agent\":\"claude\",\"worktree\":false,\"review\":false}}}";
const main_resume_body = "{\"command\":{\"resume\":{\"familiar\":\"old\",\"fresh\":false}}}";
const main_fresh_body = "{\"command\":{\"resume\":{\"familiar\":\"old\",\"fresh\":true}}}";

test "a spawn or resume with no billing sends main's bytes, and billing only when set" {
    var stub: Stub = undefined;
    try stub.start();
    defer stub.stop();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const c: client_mod.Client = .{ .port = stub.port, .identity = .{ .agent = .{ .id = "sabaoth", .token = "t" } } };

    _ = try ops.spawn(&c, a, .{ .slug = "old", .agent = .claude });
    _ = try ops.resumeFamiliar(&c, a, "old", false, null);
    _ = try ops.resumeFamiliar(&c, a, "old", true, null);
    _ = try ops.spawn(&c, a, .{ .slug = "old", .agent = .claude, .billing = .api });
    _ = try ops.resumeFamiliar(&c, a, "old", false, .subscription);
    const got = stub.command_bodies.items;
    try testing.expectEqual(@as(usize, 5), got.len);
    try testing.expectEqualStrings(main_spawn_body, got[0]);
    try testing.expectEqualStrings(main_resume_body, got[1]);
    try testing.expectEqualStrings(main_fresh_body, got[2]);
    try testing.expectEqualStrings("{\"command\":{\"spawn\":{\"slug\":\"old\",\"agent\":\"claude\",\"worktree\":false,\"review\":false,\"billing\":\"api\"}}}", got[3]);
    try testing.expectEqualStrings("{\"command\":{\"resume\":{\"familiar\":\"old\",\"fresh\":false,\"billing\":\"subscription\"}}}", got[4]);
    for (got[0..3]) |b| {
        try testing.expect(std.mem.indexOf(u8, b, "billing") == null);
        try testing.expect(std.mem.indexOf(u8, b, "api_unavailable") == null);
    }

    // Every other field keeps its bytes: the options a spawn can set, as main sent them.
    _ = try ops.spawn(&c, a, .{ .slug = "full", .agent = .claude, .model = "m", .effort = .low, .worktree = true, .cwd = "C:\\w", .brief_file = "C:\\b.md", .verify = "zig build test", .verify_timeout_s = 60, .review = true });
    try testing.expectEqualStrings("{\"command\":{\"spawn\":{\"slug\":\"full\",\"agent\":\"claude\",\"model\":\"m\",\"effort\":\"low\",\"worktree\":true,\"cwd\":\"C:\\\\w\",\"brief_file\":\"C:\\\\b.md\",\"verify\":\"zig build test\",\"verify_timeout_s\":60,\"review\":true}}}", lastBody(&stub));
}

fn lastBody(stub: *Stub) []const u8 {
    return stub.command_bodies.items[stub.command_bodies.items.len - 1];
}

test "a new serve takes main's spawn and resume bodies, on the subscription" {
    var ts: testkit.TestServer = undefined;
    try ts.start();
    defer ts.stop();
    try ts.world();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const arc = try clientFor(&ts, a, "sabaoth");

    const sp = try arc.post(a, "/v1/command", main_spawn_body);
    try testing.expectEqual(@as(u16, 200), sp.status);
    ts.hub.drain();
    try testing.expectEqual(model.Billing.subscription, ts.st.get("sabaoth/old").?.billing);

    try ts.ok(.system, .{ .program_status = .{ .agent = "sabaoth/old", .status = .{ .state = .working } } });
    try expectOk("Pausing old.", try ops.pause(&arc, a, "old"));
    try ts.ok(.system, .{ .gone = .{ .agent = "sabaoth/old" } });
    const rs = try arc.post(a, "/v1/command", main_resume_body);
    try testing.expectEqual(@as(u16, 200), rs.status);
    ts.hub.drain();
    try testing.expectEqual(model.AgentState.starting, ts.st.get("sabaoth/old").?.state);
    try testing.expectEqual(model.Billing.subscription, ts.st.get("sabaoth/old").?.billing);
}

test "whoami says what an Aeon is" {
    var ts: testkit.TestServer = undefined;
    try ts.start();
    defer ts.stop();
    try ts.horos();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const horos = try clientFor(&ts, a, "horos");
    try expectOk("You are Horos, an Aeon (Verifier). State: starting.", try ops.whoami(&horos, a));
}

test "Horos's verdict through ops" {
    var ts: testkit.TestServer = undefined;
    try ts.start();
    defer ts.stop();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try ts.ok(.user, .{ .summon = .{ .name = "Sabaoth", .goal = "ship the login redesign", .cwd = "C:\\w" } });
    try ts.ok(.{ .agent = "sabaoth" }, .{ .spawn = .{ .slug = "rev", .agent = .claude, .cwd = "C:\\work\\app-rev", .review = true, .base = "b0b0" } });
    try ts.ok(.system, .{ .program_status = .{ .agent = "sabaoth/rev", .status = .{ .state = .working } } });
    try ts.ok(.{ .agent = "sabaoth/rev" }, .{ .done = .{ .summary = "s1" } });
    try ts.ok(.system, .{ .packet_written = .{ .agent = "sabaoth/rev", .round = 1, .aeon_home = testkit.horos_home } });
    try ts.ok(.system, .{ .bind_rex = .{ .agent = "horos", .session_id = "s1", .window_id = "w1", .block_id = "b1" } });
    const horos = try clientFor(&ts, a, "horos");
    try expectOk("Recorded your pass. End your turn.", try ops.verdict(&horos, a, .{ .verdict = .pass }));
    ts.hub.drain();
    try testing.expectEqual(model.AgentState.done, ts.st.get("sabaoth/rev").?.state);
}

/// Stands in for serve's preflight: a wake of a missing Horos gets his home as cwd.
fn horosHome(_: ?*anyopaque, arena: std.mem.Allocator, hub: *@import("../server/hub.zig").Hub, _: routing.Caller, cmd: *core.Command) anyerror!?routing.Refusal {
    if (cmd.* != .wake_aeon) return null;
    const missing = try hub.query(bool, arena, {}, struct {
        fn run(_: void, _: std.mem.Allocator, st: *const @import("../core/state.zig").State) anyerror!bool {
            return st.get("horos") == null;
        }
    }.run);
    if (missing) cmd.wake_aeon.cwd = testkit.horos_home;
    return null;
}

test "waking Horos says when it created him" {
    var ts: testkit.TestServer = undefined;
    try ts.start();
    defer ts.stop();
    ts.api.preflight = .{ .checkFn = horosHome };
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const user = userClient(&ts);

    try expectOk("Created Horos in C:\\Users\\u\\projects\\pleroma-aeons\\horos and woke him.", try ops.wakeAeon(&user, a, "horos"));
    ts.hub.drain();
    try ts.ok(.user, .{ .sleep_aeon = .{ .aeon = "horos" } });
    ts.hub.drain();
    try expectOk("Waking Horos.", try ops.wakeAeon(&user, a, "Horos"));
}

const free_reply = "{\"ok\":true,\"events\":[{\"seq\":41,\"ev\":{\"approval_requested\":{\"rule\":\"free\"}}}],\"names\":{}}";
const approve_reply = "{\"ok\":true,\"events\":[{\"seq\":42,\"ev\":{\"approval_requested\":{\"rule\":\"approve\"}}}],\"names\":{}}";

test "a request sends its action and says what happens next" {
    var stub: Stub = undefined;
    try stub.start();
    defer stub.stop();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const c: client_mod.Client = .{ .port = stub.port, .identity = .{ .agent = .{ .id = "sabaoth", .token = "t" } } };

    const action: gh.Action = .{ .comment = .{ .repo = "acme/widgets", .number = 12, .body = "Fixed in 3f2a9c1.\n", .reply_to = 77 } };
    stub.command_reply = free_reply;
    try expectOk("Pleroma is running it now; the result comes by mail (request 41).", try ops.request(&c, a, action));
    stub.command_reply = approve_reply;
    try expectOk("Asked the user to approve (request 42). Keep working; the result comes by mail. Don't try it another way.", try ops.request(&c, a, action));

    const want_action = try std.json.Stringify.valueAlloc(a, try gh.actionJson(a, action), .{});
    const body = stub.command_bodies.items[0];
    try testing.expect(std.mem.startsWith(u8, body, "{\"command\":{\"approval_request\":{\"kind\":\"comment\",\"repo\":\"acme/widgets\","));
    try testing.expect(std.mem.indexOf(u8, body, try std.fmt.allocPrint(a, "\"action\":{s}", .{want_action})) != null);
    // The preflight-owned fields are not the client's to set.
    for ([_][]const u8{ "\"rule\"", "\"login\"", "\"head\"", "\"refused\"" }) |k| try testing.expect(std.mem.indexOf(u8, body, k) == null);

    // A push has no repo argument: its remote says which.
    _ = try ops.request(&c, a, .{ .push = .{ .cwd = "C:\\w", .branch = "feature" } });
    try testing.expect(std.mem.indexOf(u8, lastBody(&stub), "\"kind\":\"push\",\"repo\":\"\"") != null);

    // A refusal is the refusal; a reply with no request in it isn't understood.
    stub.command_status = 400;
    const refused = try ops.request(&c, a, action);
    try testing.expectEqualStrings("no", refused.refused);
    stub.command_status = 200;
    stub.command_reply = "{\"ok\":true,\"events\":[]}";
    try testing.expect((try ops.request(&c, a, action)) == .refused);
}

test "a request waits out preflight's gh calls" {
    var stub: Stub = undefined;
    try stub.start();
    defer stub.stop();
    stub.command_delay_ms = 300;
    stub.command_reply = free_reply;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const c: client_mod.Client = .{ .port = stub.port, .timeout_ms = 50, .identity = .{ .agent = .{ .id = "sabaoth", .token = "t" } } };
    try testing.expect((try ops.request(&c, a, .{ .tag = .{ .cwd = "C:\\w", .tag = "v1.0.0" } })) == .ok);
    // Withdrawing is quick, so it keeps the client's timeout.
    try testing.expect((try ops.withdraw(&c, a, 41)) == .unreachable_server);
}

test "withdraw sends the request's number" {
    var stub: Stub = undefined;
    try stub.start();
    defer stub.stop();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const c: client_mod.Client = .{ .port = stub.port, .identity = .{ .agent = .{ .id = "sabaoth", .token = "t" } } };
    try expectOk("Withdrew request 41.", try ops.withdraw(&c, a, 41));
    try testing.expectEqualStrings("{\"command\":{\"approval_withdraw\":{\"request\":41}}}", lastBody(&stub));
}

const two_requests =
    \\{"ok":true,"requests":[
    \\{"seq":41,"archon":"sabaoth","archon_name":"Sabaoth","kind":"merge","repo":"acme/widgets","summary":"Merge acme/widgets #12 · squash","status":"waiting","head":"3f2a9c1","conditions":["ci"],"ask":40,"detail":"CI pending","login":"work-login"},
    \\{"seq":43,"archon":"sabaoth","archon_name":"Sabaoth","kind":"comment","repo":"acme/widgets","summary":"Comment on acme/widgets #12","status":"pending","head":null,"conditions":[],"ask":44,"detail":null,"login":null}
    \\]}
;

test "requests lists them, and the user's list says whose" {
    var stub: Stub = undefined;
    try stub.start();
    defer stub.stop();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const c: client_mod.Client = .{ .port = stub.port, .identity = .{ .agent = .{ .id = "sabaoth", .token = "t" } } };

    try expectOk("No requests.", try ops.requests(&c, a, false));
    stub.approvals_reply = two_requests;
    try expectOk("request 41 · waiting · Merge acme/widgets #12 · squash (CI pending)\nrequest 43 · pending · Comment on acme/widgets #12", try ops.requests(&c, a, false));
    try expectOk("request 41 · ask 40 · Sabaoth · waiting · Merge acme/widgets #12 · squash (CI pending)\nrequest 43 · ask 44 · Sabaoth · pending · Comment on acme/widgets #12", try ops.requests(&c, a, true));
}

test "open_requests keeps what is still open" {
    var stub: Stub = undefined;
    try stub.start();
    defer stub.stop();
    stub.approvals_reply =
        \\{"ok":true,"requests":[
        \\{"seq":41,"archon":"sabaoth","archon_name":"Sabaoth","kind":"merge","repo":"acme/widgets","summary":"Merge","status":"done","head":null,"conditions":[],"ask":40,"detail":null,"login":null},
        \\{"seq":43,"archon":"sabaoth","archon_name":"Sabaoth","kind":"comment","repo":"acme/widgets","summary":"Comment","status":"waiting","head":null,"conditions":[],"ask":44,"detail":null,"login":null}
        \\]}
    ;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const c: client_mod.Client = .{ .port = stub.port, .identity = .{ .user = "a" } };
    try expectOk("request 43 · ask 44 · Sabaoth · waiting · Comment", try ops.openRequests(&c, a));
    stub.approvals_reply = "{\"ok\":true,\"requests\":[]}";
    try expectOk("No open requests.", try ops.openRequests(&c, a));
}
