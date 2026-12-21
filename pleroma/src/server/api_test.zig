const std = @import("std");
const testing = std.testing;
const rt = @import("../rt.zig");
const kit = @import("testkit.zig");
const api = @import("api.zig");
const routing = @import("../core/routing.zig");
const model = @import("../core/model.zig");
const core = @import("../core/core.zig");
const hub_mod = @import("hub.zig");

const gpa = testing.allocator;

fn contains(h: []const u8, n: []const u8) bool {
    return std.mem.find(u8, h, n) != null;
}

const Fixture = struct {
    srv: kit.TestServer = undefined,
    arena_state: std.heap.ArenaAllocator = undefined,

    fn init(f: *Fixture) !void {
        f.arena_state = .init(gpa);
        try f.srv.start();
    }

    fn deinit(f: *Fixture) void {
        f.srv.stop();
        f.arena_state.deinit();
    }

    fn a(f: *Fixture) std.mem.Allocator {
        return f.arena_state.allocator();
    }

    fn json(f: *Fixture, body: []const u8) !std.json.Value {
        return std.json.parseFromSliceLeaky(std.json.Value, f.a(), body, .{});
    }

    fn command(f: *Fixture, token: ?[]const u8, agent: ?[]const u8, cmd_json: []const u8) !kit.TestServer.Reply {
        const body = try std.fmt.allocPrint(f.a(), "{{\"command\":{s}}}", .{cmd_json});
        return f.srv.request(f.a(), .POST, "/v1/command", token, agent, &.{}, body);
    }

    fn agentCommand(f: *Fixture, agent: []const u8, cmd_json: []const u8) !kit.TestServer.Reply {
        f.srv.hub.drain();
        const tok = f.srv.sink.token(agent);
        return f.command(&tok, agent, cmd_json);
    }
};

test "statusFor maps every code" {
    try testing.expectEqual(@as(u16, 401), api.statusFor(.unauthorized));
    try testing.expectEqual(@as(u16, 403), api.statusFor(.forbidden));
    try testing.expectEqual(@as(u16, 404), api.statusFor(.no_such_agent));
    try testing.expectEqual(@as(u16, 400), api.statusFor(.bad_input));
    try testing.expectEqual(@as(u16, 422), api.statusFor(.bad_route));
    try testing.expectEqual(@as(u16, 409), api.statusFor(.bad_state));
    try testing.expectEqual(@as(u16, 409), api.statusFor(.conflict));
    try testing.expectEqual(@as(u16, 429), api.statusFor(.limit));
}

test "health needs no token, everything else does" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    const h = try f.srv.request(f.a(), .GET, "/v1/health", null, null, &.{}, null);
    try testing.expectEqual(@as(u16, 200), h.status);
    try testing.expect(contains(h.body, "\"pid\":4242"));
    const w = try f.srv.request(f.a(), .GET, "/v1/whoami", null, null, &.{}, null);
    try testing.expectEqual(@as(u16, 401), w.status);
}

/// The status line of a raw GET /v1/whoami with the admin token and these extra header lines.
fn rawStatus(f: *Fixture, headers: []const u8) ![]const u8 {
    const addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(f.srv.port) };
    const stream = try addr.connect(rt.io(), .{ .mode = .stream });
    defer stream.close(rt.io());
    var wbuf: [1024]u8 = undefined;
    var w = stream.writer(rt.io(), &wbuf);
    const req = try std.fmt.allocPrint(f.a(), "GET /v1/whoami HTTP/1.1\r\nAuthorization: Bearer {s}\r\n{s}Connection: close\r\n\r\n", .{ f.srv.admin_token, headers });
    try w.interface.writeAll(req);
    try w.interface.flush();
    var rbuf: [1024]u8 = undefined;
    var r = stream.reader(rt.io(), &rbuf);
    return f.a().dupe(u8, std.mem.trimEnd(u8, (try r.interface.takeDelimiter('\n')).?, "\r"));
}

test "requests from browsers are refused" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    const p = f.srv.port;
    try testing.expectEqualStrings("HTTP/1.1 403 Forbidden", try rawStatus(&f, "Host: evil.example\r\n"));
    try testing.expectEqualStrings("HTTP/1.1 403 Forbidden", try rawStatus(&f, try std.fmt.allocPrint(f.a(), "Host: 127.0.0.1:{d}\r\nOrigin: http://evil.example\r\n", .{p})));
    try testing.expectEqualStrings("HTTP/1.1 200 OK", try rawStatus(&f, try std.fmt.allocPrint(f.a(), "Host: LOCALHOST:{d}\r\n", .{p})));
    try testing.expectEqualStrings("HTTP/1.1 200 OK", try rawStatus(&f, try std.fmt.allocPrint(f.a(), "Host: 127.0.0.1:{d}\r\n", .{p})));
    try testing.expectEqualStrings("HTTP/1.1 403 Forbidden", try rawStatus(&f, try std.fmt.allocPrint(f.a(), "Host: 127.0.0.1:{d}\r\n", .{p + 1})));
    // And through std.http.Client, which sends Host itself: an Origin is still refused.
    const origin = try f.srv.request(f.a(), .GET, "/v1/whoami", &f.srv.admin_token, null, &.{.{ .name = "Origin", .value = "http://evil.example" }}, null);
    try testing.expectEqual(@as(u16, 403), origin.status);
    try testing.expect(contains(origin.body, "Requests from browsers aren't accepted."));
}

test "two Host headers are refused" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    // std.http.Client won't send two; write the request by hand.
    const addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(f.srv.port) };
    const stream = try addr.connect(rt.io(), .{ .mode = .stream });
    defer stream.close(rt.io());
    var wbuf: [512]u8 = undefined;
    var w = stream.writer(rt.io(), &wbuf);
    const req = try std.fmt.allocPrint(f.a(), "GET /v1/health HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nHost: evil.example\r\nConnection: close\r\n\r\n", .{f.srv.port});
    try w.interface.writeAll(req);
    try w.interface.flush();
    var rbuf: [1024]u8 = undefined;
    var r = stream.reader(rt.io(), &rbuf);
    const line = (try r.interface.takeDelimiter('\n')).?;
    try testing.expect(std.mem.startsWith(u8, line, "HTTP/1.1 403"));
}

test "the admin token is the user" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    const w = try f.srv.user(f.a(), .GET, "/v1/whoami", null);
    try testing.expectEqual(@as(u16, 200), w.status);
    try testing.expect(contains(w.body, "\"caller\":\"user\""));
}

test "a command runs and returns its events" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    const r = try f.command(&f.srv.admin_token, null, "{\"summon\":{\"goal\":\"g\",\"cwd\":\"C:\\\\w\"}}");
    try testing.expectEqual(@as(u16, 200), r.status);
    const v = try f.json(r.body);
    try testing.expectEqual(@as(usize, 2), v.object.get("events").?.array.items.len);
    try testing.expectEqualStrings("Ialdabaoth", v.object.get("names").?.object.get("ialdabaoth").?.string);
}

test "the launch token makes the agent" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    try f.srv.world();
    const w = try f.srv.as(f.a(), "sabaoth", .GET, "/v1/whoami", null);
    try testing.expectEqual(@as(u16, 200), w.status);
    const v = try f.json(w.body);
    try testing.expectEqualStrings("agent", v.object.get("caller").?.string);
    const agent = v.object.get("agent").?.object;
    try testing.expectEqualStrings("archon", agent.get("role").?.string);
    try testing.expectEqualStrings("ship the login redesign", agent.get("goal").?.string);
    const fw = try f.json((try f.srv.as(f.a(), "sabaoth/fix-auth", .GET, "/v1/whoami", null)).body);
    try testing.expectEqualStrings("Sabaoth", fw.object.get("agent").?.object.get("archon_name").?.string);
}

test "preflight refuses and rewrites" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    const Hooks = struct {
        fn refuse(_: ?*anyopaque, _: std.mem.Allocator, _: *@import("hub.zig").Hub, _: routing.Caller, cmd: *@import("../core/core.zig").Command) anyerror!?routing.Refusal {
            if (cmd.* == .summon) return .{ .code = .bad_state, .message = "no" };
            return null;
        }
        fn rewrite(_: ?*anyopaque, _: std.mem.Allocator, _: *@import("hub.zig").Hub, _: routing.Caller, cmd: *@import("../core/core.zig").Command) anyerror!?routing.Refusal {
            if (cmd.* == .summon) cmd.summon.goal = "rewritten";
            return null;
        }
    };
    f.srv.api.preflight = .{ .checkFn = Hooks.refuse };
    const r = try f.command(&f.srv.admin_token, null, "{\"summon\":{\"goal\":\"g\",\"cwd\":\"C:\\\\w\"}}");
    try testing.expectEqual(@as(u16, api.statusFor(.bad_state)), r.status);
    try testing.expect(contains(r.body, "no"));
    f.srv.hub.drain();
    try testing.expectEqual(@as(usize, 0), f.srv.appender.lines.items.len);

    f.srv.api.preflight = .{ .checkFn = Hooks.rewrite };
    const r2 = try f.command(&f.srv.admin_token, null, "{\"summon\":{\"goal\":\"g\",\"cwd\":\"C:\\\\w\"}}");
    try testing.expectEqual(@as(u16, 200), r2.status);
    try testing.expect(contains(r2.body, "rewritten"));
    f.srv.hub.drain();
    var found = false;
    for (f.srv.appender.lines.items) |l| {
        if (contains(l, "archon_summoned") and contains(l, "rewritten")) found = true;
    }
    try testing.expect(found);
}

test "refusals map to statuses" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    try f.srv.world();
    const send = try f.command(&f.srv.admin_token, null, "{\"send\":{\"to\":\"sabaoth\",\"text\":\"x\"}}");
    try testing.expectEqual(@as(u16, 403), send.status);
    try testing.expect(contains(send.body, "\"code\":\"forbidden\""));
    const slug = try f.agentCommand("sabaoth", "{\"spawn\":{\"slug\":\"../x\",\"agent\":\"claude\"}}");
    try testing.expectEqual(@as(u16, 400), slug.status);
    _ = try f.agentCommand("sabaoth", "{\"ask\":{\"text\":\"which?\"}}");
    const again = try f.agentCommand("sabaoth", "{\"ask\":{\"text\":\"another?\"}}");
    try testing.expectEqual(@as(u16, 409), again.status);
    const unknown = try f.command(&f.srv.admin_token, null, "{\"nope\":{}}");
    try testing.expectEqual(@as(u16, 400), unknown.status);
    try testing.expect(contains(unknown.body, "\"code\":\"bad_input\""));
    const garbage = try f.srv.user(f.a(), .POST, "/v1/command", "not json");
    try testing.expectEqual(@as(u16, 400), garbage.status);
}

