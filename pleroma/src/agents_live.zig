//! P4's live script (`zig build live-agents`), never part of `zig build test`. It runs a
//! scratch serve with agents on, a fake Archon (cmd /k under pleroma exec) that types CLI
//! lines into its own tab, and real Claude Code and agy Familiars. It touches only the
//! scratch folders below and the pleroma-test-* sessions it creates, and it costs real
//! Claude and Gemini usage.
//!
//! With PLEROMA_LIVE_AGY_INSTALL=1 it installs its own Pleroma agy plugin and uninstalls it
//! in a defer (P4 call 14). A failed setup step stops the run; a failed check is recorded
//! and the run goes on. Checks, notes and timings are written to <scratch>\p4-report.txt
//! after every step. PLEROMA_LIVE_SCRATCH overrides the scratch folder.
//!
//! The trust probe (does agy ask to trust a new subfolder of a trusted folder?) runs only
//! with PLEROMA_LIVE_TRUST_PROBE=1: it leaves agy's trust dialog open for 15 s, and nobody may
//! answer it, since an answer adds the folder to the user's trustedWorkspaces.
//!
//! PLEROMA_LIVE_NUDGE_LOOP=N runs only N rounds of the smoke-claude check (no agy, no
//! Gemini usage) and writes <scratch>\p6-nudge-report.txt. Each round records what the idle
//! nudge met: the pane before the code word, the sink's nudge lines, and the prompts Claude
//! Code took (from its history.jsonl, read only). A stuck round's tab is closed, never typed into.
//!
//! PLEROMA_LIVE_REAL_ARCHON=1 runs only the P6 rehearsal and writes <scratch>\p6-archon-report.txt:
//! a real Claude Archon (no PLEROMA_ARCHON_ARGV) spawns one Claude Familiar, asks the user, takes
//! the script's answer and retires. A stuck step captures the session's panes; nothing is typed.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const rt = @import("rt.zig");
const paths = @import("paths.zig");
const run = @import("rex/run.zig");
const cli = @import("rex/cli.zig");
const rx = @import("rex/rex.zig");
const model = @import("core/model.zig");
const store = @import("server/store.zig");
const trust = @import("agents/trust.zig");
const testkit = @import("server/testkit.zig");

const io = std.testing.io;
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const page = std.heap.page_allocator;

const archon_id = "ialdabaoth";
const archon_name = "Ialdabaoth";
const archon_label = "pleroma-test-Archon Ialdabaoth";

const Check = struct { name: []const u8, ok: bool, detail: []const u8 };
const Bound = struct { session: []const u8, window: []const u8, block: []const u8 };
const Typed = struct { ok: bool, out: []const u8 };
const Waited = struct { ok: bool, why: []const u8 };
const LogLine = struct { ms: i64, msg: []const u8 };
const AgyMode = enum { off, installed, preinstalled };

const Ev = struct { seq: u64 = 0, ts: i64 = 0, ev: std.json.Value = .null };
const Fam = struct { id: []const u8, state: []const u8, unread: usize = 0 };
const Arch = struct { id: []const u8, state: []const u8, unread: usize = 0, familiars: []const Fam = &.{} };
const View = struct { archons: []const Arch = &.{} };
const Win = struct { window_id: []const u8, label: []const u8 = "" };

extern "kernel32" fn WaitForSingleObject(handle: std.os.windows.HANDLE, ms: std.os.windows.DWORD) callconv(.winapi) std.os.windows.DWORD;

fn sleepMs(ms: u32) void {
    io.sleep(.fromMilliseconds(ms), .awake) catch {};
}

fn nowMs() i64 {
    return std.Io.Clock.real.now(io).toMilliseconds();
}

fn has(haystack: []const u8, needle: []const u8) bool {
    return std.mem.find(u8, haystack, needle) != null;
}

/// Agents write freely ("Wrote it"), so their text is matched ignoring ASCII case.
fn hasI(haystack: []const u8, needle: []const u8) bool {
    return std.ascii.findIgnoreCase(haystack, needle) != null;
}

fn oneOf(s: []const u8, list: []const []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, s, x)) return true;
    return false;
}

fn exists(p: []const u8) bool {
    Dir.cwd().access(io, p, .{}) catch return false;
    return true;
}

/// A file's bytes, or null when it is missing or empty.
fn readSmall(a: Allocator, p: []const u8) ?[]const u8 {
    const t = Dir.cwd().readFileAlloc(io, p, a, .limited(16 << 20)) catch return null;
    return if (t.len == 0) null else t;
}

fn tail(s: []const u8, n: usize) []const u8 {
    return if (s.len > n) s[s.len - n ..] else s;
}

fn trim(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \r\n");
}

fn lower(a: Allocator, s: []const u8) []const u8 {
    return std.ascii.allocLowerString(a, s) catch s;
}

/// The event's payload when its tag is tag.
fn payload(e: Ev, tag: []const u8) ?std.json.ObjectMap {
    if (e.ev != .object) return null;
    const v = e.ev.object.get(tag) orelse return null;
    return if (v == .object) v.object else null;
}

fn str(o: std.json.ObjectMap, key: []const u8) []const u8 {
    const v = o.get(key) orelse return "";
    return if (v == .string) v.string else "";
}

/// The first mail from from whose text contains needle.
fn mailFrom(evs: []const Ev, from: []const u8, needle: []const u8) ?Ev {
    for (evs) |e| if (payload(e, "mail_sent")) |m| {
        if (std.mem.eql(u8, str(m, "from"), from) and hasI(str(m, "text"), needle)) return e;
    };
    return null;
}

/// The cause of agent's first move to state to after seq, or null.
fn causeOf(evs: []const Ev, agent: []const u8, to: []const u8, after: u64) ?[]const u8 {
    for (evs) |e| if (e.seq > after) if (payload(e, "state_changed")) |s| {
        if (std.mem.eql(u8, str(s, "agent"), agent) and std.mem.eql(u8, str(s, "to"), to)) return str(s, "cause");
    };
    return null;
}

fn seqOf(evs: []const Ev, agent: []const u8, to: []const u8, after: u64) ?u64 {
    for (evs) |e| if (e.seq > after) if (payload(e, "state_changed")) |s| {
        if (std.mem.eql(u8, str(s, "agent"), agent) and std.mem.eql(u8, str(s, "to"), to)) return e.seq;
    };
    return null;
}

fn lastSeq(evs: []const Ev) u64 {
    return if (evs.len == 0) 0 else evs[evs.len - 1].seq;
}

