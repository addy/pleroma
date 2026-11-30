//! Pleroma's quantum entropy: the ANU QRNG key, the ANU client and the
//! persisted, refilling pool that implements types.Entropy.
//!
//! Key: PLEROMA_ANU_QRNG_KEY when non-empty, else <data dir>\anu-qrng.key
//! trimmed, else none (every draw is os_fallback). The key lives in memory
//! only: it is sent as the x-api-key header and appears in no log line,
//! status, error or file this module writes.
//!
//! Pool: <data dir>\qrng-pool.bin, a 40-byte versioned header and the bytes.
//! A draw takes its bytes off the end and rewrites the file atomically (a .tmp
//! file renamed over it) before it hands them out, so a quantum byte is never
//! given twice, even across restarts. A draw larger than the pool, or one whose
//! rewrite fails, comes wholly from the OS CSPRNG. A background task refills
//! the pool below low water, within a daily and a monthly request budget kept
//! in the header, backing off after failures. Draws never wait on the network.
//!
//! See docs/superpowers/specs/2026-11-27-quantum-kamea-design.md.

const std = @import("std");
const types = @import("types.zig");
const rt = @import("../rt.zig");
const log = @import("../log.zig");

const Allocator = std.mem.Allocator;
const Map = std.process.Environ.Map;

pub const key_env = "PLEROMA_ANU_QRNG_KEY";
pub const no_qrng_env = "PLEROMA_NO_QRNG";
pub const key_file_name = "anu-qrng.key";
pub const pool_file_name = "qrng-pool.bin";

// --- the key ---

pub const KeySource = enum { env, file, none };

pub const Key = struct { value: ?[]const u8, source: KeySource };

/// The largest key file read; ANU keys are about 40 characters.
const max_key_file = 4096;

/// PLEROMA_ANU_QRNG_KEY when non-empty, else <data_dir>\anu-qrng.key with
/// surrounding whitespace trimmed (an empty or missing file is none), else none.
pub fn resolveKey(arena: Allocator, env: *const Map, data_dir: []const u8) !Key {
    if (env.get(key_env)) |v| if (v.len > 0) return .{ .value = try arena.dupe(u8, v), .source = .env };
    const path = try std.fs.path.join(arena, &.{ data_dir, key_file_name });
    const bytes = std.Io.Dir.cwd().readFileAlloc(rt.io(), path, arena, .limited(max_key_file)) catch |err| switch (err) {
        error.FileNotFound => return .{ .value = null, .source = .none },
        else => |e| return e,
    };
    const key = std.mem.trim(u8, bytes, " \t\r\n\xef\xbb\xbf");
    if (key.len == 0) return .{ .value = null, .source = .none };
    return .{ .value = key, .source = .file };
}

/// An Entropy that draws only from the OS CSPRNG: every draw is os_fallback.
/// Serve uses it when the pool can't open.
pub fn osEntropy() types.Entropy {
    return .{ .ctx = null, .drawFn = osDraw };
}

fn osDraw(_: ?*anyopaque, buf: []u8) types.Provenance {
    const io = rt.io();
    io.randomSecure(buf) catch io.random(buf);
    return .os_fallback;
}

/// False when PLEROMA_NO_QRNG=1: then nothing is fetched and every draw is os_fallback.
pub fn networkEnabled(env: *const Map) bool {
    const v = env.get(no_qrng_env) orelse return true;
    return !std.mem.eql(u8, v, "1");
}

// --- sources ---

/// Why a fetch failed. RateLimited is HTTP 429; Forbidden is 401 or 403 (a
/// refused key or a used-up quota); HttpStatus is any other status but 200
/// (Diag.http_status has it); BadReply is a 200 that isn't a usable ANU reply.
pub const FetchError = error{ RateLimited, Forbidden, HttpStatus, Timeout, Network, BadReply, OutOfMemory, Canceled };

pub const Diag = struct {
    /// The reply's HTTP status, or 0 when none arrived.
    http_status: u16 = 0,
};

