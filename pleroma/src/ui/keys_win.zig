//! Windows implementation of `pleroma keys`: a WH_KEYBOARD_LL hook decides each key with
//! keys.Tracker, and a worker thread runs the toggle, so the hook callback never waits on Rex
//! or a window.

const std = @import("std");
const rt = @import("../rt.zig");
const paths = @import("../paths.zig");
const run_mod = @import("../rex/run.zig");
const clock = @import("../server/clock.zig");
const toggle = @import("toggle.zig");
const keys = @import("keys.zig");

const Allocator = std.mem.Allocator;
const win = std.os.windows;

const HHOOK = *opaque {};
const KBDLLHOOKSTRUCT = extern struct { vkCode: u32, scanCode: u32, flags: u32, time: u32, dwExtraInfo: usize };
const POINT = extern struct { x: i32, y: i32 };
const MSG = extern struct { hwnd: ?win.HWND, message: u32, wParam: usize, lParam: isize, time: u32, pt: POINT, lPrivate: u32 };
const HookProc = *const fn (code: c_int, wparam: usize, lparam: isize) callconv(.winapi) isize;

const WH_KEYBOARD_LL: c_int = 13;
const WM_KEYDOWN: usize = 0x0100;
const WM_KEYUP: usize = 0x0101;
const WM_SYSKEYDOWN: usize = 0x0104;
const WM_SYSKEYUP: usize = 0x0105;
const WM_QUIT: u32 = 0x0012;
const PM_NOREMOVE: u32 = 0;
const LLKHF_INJECTED: u32 = 0x10;
const VK_SHIFT: c_int = 0x10;
const VK_CONTROL: c_int = 0x11;
const VK_MENU: c_int = 0x12;
const VK_LWIN: c_int = 0x5B;
const VK_RWIN: c_int = 0x5C;
const PROCESS_QUERY_LIMITED_INFORMATION: u32 = 0x1000;
const SYNCHRONIZE: u32 = 0x00100000;
const ERROR_ALREADY_EXISTS: u32 = 183;
const MB_ICONWARNING: u32 = 0x30;
const INFINITE: u32 = 0xFFFFFFFF;
const EVENT_MODIFY_STATE: u32 = 0x0002;
const max_name_bytes = 120;

extern "user32" fn SetWindowsHookExW(id: c_int, proc: HookProc, hmod: ?win.HINSTANCE, thread_id: u32) callconv(.winapi) ?HHOOK;
extern "user32" fn UnhookWindowsHookEx(hook: HHOOK) callconv(.winapi) c_int;
extern "user32" fn CallNextHookEx(hook: ?HHOOK, code: c_int, wparam: usize, lparam: isize) callconv(.winapi) isize;
extern "user32" fn GetMessageW(msg: *MSG, hwnd: ?win.HWND, min: u32, max: u32) callconv(.winapi) c_int;
extern "user32" fn PeekMessageW(msg: *MSG, hwnd: ?win.HWND, min: u32, max: u32, remove: u32) callconv(.winapi) c_int;
extern "user32" fn PostThreadMessageW(thread_id: u32, msg: u32, wparam: usize, lparam: isize) callconv(.winapi) c_int;
extern "user32" fn GetForegroundWindow() callconv(.winapi) ?win.HWND;
extern "user32" fn GetWindowThreadProcessId(hwnd: win.HWND, pid: *u32) callconv(.winapi) u32;
extern "user32" fn GetAsyncKeyState(vk: c_int) callconv(.winapi) i16;
extern "user32" fn InternalGetWindowText(hwnd: win.HWND, buf: [*]u16, max: c_int) callconv(.winapi) c_int;
extern "user32" fn MessageBeep(kind: u32) callconv(.winapi) c_int;
extern "kernel32" fn CreateMutexW(attrs: ?*anyopaque, owner: c_int, name: [*:0]const u16) callconv(.winapi) ?win.HANDLE;
extern "kernel32" fn OpenMutexW(access: u32, inherit: c_int, name: [*:0]const u16) callconv(.winapi) ?win.HANDLE;
extern "kernel32" fn CreateEventW(attrs: ?*anyopaque, manual: c_int, initial: c_int, name: ?[*:0]const u16) callconv(.winapi) ?win.HANDLE;
extern "kernel32" fn OpenEventW(access: u32, inherit: c_int, name: [*:0]const u16) callconv(.winapi) ?win.HANDLE;
extern "kernel32" fn SetEvent(event: win.HANDLE) callconv(.winapi) c_int;
extern "kernel32" fn ResetEvent(event: win.HANDLE) callconv(.winapi) c_int;
extern "kernel32" fn WaitForSingleObject(handle: win.HANDLE, ms: u32) callconv(.winapi) u32;
extern "kernel32" fn CloseHandle(handle: win.HANDLE) callconv(.winapi) c_int;
extern "kernel32" fn GetLastError() callconv(.winapi) u32;
extern "kernel32" fn GetCurrentThreadId() callconv(.winapi) u32;
extern "kernel32" fn GetModuleHandleW(name: ?[*:0]const u16) callconv(.winapi) ?win.HINSTANCE;
extern "kernel32" fn OpenProcess(access: u32, inherit: c_int, pid: u32) callconv(.winapi) ?win.HANDLE;
extern "kernel32" fn QueryFullProcessImageNameW(process: win.HANDLE, flags: u32, buf: [*]u16, size: *u32) callconv(.winapi) c_int;
extern "kernel32" fn SetConsoleCtrlHandler(handler: ?*const fn (u32) callconv(.winapi) c_int, add: c_int) callconv(.winapi) c_int;

