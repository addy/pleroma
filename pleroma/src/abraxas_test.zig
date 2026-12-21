//! Unit and HTTP/MCP integration tests for Abraxas (external orchestration principal).

const std = @import("std");
const rt = @import("rt.zig");
const abraxas = @import("abraxas.zig");
const core = @import("core/core.zig");
const identity = @import("core/identity.zig");
const model = @import("core/model.zig");
const routing = @import("core/routing.zig");
const state_mod = @import("core/state.zig");
const hooks = @import("server/hooks.zig");
const testkit = @import("server/testkit.zig");

const testing = std.testing;
const gpa = testing.allocator;

test "abraxas token write, load, hash, and delete" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const io = rt.io();

    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", a);
    try testing.expectEqual(@as(?[identity.token_len]u8, null), abraxas.loadToken(io, dir_path));
    try testing.expectEqual(@as(?identity.TokenHash, null), abraxas.loadHash(io, dir_path));

    const tok = try abraxas.mintToken(io);
    try abraxas.writeToken(io, dir_path, &tok);
    const loaded = abraxas.loadToken(io, dir_path).?;
    try testing.expectEqualStrings(&tok, &loaded);
    const h = abraxas.loadHash(io, dir_path).?;
    try testing.expect(identity.matches(h, &tok));

    abraxas.deleteToken(io, dir_path);
    try testing.expectEqual(@as(?[identity.token_len]u8, null), abraxas.loadToken(io, dir_path));
}

test "authenticateWithAbraxas never escalates to user and respects disabled state" {
    var st = state_mod.State.init(gpa);
    defer st.deinit();
    var prng = std.Random.DefaultPrng.init(42);
    const admin_tok = identity.mint(prng.random());
    const abx_tok = identity.mint(prng.random());
    const admin_h = identity.hash(&admin_tok);
    const abx_h = identity.hash(&abx_tok);

    // Disabled (null): Abraxas token rejected.
    try testing.expectEqual(@as(?routing.Caller, null), routing.authenticateWithAbraxas(&st, admin_h, null, null, &abx_tok));
    try testing.expectEqual(@as(?routing.Caller, null), routing.authenticateWithAbraxas(&st, admin_h, null, "abraxas", &abx_tok));

    // Enabled: Abraxas token yields .abraxas (with or without X-Pleroma-Agent: abraxas), never .user.
    try testing.expectEqual(routing.Caller.abraxas, routing.authenticateWithAbraxas(&st, admin_h, abx_h, null, &abx_tok).?);
    try testing.expectEqual(routing.Caller.abraxas, routing.authenticateWithAbraxas(&st, admin_h, abx_h, "abraxas", &abx_tok).?);
    try testing.expectEqual(routing.Caller.user, routing.authenticateWithAbraxas(&st, admin_h, abx_h, null, &admin_tok).?);
    // Admin token cannot spoof X-Pleroma-Agent: abraxas.
    try testing.expectEqual(@as(?routing.Caller, null), routing.authenticateWithAbraxas(&st, admin_h, abx_h, "abraxas", &admin_tok));
}