/// Where the pool's bytes come from: the ANU client, or a fake in tests.
pub const Source = struct {
    ctx: ?*anyopaque,
    /// Returns the decoded bytes, allocated in arena.
    fetchFn: *const fn (ctx: ?*anyopaque, arena: Allocator, diag: *Diag) FetchError![]u8,

    pub fn fetch(s: Source, arena: Allocator, diag: *Diag) FetchError![]u8 {
        return s.fetchFn(s.ctx, arena, diag);
    }
};

/// What the pool reports instead of error text: a code that can't hold the key.
pub const ErrorCode = enum { rate_limited, forbidden, http_status, timeout, network, bad_reply, out_of_memory, disk };

fn codeOf(err: FetchError) ErrorCode {
    return switch (err) {
        error.RateLimited => .rate_limited,
        error.Forbidden => .forbidden,
        error.HttpStatus => .http_status,
        error.Timeout => .timeout,
        error.Network, error.Canceled => .network,
        error.BadReply => .bad_reply,
        error.OutOfMemory => .out_of_memory,
    };
}

/// 1024 blocks of ten hex16 values. The byte count is taken from the reply.
pub const anu_url = "https://api.quantumnumbers.anu.edu.au?type=hex16&length=1024&size=10";

/// A reply longer than this is BadReply.
pub const max_reply_bytes = 256 * 1024;

/// Decodes an ANU reply, {"success": true, "data": ["<hex>", ...]}: every
/// element a non-empty, even-length hex string, of whatever width. Other
/// fields are ignored. Anything else, {"success": false, ...} included, is BadReply.
pub fn parseAnu(arena: Allocator, body: []const u8) error{ BadReply, OutOfMemory }![]u8 {
    const v = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.BadReply,
    };
    if (v != .object) return error.BadReply;
    const ok = v.object.get("success") orelse return error.BadReply;
    if (ok != .bool or !ok.bool) return error.BadReply;
    const data = v.object.get("data") orelse return error.BadReply;
    if (data != .array or data.array.items.len == 0) return error.BadReply;
    var total: usize = 0;
    for (data.array.items) |item| {
        if (item != .string or item.string.len == 0 or item.string.len % 2 != 0) return error.BadReply;
        total += item.string.len / 2;
    }
    const out = try arena.alloc(u8, total);
    var at: usize = 0;
    for (data.array.items) |item| {
        const got = std.fmt.hexToBytes(out[at..], item.string) catch return error.BadReply;
        at += got.len;
    }
    return out;
}

/// The real ANU client: one GET with the key as x-api-key, the whole exchange
/// (connect, TLS, reply) bounded by timeout_ms. Redirects are not followed.
pub const AnuSource = struct {
    key: []const u8,
    url: []const u8 = anu_url,
    timeout_ms: u32 = 10_000,

    pub fn source(self: *AnuSource) Source {
        return .{ .ctx = self, .fetchFn = fetchImpl };
    }

    const Exchange = struct { status: u16, body: []const u8 };

    fn fetchImpl(ctx: ?*anyopaque, arena: Allocator, diag: *Diag) FetchError![]u8 {
        const self: *AnuSource = @ptrCast(@alignCast(ctx.?));
        const io = rt.io();
        // io.operateTimeout is unavailable for net reads on Windows, so the
        // exchange races a sleep, as client/client.zig does.
        const Race = union(enum) { exchange: anyerror!Exchange, timer: std.Io.Cancelable!void };
        var buf: [2]Race = undefined;
        var race: std.Io.Select(Race) = .init(io, &buf);
        defer race.cancelDiscard();
        race.concurrent(.exchange, exchange, .{ arena, io, self.url, self.key }) catch return error.Network;
        race.concurrent(.timer, sleepMs, .{ io, self.timeout_ms }) catch return error.Network;
        const ex = switch (try race.await()) {
            .exchange => |r| r catch |err| return exchangeError(err),
            .timer => |slept| {
                try slept;
                return error.Timeout;
            },
        };
        diag.http_status = ex.status;
        return switch (ex.status) {
            200 => try parseAnu(arena, ex.body),
            401, 403 => error.Forbidden,
            429 => error.RateLimited,
            else => error.HttpStatus,
        };
    }

    fn exchange(arena: Allocator, io: std.Io, url: []const u8, key: []const u8) anyerror!Exchange {
        var client: std.http.Client = .{ .allocator = arena, .io = io };
        defer client.deinit();
        var w: std.Io.Writer = .fixed(try arena.alloc(u8, max_reply_bytes));
        // extra_headers would survive a redirect to another host, but no redirect
        // is followed. (std 0.17.1's privileged_headers are never sent at all.)
        const headers = [_]std.http.Header{.{ .name = "x-api-key", .value = key }};
        const res = try client.fetch(.{
            .location = .{ .url = url },
            .method = .GET,
            .extra_headers = &headers,
            .response_writer = &w,
            .redirect_behavior = .unhandled,
            .keep_alive = false,
        });
        return .{ .status = @backingInt(res.status), .body = w.buffered() };
    }

    fn exchangeError(err: anyerror) FetchError {
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Canceled => error.Canceled,
            error.WriteFailed,
            error.StreamTooLong,
            error.HttpHeadersInvalid,
            error.HttpHeadersOversize,
            error.HttpChunkInvalid,
            error.HttpChunkTruncated,
            error.UnsupportedCompressionMethod,
            => error.BadReply,
            else => error.Network,
        };
    }

    fn sleepMs(io: std.Io, ms: u32) std.Io.Cancelable!void {
        try io.sleep(.fromMilliseconds(ms), .awake);
    }
};

