//! Spawns the built exe's mcp over pipes, against an in-process Hub and API.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const rt = @import("../rt.zig");
const testkit = @import("../server/testkit.zig");
const net = std.Io.net;
const mcp_mod = @import("mcp.zig");
const http = @import("../net/http.zig");
const gh = @import("../approvals/gh.zig");

const testing = std.testing;
const io = testing.io;
const gpa = testing.allocator;

/// An mcp child with piped stdin and stdout.
const Mcp = struct {
    child: std.process.Child,
    env: std.process.Environ.Map,
    buf: [64 * 1024]u8 = undefined,
    reader: std.Io.File.Reader = undefined,
    next_id: u32 = 1,

    const Opts = struct { data: []const u8, agent: ?[]const u8 = null, token: ?[]const u8 = null, role: ?[]const u8 = null, log: ?[]const u8 = null };

    fn start(o: Opts) !*Mcp {
        if (builtin.os.tag != .windows) return error.SkipZigTest;
        const self = try gpa.create(Mcp);
        errdefer gpa.destroy(self);
        self.env = try rt.env().clone(gpa);
        errdefer self.env.deinit();
        for ([_][]const u8{ "PLEROMA_AGENT", "PLEROMA_TOKEN", "PLEROMA_ROLE", "PLEROMA_MCP_LOG", "PLEROMA_API_BILLING" }) |k| _ = self.env.swapRemove(k);
        try self.env.put("PLEROMA_DATA", o.data);
        if (o.agent) |v| try self.env.put("PLEROMA_AGENT", v);
        if (o.token) |v| try self.env.put("PLEROMA_TOKEN", v);
        if (o.role) |v| try self.env.put("PLEROMA_ROLE", v);
        if (o.log) |v| try self.env.put("PLEROMA_MCP_LOG", v);
        self.next_id = 1;
        self.child = try std.process.spawn(io, .{
            .argv = &.{ build_options.pleroma_exe, "mcp" },
            .environ_map = &self.env,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
        });
        self.reader = self.child.stdout.?.readerStreaming(io, &self.buf);
        return self;
    }

    fn destroy(self: *Mcp) void {
        self.child.kill(io);
        self.env.deinit();
        gpa.destroy(self);
    }

    /// Sends one request and returns the parsed reply line.
    fn rpc(self: *Mcp, arena: std.mem.Allocator, method: []const u8, params_json: []const u8) !std.json.Value {
        const line = try std.fmt.allocPrint(arena, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"{s}\",\"params\":{s}}}\n", .{ self.next_id, method, params_json });
        self.next_id += 1;
        try self.child.stdin.?.writeStreamingAll(io, line);
        // A reply that never comes fails the test after 10 s instead of hanging the suite.
        const Race = union(enum) { line: anyerror![]u8, timer: std.Io.Cancelable!void };
        var buf: [2]Race = undefined;
        var race: std.Io.Select(Race) = .init(io, &buf);
        defer race.cancelDiscard();
        race.concurrent(.line, readLine, .{self}) catch return error.ConcurrencyUnavailable;
        race.concurrent(.timer, sleepMs, .{@as(u32, 10_000)}) catch return error.ConcurrencyUnavailable;
        const reply = switch (try race.await()) {
            .line => |r| try r,
            .timer => |slept| {
                try slept;
                return error.TestTimedOut;
            },
        };
        return std.json.parseFromSliceLeaky(std.json.Value, arena, reply, .{ .allocate = .alloc_always });
    }

    fn readLine(self: *Mcp) anyerror![]u8 {
        const r = &self.reader.interface;
        const reply = try r.takeDelimiterExclusive('\n');
        r.toss(1);
        return reply;
    }

    fn sleepMs(ms: u32) std.Io.Cancelable!void {
        try io.sleep(.fromMilliseconds(ms), .awake);
    }

    /// The tool names of tools/list.
    fn toolNames(self: *Mcp, arena: std.mem.Allocator) ![]const []const u8 {
        const v = try self.rpc(arena, "tools/list", "{}");
        const items = v.object.get("result").?.object.get("tools").?.array.items;
        const out = try arena.alloc([]const u8, items.len);
        for (items, out) |t, *o| o.* = t.object.get("name").?.string;
        return out;
    }

    const Called = struct { text: []const u8, is_error: bool };

    fn call(self: *Mcp, arena: std.mem.Allocator, name: []const u8, args_json: []const u8, meta_json: ?[]const u8) !Called {
        const params = if (meta_json) |m|
            try std.fmt.allocPrint(arena, "{{\"name\":\"{s}\",\"arguments\":{s},\"_meta\":{s}}}", .{ name, args_json, m })
        else
            try std.fmt.allocPrint(arena, "{{\"name\":\"{s}\",\"arguments\":{s}}}", .{ name, args_json });
        const v = try self.rpc(arena, "tools/call", params);
        const result = v.object.get("result") orelse return error.NoResult;
        return .{
            .text = result.object.get("content").?.array.items[0].object.get("text").?.string,
            .is_error = result.object.get("isError").?.bool,
        };
    }
};

