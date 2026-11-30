//! The background launcher: starts a process with no window, in its own process group,
//! outside any job (it fails closed when the child would still be in one on Windows), or, given a
//! job, inside that job, from a raw command line when one is given, and holding only its own
//! stdout/stderr file and NUL (/dev/null) as stdin.
//!
//! On Windows, std's spawn cannot set a process group, break away from a job or limit the
//! inherited handles, so this calls CreateProcessW directly.
//! On macOS/POSIX, this uses posix_spawn with POSIX_SPAWN_CLOEXEC_DEFAULT, addchdir_np,
//! adddup2, POSIX_SPAWN_SETSID (detached) or POSIX_SPAWN_SETPGROUP (in a Job), and
//! POSIX_SPAWN_SETSIGDEF to restore default SIGPIPE in the child.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Job = @import("job.zig").Job;

pub const Options = struct {
    argv: []const []const u8,
    cwd: []const u8,
    env: *const std.process.Environ.Map,
    /// Created or emptied; the child's stdout and stderr share this one handle.
    output: []const u8,
    /// The whole command line, used as given on Windows (or via /bin/sh -c on POSIX when argv is empty).
    command_line: ?[]const u8 = null,
    /// When set, the child starts inside this job instead of outside every job.
    job: ?*Job = null,
    /// Written to the output file before the child starts, so it comes first.
    header: []const u8 = "",
};

pub const Error = error{ OutOfMemory, FileNotFound, OutputUnwritable, InJob, LaunchFailed, InvalidWtf8 };

pub const Child = if (builtin.os.tag == .windows) win32.WinChild else posix_impl.PosixChild;

/// What a refused launch means: inside a job, breakaway was not allowed and the launch
/// fails closed; outside one, something else refused it.
pub fn accessDenied(in_job: bool) Error {
    return if (in_job) error.InJob else error.LaunchFailed;
}

/// Quotes argv the way the MSVC runtime parses a command line. The result is UTF-8.
pub fn commandLine(arena: Allocator, argv: []const []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (argv, 0..) |arg, i| {
        if (i != 0) try out.append(arena, ' ');
        const plain = arg.len != 0 and std.mem.indexOfAny(u8, arg, " \t\n\x0b\"") == null;
        if (plain) {
            try out.appendSlice(arena, arg);
            continue;
        }
        try out.append(arena, '"');
        var slashes: usize = 0;
        for (arg) |c| {
            if (c == '\\') {
                slashes += 1;
                continue;
            }
            if (c == '"') {
                // Backslashes before a quote are doubled, and the quote itself is escaped.
                try out.appendNTimes(arena, '\\', slashes * 2 + 1);
            } else {
                try out.appendNTimes(arena, '\\', slashes);
            }
            slashes = 0;
            try out.append(arena, c);
        }
        // Before the closing quote, trailing backslashes are doubled.
        try out.appendNTimes(arena, '\\', slashes * 2);
        try out.append(arena, '"');
    }
    return out.items;
}

pub fn start(gpa: Allocator, opts: Options) Error!Child {
    if (builtin.os.tag == .windows) return win32.start(gpa, opts);
    return posix_impl.start(gpa, opts);
}

// ---- Windows -------------------------------------------------------------------

