const std = @import("std");
const testing = std.testing;
const core = @import("../core/core.zig");
const event = @import("../core/event.zig");
const model = @import("../core/model.zig");
const state_mod = @import("../core/state.zig");
const routing = @import("../core/routing.zig");
const log = @import("../log.zig");
const hub_mod = @import("hub.zig");
const Hub = hub_mod.Hub;
const State = state_mod.State;

const gpa = testing.allocator;
const t0: i64 = 1795802460000;

/// Keeps every appended line, encoded; can be told to fail on its nth call.
const RecordingAppender = struct {
    lines: std.ArrayList([]u8) = .empty,
    calls: usize = 0,
    count: usize = 0,
    fail_on: ?usize = null,

    fn appender(self: *RecordingAppender) hub_mod.Appender {
        return .{ .ctx = self, .appendFn = append };
    }

    fn append(ctx: ?*anyopaque, scratch: std.mem.Allocator, lines: []const event.Line) anyerror!void {
        const self: *RecordingAppender = @ptrCast(@alignCast(ctx.?));
        self.calls += 1;
        if (self.fail_on) |n| if (self.calls >= n) return error.NoSpaceLeft;
        for (lines) |l| {
            const bytes = try event.encode(scratch, l);
            try self.lines.append(gpa, try gpa.dupe(u8, bytes));
            self.count += 1;
        }
    }

    fn deinit(self: *RecordingAppender) void {
        for (self.lines.items) |l| gpa.free(l);
        self.lines.deinit(gpa);
    }
};

/// Records each effect's tag; optionally submits a tick on refresh_codex.
const RecordingSink = struct {
    tags: std.ArrayList(std.meta.Tag(core.Effect)) = .empty,
    submit_tick: bool = false,
    ticked: bool = false,

    fn sink(self: *RecordingSink) hub_mod.Sink {
        return .{ .ctx = self, .run = run };
    }

    fn run(ctx: ?*anyopaque, hub: *Hub, effect: core.Effect) void {
        const self: *RecordingSink = @ptrCast(@alignCast(ctx.?));
        self.tags.append(gpa, effect) catch @panic("oom");
        if (self.submit_tick and effect == .refresh_codex and !self.ticked) {
            self.ticked = true;
            var arena_state = std.heap.ArenaAllocator.init(gpa);
            defer arena_state.deinit();
            _ = hub.submit(arena_state.allocator(), .system, .tick) catch {};
        }
    }

    fn deinit(self: *RecordingSink) void {
        self.tags.deinit(gpa);
    }
};

const ManualClock = struct {
    now: std.atomic.Value(i64) = .init(t0),

    fn clock(self: *ManualClock) hub_mod.Clock {
        return .{ .ctx = self, .nowFn = read };
    }

    fn read(ctx: ?*anyopaque) i64 {
        const self: *ManualClock = @ptrCast(@alignCast(ctx.?));
        return self.now.load(.acquire);
    }
};

const Fixture = struct {
    st: State,
    appender: RecordingAppender = .{},
    sink: RecordingSink = .{},
    clock: ManualClock = .{},
    prng: std.Random.DefaultPrng,
    mlog: log.MemoryLog,
    hub: Hub = undefined,

    fn init(f: *Fixture, opts: hub_mod.Options, last_ts: i64) !void {
        f.* = .{ .st = State.init(gpa), .prng = .init(42), .mlog = .init(gpa) };
        f.hub = Hub.init(gpa, &f.st, f.appender.appender(), f.clock.clock(), f.prng.random(), f.mlog.log(), opts, last_ts);
        try f.hub.addSink(f.sink.sink());
        try f.hub.start();
    }

    fn deinit(f: *Fixture) void {
        f.hub.stop();
        f.hub.deinit();
        f.sink.deinit();
        f.appender.deinit();
        f.mlog.deinit();
        f.st.deinit();
    }

    /// Submits with a throwaway arena and expects acceptance.
    fn ok(f: *Fixture, caller: routing.Caller, cmd: core.Command) !void {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        switch (try f.hub.submit(arena_state.allocator(), caller, cmd)) {
            .accepted => {},
            .refused => |r| {
                std.debug.print("refused {t}: {s}\n", .{ r.code, r.message });
                return error.TestUnexpectedResult;
            },
        }
    }

    fn world(f: *Fixture) !void {
        try f.ok(.user, .{ .summon = .{ .name = "Sabaoth", .goal = "g", .cwd = "C:\\w" } });
        try f.ok(.{ .agent = "sabaoth" }, .{ .spawn = .{ .slug = "fix-auth", .agent = .claude } });
        try f.ok(.system, .{ .program_status = .{ .agent = "sabaoth/fix-auth", .status = .{ .state = .working } } });
    }

    fn stateOf(f: *Fixture, id: []const u8) !model.AgentState {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        return f.hub.query(model.AgentState, arena_state.allocator(), id, struct {
            fn get(agent_id: []const u8, _: std.mem.Allocator, st: *const State) anyerror!model.AgentState {
                return st.get(agent_id).?.state;
            }
        }.get);
    }
};

