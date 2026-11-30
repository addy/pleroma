//! Tests for server/verify.zig: its pure helpers, and the VerifyRunner over a TestServer hub and
//! real cmd.exe and ping.exe children in tmp folders.

const std = @import("std");
const builtin = @import("builtin");
const rt = @import("../rt.zig");
const core = @import("../core/core.zig");
const model = @import("../core/model.zig");
const testkit = @import("testkit.zig");
const hub_mod = @import("hub.zig");
const verify = @import("verify.zig");

const testing = std.testing;
const gpa = testing.allocator;

const pathext_default = ".COM;.EXE;.BAT;.CMD;.VBS;.VBE;.JS;.JSE;.WSF;.WSH;.MSC";

test "verify's environment drops every PLEROMA_ key and duplicate PATH entries" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var input = std.process.Environ.Map.init(a);
    try input.put("PLEROMA_DATA", "x");
    try input.put("pleroma_token", "y");
    if (builtin.os.tag == .windows) {
        try input.put("Path", "C:\\a;c:\\A;;C:\\b;C:\\a");
        try input.put("SystemRoot", "C:\\WINDOWS");

        const got = try verify.verifyEnv(a, &input);
        for (got.map.keys()) |k| try testing.expect(!std.ascii.startsWithIgnoreCase(k, "PLEROMA_"));
        try testing.expectEqualStrings("C:\\a;C:\\b", got.map.get("Path").?);
        try testing.expectEqualStrings("C:\\WINDOWS", got.map.get("SystemRoot").?);
        try testing.expect(got.path_note == null);
        try testing.expectEqualStrings(pathext_default, got.map.get("PATHEXT").?);
        // the input is not touched
        try testing.expect(input.get("PLEROMA_DATA") != null);

        try input.put("PathExt", ".EXE");
        const kept = try verify.verifyEnv(a, &input);
        try testing.expectEqualStrings(".EXE", kept.map.get("PATHEXT").?);
    } else {
        try input.put("PATH", "/usr/bin::/bin:/usr/bin:/opt/bin");
        const got = try verify.verifyEnv(a, &input);
        for (got.map.keys()) |k| try testing.expect(!std.ascii.startsWithIgnoreCase(k, "PLEROMA_"));
        try testing.expectEqualStrings("/usr/bin:/bin:/opt/bin", got.map.get("PATH").?);
        try testing.expect(got.path_note == null);
        try testing.expect(got.map.get("PATHEXT") == null);
        try testing.expect(input.get("PLEROMA_DATA") != null);
    }
}

test "a PATH still over cmd.exe's limit is kept as it is, with a note" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var parts: std.ArrayList([]const u8) = .empty;
    for (0..400) |i| try parts.append(a, try std.fmt.allocPrint(a, "C:\\tools\\{d:0>4}\\binxxxxx", .{i}));
    const joined = try std.mem.join(a, ";", parts.items);
    try testing.expectEqual(@as(usize, 9199), joined.len);
    const with_repeat = try std.fmt.allocPrint(a, "{s};{s}", .{ joined, "c:\\TOOLS\\0000\\BINXXXXX" });

    var input = std.process.Environ.Map.init(a);
    try input.put("Path", with_repeat);
    const got = try verify.verifyEnv(a, &input);
    try testing.expectEqualStrings(joined, got.map.get("Path").?);
    try testing.expectEqualStrings(
        "pleroma: PATH is 9199 characters even without duplicates, over cmd.exe's limit of 8191, so commands may not be found by name. Give each tool's full path.",
        got.path_note.?,
    );
}