/// What the hook callback and the worker share. The callback runs on the hook thread only.
const Shared = struct {
    hook: ?HHOOK = null,
    tracker: keys.Tracker = .{},
    rex_exe: []const u8 = "",
    cache_pid: u32 = 0,
    cache_hwnd: usize = 0,
    cache_is_rex: bool = false,
    busy: std.atomic.Value(bool) = .init(false),
    pending: std.atomic.Value(usize) = .init(0),
    stop: std.atomic.Value(bool) = .init(false),
    event: ?win.HANDLE = null,
    hook_thread: u32 = 0,
};
var shared: Shared = .{};

fn held(vk: c_int) bool {
    return (@as(u16, @bitCast(GetAsyncKeyState(vk))) & 0x8000) != 0;
}

/// Whether the foreground window belongs to the Rex app. One-entry cache by (pid, window), so a
/// reused pid can't carry the answer to another app; no allocation.
fn rexInFront() bool {
    const hwnd = GetForegroundWindow() orelse return false;
    var pid: u32 = 0;
    _ = GetWindowThreadProcessId(hwnd, &pid);
    if (pid == 0) return false;
    const hw = @intFromPtr(hwnd);
    if (pid == shared.cache_pid and hw == shared.cache_hwnd) return shared.cache_is_rex;
    var is_rex = false;
    if (OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid)) |h| {
        defer _ = CloseHandle(h);
        var wide: [1024]u16 = undefined;
        var n: u32 = wide.len;
        if (QueryFullProcessImageNameW(h, 0, &wide, &n) != 0) {
            var utf8: [3 * 1024]u8 = undefined;
            const len = std.unicode.utf16LeToUtf8(&utf8, wide[0..n]) catch 0;
            is_rex = keys.isRexImage(utf8[0..len], shared.rex_exe);
        }
    }
    shared.cache_pid = pid;
    shared.cache_hwnd = hw;
    shared.cache_is_rex = is_rex;
    return is_rex;
}

