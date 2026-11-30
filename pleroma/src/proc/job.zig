//! A kill-on-close process group: Windows Job object with JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
//! on Windows, and a tracked POSIX process group (`kill(-pgid, SIGKILL)` on close) on POSIX,
//! so killing pleroma exec or ending a verify/rex run kills the child and its descendants (call 17).
//!
//! Note on POSIX: unlike Win32 Job Objects, a grandchild that explicitly calls `setsid()`
//! escapes its parent process group.

const std = @import("std");
const builtin = @import("builtin");

pub const Job = if (builtin.os.tag == .windows) WindowsJob else PosixJob;

const WindowsJob = struct {
    const win = std.os.windows;

    handle: win.HANDLE,

    /// CreateJobObjectW plus JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE.
    pub fn create() !WindowsJob {
        const handle = CreateJobObjectW(null, null) orelse return error.CreateJobFailed;
        errdefer win.CloseHandle(handle);
        var info = std.mem.zeroes(JOBOBJECT_EXTENDED_LIMIT_INFORMATION);
        info.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
        if (SetInformationJobObject(handle, JobObjectExtendedLimitInformation, &info, @sizeOf(JOBOBJECT_EXTENDED_LIMIT_INFORMATION)) == .FALSE) {
            return error.SetJobLimitFailed;
        }
        return .{ .handle = handle };
    }

    pub fn assign(self: *WindowsJob, process: win.HANDLE) !void {
        if (AssignProcessToJobObject(self.handle, process) == .FALSE) return error.AssignToJobFailed;
    }

    /// Closing the last handle kills every process assigned to the job.
    pub fn close(self: *WindowsJob) void {
        win.CloseHandle(self.handle);
        self.* = undefined;
    }

    const JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE: win.DWORD = 0x2000;
    const JobObjectExtendedLimitInformation: c_int = 9;

    const JOBOBJECT_BASIC_LIMIT_INFORMATION = extern struct {
        PerProcessUserTimeLimit: i64,
        PerJobUserTimeLimit: i64,
        LimitFlags: win.DWORD,
        MinimumWorkingSetSize: usize,
        MaximumWorkingSetSize: usize,
        ActiveProcessLimit: win.DWORD,
        Affinity: usize,
        PriorityClass: win.DWORD,
        SchedulingClass: win.DWORD,
    };

    const IO_COUNTERS = extern struct {
        ReadOperationCount: u64,
        WriteOperationCount: u64,
        OtherOperationCount: u64,
        ReadTransferCount: u64,
        WriteTransferCount: u64,
        OtherTransferCount: u64,
    };

    const JOBOBJECT_EXTENDED_LIMIT_INFORMATION = extern struct {
        BasicLimitInformation: JOBOBJECT_BASIC_LIMIT_INFORMATION,
        IoInfo: IO_COUNTERS,
        ProcessMemoryLimit: usize,
        JobMemoryLimit: usize,
        PeakProcessMemoryUsed: usize,
        PeakJobMemoryUsed: usize,
    };

    comptime {
        // The x64 Win32 layout; SetInformationJobObject rejects any other size.
        if (@sizeOf(usize) == 8) std.debug.assert(@sizeOf(JOBOBJECT_EXTENDED_LIMIT_INFORMATION) == 144);
    }

    extern "kernel32" fn CreateJobObjectW(attributes: ?*anyopaque, name: ?[*:0]const u16) callconv(.winapi) ?win.HANDLE;
    extern "kernel32" fn SetInformationJobObject(job: win.HANDLE, class: c_int, info: *const anyopaque, len: win.DWORD) callconv(.winapi) win.BOOL;
    extern "kernel32" fn AssignProcessToJobObject(job: win.HANDLE, process: win.HANDLE) callconv(.winapi) win.BOOL;
};

const PosixJob = struct {
    pgid: ?std.posix.pid_t = null,
    fallback_pid: ?std.posix.pid_t = null,

    pub fn create() !PosixJob {
        return .{};
    }

    pub fn assign(self: *PosixJob, pid: std.posix.pid_t) !void {
        if (pid <= 0) return error.AssignToJobFailed;
        // If child is already its own process-group leader (e.g. posix_spawn with SETPGROUP),
        // or if we can move it into its own pgrp before exec, track the whole process group.
        if (getpgid(pid) == pid or std.c.setpgid(pid, pid) == 0) {
            self.pgid = pid;
            self.fallback_pid = null;
        } else {
            // Child already exec'd in the caller's process group: never signal -parent_pgid.
            self.pgid = null;
            self.fallback_pid = pid;
        }
    }

    /// Sends SIGKILL to the tracked process group (or single fallback pid).
    pub fn close(self: *PosixJob) void {
        if (self.pgid) |pgid| {
            _ = std.c.kill(-pgid, .KILL);
        } else if (self.fallback_pid) |pid| {
            _ = std.c.kill(pid, .KILL);
        }
        self.* = undefined;
    }

    extern "c" fn getpgid(pid: std.c.pid_t) std.c.pid_t;
};