test "the tail is the last 200 lines of the last 16 KiB, as valid UTF-8" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var w: std.Io.Writer.Allocating = .init(a);
    for (1..301) |i| try w.writer.print("line {d}\r\n", .{i});
    const t1 = try verify.tail(a, w.written(), false);
    try testing.expect(std.mem.indexOfScalar(u8, t1, '\r') == null);
    try testing.expect(std.mem.startsWith(u8, t1, "line 101\n"));
    try testing.expect(std.mem.endsWith(u8, t1, "line 300"));
    try testing.expectEqual(@as(usize, 200), std.mem.count(u8, t1, "\n") + 1);

    var big: std.Io.Writer.Allocating = .init(a);
    const pad = "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx";
    for (0..410) |i| try big.writer.print("{d:0>5} {s}\n", .{ i, pad });
    const all = big.written();
    try testing.expect(all.len > 40 * 1024);
    const t2 = try verify.tail(a, all[all.len - verify.tail_bytes ..], true);
    try testing.expect(t2.len <= verify.tail_bytes);
    try testing.expect(t2.len > 0);
    try testing.expect(std.mem.indexOfScalar(u8, t2[0..5], ' ') == null);
    try testing.expect(std.mem.startsWith(u8, t2, "00"));
    try testing.expect(std.mem.count(u8, t2, "\n") + 1 <= 200);
    try testing.expect(std.mem.endsWith(u8, t2, "00409 " ++ "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"));

    try testing.expectEqualStrings("ok ?? end", try verify.tail(a, "ok \xff\xfe end", false));
    try testing.expectEqualStrings("caf\xc3\xa9", try verify.tail(a, "caf\xc3\xa9", false));
    try testing.expectEqualStrings("(no output)", try verify.tail(a, "", false));
    try testing.expectEqualStrings("a", try verify.tail(a, "a\n\n\n", false));
    try testing.expectEqualStrings("ab?", try verify.tail(a, "ab\xff", true));
    try testing.expectEqualStrings("tail", try verify.tail(a, "cut\ntail", true));
}

test "the round folder and the cmd.exe line" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    if (builtin.os.tag == .windows) {
        try testing.expectEqualStrings(
            "C:\\d\\shared\\reviews\\sabaoth~fix-auth\\round-2",
            try verify.roundDir(a, "C:\\d\\shared", "sabaoth/fix-auth", 2),
        );
    } else {
        try testing.expectEqualStrings(
            "/d/shared/reviews/sabaoth~fix-auth/round-2",
            try verify.roundDir(a, "/d/shared", "sabaoth/fix-auth", 2),
        );
    }
    try testing.expectEqualStrings(
        "\"C:\\WINDOWS\\System32\\cmd.exe\" /d /s /c \"echo \"a b\" && exit /b 7\"",
        try verify.commandLine(a, "C:\\WINDOWS", "echo \"a b\" && exit /b 7"),
    );
}

test "the line for a stopped verify names its limit in the largest whole unit" {
    var buf: [96]u8 = undefined;
    try testing.expectEqualStrings("verify stopped: its output passed 64 MiB\n", verify.capLine(&buf, 64 * 1024 * 1024));
    try testing.expectEqualStrings("verify stopped: its output passed 64 KiB\n", verify.capLine(&buf, 64 * 1024));
    try testing.expectEqualStrings("verify stopped: its output passed 1025 KiB\n", verify.capLine(&buf, 1025 * 1024));
    try testing.expectEqualStrings("verify stopped: its output passed 1000 bytes\n", verify.capLine(&buf, 1000));
}

// ---- the runner -------------------------------------------------------------

const gid = "sabaoth/gated";
const gid2 = "sabaoth/gated2";

fn sleepMs(ms: i64) void {
    rt.io().sleep(.fromMilliseconds(ms), .awake) catch {};
}

fn nowMs() i96 {
    return std.Io.Timestamp.now(rt.io(), .awake).toMilliseconds();
}

// ---- PING.EXE under the test's own verify child -------------------------------

const win32 = struct {
    const win = std.os.windows;
    const TH32CS_SNAPPROCESS: win.DWORD = 0x2;

    const PROCESSENTRY32W = extern struct {
        dwSize: win.DWORD,
        cntUsage: win.DWORD,
        th32ProcessID: win.DWORD,
        th32DefaultHeapID: usize,
        th32ModuleID: win.DWORD,
        cntThreads: win.DWORD,
        th32ParentProcessID: win.DWORD,
        pcPriClassBase: i32,
        dwFlags: win.DWORD,
        szExeFile: [260]u16,
    };

    comptime {
        // The x64 Win32 layout; Process32FirstW rejects any other dwSize.
        if (@sizeOf(usize) == 8) std.debug.assert(@sizeOf(PROCESSENTRY32W) == 568);
    }

    extern "kernel32" fn CreateToolhelp32Snapshot(flags: win.DWORD, pid: win.DWORD) callconv(.winapi) win.HANDLE;
    extern "kernel32" fn Process32FirstW(snapshot: win.HANDLE, entry: *PROCESSENTRY32W) callconv(.winapi) win.BOOL;
    extern "kernel32" fn Process32NextW(snapshot: win.HANDLE, entry: *PROCESSENTRY32W) callconv(.winapi) win.BOOL;
    extern "kernel32" fn CloseHandle(h: win.HANDLE) callconv(.winapi) win.BOOL;

    fn pingUnder(pid: u32) !bool {
        const snap = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
        if (snap == win.INVALID_HANDLE_VALUE) return error.SnapshotFailed;
        defer _ = CloseHandle(snap);
        var e: PROCESSENTRY32W = undefined;
        e.dwSize = @sizeOf(PROCESSENTRY32W);
        var more = Process32FirstW(snap, &e) != .FALSE;
        while (more) : (more = Process32NextW(snap, &e) != .FALSE) {
            if (e.th32ParentProcessID == pid and isPing(&e.szExeFile)) return true;
        }
        return false;
    }

    fn isPing(name: *const [260]u16) bool {
        const want = "PING.EXE";
        for (want, 0..) |c, i| {
            if (name[i] > 0x7f or std.ascii.toUpper(@intCast(name[i])) != c) return false;
        }
        return name[want.len] == 0;
    }
};

