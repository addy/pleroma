//! Cross-platform OS primitives shared across Pleroma: process identity, signal handling,
//! liveness checks, termination, and OS-native executable names.

const std = @import("std");
const builtin = @import("builtin");

pub const is_windows = builtin.os.tag == .windows;
pub const is_macos = builtin.os.tag == .macos;
pub const exe_suffix = if (is_windows) ".exe" else "";
pub const pleroma_exe_name = "pleroma" ++ exe_suffix;
pub const ui_exe_name = "pleroma-ui" ++ exe_suffix;

pub const ProcessIdentity = struct {
    image: []const u8,
    created_ms: i64,
};

/// Current process id.
pub fn currentPid() u32 {
    if (is_windows) return std.os.windows.GetCurrentProcessId();
    return @intCast(std.c.getpid());
}

/// Home directory from the environment: USERPROFILE on Windows, HOME on POSIX.
/// Returns null when unset or empty.
pub fn homeDir(env: *const std.process.Environ.Map) ?[]const u8 {
    const key = if (is_windows) "USERPROFILE" else "HOME";
    const v = env.get(key) orelse return null;
    return if (v.len == 0) null else v;
}

/// On POSIX, ignores SIGPIPE process-wide so writing to a closed socket or pipe returns
/// EPIPE instead of killing the process. Child processes must restore SIGPIPE to SIG_DFL
/// before exec (see restoreSigpipeDefault / POSIX_SPAWN_SETSIGDEF).
pub fn ignoreSigpipe() void {
    if (is_windows) return;
    var act: std.c.Sigaction = .{
        .handler = .{ .handler = std.c.SIG.IGN },
        .mask = emptySigset(),
        .flags = 0,
    };
    _ = std.c.sigaction(.PIPE, &act, null);
}

/// On POSIX, restores SIGPIPE to its default disposition (for child processes before exec).
pub fn restoreSigpipeDefault() void {
    if (is_windows) return;
    var act: std.c.Sigaction = .{
        .handler = .{ .handler = std.c.SIG.DFL },
        .mask = emptySigset(),
        .flags = 0,
    };
    _ = std.c.sigaction(.PIPE, &act, null);
}

/// Registers Ctrl+C / Ctrl+Break (Windows) or SIGINT / SIGTERM (POSIX) to set `flag` to true.
pub fn installStopSignals(flag: *std.atomic.Value(bool)) void {
    stop_flag.store(flag, .release);
    if (is_windows) {
        // A handler routine, not SetConsoleCtrlHandler(null, TRUE), so children still get Ctrl+C.
        _ = win32.SetConsoleCtrlHandler(&win32.onConsoleCtrl, .TRUE);
    } else {
        var act: std.c.Sigaction = .{
            .handler = .{ .handler = &posixOnStopSignal },
            .mask = emptySigset(),
            .flags = 0,
        };
        _ = std.c.sigaction(.INT, &act, null);
        _ = std.c.sigaction(.TERM, &act, null);
    }
}

/// Whether the process with `pid` is currently alive.
pub fn processAlive(pid: u32) bool {
    if (pid == 0) return false;
    if (is_windows) {
        const h = win32.OpenProcess(win32.SYNCHRONIZE, 0, pid) orelse return false;
        defer _ = win32.CloseHandle(h);
        return win32.WaitForSingleObject(h, 0) == win32.WAIT_TIMEOUT;
    } else {
        const p = std.math.cast(std.c.pid_t, pid) orelse return false;
        const rc = std.c.kill(p, @enumFromInt(0));
        if (rc != 0) return std.c.errno(rc) == .PERM;
        if (is_macos) {
            var info: darwin_proc.ProcBsdInfo = undefined;
            const info_rc = darwin_proc.proc_pidinfo(@intCast(p), darwin_proc.PROC_PIDTBSDINFO, 0, &info, @sizeOf(darwin_proc.ProcBsdInfo));
            // On Darwin, kill(p, 0) == 0 guarantees we can query p; proc_pidinfo returns <= 0 or SZOMB for zombies.
            if (info_rc != @sizeOf(darwin_proc.ProcBsdInfo) or info.pbi_status == darwin_proc.SZOMB) return false;
        }
        return true;
    }
}

