const std = @import("std");
const testing = std.testing;
const event = @import("event.zig");
const identity = @import("identity.zig");
const model = @import("model.zig");
const state_mod = @import("state.zig");
const State = state_mod.State;

const t0: i64 = 1795802460000;
/// SHA-256 of "abc": a valid stored token hash for fixtures.
const hash_hex = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad";

fn line(seq: u64, ts: i64, ev: event.Event) event.Line {
    return .{ .v = event.format_version, .seq = seq, .ts = ts, .ev = ev };
}

/// Applies events with consecutive seqs, at t0 + seq seconds.
const Feed = struct {
    st: *State,
    seq: u64 = 1,

    fn add(self: *Feed, ev: event.Event) !void {
        try self.st.apply(line(self.seq, t0 + @as(i64, @intCast(self.seq)) * 1000, ev));
        self.seq += 1;
    }
};

fn summon(id: []const u8, name: []const u8) event.Event {
    return .{ .archon_summoned = .{ .id = id, .name = name, .goal = "ship the login redesign", .cwd = "C:\\work\\app" } };
}

fn launched(agent: []const u8) event.Event {
    return .{ .launched = .{ .agent = agent, .token_hash = &hash_hex.*, .session_id = "s-1", .mode = .start } };
}

fn spawn(id: []const u8, archon: []const u8, slug: []const u8, kind: @import("model.zig").AgentKind) event.Event {
    return .{ .familiar_spawned = .{
        .id = id,
        .archon = archon,
        .slug = slug,
        .agent = kind,
        .cwd = "C:\\work\\app",
    } };
}

fn mail(from: []const u8, to: []const u8, text: []const u8) event.Event {
    return .{ .mail_sent = .{ .from = from, .to = to, .text = text } };
}

/// Sabaoth, launched, with fix-auth and tests (claude), both launched.
const base_events = [_]event.Event{
    summon("sabaoth", "Sabaoth"),
    launched("sabaoth"),
    spawn("sabaoth/fix-auth", "sabaoth", "fix-auth", .claude),
    launched("sabaoth/fix-auth"),
    spawn("sabaoth/tests", "sabaoth", "tests", .claude),
    launched("sabaoth/tests"),
};

fn feedBase(f: *Feed) !void {
    for (base_events) |ev| try f.add(ev);
}

fn snapshot(arena: std.mem.Allocator, st: *const State) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    try st.writeSnapshot(&aw.writer);
    return aw.written();
}

/// The base events as a log of encoded lines, each ending in sep.
fn baseLog(arena: std.mem.Allocator, count: usize, sep: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    for (base_events[0..count], 1..) |ev, seq| {
        const bytes = try event.encode(arena, line(seq, t0 + @as(i64, @intCast(seq)) * 1000, ev));
        try out.appendSlice(arena, bytes);
        try out.appendSlice(arena, sep);
    }
    return out.items;
}

test "apply builds agents that queries can see" {
    var st = State.init(testing.allocator);
    defer st.deinit();
    var f: Feed = .{ .st = &st };
    try feedBase(&f);

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fams = try st.familiarsOf(arena, "sabaoth");
    try testing.expectEqual(@as(usize, 2), fams.len);
    try testing.expectEqualStrings("sabaoth/fix-auth", fams[0].id);
    try testing.expectEqualStrings("sabaoth/tests", fams[1].id);
    try testing.expectEqual(@as(u32, 2), st.liveFamiliars("sabaoth"));
    try testing.expectEqual(@as(u32, 2), st.liveFamiliars(null));
    try testing.expectEqualStrings("sabaoth", st.activeArchon("SABAOTH").?.id);
    try testing.expectEqual(@as(usize, 3), st.agents().len);
    try testing.expectEqual(@as(u64, 7), st.nextSeq());
    try testing.expectEqual(identity.hash("abc"), st.get("sabaoth").?.token_hash.?);
}

test "apply refuses out-of-order seqs" {
    var st = State.init(testing.allocator);
    defer st.deinit();
    try testing.expectError(error.OutOfOrder, st.apply(line(2, t0, summon("sabaoth", "Sabaoth"))));
    try testing.expectEqual(@as(u64, 1), st.nextSeq());
}

test "apply checks the from state" {
    var st = State.init(testing.allocator);
    defer st.deinit();
    var f: Feed = .{ .st = &st };
    try f.add(summon("sabaoth", "Sabaoth"));
    try testing.expectError(error.BadTransition, f.add(.{ .state_changed = .{ .agent = "sabaoth", .from = .waiting, .to = .asking, .cause = .ask_opened } }));
    try testing.expectEqual(.working, st.get("sabaoth").?.state);
}

test "apply refuses unknown agents and asks" {
    var st = State.init(testing.allocator);
    defer st.deinit();
    var f: Feed = .{ .st = &st };
    try f.add(summon("sabaoth", "Sabaoth"));
    try testing.expectError(error.UnknownAgent, f.add(spawn("iao/x", "iao", "x", .claude)));
    try testing.expectError(error.DuplicateAgent, f.add(summon("sabaoth", "Sabaoth")));
    try testing.expectError(error.UnknownAsk, f.add(.{ .ask_closed = .{ .ask = 99, .how = .answered } }));
    try f.add(.{ .ask_opened = .{ .archon = "sabaoth", .agent = "sabaoth", .kind = .question, .text = "Clerk or Auth.js?" } });
    const ask_seq = f.seq - 1;
    try f.add(.{ .ask_closed = .{ .ask = ask_seq, .how = .answered, .answer = "Clerk" } });
    try testing.expectError(error.UnknownAsk, f.add(.{ .ask_closed = .{ .ask = ask_seq, .how = .answered } }));
    try testing.expectError(error.UnknownAgent, f.add(mail("sabaoth", "nobody", "hi")));
    try testing.expectError(error.UnknownAgent, f.add(mail("nobody", "sabaoth", "hi")));
    try testing.expectError(error.UnknownMail, f.add(.{ .mail_withdrawn = .{ .mail = 99 } }));
    try testing.expectError(error.BadHash, f.add(.{ .launched = .{ .agent = "sabaoth", .token_hash = "zz", .mode = .start } }));
}

test "unread follows mail_read" {
    var st = State.init(testing.allocator);
    defer st.deinit();
    var f: Feed = .{ .st = &st };
    try feedBase(&f);
    try f.add(mail("sabaoth", "sabaoth/fix-auth", "one"));
    try f.add(mail(@import("model.zig").system_sender, "sabaoth/fix-auth", "two"));
    const second = f.seq - 1;
    try f.add(mail("sabaoth", "sabaoth/fix-auth", "three"));
    try f.add(.{ .mail_read = .{ .agent = "sabaoth/fix-auth", .through = second } });

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var unread = try st.unread(arena, "sabaoth/fix-auth");
    try testing.expectEqual(@as(usize, 1), unread.len);
    try testing.expectEqualStrings("three", unread[0].text);

    try f.add(.{ .mail_read = .{ .agent = "sabaoth/fix-auth", .through = 1 } });
    unread = try st.unread(arena, "sabaoth/fix-auth");
    try testing.expectEqual(@as(usize, 1), unread.len);
    try testing.expectEqual(second, st.get("sabaoth/fix-auth").?.read_through);
    try testing.expectEqualStrings("two", st.mailBySeq(second).?.text);
}

test "openAsks lists open asks oldest first" {
    var st = State.init(testing.allocator);
    defer st.deinit();
    var f: Feed = .{ .st = &st };
    try feedBase(&f);
    try f.add(.{ .ask_opened = .{ .archon = "sabaoth", .agent = "sabaoth", .kind = .question, .text = "first", .choices = &.{ "Clerk", "Auth.js" } } });
    const first = f.seq - 1;
    try f.add(.{ .ask_opened = .{ .archon = "sabaoth", .agent = "sabaoth/tests", .kind = .prompt, .text = "second" } });
    try f.add(.{ .ask_opened = .{ .archon = "sabaoth", .agent = "sabaoth", .kind = .alert, .text = "third" } });
    const third = f.seq - 1;
    try f.add(.{ .ask_closed = .{ .ask = first, .how = .answered, .answer = "Clerk" } });

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const open = try st.openAsks(arena_state.allocator());
    try testing.expectEqual(@as(usize, 2), open.len);
    try testing.expectEqualStrings("second", open[0].text);
    try testing.expectEqualStrings("third", open[1].text);
    try testing.expectEqual(third, open[1].seq);
    const closed = st.askBySeq(first).?;
    try testing.expectEqual(@as(?@import("model.zig").AskClose, .answered), closed.closed);
    try testing.expectEqualStrings("Clerk", closed.answer.?);
    try testing.expectEqualStrings("Auth.js", closed.choices[1]);
}

