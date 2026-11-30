//! Spawns the built exe's hook against no server, a stalled one and a live one.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const rt = @import("../rt.zig");
const hooks = @import("../server/hooks.zig");
const testkit = @import("../server/testkit.zig");
const net = std.Io.net;

const testing = std.testing;
const io = testing.io;
const gpa = testing.allocator;
const win = std.os.windows;

extern "kernel32" fn WaitForSingleObject(handle: win.HANDLE, ms: win.DWORD) callconv(.winapi) win.DWORD;

const Result = struct { code: u8, out: []const u8, err: []const u8 };

const Run = struct {
    /// PLEROMA_DATA for the child.
    data: []const u8,
    agent: ?[]const u8 = null,
    token: ?[]const u8 = null,
    stdin: []const u8 = "",
    wait_ms: u32 = 8000,
};

/// Runs "pleroma hook <kind> <event>" with stdout and stderr in files of tmp.
fn runHook(arena: std.mem.Allocator, tmp: *testing.TmpDir, kind: []const u8, ev: []const u8, run: Run) !Result {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var env = try rt.env().clone(gpa);
    defer env.deinit();
    _ = env.swapRemove("PLEROMA_AGENT");
    _ = env.swapRemove("PLEROMA_TOKEN");
    try env.put("PLEROMA_DATA", run.data);
    if (run.agent) |a| try env.put("PLEROMA_AGENT", a);
    if (run.token) |t| try env.put("PLEROMA_TOKEN", t);

    const out_file = try tmp.dir.createFile(io, "hook.out", .{});
    defer out_file.close(io);
    const err_file = try tmp.dir.createFile(io, "hook.err", .{});
    defer err_file.close(io);
    var child = try std.process.spawn(io, .{
        .argv = &.{ build_options.pleroma_exe, "hook", kind, ev },
        .environ_map = &env,
        .stdin = .pipe,
        .stdout = .{ .file = out_file },
        .stderr = .{ .file = err_file },
    });
    defer child.kill(io);
    {
        // The child may exit without reading; a broken pipe then is fine.
        child.stdin.?.writeStreamingAll(io, run.stdin) catch {};
        child.stdin.?.close(io);
        child.stdin = null;
    }
    if (WaitForSingleObject(child.id.?, run.wait_ms) != 0) return error.Timeout;
    const code: u8 = switch (try child.wait(io)) {
        .exited => |c| c,
        else => return error.UnexpectedTerm,
    };
    return .{
        .code = code,
        .out = try tmp.dir.readFileAlloc(io, "hook.out", arena, .limited(1 << 20)),
        .err = try tmp.dir.readFileAlloc(io, "hook.err", arena, .limited(1 << 20)),
    };
}

fn expectInert(r: Result, expected: []const u8) !void {
    try testing.expectEqual(@as(u8, 0), r.code);
    try testing.expectEqualStrings(expected, r.out);
    try testing.expectEqualStrings("", r.err);
}

const claude_events = [_][]const u8{ "pre-tool", "post-tool", "stop", "prompt" };
const agy_events = [_][]const u8{ "pre-tool", "post-tool", "stop", "pre-invocation", "post-invocation", "session-start" };

test "with PLEROMA_AGENT unset every event prints its inert output" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const absent = try std.fs.path.join(arena, &.{ root, "absent" });

    for (claude_events) |e| {
        const want = hooks.inertOutput(.claude, hooks.parseEvent(.claude, e).?);
        try expectInert(try runHook(arena, &tmp, "claude", e, .{ .data = absent }), want);
    }
    for (agy_events) |e| {
        const want = hooks.inertOutput(.agy, hooks.parseEvent(.agy, e).?);
        try expectInert(try runHook(arena, &tmp, "agy", e, .{ .data = absent }), want);
    }
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "absent", .{}));
    // An unknown pair prints nothing and exits 0.
    try expectInert(try runHook(arena, &tmp, "claude", "nope", .{ .data = absent }), "");
}

test "with PLEROMA_AGENT unset a hook reads no server.json and opens no socket" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tw = try testkit.Tripwire.open();
    defer tw.deinit();
    try tw.writeServerJson(tmp.dir);
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);

    for (claude_events) |e| {
        const want = hooks.inertOutput(.claude, hooks.parseEvent(.claude, e).?);
        try expectInert(try runHook(arena, &tmp, "claude", e, .{ .data = root }), want);
    }
    for (agy_events) |e| {
        const want = hooks.inertOutput(.agy, hooks.parseEvent(.agy, e).?);
        try expectInert(try runHook(arena, &tmp, "agy", e, .{ .data = root }), want);
    }
    try testing.expect(!tw.connected(500));

    // The same wiring with an agent set does connect, so the check can see one.
    _ = try runHook(arena, &tmp, "agy", "stop", .{ .data = root, .agent = "sabaoth", .token = "t", .wait_ms = 4000 });
    try testing.expect(tw.connected(500));
}