test "inbox returns unread mail and marks it read" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    try f.srv.world();
    _ = try f.agentCommand("sabaoth/fix-auth", "{\"send\":{\"to\":\"archon\",\"text\":\"schema done\"}}");
    const peek = try f.json((try f.srv.as(f.a(), "sabaoth", .POST, "/v1/inbox", "{\"peek\":true}")).body);
    try testing.expectEqual(@as(usize, 1), peek.object.get("mail").?.array.items.len);
    const first = try f.json((try f.srv.as(f.a(), "sabaoth", .POST, "/v1/inbox", "")).body);
    const m = first.object.get("mail").?.array.items[0].object;
    try testing.expectEqualStrings("fix-auth", m.get("from_name").?.string);
    try testing.expectEqualStrings("schema done", m.get("text").?.string);
    const second = try f.json((try f.srv.as(f.a(), "sabaoth", .POST, "/v1/inbox", "{}")).body);
    try testing.expectEqual(@as(usize, 0), second.object.get("mail").?.array.items.len);
}

test "reply shortcut" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    try f.srv.world();
    const sent = try f.json((try f.agentCommand("sabaoth/fix-auth", "{\"send\":{\"to\":\"archon\",\"text\":\"q\"}}")).body);
    const seq = sent.object.get("events").?.array.items[0].object.get("seq").?.integer;
    const reply = try f.agentCommand("sabaoth", try std.fmt.allocPrint(f.a(), "{{\"send\":{{\"to\":\"\",\"text\":\"a\",\"reply_to\":{d}}}}}", .{seq}));
    try testing.expectEqual(@as(u16, 200), reply.status);
    try testing.expect(contains(reply.body, "\"to\":\"sabaoth/fix-auth\""));
    // Mail from pleroma: a pause sends one to the Familiar.
    try f.srv.ok(.{ .agent = "sabaoth" }, .{ .pause = .{ .familiar = "tests" } });
    const tests_mail = try f.json((try f.srv.as(f.a(), "sabaoth/tests", .POST, "/v1/inbox", "{\"peek\":true}")).body);
    const pm = tests_mail.object.get("mail").?.array.items[0].object.get("seq").?.integer;
    const to_pleroma = try f.agentCommand("sabaoth/tests", try std.fmt.allocPrint(f.a(), "{{\"send\":{{\"to\":\"\",\"text\":\"x\",\"reply_to\":{d}}}}}", .{pm}));
    try testing.expectEqual(@as(u16, 400), to_pleroma.status);
    try testing.expect(contains(to_pleroma.body, "Mail from pleroma can't be replied to."));
    const not_mine = try f.agentCommand("sabaoth/tests", try std.fmt.allocPrint(f.a(), "{{\"send\":{{\"to\":\"\",\"text\":\"x\",\"reply_to\":{d}}}}}", .{seq}));
    try testing.expectEqual(@as(u16, 400), not_mine.status);
    try testing.expect(contains(not_mine.body, "isn't addressed to you."));
    try testing.expect(!contains(not_mine.body, "fix-auth"));
}

test "asks, codex and the bounded state view" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    try f.srv.world();
    _ = try f.agentCommand("sabaoth", "{\"ask\":{\"text\":\"Clerk or Auth.js?\"}}");
    const asks = try f.json((try f.srv.user(f.a(), .GET, "/v1/asks", null)).body);
    const k = asks.object.get("asks").?.array.items[0].object;
    try testing.expectEqualStrings("Sabaoth", k.get("archon_name").?.string);
    try testing.expectEqualStrings("Sabaoth", k.get("agent_name").?.string);
    var long_text: std.ArrayList(u8) = .empty;
    for (0..300) |_| try long_text.appendSlice(f.a(), "é");
    _ = try f.agentCommand("sabaoth/fix-auth", try std.fmt.allocPrint(f.a(), "{{\"codex_add\":{{\"kind\":\"note\",\"text\":\"{s}\"}}}}", .{long_text.items}));
    for ([_][]const u8{ "/v1/codex?archon=sabaoth", "/v1/codex?archon=Sabaoth" }) |p| {
        const c = try f.json((try f.srv.user(f.a(), .GET, p, null)).body);
        try testing.expect(std.mem.startsWith(u8, c.object.get("markdown").?.string, "## Codex so far"));
    }
    const st = try f.srv.user(f.a(), .GET, "/v1/state", null);
    try testing.expect(!contains(st.body, "token_hash"));
    const v = try f.json(st.body);
    const archon = v.object.get("archons").?.array.items[0].object;
    try testing.expectEqualStrings("sabaoth", archon.get("id").?.string);
    try testing.expectEqual(@as(usize, 2), archon.get("familiars").?.array.items.len);
    const entry = archon.get("codex").?.array.items[0].object.get("text").?.string;
    try testing.expect(entry.len <= 500);
    try testing.expect(std.unicode.utf8ValidateSlice(entry));
    try testing.expectEqual(@as(u16, 403), (try f.srv.as(f.a(), "sabaoth", .GET, "/v1/state", null)).status);
    try testing.expectEqual(@as(u16, 403), (try f.srv.as(f.a(), "sabaoth", .GET, "/v1/asks", null)).status);
}

/// Opens /v1/events raw and returns the reader, after the response head.
const RawStream = struct {
    stream: std.Io.net.Stream,
    rbuf: [4096]u8 = undefined,
    reader: std.Io.net.Stream.Reader = undefined,

    fn open(s: *RawStream, f: *Fixture, path: []const u8) !void {
        const addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(f.srv.port) };
        s.stream = try addr.connect(rt.io(), .{ .mode = .stream });
        var wbuf: [512]u8 = undefined;
        var w = s.stream.writer(rt.io(), &wbuf);
        const req = try std.fmt.allocPrint(f.a(), "GET {s} HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\n\r\n", .{ path, f.srv.port, f.srv.admin_token });
        try w.interface.writeAll(req);
        try w.interface.flush();
        s.reader = s.stream.reader(rt.io(), &s.rbuf);
        while (true) {
            const line = (try s.reader.interface.takeDelimiter('\n')) orelse return error.EndOfStream;
            if (std.mem.trimEnd(u8, line, "\r").len == 0) break;
        }
    }

    /// The next "data:" line of a "changed" frame; error.TestTimedOut after 3 s, so a
    /// regression fails the test instead of hanging the suite.
    fn nextChanged(s: *RawStream) ![]const u8 {
        const Race = union(enum) { frame: anyerror![]const u8, timer: std.Io.Cancelable!void };
        var buf: [2]Race = undefined;
        var race: std.Io.Select(Race) = .init(rt.io(), &buf);
        defer race.cancelDiscard();
        race.concurrent(.frame, readChanged, .{s}) catch return error.ConcurrencyUnavailable;
        race.concurrent(.timer, sleepMs, .{@as(u32, 3000)}) catch return error.ConcurrencyUnavailable;
        switch (try race.await()) {
            .frame => |r| return r,
            .timer => |slept| {
                try slept;
                return error.TestTimedOut;
            },
        }
    }

    fn sleepMs(ms: u32) std.Io.Cancelable!void {
        try rt.io().sleep(.fromMilliseconds(ms), .awake);
    }

    fn readChanged(s: *RawStream) anyerror![]const u8 {
        while (true) {
            const line = std.mem.trimEnd(u8, (try s.reader.interface.takeDelimiter('\n')) orelse return error.EndOfStream, "\r");
            if (std.mem.startsWith(u8, line, "data: ")) return line["data: ".len..];
        }
    }

    fn close(s: *RawStream) void {
        s.stream.close(rt.io());
    }
};

test "the event stream reports growth" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    try f.srv.world();
    var s: RawStream = .{ .stream = undefined };
    try s.open(&f, try std.fmt.allocPrint(f.a(), "/v1/events?since={d}", .{f.srv.hub.seq()}));
    defer s.close();
    try f.srv.ok(.{ .agent = "sabaoth/fix-auth" }, .{ .send = .{ .to = "archon", .text = "hi" } });
    const data = try s.nextChanged();
    const want = try std.fmt.allocPrint(f.a(), "{{\"seq\":{d}}}", .{f.srv.hub.seq()});
    try testing.expectEqualStrings(want, data);
}

test "the event stream with no since answers at once, even on an empty log" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    try testing.expectEqual(@as(u64, 0), f.srv.hub.seq());
    var s: RawStream = .{ .stream = undefined };
    try s.open(&f, "/v1/events");
    defer s.close();
    try testing.expectEqualStrings("{\"seq\":0}", try s.nextChanged());
}

test "the event stream catches up from since" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    try f.srv.world();
    var s: RawStream = .{ .stream = undefined };
    try s.open(&f, "/v1/events?since=0");
    defer s.close();
    const data = try s.nextChanged();
    try testing.expect(contains(data, "\"seq\":"));
}

test "jump answers through the Jumper" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    try f.srv.world();
    const d = try f.json((try f.srv.user(f.a(), .POST, "/v1/jump", "{\"agent\":\"sabaoth\"}")).body);
    try testing.expect(!d.object.get("jumped").?.bool);
    try testing.expectEqualStrings("Rex isn't connected yet.", d.object.get("message").?.string);

    const Seen = struct {
        var ask: ?u64 = null;
        fn jump(_: ?*anyopaque, _: std.mem.Allocator, _: *@import("hub.zig").Hub, target: api.JumpTarget) anyerror!api.JumpResult {
            if (target == .ask) ask = target.ask;
            return .{ .jumped = true, .session = "session:1", .message = "Showing Sabaoth." };
        }
    };
    f.srv.api.jumper = .{ .jumpFn = Seen.jump };
    const j = try f.json((try f.srv.user(f.a(), .POST, "/v1/jump", "{\"ask\":7}")).body);
    try testing.expect(j.object.get("jumped").?.bool);
    try testing.expectEqual(@as(?u64, 7), Seen.ask);
}