const win32 = struct {
    const win = std.os.windows;

    const WinChild = struct {
        pid: u32,
        handle: win.HANDLE,

        /// Null while the process runs. A real exit code of 259 reads as STILL_ACTIVE, so the
        /// wait is checked first.
        pub fn exitCode(self: WinChild) ?u32 {
            if (WaitForSingleObject(self.handle, 0) != WAIT_OBJECT_0) return null;
            var code: win.DWORD = 0;
            if (GetExitCodeProcess(self.handle, &code) == .FALSE) return null;
            return code;
        }

        pub fn kill(self: WinChild) void {
            _ = TerminateProcess(self.handle, 1);
        }

        /// Closes our handle. The process runs on.
        pub fn close(self: *WinChild) void {
            _ = CloseHandle(self.handle);
            self.* = undefined;
        }
    };

    fn start(gpa: Allocator, opts: Options) Error!WinChild {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const out_path = try std.unicode.wtf8ToWtf16LeAllocZ(arena, opts.output);
        const cwd = try std.unicode.wtf8ToWtf16LeAllocZ(arena, opts.cwd);
        const cmd_utf8 = opts.command_line orelse try commandLine(arena, opts.argv);
        // CreateProcessW may write to the command line, so it is a mutable buffer.
        const cmd = try std.unicode.wtf8ToWtf16LeAllocZ(arena, cmd_utf8);
        const block = try opts.env.createWindowsBlock(gpa, .{});
        defer block.deinit(gpa);

        var sa: SECURITY_ATTRIBUTES = .{ .nLength = @sizeOf(SECURITY_ATTRIBUTES), .lpSecurityDescriptor = null, .bInheritHandle = .TRUE };

        const out = CreateFileW(out_path.ptr, GENERIC_WRITE, FILE_SHARE_ALL, &sa, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, null);
        if (out == win.INVALID_HANDLE_VALUE) return error.OutputUnwritable;
        defer _ = CloseHandle(out);
        if (opts.header.len != 0) {
            var written: win.DWORD = 0;
            if (WriteFile(out, opts.header.ptr, @intCast(opts.header.len), &written, null) == .FALSE or written != opts.header.len)
                return error.OutputUnwritable;
        }
        const nul_name = std.unicode.utf8ToUtf16LeStringLiteral("NUL");
        const nul = CreateFileW(nul_name, GENERIC_READ, FILE_SHARE_ALL, &sa, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, null);
        if (nul == win.INVALID_HANDLE_VALUE) return error.LaunchFailed;
        defer _ = CloseHandle(nul);

        // The handle array must outlive CreateProcessW: the attribute list keeps a pointer to it.
        var inherit = [2]win.HANDLE{ nul, out };
        var list_size: usize = 0;
        _ = InitializeProcThreadAttributeList(null, 1, 0, &list_size);
        const list_buf = try arena.alignedAlloc(u8, .of(usize), list_size);
        const list: *anyopaque = @ptrCast(list_buf.ptr);
        if (InitializeProcThreadAttributeList(list, 1, 0, &list_size) == .FALSE) return error.LaunchFailed;
        defer DeleteProcThreadAttributeList(list);
        if (UpdateProcThreadAttribute(list, 0, PROC_THREAD_ATTRIBUTE_HANDLE_LIST, &inherit, @sizeOf(@TypeOf(inherit)), null, null) == .FALSE)
            return error.LaunchFailed;

        var si = std.mem.zeroes(STARTUPINFOEXW);
        si.StartupInfo.cb = @sizeOf(STARTUPINFOEXW);
        si.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
        si.StartupInfo.hStdInput = nul;
        si.StartupInfo.hStdOutput = out;
        si.StartupInfo.hStdError = out;
        si.lpAttributeList = list;

        const flags: win.DWORD = CREATE_NO_WINDOW | CREATE_NEW_PROCESS_GROUP | CREATE_UNICODE_ENVIRONMENT |
            EXTENDED_STARTUPINFO_PRESENT | CREATE_SUSPENDED |
            (if (opts.job == null) CREATE_BREAKAWAY_FROM_JOB else 0);
        var pi: PROCESS_INFORMATION = undefined;
        if (CreateProcessW(null, cmd.ptr, null, null, .TRUE, flags, @ptrCast(@constCast(block.slice.ptr)), cwd.ptr, &si.StartupInfo, &pi) == .FALSE) {
            return switch (GetLastError()) {
                ERROR_FILE_NOT_FOUND, ERROR_PATH_NOT_FOUND => error.FileNotFound,
                ERROR_ACCESS_DENIED => accessDenied(inJob()),
                else => error.LaunchFailed,
            };
        }
        // A granted breakaway moves the child up the job chain only as far as the first job that
        // doesn't permit one (nested jobs), so CreateProcessW can succeed with the child still in an
        // outer job. It is checked while suspended, and one in a job (or one that can't be checked)
        // never runs.
        if (opts.job) |job| {
            job.assign(pi.hProcess) catch {
                abandon(pi);
                return error.LaunchFailed;
            };
        } else {
            var in_job: win.BOOL = .FALSE;
            const checked = IsProcessInJob(pi.hProcess, null, &in_job) != .FALSE;
            if (!checked or in_job != .FALSE) {
                abandon(pi);
                return if (checked) error.InJob else error.LaunchFailed;
            }
        }
        if (ResumeThread(pi.hThread) == RESUME_FAILED) {
            abandon(pi);
            return error.LaunchFailed;
        }
        _ = CloseHandle(pi.hThread);
        return .{ .pid = pi.dwProcessId, .handle = pi.hProcess };
    }

    /// Ends a child that was created suspended and never ran, and closes both its handles.
    fn abandon(pi: PROCESS_INFORMATION) void {
        _ = TerminateProcess(pi.hProcess, 1);
        _ = CloseHandle(pi.hThread);
        _ = CloseHandle(pi.hProcess);
    }

    fn inJob() bool {
        var result: win.BOOL = .FALSE;
        if (IsProcessInJob(GetCurrentProcess(), null, &result) == .FALSE) return false;
        return result != .FALSE;
    }

    const WAIT_OBJECT_0: win.DWORD = 0;
    const GENERIC_READ: win.DWORD = 0x80000000;
    const GENERIC_WRITE: win.DWORD = 0x40000000;
    const FILE_SHARE_ALL: win.DWORD = 0x7; // read, write, delete
    const CREATE_ALWAYS: win.DWORD = 2;
    const OPEN_EXISTING: win.DWORD = 3;
    const FILE_ATTRIBUTE_NORMAL: win.DWORD = 0x80;
    const STARTF_USESTDHANDLES: win.DWORD = 0x100;
    const CREATE_NEW_PROCESS_GROUP: win.DWORD = 0x200;
    const CREATE_UNICODE_ENVIRONMENT: win.DWORD = 0x400;
    const EXTENDED_STARTUPINFO_PRESENT: win.DWORD = 0x80000;
    const CREATE_NO_WINDOW: win.DWORD = 0x08000000;
    const CREATE_BREAKAWAY_FROM_JOB: win.DWORD = 0x01000000;
    const CREATE_SUSPENDED: win.DWORD = 0x4;
    const RESUME_FAILED: win.DWORD = 0xFFFFFFFF;
    const PROC_THREAD_ATTRIBUTE_HANDLE_LIST: usize = 0x00020002;
    const ERROR_FILE_NOT_FOUND: win.DWORD = 2;
    const ERROR_PATH_NOT_FOUND: win.DWORD = 3;
    const ERROR_ACCESS_DENIED: win.DWORD = 5;

    const SECURITY_ATTRIBUTES = extern struct {
        nLength: win.DWORD,
        lpSecurityDescriptor: ?*anyopaque,
        bInheritHandle: win.BOOL,
    };

    const STARTUPINFOW = extern struct {
        cb: win.DWORD,
        lpReserved: ?[*:0]u16,
        lpDesktop: ?[*:0]u16,
        lpTitle: ?[*:0]u16,
        dwX: win.DWORD,
        dwY: win.DWORD,
        dwXSize: win.DWORD,
        dwYSize: win.DWORD,
        dwXCountChars: win.DWORD,
        dwYCountChars: win.DWORD,
        dwFillAttribute: win.DWORD,
        dwFlags: win.DWORD,
        wShowWindow: u16,
        cbReserved2: u16,
        lpReserved2: ?*u8,
        hStdInput: ?win.HANDLE,
        hStdOutput: ?win.HANDLE,
        hStdError: ?win.HANDLE,
    };

    const STARTUPINFOEXW = extern struct {
        StartupInfo: STARTUPINFOW,
        lpAttributeList: ?*anyopaque,
    };

    const PROCESS_INFORMATION = extern struct {
        hProcess: win.HANDLE,
        hThread: win.HANDLE,
        dwProcessId: win.DWORD,
        dwThreadId: win.DWORD,
    };

    comptime {
        // The x64 Win32 layouts; CreateProcessW rejects any other size.
        if (@sizeOf(usize) == 8) {
            std.debug.assert(@sizeOf(STARTUPINFOW) == 104);
            std.debug.assert(@sizeOf(STARTUPINFOEXW) == 112);
            std.debug.assert(@sizeOf(PROCESS_INFORMATION) == 24);
        }
    }

    extern "kernel32" fn CreateFileW(name: [*:0]const u16, access: win.DWORD, share: win.DWORD, sa: ?*const SECURITY_ATTRIBUTES, disposition: win.DWORD, attrs: win.DWORD, template: ?win.HANDLE) callconv(.winapi) win.HANDLE;
    extern "kernel32" fn WriteFile(h: win.HANDLE, buf: [*]const u8, len: win.DWORD, written: ?*win.DWORD, overlapped: ?*anyopaque) callconv(.winapi) win.BOOL;
    extern "kernel32" fn CloseHandle(h: win.HANDLE) callconv(.winapi) win.BOOL;
    extern "kernel32" fn GetLastError() callconv(.winapi) win.DWORD;
    extern "kernel32" fn WaitForSingleObject(h: win.HANDLE, ms: win.DWORD) callconv(.winapi) win.DWORD;
    extern "kernel32" fn GetExitCodeProcess(h: win.HANDLE, code: *win.DWORD) callconv(.winapi) win.BOOL;
    extern "kernel32" fn TerminateProcess(h: win.HANDLE, code: win.UINT) callconv(.winapi) win.BOOL;
    extern "kernel32" fn GetCurrentProcess() callconv(.winapi) win.HANDLE;
    extern "kernel32" fn IsProcessInJob(process: win.HANDLE, job: ?win.HANDLE, result: *win.BOOL) callconv(.winapi) win.BOOL;
    extern "kernel32" fn ResumeThread(thread: win.HANDLE) callconv(.winapi) win.DWORD;
    extern "kernel32" fn InitializeProcThreadAttributeList(list: ?*anyopaque, count: win.DWORD, flags: win.DWORD, size: *usize) callconv(.winapi) win.BOOL;
    extern "kernel32" fn UpdateProcThreadAttribute(list: *anyopaque, flags: win.DWORD, attribute: usize, value: *anyopaque, size: usize, previous: ?*anyopaque, return_size: ?*usize) callconv(.winapi) win.BOOL;
    extern "kernel32" fn DeleteProcThreadAttributeList(list: *anyopaque) callconv(.winapi) void;
    extern "kernel32" fn CreateProcessW(app: ?[*:0]const u16, cmd: [*:0]u16, pa: ?*const SECURITY_ATTRIBUTES, ta: ?*const SECURITY_ATTRIBUTES, inherit: win.BOOL, flags: win.DWORD, env: ?*anyopaque, cwd: ?[*:0]const u16, si: *STARTUPINFOW, pi: *PROCESS_INFORMATION) callconv(.winapi) win.BOOL;
};

