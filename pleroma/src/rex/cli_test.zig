const std = @import("std");
const run = @import("run.zig");
const rex = @import("rex.zig");
const cli = @import("cli.zig");
const log = @import("../log.zig");
const model = @import("../core/model.zig");

const testing = std.testing;
const gpa = testing.allocator;

const Canned = struct { prefix: []const []const u8, code: u8 = 0, stdout: []const u8 = "", stderr: []const u8 = "" };
const Call = struct { argv: []const []const u8, stdin: ?[]const u8, timeout_ms: u32 };

/// Answers by the argv after the rex path; records every call.
const RecordingRunner = struct {
    canned: []const Canned,
    calls: std.ArrayList(Call) = .empty,

    fn deinit(self: *RecordingRunner) void {
        for (self.calls.items) |c| {
            for (c.argv) |a| gpa.free(a);
            gpa.free(c.argv);
            if (c.stdin) |s| gpa.free(s);
        }
        self.calls.deinit(gpa);
    }

    fn runner(self: *RecordingRunner) run.Runner {
        return .{ .ctx = self, .runFn = runFn };
    }

    fn runFn(ctx: ?*anyopaque, arena: std.mem.Allocator, argv: []const []const u8, stdin: ?[]const u8, timeout_ms: u32) anyerror!run.Result {
        _ = arena;
        const self: *RecordingRunner = @ptrCast(@alignCast(ctx.?));
        const copy = try gpa.alloc([]const u8, argv.len);
        for (argv, 0..) |a, i| copy[i] = try gpa.dupe(u8, a);
        try self.calls.append(gpa, .{ .argv = copy, .stdin = if (stdin) |s| try gpa.dupe(u8, s) else null, .timeout_ms = timeout_ms });
        for (self.canned) |c| {
            if (argv.len < c.prefix.len + 1) continue;
            for (c.prefix, 0..) |p, i| {
                if (!std.mem.eql(u8, p, argv[i + 1])) break;
            } else return .{ .code = c.code, .stdout = c.stdout, .stderr = c.stderr };
        }
        return error.NoCannedAnswer;
    }
};

fn expectArgv(expected: []const []const u8, actual: []const []const u8) !void {
    try testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |e, a| try testing.expectEqualStrings(e, a);
}

const rex_path = "rex.com";

fn client(rr: *RecordingRunner, ml: ?*log.MemoryLog) cli.RexCli {
    return .{ .runner = rr.runner(), .rex_path = rex_path, .submit_pause_ms = 0, .log = if (ml) |m| m.log() else .{} };
}

const new_json = "{\"session_id\":\"session:1\",\"initial_windows\":[{\"window_id\":\"window:1.0\",\"block_ids\":[\"block:1\"],\"revision\":3}]}";
const tab_json = "{\"window_id\":\"window:2\",\"block_ids\":[\"block:7\"],\"revision\":4}";

test "newSession and openTab build Rex's argv and read its JSON" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rr: RecordingRunner = .{ .canned = &.{
        .{ .prefix = &.{"new"}, .stdout = new_json },
        .{ .prefix = &.{ "window", "new" }, .stdout = tab_json },
    } };
    defer rr.deinit();
    var c = client(&rr, null);
    const r = c.rex();

    const s = try r.newSession(arena, "Archon Ada");
    try testing.expectEqualStrings("session:1", s.session);
    try testing.expectEqualStrings("window:1.0", s.initial_window.?);
    try expectArgv(&.{ rex_path, "new", "Archon Ada", "--json" }, rr.calls.items[0].argv);

    const t = try r.openTab(arena, "session:1", "Fam", "C:/work", &.{ "claude", "--model", "x" });
    try testing.expectEqualStrings("window:2", t.window);
    try testing.expectEqualStrings("block:7", t.block);
    try expectArgv(&.{ rex_path, "window", "new", "Fam", "-s", "session:1", "-c", "C:/work", "--shell", "none", "--focus=false", "--json", "--", "claude", "--model", "x" }, rr.calls.items[1].argv);
}