test "codexOf collects one Archon's tree" {
    var st = State.init(testing.allocator);
    defer st.deinit();
    var f: Feed = .{ .st = &st };
    try feedBase(&f);
    try f.add(summon("iao", "Iao"));
    try f.add(.{ .codex_added = .{ .agent = "sabaoth", .archon = "sabaoth", .kind = .decision, .text = "keep the session" } });
    try f.add(.{ .codex_added = .{ .agent = "sabaoth/fix-auth", .archon = "sabaoth", .kind = .result, .text = "migrated" } });
    try f.add(.{ .codex_added = .{ .agent = "iao", .archon = "iao", .kind = .note, .text = "elsewhere" } });

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tree = try st.codexOf(arena, "sabaoth");
    try testing.expectEqual(@as(usize, 2), tree.len);
    try testing.expectEqualStrings("keep the session", tree[0].text);
    try testing.expectEqualStrings("migrated", tree[1].text);
    const own = try st.codexOfAgent(arena, "sabaoth/fix-auth");
    try testing.expectEqual(@as(usize, 1), own.len);
    try testing.expectEqual(.result, own[0].kind);
}

test "generationFor counts earlier Archons" {
    var st = State.init(testing.allocator);
    defer st.deinit();
    var f: Feed = .{ .st = &st };
    try testing.expectEqual(@as(u32, 1), st.generationFor("Sabaoth"));
    try f.add(summon("sabaoth", "Sabaoth"));
    try f.add(.{ .state_changed = .{ .agent = "sabaoth", .from = .working, .to = .retired, .cause = .retire } });
    try testing.expectEqual(@as(u32, 2), st.generationFor("Sabaoth"));
    try testing.expectEqual(@as(u32, 2), st.generationFor("sabaoth"));
    try testing.expect(st.activeArchon("Sabaoth") == null);
    try testing.expect(st.activeArchon("sabaoth") == null);
}

test "state owns its strings" {
    var st = State.init(testing.allocator);
    defer st.deinit();
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();

    const events = base_events ++ [_]event.Event{mail("sabaoth", "sabaoth/fix-auth", "hello 📬")};
    for (events, 1..) |ev, seq| {
        const bytes = try event.encode(testing.allocator, line(seq, t0, ev));
        defer testing.allocator.free(bytes);
        const decoded = try event.decode(scratch.allocator(), bytes);
        try st.apply(decoded);
        @memset(bytes, 'Z');
        _ = scratch.reset(.free_all);
    }
    const s = st.get("sabaoth").?;
    try testing.expectEqualStrings("sabaoth", s.id);
    try testing.expectEqualStrings("Sabaoth", s.name);
    try testing.expectEqualStrings("C:\\work\\app", s.cwd);
    try testing.expectEqualStrings("ship the login redesign", s.goal.?);
    try testing.expectEqualStrings("s-1", s.session_id.?);
    const t = st.get("sabaoth/tests").?;
    try testing.expectEqualStrings("tests", t.name);
    try testing.expectEqualStrings("sabaoth", t.archon.?);
    try testing.expectEqualStrings("hello 📬", st.mailBySeq(7).?.text);
    try testing.expectEqualStrings("sabaoth/fix-auth", st.mailBySeq(7).?.to);
}

test "replay skips a torn last line" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const good = try baseLog(arena, 3, "\n");
    const fourth = try event.encode(arena, line(4, t0, base_events[3]));
    const log = try std.mem.concat(arena, u8, &.{ good, fourth[0 .. fourth.len / 2] });

    var st = State.init(testing.allocator);
    defer st.deinit();
    var diag: state_mod.ReplayDiag = .{};
    try st.replay(log, &diag);
    try testing.expectEqual(@as(usize, 3), diag.lines);
    try testing.expect(diag.torn_tail);
    try testing.expect(!diag.needs_newline);
    try testing.expectEqual(good.len, diag.valid_bytes);

    var ref = State.init(testing.allocator);
    defer ref.deinit();
    var f: Feed = .{ .st = &ref };
    for (base_events[0..3]) |ev| try f.add(ev);
    // Feed stamps t0 + seq s; baseLog does the same, so the snapshots compare equal.
    try testing.expectEqualStrings(try snapshot(arena, &ref), try snapshot(arena, &st));
}

test "replay of a log that is only a torn line" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const first = try event.encode(arena, line(1, t0, base_events[0]));
    var st = State.init(testing.allocator);
    defer st.deinit();
    var diag: state_mod.ReplayDiag = .{};
    try st.replay(first[0 .. first.len / 2], &diag);
    try testing.expectEqual(@as(usize, 0), diag.lines);
    try testing.expect(diag.torn_tail);
    try testing.expectEqual(@as(usize, 0), diag.valid_bytes);
    try testing.expectEqual(@as(u64, 1), st.nextSeq());
}

test "replay applies a last line without a newline" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const full = try baseLog(arena, 3, "\n");
    const log = full[0 .. full.len - 1];
    var st = State.init(testing.allocator);
    defer st.deinit();
    var diag: state_mod.ReplayDiag = .{};
    try st.replay(log, &diag);
    try testing.expectEqual(@as(usize, 3), diag.lines);
    try testing.expect(diag.needs_newline);
    try testing.expect(!diag.torn_tail);
    try testing.expectEqual(log.len, diag.valid_bytes);
}

test "unread skips withdrawn mail" {
    var st = State.init(testing.allocator);
    defer st.deinit();
    var f: Feed = .{ .st = &st };
    try feedBase(&f);
    try f.add(.{ .mail_sent = .{ .from = "pleroma", .to = "sabaoth/fix-auth", .text = "stop", .instruction = true } });
    const first = f.seq - 1;
    try f.add(mail("sabaoth", "sabaoth/fix-auth", "real"));
    try f.add(.{ .mail_withdrawn = .{ .mail = first } });

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const unread = try st.unread(arena_state.allocator(), "sabaoth/fix-auth");
    try testing.expectEqual(@as(usize, 1), unread.len);
    try testing.expectEqualStrings("real", unread[0].text);
    try testing.expect(st.mailBySeq(first).?.withdrawn);
    try testing.expect(st.mailBySeq(first).?.instruction);
}

test "agentByBlock finds an agent from its pane" {
    var st = State.init(testing.allocator);
    defer st.deinit();
    var f: Feed = .{ .st = &st };
    try feedBase(&f);
    try testing.expect(st.agentByBlock("block:3") == null);
    try f.add(.{ .rex_bound = .{ .agent = "sabaoth/fix-auth", .session_id = "session:1", .window_id = "window:2", .block_id = "block:3" } });
    try testing.expectEqualStrings("sabaoth/fix-auth", st.agentByBlock("block:3").?.id);
    try f.add(.{ .rex_bound = .{ .agent = "sabaoth/fix-auth", .session_id = "session:1", .window_id = "window:2", .block_id = "block:4" } });
    try testing.expect(st.agentByBlock("block:3") == null);
    try testing.expectEqualStrings("sabaoth/fix-auth", st.agentByBlock("block:4").?.id);
    try testing.expectEqualStrings("window:2", st.get("sabaoth/fix-auth").?.rex_window.?);
}

test "a launch clears the agent's Rex ids" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const evs = base_events ++ [_]event.Event{
        .{ .rex_bound = .{ .agent = "sabaoth/fix-auth", .session_id = "session:1", .window_id = "window:2", .block_id = "block:3" } },
        launched("sabaoth/fix-auth"),
    };
    var log_bytes: std.ArrayList(u8) = .empty;
    var st = State.init(testing.allocator);
    defer st.deinit();
    for (evs, 1..) |ev, seq| {
        const l = line(seq, t0 + @as(i64, @intCast(seq)) * 1000, ev);
        try st.apply(l);
        try log_bytes.appendSlice(arena, try event.encode(arena, l));
        try log_bytes.append(arena, '\n');
    }
    var replayed = State.init(testing.allocator);
    defer replayed.deinit();
    var diag: state_mod.ReplayDiag = .{};
    try replayed.replay(log_bytes.items, &diag);
    for ([_]*const State{ &st, &replayed }) |s| {
        const a = s.get("sabaoth/fix-auth").?;
        try testing.expect(a.rex_session == null and a.rex_window == null and a.rex_block == null);
        try testing.expect(s.agentByBlock("block:3") == null);
    }
}