/// Image path and creation timestamp (Unix ms) of a live process, or null when dead/unavailable.
pub fn processIdentity(arena: std.mem.Allocator, pid: u32) ?ProcessIdentity {
    if (pid == 0) return null;
    if (is_windows) {
        const h = win32.OpenProcess(win32.PROCESS_QUERY_LIMITED_INFORMATION | win32.SYNCHRONIZE, 0, pid) orelse return null;
        defer _ = win32.CloseHandle(h);
        if (win32.WaitForSingleObject(h, 0) != win32.WAIT_TIMEOUT) return null;
        var wide: [1024]u16 = undefined;
        var n: u32 = wide.len;
        if (win32.QueryFullProcessImageNameW(h, 0, &wide, &n) == 0) return null;
        const image = std.unicode.utf16LeToUtf8Alloc(arena, wide[0..n]) catch return null;
        var created: win32.FILETIME = undefined;
        var exited: win32.FILETIME = undefined;
        var kernel: win32.FILETIME = undefined;
        var user: win32.FILETIME = undefined;
        if (win32.GetProcessTimes(h, &created, &exited, &kernel, &user) == 0) return null;
        const ticks = (@as(u64, created.high) << 32) | created.low;
        return .{ .image = image, .created_ms = unixMsFromFiletime(ticks) };
    } else if (is_macos) {
        const p = std.math.cast(c_int, pid) orelse return null;
        var info: darwin_proc.ProcBsdInfo = undefined;
        const info_rc = darwin_proc.proc_pidinfo(p, darwin_proc.PROC_PIDTBSDINFO, 0, &info, @sizeOf(darwin_proc.ProcBsdInfo));
        if (info_rc != @sizeOf(darwin_proc.ProcBsdInfo)) return null;
        // SZOMB = 5 on Darwin: zombie is no longer alive.
        if (info.pbi_status == darwin_proc.SZOMB) return null;
        var path_buf: [darwin_proc.PROC_PIDPATHINFO_MAXSIZE]u8 = undefined;
        const path_len = darwin_proc.proc_pidpath(p, &path_buf, path_buf.len);
        if (path_len <= 0) return null;
        const image = arena.dupe(u8, path_buf[0..@intCast(path_len)]) catch return null;
        const sec = std.math.cast(i64, info.pbi_start_tvsec) orelse return null;
        const usec = std.math.cast(i64, info.pbi_start_tvusec) orelse return null;
        return .{ .image = image, .created_ms = sec * 1000 + @divFloor(usec, 1000) };
    } else {
        return null;
    }
}

/// Terminates `pid` and waits up to `timeout_ms` for it to exit. True once gone.
/// On Windows: TerminateProcess + WaitForSingleObject.
/// On POSIX: SIGTERM -> poll -> SIGKILL -> poll.
pub fn terminateAndWait(io: std.Io, pid: u32, timeout_ms: u32) bool {
    if (pid == 0) return false;
    if (is_windows) {
        const h = win32.OpenProcess(win32.PROCESS_TERMINATE | win32.SYNCHRONIZE, 0, pid) orelse return false;
        defer _ = win32.CloseHandle(h);
        _ = win32.TerminateProcess(h, 1);
        return win32.WaitForSingleObject(h, timeout_ms) == win32.WAIT_OBJECT_0;
    } else {
        const p = std.math.cast(std.c.pid_t, pid) orelse return false;
        const rc = std.c.kill(p, .TERM);
        if (rc != 0) {
            if (std.c.errno(rc) == .SRCH) return true;
            return false;
        }
        const poll_ms: u32 = 25;
        const grace_ms: u32 = if (timeout_ms > 1000) timeout_ms - 1000 else timeout_ms / 2;
        var waited: u32 = 0;
        while (waited < grace_ms) : (waited += poll_ms) {
            if (!processAlive(pid)) return true;
            io.sleep(.fromMilliseconds(poll_ms), .awake) catch {};
        }
        if (!processAlive(pid)) return true;
        const krc = std.c.kill(p, .KILL);
        if (krc != 0 and std.c.errno(krc) == .SRCH) return true;
        while (waited < timeout_ms) : (waited += poll_ms) {
            if (!processAlive(pid)) return true;
            io.sleep(.fromMilliseconds(poll_ms), .awake) catch {};
        }
        return !processAlive(pid);
    }
}

/// A Windows FILETIME (100 ns ticks since 1601-01-01 UTC) as Unix ms.
pub fn unixMsFromFiletime(ticks: u64) i64 {
    const t: i64 = @intCast(@min(ticks, std.math.maxInt(i64)));
    return @divFloor(t - 116_444_736_000_000_000, 10_000);
}