// ---- POSIX / macOS -------------------------------------------------------------

const posix_impl = struct {
    const State = struct {
        gpa: Allocator,
        pid: std.c.pid_t,
        in_job: bool,
        reaped: std.atomic.Value(bool) = .init(false),
        exit_code: std.atomic.Value(u32) = .init(0),
    };

    const PosixChild = struct {
        pid: u32,
        state: *State,

        /// Null while the process runs. Reaps once via waitpid(WNOHANG) and caches the result.
        pub fn exitCode(self: PosixChild) ?u32 {
            if (self.state.reaped.load(.acquire)) return self.state.exit_code.load(.acquire);
            var status: c_int = 0;
            const rc = std.c.waitpid(self.state.pid, &status, std.c.W.NOHANG);
            if (rc == 0) return null;
            if (rc == self.state.pid) {
                const code = decodeStatus(status);
                self.state.exit_code.store(code, .release);
                self.state.reaped.store(true, .release);
                return code;
            }
            if (self.state.reaped.load(.acquire)) return self.state.exit_code.load(.acquire);
            return null;
        }

        pub fn kill(self: PosixChild) void {
            if (self.state.reaped.load(.acquire)) return;
            // Both SETSID and SETPGROUP make the child leader of its own process group.
            if (std.c.kill(-self.state.pid, .KILL) != 0) {
                _ = std.c.kill(self.state.pid, .KILL);
            }
        }

        /// Frees our handle. For a detached child (job == null), the child runs on.
        /// For a job-managed child, ensures it is killed and reaped so no zombie leaks.
        pub fn close(self: *PosixChild) void {
            if (self.state.in_job and !self.state.reaped.load(.acquire)) {
                self.kill();
                var status: c_int = 0;
                while (true) {
                    const rc = std.c.waitpid(self.state.pid, &status, 0);
                    if (rc == self.state.pid) {
                        self.state.exit_code.store(decodeStatus(status), .release);
                        self.state.reaped.store(true, .release);
                        break;
                    }
                    if (rc < 0 and std.c.errno(rc) == .INTR) continue;
                    break;
                }
            }
            self.state.gpa.destroy(self.state);
            self.* = undefined;
        }
    };

    fn decodeStatus(status: c_int) u32 {
        const s: u32 = @bitCast(status);
        if (std.c.W.IFEXITED(s)) return std.c.W.EXITSTATUS(s);
        if (std.c.W.IFSIGNALED(s)) return 128 + @as(u32, @intFromEnum(std.c.W.TERMSIG(s)));
        return 1;
    }

    fn resolveExe(arena: Allocator, name: []const u8, path_env: ?[]const u8) Error![:0]const u8 {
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

    fn writeAllFd(fd: std.c.fd_t, bytes: []const u8) bool {
        var off: usize = 0;
        while (off < bytes.len) {
            const rc = std.c.write(fd, bytes[off..].ptr, bytes.len - off);
            if (rc > 0) {
                off += @intCast(rc);
                continue;
            }
            if (rc < 0 and std.c.errno(rc) == .INTR) continue;
            return false;
        }
        return true;
    }

    extern "c" fn posix_spawnattr_setsigdefault(attr: *std.c.posix_spawnattr_t, sigdefault: *const std.c.sigset_t) c_int;

    fn start(gpa: Allocator, opts: Options) Error!PosixChild {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const sh_argv = [_][]const u8{ "/bin/sh", "-c", opts.command_line orelse "" };
        const argv: []const []const u8 = if (opts.argv.len != 0)
            opts.argv
        else if (opts.command_line != null)
            &sh_argv
        else
            return error.LaunchFailed;

        const exe_z = try resolveExe(arena, argv[0], opts.env.get("PATH"));
        const out_z = try arena.dupeSentinel(u8, opts.output, 0);
        const cwd_z = try arena.dupeSentinel(u8, opts.cwd, 0);

        const argv_z = try arena.allocSentinel(?[*:0]const u8, argv.len, null);
        for (argv, 0..) |arg, i| {
            argv_z[i] = (try arena.dupeSentinel(u8, arg, 0)).ptr;
        }

        const env_block = try opts.env.createPosixBlock(gpa, .{});
        defer env_block.deinit(gpa);

        const out_flags: std.c.O = .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true };
        const out_fd = while (true) {
            const rc = std.c.open(out_z.ptr, out_flags, @as(c_uint, 0o644));
            if (rc >= 0) break rc;
            if (std.c.errno(rc) == .INTR) continue;
            return error.OutputUnwritable;
        };
        defer _ = std.c.close(out_fd);
        if (opts.header.len != 0 and !writeAllFd(out_fd, opts.header)) return error.OutputUnwritable;

        const nul_flags: std.c.O = .{ .ACCMODE = .RDONLY, .CLOEXEC = true };
        const null_fd = while (true) {
            const rc = std.c.open("/dev/null", nul_flags);
            if (rc >= 0) break rc;
            if (std.c.errno(rc) == .INTR) continue;
            return error.LaunchFailed;
        };
        defer _ = std.c.close(null_fd);

        var actions: std.c.posix_spawn_file_actions_t = undefined;
        if (std.c.posix_spawn_file_actions_init(&actions) != 0) return error.LaunchFailed;
        defer _ = std.c.posix_spawn_file_actions_destroy(&actions);

        if (builtin.os.tag.isDarwin()) {
            if (std.c.posix_spawn_file_actions_addchdir_np(&actions, cwd_z.ptr) != 0) return error.LaunchFailed;
        }
        if (std.c.posix_spawn_file_actions_adddup2(&actions, null_fd, std.c.STDIN_FILENO) != 0) return error.LaunchFailed;
        if (std.c.posix_spawn_file_actions_adddup2(&actions, out_fd, std.c.STDOUT_FILENO) != 0) return error.LaunchFailed;
        if (std.c.posix_spawn_file_actions_adddup2(&actions, out_fd, std.c.STDERR_FILENO) != 0) return error.LaunchFailed;

        var attr: std.c.posix_spawnattr_t = undefined;
        if (std.c.posix_spawnattr_init(&attr) != 0) return error.LaunchFailed;
        defer _ = std.c.posix_spawnattr_destroy(&attr);

        var flags: std.c.POSIX_SPAWN = .{
            .SETSIGDEF = true,
            .CLOEXEC_DEFAULT = true,
            .SETPGROUP = opts.job != null,
            .SETSID = opts.job == null,
        };
        _ = &flags;
        if (std.c.posix_spawnattr_setflags(&attr, flags) != 0) return error.LaunchFailed;
        if (opts.job != null) {
            if (std.c.posix_spawnattr_setpgroup(&attr, 0) != 0) return error.LaunchFailed;
        }
        var sigdef: std.c.sigset_t = undefined;
        _ = std.c.sigemptyset(&sigdef);
        _ = std.c.sigaddset(&sigdef, .PIPE);
        if (posix_spawnattr_setsigdefault(&attr, &sigdef) != 0) return error.LaunchFailed;

        var child_pid: std.c.pid_t = 0;
        const spawn_rc = std.c.posix_spawn(&child_pid, exe_z.ptr, &actions, &attr, argv_z.ptr, env_block.slice.ptr);
        if (spawn_rc != 0) {
            const err_code: std.c.E = @enumFromInt(@as(u16, @intCast(spawn_rc)));
            return switch (err_code) {
                .NOENT, .NOTDIR => error.FileNotFound,
                .NOMEM => error.OutOfMemory,
                else => error.LaunchFailed,
            };
        }

        if (opts.job) |job| {
            job.assign(child_pid) catch {
                _ = std.c.kill(-child_pid, .KILL);
                var st: c_int = 0;
                _ = std.c.waitpid(child_pid, &st, 0);
                return error.LaunchFailed;
            };
        }

        const state = gpa.create(State) catch {
            if (opts.job != null) {
                _ = std.c.kill(-child_pid, .KILL);
                var st: c_int = 0;
                _ = std.c.waitpid(child_pid, &st, 0);
            }
            return error.OutOfMemory;
        };
        state.* = .{
            .gpa = gpa,
            .pid = child_pid,
            .in_job = opts.job != null,
        };
        return .{ .pid = @intCast(child_pid), .state = state };
    }
};
