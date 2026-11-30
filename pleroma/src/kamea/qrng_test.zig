//! Tests for qrng.zig: key resolution, the ANU reply parser, the ANU client
//! (against 127.0.0.1 only) and the persisted, refilling pool. Offline: no
//! test reaches the network.
//!
//! Fixtures in test/fixtures/kamea/:
//!   anu-hex16-ok.json  a success reply in the shape the docs' example client reads
//!                      ({"success": true, "data": [...]}), hex16 blocks of size 10;
//!   anu-refused.json   {"success": false, "message": ...}, the docs' failure shape;
//!   anu-403.json       the body ANU really sent to a GET without a key (probe, 2026-11-27);
//!   anu-429.json       the API Gateway throttle body; ANU's docs don't show a 429 body.

const std = @import("std");
const types = @import("types.zig");
const qrng = @import("qrng.zig");
const log = @import("../log.zig");
const http = @import("../net/http.zig");

const testing = std.testing;
const net = std.Io.net;
const io = testing.io;
const gpa = testing.allocator;
const Map = std.process.Environ.Map;

const canary = "CANARY-KEY-DO-NOT-LEAK";
const minute: i64 = 60_000;
const hour: i64 = 60 * minute;
const day: i64 = 24 * hour;
/// 2026-11-01 12:00 UTC, and 2026-12-01 12:00 UTC.
const nov1: i64 = 1_793_534_400_000;
const dec1: i64 = 1_796_126_400_000;

const Tmp = struct {
    tmp: testing.TmpDir,
    path: [:0]u8,

    fn init() !Tmp {
        var t = testing.tmpDir(.{});
        errdefer t.cleanup();
        return .{ .tmp = t, .path = try t.dir.realPathFileAlloc(io, ".", gpa) };
    }

    fn deinit(self: *Tmp) void {
        gpa.free(self.path);
        self.tmp.cleanup();
    }

    fn read(self: *Tmp, arena: std.mem.Allocator, name: []const u8) ![]u8 {
        return self.tmp.dir.readFileAlloc(io, name, arena, .limited(1 << 20));
    }

    fn poolFile(self: *Tmp, arena: std.mem.Allocator) ![]u8 {
        return self.read(arena, qrng.pool_file_name);
    }
};

/// A Source that hands out fixed bytes or fails with a fixed error.
const Fake = struct {
    calls: u32 = 0,
    result: union(enum) { bytes: []const u8, fail: qrng.FetchError },
    status: u16 = 0,

    fn source(self: *Fake) qrng.Source {
        return .{ .ctx = self, .fetchFn = fetchImpl };
    }

    fn fetchImpl(ctx: ?*anyopaque, arena: std.mem.Allocator, diag: *qrng.Diag) qrng.FetchError![]u8 {
        const self: *Fake = @ptrCast(@alignCast(ctx.?));
        self.calls += 1;
        switch (self.result) {
            .bytes => |b| return arena.dupe(u8, b),
            .fail => |e| {
                diag.http_status = self.status;
                return e;
            },
        }
    }
};

fn pattern(comptime n: usize) [n]u8 {
    var out: [n]u8 = undefined;
    for (&out, 0..) |*b, i| b.* = @truncate(i *% 7 +% 3);
    return out;
}

// --- keys and switches ---

test "resolveKey: the env var when non-empty, else the key file trimmed, else none" {
    var t = try Tmp.init();
    defer t.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env: Map = .init(gpa);
    defer env.deinit();

    var k = try qrng.resolveKey(arena, &env, t.path);
    try testing.expectEqual(qrng.KeySource.none, k.source);
    try testing.expect(k.value == null);

    try t.tmp.dir.writeFile(io, .{ .sub_path = qrng.key_file_name, .data = " \t\r\n" });
    k = try qrng.resolveKey(arena, &env, t.path);
    try testing.expectEqual(qrng.KeySource.none, k.source);

    try t.tmp.dir.writeFile(io, .{ .sub_path = qrng.key_file_name, .data = "  file-key\r\n" });
    k = try qrng.resolveKey(arena, &env, t.path);
    try testing.expectEqual(qrng.KeySource.file, k.source);
    try testing.expectEqualStrings("file-key", k.value.?);

    try env.put(qrng.key_env, "");
    k = try qrng.resolveKey(arena, &env, t.path);
    try testing.expectEqual(qrng.KeySource.file, k.source);

    try env.put(qrng.key_env, "env-key");
    k = try qrng.resolveKey(arena, &env, t.path);
    try testing.expectEqual(qrng.KeySource.env, k.source);
    try testing.expectEqualStrings("env-key", k.value.?);
}

