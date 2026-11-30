const std = @import("std");
const mcp = @import("server.zig");

const testing = std.testing;
const Value = std.json.Value;

const echo_schema =
    \\{"type":"object","properties":{"text":{"type":"string"}},"required":["text"]}
;

/// Context for the test echo tool: records what the last call saw.
const EchoCtx = struct {
    calls: usize = 0,
    last_meta: ?Value = null,
};

fn echoTool(ctx: ?*anyopaque, arena: std.mem.Allocator, call: mcp.ToolCall) anyerror!mcp.ToolResult {
    _ = arena;
    const c: *EchoCtx = @ptrCast(@alignCast(ctx.?));
    c.calls += 1;
    c.last_meta = call.meta;
    const text = call.arguments.object.get("text") orelse return error.MissingText;
    return .{ .text = text.string };
}

fn failingTool(ctx: ?*anyopaque, arena: std.mem.Allocator, call: mcp.ToolCall) anyerror!mcp.ToolResult {
    _ = ctx;
    _ = arena;
    _ = call;
    return error.ProbeFailed;
}

/// A server with the echo tool registered. Callers deinit.
fn echoServer(ctx: *EchoCtx, opts: mcp.Options) !mcp.Server {
    var s = mcp.Server.init(testing.allocator, opts);
    errdefer s.deinit();
    try s.addTool(.{
        .name = "echo",
        .description = "Returns its text argument.",
        .input_schema_json = echo_schema,
        .func = echoTool,
        .ctx = ctx,
    });
    return s;
}

/// Runs one line through the server and parses the response, which must exist.
fn roundTrip(s: *mcp.Server, arena: std.mem.Allocator, line: []const u8) !Value {
    const out = (try s.handleLine(arena, line)) orelse return error.NoResponse;
    try testing.expect(std.mem.findScalar(u8, out, '\n') == null);
    const v = try std.json.parseFromSliceLeaky(Value, arena, out, .{});
    try testing.expectEqualStrings("2.0", v.object.get("jsonrpc").?.string);
    return v;
}

fn field(v: Value, name: []const u8) !Value {
    if (v != .object) return error.NotAnObject;
    return v.object.get(name) orelse error.MissingField;
}

const init_line =
    \\{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"t","version":"1"}}}
;

test "initialize echoes a supported protocol version" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var ctx: EchoCtx = .{};
    var s = try echoServer(&ctx, .{});
    defer s.deinit();

    const v = try roundTrip(&s, arena, init_line);
    try testing.expectEqual(@as(i64, 1), (try field(v, "id")).integer);
    const result = try field(v, "result");
    try testing.expectEqualStrings("2025-06-18", (try field(result, "protocolVersion")).string);
    const caps = try field(result, "capabilities");
    try testing.expect((try field(caps, "tools")) == .object);
    try testing.expectEqualStrings("pleroma", (try field(try field(result, "serverInfo"), "name")).string);
}

test "initialize falls back for unknown version" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var ctx: EchoCtx = .{};
    var s = try echoServer(&ctx, .{});
    defer s.deinit();

    const v = try roundTrip(&s, arena,
        \\{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"1999-01-01","capabilities":{},"clientInfo":{"name":"t","version":"1"}}}
    );
    try testing.expectEqualStrings(mcp.fallback_version, (try field(try field(v, "result"), "protocolVersion")).string);
    try testing.expectEqualStrings("2025-06-18", (try field(try field(v, "result"), "protocolVersion")).string);
}

test "channel capability only when enabled" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var ctx: EchoCtx = .{};

    var on = try echoServer(&ctx, .{ .channel = true });
    defer on.deinit();
    const v_on = try roundTrip(&on, arena, init_line);
    const caps_on = try field(try field(v_on, "result"), "capabilities");
    const channel = try field(try field(caps_on, "experimental"), "claude/channel");
    try testing.expect(channel == .object);
    try testing.expectEqual(@as(usize, 0), channel.object.count());

    var off = try echoServer(&ctx, .{ .channel = false });
    defer off.deinit();
    const v_off = try roundTrip(&off, arena, init_line);
    const caps_off = try field(try field(v_off, "result"), "capabilities");
    if (caps_off.object.get("experimental")) |exp| {
        try testing.expect(exp.object.get("claude/channel") == null);
    }
}

test "initialized notification yields no response" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var ctx: EchoCtx = .{};
    var s = try echoServer(&ctx, .{});
    defer s.deinit();

    const out = try s.handleLine(arena_state.allocator(),
        \\{"jsonrpc":"2.0","method":"notifications/initialized"}
    );
    try testing.expect(out == null);
}

test "unknown notification yields no response" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var ctx: EchoCtx = .{};
    var s = try echoServer(&ctx, .{});
    defer s.deinit();

    const out = try s.handleLine(arena_state.allocator(),
        \\{"jsonrpc":"2.0","method":"notifications/something_new","params":{"x":1}}
    );
    try testing.expect(out == null);
}