// --- the pool ---

pub const Options = struct {
    capacity: u32 = 32768,
    /// A refill is wanted below this many bytes.
    low_water: u32 = 8192,
    /// Requests answered with a 200 per UTC day (a 200 with an unusable body counts too).
    max_requests_per_day: u32 = 8,
    /// Requests answered with a 200 per UTC month (ANU's free tier allows 100).
    max_requests_per_month: u32 = 90,
    /// False (PLEROMA_NO_QRNG=1): no refill task, every draw os_fallback.
    network: bool = true,
    /// For status() only: the pool never sees the key.
    key_source: KeySource = .none,
    log: log.Log = .{},
};

pub const Status = struct {
    bytes: u32,
    capacity: u32,
    /// Unix ms of the last successful refill, or null.
    last_refill_ms: ?i64,
    /// Since the last successful refill; null when it succeeded.
    last_error: ?ErrorCode,
    /// The status of the last reply, or 0.
    last_http_status: u16,
    key_source: KeySource,
    network: bool,
    requests_today: u32,
    requests_this_month: u32,
    /// No request before this (unix ms); 0 when not backing off.
    next_attempt_ms: i64,
};

pub const Outcome = enum {
    refilled,
    /// At or above low water: nothing to do.
    full,
    /// The network is off.
    disabled,
    /// Another refill is in flight.
    busy,
    backing_off,
    day_cap,
    month_cap,
    failed,
    /// The fetch was canceled by stop().
    stopped,
};

/// File layout, little-endian: "PQRN", version u16, header length u16, UTC
/// day u32, requests that day u32, UTC month (year * 12 + month - 1) u32,
/// requests that month u32, last refill unix ms i64 (0: never), byte count
/// u32, reserved u32; then the bytes.
pub const header_len = 40;
const magic = "PQRN";
const version: u16 = 1;
/// A larger pool file is corrupt.
const max_file = 16 << 20;

const minute_ms: i64 = 60_000;
const day_ms: i64 = 24 * 60 * minute_ms;

/// What qrng-pool.bin's header says, for doctor. The header keeps no capacity
/// (that is Options.capacity) and no last error (only a running pool has one).
pub const FileStatus = struct {
    bytes: u32,
    /// Unix ms of the last successful refill, or null.
    last_refill_ms: ?i64,
    requests_today: u32,
    requests_this_month: u32,
};