test "a command is in the log before submit returns" {
    var f: Fixture = undefined;
    try f.init(.{ .tick_ms = 0 }, 0);
    defer f.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const r = try f.hub.submit(arena_state.allocator(), .user, .{ .summon = .{ .name = "Sabaoth", .goal = "g", .cwd = "C:\\w" } });
    try testing.expectEqual(@as(usize, 2), f.appender.lines.items.len);
    try testing.expect(std.mem.startsWith(u8, r.accepted.events_json, "[{\"v\":1,\"seq\":1,"));
    try testing.expectEqual(@as(u64, 2), f.hub.seq());
    f.hub.drain();
    try testing.expectEqualSlices(std.meta.Tag(core.Effect), &.{ .create_session, .launch, .refresh_codex }, f.sink.tags.items);
}

test "a command's effects are queued even when encoding its reply fails" {
    var f: Fixture = undefined;
    try f.init(.{ .tick_ms = 0 }, 0);
    defer f.deinit();
    var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    var arena_state = std.heap.ArenaAllocator.init(failing.allocator());
    defer arena_state.deinit();
    try testing.expectError(error.OutOfMemory, f.hub.submit(arena_state.allocator(), .user, .{ .summon = .{ .name = "Sabaoth", .goal = "g", .cwd = "C:\\w" } }));
    // The command is in the log, so its effects must run.
    try testing.expectEqual(@as(usize, 2), f.appender.lines.items.len);
    f.hub.drain();
    try testing.expectEqualSlices(std.meta.Tag(core.Effect), &.{ .create_session, .launch, .refresh_codex }, f.sink.tags.items);
}

test "effects keep their order across commands" {
    var f: Fixture = undefined;
    try f.init(.{ .tick_ms = 0 }, 0);
    defer f.deinit();
    try f.world();
    try f.ok(.{ .agent = "sabaoth/fix-auth" }, .{ .send = .{ .to = "archon", .text = "hi" } });
    f.hub.drain();
    try testing.expectEqualSlices(std.meta.Tag(core.Effect), &.{
        .create_session, .launch, .refresh_codex, // summon
        .launch, .refresh_codex, // spawn
        .set_title, .refresh_codex, // program_status
        .notify_mail, // send
    }, f.sink.tags.items);
}

test "a refusal is copied and appends nothing" {
    var f: Fixture = undefined;
    try f.init(.{ .tick_ms = 0 }, 0);
    defer f.deinit();
    try f.world();
    const before = f.appender.lines.items.len;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const r = try f.hub.submit(arena_state.allocator(), .user, .{ .send = .{ .to = "sabaoth", .text = "x" } });
    try testing.expectEqual(routing.Code.forbidden, r.refused.code);
    try testing.expect(std.mem.find(u8, r.refused.message, "Answer in the Archon's chat") != null);
    try testing.expectEqual(before, f.appender.lines.items.len);
}