fn has(names: []const []const u8, name: []const u8) bool {
    for (names) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

const Fx = struct {
    ts: testkit.TestServer,
    tmp: testing.TmpDir,
    arena_state: std.heap.ArenaAllocator,
    root: []const u8,

    fn init(self: *Fx) !void {
        try self.ts.start();
        self.tmp = testing.tmpDir(.{});
        self.arena_state = std.heap.ArenaAllocator.init(gpa);
        try self.ts.world();
        try self.ts.writeServerJson(self.tmp.dir);
        self.root = try self.tmp.dir.realPathFileAlloc(io, ".", self.arena_state.allocator());
    }

    fn deinit(self: *Fx) void {
        self.arena_state.deinit();
        self.tmp.cleanup();
        self.ts.stop();
    }

    fn a(self: *Fx) std.mem.Allocator {
        return self.arena_state.allocator();
    }

    fn token(self: *Fx, id: []const u8) ![]const u8 {
        self.ts.hub.drain();
        const t = self.ts.sink.token(id);
        return self.a().dupe(u8, &t);
    }

    fn start(self: *Fx, id: []const u8, role: ?[]const u8) !*Mcp {
        return Mcp.start(.{ .data = self.root, .agent = id, .token = try self.token(id), .role = role });
    }
};

test "a Familiar sees Familiar tools" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const m = try fx.start("sabaoth/fix-auth", "familiar");
    defer m.destroy();
    const names = try m.toolNames(fx.a());
    try testing.expect(has(names, "pleroma_done"));
    try testing.expect(has(names, "pleroma_fail"));
    try testing.expect(has(names, "pleroma_send"));
    try testing.expect(!has(names, "pleroma_spawn"));
    try testing.expect(!has(names, "pleroma_ask"));
    try testing.expect(!has(names, "pleroma_verdict"));
}

test "an Archon sees Archon tools" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const m = try fx.start("sabaoth", "archon");
    defer m.destroy();
    const names = try m.toolNames(fx.a());
    for ([_][]const u8{ "pleroma_spawn", "pleroma_ask", "pleroma_pause", "pleroma_resume", "pleroma_whoami" }) |n| try testing.expect(has(names, n));
    try testing.expect(!has(names, "pleroma_retire"));
    try testing.expect(has(names, "pleroma_verdict"));
    try testing.expect(!has(names, "pleroma_done"));
    try testing.expect(!has(names, "pleroma_fail"));
}

test "a missing PLEROMA_ROLE asks whoami" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const m = try fx.start("sabaoth/fix-auth", null);
    defer m.destroy();
    const names = try m.toolNames(fx.a());
    try testing.expect(has(names, "pleroma_done"));
    try testing.expect(!has(names, "pleroma_spawn"));
}

test "no role and no server lists only the shared tools" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const m = try Mcp.start(.{ .data = root, .agent = "sabaoth", .token = "t" });
    defer m.destroy();
    const names = try m.toolNames(a);
    try testing.expect(has(names, "pleroma_send"));
    try testing.expect(!has(names, "pleroma_done"));
    try testing.expect(!has(names, "pleroma_spawn"));
}

test "a tool call reaches the server" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const m = try fx.start("sabaoth/fix-auth", "familiar");
    defer m.destroy();
    const r = try m.call(fx.a(), "pleroma_send", "{\"to\":\"archon\",\"text\":\"tests are green\"}", null);
    try testing.expect(!r.is_error);
    try testing.expect(std.mem.startsWith(u8, r.text, "Sent to Sabaoth (mail "));
    const inbox = try fx.ts.as(fx.a(), "sabaoth", .POST, "/v1/inbox", "{\"peek\":true}");
    try testing.expect(std.mem.indexOf(u8, inbox.body, "tests are green") != null);

    const who = try m.call(fx.a(), "pleroma_whoami", "{}", null);
    try testing.expectEqualStrings("You are fix-auth, a Familiar of Sabaoth (claude). State: working.", who.text);
}