test "networkEnabled is false only for PLEROMA_NO_QRNG=1" {
    var env: Map = .init(gpa);
    defer env.deinit();
    try testing.expect(qrng.networkEnabled(&env));
    try env.put("PLEROMA_NO_QRNG", "0");
    try testing.expect(qrng.networkEnabled(&env));
    try env.put("PLEROMA_NO_QRNG", "1");
    try testing.expect(!qrng.networkEnabled(&env));
}

// --- the reply parser ---

test "parseAnu decodes the fixture; the byte count comes from the data" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const body = try std.Io.Dir.cwd().readFileAlloc(io, "test/fixtures/kamea/anu-hex16-ok.json", arena, .limited(1 << 20));
    const bytes = try qrng.parseAnu(arena, body);

    const Reply = struct { success: bool, data: []const []const u8 };
    const reply = try std.json.parseFromSliceLeaky(Reply, arena, body, .{ .allocate = .alloc_always });
    var want: usize = 0;
    for (reply.data) |d| want += d.len / 2;
    try testing.expect(want > 0);
    try testing.expectEqual(want, bytes.len);
    try testing.expectEqual(try std.fmt.parseInt(u8, reply.data[0][0..2], 16), bytes[0]);
    const last = reply.data[reply.data.len - 1];
    try testing.expectEqual(try std.fmt.parseInt(u8, last[last.len - 2 ..], 16), bytes[bytes.len - 1]);
}

test "parseAnu takes any even hex width and ignores fields it doesn't know" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const bytes = try qrng.parseAnu(arena_state.allocator(), "{\"type\":\"hex16\",\"success\":true,\"data\":[\"aB\",\"0fF0\"],\"extra\":{\"x\":1}}");
    try testing.expectEqualSlices(u8, &.{ 0xab, 0x0f, 0xf0 }, bytes);
}

test "parseAnu refuses every other reply as BadReply" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{ "anu-refused.json", "anu-403.json", "anu-429.json" }) |name| {
        const path = try std.fmt.allocPrint(arena, "test/fixtures/kamea/{s}", .{name});
        const body = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 20));
        try testing.expectError(error.BadReply, qrng.parseAnu(arena, body));
    }
    const bad = [_][]const u8{
        "",
        "not json",
        "[]",
        "{\"success\":true}",
        "{\"success\":true,\"data\":[]}",
        "{\"success\":true,\"data\":[\"abc\"]}",
        "{\"success\":true,\"data\":[\"zz\"]}",
        "{\"success\":true,\"data\":[\"\"]}",
        "{\"success\":true,\"data\":[12,34]}",
        "{\"success\":\"true\",\"data\":[\"ab\"]}",
        "{\"success\":false,\"data\":[\"ab\"]}",
        "{\"success\":true,\"data\":\"abcd\"}",
    };
    for (bad) |body| try testing.expectError(error.BadReply, qrng.parseAnu(arena, body));
}

// --- the pool ---

test "a new pool is empty, reports itself, and draws from the OS" {
    var t = try Tmp.init();
    defer t.deinit();
    var pool = try qrng.Pool.init(gpa, t.path, .{ .key_source = .file });
    defer pool.deinit();
    const s = pool.status();
    try testing.expectEqual(@as(u32, 0), s.bytes);
    try testing.expectEqual(@as(u32, 32768), s.capacity);
    try testing.expect(s.last_refill_ms == null);
    try testing.expect(s.last_error == null);
    try testing.expectEqual(qrng.KeySource.file, s.key_source);
    var buf: [16]u8 = undefined;
    try testing.expectEqual(types.Provenance.os_fallback, pool.entropy().draw(&buf));
}

test "defaults match the contract" {
    const o: qrng.Options = .{};
    try testing.expectEqual(@as(u32, 32768), o.capacity);
    try testing.expectEqual(@as(u32, 8192), o.low_water);
    try testing.expectEqual(@as(u32, 8), o.max_requests_per_day);
    try testing.expectEqual(@as(u32, 90), o.max_requests_per_month);
    try testing.expect(o.network);
    try testing.expectEqualStrings("https://api.quantumnumbers.anu.edu.au?type=hex16&length=1024&size=10", qrng.anu_url);
}