test "replay stops at a corrupt line" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const l1 = try event.encode(arena, line(1, t0, base_events[0]));
    const l3 = try event.encode(arena, line(2, t0, base_events[1]));
    {
        const log = try std.mem.concat(arena, u8, &.{ l1, "\n", "{\"v\":1,\"seq\":2", "\n", l3, "\n" });
        var st = State.init(testing.allocator);
        defer st.deinit();
        var diag: state_mod.ReplayDiag = .{};
        try testing.expectError(error.CorruptLine, st.replay(log, &diag));
        try testing.expectEqual(@as(?usize, 2), diag.bad_line);
        try testing.expectEqual(@as(usize, 1), diag.lines);
    }
    {
        const log = try std.mem.concat(arena, u8, &.{ l1, "\n", "\n", "{\"v\":1,\"seq\":2", "\n", l3, "\n" });
        var st = State.init(testing.allocator);
        defer st.deinit();
        var diag: state_mod.ReplayDiag = .{};
        try testing.expectError(error.CorruptLine, st.replay(log, &diag));
        try testing.expectEqual(@as(?usize, 3), diag.bad_line);
    }
}

test "replay reports an apply error with its line" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const l1 = try event.encode(arena, line(1, t0, base_events[0]));
    const dup = try event.encode(arena, line(3, t0, base_events[1]));
    const log = try std.mem.concat(arena, u8, &.{ l1, "\n", dup, "\n" });
    var st = State.init(testing.allocator);
    defer st.deinit();
    var diag: state_mod.ReplayDiag = .{};
    try testing.expectError(error.OutOfOrder, st.replay(log, &diag));
    try testing.expectEqual(@as(?usize, 2), diag.bad_line);
}

test "replay refuses a newer format" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const l1 = try event.encode(arena, line(1, t0, base_events[0]));
    const newer = try std.mem.replaceOwned(u8, arena, l1, "\"v\":1", "\"v\":2");
    const log = try std.mem.concat(arena, u8, &.{ newer, "\n" });
    var st = State.init(testing.allocator);
    defer st.deinit();
    var diag: state_mod.ReplayDiag = .{};
    try testing.expectError(error.UnsupportedVersion, st.replay(log, &diag));
    try testing.expectEqual(@as(?usize, 1), diag.bad_line);
}

test "replay reads CRLF" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var lf = State.init(testing.allocator);
    defer lf.deinit();
    var crlf = State.init(testing.allocator);
    defer crlf.deinit();
    var d1: state_mod.ReplayDiag = .{};
    var d2: state_mod.ReplayDiag = .{};
    try lf.replay(try baseLog(arena, base_events.len, "\n"), &d1);
    try crlf.replay(try baseLog(arena, base_events.len, "\r\n"), &d2);
    try testing.expectEqual(base_events.len, d2.lines);
    try testing.expectEqualStrings(try snapshot(arena, &lf), try snapshot(arena, &crlf));
}

test "snapshot is stable and has no token hashes" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var a = State.init(testing.allocator);
    defer a.deinit();
    var b = State.init(testing.allocator);
    defer b.deinit();
    var fa: Feed = .{ .st = &a };
    var fb: Feed = .{ .st = &b };
    try feedBase(&fa);
    try feedBase(&fb);
    const sa = try snapshot(arena, &a);
    const sb = try snapshot(arena, &b);
    try testing.expectEqualStrings(sa, sb);
    try testing.expect(std.mem.find(u8, sa, hash_hex) == null);
    try testing.expect(std.mem.find(u8, sa, "token_hash") == null);
    try testing.expect(std.mem.startsWith(u8, sa, "{\"next_seq\":7,\"agents\":["));
    try testing.expect(std.mem.find(u8, sa, "\"sabaoth/tests\"") != null);
}

test "replay refuses a complete bad last line without a newline" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const l1 = try event.encode(arena, line(1, t0, base_events[0]));
    const log = try std.mem.concat(arena, u8, &.{ l1, "\n", "{\"v\":1,\"seq\":2,\"ts\":0,\"ev\":{\"archon_exploded\":{}}}" });
    var st = State.init(testing.allocator);
    defer st.deinit();
    var diag: state_mod.ReplayDiag = .{};
    try testing.expectError(error.CorruptLine, st.replay(log, &diag));
    try testing.expectEqual(@as(?usize, 2), diag.bad_line);
    try testing.expect(!diag.torn_tail);
}

test "replay treats cuts mid-string and mid-number as torn" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const l1 = try event.encode(arena, line(1, t0, base_events[0]));
    const l2 = try event.encode(arena, line(2, t0, base_events[1]));
    for ([_]usize{ 5, 12, 20, l2.len - 3, l2.len - 1 }) |cut| {
        const log = try std.mem.concat(arena, u8, &.{ l1, "\n", l2[0..cut] });
        var st = State.init(testing.allocator);
        defer st.deinit();
        var diag: state_mod.ReplayDiag = .{};
        try st.replay(log, &diag);
        try testing.expect(diag.torn_tail);
        try testing.expectEqual(l1.len + 1, diag.valid_bytes);
    }
}


// ---- Quantum Kamea ----------------------------------------------------------

fn genesisEv(archon: []const u8) event.Event {
    return .{ .kamea_genesis = .{
        .archon = archon,
        .provenance = .anu_qrng,
        .transform = .r90,
        .samples = 1017,
        .attractor = .{ .value = 9, .z = 2.5 },
        .void = .{ .value = 1, .z = -2 },
        .power = 2.5,
        .magic_line = "row 2",
    } };
}

fn castEv(archon: []const u8, agent: []const u8, value: u8) event.Event {
    return .{ .kamea_cast = .{
        .archon = archon,
        .agent = agent,
        .mode = .cast,
        .provenance = .os_fallback,
        .samples = 1017,
        .attractor = .{ .value = value, .z = 3 },
        .void = .{ .value = 2, .z = -1.5 },
        .power = 3,
        .question = "Which store?",
        .reading_attractor = "sqlite",
        .reading_void = "postgres",
    } };
}

test "state keeps each Archon's genesis and its latest cast" {
    var st = State.init(testing.allocator);
    defer st.deinit();
    var f: Feed = .{ .st = &st };
    try feedBase(&f);
    try testing.expect(st.genesisOf("sabaoth") == null);
    try testing.expect(st.castOf("sabaoth") == null);

    var buf: [64]u8 = undefined;
    const archon = try std.fmt.bufPrint(&buf, "sabaoth", .{});
    try f.add(genesisEv(archon));
    @memset(&buf, 'x'); // the State keeps its own copy
    const g = st.genesisOf("sabaoth").?;
    try testing.expectEqual(@as(u64, 7), g.seq);
    try testing.expectEqualStrings("sabaoth", g.ev.archon);
    try testing.expectEqualStrings("row 2", g.ev.magic_line.?);

    try f.add(castEv("sabaoth", "sabaoth/fix-auth", 5));
    try f.add(castEv("sabaoth", "sabaoth", 7));
    const c = st.castOf("sabaoth").?;
    try testing.expectEqual(@as(u64, 9), c.seq);
    try testing.expectEqual(@as(u8, 7), c.ev.attractor.value);
    try testing.expectEqualStrings("sabaoth", c.ev.agent);
    try testing.expectEqualStrings("Which store?", c.ev.question.?);
}

test "a genesis for an unknown agent, a Familiar or twice is refused" {
    var st = State.init(testing.allocator);
    defer st.deinit();
    var f: Feed = .{ .st = &st };
    try feedBase(&f);
    try testing.expectError(error.UnknownAgent, st.apply(line(f.seq, t0, genesisEv("ghost"))));
    try testing.expectError(error.UnknownAgent, st.apply(line(f.seq, t0, genesisEv("sabaoth/fix-auth"))));
    try testing.expectError(error.UnknownAgent, st.apply(line(f.seq, t0, castEv("sabaoth", "ghost", 5))));
    try f.add(genesisEv("sabaoth"));
    try testing.expectError(error.DuplicateAgent, st.apply(line(f.seq, t0, genesisEv("sabaoth"))));
}

test "an events.jsonl written before the Kamea still loads" {
    // Lines exactly as Pleroma wrote them before genesis and oracle existed.
    const old_log =
        \\{"v":1,"seq":1,"ts":1795802460000,"ev":{"archon_summoned":{"id":"sabaoth","name":"Sabaoth","goal":"ship the login redesign","cwd":"C:\\work\\app"}}}
        \\{"v":1,"seq":2,"ts":1795802460000,"ev":{"launched":{"agent":"sabaoth","token_hash":"ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad","session_id":"0f8fad5b-d9cb-469f-a165-70867728950e","mode":"start"}}}
        \\{"v":1,"seq":3,"ts":1795802461000,"ev":{"codex_added":{"agent":"sabaoth","archon":"sabaoth","kind":"decision","text":"use JWT"}}}
        \\{"v":1,"seq":4,"ts":1795802462000,"ev":{"codex_added":{"agent":"sabaoth","archon":"sabaoth","kind":"result","text":"Retired: login shipped"}}}
        \\
    ;
    var st = State.init(testing.allocator);
    defer st.deinit();
    var diag: state_mod.ReplayDiag = .{};
    try st.replay(old_log, &diag);
    try testing.expectEqual(@as(usize, 4), diag.lines);
    try testing.expect(st.genesisOf("sabaoth") == null);
    try testing.expect(st.castOf("sabaoth") == null);
    try testing.expectEqual(@as(usize, 2), st.codex.items.len);

    // Its snapshot has no Kamea fields: an old state reads as it did.
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const snap = try snapshot(arena_state.allocator(), &st);
    try testing.expect(std.mem.find(u8, snap, "genesis") == null);
}