test "a refusal is isError" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const m = try fx.start("sabaoth/fix-auth", "familiar");
    defer m.destroy();
    const r = try m.call(fx.a(), "pleroma_send", "{\"to\":\"user\",\"text\":\"hi\"}", null);
    try testing.expect(r.is_error);
    try testing.expect(r.text.len > 0);
    try testing.expect(std.mem.indexOf(u8, r.text, "unreachable") == null);

    // A missing argument is reported to the model, not a protocol error.
    const bad = try m.call(fx.a(), "pleroma_send", "{\"to\":\"archon\"}", null);
    try testing.expect(bad.is_error);
    try testing.expectEqualStrings("Argument 'text' is required.", bad.text);
}

test "with PLEROMA_AGENT unset there are no tools" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const absent = try std.fs.path.join(a, &.{ root, "absent" });
    const m = try Mcp.start(.{ .data = absent });
    defer m.destroy();
    try testing.expectEqual(@as(usize, 0), (try m.toolNames(a)).len);
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "absent", .{}));
}

test "with PLEROMA_AGENT unset the MCP server reads no server.json and opens no socket" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tw = try testkit.Tripwire.open();
    defer tw.deinit();
    try tw.writeServerJson(tmp.dir);
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    {
        const m = try Mcp.start(.{ .data = root });
        defer m.destroy();
        try testing.expectEqual(@as(usize, 0), (try m.toolNames(a)).len);
        const r = try m.rpc(a, "tools/call", "{\"name\":\"pleroma_whoami\",\"arguments\":{}}");
        try testing.expect(r.object.get("error") != null or r.object.get("result").?.object.get("isError").?.bool);
    }
    try testing.expect(!tw.connected(500));

    // The same wiring with an agent set does connect, so the check can see one.
    const m = try Mcp.start(.{ .data = root, .agent = "sabaoth", .token = "t", .role = "archon" });
    defer m.destroy();
    _ = try m.call(a, "pleroma_whoami", "{}", null);
    try testing.expect(tw.connected(500));
}

test "a server that accepts and never answers is isError within 3 s" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tw = try testkit.Tripwire.open();
    defer tw.deinit();
    try tw.writeServerJson(tmp.dir);
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const m = try Mcp.start(.{ .data = root, .agent = "sabaoth", .token = "t", .role = "archon" });
    defer m.destroy();
    const start = std.Io.Timestamp.now(io, .awake);
    const r = try m.call(a, "pleroma_whoami", "{}", null);
    try testing.expect(r.is_error);
    try testing.expectEqualStrings(unreachable_text, r.text);
    try testing.expect(start.durationTo(std.Io.Timestamp.now(io, .awake)).toMilliseconds() < 3000);
}

test "pleroma_send's description names only who can be addressed" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const m = try fx.start("sabaoth", "archon");
    defer m.destroy();
    const v = try m.rpc(fx.a(), "tools/list", "{}");
    for (v.object.get("result").?.object.get("tools").?.array.items) |t| {
        if (!std.mem.eql(u8, t.object.get("name").?.string, "pleroma_send")) continue;
        const d = t.object.get("description").?.string;
        try testing.expect(std.mem.indexOf(u8, d, "user's name") == null);
        try testing.expect(std.mem.indexOf(u8, d, "pleroma_ask") != null);
        return;
    }
    return error.TestUnexpectedResult;
}

const unreachable_text = "Pleroma's server isn't reachable right now. Try again in a moment.";

test "a dead server is isError within 3 s" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    // A port nobody listens on: bind one, then close it.
    const addr: net.IpAddress = .{ .ip4 = .loopback(0) };
    var l = try addr.listen(io, .{});
    const port = l.socket.address.getPort();
    l.deinit(io);
    const text = try std.fmt.allocPrint(a, "{{\"port\":{d},\"pid\":1,\"admin_token\":\"a\",\"version\":\"0.0.0\",\"started_ms\":1}}", .{port});
    try tmp.dir.writeFile(io, .{ .sub_path = "server.json", .data = text });
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);

    const m = try Mcp.start(.{ .data = root, .agent = "sabaoth", .token = "t", .role = "archon" });
    defer m.destroy();
    const start = std.Io.Timestamp.now(io, .awake);
    const r = try m.call(a, "pleroma_whoami", "{}", null);
    try testing.expect(r.is_error);
    try testing.expectEqualStrings(unreachable_text, r.text);
    try testing.expect(start.durationTo(std.Io.Timestamp.now(io, .awake)).toMilliseconds() < 3000);
}

