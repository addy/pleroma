//! Which tab the user is at (P6, the user's call, 2026-11-27): the Rex app is the foreground
//! window, its title names the tab, and the user typed or clicked within recent_ms. An Archon's
//! idle nudge waits only while that tab is the Archon's own (P3 call 10, as P6 changed it). The
//! app attaches to every session it lists, so "the tab an app shows" can't tell this (P5 facts).

const std = @import("std");
const builtin = @import("builtin");
const keys = @import("../ui/keys.zig");
const model = @import("../core/model.zig");

const Allocator = std.mem.Allocator;

pub const Front = struct {
    ctx: ?*anyopaque = null,
    labelFn: ?*const fn (?*anyopaque, Allocator) ?[]const u8 = null,

    /// The label of the tab the user is at and using, or null: not at the Rex app, or idle.
    pub fn inUse(self: Front, arena: Allocator) ?[]const u8 {
        const f = self.labelFn orelse return null;
        return f(self.ctx, arena);
    }
};

/// The Archon prefix tab titles had before the role icons: a tab opened then keeps it until
/// its next state change retitles it.
pub const legacy_archon_prefix = "◆ ";

/// True when label is the Archon's tab title, "<crown> <name> · <state>", or the same with
/// legacy_archon_prefix.
pub fn isArchonTab(label: []const u8, name: []const u8) bool {
    const prefix = model.archon_icon ++ " ";
    const rest = if (std.mem.startsWith(u8, label, prefix))
        label[prefix.len..]
    else if (std.mem.startsWith(u8, label, legacy_archon_prefix))
        label[legacy_archon_prefix.len..]
    else
        return false;
    return std.mem.startsWith(u8, rest, name) and std.mem.startsWith(u8, rest[name.len..], " · ");
}

/// The tab label in a Rex app window title: the title without a trailing " - Rex".
pub fn labelOfTitle(title: []const u8) []const u8 {
    const suffix = " - Rex";
    return if (std.mem.endsWith(u8, title, suffix)) title[0 .. title.len - suffix.len] else title;
}

/// True when the last input tick is within recent_ms of now (GetTickCount's 32-bit wrap included).
pub fn recent(now_tick: u32, last_input_tick: u32, recent_ms: u32) bool {
    return now_tick -% last_input_tick <= recent_ms;
}

/// The real Front: user32 and kernel32 on Windows; safe null fallback on macOS/POSIX
/// (no Screen Recording / Accessibility permissions required).
pub const Win32Front = struct {
    rex_exe: []const u8,
    recent_ms: u32 = 30_000,

    pub fn front(self: *Win32Front) Front {
        return .{ .ctx = self, .labelFn = label };
    }

    fn label(ctx: ?*anyopaque, arena: Allocator) ?[]const u8 {
        if (builtin.os.tag != .windows) return null;
        const self: *Win32Front = @ptrCast(@alignCast(ctx.?));
        return win32.label(self.rex_exe, self.recent_ms, arena);
    }
};

const win32 = struct {
    const win = std.os.windows;
    const PROCESS_QUERY_LIMITED_INFORMATION: u32 = 0x1000;
    const LASTINPUTINFO = extern struct { cbSize: u32, dwTime: u32 };

    fn label(rex_exe: []const u8, recent_ms: u32, arena: Allocator) ?[]const u8 {
        var lii: LASTINPUTINFO = .{ .cbSize = @sizeOf(LASTINPUTINFO), .dwTime = 0 };
        if (GetLastInputInfo(&lii) == 0) return null;
        if (!recent(GetTickCount(), lii.dwTime, recent_ms)) return null;
        const hwnd = GetForegroundWindow() orelse return null;
        var pid: u32 = 0;
        _ = GetWindowThreadProcessId(hwnd, &pid);
        if (pid == 0) return null;
        const h = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid) orelse return null;
        defer _ = CloseHandle(h);
        var wide: [1024]u16 = undefined;
        var n: u32 = wide.len;
        if (QueryFullProcessImageNameW(h, 0, &wide, &n) == 0) return null;
        var utf8: [3 * 1024]u8 = undefined;
        const len = std.unicode.utf16LeToUtf8(&utf8, wide[0..n]) catch return null;
        if (!keys.isRexImage(utf8[0..len], rex_exe)) return null;
        // InternalGetWindowText sends no message, so a hung window can't stall the sink.
        var title: [512]u16 = undefined;
        const t = InternalGetWindowText(hwnd, &title, title.len);
        const text = std.unicode.utf16LeToUtf8Alloc(arena, title[0..@intCast(@max(t, 0))]) catch return null;
        return labelOfTitle(text);
    }

    extern "user32" fn GetLastInputInfo(plii: *LASTINPUTINFO) callconv(.winapi) c_int;
    extern "kernel32" fn GetTickCount() callconv(.winapi) u32;
    extern "user32" fn GetForegroundWindow() callconv(.winapi) ?win.HWND;
    extern "user32" fn GetWindowThreadProcessId(hwnd: win.HWND, pid: *u32) callconv(.winapi) u32;
    extern "user32" fn InternalGetWindowText(hwnd: win.HWND, buf: [*]u16, max: c_int) callconv(.winapi) c_int;
    extern "kernel32" fn OpenProcess(access: u32, inherit: c_int, pid: u32) callconv(.winapi) ?win.HANDLE;
    extern "kernel32" fn QueryFullProcessImageNameW(process: win.HANDLE, flags: u32, buf: [*]u16, size: *u32) callconv(.winapi) c_int;
    extern "kernel32" fn CloseHandle(handle: win.HANDLE) callconv(.winapi) c_int;
};
