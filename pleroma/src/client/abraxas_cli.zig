//! `pleroma abraxas`: manage the opt-in Abraxas external orchestration principal
//! (`enable`, `disable`, `rotate`, `token`, `status`) and send/read Abraxas mail
//! from the CLI (`send`, `reply`, `inbox`).

const std = @import("std");
const rt = @import("../rt.zig");
const abraxas = @import("../abraxas.zig");
const paths = @import("../paths.zig");
const store = @import("../server/store.zig");
const client_mod = @import("client.zig");
const ops = @import("ops.zig");

const Allocator = std.mem.Allocator;
const Client = client_mod.Client;

const usage =
    \\usage: pleroma abraxas <subcommand> [args...]
    \\
    \\admin commands:
    \\  enable  [--data D] [--json]               mint abraxas.token (if absent) and enable Abraxas
    \\  disable [--data D] [--json]               delete abraxas.token and immediately revoke access
    \\  rotate  [--data D] [--json]               mint a new abraxas.token and revoke the previous one
    \\  token   [--data D]                        print the current Abraxas token
    \\  status  [--data D] [--json]               show enabled state, HTTP MCP URL, and unread mail
    \\
    \\mail commands (authenticate as Abraxas):
    \\  send <archon> <text> [--wake] [--reply-to N] [--data D] [--json]
    \\  reply <mail> <text> [--data D] [--json]
    \\  inbox [--peek] [--data D] [--json]
    \\
;

pub fn cli(gpa: Allocator, args: []const []const u8) !u8 {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    if (args.len == 0 or std.mem.eql(u8, args[0], "--help") or std.mem.eql(u8, args[0], "-h")) {
        try writeStdout(usage);
        return if (args.len == 0) 2 else 0;
    }

    const sub = args[0];
    const rest = args[1..];
    var data_override: ?[]const u8 = null;
    var json_out = false;
    var wake = false;
    var peek = false;
    var reply_to: ?u64 = null;
    var pos: std.ArrayList([]const u8) = .empty;

    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        const a = rest[i];
        if (std.mem.eql(u8, a, "--data")) {
            if (i + 1 >= rest.len) return failUsage("--data requires a directory.");
            i += 1;
            data_override = rest[i];
        } else if (std.mem.eql(u8, a, "--json")) {
            json_out = true;
        } else if (std.mem.eql(u8, a, "--wake")) {
            wake = true;
        } else if (std.mem.eql(u8, a, "--peek")) {
            peek = true;
        } else if (std.mem.eql(u8, a, "--reply-to")) {
            if (i + 1 >= rest.len) return failUsage("--reply-to requires a mail number.");
            i += 1;
            reply_to = std.fmt.parseInt(u64, rest[i], 10) catch return failUsage("--reply-to must be a number.");
        } else if (std.mem.startsWith(u8, a, "--")) {
            return failUsage(try std.fmt.allocPrint(arena, "unknown flag '{s}'.", .{a}));
        } else {
            try pos.append(arena, a);
        }
    }

    const io = rt.io();
    const env = rt.env();
    const data_dir = if (data_override) |d| d else try paths.dataDir(arena, env);

    if (std.mem.eql(u8, sub, "enable")) {
        var created = false;
        if (abraxas.loadToken(io, data_dir) == null) {
            var tok = try abraxas.mintToken(io);
            defer std.crypto.secureZero(u8, &tok);
            try abraxas.writeToken(io, data_dir, &tok);
            created = true;
        }
        const reloaded = try reloadServe(arena, io, data_dir);
        const port = serverPort(arena, io, data_dir);
        if (json_out) {
            const url: ?[]const u8 = if (port) |p| try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}/v1/mcp", .{p}) else null;
            try writeStdout(try std.json.Stringify.valueAlloc(arena, .{ .ok = true, .enabled = true, .created = created, .reloaded = reloaded, .mcp_url = url }, .{}));
            try writeStdout("\n");
            return 0;
        }
        var out: std.ArrayList(u8) = .empty;
        try out.print(arena, "Abraxas enabled ({s}).\n", .{if (created) "minted abraxas.token" else "using existing abraxas.token"});
        try out.appendSlice(arena, "  stdio MCP: pleroma mcp --abraxas\n");
        if (port) |p| try out.print(arena, "  HTTP MCP:  http://127.0.0.1:{d}/v1/mcp (Authorization: Bearer <token>)\n", .{p});
        try out.appendSlice(arena, "  token:     pleroma abraxas token\n");
        try writeStdout(out.items);
        return 0;
    }

    if (std.mem.eql(u8, sub, "rotate")) {
        var tok = try abraxas.mintToken(io);
        defer std.crypto.secureZero(u8, &tok);
        try abraxas.writeToken(io, data_dir, &tok);
        const reloaded = try reloadServe(arena, io, data_dir);
        if (json_out) {
            try writeStdout(try std.json.Stringify.valueAlloc(arena, .{ .ok = true, .enabled = true, .rotated = true, .reloaded = reloaded }, .{}));
            try writeStdout("\n");
            return 0;
        }
        try writeStdout("Abraxas token rotated. Previous token revoked.\n");
        return 0;
    }

    if (std.mem.eql(u8, sub, "disable")) {
        abraxas.deleteToken(io, data_dir);
        const reloaded = try reloadServe(arena, io, data_dir);
        if (json_out) {
            try writeStdout(try std.json.Stringify.valueAlloc(arena, .{ .ok = true, .enabled = false, .reloaded = reloaded }, .{}));
            try writeStdout("\n");
            return 0;
        }
        try writeStdout("Abraxas disabled and token removed.\n");
        return 0;
    }

    if (std.mem.eql(u8, sub, "token")) {
        var tok = abraxas.loadToken(io, data_dir) orelse {
            try writeStderr("Abraxas is disabled. Run 'pleroma abraxas enable' first.\n");
            return 1;
        };
        defer std.crypto.secureZero(u8, &tok);
        try writeStdout(&tok);
        try writeStdout("\n");
        return 0;
    }

    if (std.mem.eql(u8, sub, "status")) {
        const enabled = abraxas.loadToken(io, data_dir) != null;
        const port = serverPort(arena, io, data_dir);
        const url: ?[]const u8 = if (port) |p| try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}/v1/mcp", .{p}) else null;
        var unread: ?usize = null;
        if (enabled and port != null) {
            if (Client.fromAbraxas(arena, io, env, data_override)) |c| {
                if (c.post(arena, "/v1/inbox", "{\"peek\":true}")) |r| {
                    if (r.status == 200 and r.json == .object) {
                        if (r.json.object.get("mail")) |m| if (m == .array) {
                            unread = m.array.items.len;
                        };
                    }
                } else |_| {}
            } else |_| {}
        }
        if (json_out) {
            try writeStdout(try std.json.Stringify.valueAlloc(arena, .{
                .ok = true,
                .enabled = enabled,
                .mcp_url = url,
                .unread = unread,
            }, .{}));
            try writeStdout("\n");
            return 0;
        }
        var out: std.ArrayList(u8) = .empty;
        try out.print(arena, "abraxas: {s}\n", .{if (enabled) "enabled" else "disabled"});
        if (url) |u| try out.print(arena, "http mcp: {s}\n", .{u});
        if (unread) |n| try out.print(arena, "unread mail: {d}\n", .{n});
        try writeStdout(out.items);
        return 0;
    }

    if (std.mem.eql(u8, sub, "send")) {
        if (pos.items.len != 2) return failUsage("send requires <archon> <text>.");
        var c = openAbraxasClient(arena, io, env, data_override) orelse return 1;
        var cap: ?client_mod.Reply = null;
        if (json_out) c.capture = &cap;
        const outcome = try ops.sendWithWake(&c, arena, pos.items[0], pos.items[1], reply_to, wake);
        return finishOutcome(outcome, cap, json_out);
    }

    if (std.mem.eql(u8, sub, "reply")) {
        if (pos.items.len != 2) return failUsage("reply requires <mail> <text>.");
        const seq = std.fmt.parseInt(u64, pos.items[0], 10) catch return failUsage("<mail> must be a number.");
        var c = openAbraxasClient(arena, io, env, data_override) orelse return 1;
        var cap: ?client_mod.Reply = null;
        if (json_out) c.capture = &cap;
        const outcome = try ops.reply(&c, arena, seq, pos.items[1]);
        return finishOutcome(outcome, cap, json_out);
    }

    if (std.mem.eql(u8, sub, "inbox")) {
        if (pos.items.len != 0) return failUsage("inbox takes no positional arguments.");
        var c = openAbraxasClient(arena, io, env, data_override) orelse return 1;
        var cap: ?client_mod.Reply = null;
        if (json_out) c.capture = &cap;
        const outcome = try ops.inbox(&c, arena, peek);
        return finishOutcome(outcome, cap, json_out);
    }

    return failUsage(try std.fmt.allocPrint(arena, "unknown subcommand '{s}'.", .{sub}));
}

