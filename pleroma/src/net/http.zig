//! A small HTTP/1.1 server bound to 127.0.0.1, with server-sent events.
//!
//! This is the local API that the CLI, hooks, the MCP bridge and the terminal
//! UI talk to. Each connection carries one request and runs in its own task
//! (a thread of the process's std.Io.Threaded), so a long-lived event stream
//! never blocks other requests. Ordinary responses close the connection; an
//! event stream stays open until the client goes away or the server stops.
//!
//! Request parsing is std.http.Server's: Content-Length and chunked bodies,
//! "Expect: 100-continue", headers up to recv_buffer_len bytes.
//!
//! A connection whose head hasn't arrived within Options.head_timeout_ms, or
//! whose body stalls for Options.body_timeout_ms, is closed without a response.
//! A handler error is logged to Options.log as "<METHOD> <path>: <error>".
//!
//! Fixed responses:
//!   unknown path                 404 {"error":"not_found"}
//!   known path, wrong method     405 {"error":"method_not_allowed"}
//!   body over max_body           413 {"error":"too_large"}
//!   malformed request            400 {"error":"bad_request"}
//!   headers over the buffer      431 {"error":"headers_too_large"}
//!   bad Expect header            417 {"error":"expectation_failed"}
//!   handler error, no response   500 {"error":"internal"}

const std = @import("std");
const platform = @import("../platform.zig");
const rt = @import("../rt.zig");
const log = @import("../log.zig");

const Allocator = std.mem.Allocator;
const net = std.Io.net;

pub const Method = enum { GET, POST, OPTIONS };

pub const Request = struct {
    method: Method,
    /// The request target up to '?', not percent-decoded.
    path: []const u8,
    /// The request target after '?', or "".
    query: []const u8,
    body: []const u8,
    /// The raw request head (request line and headers, CRLF-separated), read by header().
    head: []const u8 = "",

    /// The value of the first header called name, compared case-insensitively.
    pub fn header(self: *const Request, name: []const u8) ?[]const u8 {
        if (std.mem.find(u8, self.head, "\r\n") == null) return null;
        var it = std.http.HeaderIterator.init(self.head);
        while (it.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
        }
        return null;
    }
};

/// ctx is the pointer given to Server.route. arena lives until the connection closes.
pub const Handler = *const fn (ctx: ?*anyopaque, arena: Allocator, req: *const Request, res: *Response) anyerror!void;

