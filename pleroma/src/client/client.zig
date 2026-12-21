//! The HTTP client every Pleroma command uses to reach the server: the user
//! with the admin token from server.json, or an agent with its launch token.

const std = @import("std");
const core = @import("../core/core.zig");
const abraxas = @import("../abraxas.zig");
const paths = @import("../paths.zig");
const store = @import("../server/store.zig");

const Allocator = std.mem.Allocator;

pub const Identity = union(enum) {
    /// The admin token.
    user: []const u8,
    /// The dedicated Abraxas token.
    abraxas: []const u8,
    agent: struct { id: []const u8, token: []const u8 },
};

pub const Reply = struct { status: u16, body: []const u8, json: std.json.Value };

pub const Error = error{ ServerUnreachable, Timeout, MissingToken, ServerNotRunning };

/// POST /v1/command's body. A serve from before API billing parses it without
/// ignore_unknown_fields, so a new client talking to it (after an install, before serve
/// restarts) must send none of the fields API billing added unless they are set. They are
/// all optionals, which a null leaves out, except spawn's billing: it is left out at
/// .subscription, core's default.
pub fn commandBody(arena: Allocator, cmd: core.Command) ![]const u8 {
    const options: std.json.Stringify.Options = .{ .emit_null_optional_fields = false };
    if (cmd != .spawn or cmd.spawn.billing != .subscription) return std.json.Stringify.valueAlloc(arena, .{ .command = cmd }, options);
    var out: std.Io.Writer.Allocating = .init(arena);
    var w: std.json.Stringify = .{ .writer = &out.writer, .options = options };
    try w.beginObject();
    try w.objectField("command");
    try w.beginObject();
    try w.objectField("spawn");
    try w.beginObject();
    const S = @typeInfo(@FieldType(core.Command, "spawn")).@"struct";
    inline for (S.field_names, S.field_types) |name, T| {
        const v = @field(cmd.spawn, name);
        const skip = comptime std.mem.eql(u8, name, "billing");
        const empty = if (@typeInfo(T) == .optional) v == null else false;
        if (!skip and !empty) {
            try w.objectField(name);
            try w.write(v);
        }
    }
    try w.endObject();
    try w.endObject();
    try w.endObject();
    return out.written();
}

