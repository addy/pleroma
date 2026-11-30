//! Task 10: the key decision and the Rex image check. Nothing here installs a hook or sends input.

const std = @import("std");
const builtin = @import("builtin");
const keys = @import("keys.zig");

const testing = std.testing;
const Event = keys.Event;

fn ev(vk: u32, down: bool, o: struct { ctrl: bool = false, shift: bool = false, alt: bool = false, win: bool = false, rex: bool = true, injected: bool = false }) Event {
    return .{ .vk = vk, .down = down, .injected = o.injected, .ctrl = o.ctrl, .shift = o.shift, .alt = o.alt, .win = o.win, .rex_in_front = o.rex };
}
const J = keys.vk_j;
const K: u32 = 0x4B;

test "only Ctrl+Shift+J in Rex is taken" {
    var t: keys.Tracker = .{};
    // The combo in Rex, a repeat, then the release.
    try testing.expectEqual(keys.Verdict.swallow_and_toggle, t.decide(ev(J, true, .{ .ctrl = true, .shift = true })));
    try testing.expectEqual(keys.Verdict.swallow, t.decide(ev(J, true, .{ .ctrl = true, .shift = true })));
    try testing.expectEqual(keys.Verdict.swallow, t.decide(ev(J, false, .{ .ctrl = true, .shift = true })));
    // After a full press and release, the combo toggles again.
    try testing.expectEqual(keys.Verdict.swallow_and_toggle, t.decide(ev(J, true, .{ .ctrl = true, .shift = true })));
    try testing.expectEqual(keys.Verdict.swallow, t.decide(ev(J, false, .{})));

    // The combo with Rex not in front passes, and so does its release.
    try testing.expectEqual(keys.Verdict.pass, t.decide(ev(J, true, .{ .ctrl = true, .shift = true, .rex = false })));
    try testing.expectEqual(keys.Verdict.pass, t.decide(ev(J, false, .{ .ctrl = true, .shift = true, .rex = false })));

    // Other modifiers, an injected combo, another key.
    try testing.expectEqual(keys.Verdict.pass, t.decide(ev(J, true, .{ .ctrl = true })));
    try testing.expectEqual(keys.Verdict.pass, t.decide(ev(J, false, .{ .ctrl = true })));
    try testing.expectEqual(keys.Verdict.pass, t.decide(ev(J, true, .{ .shift = true })));
    try testing.expectEqual(keys.Verdict.pass, t.decide(ev(J, false, .{ .shift = true })));
    try testing.expectEqual(keys.Verdict.pass, t.decide(ev(J, true, .{ .ctrl = true, .shift = true, .alt = true })));
    try testing.expectEqual(keys.Verdict.pass, t.decide(ev(J, true, .{ .ctrl = true, .shift = true, .win = true })));
    try testing.expectEqual(keys.Verdict.pass, t.decide(ev(J, false, .{})));
    try testing.expectEqual(keys.Verdict.pass, t.decide(ev(J, true, .{ .ctrl = true, .shift = true, .injected = true })));
    try testing.expectEqual(keys.Verdict.pass, t.decide(ev(J, false, .{ .injected = true })));
    try testing.expectEqual(keys.Verdict.pass, t.decide(ev(K, true, .{ .ctrl = true, .shift = true })));
    try testing.expectEqual(keys.Verdict.pass, t.decide(ev(K, false, .{ .ctrl = true, .shift = true })));
}

test "J keeps being taken after Shift or Ctrl is released first" {
    var t: keys.Tracker = .{};
    try testing.expectEqual(keys.Verdict.swallow_and_toggle, t.decide(ev(J, true, .{ .ctrl = true, .shift = true })));
    // Shift let go while J is held: the repeats are taken, and none toggles.
    try testing.expectEqual(keys.Verdict.swallow, t.decide(ev(J, true, .{ .ctrl = true })));
    try testing.expectEqual(keys.Verdict.swallow, t.decide(ev(J, true, .{})));
    try testing.expectEqual(keys.Verdict.swallow, t.decide(ev(J, true, .{ .ctrl = true, .shift = true, .rex = false })));
    try testing.expectEqual(keys.Verdict.swallow, t.decide(ev(J, false, .{})));
    // Released: a plain J passes again, up and down.
    try testing.expectEqual(keys.Verdict.pass, t.decide(ev(J, true, .{})));
    try testing.expectEqual(keys.Verdict.pass, t.decide(ev(J, false, .{})));
    try testing.expectEqual(keys.Verdict.swallow_and_toggle, t.decide(ev(J, true, .{ .ctrl = true, .shift = true })));
}

