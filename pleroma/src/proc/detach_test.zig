//! Tests for proc/detach.zig: the background launcher. Children are short cmd.exe/ping.exe
//! (Windows) or /bin/sh + /bin/sleep (POSIX) processes, and every test waits for its child
//! (or kills it) before it returns.

const std = @import("std");
const builtin = @import("builtin");
const platform = @import("../platform.zig");
const detach = @import("detach.zig");
const rt = @import("../rt.zig");
const Job = @import("job.zig").Job;

const testing = std.testing;
const io = testing.io;

const win32 = struct {
    const win = std.os.windows;
    const synchronize: win.DWORD = 0x00100000;
    const job_object_basic_process_id_list: c_int = 3;
    const SecurityAttributes = extern struct {
        nLength: win.DWORD,
        lpSecurityDescriptor: ?*anyopaque,
        bInheritHandle: win.BOOL,
    };
    extern "kernel32" fn CreatePipe(read: *win.HANDLE, write: *win.HANDLE, attrs: ?*const SecurityAttributes, size: win.DWORD) callconv(.winapi) win.BOOL;
    extern "kernel32" fn ReadFile(file: win.HANDLE, buf: [*]u8, len: win.DWORD, got: ?*win.DWORD, overlapped: ?*anyopaque) callconv(.winapi) win.BOOL;
    extern "kernel32" fn CloseHandle(h: win.HANDLE) callconv(.winapi) win.BOOL;
    extern "kernel32" fn GetLastError() callconv(.winapi) win.DWORD;
    extern "kernel32" fn IsProcessInJob(process: win.HANDLE, job: ?win.HANDLE, result: *win.BOOL) callconv(.winapi) win.BOOL;
    extern "kernel32" fn Sleep(ms: win.DWORD) callconv(.winapi) void;
    extern "kernel32" fn QueryInformationJobObject(job: win.HANDLE, class: c_int, info: *anyopaque, len: win.DWORD, returned: ?*win.DWORD) callconv(.winapi) win.BOOL;
    extern "kernel32" fn OpenProcess(access: win.DWORD, inherit: win.BOOL, pid: win.DWORD) callconv(.winapi) ?win.HANDLE;
    extern "kernel32" fn WaitForSingleObject(h: win.HANDLE, ms: win.DWORD) callconv(.winapi) win.DWORD;

    /// The ids of the processes now in the job, up to out.len of them.
    fn jobPids(job: Job, out: []u32) usize {
        var info: extern struct { assigned: win.DWORD, listed: win.DWORD, ids: [16]usize } = undefined;
        if (QueryInformationJobObject(job.handle, job_object_basic_process_id_list, &info, @sizeOf(@TypeOf(info)), null) == .FALSE) return 0;
        const n = @min(@as(usize, info.listed), out.len);
        for (0..n) |i| out[i] = @intCast(info.ids[i]);
        return n;
    }

    /// Whether the process is gone within timeout_ms; one that can't be opened is gone.
    fn pidGone(pid: u32, timeout_ms: u32) bool {
        const h = OpenProcess(synchronize, .FALSE, pid) orelse return true;
        defer _ = CloseHandle(h);
        return WaitForSingleObject(h, timeout_ms) == 0;
    }
};

const long_argv: []const []const u8 = if (builtin.os.tag == .windows)
    &.{ "ping.exe", "-n", "10", "127.0.0.1" }
else
    &.{ "/bin/sleep", "10" };

/// Polls until the child has an exit code, for up to timeout_ms.
fn waitExit(child: detach.Child, timeout_ms: u32) !u32 {
    var waited: u32 = 0;
    while (waited <= timeout_ms) : (waited += 20) {
        if (child.exitCode()) |code| return code;
        io.sleep(.fromMilliseconds(20), .awake) catch {};
    }
    return error.ChildDidNotEnd;
}