test "a failed append makes the hub fatal" {
    var f: Fixture = undefined;
    try f.init(.{ .tick_ms = 0 }, 0);
    defer f.deinit();
    f.appender.fail_on = 2;
    try f.ok(.user, .{ .summon = .{ .name = "Sabaoth", .goal = "g", .cwd = "C:\\w" } });
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try testing.expectError(error.Unavailable, f.hub.submit(a, .user, .{ .summon = .{ .name = "Iao", .goal = "g", .cwd = "C:\\w" } }));
    try testing.expect(f.hub.isFatal());
    try testing.expectError(error.Unavailable, f.hub.submit(a, .user, .{ .summon = .{ .name = "Horaios", .goal = "g", .cwd = "C:\\w" } }));
    try testing.expect(f.mlog.contains("fatal: the event log can't be written"));
    try testing.expectError(error.Unavailable, f.stateOf("sabaoth"));
    try testing.expectError(error.Unavailable, f.hub.hook(a, "sabaoth", .claude, .post_tool, .{ .object = .empty }));
}

test "time never goes back" {
    var f: Fixture = undefined;
    try f.init(.{ .tick_ms = 0 }, 0);
    defer f.deinit();
    f.clock.now.store(t0 + 5000, .release);
    try f.ok(.user, .{ .summon = .{ .name = "Sabaoth", .goal = "g", .cwd = "C:\\w" } });
    f.clock.now.store(t0, .release);
    try f.ok(.user, .{ .summon = .{ .name = "Iao", .goal = "g", .cwd = "C:\\w" } });
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const last = try event.decode(arena_state.allocator(), f.appender.lines.items[f.appender.lines.items.len - 1]);
    try testing.expectEqual(t0 + 5000, last.ts);
}

test "time never goes back across a restart" {
    var f: Fixture = undefined;
    try f.init(.{ .tick_ms = 0 }, t0 + 9000);
    defer f.deinit();
    try f.ok(.user, .{ .summon = .{ .name = "Sabaoth", .goal = "g", .cwd = "C:\\w" } });
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const first = try event.decode(arena_state.allocator(), f.appender.lines.items[0]);
    try testing.expectEqual(t0 + 9000, first.ts);
}

fn sendMany(f: *Fixture, n: usize) void {
    for (0..n) |_| f.ok(.{ .agent = "sabaoth/fix-auth" }, .{ .send = .{ .to = "archon", .text = "ping" } }) catch @panic("send failed");
}

test "many callers keep log order" {
    var f: Fixture = undefined;
    try f.init(.{ .tick_ms = 0 }, 0);
    defer f.deinit();
    try f.world();
    var threads: [8]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, sendMany, .{ &f, 25 });
    for (threads) |t| t.join();
    f.hub.drain();

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var copy = State.init(gpa);
    defer copy.deinit();
    for (f.appender.lines.items, 1..) |bytes, i| {
        const l = try event.decode(a, bytes);
        try testing.expectEqual(@as(u64, i), l.seq);
        try copy.apply(l);
    }
    var live: std.Io.Writer.Allocating = .init(a);
    var replayed: std.Io.Writer.Allocating = .init(a);
    try f.st.writeSnapshot(&live.writer);
    try copy.writeSnapshot(&replayed.writer);
    try testing.expectEqualStrings(live.written(), replayed.written());
}

fn askAndAnswer(f: *Fixture, archon: []const u8, n: usize) void {
    for (0..n) |_| {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const r = f.hub.submit(a, .{ .agent = archon }, .{ .ask = .{ .text = "which?" } }) catch @panic("ask failed");
        // The ask's own seq is its first line's; other threads append around it.
        const lines = std.json.parseFromSliceLeaky(std.json.Value, a, r.accepted.events_json, .{}) catch @panic("bad events json");
        const seq: u64 = @intCast(lines.array.items[0].object.get("seq").?.integer);
        f.ok(.user, .{ .answer = .{ .ask = seq, .text = "this" } }) catch @panic("answer failed");
    }
}