test "the start line names the Rex app, and a missing one is warned about" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expect(std.mem.indexOf(u8, try keys.startLine(arena, "C:/x/rex.exe"), "(C:/x/rex.exe)") != null);
    try testing.expect(std.mem.indexOf(u8, try keys.startLine(arena, "C:/x/rex.exe"), "pleroma down or Ctrl+C stops this.") != null);
    try testing.expectEqualStrings("Rex's app isn't at C:/x/rex.exe; Ctrl+Shift+J won't be taken.", try keys.missingLine(arena, "C:/x/rex.exe"));
}

test "an injected event leaves the tracker alone" {
    var t: keys.Tracker = .{};
    try testing.expectEqual(keys.Verdict.swallow_and_toggle, t.decide(ev(J, true, .{ .ctrl = true, .shift = true })));
    // An injected J release doesn't clear the swallow; the real release is still taken.
    try testing.expectEqual(keys.Verdict.pass, t.decide(ev(J, false, .{ .injected = true })));
    try testing.expectEqual(keys.Verdict.swallow, t.decide(ev(J, false, .{})));
}

test "isRexImage" {
    const rex_exe = "C:\\Users\\u\\AppData\\Local\\Superlogical\\Rex\\rex.exe";
    try testing.expect(keys.isRexImage("C:\\USERS\\U\\APPDATA\\LOCAL\\SUPERLOGICAL\\REX\\REX.EXE", rex_exe));
    try testing.expect(keys.isRexImage("C:/Users/u/AppData/Local/Superlogical/Rex/rex.exe", rex_exe));
    try testing.expect(!keys.isRexImage("C:\\Users\\u\\AppData\\Local\\Superlogical\\Rex\\bin\\rex-server.exe", rex_exe));
    try testing.expect(!keys.isRexImage("C:\\Users\\u\\Downloads\\Rex.exe", rex_exe));
    try testing.expect(!keys.isRexImage("", rex_exe));
}

test "rexAppPath follows PLEROMA_REX" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    if (builtin.os.tag == .windows) {
        var env: std.process.Environ.Map = .init(testing.allocator);
        defer env.deinit();
        try env.put("PLEROMA_REX", "C:\\x\\rex.com");
        try testing.expectEqualStrings("C:\\x\\rex.exe", try keys.rexAppPath(arena, &env));
        var env2: std.process.Environ.Map = .init(testing.allocator);
        defer env2.deinit();
        try env2.put("LOCALAPPDATA", "C:\\L");
        try testing.expectEqualStrings("C:\\L\\Superlogical\\Rex\\rex.exe", try keys.rexAppPath(arena, &env2));
    } else {
        var env: std.process.Environ.Map = .init(testing.allocator);
        defer env.deinit();
        try env.put("PLEROMA_REX", "/Applications/Rex.app/Contents/MacOS/rex");
        try testing.expectEqualStrings("/Applications/Rex.app/Contents/MacOS/rex", try keys.rexAppPath(arena, &env));
    }
}

test "parseArgs takes --data and nothing else" {
    try testing.expectEqual(@as(?[]const u8, null), (try keys.parseArgs(&.{})).data);
    try testing.expectEqualStrings("D:\\demo", (try keys.parseArgs(&.{ "--data", "D:\\demo" })).data.?);
    try testing.expectError(error.Usage, keys.parseArgs(&.{"--data"}));
    try testing.expectError(error.Usage, keys.parseArgs(&.{"--bogus"}));
}

test "non-Windows keys backend is cleanly unsupported" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    try testing.expect(!keys.supported);
    try testing.expect(!keys.isRunning());
    try testing.expect(!keys.signalStop(keys.stop_event_name));
}

// ---- the stop event (Windows) ------------------------------------------------------------------
// Tests use names of their own; never Local\pleroma-keys or Local\pleroma-keys-stop.