test "typeLine sends the text on stdin, never in argv" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var rr: RecordingRunner = .{ .canned = &.{.{ .prefix = &.{ "block", "call" }, .stdout = "{\"bytes_written\":10}" }} };
    defer rr.deinit();
    var c = client(&rr, null);
    try c.rex().typeLine(arena_state.allocator(), "session:1", "block:2", "-rf --all");
    // The text and the Enter are two writes, so a long line is not swallowed as one paste.
    try testing.expectEqual(@as(usize, 2), rr.calls.items.len);
    const write_argv: []const []const u8 = &.{ rex_path, "block", "call", "-s", "session:1", "-b", "block:2", "write", "-" };
    try expectArgv(write_argv, rr.calls.items[0].argv);
    try testing.expectEqualStrings("{\"data\":\"-rf --all\"}", rr.calls.items[0].stdin.?);
    try expectArgv(write_argv, rr.calls.items[1].argv);
    try testing.expectEqualStrings("{\"data\":\"\\r\"}", rr.calls.items[1].stdin.?);
    try testing.expectEqual(rex.call_timeout_ms, rr.calls.items[0].timeout_ms);
    try testing.expectEqual(rex.call_timeout_ms, rr.calls.items[1].timeout_ms);
}

fn statusWith(arena: std.mem.Allocator, body: []const u8) !rex.StatusAnswer {
    var rr: RecordingRunner = .{ .canned = &.{.{ .prefix = &.{ "block", "call" }, .stdout = body }} };
    defer rr.deinit();
    var c = client(&rr, null);
    const a = try c.rex().programStatus(arena, "session:1", "block:2");
    try expectArgv(&.{ rex_path, "block", "call", "-s", "session:1", "-b", "block:2", "program_status" }, rr.calls.items[0].argv);
    return a;
}

test "programStatus picks the latest record" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // The later record is listed first, and its offset differs: only parsed times order them.
    const two = try statusWith(arena,
        \\{"records":[
        \\{"state":"blocked","kind":"question","msg":"approve Write: x","app":"claude","updated_at":"2026-11-27T11:19:00.5-06:00"},
        \\{"state":"working","app":"claude","updated_at":"2026-11-27T17:18:43.9173256Z"}]}
    );
    try testing.expectEqual(model.ProgramState.blocked, two.record.state);
    try testing.expectEqual(model.ProgramKind.question, two.record.kind.?);
    try testing.expectEqualStrings("approve Write: x", two.record.msg);

    const none = try statusWith(arena, "{\"records\":[]}");
    try testing.expect(none == .none);

    const unknown = try statusWith(arena, "{\"records\":[{\"state\":\"sleepy\",\"updated_at\":\"2026-11-27T11:19:00Z\"}]}");
    try testing.expect(unknown == .unknown);

    const perm = try statusWith(arena, "{\"records\":[{\"state\":\"blocked\",\"kind\":\"permission\",\"updated_at\":\"2026-11-27T11:19:00Z\"}]}");
    try testing.expectEqual(model.ProgramKind.permission, perm.record.kind.?);
    const weird = try statusWith(arena, "{\"records\":[{\"state\":\"blocked\",\"kind\":\"weird\",\"updated_at\":\"2026-11-27T11:19:00Z\"}]}");
    try testing.expectEqual(model.ProgramState.blocked, weird.record.state);
    try testing.expect(weird.record.kind == null);
}

fn aliveWith(arena: std.mem.Allocator, body: []const u8) !bool {
    var rr: RecordingRunner = .{ .canned = &.{.{ .prefix = &.{ "block", "call" }, .stdout = body }} };
    defer rr.deinit();
    var c = client(&rr, null);
    const a = try c.rex().processAlive(arena, "session:1", "block:2");
    try expectArgv(&.{ rex_path, "block", "call", "-s", "session:1", "-b", "block:2", "process" }, rr.calls.items[0].argv);
    return a;
}

test "processAlive reads child and last_exit" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const child = "{\"pid\":42,\"name\":\"claude\",\"path\":\"C:/c\",\"cwd\":\"C:/w\"}";
    try testing.expect(try aliveWith(arena, "{\"last_exit\":null,\"child\":" ++ child ++ ",\"foreground\":{},\"home\":\"h\"}"));
    try testing.expect(!try aliveWith(arena, "{\"last_exit\":null,\"child\":null,\"foreground\":{},\"home\":\"h\"}"));
    try testing.expect(!try aliveWith(arena, "{\"last_exit\":0,\"child\":" ++ child ++ "}"));
    try testing.expect(!try aliveWith(arena, "{\"last_exit\":{\"code\":1},\"child\":null}"));
}

