const std = @import("std");
const platform = @import("../platform.zig");
const config = @import("../config.zig");
const up = @import("up.zig");
const fake_rex = @import("../rex/fake.zig");
const testkit = @import("../server/testkit.zig");
const model = @import("../core/model.zig");
const state_mod = @import("../core/state.zig");

const testing = std.testing;
const gpa = testing.allocator;

const exe = if (platform.is_windows) "C:\\fake\\pleroma.exe" else "/fake/pleroma";
const data = if (platform.is_windows) "C:\\fake\\data" else "/fake/data";
const sep = std.fs.path.sep_str;
const logs_line = "logs: " ++ data ++ sep ++ "pleroma.log, " ++ data ++ sep ++ "serve.err, " ++ data ++ sep ++ "keys.log\n";
const logs_line_no_keys = "logs: " ++ data ++ sep ++ "pleroma.log, " ++ data ++ sep ++ "serve.err\n";
const in_job_text = "this shell runs in a Windows job that serve and keys can't leave; run pleroma up from a Rex tab";

const Started = struct { which: up.Background, pid: u32 };

/// The answers the Probe gives; the test sets them. Nothing here sleeps or touches a process.
/// Its start, kill, shutdown and stopKeys calls are also written into the FakeRex's call list
/// as "probe ...", and its wakeAeons calls as "wakeAeons", so one ordered log holds both.
const FakeProbe = struct {
    rex: ?*fake_rex.FakeRex = null,
    serve_alive: bool = false,
    /// serveAlive turns true after this many sleepMs calls.
    alive_after_sleeps: ?u32 = null,
    keys_running: bool = false,
    pid: ?u32 = 4242,
    /// serveGone is true from this poll on (1-based).
    gone_on_poll: u32 = 1,
    gone_polls: u32 = 0,
    sleeps: u32 = 0,
    shutdowns: u32 = 0,
    /// shutdown() turns serveAlive false at once, as serve removing server.json does.
    shutdown_drops_alive: bool = true,
    /// gone_polls when the first closeWindow ran.
    polls_at_first_close: ?u32 = null,
    /// shutdown()'s answer: false is a refused POST.
    shutdown_ok: bool = true,
    /// uiExeFound's answer.
    ui_found: bool = true,

    /// start() calls, pids 5001 and up, and kill() calls.
    starts: [4]Started = undefined,
    n_starts: usize = 0,
    kills: [4]u32 = undefined,
    n_kills: usize = 0,
    /// A started serve that exits: visible at the poll after after_polls polls.
    serve_exit: ?struct { after_polls: u32, code: u32 } = null,
    serve_exit_polls: u32 = 0,
    /// A started keys holds its mutex from this many keysRunning polls after start; null never.
    keys_holds_after_polls: ?u32 = 1,
    keys_pending: bool = false,
    keys_start_polls: u32 = 0,
    /// A started keys has exited with this code.
    keys_exit_code: ?u32 = null,
    /// stopKeys()'s answer: false is a keys that doesn't know the event.
    stop_known: bool = true,
    /// After a stopKeys that was known, keys lets go at this keysRunning poll; null never.
    keys_releases_after_polls: ?u32 = 1,
    keys_releasing: bool = false,
    keys_release_polls: u32 = 0,
    stop_keys_calls: u32 = 0,
    serve_start_error: ?anyerror = null,
    keys_start_error: ?anyerror = null,
    /// serveProcess's answer: the pid of a live serve server.json names, answering or not.
    serve_process: ?u32 = null,
    /// endServe()'s answer: false is a process that didn't end within its 5 s.
    end_serve_ok: bool = true,
    /// endServe() calls, by pid.
    end_serves: [4]u32 = undefined,
    n_end_serves: usize = 0,
    keys_supported: bool = true,
    ui_mode: config.UiMode = .auto,
    ui_open_in_rex: bool = true,
    ui_cmd_display: ?[]const u8 = null,

    fn probe(self: *FakeProbe) up.Probe {
        return .{
            .ctx = self,
            .serveAlive = serveAlive,
            .servePid = servePid,
            .serveGone = serveGone,
            .serveProcess = serveProcess,
            .endServe = endServe,
            .keysRunning = keysRunning,
            .shutdown = shutdown,
            .sleepMs = sleepMs,
            .uiExeFound = uiExeFound,
            .start = start,
            .exitCode = exitCode,
            .kill = kill,
            .stopKeys = stopKeys,
            .keys_supported = self.keys_supported,
            .ui_mode = self.ui_mode,
            .ui_open_in_rex = self.ui_open_in_rex,
            .ui_cmd_display = self.ui_cmd_display,
            .wakeAeons = wakeAeons,
        };
    }
    fn from(ctx: ?*anyopaque) *FakeProbe {
        return @ptrCast(@alignCast(ctx.?));
    }
    fn log(self: *FakeProbe, line: []const u8) void {
        const r = self.rex orelse return;
        r.calls.append(r.store.allocator(), line) catch @panic("oom");
    }
    fn serveAlive(ctx: ?*anyopaque) bool {
        return from(ctx).serve_alive;
    }
    fn servePid(ctx: ?*anyopaque) ?u32 {
        return from(ctx).pid;
    }
    fn serveGone(ctx: ?*anyopaque, pid: u32) bool {
        const self = from(ctx);
        std.debug.assert(pid == self.pid.?);
        self.gone_polls += 1;
        return self.gone_polls >= self.gone_on_poll;
    }
    fn serveProcess(ctx: ?*anyopaque) ?u32 {
        return from(ctx).serve_process;
    }
    fn endServe(ctx: ?*anyopaque, pid: u32) bool {
        const self = from(ctx);
        self.log("probe endServe");
        self.end_serves[self.n_end_serves] = pid;
        self.n_end_serves += 1;
        return self.end_serve_ok;
    }
    fn keysRunning(ctx: ?*anyopaque) bool {
        const self = from(ctx);
        if (self.keys_pending) {
            self.keys_start_polls += 1;
            if (self.keys_holds_after_polls) |n| if (self.keys_start_polls >= n) {
                self.keys_running = true;
                self.keys_pending = false;
            };
        }
        if (self.keys_releasing) {
            self.keys_release_polls += 1;
            if (self.keys_releases_after_polls) |n| if (self.keys_release_polls >= n) {
                self.keys_running = false;
                self.keys_releasing = false;
            };
        }
        return self.keys_running;
    }
    fn shutdown(ctx: ?*anyopaque) bool {
        const self = from(ctx);
        self.shutdowns += 1;
        self.log("probe shutdown");
        if (!self.shutdown_ok) return false;
        if (self.shutdown_drops_alive) self.serve_alive = false;
        return true;
    }
    fn uiExeFound(ctx: ?*anyopaque) bool {
        return from(ctx).ui_found;
    }
    fn sleepMs(ctx: ?*anyopaque, ms: u32) void {
        _ = ms;
        const self = from(ctx);
        self.sleeps += 1;
        if (self.alive_after_sleeps) |n| if (self.sleeps >= n) {
            self.serve_alive = true;
        };
    }
    fn start(ctx: ?*anyopaque, which: up.Background) anyerror!u32 {
        const self = from(ctx);
        switch (which) {
            .serve => {
                self.log("probe start serve");
                if (self.serve_start_error) |e| return e;
            },
            .keys => {
                self.log("probe start keys");
                if (self.keys_start_error) |e| return e;
                self.keys_pending = true;
                self.keys_start_polls = 0;
            },
        }
        const pid: u32 = 5001 + @as(u32, @intCast(self.n_starts));
        self.starts[self.n_starts] = .{ .which = which, .pid = pid };
        self.n_starts += 1;
        return pid;
    }
    fn exitCode(ctx: ?*anyopaque, pid: u32) ?u32 {
        const self = from(ctx);
        for (self.starts[0..self.n_starts]) |s| {
            if (s.pid != pid) continue;
            switch (s.which) {
                .serve => {
                    const e = self.serve_exit orelse return null;
                    self.serve_exit_polls += 1;
                    return if (self.serve_exit_polls > e.after_polls) e.code else null;
                },
                .keys => return self.keys_exit_code,
            }
        }
        return null;
    }
    fn kill(ctx: ?*anyopaque, pid: u32) void {
        const self = from(ctx);
        self.log("probe kill");
        self.kills[self.n_kills] = pid;
        self.n_kills += 1;
    }
    fn stopKeys(ctx: ?*anyopaque) bool {
        const self = from(ctx);
        self.stop_keys_calls += 1;
        self.log("probe stopKeys");
        if (self.stop_known) self.keys_releasing = true;
        return self.stop_known;
    }
    fn wakeAeons(ctx: ?*anyopaque) void {
        from(ctx).log("wakeAeons");
    }
};

