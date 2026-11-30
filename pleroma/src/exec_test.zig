const std = @import("std");
const builtin = @import("builtin");
const exec = @import("exec.zig");
const rt = @import("rt.zig");
const testkit = @import("server/testkit.zig");

const testing = std.testing;
const is_win = builtin.os.tag == .windows;

// The children here print nothing: under zig build test, the inherited stdout is the
// build runner's protocol pipe.

test "parseEnvArg splits at first equals" {
    const p = try exec.parseEnvArg("A=b=c");
    try testing.expectEqualStrings("A", p.key);
    try testing.expectEqualStrings("b=c", p.value);
    try testing.expectError(error.InvalidEnv, exec.parseEnvArg("nope"));
}

test "parseEnvArg allows an empty value and rejects an empty key" {
    const p = try exec.parseEnvArg("A=");
    try testing.expectEqualStrings("A", p.key);
    try testing.expectEqualStrings("", p.value);
    try testing.expectError(error.InvalidEnv, exec.parseEnvArg("=x"));
    try testing.expectError(error.InvalidEnv, exec.parseEnvArg(""));
}

test "exec passes env and exit code" {
    if (is_win) {
        try testing.expectEqual(@as(u8, 5), try exec.run(testing.allocator, &.{.{ .key = "FOO", .value = "5" }}, &.{ "cmd.exe", "/c", "exit", "%FOO%" }));
        try testing.expectEqual(@as(u8, 7), try exec.run(testing.allocator, &.{}, &.{ "cmd.exe", "/c", "exit", "7" }));
    } else {
        try testing.expectEqual(@as(u8, 5), try exec.run(testing.allocator, &.{.{ .key = "FOO", .value = "5" }}, &.{ "/bin/sh", "-c", "exit \"$FOO\"" }));
        try testing.expectEqual(@as(u8, 7), try exec.run(testing.allocator, &.{}, &.{ "/bin/sh", "-c", "exit 7" }));
    }
}

test "exec keeps the parent environment" {
    if (is_win) {
        // SystemRoot is always set on Windows; the child sees it only if the parent's map is passed on.
        try testing.expectEqual(@as(u8, 0), try exec.run(testing.allocator, &.{.{ .key = "FOO", .value = "1" }}, &.{ "cmd.exe", "/c", "if defined SystemRoot (exit 0) else (exit 9)" }));
    } else {
        // PATH is always set on POSIX; the child sees it only if the parent's map is passed on.
        try testing.expectEqual(@as(u8, 0), try exec.run(testing.allocator, &.{.{ .key = "FOO", .value = "1" }}, &.{ "/bin/sh", "-c", "[ -n \"$PATH\" ] && exit 0 || exit 9" }));
    }
}

test "exitCodeFor keeps failures failures" {
    try testing.expectEqual(@as(u8, 0), exec.exitCodeFor(0));
    try testing.expectEqual(@as(u8, 3), exec.exitCodeFor(3));
    try testing.expectEqual(@as(u8, 1), exec.exitCodeFor(256));
    try testing.expectEqual(@as(u8, 3), exec.exitCodeFor(0x103));
}

test "exec without a launch file exits 2" {
    var d = try testkit.ExeDir.init();
    defer d.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const info = "{\"port\":1,\"pid\":1,\"admin_token\":\"a\",\"version\":\"0.0.0\",\"started_ms\":1}";
    try d.tmp.dir.writeFile(rt.io(), .{ .sub_path = "data/server.json", .data = info });

    const noop: []const []const u8 = if (is_win)
        &.{ "exec", "sabaoth/fix-auth", "--", "cmd", "/c", "exit", "0" }
    else
        &.{ "exec", "sabaoth/fix-auth", "--", "/bin/sh", "-c", "exit 0" };
    const none = try testkit.runExe(arena, &d, noop, .{});
    try testing.expectEqual(@as(u8, 2), none.code);
    try testing.expect(std.mem.find(u8, none.err, "no launch file for sabaoth/fix-auth") != null);

    // An id that would climb out of launch/ is refused before it becomes a file name.
    const climb_argv: []const []const u8 = if (is_win)
        &.{ "exec", "..\\server", "--", "cmd", "/c", "exit", "0" }
    else
        &.{ "exec", "../server", "--", "/bin/sh", "-c", "exit 0" };
    const climb = try testkit.runExe(arena, &d, climb_argv, .{});
    try testing.expectEqual(@as(u8, 2), climb.code);
    const bad_id = if (is_win) "'..\\server' isn't an agent id" else "'../server' isn't an agent id";
    try testing.expect(std.mem.find(u8, climb.err, bad_id) != null);
    try testing.expectEqualStrings(info, try d.read(arena, "data/server.json"));
}