test "a refill is persisted; each draw removes its bytes from the pool and the file" {
    var t = try Tmp.init();
    defer t.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const data = pattern(100);
    var fake: Fake = .{ .result = .{ .bytes = &data } };

    var first: [10]u8 = undefined;
    {
        var pool = try qrng.Pool.init(gpa, t.path, .{});
        defer pool.deinit();
        try testing.expectEqual(qrng.Outcome.refilled, pool.refillOnce(fake.source(), nov1));
        const s = pool.status();
        try testing.expectEqual(@as(u32, 100), s.bytes);
        try testing.expectEqual(@as(?i64, nov1), s.last_refill_ms);
        try testing.expectEqual(qrng.header_len + 100, (try t.poolFile(arena)).len);

        try testing.expectEqual(types.Provenance.anu_qrng, pool.entropy().draw(&first));
        try testing.expectEqual(@as(u32, 90), pool.status().bytes);
        const file = try t.poolFile(arena);
        try testing.expectEqual(qrng.header_len + 90, file.len);
        // The drawn bytes are gone from the file.
        try testing.expect(std.mem.find(u8, file[qrng.header_len..], &first) == null);
    }
    // After a restart the pool holds what was left, and hands out other bytes.
    var pool = try qrng.Pool.init(gpa, t.path, .{});
    defer pool.deinit();
    try testing.expectEqual(@as(u32, 90), pool.status().bytes);
    try testing.expectEqual(@as(?i64, nov1), pool.status().last_refill_ms);
    var second: [10]u8 = undefined;
    try testing.expectEqual(types.Provenance.anu_qrng, pool.entropy().draw(&second));
    try testing.expect(!std.mem.eql(u8, &first, &second));
    var drawn: [20]u8 = undefined;
    @memcpy(drawn[0..10], &second);
    @memcpy(drawn[10..], &first);
    try testing.expectEqualSlices(u8, data[80..100], &drawn);
}

test "a draw larger than the pool comes wholly from the OS and leaves the pool alone" {
    var t = try Tmp.init();
    defer t.deinit();
    const data = pattern(8);
    var fake: Fake = .{ .result = .{ .bytes = &data } };
    var pool = try qrng.Pool.init(gpa, t.path, .{});
    defer pool.deinit();
    _ = pool.refillOnce(fake.source(), nov1);
    var buf: [9]u8 = undefined;
    try testing.expectEqual(types.Provenance.os_fallback, pool.entropy().draw(&buf));
    try testing.expectEqual(@as(u32, 8), pool.status().bytes);
    var all: [8]u8 = undefined;
    try testing.expectEqual(types.Provenance.anu_qrng, pool.entropy().draw(&all));
    try testing.expectEqualSlices(u8, &data, &all);
    try testing.expectEqual(@as(u32, 0), pool.status().bytes);
}

test "a corrupt or short pool file is reset with a log line, never a crash" {
    var t = try Tmp.init();
    defer t.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const data = pattern(20);
    var fake: Fake = .{ .result = .{ .bytes = &data } };
    {
        var pool = try qrng.Pool.init(gpa, t.path, .{});
        defer pool.deinit();
        _ = pool.refillOnce(fake.source(), nov1);
    }
    const good = try t.poolFile(arena);
    try testing.expectEqual(qrng.header_len + 20, good.len);

    var wrong_magic = try arena.dupe(u8, good);
    wrong_magic[0] ^= 0xff;
    var wrong_version = try arena.dupe(u8, good);
    wrong_version[4] +%= 1;
    var too_long = try arena.alloc(u8, good.len + 3);
    @memcpy(too_long[0..good.len], good);
    @memset(too_long[good.len..], 0);
    const cases = [_][]const u8{ "", "PQ", good[0 .. qrng.header_len - 1], good[0 .. good.len - 5], too_long, wrong_magic, wrong_version };
    for (cases) |bad| {
        try t.tmp.dir.writeFile(io, .{ .sub_path = qrng.pool_file_name, .data = bad });
        var mem = log.MemoryLog.init(gpa);
        defer mem.deinit();
        var pool = try qrng.Pool.init(gpa, t.path, .{ .log = mem.log() });
        defer pool.deinit();
        try testing.expectEqual(@as(u32, 0), pool.status().bytes);
        try testing.expect(mem.contains("qrng pool"));
        // The file was rewritten as a valid empty pool.
        try testing.expectEqual(qrng.header_len, (try t.poolFile(arena)).len);
        var buf: [4]u8 = undefined;
        try testing.expectEqual(types.Provenance.os_fallback, pool.entropy().draw(&buf));
    }
}