test "abraxas two-way mail with Archons, Archon-only routing, wake-on-send, and capability boundaries" {
    var ts: testkit.TestServer = undefined;
    try ts.start();
    defer ts.stop();
    try ts.world();

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    // 1. Abraxas cannot message a Familiar directly or Horos (Aeon).
    switch (try ts.hub.submit(a, .abraxas, .{ .send = .{ .to = "fix-auth", .text = "hi" } })) {
        .refused => |r| {
            try testing.expectEqual(routing.Code.bad_route, r.code);
            try testing.expect(std.mem.find(u8, r.message, "Message Sabaoth instead") != null);
        },
        .accepted => return error.TestUnexpectedResult,
    }
    switch (try ts.hub.submit(a, .abraxas, .{ .send = .{ .to = "horos", .text = "hi" } })) {
        .refused => |r| try testing.expectEqual(routing.Code.bad_route, r.code),
        .accepted => return error.TestUnexpectedResult,
    }

    // 2. Abraxas -> Sabaoth succeeds and mailNotice names Abraxas.
    try ts.ok(.abraxas, .{ .send = .{ .to = "Sabaoth", .text = "Please merge PR #4 after Wave 1." } });
    const notice = try ts.hub.query([]const u8, a, {}, struct {
        fn run(_: void, ar: std.mem.Allocator, st: *const state_mod.State) anyerror![]const u8 {
            return hooks.mailNotice(ar, st, try st.unread(ar, "sabaoth"));
        }
    }.run);
    try testing.expectEqualStrings("📬 1 new message from Abraxas. Call pleroma_inbox.", notice);

    // 3. Sabaoth replies back to Abraxas; Familiar cannot message Abraxas.
    const mail_seq = try ts.hub.query(u64, a, {}, struct {
        fn run(_: void, ar: std.mem.Allocator, st: *const state_mod.State) anyerror!u64 {
            return (try st.unread(ar, "sabaoth"))[0].seq;
        }
    }.run);
    try ts.ok(.{ .agent = "sabaoth" }, .{ .send = .{ .to = "abraxas", .text = "Logged, will merge next.", .reply_to = mail_seq } });
    switch (try ts.hub.submit(a, .{ .agent = "sabaoth/fix-auth" }, .{ .send = .{ .to = "abraxas", .text = "bypass" } })) {
        .refused => |r| try testing.expectEqual(routing.Code.bad_route, r.code),
        .accepted => return error.TestUnexpectedResult,
    }

    // Abraxas reads unread mail and marks it read.
    const unread_before = try ts.hub.query(usize, a, {}, struct {
        fn run(_: void, ar: std.mem.Allocator, st: *const state_mod.State) anyerror!usize {
            return (try st.unread(ar, model.abraxas_sender)).len;
        }
    }.run);
    try testing.expectEqual(@as(usize, 1), unread_before);

    const abx_mail_seq = try ts.hub.query(u64, a, {}, struct {
        fn run(_: void, ar: std.mem.Allocator, st: *const state_mod.State) anyerror!u64 {
            return (try st.unread(ar, model.abraxas_sender))[0].seq;
        }
    }.run);
    try ts.ok(.abraxas, .{ .mark_read = .{ .through = abx_mail_seq } });
    const unread_after = try ts.hub.query(usize, a, {}, struct {
        fn run(_: void, ar: std.mem.Allocator, st: *const state_mod.State) anyerror!usize {
            return (try st.unread(ar, model.abraxas_sender)).len;
        }
    }.run);
    try testing.expectEqual(@as(usize, 0), unread_after);

    // 4. Hard human-only capabilities are refused for Abraxas.
    try ts.ok(.{ .agent = "sabaoth" }, .{ .ask = .{ .text = "Proceed to prod?" } });
    const ask_seq = try ts.hub.query(u64, a, {}, struct {
        fn run(_: void, ar: std.mem.Allocator, st: *const state_mod.State) anyerror!u64 {
            return (try st.openAsks(ar))[0].seq;
        }
    }.run);
    switch (try ts.hub.submit(a, .abraxas, .{ .answer = .{ .ask = ask_seq, .text = "yes" } })) {
        .refused => |r| try testing.expectEqual(routing.Code.forbidden, r.code),
        .accepted => return error.TestUnexpectedResult,
    }
    switch (try ts.hub.submit(a, .abraxas, .{ .dismiss = .{ .ask = ask_seq } })) {
        .refused => |r| try testing.expectEqual(routing.Code.forbidden, r.code),
        .accepted => return error.TestUnexpectedResult,
    }
    switch (try ts.hub.submit(a, .abraxas, .{ .retire = .{ .archon = "sabaoth" } })) {
        .refused => |r| try testing.expectEqual(routing.Code.forbidden, r.code),
        .accepted => return error.TestUnexpectedResult,
    }

    // 5. Abraxas lifecycle: sleep -> send without wake (stays sleeping) -> send with wake (wakes!).
    try ts.ok(.abraxas, .{ .sleep = .{ .archon = "sabaoth" } });
    try ts.ok(.{ .agent = "sabaoth" }, .{ .codex_add = .{ .kind = .checkpoint, .text = "sleeping" } });
    try ts.ok(.abraxas, .{ .send = .{ .to = "sabaoth", .text = "queued while asleep", .wake = false } });
    const state_asleep = try ts.hub.query(model.AgentState, a, {}, struct {
        fn run(_: void, _: std.mem.Allocator, st: *const state_mod.State) anyerror!model.AgentState {
            return st.get("sabaoth").?.state;
        }
    }.run);
    try testing.expectEqual(model.AgentState.sleeping, state_asleep);

    try ts.ok(.abraxas, .{ .send = .{ .to = "sabaoth", .text = "wake up now", .wake = true } });
    const state_awake = try ts.hub.query(model.AgentState, a, {}, struct {
        fn run(_: void, _: std.mem.Allocator, st: *const state_mod.State) anyerror!model.AgentState {
            return st.get("sabaoth").?.state;
        }
    }.run);
    try testing.expectEqual(model.AgentState.working, state_awake);
}

