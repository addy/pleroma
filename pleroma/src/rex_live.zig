//! P3's live script against the real Rex (`zig build live-rex`), never part of
//! `zig build test`. Every test makes its own pleroma-test-<unix s>-<n> session
//! and kills it in a defer; nothing else in the user's Rex is touched.
//! session.select runs only with PLEROMA_LIVE_SELECT=1.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const rt = @import("rt.zig");
const paths = @import("paths.zig");
const lines = @import("proc/lines.zig");
const run = @import("rex/run.zig");
const cli = @import("rex/cli.zig");
const rx = @import("rex/rex.zig");
const events = @import("rex/events.zig");
const stack = @import("rex/stack.zig");
const testkit = @import("server/testkit.zig");

const testing = std.testing;
const gpa = testing.allocator;
const io = testing.io;
const Allocator = std.mem.Allocator;

var counter: std.atomic.Value(u32) = .init(0);

const Live = struct {
    arena_state: std.heap.ArenaAllocator,
    runner: run.ProcessRunner = .{},
    client: cli.RexCli,
    rex_path: []const u8,
    session: ?[]const u8 = null,

    fn init(self: *Live) !void {
        self.* = .{ .arena_state = .init(gpa), .client = undefined, .rex_path = undefined };
        self.rex_path = try paths.rexPath(self.a(), rt.env());
        self.client = .{ .runner = self.runner.runner(), .rex_path = self.rex_path };
    }

    fn deinit(self: *Live) void {
        if (self.session) |s| self.rex().killSession(self.a(), s) catch {};
        self.arena_state.deinit();
    }

    fn a(self: *Live) Allocator {
        return self.arena_state.allocator();
    }

    fn rex(self: *Live) rx.Rex {
        return self.client.rex();
    }

    /// A new scratch session, killed in deinit.
    fn scratch(self: *Live) !rx.SessionNew {
        const n = counter.fetchAdd(1, .acq_rel);
        const label = try std.fmt.allocPrint(self.a(), "pleroma-test-{d}-{d}", .{ std.Io.Clock.real.now(io).toSeconds(), n });
        const made = try self.rex().newSession(self.a(), label);
        self.session = made.session;
        return made;
    }

    /// rex <args...> through the runner; stdout on exit 0.
    fn raw(self: *Live, args: []const []const u8) ![]const u8 {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.append(self.a(), self.rex_path);
        try argv.appendSlice(self.a(), args);
        const r = try self.runner.runner().run(self.a(), argv.items, null, rx.call_timeout_ms);
        if (r.code != 0) return error.RexFailed;
        return r.stdout;
    }
};

fn sleepMs(ms: u32) void {
    io.sleep(.fromMilliseconds(ms), .awake) catch {};
}

test "live: a tab's status, rename, process and close" {
    var l: Live = undefined;
    try l.init();
    defer l.deinit();
    const s = (try l.scratch()).session;
    // The tab runs in another cwd, so the exe needs its absolute path.
    const exe = try std.Io.Dir.cwd().realPathFileAlloc(io, build_options.pleroma_exe, l.a());
    const tab = try l.rex().openTab(l.a(), s, "live-tab", "C:\\", &.{ exe, "spike-osc", "--state", "blocked", "--kind", "permission", "--msg", "live", "--hold-ms", "8000" });
    var got: ?@import("core/model.zig").ProgramStatus = null;
    var waited: u32 = 0;
    while (waited < 3000) : (waited += 100) {
        switch (try l.rex().programStatus(l.a(), s, tab.block)) {
            .record => |r| if (r.state == .blocked) {
                got = r;
                break;
            },
            else => {},
        }
        sleepMs(100);
    }
    const st = got orelse return error.NoBlockedStatus;
    try testing.expectEqual(@as(?@import("core/model.zig").ProgramKind, .permission), st.kind);
    try testing.expectEqualStrings("live", st.msg);

    try l.rex().rename(l.a(), s, tab.window, "live-renamed");
    try testing.expect(std.mem.find(u8, try l.raw(&.{ "window", "ls", "-s", s, "--json" }), "live-renamed") != null);
    try testing.expect(try l.rex().processAlive(l.a(), s, tab.block));
    try l.rex().closeWindow(l.a(), s, tab.window);
    waited = 0;
    while (waited < 3000) : (waited += 100) {
        _ = l.rex().processAlive(l.a(), s, tab.block) catch |err| switch (err) {
            error.NotFound => return,
            else => return err,
        };
        sleepMs(100);
    }
    return error.BlockStillThere;
}

