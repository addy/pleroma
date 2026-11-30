//! pleroma exec: runs a child with the parent's environment plus overrides, on the same
//! console, and exits with the child's exit code.
//!
//!   pleroma exec [--env K=V]... -- <argv...>
//!   pleroma exec [--env K=V]... <agent-id> -- <argv...>
//!
//! The second form runs a Pleroma agent: it takes the agent's launch file (call 7),
//! puts its identity in the child's environment, runs the child in a kill-on-close
//! Job (call 17), and reports the child's full exit status to the server (calls 8, 18).
//! Its --env pairs apply before the data folder is looked up, because a Rex tab gets
//! Rex's environment, not serve's: the Launcher passes PLEROMA_DATA that way. The
//! identity variables are set last, so no pair overrides them. No pair carries a token.

const std = @import("std");
const builtin = @import("builtin");
const rt = @import("rt.zig");
const paths = @import("paths.zig");
const store = @import("server/store.zig");
const client_mod = @import("client/client.zig");
const Job = @import("proc/job.zig").Job;

const Map = std.process.Environ.Map;

pub const EnvPair = struct { key: []const u8, value: []const u8 };

/// Splits "K=V" at the first '='. The value may be empty or contain '='. The key must
/// be one the OS accepts in an environment block: non-empty, no NUL, valid WTF-8 on Windows.
pub fn parseEnvArg(arg: []const u8) error{InvalidEnv}!EnvPair {
    const eq = std.mem.findScalar(u8, arg, '=') orelse return error.InvalidEnv;
    const pair: EnvPair = .{ .key = arg[0..eq], .value = arg[eq + 1 ..] };
    if (!Map.validateKeyForPut(pair.key)) return error.InvalidEnv;
    return pair;
}

/// Runs argv with the parent environment (rt.env()) plus env, later pairs winning.
/// Keys match case-insensitively on Windows, so an override replaces any spelling.
/// stdin, stdout and stderr are inherited. Returns the child's exit code. On Windows
/// that is the low byte of the process exit status, as std reports it.
pub fn run(gpa: std.mem.Allocator, env: []const EnvPair, argv: []const []const u8) !u8 {
    if (builtin.os.tag != .windows) {
        return exitCodeFor(try runInJob(gpa, env, argv));
    }
    const io = rt.io();
    var map = try rt.env().clone(gpa);
    defer map.deinit();
    for (env) |pair| {
        if (!Map.validateKeyForPut(pair.key)) return error.InvalidEnv;
        try map.put(pair.key, pair.value);
    }

    var child = try std.process.spawn(io, .{ .argv = argv, .environ_map = &map });
    // Kills the child only if wait() fails. A no-op once wait() has reaped it.
    defer child.kill(io);
    return switch (try child.wait(io)) {
        .exited => |code| code,
        // On Windows, .unknown when std could not query the exit status. A child
        // whose exit code is unknown counts as a failure.
        else => 1,
    };
}

/// The exit code for a child's 32-bit exit status: its low byte, or 1 when the low
/// byte is 0 but the status isn't, so a failure never reads as success (P0 T4-2).
pub fn exitCodeFor(status: u32) u8 {
    const low: u8 = @truncate(status);
    return if (low == 0 and status != 0) 1 else low;
}