fn hookProc(code: c_int, wparam: usize, lparam: isize) callconv(.winapi) isize {
    if (code < 0) return CallNextHookEx(null, code, wparam, lparam);
    const k: *const KBDLLHOOKSTRUCT = @ptrFromInt(@as(usize, @bitCast(lparam)));
    const down = wparam == WM_KEYDOWN or wparam == WM_SYSKEYDOWN;
    const up = wparam == WM_KEYUP or wparam == WM_SYSKEYUP;
    // Anything that can't be ours leaves before any other call.
    if ((!down and !up) or k.flags & LLKHF_INJECTED != 0 or k.vkCode != keys.vk_j) return CallNextHookEx(null, code, wparam, lparam);
    if (up and !shared.tracker.j_swallowed) return CallNextHookEx(null, code, wparam, lparam);
    var e: keys.Event = .{ .vk = k.vkCode, .down = down, .injected = false, .ctrl = false, .shift = false, .alt = false, .win = false, .rex_in_front = false };
    if (down) {
        e.ctrl = held(VK_CONTROL);
        e.shift = held(VK_SHIFT);
        e.alt = held(VK_MENU);
        e.win = held(VK_LWIN) or held(VK_RWIN);
        if (e.ctrl and e.shift and !e.alt and !e.win) e.rex_in_front = rexInFront();
    }
    switch (shared.tracker.decide(e)) {
        .pass => return CallNextHookEx(null, code, wparam, lparam),
        .swallow => return 1,
        .swallow_and_toggle => {
            // A press while a toggle runs is swallowed and dropped.
            if (!shared.busy.load(.acquire)) {
                if (GetForegroundWindow()) |hwnd| {
                    shared.pending.store(@intFromPtr(hwnd), .release);
                    if (shared.event) |ev| _ = SetEvent(ev);
                }
            }
            return 1;
        },
    }
}

fn onConsoleCtrl(_: u32) callconv(.winapi) c_int {
    _ = PostThreadMessageW(shared.hook_thread, WM_QUIT, 0, 0);
    return 1;
}

/// An ASCII name of at most 120 bytes as a NUL-ended UTF-16 string in buf.
fn wideName(buf: *[max_name_bytes + 1]u16, name: []const u8) error{NameTooLong}![*:0]const u16 {
    if (name.len > max_name_bytes) return error.NameTooLong;
    for (name, 0..) |c, i| {
        if (c >= 0x80) return error.NameTooLong;
        buf[i] = c;
    }
    buf[name.len] = 0;
    return @ptrCast(buf);
}

/// keys holds the named mutex Local\pleroma-keys; opening it is enough to know.
pub fn isRunning() bool {
    const h = OpenMutexW(SYNCHRONIZE, 0, std.unicode.utf8ToUtf16LeStringLiteral(keys.mutex_name)) orelse return false;
    _ = CloseHandle(h);
    return true;
}

/// keys' side of the stop event: creates the manual-reset event, unset. One that already exists
/// is left from a keys that has gone (keys holds its mutex first), so it is reset.
pub fn takeStopEvent(name: []const u8) !win.HANDLE {
    var buf: [max_name_bytes + 1]u16 = undefined;
    const wide = try wideName(&buf, name);
    const h = CreateEventW(null, 1, 0, wide) orelse return error.EventFailed;
    if (GetLastError() == ERROR_ALREADY_EXISTS) _ = ResetEvent(h);
    return h;
}

/// down's side: sets the stop event if some process has it. False when none does (no keys runs,
/// or it predates the event). Never creates the event.
pub fn signalStop(name: []const u8) bool {
    var buf: [max_name_bytes + 1]u16 = undefined;
    const wide = wideName(&buf, name) catch return false;
    const h = OpenEventW(EVENT_MODIFY_STATE, 0, wide) orelse return false;
    defer _ = CloseHandle(h);
    return SetEvent(h) != 0;
}

fn watchLoop(event: win.HANDLE, thread_id: u32) void {
    _ = WaitForSingleObject(event, INFINITE);
    _ = PostThreadMessageW(thread_id, WM_QUIT, 0, 0);
}

/// A thread that waits for event, then posts WM_QUIT to thread_id, as onConsoleCtrl does.
pub fn watchStop(event: win.HANDLE, thread_id: u32) !std.Thread {
    return std.Thread.spawn(.{}, watchLoop, .{ event, thread_id });
}

const Worker = struct {
    gpa: Allocator,
    rex: toggle.ToggleRex,
    ui_argv: []const []const u8,

    fn loop(self: *Worker) void {
        while (true) {
            _ = WaitForSingleObject(shared.event.?, INFINITE);
            if (shared.stop.load(.acquire)) return;
            const raw = shared.pending.swap(0, .acq_rel);
            if (raw == 0) continue;
            shared.busy.store(true, .release);
            defer shared.busy.store(false, .release);
            self.once(@ptrFromInt(raw));
        }
    }

    fn once(self: *Worker, hwnd: win.HWND) void {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        // InternalGetWindowText sends no message, so a hung window can't stall us.
        var wide: [512]u16 = undefined;
        const n = InternalGetWindowText(hwnd, &wide, wide.len);
        const title = std.unicode.utf16LeToUtf8Alloc(arena, wide[0..@intCast(@max(n, 0))]) catch "";
        const out = toggle.toggle(arena, self.rex, .{ .title = title, .ui_argv = self.ui_argv });
        say(arena, out.message);
        if (out.detail.len > 0) say(arena, out.detail);
        if (!out.changed) _ = MessageBeep(MB_ICONWARNING);
    }
};

