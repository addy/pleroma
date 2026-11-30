const std = @import("std");
const testing = std.testing;
const core = @import("../core/core.zig");
const event = @import("../core/event.zig");
const state_mod = @import("../core/state.zig");
const store_mod = @import("store.zig");
const Store = store_mod.Store;
const State = state_mod.State;
const OpenDiag = store_mod.OpenDiag;

const gpa = testing.allocator;
const io = testing.io;
const t0: i64 = 1795802460000;
const token_a = "abababababababababababababababababababababababababababababababab";
const token_b = "cdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcd";

/// A temporary data folder, with its absolute path.
const Tmp = struct {
    tmp: testing.TmpDir,
    root: []u8,

    fn init() !Tmp {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const dir_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(dir_path);
        return .{ .tmp = tmp, .root = try std.fs.path.join(gpa, &.{ dir_path, "data" }) };
    }

    fn deinit(self: *Tmp) void {
        gpa.free(self.root);
        self.tmp.cleanup();
    }

    fn put(self: *Tmp, name: []const u8, bytes: []const u8) !void {
        var dir = try std.Io.Dir.cwd().createDirPathOpen(io, self.root, .{});
        defer dir.close(io);
        const f = try dir.createFile(io, name, .{});
        defer f.close(io);
        try f.writeStreamingAll(io, bytes);
    }

    fn read(self: *Tmp, arena: std.mem.Allocator, name: []const u8) ![]u8 {
        var dir = try std.Io.Dir.cwd().openDir(io, self.root, .{});
        defer dir.close(io);
        return dir.readFileAlloc(io, name, arena, .limited(1 << 20));
    }

    fn exists(self: *Tmp, name: []const u8) bool {
        var dir = std.Io.Dir.cwd().openDir(io, self.root, .{}) catch return false;
        defer dir.close(io);
        dir.access(io, name, .{}) catch return false;
        return true;
    }
};

/// Three commands' worth of lines, run through the core with a seeded PRNG.
fn threeLines(st: *State, arena: std.mem.Allocator, out: *std.ArrayList(event.Line), now: i64) !void {
    var prng = std.Random.DefaultPrng.init(42);
    const goals = [_][]const u8{ "alpha", "beta", "gamma" };
    for (goals, 0..) |goal, i| {
        const ctx: core.Ctx = .{ .now_ms = now + @as(i64, @intCast(i)) * 1000, .random = prng.random() };
        const res = try core.handle(st, arena, ctx, .user, .{ .summon = .{ .goal = goal, .cwd = "C:/work" } });
        try out.appendSlice(arena, res.accepted.events);
    }
}

fn snapshot(arena: std.mem.Allocator, st: *const State) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    try st.writeSnapshot(&aw.writer);
    return aw.written();
}

fn encodeLines(arena: std.mem.Allocator, lines: []const event.Line, sep_last: bool) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    for (lines, 0..) |l, i| {
        try out.appendSlice(arena, try event.encode(arena, l));
        if (i + 1 < lines.len or sep_last) try out.append(arena, '\n');
    }
    return out.items;
}

test "open creates the layout" {
    var t = try Tmp.init();
    defer t.deinit();
    var st = State.init(gpa);
    defer st.deinit();
    var diag: OpenDiag = .{};
    var s = try Store.open(gpa, io, t.root, &st, &diag);
    defer s.close();
    try testing.expect(t.exists("launch"));
    try testing.expect(t.exists("shared/codex"));
    try testing.expect(t.exists("shared/briefs"));
    try testing.expectEqual(@as(usize, 0), diag.lines);
}

test "a second open is refused while the first holds the lock" {
    var t = try Tmp.init();
    defer t.deinit();
    var st = State.init(gpa);
    defer st.deinit();
    var diag: OpenDiag = .{};
    var s = try Store.open(gpa, io, t.root, &st, &diag);
    var st2 = State.init(gpa);
    defer st2.deinit();
    try testing.expectError(error.AlreadyRunning, Store.open(gpa, io, t.root, &st2, &diag));
    s.close();
    var s2 = try Store.open(gpa, io, t.root, &st2, &diag);
    s2.close();
}