test "exited becomes gone, even after done" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    try f.srv.world();
    const r = try f.srv.as(f.a(), "sabaoth/fix-auth", .POST, "/v1/exited", "{\"code\":3}");
    try testing.expectEqual(@as(u16, 200), r.status);
    try testing.expectEqual(model.AgentState.lost, f.srv.st.get("sabaoth/fix-auth").?.state);
    try testing.expect(f.srv.mlog.contains("sabaoth/fix-auth exited with code 3"));
    _ = try f.agentCommand("sabaoth/tests", "{\"done\":{\"summary\":\"ok\"}}");
    const after = try f.srv.as(f.a(), "sabaoth/tests", .POST, "/v1/exited", "{\"code\":0}");
    try testing.expectEqual(@as(u16, 200), after.status);
    try testing.expectEqual(model.AgentState.done, f.srv.st.get("sabaoth/tests").?.state);
}

test "a finished agent's token is explained only to its holder" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    try f.srv.world();
    _ = try f.agentCommand("sabaoth/fix-auth", "{\"done\":{\"summary\":\"ok\"}}");
    const own = try f.srv.as(f.a(), "sabaoth/fix-auth", .GET, "/v1/whoami", null);
    try testing.expectEqual(@as(u16, 401), own.status);
    try testing.expect(contains(own.body, "fix-auth is done; its token no longer works."));
    const wrong = try f.srv.request(f.a(), .GET, "/v1/whoami", &f.srv.admin_token, "sabaoth/fix-auth", &.{}, null);
    try testing.expectEqual(@as(u16, 401), wrong.status);
    try testing.expect(contains(wrong.body, "Unknown agent or wrong token."));
}

test "the hook route answers with the decision" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    try f.srv.world();
    try f.srv.ok(.{ .agent = "sabaoth" }, .{ .send = .{ .to = "fix-auth", .text = "hi" } });
    const r = try f.srv.as(f.a(), "sabaoth/fix-auth", .POST, "/v1/hook", "{\"kind\":\"claude\",\"event\":\"post-tool\",\"input\":{\"tool_name\":\"Bash\"}}");
    try testing.expectEqual(@as(u16, 200), r.status);
    const v = try f.json(r.body);
    try testing.expect(contains(v.object.get("output").?.string, "📬 1 new message"));
    const bad = try f.srv.as(f.a(), "sabaoth/fix-auth", .POST, "/v1/hook", "{\"kind\":\"claude\",\"event\":\"pre-invocation\",\"input\":{}}");
    try testing.expectEqual(@as(u16, 400), bad.status);
}

test "a fatal hub answers 503" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    f.srv.appender.fail_on = 1;
    _ = try f.command(&f.srv.admin_token, null, "{\"summon\":{\"goal\":\"g\",\"cwd\":\"C:\\\\w\"}}");
    try testing.expect(f.srv.hub.isFatal());
    try testing.expectEqual(@as(u16, 503), (try f.srv.user(f.a(), .GET, "/v1/whoami", null)).status);
    try testing.expectEqual(@as(u16, 503), (try f.srv.user(f.a(), .GET, "/v1/state", null)).status);
    try testing.expectEqual(@as(u16, 200), (try f.srv.request(f.a(), .GET, "/v1/health", null, null, &.{}, null)).status);
}

test "shutdown sets the flag" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    try testing.expectEqual(@as(u16, 200), (try f.srv.user(f.a(), .POST, "/v1/shutdown", null)).status);
    try testing.expect(f.srv.api.shutdown_requested.load(.acquire));
}

test "an oracle command's reply carries its reading; other replies don't" {
    const types = @import("../kamea/types.zig");
    var bytes: [1025]u8 = @splat(0);
    bytes[0] = 1; // r90
    var fixed: types.FixedEntropy = .{ .bytes = &bytes };
    var f: Fixture = .{};
    f.arena_state = .init(gpa);
    try f.srv.startOpts(.{ .quantum = fixed.entropy() });
    defer f.deinit();

    const s = try f.command(&f.srv.admin_token, null, "{\"summon\":{\"name\":\"Ialdabaoth\",\"goal\":\"g\",\"cwd\":\"C:\\\\w\"}}");
    try testing.expectEqual(@as(u16, 200), s.status);
    try testing.expect(contains(s.body, "\"kamea_genesis\""));
    try testing.expect(!contains(s.body, "\"oracle\""));

    // The draw wraps to the transform byte 1: a lot over two options takes index 1.
    const lot = try f.agentCommand("ialdabaoth", "{\"oracle\":{\"mode\":\"lot\",\"options\":[\"left\",\"right\"],\"question\":\"Which way?\"}}");
    try testing.expectEqual(@as(u16, 200), lot.status);
    const lv = try f.json(lot.body);
    const lo = lv.object.get("oracle").?.object;
    try testing.expectEqualStrings("lot", lo.get("mode").?.string);
    try testing.expectEqualStrings("right", lo.get("choice").?.string);
    try testing.expectEqual(@as(i64, 1), lo.get("index").?.integer);
    try testing.expectEqualStrings("Which way?", lo.get("question").?.string);
    try testing.expect(lo.get("matrix") == null);

    // Then 1024 zeros: every sample on cell 0 of the r90 square, which holds 8.
    const cast = try f.agentCommand("ialdabaoth", "{\"oracle\":{\"mode\":\"cast\"}}");
    try testing.expectEqual(@as(u16, 200), cast.status);
    const co = (try f.json(cast.body)).object.get("oracle").?.object;
    try testing.expectEqualStrings("cast", co.get("mode").?.string);
    try testing.expectEqual(@as(i64, 8), co.get("attractor").?.object.get("value").?.integer);
    try testing.expectEqual(@as(i64, 0), co.get("attractor").?.object.get("row").?.integer);
    try testing.expect(co.get("attractor").?.object.get("reading").? == .string);
    try testing.expectEqualStrings("row 1", co.get("magic_line").?.string);

    const off = try f.command(&f.srv.admin_token, null, "{\"oracle\":{\"mode\":\"seed\"}}");
    try testing.expectEqual(@as(u16, 403), off.status);
}

test "GET/POST /v1/harnesses, custom harness summon/spawn, and /v1/state glyph" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const data_dir = try tmp.dir.realPathFileAlloc(testing.io, ".", f.a());
    f.srv.api.data_dir = data_dir;

    // Unknown top-level key in config.json must survive POST /v1/harnesses
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "config.json", .data = "{\"api_billing\":{\"enabled\":false,\"budget_usd\":20}}\n" });

    // GET /v1/harnesses
    const get0 = try f.srv.user(f.a(), .GET, "/v1/harnesses", null);
    try testing.expectEqual(@as(u16, 200), get0.status);
    const v0 = try f.json(get0.body);
    try testing.expectEqual(true, v0.object.get("ok").?.bool);
    try testing.expectEqualStrings("claude", v0.object.get("default_agent").?.string);
    try testing.expectEqualStrings("claude", v0.object.get("default_familiar").?.string);
    try testing.expectEqual(@as(usize, 6), v0.object.get("harnesses").?.array.items.len);

    // POST /v1/harnesses add preset copilot
    const add_cp = try f.srv.user(f.a(), .POST, "/v1/harnesses", "{\"action\":\"add\",\"name\":\"copilot\"}");
    try testing.expectEqual(@as(u16, 200), add_cp.status);
    const add_custom = try f.srv.user(f.a(), .POST, "/v1/harnesses", "{\"action\":\"add\",\"name\":\"mybot\",\"cmd\":\"mybot -i {prompt}\",\"glyph\":\"⚡\",\"description\":\"My bot\"}");
    try testing.expectEqual(@as(u16, 200), add_custom.status);
    const v_cust = try f.json(add_custom.body);
    try testing.expectEqual(@as(usize, 7), v_cust.object.get("harnesses").?.array.items.len);

    // POST /v1/harnesses default & default_familiar
    const set_def = try f.srv.user(f.a(), .POST, "/v1/harnesses", "{\"action\":\"default\",\"name\":\"mybot\"}");
    try testing.expectEqual(@as(u16, 200), set_def.status);
    try testing.expectEqualStrings("mybot", (try f.json(set_def.body)).object.get("default_agent").?.string);
    const set_fam = try f.srv.user(f.a(), .POST, "/v1/harnesses", "{\"action\":\"default_familiar\",\"name\":\"copilot\"}");
    try testing.expectEqual(@as(u16, 200), set_fam.status);
    try testing.expectEqualStrings("copilot", (try f.json(set_fam.body)).object.get("default_familiar").?.string);
    const set_aeon = try f.srv.user(f.a(), .POST, "/v1/harnesses", "{\"action\":\"default_aeon\",\"name\":\"copilot\"}");
    try testing.expectEqual(@as(u16, 200), set_aeon.status);
    try testing.expectEqualStrings("copilot", (try f.json(set_aeon.body)).object.get("default_aeon").?.string);

    // Summon Archon using custom harness slug directly in `agent`
    const s = try f.command(&f.srv.admin_token, null, "{\"summon\":{\"name\":\"Sabaoth\",\"goal\":\"test\",\"cwd\":\"C:\\\\w\",\"agent\":\"mybot\"}}");
    try testing.expectEqual(@as(u16, 200), s.status);
    try testing.expectEqual(model.AgentKind.custom, f.srv.st.get("sabaoth").?.kind);
    try testing.expectEqualStrings("mybot", f.srv.st.get("sabaoth").?.harness.?);

    // Summon Archon omitting `agent` (e.g. from Pleroma UI dialog) uses configured default_agent ("mybot")
    const s_def = try f.command(&f.srv.admin_token, null, "{\"summon\":{\"name\":\"Iao\",\"goal\":\"test default\",\"cwd\":\"C:\\\\w\"}}");
    try testing.expectEqual(@as(u16, 200), s_def.status);
    try testing.expectEqual(model.AgentKind.custom, f.srv.st.get("iao").?.kind);
    try testing.expectEqualStrings("mybot", f.srv.st.get("iao").?.harness.?);

    // Explicit `agent: "claude"` overrides configured default_agent
    const s_cl = try f.command(&f.srv.admin_token, null, "{\"summon\":{\"name\":\"Horaios\",\"goal\":\"test explicit\",\"cwd\":\"C:\\\\w\",\"agent\":\"claude\"}}");
    try testing.expectEqual(@as(u16, 200), s_cl.status);
    try testing.expectEqual(model.AgentKind.claude, f.srv.st.get("horaios").?.kind);
    try testing.expectEqual(@as(?[]const u8, null), f.srv.st.get("horaios").?.harness);

    // Spawn Familiar omitting `agent` uses configured default_familiar ("copilot")
    const sp_def = try f.agentCommand("sabaoth", "{\"spawn\":{\"slug\":\"cp-def\"}}");
    try testing.expectEqual(@as(u16, 200), sp_def.status);
    try testing.expectEqual(model.AgentKind.custom, f.srv.st.get("sabaoth/cp-def").?.kind);
    try testing.expectEqualStrings("copilot", f.srv.st.get("sabaoth/cp-def").?.harness.?);

    // Spawn Familiar using preset slug directly in `agent`
    const sp = try f.agentCommand("sabaoth", "{\"spawn\":{\"slug\":\"cp\",\"agent\":\"copilot\",\"model\":\"gpt-5\"}}");
    try testing.expectEqual(@as(u16, 200), sp.status);
    try testing.expectEqual(model.AgentKind.custom, f.srv.st.get("sabaoth/cp").?.kind);
    try testing.expectEqualStrings("copilot", f.srv.st.get("sabaoth/cp").?.harness.?);

    // GET /v1/state exposes harness and glyph on Archon & Familiar
    const st_res = try f.srv.user(f.a(), .GET, "/v1/state", null);
    try testing.expectEqual(@as(u16, 200), st_res.status);
    const sv = try f.json(st_res.body);
    const arch = sv.object.get("archons").?.array.items[0].object;
    try testing.expectEqualStrings("custom", arch.get("kind").?.string);
    try testing.expectEqualStrings("mybot", arch.get("harness").?.string);
    try testing.expectEqualStrings("⚡", arch.get("glyph").?.string);
    const fam = arch.get("familiars").?.array.items[0].object;
    try testing.expectEqualStrings("custom", fam.get("kind").?.string);
    try testing.expectEqualStrings("copilot", fam.get("harness").?.string);
    try testing.expectEqualStrings("◈", fam.get("glyph").?.string);

    // Remove copilot and verify api_billing survived in config.json
    const rm = try f.srv.user(f.a(), .POST, "/v1/harnesses", "{\"action\":\"remove\",\"name\":\"copilot\"}");
    try testing.expectEqual(@as(u16, 200), rm.status);
    const disk = try tmp.dir.readFileAlloc(testing.io, "config.json", f.a(), .limited(64 * 1024));
    const parsed = try f.json(disk);
    try testing.expectEqual(@as(i64, 20), parsed.object.get("api_billing").?.object.get("budget_usd").?.integer);
}