test "a query never sees half a command" {
    var f: Fixture = undefined;
    try f.init(.{ .tick_ms = 0 }, 0);
    defer f.deinit();
    const names = [_][]const u8{ "Sabaoth", "Iao", "Horaios", "Adonaios" };
    for (names) |n| try f.ok(.user, .{ .summon = .{ .name = n, .goal = "g", .cwd = "C:\\w" } });
    const ids = [_][]const u8{ "sabaoth", "iao", "horaios", "adonaios" };
    var threads: [4]std.Thread = undefined;
    for (&threads, ids) |*t, id| t.* = try std.Thread.spawn(.{}, askAndAnswer, .{ &f, id, 25 });
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    for (0..500) |_| {
        const pair = try f.hub.query([2]u64, arena_state.allocator(), &f.appender, struct {
            fn read(app: *RecordingAppender, _: std.mem.Allocator, st: *const State) anyerror![2]u64 {
                return .{ st.nextSeq() - 1, app.count };
            }
        }.read);
        try testing.expectEqual(pair[0], pair[1]);
    }
    for (threads) |t| t.join();
}

test "the ticker times out a pause" {
    var f: Fixture = undefined;
    try f.init(.{ .tick_ms = 20, .limits = .{ .checkpoint_timeout_ms = 50 } }, 0);
    defer f.deinit();
    try f.world();
    try f.ok(.{ .agent = "sabaoth" }, .{ .pause = .{ .familiar = "fix-auth" } });
    f.clock.now.store(t0 + 60, .release);
    var waited: u32 = 0;
    while (waited < 1000) : (waited += 20) {
        if (try f.stateOf("sabaoth/fix-auth") == .paused) break;
        std.Io.sleep(std.testing.io, .fromMilliseconds(20), .awake) catch {};
    }
    try testing.expectEqual(model.AgentState.paused, try f.stateOf("sabaoth/fix-auth"));
    f.hub.drain();
    var saw = false;
    for (f.sink.tags.items) |t| {
        if (t == .close_tab) saw = true;
    }
    try testing.expect(saw);
}

test "hook remembers what it announced" {
    var f: Fixture = undefined;
    try f.init(.{ .tick_ms = 0 }, 0);
    defer f.deinit();
    try f.world();
    try f.ok(.{ .agent = "sabaoth" }, .{ .send = .{ .to = "fix-auth", .text = "hi" } });
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const first = try f.hub.hook(a, "sabaoth/fix-auth", .claude, .post_tool, .{ .object = .empty });
    try testing.expect(std.mem.find(u8, first, "📬 1 new message from Sabaoth") != null);
    const second = try f.hub.hook(a, "sabaoth/fix-auth", .claude, .post_tool, .{ .object = .empty });
    try testing.expectEqualStrings("", second);
}

test "hook log lines" {
    var f: Fixture = undefined;
    try f.init(.{ .tick_ms = 0 }, 0);
    defer f.deinit();
    try f.world();
    try f.ok(.{ .agent = "sabaoth" }, .{ .send = .{ .to = "fix-auth", .text = "hi" } });
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const input = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"tool_input\":\"hunter2-from-the-tool\"}", .{});

    _ = try f.hub.hook(a, "sabaoth/fix-auth", .claude, .post_tool, input);
    try testing.expect(f.mlog.contains("debug hook sabaoth/fix-auth claude post-tool\n"));
    try testing.expect(f.mlog.contains("info hook sabaoth/fix-auth claude post-tool: announced mail through "));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, f.mlog.text.items, "announced mail through"));

    // The same mail isn't announced again: the debug line only.
    _ = try f.hub.hook(a, "sabaoth/fix-auth", .claude, .post_tool, input);
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, f.mlog.text.items, "debug hook sabaoth/fix-auth claude post-tool"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, f.mlog.text.items, "announced mail through"));
    try testing.expect(!f.mlog.contains("hunter2"));

    // Wire names, as the hook command spells them.
    _ = try f.hub.hook(a, "sabaoth/fix-auth", .agy, .pre_invocation, input);
    try testing.expect(f.mlog.contains("debug hook sabaoth/fix-auth agy pre-invocation\n"));

    // An unknown agent logs nothing.
    _ = try f.hub.hook(a, "ghost", .claude, .post_tool, input);
    try testing.expect(!f.mlog.contains("ghost"));
}

test "hook submits the decision's commands" {
    var f: Fixture = undefined;
    try f.init(.{ .tick_ms = 0 }, 0);
    defer f.deinit();
    try f.world();
    try f.ok(.{ .agent = "sabaoth" }, .{ .ask = .{ .text = "which?" } });
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const input = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"prompt\":\"Clerk\"}", .{});
    _ = try f.hub.hook(a, "sabaoth", .claude, .prompt, input);
    try testing.expectEqual(model.AgentState.working, try f.stateOf("sabaoth"));
}