test "append then reopen replays the same state" {
    var t = try Tmp.init();
    defer t.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var live = State.init(gpa);
    defer live.deinit();
    var diag: OpenDiag = .{};
    var s = try Store.open(gpa, io, t.root, &live, &diag);
    var lines: std.ArrayList(event.Line) = .empty;
    try threeLines(&live, arena, &lines, t0);
    try testing.expect(lines.items.len >= 3);
    try s.append(arena, lines.items[0..1]);
    try s.append(arena, lines.items[1..]);
    s.close();

    var fresh = State.init(gpa);
    defer fresh.deinit();
    var s2 = try Store.open(gpa, io, t.root, &fresh, &diag);
    defer s2.close();
    try testing.expectEqual(lines.items.len, diag.lines);
    try testing.expectEqualStrings(try snapshot(arena, &live), try snapshot(arena, &fresh));
}

/// Writes the lines (as a log) into a fresh folder, with a tail after them.
fn seedLog(t: *Tmp, arena: std.mem.Allocator, count: usize, tail: []const u8, sep_last: bool) ![]u8 {
    var st = State.init(gpa);
    defer st.deinit();
    var lines: std.ArrayList(event.Line) = .empty;
    try threeLines(&st, arena, &lines, t0);
    const good = try encodeLines(arena, lines.items[0..count], sep_last);
    const all = try std.mem.concat(arena, u8, &.{ good, tail });
    try t.put("events.jsonl", all);
    return all;
}

test "a torn tail is truncated" {
    var t = try Tmp.init();
    defer t.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    _ = try seedLog(&t, arena, 2, "{\"v\":1,\"seq\":3,\"ts\":17", true);
    const good_len = (try encodeLines(arena, (try linesOf(arena, 2)), true)).len;

    var st = State.init(gpa);
    defer st.deinit();
    var diag: OpenDiag = .{};
    var s = try Store.open(gpa, io, t.root, &st, &diag);
    try testing.expectEqual(good_len, (try t.read(arena, "events.jsonl")).len);
    try testing.expect(diag.truncated_bytes > 0);
    try testing.expectEqual(@as(usize, 2), diag.lines);

    // The append position is the new end.
    const all = try linesOf(arena, 3);
    try s.append(arena, all[2..3]);
    s.close();
    var again = State.init(gpa);
    defer again.deinit();
    var s2 = try Store.open(gpa, io, t.root, &again, &diag);
    defer s2.close();
    try testing.expectEqual(@as(usize, 3), diag.lines);
    try testing.expectEqual(@as(usize, 0), diag.truncated_bytes);
}

fn linesOf(arena: std.mem.Allocator, count: usize) ![]const event.Line {
    var st = State.init(gpa);
    defer st.deinit();
    var lines: std.ArrayList(event.Line) = .empty;
    try threeLines(&st, arena, &lines, t0);
    return lines.items[0..count];
}

test "a missing final newline is added" {
    var t = try Tmp.init();
    defer t.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    _ = try seedLog(&t, arena, 2, "", false);

    var st = State.init(gpa);
    defer st.deinit();
    var diag: OpenDiag = .{};
    var s = try Store.open(gpa, io, t.root, &st, &diag);
    defer s.close();
    try testing.expect(diag.added_newline);
    const bytes = try t.read(arena, "events.jsonl");
    try testing.expectEqual(@as(u8, '\n'), bytes[bytes.len - 1]);
}

test "a corrupt line refuses the open and leaves the file alone" {
    var t = try Tmp.init();
    defer t.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const before = try seedLog(&t, arena, 1, "{\"v\":1,\"seq\":2\n", true);

    var st = State.init(gpa);
    defer st.deinit();
    var diag: OpenDiag = .{};
    try testing.expectError(error.CorruptLog, Store.open(gpa, io, t.root, &st, &diag));
    try testing.expectEqual(@as(?usize, 2), diag.bad_line);
    try testing.expectEqualStrings(before, try t.read(arena, "events.jsonl"));
    // The failed open released the lock.
    try testing.expectError(error.CorruptLog, Store.open(gpa, io, t.root, &st, &diag));
}