const Rig = struct {
    rex: fake_rex.FakeRex,
    probe: FakeProbe = .{},
    arena_state: std.heap.ArenaAllocator,

    fn init() Rig {
        return .{ .rex = .init(gpa), .arena_state = .init(gpa) };
    }
    fn deinit(self: *Rig) void {
        self.arena_state.deinit();
        self.rex.deinit();
    }
    fn arena(self: *Rig) std.mem.Allocator {
        return self.arena_state.allocator();
    }
    fn deps(self: *Rig) up.Deps {
        self.probe.rex = &self.rex;
        return .{ .rex = self.rex.rex(), .probe = self.probe.probe(), .exe = exe, .data = data };
    }
    /// A session labelled label.
    fn session(self: *Rig, label: []const u8) ![]const u8 {
        return (try self.rex.rex().newSession(self.arena(), label)).session;
    }
    fn tab(self: *Rig, session_id: []const u8, label: []const u8) !@import("../rex/rex.zig").Tab {
        return self.rex.rex().openTab(self.arena(), session_id, label, data, &.{ "x", "y" });
    }
};

fn expectNames(expected: []const []const u8, actual: []const []const u8) !void {
    try testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |e, a| try testing.expectEqualStrings(e, a);
}

test "up starts serve and keys in the background and opens only the UI tab, and a second up starts nothing" {
    var rig = Rig.init();
    defer rig.deinit();
    rig.probe.alive_after_sleeps = 2;

    const first = try up.up(rig.arena(), rig.deps());
    try testing.expect(first.session != null);
    try expectNames(&.{ "serve", "UI", "keys" }, first.started);
    try expectNames(&.{}, first.kept);
    try testing.expectEqual(@as(usize, 2), rig.probe.n_starts);
    try testing.expectEqual(up.Background.serve, rig.probe.starts[0].which);
    try testing.expectEqual(up.Background.keys, rig.probe.starts[1].which);
    try testing.expectEqual(@as(usize, 1), rig.rex.callCount("newSession Pleroma"));
    // The new session's initial shell window goes once the UI tab is open.
    try testing.expectEqual(@as(usize, 1), rig.rex.callCount("closeWindow session:1 window:1.0"));
    try testing.expect(rig.rex.callIndex("openTab").? < rig.rex.callIndex("closeWindow").?);

    const tabs = try rig.rex.openTabs(rig.arena());
    try testing.expectEqual(@as(usize, 1), tabs.len);
    try testing.expectEqualStrings(first.session.?, tabs[0].session);
    try testing.expectEqualStrings("Pleroma · UI", tabs[0].label);
    try testing.expectEqualStrings(data, tabs[0].cwd);
    try testing.expectEqual(@as(usize, 4), tabs[0].argv.len);
    try testing.expectEqualStrings(exe, tabs[0].argv[0]);
    try testing.expectEqualStrings("ui", tabs[0].argv[1]);
    try testing.expectEqualStrings("--data", tabs[0].argv[2]);
    try testing.expectEqualStrings(data, tabs[0].argv[3]);
    // serve was polled until it answered: twice here, 250 ms apart in real time.
    try testing.expectEqual(@as(u32, 2), rig.probe.sleeps);

    // serve answers and keys holds its mutex now.
    const second = try up.up(rig.arena(), rig.deps());
    try expectNames(&.{}, second.started);
    try expectNames(&.{ "serve", "UI", "keys" }, second.kept);
    try testing.expectEqualStrings(first.session.?, second.session.?);
    try testing.expectEqual(@as(usize, 2), rig.probe.n_starts);
    try testing.expectEqual(@as(usize, 1), rig.rex.callCount("openTab"));
    try testing.expectEqual(@as(usize, 1), rig.rex.callCount("newSession"));
}

test "up without pleroma-ui.exe makes no session, and still starts serve and keys" {
    var rig = Rig.init();
    defer rig.deinit();
    rig.probe.alive_after_sleeps = 1;
    rig.probe.ui_found = false;

    const report = try up.up(rig.arena(), rig.deps());
    try testing.expectEqual(@as(usize, 0), rig.rex.callCount("newSession"));
    try testing.expect(report.session == null);
    try testing.expect(report.ui_missing);
    try expectNames(&.{ "serve", "keys" }, report.started);
    try testing.expectEqual(@as(usize, 2), rig.probe.n_starts);
    try testing.expectEqual(@as(usize, 0), rig.rex.callCount("openTab"));
    try testing.expectEqualStrings("serve: started\nUI: " ++ platform.ui_exe_name ++ " not found (run bun run build in ui/, then pleroma install)\nkeys: started\n" ++ logs_line, try up.formatUp(rig.arena(), report, data));
}

test "up keeps live old-layout serve and keys tabs, and closes dead ones only after the UI is open" {
    {
        var rig = Rig.init();
        defer rig.deinit();
        rig.probe.serve_alive = true;
        rig.probe.keys_running = true;
        const s = try rig.session("Pleroma");
        _ = try rig.tab(s, "Pleroma · serve");
        _ = try rig.tab(s, "Pleroma · keys");
        _ = try rig.tab(s, "Pleroma · UI");
        const report = try up.up(rig.arena(), rig.deps());
        try expectNames(&.{ "serve", "UI", "keys" }, report.kept);
        try testing.expectEqual(@as(usize, 0), rig.rex.callCount("closeWindow"));
        try testing.expectEqual(@as(usize, 0), rig.probe.n_starts);
    }
    var rig = Rig.init();
    defer rig.deinit();
    rig.probe.alive_after_sleeps = 1;
    const s = try rig.session("Pleroma");
    const serve_tab = try rig.tab(s, "Pleroma · serve");
    const keys_tab = try rig.tab(s, "Pleroma · keys");
    rig.rex.setAlive(serve_tab.block, false);
    rig.rex.setAlive(keys_tab.block, false);

    const report = try up.up(rig.arena(), rig.deps());
    try expectNames(&.{ "serve", "UI", "keys" }, report.started);
    try testing.expectEqual(@as(usize, 2), rig.rex.callCount("closeWindow"));
    const opened = rig.rex.callIndex("openTab session:1 Pleroma · UI").?;
    try testing.expect(opened < rig.rex.callIndex("closeWindow session:1 window:1").?);
    try testing.expect(opened < rig.rex.callIndex("closeWindow session:1 window:2").?);
}