test "a replayed Kamea state equals the live one" {
    var st = State.init(testing.allocator);
    defer st.deinit();
    var f: Feed = .{ .st = &st };
    try feedBase(&f);
    try f.add(genesisEv("sabaoth"));
    try f.add(castEv("sabaoth", "sabaoth/tests", 5));

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var log: std.ArrayList(u8) = .empty;
    const evs = base_events ++ [_]event.Event{ genesisEv("sabaoth"), castEv("sabaoth", "sabaoth/tests", 5) };
    for (evs, 1..) |ev, seq| {
        try log.appendSlice(a, try event.encode(a, line(seq, t0 + @as(i64, @intCast(seq)) * 1000, ev)));
        try log.append(a, '\n');
    }
    var copy = State.init(testing.allocator);
    defer copy.deinit();
    var diag: state_mod.ReplayDiag = .{};
    try copy.replay(log.items, &diag);
    const live = try snapshot(a, &st);
    try testing.expectEqualStrings(live, try snapshot(a, &copy));
    try testing.expect(std.mem.find(u8, live, "\"genesis\"") != null);
}

fn gatedSpawn(id: []const u8, slug: []const u8) event.Event {
    return .{ .familiar_spawned = .{ .id = id, .archon = "sabaoth", .slug = slug, .agent = .claude, .cwd = "C:\\work\\gated", .verify = "zig build test", .verify_timeout_s = 600 } };
}

fn inReview(id: []const u8) event.Event {
    return .{ .state_changed = .{ .agent = id, .from = .starting, .to = .in_review, .cause = .submit } };
}

fn vfail(id: []const u8, round: u32) event.Event {
    return .{ .verify_finished = .{ .agent = id, .round = round, .exit_code = 1, .output_tail = "boom" } };
}

fn vpass(id: []const u8, round: u32) event.Event {
    return .{ .verify_finished = .{ .agent = id, .round = round, .exit_code = 0, .output_tail = "ok" } };
}

const gid = "sabaoth/gated";

/// The raw events of the "gate follows its events" test, after gatedSpawn, with the gate expected after each.
const GateStep = struct { ev: event.Event, want: state_mod.Gate };
const gate_steps = [_]GateStep{
    .{ .ev = .{ .review_submitted = .{ .agent = gid, .round = 1, .summary = "migrated" } }, .want = .{ .verify = "zig build test", .verify_timeout_s = 600, .round = 1, .summary = "migrated" } },
    .{ .ev = .{ .verify_started = .{ .agent = gid, .round = 1 } }, .want = .{ .verify = "zig build test", .verify_timeout_s = 600, .round = 1, .summary = "migrated", .verify_running = true } },
    .{ .ev = vfail(gid, 1), .want = .{ .verify = "zig build test", .verify_timeout_s = 600, .round = 1, .summary = "migrated", .verify_fails = 1 } },
    .{ .ev = .{ .verify_started = .{ .agent = gid, .round = 1 } }, .want = .{ .verify = "zig build test", .verify_timeout_s = 600, .round = 1, .summary = "migrated", .verify_running = true, .verify_fails = 1 } },
    .{ .ev = vfail(gid, 1), .want = .{ .verify = "zig build test", .verify_timeout_s = 600, .round = 1, .summary = "migrated", .verify_fails = 2 } },
    .{ .ev = .{ .review_escalated = .{ .agent = gid, .round = 1, .reason = .verify_limit } }, .want = .{ .verify = "zig build test", .verify_timeout_s = 600, .round = 1, .summary = "migrated", .verify_fails = 2, .escalated = .verify_limit } },
    .{ .ev = .{ .review_finished = .{ .agent = gid, .round = 1, .verdict = .fix, .by = "sabaoth" } }, .want = .{ .verify = "zig build test", .verify_timeout_s = 600, .round = 1, .summary = "migrated", .verify_fails = 2, .granted = true } },
    .{ .ev = .{ .review_submitted = .{ .agent = gid, .round = 2, .summary = "again" } }, .want = .{ .verify = "zig build test", .verify_timeout_s = 600, .round = 2, .summary = "again", .verify_fails = 2, .granted = true } },
    .{ .ev = .{ .verify_started = .{ .agent = gid, .round = 2 } }, .want = .{ .verify = "zig build test", .verify_timeout_s = 600, .round = 2, .summary = "again", .verify_running = true, .verify_fails = 2, .granted = true } },
    .{ .ev = vfail(gid, 2), .want = .{ .verify = "zig build test", .verify_timeout_s = 600, .round = 2, .summary = "again", .verify_fails = 3, .granted = true } },
    .{ .ev = .{ .verify_started = .{ .agent = gid, .round = 2 } }, .want = .{ .verify = "zig build test", .verify_timeout_s = 600, .round = 2, .summary = "again", .verify_running = true, .verify_fails = 3, .granted = true } },
    .{ .ev = .{ .review_cancelled = .{ .agent = gid, .round = 2, .why = .paused } }, .want = .{ .verify = "zig build test", .verify_timeout_s = 600, .round = 2, .summary = "again", .verify_fails = 3, .granted = true } },
    .{ .ev = .{ .review_submitted = .{ .agent = gid, .round = 3, .summary = "third" } }, .want = .{ .verify = "zig build test", .verify_timeout_s = 600, .round = 3, .summary = "third", .verify_fails = 3, .granted = true } },
    .{ .ev = .{ .verify_started = .{ .agent = gid, .round = 3 } }, .want = .{ .verify = "zig build test", .verify_timeout_s = 600, .round = 3, .summary = "third", .verify_running = true, .verify_fails = 3, .granted = true } },
    .{ .ev = vpass(gid, 3), .want = .{ .verify = "zig build test", .verify_timeout_s = 600, .round = 3, .summary = "third" } },
};

fn expectGate(want: state_mod.Gate, got: state_mod.Gate) !void {
    try testing.expectEqualStrings(want.verify.?, got.verify.?);
    try testing.expectEqual(want.verify_timeout_s, got.verify_timeout_s);
    try testing.expectEqual(want.round, got.round);
    try testing.expectEqual(want.verify_running, got.verify_running);
    try testing.expectEqual(want.verify_fails, got.verify_fails);
    try testing.expectEqual(want.granted, got.granted);
    try testing.expectEqual(want.escalated, got.escalated);
    if (want.summary) |w| try testing.expectEqualStrings(w, got.summary.?) else try testing.expect(got.summary == null);
}

test "the gate follows its events" {
    var st = State.init(testing.allocator);
    defer st.deinit();
    var f: Feed = .{ .st = &st };
    try feedBase(&f);
    try f.add(gatedSpawn(gid, "gated"));
    const first = st.get(gid).?.gate.?;
    try expectGate(.{ .verify = "zig build test", .verify_timeout_s = 600 }, first);
    try testing.expect(first.summary == null);
    for (gate_steps) |step| {
        try f.add(step.ev);
        try expectGate(step.want, st.get(gid).?.gate.?);
    }
}

test "a spawn line with verify but no verify_timeout_s replays with the default timeout" {
    var st = State.init(testing.allocator);
    defer st.deinit();
    var f: Feed = .{ .st = &st };
    try feedBase(&f);
    try f.add(.{ .familiar_spawned = .{ .id = gid, .archon = "sabaoth", .slug = "gated", .agent = .claude, .cwd = "C:\\work\\gated", .verify = "zig build test" } });
    try testing.expectEqual(@as(u32, 600), st.get(gid).?.gate.?.verify_timeout_s);
}

test "in_review needs a gate" {
    var st = State.init(testing.allocator);
    defer st.deinit();
    var f: Feed = .{ .st = &st };
    try feedBase(&f);
    try testing.expectError(error.BadTransition, f.add(.{ .state_changed = .{ .agent = "sabaoth/fix-auth", .from = .starting, .to = .in_review, .cause = .submit } }));
    try testing.expect(st.get("sabaoth/fix-auth").?.state != .in_review);
    try f.add(gatedSpawn(gid, "gated"));
    try f.add(inReview(gid));
    try testing.expectEqual(.in_review, st.get(gid).?.state);
}