test "when the pool file can't be rewritten the draw comes from the OS and the bytes stay" {
    var t = try Tmp.init();
    defer t.deinit();
    const data = pattern(16);
    var fake: Fake = .{ .result = .{ .bytes = &data } };
    var mem = log.MemoryLog.init(gpa);
    defer mem.deinit();
    var pool = try qrng.Pool.init(gpa, t.path, .{ .log = mem.log() });
    defer pool.deinit();
    _ = pool.refillOnce(fake.source(), nov1);
    // A folder where the .tmp file goes makes every rewrite fail.
    try t.tmp.dir.createDirPath(io, qrng.pool_file_name ++ ".tmp");
    var buf: [4]u8 = undefined;
    try testing.expectEqual(types.Provenance.os_fallback, pool.entropy().draw(&buf));
    try testing.expectEqual(@as(u32, 16), pool.status().bytes);
    try testing.expectEqual(@as(?qrng.ErrorCode, .disk), pool.status().last_error);
    try testing.expect(mem.contains("can't write"));
    try t.tmp.dir.deleteDir(io, qrng.pool_file_name ++ ".tmp");
    try testing.expectEqual(types.Provenance.anu_qrng, pool.entropy().draw(&buf));
    try testing.expectEqualSlices(u8, data[12..16], &buf);
}

test "capacity caps a refill, and a pool at or above low water doesn't fetch" {
    var t = try Tmp.init();
    defer t.deinit();
    const data = pattern(100);
    var fake: Fake = .{ .result = .{ .bytes = &data } };
    var pool = try qrng.Pool.init(gpa, t.path, .{ .capacity = 64, .low_water = 32 });
    defer pool.deinit();
    try testing.expectEqual(qrng.Outcome.refilled, pool.refillOnce(fake.source(), nov1));
    try testing.expectEqual(@as(u32, 64), pool.status().bytes);
    try testing.expectEqual(qrng.Outcome.full, pool.refillOnce(fake.source(), nov1 + minute));
    try testing.expectEqual(@as(u32, 1), fake.calls);
    var buf: [32]u8 = undefined;
    _ = pool.entropy().draw(&buf);
    try testing.expectEqual(qrng.Outcome.full, pool.refillOnce(fake.source(), nov1 + 2 * minute));
    _ = pool.entropy().draw(buf[0..1]);
    try testing.expectEqual(qrng.Outcome.refilled, pool.refillOnce(fake.source(), nov1 + 3 * minute));
    try testing.expectEqual(@as(u32, 64), pool.status().bytes);
}

test "with the network off nothing is fetched and every draw is os_fallback" {
    var t = try Tmp.init();
    defer t.deinit();
    const data = pattern(100);
    var fake: Fake = .{ .result = .{ .bytes = &data } };
    var pool = try qrng.Pool.init(gpa, t.path, .{ .network = false });
    defer pool.deinit();
    try testing.expectEqual(qrng.Outcome.disabled, pool.refillOnce(fake.source(), nov1));
    try pool.startRefill(fake.source());
    pool.stop();
    try testing.expectEqual(@as(u32, 0), fake.calls);
    try testing.expect(!pool.status().network);
    var buf: [4]u8 = undefined;
    try testing.expectEqual(types.Provenance.os_fallback, pool.entropy().draw(&buf));
}

test "with the network off a filled pool is left alone: every draw is os_fallback" {
    var t = try Tmp.init();
    defer t.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const data = pattern(32);
    var fake: Fake = .{ .result = .{ .bytes = &data } };
    {
        var pool = try qrng.Pool.init(gpa, t.path, .{});
        defer pool.deinit();
        _ = pool.refillOnce(fake.source(), nov1);
    }
    var pool = try qrng.Pool.init(gpa, t.path, .{ .network = false });
    defer pool.deinit();
    var buf: [4]u8 = undefined;
    try testing.expectEqual(types.Provenance.os_fallback, pool.entropy().draw(&buf));
    try testing.expectEqual(@as(u32, 32), pool.status().bytes);
    try testing.expectEqual(qrng.header_len + 32, (try t.poolFile(arena_state.allocator())).len);
}

/// Fails at now, checks that the pool waits exactly delay before the next try.
fn expectBackoff(pool: *qrng.Pool, fake: *Fake, now: i64, delay: i64) !void {
    const calls = fake.calls;
    try testing.expectEqual(qrng.Outcome.backing_off, pool.refillOnce(fake.source(), now + delay - 1));
    try testing.expectEqual(calls, fake.calls);
    try testing.expectEqual(qrng.Outcome.failed, pool.refillOnce(fake.source(), now + delay));
    try testing.expectEqual(calls + 1, fake.calls);
}

