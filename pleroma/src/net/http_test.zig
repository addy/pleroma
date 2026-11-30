//! Tests for net/http.zig: SSE framing, routing, fixed error responses and
//! server-sent events over a real 127.0.0.1 socket.

const std = @import("std");
const http = @import("http.zig");
const spike = @import("../spike/http.zig");
const log = @import("../log.zig");

const testing = std.testing;
const net = std.Io.net;

const io = testing.io;
const gpa = testing.allocator;

const ServeFuture = std.Io.Future(@typeInfo(@TypeOf(http.Server.serve)).@"fn".return_type.?);

/// A Server on 127.0.0.1, port 0, with serve() running as a concurrent task.
const Harness = struct {
    server: http.Server,
    port: u16 = 0,
    task: ?ServeFuture = null,

    fn init(max_body: usize) Harness {
        return initOptions(.{ .max_body = max_body });
    }

    fn initOptions(opts: http.Options) Harness {
        return .{ .server = http.Server.init(gpa, opts) };
    }

    /// Binds and starts serving. Add routes before calling this.
    fn run(h: *Harness) !void {
        h.port = try h.server.listen();
        try testing.expect(h.port != 0);
        h.task = try io.concurrent(http.Server.serve, .{&h.server});
    }

    fn deinit(h: *Harness) void {
        if (h.task) |*task| {
            h.server.stop();
            task.await(io) catch |err| std.debug.panic("serve returned {t}", .{err});
        }
        h.server.deinit();
    }
};

const Fetched = struct {
    status: std.http.Status,
    body: []u8,
};

/// One request with std.http.Client. The caller frees body.
fn fetch(port: u16, method: std.http.Method, path: []const u8, payload: ?[]const u8) !Fetched {
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    var url_buf: [128]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}{s}", .{ port, path });
    var body: std.Io.Writer.Allocating = .init(gpa);
    errdefer body.deinit();
    const result = try client.fetch(.{
        .location = .{ .url = url },
        .method = method,
        .payload = payload,
        .response_writer = &body.writer,
    });
    return .{ .status = result.status, .body = try body.toOwnedSlice() };
}

fn expectFetch(port: u16, method: std.http.Method, path: []const u8, payload: ?[]const u8, status: u10, body: ?[]const u8) !void {
    const got = try fetch(port, method, path, payload);
    defer gpa.free(got.body);
    try testing.expectEqual(status, @backingInt(got.status));
    if (body) |b| try testing.expectEqualStrings(b, got.body);
}

fn connect(port: u16) !net.Stream {
    const addr: net.IpAddress = .{ .ip4 = .loopback(port) };
    return addr.connect(io, .{ .mode = .stream });
}

/// One line without its LF or a trailing CR.
fn takeLine(r: *std.Io.Reader) ![]const u8 {
    const line = (try r.takeDelimiter('\n')) orelse return error.EndOfStream;
    return std.mem.trimEnd(u8, line, "\r");
}

/// Sends a raw GET for path and checks the SSE response head.
fn openEvents(stream: net.Stream, reader: *std.Io.Reader) !void {
    var wbuf: [256]u8 = undefined;
    var w = stream.writer(io, &wbuf);
    try w.interface.writeAll("GET /events HTTP/1.1\r\nHost: x\r\n\r\n");
    try w.interface.flush();

    try testing.expectEqualStrings("HTTP/1.1 200 OK", try takeLine(reader));
    var content_type: ?[]const u8 = null;
    var cache_control: ?[]const u8 = null;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    while (true) {
        const line = try takeLine(reader);
        if (line.len == 0) break;
        const colon = std.mem.findScalar(u8, line, ':') orelse return error.BadHeaderLine;
        const name = line[0..colon];
        const value = try arena.dupe(u8, std.mem.trim(u8, line[colon + 1 ..], " \t"));
        if (std.ascii.eqlIgnoreCase(name, "content-type")) content_type = value;
        if (std.ascii.eqlIgnoreCase(name, "cache-control")) cache_control = value;
        if (std.ascii.eqlIgnoreCase(name, "content-length")) return error.SseHasContentLength;
        if (std.ascii.eqlIgnoreCase(name, "transfer-encoding")) return error.SseIsChunked;
    }
    try testing.expectEqualStrings("text/event-stream", content_type orelse return error.NoContentType);
    try testing.expectEqualStrings("no-cache", cache_control orelse return error.NoCacheControl);
}