/// pleroma exec [--env K=V]... <agent-id> -- <argv...>. Applies env to the parent
/// environment, takes the launch file from the data folder that environment names,
/// runs argv as that agent inside a Job, reports the exit to the server, and exits
/// with exitCodeFor.
pub fn runAgent(gpa: std.mem.Allocator, env: []const EnvPair, agent_id: []const u8, argv: []const []const u8) !u8 {
    const io = rt.io();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var map = try rt.env().clone(gpa);
    defer map.deinit();
    for (env) |pair| {
        if (!Map.validateKeyForPut(pair.key)) return error.InvalidEnv;
        try map.put(pair.key, pair.value);
    }
    const root = try paths.dataDir(arena, &map);

    // 1. The launch file, read and deleted.
    const launch = store.takeLaunch(arena, io, root, agent_id) catch |err| switch (err) {
        error.InvalidAgentId => {
            std.debug.print("pleroma exec: '{s}' isn't an agent id\n", .{agent_id});
            return 2;
        },
        error.FileNotFound => {
            std.debug.print("pleroma exec: no launch file for {s}\n", .{agent_id});
            return 2;
        },
        else => |e| return e,
    };

    // The identity goes last, so no --env pair overrides it.
    const pairs = try arena.alloc(EnvPair, env.len + 3);
    @memcpy(pairs[0..env.len], env);
    pairs[env.len] = .{ .key = "PLEROMA_AGENT", .value = launch.agent };
    pairs[env.len + 1] = .{ .key = "PLEROMA_TOKEN", .value = launch.token };
    pairs[env.len + 2] = .{ .key = "PLEROMA_ROLE", .value = @tagName(launch.role) };

    ignoreConsoleInterrupts();
    const status = runInJob(gpa, pairs, argv) catch |err| {
        // The launch file is gone, so report anyway: the agent becomes lost, not stuck starting.
        std.debug.print("pleroma exec: can't run {s}: {t}\n", .{ argv[0], err });
        reportExit(arena, root, launch, 1);
        return 1;
    };
    reportExit(arena, root, launch, status);
    return exitCodeFor(status);
}

/// On Windows: spawns argv suspended with the parent environment (rt.env()) plus env, later pairs
/// winning, assigns it to a kill-on-close Job before it can start anything, resumes it,
/// and waits. Returns its full exit status.
/// On POSIX: spawns argv sharing the current PTY foreground process group (so interactive TUIs
/// never freeze on SIGTTIN/SIGTTOU), restores SIGPIPE/SIGINT to SIG_DFL in the child, forwards
/// SIGTERM/SIGHUP to the child, waits with EINTR retry, and returns exit code (128+sig if signaled).
pub fn runInJob(gpa: std.mem.Allocator, env: []const EnvPair, argv: []const []const u8) !u32 {
    if (builtin.os.tag == .windows) return win32.runInJob(gpa, env, argv);
    return posix_impl.runInJob(gpa, env, argv);
}

/// POST /v1/exited as the agent, with the 2 s client bound. A failure is reported on
/// stderr and isn't fatal.
fn reportExit(arena: std.mem.Allocator, root: []const u8, launch: store.Launch, status: u32) void {
    const info = store.readServerInfo(arena, rt.io(), root) catch |err| {
        std.debug.print("pleroma exec: couldn't report the exit (code {d}): no server ({t})\n", .{ status, err });
        return;
    };
    const c: client_mod.Client = .{ .port = info.port, .identity = .{ .agent = .{ .id = launch.agent, .token = launch.token } } };
    const body = std.fmt.allocPrint(arena, "{{\"code\":{d}}}", .{status}) catch return;
    const reply = c.post(arena, "/v1/exited", body) catch |err| {
        std.debug.print("pleroma exec: couldn't report the exit (code {d}): {t}\n", .{ status, err });
        return;
    };
    if (client_mod.refusalOf(reply)) |r| {
        std.debug.print("pleroma exec: the exit report was refused ({s}): {s}\n", .{ r.code, r.message });
    } else if (reply.status != 200) {
        std.debug.print("pleroma exec: the exit report got HTTP {d}\n", .{reply.status});
    }
}

const usage =
    \\usage: pleroma exec [--env K=V]... -- <argv...>
    \\       pleroma exec [--env K=V]... <agent-id> -- <argv...>
    \\
;

pub fn cli(gpa: std.mem.Allocator, args: []const []const u8) !u8 {
    var env: std.ArrayList(EnvPair) = .empty;
    defer env.deinit(gpa);

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--")) break;
        if (std.mem.eql(u8, a, "--env") and i + 1 < args.len) {
            i += 1;
            const pair = parseEnvArg(args[i]) catch {
                std.debug.print("pleroma exec: --env needs K=V, got '{s}'\n{s}", .{ args[i], usage });
                return 2;
            };
            try env.append(gpa, pair);
            continue;
        }
        // pleroma exec [--env K=V]... <agent-id> -- <argv...>
        if (!std.mem.startsWith(u8, a, "--") and i + 2 < args.len and std.mem.eql(u8, args[i + 1], "--")) {
            return runAgent(gpa, env.items, a, args[i + 2 ..]);
        }
        std.debug.print("{s}", .{usage});
        return 2;
    }
    if (i + 1 >= args.len) {
        std.debug.print("{s}", .{usage});
        return 2;
    }

    // The child shares this console, so a Ctrl+C or Ctrl+Break reaches both. Survive
    // it and keep waiting: the child decides what the key means (an agent TUI
    // interrupts its turn rather than exiting), and exec exits when the child does.
    ignoreConsoleInterrupts();
    return run(gpa, env.items, args[i + 1 ..]);
}

