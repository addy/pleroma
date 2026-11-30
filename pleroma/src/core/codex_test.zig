const std = @import("std");
const testing = std.testing;
const event = @import("event.zig");
const model = @import("model.zig");
const codex = @import("codex.zig");
const State = @import("state.zig").State;

const t0: i64 = 1795802460000;
const t5: i64 = 1795802700000;
const hash_hex = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad";

const Feed = struct {
    st: *State,
    seq: u64 = 1,

    fn add(self: *Feed, ts: i64, ev: event.Event) !void {
        try self.st.apply(.{ .v = event.format_version, .seq = self.seq, .ts = ts, .ev = ev });
        self.seq += 1;
    }

    fn entry(self: *Feed, ts: i64, agent: []const u8, kind: model.CodexKind, text: []const u8) !void {
        try self.add(ts, .{ .codex_added = .{ .agent = agent, .archon = "sabaoth", .kind = kind, .text = text } });
    }

    fn change(self: *Feed, agent: []const u8, from: model.AgentState, to: model.AgentState) !void {
        try self.add(t0, .{ .state_changed = .{ .agent = agent, .from = from, .to = to, .cause = .ask_opened } });
    }
};

/// Sabaoth (waiting), fix-auth (claude, working), tests (copilot custom, done). No entries.
fn feedBase(f: *Feed) !void {
    try f.add(t0, .{ .archon_summoned = .{ .id = "sabaoth", .name = "Sabaoth", .goal = "ship the login redesign", .cwd = "C:\\work" } });
    try f.add(t0, .{ .familiar_spawned = .{ .id = "sabaoth/fix-auth", .archon = "sabaoth", .slug = "fix-auth", .agent = .claude, .cwd = "C:\\work" } });
    try f.add(t0, .{ .familiar_spawned = .{ .id = "sabaoth/tests", .archon = "sabaoth", .slug = "tests", .agent = .custom, .harness = "copilot", .cwd = "C:\\work" } });
    try f.change("sabaoth", .working, .waiting);
    try f.change("sabaoth/fix-auth", .starting, .working);
    try f.change("sabaoth/tests", .starting, .done);
}

/// The base plus one decision by Sabaoth and a decision and a result by fix-auth.
fn feedEntries(f: *Feed) !void {
    try feedBase(f);
    try f.entry(t0, "sabaoth", .decision, "keep the existing session");
    try f.entry(t0, "sabaoth/fix-auth", .decision, "keep the existing session");
    try f.entry(t5, "sabaoth/fix-auth", .result, "migrated the schema\nsecond line");
}

test "formatTime" {
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("2026-11-27 12:01", codex.formatTime(&buf, 1795802460000, -360));
    try testing.expectEqualStrings("2026-11-27 21:00", codex.formatTime(&buf, 1795834800000, -360));
    try testing.expectEqualStrings("2026-12-31 18:30", codex.formatTime(&buf, 1798763400000, -360));
    try testing.expectEqualStrings("2026-11-27 18:01", codex.formatTime(&buf, 1795802519999, 0));
    try testing.expectEqualStrings("2026-11-28 00:15", codex.formatTime(&buf, 1795805100000, 330));
    try testing.expectEqualStrings("1970-01-01 00:00", codex.formatTime(&buf, 0, -360));
    try testing.expectEqualStrings("1970-01-01 00:00", codex.formatTime(&buf, -5000, 0));
}

test "relPath and indexRelPath" {
    var st = State.init(testing.allocator);
    defer st.deinit();
    var f: Feed = .{ .st = &st };
    try feedBase(&f);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectEqualStrings("codex/sabaoth/archon.md", try codex.relPath(arena, st.get("sabaoth").?));
    try testing.expectEqualStrings("codex/sabaoth/fix-auth.md", try codex.relPath(arena, st.get("sabaoth/fix-auth").?));
    try testing.expectEqualStrings("codex/sabaoth/index.md", try codex.indexRelPath(arena, "sabaoth"));
}

test "renderAgent for a Familiar" {
    var st = State.init(testing.allocator);
    defer st.deinit();
    var f: Feed = .{ .st = &st };
    try feedEntries(&f);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const out = try codex.renderAgent(arena_state.allocator(), &st, "sabaoth/fix-auth", -360);
    try testing.expectEqualStrings(
        \\# Codex · fix-auth
        \\
        \\Familiar of Sabaoth · claude · working
        \\
        \\- 2026-11-27 12:01 · decision · keep the existing session
        \\- 2026-11-27 12:05 · result · migrated the schema
        \\  second line
        \\
    , out);
}