/// Reads <data_dir>\qrng-pool.bin's header and length, read-only: it opens no
/// second writer and reads none of the pool's bytes. null when there is no pool
/// file yet; error.CorruptPool for a file a pool would reset.
pub fn readFileStatus(io: std.Io, data_dir: []const u8) !?FileStatus {
    var dir = std.Io.Dir.cwd().openDir(io, data_dir, .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => |e| return e,
    };
    defer dir.close(io);
    const file = dir.openFile(io, pool_file_name, .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => |e| return e,
    };
    defer file.close(io);
    var head: [header_len]u8 = undefined;
    if (try file.readPositionalAll(io, &head, 0) != header_len) return error.CorruptPool;
    if (!std.mem.eql(u8, head[0..4], magic)) return error.CorruptPool;
    if (std.mem.readInt(u16, head[4..6], .little) != version or std.mem.readInt(u16, head[6..8], .little) != header_len) return error.CorruptPool;
    const count = std.mem.readInt(u32, head[32..36], .little);
    if (try file.length(io) != header_len + @as(u64, count)) return error.CorruptPool;
    const last = std.mem.readInt(i64, head[24..32], .little);
    return .{
        .bytes = count,
        .last_refill_ms = if (last == 0) null else last,
        .requests_today = std.mem.readInt(u32, head[12..16], .little),
        .requests_this_month = std.mem.readInt(u32, head[20..24], .little),
    };
}