const Live = struct {
    arena_state: std.heap.ArenaAllocator,
    runner: run.ProcessRunner = .{},
    client: cli.RexCli = undefined,
    rex_path: []const u8 = "",
    agy: []const u8 = "",
    scratch: []const u8 = "",
    exe: []const u8 = "",
    data: []const u8 = "",
    live: []const u8 = "",
    ws: []const u8 = "",
    plugin_dir: []const u8 = "",
    report_path: []const u8 = "",
    port: u16 = 0,
    admin: []const u8 = "",
    t0: i64 = 0,
    checks: std.ArrayList(Check) = .empty,
    notes: std.ArrayList([]const u8) = .empty,
    labels: std.StringArrayHashMapUnmanaged(void) = .empty,
    inbox: std.ArrayList(u8) = .empty,
    /// The Archon's current session and block; empty while it has no tab.
    session: []const u8 = "",
    block: []const u8 = "",
    typed: u32 = 0,
    spike_off: bool = false,
    serve: ?std.process.Child = null,
    serve_reaped: bool = false,
    /// PLEROMA_LIVE_NUDGE_LOOP: rounds of the nudge loop; 0 runs the whole script.
    loops: usize = 0,
    /// PLEROMA_LIVE_REAL_ARCHON=1: the rehearsal with a real Claude Archon.
    real_archon: bool = false,

    fn init(self: *Live) !void {
        self.* = .{ .arena_state = .init(page) };
        const a = self.mem();
        const env = rt.env();
        const s = env.get("PLEROMA_LIVE_SCRATCH") orelse "";
        self.scratch = if (s.len > 0) try a.dupe(u8, s) else blk: {
            const base = env.get("TEMP") orelse env.get("TMPDIR") orelse env.get("TMP") orelse "/tmp";
            break :blk try std.fs.path.join(a, &.{ base, "pleroma-scratch" });
        };
        self.rex_path = try paths.rexPath(a, env);
        self.client = .{ .runner = self.runner.runner(), .rex_path = self.rex_path };
        const agy_env = env.get("PLEROMA_AGY") orelse "";
        self.agy = if (agy_env.len > 0) try a.dupe(u8, agy_env) else try std.fs.path.join(a, &.{ env.get("LOCALAPPDATA") orelse return error.LocalAppDataNotSet, "agy", "bin", "agy.exe" });
        self.exe = try self.path(&.{ "bin", "pleroma-p4.exe" });
        self.data = try self.path(&.{"p4-data"});
        self.live = try self.path(&.{"p4-live"});
        self.ws = try self.path(&.{"agy-ws"});
        self.plugin_dir = try self.path(&.{"p4-plugin"});
        self.loops = std.fmt.parseInt(usize, env.get("PLEROMA_LIVE_NUDGE_LOOP") orelse "0", 10) catch 0;
        self.real_archon = std.mem.eql(u8, env.get("PLEROMA_LIVE_REAL_ARCHON") orelse "", "1");
        self.report_path = try self.path(&.{if (self.real_archon) "p6-archon-report.txt" else if (self.loops > 0) "p6-nudge-report.txt" else "p4-report.txt"});
        self.t0 = nowMs();
    }

    fn deinit(self: *Live) void {
        self.writeReport();
        std.debug.print("report: {s}\n", .{self.report_path});
        self.arena_state.deinit();
    }

    fn mem(self: *Live) Allocator {
        return self.arena_state.allocator();
    }

    /// scratch joined with parts, in the run's arena.
    fn path(self: *Live, parts: []const []const u8) ![]const u8 {
        var all: std.ArrayList([]const u8) = .empty;
        try all.append(self.mem(), self.scratch);
        try all.appendSlice(self.mem(), parts);
        return std.fs.path.join(self.mem(), all.items);
    }

    fn rex(self: *Live) rx.Rex {
        return self.client.rex();
    }

    // ---- the report ----------------------------------------------------------

    fn note(self: *Live, comptime fmt: []const u8, args: anytype) void {
        const body = std.fmt.allocPrint(self.mem(), fmt, args) catch return;
        const line = std.fmt.allocPrint(self.mem(), "[{d:.1} s] {s}", .{ @as(f64, @floatFromInt(nowMs() - self.t0)) / 1000.0, body }) catch return;
        std.debug.print("{s}\n", .{line});
        self.notes.append(self.mem(), line) catch {};
        self.writeReport();
    }

    fn check(self: *Live, name: []const u8, ok: bool, comptime fmt: []const u8, args: anytype) void {
        const detail = std.fmt.allocPrint(self.mem(), fmt, args) catch "";
        self.checks.append(self.mem(), .{ .name = self.mem().dupe(u8, name) catch name, .ok = ok, .detail = detail }) catch {};
        self.note("{s} {s}: {s}", .{ if (ok) "PASS" else "FAIL", name, detail });
    }

    fn writeReport(self: *Live) void {
        var tmp = std.heap.ArenaAllocator.init(page);
        defer tmp.deinit();
        var out: std.Io.Writer.Allocating = .init(tmp.allocator());
        const w = &out.writer;
        var failed: usize = 0;
        for (self.checks.items) |c| if (!c.ok) {
            failed += 1;
        };
        const what = if (self.real_archon) "P6 rehearsal (zig build live-agents, PLEROMA_LIVE_REAL_ARCHON)" else if (self.loops > 0) "P6 nudge loop (zig build live-agents, PLEROMA_LIVE_NUDGE_LOOP)" else "P4 live run (zig build live-agents)";
        w.print("{s}: {d} checks, {d} failed\n\n", .{ what, self.checks.items.len, failed }) catch return;
        for (self.checks.items) |c| w.print("{s} {s}: {s}\n", .{ if (c.ok) "PASS" else "FAIL", c.name, c.detail }) catch return;
        w.print("\nLog:\n", .{}) catch return;
        for (self.notes.items) |n| w.print("{s}\n", .{n}) catch return;
        Dir.cwd().writeFile(io, .{ .sub_path = self.report_path, .data = out.written() }) catch {};
    }

    // ---- Rex -----------------------------------------------------------------

    fn rexRaw(self: *Live, a: Allocator, args: []const []const u8) ![]const u8 {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.append(a, self.rex_path);
        try argv.appendSlice(a, args);
        const r = try self.runner.runner().run(a, argv.items, null, rx.call_timeout_ms);
        if (r.code != 0) return error.RexFailed;
        return r.stdout;
    }

    /// Sessions labelled label, by id.
    fn sessionsLabelled(self: *Live, a: Allocator, label: []const u8) ![]const []const u8 {
        const Ls = struct { sessions: []const struct { session_id: []const u8, label: []const u8 = "" } = &.{} };
        const ls = try std.json.parseFromSliceLeaky(Ls, a, try self.rexRaw(a, &.{ "ls", "--json" }), .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
        var out: std.ArrayList([]const u8) = .empty;
        for (ls.sessions) |s| if (std.mem.eql(u8, s.label, label)) try out.append(a, s.session_id);
        return out.items;
    }

    fn sessionAlive(self: *Live, a: Allocator, session: []const u8) !bool {
        const Ls = struct { sessions: []const struct { session_id: []const u8 } = &.{} };
        const ls = try std.json.parseFromSliceLeaky(Ls, a, try self.rexRaw(a, &.{ "ls", "--json" }), .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
        for (ls.sessions) |s| if (std.mem.eql(u8, s.session_id, session)) return true;
        return false;
    }

    fn windows(self: *Live, a: Allocator, session: []const u8) ![]const Win {
        const Ls = struct { windows: []const Win = &.{} };
        const ls = try std.json.parseFromSliceLeaky(Ls, a, try self.rexRaw(a, &.{ "window", "ls", "-s", session, "--json" }), .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
        return ls.windows;
    }

    /// Records every new tab label in the Archon's session.
    fn sampleLabels(self: *Live, a: Allocator) void {
        if (self.session.len == 0) return;
        const ws = self.windows(a, self.session) catch return;
        for (ws) |w| {
            if (self.labels.contains(w.label)) continue;
            const copy = self.mem().dupe(u8, w.label) catch continue;
            self.labels.put(self.mem(), copy, {}) catch continue;
            self.note("label seen: {s}", .{copy});
        }
    }

    /// Kills each Archon session that wasn't there before the run.
    fn killNew(self: *Live, before: []const []const u8) void {
        var tmp = std.heap.ArenaAllocator.init(page);
        defer tmp.deinit();
        const now = self.sessionsLabelled(tmp.allocator(), archon_label) catch return;
        for (now) |id| {
            for (before) |b| {
                if (std.mem.eql(u8, b, id)) break;
            } else {
                self.rex().killSession(tmp.allocator(), id) catch {};
                self.note("teardown: killed leftover session {s}", .{id});
            }
        }
    }

    // ---- the server ----------------------------------------------------------

    fn command(self: *Live, a: Allocator, cmd: anytype) !testkit.TestServer.Reply {
        const body = try std.json.Stringify.valueAlloc(a, .{ .command = cmd }, .{});
        return testkit.fetch(a, self.port, .POST, "/v1/command", self.admin, body);
    }

    fn view(self: *Live, a: Allocator) !View {
        const r = try testkit.fetch(a, self.port, .GET, "/v1/state", self.admin, null);
        if (r.status != 200) return error.StateFailed;
        return std.json.parseFromSliceLeaky(View, a, r.body, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    }

    fn stateOf(self: *Live, a: Allocator, id: []const u8) ?[]const u8 {
        const v = self.view(a) catch return null;
        for (v.archons) |ar| {
            if (std.mem.eql(u8, ar.id, id)) return ar.state;
            for (ar.familiars) |f| if (std.mem.eql(u8, f.id, id)) return f.state;
        }
        return null;
    }

    fn events(self: *Live, a: Allocator) ![]const Ev {
        const p = try std.fs.path.join(a, &.{ self.data, "events.jsonl" });
        const text = readSmall(a, p) orelse return &.{};
        var out: std.ArrayList(Ev) = .empty;
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |line| {
            const l = trim(line);
            if (l.len == 0) continue;
            const e = std.json.parseFromSliceLeaky(Ev, a, l, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch continue;
            try out.append(a, e);
        }
        return out.items;
    }

    fn logText(self: *Live, a: Allocator) []const u8 {
        const p = std.fs.path.join(a, &.{ self.data, "pleroma.log" }) catch return "";
        return readSmall(a, p) orelse "";
    }

    /// "<ISO time> <level> <message>" lines, as messages with their time.
    fn logLines(self: *Live, a: Allocator) []const LogLine {
        var out: std.ArrayList(LogLine) = .empty;
        var it = std.mem.splitScalar(u8, self.logText(a), '\n');
        while (it.next()) |raw| {
            const line = trim(raw);
            const sp1 = std.mem.findScalar(u8, line, ' ') orelse continue;
            const rest = line[sp1 + 1 ..];
            const sp2 = std.mem.findScalar(u8, rest, ' ') orelse continue;
            out.append(a, .{ .ms = rx.rfc3339Ms(line[0..sp1]) catch 0, .msg = rest[sp2 + 1 ..] }) catch {};
        }
        return out.items;
    }

    /// The newest rex_bound for agent.
    fn boundIn(self: *Live, a: Allocator, agent: []const u8) ?Bound {
        const evs = self.events(a) catch return null;
        var got: ?Bound = null;
        for (evs) |e| if (payload(e, "rex_bound")) |b| {
            if (std.mem.eql(u8, str(b, "agent"), agent)) got = .{ .session = str(b, "session_id"), .window = str(b, "window_id"), .block = str(b, "block_id") };
        };
        return got;
    }

    fn keep(self: *Live, b: Bound) Bound {
        return .{
            .session = self.mem().dupe(u8, b.session) catch b.session,
            .window = self.mem().dupe(u8, b.window) catch b.window,
            .block = self.mem().dupe(u8, b.block) catch b.block,
        };
    }

    // ---- the fake Archon -----------------------------------------------------

    /// Types "<exe>" <args> > out\NN-<name>.txt into the fake Archon's cmd, with a marker file for
    /// the outcome, and waits up to wait_ms for the marker.
    fn archonWait(self: *Live, name: []const u8, args: []const u8, wait_ms: u32) !Typed {
        if (self.session.len == 0) return error.NoArchonTab;
        self.typed += 1;
        const a = self.mem();
        const stem = try std.fmt.allocPrint(a, "{d:0>2}-{s}", .{ self.typed, name });
        const line = try std.fmt.allocPrint(a, "\"{s}\" {s} > out\\{s}.txt 2>&1 && echo ok> out\\{s}.code || echo fail> out\\{s}.code", .{ self.exe, args, stem, stem, stem });
        try self.rex().typeLine(a, self.session, self.block, line);
        const code_path = try std.fmt.allocPrint(a, "{s}\\out\\{s}.code", .{ self.live, stem });
        const out_path = try std.fmt.allocPrint(a, "{s}\\out\\{s}.txt", .{ self.live, stem });
        const start = nowMs();
        while (nowMs() - start < wait_ms) {
            if (readSmall(a, code_path)) |code| {
                const out = readSmall(a, out_path) orelse "";
                const ok = std.mem.startsWith(u8, trim(code), "ok");
                self.note("archon> {s}: {s}: {s}", .{ args, if (ok) "ok" else "FAILED", tail(trim(out), 600) });
                return .{ .ok = ok, .out = out };
            }
            sleepMs(250);
        }
        self.note("archon> {s}: no outcome within {d} s", .{ args, wait_ms / 1000 });
        return error.ArchonLineTimeout;
    }

    fn archon(self: *Live, name: []const u8, comptime fmt: []const u8, args: anytype) !Typed {
        return self.archonWait(name, try std.fmt.allocPrint(self.mem(), fmt, args), 60_000);
    }

    fn readInbox(self: *Live) void {
        const t = self.archon("inbox", "inbox", .{}) catch return;
        self.inbox.appendSlice(self.mem(), t.out) catch {};
    }

    /// One poll step: new tab labels, and the Archon's mail read, so the Rex sink never has a
    /// reason to type a nudge into the fake Archon's cmd.
    fn pump(self: *Live) void {
        var tmp = std.heap.ArenaAllocator.init(page);
        defer tmp.deinit();
        self.sampleLabels(tmp.allocator());
        if (self.session.len == 0) return;
        const v = self.view(tmp.allocator()) catch return;
        for (v.archons) |ar| {
            if (!std.mem.eql(u8, ar.id, archon_id) or ar.unread == 0) continue;
            if (!oneOf(ar.state, &.{ "working", "waiting", "idle", "asking", "blocked", "sleeping_requested" })) continue;
            self.readInbox();
        }
    }

    // ---- waits ---------------------------------------------------------------

    /// Until id's state is one of want (returned) or ms run out (null).
    fn waitState(self: *Live, id: []const u8, want: []const []const u8, ms: u32) ?[]const u8 {
        const start = nowMs();
        while (nowMs() - start < ms) {
            {
                var tmp = std.heap.ArenaAllocator.init(page);
                defer tmp.deinit();
                if (self.stateOf(tmp.allocator(), id)) |s| {
                    if (oneOf(s, want)) return self.mem().dupe(u8, s) catch null;
                }
            }
            self.pump();
            sleepMs(1000);
        }
        return null;
    }

    /// Until a mail from from contains needle; stops early when from reaches a state it
    /// can't send from.
    fn waitMail(self: *Live, from: []const u8, needle: []const u8, ms: u32) Waited {
        const start = nowMs();
        while (nowMs() - start < ms) {
            {
                var tmp = std.heap.ArenaAllocator.init(page);
                defer tmp.deinit();
                const evs = self.events(tmp.allocator()) catch &.{};
                if (mailFrom(evs, from, needle) != null) return .{ .ok = true, .why = "" };
                if (self.stateOf(tmp.allocator(), from)) |s| {
                    if (oneOf(s, &.{ "lost", "failed", "done", "blocked", "paused", "asking" })) return .{ .ok = false, .why = self.mem().dupe(u8, s) catch "" };
                }
            }
            self.pump();
            sleepMs(1000);
        }
        return .{ .ok = false, .why = "timeout" };
    }

    /// Until the pane reports idle or done, or (with no record) the agent says waiting.
    fn waitIdle(self: *Live, id: []const u8, b: Bound, ms: u32) bool {
        const start = nowMs();
        while (nowMs() - start < ms) {
            {
                var tmp = std.heap.ArenaAllocator.init(page);
                defer tmp.deinit();
                const ta = tmp.allocator();
                if (self.rex().programStatus(ta, b.session, b.block)) |ans| switch (ans) {
                    .record => |r| if (r.state == .idle or r.state == .done) return true,
                    .none => if (self.stateOf(ta, id)) |s| {
                        if (oneOf(s, &.{ "waiting", "idle" })) return true;
                    },
                    else => {},
                } else |_| {}
            }
            self.pump();
            sleepMs(1000);
        }
        return false;
    }

    /// Milliseconds until window left session (or the session went), or null after ms.
    fn waitWindowGone(self: *Live, session: []const u8, window: []const u8, ms: u32) ?i64 {
        const start = nowMs();
        while (nowMs() - start < ms) {
            {
                var tmp = std.heap.ArenaAllocator.init(page);
                defer tmp.deinit();
                const ws = self.windows(tmp.allocator(), session) catch &.{};
                var open = false;
                for (ws) |w| {
                    if (std.mem.eql(u8, w.window_id, window)) open = true;
                }
                if (!open) return nowMs() - start;
            }
            self.pump();
            sleepMs(500);
        }
        return null;
    }

    fn waitSessionGone(self: *Live, session: []const u8, ms: u32) ?i64 {
        const start = nowMs();
        while (nowMs() - start < ms) {
            {
                var tmp = std.heap.ArenaAllocator.init(page);
                defer tmp.deinit();
                if (self.sessionAlive(tmp.allocator(), session)) |alive| {
                    if (!alive) return nowMs() - start;
                } else |_| {}
            }
            sleepMs(500);
        }
        return null;
    }

    /// Until agent has a rex_bound whose session isn't not_session.
    fn waitBound(self: *Live, agent: []const u8, not_session: ?[]const u8, ms: u32) ?Bound {
        const start = nowMs();
        while (nowMs() - start < ms) {
            {
                var tmp = std.heap.ArenaAllocator.init(page);
                defer tmp.deinit();
                if (self.boundIn(tmp.allocator(), agent)) |b| {
                    if (not_session == null or !std.mem.eql(u8, b.session, not_session.?)) return self.keep(b);
                }
            }
            sleepMs(500);
        }
        return null;
    }

    /// A Familiar still live after a failed step is paused, so the Archon can sleep later.
    fn settle(self: *Live, id: []const u8) void {
        var tmp = std.heap.ArenaAllocator.init(page);
        defer tmp.deinit();
        const s = self.stateOf(tmp.allocator(), id) orelse return;
        if (oneOf(s, &.{ "done", "failed", "lost", "paused", "retired" })) return;
        const r = self.command(tmp.allocator(), .{ .pause = .{ .familiar = id } }) catch |err| return self.note("settle {s}: pause failed: {t}", .{ id, err });
        self.note("settle {s} (was {s}): pause -> HTTP {d}", .{ id, s, r.status });
        const after = self.waitState(id, &.{ "done", "failed", "lost", "paused" }, 120_000) orelse "still live";
        self.note("settle {s}: {s}", .{ id, after });
    }

    // ---- setup ---------------------------------------------------------------

    fn setupFolders(self: *Live) !void {
        const cwd = Dir.cwd();
        try cwd.createDirPath(io, try self.path(&.{"bin"}));
        cwd.copyFile(build_options.pleroma_exe, cwd, self.exe, io, .{}) catch |err| {
            std.debug.print("can't copy the exe to {s} (is a serve from an earlier run still running?): {t}\n", .{ self.exe, err });
            return err;
        };
        cwd.deleteTree(io, self.data) catch {};
        cwd.deleteTree(io, self.live) catch {};
        try cwd.createDirPath(io, self.data);
        try cwd.createDirPath(io, try self.path(&.{ "p4-live", "out" }));
        try cwd.createDirPath(io, try self.path(&.{ "p4-live", "briefs" }));
        try cwd.createDirPath(io, self.ws);
        // Only this run's own files in the agy workspace, by name.
        for ([_][]const u8{ "hello-agy.txt", "count.txt" }) |n| cwd.deleteFile(io, try std.fs.path.join(self.mem(), &.{ self.ws, n })) catch {};
        self.note("setup: exe {s}, data {s}, Archon folder {s}, agy folder {s}", .{ self.exe, self.data, self.live, self.ws });
    }

    fn spikePaths(self: *Live) ![2][]const u8 {
        const on = try std.fs.path.join(self.mem(), &.{ self.ws, ".agents", "plugins", "pleroma-spike" });
        return .{ on, try std.fmt.allocPrint(self.mem(), "{s}.off", .{on}) };
    }

    /// P0's leftover workspace plugin is renamed to .off for the run. A killed run may have left
    /// it renamed already; that's fine.
    fn spikeOff(self: *Live) !void {
        const p = try self.spikePaths();
        if (exists(p[0]) and exists(p[1])) {
            std.debug.print("both {s} and {s} exist; sort them out by hand first\n", .{ p[0], p[1] });
            return error.SpikeBothCopies;
        }
        if (exists(p[0])) try Dir.cwd().rename(p[0], Dir.cwd(), p[1], io);
        self.spike_off = exists(p[1]);
        if (self.spike_off) self.note("setup: {s} is off for the run", .{p[1]});
    }

    fn spikeOn(self: *Live) void {
        if (!self.spike_off) return;
        const p = self.spikePaths() catch return;
        if (exists(p[1]) and !exists(p[0])) {
            Dir.cwd().rename(p[1], Dir.cwd(), p[0], io) catch |err| return self.note("teardown: can't restore {s}: {t}", .{ p[0], err });
            self.note("teardown: restored {s}", .{p[0]});
        }
    }

    fn agyRun(self: *Live, args: []const []const u8, ms: u32) !run.Result {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.append(self.mem(), self.agy);
        try argv.appendSlice(self.mem(), args);
        return self.runner.runner().run(self.mem(), argv.items, null, ms);
    }

    /// Whether agy lists a plugin named exactly pleroma; error.AgyListFailed when the listing
    /// itself fails, so the install path never reads a failure as "not installed".
    fn agyListed(self: *Live) !bool {
        const r = self.agyRun(&.{ "plugin", "list", "--json" }, 60_000) catch return error.AgyListFailed;
        if (r.code != 0) return error.AgyListFailed;
        var tmp = std.heap.ArenaAllocator.init(page);
        defer tmp.deinit();
        return trust.pluginListed(tmp.allocator(), r.stdout, "pleroma");
    }

    /// Call 14: the run's agy plugin.
    fn agyPlugin(self: *Live) !AgyMode {
        const w = try self.runner.runner().run(self.mem(), &.{ self.exe, "agy-plugin", "--out", self.plugin_dir }, null, 30_000);
        if (w.code != 0) {
            std.debug.print("pleroma-p4 agy-plugin failed: {s}{s}\n", .{ w.stdout, w.stderr });
            return error.AgyPluginWriteFailed;
        }
        const install = std.mem.eql(u8, rt.env().get("PLEROMA_LIVE_AGY_INSTALL") orelse "", "1");
        const listed = self.agyListed() catch |err| {
            std.debug.print("agy plugin list failed, so this run can't tell whether a pleroma plugin is installed: {t}\n", .{err});
            return err;
        };
        if (install) {
            if (listed) {
                std.debug.print("A pleroma agy plugin is already listed, so this run won't replace it. Remove it with:\n  agy plugin uninstall pleroma\n", .{});
                return error.AgyPluginAlreadyListed;
            }
            std.debug.print("Installing the run's agy plugin. If this run is interrupted, remove it with:\n  agy plugin uninstall pleroma\n", .{});
            self.note("agy: if this run is interrupted, remove its plugin with: agy plugin uninstall pleroma", .{});
            const r = try self.agyRun(&.{ "plugin", "install", self.plugin_dir }, 120_000);
            if (r.code != 0 or !(self.agyListed() catch false)) {
                std.debug.print("agy plugin install failed (exit {d}): {s}{s}\n", .{ r.code, r.stdout, r.stderr });
                if (r.code == 0) _ = self.agyRun(&.{ "plugin", "uninstall", "pleroma" }, 120_000) catch {};
                return error.AgyPluginInstallFailed;
            }
            self.note("agy: installed the run's plugin from {s}", .{self.plugin_dir});
            return .installed;
        }
        if (listed) {
            self.note("agy: a pleroma plugin is already installed; its hooks run the user's installed pleroma.exe, not {s}", .{self.exe});
            return .preinstalled;
        }
        self.note("agy: no pleroma plugin is listed, so the agy steps are skipped. Install one with \"{s}\" plugin install \"{s}\", or rerun with PLEROMA_LIVE_AGY_INSTALL=1", .{ self.agy, self.plugin_dir });
        return .off;
    }

    fn uninstall(self: *Live) void {
        const r = self.agyRun(&.{ "plugin", "uninstall", "pleroma" }, 120_000) catch |err| return self.note("teardown: agy plugin uninstall failed: {t}", .{err});
        const still = if (self.agyListed()) |l| (if (l) "yes" else "no") else |_| "unknown (the listing failed)";
        self.note("teardown: agy plugin uninstall exited {d}; still listed: {s}", .{ r.code, still });
    }

    fn startServe(self: *Live) !void {
        var env = try rt.env().clone(page);
        defer env.deinit();
        for ([_][]const u8{ "PLEROMA_AGENT", "PLEROMA_TOKEN", "PLEROMA_ROLE", "PLEROMA_NO_REX", "PLEROMA_NO_AGENTS", "PLEROMA_REX", "PLEROMA_ARCHON_ARGV" }) |k| _ = env.swapRemove(k);
        try env.put("PLEROMA_DATA", self.data);
        try env.put("PLEROMA_EXE", self.exe);
        try env.put("PLEROMA_REX_LABEL_PREFIX", "pleroma-test-");
        // The live run never spends the user's ANU quota or sees their key.
        _ = env.swapRemove("PLEROMA_ANU_QRNG_KEY");
        try env.put("PLEROMA_NO_QRNG", "1");
        if (!self.real_archon) try env.put("PLEROMA_ARCHON_ARGV", "[\"cmd\",\"/k\"]");
        const err_file = try Dir.cwd().createFile(io, try self.path(&.{"p4-serve.err"}), .{});
        defer err_file.close(io);
        self.serve = try std.process.spawn(io, .{
            .argv = &.{ self.exe, "serve" },
            .environ_map = &env,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .{ .file = err_file },
        });
        const start = nowMs();
        while (nowMs() - start < 15_000) : (sleepMs(100)) {
            const info = store.readServerInfo(self.mem(), io, self.data) catch continue;
            self.port = info.port;
            self.admin = info.admin_token;
            break;
        } else return error.NoServerJson;
        sleepMs(1000);
        var tmp = std.heap.ArenaAllocator.init(page);
        defer tmp.deinit();
        const log_text = self.logText(tmp.allocator());
        self.note("serve: port {d}; agents on: {}", .{ self.port, has(log_text, "agents: on") });
    }

    fn stopServe(self: *Live) void {
        if (self.serve) |*c| if (!self.serve_reaped) {
            c.kill(io);
            self.serve_reaped = true;
        };
    }

    // ---- the run -------------------------------------------------------------

    fn summon(self: *Live) !void {
        var tmp = std.heap.ArenaAllocator.init(page);
        defer tmp.deinit();
        const r = try self.command(tmp.allocator(), .{ .summon = .{ .name = archon_name, .goal = "P4 live smoke", .cwd = self.live } });
        if (r.status != 200) {
            std.debug.print("summon refused: HTTP {d} {s}\n", .{ r.status, r.body });
            return error.SummonRefused;
        }
        const b = self.waitBound(archon_id, null, 60_000) orelse {
            std.debug.print("the Archon never got a tab. Log:\n{s}\n", .{tail(self.logText(tmp.allocator()), 3000)});
            return error.ArchonNotBound;
        };
        self.session = b.session;
        self.block = b.block;
        self.note("Archon bound: session {s}, window {s}, block {s}", .{ b.session, b.window, b.block });
        const si = try self.rex().sessionInfo(tmp.allocator(), b.session);
        self.check("Archon session label has the prefix (call 10)", std.mem.eql(u8, si.label, archon_label), "{s}", .{si.label});
        sleepMs(2500);
        // The free gate: the fake Archon's CLI finds this serve (the data folder came through exec --env).
        const who = try self.archon("whoami", "whoami", .{});
        const ok = who.ok and has(lower(tmp.allocator(), who.out), archon_id);
        self.check("gate: the fake Archon's CLI reaches the scratch serve (whoami)", ok, "{s}", .{trim(who.out)});
        if (!ok) return error.ArchonCliFailed;
    }

    fn writeBrief(self: *Live, slug: []const u8, text: []const u8) ![]const u8 {
        const p = try std.fmt.allocPrint(self.mem(), "{s}\\briefs\\{s}.md", .{ self.live, slug });
        try Dir.cwd().writeFile(io, .{ .sub_path = p, .data = text });
        return std.fmt.allocPrint(self.mem(), "briefs\\{s}.md", .{slug});
    }

    fn spawn(self: *Live, slug: []const u8, kind: model.AgentKind, brief_rel: []const u8) !bool {
        const t = switch (kind) {
            .claude => try self.archon("spawn", "spawn {s} --agent claude --brief {s}", .{ slug, brief_rel }),
            .agy => try self.archon("spawn", "spawn {s} --agent agy --cwd \"{s}\" --brief {s}", .{ slug, self.ws, brief_rel }),
        };
        return t.ok;
    }

    /// Hook lines per event for id, from the debug lines "hook <id> <kind> <event>".
    fn hookCounts(self: *Live, a: Allocator, id: []const u8, kind: model.AgentKind) []const u8 {
        var counts: std.StringArrayHashMapUnmanaged(usize) = .empty;
        const prefix = std.fmt.allocPrint(a, "hook {s} {t} ", .{ id, kind }) catch return "";
        for (self.logLines(a)) |l| {
            if (!std.mem.startsWith(u8, l.msg, prefix)) continue;
            const ev = l.msg[prefix.len..];
            if (std.mem.findScalar(u8, ev, ':') != null) continue;
            const gop = counts.getOrPut(a, ev) catch continue;
            if (!gop.found_existing) gop.value_ptr.* = 0;
            gop.value_ptr.* += 1;
        }
        var out: std.Io.Writer.Allocating = .init(a);
        var it = counts.iterator();
        while (it.next()) |e| out.writer.print("{s}={d} ", .{ e.key_ptr.*, e.value_ptr.* }) catch {};
        return self.mem().dupe(u8, trim(out.written())) catch "";
    }

    fn countLines(self: *Live, a: Allocator, msg: []const u8) usize {
        var n: usize = 0;
        for (self.logLines(a)) |l| {
            if (std.mem.eql(u8, l.msg, msg)) n += 1;
        }
        return n;
    }

    fn smoke(self: *Live, kind: model.AgentKind) !void {
        const a = self.mem();
        const slug = switch (kind) {
            .claude => "smoke-claude",
            .agy => "smoke-agy",
        };
        const id = try std.fmt.allocPrint(a, archon_id ++ "/{s}", .{slug});
        const cwd = if (kind == .claude) self.live else self.ws;
        const tag = try std.fmt.allocPrint(a, "{s}:", .{slug});
        const brief = try std.fmt.allocPrint(a, "Write the file hello-{t}.txt in your folder with the line hi. Then send your Archon the message \"wrote it\", call pleroma_state with waiting, and end your turn. Your Archon will send you a code word. When it arrives, call pleroma_done with the summary \"done <code word>\".\n", .{kind});
        const brief_rel = try self.writeBrief(slug, brief);
        const t_spawn = nowMs();
        if (!try self.spawn(slug, kind, brief_rel)) return self.check(tag, false, "the spawn was refused", .{});
        _ = try self.archon("apple", "send {s} \"Also add a second line, apple, to the file.\"", .{slug});

        const wrote = self.waitMail(id, "wrote it", 300_000);
        self.note("{s} \"wrote it\": {}{s} after {d} s", .{ slug, wrote.ok, wrote.why, @divTrunc(nowMs() - t_spawn, 1000) });
        const b = self.boundIn(a, id) orelse Bound{ .session = "", .window = "", .block = "" };
        var done_ok = false;
        var t_done: i64 = 0;
        var pane: []const u8 = "";
        if (wrote.ok) {
            const idle = self.waitIdle(id, b, 120_000);
            self.note("{s} pane idle before the code word: {}", .{ slug, idle });
            _ = try self.archon("banana", "send {s} \"The code word is banana.\"", .{slug});
            const st = self.waitState(id, &.{ "done", "failed", "lost", "blocked", "paused" }, 300_000) orelse "timeout";
            t_done = nowMs();
            done_ok = std.mem.eql(u8, st, "done");
            self.note("{s} finished: {s}, {d} s after the spawn", .{ slug, st, @divTrunc(t_done - t_spawn, 1000) });
            self.readInbox();
            pane = self.rexRaw(a, &.{ "capture", "-s", b.session, "-b", b.block, "--trim", "--unwrap" }) catch "";
        }
        const closed_ms: ?i64 = if (done_ok and b.window.len > 0) self.waitWindowGone(b.session, b.window, 60_000) else null;
        if (!done_ok) self.settle(id);

        var tmp = std.heap.ArenaAllocator.init(page);
        defer tmp.deinit();
        const ta = tmp.allocator();
        const evs = try self.events(ta);
        const file_text = readSmall(ta, try std.fmt.allocPrint(ta, "{s}\\hello-{t}.txt", .{ cwd, kind })) orelse "";
        self.check(try std.fmt.allocPrint(a, "{s} 1. its file has hi and apple", .{slug}), hasI(file_text, "hi") and hasI(file_text, "apple"), "{s}", .{trim(file_text)});
        const done_mail = mailFrom(evs, id, "banana");
        const done_text = if (done_mail) |m| str(payload(m, "mail_sent").?, "text") else "";
        self.check(try std.fmt.allocPrint(a, "{s} 2. its done summary has banana", .{slug}), done_ok and done_mail != null, "state done: {}; mail: {s}", .{ done_ok, done_text });
        const want_label = try model.title(ta, .familiar, slug, kind, .working);
        self.check(try std.fmt.allocPrint(a, "{s} 3. its tab was labelled {s}", .{ slug, want_label }), self.labels.contains(want_label), "labels seen: {d}", .{self.labels.count()});
        self.check(try std.fmt.allocPrint(a, "{s} 4. its tab closed within 40 s of done", .{slug}), if (closed_ms) |ms| ms <= 40_000 else false, "{?d} ms", .{closed_ms});
        const codex_text = readSmall(ta, try std.fmt.allocPrint(ta, "{s}\\shared\\codex\\{s}\\{s}.md", .{ self.data, archon_id, slug })) orelse "";
        self.check(try std.fmt.allocPrint(a, "{s} 5. the Codex has its result, the Archon its mail", .{slug}), hasI(codex_text, "banana") and hasI(self.inbox.items, "wrote it") and hasI(self.inbox.items, "banana"), "Codex: {s} | inbox has wrote it: {}, banana: {}", .{ tail(trim(codex_text), 300), hasI(self.inbox.items, "wrote it"), hasI(self.inbox.items, "banana") });
        var prompts: usize = 0;
        for (evs) |e| if (payload(e, "ask_opened")) |o| {
            if (std.mem.eql(u8, str(o, "agent"), id) and std.mem.eql(u8, str(o, "kind"), "prompt")) prompts += 1;
        };
        const blocked = seqOf(evs, id, "blocked", 0) != null;
        self.check(try std.fmt.allocPrint(a, "{s} 6. no prompt ask, never blocked", .{slug}), prompts == 0 and !blocked, "prompt asks: {d}, blocked: {}", .{ prompts, blocked });
        const announced = switch (kind) {
            .claude => try std.fmt.allocPrint(ta, "hook {s} claude post-tool: announced mail through", .{id}),
            .agy => try std.fmt.allocPrint(ta, "hook {s} agy pre-invocation: announced mail through", .{id}),
        };
        self.check(try std.fmt.allocPrint(a, "{s} 7. the log has the hook's announced line", .{slug}), has(self.logText(ta), announced), "{s}", .{announced});
        self.note("{s} hook counts: {s}", .{ slug, self.hookCounts(ta, id, kind) });
        if (kind == .agy) {
            const starts = self.countLines(ta, try std.fmt.allocPrint(ta, "hook {s} agy session-start", .{id}));
            self.check(try std.fmt.allocPrint(a, "{s} 8. one agy session-start with both plugin copies", .{slug}), starts == 1, "session-start lines: {d}", .{starts});
            // Table: the first turn had its Pleroma tools when "wrote it" came before the first Stop.
            const stop_msg = try std.fmt.allocPrint(ta, "hook {s} agy stop", .{id});
            var first_stop: ?i64 = null;
            for (self.logLines(ta)) |l| if (first_stop == null and std.mem.eql(u8, l.msg, stop_msg)) {
                first_stop = l.ms;
            };
            const wrote_ts: ?i64 = if (mailFrom(evs, id, "wrote it")) |m| m.ts else null;
            const first_turn = wrote_ts != null and (first_stop == null or wrote_ts.? <= first_stop.?);
            self.check("table: agy's first turn has its Pleroma tools (-i kept)", first_turn, "wrote it at {?d}, first stop at {?d}", .{ wrote_ts, first_stop });
        }
        self.note("{s} pane at done has the mail glyph: {}", .{ slug, has(pane, "\u{1F4EC}") });
    }

    fn pauseResume(self: *Live, kind: model.AgentKind) !void {
        const a = self.mem();
        const slug = switch (kind) {
            .claude => "smoke-pause-claude",
            .agy => "smoke-pause-agy",
        };
        const id = try std.fmt.allocPrint(a, archon_id ++ "/{s}", .{slug});
        const cwd = if (kind == .claude) self.live else self.ws;
        const brief = "Write the numbers 1 to 6 to the file count.txt in your folder, one number per line, with one tool call per number. After each number, add a Codex note with pleroma_codex_add that says which number you wrote. When all six are there, call pleroma_done with the summary \"counted\".\n";
        const brief_rel = try self.writeBrief(slug, brief);
        if (!try self.spawn(slug, kind, brief_rel)) return self.check(slug, false, "the spawn was refused", .{});

        const w = self.waitState(id, &.{ "working", "done", "failed", "lost", "blocked" }, 180_000) orelse "timeout";
        if (!std.mem.eql(u8, w, "working")) {
            self.check(try std.fmt.allocPrint(a, "{s}: reached working", .{slug}), false, "{s}", .{w});
            return self.settle(id);
        }
        const b = self.boundIn(a, id) orelse Bound{ .session = "", .window = "", .block = "" };
        var tmp = std.heap.ArenaAllocator.init(page);
        defer tmp.deinit();
        const before = lastSeq(try self.events(tmp.allocator()));
        const pr = try self.command(tmp.allocator(), .{ .pause = .{ .familiar = id } });
        self.note("{s}: the user pauses it: HTTP {d}", .{ slug, pr.status });
        const p = self.waitState(id, &.{ "paused", "done", "failed", "lost" }, 180_000) orelse "timeout";
        const cause = causeOf(try self.events(tmp.allocator()), id, "paused", before) orelse "none";
        self.check(try std.fmt.allocPrint(a, "{s}: paused through a checkpoint", .{slug}), std.mem.eql(u8, p, "paused") and std.mem.eql(u8, cause, "checkpoint"), "state {s}, cause {s}", .{ p, cause });
        const gone = if (b.window.len > 0) self.waitWindowGone(b.session, b.window, 60_000) else null;
        self.check(try std.fmt.allocPrint(a, "{s}: its tab closed after the pause", .{slug}), gone != null, "{?d} ms", .{gone});
        if (!std.mem.eql(u8, p, "paused")) return self.settle(id);

        const mark = lastSeq(try self.events(tmp.allocator()));
        _ = try self.archon("resume", "resume {s}", .{slug});
        const d = self.waitState(id, &.{ "done", "failed", "lost", "blocked", "paused" }, 300_000) orelse "timeout";
        const evs = try self.events(tmp.allocator());
        const s_start = seqOf(evs, id, "starting", mark);
        const s_work = if (s_start) |s| seqOf(evs, id, "working", s) else null;
        self.check(try std.fmt.allocPrint(a, "{s}: resumed to starting, then working", .{slug}), s_start != null and s_work != null, "starting at seq {?d} (cause {s}), working at seq {?d}", .{ s_start, causeOf(evs, id, "starting", mark) orelse "none", s_work });
        var resume_launch = false;
        for (evs) |e| if (e.seq > mark) if (payload(e, "launched")) |l| {
            if (std.mem.eql(u8, str(l, "agent"), id) and std.mem.eql(u8, str(l, "mode"), "resume")) resume_launch = true;
        };
        const open_line = try std.fmt.allocPrint(tmp.allocator(), "launch: {s} opened in ", .{id});
        var resume_line = false;
        for (self.logLines(tmp.allocator())) |l| {
            if (std.mem.startsWith(u8, l.msg, open_line) and std.mem.endsWith(u8, l.msg, "(resume)")) resume_line = true;
        }
        self.check(try std.fmt.allocPrint(a, "{s}: launched in mode resume (event and log line)", .{slug}), resume_launch and resume_line, "event: {}, log line: {}", .{ resume_launch, resume_line });
        self.check(try std.fmt.allocPrint(a, "{s}: finished with done", .{slug}), std.mem.eql(u8, d, "done"), "{s}", .{d});
        self.check(try std.fmt.allocPrint(a, "{s}: never lost", .{slug}), seqOf(evs, id, "lost", 0) == null, "", .{});
        const count = readSmall(tmp.allocator(), try std.fmt.allocPrint(tmp.allocator(), "{s}\\count.txt", .{cwd})) orelse "";
        self.note("{s}: count.txt: {s}; hook counts: {s}", .{ slug, trim(count), self.hookCounts(tmp.allocator(), id, kind) });
        if (!std.mem.eql(u8, d, "done")) self.settle(id);
        if (b.window.len > 0) self.readInbox();
    }

    fn sleepWakeRetire(self: *Live) !void {
        var tmp = std.heap.ArenaAllocator.init(page);
        defer tmp.deinit();
        const ta = tmp.allocator();
        const old = self.session;
        const before = lastSeq(try self.events(ta));
        const sr = try self.command(ta, .{ .sleep = .{ .archon = archon_id } });
        self.note("sleep: the user sleeps {s}: HTTP {d} {s}", .{ archon_name, sr.status, tail(sr.body, 300) });
        _ = self.waitState(archon_id, &.{ "sleeping_requested", "sleeping" }, 15_000);
        _ = self.archonWait("checkpoint", "codex add \"live checkpoint\" --kind checkpoint", 20_000) catch {};
        const st = self.waitState(archon_id, &.{"sleeping"}, 90_000) orelse "timeout";
        const cause = causeOf(try self.events(ta), archon_id, "sleeping", before) orelse "none";
        self.check("sleep: the Archon reached sleeping through its checkpoint", std.mem.eql(u8, st, "sleeping") and std.mem.eql(u8, cause, "checkpoint"), "state {s}, cause {s}", .{ st, cause });
        const killed = self.waitSessionGone(old, 90_000);
        self.check("sleep: its session was killed", killed != null, "{?d} ms", .{killed});
        self.session = "";
        self.block = "";
        var live_fams: usize = 0;
        if (self.view(ta)) |v| {
            for (v.archons) |ar| for (ar.familiars) |f| {
                if (!oneOf(f.state, &.{ "done", "failed", "lost", "paused", "retired" })) live_fams += 1;
            };
        } else |_| {}
        self.check("sleep: no live Familiars are left", live_fams == 0, "{d} live", .{live_fams});
        const persisted = readSmall(ta, try std.fs.path.join(ta, &.{ self.data, "rex-sessions.json" })) orelse "";
        self.check("sleep: rex-sessions.json dropped the Archon", !has(persisted, "\"" ++ archon_id ++ "\""), "{s}", .{trim(persisted)});

        const wr = try self.command(ta, .{ .wake = .{ .archon = archon_id } });
        self.note("wake: the user wakes {s}: HTTP {d} {s}", .{ archon_name, wr.status, tail(wr.body, 300) });
        const nb = self.waitBound(archon_id, old, 60_000) orelse {
            self.check("wake: a new session opens with a cmd tab under exec", false, "no new rex_bound", .{});
            return;
        };
        self.session = nb.session;
        self.block = nb.block;
        sleepMs(2500);
        // The tab's cmd answers typed CLI lines (whoami), and the tab's own process is exec.
        const who = self.archon("whoami", "whoami", .{}) catch Typed{ .ok = false, .out = "" };
        const si = self.rex().sessionInfo(ta, nb.session) catch rx.SessionInfo{ .label = "", .active_window = null };
        const Proc = struct { child: ?struct { name: []const u8 = "" } = null, foreground: ?struct { name: []const u8 = "" } = null };
        const proc_text = self.rexRaw(ta, &.{ "block", "call", "-s", nb.session, "-b", nb.block, "process" }) catch "{}";
        const proc = std.json.parseFromSliceLeaky(Proc, ta, proc_text, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch Proc{};
        const child = if (proc.child) |c| c.name else "";
        const fg = if (proc.foreground) |f| f.name else "";
        const cmd_ok = who.ok and has(lower(ta, who.out), archon_id);
        self.check("wake: a new pleroma-test-Archon session opens with a cmd tab under exec", std.mem.eql(u8, si.label, archon_label) and std.ascii.eqlIgnoreCase(child, "pleroma-p4.exe") and cmd_ok, "label {s}; tab process {s}, foreground {s}; whoami: {s}", .{ si.label, child, fg, trim(who.out) });

        // A retired Archon leaves /v1/state, so the event log says when it retired.
        const mark = lastSeq(try self.events(ta));
        const t_retire = nowMs();
        _ = try self.command(ta, .{ .retire = .{ .archon = archon_id, .summary = "live done" } });
        var retired = false;
        while (!retired and nowMs() - t_retire < 90_000) : (sleepMs(500)) {
            var step = std.heap.ArenaAllocator.init(page);
            defer step.deinit();
            retired = seqOf(self.events(step.allocator()) catch &.{}, archon_id, "retired", mark) != null;
        }
        self.check("retire: the user retired the Archon", retired, "{d} ms after the command", .{nowMs() - t_retire});
        const gone = self.waitSessionGone(nb.session, 90_000);
        self.check("retire: its session was killed", gone != null, "{d} ms after the command", .{nowMs() - t_retire});
        self.session = "";
        self.block = "";
    }

    fn sweepCheck(self: *Live) void {
        const p = std.fs.path.join(self.mem(), &.{ self.ws, ".agents", "plugins", "pleroma" }) catch return;
        const start = nowMs();
        // The keep is 60 s after the last agy Familiar's state change and the sweep ticks every
        // 30 s, so the worst case is about 90 s (P6: run 5 waited 75 s and missed the tick).
        while (nowMs() - start < 100_000 and exists(p)) sleepMs(1000);
        const spike = self.spikePaths() catch return;
        self.check("sweep: the agy workspace copy went", !exists(p), "{d} s of waiting; the user's own files kept: {}", .{ @divTrunc(nowMs() - start, 1000), !self.spike_off or exists(spike[1]) });
    }

    /// Table: does agy ask to trust a new subfolder of a trusted folder? Only with
    /// PLEROMA_LIVE_TRUST_PROBE=1. agy opens with no prompt (no model turn) in a folder new to
    /// this run, and is closed unanswered. Nobody may answer its dialog: an answer adds the
    /// folder to the user's trustedWorkspaces.
    fn trustProbe(self: *Live) void {
        if (!std.mem.eql(u8, rt.env().get("PLEROMA_LIVE_TRUST_PROBE") orelse "", "1")) {
            return self.note("trust probe: skipped. Rerun with PLEROMA_LIVE_TRUST_PROBE=1 to check whether agy asks to trust a new subfolder; its dialog stays open 15 s, and nobody may answer it", .{});
        }
        var tmp = std.heap.ArenaAllocator.init(page);
        defer tmp.deinit();
        const ta = tmp.allocator();
        // New each run (a trusted leftover would hide the dialog), and without the word the
        // screen is searched for.
        const name = std.fmt.allocPrint(ta, "sub-probe-{d}", .{@divTrunc(nowMs(), 1000)}) catch return;
        const sub = std.fs.path.join(ta, &.{ self.ws, name }) catch return;
        Dir.cwd().createDirPath(io, sub) catch {};
        defer Dir.cwd().deleteDir(io, sub) catch {};
        const label = std.fmt.allocPrint(ta, "pleroma-test-trust-{d}", .{@divTrunc(nowMs(), 1000)}) catch return;
        const made = self.rex().newSession(ta, label) catch |err| return self.note("trust probe: no session: {t}", .{err});
        defer self.rex().killSession(ta, made.session) catch {};
        std.debug.print("trust probe: agy's trust dialog is open in session {s} for 15 s. Don't answer it.\n", .{label});
        const tab = self.rex().openTab(ta, made.session, "sub-probe", sub, &.{self.agy}) catch |err| return self.note("trust probe: no tab: {t}", .{err});
        sleepMs(15_000);
        const screen = self.rexRaw(ta, &.{ "capture", "-s", made.session, "-b", tab.block, "--trim", "--unwrap" }) catch "";
        const asked = hasI(screen, "trust");
        // The screen carries the user's account line; only its last lines go in the report.
        self.check("table: agy asks to trust a new subfolder of a trusted folder (the exact rule stays)", asked, "folder {s}; screen ends: {s}", .{ name, tail(trim(screen), 200) });
    }

    // ---- the nudge loop (PLEROMA_LIVE_NUDGE_LOOP) ----------------------------------

    /// The prompts Claude Code took for agent's newest session at or after since_ms, from
    /// %USERPROFILE%\.claude\history.jsonl (read only), joined with " | ".
    fn submittedSince(self: *Live, a: Allocator, agent: []const u8, since_ms: i64) []const u8 {
        const evs = self.events(a) catch return "(no events)";
        var sid: []const u8 = "";
        for (evs) |e| if (payload(e, "launched")) |o| {
            if (std.mem.eql(u8, str(o, "agent"), agent)) sid = str(o, "session_id");
        };
        if (sid.len == 0) return "(no launch)";
        const home = rt.env().get("USERPROFILE") orelse return "(no USERPROFILE)";
        const p = std.fs.path.join(a, &.{ home, ".claude", "history.jsonl" }) catch return "";
        const text = readSmall(a, p) orelse return "(no history.jsonl)";
        const H = struct { display: []const u8 = "", timestamp: i64 = 0, sessionId: []const u8 = "" };
        var out: std.Io.Writer.Allocating = .init(a);
        var n: usize = 0;
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |line| {
            const l = trim(line);
            if (l.len == 0) continue;
            const h = std.json.parseFromSliceLeaky(H, a, l, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch continue;
            if (!std.mem.eql(u8, h.sessionId, sid) or h.timestamp < since_ms) continue;
            if (n > 0) out.writer.writeAll(" | ") catch {};
            out.writer.writeAll(h.display) catch {};
            n += 1;
        }
        if (n == 0) return "(none)";
        return self.mem().dupe(u8, out.written()) catch "";
    }

    /// The sink's debug lines for agent's nudges, with the time from the agent's last Stop hook
    /// before the typed nudge to the typed nudge.
    fn nudgeLines(self: *Live, a: Allocator, agent: []const u8) []const u8 {
        const typed = std.fmt.allocPrint(a, "rex: typed a nudge for {s} ", .{agent}) catch return "";
        const held = std.fmt.allocPrint(a, "rex: held a nudge for {s}: ", .{agent}) catch return "";
        const dropped = std.fmt.allocPrint(a, "rex: dropped the nudge for {s}: ", .{agent}) catch return "";
        const stop = std.fmt.allocPrint(a, "hook {s} claude stop", .{agent}) catch return "";
        var out: std.Io.Writer.Allocating = .init(a);
        var last_stop: ?i64 = null;
        for (self.logLines(a)) |l| {
            if (std.mem.eql(u8, l.msg, stop)) last_stop = l.ms;
            if (std.mem.startsWith(u8, l.msg, typed)) {
                if (last_stop) |s| out.writer.print("[{d} ms after Stop] ", .{l.ms - s}) catch {} else out.writer.writeAll("[no Stop before it] ") catch {};
            }
            if (std.mem.startsWith(u8, l.msg, typed) or std.mem.startsWith(u8, l.msg, held) or std.mem.startsWith(u8, l.msg, dropped)) {
                out.writer.print("{s}; ", .{l.msg}) catch {};
            }
        }
        return self.mem().dupe(u8, trim(out.written())) catch "";
    }

    /// The last n non-empty lines of text.
    fn lastLines(text: []const u8, n: usize) []const u8 {
        const t = std.mem.trimEnd(u8, text, " \r\n");
        var seen: usize = 0;
        var i = t.len;
        while (i > 0) : (i -= 1) {
            if (t[i - 1] == '\n') {
                seen += 1;
                if (seen == n) return t[i..];
            }
        }
        return t;
    }

    /// Closes a stuck round's tab without typing into it: a typed line could answer whatever
    /// dialog is open. Then waits for the agent to leave its live states.
    fn closeStuck(self: *Live, id: []const u8, b: Bound) void {
        if (b.window.len == 0) return self.settle(id);
        var tmp = std.heap.ArenaAllocator.init(page);
        defer tmp.deinit();
        self.rex().closeWindow(tmp.allocator(), b.session, b.window) catch |err| return self.note("{s}: window close failed: {t}", .{ id, err });
        const after = self.waitState(id, &.{ "done", "failed", "lost", "paused" }, 60_000) orelse "still live";
        self.note("{s}: closed its tab; now {s}", .{ id, after });
    }

    /// One round of the P4 smoke-claude check, recording what the idle nudge met.
    fn nudgeRound(self: *Live, i: usize) !void {
        const a = self.mem();
        const slug = try std.fmt.allocPrint(a, "nudge-{d}", .{i});
        const id = try std.fmt.allocPrint(a, archon_id ++ "/{s}", .{slug});
        const tag = try std.fmt.allocPrint(a, "{s}: done with the code word", .{slug});
        const brief = try std.fmt.allocPrint(a, "Write the file hello-{d}.txt in your folder with the line hi. Then send your Archon the message \"wrote it\", call pleroma_state with waiting, and end your turn. Your Archon will send you a code word. When it arrives, call pleroma_done with the summary \"done <code word>\".\n", .{i});
        const brief_rel = try self.writeBrief(slug, brief);
        if (!try self.spawn(slug, .claude, brief_rel)) return self.check(tag, false, "the spawn was refused", .{});
        _ = try self.archon("apple", "send {s} \"Also add a second line, apple, to the file.\"", .{slug});
        const wrote = self.waitMail(id, "wrote it", 300_000);
        const b = self.keep(self.boundIn(a, id) orelse Bound{ .session = "", .window = "", .block = "" });
        if (!wrote.ok) {
            self.check(tag, false, "no \"wrote it\": {s}", .{wrote.why});
            return self.closeStuck(id, b);
        }
        const idle = self.waitIdle(id, b, 120_000);
        const pane_before = self.rexRaw(a, &.{ "capture", "-s", b.session, "-b", b.block, "--trim", "--unwrap" }) catch "";
        const status_before = self.rexRaw(a, &.{ "block", "call", "-s", b.session, "-b", b.block, "program_status" }) catch "";
        self.note("{s}: idle before the code word: {}; program_status {s}; the pane's last lines:\n{s}", .{ slug, idle, trim(status_before), lastLines(pane_before, 8) });
        const t_word = nowMs();
        _ = try self.archon("banana", "send {s} \"The code word is banana.\"", .{slug});
        const st = self.waitState(id, &.{ "done", "failed", "lost", "blocked", "paused" }, 120_000) orelse "timeout";
        const done = std.mem.eql(u8, st, "done");
        self.readInbox();
        var tmp = std.heap.ArenaAllocator.init(page);
        defer tmp.deinit();
        const ta = tmp.allocator();
        const got_word = mailFrom(self.events(ta) catch &.{}, id, "banana") != null;
        self.check(tag, done and got_word, "state {s}, {d} s after the code word; done mail has banana: {}; prompts Claude took since the code word: {s}; sink: {s}", .{ st, @divTrunc(nowMs() - t_word, 1000), got_word, self.submittedSince(ta, id, t_word - 2_000), self.nudgeLines(ta, id) });
        if (done) {
            _ = self.waitWindowGone(b.session, b.window, 60_000);
            return;
        }
        const pane = self.rexRaw(ta, &.{ "capture", "-s", b.session, "-b", b.block, "--trim", "--unwrap" }) catch "(capture failed)";
        const status = self.rexRaw(ta, &.{ "block", "call", "-s", b.session, "-b", b.block, "program_status" }) catch "(failed)";
        const proc = self.rexRaw(ta, &.{ "block", "call", "-s", b.session, "-b", b.block, "process" }) catch "(failed)";
        self.note("{s} is stuck. program_status {s}\nprocess {s}\nthe pane:\n{s}", .{ slug, trim(status), trim(proc), pane });
        self.closeStuck(id, b);
    }

    // ---- the rehearsal (PLEROMA_LIVE_REAL_ARCHON) ------------------------------------

    const rehearsal_goal = "This is a rehearsal. Write a brief file in your folder for one Claude Familiar named greet: write greet.txt with the line hi, then call pleroma_done with the summary wrote it. Spawn greet with it and end your turn. When greet is done, ask the user with pleroma_ask: Rehearsal: ready to retire? Then end your turn. When the user answers, record a result in the Codex with rehearsal done and end your turn.";

    /// The first prompt Claude Code took for agent's newest session, from history.jsonl.
    fn firstPrompt(self: *Live, a: Allocator, agent: []const u8) []const u8 {
        const all = self.submittedSince(a, agent, 0);
        const cut = std.mem.find(u8, all, " | ") orelse all.len;
        return all[0..cut];
    }

    /// The newest mail_read through for agent.
    fn readThrough(evs: []const Ev, agent: []const u8) u64 {
        var through: u64 = 0;
        for (evs) |e| if (payload(e, "mail_read")) |m| {
            if (std.mem.eql(u8, str(m, "agent"), agent)) {
                if (m.get("through")) |t| if (t == .integer) {
                    through = @max(through, @as(u64, @intCast(t.integer)));
                };
            }
        };
        return through;
    }

    fn firstAskOf(evs: []const Ev, agent: []const u8, kind: []const u8) ?Ev {
        for (evs) |e| if (payload(e, "ask_opened")) |o| {
            if (std.mem.eql(u8, str(o, "agent"), agent) and std.mem.eql(u8, str(o, "kind"), kind)) return e;
        };
        return null;
    }

    fn askClosed(evs: []const Ev, ask: u64) bool {
        for (evs) |e| if (payload(e, "ask_closed")) |c| {
            if (c.get("ask")) |v| if (v == .integer and v.integer == @as(i64, @intCast(ask))) return true;
        };
        return false;
    }

    /// Writes a capture of every block in session into the report. Never types into one.
    fn captureAll(self: *Live, session: []const u8) void {
        var tmp = std.heap.ArenaAllocator.init(page);
        defer tmp.deinit();
        const ta = tmp.allocator();
        const Ls = struct { blocks: []const struct { block_id: []const u8, window_id: []const u8 = "" } = &.{} };
        const raw = self.rexRaw(ta, &.{ "block", "ls", "-s", session, "--json" }) catch return self.note("capture: block ls failed", .{});
        const ls = std.json.parseFromSliceLeaky(Ls, ta, raw, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return;
        for (ls.blocks) |bl| {
            const cap = self.rexRaw(ta, &.{ "capture", "-s", session, "-b", bl.block_id, "--trim", "--unwrap" }) catch "(capture failed)";
            const st = self.rexRaw(ta, &.{ "block", "call", "-s", session, "-b", bl.block_id, "program_status" }) catch "(failed)";
            self.note("block {s} (window {s}), program_status {s}:\n{s}", .{ bl.block_id, bl.window_id, trim(st), lastLines(cap, 40) });
        }
    }

    /// Polls the events for up to ms until done(evs) returns non-null.
    fn waitEvents(self: *Live, ms: u32, ctx: anytype, comptime done: fn (@TypeOf(ctx), []const Ev) ?u64) ?u64 {
        const start = nowMs();
        while (nowMs() - start < ms) {
            {
                var tmp = std.heap.ArenaAllocator.init(page);
                defer tmp.deinit();
                if (done(ctx, self.events(tmp.allocator()) catch &.{})) |v| return v;
            }
            self.pump();
            sleepMs(1000);
        }
        return null;
    }

    /// Task 2 of the P6 plan: a real Claude Archon, a Familiar, an ask, an answer and a retire.
    fn rehearse(self: *Live) !void {
        const a = self.mem();
        var tmp = std.heap.ArenaAllocator.init(page);
        defer tmp.deinit();
        const ta = tmp.allocator();
        const c1 = "1. the Archon's tab opened, and its first prompt reads its brief";
        const r = try self.command(ta, .{ .summon = .{ .name = archon_name, .goal = rehearsal_goal, .cwd = self.live } });
        if (r.status != 200) return self.check(c1, false, "summon refused: HTTP {d} {s}", .{ r.status, r.body });
        const b = self.waitBound(archon_id, null, 60_000) orelse return self.check(c1, false, "no tab within 60 s", .{});
        self.note("Archon bound: session {s}, window {s}, block {s}", .{ b.session, b.window, b.block });
        var first: []const u8 = "";
        const t1 = nowMs();
        while (nowMs() - t1 < 90_000) : (sleepMs(1000)) {
            first = self.firstPrompt(a, archon_id);
            if (!std.mem.startsWith(u8, first, "(")) break;
        }
        self.check(c1, std.mem.find(u8, first, "Read your brief") != null, "first prompt: {s}", .{tail(first, 200)});

        const greet = archon_id ++ "/greet";
        const gs = self.waitState(greet, &.{ "done", "failed", "lost", "blocked", "paused" }, 480_000) orelse "never spawned, or still live after 8 min";
        self.check("2. greet spawned and reached done", std.mem.eql(u8, gs, "done"), "state {s}", .{gs});
        if (!std.mem.eql(u8, gs, "done")) return self.captureAll(b.session);

        const done_mail = mailFrom(try self.events(ta), greet, "") orelse return self.check("3. the Archon read greet's done mail within 3 minutes", false, "no mail from greet", .{});
        const Want = struct { seq: u64 };
        const read = self.waitEvents(180_000, Want{ .seq = done_mail.seq }, struct {
            fn f(w: Want, evs: []const Ev) ?u64 {
                return if (readThrough(evs, archon_id) >= w.seq) w.seq else null;
            }
        }.f);
        const typed_line = std.fmt.allocPrint(ta, "rex: typed a nudge for {s} (", .{archon_id}) catch "";
        const how = if (read == null) "not read" else if (has(self.logText(ta), typed_line)) "read after a typed nudge" else "read through its own hooks";
        self.check("3. the Archon read greet's done mail within 3 minutes", read != null, "{s}; sink: {s}", .{ how, self.nudgeLines(ta, archon_id) });
        if (read == null) return self.captureAll(b.session);

        const asked = self.waitEvents(240_000, {}, struct {
            fn f(_: void, evs: []const Ev) ?u64 {
                return if (firstAskOf(evs, archon_id, "question")) |e| e.seq else null;
            }
        }.f);
        const evs4 = try self.events(ta);
        const stuck = firstAskOf(evs4, archon_id, "prompt") != null or firstAskOf(evs4, greet, "prompt") != null;
        self.check("4. the question ask opened, and no stuck ask did", asked != null and !stuck, "question ask: {?d}; stuck ask: {}", .{ asked, stuck });
        if (asked == null) return self.captureAll(b.session);

        const ans = try self.command(ta, .{ .answer = .{ .ask = asked.?, .text = "yes" } });
        self.note("the user answers yes: HTTP {d}", .{ans.status});
        const cleared = askClosed(try self.events(ta), asked.?);
        // answer closes the ask on its own, so the proof is the Archon's prompt hook after the typed line.
        const typed_msg = std.fmt.allocPrint(ta, "rex: typed a line for {s} (", .{archon_id}) catch "";
        const hook_msg = std.fmt.allocPrint(ta, "hook {s} claude prompt", .{archon_id}) catch "";
        var hook_after: ?i64 = null;
        const t5 = nowMs();
        while (hook_after == null and nowMs() - t5 < 120_000) : (sleepMs(1000)) {
            var typed_ms: ?i64 = null;
            for (self.logLines(ta)) |l| {
                if (typed_ms == null and std.mem.startsWith(u8, l.msg, typed_msg)) typed_ms = l.ms;
                if (typed_ms != null and hook_after == null and std.mem.eql(u8, l.msg, hook_msg)) hook_after = l.ms - typed_ms.?;
            }
        }
        _ = try self.command(ta, .{ .retire = .{ .archon = archon_id, .summary = "rehearsal done" } });
        const retired = self.waitEvents(30_000, {}, struct {
            fn f(_: void, evs: []const Ev) ?u64 {
                return seqOf(evs, archon_id, "retired", 0);
            }
        }.f);
        const gone = if (retired != null) self.waitSessionGone(b.session, 30_000) else null;
        self.check("5. the Archon's prompt hook fired after the typed answer, and the user retired it; its session was killed", hook_after != null and cleared and retired != null and gone != null, "prompt hook {?d} ms after the typed line; ask closed: {}; retired at seq {?d}; session gone after {?d} ms", .{ hook_after, cleared, retired, gone });
        if (retired == null) self.captureAll(b.session);
    }

    fn shutdown(self: *Live) void {
        var tmp = std.heap.ArenaAllocator.init(page);
        defer tmp.deinit();
        const r = testkit.fetch(tmp.allocator(), self.port, .POST, "/v1/shutdown", self.admin, null) catch |err| return self.check("shutdown", false, "{t}", .{err});
        var code: ?u8 = null;
        if (self.serve) |*c| {
            if (WaitForSingleObject(c.id.?, 15_000) == 0) {
                if (c.wait(io)) |term| switch (term) {
                    .exited => |x| code = x,
                    else => {},
                } else |_| {}
                self.serve_reaped = true;
            }
        }
        self.check("shutdown: serve exited 0", r.status == 200 and code != null and code.? == 0, "HTTP {d}, exit {?d}", .{ r.status, code });
    }
};

test "live: agents (Claude Code and agy, through Rex)" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var l: Live = undefined;
    try l.init();
    defer l.deinit();
    const before = try l.sessionsLabelled(l.mem(), archon_label);
    defer l.killNew(before);

    try l.setupFolders();
    if (l.real_archon) {
        try l.startServe();
        defer l.stopServe();
        try l.rehearse();
        l.shutdown();
        for (l.checks.items) |c| if (!c.ok) return error.LiveChecksFailed;
        return;
    }
    if (l.loops > 0) {
        try l.startServe();
        defer l.stopServe();
        try l.summon();
        for (0..l.loops) |i| try l.nudgeRound(i);
        l.shutdown();
        for (l.checks.items) |c| if (!c.ok) return error.LiveChecksFailed;
        return;
    }
    try l.spikeOff();
    defer l.spikeOn();
    const agy = try l.agyPlugin();
    defer if (agy == .installed) l.uninstall();

    try l.startServe();
    defer l.stopServe();

    try l.summon();
    try l.smoke(.claude);
    if (agy != .off) try l.smoke(.agy);
    try l.pauseResume(.claude);
    if (agy != .off) try l.pauseResume(.agy);
    try l.sleepWakeRetire();
    if (agy != .off) {
        l.sweepCheck();
        l.trustProbe();
    }
    l.shutdown();

    var failed: usize = 0;
    for (l.checks.items) |c| if (!c.ok) {
        failed += 1;
    };
    if (failed > 0) return error.LiveChecksFailed;
}