test "exec reports a status whose low byte is 0" {
    var ts: testkit.TestServer = undefined;
    try ts.start();
    defer ts.stop();
    try ts.world();
    var d = try testkit.ExeDir.init();
    defer d.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    {
        var data = try d.tmp.dir.openDir(rt.io(), "data", .{});
        defer data.close(rt.io());
        try ts.writeServerJson(data);
    }
    // The launch file the launch-file sink would have written.
    const token = ts.sink.token("sabaoth/fix-auth");
    try d.tmp.dir.createDirPath(rt.io(), "data/launch");
    const launch = try std.fmt.allocPrint(arena, "{{\"agent\":\"sabaoth/fix-auth\",\"token\":\"{s}\",\"role\":\"familiar\",\"kind\":\"claude\"}}", .{token});
    try d.tmp.dir.writeFile(rt.io(), .{ .sub_path = "data/launch/sabaoth~fix-auth.json", .data = launch });

    if (is_win) {
        // The child sees its identity, and exits with 256, whose low byte is 0.
        const script = "if \"%PLEROMA_AGENT%%PLEROMA_ROLE%\"==\"sabaoth/fix-authfamiliar\" (exit 256) else (exit 9)";
        try d.tmp.dir.writeFile(rt.io(), .{ .sub_path = "child.cmd", .data = script });
        const child = try std.fs.path.join(arena, &.{ d.root, "child.cmd" });
        const r = try testkit.runExe(arena, &d, &.{ "exec", "sabaoth/fix-auth", "--", "cmd", "/c", child }, .{});
        try testing.expectEqual(@as(u8, 1), r.code);
        try testing.expect(ts.mlog.contains("sabaoth/fix-auth exited with code 256"));
    } else {
        // POSIX exit codes are 8-bit; verify identity and non-zero exit report.
        const script = "if [ \"$PLEROMA_AGENT$PLEROMA_ROLE\" = \"sabaoth/fix-authfamiliar\" ]; then exit 42; else exit 9; fi";
        const r = try testkit.runExe(arena, &d, &.{ "exec", "sabaoth/fix-auth", "--", "/bin/sh", "-c", script }, .{});
        try testing.expectEqual(@as(u8, 42), r.code);
        try testing.expect(ts.mlog.contains("sabaoth/fix-auth exited with code 42"));
    }
    try testing.expect(!d.exists("data/launch/sabaoth~fix-auth.json"));
}