test "a newer log refuses the open" {
    var t = try Tmp.init();
    defer t.deinit();
    try t.put("events.jsonl", "{\"v\":2,\"seq\":1,\"ts\":1,\"ev\":{}}\n");
    var st = State.init(gpa);
    defer st.deinit();
    var diag: OpenDiag = .{};
    try testing.expectError(error.NewerLog, Store.open(gpa, io, t.root, &st, &diag));
    try testing.expectEqual(@as(?usize, 1), diag.bad_line);
}

test "server.json round-trips and is removed" {
    var t = try Tmp.init();
    defer t.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var st = State.init(gpa);
    defer st.deinit();
    var diag: OpenDiag = .{};
    var s = try Store.open(gpa, io, t.root, &st, &diag);
    defer s.close();

    try testing.expectError(error.FileNotFound, store_mod.readServerInfo(arena, io, t.root));
    const info: store_mod.ServerInfo = .{ .port = 7501, .pid = 4242, .admin_token = token_a, .version = "0.0.0", .started_ms = t0 };
    try s.writeServerInfo(info);
    try s.writeServerInfo(info); // replaces
    const got = try store_mod.readServerInfo(arena, io, t.root);
    try testing.expectEqual(info.port, got.port);
    try testing.expectEqual(info.pid, got.pid);
    try testing.expectEqualStrings(info.admin_token, got.admin_token);
    try testing.expectEqualStrings(info.version, got.version);
    try testing.expectEqual(info.started_ms, got.started_ms);
    try testing.expect(!t.exists("server.json.tmp"));

    s.removeServerInfo();
    try testing.expectError(error.FileNotFound, store_mod.readServerInfo(arena, io, t.root));
}

test "a launch file is taken once" {
    var t = try Tmp.init();
    defer t.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var st = State.init(gpa);
    defer st.deinit();
    var diag: OpenDiag = .{};
    var s = try Store.open(gpa, io, t.root, &st, &diag);
    defer s.close();

    try s.writeLaunch(arena, .{ .agent = "sabaoth/fix-auth", .token = token_b, .role = .familiar, .kind = .claude });
    try testing.expect(t.exists("launch/sabaoth~fix-auth.json"));
    try testing.expect(!t.exists("launch/sabaoth~fix-auth.json.tmp"));
    const l = try store_mod.takeLaunch(arena, io, t.root, "sabaoth/fix-auth");
    try testing.expectEqualStrings("sabaoth/fix-auth", l.agent);
    try testing.expectEqualStrings(token_b, l.token);
    try testing.expectEqual(.familiar, l.role);
    try testing.expectEqual(.claude, l.kind);
    try testing.expect(!t.exists("launch/sabaoth~fix-auth.json"));
    try testing.expectError(error.FileNotFound, store_mod.takeLaunch(arena, io, t.root, "sabaoth/fix-auth"));
}

test "agent ids that aren't ids are refused" {
    var t = try Tmp.init();
    defer t.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var st = State.init(gpa);
    defer st.deinit();
    var diag: OpenDiag = .{};
    var s = try Store.open(gpa, io, t.root, &st, &diag);
    defer s.close();
    try s.writeServerInfo(.{ .port = 1, .pid = 2, .admin_token = "x", .version = "0.0.0", .started_ms = 3 });
    const before = try t.read(arena, "server.json");

    const bad = [_][]const u8{ "..\\server", "../server", "a/../b", "a//b", "/a", "a/", "A", "a\\b", "", "a/b/c" };
    for (bad) |id| {
        try testing.expectError(error.InvalidAgentId, store_mod.launchFileName(arena, id));
        try testing.expectError(error.InvalidAgentId, s.writeLaunch(arena, .{ .agent = id, .token = "t", .role = .familiar, .kind = .claude }));
        try testing.expectError(error.InvalidAgentId, store_mod.takeLaunch(arena, io, t.root, id));
    }
    try testing.expectEqualStrings(before, try t.read(arena, "server.json"));
    try testing.expectEqualStrings("sabaoth.json", try store_mod.launchFileName(arena, "sabaoth"));
}

