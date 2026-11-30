//! pleroma up and pleroma down: start and stop serve, the keyboard hook (on Windows) and the UI
//! tab. up starts serve (and keys on Windows) as background processes (no window, their own
//! process group, output in <data>/serve.err and <data>/keys.log) and opens one tab,
//! "Pleroma · UI", in the Rex session labelled "Pleroma", so closing that tab leaves the Archons
//! running. down stops serve and keys and closes Pleroma's tabs in every session so labelled, and
//! never a session or any other window.
//!
//! Tabs from the old layout (a "Pleroma · serve" or "Pleroma · keys" tab) are left alone while
//! Rex says their process is alive, and closed by up only when Rex says it ended (a tab with no
//! block counts as ended, one Rex couldn't check as alive); down closes them whatever they run.
//! serve's tab is kept while serve is still running.
//!
//!   pleroma up   [--data D] [--json]
//!   pleroma down [--data D] [--json]
//!
//! The logic (up, down) runs on a Rex and a Probe, so tests drive it with FakeRex and a
//! fake Probe; the real Probe, the only code that starts a process or inspects OS processes,
//! is at the end of this file.

const std = @import("std");
const platform = @import("../platform.zig");
const rt = @import("../rt.zig");
const paths = @import("../paths.zig");
const config = @import("../config.zig");
const store = @import("../server/store.zig");
const serve_mod = @import("../server/serve.zig");
const run = @import("../rex/run.zig");
const rex_cli = @import("../rex/cli.zig");
const rx = @import("../rex/rex.zig");
const client_mod = @import("client.zig");
const launch = @import("../ui/launch.zig");
const detach = @import("../proc/detach.zig");
const keys_mod = @import("../ui/keys.zig");

const Allocator = std.mem.Allocator;

pub const session_label = rx.pleroma_session_label;
pub const tab_labels = .{ .serve = "Pleroma · serve", .ui = "Pleroma · UI", .keys = "Pleroma · keys" };

/// How often up and down poll, and for how long.
const poll_ms: u32 = 250;
const serve_start_ms: u32 = 15_000;
const serve_stop_ms: u32 = 10_000;
const keys_start_ms: u32 = 5_000;
const keys_stop_ms: u32 = 5_000;
const serve_end_ms: u32 = 5_000;

pub const Error = error{ ServeDidntStart, ServeNotAnswering, ServeExited, ServeHeld };

/// The two processes up starts in the background.
pub const Background = enum { serve, keys };

/// What up and down ask of the machine. servePid reads the pid from <data>/server.json.
/// start launches `<exe> serve|keys --data <data>` and returns its pid; exitCode and kill take a
/// pid start returned. stopKeys signals keys' stop event: false when no keys knows it.
pub const Probe = struct {
    ctx: ?*anyopaque,
    serveAlive: *const fn (?*anyopaque) bool,
    servePid: *const fn (?*anyopaque) ?u32,
    serveGone: *const fn (?*anyopaque, u32) bool,
    /// The pid in <data>/server.json when that process is alive, is pleroma and was created
    /// no later than server.json's started_ms; null for no file, a dead pid or a reused one.
    serveProcess: *const fn (?*anyopaque) ?u32,
    /// Ends the process serveProcess named and waits up to 5 s for it: true once it has ended.
    endServe: *const fn (?*anyopaque, u32) bool,
    keysRunning: *const fn (?*anyopaque) bool,
    shutdown: *const fn (?*anyopaque) bool,
    sleepMs: *const fn (?*anyopaque, u32) void,
    /// launch.findUiExe finds pleroma-ui(.exe) for the exe.
    uiExeFound: *const fn (?*anyopaque) bool,
    start: *const fn (?*anyopaque, Background) anyerror!u32,
    exitCode: *const fn (?*anyopaque, u32) ?u32,
    kill: *const fn (?*anyopaque, u32) void,
    stopKeys: *const fn (?*anyopaque) bool,
    /// Whether this platform runs a background keys daemon (true on Windows, false on macOS).
    keys_supported: bool = true,
    /// Resolved UI mode (auto, command, or none via --no-ui / PLEROMA_NO_UI / config.json).
    ui_mode: config.UiMode = .auto,
    /// Whether a custom UI command should be opened inside a Rex tab (false => external).
    ui_open_in_rex: bool = true,
    /// Human-readable command string for external UI reporting.
    ui_cmd_display: ?[]const u8 = null,
    /// Asks serve to wake the Aeons a serve stop put to sleep. Never fails: up's report
    /// doesn't depend on it.
    wakeAeons: *const fn (?*anyopaque) void,
};

pub const Deps = struct { rex: rx.Rex, probe: Probe, exe: []const u8, data: []const u8 };