test "a sink may submit" {
    var f: Fixture = undefined;
    try f.init(.{ .tick_ms = 0 }, 0);
    defer f.deinit();
    f.sink.submit_tick = true;
    try f.ok(.user, .{ .summon = .{ .name = "Sabaoth", .goal = "g", .cwd = "C:\\w" } });
    f.hub.drain();
    try testing.expect(f.sink.ticked);
}

test "stop runs what is queued" {
    var f: Fixture = undefined;
    try f.init(.{ .tick_ms = 0 }, 0);
    try f.ok(.user, .{ .summon = .{ .name = "Sabaoth", .goal = "g", .cwd = "C:\\w" } });
    try f.ok(.user, .{ .summon = .{ .name = "Iao", .goal = "g", .cwd = "C:\\w" } });
    try f.ok(.user, .{ .summon = .{ .name = "Horaios", .goal = "g", .cwd = "C:\\w" } });
    f.hub.stop();
    try testing.expectEqual(@as(usize, 9), f.sink.tags.items.len);
    f.hub.deinit();
    f.sink.deinit();
    f.appender.deinit();
    f.mlog.deinit();
    f.st.deinit();
}

test "nudgeText changes nothing; markAnnounced does" {
    const testkit = @import("testkit.zig");
    var ts: testkit.TestServer = undefined;
    try ts.start();
    defer ts.stop();
    try ts.world();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expect((try ts.hub.nudgeText(arena, "sabaoth")) == null);

    // Sabaoth: the nudge, then markAnnounced, and the hook stays quiet.
    try ts.ok(.{ .agent = "sabaoth/fix-auth" }, .{ .send = .{ .to = "archon", .text = "done with auth" } });
    const n = (try ts.hub.nudgeText(arena, "sabaoth")).?;
    try testing.expectEqualStrings("📬 1 new message from fix-auth. Call pleroma_inbox.", n.text);
    try testing.expect(n.newest_seq > 0);
    try ts.hub.markAnnounced("sabaoth", n.newest_seq);
    try testing.expectEqualStrings("", try ts.hub.hook(arena, "sabaoth", .claude, .post_tool, .null));

    // fix-auth: a nudge text alone announces nothing, so the hook still does.
    try ts.ok(.{ .agent = "sabaoth" }, .{ .send = .{ .to = "fix-auth", .text = "keep the session" } });
    _ = (try ts.hub.nudgeText(arena, "sabaoth/fix-auth")).?;
    try testing.expect(std.mem.find(u8, try ts.hub.hook(arena, "sabaoth/fix-auth", .claude, .post_tool, .null), "📬 1 new message from Sabaoth") != null);
}