test "up stops a serve it started that never answers" {
    var rig = Rig.init();
    defer rig.deinit();

    try testing.expectError(error.ServeDidntStart, up.up(rig.arena(), rig.deps()));
    // 15 s in 250 ms steps, then the serve it started is killed.
    try testing.expectEqual(@as(u32, 60), rig.probe.sleeps);
    try testing.expectEqual(@as(usize, 1), rig.probe.n_kills);
    try testing.expectEqual(@as(u32, 5001), rig.probe.kills[0]);
    try testing.expectEqual(@as(usize, 1), rig.probe.n_starts);
    try testing.expectEqual(@as(usize, 0), rig.rex.callCount("openTab"));
    try testing.expectEqual(@as(usize, 0), rig.rex.callCount("closeWindow"));
    const message = try up.failureMessage(rig.arena(), error.ServeDidntStart, data);
    try testing.expectEqualStrings("serve didn't answer within 15 s and was stopped; see " ++ data ++ sep ++ "serve.err and " ++ data ++ sep ++ "pleroma.log", message);
}

test "up fails at once when the new serve exits, and names the folder another serve holds" {
    {
        var rig = Rig.init();
        defer rig.deinit();
        rig.probe.serve_exit = .{ .after_polls = 1, .code = 1 };
        try testing.expectError(error.ServeExited, up.up(rig.arena(), rig.deps()));
        try testing.expect(rig.probe.sleeps <= 1);
        try testing.expectEqual(@as(usize, 0), rig.probe.n_kills);
        try testing.expectEqual(@as(usize, 0), rig.rex.callCount("openTab"));
        const message = try up.failureMessage(rig.arena(), error.ServeExited, data);
        try testing.expectEqualStrings("serve exited at once; see " ++ data ++ sep ++ "serve.err and " ++ data ++ sep ++ "pleroma.log", message);
    }
    // Exit 3: another serve holds the folder. up waits out the rest of the 15 s for it to answer.
    {
        var rig = Rig.init();
        defer rig.deinit();
        rig.probe.serve_exit = .{ .after_polls = 1, .code = 3 };
        try testing.expectError(error.ServeHeld, up.up(rig.arena(), rig.deps()));
        try testing.expectEqual(@as(u32, 60), rig.probe.sleeps);
        try testing.expectEqual(@as(usize, 0), rig.probe.n_kills);
        // The exit is read once; after it, only serveAlive is polled.
        try testing.expectEqual(@as(u32, 2), rig.probe.serve_exit_polls);
        try testing.expectEqual(@as(usize, 1), rig.probe.n_starts);
        try testing.expectEqual(@as(usize, 0), rig.rex.callCount("openTab"));
        const message = try up.failureMessage(rig.arena(), error.ServeHeld, data);
        if (platform.is_windows) {
            try testing.expectEqualStrings("another serve holds C:\\fake\\data but doesn't answer; run pleroma down to end it, or, if down can't find it, end the pleroma.exe with \"serve\" in its command line (Task Manager, Details); C:\\fake\\data\\pleroma.log may say why", message);
        } else {
            try testing.expect(std.mem.indexOf(u8, message, "kill <pid>") != null);
        }
    }
    // The holder answers 3 sleeps after the exit: serve is kept, not started, and up goes on.
    var rig = Rig.init();
    defer rig.deinit();
    rig.probe.serve_exit = .{ .after_polls = 1, .code = 3 };
    rig.probe.alive_after_sleeps = 4;
    const report = try up.up(rig.arena(), rig.deps());
    try expectNames(&.{"serve"}, report.kept);
    try expectNames(&.{ "UI", "keys" }, report.started);
    try testing.expectEqual(@as(u32, 4), rig.probe.sleeps);
    try testing.expectEqual(@as(u32, 2), rig.probe.serve_exit_polls);
    try testing.expectEqual(@as(usize, 0), rig.probe.n_kills);
    try testing.expectEqual(@as(usize, 2), rig.probe.n_starts);
    try testing.expectEqual(up.Background.keys, rig.probe.starts[1].which);
    try testing.expectEqual(@as(usize, 1), rig.rex.callCount("openTab"));
    try testing.expectEqualStrings("serve: already running\nUI: started\nkeys: started\nsession: session:1\n" ++ logs_line, try up.formatUp(rig.arena(), report, data));
}

test "up passes a launch refusal through and opens nothing" {
    var rig = Rig.init();
    defer rig.deinit();
    rig.probe.serve_start_error = error.InJob;
    try testing.expectError(error.InJob, up.up(rig.arena(), rig.deps()));
    try testing.expectEqual(@as(usize, 0), rig.rex.callCount("openTab"));
    try testing.expectEqual(@as(usize, 0), rig.rex.callCount("closeWindow"));
    try testing.expectEqualStrings(in_job_text, try up.failureMessage(rig.arena(), error.InJob, data));
    // The launcher's other refusals.
    try testing.expectEqualStrings("can't write serve.err or keys.log in " ++ data, try up.failureMessage(rig.arena(), error.OutputUnwritable, data));
    const launch_msg = if (platform.is_windows)
        "Windows refused to start pleroma.exe in the background"
    else
        "the OS refused to start pleroma in the background";
    try testing.expectEqualStrings(launch_msg, try up.failureMessage(rig.arena(), error.LaunchFailed, data));
}

test "up still returns its report when a dead leftover tab won't close" {
    var rig = Rig.init();
    defer rig.deinit();
    rig.probe.alive_after_sleeps = 1;
    const s = try rig.session("Pleroma");
    const serve_tab = try rig.tab(s, "Pleroma · serve");
    const keys_tab = try rig.tab(s, "Pleroma · keys");
    rig.rex.setAlive(serve_tab.block, false);
    rig.rex.setAlive(keys_tab.block, false);
    // The session was there, so no initial window goes: the first closeWindow is the dead serve tab's.
    rig.rex.failNext("closeWindow", error.RexFailed);

    const report = try up.up(rig.arena(), rig.deps());
    try expectNames(&.{ "serve", "UI", "keys" }, report.started);
    try testing.expectEqualStrings(s, report.session.?);
    // The serve tab stays; the keys tab's close still ran.
    try testing.expectEqual(@as(usize, 2), rig.rex.callCount("closeWindow"));
    try testing.expect(rig.rex.callIndex("closeWindow session:1 window:1").? < rig.rex.callIndex("closeWindow session:1 window:2").?);
}

test "up reports a keys that didn't take its mutex, and goes on" {
    {
        var rig = Rig.init();
        defer rig.deinit();
        rig.probe.serve_alive = true;
        rig.probe.keys_holds_after_polls = null;
        const report = try up.up(rig.arena(), rig.deps());
        try testing.expect(report.keys_failed);
        try testing.expect(report.keys_reason == null);
        try testing.expectEqual(@as(u32, 20), rig.probe.sleeps);
        try testing.expectEqual(@as(usize, 1), rig.probe.n_kills);
        try testing.expectEqual(@as(u32, 5001), rig.probe.kills[0]);
        try expectNames(&.{"UI"}, report.started);
        try testing.expectEqualStrings("serve: already running\nUI: started\nkeys: didn't start; see " ++ data ++ sep ++ "keys.log\nsession: session:1\n" ++ logs_line, try up.formatUp(rig.arena(), report, data));
    }
    {
        var rig = Rig.init();
        defer rig.deinit();
        rig.probe.serve_alive = true;
        rig.probe.keys_holds_after_polls = null;
        rig.probe.keys_exit_code = 1;
        const report = try up.up(rig.arena(), rig.deps());
        try testing.expect(report.keys_failed);
        try testing.expectEqual(@as(usize, 0), rig.probe.n_kills);
        try testing.expectEqual(@as(u32, 0), rig.probe.sleeps);
    }
    var rig = Rig.init();
    defer rig.deinit();
    rig.probe.serve_alive = true;
    rig.probe.keys_start_error = error.InJob;
    const report = try up.up(rig.arena(), rig.deps());
    try testing.expect(report.keys_failed);
    try testing.expectEqualStrings(in_job_text, report.keys_reason.?);
    try expectNames(&.{"UI"}, report.started);
    try testing.expectEqual(@as(usize, 1), rig.rex.callCount("openTab"));
    const text = try up.formatUp(rig.arena(), report, data);
    try testing.expectEqualStrings("serve: already running\nUI: started\nkeys: didn't start: " ++ in_job_text ++ "\nsession: session:1\n" ++ logs_line, text);
}