/// "HH:MM:SS <text>" on stdout, in local time.
fn say(arena: Allocator, text: []const u8) void {
    const offset_ms = @as(i64, clock.resolveOffset(null)) * 60_000;
    const day_ms = @mod(clock.nowMs() + offset_ms, 86_400_000);
    const s: u64 = @intCast(@divTrunc(day_ms, 1000)); // unsigned: a signed value would print with a "+"
    const line = std.fmt.allocPrint(arena, "{d:0>2}:{d:0>2}:{d:0>2} {s}\n", .{ s / 3600, (s / 60) % 60, s % 60, text }) catch return;
    var buf: [512]u8 = undefined;
    var w = rt.stdout().writerStreaming(rt.io(), &buf);
    w.interface.writeAll(line) catch {};
    w.interface.flush() catch {};
}

/// Runs until Ctrl+C, until pleroma down sets its stop event, or until its tab closes.
pub fn run(gpa: Allocator, parsed: keys.Args) !u8 {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // One copy runs at a time.
    const mutex = CreateMutexW(null, 0, std.unicode.utf8ToUtf16LeStringLiteral(keys.mutex_name)) orelse return error.MutexFailed;
    defer _ = CloseHandle(mutex);
    if (GetLastError() == ERROR_ALREADY_EXISTS) {
        std.debug.print("pleroma keys is already running.\n", .{});
        return 3;
    }
    const stop = try takeStopEvent(keys.stop_event_name);
    defer _ = CloseHandle(stop);

    shared.rex_exe = try keys.rexAppPath(arena, rt.env());
    const self_exe = try std.process.executablePathAlloc(rt.io(), arena);
    var pr: run_mod.ProcessRunner = .{};
    var cli_rex: toggle.CliToggleRex = .{ .runner = pr.runner(), .rex_path = try paths.rexPath(arena, rt.env()) };
    var worker: Worker = .{
        .gpa = gpa,
        .rex = cli_rex.rex(),
        .ui_argv = try toggle.uiArgv(arena, toggle.dataFolder(rt.env(), parsed.data), self_exe),
    };

    shared.event = CreateEventW(null, 0, 0, null) orelse return error.EventFailed;
    defer _ = CloseHandle(shared.event.?);
    const thread = try std.Thread.spawn(.{}, Worker.loop, .{&worker});

    // The message queue must exist before Ctrl+C can post WM_QUIT to it.
    shared.hook_thread = GetCurrentThreadId();
    var msg: MSG = undefined;
    _ = PeekMessageW(&msg, null, 0, 0, PM_NOREMOVE);
    _ = SetConsoleCtrlHandler(&onConsoleCtrl, 1);
    const watcher = try watchStop(stop, shared.hook_thread);
    // Every exit from here ends the watcher before stop is closed, with the mutex still held.
    defer {
        _ = SetEvent(stop);
        watcher.join();
    }

    shared.hook = SetWindowsHookExW(WH_KEYBOARD_LL, &hookProc, GetModuleHandleW(null), 0);
    if (shared.hook == null) {
        shared.stop.store(true, .release);
        _ = SetEvent(shared.event.?);
        thread.join();
        std.debug.print("pleroma keys: Windows refused the keyboard hook (error {d}).\n", .{GetLastError()});
        return 1;
    }
    say(arena, try keys.startLine(arena, shared.rex_exe));
    std.Io.Dir.cwd().access(rt.io(), shared.rex_exe, .{}) catch say(arena, try keys.missingLine(arena, shared.rex_exe));

    while (GetMessageW(&msg, null, 0, 0) > 0) {}

    _ = UnhookWindowsHookEx(shared.hook.?);
    shared.stop.store(true, .release);
    _ = SetEvent(shared.event.?);
    thread.join();
    return 0;
}
