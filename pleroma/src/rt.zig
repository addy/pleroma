//! Process-wide runtime handles: the std.Io instance and the environment map.
//!
//! Zig 0.17 routes all file, pipe, clock and process work through a std.Io,
//! but the plan's signatures (cli(gpa, args), Server.serveStdio, ...) carry
//! only an allocator. main.zig calls set() once with the handles from
//! std.process.Init; code that needs them calls io() and env().
//! Under "zig build test" both fall back to the test runner's instances, so
//! tests need not call set().

const std = @import("std");
const builtin = @import("builtin");

const Map = std.process.Environ.Map;

var io_handle: ?std.Io = null;
var env_handle: ?*const Map = null;
var stdin_file: ?std.Io.File = null;
var stdout_file: ?std.Io.File = null;

/// How many times a handle's mode was queried. Tests use it to see the cache work.
pub var stdio_queries: usize = 0;

/// Called once by main before dispatch. Also queries the stdin and stdout modes once; stdin() and stdout() return that. The handles must outlive every use.
pub fn set(io_: std.Io, env_: *const Map) void {
    io_handle = io_;
    env_handle = env_;
    stdin_file = stdioFile(std.Io.File.stdin());
    stdout_file = stdioFile(std.Io.File.stdout());
}

/// The process Io. Multi-threaded (std.Io.Threaded), so io().concurrent works.
pub fn io() std.Io {
    if (io_handle) |h| return h;
    if (builtin.is_test) return std.testing.io;
    @panic("rt.io() called before rt.set()");
}

/// The environment captured at startup. Case-insensitive keys on Windows.
pub fn env() *const Map {
    if (env_handle) |h| return h;
    if (builtin.is_test) return testEnv();
    @panic("rt.env() called before rt.set()");
}

/// Test-only: forgets what set() stored.
pub fn clearForTest() void {
    comptime std.debug.assert(builtin.is_test);
    io_handle = null;
    env_handle = null;
    stdin_file = null;
    stdout_file = null;
}

/// std.Io.File.stdin() with its nonblocking flag matched to the real handle. See stdioFile.
pub fn stdin() std.Io.File {
    return stdin_file orelse stdioFile(std.Io.File.stdin());
}

/// std.Io.File.stdout() with its nonblocking flag matched to the real handle. See stdioFile.
pub fn stdout() std.Io.File {
    return stdout_file orelse stdioFile(std.Io.File.stdout());
}

/// std.Io.File.stdin()/stdout() always claim a synchronous handle. A parent
/// may hand us an overlapped pipe instead (MSYS and Cygwin pipes are), and
/// then any read or write that cannot finish at once returns STATUS_PENDING,
/// which std.Io.Threaded treats as unreachable. Asking the kernel how the
/// handle was opened lets Threaded take its asynchronous path for those.
fn stdioFile(file: std.Io.File) std.Io.File {
    if (builtin.os.tag != .windows) return file;
    stdio_queries += 1;
    const windows = std.os.windows;
    var iosb: windows.IO_STATUS_BLOCK = undefined;
    var mode: windows.FILE.MODE = undefined;
    const status = windows.ntdll.NtQueryInformationFile(file.handle, &iosb, &mode, @sizeOf(windows.FILE.MODE), .Mode);
    if (status != .SUCCESS) return file;
    var matched = file;
    matched.flags.nonblocking = mode.IO == .ASYNCHRONOUS;
    return matched;
}

var test_env: ?Map = null;

/// Built lazily from the test runner's environment and never freed (process lifetime).
fn testEnv() *const Map {
    if (test_env == null) {
        test_env = std.process.Environ.createMap(std.testing.environ, std.heap.page_allocator) catch
            @panic("rt: cannot read the test environment");
    }
    return &test_env.?;
}