const Frame = struct { event: []const u8, data: []const u8 };

/// Reads the next SSE frame, skipping comments. Strings live in arena.
fn readFrame(arena: std.mem.Allocator, r: *std.Io.Reader) !Frame {
    var event: []const u8 = "";
    var data: std.ArrayList(u8) = .empty;
    var fields: usize = 0;
    while (true) {
        const line = try takeLine(r);
        if (line.len == 0) {
            if (fields == 0) continue;
            break;
        }
        if (line[0] == ':') continue;
        fields += 1;
        if (std.mem.startsWith(u8, line, "event: ")) {
            event = try arena.dupe(u8, line["event: ".len..]);
        } else if (std.mem.startsWith(u8, line, "data: ")) {
            if (data.items.len != 0) try data.append(arena, '\n');
            try data.appendSlice(arena, line["data: ".len..]);
        } else return error.UnexpectedSseLine;
    }
    return .{ .event = event, .data = data.items };
}

test "formatSseFrame single line" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const frame = try http.formatSseFrame(arena_state.allocator(), "tick", "{\"n\":1}");
    try testing.expectEqualStrings("event: tick\ndata: {\"n\":1}\n\n", frame);
}

test "formatSseFrame multi-line data" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const frame = try http.formatSseFrame(arena_state.allocator(), "m", "a\nb");
    try testing.expectEqualStrings("event: m\ndata: a\ndata: b\n\n", frame);
}

test "formatSseFrame splits CRLF and CR, and rejects a newline in the event name" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("event: m\ndata: a\ndata: b\ndata: c\n\n", try http.formatSseFrame(arena, "m", "a\r\nb\rc"));
    try testing.expectEqualStrings("event: m\ndata: a\ndata: \n\n", try http.formatSseFrame(arena, "m", "a\n"));
    try testing.expectError(error.InvalidEventName, http.formatSseFrame(arena, "a\nb", "x"));
}

test "health, echo, 404, 405" {
    var h: Harness = .init(1 << 20);
    defer h.deinit();
    try spike.addRoutes(&h.server);
    try h.run();

    try expectFetch(h.port, .GET, "/health", null, 200, "{\"ok\":true}");
    try expectFetch(h.port, .POST, "/echo", "{\"a\":1}", 200, "{\"a\":1}");
    try expectFetch(h.port, .GET, "/nope", null, 404, "{\"error\":\"not_found\"}");
    try expectFetch(h.port, .POST, "/health", "{}", 405, "{\"error\":\"method_not_allowed\"}");
}

test "413 on oversized body" {
    var h: Harness = .init(16);
    defer h.deinit();
    try spike.addRoutes(&h.server);
    try h.run();

    const seventeen = "xxxxxxxxxxxxxxxxx";
    const sixteen = "yyyyyyyyyyyyyyyy";
    try testing.expectEqual(17, seventeen.len);
    try testing.expectEqual(16, sixteen.len);
    try expectFetch(h.port, .POST, "/echo", seventeen, 413, "{\"error\":\"too_large\"}");
    // Exactly max_body is accepted.
    try expectFetch(h.port, .POST, "/echo", sixteen, 200, sixteen);
}

test "413 reaches a client that sent a large body" {
    var h: Harness = .init(16);
    defer h.deinit();
    try spike.addRoutes(&h.server);
    try h.run();

    // Bigger than one socket read, so the server must drain it in a loop
    // before closing, or the client sees a reset instead of the 413.
    const big = try gpa.alloc(u8, 200 * 1024);
    defer gpa.free(big);
    @memset(big, 'z');
    try expectFetch(h.port, .POST, "/echo", big, 413, "{\"error\":\"too_large\"}");
    try expectFetch(h.port, .POST, "/nope", big, 404, "{\"error\":\"not_found\"}");
}