/// Starts a child, or skips the test when the suite itself runs in a job that refuses breakaway.
fn startOrSkip(opts: detach.Options) !detach.Child {
    return detach.start(testing.allocator, opts) catch |err| switch (err) {
        error.InJob => return error.SkipZigTest,
        else => return err,
    };
}

test "commandLine quotes like the MSVC runtime parses" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try testing.expectEqualStrings(
        "\"C:\\a b\\pleroma.exe\" serve --data \"C:\\x y\\\\\"",
        try detach.commandLine(a, &.{ "C:\\a b\\pleroma.exe", "serve", "--data", "C:\\x y\\" }),
    );
    try testing.expectEqualStrings(
        "x \"a\\\"b\" \"\"",
        try detach.commandLine(a, &.{ "x", "a\"b", "" }),
    );
    try testing.expectEqualStrings(
        "C:\\plain\\x.exe a\\b",
        try detach.commandLine(a, &.{ "C:\\plain\\x.exe", "a\\b" }),
    );
    try testing.expectEqualStrings(
        "x \"a\\\\\\\"b\" \"c\td\"",
        try detach.commandLine(a, &.{ "x", "a\\\"b", "c\td" }),
    );
}

test "a refused launch is InJob only inside a job" {
    try testing.expectEqual(error.InJob, detach.accessDenied(true));
    try testing.expectEqual(error.LaunchFailed, detach.accessDenied(false));
}

test "a missing exe is FileNotFound" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    const out = try std.fs.path.join(testing.allocator, &.{ root, "out.txt" });
    defer testing.allocator.free(out);
    const missing = if (builtin.os.tag == .windows) "C:\\pleroma-test-missing\\nope.exe" else "/pleroma-test-missing/nope";
    try testing.expectError(error.FileNotFound, detach.start(testing.allocator, .{
        .argv = &.{missing},
        .cwd = root,
        .env = rt.env(),
        .output = out,
    }));
}

test "start sends stdout and stderr to one emptied file, in cwd, with the given environment" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "out.txt", .data = "stale" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    const out = try std.fs.path.join(testing.allocator, &.{ root, "out.txt" });
    defer testing.allocator.free(out);

    var env = try rt.env().clone(testing.allocator);
    defer env.deinit();
    try env.put("DETACH_TEST", "detach-ok");

    const argv: []const []const u8 = if (builtin.os.tag == .windows)
        &.{ "cmd.exe", "/d", "/c", "echo", "out&", "echo", "err", "1>&2&", "cd&", "echo", "%DETACH_TEST%" }
    else
        &.{ "/bin/sh", "-c", "echo out; echo err >&2; pwd; echo \"$DETACH_TEST\"" };

    var child = try startOrSkip(.{
        .argv = argv,
        .cwd = root,
        .env = &env,
        .output = out,
    });
    defer child.close();
    try testing.expectEqual(@as(u32, 0), try waitExit(child, 10_000));

    const text = try tmp.dir.readFileAlloc(io, "out.txt", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "out") != null);
    try testing.expect(std.mem.indexOf(u8, text, "err") != null);
    const lower_text = try std.ascii.allocLowerString(testing.allocator, text);
    defer testing.allocator.free(lower_text);
    const lower_root = try std.ascii.allocLowerString(testing.allocator, root);
    defer testing.allocator.free(lower_root);
    try testing.expect(std.mem.indexOf(u8, lower_text, lower_root) != null);
    try testing.expect(std.mem.indexOf(u8, text, "detach-ok") != null);
    try testing.expect(std.mem.indexOf(u8, text, "stale") == null);
}

/// Starts the long-running child into a tmpDir file; the caller kills and waits.
fn startLong(tmp: *testing.TmpDir, env: *const std.process.Environ.Map) !detach.Child {
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    const out = try std.fs.path.join(testing.allocator, &.{ root, "long.txt" });
    defer testing.allocator.free(out);
    return startOrSkip(.{ .argv = long_argv, .cwd = root, .env = env, .output = out });
}