test "a 200 with an unusable body spends the daily budget" {
    var t = try Tmp.init();
    defer t.deinit();
    var fake: Fake = .{ .result = .{ .fail = error.BadReply }, .status = 200 };
    var pool = try qrng.Pool.init(gpa, t.path, .{});
    defer pool.deinit();
    var now = nov1;
    for (0..8) |_| {
        try testing.expectEqual(qrng.Outcome.failed, pool.refillOnce(fake.source(), now));
        // Past each backoff (at most 1 h), within the same UTC day.
        now += hour;
    }
    try testing.expectEqual(@as(u32, 8), pool.status().requests_today);
    try testing.expectEqual(qrng.Outcome.day_cap, pool.refillOnce(fake.source(), now));
    try testing.expectEqual(@as(u32, 8), fake.calls);
    // A failure with no 200 (a timeout) spends nothing.
    var t2 = try Tmp.init();
    defer t2.deinit();
    var slow: Fake = .{ .result = .{ .fail = error.Timeout } };
    var pool2 = try qrng.Pool.init(gpa, t2.path, .{});
    defer pool2.deinit();
    _ = pool2.refillOnce(slow.source(), nov1);
    try testing.expectEqual(@as(u32, 0), pool2.status().requests_today);
}

test "failures back off 1 min doubling to 1 h; a success resets it" {
    var t = try Tmp.init();
    defer t.deinit();
    var fake: Fake = .{ .result = .{ .fail = error.Timeout } };
    var pool = try qrng.Pool.init(gpa, t.path, .{});
    defer pool.deinit();
    var now = nov1;
    try testing.expectEqual(qrng.Outcome.failed, pool.refillOnce(fake.source(), now));
    try testing.expectEqual(@as(?qrng.ErrorCode, .timeout), pool.status().last_error);
    for (0..9) |k| {
        const delay = @min(minute << @intCast(k), hour);
        try expectBackoff(&pool, &fake, now, delay);
        now += delay;
    }
    const data = pattern(4);
    fake.result = .{ .bytes = &data };
    try testing.expectEqual(qrng.Outcome.refilled, pool.refillOnce(fake.source(), now + hour));
    try testing.expect(pool.status().last_error == null);
    now += hour;
    fake.result = .{ .fail = error.Network };
    try testing.expectEqual(qrng.Outcome.failed, pool.refillOnce(fake.source(), now));
    try testing.expectEqual(@as(?qrng.ErrorCode, .network), pool.status().last_error);
    try expectBackoff(&pool, &fake, now, minute);
}

test "429 and 403 back off 5 min doubling to 6 h, each with its own code" {
    for ([_]struct { err: qrng.FetchError, status: u16, code: qrng.ErrorCode }{
        .{ .err = error.RateLimited, .status = 429, .code = .rate_limited },
        .{ .err = error.Forbidden, .status = 403, .code = .forbidden },
    }) |case| {
        var t = try Tmp.init();
        defer t.deinit();
        var fake: Fake = .{ .result = .{ .fail = case.err }, .status = case.status };
        var pool = try qrng.Pool.init(gpa, t.path, .{});
        defer pool.deinit();
        var now = nov1;
        try testing.expectEqual(qrng.Outcome.failed, pool.refillOnce(fake.source(), now));
        try testing.expectEqual(@as(?qrng.ErrorCode, case.code), pool.status().last_error);
        try testing.expectEqual(case.status, pool.status().last_http_status);
        for (0..9) |k| {
            const delay = @min((5 * minute) << @intCast(k), 6 * hour);
            try expectBackoff(&pool, &fake, now, delay);
            now += delay;
        }
    }
}

test "another HTTP status is http_status with its code" {
    var t = try Tmp.init();
    defer t.deinit();
    var fake: Fake = .{ .result = .{ .fail = error.HttpStatus }, .status = 502 };
    var pool = try qrng.Pool.init(gpa, t.path, .{});
    defer pool.deinit();
    try testing.expectEqual(qrng.Outcome.failed, pool.refillOnce(fake.source(), nov1));
    try testing.expectEqual(@as(?qrng.ErrorCode, .http_status), pool.status().last_error);
    try testing.expectEqual(@as(u16, 502), pool.status().last_http_status);
    try expectBackoff(&pool, &fake, nov1, minute);
}