test "live: a session outlives its initial shell tab" {
    var l: Live = undefined;
    try l.init();
    defer l.deinit();
    const made = try l.scratch();
    _ = try l.rex().openTab(l.a(), made.session, "keep", "C:\\", &.{ "cmd", "/k" });
    try l.rex().closeWindow(l.a(), made.session, made.initial_window.?);
    sleepMs(500);
    _ = try l.rex().sessionInfo(l.a(), made.session);
    const Ls = struct { windows: []const struct { window_id: []const u8 } };
    const ls = try std.json.parseFromSliceLeaky(Ls, l.a(), try l.raw(&.{ "window", "ls", "-s", made.session, "--json" }), .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    try testing.expectEqual(@as(usize, 1), ls.windows.len);
}

test "live: typeLine submits a line" {
    var l: Live = undefined;
    try l.init();
    defer l.deinit();
    const s = (try l.scratch()).session;
    const tab = try l.rex().openTab(l.a(), s, "typed", "C:\\", &.{ "cmd", "/k" });
    sleepMs(1000);
    try l.rex().typeLine(l.a(), s, tab.block, "set /a 6*7");
    var waited: u32 = 0;
    while (waited < 3000) : (waited += 200) {
        const text = try l.raw(&.{ "capture", "-s", s, "-b", tab.block, "--trim", "--unwrap" });
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |line| if (std.mem.eql(u8, std.mem.trim(u8, line, " \r"), "42")) return;
        sleepMs(200);
    }
    return error.LineNotSubmitted;
}

test "live: focusWindow and a missing session" {
    var l: Live = undefined;
    try l.init();
    defer l.deinit();
    const s = (try l.scratch()).session;
    const tab = try l.rex().openTab(l.a(), s, "focus", "C:\\", &.{ "cmd", "/k" });
    try l.rex().focusWindow(l.a(), s, tab.window);
    const missing = "session:00000000-0000-0000-0000-000000000000";
    try testing.expectError(error.NotFound, l.rex().sessionInfo(l.a(), missing));
    try l.rex().killSession(l.a(), missing);
}

const Seen = struct {
    session: []const u8,
    hit: std.atomic.Value(bool) = .init(false),

    fn onLine(ctx: ?*anyopaque, line: []const u8) anyerror!void {
        const self: *Seen = @ptrCast(@alignCast(ctx.?));
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        switch (events.parse(arena_state.allocator(), line)) {
            .block_closed => |c| if (std.mem.eql(u8, c.session, self.session)) self.hit.store(true, .release),
            .window_closed => |c| if (std.mem.eql(u8, c.session, self.session)) self.hit.store(true, .release),
            else => {},
        }
    }
};

test "live: the events child sees our session" {
    var l: Live = undefined;
    try l.init();
    defer l.deinit();
    const s = (try l.scratch()).session;
    var seen: Seen = .{ .session = s };
    const argv = try stack.eventsArgv(l.a(), rt.env());
    const lp = try lines.LineProcess.start(gpa, argv, &seen, Seen.onLine, .{});
    defer {
        lp.stop();
        _ = lp.wait() catch {};
    }
    sleepMs(800);
    const tab = try l.rex().openTab(l.a(), s, "watched", "C:\\", &.{ "cmd", "/k" });
    sleepMs(500);
    try l.rex().closeWindow(l.a(), s, tab.window);
    var waited: u32 = 0;
    while (waited < 5000 and !seen.hit.load(.acquire)) : (waited += 100) sleepMs(100);
    try testing.expect(seen.hit.load(.acquire));
}

test "live: a floating layer minimizes and restores" {
    var l: Live = undefined;
    try l.init();
    defer l.deinit();
    const s = (try l.scratch()).session;
    const tab = try l.rex().openTab(l.a(), s, "layered", "C:\\", &.{ "cmd", "/k" });
    const layer = try l.rex().newLayer(l.a(), s, tab.window, .{ 0.55, 0.05, 0.4, 0.9 }, &.{"cmd"});
    try l.rex().setLayerState(l.a(), s, layer.layer, .minimized);
    try l.rex().setLayerState(l.a(), s, layer.layer, .normal);
}

/// Sessions labelled label, by id.
fn sessionsLabelled(l: *Live, label: []const u8) ![]const []const u8 {
    const Ls = struct { sessions: []const struct { session_id: []const u8, label: []const u8 } };
    const ls = try std.json.parseFromSliceLeaky(Ls, l.a(), try l.raw(&.{ "ls", "--json" }), .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    var out: std.ArrayList([]const u8) = .empty;
    for (ls.sessions) |s| if (std.mem.eql(u8, s.label, label)) try out.append(l.a(), s.session_id);
    return out.items;
}

fn contains(list: []const []const u8, item: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, item)) return true;
    return false;
}