/// started, kept and closed hold the short names serve, UI and keys.
pub const Report = struct {
    session: ?[]const u8,
    started: []const []const u8,
    kept: []const []const u8,
    closed: []const []const u8,
    /// down only: serve was running and its process ended / was still running when down gave up.
    serve_stopped: bool = false,
    serve_stuck: bool = false,
    /// down only: serve didn't answer, and this pid (serveProcess's) was ended.
    serve_ended: ?u32 = null,
    /// down only, with serve_stuck: the pid of the serve still running, when known.
    serve_pid: ?u32 = null,
    /// up only: pleroma-ui wasn't found, so no UI tab was opened; a UI tab was kept because
    /// Rex couldn't say whether its process is alive.
    ui_missing: bool = false,
    ui_unchecked: bool = false,
    /// up only: UI was disabled (--no-ui, PLEROMA_NO_UI=1, or ui.mode == none).
    ui_disabled: bool = false,
    /// up only: custom UI is configured with open_in_rex == false.
    ui_external: bool = false,
    ui_command: ?[]const u8 = null,
    /// up only: keys daemon isn't needed on this OS (skipped without error).
    keys_skipped: bool = false,
    /// up only: keys didn't take its mutex (or couldn't be launched, with keys_reason saying why).
    keys_failed: bool = false,
    keys_reason: ?[]const u8 = null,
    /// down only: keys was running and its mutex went / was still held when down gave up.
    keys_stopped: bool = false,
    keys_stuck: bool = false,
    /// down only: what a Rex failure after the serve step says, so the serve result still shows.
    rex_error: ?[]const u8 = null,
};

const Part = struct { name: []const u8, label: []const u8, cmd: []const u8 };
const serve_part: Part = .{ .name = "serve", .label = tab_labels.serve, .cmd = "serve" };
const ui_part: Part = .{ .name = "UI", .label = tab_labels.ui, .cmd = "ui" };
const keys_part: Part = .{ .name = "keys", .label = tab_labels.keys, .cmd = "keys" };
const parts = [_]Part{ serve_part, ui_part, keys_part };

fn partOf(label: []const u8) ?Part {
    for (parts) |p| if (std.mem.eql(u8, p.label, label)) return p;
    return null;
}

/// The id of the first live session labelled exactly "Pleroma".
fn findSession(arena: Allocator, rex: rx.Rex) !?[]const u8 {
    for (try rex.listSessions(arena)) |s| {
        if (std.mem.eql(u8, s.label, session_label)) return s.id;
    }
    return null;
}

/// Opens the UI tab, making the session first when there is none.
const Opener = struct {
    arena: Allocator,
    deps: Deps,
    session: ?[]const u8,
    /// A new session's initial shell window, closed once a tab is open.
    initial: ?[]const u8 = null,

    fn open(self: *Opener, part: Part) !rx.Tab {
        if (self.session == null) {
            const made = try self.deps.rex.newSession(self.arena, session_label);
            self.session = made.session;
            self.initial = made.initial_window;
        }
        const session = self.session.?;
        const argv = [_][]const u8{ self.deps.exe, part.cmd, "--data", self.deps.data };
        const tab = try self.deps.rex.openTab(self.arena, session, part.label, self.deps.data, &argv);
        if (self.initial) |w| {
            self.deps.rex.closeWindow(self.arena, session, w) catch {};
            self.initial = null;
        }
        return tab;
    }

    fn close(self: *Opener, window: rx.WindowBrief) !void {
        try self.deps.rex.closeWindow(self.arena, self.session.?, window.id);
    }
};

/// The tabs of one label, sorted by whether Rex says their process is alive. A tab with no block
/// is dead; one Rex couldn't check is live and unchecked.
const Tabs = struct {
    live: bool = false,
    unchecked: bool = false,
    dead: std.ArrayList(rx.WindowBrief) = .empty,
};

fn sortTabs(arena: Allocator, rex: rx.Rex, session: ?[]const u8, windows: []const rx.WindowBrief, label: []const u8) !Tabs {
    var t: Tabs = .{};
    for (windows) |w| {
        if (!std.mem.eql(u8, w.label, label)) continue;
        const b = w.block orelse {
            try t.dead.append(arena, w);
            continue;
        };
        const alive = rex.processAlive(arena, session.?, b) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                t.live = true;
                t.unchecked = true;
                continue;
            },
        };
        if (alive) t.live = true else try t.dead.append(arena, w);
    }
    return t;
}

/// Polls serveAlive every poll_ms for up to serve_start_ms. True once it answers.
fn waitServe(probe: Probe) bool {
    var waited: u32 = 0;
    while (!probe.serveAlive(probe.ctx)) {
        if (waited >= serve_start_ms) return false;
        probe.sleepMs(probe.ctx, poll_ms);
        waited += poll_ms;
    }
    return true;
}

/// Polls keysRunning every poll_ms for up to keys_stop_ms. True once keys' mutex is gone.
fn waitKeysGone(probe: Probe) bool {
    var waited: u32 = 0;
    while (probe.keysRunning(probe.ctx)) {
        if (waited >= keys_stop_ms) return false;
        probe.sleepMs(probe.ctx, poll_ms);
        waited += poll_ms;
    }
    return true;
}