test "no server prints the inert output" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const run: Run = .{ .data = root, .agent = "sabaoth", .token = "t" };
    try expectInert(try runHook(arena, &tmp, "agy", "pre-tool", run), "");
    try expectInert(try runHook(arena, &tmp, "agy", "stop", run), "{}");
}

test "a stalled server prints the inert output within 3 s" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const addr: net.IpAddress = .{ .ip4 = .loopback(0) };
    var l = try addr.listen(io, .{});
    defer l.deinit(io);
    const text = try std.fmt.allocPrint(arena, "{{\"port\":{d},\"pid\":1,\"admin_token\":\"a\",\"version\":\"0.0.0\",\"started_ms\":1}}", .{l.socket.address.getPort()});
    try tmp.dir.writeFile(io, .{ .sub_path = "server.json", .data = text });
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);

    const start = std.Io.Timestamp.now(io, .awake);
    const r = try runHook(arena, &tmp, "agy", "stop", .{ .data = root, .agent = "sabaoth", .token = "t", .wait_ms = 3000 });
    try expectInert(r, "{}");
    try testing.expect(start.durationTo(std.Io.Timestamp.now(io, .awake)).toMilliseconds() < 3000);
}

test "a refused token prints the inert output" {
    var ts: testkit.TestServer = undefined;
    try ts.start();
    defer ts.stop();
    try ts.world();
    try ts.ok(.{ .agent = "sabaoth/fix-auth" }, .{ .done = .{ .summary = "finished" } });
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try ts.writeServerJson(tmp.dir);
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const tok = ts.sink.token("sabaoth/fix-auth");
    const r = try runHook(arena, &tmp, "claude", "stop", .{ .data = root, .agent = "sabaoth/fix-auth", .token = &tok });
    try expectInert(r, "");
}

const notice = "{\"hookSpecificOutput\":{\"hookEventName\":\"PostToolUse\",\"additionalContext\":\"\u{1F4EC} 1 new message from Sabaoth. Call pleroma_inbox.\"}}";

fn mailedWorld(ts: *testkit.TestServer) !void {
    try ts.world();
    try ts.ok(.{ .agent = "sabaoth" }, .{ .send = .{ .to = "fix-auth", .text = "one" } });
    ts.hub.drain();
}

test "a live server's decision is printed" {
    var ts: testkit.TestServer = undefined;
    try ts.start();
    defer ts.stop();
    try mailedWorld(&ts);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try ts.writeServerJson(tmp.dir);
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const tok = ts.sink.token("sabaoth/fix-auth");
    const r = try runHook(arena, &tmp, "claude", "post-tool", .{ .data = root, .agent = "sabaoth/fix-auth", .token = &tok, .stdin = "{\"tool_name\":\"Bash\"}" });
    try expectInert(r, notice);
}

test "empty and huge stdin still get the decision" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const huge_len = 2 << 20;
    const head = "{\"tool_name\":\"Bash\",\"tool_response\":\"";
    const huge = try arena.alloc(u8, head.len + huge_len + 2);
    @memcpy(huge[0..head.len], head);
    @memset(huge[head.len..][0..huge_len], 'x');
    @memcpy(huge[head.len + huge_len ..][0..2], "\"}");
    const payloads = [_][]const u8{ "", huge, "not json" };

    for (payloads) |payload| {
        var ts: testkit.TestServer = undefined;
        try ts.start();
        defer ts.stop();
        try mailedWorld(&ts);
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try ts.writeServerJson(tmp.dir);
        const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
        const tok = ts.sink.token("sabaoth/fix-auth");
        const r = try runHook(arena, &tmp, "claude", "post-tool", .{ .data = root, .agent = "sabaoth/fix-auth", .token = &tok, .stdin = payload });
        try expectInert(r, notice);
    }
}

test "PLEROMA_AGENT without a token prints the inert output" {
    var ts: testkit.TestServer = undefined;
    try ts.start();
    defer ts.stop();
    try mailedWorld(&ts);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // server.json holds the admin token; the relay must not use it for an agent.
    try ts.writeServerJson(tmp.dir);
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try expectInert(try runHook(arena, &tmp, "claude", "stop", .{ .data = root, .agent = "sabaoth/fix-auth" }), "");
    try expectInert(try runHook(arena, &tmp, "claude", "post-tool", .{ .data = root, .agent = "sabaoth/fix-auth" }), "");
}