test "backgroundEnv drops the agent identity and the caller's Rex block, and keeps the rest" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env = std.process.Environ.Map.init(arena);
    try env.put("PLEROMA_AGENT", "ada");
    try env.put("pleroma_token", "secret");
    try env.put("PLEROMA_ROLE", "worker");
    try env.put("PLEROMA_DATA", "C:\\fake\\data");
    try env.put("Path", "C:\\Windows");
    try env.put("REX_BLOCK", "block:1");
    try env.put("REX_SERVER", "npipe:////./pipe/rex-1");
    const clean = try up.backgroundEnv(arena, &env);
    try testing.expect(clean.get("PLEROMA_AGENT") == null);
    try testing.expect(clean.get("PLEROMA_TOKEN") == null);
    try testing.expect(clean.get("PLEROMA_ROLE") == null);
    try testing.expectEqualStrings("C:\\fake\\data", clean.get("PLEROMA_DATA").?);
    try testing.expectEqualStrings("C:\\Windows", clean.get("Path").?);
    // The tab up was typed in may close; rex.com still needs the server.
    try testing.expect(clean.get("REX_BLOCK") == null);
    try testing.expectEqualStrings("npipe:////./pipe/rex-1", clean.get("REX_SERVER").?);
    // The original is untouched.
    try testing.expectEqualStrings("ada", env.get("PLEROMA_AGENT").?);
}

test "down stops serve, then keys, then touches Rex" {
    var rig = Rig.init();
    defer rig.deinit();
    rig.probe.serve_alive = true;
    rig.probe.keys_running = true;
    const s = try rig.session("Pleroma");
    _ = try rig.tab(s, "Pleroma · UI");
    _ = try rig.tab(s, "notes");
    const archon = try rig.session("Archon Ada");
    _ = try rig.tab(archon, "Pleroma · UI");

    const report = try up.down(rig.arena(), rig.deps());
    const shutdown_at = rig.rex.callIndex("probe shutdown").?;
    const stop_at = rig.rex.callIndex("probe stopKeys").?;
    try testing.expect(shutdown_at < stop_at);
    try testing.expect(stop_at < rig.rex.callIndex("listSessions").?);
    try testing.expect(report.serve_stopped);
    try testing.expect(report.keys_stopped);
    try testing.expect(!report.keys_stuck);
    try expectNames(&.{"UI"}, report.closed);
    try testing.expectEqual(@as(usize, 1), rig.rex.callCount("closeWindow"));
    try testing.expect(rig.rex.hasCall("closeWindow session:1 window:1"));
    try testing.expectEqual(@as(usize, 0), rig.rex.callCount("closeWindow session:2"));
    try testing.expectEqual(@as(usize, 0), rig.rex.callCount("killSession"));
}

test "down closes old-layout serve and keys tabs, in every Pleroma session" {
    {
        var rig = Rig.init();
        defer rig.deinit();
        rig.probe.serve_alive = true;
        const a = try rig.session("Pleroma");
        const b = try rig.session("Pleroma");
        _ = try rig.tab(a, "Pleroma · serve");
        _ = try rig.tab(a, "Pleroma · UI");
        _ = try rig.tab(b, "Pleroma · keys");
        const report = try up.down(rig.arena(), rig.deps());
        try expectNames(&.{ "serve", "UI", "keys" }, report.closed);
        try testing.expectEqualStrings(a, report.session.?);
        try testing.expectEqual(@as(usize, 3), rig.rex.callCount("closeWindow"));
    }
    // serve that won't stop keeps its tab, as before.
    var rig = Rig.init();
    defer rig.deinit();
    rig.probe.serve_alive = true;
    rig.probe.gone_on_poll = 1_000_000;
    const s = try rig.session("Pleroma");
    _ = try rig.tab(s, "Pleroma · serve");
    _ = try rig.tab(s, "Pleroma · keys");
    const report = try up.down(rig.arena(), rig.deps());
    try expectNames(&.{"keys"}, report.closed);
    try expectNames(&.{"serve"}, report.kept);
    try testing.expectEqual(@as(usize, 0), rig.rex.callCount("closeWindow session:1 window:1"));
}

test "down stops keys even when Rex fails" {
    var rig = Rig.init();
    defer rig.deinit();
    rig.probe.keys_running = true;
    rig.rex.failNext("listSessions", error.RexFailed);
    const report = try up.down(rig.arena(), rig.deps());
    try testing.expect(report.keys_stopped);
    try testing.expect(report.rex_error != null);
}

const ReleaseKeys = struct {
    rig: *Rig,
    sleeps_at_close: ?u32 = null,
    /// Makes the next listWindows fail, so a Rex failure follows the keys tab's closing.
    then_fail: bool = false,
    fn hook(ctx: ?*anyopaque) void {
        const self: *ReleaseKeys = @ptrCast(@alignCast(ctx.?));
        self.sleeps_at_close = self.rig.probe.sleeps;
        self.rig.probe.keys_running = false;
        if (self.then_fail) self.rig.rex.failNext("listWindows", error.RexFailed);
    }
};

test "down closes the tab of a keys that doesn't know the stop event, then sees it gone" {
    {
        var rig = Rig.init();
        defer rig.deinit();
        rig.probe.keys_running = true;
        rig.probe.stop_known = false;
        const s = try rig.session("Pleroma");
        _ = try rig.tab(s, "Pleroma · keys");
        var release: ReleaseKeys = .{ .rig = &rig };
        rig.rex.onNextCall("closeWindow", &release, ReleaseKeys.hook);

        const report = try up.down(rig.arena(), rig.deps());
        try testing.expectEqual(@as(u32, 0), release.sleeps_at_close.?);
        try testing.expect(report.keys_stopped);
        try testing.expect(!report.keys_stuck);
        try expectNames(&.{"keys"}, report.closed);
    }
    // Even when Rex fails after the keys tab was closed.
    {
        var rig = Rig.init();
        defer rig.deinit();
        rig.probe.keys_running = true;
        rig.probe.stop_known = false;
        const s = try rig.session("Pleroma");
        _ = try rig.tab(s, "Pleroma · keys");
        _ = try rig.session("Pleroma");
        var release: ReleaseKeys = .{ .rig = &rig, .then_fail = true };
        rig.rex.onNextCall("closeWindow", &release, ReleaseKeys.hook);
        // The second Pleroma session's listWindows fails after the keys tab went.
        const report = try up.down(rig.arena(), rig.deps());
        try testing.expect(report.rex_error != null);
        try testing.expect(report.keys_stopped);
        try testing.expect(!report.keys_stuck);
    }
    // A keys that knew the event and never lets go: 20 sleeps in all, no second wait.
    var rig = Rig.init();
    defer rig.deinit();
    rig.probe.keys_running = true;
    rig.probe.keys_releases_after_polls = null;
    const s = try rig.session("Pleroma");
    _ = try rig.tab(s, "Pleroma · keys");
    const report = try up.down(rig.arena(), rig.deps());
    try testing.expect(report.keys_stuck);
    try testing.expect(!report.keys_stopped);
    try testing.expectEqual(@as(u32, 20), rig.probe.sleeps);
    try expectNames(&.{"keys"}, report.closed);
}