test "at most max_requests_per_day successes per UTC day, kept across restarts" {
    var t = try Tmp.init();
    defer t.deinit();
    const one = [_]u8{42};
    var fake: Fake = .{ .result = .{ .bytes = &one } };
    // low_water = capacity: the pool always wants more.
    const opts: qrng.Options = .{ .capacity = 64, .low_water = 64 };
    {
        var pool = try qrng.Pool.init(gpa, t.path, opts);
        defer pool.deinit();
        for (0..8) |i| try testing.expectEqual(qrng.Outcome.refilled, pool.refillOnce(fake.source(), nov1 + @as(i64, @intCast(i)) * minute));
        try testing.expectEqual(@as(u32, 8), pool.status().requests_today);
        try testing.expectEqual(qrng.Outcome.day_cap, pool.refillOnce(fake.source(), nov1 + hour));
    }
    var pool = try qrng.Pool.init(gpa, t.path, opts);
    defer pool.deinit();
    try testing.expectEqual(qrng.Outcome.day_cap, pool.refillOnce(fake.source(), nov1 + 2 * hour));
    try testing.expectEqual(@as(u32, 8), fake.calls);
    // The next UTC day starts a new count.
    try testing.expectEqual(qrng.Outcome.refilled, pool.refillOnce(fake.source(), nov1 + day));
    try testing.expectEqual(@as(u32, 1), pool.status().requests_today);
}

test "at most max_requests_per_month successes per UTC month" {
    var t = try Tmp.init();
    defer t.deinit();
    const one = [_]u8{42};
    var fake: Fake = .{ .result = .{ .bytes = &one } };
    var pool = try qrng.Pool.init(gpa, t.path, .{ .capacity = 64, .low_water = 64, .max_requests_per_month = 3 });
    defer pool.deinit();
    for (0..3) |i| try testing.expectEqual(qrng.Outcome.refilled, pool.refillOnce(fake.source(), nov1 + @as(i64, @intCast(i)) * day));
    try testing.expectEqual(qrng.Outcome.month_cap, pool.refillOnce(fake.source(), nov1 + 3 * day));
    try testing.expectEqual(qrng.Outcome.month_cap, pool.refillOnce(fake.source(), dec1 - day));
    try testing.expectEqual(@as(u32, 3), pool.status().requests_this_month);
    try testing.expectEqual(qrng.Outcome.refilled, pool.refillOnce(fake.source(), dec1));
    try testing.expectEqual(@as(u32, 1), pool.status().requests_this_month);
}

test "startRefill fills the pool in the background and stop ends it" {
    var t = try Tmp.init();
    defer t.deinit();
    const data = pattern(100);
    var fake: Fake = .{ .result = .{ .bytes = &data } };
    var pool = try qrng.Pool.init(gpa, t.path, .{ .capacity = 100, .low_water = 50 });
    defer pool.deinit();
    try pool.startRefill(fake.source());
    var waited: u32 = 0;
    while (pool.status().bytes < 100 and waited < 5000) : (waited += 20) try io.sleep(.fromMilliseconds(20), .awake);
    pool.stop();
    try testing.expectEqual(@as(u32, 100), pool.status().bytes);
    try testing.expectEqual(@as(u32, 1), fake.calls);
    pool.stop();
}

// --- the ANU client, against 127.0.0.1 ---

/// A listener that never accepts: a connection completes in the backlog and
/// then hears nothing, so a fetch stalls until its time limit.
const Stall = struct {
    listener: net.Server,
    url_buf: [64]u8 = undefined,

    fn init() !Stall {
        const addr: net.IpAddress = .{ .ip4 = .loopback(0) };
        return .{ .listener = try addr.listen(io, .{}) };
    }

    fn url(self: *Stall) []const u8 {
        return std.fmt.bufPrint(&self.url_buf, "http://127.0.0.1:{d}/", .{self.listener.socket.address.getPort()}) catch unreachable;
    }

    fn deinit(self: *Stall) void {
        self.listener.deinit(io);
    }
};

test "stop during a stalled fetch returns promptly" {
    var t = try Tmp.init();
    defer t.deinit();
    var stall = try Stall.init();
    defer stall.deinit();
    var anu: qrng.AnuSource = .{ .key = canary, .url = stall.url(), .timeout_ms = 60_000 };
    var pool = try qrng.Pool.init(gpa, t.path, .{});
    defer pool.deinit();
    try pool.startRefill(anu.source());
    try io.sleep(.fromMilliseconds(300), .awake);
    // A draw doesn't wait for the stalled fetch.
    var buf: [8]u8 = undefined;
    const draw_start = std.Io.Clock.awake.now(io).toMilliseconds();
    try testing.expectEqual(types.Provenance.os_fallback, pool.entropy().draw(&buf));
    try testing.expect(std.Io.Clock.awake.now(io).toMilliseconds() - draw_start < 1000);
    const start = std.Io.Clock.awake.now(io).toMilliseconds();
    pool.stop();
    const took = std.Io.Clock.awake.now(io).toMilliseconds() - start;
    try testing.expect(took < 3000);
    try testing.expectEqual(@as(u32, 0), pool.status().bytes);
}