/// Survives Ctrl+C (and Ctrl+Break on Windows), so this process keeps waiting for
/// a child that shares its console/PTY without causing the child to ignore Ctrl+C.
pub fn ignoreConsoleInterrupts() void {
    if (builtin.os.tag == .windows) {
        // A handler routine, not SetConsoleCtrlHandler(null, TRUE): that form sets a flag
        // the child would inherit, and then the child could not be interrupted either.
        _ = win32.SetConsoleCtrlHandler(&win32.onConsoleCtrl, .TRUE);
    } else {
        // A caught empty handler, NOT SIG_IGN: POSIX resets caught handlers to SIG_DFL
        // across execve, so Ctrl+C still reaches interactive agent TUIs (Claude, Copilot, etc.).
        var empty_mask: std.c.sigset_t = undefined;
        _ = std.c.sigemptyset(&empty_mask);
        var act: std.c.Sigaction = .{
            .handler = .{ .handler = &posix_impl.onSigInt },
            .mask = empty_mask,
            .flags = 0,
        };
        _ = std.c.sigaction(.INT, &act, null);
    }
}

const win32 = struct {
    const win = std.os.windows;
    const INFINITE: win.DWORD = 0xFFFF_FFFF;
    const WAIT_OBJECT_0: win.DWORD = 0;
    const CTRL_C_EVENT = 0;
    const CTRL_BREAK_EVENT = 1;

    fn runInJob(gpa: std.mem.Allocator, env: []const EnvPair, argv: []const []const u8) !u32 {
        const io = rt.io();
        var map = try rt.env().clone(gpa);
        defer map.deinit();
        for (env) |pair| {
            if (!Map.validateKeyForPut(pair.key)) return error.InvalidEnv;
            try map.put(pair.key, pair.value);
        }

        var job = try Job.create();
        defer job.close();
        var child = try std.process.spawn(io, .{ .argv = argv, .environ_map = &map, .start_suspended = true });
        // Kills the child only if something below fails; a no-op once wait() has reaped it.
        defer child.kill(io);
        try job.assign(child.id.?);
        if (ResumeThread(child.thread_handle) == std.math.maxInt(win.DWORD)) return error.ResumeFailed;

        if (WaitForSingleObject(child.id.?, INFINITE) != WAIT_OBJECT_0) return error.WaitFailed;
        var status: win.DWORD = undefined;
        if (GetExitCodeProcess(child.id.?, &status) == .FALSE) return error.ExitCodeUnavailable;
        _ = try child.wait(io);
        return status;
    }

    fn onConsoleCtrl(ctrl_type: win.DWORD) callconv(.winapi) win.BOOL {
        return switch (ctrl_type) {
            CTRL_C_EVENT, CTRL_BREAK_EVENT => .TRUE, // handled: do not end this process
            else => .FALSE, // close, logoff, shutdown: the default handler ends the process
        };
    }

    extern "kernel32" fn ResumeThread(thread: win.HANDLE) callconv(.winapi) win.DWORD;
    extern "kernel32" fn WaitForSingleObject(handle: win.HANDLE, ms: win.DWORD) callconv(.winapi) win.DWORD;
    extern "kernel32" fn GetExitCodeProcess(process: win.HANDLE, code: *win.DWORD) callconv(.winapi) win.BOOL;
    extern "kernel32" fn SetConsoleCtrlHandler(
        handler: ?*const fn (win.DWORD) callconv(.winapi) win.BOOL,
        add: win.BOOL,
    ) callconv(.winapi) win.BOOL;
};