fn rawExchange(arena: std.mem.Allocator, port: u16, raw_req: []const u8) ![]u8 {
    const addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(port) };
    const stream = try addr.connect(rt.io(), .{ .mode = .stream });
    defer stream.close(rt.io());
    var wbuf: [1024]u8 = undefined;
    var w = stream.writer(rt.io(), &wbuf);
    try w.interface.writeAll(raw_req);
    try w.interface.flush();
    var rbuf: [4096]u8 = undefined;
    var r = stream.reader(rt.io(), &rbuf);
    return r.interface.allocRemaining(arena, .limited(64 * 1024));
}

fn extractSessionCookie(raw_res: []const u8) ?[]const u8 {
    const marker = "Set-Cookie: pleroma_session=";
    const start = (std.mem.find(u8, raw_res, marker) orelse return null) + marker.len;
    const end = std.mem.findScalarPos(u8, raw_res, start, ';') orelse return null;
    return raw_res[start..end];
}

test "default mode refuses even same-origin Origin and does not register /ui/" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    const p = f.srv.port;
    try testing.expectEqualStrings("HTTP/1.1 403 Forbidden", try rawStatus(&f, try std.fmt.allocPrint(f.a(), "Host: 127.0.0.1:{d}\r\nOrigin: http://127.0.0.1:{d}\r\n", .{ p, p })));
    const ui_res = try f.srv.request(f.a(), .GET, "/ui/", null, null, &.{}, null);
    try testing.expectEqual(@as(u16, 404), ui_res.status);
    const ticket_res = try f.srv.user(f.a(), .POST, "/v1/ui-ticket", "{}");
    try testing.expectEqual(@as(u16, 409), ticket_res.status);
}

test "opt-in web_dir: static files, traversal block, single-use ticket, and HttpOnly cookie auth" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "web/assets");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "web/index.html", .data = "<!doctype html><title>Pleroma</title>" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "web/assets/app.js", .data = "console.log('ok');" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "secret.txt", .data = "TOP-SECRET" });

    var f: Fixture = .{};
    f.arena_state = .init(gpa);
    const web_dir = try tmp.dir.realPathFileAlloc(testing.io, "web", f.a());
    try f.srv.startOpts(.{ .web_dir = web_dir });
    defer f.deinit();
    try f.srv.world();
    const p = f.srv.port;

    // GET / redirects to /ui/
    const root_res = try rawExchange(f.a(), p, try std.fmt.allocPrint(f.a(), "GET / HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\n\r\n", .{p}));
    try testing.expect(std.mem.startsWith(u8, root_res, "HTTP/1.1 302 Found\r\n"));
    try testing.expect(contains(root_res, "Location: /ui/\r\n"));

    // GET /ui and /ui/ serve index.html; /ui/assets/app.js serves JS; missing -> 404
    const idx = try rawExchange(f.a(), p, try std.fmt.allocPrint(f.a(), "GET /ui/ HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\n\r\n", .{p}));
    try testing.expect(std.mem.startsWith(u8, idx, "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\n"));
    try testing.expect(contains(idx, "X-Content-Type-Options: nosniff\r\n"));
    try testing.expect(contains(idx, "<title>Pleroma</title>"));

    const idx_bare = try rawExchange(f.a(), p, try std.fmt.allocPrint(f.a(), "GET /ui HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\n\r\n", .{p}));
    try testing.expect(std.mem.startsWith(u8, idx_bare, "HTTP/1.1 200 OK\r\n"));
    try testing.expect(contains(idx_bare, "<title>Pleroma</title>"));

    const js = try rawExchange(f.a(), p, try std.fmt.allocPrint(f.a(), "GET /ui/assets/app.js HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\n\r\n", .{p}));
    try testing.expect(std.mem.startsWith(u8, js, "HTTP/1.1 200 OK\r\nContent-Type: application/javascript; charset=utf-8\r\n"));
    try testing.expect(contains(js, "console.log('ok');"));

    const missing = try rawExchange(f.a(), p, try std.fmt.allocPrint(f.a(), "GET /ui/missing.js HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\n\r\n", .{p}));
    try testing.expect(std.mem.startsWith(u8, missing, "HTTP/1.1 404 "));

    // Traversal & backslash & NUL attempts are blocked with 403 and never leak secret.txt
    for ([_][]const u8{ "/ui/../secret.txt", "/ui/%2e%2e/secret.txt", "/ui/assets/..%5c..%5csecret.txt", "/ui/index.html%00" }) |bad_path| {
        const res = try rawExchange(f.a(), p, try std.fmt.allocPrint(f.a(), "GET {s} HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\n\r\n", .{ bad_path, p }));
        try testing.expect(std.mem.startsWith(u8, res, "HTTP/1.1 403 "));
        try testing.expect(!contains(res, "TOP-SECRET"));
    }

    // Agent cannot mint UI ticket (403); user with Bearer can
    const ag_ticket = try f.srv.as(f.a(), "sabaoth", .POST, "/v1/ui-ticket", "{}");
    try testing.expectEqual(@as(u16, 403), ag_ticket.status);

    const t_res = try f.srv.user(f.a(), .POST, "/v1/ui-ticket", "{}");
    try testing.expectEqual(@as(u16, 200), t_res.status);
    const tv = try f.json(t_res.body);
    const ticket = tv.object.get("ticket").?.string;
    try testing.expectEqual(@as(usize, 64), ticket.len);
    const want_url = try std.fmt.allocPrint(f.a(), "http://127.0.0.1:{d}/ui/?ticket={s}", .{ p, ticket });
    try testing.expectEqualStrings(want_url, tv.object.get("url").?.string);

    // Redeem ticket -> 302 Location: /ui/ + HttpOnly SameSite=Strict cookie
    const redeem = try rawExchange(f.a(), p, try std.fmt.allocPrint(f.a(), "GET /ui/?ticket={s} HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\n\r\n", .{ ticket, p }));
    try testing.expect(std.mem.startsWith(u8, redeem, "HTTP/1.1 302 Found\r\n"));
    try testing.expect(contains(redeem, "Location: /ui/\r\n"));
    try testing.expect(contains(redeem, "; Path=/; HttpOnly; SameSite=Strict\r\n"));
    const cookie = extractSessionCookie(redeem) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(usize, 64), cookie.len);

    // Reusing the same ticket fails with 401
    const replay = try rawExchange(f.a(), p, try std.fmt.allocPrint(f.a(), "GET /ui/?ticket={s} HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\n\r\n", .{ ticket, p }));
    try testing.expect(std.mem.startsWith(u8, replay, "HTTP/1.1 401 "));

    // Cookie authenticates same-origin API call
    const st_cookie = try rawExchange(f.a(), p, try std.fmt.allocPrint(
        f.a(),
        "GET /v1/state HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nOrigin: http://127.0.0.1:{d}\r\nCookie: pleroma_session={s}\r\n\r\n",
        .{ p, p, cookie },
    ));
    try testing.expect(std.mem.startsWith(u8, st_cookie, "HTTP/1.1 200 OK\r\n"));
    try testing.expect(contains(st_cookie, "\"archons\""));

    // Cross-site Origin is STILL blocked even with valid cookie!
    const csrf = try rawExchange(f.a(), p, try std.fmt.allocPrint(
        f.a(),
        "GET /v1/state HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nOrigin: http://evil.example\r\nCookie: pleroma_session={s}\r\n\r\n",
        .{ p, cookie },
    ));
    try testing.expect(std.mem.startsWith(u8, csrf, "HTTP/1.1 403 "));

    // Cookie alone cannot mint new tickets (requires Bearer admin token)
    const cookie_ticket = try rawExchange(f.a(), p, try std.fmt.allocPrint(
        f.a(),
        "POST /v1/ui-ticket HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nContent-Length: 2\r\nCookie: pleroma_session={s}\r\n\r\n{{}}",
        .{ p, cookie },
    ));
    try testing.expect(std.mem.startsWith(u8, cookie_ticket, "HTTP/1.1 401 "));

    // POST /v1/ui-session with Bearer sets the session cookie directly
    const sess_res = try rawExchange(f.a(), p, try std.fmt.allocPrint(
        f.a(),
        "POST /v1/ui-session HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nOrigin: http://localhost:{d}\r\nAuthorization: Bearer {s}\r\nContent-Length: 2\r\n\r\n{{}}",
        .{ p, p, f.srv.admin_token },
    ));
    try testing.expect(std.mem.startsWith(u8, sess_res, "HTTP/1.1 200 OK\r\n"));
    try testing.expect(contains(sess_res, "Set-Cookie: pleroma_session="));
    try testing.expect(contains(sess_res, "HttpOnly; SameSite=Strict"));

    // Expired ticket is rejected with 401
    f.srv.api.ui_ticket_ttl_ms = -1;
    const t2_res = try f.srv.user(f.a(), .POST, "/v1/ui-ticket", "{}");
    const t2 = (try f.json(t2_res.body)).object.get("ticket").?.string;
    const exp = try rawExchange(f.a(), p, try std.fmt.allocPrint(f.a(), "GET /ui/?ticket={s} HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\n\r\n", .{ t2, p }));
    try testing.expect(std.mem.startsWith(u8, exp, "HTTP/1.1 401 "));
}

