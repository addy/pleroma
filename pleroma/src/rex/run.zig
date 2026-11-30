//! Runs rex and friends as child processes with a deadline. Runner is the seam
//! tests replace with a fake; ProcessRunner is the real one.

const std = @import("std");
const builtin = @import("builtin");
const rt = @import("../rt.zig");
const exec = @import("../exec.zig");
const Job = @import("../proc/job.zig").Job;

pub const Result = struct { code: u8, stdout: []const u8, stderr: []const u8 };
pub const RunFn = *const fn (ctx: ?*anyopaque, arena: std.mem.Allocator, argv: []const []const u8, stdin: ?[]const u8, timeout_ms: u32) anyerror!Result;
/// As RunFn, with env as the child's whole environment in place of the parent's.
pub const RunEnvFn = *const fn (ctx: ?*anyopaque, arena: std.mem.Allocator, argv: []const []const u8, stdin: ?[]const u8, timeout_ms: u32, env: *const std.process.Environ.Map) anyerror!Result;

pub const Runner = struct {
    ctx: ?*anyopaque,
    runFn: RunFn,
    /// Null for a runner that only gives children the parent's environment.
    runEnvFn: ?RunEnvFn = null,

    pub fn run(self: Runner, arena: std.mem.Allocator, argv: []const []const u8, stdin: ?[]const u8, timeout_ms: u32) !Result {
        return self.runFn(self.ctx, arena, argv, stdin, timeout_ms);
    }

    /// As run, with env as the child's whole environment. A runner without runEnvFn gives
    /// error.EnvUnsupported, so a child that needs its environment never runs without it.
    pub fn runEnv(self: Runner, arena: std.mem.Allocator, argv: []const []const u8, stdin: ?[]const u8, timeout_ms: u32, env: *const std.process.Environ.Map) !Result {
        const f = self.runEnvFn orelse return error.EnvUnsupported;
        return f(self.ctx, arena, argv, stdin, timeout_ms, env);
    }
};

/// Real processes. The parent's environment, or runEnv's; stdin from `stdin`, or NUL (/dev/null) when null;
/// stdout and stderr captured, each cut at max_output bytes (the rest is read and dropped).
/// The child runs in a kill-on-close Job (proc/job.zig), so its own children die with it.
/// A child still running at timeout_ms is killed with its Job, and the call returns error.Timeout.
/// Result.code is exec.exitCodeFor of the full exit status.
pub const ProcessRunner = struct {
    max_output: usize = 1 << 20,

    pub fn runner(self: *ProcessRunner) Runner {
        return .{ .ctx = self, .runFn = runErased, .runEnvFn = runEnvErased };
    }

    fn runErased(ctx: ?*anyopaque, arena: std.mem.Allocator, argv: []const []const u8, stdin: ?[]const u8, timeout_ms: u32) anyerror!Result {
        return runEnvErased(ctx, arena, argv, stdin, timeout_ms, rt.env());
    }

    fn runEnvErased(ctx: ?*anyopaque, arena: std.mem.Allocator, argv: []const []const u8, stdin: ?[]const u8, timeout_ms: u32, env: *const std.process.Environ.Map) anyerror!Result {
        const self: *ProcessRunner = @ptrCast(@alignCast(ctx.?));
        if (builtin.os.tag == .windows) {
            return win32.runProcess(self.max_output, arena, argv, stdin, timeout_ms, env);
        }
        return posix_impl.runProcess(self.max_output, arena, argv, stdin, timeout_ms, env);
    }
};

const gpa = std.heap.smp_allocator;

const Capture = struct {
    list: std.ArrayList(u8) = .empty,
    max: usize,
};

/// Reads to the end of the stream, keeping the first cap.max bytes and dropping the rest.
fn readTask(io: std.Io, file: std.Io.File, cap: *Capture) void {
    var buf: [8192]u8 = undefined;
    while (true) {
        const n = file.readStreaming(io, &.{&buf}) catch return;
        if (n == 0) return;
        const room = cap.max -| cap.list.items.len;
        const keep = @min(n, room);
        cap.list.appendSlice(gpa, buf[0..keep]) catch return;
    }
}

/// Writes all of bytes, then closes the pipe. A child that stops reading early is not an error.
fn writeTask(io: std.Io, file: std.Io.File, bytes: []const u8) void {
    file.writeStreamingAll(io, bytes) catch {};
    file.close(io);
}