/// A 127.0.0.1 server standing in for ANU: one canned reply per path. It counts
/// the requests whose x-api-key header was the canary.
const FakeAnu = struct {
    server: http.Server,
    task: ?std.Io.Future(anyerror!void) = null,
    port: u16 = 0,
    keyed: std.atomic.Value(u32) = .init(0),
    ok_body: []const u8 = "",
    refused_body: []const u8 = "",
    forbidden_body: []const u8 = "",
    limited_body: []const u8 = "",

    fn start(self: *FakeAnu) !void {
        self.server = http.Server.init(gpa, .{});
        inline for (.{ "/ok", "/refused", "/garbage", "/401", "/403", "/429", "/500" }) |p| {
            try self.server.route(.GET, p, handle, self);
        }
        self.port = try self.server.listen();
        self.task = try io.concurrent(serve, .{&self.server});
    }

    fn serve(s: *http.Server) anyerror!void {
        return s.serve();
    }

    fn stop(self: *FakeAnu) void {
        if (self.task) |*task| {
            self.server.stop();
            task.await(io) catch {};
        }
        self.server.deinit();
    }

    fn url(self: *FakeAnu, arena: std.mem.Allocator, path: []const u8) ![]const u8 {
        return std.fmt.allocPrint(arena, "http://127.0.0.1:{d}{s}?type=hex16&length=1024&size=10", .{ self.port, path });
    }

    fn handle(ctx: ?*anyopaque, arena: std.mem.Allocator, req: *const http.Request, res: *http.Response) anyerror!void {
        _ = arena;
        const self: *FakeAnu = @ptrCast(@alignCast(ctx.?));
        if (req.header("x-api-key")) |k| if (std.mem.eql(u8, k, canary)) {
            _ = self.keyed.fetchAdd(1, .monotonic);
        };
        const p = req.path;
        if (std.mem.eql(u8, p, "/ok")) return res.json(200, self.ok_body);
        if (std.mem.eql(u8, p, "/refused")) return res.json(200, self.refused_body);
        if (std.mem.eql(u8, p, "/garbage")) return res.json(200, "<html>not json</html>");
        if (std.mem.eql(u8, p, "/401")) return res.json(401, "{\"message\":\"Unauthorized\"}");
        if (std.mem.eql(u8, p, "/403")) return res.json(403, self.forbidden_body);
        if (std.mem.eql(u8, p, "/429")) return res.json(429, self.limited_body);
        return res.json(500, "{\"message\":\"Internal server error\"}");
    }
};

fn fixture(arena: std.mem.Allocator, name: []const u8) ![]const u8 {
    const path = try std.fmt.allocPrint(arena, "test/fixtures/kamea/{s}", .{name});
    return std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 20));
}