/// Whether up's serve is the one it started or one that was already there.
const ServeStart = enum { started, kept };

/// Starts serve and polls up to serve_start_ms: it answers, or it exited, or it is killed at the
/// end. An exit of 3 is another serve holding the folder, maybe still starting: the rest of the
/// 15 s goes on polling serveAlive, and an answer keeps that serve.
fn startServe(probe: Probe) !ServeStart {
    const pid = try probe.start(probe.ctx, .serve);
    var held = false;
    var waited: u32 = 0;
    while (true) {
        if (probe.serveAlive(probe.ctx)) return if (held) .kept else .started;
        if (!held) if (probe.exitCode(probe.ctx, pid)) |code| {
            if (code != serve_mod.exit_already_running) return error.ServeExited;
            held = true;
        };
        if (waited >= serve_start_ms) {
            // A serve that exited is not killed.
            if (held) return error.ServeHeld;
            probe.kill(probe.ctx, pid);
            return error.ServeDidntStart;
        }
        probe.sleepMs(probe.ctx, poll_ms);
        waited += poll_ms;
    }
}

/// Starts keys and polls up to keys_start_ms for its mutex. A failure goes in the report, not out.
/// True once it holds the mutex.
fn startKeys(arena: Allocator, deps: Deps, report: *Report) !bool {
    const probe = deps.probe;
    const pid = probe.start(probe.ctx, .keys) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            report.keys_failed = true;
            report.keys_reason = try failureMessage(arena, err, deps.data);
            return false;
        },
    };
    var waited: u32 = 0;
    while (true) {
        if (probe.keysRunning(probe.ctx)) return true;
        if (probe.exitCode(probe.ctx, pid) != null) break;
        if (waited >= keys_start_ms) {
            probe.kill(probe.ctx, pid);
            break;
        }
        probe.sleepMs(probe.ctx, poll_ms);
        waited += poll_ms;
    }
    report.keys_failed = true;
    return false;
}

/// A leftover's close is best-effort: when Rex refuses it the tab stays, and up's report stands.
fn closeLeftover(o: *Opener, w: rx.WindowBrief) !void {
    o.close(w) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {},
    };
}

/// Starts what is missing: serve (and keys on Windows) as background processes, then the UI tab
/// in the Pleroma session (made only when a tab must open). A serve that fails to start ends up
/// with nothing opened and nothing closed. On platforms without a keys daemon (macOS), keys is
/// skipped cleanly without error.
pub fn up(arena: Allocator, deps: Deps) !Report {
    const rex = deps.rex;
    const probe = deps.probe;
    var started: std.ArrayList([]const u8) = .empty;
    var kept: std.ArrayList([]const u8) = .empty;
    var report: Report = .{ .session = null, .started = &.{}, .kept = &.{}, .closed = &.{} };

    var o: Opener = .{ .arena = arena, .deps = deps, .session = try findSession(arena, rex) };
    const windows: []const rx.WindowBrief = if (o.session) |id| try rex.listWindows(arena, id) else &.{};

    // serve: a server.json that answers is running. A serve tab whose process is alive may still be
    // starting (server.json comes after the Rex and agent stacks), stalled, or another --data's:
    // wait for it, and start nothing if it never answers.
    const serve_tabs = try sortTabs(arena, rex, o.session, windows, serve_part.label);
    if (probe.serveAlive(probe.ctx)) {
        try kept.append(arena, serve_part.name);
    } else if (serve_tabs.live) {
        if (!waitServe(probe)) return error.ServeNotAnswering;
        try kept.append(arena, serve_part.name);
    } else switch (try startServe(probe)) {
        .started => try started.append(arena, serve_part.name),
        .kept => try kept.append(arena, serve_part.name),
    }

    // The UI: skipped when disabled or external; otherwise a tab whose process is alive stays,
    // and so does one Rex can't check; a dead one goes once its replacement is open.
    if (probe.ui_mode == .none) {
        report.ui_disabled = true;
    } else if (probe.ui_mode == .command and !probe.ui_open_in_rex) {
        report.ui_external = true;
        report.ui_command = probe.ui_cmd_display;
    } else {
        const ui_tabs = try sortTabs(arena, rex, o.session, windows, ui_part.label);
        if (ui_tabs.live) {
            report.ui_unchecked = ui_tabs.unchecked;
            try kept.append(arena, ui_part.name);
            for (ui_tabs.dead.items) |w| try o.close(w);
        } else if (probe.ui_mode == .auto and !probe.uiExeFound(probe.ctx)) {
            report.ui_missing = true;
        } else {
            _ = try o.open(ui_part);
            for (ui_tabs.dead.items) |w| try o.close(w);
            try started.append(arena, ui_part.name);
        }
    }

    // The Aeons, once, after the UI step and before keys. An error from the UI step (o.open / o.close)
    // returns before this, on purpose: waking Aeons then could create a second Pleroma session. Not earlier:
    // an Aeon tab opened while up still believes there is no Pleroma session would leave two.
    // Only the Aeons a serve stop slept wake, so this is safe for a serve started or kept.
    probe.wakeAeons(probe.ctx);

    // keys: its mutex says whether it runs. Skipped cleanly on platforms where keys isn't used.
    if (!probe.keys_supported) {
        report.keys_skipped = true;
    } else if (probe.keysRunning(probe.ctx)) {
        try kept.append(arena, keys_part.name);
    } else if (try startKeys(arena, deps, &report)) {
        try started.append(arena, keys_part.name);
    }

    // Dead leftovers last, whatever the steps above found.
    const keys_tabs = try sortTabs(arena, rex, o.session, windows, keys_part.label);
    for (serve_tabs.dead.items) |w| try closeLeftover(&o, w);
    for (keys_tabs.dead.items) |w| try closeLeftover(&o, w);

    report.session = o.session;
    report.started = started.items;
    report.kept = kept.items;
    return report;
}

