//! pleroma spike-http [--port N] [--port-file <path>]
//!
//! The P0 probe server, on 127.0.0.1:
//!   GET  /health   200 {"ok":true}
//!   POST /echo     200 with the request body
//!   GET  /events   server-sent events: "tick" frames {"n":1}, {"n":2} and
//!                  {"n":3} 100 ms apart, then a ": keepalive" comment every 15 s
//! --port N          port to bind (default 0, any free port)
//! --port-file path  receives the bound port as decimal text, written once
//!                   the server is listening
//! Runs until killed.

const std = @import("std");
const rt = @import("../rt.zig");
const http = @import("../net/http.zig");

const Allocator = std.mem.Allocator;

const usage = "usage: pleroma spike-http [--port N] [--port-file <path>]\n";

/// args are the arguments after "spike-http".
pub fn cli(gpa: Allocator, args: []const []const u8) !u8 {
    var port: u16 = 0;
    var port_file: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--port")) {
            i += 1;
            if (i == args.len) return usageError();
            port = std.fmt.parseInt(u16, args[i], 10) catch return usageError();
        } else if (std.mem.eql(u8, a, "--port-file")) {
            i += 1;
            if (i == args.len) return usageError();
            port_file = args[i];
        } else return usageError();
    }

    var server = http.Server.init(gpa, .{ .port = port });
    defer server.deinit();
    try addRoutes(&server);
    const bound = try server.listen();
    if (port_file) |path| try writePortFile(path, bound);
    std.debug.print("pleroma spike-http: listening on http://127.0.0.1:{d}\n", .{bound});
    try server.serve();
    return 0;
}

/// The spike's routes; the tests in net/http_test.zig use them too.
pub fn addRoutes(server: *http.Server) !void {
    try server.route(.GET, "/health", health, null);
    try server.route(.POST, "/echo", echo, null);
    try server.route(.GET, "/events", events, null);
}

fn usageError() u8 {
    std.debug.print("{s}", .{usage});
    return 2;
}

/// Writes <path>.tmp, then renames it over path, so a reader never sees a partial file.
fn writePortFile(path: []const u8, port: u16) !void {
    const io = rt.io();
    var tmp_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp = std.fmt.bufPrint(&tmp_buf, "{s}.tmp", .{path}) catch return error.NameTooLong;
    var text_buf: [8]u8 = undefined;
    const text = std.fmt.bufPrint(&text_buf, "{d}", .{port}) catch unreachable;
    const cwd = std.Io.Dir.cwd();
    try cwd.writeFile(io, .{ .sub_path = tmp, .data = text });
    try cwd.rename(tmp, cwd, path, io);
}

fn health(ctx: ?*anyopaque, arena: Allocator, req: *const http.Request, res: *http.Response) anyerror!void {
    _ = ctx;
    _ = arena;
    _ = req;
    try res.json(200, "{\"ok\":true}");
}

fn echo(ctx: ?*anyopaque, arena: Allocator, req: *const http.Request, res: *http.Response) anyerror!void {
    _ = ctx;
    _ = arena;
    try res.json(200, req.body);
}

fn events(ctx: ?*anyopaque, arena: Allocator, req: *const http.Request, res: *http.Response) anyerror!void {
    _ = ctx;
    _ = req;
    const io = rt.io();
    const sse = try res.startSse();
    for (1..4) |n| {
        if (n > 1) try io.sleep(.fromMilliseconds(100), .awake);
        const data = try std.json.Stringify.valueAlloc(arena, .{ .n = n }, .{});
        sse.send("tick", data) catch |err| switch (err) {
            error.Closed => return,
            else => |e| return e,
        };
    }
    while (true) {
        try io.sleep(.fromSeconds(15), .awake);
        sse.comment("keepalive") catch |err| switch (err) {
            error.Closed => return,
            else => |e| return e,
        };
    }
}
