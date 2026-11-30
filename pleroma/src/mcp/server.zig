//! MCP server over the stdio transport: newline-delimited JSON-RPC 2.0.
//!
//! handleLine is pure (one message in, at most one line out) and is what the
//! tests drive. serveStdio wires it to stdin and stdout. Tools are plain
//! function pointers with an opaque context.

const std = @import("std");
const rt = @import("../rt.zig");

const json = std.json;
const Allocator = std.mem.Allocator;
const Value = json.Value;
const Stringify = json.Stringify;

pub const supported_versions = [_][]const u8{ "2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05" };
pub const fallback_version = "2025-06-18";

pub const ToolCall = struct { name: []const u8, arguments: std.json.Value, meta: ?std.json.Value };
pub const ToolResult = struct { text: []const u8, is_error: bool = false };
pub const ToolFn = *const fn (ctx: ?*anyopaque, arena: std.mem.Allocator, call: ToolCall) anyerror!ToolResult;
pub const ToolDef = struct { name: []const u8, description: []const u8, input_schema_json: []const u8, func: ToolFn, ctx: ?*anyopaque = null };
pub const Options = struct { name: []const u8 = "pleroma", version: []const u8 = "0.0.0", instructions: ?[]const u8 = null, channel: bool = false, max_line: usize = max_line_bytes };

/// Sees every non-blank inbound line in serveStdio, before it is handled.
pub const LineTap = struct {
    ctx: ?*anyopaque = null,
    func: *const fn (ctx: ?*anyopaque, line: []const u8) void,
};

/// Default for Options.max_line: the longest inbound line serveStdio accepts.
/// A longer line is dropped and answered with a -32700 error.
pub const max_line_bytes: usize = 16 << 20;

const code_parse_error = -32700;
const code_invalid_request = -32600;
const code_method_not_found = -32601;
const code_invalid_params = -32602;