test "a server that starts after the MCP server is found" {
    var ts: testkit.TestServer = undefined;
    try ts.start();
    defer ts.stop();
    try ts.world();
    ts.hub.drain();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const tok = ts.sink.token("sabaoth/fix-auth");

    // The MCP server starts with no server.json yet.
    const m = try Mcp.start(.{ .data = root, .agent = "sabaoth/fix-auth", .token = &tok, .role = "familiar" });
    defer m.destroy();
    const first = try m.call(a, "pleroma_whoami", "{}", null);
    try testing.expect(first.is_error);
    try testing.expectEqualStrings(unreachable_text, first.text);

    try ts.writeServerJson(tmp.dir);
    const second = try m.call(a, "pleroma_whoami", "{}", null);
    try testing.expect(!second.is_error);
}

test "PLEROMA_MCP_LOG records tool names and outcomes, never mail text or tokens" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.a();
    const log_path = try std.fs.path.join(a, &.{ fx.root, "mcp.log" });
    const tok = try fx.token("sabaoth/fix-auth");
    {
        const m = try Mcp.start(.{ .data = fx.root, .agent = "sabaoth/fix-auth", .token = tok, .role = "familiar", .log = log_path });
        defer m.destroy();
        _ = try m.call(a, "pleroma_send", "{\"to\":\"archon\",\"text\":\"secret words\"}", null);
        _ = try m.call(a, "pleroma_send", "{\"to\":\"user\",\"text\":\"hi\"}", null);
    }
    const text = try fx.tmp.dir.readFileAlloc(io, "mcp.log", a, .limited(1 << 20));
    try testing.expect(std.mem.indexOf(u8, text, "tool pleroma_send ok") != null);
    try testing.expect(std.mem.indexOf(u8, text, "tool pleroma_send refused") != null);
    try testing.expect(std.mem.indexOf(u8, text, "secret words") == null);
    try testing.expect(std.mem.indexOf(u8, text, tok) == null);

    // A log that can't be opened is ignored.
    const bad_log = try std.fs.path.join(a, &.{ fx.root, "no-such-dir", "mcp.log" });
    const m = try Mcp.start(.{ .data = fx.root, .agent = "sabaoth/fix-auth", .token = tok, .role = "familiar", .log = bad_log });
    defer m.destroy();
    const r = try m.call(a, "pleroma_whoami", "{}", null);
    try testing.expect(!r.is_error);
}

test "tool_names lists every tool in table order" {
    try testing.expectEqual(@as(usize, 25), mcp_mod.tool_names.len);
    try testing.expectEqualStrings("pleroma_whoami", mcp_mod.tool_names[0]);
    try testing.expectEqualStrings("pleroma_oracle", mcp_mod.tool_names[7]);
    try testing.expectEqualStrings("pleroma_fail", mcp_mod.tool_names[13]);
    try testing.expectEqualStrings("pleroma_verdict", mcp_mod.tool_names[14]);
    try testing.expectEqualStrings("pleroma_merge", mcp_mod.tool_names[15]);
    try testing.expectEqualStrings("pleroma_gh", mcp_mod.tool_names[22]);
    try testing.expectEqualStrings("pleroma_withdraw", mcp_mod.tool_names[24]);
}

test "pleroma_spawn takes verify and its timeout" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const m = try fx.start("sabaoth", "archon");
    defer m.destroy();
    // world()'s Sabaoth is at C:\w, and a gated spawn there is refused: give it a folder of its own.
    const r = try m.call(fx.a(), "pleroma_spawn", "{\"slug\":\"gated\",\"agent\":\"claude\",\"cwd\":\"C:\\\\work\\\\gated\",\"verify\":\"zig build test\",\"verify_timeout_s\":900}", null);
    try testing.expect(!r.is_error);
    fx.ts.hub.drain();
    const g = fx.ts.st.get("sabaoth/gated").?.gate.?;
    try testing.expectEqualStrings("zig build test", g.verify.?);
    try testing.expectEqual(@as(u32, 900), g.verify_timeout_s);
}

