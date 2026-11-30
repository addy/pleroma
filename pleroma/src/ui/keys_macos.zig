//! macOS/POSIX stub for `pleroma keys`.
//!
//! Global keyboard interception on macOS requires Accessibility / Input Monitoring TCC approval
//! per binary build. Instead, macOS users bind a shortcut in Rex's `init.lua` to
//! `pleroma ui toggle` (or run `pleroma ui toggle` directly / switch to the `Pleroma · UI` tab).

const std = @import("std");
const rt = @import("../rt.zig");
const keys = @import("keys.zig");

const Allocator = std.mem.Allocator;

pub fn isRunning() bool {
    return false;
}

pub fn signalStop(_: []const u8) bool {
    return false;
}

pub fn run(_: Allocator, _: keys.Args) !u8 {
    var buf: [512]u8 = undefined;
    var stdout = rt.stdout().writerStreaming(rt.io(), &buf);
    const msg =
        \\pleroma keys: not needed on macOS (no background hotkey daemon or Accessibility permission required).
        \\Bind a key in Rex's init.lua to run `pleroma ui toggle`, or run `pleroma ui toggle` directly.
        \\
    ;
    stdout.interface.writeAll(msg) catch {};
    stdout.interface.flush() catch {};
    return 0;
}