var stop_flag: std.atomic.Value(?*std.atomic.Value(bool)) = .init(null);

fn emptySigset() std.c.sigset_t {
    var set: std.c.sigset_t = undefined;
    _ = std.c.sigemptyset(&set);
    return set;
}

fn posixOnStopSignal(_: std.c.SIG) callconv(.c) void {
    if (stop_flag.load(.acquire)) |flag| {
        flag.store(true, .release);
    }
}

const win32 = struct {
    const win = std.os.windows;
    const SYNCHRONIZE: u32 = 0x00100000;
    const PROCESS_TERMINATE: u32 = 0x0001;
    const PROCESS_QUERY_LIMITED_INFORMATION: u32 = 0x1000;
    const WAIT_OBJECT_0: u32 = 0;
    const WAIT_TIMEOUT: u32 = 0x102;
    const CTRL_C_EVENT: u32 = 0;
    const CTRL_BREAK_EVENT: u32 = 1;

    const FILETIME = extern struct { low: u32, high: u32 };

    fn onConsoleCtrl(ctrl_type: win.DWORD) callconv(.winapi) win.BOOL {
        switch (ctrl_type) {
            CTRL_C_EVENT, CTRL_BREAK_EVENT => {
                if (stop_flag.load(.acquire)) |flag| flag.store(true, .release);
                return .TRUE;
            },
            else => return .FALSE,
        }
    }

    extern "kernel32" fn OpenProcess(access: u32, inherit: c_int, pid: u32) callconv(.winapi) ?win.HANDLE;
    extern "kernel32" fn WaitForSingleObject(handle: win.HANDLE, ms: u32) callconv(.winapi) u32;
    extern "kernel32" fn CloseHandle(handle: win.HANDLE) callconv(.winapi) c_int;
    extern "kernel32" fn TerminateProcess(handle: win.HANDLE, code: u32) callconv(.winapi) c_int;
    extern "kernel32" fn QueryFullProcessImageNameW(process: win.HANDLE, flags: u32, buf: [*]u16, size: *u32) callconv(.winapi) c_int;
    extern "kernel32" fn GetProcessTimes(process: win.HANDLE, created: *FILETIME, exited: *FILETIME, kernel: *FILETIME, user: *FILETIME) callconv(.winapi) c_int;
    extern "kernel32" fn SetConsoleCtrlHandler(
        handler: ?*const fn (win.DWORD) callconv(.winapi) win.BOOL,
        add: win.BOOL,
    ) callconv(.winapi) win.BOOL;
};

const darwin_proc = struct {
    const PROC_PIDTBSDINFO: c_int = 3;
    const PROC_PIDPATHINFO_MAXSIZE: u32 = 4096;
    const SZOMB: u32 = 5;

    /// Exact Darwin `<sys/proc_info.h>` `struct proc_bsdinfo` layout (136 bytes on x86_64 & arm64).
    const ProcBsdInfo = extern struct {
        pbi_flags: u32,
        pbi_status: u32,
        pbi_xstatus: u32,
        pbi_pid: u32,
        pbi_ppid: u32,
        pbi_uid: u32,
        pbi_gid: u32,
        pbi_ruid: u32,
        pbi_rgid: u32,
        pbi_svuid: u32,
        pbi_svgid: u32,
        rfu_1: u32,
        pbi_comm: [16]u8,
        pbi_name: [32]u8,
        pbi_nfiles: u32,
        pbi_pgid: u32,
        pbi_pjobc: u32,
        e_tdev: u32,
        e_tpgid: u32,
        pbi_nice: i32,
        pbi_start_tvsec: u64,
        pbi_start_tvusec: u64,
    };

    comptime {
        std.debug.assert(@sizeOf(ProcBsdInfo) == 136);
        std.debug.assert(@offsetOf(ProcBsdInfo, "pbi_start_tvsec") == 120);
        std.debug.assert(@offsetOf(ProcBsdInfo, "pbi_start_tvusec") == 128);
    }

    extern "c" fn proc_pidpath(pid: c_int, buffer: [*]u8, buffersize: u32) c_int;
    extern "c" fn proc_pidinfo(pid: c_int, flavor: c_int, arg: u64, buffer: *anyopaque, buffersize: c_int) c_int;
};