/// Stops serve (waiting for its process), then keys (its stop event, waiting for its mutex), then
/// closes the three tabs in every session labelled "Pleroma". A serve that answers is never killed:
/// one that refused to stop or is still running keeps its tab, and its pid is reported. A serve that
/// doesn't answer but that serveProcess knows by server.json is ended (endServe).
/// A keys that doesn't know the event gets a second wait once its tab is closed. Never kills a
/// session. A Rex failure after the keys step is reported in rex_error, so those results aren't lost.
pub fn down(arena: Allocator, deps: Deps) !Report {
    const probe = deps.probe;
    var report: Report = .{ .session = null, .started = &.{}, .kept = &.{}, .closed = &.{} };

    if (probe.serveAlive(probe.ctx)) {
        // The pid is read before asking: server.json goes later in serve's teardown, but down waits on the process.
        const pid = probe.servePid(probe.ctx);
        if (!probe.shutdown(probe.ctx)) {
            report.serve_stuck = true;
        } else if (pid) |p| {
            var waited: u32 = 0;
            while (!probe.serveGone(probe.ctx, p)) {
                if (waited >= serve_stop_ms) {
                    report.serve_stuck = true;
                    break;
                }
                probe.sleepMs(probe.ctx, poll_ms);
                waited += poll_ms;
            }
            report.serve_stopped = !report.serve_stuck;
        } else report.serve_stopped = true;
        if (report.serve_stuck) report.serve_pid = pid;
    } else if (probe.serveProcess(probe.ctx)) |pid| {
        // A hidden serve that doesn't answer has no tab to close: end its process.
        if (probe.endServe(probe.ctx, pid)) {
            report.serve_ended = pid;
        } else {
            report.serve_stuck = true;
            report.serve_pid = pid;
        }
    }

    var event_unknown = false;
    if (probe.keysRunning(probe.ctx)) {
        if (probe.stopKeys(probe.ctx)) {
            if (waitKeysGone(probe)) report.keys_stopped = true else report.keys_stuck = true;
        } else {
            event_unknown = true;
            report.keys_stuck = true;
        }
    }

    var closed: std.ArrayList([]const u8) = .empty;
    var kept: std.ArrayList([]const u8) = .empty;
    closeTabs(arena, deps.rex, &report, &closed, &kept) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => report.rex_error = try failureMessage(arena, err, deps.data),
    };
    report.closed = closed.items;
    report.kept = kept.items;

    // A keys that doesn't know the event may end when its tab closes.
    if (event_unknown and has(report.closed, keys_part.name) and waitKeysGone(probe)) {
        report.keys_stuck = false;
        report.keys_stopped = true;
    }
    return report;
}

/// down's Rex step: the three tabs in every session labelled "Pleroma", but serve's while it runs.
fn closeTabs(arena: Allocator, rex: rx.Rex, report: *Report, closed: *std.ArrayList([]const u8), kept: *std.ArrayList([]const u8)) !void {
    for (try rex.listSessions(arena)) |s| {
        if (!std.mem.eql(u8, s.label, session_label)) continue;
        if (report.session == null) report.session = s.id;
        const windows = rex.listWindows(arena, s.id) catch |err| switch (err) {
            error.NotFound => continue,
            else => return err,
        };
        for (windows) |w| {
            const part = partOf(w.label) orelse continue;
            if (report.serve_stuck and std.mem.eql(u8, part.name, serve_part.name)) {
                try kept.append(arena, part.name);
                continue;
            }
            try rex.closeWindow(arena, s.id, w.id);
            try closed.append(arena, part.name);
        }
    }
}