test "pleroma_codex_add refuses the genesis and oracle kinds" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const m = try fx.start("sabaoth/fix-auth", "familiar");
    defer m.destroy();
    const before = fx.ts.st.codex.items.len;
    for ([_][]const u8{ "genesis", "oracle" }) |k| {
        const args = try std.fmt.allocPrint(fx.a(), "{{\"kind\":\"{s}\",\"text\":\"forged\"}}", .{k});
        const r = try m.call(fx.a(), "pleroma_codex_add", args, null);
        try testing.expect(r.is_error);
        try testing.expectEqualStrings("Argument 'kind' must be note, decision, result, checkpoint or files.", r.text);
    }
    const ok = try m.call(fx.a(), "pleroma_codex_add", "{\"kind\":\"note\",\"text\":\"real\"}", null);
    try testing.expect(!ok.is_error);
    fx.ts.hub.drain();
    try testing.expectEqual(before + 1, fx.ts.st.codex.items.len);
}

test "pleroma_oracle is for both roles and says when the oracle is off" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const arc = try fx.start("sabaoth", "archon");
    defer arc.destroy();
    try testing.expect(has(try arc.toolNames(fx.a()), "pleroma_oracle"));
    const fam = try fx.start("sabaoth/fix-auth", "familiar");
    defer fam.destroy();
    try testing.expect(has(try fam.toolNames(fx.a()), "pleroma_oracle"));
    // The in-process test server has no entropy source.
    const r = try fam.call(fx.a(), "pleroma_oracle", "{\"mode\":\"cast\",\"options\":[\"a\",\"b\"]}", null);
    try testing.expect(r.is_error);
    try testing.expectEqualStrings("The oracle is off: this server has no entropy source.", r.text);
    const bad = try fam.call(fx.a(), "pleroma_oracle", "{\"mode\":\"dice\"}", null);
    try testing.expect(bad.is_error);
    try testing.expectEqualStrings("Argument 'mode' isn't a known value.", bad.text);
}

/// tools/list's inputSchema for the tool name.
fn schemaOf(m: *Mcp, arena: std.mem.Allocator, name: []const u8) !std.json.ObjectMap {
    const v = try m.rpc(arena, "tools/list", "{}");
    for (v.object.get("result").?.object.get("tools").?.array.items) |t| {
        if (std.mem.eql(u8, t.object.get("name").?.string, name)) return t.object.get("inputSchema").?.object;
    }
    return error.NoSuchTool;
}

fn billingEnum(schema: std.json.ObjectMap) ?[]const std.json.Value {
    const b = schema.get("properties").?.object.get("billing") orelse return null;
    return b.object.get("enum").?.array.items;
}

const billing_off_text = "API billing is off on this machine. The user can turn it on with pleroma api-billing on.";

test "spawn and resume offer billing only with the module on" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    {
        // No config.json: the module is off.
        const m = try fx.start("sabaoth", "archon");
        defer m.destroy();
        try testing.expect(billingEnum(try schemaOf(m, fx.a(), "pleroma_spawn")) == null);
        try testing.expect(billingEnum(try schemaOf(m, fx.a(), "pleroma_resume")) == null);
        const r = try m.call(fx.a(), "pleroma_spawn", "{\"slug\":\"paid\",\"agent\":\"claude\",\"billing\":\"api\"}", null);
        try testing.expect(r.is_error);
        try testing.expectEqualStrings(billing_off_text, r.text);
        fx.ts.hub.drain();
        try testing.expect(fx.ts.st.get("sabaoth/paid") == null);
    }

    try fx.tmp.dir.writeFile(io, .{ .sub_path = "config.json", .data = "{\"api_billing\":{\"enabled\":true}}" });
    const m = try fx.start("sabaoth", "archon");
    defer m.destroy();
    const spawn_enum = billingEnum(try schemaOf(m, fx.a(), "pleroma_spawn")).?;
    try testing.expectEqual(@as(usize, 2), spawn_enum.len);
    try testing.expectEqualStrings("subscription", spawn_enum[0].string);
    try testing.expectEqualStrings("api", spawn_enum[1].string);
    const resume_enum = billingEnum(try schemaOf(m, fx.a(), "pleroma_resume")).?;
    try testing.expectEqual(@as(usize, 1), resume_enum.len);
    try testing.expectEqualStrings("subscription", resume_enum[0].string);
    // The rest of the schema is today's.
    try testing.expect((try schemaOf(m, fx.a(), "pleroma_spawn")).get("properties").?.object.get("verify") != null);

    const r = try m.call(fx.a(), "pleroma_spawn", "{\"slug\":\"paid\",\"agent\":\"claude\",\"billing\":\"api\"}", null);
    try testing.expect(!r.is_error);
    try testing.expectEqualStrings("Spawned paid (sabaoth/paid) on the API key, headless.", r.text);
    fx.ts.hub.drain();
    try testing.expectEqual(@import("../core/model.zig").Billing.api, fx.ts.st.get("sabaoth/paid").?.billing);
}