test "tools/list lists registered tools" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var ctx: EchoCtx = .{};
    var s = try echoServer(&ctx, .{});
    defer s.deinit();

    const v = try roundTrip(&s, arena,
        \\{"jsonrpc":"2.0","id":2,"method":"tools/list"}
    );
    try testing.expectEqual(@as(i64, 2), (try field(v, "id")).integer);
    const tools = (try field(try field(v, "result"), "tools")).array.items;
    try testing.expectEqual(@as(usize, 1), tools.len);
    try testing.expectEqualStrings("echo", (try field(tools[0], "name")).string);
    try testing.expectEqualStrings("object", (try field(try field(tools[0], "inputSchema"), "type")).string);
}

test "tools/list keeps a multi-line schema on one line" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var s = mcp.Server.init(testing.allocator, .{});
    defer s.deinit();
    try s.addTool(.{
        .name = "fail",
        .description = "Always fails.",
        .input_schema_json = "{\n  \"type\": \"object\"\n}\n",
        .func = failingTool,
    });

    // roundTrip asserts the response line has no newline.
    const v = try roundTrip(&s, arena,
        \\{"jsonrpc":"2.0","id":2,"method":"tools/list"}
    );
    const tools = (try field(try field(v, "result"), "tools")).array.items;
    try testing.expectEqualStrings("object", (try field(try field(tools[0], "inputSchema"), "type")).string);
}

test "tools/call runs the tool and passes _meta" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var ctx: EchoCtx = .{};
    var s = try echoServer(&ctx, .{});
    defer s.deinit();

    const v = try roundTrip(&s, arena,
        \\{"jsonrpc":"2.0","id":"a","method":"tools/call","params":{"name":"echo","arguments":{"text":"hi"},"_meta":{"k":"v"}}}
    );
    try testing.expectEqualStrings("a", (try field(v, "id")).string);
    const result = try field(v, "result");
    const content = (try field(result, "content")).array.items;
    try testing.expectEqual(@as(usize, 1), content.len);
    try testing.expectEqualStrings("text", (try field(content[0], "type")).string);
    try testing.expectEqualStrings("hi", (try field(content[0], "text")).string);
    try testing.expectEqual(false, (try field(result, "isError")).bool);

    try testing.expectEqual(@as(usize, 1), ctx.calls);
    const meta = ctx.last_meta orelse return error.MetaNotPassed;
    try testing.expectEqualStrings("v", (try field(meta, "k")).string);
}

test "tool error becomes an isError result" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var s = mcp.Server.init(testing.allocator, .{});
    defer s.deinit();
    try s.addTool(.{
        .name = "fail",
        .description = "Always fails.",
        .input_schema_json = "{\"type\":\"object\"}",
        .func = failingTool,
    });

    const v = try roundTrip(&s, arena,
        \\{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"fail","arguments":{}}}
    );
    try testing.expect(v.object.get("error") == null);
    const result = try field(v, "result");
    try testing.expectEqual(true, (try field(result, "isError")).bool);
    const content = (try field(result, "content")).array.items;
    try testing.expect(std.mem.find(u8, (try field(content[0], "text")).string, "ProbeFailed") != null);
}

test "unknown tool" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var ctx: EchoCtx = .{};
    var s = try echoServer(&ctx, .{});
    defer s.deinit();

    const v = try roundTrip(&s, arena,
        \\{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"nope","arguments":{}}}
    );
    try testing.expectEqual(@as(i64, 5), (try field(v, "id")).integer);
    try testing.expectEqual(@as(i64, -32602), (try field(try field(v, "error"), "code")).integer);
    try testing.expectEqual(@as(usize, 0), ctx.calls);
}

test "unknown method" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var ctx: EchoCtx = .{};
    var s = try echoServer(&ctx, .{});
    defer s.deinit();

    const v = try roundTrip(&s, arena,
        \\{"jsonrpc":"2.0","id":3,"method":"bogus/x"}
    );
    try testing.expectEqual(@as(i64, -32601), (try field(try field(v, "error"), "code")).integer);
    try testing.expectEqual(@as(i64, 3), (try field(v, "id")).integer);
}

test "malformed json" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var ctx: EchoCtx = .{};
    var s = try echoServer(&ctx, .{});
    defer s.deinit();

    const v = try roundTrip(&s, arena,
        \\{"jsonrpc":
    );
    try testing.expectEqual(@as(i64, -32700), (try field(try field(v, "error"), "code")).integer);
    try testing.expect((try field(v, "id")) == .null);
}

test "ping" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var ctx: EchoCtx = .{};
    var s = try echoServer(&ctx, .{});
    defer s.deinit();

    const v = try roundTrip(&s, arena,
        \\{"jsonrpc":"2.0","id":4,"method":"ping"}
    );
    try testing.expectEqual(@as(i64, 4), (try field(v, "id")).integer);
    const result = try field(v, "result");
    try testing.expect(result == .object);
    try testing.expectEqual(@as(usize, 0), result.object.count());
}

test "notificationLine is exact" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const line = try mcp.notificationLine(arena_state.allocator(), "notifications/claude/channel", "{\"content\":\"x\"}");
    try testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","method":"notifications/claude/channel","params":{"content":"x"}}
    , line);
}