test "open reports the last line's ts" {
    var t = try Tmp.init();
    defer t.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var live = State.init(gpa);
    defer live.deinit();
    var diag: OpenDiag = .{};
    var s = try Store.open(gpa, io, t.root, &live, &diag);
    try testing.expectEqual(@as(i64, 0), diag.last_ts);
    var lines: std.ArrayList(event.Line) = .empty;
    try threeLines(&live, arena, &lines, t0);
    var l = lines.items;
    l[l.len - 1].ts = t0 + 5000;
    for (l[0 .. l.len - 1]) |*x| x.ts = t0;
    try s.append(arena, l);
    s.close();

    var fresh = State.init(gpa);
    defer fresh.deinit();
    var s2 = try Store.open(gpa, io, t.root, &fresh, &diag);
    defer s2.close();
    try testing.expectEqual(t0 + 5000, diag.last_ts);
}

test "a failed append leaves the file as it was" {
    var t = try Tmp.init();
    defer t.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var live = State.init(gpa);
    defer live.deinit();
    var diag: OpenDiag = .{};
    var s = try Store.open(gpa, io, t.root, &live, &diag);
    defer s.close();
    var lines: std.ArrayList(event.Line) = .empty;
    try threeLines(&live, arena, &lines, t0);
    try s.append(arena, lines.items[0..1]);
    const len = s.log_len;

    // Swap the log for a read-only handle, so the write fails.
    const good = s.log;
    s.log = try s.dir.openFile(io, "events.jsonl", .{});
    try testing.expect(std.meta.isError(s.append(arena, lines.items[1..])));
    s.log.close(io);
    s.log = good;
    try testing.expectEqual(len, s.log_len);
    try testing.expectEqual(len, try s.log.length(io));
}

test "Codex files land under shared" {
    var t = try Tmp.init();
    defer t.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var st = State.init(gpa);
    defer st.deinit();
    var diag: OpenDiag = .{};
    var s = try Store.open(gpa, io, t.root, &st, &diag);
    defer s.close();

    try s.writeCodex(&.{
        .{ .rel_path = "codex/sabaoth/index.md", .bytes = "# index\n" },
        .{ .rel_path = "codex/sabaoth/fix-auth.md", .bytes = "# fix\n" },
    });
    try testing.expectEqualStrings("# index\n", try t.read(arena, "shared/codex/sabaoth/index.md"));
    try testing.expectEqualStrings("# fix\n", try t.read(arena, "shared/codex/sabaoth/fix-auth.md"));
    try testing.expect(!t.exists("shared/codex/sabaoth/index.md.tmp"));
    try testing.expectError(error.InvalidPath, s.writeCodex(&.{.{ .rel_path = "../server.json", .bytes = "x" }}));
}

test "deleteLaunch removes a launch file and tolerates none" {
    var t = try Tmp.init();
    defer t.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var st = State.init(gpa);
    defer st.deinit();
    var diag: OpenDiag = .{};
    var s = try Store.open(gpa, io, t.root, &st, &diag);
    defer s.close();
    try s.writeLaunch(arena, .{ .agent = "sabaoth", .token = token_a, .role = .archon, .kind = .claude });
    try testing.expect(t.exists("launch/sabaoth.json"));
    store_mod.deleteLaunch(io, t.root, "sabaoth");
    try testing.expect(!t.exists("launch/sabaoth.json"));
    store_mod.deleteLaunch(io, t.root, "sabaoth");
    store_mod.deleteLaunch(io, t.root, "Bad Id");
}