test "an Aeon sees whoami, his Codex and the verdict" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.ts.horos();
    const m = try fx.start("horos", "aeon");
    defer m.destroy();
    const names = try m.toolNames(fx.a());
    try testing.expectEqual(@as(usize, 4), names.len);
    for ([_][]const u8{ "pleroma_whoami", "pleroma_codex_add", "pleroma_codex_show", "pleroma_verdict" }) |n| try testing.expect(has(names, n));
    const req = (try schemaOf(m, fx.a(), "pleroma_verdict")).get("required").?.array.items;
    try testing.expectEqual(@as(usize, 1), req.len);
    try testing.expectEqualStrings("verdict", req[0].string);
}

const request_tools = [_][]const u8{ "pleroma_merge", "pleroma_comment", "pleroma_review", "pleroma_push", "pleroma_release", "pleroma_tag", "pleroma_api", "pleroma_gh", "pleroma_requests", "pleroma_withdraw" };

test "the request tools are listed for an Archon only while approvals is on" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    {
        // No marker: the tool list is today's.
        const m = try fx.start("sabaoth", "archon");
        defer m.destroy();
        const names = try m.toolNames(fx.a());
        for (request_tools) |n| try testing.expect(!has(names, n));
        try testing.expect(has(names, "pleroma_spawn"));
    }
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "approvals.on", .data = "on\n" });
    {
        const m = try fx.start("sabaoth", "archon");
        defer m.destroy();
        const names = try m.toolNames(fx.a());
        for (request_tools) |n| try testing.expect(has(names, n));
    }
    {
        const m = try fx.start("sabaoth/fix-auth", "familiar");
        defer m.destroy();
        const names = try m.toolNames(fx.a());
        for (request_tools) |n| try testing.expect(!has(names, n));
    }
    {
        // With no role known, only what Archons and Familiars share.
        const m = try Mcp.start(.{ .data = fx.root, .agent = "sabaoth", .token = try fx.token("sabaoth"), .role = "aeon" });
        defer m.destroy();
        const names = try m.toolNames(fx.a());
        for (request_tools) |n| try testing.expect(!has(names, n));
    }
}

test "the request tools check their arguments before any request" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "approvals.on", .data = "on\n" });
    const m = try fx.start("sabaoth", "archon");
    defer m.destroy();
    const bad_method = try m.call(fx.a(), "pleroma_merge", "{\"repo\":\"acme/widgets\",\"pr\":12,\"method\":\"yolo\"}", null);
    try testing.expect(bad_method.is_error);
    try testing.expectEqualStrings("Argument 'method' isn't a known value.", bad_method.text);
    const no_body = try m.call(fx.a(), "pleroma_comment", "{\"repo\":\"acme/widgets\",\"number\":12}", null);
    try testing.expectEqualStrings("Argument 'body' is required.", no_body.text);
    const bad_fields = try m.call(fx.a(), "pleroma_api", "{\"repo\":\"me/scratch\",\"method\":\"POST\",\"path\":\"repos/acme/widgets/labels\",\"fields\":{\"name\":3}}", null);
    try testing.expectEqualStrings("Argument 'fields' must be an object of strings.", bad_fields.text);
    const bad_event = try m.call(fx.a(), "pleroma_review", "{\"repo\":\"acme/widgets\",\"pr\":12,\"event\":\"LGTM\",\"body\":\"x\"}", null);
    try testing.expectEqualStrings("Argument 'event' isn't a known value.", bad_event.text);
    const bad_request = try m.call(fx.a(), "pleroma_withdraw", "{\"request\":\"41\"}", null);
    try testing.expectEqualStrings("Argument 'request' must be a non-negative integer.", bad_request.text);
    const no_args = try m.call(fx.a(), "pleroma_gh", "{\"repo\":\"acme/widgets\"}", null);
    try testing.expect(no_args.is_error);
    try testing.expectEqualStrings("Argument 'args' is required.", no_args.text);
    const bad_args = try m.call(fx.a(), "pleroma_gh", "{\"repo\":\"acme/widgets\",\"args\":\"pr close 12\"}", null);
    try testing.expectEqualStrings("Argument 'args' must be a list of strings.", bad_args.text);
}