/// Whether a PING.EXE whose parent is pid is running (Windows only).
fn pingUnder(pid: u32) !bool {
    if (builtin.os.tag != .windows) return false;
    return win32.pingUnder(pid);
}

/// Waits up to wait_ms for no PING.EXE to be left under pid.
fn pingGone(pid: u32, wait_ms: i96) !bool {
    const end = nowMs() + wait_ms;
    while (true) {
        if (!try pingUnder(pid)) return true;
        if (nowMs() >= end) return false;
        sleepMs(50);
    }
}

/// Waits up to wait_ms for a PING.EXE under pid, so a later pingGone can't pass for want of one.
fn pingSeen(pid: u32, wait_ms: i96) !bool {
    const end = nowMs() + wait_ms;
    while (true) {
        if (try pingUnder(pid)) return true;
        if (nowMs() >= end) return false;
        sleepMs(10);
    }
}

/// A sink that holds the Hub worker on the first run_verify until release, so a test can change
/// the State before the runner's sink sees the effect.
const Gate = struct {
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    fired: bool = false,
    held: bool = false,
    open: bool = false,

    fn sink(self: *Gate) hub_mod.Sink {
        return .{ .ctx = self, .run = run };
    }

    fn run(ctx: ?*anyopaque, _: *hub_mod.Hub, effect: core.Effect) void {
        const self: *Gate = @ptrCast(@alignCast(ctx.?));
        if (effect != .run_verify) return;
        const io = rt.io();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.fired) return;
        self.fired = true;
        self.held = true;
        self.cond.broadcast(io);
        while (!self.open) self.cond.waitUncancelable(io, &self.mutex);
        self.held = false;
    }

    /// Waits until the worker is held.
    fn waitHeld(self: *Gate) !void {
        const io = rt.io();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const end = nowMs() + 10_000;
        while (!self.held) {
            if (nowMs() >= end) return error.TestUnexpectedResult;
            self.cond.waitTimeout(io, &self.mutex, .{ .duration = .{ .raw = .fromMilliseconds(100), .clock = .awake } }) catch {};
        }
    }

    /// Lets the worker go on, now and for good. Safe twice.
    fn release(self: *Gate) void {
        const io = rt.io();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.open = true;
        self.cond.broadcast(io);
    }
};