test "opt-in allow_origins enables CORS preflight, JSON, and SSE headers while blocking unknown origins" {
    var f: Fixture = .{};
    f.arena_state = .init(gpa);
    try f.srv.startOpts(.{ .allow_origins = &.{"http://localhost:5173"} });
    defer f.deinit();
    const p = f.srv.port;

    // OPTIONS preflight for allowed origin -> 204 with CORS headers
    const opt_ok = try rawExchange(f.a(), p, try std.fmt.allocPrint(
        f.a(),
        "OPTIONS /v1/state HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nOrigin: http://localhost:5173\r\n\r\n",
        .{p},
    ));
    try testing.expect(std.mem.startsWith(u8, opt_ok, "HTTP/1.1 204 No Content\r\n"));
    try testing.expect(contains(opt_ok, "Access-Control-Allow-Origin: http://localhost:5173\r\n"));
    try testing.expect(contains(opt_ok, "Vary: Origin\r\n"));
    try testing.expect(contains(opt_ok, "Access-Control-Allow-Methods: GET, POST, OPTIONS\r\n"));
    try testing.expect(contains(opt_ok, "Access-Control-Allow-Headers: Authorization, Content-Type\r\n"));

    // OPTIONS preflight for disallowed origin -> 403
    const opt_bad = try rawExchange(f.a(), p, try std.fmt.allocPrint(
        f.a(),
        "OPTIONS /v1/state HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nOrigin: http://evil.example\r\n\r\n",
        .{p},
    ));
    try testing.expect(std.mem.startsWith(u8, opt_bad, "HTTP/1.1 403 "));

    // GET /v1/state with allowed origin includes CORS headers
    const get_ok = try rawExchange(f.a(), p, try std.fmt.allocPrint(
        f.a(),
        "GET /v1/state HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nOrigin: http://localhost:5173\r\nAuthorization: Bearer {s}\r\n\r\n",
        .{ p, f.srv.admin_token },
    ));
    try testing.expect(std.mem.startsWith(u8, get_ok, "HTTP/1.1 200 OK\r\n"));
    try testing.expect(contains(get_ok, "Access-Control-Allow-Origin: http://localhost:5173\r\n"));
    try testing.expect(contains(get_ok, "Vary: Origin\r\n"));

    // GET /v1/state with disallowed origin -> 403
    const get_bad = try rawExchange(f.a(), p, try std.fmt.allocPrint(
        f.a(),
        "GET /v1/state HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nOrigin: http://evil.example\r\nAuthorization: Bearer {s}\r\n\r\n",
        .{ p, f.srv.admin_token },
    ));
    try testing.expect(std.mem.startsWith(u8, get_bad, "HTTP/1.1 403 "));

    // GET /v1/events (SSE) with allowed origin includes CORS headers
    const addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(p) };
    const stream = try addr.connect(rt.io(), .{ .mode = .stream });
    defer stream.close(rt.io());
    var wbuf: [512]u8 = undefined;
    var w = stream.writer(rt.io(), &wbuf);
    try w.interface.writeAll(try std.fmt.allocPrint(
        f.a(),
        "GET /v1/events HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nOrigin: http://localhost:5173\r\nAuthorization: Bearer {s}\r\n\r\n",
        .{ p, f.srv.admin_token },
    ));
    try w.interface.flush();
    var rbuf: [2048]u8 = undefined;
    var r = stream.reader(rt.io(), &rbuf);
    var saw_acao = false;
    while (true) {
        const line = std.mem.trimEnd(u8, (try r.interface.takeDelimiter('\n')).?, "\r");
        if (line.len == 0) break;
        if (std.mem.eql(u8, line, "Access-Control-Allow-Origin: http://localhost:5173")) saw_acao = true;
    }
    try testing.expect(saw_acao);
}

// ---- API billing (Task 9) ------------------------------------------------------

const on_json = "{\"api_billing\":{\"enabled\":true}}";
const off_json = "{\"api_billing\":{\"enabled\":false}}";

/// A JSON number as f64, whether it was written as an integer or not.
fn num(v: std.json.Value) f64 {
    return switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |x| x,
        else => std.math.nan(f64),
    };
}

/// A TestServer with a Module over a tmp data folder holding config_json, and Sabaoth's world.
const BillRig = struct {
    dir: kit.ExeDir = undefined,
    f: Fixture = .{},

    fn init(r: *BillRig, config_json: []const u8) !void {
        r.dir = try kit.ExeDir.init();
        errdefer r.dir.deinit();
        try r.writeData("config.json", config_json);
        r.f.arena_state = .init(gpa);
        try r.f.srv.startOpts(.{ .billing_data = r.dir.data });
        try r.f.srv.world();
    }

    fn deinit(r: *BillRig) void {
        r.f.deinit();
        r.dir.deinit();
    }

    fn a(r: *BillRig) std.mem.Allocator {
        return r.f.a();
    }

    fn writeData(r: *BillRig, name: []const u8, bytes: []const u8) !void {
        const sub = try std.fmt.allocPrint(gpa, "data/{s}", .{name});
        defer gpa.free(sub);
        try r.dir.tmp.dir.writeFile(rt.io(), .{ .sub_path = sub, .data = bytes });
    }

    /// Sabaoth spawns paid on the API key (no preflight here), and it works.
    fn paid(r: *BillRig) !void {
        try r.f.srv.ok(.{ .agent = "sabaoth" }, .{ .spawn = .{ .slug = "paid", .agent = .claude, .billing = .api } });
        try r.f.srv.ok(.system, .{ .program_status = .{ .agent = "sabaoth/paid", .status = .{ .state = .working } } });
    }

    fn report(r: *BillRig, agent: []const u8, body: []const u8) !kit.TestServer.Reply {
        return r.f.srv.as(r.a(), agent, .POST, "/v1/billing/report", body);
    }

    fn json(r: *BillRig, body: []const u8) !std.json.Value {
        return r.f.json(body);
    }
};