pub const Server = struct {
    gpa: Allocator,
    opts: Options,
    tools: std.ArrayList(Tool) = .empty,
    /// Set before serveStdio to observe inbound traffic (spike-mcp --log).
    inbound_tap: ?LineTap = null,
    /// Serializes sendLine so a notification never interleaves with a response.
    out_mutex: std.Io.Mutex = .init,

    const Tool = struct {
        def: ToolDef,
        /// def.input_schema_json re-serialized minified; owned by gpa.
        schema: []const u8,
    };

    pub fn init(gpa: std.mem.Allocator, opts: Options) Server {
        return .{ .gpa = gpa, .opts = opts };
    }

    pub fn deinit(self: *Server) void {
        for (self.tools.items) |t| self.gpa.free(t.schema);
        self.tools.deinit(self.gpa);
        self.* = undefined;
    }

    /// Registers a tool. The schema must be a JSON object. It is stored
    /// minified, so a multi-line literal cannot break the one-message-per-line
    /// framing. def's strings and ctx must outlive the server.
    pub fn addTool(self: *Server, def: ToolDef) !void {
        if (self.findTool(def.name) != null) return error.DuplicateTool;
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const schema_value = try parseVerbatim(arena_state.allocator(), def.input_schema_json);
        if (schema_value != .object) return error.InvalidSchema;
        const schema = try Stringify.valueAlloc(self.gpa, schema_value, .{});
        errdefer self.gpa.free(schema);
        try self.tools.append(self.gpa, .{ .def = def, .schema = schema });
    }

    /// One JSON-RPC message in; zero or one response line out (no newline). Bad input gives an error response, never a Zig error.
    /// The only errors are allocation failures. The returned line lives in arena.
    pub fn handleLine(self: *Server, arena: std.mem.Allocator, line: []const u8) !?[]const u8 {
        return self.handle(arena, line) catch |err| switch (err) {
            // Writer.Allocating only fails when it cannot grow.
            error.WriteFailed, error.OutOfMemory => return error.OutOfMemory,
        };
    }

    fn handle(self: *Server, arena: Allocator, line: []const u8) error{ OutOfMemory, WriteFailed }!?[]const u8 {
        const msg = json.parseFromSliceLeaky(Value, arena, line, .{ .allocate = .alloc_always }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return try errorLine(arena, .null, code_parse_error, "Parse error"),
        };
        if (msg != .object) return try errorLine(arena, .null, code_invalid_request, "Invalid Request: expected an object");
        const obj = msg.object;
        const id = obj.get("id");

        const method = obj.get("method") orelse {
            // A response to a request we sent, or junk with no id: never answered.
            if (id == null or obj.contains("result") or obj.contains("error")) return null;
            return try errorLine(arena, if (isValidId(id.?)) id.? else .null, code_invalid_request, "Invalid Request: missing method");
        };
        // A notification (no id) never gets a response, whatever its method.
        const req_id = id orelse return null;
        if (!isValidId(req_id)) return try errorLine(arena, .null, code_invalid_request, "Invalid Request: id must be a string or a number");
        if (method != .string) return try errorLine(arena, req_id, code_invalid_request, "Invalid Request: method must be a string");

        const params = obj.get("params");
        if (params) |p| if (p != .object and p != .array)
            return try errorLine(arena, req_id, code_invalid_params, "Invalid params: params must be an object");

        const m = method.string;
        if (std.mem.eql(u8, m, "initialize")) return try self.initializeResult(arena, req_id, params);
        if (std.mem.eql(u8, m, "ping")) return try emptyResult(arena, req_id);
        if (std.mem.eql(u8, m, "tools/list")) return try self.toolsListResult(arena, req_id);
        if (std.mem.eql(u8, m, "tools/call")) return try self.toolsCallResult(arena, req_id, params);
        return try errorLine(arena, req_id, code_method_not_found, try std.fmt.allocPrint(arena, "Method not found: {s}", .{m}));
    }

    fn initializeResult(self: *Server, arena: Allocator, id: Value, params: ?Value) ![]const u8 {
        var aw: std.Io.Writer.Allocating = .init(arena);
        var s: Stringify = .{ .writer = &aw.writer };
        try beginResult(&s, id);

        try s.beginObject();
        try s.objectField("protocolVersion");
        try s.write(negotiateVersion(params));

        try s.objectField("capabilities");
        try s.beginObject();
        try s.objectField("tools");
        try s.beginObject();
        try s.endObject();
        if (self.opts.channel) {
            try s.objectField("experimental");
            try s.beginObject();
            try s.objectField("claude/channel");
            try s.beginObject();
            try s.endObject();
            try s.endObject();
        }
        try s.endObject();

        try s.objectField("serverInfo");
        try s.beginObject();
        try s.objectField("name");
        try s.write(self.opts.name);
        try s.objectField("version");
        try s.write(self.opts.version);
        try s.endObject();

        if (self.opts.instructions) |text| {
            try s.objectField("instructions");
            try s.write(text);
        }
        try s.endObject();

        try s.endObject();
        return aw.written();
    }

    fn toolsListResult(self: *Server, arena: Allocator, id: Value) ![]const u8 {
        var aw: std.Io.Writer.Allocating = .init(arena);
        var s: Stringify = .{ .writer = &aw.writer };
        try beginResult(&s, id);

        try s.beginObject();
        try s.objectField("tools");
        try s.beginArray();
        for (self.tools.items) |t| {
            try s.beginObject();
            try s.objectField("name");
            try s.write(t.def.name);
            try s.objectField("description");
            try s.write(t.def.description);
            try s.objectField("inputSchema");
            // Validated and minified by addTool, so it is safe to splice.
            try s.beginWriteRaw();
            try s.writer.writeAll(t.schema);
            s.endWriteRaw();
            try s.endObject();
        }
        try s.endArray();
        try s.endObject();

        try s.endObject();
        return aw.written();
    }

    fn toolsCallResult(self: *Server, arena: Allocator, id: Value, params: ?Value) ![]const u8 {
        const p = params orelse return errorLine(arena, id, code_invalid_params, "Invalid params: tools/call needs params");
        if (p != .object) return errorLine(arena, id, code_invalid_params, "Invalid params: params must be an object");
        const name_v = p.object.get("name") orelse return errorLine(arena, id, code_invalid_params, "Invalid params: missing tool name");
        if (name_v != .string) return errorLine(arena, id, code_invalid_params, "Invalid params: tool name must be a string");
        const name = name_v.string;
        const tool = self.findTool(name) orelse
            return errorLine(arena, id, code_invalid_params, try std.fmt.allocPrint(arena, "Unknown tool: {s}", .{name}));
        const arguments: Value = p.object.get("arguments") orelse .{ .object = .empty };
        if (arguments != .object) return errorLine(arena, id, code_invalid_params, "Invalid params: arguments must be an object");

        const call: ToolCall = .{ .name = name, .arguments = arguments, .meta = p.object.get("_meta") };
        // A failing tool is a tool result with isError set (the model sees it),
        // not a protocol error. Only running out of memory propagates.
        const result: ToolResult = tool.def.func(tool.def.ctx, arena, call) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => .{ .text = try std.fmt.allocPrint(arena, "{s} failed: {s}", .{ name, @errorName(err) }), .is_error = true },
        };

        var aw: std.Io.Writer.Allocating = .init(arena);
        var s: Stringify = .{ .writer = &aw.writer };
        try beginResult(&s, id);
        try s.beginObject();
        try s.objectField("content");
        try s.beginArray();
        try s.beginObject();
        try s.objectField("type");
        try s.write("text");
        try s.objectField("text");
        try s.write(result.text);
        try s.endObject();
        try s.endArray();
        try s.objectField("isError");
        try s.write(result.is_error);
        try s.endObject();
        try s.endObject();
        return aw.written();
    }

    fn findTool(self: *const Server, name: []const u8) ?*const Tool {
        for (self.tools.items) |*t| if (std.mem.eql(u8, t.def.name, name)) return t;
        return null;
    }

    /// Newline-delimited JSON-RPC on stdin/stdout until EOF; flush after every line.
    pub fn serveStdio(self: *Server) !void {
        const io = rt.io();
        var in_buf: [64 * 1024]u8 = undefined;
        var stdin_reader = rt.stdin().readerStreaming(io, &in_buf);
        const in = &stdin_reader.interface;

        var line: std.Io.Writer.Allocating = .init(self.gpa);
        defer line.deinit();
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();

        while (true) {
            line.clearRetainingCapacity();
            _ = arena_state.reset(.retain_capacity);
            const arena = arena_state.allocator();

            _ = in.streamDelimiterLimit(&line.writer, '\n', .limited(self.opts.max_line)) catch |err| switch (err) {
                error.ReadFailed => return stdin_reader.err orelse error.ReadFailed,
                error.WriteFailed => return error.OutOfMemory,
                error.StreamTooLong => {
                    const ended = if (in.discardDelimiterInclusive('\n')) |_| false else |e| switch (e) {
                        error.EndOfStream => true,
                        error.ReadFailed => return stdin_reader.err orelse error.ReadFailed,
                    };
                    try self.sendLine(try errorLine(arena, .null, code_parse_error, "Parse error: line too long"));
                    if (ended) return;
                    continue;
                },
            };
            // streamDelimiterLimit leaves the delimiter buffered. Consume it, or
            // learn that stdin has ended (possibly after a final unterminated line).
            const at_eof = if (in.takeByte()) |_| false else |err| switch (err) {
                error.EndOfStream => true,
                error.ReadFailed => return stdin_reader.err orelse error.ReadFailed,
            };

            // cmd's "echo {...} |" sends a trailing space and CRLF.
            const text = std.mem.trim(u8, line.written(), " \t\r");
            if (text.len != 0) {
                if (self.inbound_tap) |tap| tap.func(tap.ctx, text);
                if (try self.handleLine(arena, text)) |out| try self.sendLine(out);
            }
            if (at_eof) return;
        }
    }

    /// Writes line and "\n" to stdout and flushes, under the output lock.
    /// Safe to call from any thread, for example to push notifications while
    /// serveStdio is blocked reading stdin. line must not contain a newline.
    pub fn sendLine(self: *Server, line: []const u8) !void {
        const io = rt.io();
        self.out_mutex.lockUncancelable(io);
        defer self.out_mutex.unlock(io);
        var buf: [4096]u8 = undefined;
        var stdout_writer = rt.stdout().writerStreaming(io, &buf);
        const w = &stdout_writer.interface;
        w.writeAll(line) catch return stdout_writer.err orelse error.WriteFailed;
        w.writeByte('\n') catch return stdout_writer.err orelse error.WriteFailed;
        w.flush() catch return stdout_writer.err orelse error.WriteFailed;
    }
};