test "not found is NotFound, other failures are RexFailed" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var ml = log.MemoryLog.init(gpa);
    defer ml.deinit();

    var gone: RecordingRunner = .{ .canned = &.{.{ .prefix = &.{}, .code = 3, .stderr = "Error: block target \"block:x\" not found\n" }} };
    defer gone.deinit();
    var c = client(&gone, &ml);
    const r = c.rex();
    try testing.expectError(error.NotFound, r.programStatus(arena, "session:1", "block:x"));
    // For closing, gone is as good as closed.
    try r.closeWindow(arena, "session:1", "window:9");
    try r.killSession(arena, "session:1");

    var bad: RecordingRunner = .{ .canned = &.{.{ .prefix = &.{}, .code = 1, .stderr = "boom\nmore\n" }} };
    defer bad.deinit();
    var c2 = client(&bad, &ml);
    try testing.expectError(error.RexFailed, c2.rex().programStatus(arena, "session:1", "block:x"));
    try testing.expect(ml.contains("rex block call: exit 1: boom"));
    try testing.expectError(error.RexFailed, c2.rex().killSession(arena, "session:1"));
    try testing.expectError(error.RexFailed, c2.rex().closeWindow(arena, "session:1", "window:1"));
}

test "not found is read from stdout or stderr" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var out: RecordingRunner = .{ .canned = &.{.{ .prefix = &.{}, .code = 3, .stdout = "Error: session target \"session:1\" not found" }} };
    defer out.deinit();
    var c = client(&out, null);
    try testing.expectError(error.NotFound, c.rex().sessionInfo(arena, "session:1"));
    // Exit 3 without the words is a plain failure.
    var other: RecordingRunner = .{ .canned = &.{.{ .prefix = &.{}, .code = 3, .stderr = "something else" }} };
    defer other.deinit();
    var c2 = client(&other, null);
    try testing.expectError(error.RexFailed, c2.rex().sessionInfo(arena, "session:1"));
    // Exit 3 with "not found" in some other sentence isn't Rex's target form.
    var stray: RecordingRunner = .{ .canned = &.{.{ .prefix = &.{}, .code = 3, .stderr = "some other thing not found" }} };
    defer stray.deinit();
    var c4 = client(&stray, null);
    try testing.expectError(error.RexFailed, c4.rex().sessionInfo(arena, "session:1"));
    // "not found" with another exit code is a plain failure too.
    var odd: RecordingRunner = .{ .canned = &.{.{ .prefix = &.{}, .code = 1, .stderr = "not found" }} };
    defer odd.deinit();
    var c3 = client(&odd, null);
    try testing.expectError(error.RexFailed, c3.rex().sessionInfo(arena, "session:1"));
}

test "output that doesn't parse is BadRexOutput" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rr: RecordingRunner = .{ .canned = &.{.{ .prefix = &.{}, .stdout = "this is not json" }} };
    defer rr.deinit();
    var c = client(&rr, null);
    const r = c.rex();
    try testing.expectError(error.BadRexOutput, r.newSession(arena, "x"));
    try testing.expectError(error.BadRexOutput, r.openTab(arena, "s", "l", "c", &.{"a"}));
    try testing.expectError(error.BadRexOutput, r.programStatus(arena, "s", "b"));
    try testing.expectError(error.BadRexOutput, r.processAlive(arena, "s", "b"));
    try testing.expectError(error.BadRexOutput, r.sessionInfo(arena, "s"));
    try testing.expectError(error.BadRexOutput, r.appClients(arena));
    // Valid JSON of the wrong shape.
    var shape: RecordingRunner = .{ .canned = &.{.{ .prefix = &.{}, .stdout = "{\"window_id\":\"w\",\"block_ids\":[]}" }} };
    defer shape.deinit();
    var c2 = client(&shape, null);
    try testing.expectError(error.BadRexOutput, c2.rex().openTab(arena, "s", "l", "c", &.{"a"}));
}