const Rig = struct {
    ts: testkit.TestServer,
    runner: verify.VerifyRunner,
    gate: Gate,
    tmp: testing.TmpDir,
    env: std.process.Environ.Map,
    root: [:0]u8,
    stopped: bool = false,

    const Options = struct {
        verify: []const u8,
        timeout_s: ?u32 = null,
        /// Under the tmp folder; "work" by default.
        cwd: []const u8 = "work",
        extra_env: ?[2][]const u8 = null,
        /// Set on the runner before it starts: every run thread then fails to start with it.
        spawn_error: ?std.Thread.SpawnError = null,
        /// false leaves the runner stopped while gated calls done, so its verify runs only when
        /// the test calls runner.start(): the boot rule's path.
        start_runner: bool = true,
        /// The runner's max_log_bytes, when set.
        max_log_bytes: ?u64 = null,
        /// Puts the Gate before the runner's sink: init returns with gated's run_verify held
        /// there, after done, until the test calls gate.release(). Submit with Rig.submit
        /// meanwhile: ts.ok drains the hub, so it would wait for the release.
        gate: bool = false,
        /// Replaces the runner's note_line, the first line of every tail, when set.
        note_line: ?[]const u8 = null,
        /// The hub's max_text_bytes, when set: core refuses a longer output_tail.
        max_text_bytes: ?usize = null,
    };

    /// Sabaoth summoned, and gated spawned, done called: the Familiar is in review and its verify
    /// is running.
    fn init(self: *Rig, o: Options) !void {
        const io = rt.io();
        self.tmp = testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        try self.tmp.dir.createDirPath(io, "app");
        try self.tmp.dir.createDirPath(io, "work");
        self.root = try self.tmp.dir.realPathFileAlloc(io, ".", gpa);
        errdefer gpa.free(self.root);
        self.env = std.process.Environ.Map.init(gpa);
        errdefer self.env.deinit();
        if (builtin.os.tag == .windows) {
            try self.env.put("Path", "C:\\WINDOWS\\system32;C:\\WINDOWS");
            try self.env.put("SystemRoot", "C:\\WINDOWS");
        } else {
            try self.env.put("PATH", "/usr/bin:/bin");
        }
        if (o.extra_env) |kv| try self.env.put(kv[0], kv[1]);
        const shared = try std.fs.path.join(gpa, &.{ self.root, "shared" });
        defer gpa.free(shared);
        self.stopped = false;
        self.gate = .{};

        // Initialised before the server starts: it only stores the hub.
        try self.runner.init(gpa, &self.ts.hub, &self.env, shared, self.ts.mlog.log());
        self.runner.poll_ms = 20;
        self.runner.spawn_error = o.spawn_error;
        if (o.max_log_bytes) |n| self.runner.max_log_bytes = n;
        if (o.note_line) |n| self.runner.note_line = n;
        const sinks = [_]hub_mod.Sink{ self.gate.sink(), self.runner.sink() };
        try self.ts.startWith(if (o.gate) sinks[0..] else sinks[1..]);
        if (o.max_text_bytes) |n| {
            self.ts.hub.mutex.lockUncancelable(io);
            defer self.ts.hub.mutex.unlock(io);
            self.ts.hub.opts.limits.max_text_bytes = n;
        }
        if (o.start_runner) try self.runner.start();

        const app = try std.fs.path.join(gpa, &.{ self.root, "app" });
        defer gpa.free(app);
        const cwd = try std.fs.path.join(gpa, &.{ self.root, o.cwd });
        defer gpa.free(cwd);
        try self.ts.ok(.user, .{ .summon = .{ .name = "Sabaoth", .goal = "ship it", .cwd = app } });
        try self.ts.ok(.{ .agent = "sabaoth" }, .{ .spawn = .{ .slug = "gated", .agent = .claude, .cwd = cwd, .verify = o.verify, .verify_timeout_s = o.timeout_s } });
        try self.ts.ok(.system, .{ .program_status = .{ .agent = gid, .status = .{ .state = .working } } });
        if (o.gate) {
            try self.submit(.{ .agent = gid }, .{ .done = .{ .summary = "did it" } });
            try self.gate.waitHeld();
        } else try self.ts.ok(.{ .agent = gid }, .{ .done = .{ .summary = "did it" } });
    }

    fn deinit(self: *Rig) void {
        // A held worker would never let hub.stop() return.
        self.gate.release();
        if (!self.stopped) self.runner.stop();
        self.ts.stop();
        self.runner.deinit();
        self.env.deinit();
        gpa.free(self.root);
        self.tmp.cleanup();
    }

    /// Submits straight to the hub and expects acceptance, without waiting for the effects.
    fn submit(self: *Rig, caller: @import("../core/routing.zig").Caller, cmd: core.Command) !void {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        switch (try self.ts.hub.submit(arena_state.allocator(), caller, cmd)) {
            .accepted => {},
            .refused => |r| {
                std.debug.print("refused {t}: {s}\n", .{ r.code, r.message });
                return error.TestUnexpectedResult;
            },
        }
    }

    /// gated2, a second gated Familiar of Sabaoth's at the tmp folder's work2, calls done.
    fn addGated2(self: *Rig) !void {
        try self.tmp.dir.createDirPath(rt.io(), "work2");
        const cwd = try std.fs.path.join(gpa, &.{ self.root, "work2" });
        defer gpa.free(cwd);
        const pass_cmd = if (builtin.os.tag == .windows) "exit /b 0" else "exit 0";
        try self.ts.ok(.{ .agent = "sabaoth" }, .{ .spawn = .{ .slug = "gated2", .agent = .claude, .cwd = cwd, .verify = pass_cmd } });
        try self.ts.ok(.system, .{ .program_status = .{ .agent = gid2, .status = .{ .state = .working } } });
        try self.ts.ok(.{ .agent = gid2 }, .{ .done = .{ .summary = "did it too" } });
    }

    fn state(self: *Rig) model.AgentState {
        return self.stateOf(gid);
    }

    fn stateOf(self: *Rig, id: []const u8) model.AgentState {
        const io = rt.io();
        self.ts.hub.mutex.lockUncancelable(io);
        defer self.ts.hub.mutex.unlock(io);
        return self.ts.st.get(id).?.state;
    }

    fn verifyRunning(self: *Rig) bool {
        return self.verifyRunningOf(gid);
    }

    fn verifyRunningOf(self: *Rig, id: []const u8) bool {
        const io = rt.io();
        self.ts.hub.mutex.lockUncancelable(io);
        defer self.ts.hub.mutex.unlock(io);
        return self.ts.st.get(id).?.gate.?.verify_running;
    }

    /// Polls the State every 20 ms for up to wait_ms.
    fn waitState(self: *Rig, want: model.AgentState, wait_ms: i96) !void {
        return self.waitStateOf(gid, want, wait_ms);
    }

    fn waitStateOf(self: *Rig, id: []const u8, want: model.AgentState, wait_ms: i96) !void {
        const end = nowMs() + wait_ms;
        while (self.stateOf(id) != want) {
            if (nowMs() >= end) {
                std.debug.print("{s}'s state is {t}, wanted {t}\n", .{ id, self.stateOf(id), want });
                return error.TestUnexpectedResult;
            }
            sleepMs(20);
        }
    }

    /// How many runs wait in the runner's unstarted list.
    fn unstartedCount(self: *Rig) usize {
        const io = rt.io();
        self.runner.mutex.lockUncancelable(io);
        defer self.runner.mutex.unlock(io);
        var n: usize = 0;
        var q = self.runner.unstarted;
        while (q) |r| : (q = r.next) n += 1;
        return n;
    }

    /// Whether some mail to to contains every needle.
    fn hasMail(self: *Rig, to: []const u8, needles: []const []const u8) bool {
        const io = rt.io();
        self.ts.hub.mutex.lockUncancelable(io);
        defer self.ts.hub.mutex.unlock(io);
        outer: for (self.ts.st.mail.items) |m| {
            if (!std.mem.eql(u8, m.to, to)) continue;
            for (needles) |n| if (std.mem.indexOf(u8, m.text, n) == null) continue :outer;
            return true;
        }
        return false;
    }

    /// The newest verify child's pid (its cmd.exe), waiting up to 10 s for the run to launch it.
    fn verifyPid(self: *Rig) !u32 {
        const end = nowMs() + 10_000;
        while (true) {
            const pid = self.runner.last_pid.load(.acquire);
            if (pid != 0) return pid;
            if (nowMs() >= end) {
                std.debug.print("no verify child was launched\n", .{});
                return error.TestUnexpectedResult;
            }
            sleepMs(10);
        }
    }

    fn logHas(self: *Rig, needle: []const u8) bool {
        const io = rt.io();
        self.ts.hub.mutex.lockUncancelable(io);
        defer self.ts.hub.mutex.unlock(io);
        for (self.ts.appender.lines.items) |l| if (std.mem.indexOf(u8, l, needle) != null) return true;
        return false;
    }
};