test "HTTP API and Streamable HTTP /v1/mcp for Abraxas" {
    var ts: testkit.TestServer = undefined;
    try ts.start();
    defer ts.stop();
    try ts.world();

    var prng = std.Random.DefaultPrng.init(99);
    const abx_tok = identity.mint(prng.random());
    ts.api.setAbraxasHash(identity.hash(&abx_tok));

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    // whoami, state, asks, approvals, codex all work for Abraxas.
    const w = try ts.request(a, .GET, "/v1/whoami", &abx_tok, null, &.{}, null);
    try testing.expectEqual(@as(u16, 200), w.status);
    try testing.expect(std.mem.find(u8, w.body, "\"caller\":\"abraxas\"") != null);

    const st = try ts.request(a, .GET, "/v1/state", &abx_tok, null, &.{}, null);
    try testing.expectEqual(@as(u16, 200), st.status);
    try testing.expect(std.mem.find(u8, st.body, "\"abraxas\":{\"enabled\":true,\"unread\":0}") != null);

    const asks_r = try ts.request(a, .GET, "/v1/asks", &abx_tok, null, &.{}, null);
    try testing.expectEqual(@as(u16, 200), asks_r.status);

    const codex_r = try ts.request(a, .GET, "/v1/codex?archon=sabaoth", &abx_tok, null, &.{}, null);
    try testing.expectEqual(@as(u16, 200), codex_r.status);

    // Human-only HTTP routes stay 403 for Abraxas.
    const sd = try ts.request(a, .POST, "/v1/shutdown", &abx_tok, null, &.{}, "{}");
    try testing.expectEqual(@as(u16, 403), sd.status);
    const rl = try ts.request(a, .POST, "/v1/abraxas/reload", &abx_tok, null, &.{}, "{}");
    try testing.expectEqual(@as(u16, 403), rl.status);
    const hm = try ts.request(a, .POST, "/v1/harnesses", &abx_tok, null, &.{}, "{\"action\":\"default\",\"name\":\"claude\"}");
    try testing.expectEqual(@as(u16, 403), hm.status);

    // /v1/mcp rejects admin token (403) and accepts Abraxas token.
    const mcp_admin = try ts.user(a, .POST, "/v1/mcp", "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}");
    try testing.expectEqual(@as(u16, 403), mcp_admin.status);

    const mcp_init = try ts.request(a, .POST, "/v1/mcp", &abx_tok, null, &.{}, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-03-26\",\"capabilities\":{},\"clientInfo\":{\"name\":\"test\",\"version\":\"1\"}}}");
    try testing.expectEqual(@as(u16, 200), mcp_init.status);
    try testing.expect(std.mem.find(u8, mcp_init.body, "\"name\":\"pleroma-abraxas\"") != null);

    // JSON-RPC notification -> 202 Accepted.
    const mcp_notif = try ts.request(a, .POST, "/v1/mcp", &abx_tok, null, &.{}, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}");
    try testing.expectEqual(@as(u16, 202), mcp_notif.status);

    // tools/list returns all 13 Abraxas tools.
    const mcp_list = try ts.request(a, .POST, "/v1/mcp", &abx_tok, null, &.{}, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}");
    try testing.expectEqual(@as(u16, 200), mcp_list.status);
    try testing.expect(std.mem.find(u8, mcp_list.body, "\"pleroma_send\"") != null);
    try testing.expect(std.mem.find(u8, mcp_list.body, "\"pleroma_summon\"") != null);
    try testing.expect(std.mem.find(u8, mcp_list.body, "\"pleroma_inbox\"") != null);

    // tools/call pleroma_send -> Sabaoth replies -> tools/call pleroma_inbox drains it.
    const mcp_send = try ts.request(a, .POST, "/v1/mcp", &abx_tok, null, &.{}, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"pleroma_send\",\"arguments\":{\"to\":\"sabaoth\",\"text\":\"hello via http mcp\"}}}");
    try testing.expectEqual(@as(u16, 200), mcp_send.status);
    try testing.expect(std.mem.find(u8, mcp_send.body, "Sent to Sabaoth") != null);

    try ts.ok(.{ .agent = "sabaoth" }, .{ .send = .{ .to = "abraxas", .text = "ack from sabaoth" } });

    const mcp_inbox = try ts.request(a, .POST, "/v1/mcp", &abx_tok, null, &.{}, "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"pleroma_inbox\",\"arguments\":{}}}");
    try testing.expectEqual(@as(u16, 200), mcp_inbox.status);
    try testing.expect(std.mem.find(u8, mcp_inbox.body, "ack from sabaoth") != null);

    const mcp_inbox2 = try ts.request(a, .POST, "/v1/mcp", &abx_tok, null, &.{}, "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"tools/call\",\"params\":{\"name\":\"pleroma_inbox\",\"arguments\":{}}}");
    try testing.expectEqual(@as(u16, 200), mcp_inbox2.status);
    try testing.expect(std.mem.find(u8, mcp_inbox2.body, "No new messages.") != null);

    // Revoking Abraxas hash immediately returns 401.
    ts.api.setAbraxasHash(null);
    const revoked = try ts.request(a, .GET, "/v1/whoami", &abx_tok, null, &.{}, null);
    try testing.expectEqual(@as(u16, 401), revoked.status);
}
