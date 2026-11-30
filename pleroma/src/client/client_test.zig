//! Client tests: a real API on 127.0.0.1 port 0, with server.json in a tmpDir used as PLEROMA_DATA.

const std = @import("std");
const rt = @import("../rt.zig");
const client_mod = @import("client.zig");
const testkit = @import("../server/testkit.zig");
const net = std.Io.net;

const testing = std.testing;
const io = testing.io;
const gpa = testing.allocator;

fn envFor(data: []const u8) !std.process.Environ.Map {
    var env = try rt.env().clone(gpa);
    errdefer env.deinit();
    _ = env.swapRemove("PLEROMA_AGENT");
    _ = env.swapRemove("PLEROMA_TOKEN");
    try env.put("PLEROMA_DATA", data);
    return env;
}

test "fromEnv picks the user from server.json" {
    var ts: testkit.TestServer = undefined;
    try ts.start();
    defer ts.stop();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try ts.writeServerJson(tmp.dir);
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var env = try envFor(try tmp.dir.realPathFileAlloc(io, ".", arena));
    defer env.deinit();
    const c = try client_mod.Client.fromEnv(arena, io, &env);
    try testing.expect(c.identity == .user);
    const r = try c.get(arena, "/v1/whoami");
    try testing.expectEqual(@as(u16, 200), r.status);
    try testing.expectEqualStrings("user", r.json.object.get("caller").?.string);
    try testing.expect(client_mod.refusalOf(r) == null);
}

test "fromEnv picks the agent from the environment" {
    var ts: testkit.TestServer = undefined;
    try ts.start();
    defer ts.stop();
    try ts.world();
    ts.hub.drain();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try ts.writeServerJson(tmp.dir);
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var env = try envFor(try tmp.dir.realPathFileAlloc(io, ".", arena));
    defer env.deinit();
    try env.put("PLEROMA_AGENT", "sabaoth/fix-auth");
    try env.put("PLEROMA_TOKEN", &ts.sink.token("sabaoth/fix-auth"));
    const c = try client_mod.Client.fromEnv(arena, io, &env);
    try testing.expect(c.identity == .agent);
    try testing.expectEqualStrings("sabaoth/fix-auth", c.identity.agent.id);
    const r = try c.get(arena, "/v1/whoami");
    try testing.expectEqual(@as(u16, 200), r.status);
    try testing.expectEqualStrings("agent", r.json.object.get("caller").?.string);
    try testing.expectEqualStrings("sabaoth/fix-auth", r.json.object.get("agent").?.object.get("id").?.string);

    // A refusal comes back as a Reply with its code and message.
    const bad = try c.get(arena, "/v1/asks");
    try testing.expectEqual(@as(u16, 403), bad.status);
    try testing.expectEqualStrings("forbidden", client_mod.refusalOf(bad).?.code);

    // The admin token in the environment is never used for an agent.
    try env.put("PLEROMA_TOKEN", "wrong");
    const wrong = try (try client_mod.Client.fromEnv(arena, io, &env)).get(arena, "/v1/whoami");
    try testing.expectEqual(@as(u16, 401), wrong.status);
}

test "a command goes through as the caller" {
    var ts: testkit.TestServer = undefined;
    try ts.start();
    defer ts.stop();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const c: client_mod.Client = .{ .port = ts.port, .identity = .{ .user = &ts.admin_token } };
    const r = try c.command(arena, .{ .summon = .{ .name = "Sabaoth", .goal = "g", .cwd = "C:\\w" } });
    try testing.expectEqual(@as(u16, 200), r.status);
    try testing.expect(r.json.object.get("ok").?.bool);
}

test "PLEROMA_AGENT without a token is MissingToken and reads no file" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env = try envFor("Z:\\no\\such\\folder");
    defer env.deinit();
    try env.put("PLEROMA_AGENT", "sabaoth");
    try testing.expectError(error.MissingToken, client_mod.Client.fromEnv(arena, io, &env));
}

test "no server.json is ServerNotRunning" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env = try envFor(try tmp.dir.realPathFileAlloc(io, ".", arena));
    defer env.deinit();
    try testing.expectError(error.ServerNotRunning, client_mod.Client.fromEnv(arena, io, &env));
}

test "a dead port is ServerUnreachable" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Bind a port, then free it.
    const addr: net.IpAddress = .{ .ip4 = .loopback(0) };
    var l = try addr.listen(io, .{});
    const port = l.socket.address.getPort();
    l.deinit(io);
    const c: client_mod.Client = .{ .port = port, .identity = .{ .user = "t" }, .timeout_ms = 10000 };
    try testing.expectError(error.ServerUnreachable, c.get(arena, "/v1/health"));
}

test "a server that never answers times out" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The backlog completes the connect; nothing ever accepts or replies.
    const addr: net.IpAddress = .{ .ip4 = .loopback(0) };
    var l = try addr.listen(io, .{});
    defer l.deinit(io);
    const c: client_mod.Client = .{ .port = l.socket.address.getPort(), .identity = .{ .user = "t" }, .timeout_ms = 500 };
    const start = std.Io.Timestamp.now(io, .awake);
    try testing.expectError(error.Timeout, c.get(arena, "/v1/health"));
    const took = start.durationTo(std.Io.Timestamp.now(io, .awake)).toMilliseconds();
    try testing.expect(took >= 400 and took < 3000);
}

test "a tripwire sees a connection, and only a connection" {
    var tw = try testkit.Tripwire.open();
    defer tw.deinit();
    try testing.expect(!tw.connected(300));
    const addr: net.IpAddress = .{ .ip4 = .loopback(tw.port()) };
    const s = try addr.connect(io, .{ .mode = .stream });
    defer s.close(io);
    try testing.expect(tw.connected(2000));
}
