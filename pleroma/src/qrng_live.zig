//! The live ANU check (`zig build live-qrng`), never part of `zig build test`.
//! It makes one real request to the ANU QRNG, so it costs one request of the
//! user's ANU quota: the Archon asks the user before anyone runs it.
//!
//! The key is resolved as serve resolves it (PLEROMA_ANU_QRNG_KEY, else
//! <data dir>\anu-qrng.key). The pool lives in a scratch folder, so the user's
//! qrng-pool.bin and its request budget are untouched. Only the outcome, the
//! byte count and the provenance are printed: never the key or any reply text.

const std = @import("std");
const rt = @import("rt.zig");
const paths = @import("paths.zig");
const qrng = @import("kamea/qrng.zig");

const testing = std.testing;
const gpa = testing.allocator;
const io = testing.io;

test "live: one real ANU request through the pool" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const env = rt.env();
    const data_dir = try paths.dataDir(arena, env);
    const key = try qrng.resolveKey(arena, env, data_dir);
    const value = key.value orelse {
        std.debug.print("live-qrng: no key (source none); nothing requested\n", .{});
        return error.SkipZigTest;
    };

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const pool_dir = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var pool = try qrng.Pool.init(gpa, pool_dir, .{ .key_source = key.source });
    defer pool.deinit();

    var anu: qrng.AnuSource = .{ .key = value };
    const outcome = pool.refillOnce(anu.source(), std.Io.Clock.real.now(io).toMilliseconds());
    const s = pool.status();
    var probe: [32]u8 = undefined;
    const provenance = pool.entropy().draw(&probe);
    std.crypto.secureZero(u8, &probe);
    std.debug.print("live-qrng: key from {t}; {t}: {d} bytes; a 32-byte draw is {t}\n", .{ key.source, outcome, s.bytes, provenance });
    if (s.last_error) |code| std.debug.print("live-qrng: error {t} (http {d})\n", .{ code, s.last_http_status });
    try testing.expectEqual(qrng.Outcome.refilled, outcome);
    try testing.expect(s.bytes > 0);
}