fn has(list: []const []const u8, name: []const u8) bool {
    for (list) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

/// One line per part (serve, UI, keys), then the session, then where the logs are.
pub fn formatUp(arena: Allocator, report: Report, data: []const u8) ![]const u8 {
    const sep = std.fs.path.sep;
    var out: std.Io.Writer.Allocating = .init(arena);
    for (parts) |p| {
        const is_ui = std.mem.eql(u8, p.name, ui_part.name);
        const is_keys = std.mem.eql(u8, p.name, keys_part.name);
        if (is_ui and report.ui_disabled) {
            try out.writer.writeAll("UI: disabled\n");
        } else if (is_ui and report.ui_external) {
            if (report.ui_command) |cmd| {
                try out.writer.print("UI: external ({s}) — launch with 'pleroma ui'\n", .{cmd});
            } else {
                try out.writer.writeAll("UI: external — launch with 'pleroma ui'\n");
            }
        } else if (is_ui and report.ui_missing) {
            try out.writer.print("UI: {s} not found (run bun run build in ui/, then pleroma install)\n", .{platform.ui_exe_name});
        } else if (is_keys and report.keys_skipped) {
            try out.writer.writeAll("keys: skipped (not required on this OS; use Rex keybinding or pleroma ui toggle)\n");
        } else if (is_keys and report.keys_failed) {
            if (report.keys_reason) |reason| {
                try out.writer.print("keys: didn't start: {s}\n", .{reason});
            } else try out.writer.print("keys: didn't start; see {s}{c}keys.log\n", .{ data, sep });
        } else if (has(report.started, p.name)) {
            try out.writer.print("{s}: started\n", .{p.name});
        } else if (is_ui and report.ui_unchecked) {
            try out.writer.writeAll("UI: kept: couldn't check it\n");
        } else if (has(report.kept, p.name)) {
            try out.writer.print("{s}: already running\n", .{p.name});
        }
    }
    if (report.session) |s| try out.writer.print("session: {s}\n", .{s});
    if (report.keys_skipped) {
        try out.writer.print("logs: {s}{c}pleroma.log, {s}{c}serve.err\n", .{ data, sep, data, sep });
    } else {
        try out.writer.print("logs: {s}{c}pleroma.log, {s}{c}serve.err, {s}{c}keys.log\n", .{ data, sep, data, sep, data, sep });
    }
    return out.written();
}

/// What was stopped, kept and closed, or "nothing was running". A Rex failure isn't in it:
/// the command prints rex_error after it.
pub fn formatDown(arena: Allocator, report: Report) ![]const u8 {
    if (!report.serve_stopped and !report.serve_stuck and report.serve_ended == null and !report.keys_stopped and !report.keys_stuck and report.closed.len == 0 and report.kept.len == 0) {
        return if (report.rex_error == null) "nothing was running\n" else "";
    }
    var out: std.Io.Writer.Allocating = .init(arena);
    if (report.serve_stopped) try out.writer.writeAll("serve: stopped\n");
    if (report.serve_ended) |pid| try out.writer.print("serve: didn't answer; ended its process (pid {d})\n", .{pid});
    if (report.serve_stuck) {
        try out.writer.writeAll("serve: didn't stop; it is still running");
        if (report.serve_pid) |pid| try out.writer.print(" (pid {d})", .{pid});
        if (platform.is_windows) {
            try out.writer.writeAll(". End the pleroma.exe with \"serve\" in its command line (Task Manager, Details)\n");
        } else if (report.serve_pid) |pid| {
            try out.writer.print(". Stop it with: kill {d} (or ps aux | grep pleroma)\n", .{pid});
        } else {
            try out.writer.writeAll(". Find and stop the pleroma serve process with: ps aux | grep pleroma && kill <pid>\n");
        }
    }
    if (report.keys_stopped) try out.writer.writeAll("keys: stopped\n");
    if (report.keys_stuck) {
        if (platform.is_windows) {
            try out.writer.writeAll("keys: still running; press Ctrl+C where it runs, or end the pleroma.exe with \"keys\" in its command line (Task Manager, Details)\n");
        } else {
            try out.writer.writeAll("keys: still running; stop it with ps aux | grep pleroma && kill <pid>\n");
        }
    }
    for (report.kept) |name| try out.writer.print("kept tab: {s}\n", .{name});
    for (report.closed) |name| try out.writer.print("closed tab: {s}\n", .{name});
    return out.written();
}

/// A FILETIME (100 ns ticks since 1601-01-01 UTC) as Unix ms.
pub fn unixMsFromFiletime(ticks: u64) i64 {
    return platform.unixMsFromFiletime(ticks);
}

/// Whether a live process is the serve server.json names: its image is pleroma.exe on Windows
/// (ASCII case-insensitive) or pleroma on POSIX, and it was created no later than serve wrote
/// started_ms, so a pid reused by a later process doesn't count.
pub fn isServeProcess(image: []const u8, created_ms: i64, started_ms: i64) bool {
    const is_exe = if (platform.is_windows)
        std.ascii.eqlIgnoreCase(std.fs.path.basenameWindows(image), "pleroma.exe")
    else
        std.mem.eql(u8, std.fs.path.basenamePosix(image), "pleroma");
    return is_exe and created_ms <= started_ms;
}

/// What the user reads for an error out of up.
pub fn failureMessage(arena: Allocator, err: anyerror, data: []const u8) ![]const u8 {
    const sep = std.fs.path.sep;
    return switch (err) {
        error.ServeDidntStart => std.fmt.allocPrint(arena, "serve didn't answer within 15 s and was stopped; see {s}{c}serve.err and {s}{c}pleroma.log", .{ data, sep, data, sep }),
        error.ServeExited => std.fmt.allocPrint(arena, "serve exited at once; see {s}{c}serve.err and {s}{c}pleroma.log", .{ data, sep, data, sep }),
        error.ServeHeld => if (platform.is_windows)
            std.fmt.allocPrint(arena, "another serve holds {s} but doesn't answer; run pleroma down to end it, or, if down can't find it, end the pleroma.exe with \"serve\" in its command line (Task Manager, Details); {s}\\pleroma.log may say why", .{ data, data })
        else
            std.fmt.allocPrint(arena, "another serve holds {s} but doesn't answer; run pleroma down to end it, or find and stop it with ps aux | grep pleroma && kill <pid>; {s}/pleroma.log may say why", .{ data, data }),
        error.ServeNotAnswering => std.fmt.allocPrint(arena, "the Pleroma · serve tab is running but doesn't answer for {s}; run pleroma down first", .{data}),
        error.InJob => "this shell runs in a Windows job that serve and keys can't leave; run pleroma up from a Rex tab",
        error.OutputUnwritable => std.fmt.allocPrint(arena, "can't write serve.err or keys.log in {s}", .{data}),
        error.LaunchFailed => if (platform.is_windows)
            "Windows refused to start pleroma.exe in the background"
        else
            "the OS refused to start pleroma in the background",
        error.RexFailed => "Rex didn't answer. Is Rex installed and running?",
        else => std.fmt.allocPrint(arena, "{t}", .{err}),
    };
}

/// A copy of env without the identity of whichever Archon ran pleroma up (serve and keys are
/// the user's, not that Archon's), and without REX_BLOCK: it names the tab up was typed in, and
/// once that tab closes, "rex do" fails with "block target default is ambiguous" (seen
/// 2026-11-28), which is what keys' toggle runs. Keys are case-insensitive on Windows.
pub fn backgroundEnv(arena: Allocator, env: *const std.process.Environ.Map) !std.process.Environ.Map {
    var out = try env.clone(arena);
    if (platform.is_windows) {
        for ([_][]const u8{ "PLEROMA_AGENT", "PLEROMA_TOKEN", "PLEROMA_ROLE", "REX_BLOCK" }) |name| _ = out.swapRemove(name);
    } else {
        var drop: std.ArrayList([]const u8) = .empty;
        for (out.keys()) |k| {
            for ([_][]const u8{ "PLEROMA_AGENT", "PLEROMA_TOKEN", "PLEROMA_ROLE", "REX_BLOCK" }) |name| {
                if (std.ascii.eqlIgnoreCase(k, name)) {
                    try drop.append(arena, k);
                    break;
                }
            }
        }
        for (drop.items) |k| _ = out.swapRemove(k);
    }
    return out;
}

/// data as an absolute path (relative ones are taken from the working folder): Rex tabs start in
/// Rex's folder. down uses it as it is; it has nothing to stop in a folder that isn't there.
pub fn absoluteData(arena: Allocator, io: std.Io, data: []const u8) ![]const u8 {
    return paths.absolute(arena, io, data);
}

/// absoluteData, created if it isn't there: a fresh install has no data folder yet.
pub fn resolveData(arena: Allocator, io: std.Io, data: []const u8) ![]const u8 {
    const abs = try absoluteData(arena, io, data);
    try std.Io.Dir.cwd().createDirPath(io, abs);
    return abs;
}

// ---- the commands ----------------------------------------------------------

const usage_up = "usage: pleroma up [--data D] [--no-ui] [--json]\n";
const usage_down = "usage: pleroma down [--data D] [--json]\n";

const Args = struct { data: ?[]const u8 = null, json: bool = false, no_ui: bool = false };

fn parseArgs(args: []const []const u8, is_up: bool) ?Args {
    var a: Args = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--data") and i + 1 < args.len) {
            i += 1;
            a.data = args[i];
        } else if (std.mem.eql(u8, args[i], "--json")) {
            a.json = true;
        } else if (is_up and std.mem.eql(u8, args[i], "--no-ui")) {
            a.no_ui = true;
        } else return null;
    }
    return a;
}