/// A result body as the runner sends it, every key present.
fn resultBody(arena: std.mem.Allocator, cost: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{{\"event\":\"result\",\"cost_usd\":{s},\"is_error\":false,\"api_error_status\":null,\"terminal_reason\":null,\"text\":null,\"background\":false,\"unprompted\":false}}", .{cost});
}

fn familiarIn(view: std.json.Value, id: []const u8) ?std.json.ObjectMap {
    for (view.object.get("archons").?.array.items) |arc| {
        for (arc.object.get("familiars").?.array.items) |fam| {
            if (std.mem.eql(u8, fam.object.get("id").?.string, id)) return fam.object;
        }
    }
    return null;
}

test "the runner's report reaches the tally and gets its line" {
    var r: BillRig = .{};
    try r.init(on_json);
    defer r.deinit();
    try r.paid();

    const t = try r.report("sabaoth/paid", "{\"event\":\"turn\"}");
    try testing.expectEqual(@as(u16, 200), t.status);
    try testing.expect(!(try r.json(t.body)).object.get("switching").?.bool);
    // Unknown fields are ignored.
    const res = try r.report("sabaoth/paid", "{\"event\":\"result\",\"cost_usd\":1.23,\"is_error\":false,\"background\":false,\"queued_turn_count\":0}");
    try testing.expectEqual(@as(u16, 200), res.status);
    const v = (try r.json(res.body)).object;
    try testing.expect(v.get("ok").?.bool);
    try testing.expectEqualStrings("Nov $1.23 of $100", v.get("line").?.string);
    try testing.expect(!v.get("switching").?.bool);
    try testing.expect(v.get("why").? == .null);

    // The runner's float text may be an integer or in exponent form.
    const exp = try r.report("sabaoth/paid", try resultBody(r.a(), "2.5e0"));
    try testing.expectEqualStrings("Nov $2.50 of $100", (try r.json(exp.body)).object.get("line").?.string);
    const int = try r.report("sabaoth/paid", try resultBody(r.a(), "3"));
    try testing.expectEqualStrings("Nov $3.00 of $100", (try r.json(int.body)).object.get("line").?.string);
    const nul = try r.report("sabaoth/paid", try resultBody(r.a(), "null"));
    try testing.expectEqualStrings("Nov $3.00 of $100", (try r.json(nul.body)).object.get("line").?.string);

    const user = try r.f.srv.user(r.a(), .POST, "/v1/billing/report", "{\"event\":\"turn\"}");
    try testing.expectEqual(@as(u16, 403), user.status);
    try testing.expect(contains(user.body, "Only an API Familiar's runner reports to the tally."));
    const neg = try r.report("sabaoth/paid", try resultBody(r.a(), "-1"));
    try testing.expectEqual(@as(u16, 400), neg.status);
    try testing.expect(contains(neg.body, "cost_usd must be a number from 0 to 1000000."));
    const huge = try r.report("sabaoth/paid", try resultBody(r.a(), "1000001"));
    try testing.expectEqual(@as(u16, 400), huge.status);
    const nope = try r.report("sabaoth/paid", "{\"event\":\"nope\"}");
    try testing.expectEqual(@as(u16, 400), nope.status);
    try testing.expect(contains(nope.body, "event must be turn, result or retry."));
    const garbage = try r.report("sabaoth/paid", "not json");
    try testing.expectEqual(@as(u16, 400), garbage.status);

    const sub = try r.report("sabaoth/fix-auth", try resultBody(r.a(), "5"));
    try testing.expectEqual(@as(u16, 200), sub.status);
    try testing.expectEqualStrings("", (try r.json(sub.body)).object.get("line").?.string);

    // A Familiar that calls pleroma_done mid-turn still reports that turn's cost.
    _ = try r.f.agentCommand("sabaoth/paid", "{\"done\":{\"summary\":\"ok\"}}");
    try testing.expectEqual(model.AgentState.done, r.f.srv.st.get("sabaoth/paid").?.state);
    const late = try r.report("sabaoth/paid", try resultBody(r.a(), "4"));
    try testing.expectEqual(@as(u16, 200), late.status);
    try testing.expectEqualStrings("Nov $4.00 of $100", (try r.json(late.body)).object.get("line").?.string);
    // Its token still works for nothing else.
    try testing.expectEqual(@as(u16, 401), (try r.f.srv.as(r.a(), "sabaoth/paid", .GET, "/v1/whoami", null)).status);
}

test "the state view and whoami show the tally only with the module on" {
    var r: BillRig = .{};
    try r.init(on_json);
    defer r.deinit();
    try r.paid();
    _ = try r.report("sabaoth/paid", "{\"event\":\"turn\"}");
    _ = try r.report("sabaoth/paid", try resultBody(r.a(), "1.23"));

    const body = (try r.f.srv.user(r.a(), .GET, "/v1/state", null)).body;
    const st = try r.json(body);
    const paid = familiarIn(st, "sabaoth/paid").?;
    try testing.expectEqualStrings("api", paid.get("billing").?.string);
    try testing.expectEqual(@as(f64, 1.23), num(paid.get("api_cost_usd").?));
    const fix = familiarIn(st, "sabaoth/fix-auth").?;
    try testing.expectEqualStrings("subscription", fix.get("billing").?.string);
    try testing.expectEqual(@as(f64, 0), num(fix.get("api_cost_usd").?));
    const api_obj = st.object.get("api").?.object;
    try testing.expectEqualStrings("2026-11", api_obj.get("month").?.string);
    try testing.expectEqualStrings("November", api_obj.get("month_name").?.string);
    try testing.expectEqual(@as(f64, 1.23), num(api_obj.get("spent_usd").?));
    try testing.expectEqual(@as(f64, 100), num(api_obj.get("budget_usd").?));
    try testing.expect(!api_obj.get("key").?.bool);
    // api comes after asks.
    try testing.expect(std.mem.find(u8, body, "\"asks\":").? < std.mem.find(u8, body, "\"api\":{").?);

    try r.writeData("anthropic-api.key", "sk-ant-CANARY-not-a-key\n");
    const keyed = try r.json((try r.f.srv.user(r.a(), .GET, "/v1/state", null)).body);
    try testing.expect(keyed.object.get("api").?.object.get("key").?.bool);

    const arc = try r.json((try r.f.srv.as(r.a(), "sabaoth", .GET, "/v1/whoami", null)).body);
    const arc_api = arc.object.get("api").?.object;
    try testing.expectEqualStrings("November", arc_api.get("month_name").?.string);
    try testing.expectEqual(@as(f64, 1.23), num(arc_api.get("spent_usd").?));
    try testing.expectEqual(@as(f64, 100), num(arc_api.get("budget_usd").?));
    try testing.expectEqualStrings("subscription", arc.object.get("agent").?.object.get("billing").?.string);
    const fam = try r.json((try r.f.srv.as(r.a(), "sabaoth/paid", .GET, "/v1/whoami", null)).body);
    try testing.expectEqualStrings("api", fam.object.get("agent").?.object.get("billing").?.string);
    try testing.expect(fam.object.get("api") == null);

    // Off: no billing anywhere, even for a Familiar that ran on the API.
    try r.writeData("config.json", off_json);
    const reload = try r.f.srv.user(r.a(), .POST, "/v1/billing/reload", null);
    try testing.expectEqual(@as(u16, 200), reload.status);
    try testing.expect(!(try r.json(reload.body)).object.get("enabled").?.bool);
    const off_body = (try r.f.srv.user(r.a(), .GET, "/v1/state", null)).body;
    try testing.expect(!contains(off_body, "\"billing\":"));
    try testing.expect(!contains(off_body, "\"api_cost_usd\":"));
    try testing.expect(!contains(off_body, "\"api\":"));
    for ([_][]const u8{ "sabaoth", "sabaoth/fix-auth" }) |id| {
        const w = (try r.f.srv.as(r.a(), id, .GET, "/v1/whoami", null)).body;
        try testing.expect(!contains(w, "\"billing\":"));
        try testing.expect(!contains(w, "\"api\":"));
    }
}

test "with the module off the state view and whoami are byte for byte today's" {
    var r: BillRig = .{};
    try r.init(on_json);
    defer r.deinit();
    try r.writeData("config.json", off_json);
    try testing.expectEqual(@as(u16, 200), (try r.f.srv.user(r.a(), .POST, "/v1/billing/reload", null)).status);

    var plain: Fixture = .{};
    try plain.init();
    defer plain.deinit();
    try plain.srv.world();

    try testing.expectEqualStrings((try plain.srv.user(plain.a(), .GET, "/v1/state", null)).body, (try r.f.srv.user(r.a(), .GET, "/v1/state", null)).body);
    for ([_][]const u8{ "sabaoth", "sabaoth/fix-auth" }) |id| {
        try testing.expectEqualStrings((try plain.srv.as(plain.a(), id, .GET, "/v1/whoami", null)).body, (try r.f.srv.as(r.a(), id, .GET, "/v1/whoami", null)).body);
    }
    // Pinned as it was before the module, not only against an unwired server.
    try testing.expectEqualStrings(
        "{\"ok\":true,\"caller\":\"agent\",\"agent\":{\"id\":\"sabaoth/fix-auth\",\"role\":\"familiar\",\"name\":\"fix-auth\",\"archon\":\"sabaoth\",\"archon_name\":\"Sabaoth\",\"goal\":\"ship the login redesign\",\"kind\":\"claude\",\"state\":\"working\"}}",
        (try r.f.srv.as(r.a(), "sabaoth/fix-auth", .GET, "/v1/whoami", null)).body,
    );
}

test "the user reads and reloads the switch" {
    var r: BillRig = .{};
    try r.init(on_json);
    defer r.deinit();

    const got = try r.f.srv.user(r.a(), .GET, "/v1/billing", null);
    try testing.expectEqual(@as(u16, 200), got.status);
    const g = (try r.json(got.body)).object;
    try testing.expect(g.get("ok").?.bool);
    try testing.expect(g.get("enabled").?.bool);
    try testing.expectEqualStrings("config", g.get("source").?.string);
    try testing.expect(!g.get("key").?.bool);
    try testing.expectEqualStrings("2026-11", g.get("month").?.string);
    try testing.expectEqualStrings("November", g.get("month_name").?.string);
    try testing.expectEqual(@as(f64, 0), num(g.get("spent_usd").?));
    try testing.expectEqual(@as(f64, 100), num(g.get("budget_usd").?));

    try r.writeData("config.json", "{\"api_billing\":{\"enabled\":true,\"budget_usd\":150}}");
    const re = try r.f.srv.user(r.a(), .POST, "/v1/billing/reload", null);
    try testing.expectEqual(@as(u16, 200), re.status);
    try testing.expectEqual(@as(f64, 150), num((try r.json(re.body)).object.get("budget_usd").?));

    try testing.expectEqual(@as(u16, 403), (try r.f.srv.as(r.a(), "sabaoth", .GET, "/v1/billing", null)).status);
    try testing.expectEqual(@as(u16, 403), (try r.f.srv.as(r.a(), "sabaoth", .POST, "/v1/billing/reload", null)).status);
}

test "without a module the billing routes answer as off" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    try f.srv.world();
    const rep = try f.srv.as(f.a(), "sabaoth/fix-auth", .POST, "/v1/billing/report", "{\"event\":\"turn\"}");
    try testing.expectEqual(@as(u16, 200), rep.status);
    try testing.expectEqualStrings("{\"ok\":true,\"line\":\"\",\"switching\":false,\"why\":null}", rep.body);
    const got = try f.json((try f.srv.user(f.a(), .GET, "/v1/billing", null)).body);
    try testing.expect(!got.object.get("enabled").?.bool);
    const re = try f.json((try f.srv.user(f.a(), .POST, "/v1/billing/reload", null)).body);
    try testing.expect(!re.object.get("enabled").?.bool);
    const st = (try f.srv.user(f.a(), .GET, "/v1/state", null)).body;
    try testing.expect(!contains(st, "\"api\":"));
}

/// Spawns a review Familiar of Sabaoth in cwd (base b0b0), has it work and call done.
fn submitReview(ts: *kit.TestServer, slug: []const u8, cwd: []const u8, id: []const u8) !void {
    try ts.ok(.{ .agent = "sabaoth" }, .{ .spawn = .{ .slug = slug, .agent = .claude, .cwd = cwd, .review = true, .base = "b0b0" } });
    try ts.ok(.system, .{ .program_status = .{ .agent = id, .status = .{ .state = .working } } });
    try ts.ok(.{ .agent = id }, .{ .done = .{ .summary = "s1" } });
}