test "renderAgent for a custom harness Familiar" {
    var st = State.init(testing.allocator);
    defer st.deinit();
    var f: Feed = .{ .st = &st };
    try feedBase(&f);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const out = try codex.renderAgent(arena_state.allocator(), &st, "sabaoth/tests", -360);
    try testing.expect(std.mem.indexOf(u8, out, "\nFamiliar of Sabaoth · copilot · done\n") != null);
}

test "renderAgent for an Archon" {
    var st = State.init(testing.allocator);
    defer st.deinit();
    var f: Feed = .{ .st = &st };
    try feedEntries(&f);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const out = try codex.renderAgent(arena_state.allocator(), &st, "sabaoth", -360);
    try testing.expectEqualStrings(
        \\# Codex · Sabaoth
        \\
        \\Archon · goal: ship the login redesign · waiting
        \\
        \\- 2026-11-27 12:01 · decision · keep the existing session
        \\
    , out);
}

test "renderAgent with no entries" {
    var st = State.init(testing.allocator);
    defer st.deinit();
    var f: Feed = .{ .st = &st };
    try feedBase(&f);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const out = try codex.renderAgent(arena_state.allocator(), &st, "sabaoth/fix-auth", -360);
    try testing.expectEqualStrings(
        \\# Codex · fix-auth
        \\
        \\Familiar of Sabaoth · claude · working
        \\
        \\_No entries yet._
        \\
    , out);
}

test "renderIndex" {
    var st = State.init(testing.allocator);
    defer st.deinit();
    var f: Feed = .{ .st = &st };
    try feedEntries(&f);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const out = try codex.renderIndex(arena_state.allocator(), &st, "sabaoth", -360);
    try testing.expectEqualStrings(
        \\# Codex · Sabaoth
        \\
        \\Goal: ship the login redesign
        \\
        \\| Agent | Runs on | State | Entries | Last entry |
        \\|---|---|---|---|---|
        \\| [Sabaoth](archon.md) | claude | waiting | 1 | 2026-11-27 12:01 decision |
        \\| [fix-auth](fix-auth.md) | claude | working | 2 | 2026-11-27 12:05 result |
        \\| [tests](tests.md) | copilot | done | 0 | – |
        \\
    , out);
}

test "renderTail" {
    var st = State.init(testing.allocator);
    defer st.deinit();
    var f: Feed = .{ .st = &st };
    try feedBase(&f);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectEqualStrings(
        \\## Codex so far
        \\
        \\_No entries yet._
        \\
    , try codex.renderTail(arena, &st, "sabaoth", 2, -360));

    try f.entry(t0, "sabaoth/fix-auth", .note, "one");
    try f.entry(t0, "sabaoth/fix-auth", .note, "two");
    try f.entry(t0, "sabaoth/fix-auth", .note, "three");
    try f.entry(t0, "sabaoth", .decision, "keep the existing session");
    try f.entry(t5, "sabaoth/fix-auth", .result, "migrated the schema");

    try testing.expectEqualStrings(
        \\## Codex so far (last 2 of 5)
        \\
        \\- 2026-11-27 12:01 · Sabaoth · decision · keep the existing session
        \\- 2026-11-27 12:05 · fix-auth · result · migrated the schema
        \\
    , try codex.renderTail(arena, &st, "sabaoth", 2, -360));

    const all = try codex.renderTail(arena, &st, "sabaoth", 10, -360);
    try testing.expect(std.mem.startsWith(u8, all, "## Codex so far (5 entries)\n\n- 2026-11-27 12:01 · fix-auth · note · one\n"));
    try testing.expect(std.mem.endsWith(u8, all, "· result · migrated the schema\n"));
}

test "agent text can't break the file's structure" {
    var st = State.init(testing.allocator);
    defer st.deinit();
    var f: Feed = .{ .st = &st };
    try feedBase(&f);
    try f.entry(t0, "sabaoth/fix-auth", .note, "a\r\n# Evil\n- fake item\n\n|x|  \n\n");
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const out = try codex.renderAgent(arena_state.allocator(), &st, "sabaoth/fix-auth", -360);
    try testing.expectEqualStrings(
        "- 2026-11-27 12:01 · note · a\n  # Evil\n  - fake item\n\n  |x|\n",
        out[std.mem.indexOf(u8, out, "- 2026").?..],
    );
    var lines = std.mem.splitScalar(u8, out[0 .. out.len - 1], '\n');
    var n: usize = 0;
    while (lines.next()) |l| : (n += 1) {
        if (n < 3 or l.len == 0) continue;
        try testing.expect(std.mem.startsWith(u8, l, "- ") or std.mem.startsWith(u8, l, "  "));
    }
}