/// A socket reader with a time limit, because net.Stream.Reader has none.
/// A read that runs out of time fails with error.Timeout, kept in err like
/// any other read failure.
///
/// io.operateTimeout(.net_read) would be the obvious tool, but std.Io.Threaded
/// on Windows answers error.ConcurrencyUnavailable for net_read in a batch
/// with a timeout. So a timed read races the plain read against a sleep in a
/// std.Io.Select; the loser is canceled (an AFD receive is cancelable).
const TimedReader = struct {
    io: std.Io,
    stream: net.Stream,
    interface: std.Io.Reader,
    err: ?Error = null,
    limit: Limit = .none,

    const Error = std.Io.Operation.NetRead.Error || std.Io.Cancelable || error{ Timeout, ConcurrencyUnavailable };
    const max_iovecs = 4;

    const Limit = union(enum) {
        none,
        /// Reads must finish by then in total.
        deadline: std.Io.Clock.Timestamp,
        /// Each read may wait this long for data.
        stall_ms: u32,
    };

    fn init(stream: net.Stream, io: std.Io, buffer: []u8) TimedReader {
        return .{
            .io = io,
            .stream = stream,
            .interface = .{
                .vtable = &.{ .stream = streamImpl, .readVec = readVec },
                .buffer = buffer,
                .seek = 0,
                .end = 0,
            },
        };
    }

    fn deadlineIn(io: std.Io, ms: u32) Limit {
        return .{ .deadline = .fromNow(io, .{ .raw = .fromMilliseconds(ms), .clock = .awake }) };
    }

    fn streamImpl(io_r: *std.Io.Reader, io_w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const dest = limit.slice(try io_w.writableSliceGreedy(1));
        var data: [1][]u8 = .{dest};
        const n = try readVec(io_r, &data);
        io_w.advance(n);
        return n;
    }

    fn readVec(io_r: *std.Io.Reader, data: [][]u8) std.Io.Reader.Error!usize {
        const r: *TimedReader = @alignCast(@fieldParentPtr("interface", io_r));
        var iovecs: [max_iovecs][]u8 = undefined;
        const dest_n, const data_size = try io_r.writableVector(&iovecs, data);
        const got = r.readTimed(iovecs[0..dest_n]) catch |err| {
            r.err = err;
            return error.ReadFailed;
        };
        if (got == 0) return error.EndOfStream;
        if (got > data_size) {
            r.interface.end += got - data_size;
            return data_size;
        }
        return got;
    }

    fn readTimed(r: *TimedReader, dest: [][]u8) Error!usize {
        const io = r.io;
        const wait: std.Io.Duration = switch (r.limit) {
            .none => return readOnce(io, r.stream, dest),
            .deadline => |d| d.durationFromNow(io).raw,
            .stall_ms => |ms| .fromMilliseconds(ms),
        };
        if (wait.nanoseconds <= 0) return error.Timeout;
        const Race = union(enum) { read: Error!usize, timer: std.Io.Cancelable!void };
        var buf: [2]Race = undefined;
        var race: std.Io.Select(Race) = .init(io, &buf);
        defer race.cancelDiscard();
        race.concurrent(.read, readOnce, .{ io, r.stream, dest }) catch return error.ConcurrencyUnavailable;
        race.concurrent(.timer, sleepFor, .{ io, wait }) catch return error.ConcurrencyUnavailable;
        switch (try race.await()) {
            .read => |n| return n,
            .timer => |slept| {
                try slept;
                return error.Timeout;
            },
        }
    }

    fn readOnce(io: std.Io, stream: net.Stream, dest: [][]u8) Error!usize {
        const result = try io.operate(.{ .net_read = .{ .socket_handle = stream.socket.handle, .data = dest } });
        return (try result.net_read).data_len;
    }

    fn sleepFor(io: std.Io, wait: std.Io.Duration) std.Io.Cancelable!void {
        return io.sleep(wait, .awake);
    }
};

/// The connection's socket I/O. Write and read failures are reported as
/// error.Canceled when the task was canceled and error.Closed otherwise.
const Conn = struct {
    reader: TimedReader,
    writer: net.Stream.Writer,

    fn out(c: *Conn) *std.Io.Writer {
        return &c.writer.interface;
    }

    fn writeError(c: *Conn) error{ Canceled, Closed } {
        if (c.writer.err) |err| if (err == error.Canceled) return error.Canceled;
        return error.Closed;
    }

    fn readError(c: *Conn) error{ Canceled, Closed } {
        if (c.reader.err) |err| if (err == error.Canceled) return error.Canceled;
        return error.Closed;
    }
};