pub const Client = struct {
    port: u16,
    identity: Identity,
    /// Optional remote base URL (e.g. "http://100.64.0.2:7777"); null uses http://127.0.0.1:<port>.
    base_url: ?[]const u8 = null,
    /// Bounds a whole request: connect, send and the reply.
    timeout_ms: u32 = 2000,
    /// When set, receives every reply, so a caller of ops can see the reply as it
    /// came (the CLI's --json, and the code of a refusal).
    capture: ?*?Reply = null,

    /// An agent when PLEROMA_AGENT and PLEROMA_TOKEN are set; the user, from server.json,
    /// when PLEROMA_AGENT is unset or empty. PLEROMA_AGENT without PLEROMA_TOKEN is
    /// error.MissingToken, with no file read. error.ServerNotRunning when there is no server.json.
    /// An agent reads server.json for the port only, never for the admin token.
    pub fn fromEnv(arena: Allocator, io: std.Io, env: *const std.process.Environ.Map) !Client {
        const agent = nonEmpty(env, "PLEROMA_AGENT");
        var token: []const u8 = "";
        if (agent != null) token = nonEmpty(env, "PLEROMA_TOKEN") orelse return error.MissingToken;
        const root = try paths.dataDir(arena, env);
        const info = store.readServerInfo(arena, io, root) catch |err| switch (err) {
            error.FileNotFound => return error.ServerNotRunning,
            else => |e| return e,
        };
        return .{
            .port = info.port,
            .identity = if (agent) |id| .{ .agent = .{ .id = id, .token = token } } else .{ .user = info.admin_token },
        };
    }

    /// Connects as Abraxas using `PLEROMA_ABRAXAS_TOKEN` or `<data>/abraxas.token`,
    /// and `PLEROMA_URL` or `<data>/server.json` for the server address.
    pub fn fromAbraxas(arena: Allocator, io: std.Io, env: *const std.process.Environ.Map, data_override: ?[]const u8) !Client {
        const root = if (data_override) |d| d else try paths.dataDir(arena, env);
        const token: []const u8 = if (nonEmpty(env, "PLEROMA_ABRAXAS_TOKEN")) |t|
            t
        else blk: {
            const loaded = abraxas.loadToken(io, root) orelse return error.MissingToken;
            break :blk try arena.dupe(u8, &loaded);
        };
        if (nonEmpty(env, "PLEROMA_URL")) |raw_url| {
            const trimmed = std.mem.trimEnd(u8, raw_url, "/");
            return .{ .port = 0, .base_url = trimmed, .identity = .{ .abraxas = token } };
        }
        const info = store.readServerInfo(arena, io, root) catch |err| switch (err) {
            error.FileNotFound => return error.ServerNotRunning,
            else => |e| return e,
        };
        return .{ .port = info.port, .identity = .{ .abraxas = token } };
    }

    /// error.ServerUnreachable or error.Timeout; any HTTP status is a Reply.
    pub fn get(self: *const Client, arena: Allocator, path: []const u8) !Reply {
        return self.send(arena, .GET, path, null);
    }

    pub fn post(self: *const Client, arena: Allocator, path: []const u8, body_json: []const u8) !Reply {
        return self.send(arena, .POST, path, body_json);
    }

    /// POST /v1/command.
    pub fn command(self: *const Client, arena: Allocator, cmd: core.Command) !Reply {
        return self.post(arena, "/v1/command", try commandBody(arena, cmd));
    }

    fn send(self: *const Client, arena: Allocator, method: std.http.Method, path: []const u8, body: ?[]const u8) !Reply {
        const io = @import("../rt.zig").io();
        const url = if (self.base_url) |base|
            try std.fmt.allocPrint(arena, "{s}{s}", .{ base, path })
        else
            try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}{s}", .{ self.port, path });
        var headers: std.ArrayList(std.http.Header) = .empty;
        const token = switch (self.identity) {
            .user => |t| t,
            .abraxas => |t| t,
            .agent => |a| a.token,
        };
        try headers.append(arena, .{ .name = "Authorization", .value = try std.fmt.allocPrint(arena, "Bearer {s}", .{token}) });
        if (self.identity == .agent) {
            try headers.append(arena, .{ .name = "X-Pleroma-Agent", .value = self.identity.agent.id });
        }

        const Race = union(enum) { fetch: anyerror!Fetched, timer: std.Io.Cancelable!void };
        var buf: [2]Race = undefined;
        var race: std.Io.Select(Race) = .init(io, &buf);
        defer race.cancelDiscard();
        race.concurrent(.fetch, doFetch, .{ arena, io, url, method, headers.items, body }) catch return error.ServerUnreachable;
        race.concurrent(.timer, sleepFor, .{ io, self.timeout_ms }) catch return error.ServerUnreachable;
        switch (try race.await()) {
            .fetch => |r| {
                const got = r catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Canceled => return error.Canceled,
                    else => return error.ServerUnreachable,
                };
                const json = std.json.parseFromSliceLeaky(std.json.Value, arena, got.body, .{ .allocate = .alloc_always }) catch std.json.Value.null;
                const reply: Reply = .{ .status = got.status, .body = got.body, .json = json };
                if (self.capture) |slot| slot.* = reply;
                return reply;
            },
            .timer => |slept| {
                try slept;
                return error.Timeout;
            },
        }
    }
};

const Fetched = struct { status: u16, body: []const u8 };

fn doFetch(arena: Allocator, io: std.Io, url: []const u8, method: std.http.Method, headers: []const std.http.Header, body: ?[]const u8) anyerror!Fetched {
    var http_client: std.http.Client = .{ .allocator = arena, .io = io };
    defer http_client.deinit();
    var out: std.Io.Writer.Allocating = .init(arena);
    const res = try http_client.fetch(.{
        .location = .{ .url = url },
        .method = method,
        .payload = body,
        .extra_headers = headers,
        .headers = if (body != null) .{ .content_type = .{ .override = "application/json" } } else .{},
        .response_writer = &out.writer,
        .redirect_behavior = .unhandled,
        .keep_alive = false,
    });
    return .{ .status = @backingInt(res.status), .body = out.written() };
}

fn sleepFor(io: std.Io, ms: u32) std.Io.Cancelable!void {
    try io.sleep(.fromMilliseconds(ms), .awake);
}

fn nonEmpty(env: *const std.process.Environ.Map, key: []const u8) ?[]const u8 {
    const v = env.get(key) orelse return null;
    return if (v.len == 0) null else v;
}

/// The refusal in a non-ok reply, or null.
pub fn refusalOf(reply: Reply) ?struct { code: []const u8, message: []const u8 } {
    if (reply.json != .object) return null;
    const obj = reply.json.object;
    if (obj.get("ok")) |ok| if (ok == .bool and ok.bool) return null;
    const code = obj.get("code") orelse return null;
    const message = obj.get("message") orelse return null;
    if (code != .string or message != .string) return null;
    return .{ .code = code.string, .message = message.string };
}