const Probe = struct {
    hits: usize = 0,

    fn handle(ctx: ?*anyopaque, arena: std.mem.Allocator, req: *const http.Request, res: *http.Response) anyerror!void {
        const self: *Probe = @ptrCast(@alignCast(ctx.?));
        self.hits += 1;
        const body = try std.fmt.allocPrint(arena, "{s}|{s}|{s}|{s}", .{
            req.path,
            req.query,
            req.header("x-probe") orelse "none",
            req.header("X-Missing") orelse "none",
        });
        try res.json(201, body);
    }
};

test "custom route sees path, query, headers and ctx" {
    var h: Harness = .init(1 << 20);
    defer h.deinit();
    var probe: Probe = .{};
    try h.server.route(.GET, "/probe", Probe.handle, &probe);
    try h.run();

    const stream = try connect(h.port);
    defer stream.close(io);
    var wbuf: [256]u8 = undefined;
    var w = stream.writer(io, &wbuf);
    try w.interface.writeAll("GET /probe?a=1&b=2 HTTP/1.1\r\nHost: x\r\nX-PROBE: hello\r\n\r\n");
    try w.interface.flush();
    var rbuf: [4096]u8 = undefined;
    var r = stream.reader(io, &rbuf);
    const response = try r.interface.allocRemaining(gpa, .limited(4096));
    defer gpa.free(response);

    try testing.expect(std.mem.startsWith(u8, response, "HTTP/1.1 201 Created\r\n"));
    try testing.expect(std.ascii.findIgnoreCase(response, "\r\nconnection: close\r\n") != null);
    try testing.expect(std.mem.endsWith(u8, response, "\r\n\r\n/probe|a=1&b=2|hello|none"));
    try testing.expectEqual(1, probe.hits);
}

test "sse delivers three frames" {
    var h: Harness = .init(1 << 20);
    defer h.deinit();
    try spike.addRoutes(&h.server);
    try h.run();

    const stream = try connect(h.port);
    defer stream.close(io);
    var rbuf: [4096]u8 = undefined;
    var r = stream.reader(io, &rbuf);
    try openEvents(stream, &r.interface);

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const expected = [_][]const u8{ "{\"n\":1}", "{\"n\":2}", "{\"n\":3}" };
    var ticks: usize = 0;
    while (ticks < expected.len) {
        const frame = try readFrame(arena_state.allocator(), &r.interface);
        if (!std.mem.eql(u8, frame.event, "tick")) continue;
        try testing.expectEqualStrings(expected[ticks], frame.data);
        ticks += 1;
    }
}

/// An /events route that sends a tick every 20 ms and counts its returns.
const Ticker = struct {
    returned: std.atomic.Value(usize) = .init(0),

    fn handle(ctx: ?*anyopaque, arena: std.mem.Allocator, req: *const http.Request, res: *http.Response) anyerror!void {
        _ = arena;
        _ = req;
        const self: *Ticker = @ptrCast(@alignCast(ctx.?));
        defer _ = self.returned.fetchAdd(1, .acq_rel);
        const sse = try res.startSse();
        var n: usize = 1;
        while (true) : (n += 1) {
            var buf: [32]u8 = undefined;
            try sse.send("tick", try std.fmt.bufPrint(&buf, "{{\"n\":{d}}}", .{n}));
            try io.sleep(.fromMilliseconds(20), .awake);
        }
    }
};

test "sse client disconnect leaves server healthy" {
    var h: Harness = .init(1 << 20);
    defer h.deinit();
    var ticker: Ticker = .{};
    try spike.addRoutes(&h.server);
    try h.server.route(.GET, "/ticks", Ticker.handle, &ticker);
    try h.run();

    {
        const stream = try connect(h.port);
        defer stream.close(io);
        var wbuf: [256]u8 = undefined;
        var w = stream.writer(io, &wbuf);
        try w.interface.writeAll("GET /ticks HTTP/1.1\r\nHost: x\r\n\r\n");
        try w.interface.flush();
        var rbuf: [4096]u8 = undefined;
        var r = stream.reader(io, &rbuf);
        try testing.expectEqualStrings("HTTP/1.1 200 OK", try takeLine(&r.interface));
        while ((try takeLine(&r.interface)).len != 0) {}
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const frame = try readFrame(arena_state.allocator(), &r.interface);
        try testing.expectEqualStrings("tick", frame.event);
        try testing.expectEqualStrings("{\"n\":1}", frame.data);
        try testing.expectEqual(0, ticker.returned.load(.acquire));
    }
    // The handler notices the closed socket and returns.
    var waited: usize = 0;
    while (ticker.returned.load(.acquire) == 0 and waited < 2000) : (waited += 20) {
        try io.sleep(.fromMilliseconds(20), .awake);
    }
    try testing.expectEqual(1, ticker.returned.load(.acquire));
    try expectFetch(h.port, .GET, "/health", null, 200, "{\"ok\":true}");
}