/// A server that records each command body and answers it as a free request.
const Recorder = struct {
    server: http.Server,
    bodies: std.ArrayList([]const u8) = .empty,
    task: ?std.Io.Future(@typeInfo(@TypeOf(http.Server.serve)).@"fn".return_type.?) = null,
    port: u16 = 0,

    fn start(s: *Recorder) !void {
        s.* = .{ .server = http.Server.init(gpa, .{}) };
        try s.server.route(.POST, "/v1/command", commandH, s);
        s.port = try s.server.listen();
        s.task = try rt.io().concurrent(http.Server.serve, .{&s.server});
    }

    fn stop(s: *Recorder) void {
        if (s.task) |*t| {
            s.server.stop();
            t.await(rt.io()) catch {};
        }
        s.server.deinit();
        for (s.bodies.items) |b| gpa.free(b);
        s.bodies.deinit(gpa);
    }

    fn commandH(ctx: ?*anyopaque, _: std.mem.Allocator, req: *const http.Request, res: *http.Response) anyerror!void {
        const s: *Recorder = @ptrCast(@alignCast(ctx.?));
        try s.bodies.append(gpa, try gpa.dupe(u8, req.body));
        try res.json(200, "{\"ok\":true,\"events\":[{\"seq\":41,\"ev\":{\"approval_requested\":{\"rule\":\"free\"}}}],\"names\":{}}");
    }

    /// The action the last command asked for.
    fn lastAction(s: *Recorder, arena: std.mem.Allocator) !gh.Action {
        const v = try std.json.parseFromSliceLeaky(std.json.Value, arena, s.bodies.items[s.bodies.items.len - 1], .{ .allocate = .alloc_always });
        const text = v.object.get("command").?.object.get("approval_request").?.object.get("action").?.string;
        return gh.parseAction(arena, text);
    }
};

test "the request tools send the action their arguments name" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var rec: Recorder = undefined;
    try rec.start();
    defer rec.stop();
    const sj = try std.fmt.allocPrint(a, "{{\"port\":{d},\"pid\":1,\"admin_token\":\"a\",\"version\":\"0.0.0\",\"started_ms\":1}}", .{rec.port});
    try tmp.dir.writeFile(io, .{ .sub_path = "server.json", .data = sj });
    try tmp.dir.writeFile(io, .{ .sub_path = "approvals.on", .data = "on\n" });
    const m = try Mcp.start(.{ .data = root, .agent = "sabaoth", .token = "t", .role = "archon" });
    defer m.destroy();

    // pleroma_push: the remote defaults to origin, no lease unless given.
    var r = try m.call(a, "pleroma_push", "{\"cwd\":\"C:\\\\w\",\"branch\":\"feat\"}", null);
    try testing.expect(!r.is_error);
    var act = try rec.lastAction(a);
    try testing.expectEqualStrings("origin", act.push.remote);
    try testing.expectEqualStrings("feat", act.push.branch);
    try testing.expectEqualStrings("C:\\w", act.push.cwd);
    try testing.expect(act.push.lease == null);
    r = try m.call(a, "pleroma_push", "{\"cwd\":\"C:\\\\w\",\"branch\":\"feat\",\"remote\":\"fork\",\"lease\":\"abc123\"}", null);
    try testing.expect(!r.is_error);
    act = try rec.lastAction(a);
    try testing.expectEqualStrings("fork", act.push.remote);
    try testing.expectEqualStrings("abc123", act.push.lease.?);

    // pleroma_tag: the remote defaults to origin.
    r = try m.call(a, "pleroma_tag", "{\"cwd\":\"C:\\\\w\",\"tag\":\"v1\"}", null);
    try testing.expect(!r.is_error);
    act = try rec.lastAction(a);
    try testing.expectEqualStrings("origin", act.tag.remote);
    try testing.expectEqualStrings("v1", act.tag.tag);

    // pleroma_release: draft and prerelease default to false, and are carried when set.
    const rel = "\"repo\":\"acme/widgets\",\"tag\":\"v1\",\"target\":\"abc\",\"title\":\"T\",\"notes\":\"N\"";
    r = try m.call(a, "pleroma_release", try std.fmt.allocPrint(a, "{{{s}}}", .{rel}), null);
    try testing.expect(!r.is_error);
    act = try rec.lastAction(a);
    try testing.expect(!act.release.draft and !act.release.prerelease);
    r = try m.call(a, "pleroma_release", try std.fmt.allocPrint(a, "{{{s},\"draft\":true,\"prerelease\":true}}", .{rel}), null);
    try testing.expect(!r.is_error);
    act = try rec.lastAction(a);
    try testing.expect(act.release.draft and act.release.prerelease);
    try testing.expectEqualStrings("N", act.release.notes);

    // pleroma_comment: reply_to is carried, and absent unless given.
    r = try m.call(a, "pleroma_comment", "{\"repo\":\"acme/widgets\",\"number\":12,\"body\":\"hi\"}", null);
    try testing.expect(!r.is_error);
    act = try rec.lastAction(a);
    try testing.expectEqual(@as(u64, 12), act.comment.number);
    try testing.expect(act.comment.reply_to == null);
    r = try m.call(a, "pleroma_comment", "{\"repo\":\"acme/widgets\",\"number\":12,\"body\":\"hi\",\"reply_to\":777}", null);
    try testing.expect(!r.is_error);
    act = try rec.lastAction(a);
    try testing.expectEqual(@as(u64, 777), act.comment.reply_to.?);

    // pleroma_gh: the arguments go as given, in order, and the reply is the other tools'.
    r = try m.call(a, "pleroma_gh", "{\"repo\":\"acme/widgets\",\"args\":[\"pr\",\"close\",\"12\",\"--delete-branch\"]}", null);
    try testing.expect(!r.is_error);
    try testing.expect(std.mem.startsWith(u8, r.text, "Pleroma is running it now"));
    act = try rec.lastAction(a);
    try testing.expectEqualStrings("acme/widgets", act.gh.repo);
    try testing.expectEqual(@as(usize, 4), act.gh.args.len);
    try testing.expectEqualStrings("pr", act.gh.args[0]);
    try testing.expectEqualStrings("--delete-branch", act.gh.args[3]);
}