pub fn cliUp(gpa: Allocator, args: []const []const u8) !u8 {
    return cli(gpa, args, true);
}

pub fn cliDown(gpa: Allocator, args: []const []const u8) !u8 {
    return cli(gpa, args, false);
}

fn cli(gpa: Allocator, args: []const []const u8, is_up: bool) !u8 {
    const name = if (is_up) "up" else "down";
    const parsed = parseArgs(args, is_up) orelse {
        std.debug.print("{s}", .{if (is_up) usage_up else usage_down});
        return 2;
    };
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = rt.io();

    const given = parsed.data orelse try paths.dataDir(arena, rt.env());
    const data = (if (is_up) resolveData(arena, io, given) else absoluteData(arena, io, given)) catch |err| {
        std.debug.print("pleroma {s}: can't {s} the data folder {s}: {t}\n", .{ name, if (is_up) "create" else "find", given, err });
        return 1;
    };
    const self_exe = try std.process.executablePathAlloc(io, arena);

    var ui_cfg: config.UiConfig = .{};
    if (is_up) {
        ui_cfg = config.resolveUi(arena, rt.env(), config.loadBestEffort(arena, io, data)) catch .{};
        if (parsed.no_ui) ui_cfg.mode = .none;
    }
    const ui_cmd_display: ?[]const u8 = if (ui_cfg.command.len > 0)
        try std.mem.join(arena, " ", ui_cfg.command)
    else
        null;

    var runner: run.ProcessRunner = .{};
    var rex_client: rex_cli.RexCli = .{ .runner = runner.runner(), .rex_path = try paths.rexPath(arena, rt.env()) };
    var real: RealProbe = .{
        .gpa = gpa,
        .data = data,
        .exe = self_exe,
        .ui_mode = ui_cfg.mode,
        .ui_open_in_rex = ui_cfg.open_in_rex,
        .ui_cmd_display = ui_cmd_display,
    };
    defer real.deinit();
    const deps: Deps = .{ .rex = rex_client.rex(), .probe = real.probe(), .exe = self_exe, .data = data };

    const report = (if (is_up) up(arena, deps) else down(arena, deps)) catch |err| {
        std.debug.print("pleroma {s}: {s}\n", .{ name, try failureMessage(arena, err, data) });
        return 1;
    };
    const text = if (parsed.json)
        try std.fmt.allocPrint(arena, "{f}\n", .{std.json.fmt(report, .{})})
    else if (is_up) try formatUp(arena, report, data) else try formatDown(arena, report);
    var buf: [1024]u8 = undefined;
    var stdout = rt.stdout().writerStreaming(io, &buf);
    stdout.interface.writeAll(text) catch return stdout.err orelse error.WriteFailed;
    stdout.interface.flush() catch return stdout.err orelse error.WriteFailed;
    // down's serve and keys lines are out first: a Rex failure after them can't hide them.
    if (report.rex_error) |msg| {
        std.debug.print("pleroma {s}: {s}\n", .{ name, msg });
        return 1;
    }
    // keys that didn't start or can't be stopped, or a serve still running: the report above says how.
    if (report.keys_failed or report.keys_stuck or report.serve_stuck) return 1;
    return 0;
}