/// {"jsonrpc":"2.0","method":<method>,"params":<params_json>}, one line.
/// params_json is re-serialized minified (numbers kept verbatim), so it must be valid JSON.
pub fn notificationLine(arena: std.mem.Allocator, method: []const u8, params_json: []const u8) ![]const u8 {
    const params = try parseVerbatim(arena, params_json);
    var aw: std.Io.Writer.Allocating = .init(arena);
    var s: Stringify = .{ .writer = &aw.writer };
    writeNotification(&s, method, params) catch return error.OutOfMemory;
    return aw.written();
}

fn writeNotification(s: *Stringify, method: []const u8, params: Value) Stringify.Error!void {
    try s.beginObject();
    try s.objectField("jsonrpc");
    try s.write("2.0");
    try s.objectField("method");
    try s.write(method);
    try s.objectField("params");
    try s.write(params);
    try s.endObject();
}

/// Parses JSON keeping numbers as their source text, so re-serializing is lossless.
fn parseVerbatim(arena: Allocator, src: []const u8) error{ OutOfMemory, InvalidJson }!Value {
    return json.parseFromSliceLeaky(Value, arena, src, .{ .parse_numbers = false }) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidJson,
    };
}

fn negotiateVersion(params: ?Value) []const u8 {
    const p = params orelse return fallback_version;
    if (p != .object) return fallback_version;
    const requested = p.object.get("protocolVersion") orelse return fallback_version;
    if (requested != .string) return fallback_version;
    for (supported_versions) |v| if (std.mem.eql(u8, v, requested.string)) return v;
    return fallback_version;
}