test "the push tool describes what it pushes" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "approvals.on", .data = "on\n" });
    const m = try fx.start("sabaoth", "archon");
    defer m.destroy();
    const v = try m.rpc(fx.a(), "tools/list", "{}");
    for (v.object.get("result").?.object.get("tools").?.array.items) |t| {
        if (!std.mem.eql(u8, t.object.get("name").?.string, "pleroma_push")) continue;
        const d = t.object.get("description").?.string;
        try testing.expect(std.mem.find(u8, d, "Pushes your local branch <branch>'s current commit to <remote>/<branch> (Pleroma reads the commit when you ask).") != null);
        return;
    }
    return error.NoSuchTool;
}

test "pleroma_api points at pleroma_gh for the gh commands" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "approvals.on", .data = "on\n" });
    const m = try fx.start("sabaoth", "archon");
    defer m.destroy();
    const v = try m.rpc(fx.a(), "tools/list", "{}");
    for (v.object.get("result").?.object.get("tools").?.array.items) |t| {
        if (!std.mem.eql(u8, t.object.get("name").?.string, "pleroma_api")) continue;
        const d = t.object.get("description").?.string;
        try testing.expect(std.mem.find(u8, d, "re-running a workflow") == null);
        try testing.expect(std.mem.find(u8, d, "pleroma_gh") != null);
        return;
    }
    return error.NoSuchTool;
}

test "an allocation failure reading list arguments is an error, not an empty list" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"fields\":{\"k\":\"v\"},\"list\":[\"x\"]}", .{ .allocate = .alloc_always });
    var args: mcp_mod.Args = .{ .arena = failing.allocator(), .obj = v.object };
    _ = args.fields("fields");
    try testing.expect(args.check() != null);
    args.bad = null;
    _ = args.strings("list");
    try testing.expect(args.check() != null);
}

test "the request tools are hidden while requests are off" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "approvals.on", .data = "on\n" });
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "config.json", .data = "{\"approvals\":{\"requests\":false}}" });
    const m = try fx.start("sabaoth", "archon");
    defer m.destroy();
    const names = try m.toolNames(fx.a());
    for (request_tools) |n| try testing.expect(!has(names, n));
    try testing.expect(has(names, "pleroma_spawn"));
}