test "sessionInfo reads label and active window" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rr: RecordingRunner = .{ .canned = &.{.{ .prefix = &.{ "window", "ls" }, .stdout = "{\"revision\":1,\"session_id\":\"session:1\",\"label\":\"Archon Ada\",\"active_window_id\":\"window:1.0\",\"windows\":[]}" }} };
    defer rr.deinit();
    var c = client(&rr, null);
    const info = try c.rex().sessionInfo(arena, "session:1");
    try testing.expectEqualStrings("Archon Ada", info.label);
    try testing.expectEqualStrings("window:1.0", info.active_window.?);
    try expectArgv(&.{ rex_path, "window", "ls", "-s", "session:1", "--json" }, rr.calls.items[0].argv);
    var nul: RecordingRunner = .{ .canned = &.{.{ .prefix = &.{}, .stdout = "{\"label\":\"L\",\"active_window_id\":null}" }} };
    defer nul.deinit();
    var c2 = client(&nul, null);
    try testing.expect((try c2.rex().sessionInfo(arena, "s")).active_window == null);
}

test "appClients lists the connected apps" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rr: RecordingRunner = .{ .canned = &.{.{ .prefix = &.{ "client", "ls" }, .stdout =
        \\{"clients":[
        \\{"client_id":"c1","info":{"kind":"cli","name":"rex"},"connection_state":"connected","connected_at":"2026-11-27T11:18:43.9173256-06:00","session_ids":[]},
        \\{"client_id":"a1","info":{"kind":"app","platform":"windows","name":"rex-native","version":"0.1.1","label":"DESKTOP"},"connection_state":"connected","connected_at":"2026-11-27T11:00:00-06:00","session_ids":["session:1","session:2"]},
        \\{"client_id":"a2","info":{"kind":"app","name":"rex-native","label":"LAPTOP"},"connection_state":"connected","connected_at":"2026-11-27T11:00:00-06:00","session_ids":[]},
        \\{"client_id":"a3","info":{"kind":"app","name":"rex-native","label":"OLD"},"connection_state":"disconnected","connected_at":"2026-11-27T10:00:00-06:00","session_ids":["session:9"]}]}
    }} };
    defer rr.deinit();
    var c = client(&rr, null);
    const apps = try c.rex().appClients(arena);
    try testing.expectEqual(@as(usize, 2), apps.len);
    try testing.expectEqualStrings("a1", apps[0].id);
    try testing.expectEqualStrings("DESKTOP", apps[0].label);
    try testing.expectEqual(@as(usize, 2), apps[0].sessions.len);
    try testing.expectEqualStrings("session:2", apps[0].sessions[1]);
    try testing.expectEqualStrings("a2", apps[1].id);
    try testing.expectEqual(@as(usize, 0), apps[1].sessions.len);
    try expectArgv(&.{ rex_path, "client", "ls", "--json" }, rr.calls.items[0].argv);

    var none: RecordingRunner = .{ .canned = &.{.{ .prefix = &.{}, .stdout = "{\"clients\":[{\"client_id\":\"c1\",\"info\":{\"kind\":\"cli\"},\"connection_state\":\"connected\"}]}" }} };
    defer none.deinit();
    var c2 = client(&none, null);
    try testing.expectEqual(@as(usize, 0), (try c2.rex().appClients(arena)).len);
}

test "rfc3339Ms reads Rex's timestamps" {
    const a = try rex.rfc3339Ms("2026-11-27T11:18:43.9173256-06:00");
    const b = try rex.rfc3339Ms("2026-11-27T17:18:43.917Z");
    try testing.expectEqual(a, b);
    // 2026-11-27T17:18:43Z
    try testing.expectEqual(@as(i64, 1795799923917), a);
    const nofrac = try rex.rfc3339Ms("2026-11-27T11:18:43-06:00");
    try testing.expectEqual(@as(i64, 1795799923000), nofrac);
    try testing.expectEqual(@as(i64, 1795799923000 + 30 * 60_000), try rex.rfc3339Ms("2026-11-27T17:48:43+00:00"));
    try testing.expectEqual(@as(i64, 1795799923000), try rex.rfc3339Ms("2026-11-27T22:48:43+05:30"));
    try testing.expectError(error.BadTimestamp, rex.rfc3339Ms("nope"));
    try testing.expectError(error.BadTimestamp, rex.rfc3339Ms(""));
    try testing.expectError(error.BadTimestamp, rex.rfc3339Ms("2026-11-27T11:18:43"));
}