test "the child inherits none of the caller's handles" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    if (builtin.os.tag == .windows) {
        const win = std.os.windows;
        const attrs: win32.SecurityAttributes = .{ .nLength = @sizeOf(win32.SecurityAttributes), .lpSecurityDescriptor = null, .bInheritHandle = .TRUE };
        var read_end: win.HANDLE = undefined;
        var write_end: win.HANDLE = undefined;
        try testing.expect(win32.CreatePipe(&read_end, &write_end, &attrs, 0) != .FALSE);
        defer _ = win32.CloseHandle(read_end);
        var write_open = true;
        defer if (write_open) {
            _ = win32.CloseHandle(write_end);
        };

        var child = try startLong(&tmp, rt.env());
        defer child.close();
        errdefer {
            child.kill();
            _ = waitExit(child, 10_000) catch {};
        }
        _ = win32.CloseHandle(write_end);
        write_open = false;

        // No holder of the write end is left, so the read ends at once with a broken pipe.
        var buf: [16]u8 = undefined;
        var got: win.DWORD = 0;
        const ok = win32.ReadFile(read_end, &buf, buf.len, &got, null);
        try testing.expect(ok == .FALSE);
        try testing.expectEqual(@as(win.DWORD, 109), win32.GetLastError()); // ERROR_BROKEN_PIPE
        try testing.expectEqual(@as(?u32, null), child.exitCode());

        child.kill();
        _ = try waitExit(child, 10_000);
    } else {
        var fds: [2]std.c.fd_t = undefined;
        try testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
        defer _ = std.c.close(fds[0]);
        var write_open = true;
        defer if (write_open) {
            _ = std.c.close(fds[1]);
        };

        var child = try startLong(&tmp, rt.env());
        defer child.close();
        errdefer {
            child.kill();
            _ = waitExit(child, 10_000) catch {};
        }
        _ = std.c.close(fds[1]);
        write_open = false;

        // POSIX_SPAWN_CLOEXEC_DEFAULT closed fds[1] in the child, so read hits EOF immediately.
        var buf: [16]u8 = undefined;
        const n = std.c.read(fds[0], &buf, buf.len);
        try testing.expectEqual(@as(isize, 0), n);
        try testing.expectEqual(@as(?u32, null), child.exitCode());

        child.kill();
        _ = try waitExit(child, 10_000);
    }
}

test "kill ends a running child" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var child = try startLong(&tmp, rt.env());
    defer child.close();
    errdefer {
        child.kill();
        _ = waitExit(child, 10_000) catch {};
    }
    try testing.expectEqual(@as(?u32, null), child.exitCode());
    child.kill();
    const code = try waitExit(child, 2_000);
    if (builtin.os.tag == .windows) {
        try testing.expectEqual(@as(u32, 1), code);
    } else {
        try testing.expect(code != 0);
    }
}

test "a raw command line reaches the shell as written" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    const out = try std.fs.path.join(testing.allocator, &.{ root, "out.txt" });
    defer testing.allocator.free(out);

    var job = try Job.create();
    defer job.close();
    const cmd_line = if (builtin.os.tag == .windows)
        "cmd.exe /d /s /c \"echo \"a b\" && exit /b 7\""
    else
        "echo '\"a b\"' && exit 7";
    var child = try detach.start(testing.allocator, .{
        .argv = &.{},
        .command_line = cmd_line,
        .job = &job,
        .cwd = root,
        .env = rt.env(),
        .output = out,
    });
    defer child.close();
    try testing.expectEqual(@as(u32, 7), try waitExit(child, 10_000));

    const text = try tmp.dir.readFileAlloc(io, "out.txt", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "\"a b\"") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\\\"") == null);
}

