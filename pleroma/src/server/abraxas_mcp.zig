//! In-process Streamable HTTP MCP handler for Abraxas (`POST /v1/mcp`).
//!
//! Reuses `mcp.Server.handleLine` and executes every Abraxas tool directly
//! against `Hub`, `Preflight`, and `State` with `Caller.abraxas`.

const std = @import("std");
const rt = @import("../rt.zig");
const abraxas = @import("../abraxas.zig");
const config = @import("../config.zig");
const core = @import("../core/core.zig");
const model = @import("../core/model.zig");
const routing = @import("../core/routing.zig");
const state_mod = @import("../core/state.zig");
const codex = @import("../core/codex.zig");
const mcp = @import("../mcp/server.zig");
const clock = @import("clock.zig");
const api_mod = @import("api.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const State = state_mod.State;

/// Handles one JSON-RPC 2.0 request body from `POST /v1/mcp`.
/// Returns null for JSON-RPC notifications (HTTP 202 Accepted), else a JSON response line.
pub fn handleRequest(api: *api_mod.Api, arena: Allocator, body: []const u8) !?[]const u8 {
    var srv = mcp.Server.init(arena, .{
        .name = "pleroma-abraxas",
        .version = api.version,
        .instructions = "You are connected to Pleroma as Abraxas, an external orchestrator above the Archons. Observe state, message Archons via pleroma_send/pleroma_reply, read replies via pleroma_inbox, and manage lifecycle (summon, wake, sleep, pause, resume). Human-only asks, GitHub approvals, and Archon retirement remain exclusively with the user.",
    });
    defer srv.deinit();
    for (abraxas.mcp_tools) |t| {
        try srv.addTool(.{
            .name = t.name,
            .description = t.description,
            .input_schema_json = t.schema,
            .func = dispatch,
            .ctx = api,
        });
    }
    return try srv.handleLine(arena, body);
}

fn dispatch(ctx: ?*anyopaque, arena: Allocator, call: mcp.ToolCall) anyerror!mcp.ToolResult {
    const api: *api_mod.Api = @ptrCast(@alignCast(ctx.?));
    const obj = call.arguments.object;

    if (std.mem.eql(u8, call.name, "pleroma_whoami")) {
        return .{ .text = "You are Abraxas, Pleroma's external orchestration principal (Archon-level mail, observation, and lifecycle; human asks, approvals, and Archon retirement remain user-only)." };
    }
    if (std.mem.eql(u8, call.name, "pleroma_status")) {
        const json = try api.renderStateJson(arena);
        return .{ .text = json };
    }
    if (std.mem.eql(u8, call.name, "pleroma_asks")) {
        const json = try api.renderAsksJson(arena);
        return .{ .text = json };
    }
    if (std.mem.eql(u8, call.name, "pleroma_approvals")) {
        const json = try api.renderApprovalsJson(arena);
        return .{ .text = json };
    }
    if (std.mem.eql(u8, call.name, "pleroma_codex_show")) {
        const archon = optString(obj, "archon") orelse return errResult("Argument 'archon' is required.");
        const last: usize = if (optU64(obj, "last")) |n| @intCast(@max(n, 1)) else 20;
        const Q = struct { archon: []const u8, last: usize, offset: i16 };
        const R = union(enum) { markdown: []const u8, refused: routing.Refusal };
        const r = try api.hub.query(R, arena, Q{ .archon = archon, .last = last, .offset = clock.resolveOffset(api.utc_offset_min) }, struct {
            fn run(q: Q, a: Allocator, st: *const State) anyerror!R {
                const archon_id = switch (try routing.resolveArchon(a, st, q.archon)) {
                    .agent => |ag| ag.id,
                    .refused => |ref| return .{ .refused = ref },
                };
                return .{ .markdown = try codex.renderTail(a, st, archon_id, q.last, q.offset) };
            }
        }.run);
        return switch (r) {
            .markdown => |md| .{ .text = md },
            .refused => |ref| errResult(ref.message),
        };
    }
    if (std.mem.eql(u8, call.name, "pleroma_inbox")) {
        const peek = optBool(obj, "peek") orelse false;
        const MailRow = struct { seq: u64, from_name: []const u8, text: []const u8 };
        const list = try api.hub.query([]const MailRow, arena, {}, struct {
            fn run(_: void, a: Allocator, st: *const State) anyerror![]const MailRow {
                const unread = try st.unread(a, model.abraxas_sender);
                const out = try a.alloc(MailRow, unread.len);
                for (unread, out) |m, *o| o.* = .{
                    .seq = m.seq,
                    .from_name = try a.dupe(u8, api_mod.displayNameOf(st, m.from)),
                    .text = try a.dupe(u8, m.text),
                };
                return out;
            }
        }.run);
        if (list.len == 0) return .{ .text = "No new messages." };
        var out: std.ArrayList(u8) = .empty;
        for (list, 0..) |m, i| {
            if (i > 0) try out.appendSlice(arena, "\n\n");
            try out.print(arena, "From {s} (mail {d}):\n{s}", .{ m.from_name, m.seq, m.text });
        }
        if (!peek) {
            _ = try api.hub.submit(arena, .abraxas, .{ .mark_read = .{ .through = list[list.len - 1].seq } });
        }
        return .{ .text = out.items };
    }
    if (std.mem.eql(u8, call.name, "pleroma_send")) {
        const to = optString(obj, "to") orelse return errResult("Argument 'to' is required.");
        const text = optString(obj, "text") orelse return errResult("Argument 'text' is required.");
        const wake = optBool(obj, "wake") orelse false;
        const reply_to = optU64(obj, "reply_to");
        var cmd: core.Command = .{ .send = .{ .to = to, .text = text, .reply_to = reply_to, .wake = wake } };
        return submitAndFormat(api, arena, &cmd, "Sent.");
    }
    if (std.mem.eql(u8, call.name, "pleroma_reply")) {
        const mail_seq = optU64(obj, "mail") orelse return errResult("Argument 'mail' is required.");
        const text = optString(obj, "text") orelse return errResult("Argument 'text' is required.");
        const R = union(enum) { to: []const u8, refused: []const u8 };
        const resolved = try api.hub.query(R, arena, mail_seq, struct {
            fn run(seq: u64, a: Allocator, st: *const State) anyerror!R {
                const m = st.mailBySeq(seq) orelse return .{ .refused = try std.fmt.allocPrint(a, "No mail {d}.", .{seq}) };
                if (!std.mem.eql(u8, m.to, model.abraxas_sender)) return .{ .refused = try std.fmt.allocPrint(a, "Mail {d} isn't addressed to Abraxas.", .{seq}) };
                if (std.mem.eql(u8, m.from, model.system_sender)) return .{ .refused = "Mail from pleroma can't be replied to." };
                return .{ .to = try a.dupe(u8, m.from) };
            }
        }.run);
        const to = switch (resolved) {
            .to => |t| t,
            .refused => |msg| return errResult(msg),
        };
        var cmd: core.Command = .{ .send = .{ .to = to, .text = text, .reply_to = mail_seq } };
        return submitAndFormat(api, arena, &cmd, "Sent.");
    }
    if (std.mem.eql(u8, call.name, "pleroma_summon")) {
        const goal = optString(obj, "goal") orelse return errResult("Argument 'goal' is required.");
        const cwd = optString(obj, "cwd") orelse return errResult("Argument 'cwd' is required.");
        const name = optString(obj, "name");
        const env = api.env orelse rt.env();
        const cfg: config.Config = if (api.data_dir) |d| config.loadBestEffort(arena, rt.io(), d) else .{};
        const raw_agent = optString(obj, "agent") orelse config.resolveDefaultAgent(env, cfg);
        const is_claude = std.mem.eql(u8, raw_agent, "claude");
        var cmd: core.Command = .{ .summon = .{
            .name = name,
            .goal = goal,
            .cwd = cwd,
            .agent = if (is_claude) .claude else .custom,
            .harness = if (is_claude) null else raw_agent,
        } };
        return submitAndFormat(api, arena, &cmd, "Summoned.");
    }
    if (std.mem.eql(u8, call.name, "pleroma_wake")) {
        const target = optString(obj, "target") orelse return errResult("Argument 'target' is required.");
        const fresh = optBool(obj, "fresh") orelse false;
        if (model.aeonByName(target) != null) {
            var cmd: core.Command = .{ .wake_aeon = .{ .aeon = target } };
            return submitAndFormat(api, arena, &cmd, try std.fmt.allocPrint(arena, "Waking {s}.", .{target}));
        }
        var cmd: core.Command = .{ .wake = .{ .archon = target, .fresh = fresh } };
        return submitAndFormat(api, arena, &cmd, try std.fmt.allocPrint(arena, "Waking {s}.", .{target}));
    }
    if (std.mem.eql(u8, call.name, "pleroma_sleep")) {
        const target = optString(obj, "target");
        if (target) |t| {
            if (model.aeonByName(t) != null) {
                var cmd: core.Command = .{ .sleep_aeon = .{ .aeon = t } };
                return submitAndFormat(api, arena, &cmd, try std.fmt.allocPrint(arena, "Putting {s} to sleep.", .{t}));
            }
            var cmd: core.Command = .{ .sleep = .{ .archon = t } };
            return submitAndFormat(api, arena, &cmd, try std.fmt.allocPrint(arena, "Putting {s} to sleep.", .{t}));
        }
        var cmd: core.Command = .{ .sleep = .{ .archon = null } };
        return submitAndFormat(api, arena, &cmd, "Putting all Archons, Familiars, and Aeons to sleep.");
    }
    if (std.mem.eql(u8, call.name, "pleroma_pause")) {
        const familiar = optString(obj, "familiar") orelse return errResult("Argument 'familiar' is required.");
        var cmd: core.Command = .{ .pause = .{ .familiar = familiar } };
        return submitAndFormat(api, arena, &cmd, try std.fmt.allocPrint(arena, "Pausing {s}.", .{familiar}));
    }
    if (std.mem.eql(u8, call.name, "pleroma_resume")) {
        const familiar = optString(obj, "familiar") orelse return errResult("Argument 'familiar' is required.");
        const fresh = optBool(obj, "fresh") orelse false;
        const sub = optBool(obj, "subscription") orelse false;
        var cmd: core.Command = .{ .@"resume" = .{
            .familiar = familiar,
            .fresh = fresh,
            .billing = if (sub) .subscription else null,
        } };
        return submitAndFormat(api, arena, &cmd, try std.fmt.allocPrint(arena, "Resuming {s}.", .{familiar}));
    }
    return errResult("Unknown tool.");
}

fn submitAndFormat(api: *api_mod.Api, arena: Allocator, cmd: *core.Command, fallback: []const u8) !mcp.ToolResult {
    if (api.preflight.checkFn) |check| {
        if (try check(api.preflight.ctx, arena, api.hub, .abraxas, cmd)) |r| return errResult(r.message);
    }
    switch (try api.hub.submit(arena, .abraxas, cmd.*)) {
        .refused => |r| return errResult(r.message),
        .accepted => |acc| {
            // Pull friendly summary for send and summon from the accepted events JSON.
            if (cmd.* == .send) {
                if (try findMailSentSummary(api, arena, acc.events_json)) |s| return .{ .text = s };
            }
            if (cmd.* == .summon) {
                if (try findSummonSummary(arena, acc.events_json)) |s| return .{ .text = s };
            }
            return .{ .text = fallback };
        },
    }
}

fn findMailSentSummary(api: *api_mod.Api, arena: Allocator, events_json: []const u8) !?[]const u8 {
    const val = std.json.parseFromSliceLeaky(Value, arena, events_json, .{ .allocate = .alloc_always }) catch return null;
    if (val != .array) return null;
    for (val.array.items) |item| {
        if (item != .object) continue;
        const ev = item.object.get("ev") orelse continue;
        if (ev != .object) continue;
        const ms = ev.object.get("mail_sent") orelse continue;
        if (ms != .object) continue;
        const to_id = if (ms.object.get("to")) |v| (if (v == .string) v.string else "") else "";
        const seq: i64 = if (item.object.get("seq")) |v| (if (v == .integer) v.integer else 0) else 0;
        const name = try api.hub.query([]const u8, arena, to_id, struct {
            fn run(id: []const u8, a: Allocator, st: *const State) anyerror![]const u8 {
                return try a.dupe(u8, api_mod.displayNameOf(st, id));
            }
        }.run);
        return try std.fmt.allocPrint(arena, "Sent to {s} (mail {d}).", .{ name, seq });
    }
    return null;
}

fn findSummonSummary(arena: Allocator, events_json: []const u8) !?[]const u8 {
    const val = std.json.parseFromSliceLeaky(Value, arena, events_json, .{ .allocate = .alloc_always }) catch return null;
    if (val != .array) return null;
    for (val.array.items) |item| {
        if (item != .object) continue;
        const ev = item.object.get("ev") orelse continue;
        if (ev != .object) continue;
        const sm = ev.object.get("archon_summoned") orelse continue;
        if (sm != .object) continue;
        const id = if (sm.object.get("id")) |v| (if (v == .string) v.string else "?") else "?";
        const name = if (sm.object.get("name")) |v| (if (v == .string) v.string else id) else id;
        return try std.fmt.allocPrint(arena, "Summoned {s} ({s}).", .{ name, id });
    }
    return null;
}

fn errResult(msg: []const u8) mcp.ToolResult {
    return .{ .text = msg, .is_error = true };
}

fn optString(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    if (v != .string or v.string.len == 0) return null;
    return v.string;
}

fn optBool(obj: std.json.ObjectMap, key: []const u8) ?bool {
    const v = obj.get(key) orelse return null;
    return if (v == .bool) v.bool else null;
}

fn optU64(obj: std.json.ObjectMap, key: []const u8) ?u64 {
    const v = obj.get(key) orelse return null;
    return if (v == .integer and v.integer >= 0) @intCast(v.integer) else null;
}