test "down says how to stop a keys it can't reach" {
    var rig = Rig.init();
    defer rig.deinit();
    rig.probe.keys_running = true;
    rig.probe.stop_known = false;
    const report = try up.down(rig.arena(), rig.deps());
    try testing.expect(report.keys_stuck);
    try testing.expect(!report.keys_stopped);
    try testing.expectEqual(@as(u32, 0), rig.probe.sleeps);
    const down_msg = try up.formatDown(rig.arena(), report);
    if (platform.is_windows) {
        try testing.expectEqualStrings("keys: still running; press Ctrl+C where it runs, or end the pleroma.exe with \"keys\" in its command line (Task Manager, Details)\n", down_msg);
    } else {
        try testing.expect(std.mem.indexOf(u8, down_msg, "kill <pid>") != null);
    }
}

test "up closes a dead serve tab while serve answers, and keeps one Rex couldn't check" {
    var rig = Rig.init();
    defer rig.deinit();
    rig.probe.serve_alive = true;
    rig.probe.keys_running = true;
    const s = try rig.session("Pleroma");
    _ = try rig.tab(s, "Pleroma · serve");
    const dead = try rig.tab(s, "Pleroma · serve");
    _ = try rig.tab(s, "Pleroma · UI");
    rig.rex.setAlive(dead.block, false);
    // The first processAlive (the first serve tab) fails.
    rig.rex.failNext("processAlive", error.RexFailed);

    _ = try up.up(rig.arena(), rig.deps());
    try testing.expectEqual(@as(usize, 1), rig.rex.callCount("closeWindow"));
    try testing.expect(rig.rex.hasCall("closeWindow session:1 window:2"));
}

test "down waits for serve's process, not its server.json" {
    var rig = Rig.init();
    defer rig.deinit();
    rig.probe.serve_alive = true;
    rig.probe.gone_on_poll = 3;
    const s = try rig.session("Pleroma");
    _ = try rig.tab(s, "Pleroma · serve");
    var late: Late = .{ .rig = &rig };
    rig.rex.onNextCall("closeWindow", &late, Late.hook);

    const report = try up.down(rig.arena(), rig.deps());
    // serveAlive went false at the shutdown; the third serveGone poll is the first that says the process ended.
    try testing.expect(report.serve_stopped);
    try testing.expectEqual(@as(u32, 3), rig.probe.gone_polls);
    try testing.expectEqual(@as(u32, 3), rig.probe.polls_at_first_close.?);
    try testing.expectEqual(@as(u32, 2), rig.probe.sleeps);
    try expectNames(&.{"serve"}, report.closed);
}

const Late = struct {
    rig: *Rig,
    fn hook(ctx: ?*anyopaque) void {
        const self: *Late = @ptrCast(@alignCast(ctx.?));
        if (self.rig.probe.polls_at_first_close == null) self.rig.probe.polls_at_first_close = self.rig.probe.gone_polls;
    }
};

test "down says how to end a serve that won't stop" {
    {
        var rig = Rig.init();
        defer rig.deinit();
        rig.probe.serve_alive = true;
        rig.probe.gone_on_poll = 1_000_000;
        const s = try rig.session("Pleroma");
        _ = try rig.tab(s, "Pleroma · serve");
        _ = try rig.tab(s, "Pleroma · UI");
        const report = try up.down(rig.arena(), rig.deps());
        try testing.expect(report.serve_stuck);
        try testing.expect(!report.serve_stopped);
        try testing.expectEqual(@as(?u32, 4242), report.serve_pid);
        // A serve that answered is never killed.
        try testing.expectEqual(@as(usize, 0), rig.probe.n_end_serves);
        // 10 s in 250 ms steps.
        try testing.expectEqual(@as(u32, 40), rig.probe.sleeps);
        try expectNames(&.{"UI"}, report.closed);
        try expectNames(&.{"serve"}, report.kept);
        try testing.expectEqual(@as(usize, 0), rig.rex.callCount("closeWindow session:1 window:1"));
        const msg1 = try up.formatDown(rig.arena(), report);
        if (platform.is_windows) {
            try testing.expectEqualStrings("serve: didn't stop; it is still running (pid 4242). End the pleroma.exe with \"serve\" in its command line (Task Manager, Details)\nkept tab: serve\nclosed tab: UI\n", msg1);
        } else {
            try testing.expect(std.mem.indexOf(u8, msg1, "kill 4242") != null);
        }
    }
    // No pid in server.json, and the shutdown refused: the same line without the pid.
    var rig = Rig.init();
    defer rig.deinit();
    rig.probe.serve_alive = true;
    rig.probe.pid = null;
    rig.probe.shutdown_ok = false;
    const report = try up.down(rig.arena(), rig.deps());
    try testing.expect(report.serve_stuck);
    try testing.expect(report.serve_pid == null);
    const msg2 = try up.formatDown(rig.arena(), report);
    if (platform.is_windows) {
        try testing.expectEqualStrings("serve: didn't stop; it is still running. End the pleroma.exe with \"serve\" in its command line (Task Manager, Details)\n", msg2);
    } else {
        try testing.expect(std.mem.indexOf(u8, msg2, "kill <pid>") != null);
    }
}

test "down ends a serve that doesn't answer" {
    var rig = Rig.init();
    defer rig.deinit();
    rig.probe.serve_process = 4242;
    const s = try rig.session("Pleroma");
    _ = try rig.tab(s, "Pleroma · serve");
    _ = try rig.tab(s, "Pleroma · UI");
    const report = try up.down(rig.arena(), rig.deps());
    try testing.expectEqual(@as(usize, 1), rig.probe.n_end_serves);
    try testing.expectEqual(@as(u32, 4242), rig.probe.end_serves[0]);
    try testing.expectEqual(@as(u32, 0), rig.probe.shutdowns);
    try testing.expectEqual(@as(?u32, 4242), report.serve_ended);
    try testing.expect(!report.serve_stuck);
    try testing.expect(!report.serve_stopped);
    // Then the tab steps run as usual; serve's process has ended, so its tab goes too.
    try testing.expect(rig.rex.callIndex("probe endServe").? < rig.rex.callIndex("listSessions").?);
    try expectNames(&.{ "serve", "UI" }, report.closed);
    try expectNames(&.{}, report.kept);
    try testing.expectEqualStrings("serve: didn't answer; ended its process (pid 4242)\nclosed tab: serve\nclosed tab: UI\n", try up.formatDown(rig.arena(), report));
    // An ended serve alone is not "nothing was running".
    try testing.expectEqualStrings("serve: didn't answer; ended its process (pid 4242)\n", try up.formatDown(rig.arena(), .{ .session = null, .started = &.{}, .kept = &.{}, .closed = &.{}, .serve_ended = 4242 }));
}

test "down leaves a serve it can't identify alone" {
    var rig = Rig.init();
    defer rig.deinit();
    rig.probe.serve_process = null;
    const report = try up.down(rig.arena(), rig.deps());
    try testing.expectEqual(@as(usize, 0), rig.probe.n_end_serves);
    try testing.expectEqual(@as(u32, 0), rig.probe.shutdowns);
    try testing.expect(report.serve_ended == null);
    try testing.expect(report.serve_pid == null);
    try testing.expect(!report.serve_stuck);
    try testing.expectEqualStrings("nothing was running\n", try up.formatDown(rig.arena(), report));
}

