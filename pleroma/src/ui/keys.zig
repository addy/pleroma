//! pleroma keys: Ctrl+Shift+J opens, hides or shows the Pleroma pane while the Rex app is in
//! front (call 1 of the P5 plan).
//!
//! Pure decision/parsing core lives here; OS-specific backends live in keys_win.zig (WH_KEYBOARD_LL
//! hook on Windows) and keys_macos.zig (non-error guidance stub on macOS/POSIX, where Rex handles
//! keybindings natively or users run `pleroma ui toggle`).

const std = @import("std");
const platform = @import("../platform.zig");
const paths = @import("../paths.zig");

const Allocator = std.mem.Allocator;
const Map = std.process.Environ.Map;

const impl = if (platform.is_windows) @import("keys_win.zig") else @import("keys_macos.zig");

/// Whether this OS runs a background `pleroma keys` daemon.
pub const supported = platform.is_windows;

pub const vk_j: u32 = 0x4A;

pub const Event = struct { vk: u32, down: bool, injected: bool, ctrl: bool, shift: bool, alt: bool, win: bool, rex_in_front: bool };
pub const Verdict = enum { pass, swallow, swallow_and_toggle };

/// Which keys the hook takes: Ctrl+Shift+J (no Alt, no Win) while Rex is in front, with its
/// repeats and its release. Everything else, and anything injected, passes.
pub const Tracker = struct {
    j_swallowed: bool = false,

    pub fn decide(self: *Tracker, e: Event) Verdict {
        if (e.injected or e.vk != vk_j) return .pass;
        // Once a J press was taken, its repeats and its release are taken whatever the modifiers
        // are now: the user may let go of Shift or Ctrl before J.
        if (e.down and self.j_swallowed) return .swallow;
        if (!e.down) {
            if (!self.j_swallowed) return .pass;
            self.j_swallowed = false;
            return .swallow;
        }
        if (!(e.ctrl and e.shift and !e.alt and !e.win and e.rex_in_front)) return .pass;
        self.j_swallowed = true;
        return .swallow_and_toggle;
    }
};

/// The line printed once the hook is in: names the rex.exe it matches.
pub fn startLine(arena: Allocator, rex_exe: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "Ctrl+Shift+J opens, hides or shows the Pleroma pane while Rex ({s}) is in front. pleroma down or Ctrl+C stops this.", .{rex_exe});
}

/// The warning printed when the rex.exe it matches isn't there.
pub fn missingLine(arena: Allocator, rex_exe: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "Rex's app isn't at {s}; Ctrl+Shift+J won't be taken.", .{rex_exe});
}

/// Full image paths, compared ASCII case-insensitively, with / and \ equal.
pub fn isRexImage(image: []const u8, rex_exe: []const u8) bool {
    if (image.len != rex_exe.len or image.len == 0) return false;
    for (image, rex_exe) |a, b| {
        const x = if (a == '/') '\\' else std.ascii.toLower(a);
        const y = if (b == '/') '\\' else std.ascii.toLower(b);
        if (x != y) return false;
    }
    return true;
}

/// The Rex GUI app beside rexPath (rex.exe on Windows, rex on POSIX).
pub fn rexAppPath(arena: Allocator, env: *const Map) ![]const u8 {
    const rex_cli = try paths.rexPath(arena, env);
    return paths.rexAppPath(arena, rex_cli);
}

pub const Args = struct { data: ?[]const u8 = null };

/// pleroma keys [--data D]
pub fn parseArgs(args: []const []const u8) error{Usage}!Args {
    var out: Args = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--data") and i + 1 < args.len) {
            i += 1;
            out.data = args[i];
        } else return error.Usage;
    }
    return out;
}

const usage = "usage: pleroma keys [--data D]\n";

pub const mutex_name = "Local\\pleroma-keys";
pub const stop_event_name = "Local\\pleroma-keys-stop";

/// Whether a background `pleroma keys` instance is currently running.
pub fn isRunning() bool {
    return impl.isRunning();
}

/// Signals a running `pleroma keys` instance to stop. False when none is running (or unsupported).
pub fn signalStop(name: []const u8) bool {
    return impl.signalStop(name);
}

// Windows-only stop-event primitives (used by Windows unit tests).
pub const takeStopEvent = if (platform.is_windows) impl.takeStopEvent else {};
pub const watchStop = if (platform.is_windows) impl.watchStop else {};

/// pleroma keys [--data D].
pub fn cli(gpa: Allocator, args: []const []const u8) !u8 {
    const parsed = parseArgs(args) catch {
        std.debug.print("{s}", .{usage});
        return 2;
    };
    return impl.run(gpa, parsed);
}