test "the header comes first in the output file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    const out = try std.fs.path.join(testing.allocator, &.{ root, "out.txt" });
    defer testing.allocator.free(out);

    var job = try Job.create();
    defer job.close();
    const header = if (builtin.os.tag == .windows) "note\r\n" else "note\n";
    const cmd_line = if (builtin.os.tag == .windows) "cmd.exe /d /s /c \"echo hi\"" else "echo hi";
    var child = try detach.start(testing.allocator, .{
        .argv = &.{},
        .command_line = cmd_line,
        .job = &job,
        .header = header,
        .cwd = root,
        .env = rt.env(),
        .output = out,
    });
    defer child.close();
    try testing.expectEqual(@as(u32, 0), try waitExit(child, 10_000));

    const text = try tmp.dir.readFileAlloc(io, "out.txt", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(text);
    try testing.expect(std.mem.startsWith(u8, text, if (builtin.os.tag == .windows) "note\r\nhi" else "note\nhi"));
}

test "with a job, the child runs in it and dies with it, children included" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    const out = try std.fs.path.join(testing.allocator, &.{ root, "out.txt" });
    defer testing.allocator.free(out);

    var job = try Job.create();
    var job_open = true;
    defer if (job_open) job.close();

    if (builtin.os.tag == .windows) {
        var child = try detach.start(testing.allocator, .{
            .argv = &.{},
            .command_line = "cmd.exe /d /s /c \"ping -n 30 127.0.0.1\"",
            .job = &job,
            .cwd = root,
            .env = rt.env(),
            .output = out,
        });
        defer child.close();
        errdefer {
            child.kill();
            _ = waitExit(child, 10_000) catch {};
        }

        var in_job: std.os.windows.BOOL = .FALSE;
        try testing.expect(win32.IsProcessInJob(child.handle, job.handle, &in_job) != .FALSE);
        try testing.expect(in_job != .FALSE);
        try testing.expectEqual(@as(?u32, null), child.exitCode());

        // Let cmd start its ping, then close the job.
        // The job's own processes (cmd, then its ping), not any PING.EXE on the machine.
        var pids: [16]u32 = undefined;
        var count: usize = 0;
        var seen: u32 = 0;
        while (seen < 5_000) : (seen += 100) {
            count = win32.jobPids(job, &pids);
            if (count >= 2) break;
            win32.Sleep(100);
        }
        try testing.expect(count >= 2); // cmd and its ping must have been seen, not given up on
        job.close();
        job_open = false;
        _ = try waitExit(child, 2_000);
        for (pids[0..count]) |pid| try testing.expect(win32.pidGone(pid, 2_000));
    } else {
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        var child = try detach.start(testing.allocator, .{
            .argv = &.{},
            .command_line = "/bin/sleep 30 & echo $! > grand.pid; wait",
            .job = &job,
            .cwd = root,
            .env = rt.env(),
            .output = out,
        });
        defer child.close();
        errdefer {
            child.kill();
            _ = waitExit(child, 10_000) catch {};
        }

        var grand_pid: u32 = 0;
        var seen: u32 = 0;
        while (seen < 5_000) : (seen += 50) {
            if (tmp.dir.readFileAlloc(io, "grand.pid", arena_state.allocator(), .limited(64))) |raw| {
                const trimmed = std.mem.trim(u8, raw, " \r\n");
                if (trimmed.len > 0) {
                    grand_pid = try std.fmt.parseInt(u32, trimmed, 10);
                    break;
                }
            } else |_| {}
            io.sleep(.fromMilliseconds(50), .awake) catch {};
        }
        try testing.expect(grand_pid != 0);
        try testing.expect(platform.processAlive(grand_pid));

        job.close();
        job_open = false;
        _ = try waitExit(child, 2_000);

        var waited: u32 = 0;
        while (waited <= 2_000 and platform.processAlive(grand_pid)) : (waited += 50) io.sleep(.fromMilliseconds(50), .awake) catch {};
        try testing.expect(!platform.processAlive(grand_pid));
    }
}