test "a verify's quotes and && reach the shell, and its failure goes back to the Familiar" {
    var rig: Rig = undefined;
    const cmd = if (builtin.os.tag == .windows) "echo \"a b\" && exit /b 7" else "echo '\"a b\"' && exit 7";
    try rig.init(.{ .verify = cmd });
    defer rig.deinit();
    try rig.waitState(.working, 10_000);
    try testing.expect(rig.hasMail(gid, &.{ "exit 7", "\"a b\"" }));
    try testing.expect(rig.hasMail(gid, &.{"verify failed"}));
    try rig.tmp.dir.access(rt.io(), "shared/reviews/sabaoth~gated/round-1/verify.log", .{});
}

test "a passing verify finishes the Familiar" {
    var rig: Rig = undefined;
    try rig.init(.{ .verify = if (builtin.os.tag == .windows) "exit /b 0" else "exit 0" });
    defer rig.deinit();
    try rig.waitState(.done, 10_000);
    try testing.expect(rig.hasMail("sabaoth", &.{"Done (verify passed, round 1): did it"}));
}

test "a verify past its timeout is stopped with its children" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var rig: Rig = undefined;
    try rig.init(.{ .verify = "ping -n 30 127.0.0.1", .timeout_s = 3 });
    defer rig.deinit();
    const pid = try rig.verifyPid();
    // The ping runs for about 3 s before the timeout ends it.
    try testing.expect(try pingSeen(pid, 5_000));
    try rig.waitState(.working, 10_000);
    try testing.expect(rig.hasMail(gid, &.{"timed out after 3 s"}));
    try testing.expect(try pingGone(pid, 2_000));
}