/// The pool. It must not move once entropy() or startRefill() has been called.
pub const Pool = struct {
    gpa: Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    opts: Options,
    mutex: std.Io.Mutex = .init,
    buf: []u8,
    len: u32 = 0,
    day: u32 = 0,
    day_count: u32 = 0,
    month: u32 = 0,
    month_count: u32 = 0,
    last_refill_ms: i64 = 0,
    last_error: ?ErrorCode = null,
    last_http_status: u16 = 0,
    failures: u32 = 0,
    next_attempt_ms: i64 = 0,
    fetching: bool = false,
    stopping: std.atomic.Value(bool) = .init(false),
    task: ?std.Io.Future(void) = null,

    /// Opens (creating) data_dir and loads qrng-pool.bin from it. A missing
    /// file is an empty pool; a corrupt or short one is reset, with a log line.
    pub fn init(gpa: Allocator, data_dir: []const u8, opts: Options) !Pool {
        std.debug.assert(opts.low_water <= opts.capacity);
        const io = rt.io();
        var dir = try std.Io.Dir.cwd().createDirPathOpen(io, data_dir, .{});
        errdefer dir.close(io);
        const buf = try gpa.alloc(u8, opts.capacity);
        var self: Pool = .{ .gpa = gpa, .io = io, .dir = dir, .opts = opts, .buf = buf };
        self.load();
        return self;
    }

    /// Stops the refill task and wipes the bytes from memory.
    pub fn deinit(self: *Pool) void {
        self.stop();
        std.crypto.secureZero(u8, self.buf);
        self.gpa.free(self.buf);
        self.dir.close(self.io);
    }

    pub fn entropy(self: *Pool) types.Entropy {
        return .{ .ctx = self, .drawFn = drawImpl };
    }

    pub fn status(self: *Pool) Status {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return .{
            .bytes = self.len,
            .capacity = self.opts.capacity,
            .last_refill_ms = if (self.last_refill_ms == 0) null else self.last_refill_ms,
            .last_error = self.last_error,
            .last_http_status = self.last_http_status,
            .key_source = self.opts.key_source,
            .network = self.opts.network,
            .requests_today = self.day_count,
            .requests_this_month = self.month_count,
            .next_attempt_ms = self.next_attempt_ms,
        };
    }

    /// Starts the background refill task; returns at once. Does nothing when
    /// the network is off or the task already runs.
    pub fn startRefill(self: *Pool, source: Source) !void {
        if (!self.opts.network or self.task != null) return;
        self.stopping.store(false, .release);
        self.task = try self.io.concurrent(refillLoop, .{ self, source });
    }

    /// Stops the refill task, canceling a fetch in flight. Idempotent.
    pub fn stop(self: *Pool) void {
        self.stopping.store(true, .release);
        if (self.task) |*t| {
            t.cancel(self.io);
            self.task = null;
        }
    }

    fn refillLoop(self: *Pool, source: Source) void {
        while (!self.stopping.load(.acquire)) {
            const now = std.Io.Clock.real.now(self.io).toMilliseconds();
            const wait_ms: i64 = switch (self.refillOnce(source, now)) {
                .stopped => return,
                // ANU allows one request a second.
                .refilled => 1_100,
                else => 5_000,
            };
            self.io.sleep(.fromMilliseconds(wait_ms), .awake) catch return;
        }
    }

    /// One refill step at now_ms (unix ms, injected so tests control the
    /// clock): fetches once when the pool is below low water, not backing off,
    /// and within the day's and month's budget. The fetch runs without the lock.
    pub fn refillOnce(self: *Pool, source: Source, now_ms: i64) Outcome {
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (!self.opts.network) return .disabled;
            if (self.len >= self.opts.low_water) return .full;
            if (self.fetching) return .busy;
            if (now_ms < self.next_attempt_ms) return .backing_off;
            self.rollCalendar(now_ms);
            if (self.day_count >= self.opts.max_requests_per_day) return .day_cap;
            if (self.month_count >= self.opts.max_requests_per_month) return .month_cap;
            self.fetching = true;
        }

        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        var diag: Diag = .{};
        const got = source.fetch(arena_state.allocator(), &diag);

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.fetching = false;
        self.last_http_status = diag.http_status;
        const bytes = got catch |err| {
            if (err == error.Canceled) return .stopped;
            const code = codeOf(err);
            self.failures +|= 1;
            const delay = backoffMs(code, self.failures);
            self.next_attempt_ms = now_ms + delay;
            self.last_error = code;
            // A 200 was answered, and ANU counts it against the quota, even
            // when its body was no use: it spends the budget too.
            if (diag.http_status == 200) {
                self.day_count += 1;
                self.month_count += 1;
                self.persistLocked(self.len) catch |perr| {
                    self.opts.log.write(.warn, "qrng pool: can't write {s}: {t}", .{ pool_file_name, perr });
                };
            }
            self.opts.log.write(.warn, "qrng refill failed: {t} (http {d}); next try in {d} s", .{ code, diag.http_status, @divTrunc(delay, 1000) });
            return .failed;
        };
        defer std.crypto.secureZero(u8, bytes);
        const n: u32 = @intCast(@min(bytes.len, self.opts.capacity - self.len));
        @memcpy(self.buf[self.len..][0..n], bytes[0..n]);
        self.len += n;
        self.day_count += 1;
        self.month_count += 1;
        self.last_refill_ms = now_ms;
        self.failures = 0;
        self.next_attempt_ms = 0;
        self.last_error = null;
        self.persistLocked(self.len) catch |err| {
            self.last_error = .disk;
            self.opts.log.write(.warn, "qrng pool: can't write {s}: {t}", .{ pool_file_name, err });
        };
        self.opts.log.write(.info, "qrng refill: {d} bytes, pool {d}/{d}", .{ bytes.len, self.len, self.opts.capacity });
        return .refilled;
    }

    /// 429 and 403: 5 min doubling to 6 h. Others: 1 min doubling to 1 h.
    fn backoffMs(code: ErrorCode, failures: u32) i64 {
        const slow = code == .rate_limited or code == .forbidden;
        const base: i64 = if (slow) 5 * minute_ms else minute_ms;
        const cap: i64 = if (slow) 6 * 60 * minute_ms else 60 * minute_ms;
        const shift: u6 = @intCast(@min(failures -| 1, 20));
        return @min(cap, base << shift);
    }

    fn rollCalendar(self: *Pool, now_ms: i64) void {
        const d = utcDay(now_ms);
        if (d != self.day) {
            self.day = d;
            self.day_count = 0;
        }
        const m = utcMonth(d);
        if (m != self.month) {
            self.month = m;
            self.month_count = 0;
        }
    }

    fn drawImpl(ctx: ?*anyopaque, buf: []u8) types.Provenance {
        const self: *Pool = @ptrCast(@alignCast(ctx.?));
        if (buf.len > 0 and self.take(buf)) return .anu_qrng;
        self.io.randomSecure(buf) catch self.io.random(buf);
        return .os_fallback;
    }

    /// Moves out.len bytes off the end of the pool into out, after the file
    /// no longer holds them. False (out untouched) when the pool is too small
    /// or the file can't be rewritten.
    fn take(self: *Pool, out: []u8) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (!self.opts.network or out.len > self.len) return false;
        const start: u32 = self.len - @as(u32, @intCast(out.len));
        self.persistLocked(start) catch |err| {
            self.last_error = .disk;
            self.opts.log.write(.warn, "qrng pool: can't write {s}: {t}; the draw came from the OS", .{ pool_file_name, err });
            return false;
        };
        @memcpy(out, self.buf[start..self.len]);
        std.crypto.secureZero(u8, self.buf[start..self.len]);
        self.len = start;
        return true;
    }

    /// Writes the header and the first len bytes to a .tmp file, then renames it over the pool file.
    fn persistLocked(self: *Pool, len: u32) !void {
        // File calls are cancelation points; stop() must not cut a rewrite short.
        const old = self.io.swapCancelProtection(.blocked);
        defer _ = self.io.swapCancelProtection(old);
        var head: [header_len]u8 = @splat(0);
        @memcpy(head[0..4], magic);
        std.mem.writeInt(u16, head[4..6], version, .little);
        std.mem.writeInt(u16, head[6..8], header_len, .little);
        std.mem.writeInt(u32, head[8..12], self.day, .little);
        std.mem.writeInt(u32, head[12..16], self.day_count, .little);
        std.mem.writeInt(u32, head[16..20], self.month, .little);
        std.mem.writeInt(u32, head[20..24], self.month_count, .little);
        std.mem.writeInt(i64, head[24..32], self.last_refill_ms, .little);
        std.mem.writeInt(u32, head[32..36], len, .little);
        const tmp = pool_file_name ++ ".tmp";
        errdefer self.dir.deleteFile(self.io, tmp) catch {};
        {
            const f = try self.dir.createFile(self.io, tmp, .{});
            defer f.close(self.io);
            try f.writeStreamingAll(self.io, &head);
            try f.writeStreamingAll(self.io, self.buf[0..len]);
        }
        try self.dir.rename(tmp, self.dir, pool_file_name, self.io);
    }

    fn load(self: *Pool) void {
        const bytes = self.dir.readFileAlloc(self.io, pool_file_name, self.gpa, .limited(max_file)) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return self.reset(@errorName(err)),
        };
        defer {
            std.crypto.secureZero(u8, bytes);
            self.gpa.free(bytes);
        }
        if (bytes.len < header_len) return self.reset("short");
        if (!std.mem.eql(u8, bytes[0..4], magic)) return self.reset("not a pool file");
        if (std.mem.readInt(u16, bytes[4..6], .little) != version or std.mem.readInt(u16, bytes[6..8], .little) != header_len)
            return self.reset("of an unknown version");
        const count = std.mem.readInt(u32, bytes[32..36], .little);
        if (bytes.len != header_len + @as(usize, count)) return self.reset("the wrong length");
        self.day = std.mem.readInt(u32, bytes[8..12], .little);
        self.day_count = std.mem.readInt(u32, bytes[12..16], .little);
        self.month = std.mem.readInt(u32, bytes[16..20], .little);
        self.month_count = std.mem.readInt(u32, bytes[20..24], .little);
        self.last_refill_ms = std.mem.readInt(i64, bytes[24..32], .little);
        self.len = @min(count, self.opts.capacity);
        @memcpy(self.buf[0..self.len], bytes[header_len..][0..self.len]);
        if (self.len < count) self.persistLocked(self.len) catch {};
    }

    fn reset(self: *Pool, why: []const u8) void {
        self.opts.log.write(.warn, "qrng pool: {s} was {s}; starting empty", .{ pool_file_name, why });
        self.len = 0;
        self.persistLocked(0) catch |err| self.opts.log.write(.warn, "qrng pool: can't write {s}: {t}", .{ pool_file_name, err });
    }
};

fn utcDay(unix_ms: i64) u32 {
    return @intCast(@max(0, @divFloor(unix_ms, day_ms)));
}

fn utcMonth(day: u32) u32 {
    const ed: std.time.epoch.EpochDay = .{ .day = @intCast(day) };
    const yd = ed.calculateYearDay();
    return @as(u32, yd.year) * 12 + (yd.calculateMonthDay().month.numeric() - 1);
}