test "every call carries the deadline" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rr: RecordingRunner = .{ .canned = &.{
        .{ .prefix = &.{"new"}, .stdout = new_json },
        .{ .prefix = &.{ "window", "new" }, .stdout = tab_json },
        .{ .prefix = &.{ "window", "ls" }, .stdout = "{\"label\":\"L\",\"active_window_id\":null}" },
        .{ .prefix = &.{ "block", "call", "-s", "s", "-b", "b", "program_status" }, .stdout = "{\"records\":[]}" },
        .{ .prefix = &.{ "block", "call", "-s", "s", "-b", "b", "process" }, .stdout = "{\"child\":null}" },
        .{ .prefix = &.{"client"}, .stdout = "{\"clients\":[]}" },
        .{ .prefix = &.{ "api", "call", "session.new_layer" }, .stdout = "{\"layer_id\":\"layer:1\",\"block_ids\":[\"block:3\"]}" },
        .{ .prefix = &.{} },
    } };
    defer rr.deinit();
    var c = client(&rr, null);
    const r = c.rex();
    _ = try r.newSession(arena, "l");
    _ = try r.openTab(arena, "s", "l", "c", &.{"a"});
    try r.rename(arena, "s", "w", "l");
    try r.closeWindow(arena, "s", "w");
    try r.killSession(arena, "s");
    try r.typeLine(arena, "s", "b", "t");
    _ = try r.programStatus(arena, "s", "b");
    _ = try r.processAlive(arena, "s", "b");
    _ = try r.sessionInfo(arena, "s");
    _ = try r.appClients(arena);
    try r.select(arena, "C", "S", "W");
    try r.focusWindow(arena, "s", "w");
    _ = try r.newLayer(arena, "s", "w", .{ 0, 0, 1, 1 }, &.{"a"});
    try r.setLayerState(arena, "s", "layer:1", .minimized);
    try testing.expectEqual(@as(usize, 15), rr.calls.items.len);
    for (rr.calls.items) |call| try testing.expectEqual(rex.call_timeout_ms, call.timeout_ms);
    try expectArgv(&.{ rex_path, "-C", "C", "do", "--timeout", "4s", "session.select", "session_id=S", "window_id=W" }, rr.calls.items[11].argv);
    try expectArgv(&.{ rex_path, "window", "focus", "-s", "s", "w" }, rr.calls.items[12].argv);
    try expectArgv(&.{ rex_path, "window", "rename", "-s", "s", "w", "l" }, rr.calls.items[2].argv);
    try expectArgv(&.{ rex_path, "window", "close", "-s", "s", "w" }, rr.calls.items[3].argv);
    try expectArgv(&.{ rex_path, "kill", "s" }, rr.calls.items[4].argv);
}

test "a runner failure is RexFailed and logged" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var ml = log.MemoryLog.init(gpa);
    defer ml.deinit();
    var rr: RecordingRunner = .{ .canned = &.{} };
    defer rr.deinit();
    var c = client(&rr, &ml);
    try testing.expectError(error.RexFailed, c.rex().sessionInfo(arena_state.allocator(), "s"));
    try testing.expect(ml.contains("rex window ls:"));
}