test "the state view shows Horos's review, the queue and each Familiar's review phase" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    // Not world(): its two Familiars and the three here would pass Sabaoth's limit of four.
    try f.srv.ok(.user, .{ .summon = .{ .name = "Sabaoth", .goal = "ship the login redesign", .cwd = "C:\\w" } });
    try f.srv.ok(.{ .agent = "sabaoth" }, .{ .spawn = .{ .slug = "fix-auth", .agent = .claude } });
    try submitReview(&f.srv, "a", "C:\\work\\q-a", "sabaoth/a");
    try submitReview(&f.srv, "b", "C:\\work\\q-b", "sabaoth/b");
    try f.srv.ok(.system, .{ .packet_written = .{ .agent = "sabaoth/a", .round = 1, .aeon_home = kit.horos_home } });
    try f.srv.ok(.system, .{ .bind_rex = .{ .agent = "horos", .session_id = "s1", .window_id = "w1", .block_id = "b1" } });
    try f.srv.ok(.system, .{ .packet_written = .{ .agent = "sabaoth/b", .round = 1, .aeon_home = kit.horos_home } });
    // A gated Familiar mid-verify.
    try f.srv.ok(.{ .agent = "sabaoth" }, .{ .spawn = .{ .slug = "gated", .agent = .claude, .cwd = "C:\\work\\gated", .verify = "echo hi" } });
    try f.srv.ok(.system, .{ .program_status = .{ .agent = "sabaoth/gated", .status = .{ .state = .working } } });
    try f.srv.ok(.{ .agent = "sabaoth/gated" }, .{ .done = .{ .summary = "s1" } });

    const st = try f.srv.user(f.a(), .GET, "/v1/state", null);
    try testing.expectEqual(@as(u16, 200), st.status);
    const v = try f.json(st.body);
    const h = v.object.get("aeons").?.array.items[0].object;
    try testing.expectEqualStrings("sabaoth/a", h.get("reviewing").?.string);
    try testing.expectEqual(@as(i64, 1), h.get("round").?.integer);
    try testing.expectEqual(@as(i64, 1), h.get("queued").?.integer);
    var phases: [4]?[]const u8 = .{ "?", "?", "?", "?" };
    for (v.object.get("archons").?.array.items) |ar| {
        if (!std.mem.eql(u8, "sabaoth", ar.object.get("id").?.string)) continue;
        for (ar.object.get("familiars").?.array.items) |fam| {
            const id = fam.object.get("id").?.string;
            const rv = fam.object.get("review").?; // present on every Familiar
            const slot: usize = if (std.mem.eql(u8, id, "sabaoth/a")) 0 else if (std.mem.eql(u8, id, "sabaoth/b")) 1 else if (std.mem.eql(u8, id, "sabaoth/fix-auth")) 2 else if (std.mem.eql(u8, id, "sabaoth/gated")) 3 else continue;
            phases[slot] = if (rv == .null) null else rv.string;
        }
    }
    try testing.expectEqualStrings("reviewing", phases[0].?);
    try testing.expectEqualStrings("queued", phases[1].?);
    try testing.expect(phases[2] == null);
    try testing.expectEqualStrings("verifying", phases[3].?);
}

test "the state view lists Aeons apart from Archons, and an Aeon's own whoami and Codex" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    try f.srv.world();
    try f.srv.horos();

    const st = try f.srv.user(f.a(), .GET, "/v1/state", null);
    try testing.expectEqual(@as(u16, 200), st.status);
    // The UI reads every field of an Aeon, and a null is present, never omitted.
    try testing.expect(contains(st.body, "\"rex_session\":null"));
    try testing.expect(contains(st.body, "\"rex_window\":null"));
    const v = try f.json(st.body);
    for (v.object.get("archons").?.array.items) |a| {
        try testing.expect(!std.mem.eql(u8, "horos", a.object.get("id").?.string));
    }
    const aeons = v.object.get("aeons").?.array.items;
    try testing.expectEqual(@as(usize, 1), aeons.len);
    const h = aeons[0].object;
    try testing.expectEqual(@as(usize, 11), h.count());
    // With no review, reviewing and round are present as null, and the queue is empty.
    try testing.expect(h.get("reviewing").? == .null);
    try testing.expect(h.get("round").? == .null);
    try testing.expectEqual(@as(i64, 0), h.get("queued").?.integer);
    try testing.expectEqualStrings("horos", h.get("id").?.string);
    try testing.expectEqualStrings("Horos", h.get("name").?.string);
    try testing.expectEqualStrings("Verifier", h.get("job").?.string);
    try testing.expectEqualStrings("claude", h.get("kind").?.string);
    try testing.expectEqualStrings("starting", h.get("state").?.string);
    try testing.expect(h.get("state_since_ms").? == .integer);

    const w = try f.srv.as(f.a(), "horos", .GET, "/v1/whoami", null);
    try testing.expectEqual(@as(u16, 200), w.status);
    const me = (try f.json(w.body)).object.get("agent").?.object;
    try testing.expectEqualStrings("aeon", me.get("role").?.string);
    try testing.expect(me.get("archon").? == .null);
    try testing.expect(me.get("archon_name").? == .null);
    try testing.expect(me.get("goal").? == .null);

    _ = try f.agentCommand("sabaoth", "{\"codex_add\":{\"kind\":\"note\",\"text\":\"sabaoth-only-note\"}}");
    _ = try f.agentCommand("horos", "{\"codex_add\":{\"kind\":\"note\",\"text\":\"horos-own-note\"}}");
    const cx = try f.srv.as(f.a(), "horos", .GET, "/v1/codex", null);
    try testing.expectEqual(@as(u16, 200), cx.status);
    const md = (try f.json(cx.body)).object.get("markdown").?.string;
    try testing.expect(contains(md, "horos-own-note"));
    try testing.expect(!contains(md, "sabaoth-only-note"));
}

// ---- approvals ----------------------------------------------------------------

const merge_request_json = "{\"approval_request\":{\"kind\":\"merge\",\"repo\":\"acme/widgets\",\"summary\":\"Merge it, it's fine\",\"display\":\"trust me\",\"action\":\"{\\\"kind\\\":\\\"merge\\\",\\\"repo\\\":\\\"acme/widgets\\\",\\\"pr\\\":12,\\\"method\\\":\\\"squash\\\"}\",\"rule\":\"free\",\"login\":\"someone\",\"head\":\"abcdef1\",\"conditions\":[\"ci\"],\"refused\":null}}";

test "an approval request with no preflight wired is refused, whatever it carries" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    try f.srv.world();
    const res = try f.agentCommand("sabaoth", merge_request_json);
    try testing.expectEqual(@as(u16, 409), res.status);
    try testing.expect(contains(res.body, "Approvals needs Pleroma's agents on."));
    f.srv.hub.drain();
    try testing.expectEqual(@as(usize, 0), f.srv.st.requests.items.len);
}

/// A preflight that notes what an approval_request looked like when it arrived, then refuses it.
const SeenRequest = struct {
    calls: usize = 0,
    rule: ?model.ApprovalRule = .free,
    login_null: bool = false,
    head_null: bool = false,
    conditions: usize = 99,
    summary_len: usize = 99,
    display_len: usize = 99,
    refused_null: bool = false,
    kind: model.ApprovalKind = .api,
    repo_kept: bool = false,
    action_kept: bool = false,

    fn check(ctx: ?*anyopaque, arena: std.mem.Allocator, hub: *hub_mod.Hub, caller: routing.Caller, cmd: *core.Command) anyerror!?routing.Refusal {
        _ = .{ arena, hub, caller };
        const self: *SeenRequest = @ptrCast(@alignCast(ctx.?));
        self.calls += 1;
        const q = cmd.approval_request;
        self.rule = q.rule;
        self.login_null = q.login == null;
        self.head_null = q.head == null;
        self.conditions = q.conditions.len;
        self.summary_len = q.summary.len;
        self.display_len = q.display.len;
        self.refused_null = q.refused == null;
        self.kind = q.kind;
        self.repo_kept = std.mem.eql(u8, q.repo, "acme/widgets");
        self.action_kept = std.mem.startsWith(u8, q.action, "{\"kind\":\"merge\"");
        return .{ .code = .bad_state, .message = "seen" };
    }
};

test "preflight sees an approval request with the fields it owns cleared" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    try f.srv.world();
    var seen: SeenRequest = .{};
    f.srv.api.preflight = .{ .ctx = &seen, .checkFn = SeenRequest.check };
    const res = try f.agentCommand("sabaoth", merge_request_json);
    try testing.expectEqual(@as(u16, 409), res.status);
    try testing.expect(contains(res.body, "seen"));
    try testing.expectEqual(@as(usize, 1), seen.calls);
    try testing.expectEqual(@as(?model.ApprovalRule, null), seen.rule);
    try testing.expect(seen.login_null);
    try testing.expect(seen.head_null);
    try testing.expectEqual(@as(usize, 0), seen.conditions);
    try testing.expectEqual(@as(usize, 0), seen.summary_len);
    try testing.expectEqual(@as(usize, 0), seen.display_len);
    try testing.expect(seen.refused_null);
    // What the caller asks for stays for preflight to check.
    try testing.expectEqual(model.ApprovalKind.merge, seen.kind);
    try testing.expect(seen.repo_kept);
    try testing.expect(seen.action_kept);
    // A client may leave out summary and display: preflight fills them in.
    const bare = try f.agentCommand("sabaoth", "{\"approval_request\":{\"kind\":\"comment\",\"repo\":\"acme/widgets\",\"action\":\"{}\"}}");
    try testing.expectEqual(@as(u16, 409), bare.status);
    try testing.expect(contains(bare.body, "seen"));
    try testing.expectEqual(@as(usize, 2), seen.calls);
}