test "AnuSource maps replies to bytes or typed errors, and the key never leaks" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var t = try Tmp.init();
    defer t.deinit();
    var fake: FakeAnu = .{ .server = undefined };
    fake.ok_body = try fixture(arena, "anu-hex16-ok.json");
    fake.refused_body = try fixture(arena, "anu-refused.json");
    fake.forbidden_body = try fixture(arena, "anu-403.json");
    fake.limited_body = try fixture(arena, "anu-429.json");
    try fake.start();
    defer fake.stop();
    var stall = try Stall.init();
    defer stall.deinit();

    // A port with nothing listening.
    const closed_port = blk: {
        const addr: net.IpAddress = .{ .ip4 = .loopback(0) };
        var l = try addr.listen(io, .{});
        const port = l.socket.address.getPort();
        l.deinit(io);
        break :blk port;
    };

    var mem = log.MemoryLog.init(gpa);
    defer mem.deinit();
    var pool = try qrng.Pool.init(gpa, t.path, .{ .log = mem.log(), .key_source = .env, .capacity = 4096, .low_water = 4096 });
    defer pool.deinit();

    const Case = struct { url: []const u8, timeout_ms: u32 = 5000, want: qrng.FetchError, status: u16, code: qrng.ErrorCode };
    const cases = [_]Case{
        .{ .url = try fake.url(arena, "/refused"), .want = error.BadReply, .status = 200, .code = .bad_reply },
        .{ .url = try fake.url(arena, "/garbage"), .want = error.BadReply, .status = 200, .code = .bad_reply },
        .{ .url = try fake.url(arena, "/401"), .want = error.Forbidden, .status = 401, .code = .forbidden },
        .{ .url = try fake.url(arena, "/403"), .want = error.Forbidden, .status = 403, .code = .forbidden },
        .{ .url = try fake.url(arena, "/429"), .want = error.RateLimited, .status = 429, .code = .rate_limited },
        .{ .url = try fake.url(arena, "/500"), .want = error.HttpStatus, .status = 500, .code = .http_status },
        .{ .url = stall.url(), .timeout_ms = 300, .want = error.Timeout, .status = 0, .code = .timeout },
        .{ .url = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}/", .{closed_port}), .want = error.Network, .status = 0, .code = .network },
    };

    var now = nov1;
    for (cases) |case| {
        var anu: qrng.AnuSource = .{ .key = canary, .url = case.url, .timeout_ms = case.timeout_ms };
        var diag: qrng.Diag = .{};
        var call_arena: std.heap.ArenaAllocator = .init(gpa);
        defer call_arena.deinit();
        const got = anu.source().fetch(call_arena.allocator(), &diag);
        try testing.expectError(case.want, got);
        try testing.expectEqual(case.status, diag.http_status);
        if (got) |_| {} else |err| try testing.expect(std.mem.find(u8, @errorName(err), canary) == null);

        // Through the pool: the failure is a code, the log line has no key.
        now += 7 * hour;
        try testing.expectEqual(qrng.Outcome.failed, pool.refillOnce(anu.source(), now));
        const s = pool.status();
        try testing.expectEqual(@as(?qrng.ErrorCode, case.code), s.last_error);
        try testing.expectEqual(case.status, s.last_http_status);
        const status_json = try std.json.Stringify.valueAlloc(arena, s, .{});
        try testing.expect(std.mem.find(u8, status_json, canary) == null);
    }

    // A good reply: the byte count comes from the data.
    {
        var anu: qrng.AnuSource = .{ .key = canary, .url = try fake.url(arena, "/ok") };
        now += 7 * hour;
        try testing.expectEqual(qrng.Outcome.refilled, pool.refillOnce(anu.source(), now));
        const want = (try qrng.parseAnu(arena, fake.ok_body)).len;
        try testing.expectEqual(@as(u32, @intCast(want)), pool.status().bytes);
        try testing.expect(pool.status().last_error == null);
    }

    // The fake saw the canary as x-api-key on every request it answered, so the
    // checks above looked for a key that was really in play.
    try testing.expectEqual(@as(u32, 2 * 6 + 1), fake.keyed.load(.monotonic));
    try testing.expect(mem.contains("qrng refill failed"));
    try testing.expect(!mem.contains(canary));
    const file = try t.poolFile(arena);
    try testing.expect(std.mem.find(u8, file, canary) == null);
}

test "osEntropy draws from the OS, always os_fallback" {
    const e = qrng.osEntropy();
    var a: [32]u8 = @splat(0);
    var b: [32]u8 = @splat(0);
    try testing.expectEqual(@import("types.zig").Provenance.os_fallback, e.draw(&a));
    try testing.expectEqual(@import("types.zig").Provenance.os_fallback, e.draw(&b));
    try testing.expect(!std.mem.eql(u8, &a, &b));
}

test "readFileStatus reads the header without the pool's bytes, and leaves the file alone" {
    var t = try Tmp.init();
    defer t.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expect(try qrng.readFileStatus(io, t.path) == null);

    {
        var pool = try qrng.Pool.init(gpa, t.path, .{ .capacity = 64, .low_water = 32, .key_source = .env });
        defer pool.deinit();
        const bytes = pattern(40);
        var fake: Fake = .{ .result = .{ .bytes = &bytes } };
        try testing.expectEqual(qrng.Outcome.refilled, pool.refillOnce(fake.source(), nov1));
        var out: [8]u8 = undefined;
        try testing.expectEqual(types.Provenance.anu_qrng, pool.entropy().draw(&out));
    }
    const before = try t.poolFile(arena);
    const s = (try qrng.readFileStatus(io, t.path)).?;
    try testing.expectEqual(@as(u32, 32), s.bytes);
    try testing.expectEqual(@as(?i64, nov1), s.last_refill_ms);
    try testing.expectEqual(@as(u32, 1), s.requests_today);
    try testing.expectEqual(@as(u32, 1), s.requests_this_month);
    try testing.expectEqualSlices(u8, before, try t.poolFile(arena));

    // A pool would reset these; doctor reports them as corrupt.
    try t.tmp.dir.writeFile(io, .{ .sub_path = qrng.pool_file_name, .data = before[0 .. before.len - 1] });
    try testing.expectError(error.CorruptPool, qrng.readFileStatus(io, t.path));
    try t.tmp.dir.writeFile(io, .{ .sub_path = qrng.pool_file_name, .data = "PQRN" });
    try testing.expectError(error.CorruptPool, qrng.readFileStatus(io, t.path));
}