fn isValidId(id: Value) bool {
    return switch (id) {
        .string, .integer, .number_string, .float => true,
        .null, .bool, .array, .object => false,
    };
}

/// Writes {"jsonrpc":"2.0","id":<id>,"result": and leaves the result value to the caller,
/// who must then close the outer object.
fn beginResult(s: *Stringify, id: Value) Stringify.Error!void {
    try s.beginObject();
    try s.objectField("jsonrpc");
    try s.write("2.0");
    try s.objectField("id");
    try s.write(id);
    try s.objectField("result");
}

fn emptyResult(arena: Allocator, id: Value) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    var s: Stringify = .{ .writer = &aw.writer };
    try beginResult(&s, id);
    try s.beginObject();
    try s.endObject();
    try s.endObject();
    return aw.written();
}

fn errorLine(arena: Allocator, id: Value, code: i64, message: []const u8) error{WriteFailed}![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    var s: Stringify = .{ .writer = &aw.writer };
    try s.beginObject();
    try s.objectField("jsonrpc");
    try s.write("2.0");
    try s.objectField("id");
    try s.write(id);
    try s.objectField("error");
    try s.beginObject();
    try s.objectField("code");
    try s.write(code);
    try s.objectField("message");
    try s.write(message);
    try s.endObject();
    try s.endObject();
    return aw.written();
}
