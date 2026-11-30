//! Tests for proc/job.zig: a kill-on-close Job (Win32 Job object on Windows,
//! POSIX process group on macOS/POSIX) (call 17).

const std = @import("std");
const builtin = @import("builtin");
const platform = @import("../platform.zig");
const Job = @import("job.zig").Job;

const testing = std.testing;
const io = testing.io;

const win32 = struct {
    const win = std.os.windows;
    extern "kernel32" fn WaitForSingleObject(handle: win.HANDLE, ms: win.DWORD) callconv(.winapi) win.DWORD;
};

test "closing the job kills its process" {
    if (builtin.os.tag == .windows) {
        var child = try std.process.spawn(io, .{
            .argv = &.{ "ping", "-n", "30", "127.0.0.1" },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        defer child.kill(io);
        var job = try Job.create();
        var closed = false;
        defer if (!closed) job.close();
        try job.assign(child.id.?);
        // Still running while the job is open.
        try testing.expectEqual(@as(std.os.windows.DWORD, 0x102), win32.WaitForSingleObject(child.id.?, 200)); // WAIT_TIMEOUT
        job.close();
        closed = true;
        try testing.expectEqual(@as(std.os.windows.DWORD, 0), win32.WaitForSingleObject(child.id.?, 3000)); // WAIT_OBJECT_0
        _ = try child.wait(io);
    } else {
        var child = try std.process.spawn(io, .{
            .argv = &.{ "/bin/sleep", "30" },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        defer child.kill(io);
        var job = try Job.create();
        var closed = false;
        defer if (!closed) job.close();
        const pid: u32 = @intCast(child.id.?);
        try job.assign(child.id.?);
        io.sleep(.fromMilliseconds(100), .awake) catch {};
        try testing.expect(platform.processAlive(pid));
        job.close();
        closed = true;
        _ = try child.wait(io);
        try testing.expect(!platform.processAlive(pid));
    }
}