// ---- the real Probe ----------------------------------------------------------

/// server.json reads and GET /v1/state with its token answers 200: a file alone isn't enough.
pub fn serveAnswers(gpa: Allocator, data: []const u8) bool {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const info = store.readServerInfo(arena, rt.io(), data) catch return false;
    // Not Client.fromEnv: --data may differ from PLEROMA_DATA.
    const c: client_mod.Client = .{ .port = info.port, .identity = .{ .user = info.admin_token }, .timeout_ms = 2000 };
    const reply = c.get(arena, "/v1/state") catch return false;
    return reply.status == 200;
}

/// Sends wake_aeons as the user to the serve <data>\server.json names (2 s timeout), so the
/// Aeons a serve stop put to sleep wake. Every failure is ignored.
pub fn wakeStoppedAeons(gpa: Allocator, data: []const u8) void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const info = store.readServerInfo(arena, rt.io(), data) catch return;
    // Not Client.fromEnv: --data may differ from PLEROMA_DATA.
    const c: client_mod.Client = .{ .port = info.port, .identity = .{ .user = info.admin_token }, .timeout_ms = 2000 };
    _ = c.command(arena, .wake_aeons) catch {};
}

/// Whether `pleroma keys` is currently running (Windows named mutex; false on macOS).
pub fn keysHeld() bool {
    return keys_mod.isRunning();
}