// ---- Windows -------------------------------------------------------------------

const win32 = struct {
    const win = std.os.windows;
    const WAIT_OBJECT_0: win.DWORD = 0;
    const WAIT_TIMEOUT: win.DWORD = 0x102;

    fn runProcess(max_output: usize, arena: std.mem.Allocator, argv: []const []const u8, stdin: ?[]const u8, timeout_ms: u32, env: *const std.process.Environ.Map) !Result {
        const io = rt.io();
        var job = try Job.create();
        // Closing the Job kills whatever is still running in it.
        var job_open = true;
        defer if (job_open) job.close();
        var child = try std.process.spawn(io, .{
            .argv = argv,
            .environ_map = env,
            .stdin = if (stdin != null) .pipe else .ignore,
            .stdout = .pipe,
            .stderr = .pipe,
            .start_suspended = true,
            .create_no_window = true,
        });
        // Kills the child only if something below fails; a no-op once wait() has reaped it.
        defer child.kill(io);
        try job.assign(child.id.?);

        // The readers allocate from a thread-safe allocator, not the caller's arena.
        var out: Capture = .{ .max = max_output };
        var err: Capture = .{ .max = max_output };
        defer out.list.deinit(gpa);
        defer err.list.deinit(gpa);

        var out_task = try io.concurrent(readTask, .{ io, child.stdout.?, &out });
        var out_live = true;
        defer if (out_live) out_task.cancel(io);
        var err_task = try io.concurrent(readTask, .{ io, child.stderr.?, &err });
        var err_live = true;
        defer if (err_live) err_task.cancel(io);
        var in_task: ?std.Io.Future(void) = null;
        defer if (in_task) |*t| t.cancel(io);
        if (stdin) |bytes| {
            // The writer task owns and closes the pipe, so the child sees end of input.
            const pipe = child.stdin.?;
            child.stdin = null;
            in_task = io.concurrent(writeTask, .{ io, pipe, bytes }) catch |e| {
                pipe.close(io);
                return e;
            };
        }

        if (ResumeThread(child.thread_handle) == std.math.maxInt(win.DWORD)) return error.ResumeFailed;

        switch (WaitForSingleObject(child.id.?, timeout_ms)) {
            WAIT_OBJECT_0 => {},
            WAIT_TIMEOUT => {
                // Kill the child and everything it started, then the pipes reach their end.
                job.close();
                job_open = false;
                return error.Timeout;
            },
            else => return error.WaitFailed,
        }
        var status: win.DWORD = undefined;
        if (GetExitCodeProcess(child.id.?, &status) == .FALSE) return error.ExitCodeUnavailable;

        // Anything the child left running holds the pipes open; end it so the readers finish.
        // So rex.com must not leave a helper running that a later call needs: it dies here.
        job.close();
        job_open = false;
        out_live = false;
        err_live = false;
        out_task.await(io);
        err_task.await(io);
        if (in_task) |*t| {
            t.await(io);
            in_task = null;
        }
        _ = try child.wait(io);
        return .{
            .code = exec.exitCodeFor(status),
            .stdout = try arena.dupe(u8, out.list.items),
            .stderr = try arena.dupe(u8, err.list.items),
        };
    }

    extern "kernel32" fn ResumeThread(thread: win.HANDLE) callconv(.winapi) win.DWORD;
    extern "kernel32" fn WaitForSingleObject(handle: win.HANDLE, ms: win.DWORD) callconv(.winapi) win.DWORD;
    extern "kernel32" fn GetExitCodeProcess(process: win.HANDLE, code: *win.DWORD) callconv(.winapi) win.BOOL;
};

// ---- POSIX / macOS -------------------------------------------------------------