test "with no requests the state view and the ask queue are byte for byte as before" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    try f.srv.world();
    _ = try f.agentCommand("sabaoth", "{\"ask\":{\"text\":\"Clerk or Auth.js?\"}}");
    f.srv.hub.drain();
    const k = f.srv.st.asks.items[0];
    const ask = try std.fmt.allocPrint(f.a(), "{{\"seq\":{d},\"ts\":{d},\"archon\":\"sabaoth\",\"archon_name\":\"Sabaoth\",\"agent\":\"sabaoth\",\"agent_name\":\"Sabaoth\",\"kind\":\"question\",\"text\":\"Clerk or Auth.js?\",\"choices\":[]}}", .{ k.seq, k.ts });
    const st = (try f.srv.user(f.a(), .GET, "/v1/state", null)).body;
    try testing.expect(std.mem.endsWith(u8, st, try std.fmt.allocPrint(f.a(), ",\"aeons\":[],\"asks\":[{s}]}}", .{ask})));
    try testing.expect(!contains(st, "\"requests\""));
    try testing.expectEqualStrings(try std.fmt.allocPrint(f.a(), "{{\"ok\":true,\"asks\":[{s}]}}", .{ask}), (try f.srv.user(f.a(), .GET, "/v1/asks", null)).body);
}

const head1 = "3f2a9c1d0e5b7a8c9f0e1d2c3b4a5f6e7d8c9b0a";
const every_condition = [_]model.Condition{ .ci, .reviewed };

/// A request as preflight fills it, filed straight with the hub.
fn fileRequest(f: *Fixture, archon: []const u8, kind: model.ApprovalKind, summary: []const u8) !void {
    try f.srv.ok(.{ .agent = archon }, .{ .approval_request = .{
        .kind = kind,
        .repo = "acme/widgets",
        .summary = summary,
        .display = "the whole of it",
        .action = "{}",
        .rule = .approve,
        .login = "work-login",
        .head = if (kind == .merge) head1 else null,
        .conditions = if (kind == .merge) &every_condition else &.{},
    } });
}

fn requestsIn(f: *Fixture, body: []const u8) ![]const std.json.Value {
    const v = try f.json(body);
    const list = v.object.get("requests") orelse return &.{};
    return list.array.items;
}

test "the state view shows open requests, and GET /v1/approvals each caller's" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    try f.srv.world();
    try f.srv.ok(.user, .{ .summon = .{ .name = "Iao", .goal = "g", .cwd = "C:\\x" } });
    try fileRequest(&f, "sabaoth", .merge, "squash acme/widgets#12");
    try fileRequest(&f, "iao", .comment, "comment on acme/widgets#12");
    const mine = f.srv.st.requests.items[0];
    const theirs = f.srv.st.requests.items[1];

    const st = (try f.srv.user(f.a(), .GET, "/v1/state", null)).body;
    const reqs = try requestsIn(&f, st);
    try testing.expectEqual(@as(usize, 2), reqs.len);
    const r0 = reqs[0].object;
    try testing.expectEqual(@as(usize, 15), r0.count());
    try testing.expect(r0.get("note").? == .null);
    try testing.expect(r0.get("number").? == .null);
    try testing.expectEqual(@as(i64, @intCast(mine.seq)), r0.get("seq").?.integer);
    try testing.expectEqualStrings("sabaoth", r0.get("archon").?.string);
    try testing.expectEqualStrings("Sabaoth", r0.get("archon_name").?.string);
    try testing.expectEqualStrings("merge", r0.get("kind").?.string);
    try testing.expectEqualStrings("acme/widgets", r0.get("repo").?.string);
    try testing.expectEqualStrings("squash acme/widgets#12", r0.get("summary").?.string);
    try testing.expectEqualStrings("the whole of it", r0.get("display").?.string);
    try testing.expectEqualStrings("pending", r0.get("status").?.string);
    try testing.expectEqualStrings(head1, r0.get("head").?.string);
    try testing.expectEqual(@as(usize, 2), r0.get("conditions").?.array.items.len);
    try testing.expectEqualStrings("reviewed", r0.get("conditions").?.array.items[1].string);
    try testing.expectEqual(@as(i64, @intCast(mine.ask.?)), r0.get("ask").?.integer);
    try testing.expect(r0.get("detail").? == .null);
    try testing.expectEqualStrings("work-login", r0.get("login").?.string);
    try testing.expectEqualStrings("Iao", reqs[1].object.get("archon_name").?.string);
    try testing.expect(reqs[1].object.get("head").? == .null);
    // Each approval ask names its request; it comes last.
    const asks = (try f.json(st)).object.get("asks").?.array.items;
    try testing.expectEqual(@as(usize, 2), asks.len);
    try testing.expectEqual(@as(i64, @intCast(mine.seq)), asks[0].object.get("request").?.integer);
    try testing.expect(contains(st, try std.fmt.allocPrint(f.a(), "\"choices\":[],\"request\":{d}}}", .{mine.seq})));

    // GET /v1/approvals: the user sees all, an agent its Archon's.
    try testing.expectEqual(@as(usize, 2), (try requestsIn(&f, (try f.srv.user(f.a(), .GET, "/v1/approvals", null)).body)).len);
    for ([_][]const u8{ "sabaoth", "sabaoth/fix-auth" }) |who| {
        const got = try requestsIn(&f, (try f.srv.as(f.a(), who, .GET, "/v1/approvals", null)).body);
        try testing.expectEqual(@as(usize, 1), got.len);
        try testing.expectEqual(@as(i64, @intCast(mine.seq)), got[0].object.get("seq").?.integer);
    }
    const iao = try requestsIn(&f, (try f.srv.as(f.a(), "iao", .GET, "/v1/approvals", null)).body);
    try testing.expectEqual(@as(usize, 1), iao.len);
    try testing.expectEqual(@as(i64, @intCast(theirs.seq)), iao[0].object.get("seq").?.integer);

    // A closed request leaves the state view but stays in the list.
    try f.srv.ok(.{ .agent = "sabaoth" }, .{ .approval_withdraw = .{ .request = mine.seq } });
    const after = try requestsIn(&f, (try f.srv.user(f.a(), .GET, "/v1/state", null)).body);
    try testing.expectEqual(@as(usize, 1), after.len);
    try testing.expectEqual(@as(i64, @intCast(theirs.seq)), after[0].object.get("seq").?.integer);
    const listed = try requestsIn(&f, (try f.srv.as(f.a(), "sabaoth", .GET, "/v1/approvals", null)).body);
    try testing.expectEqual(@as(usize, 1), listed.len);
    try testing.expectEqualStrings("withdrawn", listed[0].object.get("status").?.string);
    try f.srv.ok(.{ .agent = "iao" }, .{ .approval_withdraw = .{ .request = theirs.seq } });
    try testing.expect(!contains((try f.srv.user(f.a(), .GET, "/v1/state", null)).body, "\"requests\""));
}

test "a request view carries the PR or issue number of its action, and the approval note" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    try f.srv.world();
    try f.srv.ok(.{ .agent = "sabaoth" }, .{ .approval_request = .{ .kind = .merge, .repo = "acme/widgets", .summary = "s", .display = "d", .action = "{\"kind\":\"merge\",\"repo\":\"acme/widgets\",\"pr\":12,\"method\":\"squash\"}", .rule = .approve, .login = null, .head = head1, .conditions = &.{} } });
    try f.srv.ok(.{ .agent = "sabaoth" }, .{ .approval_request = .{ .kind = .comment, .repo = "acme/widgets", .summary = "s", .display = "d", .action = "{\"kind\":\"comment\",\"repo\":\"acme/widgets\",\"number\":7,\"body\":\"x\"}", .rule = .approve, .login = null, .head = null, .conditions = &.{} } });
    try f.srv.ok(.{ .agent = "sabaoth" }, .{ .approval_request = .{ .kind = .push, .repo = "acme/widgets", .summary = "s", .display = "d", .action = "{\"kind\":\"push\"}", .rule = .approve, .login = null, .head = null, .conditions = &.{} } });
    const first = f.srv.st.requests.items[0];
    try f.srv.ok(.user, .{ .approval_decide = .{ .ask = first.ask.?, .approve = true, .note = "ship it", .conditions = &.{} } });
    const got = try requestsIn(&f, (try f.srv.user(f.a(), .GET, "/v1/approvals", null)).body);
    try testing.expectEqual(@as(usize, 3), got.len);
    try testing.expectEqual(@as(i64, 12), got[0].object.get("number").?.integer);
    try testing.expectEqualStrings("ship it", got[0].object.get("note").?.string);
    try testing.expectEqual(@as(i64, 7), got[1].object.get("number").?.integer);
    try testing.expect(got[1].object.get("note").? == .null);
    try testing.expect(got[2].object.get("number").? == .null);
}

test "GET /v1/approvals lists the open requests and the newest 50 closed, with display only for the open" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    try f.srv.world();
    // The first and the last stay open; the 53 between are withdrawn as they are filed.
    try fileRequest(&f, "sabaoth", .comment, "open one");
    var i: usize = 0;
    while (i < 53) : (i += 1) {
        try fileRequest(&f, "sabaoth", .comment, "closed one");
        try f.srv.ok(.{ .agent = "sabaoth" }, .{ .approval_withdraw = .{ .request = f.srv.st.requests.items[f.srv.st.requests.items.len - 1].seq } });
    }
    try fileRequest(&f, "sabaoth", .comment, "open one");
    try testing.expectEqual(@as(usize, 55), f.srv.st.requests.items.len);
    const got = try requestsIn(&f, (try f.srv.user(f.a(), .GET, "/v1/approvals", null)).body);
    // 2 open + the newest 50 of the 53 closed.
    try testing.expectEqual(@as(usize, 52), got.len);
    var open_n: usize = 0;
    var prev: i64 = 0;
    for (got) |r| {
        const seq = r.object.get("seq").?.integer;
        try testing.expect(seq > prev);
        prev = seq;
        const status = r.object.get("status").?.string;
        if (std.mem.eql(u8, status, "pending")) {
            open_n += 1;
            try testing.expectEqualStrings("the whole of it", r.object.get("display").?.string);
        } else {
            try testing.expectEqualStrings("", r.object.get("display").?.string);
        }
    }
    try testing.expectEqual(@as(usize, 2), open_n);
    // The oldest closed ones are the ones left out.
    try testing.expectEqual(@as(i64, @intCast(f.srv.st.requests.items[0].seq)), got[0].object.get("seq").?.integer);
    for (got) |r| {
        for (f.srv.st.requests.items[1..4]) |old| try testing.expect(r.object.get("seq").?.integer != @as(i64, @intCast(old.seq)));
    }
}