test "down reports a serve it couldn't end" {
    var rig = Rig.init();
    defer rig.deinit();
    rig.probe.serve_process = 4242;
    rig.probe.end_serve_ok = false;
    const s = try rig.session("Pleroma");
    _ = try rig.tab(s, "Pleroma · serve");
    const report = try up.down(rig.arena(), rig.deps());
    try testing.expectEqual(@as(usize, 1), rig.probe.n_end_serves);
    try testing.expectEqual(@as(u32, 0), rig.probe.shutdowns);
    try testing.expect(report.serve_stuck);
    try testing.expect(report.serve_ended == null);
    try testing.expectEqual(@as(?u32, 4242), report.serve_pid);
    try expectNames(&.{"serve"}, report.kept);
    try expectNames(&.{}, report.closed);
    const stuck_msg = try up.formatDown(rig.arena(), report);
    if (platform.is_windows) {
        try testing.expectEqualStrings("serve: didn't stop; it is still running (pid 4242). End the pleroma.exe with \"serve\" in its command line (Task Manager, Details)\nkept tab: serve\n", stuck_msg);
    } else {
        try testing.expect(std.mem.indexOf(u8, stuck_msg, "kill 4242") != null);
    }
}

test "serveProcess knows serve by its image and its creation time" {
    // 1970-01-01 UTC is 116444736000000000 ticks of 100 ns after 1601-01-01.
    try testing.expectEqual(@as(i64, 0), up.unixMsFromFiletime(116_444_736_000_000_000));
    try testing.expectEqual(@as(i64, 1_700_000_000_123), up.unixMsFromFiletime(116_444_736_000_000_000 + 1_700_000_000_123 * 10_000 + 9_999));
    if (platform.is_windows) {
        try testing.expect(up.isServeProcess("C:\\Users\\a\\.pleroma\\bin\\pleroma.exe", 1000, 1000));
        try testing.expect(up.isServeProcess("C:\\x\\PLEROMA.EXE", 999, 1000));
        // A pid reused by a process created after serve wrote server.json.
        try testing.expect(!up.isServeProcess("C:\\x\\pleroma.exe", 1001, 1000));
        try testing.expect(!up.isServeProcess("C:\\x\\pleroma-ui.exe", 0, 1000));
        try testing.expect(!up.isServeProcess("C:\\x\\xpleroma.exe", 0, 1000));
        try testing.expect(!up.isServeProcess("C:\\pleroma.exe\\notepad.exe", 0, 1000));
    } else {
        try testing.expect(up.isServeProcess("/Users/a/.local/bin/pleroma", 1000, 1000));
        try testing.expect(!up.isServeProcess("/Users/a/.local/bin/pleroma", 1001, 1000));
        try testing.expect(!up.isServeProcess("/Users/a/.local/bin/pleroma-ui", 0, 1000));
        try testing.expect(!up.isServeProcess("/Users/a/.local/bin/xpleroma", 0, 1000));
        try testing.expect(!up.isServeProcess("/pleroma/other", 0, 1000));
    }
}

test "down leaves the serve tab when the shutdown is refused" {
    var rig = Rig.init();
    defer rig.deinit();
    rig.probe.serve_alive = true;
    rig.probe.shutdown_ok = false;
    const s = try rig.session("Pleroma");
    _ = try rig.tab(s, "Pleroma · serve");
    _ = try rig.tab(s, "Pleroma · UI");
    const report = try up.down(rig.arena(), rig.deps());
    try testing.expectEqual(@as(u32, 1), rig.probe.shutdowns);
    try testing.expect(report.serve_stuck);
    // Not killed: its pid goes in the report.
    try testing.expectEqual(@as(?u32, 4242), report.serve_pid);
    try testing.expectEqual(@as(usize, 0), rig.probe.n_end_serves);
    try expectNames(&.{"UI"}, report.closed);
    try expectNames(&.{"serve"}, report.kept);
    try testing.expectEqual(@as(usize, 1), rig.rex.callCount("closeWindow"));
    try testing.expect(rig.rex.hasCall("closeWindow session:1 window:2"));
}

test "down keeps the serve result when Rex fails after it" {
    var rig = Rig.init();
    defer rig.deinit();
    rig.probe.serve_alive = true;
    rig.rex.failNext("listSessions", error.RexFailed);
    const report = try up.down(rig.arena(), rig.deps());
    try testing.expect(report.serve_stopped);
    try testing.expectEqualStrings("Rex didn't answer. Is Rex installed and running?", report.rex_error.?);
    try testing.expectEqualStrings("serve: stopped\n", try up.formatDown(rig.arena(), report));
}

test "down with nothing running reports nothing and succeeds" {
    var rig = Rig.init();
    defer rig.deinit();
    const report = try up.down(rig.arena(), rig.deps());
    try testing.expect(report.session == null);
    try expectNames(&.{}, report.closed);
    try testing.expect(!report.serve_stopped);
    try testing.expect(!report.keys_stopped);
    try testing.expect(!report.keys_stuck);
    try testing.expectEqual(@as(u32, 0), rig.probe.shutdowns);
    try testing.expectEqual(@as(u32, 0), rig.probe.stop_keys_calls);
    try testing.expectEqual(@as(usize, 0), rig.rex.callCount("closeWindow"));
    try testing.expectEqual(@as(usize, 0), rig.rex.callCount("killSession"));
    try testing.expectEqualStrings("nothing was running\n", try up.formatDown(rig.arena(), report));
}

test "the reports read as one line per part" {
    var rig = Rig.init();
    defer rig.deinit();
    const started = try up.formatUp(rig.arena(), .{ .session = "session:7", .started = &.{ "serve", "UI", "keys" }, .kept = &.{}, .closed = &.{} }, data);
    try testing.expectEqualStrings("serve: started\nUI: started\nkeys: started\nsession: session:7\n" ++ logs_line, started);
    const kept = try up.formatUp(rig.arena(), .{ .session = "session:7", .started = &.{"UI"}, .kept = &.{ "serve", "keys" }, .closed = &.{} }, data);
    try testing.expectEqualStrings("serve: already running\nUI: started\nkeys: already running\nsession: session:7\n" ++ logs_line, kept);
    const missing = try up.formatUp(rig.arena(), .{ .session = null, .started = &.{ "serve", "keys" }, .kept = &.{}, .closed = &.{}, .ui_missing = true }, data);
    try testing.expectEqualStrings("serve: started\nUI: " ++ platform.ui_exe_name ++ " not found (run bun run build in ui/, then pleroma install)\nkeys: started\n" ++ logs_line, missing);
    const down_text = try up.formatDown(rig.arena(), .{ .session = "session:7", .started = &.{}, .kept = &.{}, .closed = &.{ "UI", "keys" }, .serve_stopped = true, .keys_stopped = true });
    try testing.expectEqualStrings("serve: stopped\nkeys: stopped\nclosed tab: UI\nclosed tab: keys\n", down_text);
}

test "up makes a relative --data absolute and creates it" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    const rel = ".zig-cache" ++ std.fs.path.sep_str ++ "up-test-data" ++ std.fs.path.sep_str ++ "fresh";
    std.Io.Dir.cwd().deleteTree(io, ".zig-cache" ++ std.fs.path.sep_str ++ "up-test-data") catch {};
    defer std.Io.Dir.cwd().deleteTree(io, ".zig-cache" ++ std.fs.path.sep_str ++ "up-test-data") catch {};

    const abs = try up.resolveData(arena, io, rel);
    try testing.expect(std.fs.path.isAbsolute(abs));
    try testing.expect(std.mem.endsWith(u8, abs, rel));
    // The folder exists now; opening it must work.
    var dir = try std.Io.Dir.cwd().openDir(io, abs, .{});
    dir.close(io);
    // An absolute path is kept as it is.
    try testing.expectEqualStrings(abs, try up.resolveData(arena, io, abs));
}