test "a verify whose output passes the size limit is stopped, and says so" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var rig: Rig = undefined;
    // Prints forever. Inside cmd /c a for loop's variable takes one %.
    try rig.init(.{ .verify = "for /l %i in (0,0,1) do @echo xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx", .timeout_s = 600, .max_log_bytes = 64 * 1024 });
    defer rig.deinit();
    try rig.waitState(.working, 10_000);
    try testing.expect(rig.hasMail(gid, &.{ "verify failed (its output passed the size limit)", "verify stopped: its output passed 64 KiB\n" }));
    const st = try rig.tmp.dir.statFile(rt.io(), "shared/reviews/sabaoth~gated/round-1/verify.log", .{});
    try testing.expect(st.size > 64 * 1024);
    try testing.expect(st.size < 64 * 1024 + 4 * 1024 * 1024);
}

test "a verify that can't start is a failure with the reason" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var rig: Rig = undefined;
    try rig.init(.{ .verify = "exit /b 0", .cwd = "missing" });
    defer rig.deinit();
    try rig.waitState(.working, 10_000);
    try testing.expect(rig.hasMail(gid, &.{ "it couldn't start", "couldn't start in" }));
    try testing.expect(!rig.verifyRunning());
}

test "a verify whose thread can't start is a failure with the reason" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var rig: Rig = undefined;
    try rig.init(.{ .verify = "exit /b 0", .spawn_error = error.SystemResources });
    defer rig.deinit();
    try rig.waitState(.working, 10_000);
    try testing.expect(rig.hasMail(gid, &.{ "it couldn't start", "verify couldn't start: SystemResources" }));
    try testing.expect(!rig.verifyRunning());
}

test "a verify the boot rule can't start a thread for is a failure with the reason" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var rig: Rig = undefined;
    try rig.init(.{ .verify = "exit /b 0", .spawn_error = error.SystemResources, .start_runner = false });
    defer rig.deinit();
    // The runner was stopped when done ran, so only start's boot rule runs this verify.
    try testing.expectEqual(model.AgentState.in_review, rig.state());
    try testing.expect(rig.verifyRunning());
    try rig.runner.start();
    try rig.waitState(.working, 10_000);
    try testing.expect(rig.hasMail(gid, &.{ "it couldn't start", "verify couldn't start: SystemResources" }));
    try testing.expect(!rig.verifyRunning());
}

test "a verify that can't start reports its reason as valid UTF-8" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var rig: Rig = undefined;
    try rig.init(.{ .verify = "exit /b 0", .cwd = "missing", .note_line = "\xff\n" });
    defer rig.deinit();
    try rig.waitState(.working, 10_000);
    try testing.expect(rig.hasMail(gid, &.{"?\nverify couldn't start in"}));
    try testing.expect(!rig.ts.mlog.contains("was refused"));
}

test "a report core refuses is sent again with a short tail" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var rig: Rig = undefined;
    // A first line that isn't UTF-8, so core refuses the tail.
    try rig.init(.{ .verify = "exit /b 7", .note_line = "\xff\n" });
    defer rig.deinit();
    try rig.waitState(.working, 10_000);
    try testing.expect(rig.hasMail(gid, &.{ "verify failed (exit 7)", "(the output of this run couldn't be reported)" }));
    try testing.expect(rig.ts.mlog.contains("was refused"));
}

test "a report refused again is only logged" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var rig: Rig = undefined;
    // Core takes at most 10 bytes of text: neither the tail nor the short one fits.
    try rig.init(.{ .verify = "echo 0123456789abcdef & exit /b 7", .max_text_bytes = 10 });
    defer rig.deinit();
    const end = nowMs() + 10_000;
    while (!rig.ts.mlog.contains("was refused again")) {
        try testing.expect(nowMs() < end);
        sleepMs(20);
    }
    sleepMs(300);
    try testing.expectEqual(@as(usize, 2), rig.ts.mlog.count("was refused"));
    try testing.expectEqual(model.AgentState.in_review, rig.state());
    try testing.expect(rig.verifyRunning());
}