const posix_impl = struct {
    extern "c" fn posix_spawnattr_setsigdefault(attr: *std.c.posix_spawnattr_t, sigdefault: *const std.c.sigset_t) c_int;

    const FD_CLOEXEC: c_int = 1;

    fn makePipe() ![2]std.c.fd_t {
        var fds: [2]std.c.fd_t = undefined;
        if (std.c.pipe(&fds) != 0) return error.SystemResources;
        _ = std.c.fcntl(fds[0], std.c.F.SETFD, FD_CLOEXEC);
        _ = std.c.fcntl(fds[1], std.c.F.SETFD, FD_CLOEXEC);
        return fds;
    }

    fn resolveExe(arena: std.mem.Allocator, name: []const u8, path_env: ?[]const u8) ![:0]const u8 {
        if (name.len == 0) return error.FileNotFound;
        if (std.mem.indexOfScalar(u8, name, '/') != null) {
            return try arena.dupeSentinel(u8, name, 0);
        }
        const search = path_env orelse "/usr/bin:/bin";
        var it = std.mem.splitScalar(u8, search, ':');
        while (it.next()) |dir| {
            const base = if (dir.len == 0) "." else dir;
            const candidate = try std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ base, name }, 0);
            if (std.c.access(candidate.ptr, 1) == 0) return candidate; // X_OK = 1
        }
        return error.FileNotFound;
    }

    fn waitChildTask(pid: std.c.pid_t) error{WaitFailed}!u32 {
        var status: c_int = 0;
        while (true) {
            const rc = std.c.waitpid(pid, &status, 0);
            if (rc == pid) break;
            if (rc < 0 and std.c.errno(rc) == .INTR) continue;
            return error.WaitFailed;
        }
        const s: u32 = @bitCast(status);
        if (std.c.W.IFEXITED(s)) return std.c.W.EXITSTATUS(s);
        if (std.c.W.IFSIGNALED(s)) return 128 + @as(u32, @intFromEnum(std.c.W.TERMSIG(s)));
        return 1;
    }

    fn sleepTask(io: std.Io, ms: u32) std.Io.Cancelable!void {
        try io.sleep(.fromMilliseconds(ms), .awake);
    }

    fn runProcess(max_output: usize, arena: std.mem.Allocator, argv: []const []const u8, stdin: ?[]const u8, timeout_ms: u32, env: *const std.process.Environ.Map) !Result {
        if (argv.len == 0) return error.FileNotFound;
        const io = rt.io();

        const exe_z = try resolveExe(arena, argv[0], env.get("PATH"));
        const argv_z = try arena.allocSentinel(?[*:0]const u8, argv.len, null);
        for (argv, 0..) |arg, i| argv_z[i] = (try arena.dupeSentinel(u8, arg, 0)).ptr;

        const env_block = try env.createPosixBlock(gpa, .{});
        defer env_block.deinit(gpa);

        const out_pipe = try makePipe();
        var out_write_open = true;
        defer _ = std.c.close(out_pipe[0]);
        defer if (out_write_open) {
            _ = std.c.close(out_pipe[1]);
        };

        const err_pipe = try makePipe();
        var err_write_open = true;
        defer _ = std.c.close(err_pipe[0]);
        defer if (err_write_open) {
            _ = std.c.close(err_pipe[1]);
        };

        var in_read_fd: std.c.fd_t = -1;
        var in_write_fd: ?std.c.fd_t = null;
        if (stdin != null) {
            const p = try makePipe();
            in_read_fd = p[0];
            in_write_fd = p[1];
        } else {
            const nul_flags: std.c.O = .{ .ACCMODE = .RDONLY, .CLOEXEC = true };
            in_read_fd = while (true) {
                const rc = std.c.open("/dev/null", nul_flags);
                if (rc >= 0) break rc;
                if (std.c.errno(rc) == .INTR) continue;
                return error.SystemResources;
            };
        }
        var in_read_open = true;
        defer if (in_read_open) {
            _ = std.c.close(in_read_fd);
        };
        defer if (in_write_fd) |fd| {
            _ = std.c.close(fd);
        };

        var actions: std.c.posix_spawn_file_actions_t = undefined;
        if (std.c.posix_spawn_file_actions_init(&actions) != 0) return error.SystemResources;
        defer _ = std.c.posix_spawn_file_actions_destroy(&actions);
        if (std.c.posix_spawn_file_actions_adddup2(&actions, in_read_fd, std.c.STDIN_FILENO) != 0) return error.SystemResources;
        if (std.c.posix_spawn_file_actions_adddup2(&actions, out_pipe[1], std.c.STDOUT_FILENO) != 0) return error.SystemResources;
        if (std.c.posix_spawn_file_actions_adddup2(&actions, err_pipe[1], std.c.STDERR_FILENO) != 0) return error.SystemResources;

        var attr: std.c.posix_spawnattr_t = undefined;
        if (std.c.posix_spawnattr_init(&attr) != 0) return error.SystemResources;
        defer _ = std.c.posix_spawnattr_destroy(&attr);
        const flags: std.c.POSIX_SPAWN = .{ .SETPGROUP = true, .CLOEXEC_DEFAULT = true, .SETSIGDEF = true };
        if (std.c.posix_spawnattr_setflags(&attr, flags) != 0) return error.SystemResources;
        if (std.c.posix_spawnattr_setpgroup(&attr, 0) != 0) return error.SystemResources;
        var sigdef: std.c.sigset_t = undefined;
        _ = std.c.sigemptyset(&sigdef);
        _ = std.c.sigaddset(&sigdef, .PIPE);
        if (posix_spawnattr_setsigdefault(&attr, &sigdef) != 0) return error.SystemResources;

        var job = try Job.create();
        var job_open = true;

        var child_pid: std.c.pid_t = 0;
        const spawn_rc = std.c.posix_spawn(&child_pid, exe_z.ptr, &actions, &attr, argv_z.ptr, env_block.slice.ptr);
        if (spawn_rc != 0) {
            job.close();
            const err_code: std.c.E = @enumFromInt(@as(u16, @intCast(spawn_rc)));
            return switch (err_code) {
                .NOENT, .NOTDIR => error.FileNotFound,
                .ACCES => error.AccessDenied,
                .NOMEM => error.OutOfMemory,
                else => error.SpawnFailed,
            };
        }

        // Close child pipe ends in parent immediately so EOF works properly.
        _ = std.c.close(out_pipe[1]);
        out_write_open = false;
        _ = std.c.close(err_pipe[1]);
        err_write_open = false;
        _ = std.c.close(in_read_fd);
        in_read_open = false;

        try job.assign(child_pid);

        const out_file: std.Io.File = .{ .handle = out_pipe[0], .flags = .{ .nonblocking = false } };
        const err_file: std.Io.File = .{ .handle = err_pipe[0], .flags = .{ .nonblocking = false } };

        var out: Capture = .{ .max = max_output };
        var err: Capture = .{ .max = max_output };
        defer out.list.deinit(gpa);
        defer err.list.deinit(gpa);

        var out_task = try io.concurrent(readTask, .{ io, out_file, &out });
        var out_live = true;
        defer if (out_live) out_task.cancel(io);
        var err_task = try io.concurrent(readTask, .{ io, err_file, &err });
        var err_live = true;
        defer if (err_live) err_task.cancel(io);
        var in_task: ?std.Io.Future(void) = null;
        defer if (in_task) |*t| t.cancel(io);
        if (stdin) |bytes| {
            const fd = in_write_fd.?;
            in_write_fd = null;
            const pipe: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
            in_task = io.concurrent(writeTask, .{ io, pipe, bytes }) catch |e| {
                pipe.close(io);
                return e;
            };
        }

        // Declared after tasks so on any early return, job.close() kills the process group
        // before task cancels run, guaranteeing pipe readers hit EOF and waitpid unblocks.
        defer if (job_open) {
            job.close();
            job_open = false;
        };

        const Race = union(enum) {
            wait: error{WaitFailed}!u32,
            timer: std.Io.Cancelable!void,
        };
        var race_buf: [2]Race = undefined;
        var race: std.Io.Select(Race) = .init(io, &race_buf);
        defer race.cancelDiscard();
        try race.concurrent(.wait, waitChildTask, .{child_pid});
        try race.concurrent(.timer, sleepTask, .{ io, timeout_ms });

        const status: u32 = switch (try race.await()) {
            .wait => |res| try res,
            .timer => {
                // Kill the entire process group BEFORE race.cancelDiscard() waits on waitChildTask.
                job.close();
                job_open = false;
                return error.Timeout;
            },
        };

        // End any descendant still holding stdout/stderr open so readers finish immediately.
        job.close();
        job_open = false;
        out_live = false;
        err_live = false;
        out_task.await(io);
        err_task.await(io);
        if (in_task) |*t| {
            t.await(io);
            in_task = null;
        }
        return .{
            .code = exec.exitCodeFor(status),
            .stdout = try arena.dupe(u8, out.list.items),
            .stderr = try arena.dupe(u8, err.list.items),
        };
    }
};