test "up keeps a live serve tab that answers within the wait" {
    var rig = Rig.init();
    defer rig.deinit();
    // server.json isn't written yet: serve is still starting its Rex and agent stacks.
    rig.probe.alive_after_sleeps = 3;
    rig.probe.keys_running = true;
    const s = try rig.session("Pleroma");
    _ = try rig.tab(s, "Pleroma · serve");
    _ = try rig.tab(s, "Pleroma · UI");

    const report = try up.up(rig.arena(), rig.deps());
    try expectNames(&.{ "serve", "UI", "keys" }, report.kept);
    try expectNames(&.{}, report.started);
    try testing.expect(rig.rex.hasCall("processAlive session:1 block:1"));
    try testing.expectEqual(@as(usize, 0), rig.rex.callCount("closeWindow"));
    try testing.expectEqual(@as(usize, 2), rig.rex.callCount("openTab"));
    try testing.expectEqual(@as(u32, 3), rig.probe.sleeps);
    try testing.expectEqual(@as(usize, 0), rig.probe.n_starts);
}

test "up fails and touches nothing when a live serve tab never answers" {
    var rig = Rig.init();
    defer rig.deinit();
    rig.probe.keys_running = true;
    const s = try rig.session("Pleroma");
    _ = try rig.tab(s, "Pleroma · serve");

    try testing.expectError(error.ServeNotAnswering, up.up(rig.arena(), rig.deps()));
    try testing.expectEqual(@as(usize, 0), rig.rex.callCount("closeWindow"));
    try testing.expectEqual(@as(usize, 1), rig.rex.callCount("openTab"));
    try testing.expectEqual(@as(usize, 0), rig.probe.n_starts);
    // The same 15 s as a new serve gets.
    try testing.expectEqual(@as(u32, 60), rig.probe.sleeps);
    const message = try up.failureMessage(rig.arena(), error.ServeNotAnswering, data);
    try testing.expectEqualStrings("the Pleroma · serve tab is running but doesn't answer for " ++ data ++ "; run pleroma down first", message);
}

test "up never closes a serve tab Rex couldn't check" {
    var rig = Rig.init();
    defer rig.deinit();
    const s = try rig.session("Pleroma");
    _ = try rig.tab(s, "Pleroma · serve");
    rig.rex.failNext("processAlive", error.RexFailed);

    try testing.expectError(error.ServeNotAnswering, up.up(rig.arena(), rig.deps()));
    try testing.expectEqual(@as(usize, 0), rig.rex.callCount("closeWindow"));
    try testing.expectEqual(@as(usize, 1), rig.rex.callCount("openTab"));
}

test "up reuses the Pleroma session, keeps a live UI tab and replaces a dead one" {
    var rig = Rig.init();
    defer rig.deinit();
    rig.probe.serve_alive = true;
    rig.probe.keys_running = true;
    const s = try rig.session("Pleroma");
    const ui = try rig.tab(s, "Pleroma · UI");

    const kept = try up.up(rig.arena(), rig.deps());
    try expectNames(&.{ "serve", "UI", "keys" }, kept.kept);
    try expectNames(&.{}, kept.started);
    try testing.expectEqual(@as(usize, 1), rig.rex.callCount("openTab"));
    try testing.expectEqual(@as(usize, 0), rig.rex.callCount("closeWindow"));
    try testing.expectEqual(@as(usize, 1), rig.rex.callCount("newSession"));

    rig.rex.setAlive(ui.block, false);
    const replaced = try up.up(rig.arena(), rig.deps());
    try expectNames(&.{"UI"}, replaced.started);
    try expectNames(&.{ "serve", "keys" }, replaced.kept);
    try testing.expectEqual(@as(usize, 1), rig.rex.callCount("closeWindow"));
    try testing.expect(rig.rex.hasCall("closeWindow session:1 window:1"));
    const tabs = try rig.rex.openTabs(rig.arena());
    try testing.expectEqual(@as(usize, 2), tabs.len);
    try testing.expectEqualStrings("Pleroma · UI", tabs[1].label);
    try testing.expectEqualStrings("ui", tabs[1].argv[1]);
    // The new UI isn't the dead one's window.
    try testing.expect(!rig.rex.hasCall("closeWindow session:1 window:2"));
}

test "up leaves a running serve and a running keys alone, and ignores a session labelled otherwise" {
    var rig = Rig.init();
    defer rig.deinit();
    rig.probe.serve_alive = true;
    rig.probe.keys_running = true;
    // A session someone renamed, and one that only looks like ours: neither is adopted or touched.
    const renamed = try rig.session("Pleroma (old)");
    _ = try rig.tab(renamed, "Pleroma · serve");
    _ = try rig.tab(renamed, "Pleroma · keys");
    const other = try rig.session("pleroma");
    _ = try rig.tab(other, "Pleroma · UI");

    const report = try up.up(rig.arena(), rig.deps());
    try expectNames(&.{ "serve", "keys" }, report.kept);
    try expectNames(&.{"UI"}, report.started);
    try testing.expectEqualStrings("session:3", report.session.?);
    try testing.expectEqual(@as(usize, 0), rig.rex.callCount("listWindows session:1"));
    try testing.expectEqual(@as(usize, 0), rig.rex.callCount("listWindows session:2"));
    const tabs = try rig.rex.openTabs(rig.arena());
    try testing.expectEqual(@as(usize, 4), tabs.len);
    try testing.expectEqualStrings("session:3", tabs[3].session);
    try testing.expectEqualStrings("Pleroma · UI", tabs[3].label);
    // Only the new session's initial window went.
    try testing.expectEqual(@as(usize, 1), rig.rex.callCount("closeWindow"));
    try testing.expect(rig.rex.hasCall("closeWindow session:3 window:3.0"));
    try testing.expectEqual(@as(usize, 0), rig.rex.callCount("killSession"));
}

test "up keeps a UI tab Rex couldn't check" {
    var rig = Rig.init();
    defer rig.deinit();
    rig.probe.serve_alive = true;
    rig.probe.keys_running = true;
    const s = try rig.session("Pleroma");
    _ = try rig.tab(s, "Pleroma · UI");
    rig.rex.failNext("processAlive", error.RexFailed);

    const report = try up.up(rig.arena(), rig.deps());
    try expectNames(&.{ "serve", "UI", "keys" }, report.kept);
    try testing.expect(report.ui_unchecked);
    try testing.expectEqual(@as(usize, 0), rig.rex.callCount("closeWindow"));
    try testing.expectEqual(@as(usize, 1), rig.rex.callCount("openTab"));
    try testing.expectEqualStrings("serve: already running\nUI: kept: couldn't check it\nkeys: already running\nsession: session:1\n" ++ logs_line, try up.formatUp(rig.arena(), report, data));
}

test "down makes a relative --data absolute without creating it" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    const top = ".zig-cache" ++ std.fs.path.sep_str ++ "down-test-data";
    const rel = top ++ std.fs.path.sep_str ++ "missing";
    std.Io.Dir.cwd().deleteTree(io, top) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, top) catch {};

    const abs = try up.absoluteData(arena, io, rel);
    try testing.expect(std.fs.path.isAbsolute(abs));
    try testing.expect(std.mem.endsWith(u8, abs, rel));
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, abs, .{}));
}