pub const Response = struct {
    conn: *Conn,
    state: enum { pending, sent, streaming } = .pending,
    sse: SseStream = undefined,

    /// Sends the whole response: status, Content-Type: application/json, the
    /// body, then closes the connection. One response per request.
    pub fn json(self: *Response, status: u16, body: []const u8) !void {
        return self.raw(status, "application/json", "", body);
    }

    /// Sends a JSON response with extra CRLF-terminated header lines.
    pub fn jsonWithHeaders(self: *Response, status: u16, extra_headers: []const u8, body: []const u8) !void {
        return self.raw(status, "application/json", extra_headers, body);
    }

    /// Sends a response with explicit content_type, optional extra CRLF-terminated
    /// header lines, and body, then closes the connection.
    pub fn raw(self: *Response, status: u16, content_type: []const u8, extra_headers: []const u8, body: []const u8) !void {
        if (self.state != .pending) return error.AlreadyResponded;
        if (status < 200 or status > 999) return error.InvalidStatus;
        self.state = .sent;
        const w = self.conn.out();
        w.print("HTTP/1.1 {d} {s}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\n{s}Connection: close\r\n\r\n", .{
            status, reasonPhrase(status), content_type, body.len, extra_headers,
        }) catch return self.conn.writeError();
        w.writeAll(body) catch return self.conn.writeError();
        w.flush() catch return self.conn.writeError();
    }

    /// Sends a bodyless response (e.g. 204 No Content or 302 Found) with optional
    /// extra CRLF-terminated header lines, then closes the connection.
    pub fn empty(self: *Response, status: u16, extra_headers: []const u8) !void {
        if (self.state != .pending) return error.AlreadyResponded;
        if (status < 200 or status > 999) return error.InvalidStatus;
        self.state = .sent;
        const w = self.conn.out();
        if (status == 204) {
            w.print("HTTP/1.1 {d} {s}\r\n{s}Connection: close\r\n\r\n", .{
                status, reasonPhrase(status), extra_headers,
            }) catch return self.conn.writeError();
        } else {
            w.print("HTTP/1.1 {d} {s}\r\nContent-Length: 0\r\n{s}Connection: close\r\n\r\n", .{
                status, reasonPhrase(status), extra_headers,
            }) catch return self.conn.writeError();
        }
        w.flush() catch return self.conn.writeError();
    }

    /// Sends a 200 event-stream head (Content-Type: text/event-stream,
    /// Cache-Control: no-cache). The body has no length and no chunking: it
    /// runs until the connection closes. The stream lives as long as res.
    pub fn startSse(self: *Response) !*SseStream {
        return self.startSseWithHeaders("");
    }

    /// Like startSse, appending optional extra CRLF-terminated header lines before the blank line.
    pub fn startSseWithHeaders(self: *Response, extra_headers: []const u8) !*SseStream {
        if (self.state != .pending) return error.AlreadyResponded;
        self.state = .streaming;
        self.sse = .{ .conn = self.conn };
        const w = self.conn.out();
        w.print("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\n{s}\r\n", .{extra_headers}) catch
            return self.conn.writeError();
        w.flush() catch return self.conn.writeError();
        return &self.sse;
    }
};

pub const SseStream = struct {
    conn: *Conn,
    closed: bool = false,

    /// Sends one frame and flushes it. Returns error.Closed once the client is
    /// gone (the first write after a disconnect may still succeed), and
    /// error.Canceled when the server is stopping; a handler should return on either.
    pub fn send(self: *SseStream, event: []const u8, data: []const u8) !void {
        try checkEventName(event);
        if (self.closed) return error.Closed;
        errdefer self.closed = true;
        const w = self.conn.out();
        writeSseFrame(w, event, data) catch return self.conn.writeError();
        w.flush() catch return self.conn.writeError();
    }

    /// Sends ": <text>" (one comment line per line of text) and a blank line.
    pub fn comment(self: *SseStream, text: []const u8) !void {
        if (self.closed) return error.Closed;
        errdefer self.closed = true;
        const w = self.conn.out();
        writeSseLines(w, ": ", text) catch return self.conn.writeError();
        w.writeByte('\n') catch return self.conn.writeError();
        w.flush() catch return self.conn.writeError();
    }
};