test "nudgeTaken counts hooks, not time" {
    const testkit = @import("testkit.zig");
    var ts: testkit.TestServer = undefined;
    try ts.start();
    defer ts.stop();
    try ts.world();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const id = "sabaoth/fix-auth";

    try ts.ok(.{ .agent = "sabaoth" }, .{ .send = .{ .to = "fix-auth", .text = "one" } });
    const n = (try ts.hub.nudgeText(arena, id)).?;
    try testing.expect(!try ts.hub.nudgeTaken(arena, id, n.newest_seq, n.hooks));
    // A stop from the turn that just ended doesn't count, at any time.
    _ = try ts.hub.hook(arena, id, .claude, .stop, .null);
    try testing.expect(!try ts.hub.nudgeTaken(arena, id, n.newest_seq, n.hooks));
    // Any other hook after the count was taken does, even in the same millisecond.
    _ = try ts.hub.hook(arena, id, .claude, .post_tool, .null);
    try testing.expect(try ts.hub.nudgeTaken(arena, id, n.newest_seq, n.hooks));

    // Reading through the nudged mail does too, whatever came after it.
    try ts.ok(.{ .agent = "sabaoth" }, .{ .send = .{ .to = "fix-auth", .text = "two" } });
    const m = (try ts.hub.nudgeText(arena, id)).?;
    try testing.expect(!try ts.hub.nudgeTaken(arena, id, m.newest_seq, m.hooks));
    try ts.ok(.{ .agent = id }, .{ .mark_read = .{ .through = m.newest_seq } });
    try ts.ok(.{ .agent = "sabaoth" }, .{ .send = .{ .to = "fix-auth", .text = "three" } });
    try testing.expect(try ts.hub.nudgeTaken(arena, id, m.newest_seq, m.hooks));
    try testing.expect(!try ts.hub.nudgeTaken(arena, id, ts.hub.seq(), (try ts.hub.nudgeText(arena, id)).?.hooks));

    // An agy hook from another conversation doesn't count.
    const tid = "sabaoth/tests";
    try ts.ok(.{ .agent = "sabaoth" }, .{ .send = .{ .to = "tests", .text = "hi" } });
    const c1 = try std.json.parseFromSliceLeaky(std.json.Value, arena, "{\"conversationId\":\"c1\"}", .{});
    const c2 = try std.json.parseFromSliceLeaky(std.json.Value, arena, "{\"conversationId\":\"c2\"}", .{});
    _ = try ts.hub.hook(arena, tid, .agy, .pre_invocation, c1);
    const t = (try ts.hub.nudgeText(arena, tid)).?;
    _ = try ts.hub.hook(arena, tid, .agy, .pre_invocation, c2);
    try testing.expect(!try ts.hub.nudgeTaken(arena, tid, t.newest_seq, t.hooks));
    _ = try ts.hub.hook(arena, tid, .agy, .pre_invocation, c1);
    try testing.expect(try ts.hub.nudgeTaken(arena, tid, t.newest_seq, t.hooks));
}

test "a launch that isn't a resume drops the agent's hook memory" {
    const testkit = @import("testkit.zig");
    var ts: testkit.TestServer = undefined;
    try ts.start();
    defer ts.stop();
    try ts.world();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const id = "sabaoth/fix-auth";
    const notice = "📬 1 new message from Sabaoth";

    try ts.ok(.{ .agent = "sabaoth" }, .{ .send = .{ .to = "fix-auth", .text = "keep the session" } });
    try testing.expect(std.mem.find(u8, try ts.hub.hook(arena, id, .claude, .post_tool, .null), notice) != null);

    // A resume goes on with the same conversation, which saw the notice.
    try ts.ok(.user, .{ .pause = .{ .familiar = id } });
    try ts.ok(.{ .agent = id }, .{ .codex_add = .{ .kind = .checkpoint, .text = "cp" } });
    try testing.expectEqual(model.AgentState.paused, try stateOf(&ts, id));
    try ts.ok(.user, .{ .@"resume" = .{ .familiar = id } });
    {
        // memory is guarded by the hub's mutex
        const io = @import("../rt.zig").io();
        ts.hub.mutex.lockUncancelable(io);
        defer ts.hub.mutex.unlock(io);
        const kept = ts.hub.memory.get(id) orelse return error.TestUnexpectedResult;
        try testing.expect(kept.announced_through > 0);
    }

    // A fresh one is a new conversation, which never saw it.
    try ts.ok(.user, .{ .pause = .{ .familiar = id } });
    try ts.ok(.{ .agent = id }, .{ .codex_add = .{ .kind = .checkpoint, .text = "cp" } });
    try testing.expectEqual(model.AgentState.paused, try stateOf(&ts, id));
    try ts.ok(.user, .{ .@"resume" = .{ .familiar = id, .fresh = true } });
    {
        const io = @import("../rt.zig").io();
        ts.hub.mutex.lockUncancelable(io);
        defer ts.hub.mutex.unlock(io);
        try testing.expect(ts.hub.memory.get(id) == null);
    }
    try testing.expect(std.mem.find(u8, try ts.hub.hook(arena, id, .claude, .post_tool, .null), notice) != null);
}

fn stateOf(ts: anytype, id: []const u8) !model.AgentState {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    return ts.hub.query(model.AgentState, arena_state.allocator(), id, struct {
        fn get(agent_id: []const u8, _: std.mem.Allocator, st: *const State) anyerror!model.AgentState {
            return st.get(agent_id).?.state;
        }
    }.get);
}