test "stop drops the runs waiting to be reported as unstarted, and the next start reports them" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const io = rt.io();
    var rig: Rig = undefined;
    // The runner is stopped while both call done, so start's boot rule queues both runs.
    try rig.init(.{ .verify = "exit /b 0", .spawn_error = error.SystemResources, .start_runner = false });
    defer rig.deinit();
    try rig.addGated2();
    // With the log held, the reporter stops at its first line, which comes before its stopped
    // check, so neither run can be reported before the stop.
    rig.ts.mlog.mutex.lockUncancelable(io);
    var held = true;
    defer if (held) rig.ts.mlog.mutex.unlock(io);
    try rig.runner.start();
    try testing.expectEqual(@as(usize, 2), rig.unstartedCount());
    // stop joins the reporter, which waits for the log, so it runs on a thread of its own.
    const stopper = try std.Thread.spawn(.{}, verify.VerifyRunner.stop, .{&rig.runner});
    while (!rig.runner.stopping.load(.acquire)) sleepMs(1);
    rig.ts.mlog.mutex.unlock(io);
    held = false;
    stopper.join();
    try testing.expectEqual(@as(usize, 0), rig.unstartedCount());
    try testing.expect(!rig.logHas("verify_finished"));
    for ([_][]const u8{ gid, gid2 }) |id| {
        try testing.expectEqual(model.AgentState.in_review, rig.stateOf(id));
        try testing.expect(rig.verifyRunningOf(id));
    }
    // The next start's boot rule queues both again, and this time they are reported.
    try rig.runner.start();
    for ([_][]const u8{ gid, gid2 }) |id| {
        try rig.waitStateOf(id, .working, 10_000);
        try testing.expect(rig.hasMail(id, &.{ "it couldn't start", "verify couldn't start: SystemResources" }));
    }
}

test "a run that replaces one waiting to be reported as unstarted takes its place" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const io = rt.io();
    var rig: Rig = undefined;
    // gated's run_verify is held at the gate, and the runner is stopped.
    try rig.init(.{ .verify = "ping -n 30 127.0.0.1 > nul", .gate = true, .start_runner = false, .spawn_error = error.SystemResources });
    defer rig.deinit();
    // With the log held, the reporter stops at its first line, which comes before its stopped
    // check.
    rig.ts.mlog.mutex.lockUncancelable(io);
    var held = true;
    defer if (held) rig.ts.mlog.mutex.unlock(io);
    // The boot rule's run for round 1 can't start a thread, so it waits to be reported.
    try rig.runner.start();
    try testing.expectEqual(@as(usize, 1), rig.unstartedCount());
    {
        rig.runner.mutex.lockUncancelable(io);
        defer rig.runner.mutex.unlock(io);
        rig.runner.spawn_error = null;
    }
    // The held run_verify, for the same round, replaces it with a run that starts.
    rig.gate.release();
    rig.ts.hub.drain();
    rig.ts.mlog.mutex.unlock(io);
    held = false;
    // The reporter takes a run off the list only once it is done with it.
    const end = nowMs() + 10_000;
    while (rig.unstartedCount() != 0) {
        try testing.expect(nowMs() < end);
        sleepMs(10);
    }
    _ = try rig.verifyPid();
    try testing.expectEqual(model.AgentState.in_review, rig.state());
    try testing.expect(rig.verifyRunning());
    try testing.expect(!rig.logHas("verify_finished"));
    try testing.expect(!rig.hasMail(gid, &.{"couldn't start"}));
}

test "a verify whose output can't be read still reports its exit code" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var rig: Rig = undefined;
    // The child deletes its own output file (detach.start shares it for delete).
    try rig.init(.{ .verify = "del ..\\shared\\reviews\\sabaoth~gated\\round-1\\verify.log & exit /b 3" });
    defer rig.deinit();
    try rig.waitState(.working, 10_000);
    try testing.expect(rig.hasMail(gid, &.{"exit 3"}));
    try testing.expectError(error.FileNotFound, rig.tmp.dir.access(rt.io(), "shared/reviews/sabaoth~gated/round-1/verify.log", .{}));
    try testing.expect(rig.hasMail(gid, &.{"couldn't be read"}));
}

test "pausing cancels a running verify, and nothing is reported" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var rig: Rig = undefined;
    try rig.init(.{ .verify = "ping -n 30 127.0.0.1" });
    defer rig.deinit();
    const pid = try rig.verifyPid();
    try testing.expect(try pingSeen(pid, 10_000));
    try rig.ts.ok(.user, .{ .pause = .{ .familiar = gid } });
    try testing.expect(try pingGone(pid, 2_000));
    sleepMs(500);
    try testing.expect(!rig.logHas("verify_finished"));
}

