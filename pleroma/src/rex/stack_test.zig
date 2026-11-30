//! Tests for rex/stack.zig's switches. The Stack itself is exercised through
//! serve (server/serve_test.zig) and the live script.

const std = @import("std");
const stack = @import("stack.zig");

const testing = std.testing;
const Map = std.process.Environ.Map;

test "PLEROMA_NO_REX=1 turns Rex off" {
    var env = Map.init(testing.allocator);
    defer env.deinit();
    try testing.expect(stack.enabled(&env));
    try env.put("PLEROMA_NO_REX", "1");
    try testing.expect(!stack.enabled(&env));
    try env.put("PLEROMA_NO_REX", "0");
    try testing.expect(stack.enabled(&env));
}

test "the events argv follows PLEROMA_REX" {
    const is_win = @import("builtin").os.tag == .windows;
    var env = Map.init(testing.allocator);
    defer env.deinit();
    try env.put("PLEROMA_REX", if (is_win) "C:\\x\\rex.com" else "/x/rex");
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const argv = try stack.eventsArgv(arena_state.allocator(), &env);
    try testing.expectEqual(@as(usize, 4), argv.len);
    try testing.expectEqualStrings(if (is_win) "C:\\x\\bin\\rex-server.exe" else "/x/rex", argv[0]);
    try testing.expectEqualStrings("events", argv[1]);
    try testing.expectEqualStrings("--json", argv[2]);
    try testing.expectEqualStrings("--all", argv[3]);
}

test "the label prefix and the sessions file come from env" {
    var env = Map.init(testing.allocator);
    defer env.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    try env.put("PLEROMA_REX_LABEL_PREFIX", "pleroma-test-");
    try env.put("PLEROMA_DATA", root);
    try env.put("PLEROMA_REX", "C:\\x\\rex.com");
    const testkit = @import("../server/testkit.zig");
    var ts: testkit.TestServer = undefined;
    try ts.start();
    defer ts.stop();
    var s: stack.Stack = undefined;
    try s.init(testing.allocator, &ts.hub, &env, root, ts.mlog.log());
    defer s.deinit();
    try testing.expectEqualStrings("pleroma-test-", s.sink.opts.label_prefix);
    try testing.expect(std.mem.endsWith(u8, s.sink.opts.sessions_file.?, "rex-sessions.json"));
}

test "sessions_file follows the data folder serve was given" {
    const is_win = @import("builtin").os.tag == .windows;
    var env = Map.init(testing.allocator);
    defer env.deinit();
    try env.put("PLEROMA_DATA", if (is_win) "C:\\env-data" else "/env-data");
    try env.put("PLEROMA_REX", if (is_win) "C:\\x\\rex.com" else "/x/rex");
    const testkit = @import("../server/testkit.zig");
    var ts: testkit.TestServer = undefined;
    try ts.start();
    defer ts.stop();
    var s: stack.Stack = undefined;
    try s.init(testing.allocator, &ts.hub, &env, if (is_win) "C:\\given-data" else "/given-data", ts.mlog.log());
    defer s.deinit();
    try testing.expectEqualStrings(if (is_win) "C:\\given-data\\rex-sessions.json" else "/given-data/rex-sessions.json", s.sink.opts.sessions_file.?);
}