test "rendering an unknown id fails" {
    var st = State.init(testing.allocator);
    defer st.deinit();
    var f: Feed = .{ .st = &st };
    try feedBase(&f);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectError(error.UnknownAgent, codex.renderAgent(arena, &st, "nobody", 0));
    try testing.expectError(error.UnknownAgent, codex.renderIndex(arena, &st, "nobody", 0));
    try testing.expectError(error.UnknownAgent, codex.renderTail(arena, &st, "nobody", 5, 0));
}

test "a goal with newlines stays on one line" {
    var st = State.init(testing.allocator);
    defer st.deinit();
    var f: Feed = .{ .st = &st };
    try f.add(t0, .{ .archon_summoned = .{ .id = "sabaoth", .name = "Sabaoth", .goal = "ship\nit | now", .cwd = "C:\\work" } });
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const index = try codex.renderIndex(arena, &st, "sabaoth", 0);
    try testing.expect(std.mem.indexOf(u8, index, "\nGoal: ship it | now\n") != null);
    const agent = try codex.renderAgent(arena, &st, "sabaoth", 0);
    try testing.expect(std.mem.indexOf(u8, agent, "\nArchon · goal: ship it | now · working\n") != null);
}

test "a lone carriage return can't start a line" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var st = State.init(testing.allocator);
    defer st.deinit();
    var f: Feed = .{ .st = &st };
    try feedBase(&f);
    try f.entry(t0, "sabaoth/fix-auth", .note, "ok\r# Evil heading\r| a | b |\r\nlast");
    const out = try codex.renderAgent(arena, &st, "sabaoth/fix-auth", -360);
    try testing.expect(std.mem.find(u8, out, "\r") == null);
    try testing.expect(std.mem.find(u8, out, "- 2026-11-27 12:01 · note · ok\n  # Evil heading\n  | a | b |\n  last\n") != null);
}

test "a CRLF goal renders with single spaces" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var st = State.init(testing.allocator);
    defer st.deinit();
    var f: Feed = .{ .st = &st };
    try f.add(t0, .{ .archon_summoned = .{ .id = "sabaoth", .name = "Sabaoth", .goal = "ship\r\nit\rnow", .cwd = "C:\\work" } });
    const out = try codex.renderIndex(arena, &st, "sabaoth", -360);
    try testing.expect(std.mem.find(u8, out, "Goal: ship it now\n") != null);
}

test "an Aeon's Codex is his own" {
    var st = State.init(testing.allocator);
    defer st.deinit();
    var f: Feed = .{ .st = &st };
    try feedEntries(&f);
    try f.add(t0, .{ .aeon_created = .{ .id = "horos", .name = "Horos", .cwd = "C:\\h" } });
    try f.add(t0, .{ .codex_added = .{ .agent = "horos", .archon = "horos", .kind = .note, .text = "watch the PING checks" } });
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectEqualStrings("codex/aeons/horos.md", try codex.relPath(arena, st.get("horos").?));
    try testing.expectEqualStrings("codex/aeons/index.md", codex.aeons_index_rel_path);
    try testing.expectEqualStrings(
        \\# Codex · Horos
        \\
        \\Aeon · Verifier · starting
        \\
        \\- 2026-11-27 18:01 · note · watch the PING checks
        \\
    , try codex.renderAgent(arena, &st, "horos", 0));
    try testing.expectEqualStrings(
        \\# Codex · Aeons
        \\
        \\| Aeon | Runs on | State | Entries | Last entry |
        \\|---|---|---|---|---|
        \\| [Horos](horos.md) | claude | starting | 1 | 2026-11-27 18:01 note |
        \\
    , try codex.renderAeonIndex(arena, &st, 0));
    const tail = try codex.renderTail(arena, &st, "horos", 20, 0);
    try testing.expect(std.mem.find(u8, tail, "watch the PING checks") != null);
    try testing.expect(std.mem.find(u8, tail, "keep the existing session") == null);
    const sab = try codex.renderTail(arena, &st, "sabaoth", 20, 0);
    try testing.expect(std.mem.find(u8, sab, "watch the PING checks") == null);
}