test "stop reports nothing, and the next start runs the verify again" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var rig: Rig = undefined;
    try rig.init(.{ .verify = "if exist marker (exit /b 0) else (type nul > marker & ping -n 30 127.0.0.1 > nul)" });
    defer rig.deinit();
    const end = nowMs() + 10_000;
    while (true) {
        rig.tmp.dir.access(rt.io(), "work/marker", .{}) catch {
            try testing.expect(nowMs() < end);
            sleepMs(20);
            continue;
        };
        break;
    }
    // Taken before the next start launches another child.
    const pid = try rig.verifyPid();
    try testing.expect(try pingSeen(pid, 10_000));
    rig.runner.stop();
    try testing.expect(!rig.logHas("verify_finished"));
    try testing.expect(rig.verifyRunning());
    try testing.expectEqual(model.AgentState.in_review, rig.state());
    try testing.expect(try pingGone(pid, 2_000));

    try rig.runner.start();
    try rig.waitState(.done, 10_000);
}

test "a run whose review ended before it began makes and runs nothing" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var rig: Rig = undefined;
    try rig.init(.{ .verify = "exit /b 0", .gate = true });
    defer rig.deinit();
    // gated's run_verify is held at the gate. The pause is applied first, and its cancel_verify
    // queues behind it, as with a Familiar lost between start's query and its begin.
    try rig.submit(.user, .{ .pause = .{ .familiar = gid } });
    try testing.expectEqual(model.AgentState.paused, rig.state());
    try testing.expect(!rig.verifyRunning());
    rig.gate.release();
    rig.ts.hub.drain();
    // Joins the run's thread, so all it was going to do is done.
    rig.runner.stop();
    try testing.expectError(error.FileNotFound, rig.tmp.dir.access(rt.io(), "shared/reviews/sabaoth~gated/round-1", .{}));
    try testing.expect(!rig.logHas("verify_finished"));
}

test "a run cancelled before it reaches its launch makes and runs nothing" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const io = rt.io();
    var rig: Rig = undefined;
    try rig.init(.{ .verify = "exit /b 0", .gate = true });
    defer rig.deinit();
    // The run's thread blocks in stillPending's query while the test holds the hub's lock, and
    // the Familiar is still waiting on its verify, so only the cancel flag can stop the run.
    rig.ts.hub.mutex.lockUncancelable(io);
    var locked = true;
    defer if (locked) rig.ts.hub.mutex.unlock(io);
    rig.gate.release();
    const end = nowMs() + 10_000;
    while (true) {
        rig.runner.mutex.lockUncancelable(io);
        const n = rig.runner.runs.items.len;
        if (n > 0) rig.runner.runs.items[0].cancel.store(true, .release);
        rig.runner.mutex.unlock(io);
        if (n > 0) break;
        try testing.expect(nowMs() < end);
        sleepMs(5);
    }
    rig.ts.hub.mutex.unlock(io);
    locked = false;
    rig.ts.hub.drain();
    // Joins the run's thread, so all it was going to do is done.
    rig.runner.stop();
    try testing.expectError(error.FileNotFound, rig.tmp.dir.access(io, "shared/reviews/sabaoth~gated/round-1", .{}));
    try testing.expectEqual(@as(u32, 0), rig.runner.last_pid.load(.acquire));
    try testing.expect(!rig.logHas("verify_finished"));
}

test "verify sees no PLEROMA_ variables" {
    var rig: Rig = undefined;
    const cmd = if (builtin.os.tag == .windows)
        "if defined PLEROMA_DATA (exit /b 5) else (exit /b 0)"
    else
        "if [ -n \"$PLEROMA_DATA\" ]; then exit 5; else exit 0; fi";
    try rig.init(.{ .verify = cmd, .extra_env = .{ "PLEROMA_DATA", "x" } });
    defer rig.deinit();
    try rig.waitState(.done, 10_000);
}

test "a child the verify leaves running is ended when it exits" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var rig: Rig = undefined;
    try rig.init(.{ .verify = "start /b ping -n 30 127.0.0.1 > nul & exit /b 0" });
    defer rig.deinit();
    try rig.waitState(.done, 10_000);
    // The ping lives only an instant, so there is no seeing it first.
    try testing.expect(try pingGone(try rig.verifyPid(), 2_000));
}