fn boom(ctx: ?*anyopaque, arena: std.mem.Allocator, req: *const http.Request, res: *http.Response) anyerror!void {
    _ = ctx;
    _ = arena;
    _ = req;
    _ = res;
    return error.Boom;
}

test "a handler error is logged with its route" {
    var mem = log.MemoryLog.init(gpa);
    defer mem.deinit();
    var h: Harness = .initOptions(.{ .log = mem.log() });
    defer h.deinit();
    try h.server.route(.GET, "/boom", boom, null);
    try h.run();

    try expectFetch(h.port, .GET, "/boom", null, 500, "{\"error\":\"internal\"}");
    try testing.expect(mem.contains("GET /boom: Boom"));
}

fn readSome(stream: net.Stream) !usize {
    var buf: [64]u8 = undefined;
    var data: [1][]u8 = .{&buf};
    const result = io.operate(.{ .net_read = .{ .socket_handle = stream.socket.handle, .data = &data } }) catch |err| return err;
    const read = result.net_read catch |err| switch (err) {
        error.ConnectionResetByPeer => return 0,
        else => return err,
    };
    return read.data_len;
}

fn sleep2s() std.Io.Cancelable!void {
    return io.sleep(.fromSeconds(2), .awake);
}

/// Waits up to two seconds for the server to close the connection. A
/// reset counts as closed; data from the server or silence does not.
/// (io.operateTimeout cannot do net_read on Windows, so this races a sleep.)
fn expectClosedWithin2s(stream: net.Stream) !void {
    const Race = union(enum) { read: anyerror!usize, timer: std.Io.Cancelable!void };
    var buf: [2]Race = undefined;
    var race: std.Io.Select(Race) = .init(io, &buf);
    defer race.cancelDiscard();
    try race.concurrent(.read, readSome, .{stream});
    try race.concurrent(.timer, sleep2s, .{});
    switch (try race.await()) {
        .read => |n| try testing.expectEqual(0, try n),
        .timer => return error.ServerDidNotClose,
    }
}

test "an idle connection is closed after the head timeout" {
    var h: Harness = .initOptions(.{ .head_timeout_ms = 200 });
    defer h.deinit();
    try h.run();

    const stream = try connect(h.port);
    defer stream.close(io);
    try expectClosedWithin2s(stream);
}

test "a stalled body is cut off" {
    var h: Harness = .initOptions(.{ .body_timeout_ms = 200 });
    defer h.deinit();
    var probe: Probe = .{};
    try h.server.route(.POST, "/probe", Probe.handle, &probe);
    try h.run();

    const stream = try connect(h.port);
    defer stream.close(io);
    var wbuf: [256]u8 = undefined;
    var w = stream.writer(io, &wbuf);
    try w.interface.writeAll("POST /probe HTTP/1.1\r\nHost: x\r\nContent-Length: 100\r\n\r\n0123456789");
    try w.interface.flush();
    try expectClosedWithin2s(stream);
    try testing.expectEqual(0, probe.hits);
}

test "acceptVerdict stops only on cancellation or a dead listener" {
    try testing.expectEqual(http.AcceptVerdict.stop, http.acceptVerdict(error.Canceled));
    try testing.expectEqual(http.AcceptVerdict.stop, http.acceptVerdict(error.SocketNotListening));
    try testing.expectEqual(http.AcceptVerdict.retry, http.acceptVerdict(error.ConnectionResetByPeer));
    try testing.expectEqual(http.AcceptVerdict.retry, http.acceptVerdict(error.SystemResources));
    try testing.expectEqual(http.AcceptVerdict.retry, http.acceptVerdict(error.Unexpected));
}