const posix_impl = struct {
    var active_child: std.atomic.Value(i32) = .init(0);

    fn onSigInt(_: std.c.SIG) callconv(.c) void {}

    fn onForwardSignal(sig: std.c.SIG) callconv(.c) void {
        const pid = active_child.load(.acquire);
        if (pid > 0) _ = std.c.kill(@intCast(pid), sig);
    }

    extern "c" fn posix_spawnattr_setsigdefault(attr: *std.c.posix_spawnattr_t, sigdefault: *const std.c.sigset_t) c_int;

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

    fn runInJob(gpa: std.mem.Allocator, env: []const EnvPair, argv: []const []const u8) !u32 {
        if (argv.len == 0) return error.FileNotFound;
        var map = try rt.env().clone(gpa);
        defer map.deinit();
        for (env) |pair| {
            if (!Map.validateKeyForPut(pair.key)) return error.InvalidEnv;
            try map.put(pair.key, pair.value);
        }

        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const exe_z = try resolveExe(arena, argv[0], map.get("PATH"));
        const argv_z = try arena.allocSentinel(?[*:0]const u8, argv.len, null);
        for (argv, 0..) |arg, i| argv_z[i] = (try arena.dupeSentinel(u8, arg, 0)).ptr;

        const env_block = try map.createPosixBlock(gpa, .{});
        defer env_block.deinit(gpa);

        var attr: std.c.posix_spawnattr_t = undefined;
        if (std.c.posix_spawnattr_init(&attr) != 0) return error.SpawnFailed;
        defer _ = std.c.posix_spawnattr_destroy(&attr);

        // Keep child in the same foreground process group as the PTY (no SETPGROUP/SETSID)
        // so interactive agent TUIs never freeze with SIGTTIN/SIGTTOU.
        // Restore SIGPIPE and SIGINT to SIG_DFL in the child.
        const flags: std.c.POSIX_SPAWN = .{ .SETSIGDEF = true };
        if (std.c.posix_spawnattr_setflags(&attr, flags) != 0) return error.SpawnFailed;
        var sigdef: std.c.sigset_t = undefined;
        _ = std.c.sigemptyset(&sigdef);
        _ = std.c.sigaddset(&sigdef, .PIPE);
        _ = std.c.sigaddset(&sigdef, .INT);
        if (posix_spawnattr_setsigdefault(&attr, &sigdef) != 0) return error.SpawnFailed;

        var child_pid: std.c.pid_t = 0;
        const spawn_rc = std.c.posix_spawn(&child_pid, exe_z.ptr, null, &attr, argv_z.ptr, env_block.slice.ptr);
        if (spawn_rc != 0) {
            const err_code: std.c.E = @enumFromInt(@as(u16, @intCast(spawn_rc)));
            return switch (err_code) {
                .NOENT, .NOTDIR => error.FileNotFound,
                .ACCES => error.AccessDenied,
                .NOMEM => error.OutOfMemory,
                else => error.SpawnFailed,
            };
        }

        // Forward SIGTERM and SIGHUP to the child while we wait, restoring previous handlers after.
        active_child.store(@intCast(child_pid), .release);
        defer active_child.store(0, .release);

        var empty_mask: std.c.sigset_t = undefined;
        _ = std.c.sigemptyset(&empty_mask);
        var fwd: std.c.Sigaction = .{
            .handler = .{ .handler = &onForwardSignal },
            .mask = empty_mask,
            .flags = 0,
        };
        var prev_term: std.c.Sigaction = undefined;
        var prev_hup: std.c.Sigaction = undefined;
        const has_term = std.c.sigaction(.TERM, &fwd, &prev_term) == 0;
        const has_hup = std.c.sigaction(.HUP, &fwd, &prev_hup) == 0;
        defer {
            if (has_term) _ = std.c.sigaction(.TERM, &prev_term, null);
            if (has_hup) _ = std.c.sigaction(.HUP, &prev_hup, null);
        }

        var status: c_int = 0;
        while (true) {
            const rc = std.c.waitpid(child_pid, &status, 0);
            if (rc == child_pid) break;
            if (rc < 0 and std.c.errno(rc) == .INTR) continue;
            return error.WaitFailed;
        }
        const s: u32 = @bitCast(status);
        if (std.c.W.IFEXITED(s)) return std.c.W.EXITSTATUS(s);
        if (std.c.W.IFSIGNALED(s)) return 128 + @as(u32, @intFromEnum(std.c.W.TERMSIG(s)));
        return 1;
    }
};