test "only Familiars spawned with verify have a gate, and gate events need one" {
    var st = State.init(testing.allocator);
    defer st.deinit();
    var f: Feed = .{ .st = &st };
    try feedBase(&f);
    try testing.expect(st.get("sabaoth").?.gate == null);
    try testing.expect(st.get("sabaoth/fix-auth").?.gate == null);
    try testing.expectError(error.BadTransition, f.add(.{ .verify_started = .{ .agent = "sabaoth/fix-auth", .round = 1 } }));
    try testing.expectError(error.BadTransition, f.add(.{ .review_submitted = .{ .agent = "sabaoth", .round = 1, .summary = "x" } }));
    try testing.expectError(error.UnknownAgent, f.add(.{ .verify_started = .{ .agent = "sabaoth/nobody", .round = 1 } }));
}

test "a review_finished fix only grants when by is an Archon" {
    var st = State.init(testing.allocator);
    defer st.deinit();
    var f: Feed = .{ .st = &st };
    try feedBase(&f);
    try f.add(gatedSpawn(gid, "gated"));
    try f.add(.{ .review_submitted = .{ .agent = gid, .round = 1, .summary = "s" } });
    try f.add(.{ .review_finished = .{ .agent = gid, .round = 1, .verdict = .fix, .by = "horos" } });
    try testing.expect(!st.get(gid).?.gate.?.granted);
    try f.add(.{ .review_finished = .{ .agent = gid, .round = 1, .verdict = .fix, .by = "sabaoth/fix-auth" } });
    try testing.expect(!st.get(gid).?.gate.?.granted);
    try testing.expectError(error.UnknownAgent, f.add(.{ .review_finished = .{ .agent = "sabaoth/nobody", .round = 1, .verdict = .fix, .by = "sabaoth" } }));
}

test "pendingVerifies lists held Familiars whose verify never finished" {
    var st = State.init(testing.allocator);
    defer st.deinit();
    var f: Feed = .{ .st = &st };
    try feedBase(&f);
    try f.add(gatedSpawn("sabaoth/g1", "g1"));
    try f.add(gatedSpawn("sabaoth/g2", "g2"));
    try f.add(gatedSpawn("sabaoth/g3", "g3"));
    try f.add(inReview("sabaoth/g1"));
    try f.add(.{ .review_submitted = .{ .agent = "sabaoth/g1", .round = 1, .summary = "s" } });
    try f.add(.{ .verify_started = .{ .agent = "sabaoth/g1", .round = 1 } });
    try f.add(inReview("sabaoth/g2"));
    try f.add(.{ .review_submitted = .{ .agent = "sabaoth/g2", .round = 1, .summary = "s" } });
    try f.add(.{ .verify_started = .{ .agent = "sabaoth/g2", .round = 1 } });
    try f.add(vfail("sabaoth/g2", 1));
    // g3 stays starting, with a verify_started that is not held.
    try f.add(.{ .verify_started = .{ .agent = "sabaoth/g3", .round = 1 } });

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const pending = try st.pendingVerifies(arena_state.allocator());
    try testing.expectEqual(@as(usize, 1), pending.len);
    try testing.expectEqualStrings("sabaoth/g1", pending[0].id);
}

test "a replayed gate equals the live one" {
    var st = State.init(testing.allocator);
    defer st.deinit();
    var f: Feed = .{ .st = &st };
    try feedBase(&f);
    try f.add(gatedSpawn(gid, "gated"));
    for (gate_steps) |step| try f.add(step.ev);

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var log: std.ArrayList(u8) = .empty;
    var seq: u64 = 1;
    const head = base_events ++ [_]event.Event{gatedSpawn(gid, "gated")};
    for (head) |ev| {
        try log.appendSlice(a, try event.encode(a, line(seq, t0 + @as(i64, @intCast(seq)) * 1000, ev)));
        try log.append(a, '\n');
        seq += 1;
    }
    for (gate_steps) |step| {
        try log.appendSlice(a, try event.encode(a, line(seq, t0 + @as(i64, @intCast(seq)) * 1000, step.ev)));
        try log.append(a, '\n');
        seq += 1;
    }
    var copy = State.init(testing.allocator);
    defer copy.deinit();
    var diag: state_mod.ReplayDiag = .{};
    try copy.replay(log.items, &diag);
    const live = try snapshot(a, &st);
    try testing.expectEqualStrings(live, try snapshot(a, &copy));
    try testing.expect(std.mem.find(u8, live, "\"verify_fails\":0") != null);
    try testing.expect(std.mem.find(u8, live, "\"summary\":\"third\"") != null);
}


// ---- Billing -----------------------------------------------------------------

const pid = "sabaoth/paid";

fn launchedAs(agent: []const u8, mode: @import("model.zig").LaunchMode) event.Event {
    return .{ .launched = .{ .agent = agent, .token_hash = &hash_hex.*, .session_id = "s-1", .mode = mode } };
}

const billing_events = [_]event.Event{
    summon("sabaoth", "Sabaoth"),
    .{ .familiar_spawned = .{ .id = pid, .archon = "sabaoth", .slug = "paid", .agent = .claude, .cwd = "C:\\work\\paid", .billing = .api } },
    launchedAs(pid, .start),
    .{ .billing_switched = .{ .agent = pid, .reason = .budget, .detail = "x" } },
    launchedAs(pid, .@"resume"),
};

const BillingWant = struct {
    billing: @import("model.zig").Billing,
    launched: @import("model.zig").Billing,
    reason: ?@import("model.zig").SwitchReason = null,
    detail: ?[]const u8 = null,
    fresh: bool = false,
    pending: bool = false,
};

fn expectBilling(want: BillingWant, a: *const state_mod.Agent) !void {
    try testing.expectEqual(want.billing, a.billing);
    try testing.expectEqual(want.launched, a.launched_billing);
    try testing.expectEqual(want.reason, a.switch_reason);
    if (want.detail) |d| try testing.expectEqualStrings(d, a.switch_detail.?) else try testing.expect(a.switch_detail == null);
    try testing.expectEqual(want.fresh, a.switch_fresh);
    try testing.expectEqual(want.pending, a.switchPending());
}

test "billing follows the spawn, each launch and the switch" {
    var st = State.init(testing.allocator);
    defer st.deinit();
    var f: Feed = .{ .st = &st };
    try f.add(billing_events[0]);
    try expectBilling(.{ .billing = .subscription, .launched = .subscription }, st.get("sabaoth").?);
    try f.add(billing_events[1]);
    try expectBilling(.{ .billing = .api, .launched = .subscription }, st.get(pid).?);
    try f.add(billing_events[2]);
    try expectBilling(.{ .billing = .api, .launched = .api }, st.get(pid).?);
    try f.add(billing_events[3]);
    try expectBilling(.{ .billing = .subscription, .launched = .api, .reason = .budget, .detail = "x", .pending = true }, st.get(pid).?);
    try f.add(billing_events[4]);
    try expectBilling(.{ .billing = .subscription, .launched = .subscription, .reason = .budget, .detail = "x" }, st.get(pid).?);

    try testing.expectError(error.BadTransition, f.add(.{ .billing_switched = .{ .agent = pid, .reason = .by_hand, .detail = "again" } }));
    try testing.expectError(error.BadTransition, f.add(.{ .billing_switched = .{ .agent = "sabaoth", .reason = .budget, .detail = "x" } }));
    try testing.expectError(error.UnknownAgent, f.add(.{ .billing_switched = .{ .agent = "ghost", .reason = .budget, .detail = "x" } }));
    // A refused event changes nothing.
    try expectBilling(.{ .billing = .subscription, .launched = .subscription, .reason = .budget, .detail = "x" }, st.get(pid).?);
}

test "a fresh switch is recorded, and a spawn without billing is on the subscription" {
    var st = State.init(testing.allocator);
    defer st.deinit();
    var f: Feed = .{ .st = &st };
    for (billing_events[0..3]) |ev| try f.add(ev);
    try f.add(.{ .billing_switched = .{ .agent = pid, .reason = .api_refused, .detail = "no credit", .fresh = true } });
    try expectBilling(.{ .billing = .subscription, .launched = .api, .reason = .api_refused, .detail = "no credit", .fresh = true, .pending = true }, st.get(pid).?);
    try f.add(spawn("sabaoth/plain", "sabaoth", "plain", .claude));
    try expectBilling(.{ .billing = .subscription, .launched = .subscription }, st.get("sabaoth/plain").?);
}