test "accept retries back off from 50 ms to a 1 s cap, and log sparsely" {
    try testing.expectEqual(@as(u32, 50), http.retryDelayMs(1));
    try testing.expectEqual(@as(u32, 100), http.retryDelayMs(2));
    try testing.expectEqual(@as(u32, 200), http.retryDelayMs(3));
    try testing.expectEqual(@as(u32, 400), http.retryDelayMs(4));
    try testing.expectEqual(@as(u32, 800), http.retryDelayMs(5));
    try testing.expectEqual(@as(u32, 1000), http.retryDelayMs(6));
    try testing.expectEqual(@as(u32, 1000), http.retryDelayMs(7));
    try testing.expectEqual(@as(u32, 1000), http.retryDelayMs(std.math.maxInt(u32)));
    try testing.expect(http.shouldLogRetry(1));
    try testing.expect(!http.shouldLogRetry(2));
    try testing.expect(!http.shouldLogRetry(99));
    try testing.expect(http.shouldLogRetry(100));
    try testing.expect(!http.shouldLogRetry(101));
    try testing.expect(http.shouldLogRetry(200));
}

const Segment = struct {
    fn handle(_: ?*anyopaque, arena: std.mem.Allocator, req: *const http.Request, res: *http.Response) anyerror!void {
        try res.json(200, try std.fmt.allocPrint(arena, "\"{s}\"", .{req.path}));
    }
    fn exact(_: ?*anyopaque, _: std.mem.Allocator, _: *const http.Request, res: *http.Response) anyerror!void {
        try res.json(200, "\"exact\"");
    }
};

test "a prefix route takes one segment; exact routes win, and 404 and 405 hold" {
    var h: Harness = .init(1 << 20);
    defer h.deinit();
    try h.server.routePrefix(.GET, "/items/", Segment.handle, null);
    try h.server.route(.GET, "/items/all", Segment.exact, null);
    try testing.expectError(error.DuplicateRoute, h.server.routePrefix(.GET, "/items/", Segment.handle, null));
    try h.run();

    try expectFetch(h.port, .GET, "/items/sabaoth", null, 200, "\"/items/sabaoth\"");
    try expectFetch(h.port, .GET, "/items/ialdabaoth%202%2Fa", null, 200, "\"/items/ialdabaoth%202%2Fa\"");
    try expectFetch(h.port, .GET, "/items/all", null, 200, "\"exact\"");
    try expectFetch(h.port, .GET, "/items/", null, 404, "{\"error\":\"not_found\"}");
    try expectFetch(h.port, .GET, "/items/a/b", null, 404, "{\"error\":\"not_found\"}");
    try expectFetch(h.port, .GET, "/items", null, 404, "{\"error\":\"not_found\"}");
    try expectFetch(h.port, .POST, "/items/sabaoth", "{}", 405, "{\"error\":\"method_not_allowed\"}");
}

const ExtraHandlers = struct {
    fn rawHtml(_: ?*anyopaque, _: std.mem.Allocator, _: *const http.Request, res: *http.Response) anyerror!void {
        try res.raw(200, "text/html; charset=utf-8", "X-Content-Type-Options: nosniff\r\n", "<h1>hi</h1>");
    }
    fn redirect(_: ?*anyopaque, _: std.mem.Allocator, _: *const http.Request, res: *http.Response) anyerror!void {
        try res.empty(302, "Location: /ui/\r\nSet-Cookie: pleroma_session=abc; Path=/; HttpOnly; SameSite=Strict\r\n");
    }
    fn preflight(_: ?*anyopaque, _: std.mem.Allocator, _: *const http.Request, res: *http.Response) anyerror!void {
        try res.empty(204, "Access-Control-Allow-Origin: http://localhost:5173\r\nVary: Origin\r\n");
    }
    fn sseCors(_: ?*anyopaque, _: std.mem.Allocator, _: *const http.Request, res: *http.Response) anyerror!void {
        const sse = try res.startSseWithHeaders("Access-Control-Allow-Origin: http://localhost:5173\r\nVary: Origin\r\n");
        try sse.send("changed", "{\"seq\":1}");
    }
    fn subtree(_: ?*anyopaque, arena: std.mem.Allocator, req: *const http.Request, res: *http.Response) anyerror!void {
        try res.raw(200, "text/plain", "", try arena.dupe(u8, req.path));
    }
};