extern "kernel32" fn OpenProcess(access: std.os.windows.DWORD, inherit: std.os.windows.BOOL, pid: std.os.windows.DWORD) callconv(.winapi) ?std.os.windows.HANDLE;
extern "kernel32" fn WaitForSingleObject(handle: std.os.windows.HANDLE, ms: std.os.windows.DWORD) callconv(.winapi) std.os.windows.DWORD;

test "live: serve with the real Rex creates and kills only its own session" {
    var l: Live = undefined;
    try l.init();
    defer l.deinit();
    // The serve child labels its sessions "pleroma-test-Archon <Name>" (P4 call 10), so this test
    // never confuses them with a real Pleroma's.
    const label = "pleroma-test-Archon Ialdabaoth";
    const before = try sessionsLabelled(&l, label);
    defer {
        // Kill every such session this test made, even one it never read from the log.
        if (sessionsLabelled(&l, label)) |after| {
            for (after) |id| if (!contains(before, id)) l.rex().killSession(l.a(), id) catch {};
        } else |_| {}
    }
    var d = try testkit.ExeDir.init();
    defer d.deinit();
    var s = try testkit.ServeProc.startEnv(&d, "serve.err", &.{.{ "PLEROMA_REX_LABEL_PREFIX", "pleroma-test-" }}, &.{ "PLEROMA_NO_REX", "PLEROMA_REX" });
    defer s.kill();
    const info = try d.waitServerJson(l.a(), null);
    const summon = "{\"command\":{\"summon\":{\"goal\":\"g\",\"cwd\":\"C:\\\\w\"}}}";
    try testing.expectEqual(@as(u16, 200), (try testkit.fetch(l.a(), info.port, .POST, "/v1/command", info.admin_token, summon)).status);

    var session: ?[]const u8 = null;
    var pid: ?u32 = null;
    var waited: u32 = 0;
    while (waited < 8000 and (session == null or pid == null)) : (waited += 100) {
        const log_text = d.read(l.a(), "data/pleroma.log") catch "";
        if (std.mem.find(u8, log_text, "rex: created session ")) |at| {
            const rest = log_text[at + "rex: created session ".len ..];
            session = rest[0 .. std.mem.findScalar(u8, rest, ' ') orelse rest.len];
        }
        if (std.mem.find(u8, log_text, "rex events: started pid ")) |at| {
            const rest = log_text[at + "rex events: started pid ".len ..];
            const end = std.mem.findAny(u8, rest, "\r\n") orelse rest.len;
            pid = std.fmt.parseInt(u32, rest[0..end], 10) catch null;
        }
        sleepMs(100);
    }
    const id = session orelse return error.NoSessionLogged;
    try testing.expect(contains(try sessionsLabelled(&l, label), id));
    const events_pid = pid orelse return error.NoEventsChild;

    try testing.expectEqual(@as(u16, 200), (try testkit.fetch(l.a(), info.port, .POST, "/v1/shutdown", info.admin_token, null)).status);
    try testing.expectEqual(@as(u8, 0), try s.exitWithin(8000));
    if (OpenProcess(0x00100000, .FALSE, events_pid)) |h| {
        defer std.os.windows.CloseHandle(h);
        try testing.expectEqual(@as(std.os.windows.DWORD, 0), WaitForSingleObject(h, 0));
    }
}

test "live: select jumps the app" {
    const on = rt.env().get("PLEROMA_LIVE_SELECT") orelse return error.SkipZigTest;
    if (!std.mem.eql(u8, on, "1")) return error.SkipZigTest;
    var l: Live = undefined;
    try l.init();
    defer l.deinit();
    const s = (try l.scratch()).session;
    const tab = try l.rex().openTab(l.a(), s, "jump-here", "C:\\", &.{ "cmd", "/k" });
    const apps = try l.rex().appClients(l.a());
    if (apps.len == 0) return error.NoApp;
    try l.rex().select(l.a(), apps[0].id, s, tab.window);
}