test "a replayed billing state equals the live one" {
    var st = State.init(testing.allocator);
    defer st.deinit();
    var f: Feed = .{ .st = &st };
    for (billing_events) |ev| try f.add(ev);

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var log: std.ArrayList(u8) = .empty;
    for (billing_events, 1..) |ev, seq| {
        try log.appendSlice(a, try event.encode(a, line(seq, t0 + @as(i64, @intCast(seq)) * 1000, ev)));
        try log.append(a, '\n');
    }
    var copy = State.init(testing.allocator);
    defer copy.deinit();
    var diag: state_mod.ReplayDiag = .{};
    try copy.replay(log.items, &diag);
    const live = try snapshot(a, &st);
    try testing.expectEqualStrings(live, try snapshot(a, &copy));
    try testing.expect(std.mem.find(u8, live, "\"switch_detail\":\"x\"") != null);
    try testing.expect(std.mem.find(u8, live, "\"switch_reason\":\"budget\"") != null);
}

fn aeonCreated(id: []const u8) event.Event {
    return .{ .aeon_created = .{ .id = id, .name = "Horos", .cwd = "C:\\Users\\u\\projects\\pleroma-aeons\\horos" } };
}

test "an Aeon is created once, and belongs to no Archon" {
    var st = State.init(testing.allocator);
    defer st.deinit();
    var f: Feed = .{ .st = &st };
    try f.add(summon("sabaoth", "Sabaoth"));
    try f.add(spawn("sabaoth/fix-auth", "sabaoth", "fix-auth", .claude));
    try f.add(aeonCreated("horos"));

    const h = st.get("horos").?;
    try testing.expectEqual(@import("model.zig").Role.aeon, h.role);
    try testing.expect(h.archon == null);
    try testing.expectEqual(@import("model.zig").AgentKind.claude, h.kind);
    try testing.expectEqual(@import("model.zig").AgentState.starting, h.state);
    try testing.expectEqualStrings("Horos", h.name);
    try testing.expectEqualStrings("C:\\Users\\u\\projects\\pleroma-aeons\\horos", h.cwd);
    try testing.expect(!h.aeon.?.server_slept);
    try testing.expect(h.gate == null);
    try testing.expect(st.get("sabaoth").?.aeon == null);
    try testing.expect(st.get("sabaoth/fix-auth").?.aeon == null);

    try testing.expect(h.ownerArchon() == null);
    try testing.expectEqualStrings("sabaoth", st.get("sabaoth").?.ownerArchon().?);
    try testing.expectEqualStrings("sabaoth", st.get("sabaoth/fix-auth").?.ownerArchon().?);

    try testing.expectError(error.DuplicateAgent, f.add(aeonCreated("horos")));
    try testing.expectError(error.UnknownAgent, f.add(aeonCreated("zeus")));
    try testing.expect(st.get("zeus") == null);

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const list = try st.aeons(arena_state.allocator());
    try testing.expectEqual(@as(usize, 1), list.len);
    try testing.expectEqualStrings("horos", list[0].id);
    try testing.expectEqual(@as(u32, 1), st.liveFamiliars(null));
}

test "server_slept follows the cause of his last sleep" {
    var st = State.init(testing.allocator);
    defer st.deinit();
    var f: Feed = .{ .st = &st };
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const machine = @import("machine.zig");
    const Step = struct { from: @import("model.zig").AgentState, to: @import("model.zig").AgentState, cause: machine.Cause, slept: bool };
    const steps = [_]Step{
        .{ .from = .starting, .to = .working, .cause = .program_working, .slept = false },
        .{ .from = .working, .to = .sleeping, .cause = .server_stop, .slept = true },
        .{ .from = .sleeping, .to = .starting, .cause = .wake, .slept = false },
        .{ .from = .starting, .to = .sleeping, .cause = .sleep, .slept = false },
    };
    var evs: std.ArrayList(event.Event) = .empty;
    try evs.append(a, aeonCreated("horos"));
    try f.add(evs.items[0]);
    for (steps) |s| {
        const ev: event.Event = .{ .state_changed = .{ .agent = "horos", .from = s.from, .to = s.to, .cause = s.cause } };
        try evs.append(a, ev);
        try f.add(ev);
        try testing.expectEqual(s.slept, st.get("horos").?.aeon.?.server_slept);
        const want = if (s.slept) "\"server_slept\":true" else "\"server_slept\":false";
        try testing.expect(std.mem.find(u8, try snapshot(a, &st), want) != null);
    }

    var log: std.ArrayList(u8) = .empty;
    for (evs.items, 1..) |ev, seq| {
        try log.appendSlice(a, try event.encode(a, line(seq, t0 + @as(i64, @intCast(seq)) * 1000, ev)));
        try log.append(a, '\n');
    }
    var copy = State.init(testing.allocator);
    defer copy.deinit();
    var diag: state_mod.ReplayDiag = .{};
    try copy.replay(log.items, &diag);
    try testing.expectEqualStrings(try snapshot(a, &st), try snapshot(a, &copy));
}

// ---- A3's review -----------------------------------------------------------

fn reviewSpawn(id: []const u8, slug: []const u8) event.Event {
    return .{ .familiar_spawned = .{ .id = id, .archon = "sabaoth", .slug = slug, .agent = .claude, .cwd = "C:\\work\\gated", .review = true } };
}

fn expectIds(want: []const []const u8, got: []const *const state_mod.Agent) !void {
    try testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try testing.expectEqualStrings(w, g.id);
}

fn expectPhase(want: ?state_mod.ReviewPhase, st: *const State, id: []const u8) !void {
    try testing.expectEqual(want, st.get(id).?.reviewPhase());
}

