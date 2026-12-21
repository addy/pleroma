const std = @import("std");
const testing = std.testing;
const model = @import("model.zig");

// The role icons (Nerd Fonts 3.4.0): md-crown, md-owl, md-star_four_points.
const crown_icon = "\u{F01A5}";
const owl_icon = "\u{F03D2}";
const star_icon = "\u{F0AE2}";
const event = @import("event.zig");
const identity = @import("identity.zig");
const state_mod = @import("state.zig");
const routing = @import("routing.zig");
const core = @import("core.zig");
const machine = @import("machine.zig");
const types = @import("../kamea/types.zig");
const square = @import("../kamea/square.zig");
const oracle = @import("../kamea/oracle.zig");
const State = state_mod.State;

const t0: i64 = 1795802460000;

/// A State, a seeded PRNG and a clock, with one arena per call so Outcomes
/// stay readable for the whole test.
const Fixture = struct {
    st: State,
    prng: std.Random.DefaultPrng,
    now: i64 = t0,
    arenas: std.ArrayList(*std.heap.ArenaAllocator) = .empty,
    /// null: no Kamea, as before it existed. useEntropy sets it.
    quantum: ?types.Entropy = null,
    fixed: types.FixedEntropy = .{ .bytes = &.{} },

    /// Every later command draws from bytes, in order.
    fn useEntropy(f: *Fixture, bytes: []const u8, provenance: types.Provenance) void {
        f.fixed = .{ .bytes = bytes, .provenance = provenance };
        f.quantum = f.fixed.entropy();
    }

    fn init(f: *Fixture) void {
        f.* = .{ .st = State.init(testing.allocator), .prng = std.Random.DefaultPrng.init(42) };
    }

    fn deinit(f: *Fixture) void {
        for (f.arenas.items) |a| {
            a.deinit();
            testing.allocator.destroy(a);
        }
        f.arenas.deinit(testing.allocator);
        f.st.deinit();
    }

    fn arena(f: *Fixture) !std.mem.Allocator {
        const a = try testing.allocator.create(std.heap.ArenaAllocator);
        a.* = .init(testing.allocator);
        try f.arenas.append(testing.allocator, a);
        return a.allocator();
    }

    fn run(f: *Fixture, caller: routing.Caller, cmd: core.Command) !core.Result {
        return core.handle(&f.st, try f.arena(), .{ .now_ms = f.now, .random = f.prng.random(), .quantum = f.quantum }, caller, cmd);
    }

    fn ok(f: *Fixture, caller: routing.Caller, cmd: core.Command) !core.Outcome {
        switch (try f.run(caller, cmd)) {
            .accepted => |o| return o,
            .refused => |r| {
                std.debug.print("refused {t}: {s}\n", .{ r.code, r.message });
                return error.TestUnexpectedResult;
            },
        }
    }

    /// Expects a refusal with this code, and checks nothing changed.
    fn no(f: *Fixture, caller: routing.Caller, cmd: core.Command, code: routing.Code) !void {
        _ = try f.refusal(caller, cmd, code);
    }

    fn refusal(f: *Fixture, caller: routing.Caller, cmd: core.Command, code: routing.Code) !routing.Refusal {
        const before = try f.snap();
        const seq = f.st.nextSeq();
        switch (try f.run(caller, cmd)) {
            .accepted => {
                std.debug.print("accepted, expected {t}\n", .{code});
                return error.TestUnexpectedResult;
            },
            .refused => |r| {
                if (r.code != code) std.debug.print("refused {t} ({s}), expected {t}\n", .{ r.code, r.message, code });
                try testing.expectEqual(code, r.code);
                try testing.expectEqual(seq, f.st.nextSeq());
                try testing.expectEqualStrings(before, try f.snap());
                return r;
            },
        }
    }

    /// Applies a line directly, to set up states later tasks' commands reach.
    fn raw(f: *Fixture, ev: event.Event) !void {
        try f.st.apply(.{ .v = event.format_version, .seq = f.st.nextSeq(), .ts = f.now, .ev = ev });
    }

    fn move(f: *Fixture, agent: []const u8, to: model.AgentState) !void {
        const from = f.st.get(agent).?.state;
        try f.raw(.{ .state_changed = .{ .agent = agent, .from = from, .to = to, .cause = .program_working } });
    }

    fn snap(f: *Fixture) ![]const u8 {
        var aw: std.Io.Writer.Allocating = .init(try f.arena());
        try f.st.writeSnapshot(&aw.writer);
        return aw.written();
    }

    fn summon(f: *Fixture, name: []const u8) !core.Outcome {
        return f.ok(.user, .{ .summon = .{ .name = name, .goal = "ship the login redesign", .cwd = "C:\\work\\app" } });
    }

    fn spawn(f: *Fixture, archon: []const u8, slug: []const u8, kind: model.AgentKind) !core.Outcome {
        return f.ok(.{ .agent = archon }, .{ .spawn = .{ .slug = slug, .agent = kind } });
    }
};

/// Sabaoth spawns claude Familiar slug in cwd with verify.
fn gated(f: *Fixture, slug: []const u8, cwd: []const u8, verify: []const u8) !core.Outcome {
    return f.ok(.{ .agent = "sabaoth" }, .{ .spawn = .{ .slug = slug, .agent = .claude, .cwd = cwd, .verify = verify } });
}

fn tokenOf(o: core.Outcome) [64]u8 {
    for (o.effects) |e| if (e == .launch) return e.launch.token;
    @panic("no launch effect");
}

fn countTag(effects: []const core.Effect, tag: std.meta.Tag(core.Effect)) usize {
    var n: usize = 0;
    for (effects) |e| {
        if (e == tag) n += 1;
    }
    return n;
}

fn contains(haystack: []const u8, needle: []const u8) bool {
    return std.mem.find(u8, haystack, needle) != null;
}

test "callers are checked" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    try f.no(.{ .agent = "ghost" }, .{ .summon = .{ .goal = "g", .cwd = "C:\\w" } }, .unauthorized);
    try f.no(.user, .tick, .forbidden);
    try f.no(.{ .agent = "sabaoth" }, .tick, .forbidden);
    try f.no(.user, .{ .gone = .{ .agent = "sabaoth" } }, .forbidden);
    try f.no(.{ .agent = "sabaoth" }, .{ .program_status = .{ .agent = "sabaoth", .status = .{ .state = .idle } } }, .forbidden);
    try f.no(.user, .{ .bind_rex = .{ .agent = "sabaoth", .session_id = "s", .window_id = "w", .block_id = "b" } }, .forbidden);
}

test "summon picks the first free name and launches" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const first = try f.ok(.user, .{ .summon = .{ .goal = "ship the login redesign", .cwd = "C:\\work\\app" } });
    const second = try f.ok(.user, .{ .summon = .{ .goal = "fix the build", .cwd = "C:\\work\\app" } });
    try testing.expectEqualStrings("ialdabaoth", first.events[0].ev.archon_summoned.id);
    try testing.expectEqualStrings("Ialdabaoth", first.events[0].ev.archon_summoned.name);
    try testing.expectEqualStrings("iao", second.events[0].ev.archon_summoned.id);

    try testing.expectEqual(@as(usize, 2), first.events.len);
    const l = first.events[1].ev.launched;
    try testing.expectEqual(model.LaunchMode.start, l.mode);
    try testing.expectEqual(@as(usize, 36), l.session_id.?.len);
    try testing.expectEqual(@as(u64, 1), first.events[0].seq);
    try testing.expectEqual(t0, first.events[0].ts);

    try testing.expectEqual(@as(usize, 3), first.effects.len);
    try testing.expectEqualStrings("ialdabaoth", first.effects[0].create_session.archon);
    try testing.expectEqual(model.LaunchMode.start, first.effects[1].launch.mode);
    try testing.expectEqualStrings("ialdabaoth", first.effects[2].refresh_codex.archon);

    const token = tokenOf(first);
    const who = routing.authenticate(&f.st, identity.hash("admin"), "ialdabaoth", &token).?;
    try testing.expectEqualStrings("ialdabaoth", who.agent);
    try testing.expectEqual(model.AgentState.working, f.st.get("ialdabaoth").?.state);
}

test "summon refuses names outside the pool and taken names" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const r = try f.refusal(.user, .{ .summon = .{ .name = "Barbelo", .goal = "g", .cwd = "C:\\w" } }, .bad_input);
    try testing.expect(contains(r.message, "Ialdabaoth, Iao, Sabaoth, Adonaios, Astaphaios, Ailoaios, Horaios"));
    _ = try f.summon("sabaoth");
    try testing.expectEqualStrings("Sabaoth", f.st.get("sabaoth").?.name);
    try f.no(.user, .{ .summon = .{ .name = "SABAOTH", .goal = "g", .cwd = "C:\\w" } }, .conflict);
    try f.no(.user, .{ .summon = .{ .name = "Iao", .goal = "g", .cwd = "a\tb" } }, .bad_input);
}

test "the eighth Archon is refused" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    for (0..7) |_| _ = try f.ok(.user, .{ .summon = .{ .goal = "g", .cwd = "C:\\w" } });
    const r = try f.refusal(.user, .{ .summon = .{ .goal = "g", .cwd = "C:\\w" } }, .limit);
    try testing.expect(contains(r.message, "Retire"));
}

test "a retired name returns with a new id" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    try f.move("sabaoth", .retired);
    const again = try f.summon("Sabaoth");
    try testing.expectEqualStrings("sabaoth-2", again.events[0].ev.archon_summoned.id);
    try testing.expectEqualStrings("sabaoth-2", f.st.activeArchon("Sabaoth").?.id);
}

test "spawn validates and counts" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    const sab: routing.Caller = .{ .agent = "sabaoth" };
    const bad = [_][]const u8{ "../x", "a/b", "a\\b", "CON", "nul", "x.", "-x", "x-", "Fix", "archon", "user", "sabaoth", "abcdefghijklmnopqrstuvwxy" };
    for (bad) |slug| try f.no(sab, .{ .spawn = .{ .slug = slug, .agent = .claude } }, .bad_input);
    try f.no(sab, .{ .spawn = .{ .slug = "x", .agent = .claude, .brief_file = "" } }, .bad_input);
    try f.no(sab, .{ .spawn = .{ .slug = "x", .agent = .claude, .cwd = "a\nb" } }, .bad_input);

    const fix = try f.spawn("sabaoth", "fix-auth", .claude);
    try testing.expectEqualStrings("sabaoth/fix-auth", fix.events[0].ev.familiar_spawned.id);
    try testing.expectEqualStrings("C:\\work\\app", fix.events[0].ev.familiar_spawned.cwd);
    try testing.expectEqual(@as(usize, 36), fix.events[1].ev.launched.session_id.?.len);
    try testing.expectEqual(@as(usize, 1), countTag(fix.effects, .launch));
    try testing.expectEqualStrings("sabaoth", fix.effects[fix.effects.len - 1].refresh_codex.archon);
    const tests = try f.ok(sab, .{ .spawn = .{ .slug = "tests", .agent = .custom, .harness = "codex" } });
    try testing.expect(tests.events[1].ev.launched.session_id == null);
    try testing.expectEqual(model.AgentState.starting, f.st.get("sabaoth/tests").?.state);
    _ = try f.spawn("sabaoth", "c", .claude);
    _ = try f.spawn("sabaoth", "d", .claude);
    const r = try f.refusal(sab, .{ .spawn = .{ .slug = "e", .agent = .claude } }, .limit);
    try testing.expect(contains(r.message, "limit 4"));

    try f.move("sabaoth/fix-auth", .done);
    _ = try f.spawn("sabaoth", "e", .claude);
    try f.move("sabaoth/c", .done);
    try f.no(sab, .{ .spawn = .{ .slug = "fix-auth", .agent = .claude } }, .conflict);

    // 12 in all: Sabaoth has tests, d and e live; one more, then fill Iao and Horaios.
    _ = try f.spawn("sabaoth", "f", .claude);
    _ = try f.summon("Iao");
    _ = try f.summon("Horaios");
    for ([_][]const u8{ "a", "b", "c", "d" }) |s| _ = try f.spawn("iao", s, .claude);
    for ([_][]const u8{ "a", "b", "c", "d" }) |s| _ = try f.spawn("horaios", s, .claude);
    try testing.expectEqual(@as(u32, 12), f.st.liveFamiliars(null));
    _ = try f.summon("Adonaios");
    const total = try f.refusal(.{ .agent = "adonaios" }, .{ .spawn = .{ .slug = "a", .agent = .claude } }, .limit);
    try testing.expect(contains(total.message, "limit 12"));
}

test "only Archons spawn and only the user summons" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    _ = try f.spawn("sabaoth", "fix-auth", .claude);
    try f.no(.user, .{ .spawn = .{ .slug = "x", .agent = .claude } }, .forbidden);
    try f.no(.{ .agent = "sabaoth/fix-auth" }, .{ .spawn = .{ .slug = "x", .agent = .claude } }, .forbidden);
    try f.no(.{ .agent = "sabaoth" }, .{ .summon = .{ .goal = "g", .cwd = "C:\\w" } }, .forbidden);
    try f.no(.{ .agent = "sabaoth/fix-auth" }, .{ .summon = .{ .goal = "g", .cwd = "C:\\w" } }, .forbidden);
    try f.move("sabaoth", .sleeping_requested);
    try f.no(.{ .agent = "sabaoth" }, .{ .spawn = .{ .slug = "x", .agent = .claude } }, .bad_state);
}

// ---- Task 9: mail and asks -------------------------------------------------

fn mailWorld(f: *Fixture) !void {
    _ = try f.summon("Sabaoth");
    _ = try f.summon("Iao");
    _ = try f.spawn("sabaoth", "fix-auth", .claude);
    _ = try f.spawn("sabaoth", "tests", .claude);
}

test "mail flows on allowed routes" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    try mailWorld(&f);
    const sent = try f.ok(.{ .agent = "sabaoth/fix-auth" }, .{ .send = .{ .to = "archon", .text = "schema migrated" } });
    try testing.expectEqual(@as(usize, 1), sent.events.len);
    const m = sent.events[0].ev.mail_sent;
    try testing.expectEqualStrings("sabaoth/fix-auth", m.from);
    try testing.expectEqualStrings("sabaoth", m.to);
    try testing.expectEqualStrings("sabaoth", sent.effects[0].notify_mail.agent);
    const a = try f.arena();
    try testing.expectEqual(@as(usize, 1), (try f.st.unread(a, "sabaoth")).len);

    const read = try f.ok(.{ .agent = "sabaoth" }, .{ .mark_read = .{ .through = sent.events[0].seq } });
    try testing.expectEqual(@as(usize, 1), read.events.len);
    try testing.expectEqual(@as(usize, 0), (try f.st.unread(a, "sabaoth")).len);
    const again = try f.ok(.{ .agent = "sabaoth" }, .{ .mark_read = .{ .through = sent.events[0].seq } });
    try testing.expectEqual(@as(usize, 0), again.events.len);
    try f.no(.{ .agent = "sabaoth" }, .{ .mark_read = .{ .through = f.st.nextSeq() } }, .bad_input);

    const reply = try f.ok(.{ .agent = "sabaoth" }, .{ .send = .{ .to = "fix-auth", .text = "thanks", .reply_to = sent.events[0].seq } });
    try testing.expectEqual(@as(?u64, sent.events[0].seq), reply.events[0].ev.mail_sent.reply_to);
    // Replying to mail that went to someone else, or that came from pleroma.
    try f.no(.{ .agent = "sabaoth/tests" }, .{ .send = .{ .to = "archon", .text = "x", .reply_to = sent.events[0].seq } }, .bad_input);
    try f.raw(.{ .mail_sent = .{ .from = "pleroma", .to = "sabaoth/fix-auth", .text = "hi", .instruction = false } });
    try f.no(.{ .agent = "sabaoth/fix-auth" }, .{ .send = .{ .to = "archon", .text = "x", .reply_to = f.st.nextSeq() - 1 } }, .bad_input);
    // Routes the core refuses.
    try f.no(.{ .agent = "sabaoth/fix-auth" }, .{ .send = .{ .to = "tests", .text = "x" } }, .bad_route);
    try f.no(.{ .agent = "sabaoth" }, .{ .send = .{ .to = "user", .text = "x" } }, .bad_route);
    _ = try f.ok(.{ .agent = "sabaoth" }, .{ .send = .{ .to = "Iao", .text = "hello" } });
}

test "the user can't send mail" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    try mailWorld(&f);
    const r = try f.refusal(.user, .{ .send = .{ .to = "sabaoth", .text = "x" } }, .forbidden);
    try testing.expect(contains(r.message, "Answer in the Archon's chat"));
}

test "ask, answer and the Archon's states" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    try mailWorld(&f);
    const asked = try f.ok(.{ .agent = "sabaoth" }, .{ .ask = .{ .text = "Clerk or Auth.js?", .choices = &.{ "Clerk", "Auth.js" } } });
    try testing.expectEqual(model.AgentState.asking, f.st.get("sabaoth").?.state);
    try testing.expectEqual(model.AskKind.question, asked.events[0].ev.ask_opened.kind);
    try testing.expectEqualStrings(crown_icon ++ " Sabaoth · asking", asked.effects[0].set_title.title);
    const ask_seq = asked.events[0].seq;

    try f.no(.{ .agent = "sabaoth" }, .{ .ask = .{ .text = "another?" } }, .conflict);
    try f.no(.user, .{ .answer = .{ .ask = ask_seq, .text = "a\nb" } }, .bad_input);
    try f.no(.user, .{ .answer = .{ .ask = ask_seq, .text = "a\tb" } }, .bad_input);
    try f.no(.user, .{ .answer = .{ .ask = ask_seq, .text = "\x1b[31m" } }, .bad_input);
    try f.no(.user, .{ .answer = .{ .ask = 999, .text = "Clerk" } }, .bad_input);
    try f.no(.{ .agent = "sabaoth" }, .{ .answer = .{ .ask = ask_seq, .text = "Clerk" } }, .forbidden);

    const answered = try f.ok(.user, .{ .answer = .{ .ask = ask_seq, .text = "Clerk" } });
    try testing.expectEqual(model.AskClose.answered, answered.events[0].ev.ask_closed.how);
    try testing.expectEqualStrings("Clerk", answered.events[0].ev.ask_closed.answer.?);
    try testing.expectEqualStrings("Clerk", answered.effects[0].type_line.text);
    try testing.expectEqualStrings("sabaoth", answered.effects[0].type_line.agent);
    try testing.expectEqual(model.AgentState.working, f.st.get("sabaoth").?.state);
    try testing.expectEqualStrings(crown_icon ++ " Sabaoth · working", answered.effects[1].set_title.title);
    try f.no(.user, .{ .answer = .{ .ask = ask_seq, .text = "Clerk" } }, .bad_input);
    try f.no(.{ .agent = "sabaoth" }, .{ .ask = .{ .text = "too many?", .choices = &.{ "1", "2", "3", "4", "5", "6", "7" } } }, .bad_input);
    try f.no(.{ .agent = "sabaoth" }, .{ .ask = .{ .text = "bad choice?", .choices = &.{ "ok", "a\nb" } } }, .bad_input);
}

test "a typed prompt clears questions but not prompt asks" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    try mailWorld(&f);
    const asked = try f.ok(.{ .agent = "sabaoth" }, .{ .ask = .{ .text = "Clerk or Auth.js?" } });
    try f.raw(.{ .ask_opened = .{ .archon = "sabaoth", .agent = "sabaoth/tests", .kind = .prompt, .text = "tests (Sabaoth) is stuck at a permission prompt" } });
    const prompt_seq = f.st.nextSeq() - 1;
    const typed = try f.ok(.{ .agent = "sabaoth" }, .prompt_submitted);
    try testing.expectEqual(asked.events[0].seq, typed.events[0].ev.ask_closed.ask);
    try testing.expect(typed.events[0].ev.ask_closed.answer == null);
    try testing.expect(f.st.askBySeq(prompt_seq).?.closed == null);
    try testing.expectEqual(model.AgentState.working, f.st.get("sabaoth").?.state);
    const nothing = try f.ok(.{ .agent = "sabaoth" }, .prompt_submitted);
    try testing.expectEqual(@as(usize, 0), nothing.events.len);
    try f.no(.{ .agent = "sabaoth/tests" }, .prompt_submitted, .forbidden);
}

test "the Archon clears its own ask" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    try mailWorld(&f);
    _ = try f.ok(.{ .agent = "sabaoth" }, .{ .ask = .{ .text = "Clerk or Auth.js?" } });
    const r = try f.refusal(.{ .agent = "sabaoth" }, .{ .set_state = .{ .state = .waiting } }, .bad_state);
    try testing.expect(contains(r.message, "You have an open ask. Call pleroma_state working after you read the user's reply."));
    const cleared = try f.ok(.{ .agent = "sabaoth" }, .{ .set_state = .{ .state = .working } });
    try testing.expectEqual(model.AskClose.cleared, cleared.events[0].ev.ask_closed.how);
    try testing.expectEqual(model.AgentState.working, f.st.get("sabaoth").?.state);
    try f.no(.{ .agent = "sabaoth" }, .{ .set_state = .{ .state = .blocked } }, .bad_input);
    _ = try f.ok(.{ .agent = "sabaoth/fix-auth" }, .{ .set_state = .{ .state = .blocked } });
    try testing.expectEqual(model.AgentState.blocked, f.st.get("sabaoth/fix-auth").?.state);
    const same = try f.ok(.{ .agent = "sabaoth/fix-auth" }, .{ .set_state = .{ .state = .blocked } });
    try testing.expectEqual(@as(usize, 0), same.events.len);
    try f.no(.user, .{ .set_state = .{ .state = .working } }, .forbidden);
}

test "Familiars can't ask" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    try mailWorld(&f);
    const r = try f.refusal(.{ .agent = "sabaoth/fix-auth" }, .{ .ask = .{ .text = "may I?" } }, .forbidden);
    try testing.expect(contains(r.message, "pleroma_send"));
}

test "text is checked everywhere" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    try mailWorld(&f);
    const too_long: [65_537]u8 = @splat('a');
    const just_fits: [65_536]u8 = @splat('a');
    const bad = [_][]const u8{ "\xff", &too_long, " \n" };
    for (bad) |t| {
        try f.no(.{ .agent = "sabaoth/fix-auth" }, .{ .send = .{ .to = "archon", .text = t } }, .bad_input);
        try f.no(.{ .agent = "sabaoth" }, .{ .ask = .{ .text = t } }, .bad_input);
        try f.no(.user, .{ .summon = .{ .goal = t, .cwd = "C:\\w" } }, .bad_input);
    }
    _ = try f.ok(.{ .agent = "sabaoth/fix-auth" }, .{ .send = .{ .to = "archon", .text = &just_fits } });
}

test "the user dismisses prompts but not questions" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    try mailWorld(&f);
    try f.raw(.{ .ask_opened = .{ .archon = "sabaoth", .agent = "sabaoth/tests", .kind = .prompt, .text = "stuck" } });
    const prompt_seq = f.st.nextSeq() - 1;
    const asked = try f.ok(.{ .agent = "sabaoth" }, .{ .ask = .{ .text = "Clerk or Auth.js?" } });
    const d = try f.ok(.user, .{ .dismiss = .{ .ask = prompt_seq } });
    try testing.expectEqual(model.AskClose.dismissed, d.events[0].ev.ask_closed.how);
    try f.no(.user, .{ .dismiss = .{ .ask = asked.events[0].seq } }, .bad_input);
    try f.no(.user, .{ .dismiss = .{ .ask = prompt_seq } }, .bad_input);
    try f.no(.user, .{ .answer = .{ .ask = prompt_seq, .text = "x" } }, .bad_input);
}

// ---- Task 10: the lifecycle ------------------------------------------------

fn tagsOf(a: std.mem.Allocator, effects: []const core.Effect) ![]const std.meta.Tag(core.Effect) {
    const out = try a.alloc(std.meta.Tag(core.Effect), effects.len);
    for (effects, out) |e, *t| t.* = e;
    return out;
}

fn findEffect(effects: []const core.Effect, tag: std.meta.Tag(core.Effect)) ?core.Effect {
    for (effects) |e| if (e == tag) return e;
    return null;
}

fn mailsTo(f: *Fixture, to: []const u8) !usize {
    var n: usize = 0;
    for (try f.st.unread(try f.arena(), to)) |_| n += 1;
    return n;
}

fn world(f: *Fixture) !void {
    _ = try f.summon("Sabaoth");
    _ = try f.spawn("sabaoth", "fix-auth", .claude);
    try f.move("sabaoth/fix-auth", .working);
}

test "done records, mails and closes" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    const spawned = try f.spawn("sabaoth", "fix-auth", .claude);
    try f.move("sabaoth/fix-auth", .working);
    const token = tokenOf(spawned);
    const done = try f.ok(.{ .agent = "sabaoth/fix-auth" }, .{ .done = .{ .summary = "migrated the schema" } });
    try testing.expectEqual(@as(usize, 3), done.events.len);
    try testing.expectEqual(model.CodexKind.result, done.events[0].ev.codex_added.kind);
    try testing.expectEqualStrings("migrated the schema", done.events[0].ev.codex_added.text);
    try testing.expectEqualStrings("Done: migrated the schema", done.events[1].ev.mail_sent.text);
    try testing.expectEqualStrings("sabaoth", done.events[1].ev.mail_sent.to);
    try testing.expectEqual(model.AgentState.done, done.events[2].ev.state_changed.to);
    const tags = try tagsOf(try f.arena(), done.effects);
    try testing.expectEqualSlices(std.meta.Tag(core.Effect), &.{ .notify_mail, .set_title, .close_tab, .refresh_codex }, tags);
    try testing.expectEqual(@as(i64, 30_000), done.effects[2].close_tab.wait_idle_ms);
    try testing.expectEqualStrings("sabaoth", done.effects[3].refresh_codex.archon);

    try testing.expect(routing.authenticate(&f.st, identity.hash("admin"), "sabaoth/fix-auth", &token) == null);
    try f.no(.{ .agent = "sabaoth/fix-auth" }, .{ .done = .{ .summary = "again" } }, .bad_state);
    try f.no(.user, .{ .@"resume" = .{ .familiar = "sabaoth/fix-auth" } }, .bad_state);
}

test "fail records the reason" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    try world(&f);
    const failed = try f.ok(.{ .agent = "sabaoth/fix-auth" }, .{ .fail = .{ .reason = "tests won't build" } });
    try testing.expectEqualStrings("Failed: tests won't build", failed.events[0].ev.codex_added.text);
    try testing.expectEqualStrings("Failed: tests won't build", failed.events[1].ev.mail_sent.text);
    try testing.expectEqual(model.AgentState.failed, f.st.get("sabaoth/fix-auth").?.state);
    try f.no(.{ .agent = "sabaoth" }, .{ .done = .{ .summary = "x" } }, .forbidden);
}

test "pause waits for a checkpoint" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    const spawned = try f.spawn("sabaoth", "fix-auth", .claude);
    try f.move("sabaoth/fix-auth", .working);
    const session = f.st.get("sabaoth/fix-auth").?.session_id.?;
    const p = try f.ok(.user, .{ .pause = .{ .familiar = "sabaoth/fix-auth" } });
    try testing.expectEqual(model.AgentState.pausing, f.st.get("sabaoth/fix-auth").?.state);
    try testing.expectEqualStrings("pleroma", p.events[1].ev.mail_sent.from);
    try testing.expect(p.events[1].ev.mail_sent.instruction);
    try testing.expect(contains(p.events[1].ev.mail_sent.text, "you are being paused"));
    const again = try f.ok(.user, .{ .pause = .{ .familiar = "sabaoth/fix-auth" } });
    try testing.expectEqual(@as(usize, 0), again.events.len);

    const cp = try f.ok(.{ .agent = "sabaoth/fix-auth" }, .{ .codex_add = .{ .kind = .checkpoint, .text = "half done" } });
    try testing.expectEqual(model.AgentState.paused, f.st.get("sabaoth/fix-auth").?.state);
    try testing.expectEqual(@as(i64, 0), findEffect(cp.effects, .close_tab).?.close_tab.wait_idle_ms);

    const r = try f.ok(.user, .{ .@"resume" = .{ .familiar = "fix-auth" } });
    try testing.expectEqual(model.AgentState.starting, f.st.get("sabaoth/fix-auth").?.state);
    try testing.expectEqual(model.LaunchMode.@"resume", findEffect(r.effects, .launch).?.launch.mode);
    try testing.expect(routing.authenticate(&f.st, identity.hash("admin"), "sabaoth/fix-auth", &tokenOf(spawned)) == null);
    const t2 = tokenOf(r);
    try testing.expect(routing.authenticate(&f.st, identity.hash("admin"), "sabaoth/fix-auth", &t2) != null);
    try testing.expectEqualStrings(session, f.st.get("sabaoth/fix-auth").?.session_id.?);
}

test "pause times out on tick" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    try world(&f);
    _ = try f.ok(.{ .agent = "sabaoth" }, .{ .pause = .{ .familiar = "fix-auth" } });
    f.now += 119_000;
    const early = try f.ok(.system, .tick);
    try testing.expectEqual(@as(usize, 0), early.events.len);
    f.now += 1_000;
    const late = try f.ok(.system, .tick);
    try testing.expectEqual(machine.Cause.timeout, late.events[0].ev.state_changed.cause);
    try testing.expectEqual(model.AgentState.paused, f.st.get("sabaoth/fix-auth").?.state);
    try testing.expectEqual(@as(i64, 0), findEffect(late.effects, .close_tab).?.close_tab.wait_idle_ms);
}

test "sleep closes the tab and keeps Familiars running" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    try world(&f);
    const s = try f.ok(.user, .{ .sleep = .{ .archon = "Sabaoth" } });
    try testing.expectEqual(model.AgentState.sleeping_requested, f.st.get("sabaoth").?.state);
    try testing.expect(contains(s.events[s.events.len - 1].ev.mail_sent.text, "you are going to sleep"));
    const cp = try f.ok(.{ .agent = "sabaoth" }, .{ .codex_add = .{ .kind = .checkpoint, .text = "where we are" } });
    try testing.expectEqual(model.AgentState.sleeping, f.st.get("sabaoth").?.state);
    try testing.expectEqualStrings("sabaoth", findEffect(cp.effects, .close_tab).?.close_tab.agent);
    try testing.expect(findEffect(cp.effects, .close_session) == null);
    try testing.expectEqual(model.AgentState.working, f.st.get("sabaoth/fix-auth").?.state);

    const done = try f.ok(.{ .agent = "sabaoth/fix-auth" }, .{ .done = .{ .summary = "ok" } });
    try testing.expectEqual(@as(i64, 30_000), findEffect(done.effects, .close_session).?.close_session.wait_idle_ms);
    try testing.expect(findEffect(done.effects, .close_tab) == null);
}

fn bigWorld(f: *Fixture) !void {
    try world(f);
    _ = try f.spawn("sabaoth", "tests", .claude);
    _ = try f.summon("Iao");
    _ = try f.spawn("iao", "schema", .claude);
    try f.move("iao/schema", .working);
}

test "sleep all pauses every live Familiar" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    try bigWorld(&f);
    _ = try f.ok(.user, .{ .sleep = .{} });
    try testing.expectEqual(model.AgentState.sleeping_requested, f.st.get("sabaoth").?.state);
    try testing.expectEqual(model.AgentState.sleeping_requested, f.st.get("iao").?.state);
    for ([_][]const u8{ "sabaoth/fix-auth", "sabaoth/tests", "iao/schema" }) |id| {
        try testing.expectEqual(model.AgentState.pausing, f.st.get(id).?.state);
    }
    const again = try f.ok(.user, .{ .sleep = .{} });
    try testing.expectEqual(@as(usize, 0), again.events.len);
}

test "sleep all sends no pause notices" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    try bigWorld(&f);
    _ = try f.ok(.user, .{ .sleep = .{} });
    for ([_][]const u8{ "sabaoth", "iao" }) |id| {
        for (try f.st.unread(try f.arena(), id)) |m| try testing.expect(!contains(m.text, "The user paused"));
    }
}

test "wake resumes with mail waiting" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    try world(&f);
    _ = try f.ok(.user, .{ .sleep = .{ .archon = "sabaoth" } });
    _ = try f.ok(.{ .agent = "sabaoth" }, .{ .codex_add = .{ .kind = .checkpoint, .text = "where we are" } });
    _ = try f.ok(.{ .agent = "sabaoth/fix-auth" }, .{ .send = .{ .to = "archon", .text = "while you slept" } });
    const w = try f.ok(.user, .{ .wake = .{ .archon = "Sabaoth" } });
    const tags = try tagsOf(try f.arena(), w.effects);
    try testing.expectEqualSlices(std.meta.Tag(core.Effect), &.{ .create_session, .launch, .set_title, .notify_mail, .refresh_codex }, tags);
    try testing.expectEqual(model.LaunchMode.@"resume", w.effects[1].launch.mode);
    try testing.expectEqual(model.AgentState.working, f.st.get("sabaoth").?.state);
    try f.no(.user, .{ .wake = .{ .archon = "Sabaoth" } }, .bad_state);
    try f.no(.{ .agent = "sabaoth/fix-auth" }, .{ .wake = .{ .archon = "Sabaoth" } }, .forbidden);
}

test "fresh wake launches a new session" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    try world(&f);
    _ = try f.ok(.user, .{ .sleep = .{ .archon = "sabaoth" } });
    _ = try f.ok(.{ .agent = "sabaoth" }, .{ .codex_add = .{ .kind = .checkpoint, .text = "where we are" } });
    const w = try f.ok(.user, .{ .wake = .{ .archon = "Sabaoth", .fresh = true } });
    var seen = false;
    for (w.events) |line| switch (line.ev) {
        .launched => |l| {
            seen = true;
            try testing.expectEqual(model.LaunchMode.fresh, l.mode);
            try testing.expectEqual(@as(usize, 36), l.session_id.?.len);
        },
        else => {},
    };
    try testing.expect(seen);
    try testing.expectEqual(model.LaunchMode.fresh, findEffect(w.effects, .launch).?.launch.mode);
}

test "custom harness worktree is refused" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    try world(&f);
    const r = try f.refusal(.{ .agent = "sabaoth" }, .{ .spawn = .{ .slug = "wt", .agent = .custom, .harness = "codex", .worktree = true } }, .bad_input);
    try testing.expectEqualStrings("worktree is for Claude Familiars.", r.message);
    _ = try f.ok(.{ .agent = "sabaoth" }, .{ .spawn = .{ .slug = "wt2", .agent = .claude, .worktree = true } });
}

test "retire is refused while Familiars are live" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const summoned = try f.summon("Sabaoth");
    _ = try f.spawn("sabaoth", "fix-auth", .claude);
    try f.move("sabaoth/fix-auth", .working);
    _ = try f.spawn("sabaoth", "old", .claude);
    try f.move("sabaoth/old", .paused);
    const r = try f.refusal(.user, .{ .retire = .{ .archon = "Sabaoth" } }, .conflict);
    try testing.expect(contains(r.message, "Pause or finish these first: fix-auth."));
    _ = try f.ok(.{ .agent = "sabaoth/fix-auth" }, .{ .done = .{ .summary = "ok" } });
    const ret = try f.ok(.user, .{ .retire = .{ .archon = "Sabaoth" } });
    try testing.expectEqual(model.AgentState.retired, f.st.get("sabaoth").?.state);
    try testing.expectEqual(@as(i64, 0), findEffect(ret.effects, .close_session).?.close_session.wait_idle_ms);
    try f.no(.user, .{ .@"resume" = .{ .familiar = "sabaoth/old" } }, .bad_state);
    try testing.expect(routing.authenticate(&f.st, identity.hash("admin"), "sabaoth", &tokenOf(summoned)) == null);
    try f.no(.user, .{ .retire = .{ .archon = "sabaoth" } }, .bad_state);
}

test "only the user retires an Archon" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    try world(&f);
    _ = try f.summon("Iao");
    try f.no(.{ .agent = "sabaoth" }, .{ .retire = .{ .archon = "Sabaoth" } }, .forbidden);
    try f.no(.{ .agent = "iao" }, .{ .retire = .{ .archon = "Sabaoth" } }, .forbidden);
    try f.no(.{ .agent = "sabaoth/fix-auth" }, .{ .retire = .{ .archon = "Sabaoth" } }, .forbidden);
    try f.no(.system, .{ .retire = .{ .archon = "Sabaoth" } }, .forbidden);
}

test "a process that ends is lost only when unexpected" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    const live = [_]struct { []const u8, model.AgentState }{ .{ "s1", .starting }, .{ "s2", .working }, .{ "s3", .waiting }, .{ "s4", .blocked } };
    for (live) |c| {
        const id = try std.fmt.allocPrint(try f.arena(), "sabaoth/{s}", .{c[0]});
        _ = try f.spawn("sabaoth", c[0], .claude);
        if (c[1] != .starting) try f.move(id, c[1]);
        const g = try f.ok(.system, .{ .gone = .{ .agent = id } });
        try testing.expectEqual(model.AgentState.lost, f.st.get(id).?.state);
        const lost_mail = g.events[1].ev.mail_sent;
        try testing.expectEqualStrings("sabaoth", lost_mail.to);
        try testing.expect(contains(lost_mail.text, "process ended unexpectedly"));
    }
    const ends = [_]struct { []const u8, model.AgentState, model.AgentState }{
        .{ "p1", .pausing, .paused }, .{ "p2", .paused, .paused }, .{ "p3", .done, .done }, .{ "p4", .failed, .failed },
    };
    for (ends) |c| {
        const id = try std.fmt.allocPrint(try f.arena(), "sabaoth/{s}", .{c[0]});
        _ = try f.spawn("sabaoth", c[0], .claude);
        try f.move(id, c[1]);
        const g = try f.ok(.system, .{ .gone = .{ .agent = id } });
        try testing.expectEqual(c[2], f.st.get(id).?.state);
        if (c[1] == .pausing) try testing.expectEqual(@as(i64, 0), findEffect(g.effects, .close_tab).?.close_tab.wait_idle_ms);
    }
    _ = try f.summon("Iao");
    const gi = try f.ok(.system, .{ .gone = .{ .agent = "iao" } });
    try testing.expectEqual(model.AgentState.lost, f.st.get("iao").?.state);
    try testing.expectEqual(model.AskKind.alert, gi.events[gi.events.len - 1].ev.ask_opened.kind);
    try testing.expect(contains(gi.events[gi.events.len - 1].ev.ask_opened.text, "Iao's process ended unexpectedly. Wake it to resume its chat."));

    const archons = [_]struct { []const u8, model.AgentState, model.AgentState }{
        .{ "Horaios", .sleeping_requested, .sleeping }, .{ "Adonaios", .sleeping, .sleeping }, .{ "Ailoaios", .retired, .retired },
    };
    for (archons) |c| {
        const o = try f.summon(c[0]);
        const id = o.events[0].ev.archon_summoned.id;
        try f.move(id, c[1]);
        _ = try f.ok(.system, .{ .gone = .{ .agent = id } });
        try testing.expectEqual(c[2], f.st.get(id).?.state);
    }
    try f.no(.system, .{ .gone = .{ .agent = "nobody" } }, .no_such_agent);
}

test "the long-run report fires once" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    try world(&f);
    const two_hours: i64 = 2 * 60 * 60 * 1000;
    f.now = t0 + two_hours - 1;
    try testing.expectEqual(@as(usize, 0), (try f.ok(.system, .tick)).events.len);
    f.now = t0 + two_hours;
    const report = try f.ok(.system, .tick);
    try testing.expectEqual(@as(usize, 2), report.events.len);
    try testing.expect(report.events[0].ev == .long_run_reported);
    try testing.expect(contains(report.events[1].ev.mail_sent.text, "fix-auth has been running for 2h 00m."));
    try testing.expectEqualStrings("sabaoth", report.effects[0].notify_mail.agent);
    try testing.expectEqual(@as(usize, 0), (try f.ok(.system, .tick)).events.len);
}

test "signs of life undo lost" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    try world(&f);
    _ = try f.ok(.system, .{ .gone = .{ .agent = "sabaoth/fix-auth" } });
    _ = try f.ok(.{ .agent = "sabaoth/fix-auth" }, .{ .set_state = .{ .state = .working } });
    try testing.expectEqual(model.AgentState.working, f.st.get("sabaoth/fix-auth").?.state);

    _ = try f.ok(.system, .{ .gone = .{ .agent = "sabaoth" } });
    try testing.expectEqual(@as(usize, 1), (try f.st.openAsks(try f.arena())).len);
    _ = try f.ok(.{ .agent = "sabaoth" }, .{ .set_state = .{ .state = .working } });
    try testing.expectEqual(model.AgentState.working, f.st.get("sabaoth").?.state);
    try testing.expectEqual(@as(usize, 0), (try f.st.openAsks(try f.arena())).len);
}

test "a user's pause tells the Archon" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    try world(&f);
    _ = try f.spawn("sabaoth", "tests", .claude);
    const p = try f.ok(.user, .{ .pause = .{ .familiar = "tests" } });
    try testing.expectEqual(@as(usize, 3), p.events.len);
    try testing.expectEqualStrings("sabaoth/tests", p.events[1].ev.mail_sent.to);
    try testing.expectEqualStrings("sabaoth", p.events[2].ev.mail_sent.to);
    try testing.expect(!p.events[2].ev.mail_sent.instruction);
    try testing.expect(contains(p.events[2].ev.mail_sent.text, "The user paused tests. Re-scope its task"));
    const own = try f.ok(.{ .agent = "sabaoth" }, .{ .pause = .{ .familiar = "fix-auth" } });
    try testing.expectEqual(@as(usize, 2), own.events.len);
    try testing.expectEqualStrings("sabaoth/fix-auth", own.events[1].ev.mail_sent.to);
    try f.no(.{ .agent = "sabaoth/tests" }, .{ .pause = .{ .familiar = "fix-auth" } }, .forbidden);
}

test "lifecycle text is checked" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    try world(&f);
    const too_long: [65_537]u8 = @splat('a');
    const bad = [_][]const u8{ "\xff", &too_long, " \n" };
    for (bad) |t| {
        try f.no(.{ .agent = "sabaoth/fix-auth" }, .{ .codex_add = .{ .text = t } }, .bad_input);
        try f.no(.{ .agent = "sabaoth/fix-auth" }, .{ .done = .{ .summary = t } }, .bad_input);
        try f.no(.{ .agent = "sabaoth/fix-auth" }, .{ .fail = .{ .reason = t } }, .bad_input);
        try f.no(.user, .{ .retire = .{ .archon = "sabaoth", .summary = t } }, .bad_input);
    }
}

test "a fresh resume starts a new conversation" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    try world(&f);
    const first = f.st.get("sabaoth/fix-auth").?.session_id.?;
    _ = try f.ok(.{ .agent = "sabaoth" }, .{ .pause = .{ .familiar = "fix-auth" } });
    _ = try f.ok(.{ .agent = "sabaoth/fix-auth" }, .{ .codex_add = .{ .kind = .checkpoint, .text = "cp" } });
    const r = try f.ok(.{ .agent = "sabaoth" }, .{ .@"resume" = .{ .familiar = "fix-auth", .fresh = true } });
    try testing.expectEqual(model.LaunchMode.fresh, findEffect(r.effects, .launch).?.launch.mode);
    try testing.expect(!std.mem.eql(u8, first, f.st.get("sabaoth/fix-auth").?.session_id.?));
}

test "a resumed Familiar isn't told to stop again" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    try world(&f);
    const p = try f.ok(.{ .agent = "sabaoth" }, .{ .pause = .{ .familiar = "fix-auth" } });
    const pause_mail = p.events[1].seq;
    f.now += 120_000;
    _ = try f.ok(.system, .tick);
    _ = try f.ok(.{ .agent = "sabaoth" }, .{ .send = .{ .to = "fix-auth", .text = "new plan" } });
    const r = try f.ok(.{ .agent = "sabaoth" }, .{ .@"resume" = .{ .familiar = "fix-auth" } });
    try testing.expectEqual(pause_mail, r.events[0].ev.mail_withdrawn.mail);
    const unread = try f.st.unread(try f.arena(), "sabaoth/fix-auth");
    try testing.expectEqual(@as(usize, 1), unread.len);
    try testing.expectEqualStrings("new plan", unread[0].text);

    _ = try f.summon("Iao");
    _ = try f.ok(.user, .{ .sleep = .{ .archon = "Iao" } });
    f.now += 120_000;
    _ = try f.ok(.system, .tick);
    try testing.expectEqual(model.AgentState.sleeping, f.st.get("iao").?.state);
    const w = try f.ok(.user, .{ .wake = .{ .archon = "Iao" } });
    try testing.expect(w.events[0].ev == .mail_withdrawn);
    try testing.expectEqual(@as(usize, 0), try mailsTo(&f, "iao"));
}

test "pausing a Familiar stuck at a prompt is immediate" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    try world(&f);
    _ = try f.spawn("sabaoth", "tests", .claude);
    try f.raw(.{ .ask_opened = .{ .archon = "sabaoth", .agent = "sabaoth/tests", .kind = .prompt, .text = "stuck" } });
    const prompt_seq = f.st.nextSeq() - 1;
    const p = try f.ok(.user, .{ .pause = .{ .familiar = "tests" } });
    try testing.expectEqual(model.AgentState.paused, f.st.get("sabaoth/tests").?.state);
    try testing.expectEqual(model.AskClose.resolved, f.st.askBySeq(prompt_seq).?.closed.?);
    try testing.expectEqual(@as(usize, 0), try mailsTo(&f, "sabaoth/tests"));
    try testing.expectEqual(@as(usize, 1), try mailsTo(&f, "sabaoth"));
    try testing.expectEqual(@as(i64, 0), findEffect(p.effects, .close_tab).?.close_tab.wait_idle_ms);
    try testing.expectEqual(model.AgentState.pausing, p.events[0].ev.state_changed.to);
}

test "a waiting Archon goes idle when its last Familiar leaves" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    try world(&f);
    _ = try f.ok(.{ .agent = "sabaoth" }, .{ .pause = .{ .familiar = "fix-auth" } });
    try f.move("sabaoth", .waiting);
    const cp = try f.ok(.{ .agent = "sabaoth/fix-auth" }, .{ .codex_add = .{ .kind = .checkpoint, .text = "cp" } });
    const last = cp.events[cp.events.len - 1].ev.state_changed;
    try testing.expectEqualStrings("sabaoth", last.agent);
    try testing.expectEqual(model.AgentState.idle, last.to);
    try testing.expectEqual(machine.Cause.familiars_changed, last.cause);
}

test "a lost Archon's question is withdrawn" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    try world(&f);
    const asked = try f.ok(.{ .agent = "sabaoth" }, .{ .ask = .{ .text = "Clerk or Auth.js?" } });
    const g = try f.ok(.system, .{ .gone = .{ .agent = "sabaoth" } });
    try testing.expectEqual(model.AskClose.withdrawn, g.events[0].ev.ask_closed.how);
    try testing.expectEqual(model.AgentState.lost, g.events[1].ev.state_changed.to);
    try testing.expect(std.mem.endsWith(u8, g.events[2].ev.ask_opened.text, "Its open question was: Clerk or Auth.js?"));
    try f.no(.user, .{ .answer = .{ .ask = asked.events[0].seq, .text = "Clerk" } }, .bad_input);
}

test "any accepted command revives a lost agent" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    try world(&f);
    _ = try f.spawn("sabaoth", "tests", .claude);
    _ = try f.ok(.system, .{ .gone = .{ .agent = "sabaoth/fix-auth" } });
    const s = try f.ok(.{ .agent = "sabaoth/fix-auth" }, .{ .send = .{ .to = "archon", .text = "still here" } });
    const first = s.events[0].ev.state_changed;
    try testing.expectEqual(model.AgentState.lost, first.from);
    try testing.expectEqual(model.AgentState.working, first.to);
    try testing.expectEqual(machine.Cause.alive, first.cause);
    try testing.expect(s.events[1].ev == .mail_sent);

    _ = try f.ok(.system, .{ .gone = .{ .agent = "sabaoth/tests" } });
    try f.no(.{ .agent = "sabaoth/tests" }, .{ .send = .{ .to = "user", .text = "x" } }, .bad_route);
    try testing.expectEqual(model.AgentState.lost, f.st.get("sabaoth/tests").?.state);
    const noop = try f.ok(.{ .agent = "sabaoth/tests" }, .{ .mark_read = .{ .through = 0 } });
    try testing.expectEqual(@as(usize, 1), noop.events.len);
    try testing.expectEqual(model.AgentState.working, f.st.get("sabaoth/tests").?.state);
}

test "retire with summary writes the Seal Codex entry" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    const r = try f.ok(.user, .{ .retire = .{ .archon = "Sabaoth", .summary = "login shipped" } });
    try testing.expectEqual(@as(i64, 0), findEffect(r.effects, .close_session).?.close_session.wait_idle_ms);
    try testing.expectEqualStrings("Retired: login shipped · Seal: codex/sabaoth/seal.svg", r.events[0].ev.codex_added.text);
    try testing.expectEqual(model.AgentState.retired, f.st.get("sabaoth").?.state);
}

// ---- Task 11: OSC 7501, conversations and the properties --------------------

fn status(state: model.ProgramState) model.ProgramStatus {
    return .{ .state = state };
}

test "liveness from program status" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    _ = try f.spawn("sabaoth", "tests", .claude);
    const w = try f.ok(.system, .{ .program_status = .{ .agent = "sabaoth/tests", .status = status(.working) } });
    try testing.expectEqual(model.AgentState.working, f.st.get("sabaoth/tests").?.state);
    try testing.expectEqualStrings(owl_icon ++ " tests · working", w.effects[0].set_title.title);
    _ = try f.ok(.system, .{ .program_status = .{ .agent = "sabaoth/tests", .status = status(.idle) } });
    try testing.expectEqual(model.AgentState.waiting, f.st.get("sabaoth/tests").?.state);

    _ = try f.ok(.system, .{ .program_status = .{ .agent = "sabaoth", .status = status(.done) } });
    try testing.expectEqual(model.AgentState.waiting, f.st.get("sabaoth").?.state);
    _ = try f.summon("Iao");
    _ = try f.ok(.system, .{ .program_status = .{ .agent = "iao", .status = status(.@"error") } });
    try testing.expectEqual(model.AgentState.idle, f.st.get("iao").?.state);

    _ = try f.ok(.system, .{ .program_status = .{ .agent = "iao", .status = status(.working) } });
    _ = try f.ok(.{ .agent = "iao" }, .{ .ask = .{ .text = "which?" } });
    _ = try f.ok(.system, .{ .program_status = .{ .agent = "iao", .status = status(.idle) } });
    _ = try f.ok(.system, .{ .program_status = .{ .agent = "iao", .status = status(.working) } });
    try testing.expectEqual(model.AgentState.asking, f.st.get("iao").?.state);
    try f.no(.system, .{ .program_status = .{ .agent = "nobody", .status = status(.idle) } }, .no_such_agent);
}

test "a stuck prompt raises one ask and clears itself" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    _ = try f.spawn("sabaoth", "tests", .claude);
    const blocked: model.ProgramStatus = .{ .state = .blocked, .kind = .permission, .msg = "Approve Bash: mkdir x" };
    const b = try f.ok(.system, .{ .program_status = .{ .agent = "sabaoth/tests", .status = blocked } });
    try testing.expectEqual(@as(usize, 1), b.events.len);
    const k = b.events[0].ev.ask_opened;
    try testing.expectEqual(model.AskKind.prompt, k.kind);
    try testing.expectEqualStrings("sabaoth", k.archon);
    try testing.expectEqualStrings("sabaoth/tests", k.agent);
    try testing.expectEqualStrings("tests (Sabaoth) is stuck at a permission prompt: Approve Bash: mkdir x", k.text);
    try testing.expectEqual(model.AgentState.working, f.st.get("sabaoth").?.state);
    const again = try f.ok(.system, .{ .program_status = .{ .agent = "sabaoth/tests", .status = blocked } });
    try testing.expectEqual(@as(usize, 0), again.events.len);
    _ = try f.ok(.system, .{ .program_status = .{ .agent = "sabaoth/tests", .status = status(.working) } });
    try testing.expectEqual(model.AskClose.resolved, f.st.askBySeq(b.events[0].seq).?.closed.?);

    const own = try f.ok(.system, .{ .program_status = .{ .agent = "sabaoth", .status = .{ .state = .blocked } } });
    try testing.expectEqualStrings("Sabaoth is stuck at a question prompt", own.events[0].ev.ask_opened.text);

    try f.move("sabaoth/tests", .done);
    const stale = try f.ok(.system, .{ .program_status = .{ .agent = "sabaoth/tests", .status = blocked } });
    try testing.expectEqual(@as(usize, 0), stale.events.len);
}

test "binding Rex ids" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    try world(&f);
    const b = try f.ok(.system, .{ .bind_rex = .{ .agent = "sabaoth/fix-auth", .session_id = "session:1", .window_id = "window:2", .block_id = "block:3" } });
    try testing.expect(b.events[0].ev == .rex_bound);
    try testing.expectEqualStrings("sabaoth/fix-auth", f.st.agentByBlock("block:3").?.id);
    try f.no(.{ .agent = "sabaoth" }, .{ .bind_rex = .{ .agent = "sabaoth/fix-auth", .session_id = "s", .window_id = "w", .block_id = "b" } }, .forbidden);
    try f.no(.system, .{ .bind_rex = .{ .agent = "sabaoth/fix-auth", .session_id = "s\x07", .window_id = "w", .block_id = "b" } }, .bad_input);
    try f.no(.system, .{ .bind_rex = .{ .agent = "nobody", .session_id = "s", .window_id = "w", .block_id = "b" } }, .no_such_agent);
}

test "a refused command changes nothing" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    try world(&f);
    // Earlier tests send every refusal through no(), which compares the
    // snapshot and nextSeq. These cover the commands and callers they missed.
    try f.no(.{ .agent = "sabaoth" }, .{ .sleep = .{} }, .forbidden);
    try f.no(.user, .{ .sleep = .{ .archon = "Barbelo" } }, .no_such_agent);
    try f.no(.{ .agent = "sabaoth" }, .{ .dismiss = .{ .ask = 1 } }, .forbidden);
    try f.no(.user, .{ .mark_read = .{ .through = 1 } }, .forbidden);
    try f.no(.user, .{ .codex_add = .{ .text = "x" } }, .forbidden);
    try f.no(.user, .prompt_submitted, .forbidden);
    try f.no(.user, .{ .ask = .{ .text = "x" } }, .forbidden);
    try f.no(.user, .{ .done = .{ .summary = "x" } }, .forbidden);
    try f.no(.user, .{ .pause = .{ .familiar = "nobody" } }, .no_such_agent);
    try f.no(.user, .{ .wake = .{ .archon = "nobody" } }, .no_such_agent);
    try f.no(.{ .agent = "sabaoth" }, .{ .@"resume" = .{ .familiar = "fix-auth" } }, .bad_state);
    try f.no(.{ .agent = "sabaoth/fix-auth" }, .{ .retire = .{ .archon = "Sabaoth" } }, .forbidden);
}

/// Runs a command, keeps its events, and checks each state change has its title.
const Script = struct {
    f: *Fixture,
    /// One arena for the whole script, so lines can grow in it.
    a: std.mem.Allocator,
    lines: std.ArrayList(event.Line) = .empty,
    changes: usize = 0,

    fn go(s: *Script, caller: routing.Caller, cmd: core.Command) !void {
        _ = try s.got(caller, cmd);
    }

    /// go, handing back the command's outcome.
    fn got(s: *Script, caller: routing.Caller, cmd: core.Command) !core.Outcome {
        const o = try s.f.ok(caller, cmd);
        try s.lines.appendSlice(s.a, o.events);
        var titles: std.ArrayList(core.Effect) = .empty;
        for (o.effects) |e| if (e == .set_title) try titles.append(s.a, e);
        var i: usize = 0;
        for (o.events) |l| {
            if (l.ev != .state_changed) continue;
            const c = l.ev.state_changed;
            const a = s.f.st.get(c.agent).?;
            try testing.expect(i < titles.items.len);
            try testing.expectEqualStrings(c.agent, titles.items[i].set_title.agent);
            try testing.expectEqualStrings(try model.title(try s.f.arena(), a.role, a.name, a.kind, c.to), titles.items[i].set_title.title);
            i += 1;
        }
        try testing.expectEqual(titles.items.len, i);
        s.changes += i;
        return o;
    }
};

fn fullLife(s: *Script) !void {
    const f = s.f;
    const sab: routing.Caller = .{ .agent = "sabaoth" };
    const fix: routing.Caller = .{ .agent = "sabaoth/fix-auth" };
    const tests: routing.Caller = .{ .agent = "sabaoth/tests" };
    try s.go(.user, .{ .summon = .{ .name = "Sabaoth", .goal = "ship the login redesign", .cwd = "C:\\work\\app" } });
    try s.go(sab, .{ .spawn = .{ .slug = "fix-auth", .agent = .claude } });
    try s.go(sab, .{ .spawn = .{ .slug = "tests", .agent = .claude } });
    try s.go(.system, .{ .bind_rex = .{ .agent = "sabaoth/fix-auth", .session_id = "session:1", .window_id = "window:2", .block_id = "block:3" } });
    try s.go(.system, .{ .program_status = .{ .agent = "sabaoth/fix-auth", .status = status(.working) } });
    try s.go(.system, .{ .program_status = .{ .agent = "sabaoth/tests", .status = status(.working) } });
    try s.go(fix, .{ .send = .{ .to = "archon", .text = "schema migrated; tests next?" } });
    const asked_mail = f.st.nextSeq() - 1;
    try s.go(sab, .{ .mark_read = .{ .through = asked_mail } });
    try s.go(sab, .{ .send = .{ .to = "fix-auth", .text = "yes, go on", .reply_to = asked_mail } });
    try s.go(sab, .{ .ask = .{ .text = "Clerk or Auth.js?", .choices = &.{ "Clerk", "Auth.js" } } });
    try s.go(.user, .{ .answer = .{ .ask = f.st.nextSeq() - 2, .text = "Clerk" } });
    try s.go(.system, .{ .program_status = .{ .agent = "sabaoth/tests", .status = .{ .state = .blocked, .kind = .permission, .msg = "Approve Bash: mkdir x" } } });
    try s.go(.system, .{ .program_status = .{ .agent = "sabaoth/tests", .status = status(.working) } });
    try s.go(sab, .{ .pause = .{ .familiar = "tests" } });
    try s.go(tests, .{ .codex_add = .{ .kind = .checkpoint, .text = "half the suite passes" } });
    try s.go(sab, .{ .@"resume" = .{ .familiar = "tests" } });
    try s.go(fix, .{ .done = .{ .summary = "migrated the schema" } });
    f.now += 2 * 60 * 60 * 1000;
    try s.go(.system, .tick);
    try s.go(.user, .{ .sleep = .{ .archon = "Sabaoth" } });
    f.now += 120_000;
    try s.go(.system, .tick);
    try s.go(.user, .{ .wake = .{ .archon = "Sabaoth" } });
    try s.go(.system, .{ .program_status = .{ .agent = "sabaoth/tests", .status = status(.working) } });
    try s.go(tests, .{ .done = .{ .summary = "the suite passes" } });
    try s.go(.user, .{ .retire = .{ .archon = "Sabaoth" } });
    try s.go(.user, .{ .summon = .{ .name = "Sabaoth", .goal = "the next goal", .cwd = "C:\\work\\app" } });
}

test "replay rebuilds the same state" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    var s: Script = .{ .f = &f, .a = try f.arena() };
    try fullLife(&s);
    try testing.expectEqualStrings("sabaoth-2", f.st.activeArchon("Sabaoth").?.id);

    var log: std.ArrayList(u8) = .empty;
    const a = try f.arena();
    for (s.lines.items) |l| {
        try log.appendSlice(a, try event.encode(a, l));
        try log.append(a, '\n');
    }
    var copy = State.init(testing.allocator);
    defer copy.deinit();
    var diag: state_mod.ReplayDiag = .{};
    try copy.replay(log.items, &diag);
    try testing.expect(!diag.torn_tail);
    try testing.expectEqual(s.lines.items.len, diag.lines);
    var aw: std.Io.Writer.Allocating = .init(a);
    try copy.writeSnapshot(&aw.writer);
    try testing.expectEqualStrings(try f.snap(), aw.written());
}

test "every state change has its title" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    var s: Script = .{ .f = &f, .a = try f.arena() };
    try fullLife(&s);
    // working x2, asking and back, pausing, paused, starting, done, sleeping
    // requested, sleeping, working, working, done, retired.
    try testing.expectEqual(@as(usize, 14), s.changes);
}

// ---- Final review fixes ---------------------------------------------------

test "every self-command from a lost Archon with an open alert" {
    const Case = struct { name: []const u8, cmd: core.Command };
    const cases = [_]Case{
        .{ .name = "set_state", .cmd = .{ .set_state = .{ .state = .working } } },
        .{ .name = "send", .cmd = .{ .send = .{ .to = "Iao", .text = "hi" } } },
        .{ .name = "mark_read", .cmd = .{ .mark_read = .{ .through = 1 } } },
        .{ .name = "ask", .cmd = .{ .ask = .{ .text = "which?" } } },
        .{ .name = "prompt_submitted", .cmd = .prompt_submitted },
        .{ .name = "codex_add", .cmd = .{ .codex_add = .{ .text = "note" } } },
        .{ .name = "spawn", .cmd = .{ .spawn = .{ .slug = "x", .agent = .claude } } },
    };
    for (cases) |c| {
        var f: Fixture = undefined;
        f.init();
        defer f.deinit();
        _ = try f.summon("Sabaoth");
        _ = try f.summon("Iao");
        _ = try f.ok(.system, .{ .gone = .{ .agent = "sabaoth" } });
        _ = f.ok(.{ .agent = "sabaoth" }, c.cmd) catch |err| {
            std.debug.print("case {s}\n", .{c.name});
            return err;
        };
        try testing.expect(f.st.get("sabaoth").?.state != .lost);
        for (try f.st.openAsks(try f.arena())) |k| try testing.expect(k.kind != .alert);
    }
}

test "every self-command from a lost Familiar" {
    const Case = struct { name: []const u8, cmd: core.Command };
    const cases = [_]Case{
        .{ .name = "set_state", .cmd = .{ .set_state = .{ .state = .waiting } } },
        .{ .name = "send", .cmd = .{ .send = .{ .to = "archon", .text = "hi" } } },
        .{ .name = "mark_read", .cmd = .{ .mark_read = .{ .through = 1 } } },
        .{ .name = "codex_add", .cmd = .{ .codex_add = .{ .kind = .checkpoint, .text = "cp" } } },
        .{ .name = "done", .cmd = .{ .done = .{ .summary = "ok" } } },
        .{ .name = "fail", .cmd = .{ .fail = .{ .reason = "no" } } },
    };
    for (cases) |c| {
        var f: Fixture = undefined;
        f.init();
        defer f.deinit();
        _ = try f.summon("Sabaoth");
        _ = try f.spawn("sabaoth", "tests", .claude);
        _ = try f.ok(.system, .{ .gone = .{ .agent = "sabaoth/tests" } });
        _ = f.ok(.{ .agent = "sabaoth/tests" }, c.cmd) catch |err| {
            std.debug.print("case {s}\n", .{c.name});
            return err;
        };
        try testing.expect(f.st.get("sabaoth/tests").?.state != .lost);
    }
}

test "resuming into a closed session recreates it" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    try world(&f);
    _ = try f.ok(.user, .{ .sleep = .{ .archon = "Sabaoth" } });
    _ = try f.ok(.{ .agent = "sabaoth" }, .{ .codex_add = .{ .kind = .checkpoint, .text = "cp" } });
    _ = try f.ok(.user, .{ .pause = .{ .familiar = "fix-auth" } });
    const cp = try f.ok(.{ .agent = "sabaoth/fix-auth" }, .{ .codex_add = .{ .kind = .checkpoint, .text = "cp" } });
    try testing.expect(findEffect(cp.effects, .close_session) != null);
    const r = try f.ok(.user, .{ .@"resume" = .{ .familiar = "fix-auth" } });
    const tags = try tagsOf(try f.arena(), r.effects);
    try testing.expectEqual(std.meta.Tag(core.Effect).create_session, tags[0]);
    try testing.expectEqual(std.meta.Tag(core.Effect).launch, tags[1]);
    try testing.expectEqualStrings("sabaoth", r.effects[0].create_session.archon);
}

test "refusals for finished agents say what to do" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    try world(&f);
    _ = try f.ok(.{ .agent = "sabaoth/fix-auth" }, .{ .done = .{ .summary = "ok" } });
    const again = try f.refusal(.{ .agent = "sabaoth/fix-auth" }, .{ .done = .{ .summary = "again" } }, .bad_state);
    try testing.expect(contains(again.message, "already done"));
    try testing.expect(!contains(again.message, "now"));
    const res = try f.refusal(.user, .{ .@"resume" = .{ .familiar = "sabaoth/fix-auth" } }, .bad_state);
    try testing.expect(contains(res.message, "Spawn a new Familiar"));
    try testing.expect(!contains(res.message, "now"));
    const mail = try f.refusal(.{ .agent = "sabaoth" }, .{ .send = .{ .to = "fix-auth", .text = "x" } }, .bad_state);
    try testing.expect(contains(mail.message, "Spawn a new Familiar"));
}

test "nudge_missed opens one stuck ask, and the agent reading its mail closes it" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    try mailWorld(&f);
    const o = try f.ok(.system, .{ .nudge_missed = .{ .agent = "sabaoth/fix-auth" } });
    try testing.expectEqual(@as(usize, 1), o.events.len);
    const opened = o.events[0].ev.ask_opened;
    try testing.expectEqual(model.AskKind.prompt, opened.kind);
    try testing.expectEqualStrings("sabaoth", opened.archon);
    try testing.expectEqualStrings("sabaoth/fix-auth", opened.agent);
    try testing.expectEqualStrings("fix-auth (Sabaoth) didn't take a typed mail notice. Its tab may be showing a dialog: jump to it and clear it, then dismiss this so the notice is typed again, or pause it.", opened.text);
    const again = try f.ok(.system, .{ .nudge_missed = .{ .agent = "sabaoth/fix-auth" } });
    try testing.expectEqual(@as(usize, 0), again.events.len);

    const read = try f.ok(.{ .agent = "sabaoth/fix-auth" }, .{ .mark_read = .{ .through = f.st.nextSeq() - 1 } });
    var closed = false;
    for (read.events) |e| if (e.ev == .ask_closed) {
        closed = e.ev.ask_closed.ask == o.events[0].seq and e.ev.ask_closed.how == .resolved;
    };
    try testing.expect(closed);

    // The stuck rule holds for it: the user's pause goes straight to paused.
    _ = try f.ok(.system, .{ .nudge_missed = .{ .agent = "sabaoth/fix-auth" } });
    _ = try f.ok(.user, .{ .pause = .{ .familiar = "fix-auth" } });
    try testing.expectEqual(model.AgentState.paused, f.st.get("sabaoth/fix-auth").?.state);

    // An Archon files it under itself; a non-blocked status closes it (accepted).
    const arch = try f.ok(.system, .{ .nudge_missed = .{ .agent = "sabaoth" } });
    try testing.expectEqualStrings("Sabaoth didn't take a typed mail notice. Its tab may be showing a dialog: jump to it and clear it, then dismiss this so the notice is typed again.", arch.events[0].ev.ask_opened.text);
    try testing.expectEqualStrings("sabaoth", arch.events[0].ev.ask_opened.archon);
    const idle = try f.ok(.system, .{ .program_status = .{ .agent = "sabaoth", .status = .{ .state = .idle } } });
    var closed2 = false;
    for (idle.events) |e| if (e.ev == .ask_closed) {
        closed2 = e.ev.ask_closed.ask == arch.events[0].seq;
    };
    try testing.expect(closed2);
}

test "nudge_missed is Pleroma's own, and does nothing for a closed agent" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    try mailWorld(&f);
    try f.no(.user, .{ .nudge_missed = .{ .agent = "sabaoth/fix-auth" } }, .forbidden);
    try f.no(.{ .agent = "sabaoth" }, .{ .nudge_missed = .{ .agent = "sabaoth/fix-auth" } }, .forbidden);
    try f.no(.system, .{ .nudge_missed = .{ .agent = "ghost" } }, .no_such_agent);
    _ = try f.ok(.{ .agent = "sabaoth/fix-auth" }, .{ .done = .{ .summary = "x" } });
    const none = try f.ok(.system, .{ .nudge_missed = .{ .agent = "sabaoth/fix-auth" } });
    try testing.expectEqual(@as(usize, 0), none.events.len);
}

test "codex_add refuses the genesis and oracle kinds" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    for ([_]model.CodexKind{ .genesis, .oracle }) |k| {
        const r = try f.refusal(.{ .agent = "sabaoth" }, .{ .codex_add = .{ .kind = k, .text = "forged" } }, .bad_input);
        try testing.expectEqualStrings("kind must be note, decision, result, checkpoint or files.", r.message);
    }
    _ = try f.ok(.{ .agent = "sabaoth" }, .{ .codex_add = .{ .kind = .files, .text = "a.zig" } });
}

// ---- the Quantum Kamea ----------------------------------------------------------

/// A transform byte then a burst of zeros: every sample lands on cell 0.
fn zeroBurst(comptime transform: u8) [1025]u8 {
    var b: [1025]u8 = @splat(0);
    b[0] = transform;
    return b;
}

fn eventTags(o: core.Outcome) ![]const std.meta.Tag(event.Event) {
    const out = try testing.allocator.alloc(std.meta.Tag(event.Event), o.events.len);
    for (o.events, out) |l, *t| t.* = l.ev;
    return out;
}

test "without quantum, summon casts no genesis" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const o = try f.ok(.user, .{ .summon = .{ .goal = "g", .cwd = "C:\\w" } });
    const t = try eventTags(o);
    defer testing.allocator.free(t);
    try testing.expectEqualSlices(std.meta.Tag(event.Event), &.{ .archon_summoned, .launched }, t);
    try testing.expectEqualStrings("Ialdabaoth", f.st.get("ialdabaoth").?.name);
    try testing.expect(f.st.genesisOf("ialdabaoth") == null);
}

test "with quantum, summon emits the genesis and its Codex line" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const bytes = zeroBurst(1); // r90
    f.useEntropy(&bytes, .anu_qrng);
    const o = try f.summon("Ialdabaoth");
    const t = try eventTags(o);
    defer testing.allocator.free(t);
    try testing.expectEqualSlices(std.meta.Tag(event.Event), &.{ .archon_summoned, .launched, .kamea_genesis, .codex_added }, t);
    try testing.expectEqual(@as(usize, 1025), f.fixed.pos);

    const g = o.events[2].ev.kamea_genesis;
    try testing.expectEqualStrings("ialdabaoth", g.archon);
    try testing.expectEqual(types.Provenance.anu_qrng, g.provenance);
    try testing.expectEqual(square.Transform.r90, g.transform);
    try testing.expectEqual(@as(u32, 1024), g.samples);
    // r90 of Saturn is 8 3 4 / 1 5 9 / 6 7 2: cell 0 holds 8, cell 1 (the Void, by the lower-index tie) 3.
    try testing.expectEqual(@as(u8, 8), g.attractor.value);
    try testing.expectEqual(@as(u8, 3), g.void.value);
    try testing.expectApproxEqAbs(@as(f64, 90.50966799187809), g.attractor.z, 1e-9);
    try testing.expectEqualStrings("row 1", g.magic_line.?);
    try testing.expect(!g.name_drawn);

    const entry = o.events[3].ev.codex_added;
    try testing.expectEqual(model.CodexKind.genesis, entry.kind);
    try testing.expectEqualStrings("ialdabaoth", entry.agent);
    try testing.expectEqualStrings(
        "Genesis: Saturn, order 3 · transform r90 · Attractor 8 at row 1, col 1 (z 90.51) · Void 3 at row 1, col 2 (z -11.31) · power 90.51 · magic line row 1 · anu_qrng",
        entry.text,
    );
    try testing.expectEqual(square.Transform.r90, f.st.genesisOf("ialdabaoth").?.ev.transform);
    try testing.expectEqual(@as(usize, 1), countTag(o.effects, .refresh_codex));
}

test "an unnamed summon draws its name by lot" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Iao");
    // Six names are free: Ialdabaoth Sabaoth Adonaios Astaphaios Ailoaios Horaios. Byte 3 picks Astaphaios.
    var bytes: [1026]u8 = @splat(0);
    bytes[0] = 3;
    f.useEntropy(&bytes, .os_fallback);
    const o = try f.ok(.user, .{ .summon = .{ .goal = "g", .cwd = "C:\\w" } });
    try testing.expectEqualStrings("Astaphaios", o.events[0].ev.archon_summoned.name);
    try testing.expectEqual(@as(usize, 1026), f.fixed.pos);
    const g = o.events[2].ev.kamea_genesis;
    try testing.expect(g.name_drawn);
    try testing.expectEqual(square.Transform.id, g.transform);
    // Venus (7) as Agrippa printed it: cell 0 holds 22.
    try testing.expectEqual(square.agrippa(7).get(0, 0), g.attractor.value);
    const text = o.events[3].ev.codex_added.text;
    try testing.expect(std.mem.startsWith(u8, text, "Genesis: Venus, order 7 · transform id · "));
    try testing.expect(std.mem.endsWith(u8, text, " · os_fallback · name drawn by os_fallback"));
}

test "a refused summon spends no entropy" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const bytes = zeroBurst(0);
    f.useEntropy(&bytes, .anu_qrng);
    try f.no(.user, .{ .summon = .{ .goal = " ", .cwd = "C:\\w" } }, .bad_input);
    try f.no(.user, .{ .summon = .{ .goal = "g", .cwd = "C:\\w\n" } }, .bad_input);
    try f.no(.user, .{ .summon = .{ .name = "Nobody", .goal = "g", .cwd = "C:\\w" } }, .bad_input);
    try f.no(.{ .agent = "x" }, .{ .summon = .{ .goal = "g", .cwd = "C:\\w" } }, .unauthorized);
    try testing.expectEqual(@as(usize, 0), f.fixed.pos);
    // With every name taken, the limit refusal comes before any draw.
    f.quantum = null;
    for (model.archon_pool) |p| _ = try f.summon(p);
    f.useEntropy(&bytes, .anu_qrng);
    try f.no(.user, .{ .summon = .{ .goal = "g", .cwd = "C:\\w" } }, .limit);
    try f.no(.user, .{ .summon = .{ .name = "Iao", .goal = "g", .cwd = "C:\\w" } }, .conflict);
    try testing.expectEqual(@as(usize, 0), f.fixed.pos);
}

test "the oracle is refused without quantum, for the user, and on bad input, spending nothing" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Ialdabaoth");
    _ = try f.spawn("ialdabaoth", "scout", .claude);
    const off = try f.refusal(.{ .agent = "ialdabaoth" }, .{ .oracle = .{ .mode = .cast } }, .bad_state);
    try testing.expectEqualStrings("The oracle is off: this server has no entropy source.", off.message);

    const bytes = zeroBurst(0);
    f.useEntropy(&bytes, .anu_qrng);
    try f.no(.user, .{ .oracle = .{ .mode = .cast } }, .forbidden);
    try f.no(.system, .{ .oracle = .{ .mode = .cast } }, .forbidden);
    const one = try f.refusal(.{ .agent = "ialdabaoth" }, .{ .oracle = .{ .mode = .lot, .options = &.{"only"} } }, .bad_input);
    try testing.expectEqualStrings("A lot needs 2 or more options.", one.message);
    try f.no(.{ .agent = "ialdabaoth" }, .{ .oracle = .{ .mode = .lot } }, .bad_input);
    var many: [82][]const u8 = @splat("x");
    const big = try f.refusal(.{ .agent = "ialdabaoth" }, .{ .oracle = .{ .mode = .cast, .options = &many } }, .bad_input);
    try testing.expectEqualStrings("At most 81 options.", big.message);
    try f.no(.{ .agent = "ialdabaoth/scout" }, .{ .oracle = .{ .mode = .cast, .options = &.{ "a", "b\nc" } } }, .bad_input);
    try f.no(.{ .agent = "ialdabaoth/scout" }, .{ .oracle = .{ .mode = .cast, .options = &.{ "a", "" } } }, .bad_input);
    try f.no(.{ .agent = "ialdabaoth/scout" }, .{ .oracle = .{ .mode = .seed, .question = "  " } }, .bad_input);
    try testing.expectEqual(@as(usize, 0), f.fixed.pos);
    // 81 options are fine.
    var most: [81][]const u8 = @splat("x");
    _ = try f.ok(.{ .agent = "ialdabaoth" }, .{ .oracle = .{ .mode = .cast, .options = &most } });
}

test "a Familiar's cast reads its Archon's transformed square" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const gen = zeroBurst(1); // r90
    f.useEntropy(&gen, .anu_qrng);
    _ = try f.summon("Ialdabaoth");
    _ = try f.spawn("ialdabaoth", "scout", .claude);
    const burst: [1024]u8 = @splat(0);
    f.useEntropy(&burst, .os_fallback);

    const o = try f.ok(.{ .agent = "ialdabaoth/scout" }, .{ .oracle = .{ .mode = .cast, .question = "Which store?" } });
    try testing.expectEqual(@as(usize, 1024), f.fixed.pos);
    const c = o.events[0].ev.kamea_cast;
    try testing.expectEqualStrings("ialdabaoth", c.archon);
    try testing.expectEqualStrings("ialdabaoth/scout", c.agent);
    try testing.expectEqual(model.OracleMode.cast, c.mode);
    try testing.expectEqual(types.Provenance.os_fallback, c.provenance);
    try testing.expectEqual(@as(u8, 8), c.attractor.value);
    try testing.expectEqual(@as(u8, 3), c.void.value);
    try testing.expectEqualStrings(oracle.strategyFor(8), c.reading_attractor);
    try testing.expectEqualStrings(oracle.strategyFor(3), c.reading_void);
    try testing.expectEqualStrings("Which store?", c.question.?);

    const entry = o.events[1].ev.codex_added;
    try testing.expectEqual(model.CodexKind.oracle, entry.kind);
    try testing.expectEqualStrings("ialdabaoth/scout", entry.agent);
    try testing.expectEqualStrings("ialdabaoth", entry.archon);
    const want = try std.fmt.allocPrint(try f.arena(), "Oracle cast · Which store? · Attractor 8 at row 1, col 1 (z 90.51): {s} · Void 3 at row 1, col 2 (z -11.31): {s} · power 90.51 · magic line row 1 · os_fallback", .{ oracle.strategyFor(8), oracle.strategyFor(3) });
    try testing.expectEqualStrings(want, entry.text);

    const r = o.oracle.?;
    try testing.expectEqual(model.OracleMode.cast, r.mode);
    try testing.expectEqual(@as(u8, 0), r.attractor.?.row);
    try testing.expectEqual(@as(u8, 1), r.void.?.col);
    try testing.expectEqualStrings(oracle.strategyFor(8), r.attractor.?.reading);
    try testing.expectEqualStrings("row 1", r.magic_line.?);
    try testing.expectEqual(@as(u64, o.events[0].seq), f.st.castOf("ialdabaoth").?.seq);

    // With options, the values read the options: 8 reads (8 - 1) mod 3 = 1, 3 reads 2.
    f.fixed.pos = 0;
    const opt = try f.ok(.{ .agent = "ialdabaoth" }, .{ .oracle = .{ .mode = .cast, .options = &.{ "postgres", "sqlite", "files" } } });
    try testing.expectEqualStrings("sqlite", opt.events[0].ev.kamea_cast.reading_attractor);
    try testing.expectEqualStrings("files", opt.events[0].ev.kamea_cast.reading_void);
    try testing.expectEqualStrings("ialdabaoth", f.st.castOf("ialdabaoth").?.ev.agent);
}

test "an Archon summoned before the Kamea casts on the plain square" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Ialdabaoth");
    const burst: [1024]u8 = @splat(0);
    f.useEntropy(&burst, .anu_qrng);
    const o = try f.ok(.{ .agent = "ialdabaoth" }, .{ .oracle = .{ .mode = .cast } });
    // Saturn untransformed: 4 9 2 / 3 5 7 / 8 1 6.
    try testing.expectEqual(@as(u8, 4), o.events[0].ev.kamea_cast.attractor.value);
    try testing.expectEqual(@as(u8, 9), o.events[0].ev.kamea_cast.void.value);
    try testing.expect(f.st.genesisOf("ialdabaoth") == null);
}

test "a lot picks one option without bias and records it" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Ialdabaoth");
    // 255 is rejected for 3 options (the largest multiple is 255), then 4 picks 4 mod 3 = 1.
    f.useEntropy(&.{ 255, 4 }, .anu_qrng);
    const o = try f.ok(.{ .agent = "ialdabaoth" }, .{ .oracle = .{ .mode = .lot, .options = &.{ "postgres", "sqlite", "files" }, .question = "Which store?" } });
    try testing.expectEqual(@as(usize, 2), f.fixed.pos);
    try testing.expectEqual(@as(usize, 1), o.events.len);
    const entry = o.events[0].ev.codex_added;
    try testing.expectEqual(model.CodexKind.oracle, entry.kind);
    try testing.expectEqualStrings("Oracle lot · Which store? · chose \"sqlite\" (option 2 of 3) · anu_qrng", entry.text);
    try testing.expectEqual(@as(usize, 1), o.oracle.?.index.?);
    try testing.expectEqualStrings("sqlite", o.oracle.?.choice.?);
    try testing.expect(f.st.castOf("ialdabaoth") == null);
}

test "a seed gives 32 bytes of hex and the balanced matrix" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const gen = zeroBurst(1); // r90
    f.useEntropy(&gen, .anu_qrng);
    _ = try f.summon("Ialdabaoth");
    var seed_bytes: [32]u8 = undefined;
    for (&seed_bytes, 0..) |*b, i| b.* = @intCast(i);
    f.useEntropy(&seed_bytes, .anu_qrng);
    const o = try f.ok(.{ .agent = "ialdabaoth" }, .{ .oracle = .{ .mode = .seed } });
    const hex = "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f";
    try testing.expectEqualStrings("Oracle seed · seed " ++ hex ++ " · anu_qrng", o.events[0].ev.codex_added.text);
    const r = o.oracle.?;
    try testing.expectEqualStrings(hex, r.seed.?);
    const m = r.matrix.?;
    try testing.expectEqual(@as(usize, 3), m.len);
    try testing.expectEqual(@as(f64, 8.0 / 9.0), m[0][0]);
    try testing.expectEqual(@as(f64, 2.0 / 9.0), m[2][2]);
    for (m) |row| {
        var sum: f64 = 0;
        for (row) |x| sum += x;
        try testing.expectApproxEqAbs(@as(f64, 15.0 / 9.0), sum, 1e-12);
    }
}

test "retire always writes the Seal's result entry and asks for the Seal" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    const r = try f.ok(.user, .{ .retire = .{ .archon = "Sabaoth" } });
    const entry = r.events[0].ev.codex_added;
    try testing.expectEqual(model.CodexKind.result, entry.kind);
    try testing.expectEqualStrings("sabaoth", entry.agent);
    try testing.expectEqualStrings("Seal of Completion: codex/sabaoth/seal.svg", entry.text);
    try testing.expectEqual(@as(usize, 1), countTag(r.effects, .write_seal));
    for (r.effects) |e| if (e == .write_seal) {
        try testing.expectEqualStrings("sabaoth", e.write_seal.archon);
        try testing.expectEqualStrings("", e.write_seal.summary);
    };

    _ = try f.summon("Iao");
    const s = try f.ok(.user, .{ .retire = .{ .archon = "iao", .summary = "shipped" } });
    for (s.effects) |e| if (e == .write_seal) try testing.expectEqualStrings("shipped", e.write_seal.summary);
}

test "spawn records verify and its timeout" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    const o = try gated(&f, "gated", "C:\\work\\app\\.worktrees\\gated", "zig build test");
    const e = o.events[0].ev.familiar_spawned;
    try testing.expectEqualStrings("zig build test", e.verify.?);
    try testing.expectEqual(@as(?u32, 600), e.verify_timeout_s);
    const g = f.st.get("sabaoth/gated").?.gate.?;
    try testing.expectEqualStrings("zig build test", g.verify.?);
    try testing.expectEqual(@as(u32, 600), g.verify_timeout_s);
    try testing.expectEqual(@as(u32, 0), g.round);

    const o2 = try f.ok(.{ .agent = "sabaoth" }, .{ .spawn = .{ .slug = "slow", .agent = .claude, .cwd = "C:\\work\\app\\.worktrees\\slow", .verify = "x", .verify_timeout_s = 900 } });
    try testing.expectEqual(@as(?u32, 900), o2.events[0].ev.familiar_spawned.verify_timeout_s);

    const o3 = try f.spawn("sabaoth", "plain", .claude);
    try testing.expectEqual(@as(?[]const u8, null), o3.events[0].ev.familiar_spawned.verify);
    try testing.expectEqual(@as(?u32, null), o3.events[0].ev.familiar_spawned.verify_timeout_s);
    try testing.expect(f.st.get("sabaoth/plain").?.gate == null);
}

test "spawn refuses worktree with verify, and bad timeouts" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    const sab: routing.Caller = .{ .agent = "sabaoth" };
    const wt = "C:\\work\\app\\.worktrees\\x";
    var r = try f.refusal(sab, .{ .spawn = .{ .slug = "x", .agent = .claude, .verify = "v", .worktree = true } }, .bad_input);
    try testing.expectEqualStrings("worktree can't be used with verify or review: give the Familiar a git worktree as its cwd.", r.message);
    r = try f.refusal(sab, .{ .spawn = .{ .slug = "x", .agent = .claude, .verify_timeout_s = 5 } }, .bad_input);
    try testing.expectEqualStrings("verify_timeout_s needs verify.", r.message);
    for ([_]u32{ 0, 3601 }) |s| {
        r = try f.refusal(sab, .{ .spawn = .{ .slug = "x", .agent = .claude, .cwd = wt, .verify = "v", .verify_timeout_s = s } }, .bad_input);
        try testing.expectEqualStrings("verify_timeout_s must be 1 to 3600.", r.message);
    }
    r = try f.refusal(sab, .{ .spawn = .{ .slug = "x", .agent = .claude, .cwd = wt, .verify = "" } }, .bad_input);
    try testing.expectEqualStrings("verify is empty.", r.message);
    r = try f.refusal(sab, .{ .spawn = .{ .slug = "x", .agent = .claude, .cwd = wt, .verify = "a\nb" } }, .bad_input);
    try testing.expectEqualStrings("verify contains a control character.", r.message);
}

test "a Familiar with verify needs a folder of its own" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    const sab: routing.Caller = .{ .agent = "sabaoth" };
    const own = "A Familiar with verify or review needs a folder of its own: give it a git worktree";
    var r = try f.refusal(sab, .{ .spawn = .{ .slug = "g", .agent = .claude, .verify = "v" } }, .conflict);
    try testing.expectEqualStrings("C:\\work\\app is your folder or holds it. " ++ own ++ " (git worktree add) as its cwd.", r.message);
    for ([_][]const u8{ "c:/WORK/app/", "C:\\work" }) |d| {
        _ = try f.refusal(sab, .{ .spawn = .{ .slug = "g", .agent = .claude, .cwd = d, .verify = "v" } }, .conflict);
    }

    _ = try f.ok(sab, .{ .spawn = .{ .slug = "lint", .agent = .claude, .cwd = "C:\\work\\other\\lint" } });
    r = try f.refusal(sab, .{ .spawn = .{ .slug = "g", .agent = .claude, .cwd = "C:\\work\\other", .verify = "v" } }, .conflict);
    try testing.expectEqualStrings("C:\\work\\other holds lint's folder (C:\\work\\other\\lint). " ++ own ++ " as its cwd.", r.message);
    try f.move("sabaoth/lint", .paused);
    _ = try f.refusal(sab, .{ .spawn = .{ .slug = "g", .agent = .claude, .cwd = "C:\\work\\other", .verify = "v" } }, .conflict);

    _ = try gated(&f, "gated", "C:\\work\\app\\.worktrees\\gated", "v");
    try f.move("sabaoth/lint", .done);
    _ = try gated(&f, "wide", "C:\\work\\other", "v");
}

test "a Familiar with verify is refused a UNC folder" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    const sab: routing.Caller = .{ .agent = "sabaoth" };
    const unc = [_][]const u8{ "\\\\nas\\code\\app-wt", "//nas/code/app-wt", "\\//nas/code", "/\\nas\\code", "\\\\?\\C:\\work\\wt" };
    for (unc) |d| {
        const r = try f.refusal(sab, .{ .spawn = .{ .slug = "g", .agent = .claude, .cwd = d, .verify = "v" } }, .bad_input);
        const want = try std.fmt.allocPrint(try f.arena(), "verify can't run in a UNC folder ({s}): cmd.exe won't use one as its current folder. Give a gated Familiar a folder on a drive letter.", .{d});
        try testing.expectEqualStrings(want, r.message);
    }
    _ = try f.ok(sab, .{ .spawn = .{ .slug = "plain", .agent = .claude, .cwd = "\\\\nas\\code\\app-wt" } });
}

test "a gated Familiar that inherits a UNC Archon folder is refused with the UNC text" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const unc = "\\\\nas\\code\\iao";
    _ = try f.ok(.user, .{ .summon = .{ .name = "Iao", .goal = "other work", .cwd = unc } });
    const r = try f.refusal(.{ .agent = "iao" }, .{ .spawn = .{ .slug = "g", .agent = .claude, .verify = "v" } }, .bad_input);
    try testing.expectEqualStrings("verify can't run in a UNC folder (" ++ unc ++ "): cmd.exe won't use one as its current folder. Give a gated Familiar a folder on a drive letter.", r.message);
}

test "a gated folder strictly holding another Archon's folder is refused; a mere prefix is not" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    _ = try f.ok(.user, .{ .summon = .{ .name = "Iao", .goal = "other work", .cwd = "D:\\iao" } });
    const sab: routing.Caller = .{ .agent = "sabaoth" };
    const r = try f.refusal(sab, .{ .spawn = .{ .slug = "g", .agent = .claude, .cwd = "D:\\", .verify = "v" } }, .conflict);
    try testing.expectEqualStrings("D:\\ is Iao's folder or holds it. A Familiar with verify or review needs a folder of its own: give it a git worktree (git worktree add) as its cwd.", r.message);
    _ = try gated(&f, "pre", "D:\\ia", "v");
    _ = try gated(&f, "post", "D:\\iao2", "v");
}

test "a gated folder may not equal or hold another live Archon's folder" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    _ = try f.ok(.user, .{ .summon = .{ .name = "Iao", .goal = "other work", .cwd = "D:\\iao\\proj" } });
    const sab: routing.Caller = .{ .agent = "sabaoth" };
    const tail = " A Familiar with verify or review needs a folder of its own: give it a git worktree (git worktree add) as its cwd.";
    var r = try f.refusal(sab, .{ .spawn = .{ .slug = "g", .agent = .claude, .cwd = "D:\\iao\\proj", .verify = "v" } }, .conflict);
    try testing.expectEqualStrings("D:\\iao\\proj is Iao's folder or holds it." ++ tail, r.message);
    r = try f.refusal(sab, .{ .spawn = .{ .slug = "g", .agent = .claude, .cwd = "d:/IAO/", .verify = "v" } }, .conflict);
    try testing.expectEqualStrings("d:/IAO/ is Iao's folder or holds it." ++ tail, r.message);
    // Your own folder keeps its own text.
    r = try f.refusal(sab, .{ .spawn = .{ .slug = "g", .agent = .claude, .verify = "v" } }, .conflict);
    try testing.expectEqualStrings("C:\\work\\app is your folder or holds it." ++ tail, r.message);
    // Inside it is the worktree layout.
    _ = try gated(&f, "wt", "D:\\iao\\proj\\.worktrees\\wt", "v");
    // Ungated is fine anywhere.
    _ = try f.ok(sab, .{ .spawn = .{ .slug = "plain", .agent = .claude, .cwd = "D:\\iao\\proj" } });
    // A retired Archon's folder doesn't count.
    try f.move("sabaoth/wt", .done);
    try f.move("sabaoth/plain", .done);
    try f.move("iao", .retired);
    _ = try gated(&f, "free", "D:\\iao\\proj", "v");
}

test "nobody else may work inside a gated Familiar's folder" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    _ = try f.ok(.user, .{ .summon = .{ .name = "Iao", .goal = "other work", .cwd = "C:\\work\\iao" } });
    const sab: routing.Caller = .{ .agent = "sabaoth" };
    _ = try gated(&f, "gated", "C:\\work\\app\\.worktrees\\gated", "v");
    const r = try f.refusal(sab, .{ .spawn = .{ .slug = "sub", .agent = .claude, .cwd = "C:\\work\\app\\.worktrees\\gated\\sub" } }, .conflict);
    try testing.expectEqualStrings("C:\\work\\app\\.worktrees\\gated\\sub is inside gated's folder, which it has to itself while it has verify or review. Give sub another folder.", r.message);
    _ = try f.refusal(sab, .{ .spawn = .{ .slug = "sub", .agent = .claude, .cwd = "C:\\WORK\\APP\\.worktrees\\gated" } }, .conflict);
    _ = try f.refusal(.{ .agent = "iao" }, .{ .spawn = .{ .slug = "sub", .agent = .claude, .cwd = "C:\\work\\app\\.worktrees\\gated" } }, .conflict);
    _ = try f.ok(sab, .{ .spawn = .{ .slug = "top", .agent = .claude } });
}

// ---- the verify gate: done, and verify's result ------------------------------

const gid = "sabaoth/gated";

fn gatedWorld(f: *Fixture) ![64]u8 {
    _ = try f.summon("Sabaoth");
    const token = tokenOf(try gated(f, "gated", "C:\\work\\gated", "zig build test"));
    try f.move(gid, .working);
    return token;
}

fn doneGated(f: *Fixture, summary: []const u8) !core.Outcome {
    return f.ok(.{ .agent = gid }, .{ .done = .{ .summary = summary } });
}

fn verifyResult(f: *Fixture, round: u32, exit_code: ?u32, timed_out: bool, tail: []const u8) !core.Outcome {
    return f.ok(.system, .{ .verify_finished = .{ .agent = gid, .round = round, .exit_code = exit_code, .timed_out = timed_out, .output_tail = tail } });
}

test "a gated done holds the Familiar in review and starts its verify" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const token = try gatedWorld(&f);
    const o = try doneGated(&f, "migrated the schema");
    const tags = try eventTags(o);
    defer testing.allocator.free(tags);
    try testing.expectEqualSlices(std.meta.Tag(event.Event), &.{ .codex_added, .review_submitted, .state_changed, .verify_started }, tags);
    try testing.expectEqual(model.CodexKind.note, o.events[0].ev.codex_added.kind);
    try testing.expectEqualStrings("Submitted for review (round 1): migrated the schema", o.events[0].ev.codex_added.text);
    try testing.expectEqual(@as(u32, 1), o.events[1].ev.review_submitted.round);
    try testing.expectEqual(model.AgentState.working, o.events[2].ev.state_changed.from);
    try testing.expectEqual(model.AgentState.in_review, o.events[2].ev.state_changed.to);
    try testing.expectEqual(machine.Cause.submit, o.events[2].ev.state_changed.cause);
    try testing.expectEqual(@as(u32, 1), o.events[3].ev.verify_started.round);
    const etags = try tagsOf(try f.arena(), o.effects);
    try testing.expectEqualSlices(std.meta.Tag(core.Effect), &.{ .set_title, .run_verify, .refresh_codex }, etags);
    const rv = o.effects[1].run_verify;
    try testing.expectEqualStrings("sabaoth/gated", rv.agent);
    try testing.expectEqual(@as(u32, 1), rv.round);
    try testing.expectEqualStrings("zig build test", rv.command);
    try testing.expectEqualStrings("C:\\work\\gated", rv.cwd);
    try testing.expectEqual(@as(u32, 600), rv.timeout_s);
    try testing.expect(routing.authenticate(&f.st, identity.hash("admin"), gid, &token) != null);

    const again = try f.refusal(.{ .agent = gid }, .{ .done = .{ .summary = "again" } }, .bad_state);
    try testing.expectEqualStrings("Already submitted. End your turn; mail will come if fixes are needed.", again.message);
    const w = try f.refusal(.{ .agent = gid }, .{ .set_state = .{ .state = .working } }, .bad_state);
    try testing.expectEqualStrings("You're in review; wait for mail.", w.message);
    const fl = try f.refusal(.{ .agent = gid }, .{ .fail = .{ .reason = "x" } }, .bad_state);
    try testing.expectEqualStrings("You're in review; wait for mail.", fl.message);

    _ = try f.ok(.system, .{ .program_status = .{ .agent = gid, .status = status(.working) } });
    try testing.expectEqual(model.AgentState.in_review, f.st.get(gid).?.state);

    // A raw move to pausing: done can't submit from there.
    try f.move(gid, .pausing);
    const p = try f.refusal(.{ .agent = gid }, .{ .done = .{ .summary = "x" } }, .bad_state);
    try testing.expectEqualStrings("You're pausing; you can't finish now.", p.message);
}

test "a gated done closes the Familiar's stale prompt ask" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try gatedWorld(&f);
    const k = try f.ok(.system, .{ .nudge_missed = .{ .agent = gid } });
    try testing.expectEqual(model.AskKind.prompt, k.events[0].ev.ask_opened.kind);
    const o = try doneGated(&f, "migrated the schema");
    const tags = try eventTags(o);
    defer testing.allocator.free(tags);
    try testing.expectEqualSlices(std.meta.Tag(event.Event), &.{ .codex_added, .review_submitted, .ask_closed, .state_changed, .verify_started }, tags);
    try testing.expectEqual(k.events[0].seq, o.events[2].ev.ask_closed.ask);
    try testing.expectEqual(model.AskClose.resolved, f.st.askBySeq(k.events[0].seq).?.closed.?);
    try testing.expectEqual(model.AgentState.in_review, f.st.get(gid).?.state);

    // A nudge missed just before done opens nothing once it is in review.
    const late = try f.ok(.system, .{ .nudge_missed = .{ .agent = gid } });
    try testing.expectEqual(@as(usize, 0), late.events.len);
}

test "a failed verify goes back to the Familiar, which works again" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try gatedWorld(&f);
    _ = try doneGated(&f, "migrated the schema");
    const o = try verifyResult(&f, 1, 7, false, "boom");
    const tags = try eventTags(o);
    defer testing.allocator.free(tags);
    try testing.expectEqualSlices(std.meta.Tag(event.Event), &.{ .verify_finished, .state_changed, .mail_sent }, tags);
    try testing.expectEqual(model.AgentState.in_review, o.events[1].ev.state_changed.from);
    try testing.expectEqual(model.AgentState.working, o.events[1].ev.state_changed.to);
    try testing.expectEqual(machine.Cause.rework, o.events[1].ev.state_changed.cause);
    const m = o.events[2].ev.mail_sent;
    try testing.expectEqualStrings("pleroma", m.from);
    try testing.expectEqualStrings(gid, m.to);
    try testing.expectEqualStrings("verify failed (exit 7). Fix it and call pleroma_done again.\nCommand: zig build test\nLast lines of its output:\nboom", m.text);
    const etags = try tagsOf(try f.arena(), o.effects);
    try testing.expectEqualSlices(std.meta.Tag(core.Effect), &.{ .set_title, .notify_mail, .refresh_codex }, etags);
    const second = try doneGated(&f, "fixed it");
    try testing.expectEqual(@as(u32, 2), second.events[1].ev.review_submitted.round);
}

test "the third failure in a row goes to the Archon, and the Familiar stays in review" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try gatedWorld(&f);
    _ = try doneGated(&f, "one");
    _ = try verifyResult(&f, 1, 1, false, "a");
    _ = try doneGated(&f, "two");
    _ = try verifyResult(&f, 2, 1, false, "b");
    _ = try doneGated(&f, "three");
    const o = try verifyResult(&f, 3, null, true, "hung");
    const tags = try eventTags(o);
    defer testing.allocator.free(tags);
    try testing.expectEqualSlices(std.meta.Tag(event.Event), &.{ .verify_finished, .review_escalated, .codex_added, .mail_sent }, tags);
    try testing.expectEqual(model.EscalationReason.verify_limit, o.events[1].ev.review_escalated.reason);
    try testing.expectEqual(model.CodexKind.note, o.events[2].ev.codex_added.kind);
    try testing.expectEqualStrings("verify failed 3 times in a row (timed out after 600 s); waiting for Sabaoth's verdict.", o.events[2].ev.codex_added.text);
    try testing.expectEqualStrings("pleroma", o.events[3].ev.mail_sent.from);
    try testing.expectEqualStrings("sabaoth", o.events[3].ev.mail_sent.to);
    try testing.expectEqualStrings("gated still fails verify after 3 runs in a row (timed out after 600 s). Decide with pleroma_verdict (familiar \"gated\"): pass, fix with notes, or fail.\nCommand: zig build test\nLast lines of its output:\nhung", o.events[3].ev.mail_sent.text);
    try testing.expectEqual(@as(usize, 1), countTag(o.effects, .notify_mail));
    try testing.expectEqual(model.AgentState.in_review, f.st.get(gid).?.state);
    try testing.expectEqual(model.EscalationReason.verify_limit, f.st.get(gid).?.gate.?.escalated.?);
}

test "a passing verify finishes the Familiar as done does" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const token = try gatedWorld(&f);
    _ = try doneGated(&f, "migrated the schema");
    _ = try f.ok(.{ .agent = "sabaoth" }, .{ .send = .{ .to = "gated", .text = "also check the docs" } });
    const o = try verifyResult(&f, 1, 0, false, "ok");
    const tags = try eventTags(o);
    defer testing.allocator.free(tags);
    try testing.expectEqualSlices(std.meta.Tag(event.Event), &.{ .verify_finished, .codex_added, .mail_sent, .state_changed }, tags);
    try testing.expectEqual(model.CodexKind.result, o.events[1].ev.codex_added.kind);
    try testing.expectEqualStrings("Done (verify passed, round 1): migrated the schema", o.events[1].ev.codex_added.text);
    try testing.expectEqualStrings("sabaoth", o.events[2].ev.mail_sent.to);
    try testing.expectEqualStrings("Done (verify passed, round 1): migrated the schema\n(1 message you sent during the review wasn't read.)", o.events[2].ev.mail_sent.text);
    try testing.expectEqual(model.AgentState.done, f.st.get(gid).?.state);
    const close = findEffect(o.effects, .close_tab).?;
    try testing.expectEqual(@as(i64, 30_000), close.close_tab.wait_idle_ms);
    try testing.expect(routing.authenticate(&f.st, identity.hash("admin"), gid, &token) == null);
}

test "a stale or foreign verify result changes nothing" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try gatedWorld(&f);
    _ = try f.spawn("sabaoth", "fix-auth", .claude);
    try f.move("sabaoth/fix-auth", .working);
    _ = try doneGated(&f, "x");
    const stale = try verifyResult(&f, 2, 1, false, "late");
    try testing.expectEqual(@as(usize, 0), stale.events.len);
    try testing.expectEqual(@as(usize, 0), stale.effects.len);
    _ = try verifyResult(&f, 1, 0, false, "ok");
    const twice = try verifyResult(&f, 1, 1, false, "again");
    try testing.expectEqual(@as(usize, 0), twice.events.len);
    const ungated = try f.ok(.system, .{ .verify_finished = .{ .agent = "sabaoth/fix-auth", .round = 1, .exit_code = 1, .output_tail = "x" } });
    try testing.expectEqual(@as(usize, 0), ungated.events.len);
    const cmd: core.Command = .{ .verify_finished = .{ .agent = gid, .round = 1, .exit_code = 0, .output_tail = "x" } };
    try f.no(.user, cmd, .forbidden);
    try f.no(.{ .agent = "sabaoth" }, cmd, .forbidden);
    try f.no(.system, .{ .verify_finished = .{ .agent = "sabaoth/nobody", .round = 1, .exit_code = 0, .output_tail = "x" } }, .no_such_agent);
    try f.no(.system, .{ .verify_finished = .{ .agent = gid, .round = 1, .exit_code = 0, .output_tail = "bad \xff byte" } }, .bad_input);
    const big = try (try f.arena()).alloc(u8, 65_537);
    @memset(big, 'a');
    const r = try f.refusal(.system, .{ .verify_finished = .{ .agent = gid, .round = 1, .exit_code = 0, .output_tail = big } }, .bad_input);
    try testing.expectEqualStrings("output_tail must be UTF-8, at most 65536 bytes.", r.message);
}

test "a verify that couldn't start is a failure that says so" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try gatedWorld(&f);
    _ = try doneGated(&f, "x");
    const o = try verifyResult(&f, 1, null, false, "verify couldn't start in C:\\gone: FileNotFound");
    const text = o.events[2].ev.mail_sent.text;
    const first = text[0..std.mem.findScalar(u8, text, '\n').?];
    try testing.expectEqualStrings("verify failed (it couldn't start). Fix it and call pleroma_done again.", first);
}

fn cappedResult(f: *Fixture, round: u32, exit_code: ?u32) !core.Outcome {
    return f.ok(.system, .{ .verify_finished = .{ .agent = gid, .round = round, .exit_code = exit_code, .output_tail = "verify stopped: its output passed 64 MiB\nxxx", .output_capped = true } });
}

test "a verify stopped for the size of its output is a failure that says so" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try gatedWorld(&f);
    _ = try doneGated(&f, "one");
    // An ordinary result's event has no cap at all, so its line is written as before.
    const plain = try verifyResult(&f, 1, 7, false, "boom");
    try testing.expect(plain.events[0].ev.verify_finished.output_capped == null);
    _ = try doneGated(&f, "two");
    const o = try cappedResult(&f, 2, null);
    const tags = try eventTags(o);
    defer testing.allocator.free(tags);
    try testing.expectEqualSlices(std.meta.Tag(event.Event), &.{ .verify_finished, .state_changed, .mail_sent }, tags);
    try testing.expectEqual(@as(?bool, true), o.events[0].ev.verify_finished.output_capped);
    const text = o.events[2].ev.mail_sent.text;
    try testing.expectEqualStrings("verify failed (its output passed the size limit). Fix it and call pleroma_done again.", text[0..std.mem.findScalar(u8, text, '\n').?]);
    try testing.expectEqual(model.AgentState.working, f.st.get(gid).?.state);
}

test "a verify stopped for the size of its output counts toward the 3 in a row, even with exit 0" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try gatedWorld(&f);
    try failVerify(&f, 1, 2);
    _ = try doneGated(&f, "three");
    const o = try cappedResult(&f, 3, 0);
    const tags = try eventTags(o);
    defer testing.allocator.free(tags);
    try testing.expectEqualSlices(std.meta.Tag(event.Event), &.{ .verify_finished, .review_escalated, .codex_added, .mail_sent }, tags);
    try testing.expectEqualStrings("verify failed 3 times in a row (its output passed the size limit); waiting for Sabaoth's verdict.", o.events[2].ev.codex_added.text);
    try testing.expectEqual(@as(u32, 3), f.st.get(gid).?.gate.?.verify_fails);
    try testing.expectEqual(model.AgentState.in_review, f.st.get(gid).?.state);
}

// ---- the verify gate: the Archon's verdict, and cancelled reviews -------------

/// Submits and fails verify times in a row, from round first.
fn failVerify(f: *Fixture, first: u32, times: u32) !void {
    var round = first;
    while (round < first + times) : (round += 1) {
        _ = try doneGated(f, "migrated the schema");
        _ = try verifyResult(f, round, 1, false, "x");
    }
}

fn verdictOf(f: *Fixture, verdict: model.Verdict, notes: ?[]const u8) !core.Outcome {
    return f.ok(.{ .agent = "sabaoth" }, .{ .verdict = .{ .verdict = verdict, .notes = notes, .familiar = "gated" } });
}

test "an Archon's fix sends the notes back and grants one more round" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try gatedWorld(&f);
    try failVerify(&f, 1, 3);
    const o = try verdictOf(&f, .fix, "use the full zig path");
    const tags = try eventTags(o);
    defer testing.allocator.free(tags);
    try testing.expectEqualSlices(std.meta.Tag(event.Event), &.{ .review_finished, .codex_added, .state_changed, .mail_sent }, tags);
    const rf = o.events[0].ev.review_finished;
    try testing.expectEqualStrings(gid, rf.agent);
    try testing.expectEqual(@as(u32, 3), rf.round);
    try testing.expectEqual(model.Verdict.fix, rf.verdict);
    try testing.expectEqualStrings("sabaoth", rf.by);
    try testing.expectEqualStrings("use the full zig path", rf.notes.?);
    const cx = o.events[1].ev.codex_added;
    try testing.expectEqual(model.CodexKind.result, cx.kind);
    try testing.expectEqualStrings(gid, cx.agent);
    try testing.expectEqualStrings("Fix needed, round 3 (Sabaoth): use the full zig path", cx.text);
    try testing.expectEqual(model.AgentState.in_review, o.events[2].ev.state_changed.from);
    try testing.expectEqual(model.AgentState.working, o.events[2].ev.state_changed.to);
    try testing.expectEqual(machine.Cause.rework, o.events[2].ev.state_changed.cause);
    const m = o.events[3].ev.mail_sent;
    try testing.expectEqualStrings("sabaoth", m.from);
    try testing.expectEqualStrings(gid, m.to);
    try testing.expectEqualStrings("Fixes needed (round 3): use the full zig path\nMake them and call pleroma_done again.", m.text);
    const etags = try tagsOf(try f.arena(), o.effects);
    try testing.expectEqualSlices(std.meta.Tag(core.Effect), &.{ .set_title, .notify_mail, .refresh_codex }, etags);

    _ = try doneGated(&f, "fixed the path");
    const again = try verifyResult(&f, 4, 1, false, "still");
    const atags = try eventTags(again);
    defer testing.allocator.free(atags);
    try testing.expectEqualSlices(std.meta.Tag(event.Event), &.{ .verify_finished, .review_escalated, .codex_added, .mail_sent }, atags);
    try testing.expectEqualStrings("sabaoth", again.events[3].ev.mail_sent.to);
    try testing.expect(std.mem.startsWith(u8, again.events[3].ev.mail_sent.text, "gated still fails verify after your fix (exit 1)."));
    try testing.expectEqual(model.AgentState.in_review, f.st.get(gid).?.state);
}

test "an Archon's pass finishes the Familiar and sends it no mail" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try gatedWorld(&f);
    try failVerify(&f, 1, 3);
    const o = try verdictOf(&f, .pass, "the env, not the code");
    try testing.expectEqual(model.Verdict.pass, o.events[0].ev.review_finished.verdict);
    var codex: ?[]const u8 = null;
    for (o.events) |l| {
        switch (l.ev) {
            .codex_added => |c| codex = c.text,
            .mail_sent => return error.TestUnexpectedResult,
            else => {},
        }
    }
    try testing.expectEqualStrings("Done (Sabaoth passed it, round 3): migrated the schema · notes: the env, not the code", codex.?);
    try testing.expectEqual(model.AgentState.done, f.st.get(gid).?.state);
    try testing.expectEqual(@as(i64, 30_000), findEffect(o.effects, .close_tab).?.close_tab.wait_idle_ms);
    try testing.expectEqual(@as(usize, 0), countTag(o.effects, .notify_mail));
}

test "an Archon's fail ends the Familiar" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try gatedWorld(&f);
    try failVerify(&f, 1, 3);
    const o = try verdictOf(&f, .fail, "out of scope");
    var codex: ?[]const u8 = null;
    for (o.events) |l| {
        if (l.ev == .codex_added) codex = l.ev.codex_added.text;
    }
    try testing.expectEqualStrings("Failed (Sabaoth's verdict, round 3): out of scope", codex.?);
    try testing.expectEqual(model.AgentState.failed, f.st.get(gid).?.state);
    try testing.expect(findEffect(o.effects, .close_tab) != null);
}

test "a fix while verify runs grants one more round" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try gatedWorld(&f);
    _ = try doneGated(&f, "migrated the schema");
    const o = try verdictOf(&f, .fix, "rename it");
    try testing.expectEqual(@as(usize, 1), countTag(o.effects, .cancel_verify));
    try testing.expectEqualStrings(gid, findEffect(o.effects, .cancel_verify).?.cancel_verify.agent);
    try testing.expectEqual(model.AgentState.working, f.st.get(gid).?.state);
    _ = try doneGated(&f, "renamed");
    const r = try verifyResult(&f, 2, 1, false, "x");
    const tags = try eventTags(r);
    defer testing.allocator.free(tags);
    try testing.expectEqualSlices(std.meta.Tag(event.Event), &.{ .verify_finished, .review_escalated, .codex_added, .mail_sent }, tags);
    try testing.expectEqualStrings("verify failed again after Sabaoth's fix (exit 1); waiting for Sabaoth's verdict.", r.events[2].ev.codex_added.text);
    try testing.expect(std.mem.startsWith(u8, r.events[3].ev.mail_sent.text, "gated still fails verify after your fix (exit 1)."));
}

test "a verdict while verify runs cancels it, and its late result is ignored" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try gatedWorld(&f);
    _ = try doneGated(&f, "migrated the schema");
    const o = try verdictOf(&f, .pass, null);
    try testing.expectEqual(@as(usize, 1), countTag(o.effects, .cancel_verify));
    try testing.expectEqual(model.AgentState.done, f.st.get(gid).?.state);
    const late = try verifyResult(&f, 1, 1, false, "late");
    try testing.expectEqual(@as(usize, 0), late.events.len);
}

test "verdicts are the Archon's, on its own Familiar in review" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try gatedWorld(&f);
    _ = try f.summon("Iao");
    const cmd: core.Command = .{ .verdict = .{ .verdict = .pass, .familiar = "gated" } };
    try f.no(.user, cmd, .forbidden);
    try f.no(.{ .agent = gid }, cmd, .forbidden);
    try f.no(.system, cmd, .forbidden);
    const other = try f.refusal(.{ .agent = "iao" }, cmd, .forbidden);
    try testing.expect(contains(other.message, "belongs to Sabaoth"));
    const nobody = try f.refusal(.{ .agent = "sabaoth" }, .{ .verdict = .{ .verdict = .pass } }, .bad_input);
    try testing.expectEqualStrings("familiar is required: name the Familiar you're deciding on.", nobody.message);
    const working = try f.refusal(.{ .agent = "sabaoth" }, cmd, .bad_state);
    try testing.expectEqualStrings("gated isn't in review; it is working.", working.message);
    _ = try doneGated(&f, "migrated the schema");
    const no_notes = try f.refusal(.{ .agent = "sabaoth" }, .{ .verdict = .{ .verdict = .fix, .familiar = "gated" } }, .bad_input);
    try testing.expectEqualStrings("A fix verdict needs notes: what to change.", no_notes.message);
    try f.no(.{ .agent = "sabaoth" }, .{ .verdict = .{ .verdict = .fix, .notes = "  ", .familiar = "gated" } }, .bad_input);
    try testing.expectEqual(model.AgentState.in_review, f.st.get(gid).?.state);
}

/// The gated Familiar in review, round 1's verify running.
fn inReview(f: *Fixture) !void {
    _ = try gatedWorld(f);
    _ = try doneGated(f, "migrated the schema");
}

const cancelled_text = "Your review was cancelled. Check your work and call pleroma_done again.";

test "pausing a Familiar in review cancels its verify and pauses it at once" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    try inReview(&f);
    const o = try f.ok(.user, .{ .pause = .{ .familiar = "gated" } });
    const tags = try eventTags(o);
    defer testing.allocator.free(tags);
    try testing.expectEqualSlices(std.meta.Tag(event.Event), &.{ .review_cancelled, .mail_sent, .state_changed, .state_changed, .mail_sent }, tags);
    try testing.expectEqual(model.CancelReason.paused, o.events[0].ev.review_cancelled.why);
    try testing.expectEqual(@as(u32, 1), o.events[0].ev.review_cancelled.round);
    const notice = o.events[1].ev.mail_sent;
    try testing.expectEqualStrings("pleroma", notice.from);
    try testing.expectEqualStrings(gid, notice.to);
    try testing.expectEqualStrings(cancelled_text, notice.text);
    try testing.expect(!notice.instruction);
    try testing.expectEqual(model.AgentState.in_review, o.events[2].ev.state_changed.from);
    try testing.expectEqual(model.AgentState.pausing, o.events[2].ev.state_changed.to);
    try testing.expectEqual(model.AgentState.paused, o.events[3].ev.state_changed.to);
    try testing.expectEqualStrings("sabaoth", o.events[4].ev.mail_sent.to);
    try testing.expect(contains(o.events[4].ev.mail_sent.text, "The user paused gated"));
    try testing.expectEqual(@as(usize, 1), countTag(o.effects, .cancel_verify));
    try testing.expectEqual(@as(i64, 0), findEffect(o.effects, .close_tab).?.close_tab.wait_idle_ms);
    for (o.events) |l| {
        if (l.ev == .mail_sent) try testing.expect(!contains(l.ev.mail_sent.text, "you are being paused"));
    }
    // The notice isn't withdrawn by the resume.
    _ = try f.ok(.{ .agent = "sabaoth" }, .{ .@"resume" = .{ .familiar = "gated" } });
    var found = false;
    for (try f.st.unread(try f.arena(), gid)) |m| {
        if (std.mem.eql(u8, m.text, cancelled_text)) found = true;
    }
    try testing.expect(found);
}

test "a Familiar in review whose process ends is lost, and its verify is cancelled" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    try inReview(&f);
    const o = try f.ok(.system, .{ .gone = .{ .agent = gid } });
    const tags = try eventTags(o);
    defer testing.allocator.free(tags);
    try testing.expectEqualSlices(std.meta.Tag(event.Event), &.{ .review_cancelled, .mail_sent, .state_changed, .mail_sent }, tags);
    try testing.expectEqual(model.CancelReason.lost, o.events[0].ev.review_cancelled.why);
    try testing.expectEqualStrings(cancelled_text, o.events[1].ev.mail_sent.text);
    try testing.expect(!o.events[1].ev.mail_sent.instruction);
    try testing.expectEqual(model.AgentState.lost, o.events[2].ev.state_changed.to);
    try testing.expectEqualStrings("sabaoth", o.events[3].ev.mail_sent.to);
    try testing.expect(contains(o.events[3].ev.mail_sent.text, "process ended unexpectedly"));
    try testing.expectEqual(@as(usize, 1), countTag(o.effects, .cancel_verify));
}

test "sleep all pauses Familiars in review too" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    try inReview(&f);
    const o = try f.ok(.user, .{ .sleep = .{} });
    try testing.expectEqual(model.AgentState.paused, f.st.get(gid).?.state);
    var cancelled = false;
    for (o.events) |l| {
        if (l.ev == .review_cancelled) cancelled = true;
    }
    try testing.expect(cancelled);
    try testing.expectEqual(@as(usize, 1), countTag(o.effects, .cancel_verify));
}

test "an Archon can't be retired while a Familiar is in review" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    try world(&f);
    _ = try gatedWorld2(&f);
    const r = try f.refusal(.user, .{ .retire = .{ .archon = "sabaoth" } }, .conflict);
    try testing.expectEqualStrings("Pause or finish these first: fix-auth, gated.", r.message);
}

/// gatedWorld for a world that already has Sabaoth: gated moves to in_review.
fn gatedWorld2(f: *Fixture) !void {
    _ = try gated(f, "gated", "C:\\work\\gated", "zig build test");
    try f.move(gid, .working);
    _ = try doneGated(f, "migrated the schema");
}

test "custom harness summon and spawn validate harness slug and allow model" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();

    // Missing or reserved harness refused
    try f.no(.user, .{ .summon = .{ .name = "Sabaoth", .goal = "g", .cwd = "C:\\w", .agent = .custom } }, .bad_input);
    try f.no(.user, .{ .summon = .{ .name = "Sabaoth", .goal = "g", .cwd = "C:\\w", .agent = .custom, .harness = "claude" } }, .bad_input);

    // Valid custom summon succeeds
    _ = try f.ok(.user, .{ .summon = .{ .name = "Sabaoth", .goal = "g", .cwd = "C:\\w", .agent = .custom, .harness = "copilot" } });
    const a = f.st.get("sabaoth").?;
    try testing.expectEqual(model.AgentKind.custom, a.kind);
    try testing.expectEqualStrings("copilot", a.harness.?);

    // Valid custom spawn with model succeeds; effort/worktree/api-billing refused
    try f.no(.{ .agent = "sabaoth" }, .{ .spawn = .{ .slug = "b2", .agent = .custom, .harness = "codex", .effort = .high } }, .bad_input);
    try f.no(.{ .agent = "sabaoth" }, .{ .spawn = .{ .slug = "b3", .agent = .custom, .harness = "codex", .worktree = true } }, .bad_input);
    try f.no(.{ .agent = "sabaoth" }, .{ .spawn = .{ .slug = "b4", .agent = .custom, .harness = "codex", .billing = .api } }, .bad_input);
    _ = try f.ok(.{ .agent = "sabaoth" }, .{ .spawn = .{ .slug = "bot", .agent = .custom, .harness = "codex", .model = "o3" } });
    const fam = f.st.get("sabaoth/bot").?;
    try testing.expectEqual(model.AgentKind.custom, fam.kind);
    try testing.expectEqualStrings("codex", fam.harness.?);
    try testing.expectEqualStrings("o3", fam.model.?);
}

// ---- billing: core carries out a switch ----------------------------------

const paid_id = "sabaoth/paid";
const refused_detail = "the API refused the key: Credit balance is too low";
const budget_detail = "the API budget for November is used up ($100.40 of $100)";
const no_key_note = "no API key; the user can put one in C:\\D\\anthropic-api.key";

/// Sabaoth spawns slug on the API key; it works, in its bound tab.
fn paid(f: *Fixture, slug: []const u8) !core.Outcome {
    const o = try f.ok(.{ .agent = "sabaoth" }, .{ .spawn = .{ .slug = slug, .agent = .claude, .billing = .api } });
    const a = try f.arena();
    const id = try model.familiarId(a, "sabaoth", slug);
    _ = try f.ok(.system, .{ .program_status = .{ .agent = id, .status = status(.working) } });
    _ = try f.ok(.system, .{ .bind_rex = .{
        .agent = id,
        .session_id = "s1",
        .window_id = try std.fmt.allocPrint(a, "w-{s}", .{slug}),
        .block_id = try std.fmt.allocPrint(a, "b-{s}", .{slug}),
    } });
    return o;
}

fn switchBilling(f: *Fixture, id: []const u8, reason: model.SwitchReason, detail: []const u8, fresh: bool) !core.Outcome {
    return f.ok(.system, .{ .switch_billing = .{ .agent = id, .reason = reason, .detail = detail, .fresh = fresh } });
}

fn closesTabOf(effects: []const core.Effect, id: []const u8) bool {
    for (effects) |e| {
        if (e == .close_tab and std.mem.eql(u8, e.close_tab.agent, id)) return true;
    }
    return false;
}

fn notifiesMailTo(effects: []const core.Effect, id: []const u8) bool {
    for (effects) |e| {
        if (e == .notify_mail and std.mem.eql(u8, e.notify_mail.agent, id)) return true;
    }
    return false;
}

fn hasEvent(o: core.Outcome, tag: std.meta.Tag(event.Event)) bool {
    for (o.events) |l| if (l.ev == tag) return true;
    return false;
}

test "an API spawn records its billing, and falls back with the reason" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const sab: routing.Caller = .{ .agent = "sabaoth" };
    _ = try f.summon("Sabaoth");
    const o = try paid(&f, "paid");
    const sp = o.events[0].ev.familiar_spawned;
    try testing.expectEqual(model.Billing.api, sp.billing.?);
    try testing.expect(sp.billing_note == null);
    try testing.expectEqual(model.Billing.api, f.st.get(paid_id).?.billing);
    try testing.expectEqual(model.Billing.api, f.st.get(paid_id).?.launched_billing);
    try testing.expectEqualStrings("", findEffect(o.effects, .launch).?.launch.prompt);

    const n = try f.ok(sab, .{ .spawn = .{ .slug = "broke", .agent = .claude, .billing = .api, .api_unavailable = no_key_note } });
    const ns = n.events[0].ev.familiar_spawned;
    try testing.expect(ns.billing == null);
    try testing.expectEqualStrings(no_key_note, ns.billing_note.?);
    try testing.expectEqual(model.Billing.subscription, f.st.get("sabaoth/broke").?.billing);
    try testing.expectEqual(model.Billing.subscription, f.st.get("sabaoth/broke").?.launched_billing);

    // A spawn without billing encodes as before.
    const plain = try f.spawn("sabaoth", "plain", .claude);
    const bytes = try event.encode(try f.arena(), plain.events[0]);
    try testing.expect(!contains(bytes, "\"billing\""));
    try testing.expect(!contains(bytes, "\"billing_note\""));
    try testing.expectEqualStrings("", findEffect(plain.effects, .launch).?.launch.prompt);

    var r = try f.refusal(sab, .{ .spawn = .{ .slug = "x", .agent = .custom, .harness = "codex", .billing = .api } }, .bad_input);
    try testing.expectEqualStrings("billing \"api\" is for Claude Familiars.", r.message);
    r = try f.refusal(sab, .{ .spawn = .{ .slug = "x", .agent = .claude, .worktree = true, .billing = .api } }, .bad_input);
    try testing.expectEqualStrings("worktree can't be used with billing \"api\": give the Familiar a git worktree as its cwd.", r.message);
    r = try f.refusal(sab, .{ .spawn = .{ .slug = "x", .agent = .claude, .billing = .api, .api_unavailable = "a\nb" } }, .bad_input);
    try testing.expectEqualStrings("api_unavailable contains a control character.", r.message);
}

test "switch_billing closes the tab, and the gone relaunches the same conversation" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    _ = try paid(&f, "paid");
    const session = try (try f.arena()).dupe(u8, f.st.get(paid_id).?.session_id.?);

    const o = try switchBilling(&f, paid_id, .api_refused, refused_detail, false);
    const tags = try eventTags(o);
    defer testing.allocator.free(tags);
    try testing.expectEqualSlices(std.meta.Tag(event.Event), &.{ .billing_switched, .codex_added, .mail_sent }, tags);
    const bs = o.events[0].ev.billing_switched;
    try testing.expectEqualStrings(paid_id, bs.agent);
    try testing.expectEqual(model.SwitchReason.api_refused, bs.reason);
    try testing.expectEqualStrings(refused_detail, bs.detail);
    try testing.expect(bs.fresh == null);
    const cx = o.events[1].ev.codex_added;
    try testing.expectEqualStrings(paid_id, cx.agent);
    try testing.expectEqual(model.CodexKind.note, cx.kind);
    try testing.expectEqualStrings("Moved from the API key to the subscription: the API refused the key: Credit balance is too low.", cx.text);
    const m = o.events[2].ev.mail_sent;
    try testing.expectEqualStrings("pleroma", m.from);
    try testing.expectEqualStrings("sabaoth", m.to);
    try testing.expectEqualStrings("paid moved to the subscription: the API refused the key: Credit balance is too low.", m.text);
    try testing.expect(notifiesMailTo(o.effects, "sabaoth"));
    const ct = findEffect(o.effects, .close_tab).?.close_tab;
    try testing.expectEqualStrings(paid_id, ct.agent);
    try testing.expectEqual(@as(i64, 0), ct.wait_idle_ms);
    try testing.expect(f.st.get(paid_id).?.switchPending());
    try testing.expectEqual(model.AgentState.working, f.st.get(paid_id).?.state);

    const g = try f.ok(.system, .{ .gone = .{ .agent = paid_id } });
    const gtags = try eventTags(g);
    defer testing.allocator.free(gtags);
    try testing.expectEqualSlices(std.meta.Tag(event.Event), &.{ .launched, .state_changed }, gtags);
    const l = g.events[0].ev.launched;
    try testing.expectEqual(model.LaunchMode.@"resume", l.mode);
    try testing.expect(l.session_id == null);
    const sc = g.events[1].ev.state_changed;
    try testing.expectEqual(model.AgentState.working, sc.from);
    try testing.expectEqual(model.AgentState.starting, sc.to);
    try testing.expectEqual(machine.Cause.relaunch, sc.cause);
    try testing.expectEqualStrings("sabaoth", findEffect(g.effects, .create_session).?.create_session.archon);
    const launch = findEffect(g.effects, .launch).?.launch;
    try testing.expectEqual(model.LaunchMode.@"resume", launch.mode);
    try testing.expectEqualStrings("Pleroma: you were moved from the API key to the subscription (the API refused the key: Credit balance is too low). Your conversation is intact; carry on with your task. Your last turn failed on an API error, so redo its last step.", launch.prompt);
    try testing.expectEqualStrings(owl_icon ++ " paid · starting", findEffect(g.effects, .set_title).?.set_title.title);
    const now = f.st.get(paid_id).?;
    try testing.expectEqualStrings(session, now.session_id.?);
    try testing.expectEqual(model.Billing.subscription, now.launched_billing);
    try testing.expect(!now.switchPending());
    try testing.expectEqual(model.AgentState.starting, now.state);

    const sw: core.Command = .{ .switch_billing = .{ .agent = paid_id, .reason = .budget, .detail = budget_detail } };
    try f.no(.user, sw, .forbidden);
    try f.no(.{ .agent = "sabaoth" }, sw, .forbidden);
    const ghost = try f.refusal(.system, .{ .switch_billing = .{ .agent = "ghost", .reason = .budget, .detail = budget_detail } }, .no_such_agent);
    try testing.expectEqualStrings("No agent ghost.", ghost.message);
    const empty = try f.refusal(.system, .{ .switch_billing = .{ .agent = paid_id, .reason = .budget, .detail = "" } }, .bad_input);
    try testing.expectEqualStrings("detail is empty.", empty.message);

    _ = try f.spawn("sabaoth", "plain", .claude);
    const sub = try switchBilling(&f, "sabaoth/plain", .budget, budget_detail, false);
    try testing.expectEqual(@as(usize, 0), sub.events.len);
    try testing.expectEqual(@as(usize, 0), countTag(sub.effects, .close_tab));
    const again = try switchBilling(&f, paid_id, .budget, budget_detail, false);
    try testing.expectEqual(@as(usize, 0), again.events.len);
    try testing.expectEqual(@as(usize, 0), countTag(again.effects, .close_tab));
    const archon = try switchBilling(&f, "sabaoth", .budget, budget_detail, false);
    try testing.expectEqual(@as(usize, 0), archon.events.len);
}

test "a switch before any billed turn relaunches fresh, from the brief" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    _ = try paid(&f, "paid");
    const before = try (try f.arena()).dupe(u8, f.st.get(paid_id).?.session_id.?);
    const o = try switchBilling(&f, paid_id, .api_refused, refused_detail, true);
    try testing.expect(o.events[0].ev.billing_switched.fresh.?);
    try testing.expect(f.st.get(paid_id).?.switch_fresh);
    const g = try f.ok(.system, .{ .gone = .{ .agent = paid_id } });
    const l = g.events[0].ev.launched;
    try testing.expectEqual(model.LaunchMode.fresh, l.mode);
    try testing.expectEqual(@as(usize, 36), l.session_id.?.len);
    try testing.expect(!std.mem.eql(u8, before, l.session_id.?));
    const launch = findEffect(g.effects, .launch).?.launch;
    try testing.expectEqual(model.LaunchMode.fresh, launch.mode);
    try testing.expectEqualStrings("", launch.prompt);
    try testing.expectEqual(model.AgentState.starting, f.st.get(paid_id).?.state);
}

test "after a relaunch the old tab and the old token no longer name the Familiar" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    const sp = try paid(&f, "paid");
    const old = tokenOf(sp);
    const hash_before = f.st.get(paid_id).?.token_hash.?;
    try testing.expect(f.st.agentByBlock("b-paid") != null);
    try testing.expect(routing.authenticate(&f.st, identity.hash("admin"), paid_id, &old) != null);
    _ = try switchBilling(&f, paid_id, .budget, budget_detail, false);
    const g = try f.ok(.system, .{ .gone = .{ .agent = paid_id } });
    try testing.expect(f.st.agentByBlock("b-paid") == null);
    try testing.expect(!std.meta.eql(hash_before, f.st.get(paid_id).?.token_hash.?));
    try testing.expect(routing.authenticate(&f.st, identity.hash("admin"), paid_id, &old) == null);
    const new = tokenOf(g);
    try testing.expect(routing.authenticate(&f.st, identity.hash("admin"), paid_id, &new) != null);
}

/// Sabaoth spawns a gated API Familiar in its own worktree folder, and it submits.
fn gatedPaid(f: *Fixture, slug: []const u8) ![]const u8 {
    const a = try f.arena();
    const cwd = try std.fmt.allocPrint(a, "C:\\work\\app\\.worktrees\\{s}", .{slug});
    _ = try f.ok(.{ .agent = "sabaoth" }, .{ .spawn = .{ .slug = slug, .agent = .claude, .cwd = cwd, .verify = "zig build test", .billing = .api } });
    const id = try model.familiarId(a, "sabaoth", slug);
    _ = try f.ok(.system, .{ .program_status = .{ .agent = id, .status = status(.working) } });
    _ = try f.ok(.{ .agent = id }, .{ .done = .{ .summary = "migrated the schema" } });
    try testing.expectEqual(model.AgentState.in_review, f.st.get(id).?.state);
    return id;
}

test "a switch flips paused, lost and reviewed Familiars without closing anything" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    _ = try paid(&f, "p1");
    try f.move("sabaoth/p1", .paused);
    _ = try paid(&f, "p2");
    try f.move("sabaoth/p2", .lost);
    const g = try gatedPaid(&f, "g");
    for ([_][]const u8{ "sabaoth/p1", "sabaoth/p2", g }) |id| {
        const before = f.st.get(id).?.state;
        const o = try switchBilling(&f, id, .budget, budget_detail, false);
        try testing.expectEqual(std.meta.Tag(event.Event).billing_switched, std.meta.activeTag(o.events[0].ev));
        try testing.expect(!closesTabOf(o.effects, id));
        try testing.expectEqual(@as(usize, 0), countTag(o.effects, .launch));
        const now = f.st.get(id).?;
        try testing.expectEqual(before, now.state);
        try testing.expectEqual(model.Billing.subscription, now.billing);
        try testing.expect(now.switchPending());
    }
}

test "a switch before the tab is bound closes the tab once it binds" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    // The runner's first turn report can switch it before the sink's bind_rex lands.
    _ = try f.ok(.{ .agent = "sabaoth" }, .{ .spawn = .{ .slug = "paid", .agent = .claude, .billing = .api } });
    _ = try f.ok(.system, .{ .program_status = .{ .agent = paid_id, .status = status(.working) } });
    const sw = try switchBilling(&f, paid_id, .budget, budget_detail, false);
    try testing.expect(hasEvent(sw, .billing_switched));
    try testing.expect(f.st.get(paid_id).?.switchPending());

    const b = try f.ok(.system, .{ .bind_rex = .{ .agent = paid_id, .session_id = "s1", .window_id = "w-paid", .block_id = "b-paid" } });
    try testing.expect(b.events[0].ev == .rex_bound);
    try testing.expectEqual(@as(usize, 1), countTag(b.effects, .close_tab));
    const ct = findEffect(b.effects, .close_tab).?.close_tab;
    try testing.expectEqualStrings(paid_id, ct.agent);
    try testing.expectEqual(@as(i64, 0), ct.wait_idle_ms);

    // The gone relaunches it as for any switch; its new tab's bind closes nothing.
    const g = try f.ok(.system, .{ .gone = .{ .agent = paid_id } });
    try testing.expect(hasEvent(g, .launched));
    try testing.expect(!f.st.get(paid_id).?.switchPending());
    const again = try f.ok(.system, .{ .bind_rex = .{ .agent = paid_id, .session_id = "s1", .window_id = "w-2", .block_id = "b-2" } });
    try testing.expectEqual(@as(usize, 0), countTag(again.effects, .close_tab));
}

test "a switch while still starting, before the bind, closes the tab at the bind" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    // No status yet: the sink forwards one only after its bind_rex.
    _ = try f.ok(.{ .agent = "sabaoth" }, .{ .spawn = .{ .slug = "paid", .agent = .claude, .billing = .api } });
    try testing.expectEqual(model.AgentState.starting, f.st.get(paid_id).?.state);
    _ = try switchBilling(&f, paid_id, .budget, budget_detail, false);
    const b = try f.ok(.system, .{ .bind_rex = .{ .agent = paid_id, .session_id = "s1", .window_id = "w-paid", .block_id = "b-paid" } });
    try testing.expectEqual(@as(usize, 1), countTag(b.effects, .close_tab));
    try testing.expectEqualStrings(paid_id, findEffect(b.effects, .close_tab).?.close_tab.agent);
    const g = try f.ok(.system, .{ .gone = .{ .agent = paid_id } });
    try testing.expect(hasEvent(g, .launched));
    try testing.expectEqual(model.AgentState.starting, f.st.get(paid_id).?.state);
    try testing.expect(!f.st.get(paid_id).?.switchPending());
}

test "a bind with no pending switch, or of a reviewed Familiar, closes nothing" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    _ = try f.ok(.{ .agent = "sabaoth" }, .{ .spawn = .{ .slug = "paid", .agent = .claude, .billing = .api } });
    const p = try f.ok(.system, .{ .bind_rex = .{ .agent = paid_id, .session_id = "s1", .window_id = "w-paid", .block_id = "b-paid" } });
    try testing.expectEqual(@as(usize, 0), countTag(p.effects, .close_tab));
    _ = try f.spawn("sabaoth", "plain", .claude);
    const s = try f.ok(.system, .{ .bind_rex = .{ .agent = "sabaoth/plain", .session_id = "s1", .window_id = "w-plain", .block_id = "b-plain" } });
    try testing.expectEqual(@as(usize, 0), countTag(s.effects, .close_tab));

    // Flipped in review: its relaunch waits for the rework, so a bind closes nothing.
    const g = try gatedPaid(&f, "g");
    _ = try switchBilling(&f, g, .budget, budget_detail, false);
    try testing.expect(f.st.get(g).?.switchPending());
    const r = try f.ok(.system, .{ .bind_rex = .{ .agent = g, .session_id = "s1", .window_id = "w-g", .block_id = "b-g" } });
    try testing.expectEqual(@as(usize, 0), countTag(r.effects, .close_tab));
}

test "a gone with no pending switch is lost, as before" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    _ = try f.spawn("sabaoth", "plain", .claude);
    try f.move("sabaoth/plain", .working);
    _ = try paid(&f, "paid");
    for ([_][]const u8{ "sabaoth/plain", paid_id }) |id| {
        const g = try f.ok(.system, .{ .gone = .{ .agent = id } });
        try testing.expectEqual(model.AgentState.lost, f.st.get(id).?.state);
        try testing.expect(!hasEvent(g, .launched));
        var said = false;
        for (g.events) |l| {
            if (l.ev == .mail_sent and std.mem.eql(u8, l.ev.mail_sent.to, "sabaoth") and contains(l.ev.mail_sent.text, "process ended unexpectedly")) said = true;
        }
        try testing.expect(said);
    }
}

test "a Familiar in review relaunches at rework, not before" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    const g1 = try gatedPaid(&f, "g1");
    const s = try switchBilling(&f, g1, .budget, budget_detail, false);
    try testing.expect(!closesTabOf(s.effects, g1));
    try testing.expectEqual(model.AgentState.in_review, f.st.get(g1).?.state);

    const v = try f.ok(.system, .{ .verify_finished = .{ .agent = g1, .round = 1, .exit_code = 1, .output_tail = "boom" } });
    try testing.expectEqual(model.AgentState.working, f.st.get(g1).?.state);
    var mailed = false;
    for (v.events) |l| {
        if (l.ev == .mail_sent and std.mem.eql(u8, l.ev.mail_sent.to, g1) and std.mem.startsWith(u8, l.ev.mail_sent.text, "verify failed")) mailed = true;
    }
    try testing.expect(mailed);
    try testing.expect(closesTabOf(v.effects, g1));
    try testing.expectEqual(@as(i64, 0), findEffect(v.effects, .close_tab).?.close_tab.wait_idle_ms);
    try testing.expect(!notifiesMailTo(v.effects, g1));

    const gn = try f.ok(.system, .{ .gone = .{ .agent = g1 } });
    try testing.expect(hasEvent(gn, .launched));
    try testing.expectEqual(model.AgentState.starting, f.st.get(g1).?.state);
    const prompt = findEffect(gn.effects, .launch).?.launch.prompt;
    try testing.expectEqualStrings("Pleroma: you were moved from the API key to the subscription (the API budget for November is used up ($100.40 of $100)). Your conversation is intact; carry on with your task. Mail is waiting: call pleroma_inbox.", prompt);
    try testing.expect(std.mem.endsWith(u8, prompt, " Mail is waiting: call pleroma_inbox."));

    const g2 = try gatedPaid(&f, "g2");
    _ = try switchBilling(&f, g2, .budget, budget_detail, false);
    const fix = try f.ok(.{ .agent = "sabaoth" }, .{ .verdict = .{ .verdict = .fix, .notes = "use the full zig path", .familiar = "g2" } });
    try testing.expectEqual(model.AgentState.working, f.st.get(g2).?.state);
    try testing.expect(closesTabOf(fix.effects, g2));
    try testing.expect(!notifiesMailTo(fix.effects, g2));

    const g3 = try gatedPaid(&f, "g3");
    _ = try switchBilling(&f, g3, .budget, budget_detail, false);
    _ = try f.ok(.{ .agent = "sabaoth" }, .{ .verdict = .{ .verdict = .pass, .familiar = "g3" } });
    try testing.expectEqual(model.AgentState.done, f.st.get(g3).?.state);
    const end = try f.ok(.system, .{ .gone = .{ .agent = g3 } });
    try testing.expect(!hasEvent(end, .launched));
    try testing.expectEqual(@as(usize, 0), countTag(end.effects, .launch));
    try testing.expectEqual(model.AgentState.done, f.st.get(g3).?.state);
}

test "resume moves an API Familiar by hand or for a missing key" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const sab: routing.Caller = .{ .agent = "sabaoth" };
    _ = try f.summon("Sabaoth");
    _ = try paid(&f, "paid");
    try f.move(paid_id, .paused);

    var r = try f.refusal(sab, .{ .@"resume" = .{ .familiar = "paid", .billing = .api } }, .bad_input);
    try testing.expectEqualStrings("A Familiar can't be moved to the API: spawn a new one with billing \"api\".", r.message);
    r = try f.refusal(sab, .{ .@"resume" = .{ .familiar = "paid", .api_unavailable = "a\nb" } }, .bad_input);
    try testing.expectEqualStrings("api_unavailable contains a control character.", r.message);

    const o = try f.ok(sab, .{ .@"resume" = .{ .familiar = "paid", .billing = .subscription } });
    var bs_at: ?usize = null;
    var l_at: ?usize = null;
    for (o.events, 0..) |l, i| switch (l.ev) {
        .billing_switched => bs_at = i,
        .launched => l_at = i,
        else => {},
    };
    try testing.expect(bs_at.? < l_at.?);
    const bs = o.events[bs_at.?].ev.billing_switched;
    try testing.expectEqual(model.SwitchReason.by_hand, bs.reason);
    try testing.expectEqualStrings("Sabaoth asked for it", bs.detail);
    try testing.expectEqual(model.LaunchMode.@"resume", o.events[l_at.?].ev.launched.mode);
    try testing.expectEqualStrings("", findEffect(o.effects, .launch).?.launch.prompt);
    try testing.expectEqual(model.Billing.subscription, f.st.get(paid_id).?.launched_billing);
    try testing.expect(!f.st.get(paid_id).?.switchPending());

    _ = try paid(&f, "u1");
    try f.move("sabaoth/u1", .paused);
    const u = try f.ok(.user, .{ .@"resume" = .{ .familiar = "sabaoth/u1", .billing = .subscription } });
    try testing.expectEqualStrings("the user asked for it", u.events[0].ev.billing_switched.detail);

    _ = try paid(&f, "k1");
    try f.move("sabaoth/k1", .paused);
    const k = try f.ok(sab, .{ .@"resume" = .{ .familiar = "k1", .api_unavailable = no_key_note } });
    try testing.expectEqual(model.SwitchReason.no_key, k.events[0].ev.billing_switched.reason);
    try testing.expectEqualStrings(no_key_note, k.events[0].ev.billing_switched.detail);
    try testing.expectEqual(model.Billing.subscription, f.st.get("sabaoth/k1").?.launched_billing);

    _ = try f.spawn("sabaoth", "plain", .claude);
    try f.move("sabaoth/plain", .paused);
    const p1 = try f.ok(sab, .{ .@"resume" = .{ .familiar = "plain", .billing = .subscription } });
    try testing.expect(!hasEvent(p1, .billing_switched));
    try f.move("sabaoth/plain", .paused);
    const p2 = try f.ok(sab, .{ .@"resume" = .{ .familiar = "plain", .api_unavailable = no_key_note } });
    try testing.expect(!hasEvent(p2, .billing_switched));
}

test "pausing during a switch leaves the relaunch to the resume" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    _ = try paid(&f, "paid");
    _ = try switchBilling(&f, paid_id, .budget, budget_detail, false);
    _ = try f.ok(.user, .{ .pause = .{ .familiar = paid_id } });
    try testing.expectEqual(model.AgentState.pausing, f.st.get(paid_id).?.state);
    const g = try f.ok(.system, .{ .gone = .{ .agent = paid_id } });
    try testing.expectEqual(model.AgentState.paused, f.st.get(paid_id).?.state);
    try testing.expect(!hasEvent(g, .launched));
    try testing.expectEqual(@as(usize, 0), countTag(g.effects, .launch));
    const r = try f.ok(.{ .agent = "sabaoth" }, .{ .@"resume" = .{ .familiar = "paid" } });
    try testing.expect(!hasEvent(r, .billing_switched));
    try testing.expectEqualStrings("", findEffect(r.effects, .launch).?.launch.prompt);
    try testing.expectEqual(model.Billing.subscription, f.st.get(paid_id).?.launched_billing);
}

test "an API Familiar's title carries $" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    _ = try f.ok(.{ .agent = "sabaoth" }, .{ .spawn = .{ .slug = "paid", .agent = .claude, .billing = .api } });
    const o = try f.ok(.system, .{ .program_status = .{ .agent = paid_id, .status = status(.working) } });
    try testing.expectEqualStrings(owl_icon ++ " paid $ · working", findEffect(o.effects, .set_title).?.set_title.title);
}

test "an Aeon declares no state, and nobody is told when his process ends" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    try f.raw(.{ .aeon_created = .{ .id = "horos", .name = "Horos", .cwd = "C:\\Users\\u\\projects\\pleroma-aeons\\horos" } });
    try f.move("horos", .working);

    const r = try f.refusal(.{ .agent = "horos" }, .{ .set_state = .{ .state = .working } }, .forbidden);
    try testing.expectEqualStrings("Aeons don't declare a state: Pleroma reads it from your tab.", r.message);

    const o = try f.ok(.system, .{ .gone = .{ .agent = "horos" } });
    try testing.expectEqual(@as(usize, 1), o.events.len);
    const sc = o.events[0].ev.state_changed;
    try testing.expectEqualStrings("horos", sc.agent);
    try testing.expectEqual(model.AgentState.working, sc.from);
    try testing.expectEqual(model.AgentState.lost, sc.to);
    try testing.expectEqual(machine.Cause.exited, sc.cause);
    for (o.events) |l| try testing.expect(l.ev != .mail_sent and l.ev != .ask_opened);
    try testing.expectEqual(model.AgentState.lost, f.st.get("horos").?.state);
    // His own title and his own Codex: no notify_mail, and nothing for Sabaoth.
    try testing.expectEqualSlices(std.meta.Tag(core.Effect), &.{ .set_title, .refresh_codex }, try tagsOf(try f.arena(), o.effects));
    try testing.expectEqualStrings("horos", o.effects[0].set_title.agent);
    try testing.expectEqualStrings("horos", o.effects[1].refresh_codex.archon);
}

const horos_home = "C:\\Users\\u\\projects\\pleroma-aeons\\horos";

/// The user's wake_aeon for Horos, with the cwd serve's preflight gives a missing one.
fn horos(f: *Fixture) !core.Outcome {
    return f.ok(.user, .{ .wake_aeon = .{ .aeon = "horos", .cwd = horos_home } });
}

fn bindHoros(f: *Fixture) !void {
    _ = try f.ok(.system, .{ .bind_rex = .{ .agent = "horos", .session_id = "s1", .window_id = "w1", .block_id = "b1" } });
}

fn expectChange(l: event.Line, agent: []const u8, from: model.AgentState, to: model.AgentState, cause: machine.Cause) !void {
    const sc = l.ev.state_changed;
    try testing.expectEqualStrings(agent, sc.agent);
    try testing.expectEqual(from, sc.from);
    try testing.expectEqual(to, sc.to);
    try testing.expectEqual(cause, sc.cause);
}

test "wake_aeon creates Horos with no Archon, no session and no Kamea" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const bytes = zeroBurst(0);
    f.useEntropy(&bytes, .anu_qrng);
    const o = try horos(&f);

    const t = try eventTags(o);
    defer testing.allocator.free(t);
    try testing.expectEqualSlices(std.meta.Tag(event.Event), &.{ .aeon_created, .launched }, t);
    const created = o.events[0].ev.aeon_created;
    try testing.expectEqualStrings("horos", created.id);
    try testing.expectEqualStrings("Horos", created.name);
    try testing.expectEqualStrings(horos_home, created.cwd);
    const launched = o.events[1].ev.launched;
    try testing.expectEqualStrings("horos", launched.agent);
    try testing.expectEqual(model.LaunchMode.start, launched.mode);
    try testing.expect(launched.session_id != null);

    try testing.expectEqualSlices(std.meta.Tag(core.Effect), &.{ .launch, .refresh_codex }, try tagsOf(try f.arena(), o.effects));
    try testing.expectEqual(model.LaunchMode.start, o.effects[0].launch.mode);
    try testing.expectEqualStrings("horos", o.effects[1].refresh_codex.archon);
    try testing.expectEqual(@as(usize, 0), countTag(o.effects, .create_session));

    // No genesis: nothing drawn, and none in the snapshot.
    try testing.expectEqual(@as(usize, 0), f.fixed.pos);
    try testing.expect(!contains(try f.snap(), "genesis"));

    const h = f.st.get("horos").?;
    try testing.expectEqual(model.Role.aeon, h.role);
    try testing.expect(h.archon == null);
    try testing.expectEqual(model.AgentState.starting, h.state);
    const who = routing.authenticate(&f.st, identity.hash("admin"), "horos", &tokenOf(o)).?;
    try testing.expectEqualStrings("horos", who.agent);
}

test "wake_aeon's refusals" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    try world(&f);
    const agent = try f.refusal(.{ .agent = "sabaoth" }, .{ .wake_aeon = .{ .aeon = "horos", .cwd = horos_home } }, .forbidden);
    try testing.expectEqualStrings("Only the user or Abraxas wakes Aeons.", agent.message);
    const zeus = try f.refusal(.user, .{ .wake_aeon = .{ .aeon = "zeus", .cwd = horos_home } }, .no_such_agent);
    try testing.expectEqualStrings("No Aeon named 'zeus'. Aeons: Horos.", zeus.message);
    const no_cwd = try f.refusal(.user, .{ .wake_aeon = .{ .aeon = "Horos" } }, .bad_state);
    try testing.expectEqualStrings("Horos doesn't exist yet, and no folder was given for him.", no_cwd.message);
    const bad = try f.refusal(.user, .{ .wake_aeon = .{ .aeon = "horos", .cwd = "a\nb" } }, .bad_input);
    try testing.expectEqualStrings("cwd contains a control character.", bad.message);

    _ = try horos(&f);
    const awake = try f.refusal(.user, .{ .wake_aeon = .{ .aeon = "horos" } }, .bad_state);
    try testing.expectEqualStrings("Horos is starting; he is already awake.", awake.message);
}

test "Horos's pane drives his state, and a stuck pane is his own ask" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    _ = try horos(&f);

    const w = try f.ok(.system, .{ .program_status = .{ .agent = "horos", .status = status(.working) } });
    try testing.expectEqual(@as(usize, 1), w.events.len);
    try expectChange(w.events[0], "horos", .starting, .working, .program_working);
    const i = try f.ok(.system, .{ .program_status = .{ .agent = "horos", .status = status(.idle) } });
    try testing.expectEqual(@as(usize, 1), i.events.len);
    try expectChange(i.events[0], "horos", .working, .idle, .program_idle);

    const b = try f.ok(.system, .{ .program_status = .{ .agent = "horos", .status = .{ .state = .blocked, .kind = .permission, .msg = "Allow Edit?" } } });
    try testing.expectEqual(@as(usize, 1), b.events.len);
    const opened = b.events[0].ev.ask_opened;
    try testing.expectEqualStrings("horos", opened.archon);
    try testing.expectEqualStrings("horos", opened.agent);
    try testing.expectEqual(model.AskKind.prompt, opened.kind);
    try testing.expectEqualStrings("Horos is stuck at a permission prompt: Allow Edit?", opened.text);
    try testing.expectEqual(model.Role.aeon, f.st.get("horos").?.role);

    const done = try f.refusal(.{ .agent = "horos" }, .{ .done = .{ .summary = "checked it" } }, .forbidden);
    try testing.expectEqualStrings("Only Familiars finish with done or fail.", done.message);
    const failed = try f.refusal(.{ .agent = "horos" }, .{ .fail = .{ .reason = "no" } }, .forbidden);
    try testing.expectEqualStrings("Only Familiars finish with done or fail.", failed.message);
    const asked = try f.refusal(.{ .agent = "horos" }, .{ .ask = .{ .text = "May I?" } }, .forbidden);
    try testing.expectEqualStrings("Aeons don't ask the user.", asked.message);
}

test "sleep_aeon closes his tab now, and wake_aeon starts him fresh" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const created = try horos(&f);
    try bindHoros(&f);
    _ = try f.ok(.system, .{ .program_status = .{ .agent = "horos", .status = status(.working) } });

    const s = try f.ok(.user, .{ .sleep_aeon = .{ .aeon = "horos" } });
    try testing.expectEqual(@as(usize, 1), s.events.len);
    try expectChange(s.events[0], "horos", .working, .sleeping, .sleep);
    try testing.expectEqualSlices(std.meta.Tag(core.Effect), &.{ .set_title, .close_tab, .refresh_codex }, try tagsOf(try f.arena(), s.effects));
    // His bound tab's ids, read now: the Rex sink's lookup could run after a wake.
    const ct = s.effects[1].close_tab;
    try testing.expectEqualStrings("horos", ct.agent);
    try testing.expectEqual(@as(i64, 0), ct.wait_idle_ms);
    try testing.expectEqualStrings("s1", ct.session);
    try testing.expectEqualStrings("w1", ct.window);

    const again = try f.ok(.user, .{ .sleep_aeon = .{ .aeon = "Horos" } });
    try testing.expectEqual(@as(usize, 0), again.events.len);

    const w = try f.ok(.user, .{ .wake_aeon = .{ .aeon = "horos" } });
    const t = try eventTags(w);
    defer testing.allocator.free(t);
    try testing.expectEqualSlices(std.meta.Tag(event.Event), &.{ .launched, .state_changed }, t);
    try testing.expectEqual(model.LaunchMode.fresh, w.events[0].ev.launched.mode);
    try expectChange(w.events[1], "horos", .sleeping, .starting, .wake);
    try testing.expectEqual(model.LaunchMode.fresh, findEffect(w.effects, .launch).?.launch.mode);
    try testing.expectEqual(@as(usize, 0), countTag(w.effects, .close_tab));
    try testing.expect(!std.mem.eql(u8, created.events[1].ev.launched.token_hash, w.events[0].ev.launched.token_hash));
}

fn expectCloseTab(effects: []const core.Effect, session: []const u8, window: []const u8) !void {
    try testing.expectEqual(@as(usize, 1), countTag(effects, .close_tab));
    const ct = findEffect(effects, .close_tab).?.close_tab;
    try testing.expectEqualStrings("horos", ct.agent);
    try testing.expectEqual(@as(i64, 0), ct.wait_idle_ms);
    try testing.expectEqualStrings(session, ct.session);
    try testing.expectEqualStrings(window, ct.window);
}

test "every way an Aeon sleeps closes his bound tab by the ids he has then" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    try world(&f);
    _ = try horos(&f);
    try bindHoros(&f);
    try f.move("horos", .working);
    try expectCloseTab((try f.ok(.user, .{ .sleep_aeon = .{ .aeon = "horos" } })).effects, "s1", "w1");

    _ = try f.ok(.user, .{ .wake_aeon = .{ .aeon = "horos" } });
    _ = try f.ok(.system, .{ .bind_rex = .{ .agent = "horos", .session_id = "s2", .window_id = "w2", .block_id = "b2" } });
    try f.move("horos", .working);
    try expectCloseTab((try f.ok(.user, .{ .sleep = .{} })).effects, "s2", "w2");

    _ = try f.ok(.user, .{ .wake_aeon = .{ .aeon = "horos" } });
    _ = try f.ok(.system, .{ .bind_rex = .{ .agent = "horos", .session_id = "s3", .window_id = "w3", .block_id = "b3" } });
    try f.move("horos", .working);
    try expectCloseTab((try f.ok(.system, .stop_aeons)).effects, "s3", "w3");

    // With no tab bound yet there is nothing to close: a by-agent close could only find a later tab.
    _ = try f.ok(.user, .wake_aeons);
    try testing.expectEqual(@as(usize, 0), countTag((try f.ok(.user, .{ .sleep_aeon = .{ .aeon = "horos" } })).effects, .close_tab));
}

test "a tab that binds to a sleeping Aeon is tracked and closed at once by its ids" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try horos(&f);
    // His first open is still in flight when he is put to sleep.
    _ = try f.ok(.user, .{ .sleep_aeon = .{ .aeon = "horos" } });
    const b = try f.ok(.system, .{ .bind_rex = .{ .agent = "horos", .session_id = "s9", .window_id = "w9", .block_id = "b9" } });
    try testing.expectEqual(@as(usize, 1), b.events.len);
    try testing.expectEqualStrings("w9", b.events[0].ev.rex_bound.window_id);
    try testing.expectEqualStrings("w9", f.st.get("horos").?.rex_window.?);
    try expectCloseTab(b.effects, "s9", "w9");
}

test "a bind to an awake Aeon, or to a held Familiar, closes nothing" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    try world(&f);
    _ = try horos(&f);
    const awake = try f.ok(.system, .{ .bind_rex = .{ .agent = "horos", .session_id = "s1", .window_id = "w1", .block_id = "b1" } });
    try testing.expectEqual(model.AgentState.starting, f.st.get("horos").?.state);
    try testing.expectEqual(@as(usize, 0), countTag(awake.effects, .close_tab));

    inline for (.{ model.AgentState.pausing, model.AgentState.paused }) |held| {
        try f.move("sabaoth/fix-auth", held);
        const o = try f.ok(.system, .{ .bind_rex = .{ .agent = "sabaoth/fix-auth", .session_id = "s1", .window_id = "w5", .block_id = "b5" } });
        try testing.expectEqual(@as(usize, 1), o.events.len);
        try testing.expect(o.events[0].ev == .rex_bound);
        try testing.expectEqual(@as(usize, 0), countTag(o.effects, .close_tab));
        try testing.expectEqual(@as(usize, 0), countTag(o.effects, .close_session));
    }
    // A lost Aeon's bind closes nothing either: alive recovers him.
    _ = try f.ok(.system, .{ .gone = .{ .agent = "horos" } });
    const lost = try f.ok(.system, .{ .bind_rex = .{ .agent = "horos", .session_id = "s1", .window_id = "w1", .block_id = "b1" } });
    try testing.expectEqual(@as(usize, 0), countTag(lost.effects, .close_tab));
}

test "a lost Horos's relaunch closes his old tab by the ids it had" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try horos(&f);
    try bindHoros(&f);
    _ = try f.ok(.system, .{ .program_status = .{ .agent = "horos", .status = status(.working) } });

    const g = try f.ok(.system, .{ .gone = .{ .agent = "horos" } });
    try testing.expectEqual(model.AgentState.lost, f.st.get("horos").?.state);
    for (g.events) |l| try testing.expect(l.ev != .mail_sent and l.ev != .ask_opened);

    const w = try f.ok(.user, .{ .wake_aeon = .{ .aeon = "horos" } });
    try testing.expect(w.effects.len >= 2);
    try testing.expect(w.effects[0] == .close_tab);
    const ct = w.effects[0].close_tab;
    try testing.expectEqualStrings("horos", ct.agent);
    try testing.expectEqual(@as(i64, 0), ct.wait_idle_ms);
    try testing.expectEqualStrings("s1", ct.session);
    try testing.expectEqualStrings("w1", ct.window);
    try testing.expect(w.effects[1] == .launch);
    try testing.expectEqual(model.LaunchMode.fresh, w.effects[1].launch.mode);
    try testing.expectEqual(@as(usize, 1), countTag(w.effects, .close_tab));
    try expectChange(w.events[1], "horos", .lost, .starting, .wake);
    try testing.expect(f.st.get("horos").?.rex_window == null);
}

test "the emergency stop sleeps Aeons, and only a serve stop's sleep is woken by wake_aeons" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    try world(&f);
    _ = try horos(&f);
    try f.move("horos", .working);

    const stop = try f.ok(.user, .{ .sleep = .{} });
    try testing.expectEqual(@as(usize, 0), countTag(stop.effects, .close_tab));
    const slept = f.st.get("horos").?;
    try testing.expectEqual(model.AgentState.sleeping, slept.state);
    try testing.expect(!slept.aeon.?.server_slept);
    const none = try f.ok(.user, .wake_aeons);
    try testing.expectEqual(@as(usize, 0), none.events.len);

    _ = try f.ok(.user, .{ .wake_aeon = .{ .aeon = "horos" } });
    _ = try f.ok(.system, .{ .program_status = .{ .agent = "horos", .status = status(.working) } });
    const down = try f.ok(.system, .stop_aeons);
    try testing.expectEqual(@as(usize, 1), down.events.len);
    try expectChange(down.events[0], "horos", .working, .sleeping, .server_stop);
    try testing.expect(f.st.get("horos").?.aeon.?.server_slept);
    try testing.expectEqual(@as(usize, 0), countTag(down.effects, .close_tab));

    const by_user = try f.refusal(.user, .stop_aeons, .forbidden);
    try testing.expectEqualStrings("Only Pleroma itself can do that.", by_user.message);
    const by_archon = try f.refusal(.{ .agent = "sabaoth" }, .wake_aeons, .forbidden);
    try testing.expectEqualStrings("Only the user wakes Aeons.", by_archon.message);

    const up = try f.ok(.user, .wake_aeons);
    const t = try eventTags(up);
    defer testing.allocator.free(t);
    try testing.expectEqualSlices(std.meta.Tag(event.Event), &.{ .launched, .state_changed }, t);
    try testing.expectEqual(model.LaunchMode.fresh, up.events[0].ev.launched.mode);
    try expectChange(up.events[1], "horos", .sleeping, .starting, .wake);
    const twice = try f.ok(.user, .wake_aeons);
    try testing.expectEqual(@as(usize, 0), twice.events.len);

    // A lost Horos sleeps too, so pleroma up relaunches him.
    _ = try f.ok(.system, .{ .gone = .{ .agent = "horos" } });
    try testing.expectEqual(model.AgentState.lost, f.st.get("horos").?.state);
    const lost = try f.ok(.system, .stop_aeons);
    try testing.expectEqual(@as(usize, 1), lost.events.len);
    try expectChange(lost.events[0], "horos", .lost, .sleeping, .server_stop);
}

test "Aeons have no Kamea, send and receive no mail, and own their Codex" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const bytes = zeroBurst(0);
    f.useEntropy(&bytes, .anu_qrng);
    try world(&f);
    _ = try horos(&f);
    const pos = f.fixed.pos;

    const cast = try f.refusal(.{ .agent = "horos" }, .{ .oracle = .{ .mode = .cast } }, .forbidden);
    try testing.expectEqualStrings("Aeons have no Kamea square: the oracle is for Archons and Familiars.", cast.message);
    try testing.expectEqual(pos, f.fixed.pos);

    const out = try f.refusal(.{ .agent = "horos" }, .{ .send = .{ .to = "sabaoth", .text = "hello" } }, .bad_route);
    try testing.expectEqualStrings("Aeons send no mail.", out.message);
    for ([_][]const u8{ "horos", "Horos" }) |to| {
        const in = try f.refusal(.{ .agent = "sabaoth" }, .{ .send = .{ .to = to, .text = "hello" } }, .bad_route);
        try testing.expectEqualStrings("Horos is an Aeon; Aeons receive no mail.", in.message);
    }
    const p = try f.refusal(.{ .agent = "horos" }, .{ .pause = .{ .familiar = "fix-auth" } }, .forbidden);
    try testing.expectEqualStrings("Only Archons and the user can do that.", p.message);

    const c = try f.ok(.{ .agent = "horos" }, .{ .codex_add = .{ .kind = .note, .text = "Ready for reviews." } });
    try testing.expectEqual(@as(usize, 1), c.events.len);
    const entry = c.events[0].ev.codex_added;
    try testing.expectEqualStrings("horos", entry.agent);
    try testing.expectEqualStrings("horos", entry.archon);
    try testing.expectEqualSlices(std.meta.Tag(core.Effect), &.{.refresh_codex}, try tagsOf(try f.arena(), c.effects));
    try testing.expectEqualStrings("horos", c.effects[0].refresh_codex.archon);

    const n = try f.ok(.system, .{ .nudge_missed = .{ .agent = "horos" } });
    try testing.expectEqual(@as(usize, 0), n.events.len);
    try testing.expectEqual(@as(usize, 0), n.effects.len);
}

/// Sabaoth spawns a claude Familiar that Horos reviews, with base "b0b0".
fn reviewed(f: *Fixture, slug: []const u8, cwd: []const u8, verify: ?[]const u8) !core.Outcome {
    return f.ok(.{ .agent = "sabaoth" }, .{ .spawn = .{ .slug = slug, .agent = .claude, .cwd = cwd, .verify = verify, .review = true, .base = "b0b0" } });
}

/// The packer's report that the round's packet is written, with Horos's home. `packed` is a Zig keyword.
fn @"packed"(f: *Fixture, id: []const u8, round: u32) !core.Outcome {
    return f.ok(.system, .{ .packet_written = .{ .agent = id, .round = round, .aeon_home = horos_home } });
}

/// A review-only Familiar spawned in cwd, working, then done: its packet is being written.
fn submitReview(f: *Fixture, slug: []const u8, cwd: []const u8) ![]const u8 {
    _ = try reviewed(f, slug, cwd, null);
    const id = try model.familiarId(try f.arena(), "sabaoth", slug);
    try f.move(id, .working);
    _ = try f.ok(.{ .agent = id }, .{ .done = .{ .summary = "s1" } });
    return id;
}

test "a review spawn records its base, and needs one" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    const o = try reviewed(&f, "rev", "C:\\work\\app-rev", null);
    const t = try eventTags(o);
    defer testing.allocator.free(t);
    try testing.expectEqualSlices(std.meta.Tag(event.Event), &.{ .familiar_spawned, .base_recorded, .launched }, t);
    try testing.expectEqual(@as(?bool, true), o.events[0].ev.familiar_spawned.review);
    const br = o.events[1].ev.base_recorded;
    try testing.expectEqualStrings("sabaoth/rev", br.agent);
    try testing.expectEqualStrings("b0b0", br.base);
    const g = f.st.get("sabaoth/rev").?.gate.?;
    try testing.expect(g.review);
    try testing.expect(g.verify == null);
    try testing.expectEqualStrings("b0b0", g.base.?);

    const sab: routing.Caller = .{ .agent = "sabaoth" };
    const nb = try f.refusal(sab, .{ .spawn = .{ .slug = "rev2", .agent = .claude, .cwd = "C:\\work\\app-rev2", .review = true } }, .bad_state);
    try testing.expectEqualStrings("review needs the folder's base commit, which serve records when agents are on.", nb.message);
    const wt = try f.refusal(sab, .{ .spawn = .{ .slug = "rev2", .agent = .claude, .worktree = true, .review = true, .base = "b0b0" } }, .bad_input);
    try testing.expectEqualStrings("worktree can't be used with verify or review: give the Familiar a git worktree as its cwd.", wt.message);
    const own = try f.refusal(sab, .{ .spawn = .{ .slug = "rev2", .agent = .claude, .cwd = "C:\\work\\app", .review = true, .base = "b0b0" } }, .conflict);
    try testing.expectEqualStrings("C:\\work\\app is your folder or holds it. A Familiar with verify or review needs a folder of its own: give it a git worktree (git worktree add) as its cwd.", own.message);
}

test "spawn refuses a base that isn't a commit id" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    const sab: routing.Caller = .{ .agent = "sabaoth" };
    const before = f.st.nextSeq();
    const msg = "base must be a commit id: 4 to 64 hex characters.";
    const bad = [_][]const u8{ "--output=C:\\x\\y", "abc", "b0b0g", "", "a" ++ "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef" };
    for (bad) |b| {
        const r = try f.refusal(sab, .{ .spawn = .{ .slug = "rev", .agent = .claude, .cwd = "C:\\work\\app-rev", .review = true, .base = b } }, .bad_input);
        try testing.expectEqualStrings(msg, r.message);
    }
    try testing.expectEqual(before, f.st.nextSeq());
    const sha = "0123456789abcdefABCDEF0123456789abcdef01";
    const o = try f.ok(sab, .{ .spawn = .{ .slug = "rev", .agent = .claude, .cwd = "C:\\work\\app-rev", .review = true, .base = sha } });
    try testing.expectEqualStrings(sha, o.events[1].ev.base_recorded.base);
}

test "a review-only done asks for a packet" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    _ = try reviewed(&f, "rev", "C:\\work\\app-rev", null);
    try f.move("sabaoth/rev", .working);
    const o = try f.ok(.{ .agent = "sabaoth/rev" }, .{ .done = .{ .summary = "s1" } });
    const t = try eventTags(o);
    defer testing.allocator.free(t);
    try testing.expectEqualSlices(std.meta.Tag(event.Event), &.{ .codex_added, .review_submitted, .state_changed, .packet_requested }, t);
    try testing.expectEqual(model.CodexKind.note, o.events[0].ev.codex_added.kind);
    try expectChange(o.events[2], "sabaoth/rev", .working, .in_review, .submit);
    try testing.expectEqualStrings("sabaoth/rev", o.events[3].ev.packet_requested.agent);
    try testing.expectEqual(@as(u32, 1), o.events[3].ev.packet_requested.round);
    const wp = findEffect(o.effects, .write_packet).?.write_packet;
    try testing.expectEqualStrings("sabaoth/rev", wp.agent);
    try testing.expectEqual(@as(u32, 1), wp.round);
    try testing.expectEqualStrings("C:\\work\\app-rev", wp.cwd);
    try testing.expectEqualStrings("b0b0", wp.base);
    try testing.expectEqualStrings("no verify command", wp.verify);
    try testing.expectEqual(@as(usize, 0), countTag(o.effects, .run_verify));
    try testing.expectEqual(state_mod.ReviewPhase.packing, f.st.get("sabaoth/rev").?.reviewPhase().?);
}

test "with review, a verify pass asks for a packet instead of finishing" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    _ = try reviewed(&f, "rev", "C:\\work\\app-rev", "zig build test");
    try f.move("sabaoth/rev", .working);
    const d = try f.ok(.{ .agent = "sabaoth/rev" }, .{ .done = .{ .summary = "s1" } });
    try testing.expectEqual(@as(usize, 1), countTag(d.effects, .run_verify));
    try testing.expectEqual(@as(usize, 0), countTag(d.effects, .write_packet));
    const v = try f.ok(.system, .{ .verify_finished = .{ .agent = "sabaoth/rev", .round = 1, .exit_code = 0, .output_tail = "ok" } });
    const t = try eventTags(v);
    defer testing.allocator.free(t);
    try testing.expectEqualSlices(std.meta.Tag(event.Event), &.{ .verify_finished, .packet_requested }, t);
    const wp = findEffect(v.effects, .write_packet).?.write_packet;
    try testing.expectEqualStrings("Command: zig build test\nExit code: 0\n\nLast lines of its output:\nok", wp.verify);
    try testing.expectEqual(@as(u32, 1), wp.round);
    try testing.expectEqualStrings("b0b0", wp.base);
    try testing.expectEqual(model.AgentState.in_review, f.st.get("sabaoth/rev").?.state);
    try testing.expectEqual(@as(usize, 0), try mailsTo(&f, "sabaoth"));
}

test "the first packet creates Horos and gives him the review" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    const id = try submitReview(&f, "rev", "C:\\work\\app-rev");
    try testing.expect(f.st.get("horos") == null);
    const o = try @"packed"(&f, id, 1);
    const t = try eventTags(o);
    defer testing.allocator.free(t);
    try testing.expectEqualSlices(std.meta.Tag(event.Event), &.{ .review_queued, .aeon_created, .launched, .review_started }, t);
    try testing.expectEqualStrings("sabaoth/rev", o.events[0].ev.review_queued.agent);
    const created = o.events[1].ev.aeon_created;
    try testing.expectEqualStrings("horos", created.id);
    try testing.expectEqualStrings("Horos", created.name);
    try testing.expectEqualStrings(horos_home, created.cwd);
    try testing.expectEqual(model.LaunchMode.start, o.events[2].ev.launched.mode);
    const rs = o.events[3].ev.review_started;
    try testing.expectEqualStrings("sabaoth/rev", rs.agent);
    try testing.expectEqual(@as(u32, 1), rs.round);
    try testing.expectEqualStrings("horos", rs.aeon);
    try testing.expect(rs.lost == null);
    try testing.expectEqual(@as(usize, 1), countTag(o.effects, .launch));
    try testing.expectEqualStrings("horos", f.st.reviewerOf("sabaoth/rev").?.id);
    try testing.expectEqual(@as(usize, 0), (try f.st.reviewQueue(try f.arena())).len);
}

test "reviews queue first in, first out" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    const a = try submitReview(&f, "a", "C:\\work\\q-a");
    const b = try submitReview(&f, "b", "C:\\work\\q-b");
    const c = try submitReview(&f, "c", "C:\\work\\q-c");
    const first = try @"packed"(&f, a, 1);
    try testing.expectEqual(@as(usize, 1), countTag(first.effects, .launch));
    try testing.expectEqualStrings("horos", f.st.reviewerOf(a).?.id);

    for ([_][]const u8{ c, b }) |id| {
        const o = try @"packed"(&f, id, 1);
        const t = try eventTags(o);
        defer testing.allocator.free(t);
        try testing.expectEqualSlices(std.meta.Tag(event.Event), &.{.review_queued}, t);
        try testing.expectEqual(@as(usize, 0), countTag(o.effects, .launch));
    }
    const q = try f.st.reviewQueue(try f.arena());
    try testing.expectEqual(@as(usize, 2), q.len);
    try testing.expectEqualStrings(c, q[0].id);
    try testing.expectEqualStrings(b, q[1].id);
    try testing.expectEqualStrings(a, f.st.get("horos").?.aeon.?.reviewing.?);
}

test "a stale or failed packet" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    const id = try submitReview(&f, "rev", "C:\\work\\app-rev");
    const stale = try f.ok(.system, .{ .packet_written = .{ .agent = id, .round = 2, .aeon_home = horos_home } });
    try testing.expectEqual(@as(usize, 0), stale.events.len);
    try testing.expectEqual(state_mod.ReviewPhase.packing, f.st.get(id).?.reviewPhase().?);

    const r = try f.refusal(.user, .{ .packet_written = .{ .agent = id, .round = 1, .aeon_home = horos_home } }, .forbidden);
    try testing.expectEqualStrings("Only Pleroma itself can do that.", r.message);
    _ = try f.refusal(.system, .{ .packet_written = .{ .agent = "sabaoth/nope", .round = 1 } }, .no_such_agent);

    const o = try f.ok(.system, .{ .packet_written = .{ .agent = id, .round = 1, .failed = "git diff: exit 128" } });
    const t = try eventTags(o);
    defer testing.allocator.free(t);
    try testing.expectEqualSlices(std.meta.Tag(event.Event), &.{ .review_escalated, .codex_added, .mail_sent }, t);
    try testing.expectEqual(model.EscalationReason.packet_failed, o.events[0].ev.review_escalated.reason);
    try testing.expectEqual(@as(u32, 1), o.events[0].ev.review_escalated.round);
    const note = o.events[1].ev.codex_added;
    try testing.expectEqual(model.CodexKind.note, note.kind);
    try testing.expectEqualStrings(id, note.agent);
    try testing.expectEqualStrings("sabaoth", note.archon);
    try testing.expectEqualStrings("Pleroma couldn't prepare its review (round 1): git diff: exit 128; waiting for Sabaoth's verdict.", note.text);
    const mail = o.events[2].ev.mail_sent;
    try testing.expectEqualStrings("pleroma", mail.from);
    try testing.expectEqualStrings("sabaoth", mail.to);
    try testing.expectEqualStrings("Pleroma couldn't prepare rev's review (round 1): git diff: exit 128\nReview it yourself: decide with pleroma_verdict (familiar \"rev\"): pass, fix with notes, or fail.", mail.text);
    try testing.expectEqualStrings("sabaoth", findEffect(o.effects, .notify_mail).?.notify_mail.agent);
    try testing.expectEqual(@as(usize, 1), try mailsTo(&f, "sabaoth"));
    try testing.expect(f.st.get("horos") == null);
    try testing.expectEqual(state_mod.ReviewPhase.deciding, f.st.get(id).?.reviewPhase().?);
}

test "an idle Horos is relaunched fresh for the next review" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    const id = try submitReview(&f, "rev", "C:\\work\\app-rev");
    _ = try horos(&f);
    try bindHoros(&f);
    _ = try f.ok(.system, .{ .program_status = .{ .agent = "horos", .status = status(.working) } });
    _ = try f.ok(.system, .{ .program_status = .{ .agent = "horos", .status = status(.idle) } });

    const o = try @"packed"(&f, id, 1);
    const tags = try tagsOf(try f.arena(), o.effects);
    const close_at = std.mem.findScalar(std.meta.Tag(core.Effect), tags, .close_tab).?;
    const launch_at = std.mem.findScalar(std.meta.Tag(core.Effect), tags, .launch).?;
    try testing.expect(close_at < launch_at);
    try expectCloseTab(o.effects, "s1", "w1");
    try testing.expectEqual(@as(usize, 1), countTag(o.effects, .launch));
    try testing.expectEqual(model.LaunchMode.fresh, o.effects[launch_at].launch.mode);

    const t = try eventTags(o);
    defer testing.allocator.free(t);
    try testing.expectEqualSlices(std.meta.Tag(event.Event), &.{ .review_queued, .launched, .state_changed, .review_started }, t);
    try expectChange(o.events[2], "horos", .idle, .starting, .review);
    try testing.expectEqualStrings(id, o.events[3].ev.review_started.agent);
}

test "a sleeping Horos holds the queue, and his wake takes its head" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    const id = try submitReview(&f, "rev", "C:\\work\\app-rev");
    _ = try horos(&f);
    try bindHoros(&f);
    _ = try f.ok(.system, .{ .program_status = .{ .agent = "horos", .status = status(.working) } });
    _ = try f.ok(.user, .{ .sleep_aeon = .{ .aeon = "horos" } });

    const p = try @"packed"(&f, id, 1);
    const pt = try eventTags(p);
    defer testing.allocator.free(pt);
    try testing.expectEqualSlices(std.meta.Tag(event.Event), &.{.review_queued}, pt);
    try testing.expectEqual(@as(usize, 0), countTag(p.effects, .launch));
    try testing.expectEqual(@as(usize, 1), (try f.st.reviewQueue(try f.arena())).len);

    const w = try f.ok(.user, .{ .wake_aeon = .{ .aeon = "horos" } });
    const t = try eventTags(w);
    defer testing.allocator.free(t);
    try testing.expectEqualSlices(std.meta.Tag(event.Event), &.{ .launched, .state_changed, .review_started }, t);
    try testing.expectEqual(model.LaunchMode.fresh, w.events[0].ev.launched.mode);
    try expectChange(w.events[1], "horos", .sleeping, .starting, .wake);
    try testing.expectEqualStrings(id, w.events[2].ev.review_started.agent);
    try testing.expectEqual(@as(usize, 1), countTag(w.effects, .launch));
    try testing.expectEqualStrings("horos", f.st.reviewerOf(id).?.id);
    try testing.expectEqual(@as(usize, 0), (try f.st.reviewQueue(try f.arena())).len);
}

test "wake_aeons gives a serve-stopped Horos the queue's head" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    const id = try submitReview(&f, "rev", "C:\\work\\app-rev");
    _ = try horos(&f);
    _ = try f.ok(.system, .stop_aeons);
    _ = try @"packed"(&f, id, 1);
    try testing.expect(f.st.reviewerOf(id) == null);

    const up = try f.ok(.user, .wake_aeons);
    const t = try eventTags(up);
    defer testing.allocator.free(t);
    try testing.expectEqualSlices(std.meta.Tag(event.Event), &.{ .launched, .state_changed, .review_started }, t);
    try expectChange(up.events[1], "horos", .sleeping, .starting, .wake);
    try testing.expectEqualStrings(id, up.events[2].ev.review_started.agent);
    try testing.expectEqual(@as(usize, 1), countTag(up.effects, .launch));
}

test "a wake that creates Horos gives him the queue's head" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    const id = try submitReview(&f, "rev", "C:\\work\\app-rev");
    const p = try f.ok(.system, .{ .packet_written = .{ .agent = id, .round = 1, .aeon_home = null } });
    const pt = try eventTags(p);
    defer testing.allocator.free(pt);
    try testing.expectEqualSlices(std.meta.Tag(event.Event), &.{.review_queued}, pt);
    try testing.expectEqual(@as(usize, 1), (try f.st.reviewQueue(try f.arena())).len);
    try testing.expect(f.st.get("horos") == null);

    const w = try horos(&f);
    const t = try eventTags(w);
    defer testing.allocator.free(t);
    try testing.expectEqualSlices(std.meta.Tag(event.Event), &.{ .aeon_created, .launched, .review_started }, t);
    const rs = w.events[2].ev.review_started;
    try testing.expectEqualStrings(id, rs.agent);
    try testing.expectEqual(@as(u32, 1), rs.round);
    try testing.expectEqualStrings("horos", rs.aeon);
    try testing.expectEqual(@as(usize, 1), countTag(w.effects, .launch));
    try testing.expectEqualStrings("horos", f.st.reviewerOf(id).?.id);
    try testing.expectEqual(@as(usize, 0), (try f.st.reviewQueue(try f.arena())).len);
}

test "a Horos whose launch is in flight takes the review in that launch; a bound one is relaunched" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    const a = try submitReview(&f, "a", "C:\\work\\q-a");
    _ = try horos(&f);
    const o = try @"packed"(&f, a, 1);
    const t = try eventTags(o);
    defer testing.allocator.free(t);
    try testing.expectEqualSlices(std.meta.Tag(event.Event), &.{ .review_queued, .review_started }, t);
    try testing.expectEqual(@as(usize, 0), countTag(o.effects, .launch));
    try testing.expectEqualStrings("horos", f.st.reviewerOf(a).?.id);

    // A bound, starting Horos (his review ended) is relaunched for the next one.
    var f2: Fixture = undefined;
    f2.init();
    defer f2.deinit();
    _ = try f2.summon("Sabaoth");
    const b = try submitReview(&f2, "b", "C:\\work\\q-b");
    _ = try horos(&f2);
    try bindHoros(&f2);
    const p = try @"packed"(&f2, b, 1);
    try expectCloseTab(p.effects, "s1", "w1");
    try testing.expectEqual(@as(usize, 1), countTag(p.effects, .launch));
    try testing.expectEqual(model.LaunchMode.fresh, findEffect(p.effects, .launch).?.launch.mode);
    try testing.expectEqualStrings(b, p.events[p.events.len - 1].ev.review_started.agent);
}

// ---- A3a Task 3: Horos's verdicts -------------------------------------------

const as_horos: routing.Caller = .{ .agent = "horos" };

/// Sabaoth's review-only sabaoth/rev, submitted and packed (which creates Horos), under
/// Horos's review in round 1 with his tab bound.
fn underReview(f: *Fixture) ![]const u8 {
    _ = try f.summon("Sabaoth");
    const id = try submitReview(f, "rev", "C:\\work\\app-rev");
    _ = try @"packed"(f, id, 1);
    try bindHoros(f);
    return id;
}

/// Horos's verdict on the review he holds, naming no Familiar.
fn horosSays(f: *Fixture, verdict: model.Verdict, notes: ?[]const u8) !core.Outcome {
    return f.ok(as_horos, .{ .verdict = .{ .verdict = verdict, .notes = notes } });
}

/// The Familiar's done for this round (summary "s<round>"), its verify passing when it has
/// one, and its packet written.
fn resubmit(f: *Fixture, id: []const u8, round: u32, verify: bool) !void {
    _ = try f.ok(.{ .agent = id }, .{ .done = .{ .summary = try std.fmt.allocPrint(try f.arena(), "s{d}", .{round}) } });
    if (verify) _ = try f.ok(.system, .{ .verify_finished = .{ .agent = id, .round = round, .exit_code = 0, .output_tail = "ok" } });
    _ = try @"packed"(f, id, round);
}

/// The outcome's mail to this agent, or null.
fn mailIn(o: core.Outcome, to: []const u8) ?@FieldType(event.Event, "mail_sent") {
    for (o.events) |l| {
        if (l.ev == .mail_sent and std.mem.eql(u8, l.ev.mail_sent.to, to)) return l.ev.mail_sent;
    }
    return null;
}

/// The text of the agent's latest Codex entry.
fn lastEntry(f: *Fixture, agent: []const u8) ![]const u8 {
    const all = try f.st.codexOfAgent(try f.arena(), agent);
    return all[all.len - 1].text;
}

test "Horos's pass finishes the Familiar with one mail to its Archon" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const id = try underReview(&f);
    const o = try horosSays(&f, .pass, null);
    const rf = o.events[0].ev.review_finished;
    try testing.expectEqualStrings(id, rf.agent);
    try testing.expectEqual(@as(u32, 1), rf.round);
    try testing.expectEqual(model.Verdict.pass, rf.verdict);
    try testing.expectEqualStrings("horos", rf.by);
    try testing.expect(rf.notes == null);
    const text = "Done (passed Horos's review, round 1, same-model review): s1";
    var result: ?[]const u8 = null;
    for (o.events) |l| {
        if (l.ev == .codex_added and std.mem.eql(u8, l.ev.codex_added.archon, "sabaoth")) {
            try testing.expectEqual(model.CodexKind.result, l.ev.codex_added.kind);
            result = l.ev.codex_added.text;
        }
    }
    try testing.expectEqualStrings(text, result.?);
    // The review's only mail to Sabaoth, from the Familiar.
    try testing.expectEqual(@as(usize, 1), try mailsTo(&f, "sabaoth"));
    const m = mailIn(o, "sabaoth").?;
    try testing.expectEqualStrings(id, m.from);
    try testing.expectEqualStrings(text, m.text);
    try testing.expect(notifiesMailTo(o.effects, "sabaoth"));
    try testing.expectEqual(model.AgentState.done, f.st.get(id).?.state);
    try testing.expect(closesTabOf(o.effects, id));
    try testing.expectEqualStrings("sabaoth/rev round 1, same-model review: pass", try lastEntry(&f, "horos"));
    try testing.expect(f.st.get("horos").?.aeon.?.reviewing == null);
}

test "a custom harness author's pass isn't marked same-model" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    _ = try f.ok(.{ .agent = "sabaoth" }, .{ .spawn = .{ .slug = "rev", .agent = .custom, .harness = "codex", .cwd = "C:\\work\\app-rev", .review = true, .base = "b0b0" } });
    const id = "sabaoth/rev";
    try f.move(id, .working);
    _ = try f.ok(.{ .agent = id }, .{ .done = .{ .summary = "s1" } });
    _ = try @"packed"(&f, id, 1);
    try bindHoros(&f);
    // Sabaoth's mail during the review, still unread when it ends.
    _ = try f.ok(.{ .agent = "sabaoth" }, .{ .send = .{ .to = "rev", .text = "also check y" } });
    const o = try f.ok(as_horos, .{ .verdict = .{ .verdict = .pass, .notes = "tidy", .familiar = "rev" } });
    try testing.expectEqualStrings("tidy", o.events[0].ev.review_finished.notes.?);
    try testing.expectEqualStrings("Done (passed Horos's review, round 1): s1", try lastEntry(&f, id));
    try testing.expectEqualStrings("Done (passed Horos's review, round 1): s1\nHoros's notes: tidy\n(1 message you sent during the review wasn't read.)", mailIn(o, "sabaoth").?.text);
    try testing.expectEqual(model.AgentState.done, f.st.get(id).?.state);
    try testing.expectEqualStrings("sabaoth/rev round 1: pass · tidy", try lastEntry(&f, "horos"));
}

test "Horos's fix sends his notes to the Familiar" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const id = try underReview(&f);
    const o = try f.ok(as_horos, .{ .verdict = .{ .verdict = .fix, .notes = "rename x", .familiar = "sabaoth/rev" } });
    const tags = try eventTags(o);
    defer testing.allocator.free(tags);
    try testing.expectEqualSlices(std.meta.Tag(event.Event), &.{ .review_finished, .codex_added, .codex_added, .state_changed, .mail_sent }, tags);
    const rf = o.events[0].ev.review_finished;
    try testing.expectEqual(model.Verdict.fix, rf.verdict);
    try testing.expectEqualStrings("horos", rf.by);
    try testing.expectEqualStrings("rename x", rf.notes.?);
    const cx = o.events[1].ev.codex_added;
    try testing.expectEqualStrings(id, cx.agent);
    try testing.expectEqualStrings("sabaoth", cx.archon);
    try testing.expectEqual(model.CodexKind.result, cx.kind);
    try testing.expectEqualStrings("Fix needed, round 1 (Horos): rename x", cx.text);
    const own = o.events[2].ev.codex_added;
    try testing.expectEqualStrings("horos", own.agent);
    try testing.expectEqualStrings("horos", own.archon);
    try testing.expectEqual(model.CodexKind.result, own.kind);
    try testing.expectEqualStrings("sabaoth/rev round 1, same-model review: fix · rename x", own.text);
    try expectChange(o.events[3], id, .in_review, .working, .rework);
    const m = o.events[4].ev.mail_sent;
    try testing.expectEqualStrings("horos", m.from);
    try testing.expectEqualStrings("sabaoth/rev", m.to);
    try testing.expectEqualStrings("Fixes needed (round 1, Horos's review): rename x\nMake them and call pleroma_done again.", m.text);
    try testing.expect(notifiesMailTo(o.effects, id));
    try testing.expectEqual(model.AgentState.working, f.st.get(id).?.state);
    try testing.expectEqual(@as(u32, 1), f.st.get(id).?.gate.?.horos_fixes);
    try testing.expectEqual(@as(usize, 0), try mailsTo(&f, "sabaoth"));
    try testing.expect(f.st.get("horos").?.aeon.?.reviewing == null);
}

test "Horos's fix to a Familiar with a pending billing switch closes its tab" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    _ = try f.ok(.{ .agent = "sabaoth" }, .{ .spawn = .{ .slug = "rev", .agent = .claude, .cwd = "C:\\work\\app-rev", .review = true, .base = "b0b0", .billing = .api } });
    const id = "sabaoth/rev";
    try f.move(id, .working);
    _ = try f.ok(.{ .agent = id }, .{ .done = .{ .summary = "s1" } });
    _ = try switchBilling(&f, id, .budget, budget_detail, false);
    try testing.expect(f.st.get(id).?.switchPending());
    _ = try @"packed"(&f, id, 1);
    try bindHoros(&f);

    const o = try horosSays(&f, .fix, "rename x");
    const m = mailIn(o, id).?;
    try testing.expectEqualStrings("horos", m.from);
    try testing.expectEqualStrings("Fixes needed (round 1, Horos's review): rename x\nMake them and call pleroma_done again.", m.text);
    try testing.expect(closesTabOf(o.effects, id));
    try testing.expect(!notifiesMailTo(o.effects, id));
    try testing.expectEqual(model.AgentState.working, f.st.get(id).?.state);
}

test "Horos's third fix goes to the Archon" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const id = try underReview(&f);
    _ = try horosSays(&f, .fix, "n1");
    try resubmit(&f, id, 2, false);
    _ = try horosSays(&f, .fix, "n2");
    try resubmit(&f, id, 3, false);
    try testing.expectEqualStrings(id, f.st.get("horos").?.aeon.?.reviewing.?);
    const o = try horosSays(&f, .fix, "n3");
    const tags = try eventTags(o);
    defer testing.allocator.free(tags);
    try testing.expectEqualSlices(std.meta.Tag(event.Event), &.{ .review_escalated, .codex_added, .mail_sent, .codex_added }, tags);
    const re = o.events[0].ev.review_escalated;
    try testing.expectEqualStrings(id, re.agent);
    try testing.expectEqual(@as(u32, 3), re.round);
    try testing.expectEqual(model.EscalationReason.fix_limit, re.reason);
    const note = o.events[1].ev.codex_added;
    try testing.expectEqual(model.CodexKind.note, note.kind);
    try testing.expectEqualStrings("sabaoth", note.archon);
    try testing.expectEqualStrings("Horos asked for fixes again (round 3); waiting for Sabaoth's verdict.", note.text);
    const m = o.events[2].ev.mail_sent;
    try testing.expectEqualStrings(model.system_sender, m.from);
    try testing.expectEqualStrings("sabaoth", m.to);
    try testing.expectEqualStrings("rev still needs fixes after 2 of Horos's fix rounds (round 3). Horos's latest notes: n3\nDecide with pleroma_verdict (familiar \"rev\"): pass, fix with notes, or fail.", m.text);
    try testing.expect(notifiesMailTo(o.effects, "sabaoth"));
    try testing.expectEqualStrings("sabaoth/rev round 3, same-model review: fix, sent to Sabaoth · n3", o.events[3].ev.codex_added.text);
    try testing.expectEqualStrings("horos", o.events[3].ev.codex_added.archon);
    const a = f.st.get(id).?;
    try testing.expectEqual(model.AgentState.in_review, a.state);
    try testing.expectEqual(state_mod.ReviewPhase.deciding, a.reviewPhase().?);
    try testing.expectEqual(@as(u32, 2), a.gate.?.horos_fixes);
    try testing.expectEqual(@as(usize, 1), try mailsTo(&f, "sabaoth"));
    try testing.expect(f.st.get("horos").?.aeon.?.reviewing == null);
}

/// sabaoth/rev with verify and review, past Horos's fix limit at round 3: waiting for Sabaoth.
fn pastHorosLimit(f: *Fixture) ![]const u8 {
    _ = try f.summon("Sabaoth");
    _ = try reviewed(f, "rev", "C:\\work\\app-rev", "zig build test");
    const id = "sabaoth/rev";
    try f.move(id, .working);
    try resubmit(f, id, 1, true);
    try bindHoros(f);
    _ = try horosSays(f, .fix, "n1");
    try resubmit(f, id, 2, true);
    _ = try horosSays(f, .fix, "n2");
    try resubmit(f, id, 3, true);
    _ = try horosSays(f, .fix, "n3");
    try testing.expectEqual(model.EscalationReason.fix_limit, f.st.get(id).?.gate.?.escalated.?);
    return id;
}

test "after the Archon's fix, Horos's next fix goes to the Archon" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const id = try pastHorosLimit(&f);
    _ = try f.ok(.{ .agent = "sabaoth" }, .{ .verdict = .{ .verdict = .fix, .familiar = "rev", .notes = "n" } });
    try testing.expect(f.st.get(id).?.gate.?.granted);
    try resubmit(&f, id, 4, true);
    // With review on, the verify pass keeps the grant for Horos's verdict.
    try testing.expect(f.st.get(id).?.gate.?.granted);
    try testing.expectEqualStrings(id, f.st.get("horos").?.aeon.?.reviewing.?);
    const before = try mailsTo(&f, "sabaoth");
    const o = try horosSays(&f, .fix, "n5");
    const re = o.events[0].ev.review_escalated;
    try testing.expectEqual(@as(u32, 4), re.round);
    try testing.expectEqual(model.EscalationReason.fix_limit, re.reason);
    try testing.expectEqualStrings("Horos asked for fixes again (round 4); waiting for Sabaoth's verdict.", o.events[1].ev.codex_added.text);
    try testing.expectEqualStrings("rev still needs fixes after your fix (round 4). Horos's latest notes: n5\nDecide with pleroma_verdict (familiar \"rev\"): pass, fix with notes, or fail.", mailIn(o, "sabaoth").?.text);
    try testing.expectEqualStrings("sabaoth/rev round 4, same-model review: fix, sent to Sabaoth · n5", try lastEntry(&f, "horos"));
    const a = f.st.get(id).?;
    try testing.expectEqual(model.AgentState.in_review, a.state);
    try testing.expectEqual(state_mod.ReviewPhase.deciding, a.reviewPhase().?);
    try testing.expect(!a.gate.?.granted);
    try testing.expectEqual(@as(u32, 2), a.gate.?.horos_fixes);
    try testing.expectEqual(before + 1, try mailsTo(&f, "sabaoth"));

    // Horos's pass after the Archon's fix finishes the Familiar and clears the grant.
    var f2: Fixture = undefined;
    f2.init();
    defer f2.deinit();
    const id2 = try pastHorosLimit(&f2);
    _ = try f2.ok(.{ .agent = "sabaoth" }, .{ .verdict = .{ .verdict = .fix, .familiar = "rev", .notes = "n" } });
    try resubmit(&f2, id2, 4, true);
    _ = try horosSays(&f2, .pass, null);
    const b = f2.st.get(id2).?;
    try testing.expectEqual(model.AgentState.done, b.state);
    try testing.expect(!b.gate.?.granted);
    try testing.expectEqualStrings("Done (passed Horos's review, round 4, same-model review): s4", try lastEntry(&f2, id2));
}

/// The packer's report for a round's packet, with the folder's fingerprint.
fn packedAt(f: *Fixture, id: []const u8, round: u32, fingerprint: ?[]const u8) !core.Outcome {
    return f.ok(.system, .{ .packet_written = .{ .agent = id, .round = round, .aeon_home = horos_home, .fingerprint = fingerprint } });
}

/// underReview, with its packet taken at fingerprint "f1".
fn underReviewAt(f: *Fixture) ![]const u8 {
    _ = try f.summon("Sabaoth");
    const id = try submitReview(f, "rev", "C:\\work\\app-rev");
    _ = try packedAt(f, id, 1, "f1");
    try bindHoros(f);
    return id;
}

/// Horos's verdict on the review he holds, with the fingerprint preflight took for it.
fn horosAt(f: *Fixture, verdict: model.Verdict, notes: ?[]const u8, fingerprint: ?[]const u8) !core.Outcome {
    return f.ok(as_horos, .{ .verdict = .{ .verdict = verdict, .notes = notes, .fingerprint = fingerprint } });
}

/// underReviewAt, then Horos's fix "rename x" at "f1": the Familiar is reworking.
fn fixedAt(f: *Fixture) ![]const u8 {
    const id = try underReviewAt(f);
    _ = try horosAt(f, .fix, "rename x", "f1");
    try testing.expectEqual(model.AgentState.working, f.st.get(id).?.state);
    return id;
}

/// sabaoth/rev with verify and review: verify passed, packed at "f1", and Horos's fix
/// "rename x" at "f1". The Familiar is reworking.
fn fixedWithVerify(f: *Fixture) ![]const u8 {
    _ = try f.summon("Sabaoth");
    _ = try reviewed(f, "rev", "C:\\work\\app-rev", "zig build test");
    const id = "sabaoth/rev";
    try f.move(id, .working);
    _ = try f.ok(.{ .agent = id }, .{ .done = .{ .summary = "s1" } });
    _ = try f.ok(.system, .{ .verify_finished = .{ .agent = id, .round = 1, .exit_code = 0, .output_tail = "ok" } });
    _ = try packedAt(f, id, 1, "f1");
    try bindHoros(f);
    _ = try horosAt(f, .fix, "rename x", "f1");
    try testing.expectEqual(model.AgentState.working, f.st.get(id).?.state);
    return id;
}

test "the tree check sets a changed verdict aside" {
    const note_text = "The files changed during Horos's review (round 1), or couldn't be checked; his verdict was set aside. Waiting for Sabaoth's verdict.";
    const pass_mail = "Files in C:\\work\\app-rev changed during Horos's review of rev (round 1), or couldn't be checked, so his verdict was set aside: review it yourself. Horos said pass: no notes.\nDecide with pleroma_verdict (familiar \"rev\"): pass, fix with notes, or fail.";
    // A different fingerprint, or none (git couldn't take it), sets the pass aside.
    for ([_]?[]const u8{ "f2", null }) |fp| {
        var f: Fixture = undefined;
        f.init();
        defer f.deinit();
        const id = try underReviewAt(&f);
        const o = try horosAt(&f, .pass, null, fp);
        try expectTags(o, &.{ .review_escalated, .codex_added, .mail_sent, .codex_added });
        const re = o.events[0].ev.review_escalated;
        try testing.expectEqualStrings(id, re.agent);
        try testing.expectEqual(@as(u32, 1), re.round);
        try testing.expectEqual(model.EscalationReason.tree_changed, re.reason);
        const note = o.events[1].ev.codex_added;
        try testing.expectEqualStrings(id, note.agent);
        try testing.expectEqualStrings("sabaoth", note.archon);
        try testing.expectEqual(model.CodexKind.note, note.kind);
        try testing.expectEqualStrings(note_text, note.text);
        const m = o.events[2].ev.mail_sent;
        try testing.expectEqualStrings(model.system_sender, m.from);
        try testing.expectEqualStrings("sabaoth", m.to);
        try testing.expectEqualStrings(pass_mail, m.text);
        try testing.expect(notifiesMailTo(o.effects, "sabaoth"));
        const own = o.events[3].ev.codex_added;
        try testing.expectEqualStrings("horos", own.agent);
        try testing.expectEqualStrings("horos", own.archon);
        try testing.expectEqual(model.CodexKind.result, own.kind);
        try testing.expectEqualStrings("sabaoth/rev round 1, same-model review: pass set aside, the files changed", own.text);
        try testing.expect(!hasEvent(o, .review_finished));
        try testing.expect(!closesTabOf(o.effects, id));
        const a = f.st.get(id).?;
        try testing.expectEqual(model.AgentState.in_review, a.state);
        try testing.expectEqual(state_mod.ReviewPhase.deciding, a.reviewPhase().?);
        try testing.expectEqual(model.EscalationReason.tree_changed, a.gate.?.escalated.?);
        try testing.expect(f.st.get("horos").?.aeon.?.reviewing == null);
    }

    // A fix is set aside too, with his notes: it counts no fix and records none for a dispute.
    {
        var f: Fixture = undefined;
        f.init();
        defer f.deinit();
        const id = try underReviewAt(&f);
        const o = try horosAt(&f, .fix, "rename x", "f2");
        try expectTags(o, &.{ .review_escalated, .codex_added, .mail_sent, .codex_added });
        try testing.expectEqual(model.EscalationReason.tree_changed, o.events[0].ev.review_escalated.reason);
        try testing.expectEqualStrings(note_text, o.events[1].ev.codex_added.text);
        try testing.expectEqualStrings("Files in C:\\work\\app-rev changed during Horos's review of rev (round 1), or couldn't be checked, so his verdict was set aside: review it yourself. Horos said fix: rename x.\nDecide with pleroma_verdict (familiar \"rev\"): pass, fix with notes, or fail.", o.events[2].ev.mail_sent.text);
        try testing.expectEqualStrings("sabaoth/rev round 1, same-model review: fix set aside, the files changed · rename x", o.events[3].ev.codex_added.text);
        try testing.expect(mailIn(o, id) == null);
        const g = f.st.get(id).?.gate.?;
        try testing.expectEqual(model.AgentState.in_review, f.st.get(id).?.state);
        try testing.expectEqual(@as(u32, 0), g.horos_fixes);
        try testing.expect(g.fix_fingerprint == null);
    }

    // At the packet's fingerprint, the pass is A3a's.
    {
        var f: Fixture = undefined;
        f.init();
        defer f.deinit();
        const id = try underReviewAt(&f);
        const o = try horosAt(&f, .pass, null, "f1");
        const rf = o.events[0].ev.review_finished;
        try testing.expectEqual(model.Verdict.pass, rf.verdict);
        try testing.expectEqualStrings("horos", rf.by);
        try testing.expect(!hasEvent(o, .review_escalated));
        try testing.expectEqual(model.AgentState.done, f.st.get(id).?.state);
        try testing.expectEqualStrings("Done (passed Horos's review, round 1, same-model review): s1", try lastEntry(&f, id));
        try testing.expectEqualStrings("sabaoth/rev round 1, same-model review: pass", try lastEntry(&f, "horos"));
    }
}

test "a resubmit that changed nothing disputes Horos's notes" {
    const dispute_tags = [_]std.meta.Tag(event.Event){ .codex_added, .review_submitted, .state_changed, .review_escalated, .codex_added, .mail_sent };
    const dispute_mail = "rev disputes Horos's fix notes and changed nothing (round 2).\nHoros's notes: rename x\nIts reasons: x is right\nDecide with pleroma_verdict (familiar \"rev\"): pass, fix with notes, or fail.";
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const id = try fixedAt(&f);
    try testing.expectEqualStrings("f1", f.st.get(id).?.gate.?.fix_fingerprint.?);
    try testing.expectEqualStrings("rename x", f.st.get(id).?.gate.?.fix_notes.?);
    const o = try f.ok(.{ .agent = id }, .{ .done = .{ .summary = "x is right", .fingerprint = "f1" } });
    try expectTags(o, &dispute_tags);
    const sub = o.events[0].ev.codex_added;
    try testing.expectEqualStrings(id, sub.agent);
    try testing.expectEqual(model.CodexKind.note, sub.kind);
    try testing.expectEqualStrings("Submitted for review (round 2): x is right", sub.text);
    const rs = o.events[1].ev.review_submitted;
    try testing.expectEqual(@as(u32, 2), rs.round);
    try testing.expectEqualStrings("x is right", rs.summary);
    try expectChange(o.events[2], id, .working, .in_review, .submit);
    const re = o.events[3].ev.review_escalated;
    try testing.expectEqualStrings(id, re.agent);
    try testing.expectEqual(@as(u32, 2), re.round);
    try testing.expectEqual(model.EscalationReason.dispute, re.reason);
    const note = o.events[4].ev.codex_added;
    try testing.expectEqualStrings("sabaoth", note.archon);
    try testing.expectEqual(model.CodexKind.note, note.kind);
    try testing.expectEqualStrings("rev disputes Horos's fix notes and changed nothing (round 2); waiting for Sabaoth's verdict.", note.text);
    const m = o.events[5].ev.mail_sent;
    try testing.expectEqualStrings(model.system_sender, m.from);
    try testing.expectEqualStrings("sabaoth", m.to);
    try testing.expectEqualStrings(dispute_mail, m.text);
    try testing.expect(notifiesMailTo(o.effects, "sabaoth"));
    try testing.expectEqual(@as(usize, 0), countTag(o.effects, .write_packet));
    try testing.expectEqual(@as(usize, 0), countTag(o.effects, .run_verify));
    const a = f.st.get(id).?;
    try testing.expectEqual(model.AgentState.in_review, a.state);
    try testing.expectEqual(state_mod.ReviewPhase.deciding, a.reviewPhase().?);
    try testing.expectEqual(model.EscalationReason.dispute, a.gate.?.escalated.?);
    try testing.expectEqual(@as(u32, 2), a.gate.?.round);
    try expectQueue(&f, &.{});

    // After the Archon's fix, the same fingerprint is a normal round: the Archon has spoken.
    _ = try f.ok(.{ .agent = "sabaoth" }, .{ .verdict = .{ .verdict = .fix, .familiar = "rev", .notes = "do it his way" } });
    try testing.expect(f.st.get(id).?.gate.?.fix_fingerprint == null);
    try testing.expect(f.st.get(id).?.gate.?.fix_notes == null);
    const again = try f.ok(.{ .agent = id }, .{ .done = .{ .summary = "s3", .fingerprint = "f1" } });
    try expectTags(again, &.{ .codex_added, .review_submitted, .state_changed, .packet_requested });
    try testing.expectEqual(@as(usize, 1), countTag(again.effects, .write_packet));

    // With a verify, a dispute runs none.
    var f2: Fixture = undefined;
    f2.init();
    defer f2.deinit();
    const id2 = try fixedWithVerify(&f2);
    const v = try f2.ok(.{ .agent = id2 }, .{ .done = .{ .summary = "x is right", .fingerprint = "f1" } });
    try expectTags(v, &dispute_tags);
    try testing.expectEqualStrings(dispute_mail, v.events[5].ev.mail_sent.text);
    try testing.expectEqual(@as(usize, 0), countTag(v.effects, .run_verify));
    try testing.expectEqual(@as(usize, 0), countTag(v.effects, .write_packet));
    try testing.expect(!f2.st.get(id2).?.gate.?.verify_running);
}

test "a resubmit with changes is a normal round" {
    // A changed fingerprint, or none, goes to Horos again as in A3a.
    for ([_]?[]const u8{ "f3", null }) |fp| {
        var f: Fixture = undefined;
        f.init();
        defer f.deinit();
        const id = try fixedAt(&f);
        const o = try f.ok(.{ .agent = id }, .{ .done = .{ .summary = "s2", .fingerprint = fp } });
        try expectTags(o, &.{ .codex_added, .review_submitted, .state_changed, .packet_requested });
        try testing.expectEqual(@as(usize, 1), countTag(o.effects, .write_packet));
        const a = f.st.get(id).?;
        try testing.expectEqual(model.AgentState.in_review, a.state);
        try testing.expect(a.gate.?.escalated == null);
        try testing.expectEqual(state_mod.ReviewPhase.packing, a.reviewPhase().?);
    }
    // With a verify, it runs.
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const id = try fixedWithVerify(&f);
    const o = try f.ok(.{ .agent = id }, .{ .done = .{ .summary = "s2", .fingerprint = "f3" } });
    try expectTags(o, &.{ .codex_added, .review_submitted, .state_changed, .verify_started });
    try testing.expectEqual(@as(usize, 1), countTag(o.effects, .run_verify));
    try testing.expectEqual(state_mod.ReviewPhase.verifying, f.st.get(id).?.reviewPhase().?);
}

test "Horos's verdict is checked" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const id = try underReview(&f);
    const fail = try f.refusal(as_horos, .{ .verdict = .{ .verdict = .fail, .notes = "no", .familiar = "other" } }, .bad_input);
    try testing.expectEqualStrings("Horos gives pass or fix; the Archon decides fail.", fail.message);
    const blank = try f.refusal(as_horos, .{ .verdict = .{ .verdict = .fix, .notes = "  " } }, .bad_input);
    try testing.expectEqualStrings("A fix verdict needs notes: what to change.", blank.message);
    const none = try f.refusal(as_horos, .{ .verdict = .{ .verdict = .fix } }, .bad_input);
    try testing.expectEqualStrings("A fix verdict needs notes: what to change.", none.message);
    const other = try f.refusal(as_horos, .{ .verdict = .{ .verdict = .pass, .familiar = "other" } }, .bad_input);
    try testing.expectEqualStrings("You're reviewing rev, not other.", other.message);
    // The Familiar is checked before the notes.
    const order = try f.refusal(as_horos, .{ .verdict = .{ .verdict = .fix, .familiar = "other" } }, .bad_input);
    try testing.expectEqualStrings("You're reviewing rev, not other.", order.message);
    const bad = try f.refusal(as_horos, .{ .verdict = .{ .verdict = .pass, .notes = "\xff" } }, .bad_input);
    try testing.expectEqualStrings("notes isn't valid UTF-8.", bad.message);
    try testing.expectEqual(model.AgentState.in_review, f.st.get(id).?.state);
    try testing.expectEqualStrings(id, f.st.get("horos").?.aeon.?.reviewing.?);

    // Once his verdict is in, he holds no review.
    _ = try horosSays(&f, .pass, null);
    const after = try f.refusal(as_horos, .{ .verdict = .{ .verdict = .pass } }, .bad_state);
    try testing.expectEqualStrings("No review is waiting for your verdict. End your turn.", after.message);
    // The Archon's verdict still names its Familiar.
    const nobody = try f.refusal(.{ .agent = "sabaoth" }, .{ .verdict = .{ .verdict = .pass } }, .bad_input);
    try testing.expectEqualStrings("familiar is required: name the Familiar you're deciding on.", nobody.message);

    // A Horos who never had a review.
    var f2: Fixture = undefined;
    f2.init();
    defer f2.deinit();
    _ = try f2.summon("Sabaoth");
    _ = try horos(&f2);
    const idle = try f2.refusal(as_horos, .{ .verdict = .{ .verdict = .fix, .notes = "x" } }, .bad_state);
    try testing.expectEqualStrings("No review is waiting for your verdict. End your turn.", idle.message);
}

/// Sabaoth's a under Horos's review (his tab bound), and b queued behind it.
fn reviewAndQueue(f: *Fixture) ![2][]const u8 {
    _ = try f.summon("Sabaoth");
    const a = try submitReview(f, "a", "C:\\work\\q-a");
    const b = try submitReview(f, "b", "C:\\work\\q-b");
    _ = try @"packed"(f, a, 1);
    try bindHoros(f);
    _ = try @"packed"(f, b, 1);
    return .{ a, b };
}

test "an Archon deciding a queued or reviewed Familiar moves the queue on" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const ab = try reviewAndQueue(&f);
    try testing.expectEqual(state_mod.ReviewPhase.queued, f.st.get(ab[1]).?.reviewPhase().?);
    const o = try f.ok(.{ .agent = "sabaoth" }, .{ .verdict = .{ .verdict = .pass, .familiar = "b" } });
    try testing.expectEqual(model.AgentState.done, f.st.get(ab[1]).?.state);
    try testing.expectEqual(@as(usize, 0), (try f.st.reviewQueue(try f.arena())).len);
    try testing.expectEqual(@as(usize, 0), countTag(o.effects, .launch));
    try testing.expect(!hasEvent(o, .review_started));
    try testing.expectEqualStrings(ab[0], f.st.get("horos").?.aeon.?.reviewing.?);

    // Deciding the Familiar under review frees Horos for the next one in the same command.
    var f2: Fixture = undefined;
    f2.init();
    defer f2.deinit();
    const cd = try reviewAndQueue(&f2);
    const p = try f2.ok(.{ .agent = "sabaoth" }, .{ .verdict = .{ .verdict = .pass, .familiar = "a" } });
    try testing.expectEqual(model.AgentState.done, f2.st.get(cd[0]).?.state);
    try testing.expectEqual(@as(usize, 1), countTag(p.effects, .launch));
    const rs = p.events[p.events.len - 1].ev.review_started;
    try testing.expectEqualStrings(cd[1], rs.agent);
    try testing.expectEqualStrings(cd[1], f2.st.get("horos").?.aeon.?.reviewing.?);
    try testing.expectEqual(@as(usize, 0), (try f2.st.reviewQueue(try f2.arena())).len);
    // His late verdict on a names the wrong review now.
    const late = try f2.refusal(as_horos, .{ .verdict = .{ .verdict = .pass, .familiar = "a" } }, .bad_input);
    try testing.expectEqualStrings("You're reviewing b, not a.", late.message);
}

// ---- A3a Task 4: Horos lost or asleep mid-review, server_slept, a review given mid-launch ----

/// The Familiar Horos is reviewing, or "" when he holds none.
fn horosReviewing(f: *Fixture) []const u8 {
    return f.st.get("horos").?.aeon.?.reviewing orelse "";
}

/// Horos holds no review, and his late verdict is refused, not a panic.
fn expectNoReview(f: *Fixture) !void {
    try testing.expect(f.st.get("horos").?.aeon.?.reviewing == null);
    const late = try f.refusal(as_horos, .{ .verdict = .{ .verdict = .pass } }, .bad_state);
    try testing.expectEqualStrings("No review is waiting for your verdict. End your turn.", late.message);
}

/// The ids of the review queue, in order.
fn queueIds(f: *Fixture) ![]const []const u8 {
    const q = try f.st.reviewQueue(try f.arena());
    const out = try (try f.arena()).alloc([]const u8, q.len);
    for (q, 0..) |a, i| out[i] = a.id;
    return out;
}

fn expectQueue(f: *Fixture, want: []const []const u8) !void {
    const got = try queueIds(f);
    try testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try testing.expectEqualStrings(w, g);
}

fn expectTags(o: core.Outcome, want: []const std.meta.Tag(event.Event)) !void {
    const t = try eventTags(o);
    defer testing.allocator.free(t);
    try testing.expectEqualSlices(std.meta.Tag(event.Event), want, t);
}

/// Each close_tab comes before the outcome's one launch.
fn expectCloseThenLaunch(f: *Fixture, o: core.Outcome) !void {
    try testing.expectEqual(@as(usize, 1), countTag(o.effects, .launch));
    try testing.expectEqual(@as(usize, 1), countTag(o.effects, .close_tab));
    const tags = try tagsOf(try f.arena(), o.effects);
    const close_at = std.mem.findScalar(std.meta.Tag(core.Effect), tags, .close_tab).?;
    const launch_at = std.mem.findScalar(std.meta.Tag(core.Effect), tags, .launch).?;
    try testing.expect(close_at < launch_at);
    try testing.expectEqual(model.LaunchMode.fresh, o.effects[launch_at].launch.mode);
}

test "Horos lost mid-review is relaunched once, then the Archon decides" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const id = try underReview(&f);
    _ = try f.ok(.system, .{ .program_status = .{ .agent = "horos", .status = status(.working) } });

    const g = try f.ok(.system, .{ .gone = .{ .agent = "horos" } });
    try expectTags(g, &.{ .state_changed, .launched, .state_changed, .review_started });
    try expectChange(g.events[0], "horos", .working, .lost, .exited);
    try testing.expectEqual(model.LaunchMode.fresh, g.events[1].ev.launched.mode);
    try expectChange(g.events[2], "horos", .lost, .starting, .review);
    const rs = g.events[3].ev.review_started;
    try testing.expectEqualStrings(id, rs.agent);
    try testing.expectEqual(@as(u32, 1), rs.round);
    try testing.expectEqual(@as(?u32, 1), rs.lost);
    try expectCloseThenLaunch(&f, g);
    try expectCloseTab(g.effects, "s1", "w1");
    // The relaunch keeps the review: he still holds it, lost once.
    try testing.expectEqualStrings(id, horosReviewing(&f));
    try testing.expectEqual(@as(u32, 1), f.st.get("horos").?.aeon.?.lost);
    try testing.expectEqual(@as(usize, 0), try mailsTo(&f, "sabaoth"));

    _ = try f.ok(.system, .{ .bind_rex = .{ .agent = "horos", .session_id = "s1", .window_id = "w2", .block_id = "b2" } });
    _ = try f.ok(.system, .{ .program_status = .{ .agent = "horos", .status = status(.working) } });
    const e = try f.ok(.system, .{ .gone = .{ .agent = "horos" } });
    try expectTags(e, &.{ .state_changed, .review_escalated, .codex_added, .mail_sent });
    try expectChange(e.events[0], "horos", .working, .lost, .exited);
    const re = e.events[1].ev.review_escalated;
    try testing.expectEqualStrings(id, re.agent);
    try testing.expectEqual(@as(u32, 1), re.round);
    try testing.expectEqual(model.EscalationReason.horos_lost, re.reason);
    const note = e.events[2].ev.codex_added;
    try testing.expectEqual(model.CodexKind.note, note.kind);
    try testing.expectEqualStrings(id, note.agent);
    try testing.expectEqualStrings("sabaoth", note.archon);
    try testing.expectEqualStrings("Horos stopped twice while reviewing it (round 1); waiting for Sabaoth's verdict.", note.text);
    const m = e.events[3].ev.mail_sent;
    try testing.expectEqualStrings(model.system_sender, m.from);
    try testing.expectEqualStrings("sabaoth", m.to);
    try testing.expectEqualStrings("Horos stopped twice while reviewing rev (round 1). Review it yourself: decide with pleroma_verdict (familiar \"rev\"): pass, fix with notes, or fail.", m.text);
    try testing.expect(notifiesMailTo(e.effects, "sabaoth"));
    try testing.expectEqual(@as(usize, 0), countTag(e.effects, .launch));
    try testing.expectEqual(model.AgentState.lost, f.st.get("horos").?.state);
    try testing.expectEqual(@as(u32, 0), f.st.get("horos").?.aeon.?.lost);
    try testing.expectEqual(state_mod.ReviewPhase.deciding, f.st.get(id).?.reviewPhase().?);
    try testing.expectEqual(@as(usize, 1), try mailsTo(&f, "sabaoth"));
    try expectNoReview(&f);
}

test "Horos lost with no tab sends the review back, and up wakes him for it" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    const id = try submitReview(&f, "rev", "C:\\work\\app-rev");
    // The packet creates Horos; his launch never gets a tab.
    _ = try @"packed"(&f, id, 1);
    const g = try f.ok(.system, .{ .gone = .{ .agent = "horos" } });
    try expectTags(g, &.{ .state_changed, .review_queued });
    try expectChange(g.events[0], "horos", .starting, .lost, .exited);
    try testing.expectEqualStrings(id, g.events[1].ev.review_queued.agent);
    try testing.expectEqual(@as(u32, 1), g.events[1].ev.review_queued.round);
    try testing.expectEqual(@as(usize, 0), countTag(g.effects, .launch));
    try testing.expectEqual(model.AgentState.lost, f.st.get("horos").?.state);
    try expectQueue(&f, &.{id});
    try testing.expectEqual(@as(usize, 0), try mailsTo(&f, "sabaoth"));
    try expectNoReview(&f);

    const up = try f.ok(.user, .wake_aeons);
    try expectTags(up, &.{ .launched, .state_changed, .review_started });
    try testing.expectEqual(model.LaunchMode.fresh, up.events[0].ev.launched.mode);
    try expectChange(up.events[1], "horos", .lost, .starting, .wake);
    try testing.expectEqualStrings(id, up.events[2].ev.review_started.agent);
    try testing.expect(up.events[2].ev.review_started.lost == null);
    try testing.expectEqual(@as(usize, 1), countTag(up.effects, .launch));
    try testing.expectEqualStrings(id, horosReviewing(&f));
    try expectQueue(&f, &.{});

    // Bound, but found gone by a reconcile pass: the same, with no relaunch.
    var f2: Fixture = undefined;
    f2.init();
    defer f2.deinit();
    const id2 = try underReview(&f2);
    const r = try f2.ok(.system, .{ .gone = .{ .agent = "horos", .resync = true } });
    try expectTags(r, &.{ .state_changed, .review_queued });
    try expectChange(r.events[0], "horos", .starting, .lost, .exited);
    try testing.expectEqualStrings(id2, r.events[1].ev.review_queued.agent);
    try testing.expectEqual(@as(usize, 0), countTag(r.effects, .launch));
    try testing.expectEqual(@as(usize, 0), countTag(r.effects, .close_tab));
    try testing.expectEqual(model.AgentState.lost, f2.st.get("horos").?.state);
    try expectQueue(&f2, &.{id2});
    try expectNoReview(&f2);

    const up2 = try f2.ok(.user, .wake_aeons);
    try expectTags(up2, &.{ .launched, .state_changed, .review_started });
    try expectChange(up2.events[1], "horos", .lost, .starting, .wake);
    try testing.expectEqualStrings(id2, up2.events[2].ev.review_started.agent);
    // His dead tab closes by the ids it had.
    try expectCloseThenLaunch(&f2, up2);
    try expectCloseTab(up2.effects, "s1", "w1");
    try testing.expectEqualStrings(id2, horosReviewing(&f2));

    // A lost Horos with nothing queued stays lost at up.
    var f3: Fixture = undefined;
    f3.init();
    defer f3.deinit();
    _ = try horos(&f3);
    _ = try f3.ok(.system, .{ .gone = .{ .agent = "horos" } });
    try testing.expectEqual(@as(usize, 0), (try f3.ok(.user, .wake_aeons)).events.len);
    try testing.expectEqual(model.AgentState.lost, f3.st.get("horos").?.state);
}

test "sleeping Horos mid-review puts the review back at the head" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const ab = try reviewAndQueue(&f);
    const s = try f.ok(.user, .{ .sleep_aeon = .{ .aeon = "horos" } });
    try expectTags(s, &.{ .review_queued, .state_changed });
    try testing.expectEqualStrings(ab[0], s.events[0].ev.review_queued.agent);
    try testing.expectEqual(@as(u32, 1), s.events[0].ev.review_queued.round);
    try expectChange(s.events[1], "horos", .starting, .sleeping, .sleep);
    try expectCloseTab(s.effects, "s1", "w1");
    try testing.expectEqual(@as(usize, 0), countTag(s.effects, .launch));
    try expectQueue(&f, &.{ ab[0], ab[1] });
    try expectNoReview(&f);

    const w = try f.ok(.user, .{ .wake_aeon = .{ .aeon = "horos" } });
    try expectTags(w, &.{ .launched, .state_changed, .review_started });
    try testing.expectEqualStrings(ab[0], w.events[2].ev.review_started.agent);
    try testing.expectEqualStrings(ab[0], horosReviewing(&f));
    try expectQueue(&f, &.{ab[1]});

    // serve stopping does the same, and up gives him a again.
    var f2: Fixture = undefined;
    f2.init();
    defer f2.deinit();
    const cd = try reviewAndQueue(&f2);
    const down = try f2.ok(.system, .stop_aeons);
    try expectTags(down, &.{ .review_queued, .state_changed });
    try testing.expectEqualStrings(cd[0], down.events[0].ev.review_queued.agent);
    try expectChange(down.events[1], "horos", .starting, .sleeping, .server_stop);
    try expectQueue(&f2, &.{ cd[0], cd[1] });
    try testing.expect(f2.st.get("horos").?.aeon.?.server_slept);
    try expectNoReview(&f2);

    const up = try f2.ok(.user, .wake_aeons);
    try expectTags(up, &.{ .launched, .state_changed, .review_started });
    try testing.expectEqualStrings(cd[0], up.events[2].ev.review_started.agent);
    try testing.expectEqualStrings(cd[0], horosReviewing(&f2));
    try expectQueue(&f2, &.{cd[1]});
}

test "a Familiar paused or lost under review lets the next one start" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const ab = try reviewAndQueue(&f);
    const p = try f.ok(.{ .agent = "sabaoth" }, .{ .pause = .{ .familiar = "a" } });
    try testing.expect(p.events.len >= 2);
    try testing.expect(p.events[0].ev == .review_cancelled);
    try testing.expectEqualStrings(ab[0], p.events[0].ev.review_cancelled.agent);
    try testing.expectEqual(@as(usize, 1), countTag(p.effects, .launch));
    try testing.expectEqualStrings("horos", findEffect(p.effects, .launch).?.launch.agent);
    try testing.expect(p.events[p.events.len - 1].ev == .review_started);
    try testing.expectEqualStrings(ab[1], p.events[p.events.len - 1].ev.review_started.agent);
    try testing.expectEqual(model.AgentState.paused, f.st.get(ab[0]).?.state);
    try testing.expectEqualStrings(ab[1], horosReviewing(&f));
    try expectQueue(&f, &.{});
    const late = try f.refusal(as_horos, .{ .verdict = .{ .verdict = .pass, .familiar = "a" } }, .bad_input);
    try testing.expectEqualStrings("You're reviewing b, not a.", late.message);

    // a's process ends: the same.
    var f2: Fixture = undefined;
    f2.init();
    defer f2.deinit();
    const cd = try reviewAndQueue(&f2);
    const g = try f2.ok(.system, .{ .gone = .{ .agent = cd[0] } });
    try testing.expect(g.events.len >= 2);
    try testing.expect(g.events[0].ev == .review_cancelled);
    try testing.expectEqual(model.CancelReason.lost, g.events[0].ev.review_cancelled.why);
    try testing.expectEqual(@as(usize, 1), countTag(g.effects, .launch));
    try testing.expectEqualStrings("horos", findEffect(g.effects, .launch).?.launch.agent);
    try testing.expect(g.events[g.events.len - 1].ev == .review_started);
    try testing.expectEqualStrings(cd[1], g.events[g.events.len - 1].ev.review_started.agent);
    try testing.expectEqual(model.AgentState.lost, f2.st.get(cd[0]).?.state);
    try testing.expectEqualStrings(cd[1], horosReviewing(&f2));
    const late2 = try f2.refusal(as_horos, .{ .verdict = .{ .verdict = .pass, .familiar = "a" } }, .bad_input);
    try testing.expectEqualStrings("You're reviewing b, not a.", late2.message);

    // The emergency stop pauses both before Horos sleeps: nothing starts.
    var f3: Fixture = undefined;
    f3.init();
    defer f3.deinit();
    const ef = try reviewAndQueue(&f3);
    const stop = try f3.ok(.user, .{ .sleep = .{} });
    try testing.expectEqual(@as(usize, 0), countTag(stop.effects, .launch));
    try testing.expect(!hasEvent(stop, .review_started));
    try testing.expectEqual(model.AgentState.sleeping, f3.st.get("horos").?.state);
    try testing.expectEqual(model.AgentState.paused, f3.st.get(ef[0]).?.state);
    try testing.expectEqual(model.AgentState.paused, f3.st.get(ef[1]).?.state);
    try expectQueue(&f3, &.{});
    try expectNoReview(&f3);
}

/// The script's log, encoded and replayed into a new State, gives the same snapshot, and
/// the replayed Horos has server_slept cleared.
fn expectReplays(s: *Script) !void {
    var log: std.ArrayList(u8) = .empty;
    const a = try s.f.arena();
    for (s.lines.items) |l| {
        try log.appendSlice(a, try event.encode(a, l));
        try log.append(a, '\n');
    }
    var copy = State.init(testing.allocator);
    defer copy.deinit();
    var diag: state_mod.ReplayDiag = .{};
    try copy.replay(log.items, &diag);
    try testing.expectEqual(s.lines.items.len, diag.lines);
    var aw: std.Io.Writer.Allocating = .init(a);
    try copy.writeSnapshot(&aw.writer);
    try testing.expectEqualStrings(try s.f.snap(), aw.written());
    try testing.expect(!copy.get("horos").?.aeon.?.server_slept);
}

test "the user's sleep clears server_slept" {
    inline for (.{ core.Command{ .sleep_aeon = .{ .aeon = "horos" } }, core.Command{ .sleep = .{} } }) |user_sleep| {
        var f: Fixture = undefined;
        f.init();
        defer f.deinit();
        var s: Script = .{ .f = &f, .a = try f.arena() };
        try s.go(.user, .{ .wake_aeon = .{ .aeon = "horos", .cwd = horos_home } });
        try s.go(.system, .{ .program_status = .{ .agent = "horos", .status = status(.working) } });
        try s.go(.system, .stop_aeons);
        try testing.expect(f.st.get("horos").?.aeon.?.server_slept);

        const before = s.lines.items.len;
        try s.go(.user, user_sleep);
        const new = s.lines.items[before..];
        try testing.expectEqual(@as(usize, 1), new.len);
        try expectChange(new[0], "horos", .sleeping, .sleeping, .sleep);
        try testing.expect(!f.st.get("horos").?.aeon.?.server_slept);

        const at = s.lines.items.len;
        try s.go(.user, .wake_aeons);
        try testing.expectEqual(at, s.lines.items.len);
        try testing.expectEqual(model.AgentState.sleeping, f.st.get("horos").?.state);
        try expectReplays(&s);
    }
}

test "a review given while Horos's launch is in flight rides on his bind" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    const id = try submitReview(&f, "rev", "C:\\work\\app-rev");
    _ = try horos(&f);
    f.now += 1;
    const p = try @"packed"(&f, id, 1);
    try expectTags(p, &.{ .review_queued, .review_started });
    try testing.expectEqual(@as(usize, 0), countTag(p.effects, .launch));
    try testing.expectEqual(@as(usize, 0), countTag(p.effects, .close_tab));

    f.now += 1;
    const b = try f.ok(.system, .{ .bind_rex = .{ .agent = "horos", .session_id = "s1", .window_id = "w1", .block_id = "b1" } });
    try expectTags(b, &.{ .rex_bound, .launched, .review_started });
    try testing.expectEqualStrings("w1", b.events[0].ev.rex_bound.window_id);
    try testing.expectEqual(model.LaunchMode.fresh, b.events[1].ev.launched.mode);
    // The same review starts again with the new launch.
    try testing.expectEqualStrings(id, b.events[2].ev.review_started.agent);
    try testing.expectEqual(@as(u32, 1), b.events[2].ev.review_started.round);
    try testing.expect(b.events[2].ev.review_started.lost == null);
    try testing.expect(b.events[2].ev.review_started.author_dir == null);
    try testing.expectEqual(@as(usize, 1), countTag(b.effects, .launch));
    try expectCloseThenLaunch(&f, b);
    try expectCloseTab(b.effects, "s1", "w1");
    try testing.expectEqual(model.AgentState.starting, f.st.get("horos").?.state);
    try testing.expectEqualStrings(id, horosReviewing(&f));

    // The relaunch's own tab only binds.
    f.now += 1;
    const b2 = try f.ok(.system, .{ .bind_rex = .{ .agent = "horos", .session_id = "s1", .window_id = "w2", .block_id = "b2" } });
    try expectTags(b2, &.{.rex_bound});
    try testing.expectEqual(@as(usize, 0), countTag(b2.effects, .launch));
    try testing.expectEqual(@as(usize, 0), countTag(b2.effects, .close_tab));

    // A Horos the packet itself created took the review in that launch: his bind only binds.
    var f2: Fixture = undefined;
    f2.init();
    defer f2.deinit();
    _ = try f2.summon("Sabaoth");
    const id2 = try submitReview(&f2, "rev", "C:\\work\\app-rev");
    _ = try @"packed"(&f2, id2, 1);
    f2.now += 1;
    const b3 = try f2.ok(.system, .{ .bind_rex = .{ .agent = "horos", .session_id = "s1", .window_id = "w1", .block_id = "b1" } });
    try expectTags(b3, &.{.rex_bound});
    try testing.expectEqual(@as(usize, 0), countTag(b3.effects, .launch));
    try testing.expectEqual(@as(usize, 0), countTag(b3.effects, .close_tab));
}

// ---- A3a: a Horos leaving lost with no review takes the queue's head ----

/// Sabaoth's rev under Horos's review with his tab bound (s1/w1), then a reconcile pass
/// finds him gone: the review goes back to the queue, and nothing launches (Task 4's rule).
fn requeuedBound(f: *Fixture) ![]const u8 {
    const id = try underReview(f);
    const r = try f.ok(.system, .{ .gone = .{ .agent = "horos", .resync = true } });
    try expectTags(r, &.{ .state_changed, .review_queued });
    try expectChange(r.events[0], "horos", .starting, .lost, .exited);
    try testing.expectEqualStrings(id, r.events[1].ev.review_queued.agent);
    try testing.expectEqual(@as(u32, 1), r.events[1].ev.review_queued.round);
    try testing.expectEqual(@as(usize, 0), countTag(r.effects, .launch));
    try testing.expectEqual(@as(usize, 0), countTag(r.effects, .close_tab));
    try testing.expectEqual(model.AgentState.lost, f.st.get("horos").?.state);
    try testing.expectEqualStrings("w1", f.st.get("horos").?.rex_window.?);
    try expectQueue(f, &.{id});
    try expectNoReview(f);
    return id;
}

/// Horos created by rev's packet, his launch never bound, then lost: the review goes back.
fn requeuedUnbound(f: *Fixture) ![]const u8 {
    _ = try f.summon("Sabaoth");
    const id = try submitReview(f, "rev", "C:\\work\\app-rev");
    _ = try @"packed"(f, id, 1);
    const g = try f.ok(.system, .{ .gone = .{ .agent = "horos" } });
    try expectTags(g, &.{ .state_changed, .review_queued });
    try testing.expectEqual(@as(usize, 0), countTag(g.effects, .launch));
    try testing.expectEqual(model.AgentState.lost, f.st.get("horos").?.state);
    try testing.expect(f.st.get("horos").?.rex_window == null);
    try expectQueue(f, &.{id});
    try expectNoReview(f);
    return id;
}

/// From o.events[at]: Horos left lost by cause, was relaunched fresh once, and took the
/// head's review (round 1, not a relaunch after a loss). The queue is empty after.
fn expectTookHead(f: *Fixture, o: core.Outcome, at: usize, id: []const u8, cause: machine.Cause) !void {
    try testing.expectEqual(at + 4, o.events.len);
    try expectChange(o.events[at], "horos", .lost, .working, cause);
    try testing.expectEqual(model.LaunchMode.fresh, o.events[at + 1].ev.launched.mode);
    try testing.expectEqualStrings("horos", o.events[at + 1].ev.launched.agent);
    try expectChange(o.events[at + 2], "horos", .working, .starting, .review);
    const rs = o.events[at + 3].ev.review_started;
    try testing.expectEqualStrings(id, rs.agent);
    try testing.expectEqual(@as(u32, 1), rs.round);
    try testing.expect(rs.lost == null);
    try testing.expectEqual(@as(usize, 1), countTag(o.effects, .launch));
    const l = findEffect(o.effects, .launch).?.launch;
    try testing.expectEqualStrings("horos", l.agent);
    try testing.expectEqual(model.LaunchMode.fresh, l.mode);
    try testing.expectEqual(model.AgentState.starting, f.st.get("horos").?.state);
    try testing.expectEqualStrings(id, horosReviewing(f));
    try expectQueue(f, &.{});
}

test "a lost bound Horos whose pane says working takes the queue's head in that command" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const id = try requeuedBound(&f);
    const o = try f.ok(.system, .{ .program_status = .{ .agent = "horos", .status = status(.working) } });
    try expectTags(o, &.{ .state_changed, .launched, .state_changed, .review_started });
    try expectTookHead(&f, o, 0, id, .program_working);
    // His dead tab closes by the ids it had, before the one launch.
    try expectCloseThenLaunch(&f, o);
    try expectCloseTab(o.effects, "s1", "w1");
}

test "a lost unbound Horos whose pane says working is relaunched for the queue's head" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const id = try requeuedUnbound(&f);
    const o = try f.ok(.system, .{ .program_status = .{ .agent = "horos", .status = status(.working) } });
    try expectTags(o, &.{ .state_changed, .launched, .state_changed, .review_started });
    try expectTookHead(&f, o, 0, id, .program_working);
    // Working, not starting: the unbound exemption doesn't hold him. No tab, so nothing closes.
    try testing.expectEqual(@as(usize, 0), countTag(o.effects, .close_tab));
}

test "a lost Horos revived by his own command that emits nothing takes the queue's head" {
    // mark_read through what he has already read emits nothing of its own: the revive
    // lands at the end of run, and must still come before the queue moves.
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const id = try requeuedBound(&f);
    const o = try f.ok(as_horos, .{ .mark_read = .{ .through = f.st.get("horos").?.read_through } });
    try expectTags(o, &.{ .state_changed, .launched, .state_changed, .review_started });
    try expectTookHead(&f, o, 0, id, .alive);
    try expectCloseThenLaunch(&f, o);
    try expectCloseTab(o.effects, "s1", "w1");

    var f2: Fixture = undefined;
    f2.init();
    defer f2.deinit();
    const id2 = try requeuedUnbound(&f2);
    const o2 = try f2.ok(as_horos, .{ .mark_read = .{ .through = f2.st.get("horos").?.read_through } });
    try expectTags(o2, &.{ .state_changed, .launched, .state_changed, .review_started });
    try expectTookHead(&f2, o2, 0, id2, .alive);
    try testing.expectEqual(@as(usize, 0), countTag(o2.effects, .close_tab));
}

test "a lost Horos revived mid-command takes the queue's head after the command's own events" {
    // codex_add emits: the revive comes first, then his note, then the relaunch for the head.
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const id = try requeuedBound(&f);
    const o = try f.ok(as_horos, .{ .codex_add = .{ .kind = .note, .text = "back" } });
    try expectTags(o, &.{ .state_changed, .codex_added, .launched, .state_changed, .review_started });
    try expectChange(o.events[0], "horos", .lost, .working, .alive);
    const note = o.events[1].ev.codex_added;
    try testing.expectEqualStrings("horos", note.agent);
    try testing.expectEqualStrings("back", note.text);
    // The revive above took him to working: the relaunch takes him on to starting.
    try testing.expectEqual(model.LaunchMode.fresh, o.events[2].ev.launched.mode);
    try expectChange(o.events[3], "horos", .working, .starting, .review);
    const rs = o.events[4].ev.review_started;
    try testing.expectEqualStrings(id, rs.agent);
    try testing.expectEqual(@as(u32, 1), rs.round);
    try testing.expect(rs.lost == null);
    try expectCloseThenLaunch(&f, o);
    try expectCloseTab(o.effects, "s1", "w1");
    try testing.expectEqualStrings(id, horosReviewing(&f));
    try expectQueue(&f, &.{});
}

test "a lost Horos leaving lost with an empty queue changes nothing else" {
    // His pane says working.
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try horos(&f);
    _ = try f.ok(.system, .{ .gone = .{ .agent = "horos" } });
    try testing.expectEqual(model.AgentState.lost, f.st.get("horos").?.state);
    const o = try f.ok(.system, .{ .program_status = .{ .agent = "horos", .status = status(.working) } });
    try expectTags(o, &.{.state_changed});
    try expectChange(o.events[0], "horos", .lost, .working, .program_working);
    try testing.expectEqual(@as(usize, 0), countTag(o.effects, .launch));
    try testing.expectEqual(@as(usize, 0), countTag(o.effects, .close_tab));
    try expectNoReview(&f);

    // His own command that emits nothing.
    var f2: Fixture = undefined;
    f2.init();
    defer f2.deinit();
    _ = try horos(&f2);
    try bindHoros(&f2);
    _ = try f2.ok(.system, .{ .gone = .{ .agent = "horos" } });
    try testing.expectEqual(model.AgentState.lost, f2.st.get("horos").?.state);
    const o2 = try f2.ok(as_horos, .{ .mark_read = .{ .through = f2.st.get("horos").?.read_through } });
    try expectTags(o2, &.{.state_changed});
    try expectChange(o2.events[0], "horos", .lost, .working, .alive);
    try testing.expectEqual(@as(usize, 0), countTag(o2.effects, .launch));
    try testing.expectEqual(@as(usize, 0), countTag(o2.effects, .close_tab));
    try expectNoReview(&f2);
}

test "a lost Horos taking the queue's head replays to the same snapshot" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    var s: Script = .{ .f = &f, .a = try f.arena() };
    try s.go(.user, .{ .summon = .{ .name = "Sabaoth", .goal = "ship the login redesign", .cwd = "C:\\work\\app" } });
    try s.go(.{ .agent = "sabaoth" }, .{ .spawn = .{ .slug = "rev", .agent = .claude, .cwd = "C:\\work\\app-rev", .review = true, .base = "b0b0" } });
    const id = try model.familiarId(try f.arena(), "sabaoth", "rev");
    try s.go(.system, .{ .program_status = .{ .agent = id, .status = status(.working) } });
    try s.go(.{ .agent = id }, .{ .done = .{ .summary = "s1" } });
    try s.go(.system, .{ .packet_written = .{ .agent = id, .round = 1, .aeon_home = horos_home } });
    try s.go(.system, .{ .gone = .{ .agent = "horos" } });
    try expectQueue(&f, &.{id});
    const before = s.lines.items.len;
    try s.go(as_horos, .{ .mark_read = .{ .through = f.st.get("horos").?.read_through } });
    const new = s.lines.items[before..];
    try testing.expectEqual(@as(usize, 4), new.len);
    try expectChange(new[0], "horos", .lost, .working, .alive);
    try testing.expect(new[1].ev == .launched);
    try expectChange(new[2], "horos", .working, .starting, .review);
    try testing.expectEqualStrings(id, new[3].ev.review_started.agent);
    try testing.expectEqualStrings(id, horosReviewing(&f));
    try expectReplays(&s);
}

test "a lost requeued Horos woken by wake_aeon still launches once for the queue's head" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const id = try requeuedUnbound(&f);
    const w = try f.ok(.user, .{ .wake_aeon = .{ .aeon = "horos" } });
    try expectTags(w, &.{ .launched, .state_changed, .review_started });
    try expectChange(w.events[1], "horos", .lost, .starting, .wake);
    try testing.expectEqualStrings(id, w.events[2].ev.review_started.agent);
    try testing.expectEqual(@as(usize, 1), countTag(w.effects, .launch));
    try testing.expectEqual(@as(usize, 0), countTag(w.effects, .close_tab));
    try testing.expectEqualStrings(id, horosReviewing(&f));
    try expectQueue(&f, &.{});

    var f2: Fixture = undefined;
    f2.init();
    defer f2.deinit();
    const id2 = try requeuedBound(&f2);
    const w2 = try f2.ok(.user, .{ .wake_aeon = .{ .aeon = "horos" } });
    try expectTags(w2, &.{ .launched, .state_changed, .review_started });
    try expectChange(w2.events[1], "horos", .lost, .starting, .wake);
    try testing.expectEqualStrings(id2, w2.events[2].ev.review_started.agent);
    try expectCloseThenLaunch(&f2, w2);
    try expectCloseTab(w2.effects, "s1", "w1");
    try testing.expectEqualStrings(id2, horosReviewing(&f2));
    try expectQueue(&f2, &.{});
}

// ---- A3a: a reconcile pass's gone never launches Horos (ruling 19) ----

/// Sabaoth's a under Horos's review, b queued behind it. bound: his tab is bound (s1/w1)
/// and his pane says working; else his first launch never got a tab.
fn reviewingWithQueue(f: *Fixture, bound: bool) ![2][]const u8 {
    _ = try f.summon("Sabaoth");
    const a = try submitReview(f, "a", "C:\\work\\q-a");
    const b = try submitReview(f, "b", "C:\\work\\q-b");
    _ = try @"packed"(f, a, 1);
    if (bound) {
        try bindHoros(f);
        const working = status(.working);
        _ = try f.ok(.system, .{ .program_status = .{ .agent = "horos", .status = working } });
    }
    _ = try @"packed"(f, b, 1);
    try testing.expectEqualStrings(a, horosReviewing(f));
    try expectQueue(f, &.{b});
    return .{ a, b };
}

// A watched close (resync false) still gives b to Horos in the same command: see "a Familiar
// paused or lost under review lets the next one start".
test "a reconcile pass finding the reviewed Familiar gone launches nothing" {
    for ([_]bool{ false, true }) |bound| {
        var f: Fixture = undefined;
        f.init();
        defer f.deinit();
        const ab = try reviewingWithQueue(&f, bound);
        const was = f.st.get("horos").?.state;
        const g = try f.ok(.system, .{ .gone = .{ .agent = ab[0], .resync = true } });
        // a's review is cancelled and a is lost, as for any gone.
        try testing.expect(g.events[0].ev == .review_cancelled);
        try testing.expectEqualStrings(ab[0], g.events[0].ev.review_cancelled.agent);
        try testing.expectEqual(model.CancelReason.lost, g.events[0].ev.review_cancelled.why);
        try testing.expectEqual(model.AgentState.lost, f.st.get(ab[0]).?.state);
        // Horos takes nothing: b waits at the head, and nothing launches or closes.
        try testing.expect(!hasEvent(g, .review_started));
        try testing.expect(!hasEvent(g, .launched));
        try testing.expectEqual(@as(usize, 0), countTag(g.effects, .launch));
        try testing.expectEqual(@as(usize, 0), countTag(g.effects, .close_tab));
        try testing.expectEqual(was, f.st.get("horos").?.state);
        try expectQueue(&f, &.{ab[1]});
        try expectNoReview(&f);
    }
}

test "at boot, the reviewed Familiar's gone, then Horos's, leave the queue to up's wake" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    var s: Script = .{ .f = &f, .a = try f.arena() };
    const goal = "ship the login redesign";
    try s.go(.user, .{ .summon = .{ .name = "Sabaoth", .goal = goal, .cwd = "C:\\work\\app" } });
    var ids: [2][]const u8 = undefined;
    const slugs = [_][]const u8{ "a", "b" };
    const cwds = [_][]const u8{ "C:\\work\\q-a", "C:\\work\\q-b" };
    for (slugs, cwds, &ids) |slug, cwd, *id| {
        const spawn: core.Command = .{ .spawn = .{
            .slug = slug,
            .agent = .claude,
            .cwd = cwd,
            .review = true,
            .base = "b0b0",
        } };
        try s.go(.{ .agent = "sabaoth" }, spawn);
        id.* = try model.familiarId(try f.arena(), "sabaoth", slug);
        try s.go(.system, .{ .program_status = .{ .agent = id.*, .status = status(.working) } });
        try s.go(.{ .agent = id.* }, .{ .done = .{ .summary = "s1" } });
    }
    const home = horos_home;
    try s.go(.system, .{ .packet_written = .{ .agent = ids[0], .round = 1, .aeon_home = home } });
    const bind: core.Command = .{ .bind_rex = .{
        .agent = "horos",
        .session_id = "s1",
        .window_id = "w1",
        .block_id = "b1",
    } };
    try s.go(.system, bind);
    try s.go(.system, .{ .program_status = .{ .agent = "horos", .status = status(.working) } });
    try s.go(.system, .{ .packet_written = .{ .agent = ids[1], .round = 1, .aeon_home = home } });
    try expectQueue(&f, &.{ids[1]});

    // Rex died: the boot pass finds a gone first (it was spawned before Horos), then him.
    const at = s.lines.items.len;
    try s.go(.system, .{ .gone = .{ .agent = ids[0], .resync = true } });
    try s.go(.system, .{ .gone = .{ .agent = "horos", .resync = true } });
    for (s.lines.items[at..]) |l| {
        try testing.expect(l.ev != .launched);
        try testing.expect(l.ev != .review_started);
    }
    try testing.expectEqual(model.AgentState.lost, f.st.get("horos").?.state);
    try expectQueue(&f, &.{ids[1]});
    try expectNoReview(&f);

    // up's wake_aeons, after its UI step, gives him b in its one launch.
    const before = s.lines.items.len;
    try s.go(.user, .wake_aeons);
    const new = s.lines.items[before..];
    try testing.expectEqual(@as(usize, 3), new.len);
    try testing.expect(new[0].ev == .launched);
    try expectChange(new[1], "horos", .lost, .starting, .wake);
    try testing.expectEqualStrings(ids[1], new[2].ev.review_started.agent);
    try testing.expectEqualStrings(ids[1], horosReviewing(&f));
    try expectQueue(&f, &.{});
    try expectReplays(&s);
}

// ---- A3a: up gives the queue's head to an awake Horos holding none ----

test "after a reconcile pass left Horos alive with none, up gives him the queue's head" {
    // His own pass found him alive: no gone for him, and he holds nothing while b waits.
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const ab = try reviewingWithQueue(&f, true);
    _ = try f.ok(.system, .{ .gone = .{ .agent = ab[0], .resync = true } });
    try testing.expectEqual(model.AgentState.working, f.st.get("horos").?.state);
    try expectQueue(&f, &.{ab[1]});

    const up = try f.ok(.user, .wake_aeons);
    try expectTags(up, &.{ .launched, .state_changed, .review_started });
    try testing.expectEqual(model.LaunchMode.fresh, up.events[0].ev.launched.mode);
    try expectChange(up.events[1], "horos", .working, .starting, .review);
    const rs = up.events[2].ev.review_started;
    try testing.expectEqualStrings(ab[1], rs.agent);
    try testing.expect(rs.lost == null);
    // His live tab closes by its ids, before the one launch.
    try expectCloseThenLaunch(&f, up);
    try expectCloseTab(up.effects, "s1", "w1");
    try testing.expectEqualStrings(ab[1], horosReviewing(&f));
    try expectQueue(&f, &.{});

    // One whose first launch is still in flight takes it in that launch.
    var f2: Fixture = undefined;
    f2.init();
    defer f2.deinit();
    const cd = try reviewingWithQueue(&f2, false);
    _ = try f2.ok(.system, .{ .gone = .{ .agent = cd[0], .resync = true } });
    const up2 = try f2.ok(.user, .wake_aeons);
    try expectTags(up2, &.{.review_started});
    try testing.expectEqualStrings(cd[1], up2.events[0].ev.review_started.agent);
    try testing.expectEqual(@as(usize, 0), countTag(up2.effects, .launch));
    try testing.expectEqual(@as(usize, 0), countTag(up2.effects, .close_tab));
    try testing.expectEqualStrings(cd[1], horosReviewing(&f2));
    try expectQueue(&f2, &.{});
}

test "up gives an awake Horos nothing with an empty queue, or while he reviews" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try horos(&f);
    try bindHoros(&f);
    _ = try f.ok(.system, .{ .program_status = .{ .agent = "horos", .status = status(.working) } });
    const up = try f.ok(.user, .wake_aeons);
    try testing.expectEqual(@as(usize, 0), up.events.len);
    try testing.expectEqual(@as(usize, 0), up.effects.len);

    var f2: Fixture = undefined;
    f2.init();
    defer f2.deinit();
    const ab = try reviewingWithQueue(&f2, true);
    const up2 = try f2.ok(.user, .wake_aeons);
    try testing.expectEqual(@as(usize, 0), up2.events.len);
    try testing.expectEqual(@as(usize, 0), up2.effects.len);
    try testing.expectEqualStrings(ab[0], horosReviewing(&f2));
    try expectQueue(&f2, &.{ab[1]});
}

// ---- A3b Task 2: the stalled launch, the reconnect pass, Horos idle holding a review ----

const review_stall_ms = (model.Limits{}).review_stall_ms;

/// Script steps, so expectReplays sees every line: Sabaoth, with review-only Familiars done in
/// their own folders.
fn scriptSabaoth(s: *Script) !void {
    try s.go(.user, .{ .summon = .{ .name = "Sabaoth", .goal = "ship the login redesign", .cwd = "C:\\work\\app" } });
}

fn scriptReviewed(s: *Script, slug: []const u8, cwd: []const u8) ![]const u8 {
    try s.go(.{ .agent = "sabaoth" }, .{ .spawn = .{ .slug = slug, .agent = .claude, .cwd = cwd, .review = true, .base = "b0b0" } });
    const id = try model.familiarId(try s.f.arena(), "sabaoth", slug);
    try s.go(.system, .{ .program_status = .{ .agent = id, .status = status(.working) } });
    try s.go(.{ .agent = id }, .{ .done = .{ .summary = "s1" } });
    return id;
}

/// The round-1 packet, with author_dir as given.
fn scriptPacked(s: *Script, id: []const u8, author_dir: bool) !core.Outcome {
    return s.got(.system, .{ .packet_written = .{ .agent = id, .round = 1, .aeon_home = horos_home, .author_dir = author_dir } });
}

fn scriptBind(s: *Script, window: []const u8, block: []const u8) !void {
    try s.go(.system, .{ .bind_rex = .{ .agent = "horos", .session_id = "s1", .window_id = window, .block_id = block } });
}

fn scriptStatus(s: *Script, state: model.ProgramState) !core.Outcome {
    return s.got(.system, .{ .program_status = .{ .agent = "horos", .status = status(state) } });
}

/// reviewingWithQueue as a Script: Horos reviews a (bound to s1/w1/b1 and working when bound), b waits.
fn scriptQueue(s: *Script, bound: bool) ![2][]const u8 {
    try scriptSabaoth(s);
    const a = try scriptReviewed(s, "a", "C:\\work\\q-a");
    const b = try scriptReviewed(s, "b", "C:\\work\\q-b");
    _ = try scriptPacked(s, a, false);
    if (bound) {
        try scriptBind(s, "w1", "b1");
        _ = try scriptStatus(s, .working);
    }
    _ = try scriptPacked(s, b, false);
    try testing.expectEqualStrings(a, horosReviewing(s.f));
    try expectQueue(s.f, &.{b});
    return .{ a, b };
}

fn horosRecord(f: *Fixture) state_mod.AeonRecord {
    return f.st.get("horos").?.aeon.?;
}

fn expectNothing(o: core.Outcome) !void {
    try testing.expectEqual(@as(usize, 0), o.events.len);
    try testing.expectEqual(@as(usize, 0), o.effects.len);
}

test "Horos's first prompt marks the review taken" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    var s: Script = .{ .f = &f, .a = try f.arena() };
    try scriptSabaoth(&s);
    const id = try scriptReviewed(&s, "rev", "C:\\work\\app-rev");
    _ = try scriptPacked(&s, id, false);
    try scriptBind(&s, "w1", "b1");
    try testing.expect(!horosRecord(&f).taken);

    const p = try s.got(as_horos, .prompt_submitted);
    try expectTags(p, &.{.review_taken});
    const rt = p.events[0].ev.review_taken;
    try testing.expectEqualStrings(id, rt.agent);
    try testing.expectEqual(@as(u32, 1), rt.round);
    try testing.expectEqual(@as(usize, 0), p.effects.len);
    try testing.expect(horosRecord(&f).taken);

    // A second prompt is accepted with nothing.
    try expectNothing(try s.got(as_horos, .prompt_submitted));
    // A taken review never stalls.
    f.now += 10 * review_stall_ms;
    try expectNothing(try s.got(.system, .tick));
    try testing.expectEqualStrings(id, horosReviewing(&f));

    // A Familiar's typed prompt is still refused.
    const r = try f.refusal(.{ .agent = id }, .prompt_submitted, .forbidden);
    try testing.expectEqualStrings("Only Archons get typed prompts.", r.message);
    try expectReplays(&s);

    // Horos holding no review: accepted with nothing.
    var f2: Fixture = undefined;
    f2.init();
    defer f2.deinit();
    _ = try horos(&f2);
    try expectNothing(try f2.ok(as_horos, .prompt_submitted));
}

test "a stalled launch is retried packet-only, then counts as a loss" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    var s: Script = .{ .f = &f, .a = try f.arena() };
    try scriptSabaoth(&s);
    const id = try scriptReviewed(&s, "rev", "C:\\work\\app-rev");
    const first = try scriptPacked(&s, id, true);
    try testing.expectEqual(@as(?bool, true), first.events[first.events.len - 1].ev.review_started.author_dir);
    try testing.expect(horosRecord(&f).author_dir);
    try scriptBind(&s, "w1", "b1");

    // 89 s in: nothing.
    f.now += review_stall_ms - 1;
    try expectNothing(try s.got(.system, .tick));

    // 90 s: the packet-only retry, which isn't a loss.
    f.now += 1;
    const r1 = try s.got(.system, .tick);
    try expectTags(r1, &.{ .launched, .review_started });
    try testing.expectEqual(model.LaunchMode.fresh, r1.events[0].ev.launched.mode);
    try expectCloseThenLaunch(&f, r1);
    try expectCloseTab(r1.effects, "s1", "w1");
    const rs1 = r1.events[1].ev.review_started;
    try testing.expectEqualStrings(id, rs1.agent);
    try testing.expectEqual(@as(u32, 1), rs1.round);
    try testing.expect(rs1.lost == null);
    try testing.expect(rs1.author_dir == null);
    try testing.expect(!horosRecord(&f).author_dir);
    try testing.expect(!horosRecord(&f).taken);
    try testing.expectEqual(f.now, horosRecord(&f).started_ms);
    // The gate keeps its author_dir: only a new packet sets it.
    try testing.expect(f.st.get(id).?.gate.?.author_dir);
    try testing.expectEqual(@as(usize, 0), try mailsTo(&f, "sabaoth"));
    try scriptBind(&s, "w2", "b2");

    // 89 s after the retry: nothing.
    f.now += review_stall_ms - 1;
    try expectNothing(try s.got(.system, .tick));

    // Another 90 s: the packet-only launch stalled too, which counts as a loss.
    f.now += 1;
    const r2 = try s.got(.system, .tick);
    try expectTags(r2, &.{ .launched, .review_started });
    try expectCloseThenLaunch(&f, r2);
    try expectCloseTab(r2.effects, "s1", "w2");
    const rs2 = r2.events[1].ev.review_started;
    try testing.expectEqualStrings(id, rs2.agent);
    try testing.expectEqual(@as(?u32, 1), rs2.lost);
    try testing.expect(rs2.author_dir == null);
    try testing.expectEqual(@as(u32, 1), horosRecord(&f).lost);
    try testing.expectEqual(@as(usize, 0), try mailsTo(&f, "sabaoth"));
    try scriptBind(&s, "w3", "b3");

    // Another 90 s: the stalled tab closes, he is lost, and the Archon decides.
    f.now += review_stall_ms;
    const r3 = try s.got(.system, .tick);
    try expectTags(r3, &.{ .state_changed, .review_escalated, .codex_added, .mail_sent });
    try expectCloseTab(r3.effects, "s1", "w3");
    try testing.expectEqual(@as(usize, 0), countTag(r3.effects, .launch));
    try expectChange(r3.events[0], "horos", .starting, .lost, .exited);
    const re = r3.events[1].ev.review_escalated;
    try testing.expectEqualStrings(id, re.agent);
    try testing.expectEqual(@as(u32, 1), re.round);
    try testing.expectEqual(model.EscalationReason.horos_lost, re.reason);
    const note = r3.events[2].ev.codex_added;
    try testing.expectEqual(model.CodexKind.note, note.kind);
    try testing.expectEqualStrings(id, note.agent);
    try testing.expectEqualStrings("sabaoth", note.archon);
    try testing.expectEqualStrings("Horos couldn't start his review twice (round 1); waiting for Sabaoth's verdict.", note.text);
    const m = r3.events[3].ev.mail_sent;
    try testing.expectEqualStrings(model.system_sender, m.from);
    try testing.expectEqualStrings("sabaoth", m.to);
    try testing.expectEqualStrings("Horos couldn't start his review of rev twice (round 1). Review it yourself: decide with pleroma_verdict (familiar \"rev\"): pass, fix with notes, or fail.", m.text);
    try testing.expect(notifiesMailTo(r3.effects, "sabaoth"));
    try testing.expectEqual(model.AgentState.lost, f.st.get("horos").?.state);
    try testing.expectEqual(state_mod.ReviewPhase.deciding, f.st.get(id).?.reviewPhase().?);

    // Nothing stalls any more.
    f.now += review_stall_ms;
    try expectNothing(try s.got(.system, .tick));
    try expectReplays(&s);
    try expectNoReview(&f);
}

test "a stalled launch with no folder counts as a loss at once" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    var s: Script = .{ .f = &f, .a = try f.arena() };
    try scriptSabaoth(&s);
    const id = try scriptReviewed(&s, "rev", "C:\\work\\app-rev");
    _ = try scriptPacked(&s, id, false);
    // Never bound: nothing to close.
    f.now += review_stall_ms;
    const r = try s.got(.system, .tick);
    try expectTags(r, &.{ .launched, .review_started });
    try testing.expectEqual(@as(usize, 0), countTag(r.effects, .close_tab));
    try testing.expectEqual(@as(usize, 1), countTag(r.effects, .launch));
    try testing.expectEqual(@as(?u32, 1), r.events[1].ev.review_started.lost);
    try testing.expectEqualStrings(id, horosReviewing(&f));
    try expectReplays(&s);
}

test "a ride relaunch restarts the stall clock, and a prompt from the tab before it doesn't take the review" {
    // A prompt from the in-flight launch's tab, before it binds, is accepted (that launch's
    // token is still his) and marks the review taken, though that tab never had its packet.
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    var s: Script = .{ .f = &f, .a = try f.arena() };
    try scriptSabaoth(&s);
    const id = try scriptReviewed(&s, "rev", "C:\\work\\app-rev");
    try s.go(.user, .{ .wake_aeon = .{ .aeon = "horos", .cwd = horos_home } });
    f.now += 1;
    _ = try scriptPacked(&s, id, false);
    f.now += 1;
    try expectTags(try s.got(as_horos, .prompt_submitted), &.{.review_taken});
    try testing.expect(horosRecord(&f).taken);

    // The tab binds a minute later: the ride relaunches him once, for the same review.
    f.now += 60_000;
    const ride_ms = f.now;
    const b = try s.got(.system, .{ .bind_rex = .{ .agent = "horos", .session_id = "s1", .window_id = "w1", .block_id = "b1" } });
    try testing.expectEqual(@as(usize, 1), countTag(b.effects, .launch));
    try expectCloseTab(b.effects, "s1", "w1");
    // The relaunch's own tab only binds.
    f.now += 1;
    const b2 = try s.got(.system, .{ .bind_rex = .{ .agent = "horos", .session_id = "s1", .window_id = "w2", .block_id = "b2" } });
    try expectTags(b2, &.{.rex_bound});
    try testing.expectEqual(@as(usize, 0), countTag(b2.effects, .launch));

    // The relaunch never took the review: 90 s from the ride, it stalls, which is a loss.
    f.now = ride_ms + review_stall_ms - 1;
    try expectNothing(try s.got(.system, .tick));
    f.now += 1;
    const r = try s.got(.system, .tick);
    try expectTags(r, &.{ .launched, .review_started });
    try testing.expectEqual(@as(usize, 1), countTag(r.effects, .launch));
    try expectCloseTab(r.effects, "s1", "w2");
    try testing.expectEqual(@as(?u32, 1), r.events[1].ev.review_started.lost);

    // The ride gave the same review again: same Familiar, round, loss count and folder.
    try expectTags(b, &.{ .rex_bound, .launched, .review_started });
    const rs = b.events[2].ev.review_started;
    try testing.expectEqualStrings(id, rs.agent);
    try testing.expectEqual(@as(u32, 1), rs.round);
    try testing.expect(rs.lost == null);
    try testing.expect(rs.author_dir == null);
    try testing.expectEqual(@as(usize, 0), try mailsTo(&f, "sabaoth"));
    try expectReplays(&s);
}

test "a ride relaunch keeps the review's folder, and its stall clock starts at the ride" {
    // With no stray prompt and the folder granted: 90 s from the ride, not from the review.
    var f2: Fixture = undefined;
    f2.init();
    defer f2.deinit();
    var s2: Script = .{ .f = &f2, .a = try f2.arena() };
    try scriptSabaoth(&s2);
    const id2 = try scriptReviewed(&s2, "rev", "C:\\work\\app-rev");
    try s2.go(.user, .{ .wake_aeon = .{ .aeon = "horos", .cwd = horos_home } });
    f2.now += 1;
    _ = try scriptPacked(&s2, id2, true);
    f2.now += 60_000;
    const ride2_ms = f2.now;
    const c = try s2.got(.system, .{ .bind_rex = .{ .agent = "horos", .session_id = "s1", .window_id = "w1", .block_id = "b1" } });
    try testing.expectEqual(@as(usize, 1), countTag(c.effects, .launch));
    try testing.expect(horosRecord(&f2).author_dir);
    f2.now += 1;
    try expectTags(try s2.got(.system, .{ .bind_rex = .{ .agent = "horos", .session_id = "s1", .window_id = "w2", .block_id = "b2" } }), &.{.rex_bound});

    f2.now = ride2_ms + review_stall_ms - 1;
    try expectNothing(try s2.got(.system, .tick));
    // 90 s from the ride: the packet-only retry, which isn't a loss.
    f2.now += 1;
    const r2 = try s2.got(.system, .tick);
    try expectTags(r2, &.{ .launched, .review_started });
    try testing.expectEqual(@as(usize, 1), countTag(r2.effects, .launch));
    try testing.expect(r2.events[1].ev.review_started.lost == null);
    try testing.expect(r2.events[1].ev.review_started.author_dir == null);
    try expectTags(c, &.{ .rex_bound, .launched, .review_started });
    try testing.expectEqual(@as(?bool, true), c.events[2].ev.review_started.author_dir);
    try expectReplays(&s2);
}

test "a reconnect pass finding the reviewed Familiar gone gives the next review to the live Horos" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    var s: Script = .{ .f = &f, .a = try f.arena() };
    const ab = try scriptQueue(&s, true);
    const g = try s.got(.system, .{ .gone = .{ .agent = ab[0], .resync = true, .reconnect = true } });
    try testing.expect(g.events[0].ev == .review_cancelled);
    try testing.expectEqualStrings(ab[0], g.events[0].ev.review_cancelled.agent);
    try testing.expectEqual(model.AgentState.lost, f.st.get(ab[0]).?.state);
    // b goes to Horos in the same command: his tab closes by its ids, before one fresh launch.
    try expectCloseThenLaunch(&f, g);
    try expectCloseTab(g.effects, "s1", "w1");
    const last = g.events[g.events.len - 1].ev;
    try testing.expect(last == .review_started);
    try testing.expectEqualStrings(ab[1], last.review_started.agent);
    try testing.expectEqualStrings(ab[1], horosReviewing(&f));
    try testing.expectEqual(model.AgentState.starting, f.st.get("horos").?.state);
    try expectQueue(&f, &.{});
    try expectReplays(&s);
}

fn countEvents(lines: []const event.Line, tag: std.meta.Tag(event.Event)) usize {
    var n: usize = 0;
    for (lines) |l| {
        if (l.ev == tag) n += 1;
    }
    return n;
}

test "a reconnect pass's stale gone for Horos's old tab changes nothing" {
    // He is unbound when it arrives, or his new tab is already bound.
    for ([_]bool{ false, true }) |rebound| {
        var f: Fixture = undefined;
        f.init();
        defer f.deinit();
        var s: Script = .{ .f = &f, .a = try f.arena() };
        const ab = try scriptQueue(&s, true);
        const at = s.lines.items.len;
        const g = try s.got(.system, .{ .gone = .{ .agent = ab[0], .resync = true, .reconnect = true } });
        try testing.expectEqual(@as(usize, 1), countTag(g.effects, .launch));
        if (rebound) try scriptBind(&s, "w2", "b2");
        // The pass reaches his old snapshot entry: block b1, now dead.
        const stale = try s.got(.system, .{ .gone = .{ .agent = "horos", .resync = true, .reconnect = true, .block = "b1" } });
        try expectNothing(stale);
        try testing.expectEqual(model.AgentState.starting, f.st.get("horos").?.state);
        try testing.expectEqualStrings(ab[1], horosReviewing(&f));
        try expectQueue(&f, &.{});
        try testing.expectEqual(@as(usize, 1), countEvents(s.lines.items[at..], .launched));
        try expectReplays(&s);
    }
}

test "a reconnect gone whose block is Horos's current one is handled as before" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    var s: Script = .{ .f = &f, .a = try f.arena() };
    const ab = try scriptQueue(&s, true);
    _ = try s.got(.system, .{ .gone = .{ .agent = ab[0], .resync = true, .reconnect = true } });
    try scriptBind(&s, "w2", "b2");
    const g = try s.got(.system, .{ .gone = .{ .agent = "horos", .resync = true, .reconnect = true, .block = "b2" } });
    // A reconcile pass's gone of a bound reviewing Horos: lost, his review back at the head.
    try expectChange(g.events[0], "horos", .starting, .lost, .exited);
    try testing.expect(hasEvent(g, .review_queued));
    try testing.expectEqual(@as(usize, 0), countTag(g.effects, .launch));
    try testing.expectEqual(model.AgentState.lost, f.st.get("horos").?.state);
    try expectQueue(&f, &.{ab[1]});
    try expectReplays(&s);
    try expectNoReview(&f);
}

test "a reconnect pass finding Horos gone, then the reviewed Familiar, leaves the queue to a wake" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    var s: Script = .{ .f = &f, .a = try f.arena() };
    const ab = try scriptQueue(&s, true);
    const at = s.lines.items.len;
    const h = try s.got(.system, .{ .gone = .{ .agent = "horos", .resync = true, .reconnect = true, .block = "b1" } });
    try expectChange(h.events[0], "horos", .working, .lost, .exited);
    try testing.expectEqual(@as(usize, 0), countTag(h.effects, .launch));
    try expectQueue(&f, &.{ ab[0], ab[1] });
    const a = try s.got(.system, .{ .gone = .{ .agent = ab[0], .resync = true, .reconnect = true } });
    try testing.expect(a.events[0].ev == .review_cancelled);
    try testing.expectEqual(@as(usize, 0), countTag(a.effects, .launch));
    try testing.expectEqual(@as(usize, 0), countEvents(s.lines.items[at..], .launched));
    try testing.expectEqual(@as(usize, 0), countEvents(s.lines.items[at..], .review_started));
    // No loop is possible: a lost Horos takes nothing until a wake.
    try testing.expectEqual(model.AgentState.lost, f.st.get("horos").?.state);
    try expectQueue(&f, &.{ab[1]});
    try expectNoReview(&f);

    const before = s.lines.items.len;
    const up = try s.got(.user, .wake_aeons);
    try expectTags(up, &.{ .launched, .state_changed, .review_started });
    try testing.expectEqual(@as(usize, 1), countTag(up.effects, .launch));
    try expectChange(s.lines.items[before + 1], "horos", .lost, .starting, .wake);
    try testing.expectEqualStrings(ab[1], up.events[2].ev.review_started.agent);
    try testing.expectEqualStrings(ab[1], horosReviewing(&f));
    try expectQueue(&f, &.{});
    try expectReplays(&s);
}

test "Horos ending his turn holding a taken review sends it to the Archon, and the queue moves on" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    var s: Script = .{ .f = &f, .a = try f.arena() };
    const ab = try scriptQueue(&s, true);
    _ = try s.got(as_horos, .prompt_submitted);
    try testing.expect(horosRecord(&f).taken);

    const o = try scriptStatus(&s, .idle);
    try expectTags(o, &.{ .state_changed, .review_escalated, .codex_added, .mail_sent, .launched, .state_changed, .review_started });
    try expectChange(o.events[0], "horos", .working, .idle, .program_idle);
    const re = o.events[1].ev.review_escalated;
    try testing.expectEqualStrings(ab[0], re.agent);
    try testing.expectEqual(@as(u32, 1), re.round);
    try testing.expectEqual(model.EscalationReason.horos_lost, re.reason);
    const note = o.events[2].ev.codex_added;
    try testing.expectEqual(model.CodexKind.note, note.kind);
    try testing.expectEqualStrings(ab[0], note.agent);
    try testing.expectEqualStrings("sabaoth", note.archon);
    try testing.expectEqualStrings("Horos ended his turn without a verdict (round 1); waiting for Sabaoth's verdict.", note.text);
    const m = o.events[3].ev.mail_sent;
    try testing.expectEqualStrings(model.system_sender, m.from);
    try testing.expectEqualStrings("sabaoth", m.to);
    try testing.expectEqualStrings("Horos ended his review of a without a verdict (round 1). Review it yourself: decide with pleroma_verdict (familiar \"a\"): pass, fix with notes, or fail.", m.text);
    try testing.expect(notifiesMailTo(o.effects, "sabaoth"));
    // The queue's next head goes to him in the same command, in one fresh launch.
    try expectChange(o.events[5], "horos", .idle, .starting, .review);
    try testing.expectEqualStrings(ab[1], o.events[6].ev.review_started.agent);
    try expectCloseThenLaunch(&f, o);
    try expectCloseTab(o.effects, "s1", "w1");
    try testing.expectEqualStrings(ab[1], horosReviewing(&f));
    try testing.expect(!horosRecord(&f).taken);
    try testing.expectEqual(state_mod.ReviewPhase.deciding, f.st.get(ab[0]).?.reviewPhase().?);
    try expectQueue(&f, &.{});
    try expectReplays(&s);
}

test "Horos's verdict is never escalated by his idle, in either order" {
    // 1. The verdict, then the idle: review_finished already freed him.
    {
        var f: Fixture = undefined;
        f.init();
        defer f.deinit();
        var s: Script = .{ .f = &f, .a = try f.arena() };
        try scriptSabaoth(&s);
        const id = try scriptReviewed(&s, "rev", "C:\\work\\app-rev");
        _ = try scriptPacked(&s, id, false);
        try scriptBind(&s, "w1", "b1");
        _ = try scriptStatus(&s, .working);
        _ = try s.got(as_horos, .prompt_submitted);
        const v = try s.got(as_horos, .{ .verdict = .{ .verdict = .pass } });
        try testing.expect(hasEvent(v, .review_finished));
        const idle = try scriptStatus(&s, .idle);
        try expectTags(idle, &.{.state_changed});
        try expectChange(idle.events[0], "horos", .working, .idle, .program_idle);
        try testing.expectEqual(model.AgentState.done, f.st.get(id).?.state);
        try expectReplays(&s);
    }
    // 2. The idle first escalates; his verdict then is refused, and finishes nothing.
    {
        var f: Fixture = undefined;
        f.init();
        defer f.deinit();
        var s: Script = .{ .f = &f, .a = try f.arena() };
        try scriptSabaoth(&s);
        const id = try scriptReviewed(&s, "rev", "C:\\work\\app-rev");
        _ = try scriptPacked(&s, id, false);
        try scriptBind(&s, "w1", "b1");
        _ = try scriptStatus(&s, .working);
        _ = try s.got(as_horos, .prompt_submitted);
        const idle = try scriptStatus(&s, .idle);
        try testing.expect(hasEvent(idle, .review_escalated));
        const r = try f.refusal(as_horos, .{ .verdict = .{ .verdict = .pass } }, .bad_state);
        try testing.expectEqualStrings("No review is waiting for your verdict. End your turn.", r.message);
        try testing.expectEqual(model.AgentState.in_review, f.st.get(id).?.state);
        try testing.expectEqual(state_mod.ReviewPhase.deciding, f.st.get(id).?.reviewPhase().?);
        try expectReplays(&s);
    }
    // 3. His verdict relaunches him for b; the old tab's idle then escalates nothing.
    {
        var f: Fixture = undefined;
        f.init();
        defer f.deinit();
        var s: Script = .{ .f = &f, .a = try f.arena() };
        const ab = try scriptQueue(&s, true);
        _ = try s.got(as_horos, .prompt_submitted);
        const v = try s.got(as_horos, .{ .verdict = .{ .verdict = .pass } });
        try testing.expect(hasEvent(v, .review_finished));
        const last = v.events[v.events.len - 1].ev;
        try testing.expect(last == .review_started);
        try testing.expectEqualStrings(ab[1], last.review_started.agent);
        try testing.expect(!horosRecord(&f).taken);
        const idle = try scriptStatus(&s, .idle);
        try testing.expect(!hasEvent(idle, .review_escalated));
        try expectNothing(idle);
        try testing.expectEqualStrings(ab[1], horosReviewing(&f));
        try expectReplays(&s);
    }
}

test "Horos going idle on a review he hasn't taken escalates nothing" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    var s: Script = .{ .f = &f, .a = try f.arena() };
    const ab = try scriptQueue(&s, true);
    try testing.expect(!horosRecord(&f).taken);
    const idle = try scriptStatus(&s, .idle);
    try expectTags(idle, &.{.state_changed});
    try expectChange(idle.events[0], "horos", .working, .idle, .program_idle);
    try testing.expectEqual(@as(usize, 0), countTag(idle.effects, .launch));
    try testing.expectEqualStrings(ab[0], horosReviewing(&f));
    try expectQueue(&f, &.{ab[1]});
    try expectReplays(&s);
}

fn lastReviewStarted(o: core.Outcome) @FieldType(event.Event, "review_started") {
    var i = o.events.len;
    while (i > 0) {
        i -= 1;
        if (o.events[i].ev == .review_started) return o.events[i].ev.review_started;
    }
    @panic("no review_started");
}

test "Horos's launches for a review carry its folder: a loss's relaunch, and a wake's" {
    // A bound Horos lost mid-review is relaunched with his launch's author_dir.
    {
        var f: Fixture = undefined;
        f.init();
        defer f.deinit();
        var s: Script = .{ .f = &f, .a = try f.arena() };
        try scriptSabaoth(&s);
        const id = try scriptReviewed(&s, "rev", "C:\\work\\app-rev");
        _ = try scriptPacked(&s, id, true);
        try scriptBind(&s, "w1", "b1");
        _ = try scriptStatus(&s, .working);
        const g = try s.got(.system, .{ .gone = .{ .agent = "horos" } });
        const rs = lastReviewStarted(g);
        try testing.expectEqual(@as(?u32, 1), rs.lost);
        try testing.expectEqual(@as(?bool, true), rs.author_dir);
        try testing.expect(horosRecord(&f).author_dir);
        try expectReplays(&s);
    }
    // A sleeping Horos's wake takes the queue's head with its packet's author_dir.
    {
        var f: Fixture = undefined;
        f.init();
        defer f.deinit();
        var s: Script = .{ .f = &f, .a = try f.arena() };
        try scriptSabaoth(&s);
        const id = try scriptReviewed(&s, "rev", "C:\\work\\app-rev");
        try s.go(.user, .{ .wake_aeon = .{ .aeon = "horos", .cwd = horos_home } });
        try s.go(.user, .{ .sleep_aeon = .{ .aeon = "horos" } });
        _ = try scriptPacked(&s, id, true);
        try expectQueue(&f, &.{id});
        const w = try s.got(.user, .{ .wake_aeon = .{ .aeon = "horos" } });
        try testing.expectEqual(@as(?bool, true), lastReviewStarted(w).author_dir);
        try testing.expectEqualStrings(id, horosReviewing(&f));
        try expectReplays(&s);
    }
}

// approvals

const merge_action = "{\"kind\":\"merge\",\"repo\":\"acme/widgets\",\"pr\":12,\"method\":\"squash\"}";
const comment_action = "{\"kind\":\"comment\",\"repo\":\"acme/widgets\",\"number\":12,\"body\":\"Fixed in 3f2a9c1.\\n\"}";
const merge_summary = "Merge acme/widgets #12 · squash · \"Retry uploads on 502\" +84 −12 · as @work-login";
const comment_summary = "Comment on acme/widgets #12 · as @work-login";
const head1 = "3f2a9c1d0e5b7a8c9f0e1d2c3b4a5f6e7d8c9b0a";
const head2 = "9be01d4c41a7f2e3d4c5b6a7f8e9d0c1b2a3f4e5";
const every_condition = [_]model.Condition{ .ci, .reviewed, .mergeable };
const by_sabaoth: routing.Caller = .{ .agent = "sabaoth" };

/// A squash merge of acme/widgets #12 at head1 under rule, with every condition as its default.
fn mergeRequest(rule: ?model.ApprovalRule) core.Command {
    return .{ .approval_request = .{
        .kind = .merge,
        .repo = "acme/widgets",
        .summary = merge_summary,
        .display = "Merge acme/widgets #12 · squash\n\"Retry uploads on 502\"  +84 −12",
        .action = merge_action,
        .rule = rule,
        .login = "work-login",
        .head = head1,
        .conditions = &every_condition,
    } };
}

/// A comment on acme/widgets #12 under rule.
fn commentRequest(rule: ?model.ApprovalRule) core.Command {
    return .{ .approval_request = .{
        .kind = .comment,
        .repo = "acme/widgets",
        .summary = comment_summary,
        .display = "Reply on acme/widgets #12\nFixed in 3f2a9c1.\n",
        .action = comment_action,
        .rule = rule,
        .login = "work-login",
    } };
}

/// The seq of the request an outcome filed.
fn requestSeq(o: core.Outcome) u64 {
    for (o.events) |l| if (l.ev == .approval_requested) return l.seq;
    @panic("no approval_requested");
}

/// The seq of the ask an outcome opened.
fn askSeq(o: core.Outcome) u64 {
    for (o.events) |l| if (l.ev == .ask_opened) return l.seq;
    @panic("no ask_opened");
}

/// The one mail pleroma sent in an outcome, or null when it sent none.
fn systemMail(o: core.Outcome) !?event.MailSent {
    var found: ?event.MailSent = null;
    for (o.events) |l| {
        if (l.ev != .mail_sent or !std.mem.eql(u8, l.ev.mail_sent.from, model.system_sender)) continue;
        try testing.expect(found == null);
        found = l.ev.mail_sent;
    }
    return found;
}

/// The first approval_moved of an outcome.
fn moved(o: core.Outcome) event.ApprovalMoved {
    for (o.events) |l| if (l.ev == .approval_moved) return l.ev.approval_moved;
    @panic("no approval_moved");
}

fn progress(f: *Fixture, seq: u64, to: model.ApprovalStatus, detail: ?[]const u8, head: ?[]const u8) !core.Outcome {
    return f.ok(.system, .{ .approval_progress = .{ .request = seq, .to = to, .detail = detail, .head = head } });
}

/// Sabaoth files the merge and the user approves it with conditions (the defaults when null):
/// the request waits on them.
fn waitingMerge(f: *Fixture, conditions: ?[]const model.Condition) !u64 {
    const o = try f.ok(by_sabaoth, mergeRequest(.approve));
    _ = try f.ok(.user, .{ .approval_decide = .{ .ask = askSeq(o), .approve = true, .conditions = conditions } });
    return requestSeq(o);
}

fn statusOf(f: *Fixture, seq: u64) model.ApprovalStatus {
    return f.st.requestBySeq(seq).?.status;
}

test "a free request runs at once" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    const o = try f.ok(by_sabaoth, commentRequest(.free));
    try testing.expectEqual(@as(usize, 2), o.events.len);
    const seq = o.events[0].seq;
    const req = o.events[0].ev.approval_requested;
    try testing.expectEqualStrings("sabaoth", req.archon);
    try testing.expectEqualStrings("sabaoth", req.requester);
    try testing.expectEqual(model.ApprovalKind.comment, req.kind);
    try testing.expectEqual(model.ApprovalRule.free, req.rule);
    try testing.expectEqualStrings(comment_action, req.action);
    try testing.expectEqualStrings("work-login", req.login.?);
    try testing.expectEqual(seq, o.events[1].ev.approval_moved.request);
    try testing.expectEqual(model.ApprovalStatus.running, o.events[1].ev.approval_moved.to);
    try testing.expectEqual(@as(usize, 1), o.effects.len);
    try testing.expectEqual(seq, o.effects[0].run_approval.request);
    try testing.expectEqual(model.ApprovalStatus.running, statusOf(&f, seq));
    try testing.expectEqual(@as(usize, 0), (try f.st.openAsks(try f.arena())).len);
    try testing.expectEqual(model.AgentState.working, f.st.get("sabaoth").?.state);
}

test "a request's text is checked" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    var two = commentRequest(.free);
    two.approval_request.summary = "two\nlines";
    try f.no(by_sabaoth, two, .bad_input);
    var empty = commentRequest(.free);
    empty.approval_request.action = " ";
    try f.no(by_sabaoth, empty, .bad_input);
    var long = commentRequest(.free);
    const big = try (try f.arena()).alloc(u8, (model.Limits{}).max_text_bytes + 1);
    @memset(big, 'x');
    long.approval_request.display = big;
    try f.no(by_sabaoth, long, .bad_input);
    var flag = mergeRequest(.approve);
    flag.approval_request.head = "--force";
    try f.no(by_sabaoth, flag, .bad_input);
    var headless = mergeRequest(.approve);
    headless.approval_request.head = null;
    const r = try f.refusal(by_sabaoth, headless, .bad_input);
    try testing.expectEqualStrings("A merge request needs the PR's head.", r.message);
}

test "an approve request opens an approval ask and leaves the Archon working" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    const o = try f.ok(by_sabaoth, mergeRequest(.approve));
    try testing.expectEqual(@as(usize, 2), o.events.len);
    const seq = o.events[0].seq;
    try testing.expectEqualSlices(model.Condition, &every_condition, o.events[0].ev.approval_requested.conditions);
    try testing.expectEqualStrings(head1, o.events[0].ev.approval_requested.head.?);
    const k = o.events[1].ev.ask_opened;
    try testing.expectEqual(model.AskKind.approval, k.kind);
    try testing.expectEqualStrings("sabaoth", k.archon);
    try testing.expectEqualStrings("sabaoth", k.agent);
    try testing.expectEqualStrings(merge_summary, k.text);
    try testing.expectEqual(seq, k.request.?);
    try testing.expectEqual(@as(usize, 0), countTag(o.effects, .run_approval));
    try testing.expectEqual(@as(usize, 0), countTag(o.effects, .set_title));
    try testing.expectEqual(model.AgentState.working, f.st.get("sabaoth").?.state);
    const r = f.st.requestBySeq(seq).?;
    try testing.expectEqual(model.ApprovalStatus.pending, r.status);
    try testing.expectEqual(o.events[1].seq, r.ask.?);

    // It isn't the Archon's one open question: it can still ask, and that moves it to asking.
    const q = try f.ok(by_sabaoth, .{ .ask = .{ .text = "Which branch should the fix go to?" } });
    try testing.expectEqual(model.AgentState.asking, f.st.get("sabaoth").?.state);
    // Answering the question takes it back to working and leaves the approval ask open.
    _ = try f.ok(.user, .{ .answer = .{ .ask = askSeq(q), .text = "main" } });
    try testing.expectEqual(model.AgentState.working, f.st.get("sabaoth").?.state);
    try testing.expect(f.st.askBySeq(o.events[1].seq).?.closed == null);

    // An idle Archon stays idle.
    try f.move("sabaoth", .idle);
    _ = try f.ok(by_sabaoth, commentRequest(.approve));
    try testing.expectEqual(model.AgentState.idle, f.st.get("sabaoth").?.state);

    // A lost Archon's request revives it first; the ask still names the request's own seq.
    try f.move("sabaoth", .lost);
    const again = try f.ok(by_sabaoth, commentRequest(.approve));
    try testing.expect(again.events[0].ev == .state_changed);
    try testing.expect(again.events[1].ev == .approval_requested);
    try testing.expectEqual(again.events[1].seq, again.events[2].ev.ask_opened.request.?);
    try testing.expectEqual(model.AgentState.working, f.st.get("sabaoth").?.state);
}

test "a Familiar can't request" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    _ = try f.spawn("sabaoth", "fix-auth", .claude);
    const r = try f.refusal(.{ .agent = "sabaoth/fix-auth" }, commentRequest(.free), .forbidden);
    try testing.expectEqualStrings("Only Archons make GitHub requests. Send your Archon the exact action with pleroma_send.", r.message);
    try f.no(.user, commentRequest(.free), .forbidden);
    try f.no(.system, commentRequest(.free), .forbidden);
}

test "off refuses" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    const off = try f.refusal(by_sabaoth, commentRequest(null), .bad_state);
    try testing.expectEqualStrings("Approvals is off.", off.message);
    // Preflight's reason is the refusal, whatever the rule.
    var cmd = mergeRequest(.free);
    cmd.approval_request.refused = "gh: no pull requests found for acme/widgets #12";
    const pre = try f.refusal(by_sabaoth, cmd, .bad_state);
    try testing.expectEqualStrings("gh: no pull requests found for acme/widgets #12", pre.message);
}

test "approving a merge waits with the defaults" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    const o = try f.ok(by_sabaoth, mergeRequest(.approve));
    const seq = requestSeq(o);
    const ask = askSeq(o);
    const decide: core.Command = .{ .approval_decide = .{ .ask = ask, .approve = true, .note = "Squash is fine." } };
    try f.no(by_sabaoth, decide, .forbidden);
    try f.no(.system, decide, .forbidden);
    const d = try f.ok(.user, decide);
    try testing.expectEqual(@as(usize, 4), d.events.len);
    const closed = d.events[0].ev.ask_closed;
    try testing.expectEqual(ask, closed.ask);
    try testing.expectEqual(model.AskClose.answered, closed.how);
    try testing.expectEqualStrings("approved", closed.answer.?);
    const dec = d.events[1].ev.approval_decided;
    try testing.expectEqual(seq, dec.request);
    try testing.expect(dec.approved);
    try testing.expectEqualSlices(model.Condition, &every_condition, dec.conditions);
    try testing.expectEqualStrings("Squash is fine.", dec.note.?);
    try testing.expectEqual(model.ApprovalStatus.waiting, d.events[2].ev.approval_moved.to);
    const mail = d.events[3].ev.mail_sent;
    try testing.expectEqualStrings(model.system_sender, mail.from);
    try testing.expectEqualStrings("sabaoth", mail.to);
    try testing.expect(contains(mail.text, "approved"));
    try testing.expect(contains(mail.text, "CI green, reviewed, mergeable"));
    try testing.expect(contains(mail.text, "3f2a9c1"));
    try testing.expect(contains(mail.text, "Squash is fine."));
    try testing.expectEqual(@as(usize, 1), countTag(d.effects, .notify_mail));
    try testing.expectEqual(@as(usize, 0), countTag(d.effects, .run_approval));
    const r = f.st.requestBySeq(seq).?;
    try testing.expectEqual(model.ApprovalStatus.waiting, r.status);
    try testing.expectEqualSlices(model.Condition, &every_condition, r.conditions);
    try testing.expect(r.ask == null);
    try testing.expectEqual(model.AgentState.working, f.st.get("sabaoth").?.state);

    // It isn't pending any more, and its ask is closed.
    try f.no(.user, .{ .approval_decide = .{ .request = seq, .approve = true } }, .bad_state);
    try f.no(.user, .{ .approval_decide = .{ .ask = ask, .approve = true } }, .bad_input);
    try f.no(.user, .{ .approval_decide = .{ .approve = true } }, .bad_input);
    try f.no(.user, .{ .approval_decide = .{ .request = 999, .approve = true } }, .bad_input);

    // The user's conditions replace the defaults; by request works as well as by ask.
    const o2 = try f.ok(by_sabaoth, mergeRequest(.approve));
    const d2 = try f.ok(.user, .{ .approval_decide = .{ .request = requestSeq(o2), .approve = true, .conditions = &[_]model.Condition{.ci} } });
    try testing.expectEqualSlices(model.Condition, &[_]model.Condition{.ci}, d2.events[1].ev.approval_decided.conditions);
    try testing.expectEqualSlices(model.Condition, &[_]model.Condition{.ci}, f.st.requestBySeq(requestSeq(o2)).?.conditions);
    try testing.expect(f.st.askBySeq(askSeq(o2)).?.closed != null);
}

test "approving a comment runs it" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    const o = try f.ok(by_sabaoth, commentRequest(.approve));
    const seq = requestSeq(o);
    const d = try f.ok(.user, .{ .approval_decide = .{ .ask = askSeq(o), .approve = true } });
    try testing.expectEqual(@as(usize, 4), d.events.len);
    try testing.expectEqualStrings("approved", d.events[0].ev.ask_closed.answer.?);
    try testing.expect(d.events[1].ev.approval_decided.approved);
    try testing.expectEqual(@as(usize, 0), d.events[1].ev.approval_decided.conditions.len);
    try testing.expectEqual(model.ApprovalStatus.running, d.events[2].ev.approval_moved.to);
    const mail = (try systemMail(d)).?;
    try testing.expectEqualStrings("sabaoth", mail.to);
    try testing.expect(contains(mail.text, "approved"));
    try testing.expectEqual(@as(usize, 1), countTag(d.effects, .run_approval));
    for (d.effects) |e| if (e == .run_approval) try testing.expectEqual(seq, e.run_approval.request);
    try testing.expectEqual(@as(usize, 1), countTag(d.effects, .notify_mail));
    try testing.expectEqual(model.ApprovalStatus.running, statusOf(&f, seq));
}

test "denying mails the reason" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    const o = try f.ok(by_sabaoth, mergeRequest(.approve));
    const seq = requestSeq(o);
    const reason = "Wait for the flaky upload test to be fixed.";
    const d = try f.ok(.user, .{ .approval_decide = .{ .ask = askSeq(o), .approve = false, .reason = reason } });
    try testing.expectEqual(@as(usize, 4), d.events.len);
    try testing.expectEqual(model.AskClose.answered, d.events[0].ev.ask_closed.how);
    try testing.expectEqualStrings("denied", d.events[0].ev.ask_closed.answer.?);
    const dec = d.events[1].ev.approval_decided;
    try testing.expect(!dec.approved);
    try testing.expectEqualStrings(reason, dec.reason.?);
    const m = d.events[2].ev.approval_moved;
    try testing.expectEqual(model.ApprovalStatus.denied, m.to);
    try testing.expectEqualStrings(reason, m.detail.?);
    const mail = d.events[3].ev.mail_sent;
    try testing.expectEqualStrings(model.system_sender, mail.from);
    try testing.expect(contains(mail.text, "denied"));
    try testing.expect(contains(mail.text, reason));
    try testing.expectEqual(@as(usize, 0), countTag(d.effects, .run_approval));
    try testing.expectEqual(@as(usize, 1), countTag(d.effects, .notify_mail));
    const r = f.st.requestBySeq(seq).?;
    try testing.expectEqual(model.ApprovalStatus.denied, r.status);
    // A denial keeps the request's defaults.
    try testing.expectEqualSlices(model.Condition, &every_condition, r.conditions);

    // A denial without a reason still mails; a blank reason is none.
    const o2 = try f.ok(by_sabaoth, commentRequest(.approve));
    const d2 = try f.ok(.user, .{ .approval_decide = .{ .request = requestSeq(o2), .approve = false } });
    try testing.expect(contains((try systemMail(d2)).?.text, "denied"));
    try testing.expect(d2.events[2].ev.approval_moved.detail == null);
    const o3 = try f.ok(by_sabaoth, commentRequest(.approve));
    const d3 = try f.ok(.user, .{ .approval_decide = .{ .request = requestSeq(o3), .approve = false, .reason = " \n " } });
    try testing.expect(d3.events[1].ev.approval_decided.reason == null);
    try testing.expect(d3.events[2].ev.approval_moved.detail == null);
    try testing.expect(!contains((try systemMail(d3)).?.text, "reason"));
    // So is a blank note.
    const o4 = try f.ok(by_sabaoth, commentRequest(.approve));
    const d4 = try f.ok(.user, .{ .approval_decide = .{ .request = requestSeq(o4), .approve = true, .note = "" } });
    try testing.expect(d4.events[1].ev.approval_decided.note == null);
    try testing.expect(f.st.requestBySeq(requestSeq(o4)).?.note == null);
}

test "answer and dismiss refuse approval asks" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    const o = try f.ok(by_sabaoth, commentRequest(.approve));
    const ask = askSeq(o);
    const want = try std.fmt.allocPrint(try f.arena(), "Approve or deny it: pleroma approve|deny {d}.", .{ask});
    const a = try f.refusal(.user, .{ .answer = .{ .ask = ask, .text = "yes" } }, .bad_input);
    try testing.expectEqualStrings(want, a.message);
    const dm = try f.refusal(.user, .{ .dismiss = .{ .ask = ask } }, .bad_input);
    try testing.expectEqualStrings(want, dm.message);
}

test "only system moves a request" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    const seq = requestSeq(try f.ok(by_sabaoth, commentRequest(.free)));
    const done: core.Command = .{ .approval_progress = .{ .request = seq, .to = .done, .detail = "https://github.com/acme/widgets/pull/12#issuecomment-1" } };
    try f.no(.user, done, .forbidden);
    try f.no(by_sabaoth, done, .forbidden);
    // Moves outside the lifecycle are refused: a comment never waits or asks again.
    try f.no(.system, .{ .approval_progress = .{ .request = seq, .to = .pending, .head = head2 } }, .bad_state);
    try f.no(.system, .{ .approval_progress = .{ .request = seq, .to = .waiting } }, .bad_state);
    try f.no(.system, .{ .approval_progress = .{ .request = seq, .to = .denied } }, .bad_state);
    try f.no(.system, .{ .approval_progress = .{ .request = 999, .to = .done } }, .bad_input);
    try f.no(.system, .{ .approval_progress = .{ .request = seq, .to = .done, .detail = "\xff" } }, .bad_input);

    const o = try f.ok(.system, done);
    try testing.expectEqual(model.ApprovalStatus.done, o.events[0].ev.approval_moved.to);
    const entry = o.events[1].ev.codex_added;
    try testing.expectEqual(model.CodexKind.result, entry.kind);
    try testing.expectEqualStrings("sabaoth", entry.agent);
    try testing.expectEqualStrings("sabaoth", entry.archon);
    try testing.expect(contains(entry.text, "issuecomment-1"));
    const mail = (try systemMail(o)).?;
    try testing.expectEqualStrings("sabaoth", mail.to);
    try testing.expect(contains(mail.text, comment_summary));
    try testing.expect(contains(mail.text, "issuecomment-1"));
    try testing.expectEqual(@as(usize, 1), countTag(o.effects, .notify_mail));
    try testing.expectEqual(@as(usize, 1), countTag(o.effects, .refresh_codex));
    // done is final.
    try f.no(.system, .{ .approval_progress = .{ .request = seq, .to = .running } }, .bad_state);

    // A failure with nothing on stderr is still recorded, with its Codex line and mail.
    const other = requestSeq(try f.ok(by_sabaoth, commentRequest(.free)));
    const failed = try progress(&f, other, .failed, "", null);
    try testing.expectEqual(model.ApprovalStatus.failed, statusOf(&f, other));
    try testing.expectEqual(@as(usize, 1), countEvents(failed.events, .codex_added));
    try testing.expect(contains((try systemMail(failed)).?.text, "failed"));

    // A merge: waiting to running runs nothing (the poller merges), a refusal that leaves the
    // PR open waits again, and a merge queue is followed to the end.
    const m = try waitingMerge(&f, null);
    const run = try progress(&f, m, .running, null, null);
    try testing.expectEqual(@as(usize, 0), countTag(run.effects, .run_approval));
    try testing.expect(try systemMail(run) == null);
    const refused = try progress(&f, m, .waiting, "the head branch is not up to date with the base branch", null);
    try testing.expectEqual(model.ApprovalStatus.waiting, statusOf(&f, m));
    try testing.expect(try systemMail(refused) != null);
    _ = try progress(&f, m, .running, null, null);
    const queued = try progress(&f, m, .queued, null, null);
    try testing.expect(contains((try systemMail(queued)).?.text, "merge queue"));
    const left = try progress(&f, m, .waiting, "removed from the merge queue", null);
    try testing.expect(contains((try systemMail(left)).?.text, "merge queue"));
    try f.no(.system, .{ .approval_progress = .{ .request = m, .to = .failed } }, .bad_state);
    _ = try progress(&f, m, .queued, null, null);
    const merged = try progress(&f, m, .done, head1, null);
    try testing.expect(contains((try systemMail(merged)).?.text, "3f2a9c1"));
    try testing.expectEqual(model.ApprovalStatus.done, statusOf(&f, m));

    // The poller sees a waiting merge's PR closed.
    const c = try waitingMerge(&f, null);
    const cancelled = try progress(&f, c, .cancelled, "the pull request was closed", null);
    try testing.expect(contains((try systemMail(cancelled)).?.text, "the pull request was closed"));
}

test "a new head reopens an ask" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    const first = try f.ok(by_sabaoth, mergeRequest(.approve));
    const seq = requestSeq(first);
    _ = try f.ok(.user, .{ .approval_decide = .{ .ask = askSeq(first), .approve = true, .conditions = &[_]model.Condition{ .ci, .mergeable }, .note = "Squash is fine." } });
    try f.no(.system, .{ .approval_progress = .{ .request = seq, .to = .pending } }, .bad_input);
    const commits = "9be01d4 Fix flaky upload test\nc41a7f2 Bump retry limit to 5\n+6 −2 in 2 files";
    const o = try progress(&f, seq, .pending, commits, head2);
    const m = o.events[0].ev.approval_moved;
    try testing.expectEqual(model.ApprovalStatus.pending, m.to);
    try testing.expectEqualStrings(head2, m.head.?);
    try testing.expectEqualStrings(commits, m.detail.?);
    const k = o.events[1].ev.ask_opened;
    try testing.expectEqual(model.AskKind.approval, k.kind);
    try testing.expectEqualStrings("sabaoth", k.agent);
    try testing.expectEqual(seq, k.request.?);
    try testing.expectEqualStrings("acme/widgets #12: new commits since you approved (3f2a9c1..9be01d4). Approve the new head?", k.text);
    const mail = (try systemMail(o)).?;
    try testing.expect(contains(mail.text, "3f2a9c1..9be01d4"));
    const r = f.st.requestBySeq(seq).?;
    try testing.expectEqual(model.ApprovalStatus.pending, r.status);
    try testing.expectEqualStrings(head2, r.head.?);
    try testing.expectEqual(o.events[1].seq, r.ask.?);
    try testing.expectEqual(model.AgentState.working, f.st.get("sabaoth").?.state);

    // Approving the new head keeps the conditions and the note the user gave the first time.
    const d = try f.ok(.user, .{ .approval_decide = .{ .ask = o.events[1].seq, .approve = true } });
    try testing.expectEqual(model.ApprovalStatus.waiting, moved(d).to);
    try testing.expectEqualStrings("Squash is fine.", d.events[1].ev.approval_decided.note.?);
    try testing.expectEqualSlices(model.Condition, &[_]model.Condition{ .ci, .mergeable }, f.st.requestBySeq(seq).?.conditions);
    try testing.expectEqualStrings("Squash is fine.", f.st.requestBySeq(seq).?.note.?);
    try testing.expect(contains((try systemMail(d)).?.text, "9be01d4"));
    // A note given with the new approval replaces it.
    const p2 = try progress(&f, seq, .pending, "c41a7f2 Bump retry limit to 5", head1);
    _ = try f.ok(.user, .{ .approval_decide = .{ .ask = askSeq(p2), .approve = true, .note = "Rebase is fine too." } });
    try testing.expectEqualStrings("Rebase is fine too.", f.st.requestBySeq(seq).?.note.?);
}

test "ci_failed mails once per head" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    const seq = try waitingMerge(&f, null);
    const first = try progress(&f, seq, .waiting, "ci_failed", head1);
    try testing.expectEqualStrings("ci_failed", moved(first).detail.?);
    try testing.expectEqualStrings("CI failed on acme/widgets #12 at 3f2a9c1; the approval stands until a new push.", (try systemMail(first)).?.text);
    try testing.expectEqual(@as(usize, 1), countTag(first.effects, .notify_mail));
    try testing.expectEqualStrings(head1, f.st.requestBySeq(seq).?.ci_mailed_head.?);
    try testing.expectEqual(model.ApprovalStatus.waiting, statusOf(&f, seq));

    // The same head again: accepted, and nothing happens.
    const again = try progress(&f, seq, .waiting, "ci_failed", head1);
    try testing.expectEqual(@as(usize, 0), again.events.len);
    try testing.expectEqual(@as(usize, 0), again.effects.len);
    // Waiting to waiting is only for a failed CI run.
    try f.no(.system, .{ .approval_progress = .{ .request = seq, .to = .waiting, .detail = "still waiting", .head = head1 } }, .bad_state);

    // A new head, approved again, mails on its own failure.
    const p = try progress(&f, seq, .pending, "9be01d4 Fix flaky upload test", head2);
    _ = try f.ok(.user, .{ .approval_decide = .{ .ask = askSeq(p), .approve = true } });
    const third = try progress(&f, seq, .waiting, "ci_failed", head2);
    try testing.expectEqualStrings("CI failed on acme/widgets #12 at 9be01d4; the approval stands until a new push.", (try systemMail(third)).?.text);
}

test "unknown opens an alert" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    const seq = requestSeq(try f.ok(by_sabaoth, commentRequest(.free)));
    const o = try progress(&f, seq, .unknown, null, null);
    try testing.expectEqual(model.ApprovalStatus.unknown, o.events[0].ev.approval_moved.to);
    const k = o.events[1].ev.ask_opened;
    try testing.expectEqual(model.AskKind.alert, k.kind);
    try testing.expectEqualStrings("sabaoth", k.archon);
    try testing.expectEqual(seq, k.request.?);
    const want = try std.fmt.allocPrint(try f.arena(), "Pleroma stopped while it was running request {d} ({s}). Check whether it happened.", .{ seq, comment_summary });
    try testing.expectEqualStrings(want, k.text);
    try testing.expect(contains((try systemMail(o)).?.text, comment_summary));
    try testing.expectEqual(model.ApprovalStatus.unknown, statusOf(&f, seq));
    const alert = o.events[1].seq;

    // The Archon's own alert is resolved when it comes back from lost; the request's isn't.
    _ = try f.ok(.system, .{ .gone = .{ .agent = "sabaoth" } });
    try testing.expectEqual(model.AgentState.lost, f.st.get("sabaoth").?.state);
    _ = try f.ok(by_sabaoth, .{ .set_state = .{ .state = .working } });
    try testing.expectEqual(model.AgentState.working, f.st.get("sabaoth").?.state);
    var own_alerts: usize = 0;
    for (try f.st.openAsks(try f.arena())) |a| {
        if (a.kind == .alert) own_alerts += 1;
    }
    try testing.expectEqual(@as(usize, 1), own_alerts);
    try testing.expect(f.st.askBySeq(alert).?.closed == null);

    // It is no approval ask: deciding by it is refused, and the user dismisses it.
    try f.no(.user, .{ .approval_decide = .{ .ask = alert, .approve = true } }, .bad_input);
    _ = try f.ok(.user, .{ .dismiss = .{ .ask = alert } });
    try testing.expectEqual(model.AskClose.dismissed, f.st.askBySeq(alert).?.closed.?);
}

test "retire withdraws and cancels" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    const pending = try f.ok(by_sabaoth, commentRequest(.approve));
    const waiting = try waitingMerge(&f, null);
    const queued = try waitingMerge(&f, null);
    _ = try progress(&f, queued, .running, null, null);
    _ = try progress(&f, queued, .queued, null, null);
    const running = requestSeq(try f.ok(by_sabaoth, commentRequest(.free)));
    const o = try f.ok(.user, .{ .retire = .{ .archon = "Sabaoth" } });
    try testing.expectEqual(model.ApprovalStatus.withdrawn, statusOf(&f, requestSeq(pending)));
    try testing.expectEqual(model.ApprovalStatus.cancelled, statusOf(&f, waiting));
    try testing.expectEqualStrings("its Archon retired", f.st.requestBySeq(waiting).?.detail.?);
    // A queued merge is GitHub's: the poller still follows it to its end.
    try testing.expectEqual(model.ApprovalStatus.queued, statusOf(&f, queued));
    try testing.expectEqual(model.ApprovalStatus.running, statusOf(&f, running));
    try testing.expectEqual(model.AskClose.withdrawn, f.st.askBySeq(askSeq(pending)).?.closed.?);
    try testing.expectEqual(model.AgentState.retired, f.st.get("sabaoth").?.state);
    // The requests end before the asks close.
    var last_moved: usize = 0;
    var first_closed: usize = o.events.len;
    for (o.events, 0..) |l, i| {
        if (l.ev == .approval_moved) last_moved = i;
        if (l.ev == .ask_closed and first_closed == o.events.len) first_closed = i;
    }
    try testing.expectEqual(@as(usize, 2), countEvents(o.events, .approval_moved));
    try testing.expect(last_moved < first_closed);
    _ = try progress(&f, queued, .done, head1, null);
    try testing.expectEqual(model.ApprovalStatus.done, statusOf(&f, queued));
}

test "the open-request cap" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    var first: u64 = 0;
    for (0..20) |i| {
        const seq = requestSeq(try f.ok(by_sabaoth, if (i % 2 == 0) commentRequest(.free) else mergeRequest(.approve)));
        if (i == 0) first = seq;
    }
    const r = try f.refusal(by_sabaoth, commentRequest(.free), .limit);
    try testing.expect(contains(r.message, "limit 20"));
    // A finished request makes room.
    _ = try progress(&f, first, .done, "https://github.com/acme/widgets/pull/12#issuecomment-1", null);
    _ = try f.ok(by_sabaoth, commentRequest(.free));
    try f.no(by_sabaoth, commentRequest(.free), .limit);
    // Another Archon has its own count.
    _ = try f.summon("Iao");
    _ = try f.ok(.{ .agent = "iao" }, commentRequest(.free));
}

test "withdraw and revoke" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    _ = try f.summon("Iao");
    _ = try f.spawn("sabaoth", "fix-auth", .claude);
    const p = try f.ok(by_sabaoth, commentRequest(.approve));
    const seq = requestSeq(p);
    try f.no(.{ .agent = "iao" }, .{ .approval_withdraw = .{ .request = seq } }, .forbidden);
    try f.no(.{ .agent = "sabaoth/fix-auth" }, .{ .approval_withdraw = .{ .request = seq } }, .forbidden);
    try f.no(.system, .{ .approval_withdraw = .{ .request = seq } }, .forbidden);
    try f.no(by_sabaoth, .{ .approval_withdraw = .{ .request = 999 } }, .bad_input);
    // The Archon withdraws its own: the ask closes, and no mail.
    const w = try f.ok(by_sabaoth, .{ .approval_withdraw = .{ .request = seq } });
    try testing.expectEqual(@as(usize, 2), w.events.len);
    try testing.expectEqual(askSeq(p), w.events[0].ev.ask_closed.ask);
    try testing.expectEqual(model.AskClose.withdrawn, w.events[0].ev.ask_closed.how);
    try testing.expectEqual(model.ApprovalStatus.withdrawn, w.events[1].ev.approval_moved.to);
    try testing.expect(try systemMail(w) == null);
    try f.no(by_sabaoth, .{ .approval_withdraw = .{ .request = seq } }, .bad_state);

    // The user revokes a waiting merge: cancelled, and the Archon is told.
    const m = try waitingMerge(&f, null);
    const rv = try f.ok(.user, .{ .approval_withdraw = .{ .request = m } });
    try testing.expectEqual(@as(usize, 2), rv.events.len);
    const mv = rv.events[0].ev.approval_moved;
    try testing.expectEqual(model.ApprovalStatus.cancelled, mv.to);
    try testing.expectEqualStrings("revoked by the user", mv.detail.?);
    try testing.expect(contains((try systemMail(rv)).?.text, "revoked"));
    // The poller's late move is refused, so it doesn't merge.
    try f.no(.system, .{ .approval_progress = .{ .request = m, .to = .running } }, .bad_state);

    // The user revokes a pending request: its ask closes, and the Archon is told.
    const p2 = try f.ok(by_sabaoth, commentRequest(.approve));
    const pv = try f.ok(.user, .{ .approval_withdraw = .{ .request = requestSeq(p2) } });
    try testing.expectEqual(@as(usize, 3), pv.events.len);
    try testing.expectEqual(askSeq(p2), pv.events[0].ev.ask_closed.ask);
    try testing.expectEqual(model.AskClose.withdrawn, pv.events[0].ev.ask_closed.how);
    try testing.expectEqual(model.ApprovalStatus.cancelled, pv.events[1].ev.approval_moved.to);
    try testing.expectEqualStrings("revoked by the user", pv.events[1].ev.approval_moved.detail.?);
    const pmail = (try systemMail(pv)).?;
    try testing.expectEqualStrings("sabaoth", pmail.to);
    try testing.expect(contains(pmail.text, "revoked"));
    try testing.expectEqual(@as(usize, 1), countTag(pv.effects, .notify_mail));

    // A running request can't be withdrawn.
    const run = requestSeq(try f.ok(by_sabaoth, commentRequest(.free)));
    try f.no(by_sabaoth, .{ .approval_withdraw = .{ .request = run } }, .bad_state);
    try f.no(.user, .{ .approval_withdraw = .{ .request = run } }, .bad_state);

    // The Archon can't withdraw a merge in GitHub's merge queue: it is dequeued there.
    const q = try waitingMerge(&f, null);
    _ = try progress(&f, q, .running, null, null);
    _ = try progress(&f, q, .queued, null, null);
    const qa = try f.refusal(by_sabaoth, .{ .approval_withdraw = .{ .request = q } }, .bad_state);
    try testing.expectEqualStrings("acme/widgets #12 is in GitHub's merge queue; remove it there.", qa.message);
    // The user can revoke it: Pleroma stops following it, and the Archon is told where it may be.
    const qu = try f.ok(.user, .{ .approval_withdraw = .{ .request = q } });
    const qm = qu.events[0].ev.approval_moved;
    try testing.expectEqual(model.ApprovalStatus.cancelled, qm.to);
    try testing.expectEqualStrings("no longer followed by Pleroma; if it is still in GitHub's merge queue, remove it there", qm.detail.?);
    try testing.expect(contains((try systemMail(qu)).?.text, "remove it there"));
    try testing.expectEqual(model.ApprovalStatus.cancelled, statusOf(&f, q));
    // The poller's late move is refused.
    try f.no(.system, .{ .approval_progress = .{ .request = q, .to = .done } }, .bad_state);
}

test "a system move can't change the approved head" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    const seq = try waitingMerge(&f, null);
    // A foreign head is refused on every move but pending, and the approved head stays.
    try f.no(.system, .{ .approval_progress = .{ .request = seq, .to = .running, .head = head2 } }, .bad_state);
    try f.no(.system, .{ .approval_progress = .{ .request = seq, .to = .waiting, .detail = "ci_failed", .head = head2 } }, .bad_state);
    _ = try progress(&f, seq, .running, null, null);
    try f.no(.system, .{ .approval_progress = .{ .request = seq, .to = .waiting, .detail = "the base branch policy prohibits the merge", .head = head2 } }, .bad_state);
    try f.no(.system, .{ .approval_progress = .{ .request = seq, .to = .done, .detail = head2, .head = head2 } }, .bad_state);
    try testing.expectEqualStrings(head1, f.st.requestBySeq(seq).?.head.?);
    try testing.expectEqual(model.ApprovalStatus.running, statusOf(&f, seq));
    // The approved head itself is accepted, and not written again.
    const o = try progress(&f, seq, .waiting, null, head1);
    try testing.expect(moved(o).head == null);
    try testing.expectEqualStrings(head1, f.st.requestBySeq(seq).?.head.?);
    // A failed CI run on the approved head is recorded with it.
    const ci = try progress(&f, seq, .waiting, "ci_failed", head1);
    try testing.expectEqualStrings(head1, moved(ci).head.?);
}

test "GitHub's refusal of a merge mails the Archon each time" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    const seq = try waitingMerge(&f, null);
    for (0..2) |_| {
        _ = try progress(&f, seq, .running, null, null);
        const o = try progress(&f, seq, .waiting, "the head branch is not up to date with the base branch", null);
        try testing.expectEqualStrings("GitHub refused the merge of acme/widgets #12: the head branch is not up to date with the base branch. The approval stands.", (try systemMail(o)).?.text);
        try testing.expectEqual(@as(usize, 1), countTag(o.effects, .notify_mail));
        try testing.expectEqual(model.ApprovalStatus.waiting, statusOf(&f, seq));
    }
    // A merge recovered at boot (no detail) waits again without mail.
    _ = try progress(&f, seq, .running, null, null);
    const boot = try progress(&f, seq, .waiting, null, null);
    try testing.expect(try systemMail(boot) == null);
}

test "a retired Archon's merge doesn't wait or ask again" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    const running = try waitingMerge(&f, null);
    _ = try progress(&f, running, .running, null, null);
    const queued = try waitingMerge(&f, null);
    _ = try progress(&f, queued, .running, null, null);
    _ = try progress(&f, queued, .queued, null, null);
    const later = try waitingMerge(&f, null);
    _ = try progress(&f, later, .running, null, null);
    _ = try f.ok(.user, .{ .retire = .{ .archon = "Sabaoth" } });
    try testing.expectEqual(model.ApprovalStatus.running, statusOf(&f, running));
    try testing.expectEqual(model.ApprovalStatus.queued, statusOf(&f, queued));

    // A refused merge, and one taken out of the queue, are cancelled instead of waiting.
    for ([_]u64{ running, queued }) |seq| {
        const o = try progress(&f, seq, .waiting, "the head branch is not up to date with the base branch", null);
        try testing.expectEqual(@as(usize, 1), o.events.len);
        const m = o.events[0].ev.approval_moved;
        try testing.expectEqual(model.ApprovalStatus.cancelled, m.to);
        try testing.expectEqualStrings("its Archon retired", m.detail.?);
        try testing.expectEqual(model.ApprovalStatus.cancelled, statusOf(&f, seq));
    }
    // A new head opens no ask: cancelled too.
    try f.raw(.{ .approval_moved = .{ .request = later, .to = .waiting } });
    const p = try progress(&f, later, .pending, "9be01d4 Fix flaky upload test", head2);
    try testing.expectEqual(@as(usize, 1), p.events.len);
    try testing.expectEqual(model.ApprovalStatus.cancelled, p.events[0].ev.approval_moved.to);
    try testing.expectEqualStrings("its Archon retired", p.events[0].ev.approval_moved.detail.?);
    try testing.expectEqual(@as(usize, 0), countEvents(p.events, .ask_opened));
    try testing.expectEqualStrings(head1, f.st.requestBySeq(later).?.head.?);
}

test "clearPreflightOwned drops what only preflight sets, and keeps the rest" {
    var c = mergeRequest(.free);
    c.approval_request.refused = "nope";
    core.clearPreflightOwned(&c.approval_request);
    const q = c.approval_request;
    try testing.expectEqual(@as(?model.ApprovalRule, null), q.rule);
    try testing.expectEqual(@as(?[]const u8, null), q.login);
    try testing.expectEqual(@as(?[]const u8, null), q.head);
    try testing.expectEqual(@as(usize, 0), q.conditions.len);
    try testing.expectEqualStrings("", q.summary);
    try testing.expectEqualStrings("", q.display);
    try testing.expectEqual(@as(?[]const u8, null), q.refused);
    try testing.expectEqual(model.ApprovalKind.merge, q.kind);
    try testing.expectEqualStrings("acme/widgets", q.repo);
    try testing.expectEqualStrings(merge_action, q.action);
}

// ---- final review fixes (core) ------------------------------------------------------

test "a pending merge whose PR merges or closes while the user is asked ends, and its ask closes" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    const first = try f.ok(by_sabaoth, mergeRequest(.approve));
    const closed_seq = requestSeq(first);
    const closed_ask = askSeq(first);
    const closed = try progress(&f, closed_seq, .cancelled, "the pull request was closed", null);
    try testing.expectEqual(model.ApprovalStatus.cancelled, statusOf(&f, closed_seq));
    try testing.expectEqual(model.AskClose.withdrawn, f.st.askBySeq(closed_ask).?.closed.?);
    try testing.expect(f.st.requestBySeq(closed_seq).?.ask == null);
    try testing.expect(contains((try systemMail(closed)).?.text, "the pull request was closed"));

    const second = try f.ok(by_sabaoth, mergeRequest(.approve));
    const merged_seq = requestSeq(second);
    const merged = try progress(&f, merged_seq, .done, "merged on GitHub, not by Pleroma, while the user was asked (head 3f2a9c1)", null);
    try testing.expectEqual(model.ApprovalStatus.done, statusOf(&f, merged_seq));
    try testing.expectEqual(model.AskClose.withdrawn, f.st.askBySeq(askSeq(second)).?.closed.?);
    try testing.expect(contains((try systemMail(merged)).?.text, "not by Pleroma"));
    // Deciding it afterwards is refused: there is nothing to decide.
    try f.no(.user, .{ .approval_decide = .{ .request = merged_seq, .approve = true } }, .bad_state);

    // Only a merge is polled while pending: a comment's request can't be ended this way.
    const comment = requestSeq(try f.ok(by_sabaoth, commentRequest(.approve)));
    try f.no(.system, .{ .approval_progress = .{ .request = comment, .to = .cancelled, .detail = "x" } }, .bad_state);
    try f.no(.system, .{ .approval_progress = .{ .request = comment, .to = .done } }, .bad_state);
}

test "an unknown outcome with a detail says why, not that Pleroma stopped" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    const seq = requestSeq(try f.ok(by_sabaoth, commentRequest(.free)));
    const why = "gh didn't finish within 120 s and was stopped, so it may or may not have happened";
    const o = try progress(&f, seq, .unknown, why, null);
    try testing.expectEqual(model.ApprovalStatus.unknown, statusOf(&f, seq));
    const k = o.events[1].ev.ask_opened;
    try testing.expectEqual(model.AskKind.alert, k.kind);
    const want = try std.fmt.allocPrint(try f.arena(), "Pleroma can't tell whether request {d} ({s}) happened: {s}. Check whether it did.", .{ seq, comment_summary, why });
    try testing.expectEqualStrings(want, k.text);
    const mail = (try systemMail(o)).?.text;
    try testing.expect(contains(mail, why));
    try testing.expect(!contains(mail, "Pleroma stopped"));
}

test "a new base asks the user again about the same head, and the new base is kept" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    const seq = try waitingMerge(&f, null);
    const detail = "the PR's base changed from main to release/2";
    // Only a move to pending takes a base.
    try f.no(.system, .{ .approval_progress = .{ .request = seq, .to = .waiting, .detail = "ci_failed", .head = head1, .base = "release/2" } }, .bad_input);
    try f.no(.system, .{ .approval_progress = .{ .request = seq, .to = .pending, .detail = detail, .head = head1, .base = "" } }, .bad_input);
    const o = try f.ok(.system, .{ .approval_progress = .{ .request = seq, .to = .pending, .detail = detail, .head = head1, .base = "release/2" } });
    const m = moved(o);
    try testing.expectEqual(model.ApprovalStatus.pending, m.to);
    try testing.expectEqualStrings("release/2", m.base.?);
    try testing.expectEqualStrings(head1, m.head.?);
    const k = o.events[1].ev.ask_opened;
    try testing.expectEqualStrings("acme/widgets #12: the PR's base changed from main to release/2. Approve it again?", k.text);
    const mail = (try systemMail(o)).?.text;
    try testing.expect(contains(mail, detail));
    try testing.expect(contains(mail, "approval is spent"));
    try testing.expect(!contains(mail, "new commits"));
    const r = f.st.requestBySeq(seq).?;
    try testing.expectEqualStrings("release/2", r.base.?);
    try testing.expectEqualStrings(head1, r.head.?);
    // Approved again: it waits on its conditions, with the new base kept.
    _ = try f.ok(.user, .{ .approval_decide = .{ .ask = askSeq(o), .approve = true } });
    try testing.expectEqual(model.ApprovalStatus.waiting, statusOf(&f, seq));
    try testing.expectEqualStrings("release/2", f.st.requestBySeq(seq).?.base.?);
}

test "Horos on a custom harness (agy): created with harness, working marks review_taken, and same-model check compares harnesses" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    _ = try f.summon("Sabaoth");
    _ = try f.ok(.{ .agent = "sabaoth" }, .{ .spawn = .{
        .slug = "prot",
        .agent = .custom,
        .harness = "proteus",
        .cwd = "C:\\w\\prot",
        .review = true,
        .base = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    } });
    _ = try f.ok(.{ .agent = "sabaoth/prot" }, .{ .done = .{ .summary = "ready" } });
    _ = try f.ok(.system, .{ .packet_written = .{
        .agent = "sabaoth/prot",
        .round = 1,
        .aeon_home = horos_home,
        .fingerprint = "fp1",
        .author_dir = true,
        .aeon_agent = .custom,
        .aeon_harness = "agy",
    } });
    const h = f.st.get("horos").?;
    try testing.expectEqual(model.AgentKind.custom, h.kind);
    try testing.expectEqualStrings("agy", h.harness.?);
    try testing.expectEqualStrings("sabaoth/prot", h.aeon.?.reviewing.?);
    try testing.expect(!h.aeon.?.taken);

    // Rex reporting working marks review_taken for a custom Aeon so the 90 s stall tick doesn't relaunch him.
    _ = try f.ok(.system, .{ .program_status = .{ .agent = "horos", .status = status(.working) } });
    try testing.expect(f.st.get("horos").?.aeon.?.taken);
    f.now += (model.Limits{}).review_stall_ms + 1;
    const t = try f.ok(.system, .tick);
    try testing.expectEqual(@as(usize, 0), t.events.len);

    // Verdict on a proteus Familiar by agy Horos is NOT a same-model review.
    const v = try f.ok(.{ .agent = "horos" }, .{ .verdict = .{ .verdict = .pass, .fingerprint = "fp1" } });
    const m = blk: {
        for (v.events) |line| if (line.ev == .mail_sent) break :blk line.ev.mail_sent.text;
        return error.TestExpectedMail;
    };
    try testing.expect(contains(m, "passed Horos's review"));
    try testing.expect(!contains(m, "same-model review"));

    // Verdict on an agy Familiar by agy Horos IS a same-model review.
    _ = try f.ok(.{ .agent = "sabaoth" }, .{ .spawn = .{
        .slug = "agyfam",
        .agent = .custom,
        .harness = "agy",
        .cwd = "C:\\w\\agyfam",
        .review = true,
        .base = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    } });
    _ = try f.ok(.{ .agent = "sabaoth/agyfam" }, .{ .done = .{ .summary = "ready2" } });
    _ = try f.ok(.system, .{ .packet_written = .{
        .agent = "sabaoth/agyfam",
        .round = 1,
        .aeon_home = horos_home,
        .fingerprint = "fp2",
        .author_dir = true,
        .aeon_agent = .custom,
        .aeon_harness = "agy",
    } });
    const v2 = try f.ok(.{ .agent = "horos" }, .{ .verdict = .{ .verdict = .pass, .fingerprint = "fp2" } });
    const m2 = blk: {
        for (v2.events) |line| if (line.ev == .mail_sent) break :blk line.ev.mail_sent.text;
        return error.TestExpectedMail;
    };
    try testing.expect(contains(m2, "same-model review"));
}