const win32 = struct {
    const win = std.os.windows;
    const MSG = extern struct { hwnd: ?win.HWND, message: u32, wParam: usize, lParam: isize, time: u32, pt: extern struct { x: i32, y: i32 }, lPrivate: u32 };
    extern "kernel32" fn CreateEventW(attrs: ?*anyopaque, manual: c_int, initial: c_int, name: ?[*:0]const u16) callconv(.winapi) ?win.HANDLE;
    extern "kernel32" fn SetEvent(event: win.HANDLE) callconv(.winapi) c_int;
    extern "kernel32" fn WaitForSingleObject(handle: win.HANDLE, ms: u32) callconv(.winapi) u32;
    extern "kernel32" fn CloseHandle(handle: win.HANDLE) callconv(.winapi) c_int;
    extern "kernel32" fn GetCurrentThreadId() callconv(.winapi) u32;
    extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) u32;
    extern "user32" fn PeekMessageW(msg: *MSG, hwnd: ?win.HWND, min: u32, max: u32, remove: u32) callconv(.winapi) c_int;
    extern "user32" fn GetMessageW(msg: *MSG, hwnd: ?win.HWND, min: u32, max: u32) callconv(.winapi) c_int;
    extern "user32" fn PostThreadMessageW(thread_id: u32, msg: u32, wparam: usize, lparam: isize) callconv(.winapi) c_int;

    const WAIT_OBJECT_0: u32 = 0;
    const WAIT_TIMEOUT: u32 = 0x102;
    const WM_QUIT: u32 = 0x0012;

    var name_counter: std.atomic.Value(u32) = .init(0);

    fn testName(buf: []u8) []const u8 {
        return std.fmt.bufPrint(buf, "Local\\pleroma-test-keys-stop-{d}-{d}", .{ GetCurrentProcessId(), name_counter.fetchAdd(1, .monotonic) }) catch unreachable;
    }

    fn wide(buf: *[160]u16, name: []const u8) [*:0]const u16 {
        const n = std.unicode.utf8ToUtf16Le(buf, name) catch unreachable;
        buf[n] = 0;
        return @ptrCast(buf);
    }

    const Looper = struct {
        id: u32 = 0,
        ready: std.Io.Event = .unset,
        done: std.Io.Event = .unset,

        fn run(self: *Looper) void {
            const io = testing.io;
            var msg: MSG = undefined;
            _ = PeekMessageW(&msg, null, 0, 0, 0);
            self.id = GetCurrentThreadId();
            self.ready.set(io);
            while (GetMessageW(&msg, null, 0, 0) > 0) {}
            self.done.set(io);
        }
    };
};

test "takeStopEvent resets an event a gone keys left set" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var nb: [128]u8 = undefined;
    const name = win32.testName(&nb);
    var wb: [160]u16 = undefined;
    const left = win32.CreateEventW(null, 1, 1, win32.wide(&wb, name)).?;
    defer _ = win32.CloseHandle(left);
    const h = try keys.takeStopEvent(name);
    defer _ = win32.CloseHandle(h);
    try testing.expectEqual(win32.WAIT_TIMEOUT, win32.WaitForSingleObject(h, 0));
}

test "signalStop is false with no event and sets one that exists" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var nb: [128]u8 = undefined;
    const name = win32.testName(&nb);
    try testing.expect(!keys.signalStop(name));
    const h = try keys.takeStopEvent(name);
    defer _ = win32.CloseHandle(h);
    try testing.expectEqual(win32.WAIT_TIMEOUT, win32.WaitForSingleObject(h, 0));
    try testing.expect(keys.signalStop(name));
    try testing.expectEqual(win32.WAIT_OBJECT_0, win32.WaitForSingleObject(h, 0));
}

test "takeStopEvent and signalStop refuse names over 120 bytes" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var long_buf: [126]u8 = undefined;
    @memset(&long_buf, 'x');
    const long: []const u8 = &long_buf;
    try testing.expectError(error.NameTooLong, keys.takeStopEvent(long));
    try testing.expect(!keys.signalStop(long));
}

test "watchStop ends a message loop when the stop is signalled" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const io = testing.io;
    var nb: [128]u8 = undefined;
    const name = win32.testName(&nb);
    var looper: win32.Looper = .{};
    const lt = try std.Thread.spawn(.{}, win32.Looper.run, .{&looper});
    var stop: ?std.os.windows.HANDLE = null;
    var watcher: ?std.Thread = null;
    defer {
        if (stop) |h| _ = win32.SetEvent(h);
        if (looper.id != 0) _ = win32.PostThreadMessageW(looper.id, win32.WM_QUIT, 0, 0);
        lt.join();
        if (watcher) |w| w.join();
        if (stop) |h| _ = win32.CloseHandle(h);
    }
    try looper.ready.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } });
    stop = try keys.takeStopEvent(name);
    watcher = try keys.watchStop(stop.?, looper.id);
    try testing.expect(keys.signalStop(name));
    try looper.done.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } });
}