test "a review-only Familiar has a gate, and its review moves through the queue" {
    var st = State.init(testing.allocator);
    defer st.deinit();
    var f: Feed = .{ .st = &st };
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const ra = "sabaoth/a";
    const rb = "sabaoth/b";
    try f.add(summon("sabaoth", "Sabaoth"));

    // 1. Review without verify still makes a gate, so the Familiar may be held in review.
    try f.add(reviewSpawn(ra, "a"));
    try f.add(.{ .base_recorded = .{ .agent = ra, .base = "b0" } });
    const g1 = st.get(ra).?.gate.?;
    try testing.expect(g1.review);
    try testing.expectEqualStrings("b0", g1.base.?);
    try testing.expect(g1.verify == null);
    try testing.expectEqual(@as(u32, 0), g1.verify_timeout_s);
    try testing.expectEqual(state_mod.ReviewStep.none, g1.review_step);
    try expectPhase(null, &st, ra);
    try f.add(inReview(ra));
    try testing.expectEqual(.in_review, st.get(ra).?.state);
    try expectPhase(.deciding, &st, ra);

    // 2. The packet is asked for.
    try f.add(.{ .packet_requested = .{ .agent = ra, .round = 1 } });
    try expectPhase(.packing, &st, ra);
    try expectIds(&.{ra}, try st.pendingPackets(a));

    // 3. The queue is in the order of the first review_queued.
    try f.add(reviewSpawn(rb, "b"));
    try f.add(inReview(rb));
    try f.add(.{ .review_queued = .{ .agent = ra, .round = 1 } });
    try f.add(.{ .review_queued = .{ .agent = rb, .round = 1 } });
    try expectIds(&.{ ra, rb }, try st.reviewQueue(a));
    try expectIds(&.{}, try st.pendingPackets(a));
    try expectPhase(.queued, &st, ra);

    // 4. Horos takes the head of the queue.
    try f.add(aeonCreated("horos"));
    const started_ts = t0 + @as(i64, @intCast(f.seq)) * 1000;
    try f.add(.{ .review_started = .{ .agent = ra, .round = 1, .aeon = "horos" } });
    const h = st.reviewerOf(ra).?;
    try testing.expectEqualStrings("horos", h.id);
    try testing.expectEqualStrings(ra, h.aeon.?.reviewing.?);
    try testing.expectEqual(@as(u32, 1), h.aeon.?.round);
    try testing.expectEqual(@as(u32, 0), h.aeon.?.lost);
    try testing.expectEqual(started_ts, h.aeon.?.started_ms);
    try expectPhase(.reviewing, &st, ra);
    try expectIds(&.{rb}, try st.reviewQueue(a));
    try testing.expect(st.reviewerOf(rb) == null);

    // 5. A requeue keeps its place, and Horos no longer has it.
    try f.add(.{ .review_queued = .{ .agent = ra, .round = 1 } });
    try expectIds(&.{ ra, rb }, try st.reviewQueue(a));
    try testing.expect(st.get("horos").?.aeon.?.reviewing == null);
    try testing.expect(st.reviewerOf(ra) == null);

    // He takes it again after a loss; then his fix verdict ends it.
    try f.add(.{ .review_started = .{ .agent = ra, .round = 1, .aeon = "horos", .lost = 1 } });
    try testing.expectEqual(@as(u32, 1), st.get("horos").?.aeon.?.lost);
    try testing.expectEqualStrings("horos", st.reviewerOf(ra).?.id);

    // 6.
    try f.add(.{ .review_finished = .{ .agent = ra, .round = 1, .verdict = .fix, .by = "horos" } });
    const g6 = st.get(ra).?.gate.?;
    try testing.expectEqual(@as(u32, 1), g6.horos_fixes);
    try testing.expectEqual(state_mod.ReviewStep.none, g6.review_step);
    try testing.expect(!g6.granted);
    try testing.expect(st.reviewerOf(ra) == null);
    try testing.expect(st.get("horos").?.aeon.?.reviewing == null);
    try testing.expectEqual(@as(u32, 0), st.get("horos").?.aeon.?.lost);

    // 7. Only an existing Aeon may start a review, and a refused line changes nothing.
    try testing.expectError(error.UnknownAgent, f.add(.{ .review_started = .{ .agent = rb, .round = 1, .aeon = "zeus" } }));
    try testing.expectError(error.UnknownAgent, f.add(.{ .review_started = .{ .agent = rb, .round = 1, .aeon = "sabaoth" } }));
    try testing.expectEqual(state_mod.ReviewStep.queued, st.get(rb).?.gate.?.review_step);

    // An escalation or a cancel also ends the review and frees Horos.
    try f.add(.{ .review_started = .{ .agent = rb, .round = 1, .aeon = "horos" } });
    try f.add(.{ .review_escalated = .{ .agent = rb, .round = 1, .reason = .horos_lost } });
    try testing.expectEqual(state_mod.ReviewStep.none, st.get(rb).?.gate.?.review_step);
    try testing.expect(st.reviewerOf(rb) == null);
    try expectPhase(.deciding, &st, rb);
    try f.add(.{ .review_queued = .{ .agent = rb, .round = 1 } });
    try f.add(.{ .review_started = .{ .agent = rb, .round = 1, .aeon = "horos" } });
    try f.add(.{ .review_cancelled = .{ .agent = rb, .round = 1, .why = .paused } });
    try testing.expectEqual(state_mod.ReviewStep.none, st.get(rb).?.gate.?.review_step);
    try testing.expect(st.reviewerOf(rb) == null);
    try expectIds(&.{}, try st.reviewQueue(a));

    // 8. With review on, an Archon's grant carries through a verify pass to Horos's verdict.
    const vr = "sabaoth/vr";
    try f.add(.{ .familiar_spawned = .{ .id = vr, .archon = "sabaoth", .slug = "vr", .agent = .claude, .cwd = "C:\\work\\gated", .verify = "zig build test", .verify_timeout_s = 600, .review = true } });
    try f.add(gatedSpawn(gid, "gated"));
    for ([_][]const u8{ vr, gid }) |id| {
        try f.add(inReview(id));
        try f.add(.{ .review_submitted = .{ .agent = id, .round = 1, .summary = "s" } });
        try f.add(.{ .review_finished = .{ .agent = id, .round = 1, .verdict = .fix, .by = "sabaoth" } });
        try testing.expect(st.get(id).?.gate.?.granted);
        try f.add(.{ .review_submitted = .{ .agent = id, .round = 2, .summary = "again" } });
        try f.add(.{ .verify_started = .{ .agent = id, .round = 2 } });
        try expectPhase(.verifying, &st, id);
        try f.add(vpass(id, 2));
    }
    try testing.expect(st.get(vr).?.gate.?.granted);
    try testing.expect(!st.get(gid).?.gate.?.granted);
    try testing.expectEqualStrings("zig build test", st.get(vr).?.gate.?.verify.?);
    // Horos's pass clears it.
    try f.add(.{ .review_finished = .{ .agent = vr, .round = 2, .verdict = .pass, .by = "horos" } });
    try testing.expect(!st.get(vr).?.gate.?.granted);
    try testing.expectEqual(@as(u32, 0), st.get(vr).?.gate.?.horos_fixes);
}

test "a new packet sets the review's fingerprint, and Horos's fix records it for a dispute" {
    var st = State.init(testing.allocator);
    defer st.deinit();
    var f: Feed = .{ .st = &st };
    const ra = "sabaoth/a";
    try f.add(summon("sabaoth", "Sabaoth"));
    try f.add(reviewSpawn(ra, "a"));
    try f.add(.{ .base_recorded = .{ .agent = ra, .base = "b0" } });
    try f.add(inReview(ra));
    try f.add(aeonCreated("horos"));
    try f.add(.{ .review_submitted = .{ .agent = ra, .round = 1, .summary = "s1" } });

    // 1. A new packet sets this round's fingerprint and grant.
    try f.add(.{ .packet_requested = .{ .agent = ra, .round = 1 } });
    try f.add(.{ .review_queued = .{ .agent = ra, .round = 1, .fingerprint = "f1", .author_dir = true } });
    var g = st.get(ra).?.gate.?;
    try testing.expectEqualStrings("f1", g.fingerprint.?);
    try testing.expect(g.author_dir);
    try testing.expect(g.fix_fingerprint == null);
    try testing.expect(g.fix_notes == null);

    // 2. A requeue keeps both.
    try f.add(.{ .review_started = .{ .agent = ra, .round = 1, .aeon = "horos" } });
    try f.add(.{ .review_queued = .{ .agent = ra, .round = 1 } });
    g = st.get(ra).?.gate.?;
    try testing.expectEqualStrings("f1", g.fingerprint.?);
    try testing.expect(g.author_dir);

    // 3. Horos's fix records the fingerprint and his notes.
    try f.add(.{ .review_started = .{ .agent = ra, .round = 1, .aeon = "horos", .lost = 1 } });
    try f.add(.{ .review_finished = .{ .agent = ra, .round = 1, .verdict = .fix, .by = "horos", .notes = "rename x" } });
    g = st.get(ra).?.gate.?;
    try testing.expectEqualStrings("f1", g.fix_fingerprint.?);
    try testing.expectEqualStrings("rename x", g.fix_notes.?);

    // 4. The next round's packet, with no fingerprint and no grant, clears round 1's; the fix's record stays.
    try f.add(.{ .review_submitted = .{ .agent = ra, .round = 2, .summary = "s2" } });
    try f.add(.{ .packet_requested = .{ .agent = ra, .round = 2 } });
    try f.add(.{ .review_queued = .{ .agent = ra, .round = 2 } });
    g = st.get(ra).?.gate.?;
    try testing.expect(g.fingerprint == null);
    try testing.expect(!g.author_dir);
    try testing.expectEqualStrings("f1", g.fix_fingerprint.?);
    try testing.expectEqualStrings("rename x", g.fix_notes.?);

    // 5. An Archon's verdict clears the fix's record.
    try f.add(.{ .review_finished = .{ .agent = ra, .round = 2, .verdict = .fix, .by = "sabaoth", .notes = "n" } });
    g = st.get(ra).?.gate.?;
    try testing.expect(g.fix_fingerprint == null);
    try testing.expect(g.fix_notes == null);

    // 6. A new packet's fingerprint replaces the last; Horos's fix with no notes records it, and his pass clears it.
    try f.add(.{ .review_submitted = .{ .agent = ra, .round = 3, .summary = "s3" } });
    try f.add(.{ .packet_requested = .{ .agent = ra, .round = 3 } });
    try f.add(.{ .review_queued = .{ .agent = ra, .round = 3, .fingerprint = "f3" } });
    try f.add(.{ .review_started = .{ .agent = ra, .round = 3, .aeon = "horos" } });
    try f.add(.{ .review_finished = .{ .agent = ra, .round = 3, .verdict = .fix, .by = "horos" } });
    g = st.get(ra).?.gate.?;
    try testing.expectEqualStrings("f3", g.fix_fingerprint.?);
    try testing.expect(g.fix_notes == null);
    try testing.expect(!g.author_dir);
    try f.add(.{ .review_submitted = .{ .agent = ra, .round = 4, .summary = "s4" } });
    try f.add(.{ .packet_requested = .{ .agent = ra, .round = 4 } });
    try f.add(.{ .review_queued = .{ .agent = ra, .round = 4, .fingerprint = "f4" } });
    try f.add(.{ .review_started = .{ .agent = ra, .round = 4, .aeon = "horos" } });
    try f.add(.{ .review_finished = .{ .agent = ra, .round = 4, .verdict = .pass, .by = "horos" } });
    g = st.get(ra).?.gate.?;
    try testing.expectEqualStrings("f4", g.fingerprint.?);
    try testing.expect(g.fix_fingerprint == null);
    try testing.expect(g.fix_notes == null);
}