fn rawRequest(port: u16, req_bytes: []const u8) ![]u8 {
    const stream = try connect(port);
    defer stream.close(io);
    var wbuf: [512]u8 = undefined;
    var w = stream.writer(io, &wbuf);
    try w.interface.writeAll(req_bytes);
    try w.interface.flush();
    var rbuf: [4096]u8 = undefined;
    var r = stream.reader(io, &rbuf);
    return r.interface.allocRemaining(gpa, .limited(8192));
}

test "Response.raw, Response.empty, startSseWithHeaders, OPTIONS, and routeSubtree" {
    var h: Harness = .init(1 << 20);
    defer h.deinit();
    try h.server.route(.GET, "/html", ExtraHandlers.rawHtml, null);
    try h.server.route(.GET, "/redir", ExtraHandlers.redirect, null);
    try h.server.route(.GET, "/sse-cors", ExtraHandlers.sseCors, null);
    try h.server.routeSubtree(.GET, "/ui/", ExtraHandlers.subtree, null);
    try h.server.routeSubtree(.OPTIONS, "/", ExtraHandlers.preflight, null);
    try h.run();

    // raw HTML with extra header
    const html_res = try rawRequest(h.port, "GET /html HTTP/1.1\r\nHost: x\r\n\r\n");
    defer gpa.free(html_res);
    try testing.expect(std.mem.startsWith(u8, html_res, "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\n"));
    try testing.expect(std.mem.find(u8, html_res, "X-Content-Type-Options: nosniff\r\n") != null);
    try testing.expect(std.mem.endsWith(u8, html_res, "\r\n\r\n<h1>hi</h1>"));

    // 302 redirect with Set-Cookie
    const redir_res = try rawRequest(h.port, "GET /redir HTTP/1.1\r\nHost: x\r\n\r\n");
    defer gpa.free(redir_res);
    try testing.expect(std.mem.startsWith(u8, redir_res, "HTTP/1.1 302 Found\r\n"));
    try testing.expect(std.mem.find(u8, redir_res, "Location: /ui/\r\n") != null);
    try testing.expect(std.mem.find(u8, redir_res, "Set-Cookie: pleroma_session=abc;") != null);

    // OPTIONS preflight matches exact GET route AND arbitrary paths, without breaking 404 for unknown GET
    const opt_res = try rawRequest(h.port, "OPTIONS /html HTTP/1.1\r\nHost: x\r\n\r\n");
    defer gpa.free(opt_res);
    try testing.expect(std.mem.startsWith(u8, opt_res, "HTTP/1.1 204 No Content\r\n"));
    try testing.expect(std.mem.find(u8, opt_res, "Access-Control-Allow-Origin: http://localhost:5173\r\n") != null);
    try testing.expect(std.mem.find(u8, opt_res, "Content-Length:") == null);
    try expectFetch(h.port, .GET, "/nope", null, 404, "{\"error\":\"not_found\"}");

    // Multi-segment subtree route
    try expectFetch(h.port, .GET, "/ui/", null, 200, "/ui/");
    try expectFetch(h.port, .GET, "/ui/assets/app.js", null, 200, "/ui/assets/app.js");
    try expectFetch(h.port, .POST, "/ui/assets/app.js", "{}", 405, "{\"error\":\"method_not_allowed\"}");

    // SSE with extra CORS headers
    const sse_res = try rawRequest(h.port, "GET /sse-cors HTTP/1.1\r\nHost: x\r\n\r\n");
    defer gpa.free(sse_res);
    try testing.expect(std.mem.startsWith(u8, sse_res, "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nAccess-Control-Allow-Origin: http://localhost:5173\r\nVary: Origin\r\n\r\n"));
    try testing.expect(std.mem.find(u8, sse_res, "event: changed\ndata: {\"seq\":1}\n\n") != null);
}