const RealProbe = struct {
    gpa: Allocator,
    data: []const u8,
    exe: []const u8,
    ui_mode: config.UiMode = .auto,
    ui_open_in_rex: bool = true,
    ui_cmd_display: ?[]const u8 = null,
    /// The handles of what start launched, by Background, so exitCode and kill use the handle
    /// and not a pid that may have been reused.
    children: [2]?detach.Child = .{ null, null },

    fn probe(self: *RealProbe) Probe {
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
            .keys_supported = keys_mod.supported,
            .ui_mode = self.ui_mode,
            .ui_open_in_rex = self.ui_open_in_rex,
            .ui_cmd_display = self.ui_cmd_display,
            .wakeAeons = wakeAeons,
        };
    }

    /// Closes our handles; the processes run on.
    fn deinit(self: *RealProbe) void {
        for (&self.children) |*slot| if (slot.*) |*c| {
            c.close();
            slot.* = null;
        };
    }

    fn from(ctx: ?*anyopaque) *RealProbe {
        return @ptrCast(@alignCast(ctx.?));
    }

    fn child(self: *RealProbe, pid: u32) ?detach.Child {
        for (self.children) |slot| if (slot) |c| {
            if (c.pid == pid) return c;
        };
        return null;
    }

    fn serveAlive(ctx: ?*anyopaque) bool {
        const self = from(ctx);
        return serveAnswers(self.gpa, self.data);
    }

    fn servePid(ctx: ?*anyopaque) ?u32 {
        const self = from(ctx);
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const info = store.readServerInfo(arena_state.allocator(), rt.io(), self.data) catch return null;
        return info.pid;
    }

    /// serve closes the Aeon tabs, stops the Launcher and drains Rex while server.json is still there,
    /// and removes it later in its teardown, so down waits on the process, not on the file.
    fn serveGone(ctx: ?*anyopaque, pid: u32) bool {
        _ = ctx;
        return !platform.processAlive(pid);
    }

    /// server.json's pid, when isServeProcess says that live process is serve.
    fn serveProcess(ctx: ?*anyopaque) ?u32 {
        const self = from(ctx);
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const info = store.readServerInfo(arena, rt.io(), self.data) catch return null;
        const id = platform.processIdentity(arena, info.pid) orelse return null;
        if (!isServeProcess(id.image, id.created_ms, info.started_ms)) return null;
        return info.pid;
    }

    /// Terminates pid and waits up to 5 s for it to end.
    fn endServe(ctx: ?*anyopaque, pid: u32) bool {
        _ = ctx;
        return platform.terminateAndWait(rt.io(), pid, serve_end_ms);
    }

    fn keysRunning(ctx: ?*anyopaque) bool {
        _ = ctx;
        return keysHeld();
    }

    fn shutdown(ctx: ?*anyopaque) bool {
        const self = from(ctx);
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const info = store.readServerInfo(arena, rt.io(), self.data) catch return false;
        const c: client_mod.Client = .{ .port = info.port, .identity = .{ .user = info.admin_token }, .timeout_ms = 2000 };
        const reply = c.post(arena, "/v1/shutdown", "{}") catch return false;
        return reply.status == 200;
    }

    fn sleepMs(ctx: ?*anyopaque, ms: u32) void {
        _ = ctx;
        rt.io().sleep(.fromMilliseconds(ms), .awake) catch {};
    }

    /// The UI tab runs `<exe> ui`, which runs a custom command when configured or looks for pleroma-ui(.exe).
    fn uiExeFound(ctx: ?*anyopaque) bool {
        const self = from(ctx);
        if (self.ui_mode == .command) return true;
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const found = launch.findUiExe(arena_state.allocator(), rt.io(), rt.env(), self.exe) catch return false;
        return found != null;
    }

    /// <exe> serve|keys --data <data>, in <data>, with the agent identity dropped from its
    /// environment, writing <data>/serve.err or <data>/keys.log.
    fn start(ctx: ?*anyopaque, which: Background) anyerror!u32 {
        const self = from(ctx);
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const env = try backgroundEnv(arena, rt.env());
        const name = @tagName(which);
        const output = try std.fs.path.join(arena, &.{ self.data, if (which == .serve) "serve.err" else "keys.log" });
        const argv = [_][]const u8{ self.exe, name, "--data", self.data };
        const started = try detach.start(self.gpa, .{ .argv = &argv, .cwd = self.data, .env = &env, .output = output });
        const slot = &self.children[@intFromEnum(which)];
        if (slot.*) |*old| old.close();
        slot.* = started;
        return started.pid;
    }

    fn exitCode(ctx: ?*anyopaque, pid: u32) ?u32 {
        const c = from(ctx).child(pid) orelse return null;
        return c.exitCode();
    }

    fn kill(ctx: ?*anyopaque, pid: u32) void {
        const c = from(ctx).child(pid) orelse return;
        c.kill();
    }

    fn stopKeys(ctx: ?*anyopaque) bool {
        _ = ctx;
        return keys_mod.signalStop(keys_mod.stop_event_name);
    }

    fn wakeAeons(ctx: ?*anyopaque) void {
        const self = from(ctx);
        wakeStoppedAeons(self.gpa, self.data);
    }
};