test "review_started sets its launch's author_dir, and review_taken marks his review taken" {
    var st = State.init(testing.allocator);
    defer st.deinit();
    var f: Feed = .{ .st = &st };
    const ra = "sabaoth/a";
    const rb = "sabaoth/b";
    try f.add(summon("sabaoth", "Sabaoth"));
    try f.add(reviewSpawn(ra, "a"));
    try f.add(reviewSpawn(rb, "b"));
    try f.add(.{ .base_recorded = .{ .agent = ra, .base = "b0" } });
    try f.add(inReview(ra));
    try f.add(aeonCreated("horos"));
    try f.add(.{ .review_submitted = .{ .agent = ra, .round = 1, .summary = "s1" } });
    try f.add(.{ .packet_requested = .{ .agent = ra, .round = 1 } });
    try f.add(.{ .review_queued = .{ .agent = ra, .round = 1, .author_dir = true } });

    // 1. A launch that may read the folder, not yet taken.
    try f.add(.{ .review_started = .{ .agent = ra, .round = 1, .aeon = "horos", .author_dir = true } });
    var r = st.get("horos").?.aeon.?;
    try testing.expect(r.author_dir);
    try testing.expect(!r.taken);

    // 2. His first prompt takes it.
    try f.add(.{ .review_taken = .{ .agent = ra, .round = 1 } });
    r = st.get("horos").?.aeon.?;
    try testing.expect(r.taken);
    try testing.expect(r.author_dir);

    // 3. The packet-only retry starts afresh: no folder, not taken. The gate keeps its author_dir.
    try f.add(.{ .review_started = .{ .agent = ra, .round = 1, .aeon = "horos" } });
    r = st.get("horos").?.aeon.?;
    try testing.expect(!r.author_dir);
    try testing.expect(!r.taken);
    try testing.expect(st.get(ra).?.gate.?.author_dir);

    // 4. A review_taken for a Familiar no Aeon reviews, or for another round, is refused.
    try testing.expectError(error.BadTransition, f.add(.{ .review_taken = .{ .agent = rb, .round = 1 } }));
    try testing.expectError(error.BadTransition, f.add(.{ .review_taken = .{ .agent = ra, .round = 2 } }));
    try testing.expectError(error.BadTransition, f.add(.{ .review_taken = .{ .agent = "sabaoth/zz", .round = 1 } }));
    try testing.expect(!st.get("horos").?.aeon.?.taken);

    // 5. Ending the review clears both, and a late review_taken is refused.
    try f.add(.{ .review_started = .{ .agent = ra, .round = 1, .aeon = "horos", .author_dir = true } });
    try f.add(.{ .review_taken = .{ .agent = ra, .round = 1 } });
    try f.add(.{ .review_escalated = .{ .agent = ra, .round = 1, .reason = .horos_lost } });
    r = st.get("horos").?.aeon.?;
    try testing.expect(r.reviewing == null);
    try testing.expect(!r.taken);
    try testing.expect(!r.author_dir);
    try testing.expectError(error.BadTransition, f.add(.{ .review_taken = .{ .agent = ra, .round = 1 } }));
}

fn requested(kind: model.ApprovalKind) event.Event {
    return .{ .approval_requested = .{ .archon = "sabaoth", .requester = "sabaoth/tests", .kind = kind, .repo = "acme/widgets", .summary = "merge #12", .display = "gh pr merge 12", .action = "{}", .rule = .approve, .login = "@work-login", .head = "abc123", .conditions = &.{ .ci, .reviewed } } };
}

test "a request lives from pending through a failed CI wait to done" {
    var st = State.init(testing.allocator);
    defer st.deinit();
    var f: Feed = .{ .st = &st };
    try feedBase(&f);
    try testing.expectError(error.UnknownAsk, f.add(.{ .approval_moved = .{ .request = 99, .to = .done } }));
    try testing.expectError(error.UnknownAsk, f.add(.{ .approval_decided = .{ .request = 99, .approved = true } }));
    try f.add(requested(.merge));
    const seq = f.seq - 1;
    const r = st.requestBySeq(seq).?;
    try testing.expectEqual(model.ApprovalStatus.pending, r.status);
    try testing.expectEqual(r.ts, r.status_since);
    try testing.expectEqualStrings("abc123", r.head.?);
    try testing.expectEqual(@as(usize, 2), r.conditions.len);
    try testing.expectEqualStrings("@work-login", r.login.?);

    try f.add(.{ .approval_decided = .{ .request = seq, .approved = true, .conditions = &.{.ci}, .note = "after lunch" } });
    try testing.expectEqual(@as(usize, 1), r.conditions.len);
    try testing.expectEqualStrings("after lunch", r.note.?);

    try f.add(.{ .approval_moved = .{ .request = seq, .to = .waiting, .head = "def456" } });
    try testing.expectEqual(model.ApprovalStatus.waiting, r.status);
    try testing.expectEqualStrings("def456", r.head.?);
    try testing.expectEqual(t0 + @as(i64, @intCast(f.seq - 1)) * 1000, r.status_since);

    try f.add(.{ .approval_moved = .{ .request = seq, .to = .waiting, .detail = "ci_failed", .head = "fff999" } });
    try testing.expectEqualStrings("def456", r.head.?);
    try testing.expectEqualStrings("fff999", r.ci_mailed_head.?);
    try testing.expectEqualStrings("ci_failed", r.detail.?);

    try f.add(.{ .approval_moved = .{ .request = seq, .to = .done, .detail = "merged" } });
    try testing.expectEqual(model.ApprovalStatus.done, r.status);
    try testing.expectEqualStrings("merged", r.detail.?);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqual(@as(usize, 0), (try st.openRequests(arena.allocator())).len);
}

test "openRequests is oldest first and requestsOf filters by Archon" {
    var st = State.init(testing.allocator);
    defer st.deinit();
    var f: Feed = .{ .st = &st };
    try feedBase(&f);
    try f.add(summon("iao", "Iao"));
    try f.add(requested(.merge));
    const first = f.seq - 1;
    try f.add(requested(.comment));
    const second = f.seq - 1;
    try f.add(.{ .approval_requested = .{ .archon = "iao", .requester = "iao", .kind = .push, .repo = "me/scratch", .summary = "push", .display = "git push", .action = "{}", .rule = .free } });
    const third = f.seq - 1;
    try f.add(.{ .approval_moved = .{ .request = first, .to = .running } });
    try f.add(.{ .approval_moved = .{ .request = second, .to = .denied } });
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const open = try st.openRequests(arena.allocator());
    try testing.expectEqual(@as(usize, 2), open.len);
    try testing.expectEqual(first, open[0].seq);
    try testing.expectEqual(third, open[1].seq);
    const mine = try st.requestsOf(arena.allocator(), "sabaoth");
    try testing.expectEqual(@as(usize, 2), mine.len);
    try testing.expectEqual(second, mine[1].seq);
    try testing.expect(st.requestBySeq(1) == null);
}

test "an approval ask links to its request and closing it clears the link" {
    var st = State.init(testing.allocator);
    defer st.deinit();
    var f: Feed = .{ .st = &st };
    try feedBase(&f);
    try testing.expectError(error.UnknownAsk, f.add(.{ .ask_opened = .{ .archon = "sabaoth", .agent = "sabaoth/tests", .kind = .approval, .text = "merge?", .request = 99 } }));
    try f.add(requested(.merge));
    const seq = f.seq - 1;
    try f.add(.{ .ask_opened = .{ .archon = "sabaoth", .agent = "sabaoth/tests", .kind = .approval, .text = "merge?", .request = seq } });
    const ask = f.seq - 1;
    try testing.expectEqual(@as(?u64, ask), st.requestBySeq(seq).?.ask);
    try testing.expectEqual(@as(?u64, seq), st.askBySeq(ask).?.request);
    try f.add(.{ .ask_closed = .{ .ask = ask, .how = .answered } });
    try testing.expectEqual(@as(?u64, null), st.requestBySeq(seq).?.ask);
}

test "the snapshot leaves out an ask's request unless it has one" {
    var st = State.init(testing.allocator);
    defer st.deinit();
    var f: Feed = .{ .st = &st };
    try feedBase(&f);
    try f.add(.{ .ask_opened = .{ .archon = "sabaoth", .agent = "sabaoth", .kind = .question, .text = "Clerk or Auth.js?" } });
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const plain = try snapshot(arena.allocator(), &st);
    try testing.expect(std.mem.find(u8, plain, "\"request\"") == null);
    try testing.expect(std.mem.find(u8, plain, "\"answer\":null") != null);
    try f.add(requested(.merge));
    const seq = f.seq - 1;
    try f.add(.{ .ask_opened = .{ .archon = "sabaoth", .agent = "sabaoth/tests", .kind = .approval, .text = "merge?", .request = seq } });
    const linked = try snapshot(arena.allocator(), &st);
    try testing.expect(std.mem.find(u8, linked, "\"request\":") != null);
}