fn openAbraxasClient(arena: Allocator, io: std.Io, env: *const std.process.Environ.Map, data_override: ?[]const u8) ?Client {
    return Client.fromAbraxas(arena, io, env, data_override) catch |err| {
        const msg: []const u8 = switch (err) {
            error.MissingToken => "Abraxas is not enabled. Run 'pleroma abraxas enable' (or set PLEROMA_ABRAXAS_TOKEN).\n",
            error.ServerNotRunning => "Pleroma's server isn't running. Start it with 'pleroma up'.\n",
            else => "Can't connect to Pleroma as Abraxas.\n",
        };
        writeStderr(msg) catch {};
        return null;
    };
}

fn finishOutcome(outcome: ops.Outcome, cap: ?client_mod.Reply, json_out: bool) !u8 {
    if (json_out) {
        if (cap) |r| {
            try writeStdout(r.body);
            try writeStdout("\n");
            return if (outcome == .ok) 0 else 1;
        }
    }
    return switch (outcome) {
        .ok => |text| {
            try writeStdout(text);
            try writeStdout("\n");
            return 0;
        },
        .refused => |msg| {
            try writeStderr(msg);
            try writeStderr("\n");
            return 1;
        },
        .unreachable_server => {
            try writeStderr("Pleroma's server isn't reachable.\n");
            return 1;
        },
    };
}

fn serverPort(arena: Allocator, io: std.Io, data_dir: []const u8) ?u16 {
    const info = store.readServerInfo(arena, io, data_dir) catch return null;
    return info.port;
}

fn reloadServe(arena: Allocator, io: std.Io, data_dir: []const u8) !bool {
    const info = store.readServerInfo(arena, io, data_dir) catch return false;
    const c: Client = .{ .port = info.port, .identity = .{ .user = info.admin_token } };
    const r = c.post(arena, "/v1/abraxas/reload", "{}") catch return false;
    return r.status == 200;
}

fn failUsage(msg: []const u8) !u8 {
    try writeStderr("pleroma abraxas: ");
    try writeStderr(msg);
    try writeStderr("\n");
    try writeStderr(usage);
    return 2;
}

fn writeStdout(bytes: []const u8) !void {
    try std.Io.File.stdout().writeStreamingAll(rt.io(), bytes);
}

fn writeStderr(bytes: []const u8) !void {
    try std.Io.File.stderr().writeStreamingAll(rt.io(), bytes);
}