test "layers wrap session.new_layer and set_layer_state" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rr: RecordingRunner = .{ .canned = &.{
        .{ .prefix = &.{ "api", "call", "session.new_layer" }, .stdout = "{\"layer_id\":\"layer:4\",\"block_ids\":[\"block:9\"],\"revision\":2}" },
        .{ .prefix = &.{ "api", "call", "session.set_layer_state" }, .stdout = "{}" },
    } };
    defer rr.deinit();
    var c = client(&rr, null);
    const r = c.rex();
    const l = try r.newLayer(arena, "session:1", "window:2", .{ 0.55, 0.05, 0.4, 0.9 }, &.{ "pleroma", "panel", "--x \"q\"" });
    try testing.expectEqualStrings("layer:4", l.layer);
    try testing.expectEqualStrings("block:9", l.block);
    const argv = rr.calls.items[0].argv;
    try testing.expectEqual(@as(usize, 5), argv.len);
    try expectArgv(&.{ rex_path, "api", "call", "session.new_layer" }, argv[0..4]);
    const Body = struct {
        session_id: []const u8,
        window_id: []const u8,
        bounds: [4]f32,
        focus: bool,
        layout: struct { block: struct { flavor: []const u8, options: struct { command: []const []const u8 } } },
    };
    const body = try std.json.parseFromSliceLeaky(Body, arena, argv[4], .{ .allocate = .alloc_always });
    try testing.expectEqualStrings("session:1", body.session_id);
    try testing.expectEqualStrings("window:2", body.window_id);
    try testing.expectEqual(@as(f32, 0.55), body.bounds[0]);
    try testing.expectEqual(@as(f32, 0.05), body.bounds[1]);
    try testing.expectEqual(@as(f32, 0.4), body.bounds[2]);
    try testing.expectEqual(@as(f32, 0.9), body.bounds[3]);
    try testing.expect(!body.focus);
    try testing.expectEqualStrings("com.superlogical.terminal.shell", body.layout.block.flavor);
    try testing.expectEqual(@as(usize, 3), body.layout.block.options.command.len);
    try testing.expectEqualStrings("--x \"q\"", body.layout.block.options.command[2]);

    try r.setLayerState(arena, "session:1", "layer:4", .minimized);
    try r.setLayerState(arena, "session:1", "layer:4", .normal);
    const S = struct { session_id: []const u8, layer_id: []const u8, state: []const u8 };
    const a1 = rr.calls.items[1].argv;
    try expectArgv(&.{ rex_path, "api", "call", "session.set_layer_state" }, a1[0..4]);
    const s1 = try std.json.parseFromSliceLeaky(S, arena, a1[4], .{ .allocate = .alloc_always });
    try testing.expectEqualStrings("session:1", s1.session_id);
    try testing.expectEqualStrings("layer:4", s1.layer_id);
    try testing.expectEqualStrings("minimized", s1.state);
    const s2 = try std.json.parseFromSliceLeaky(S, arena, rr.calls.items[2].argv[4], .{ .allocate = .alloc_always });
    try testing.expectEqualStrings("normal", s2.state);
}

test "listSessions and listWindows parse Rex's JSON" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rr: RecordingRunner = .{ .canned = &.{
        .{ .prefix = &.{ "ls", "--json" }, .stdout = "{\"sessions\":[{\"session_id\":\"session:1\",\"label\":\"Pleroma\",\"revision\":2},{\"session_id\":\"session:2\",\"label\":\"Archon Ada\"}]}" },
        .{ .prefix = &.{ "window", "ls", "-s", "session:1" }, .stdout = "{\"session_id\":\"session:1\",\"windows\":[{\"window_id\":\"window:3\",\"label\":\"Pleroma · UI\",\"focused_block_id\":\"block:9\"},{\"window_id\":\"window:4\",\"label\":\"empty\",\"focused_block_id\":null}]}" },
        .{ .prefix = &.{ "window", "ls", "-s", "session:9" }, .code = 3, .stderr = "error: target \"session:9\" not found" },
    } };
    defer rr.deinit();
    var c = client(&rr, null);

    const sessions = try c.rex().listSessions(arena);
    try testing.expectEqual(@as(usize, 2), sessions.len);
    try testing.expectEqualStrings("session:1", sessions[0].id);
    try testing.expectEqualStrings("Pleroma", sessions[0].label);
    try testing.expectEqualStrings("Archon Ada", sessions[1].label);
    try expectArgv(&.{ rex_path, "ls", "--json" }, rr.calls.items[0].argv);

    const windows = try c.rex().listWindows(arena, "session:1");
    try testing.expectEqual(@as(usize, 2), windows.len);
    try testing.expectEqualStrings("window:3", windows[0].id);
    try testing.expectEqualStrings("Pleroma · UI", windows[0].label);
    try testing.expectEqualStrings("block:9", windows[0].block.?);
    try testing.expect(windows[1].block == null);
    try expectArgv(&.{ rex_path, "window", "ls", "-s", "session:1", "--json" }, rr.calls.items[1].argv);

    try testing.expectError(error.NotFound, c.rex().listWindows(arena, "session:9"));
}