/// One SSE frame: "event: <event>\n", a "data: <line>\n" per line of data
/// (split at LF, CRLF or CR), then a blank line. An empty event name omits
/// the event line. An event name containing CR or LF is error.InvalidEventName.
pub fn formatSseFrame(arena: Allocator, event: []const u8, data: []const u8) ![]const u8 {
    try checkEventName(event);
    var out: std.Io.Writer.Allocating = .init(arena);
    writeSseFrame(&out.writer, event, data) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn checkEventName(event: []const u8) error{InvalidEventName}!void {
    if (std.mem.findAny(u8, event, "\r\n") != null) return error.InvalidEventName;
}

fn writeSseFrame(w: *std.Io.Writer, event: []const u8, data: []const u8) std.Io.Writer.Error!void {
    if (event.len != 0) {
        try w.writeAll("event: ");
        try w.writeAll(event);
        try w.writeByte('\n');
    }
    try writeSseLines(w, "data: ", data);
    try w.writeByte('\n');
}

/// Writes prefix ++ line ++ "\n" for each line of text, split at LF, CRLF or CR.
fn writeSseLines(w: *std.Io.Writer, prefix: []const u8, text: []const u8) std.Io.Writer.Error!void {
    var rest = text;
    while (true) {
        const end = std.mem.findAny(u8, rest, "\r\n") orelse rest.len;
        try w.writeAll(prefix);
        try w.writeAll(rest[0..end]);
        try w.writeByte('\n');
        if (end == rest.len) return;
        const crlf = rest[end] == '\r' and end + 1 < rest.len and rest[end + 1] == '\n';
        rest = rest[end + @as(usize, if (crlf) 2 else 1) ..];
    }
}

fn reasonPhrase(status: u16) []const u8 {
    const s: std.http.Status = @fromBackingInt(@as(u10, @intCast(status)));
    return s.phrase() orelse "";
}

pub const Options = struct {
    /// 0 picks a free port; listen() returns the one bound.
    port: u16 = 0,
    max_body: usize = 1 << 20,
    log: log.Log = .{},
    /// A connection whose request head hasn't fully arrived by then is closed.
    head_timeout_ms: u32 = 10_000,
    /// A request body that stalls for this long between reads is cut off.
    body_timeout_ms: u32 = 30_000,
};

pub const AcceptVerdict = enum { retry, stop };

/// What the accept loop does with a failed accept: stop for cancellation and
/// for a listener that is gone, retry for everything else.
pub fn acceptVerdict(err: anyerror) AcceptVerdict {
    return switch (err) {
        error.Canceled, error.SocketNotListening => .stop,
        else => .retry,
    };
}

/// The pause before retrying after the nth consecutive accept failure (1 for the
/// first): 50 ms, doubling, capped at 1 s.
pub fn retryDelayMs(failures: u32) u32 {
    if (failures <= 1) return 50;
    if (failures > 6) return 1000;
    return @min(1000, @as(u32, 50) << @intCast(failures - 1));
}

/// Whether the nth consecutive accept failure is logged: the first, then every 100th.
pub fn shouldLogRetry(failures: u32) bool {
    return failures == 1 or failures % 100 == 0;
}

/// Largest request head; a longer one gets 431.
pub const recv_buffer_len = 16 * 1024;
const send_buffer_len = 4 * 1024;
/// A request body the server will not use (404, 405, 413) is read and thrown
/// away first, up to this size, so closing the socket sends FIN rather than a
/// reset that could destroy the response before the client reads it.
const drain_limit = 256 * 1024;

const RouteKind = enum { exact, prefix, subtree };

const Route = struct {
    method: Method,
    path: []const u8,
    handler: Handler,
    ctx: ?*anyopaque,
    kind: RouteKind = .exact,
};

pub const Server = struct {
    gpa: Allocator,
    options: Options,
    routes: std.ArrayList(Route) = .empty,
    listener: ?net.Server = null,
    bound_port: u16 = 0,
    stopping: std.atomic.Value(bool) = .init(false),
    connections: std.Io.Group = .init,

    /// The server binds 127.0.0.1 only. gpa must be thread-safe: every
    /// connection's arena allocates from it.
    pub fn init(gpa: Allocator, opts: Options) Server {
        return .{ .gpa = gpa, .options = opts };
    }

    /// Call after serve has returned (or when it was never called).
    pub fn deinit(self: *Server) void {
        if (self.listener) |*l| l.deinit(rt.io());
        self.listener = null;
        for (self.routes.items) |r| self.gpa.free(r.path);
        self.routes.deinit(self.gpa);
    }

    /// Adds a route; path is copied. Add every route before serve.
    pub fn route(self: *Server, method: Method, path: []const u8, handler: Handler, ctx: ?*anyopaque) !void {
        for (self.routes.items) |r| {
            if (r.kind == .exact and r.method == method and std.mem.eql(u8, r.path, path)) return error.DuplicateRoute;
        }
        const owned = try self.gpa.dupe(u8, path);
        errdefer self.gpa.free(owned);
        try self.routes.append(self.gpa, .{ .method = method, .path = owned, .handler = handler, .ctx = ctx, .kind = .exact });
    }

    /// Adds a route for every path of one segment under prefix, which must end
    /// in '/': "/v1/kamea/" matches "/v1/kamea/sabaoth" but not "/v1/kamea/" or
    /// "/v1/kamea/a/b". The handler reads the segment from Request.path, still
    /// percent-encoded. An exact route wins over a prefix route.
    pub fn routePrefix(self: *Server, method: Method, prefix: []const u8, handler: Handler, ctx: ?*anyopaque) !void {
        std.debug.assert(prefix.len > 0 and prefix[prefix.len - 1] == '/');
        for (self.routes.items) |r| {
            if (r.kind == .prefix and r.method == method and std.mem.eql(u8, r.path, prefix)) return error.DuplicateRoute;
        }
        const owned = try self.gpa.dupe(u8, prefix);
        errdefer self.gpa.free(owned);
        try self.routes.append(self.gpa, .{ .method = method, .path = owned, .handler = handler, .ctx = ctx, .kind = .prefix });
    }

    /// Adds a route for every path starting with prefix (which must end in '/'),
    /// including prefix itself and multi-segment subpaths (e.g. "/ui/" matches
    /// "/ui/", "/ui/index.html", "/ui/assets/app.js"; "/" with .OPTIONS acts as
    /// a CORS preflight catch-all). Exact and single-segment prefix routes win;
    /// longest subtree prefix wins among subtree routes.
    pub fn routeSubtree(self: *Server, method: Method, prefix: []const u8, handler: Handler, ctx: ?*anyopaque) !void {
        std.debug.assert(prefix.len > 0 and prefix[prefix.len - 1] == '/');
        for (self.routes.items) |r| {
            if (r.kind == .subtree and r.method == method and std.mem.eql(u8, r.path, prefix)) return error.DuplicateRoute;
        }
        const owned = try self.gpa.dupe(u8, prefix);
        errdefer self.gpa.free(owned);
        try self.routes.append(self.gpa, .{ .method = method, .path = owned, .handler = handler, .ctx = ctx, .kind = .subtree });
    }

    /// Binds 127.0.0.1:options.port and returns the bound port.
    pub fn listen(self: *Server) !u16 {
        if (self.listener != null) return error.AlreadyListening;
        const addr: net.IpAddress = .{ .ip4 = .loopback(self.options.port) };
        // No reuse_address on Windows (would allow dual bind); on POSIX it allows rebinding TIME_WAIT.
        self.listener = try addr.listen(rt.io(), .{ .reuse_address = !platform.is_windows });
        self.bound_port = self.listener.?.socket.address.getPort();
        return self.bound_port;
    }

    /// Accepts connections until stop(), running each in its own task.
    /// Before returning it cancels the connections still open (an event
    /// stream's sleep or write returns error.Canceled), waits for them, and
    /// closes the listening socket.
    pub fn serve(self: *Server) !void {
        const io = rt.io();
        const listener = if (self.listener) |*l| l else return error.NotListening;
        defer {
            self.connections.cancel(io);
            listener.deinit(io);
            self.listener = null;
        }
        var failures: u32 = 0;
        while (!self.stopping.load(.acquire)) {
            const stream = listener.accept(io) catch |err| {
                if (self.stopping.load(.acquire)) break;
                switch (acceptVerdict(err)) {
                    .stop => {
                        if (err != error.Canceled) self.options.log.write(.err, "accept failed, server stopping: {t}", .{err});
                        return err;
                    },
                    .retry => {
                        failures +|= 1;
                        if (shouldLogRetry(failures)) {
                            self.options.log.write(.warn, "accept failed, retrying ({d} in a row): {t}", .{ failures, err });
                        }
                        try io.sleep(.fromMilliseconds(retryDelayMs(failures)), .awake);
                        continue;
                    },
                }
            };
            failures = 0;
            if (self.stopping.load(.acquire)) {
                stream.close(io);
                break;
            }
            self.connections.concurrent(io, handleConnection, .{ self, stream }) catch {
                stream.close(io);
            };
        }
    }

    /// Makes serve return. Safe from any thread, including a handler; returns at once.
    pub fn stop(self: *Server) void {
        if (self.stopping.swap(true, .acq_rel)) return;
        if (self.bound_port == 0) return;
        // Wake the blocked accept with a connection of our own; serve sees
        // the flag and drops it. (Closing the listener from another thread
        // would complete the pending accept as CANCELLED, which std.Io.Threaded
        // treats as unreachable.)
        const io = rt.io();
        const old = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(old);
        const addr: net.IpAddress = .{ .ip4 = .loopback(self.bound_port) };
        const wake = addr.connect(io, .{ .mode = .stream }) catch return;
        wake.close(io);
    }

    const Match = union(enum) { found: Route, method_not_allowed, not_found };

    fn match(self: *const Server, method: ?Method, path: []const u8) Match {
        var exact_known = false;
        for (self.routes.items) |r| {
            if (r.kind != .exact or !std.mem.eql(u8, r.path, path)) continue;
            exact_known = true;
            if (method != null and r.method == method.?) return .{ .found = r };
        }
        var prefix_known = false;
        if (!exact_known) {
            for (self.routes.items) |r| {
                if (r.kind != .prefix or !std.mem.startsWith(u8, path, r.path)) continue;
                const rest = path[r.path.len..];
                if (rest.len == 0 or std.mem.findScalar(u8, rest, '/') != null) continue;
                prefix_known = true;
                if (method != null and r.method == method.?) return .{ .found = r };
            }
        }
        var subtree_known = false;
        var best_subtree: ?Route = null;
        for (self.routes.items) |r| {
            if (r.kind != .subtree or !std.mem.startsWith(u8, path, r.path)) continue;
            if (r.method != .OPTIONS) subtree_known = true;
            if (method != null and r.method == method.?) {
                if (best_subtree == null or r.path.len > best_subtree.?.path.len) {
                    best_subtree = r;
                }
            }
        }
        if (best_subtree) |best| {
            if (best.method == .OPTIONS or (!exact_known and !prefix_known)) {
                return .{ .found = best };
            }
        }
        return if (exact_known or prefix_known or subtree_known) .method_not_allowed else .not_found;
    }

    fn handleConnection(self: *Server, stream: net.Stream) void {
        const io = rt.io();
        defer stream.close(io);
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        var recv_buf: [recv_buffer_len]u8 = undefined;
        var send_buf: [send_buffer_len]u8 = undefined;
        var conn: Conn = .{
            .reader = .init(stream, io, &recv_buf),
            .writer = stream.writer(io, &send_buf),
        };
        conn.reader.limit = TimedReader.deadlineIn(io, self.options.head_timeout_ms);
        // Canceled, Closed and OutOfMemory all end the connection the same way.
        self.handleRequest(arena_state.allocator(), &conn) catch {};
    }

    fn handleRequest(self: *Server, arena: Allocator, conn: *Conn) !void {
        var res: Response = .{ .conn = conn };
        var http_server = std.http.Server.init(&conn.reader.interface, &conn.writer.interface);
        var hreq = http_server.receiveHead() catch |err| switch (err) {
            error.HttpHeadersOversize => return res.json(431, "{\"error\":\"headers_too_large\"}"),
            error.HttpHeadersInvalid => return res.json(400, "{\"error\":\"bad_request\"}"),
            error.ReadFailed => return conn.readError(),
            error.HttpConnectionClosing, error.HttpRequestTruncated => return,
        };

        conn.reader.limit = .{ .stall_ms = self.options.body_timeout_ms };

        // The head's strings point into the receive buffer, which reading the body reuses.
        const head = try arena.dupe(u8, hreq.head_buffer);
        const target = try arena.dupe(u8, hreq.head.target);
        const query_start = std.mem.findScalar(u8, target, '?');
        const path = target[0 .. query_start orelse target.len];
        const query = if (query_start) |q| target[q + 1 ..] else "";
        const method: ?Method = switch (hreq.head.method) {
            .GET => .GET,
            .POST => .POST,
            .OPTIONS => .OPTIONS,
            else => null,
        };

        const r = switch (self.match(method, path)) {
            .found => |r| r,
            .not_found => {
                try drainBody(&hreq, conn);
                return res.json(404, "{\"error\":\"not_found\"}");
            },
            .method_not_allowed => {
                try drainBody(&hreq, conn);
                return res.json(405, "{\"error\":\"method_not_allowed\"}");
            },
        };

        if (hreq.head.content_length) |len| if (len > self.options.max_body) {
            try drainBody(&hreq, conn);
            return res.json(413, "{\"error\":\"too_large\"}");
        };
        var transfer_buf: [1024]u8 = undefined;
        const body_reader = hreq.readerExpectContinue(&transfer_buf) catch |err| switch (err) {
            error.HttpExpectationFailed => return res.json(417, "{\"error\":\"expectation_failed\"}"),
            error.WriteFailed => return conn.writeError(),
        };
        const body = body_reader.allocRemaining(arena, .limited(self.options.max_body)) catch |err| switch (err) {
            error.StreamTooLong => return res.json(413, "{\"error\":\"too_large\"}"),
            error.ReadFailed => {
                if (http_server.reader.body_err != null) return res.json(400, "{\"error\":\"bad_request\"}");
                return conn.readError();
            },
            error.OutOfMemory => |e| return e,
        };

        const req: Request = .{ .method = r.method, .path = path, .query = query, .body = body, .head = head };
        r.handler(r.ctx, arena, &req, &res) catch |err| switch (err) {
            error.Closed => return,
            error.Canceled => return error.Canceled,
            else => self.options.log.write(.err, "{t} {s}: {t}", .{ r.method, path, err }),
        };
        if (res.state == .pending) try res.json(500, "{\"error\":\"internal\"}");
    }

    /// Reads and discards the request body, up to drain_limit, unless the
    /// client is waiting for "100 Continue" (then it has sent no body yet).
    fn drainBody(hreq: *std.http.Server.Request, conn: *Conn) error{Canceled}!void {
        if (hreq.head.expect != null) return;
        const len = hreq.head.content_length;
        if (hreq.head.transfer_encoding == .none and (len orelse 0) == 0) return;
        if ((len orelse 0) > drain_limit) return;
        const body = hreq.readerExpectNone(&.{});
        // Each discard call consumes at most what one socket read returns.
        var drained: usize = 0;
        while (drained < drain_limit) {
            const n = body.discard(.limited(drain_limit - drained)) catch |err| switch (err) {
                error.EndOfStream => return,
                error.ReadFailed => {
                    if (conn.readError() == error.Canceled) return error.Canceled;
                    return;
                },
            };
            if (n == 0) return;
            drained += n;
        }
    }
};
