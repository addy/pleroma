//! pleroma hook <claude|agy> <event>: the fail-open relay between an agent's
//! harness and the server's hook decisions. It exits 0 and never writes stderr.

const std = @import("std");
const rt = @import("../rt.zig");
const hooks = @import("../server/hooks.zig");
const client_mod = @import("client.zig");

const Allocator = std.mem.Allocator;

const max_stdin = 4 << 20;
const max_trimmed = 64 << 10;
const max_prompt = 4096;

pub fn cli(gpa: Allocator, args: []const []const u8) u8 {
    if (args.len < 2) return 0;
    const kind = std.meta.stringToEnum(hooks.Kind, args[0]) orelse return 0;
    const event = hooks.parseEvent(kind, args[1]) orelse return 0;
    const inert = hooks.inertOutput(kind, event);

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const output = decide(arena_state.allocator(), kind, args[1]) orelse inert;
    print(output);
    return 0;
}

/// The server's output, or null when anything at all goes wrong.
fn decide(arena: Allocator, kind: hooks.Kind, wire_event: []const u8) ?[]const u8 {
    const env = rt.env();
    const agent = env.get("PLEROMA_AGENT") orelse return null;
    if (agent.len == 0) return null;

    const raw = readStdin(arena);
    const input = trim(arena, raw) catch return null;
    const body = std.fmt.allocPrint(arena, "{{\"kind\":\"{t}\",\"event\":\"{s}\",\"input\":{s}}}", .{ kind, wire_event, input }) catch return null;

    var c = client_mod.Client.fromEnv(arena, rt.io(), env) catch return null;
    c.timeout_ms = 2000;
    const reply = c.post(arena, "/v1/hook", body) catch return null;
    if (reply.status != 200 or reply.json != .object) return null;
    const out = reply.json.object.get("output") orelse return null;
    if (out != .string) return null;
    return out.string;
}

/// Up to 4 MiB of stdin; the rest is read and dropped. Errors end the read.
fn readStdin(arena: Allocator) []const u8 {
    var rbuf: [16 * 1024]u8 = undefined;
    var reader = rt.stdin().readerStreaming(rt.io(), &rbuf);
    var all: std.ArrayList(u8) = .empty;
    var chunk: [16 * 1024]u8 = undefined;
    while (true) {
        const n = reader.interface.readSliceShort(&chunk) catch break;
        if (n == 0) break;
        if (all.items.len < max_stdin) {
            const take = @min(n, max_stdin - all.items.len);
            all.appendSlice(arena, chunk[0..take]) catch break;
        }
    }
    return all.items;
}

/// The fields decisions use, at most 64 KiB. Empty or invalid input is {}.
fn trim(arena: Allocator, raw: []const u8) ![]const u8 {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{ .allocate = .alloc_always }) catch return "{}";
    if (parsed != .object) return "{}";
    const full = try build(arena, parsed.object, true);
    if (full.len <= max_trimmed) return full;
    const without = try build(arena, parsed.object, false);
    if (without.len <= max_trimmed) return without;
    return "{}";
}

fn build(arena: Allocator, obj: std.json.ObjectMap, with_tool_input: bool) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var s: std.json.Stringify = .{ .writer = &out.writer };
    try s.beginObject();
    for ([_][]const u8{ "hook_event_name", "hookEventName", "tool_name", "stop_hook_active", "prompt", "conversationId" }) |key| {
        var value = obj.get(key) orelse continue;
        if (std.mem.eql(u8, key, "prompt") and value == .string) value = .{ .string = cut(value.string, max_prompt) };
        try s.objectField(key);
        try s.write(value);
    }
    if (with_tool_input) {
        if (obj.get("tool_name")) |t| if (t == .string and std.mem.eql(u8, t.string, "AskUserQuestion")) {
            if (obj.get("tool_input")) |ti| {
                try s.objectField("tool_input");
                try s.write(ti);
            }
        };
    }
    try s.endObject();
    return out.written();
}

/// s cut to at most n bytes, not inside a UTF-8 sequence.
fn cut(s: []const u8, n: usize) []const u8 {
    if (s.len <= n) return s;
    var end = n;
    while (end > 0 and (s[end] & 0xC0) == 0x80) end -= 1;
    return s[0..end];
}

fn print(text: []const u8) void {
    if (text.len == 0) return;
    var buf: [4096]u8 = undefined;
    var w = rt.stdout().writerStreaming(rt.io(), &buf);
    w.interface.writeAll(text) catch return;
    w.interface.flush() catch return;
}