test "up skips keys cleanly when keys_supported is false (macOS behavior)" {
    var rig = Rig.init();
    defer rig.deinit();
    rig.probe.alive_after_sleeps = 1;
    rig.probe.keys_supported = false;

    const report = try up.up(rig.arena(), rig.deps());
    try testing.expect(report.keys_skipped);
    try testing.expect(!report.keys_failed);
    try expectNames(&.{ "serve", "UI" }, report.started);
    try testing.expectEqual(@as(usize, 1), rig.probe.n_starts);
    try testing.expectEqual(up.Background.serve, rig.probe.starts[0].which);
    try testing.expectEqualStrings(
        "serve: started\nUI: started\nkeys: skipped (not required on this OS; use Rex keybinding or pleroma ui toggle)\nsession: session:1\n" ++ logs_line_no_keys,
        try up.formatUp(rig.arena(), report, data),
    );
}

test "up with ui_mode=none (--no-ui / headless) skips UI cleanly without making a session" {
    var rig = Rig.init();
    defer rig.deinit();
    rig.probe.alive_after_sleeps = 1;
    rig.probe.ui_found = false;
    rig.probe.ui_mode = .none;

    const report = try up.up(rig.arena(), rig.deps());
    try testing.expect(report.ui_disabled);
    try testing.expect(!report.ui_missing);
    try testing.expect(!report.ui_external);
    try testing.expect(report.session == null);
    try testing.expectEqual(@as(usize, 0), rig.rex.callCount("newSession"));
    try testing.expectEqual(@as(usize, 0), rig.rex.callCount("openTab"));
    try expectNames(&.{ "serve", "keys" }, report.started);
    try testing.expectEqualStrings("serve: started\nUI: disabled\nkeys: started\n" ++ logs_line, try up.formatUp(rig.arena(), report, data));
}

test "up with custom ui_mode=command opens Rex tab even when bundled pleroma-ui is absent" {
    var rig = Rig.init();
    defer rig.deinit();
    rig.probe.alive_after_sleeps = 1;
    rig.probe.ui_found = false;
    rig.probe.ui_mode = .command;
    rig.probe.ui_open_in_rex = true;

    const report = try up.up(rig.arena(), rig.deps());
    try testing.expect(!report.ui_missing);
    try testing.expect(!report.ui_disabled);
    try testing.expect(!report.ui_external);
    try expectNames(&.{ "serve", "UI", "keys" }, report.started);
    try testing.expectEqual(@as(usize, 1), rig.rex.callCount("openTab"));
    const tabs = try rig.rex.openTabs(rig.arena());
    try testing.expectEqualStrings("Pleroma · UI", tabs[0].label);
    try testing.expectEqualStrings("ui", tabs[0].argv[1]);
}

test "up with custom ui_mode=command and open_in_rex=false skips Rex tab and reports external UI" {
    var rig = Rig.init();
    defer rig.deinit();
    rig.probe.alive_after_sleeps = 1;
    rig.probe.ui_found = false;
    rig.probe.ui_mode = .command;
    rig.probe.ui_open_in_rex = false;
    rig.probe.ui_cmd_display = "ladybird-rex --url {ui_url}";

    const report = try up.up(rig.arena(), rig.deps());
    try testing.expect(report.ui_external);
    try testing.expect(!report.ui_missing);
    try testing.expect(!report.ui_disabled);
    try testing.expect(report.session == null);
    try testing.expectEqual(@as(usize, 0), rig.rex.callCount("newSession"));
    try testing.expectEqual(@as(usize, 0), rig.rex.callCount("openTab"));
    try expectNames(&.{ "serve", "keys" }, report.started);
    try testing.expectEqualStrings(
        "serve: started\nUI: external (ladybird-rex --url {ui_url}) — launch with 'pleroma ui'\nkeys: started\n" ++ logs_line,
        try up.formatUp(rig.arena(), report, data),
    );
}

// ---- wakeAeons (A2 Task 6) ---------------------------------------------------

test "up wakes the Aeons after the UI tab, and down never does" {
    {
        var rig = Rig.init();
        defer rig.deinit();
        rig.probe.alive_after_sleeps = 1;
        _ = try up.up(rig.arena(), rig.deps());
        try testing.expectEqual(@as(usize, 1), rig.rex.callCount("wakeAeons"));
        const woke = rig.rex.callIndex("wakeAeons").?;
        try testing.expect(rig.rex.callIndex("openTab session:1 Pleroma · UI").? < woke);
        // The new session's shell window went with the UI step, before the wake.
        try testing.expect(rig.rex.callIndex("closeWindow session:1 window:1.0").? < woke);
        try testing.expect(woke < rig.rex.callIndex("probe start keys").?);

        // A second up keeps the UI tab and still wakes, once more.
        _ = try up.up(rig.arena(), rig.deps());
        try testing.expectEqual(@as(usize, 2), rig.rex.callCount("wakeAeons"));

        // down stops serve and closes the tabs, and wakes nobody.
        _ = try up.down(rig.arena(), rig.deps());
        try testing.expectEqual(@as(usize, 2), rig.rex.callCount("wakeAeons"));
    }
    {
        // Without pleroma-ui.exe the UI step opens nothing, and the wake still comes before keys.
        var rig = Rig.init();
        defer rig.deinit();
        rig.probe.alive_after_sleeps = 1;
        rig.probe.ui_found = false;
        const report = try up.up(rig.arena(), rig.deps());
        try testing.expect(report.ui_missing);
        try testing.expectEqual(@as(usize, 1), rig.rex.callCount("wakeAeons"));
        try testing.expect(rig.rex.callIndex("wakeAeons").? < rig.rex.callIndex("probe start keys").?);
    }
    {
        // A down alone, with serve running, wakes nobody.
        var rig = Rig.init();
        defer rig.deinit();
        rig.probe.serve_alive = true;
        _ = try up.down(rig.arena(), rig.deps());
        try testing.expectEqual(@as(usize, 0), rig.rex.callCount("wakeAeons"));
    }
    // A serve that never starts: up fails before the UI step, and wakes nobody.
    var rig = Rig.init();
    defer rig.deinit();
    try testing.expectError(error.ServeDidntStart, up.up(rig.arena(), rig.deps()));
    try testing.expectEqual(@as(usize, 0), rig.rex.callCount("wakeAeons"));
}

fn aeonState(ts: *testkit.TestServer, a: std.mem.Allocator, id: []const u8) !struct { state: model.AgentState, server_slept: bool } {
    const R = struct { state: model.AgentState, server_slept: bool };
    const got = try ts.hub.query(R, a, id, struct {
        fn f(agent: []const u8, _: std.mem.Allocator, st: *const state_mod.State) anyerror!R {
            const rec = st.get(agent).?;
            return .{ .state = rec.state, .server_slept = rec.aeon.?.server_slept };
        }
    }.f);
    return .{ .state = got.state, .server_slept = got.server_slept };
}

test "wakeStoppedAeons sends wake_aeons as the user, and a folder with no server is no failure" {
    var ts: testkit.TestServer = undefined;
    try ts.start();
    defer ts.stop();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try ts.horos();
    try ts.ok(.system, .stop_aeons);
    const slept = try aeonState(&ts, arena, "horos");
    try testing.expectEqual(model.AgentState.sleeping, slept.state);
    try testing.expect(slept.server_slept);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try ts.writeServerJson(tmp.dir);
    up.wakeStoppedAeons(gpa, try tmp.dir.realPathFileAlloc(testing.io, ".", arena));
    ts.hub.drain();
    const woke = try aeonState(&ts, arena, "horos");
    try testing.expectEqual(model.AgentState.starting, woke.state);
    try testing.expect(!woke.server_slept);

    // No server.json: nothing to send, and nothing fails.
    var empty = testing.tmpDir(.{});
    defer empty.cleanup();
    up.wakeStoppedAeons(gpa, try empty.dir.realPathFileAlloc(testing.io, ".", arena));
}