test "exec --env before the id: exec and the child use that data folder, identity set last" {
    var ts: testkit.TestServer = undefined;
    try ts.start();
    defer ts.stop();
    try ts.world();
    var d = try testkit.ExeDir.init();
    defer d.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The inherited PLEROMA_DATA (d's data) has no server and no launch file. The right
    // folder is other, named only by --env, the way a Rex tab gets it.
    try d.tmp.dir.createDirPath(rt.io(), "other/launch");
    {
        var other = try d.tmp.dir.openDir(rt.io(), "other", .{});
        defer other.close(rt.io());
        try ts.writeServerJson(other);
    }
    const token = ts.sink.token("sabaoth/fix-auth");
    const launch = try std.fmt.allocPrint(arena, "{{\"agent\":\"sabaoth/fix-auth\",\"token\":\"{s}\",\"role\":\"familiar\",\"kind\":\"claude\"}}", .{token});
    try d.tmp.dir.writeFile(rt.io(), .{ .sub_path = "other/launch/sabaoth~fix-auth.json", .data = launch });
    const other_dir = try std.fs.path.join(arena, &.{ d.root, "other" });
    const data_arg = try std.fmt.allocPrint(arena, "PLEROMA_DATA={s}", .{other_dir});

    if (is_win) {
        const script = try std.fmt.allocPrint(arena, "if \"%PLEROMA_DATA%#%PLEROMA_AGENT%#%PLEROMA_ROLE%#%PLEROMA_TOKEN%\"==\"{s}#sabaoth/fix-auth#familiar#{s}\" (exit 256) else (exit 9)", .{ other_dir, token });
        try d.tmp.dir.writeFile(rt.io(), .{ .sub_path = "child.cmd", .data = script });
        const child = try std.fs.path.join(arena, &.{ d.root, "child.cmd" });
        const r = try testkit.runExe(arena, &d, &.{ "exec", "--env", data_arg, "--env", "PLEROMA_AGENT=evil", "--env", "PLEROMA_ROLE=archon", "--env", "PLEROMA_TOKEN=x", "sabaoth/fix-auth", "--", "cmd", "/c", child }, .{});
        try testing.expectEqual(@as(u8, 1), r.code);
        try testing.expect(ts.mlog.contains("sabaoth/fix-auth exited with code 256"));
    } else {
        const script = try std.fmt.allocPrint(arena, "if [ \"$PLEROMA_DATA#$PLEROMA_AGENT#$PLEROMA_ROLE#$PLEROMA_TOKEN\" = \"{s}#sabaoth/fix-auth#familiar#{s}\" ]; then exit 42; else exit 9; fi", .{ other_dir, token });
        const r = try testkit.runExe(arena, &d, &.{ "exec", "--env", data_arg, "--env", "PLEROMA_AGENT=evil", "--env", "PLEROMA_ROLE=archon", "--env", "PLEROMA_TOKEN=x", "sabaoth/fix-auth", "--", "/bin/sh", "-c", script }, .{});
        try testing.expectEqual(@as(u8, 42), r.code);
        try testing.expect(ts.mlog.contains("sabaoth/fix-auth exited with code 42"));
    }
    try testing.expect(!d.exists("other/launch/sabaoth~fix-auth.json"));

    // A bad pair is a usage error.
    const bad_argv: []const []const u8 = if (is_win)
        &.{ "exec", "--env", "nope", "sabaoth/fix-auth", "--", "cmd", "/c", "exit", "0" }
    else
        &.{ "exec", "--env", "nope", "sabaoth/fix-auth", "--", "/bin/sh", "-c", "exit 0" };
    const bad = try testkit.runExe(arena, &d, bad_argv, .{});
    try testing.expectEqual(@as(u8, 2), bad.code);
}

test "runInJob returns the full status and passes the environment" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var st = std.heap.ArenaAllocator.init(testing.allocator);
    defer st.deinit();
    const a = st.allocator();
    const root = try tmp.dir.realPathFileAlloc(rt.io(), ".", a);
    const out_path = try std.fs.path.join(a, &.{ root, "seen.txt" });

    const status = if (is_win) blk: {
        const line = try std.fmt.allocPrint(a, "echo %PLEROMA_DATA%>{s}& exit 3", .{out_path});
        break :blk try exec.runInJob(testing.allocator, &.{.{ .key = "PLEROMA_DATA", .value = "X" }}, &.{ "cmd", "/c", line });
    } else blk: {
        const line = try std.fmt.allocPrint(a, "printf '%s' \"$PLEROMA_DATA\" > \"{s}\"; exit 3", .{out_path});
        break :blk try exec.runInJob(testing.allocator, &.{.{ .key = "PLEROMA_DATA", .value = "X" }}, &.{ "/bin/sh", "-c", line });
    };
    try testing.expectEqual(@as(u32, 3), status);
    const seen = try tmp.dir.readFileAlloc(rt.io(), "seen.txt", a, .limited(100));
    try testing.expectEqualStrings("X", std.mem.trim(u8, seen, " \r\n"));
}
