//! Verify's pure helpers (its environment, its cmd.exe command line, its round folder and its
//! output tail), then the VerifyRunner, which uses them: a Hub sink that runs a gated Familiar's
//! verify command on a thread of its own and submits verify_finished.

const std = @import("std");
const platform = @import("../platform.zig");
const rt = @import("../rt.zig");
const log = @import("../log.zig");
const core = @import("../core/core.zig");
const state_mod = @import("../core/state.zig");
const hub_mod = @import("hub.zig");
const routing = @import("../core/routing.zig");
const detach = @import("../proc/detach.zig");
const Job = @import("../proc/job.zig").Job;

const Allocator = std.mem.Allocator;
const Hub = hub_mod.Hub;
const Log = log.Log;
const Mutex = std.Io.Mutex;
const Condition = std.Io.Condition;

pub const tail_bytes = 16 * 1024;
pub const tail_lines = 200;
pub const cmd_path_limit = 8191;

const default_pathext = ".COM;.EXE;.BAT;.CMD;.VBS;.VBE;.JS;.JSE;.WSF;.WSH;.MSC";

pub const Env = struct { map: std.process.Environ.Map, path_note: ?[]const u8 };

/// Serve's environment for a verify child: no PLEROMA_ key, a deduplicated PATH, and a PATHEXT.
pub fn verifyEnv(arena: Allocator, env: *const std.process.Environ.Map) !Env {
    var map = try env.clone(arena);
    var drop: std.ArrayList([]const u8) = .empty;
    for (map.keys()) |k| {
        if (std.ascii.startsWithIgnoreCase(k, "PLEROMA_")) try drop.append(arena, k);
    }
    for (drop.items) |k| _ = map.swapRemove(k);

    var note: ?[]const u8 = null;
    if (map.get("PATH")) |p| {
        const deduped = try dedupePath(arena, p);
        try map.put("PATH", deduped);
        if (platform.is_windows and deduped.len > cmd_path_limit) {
            note = try std.fmt.allocPrint(arena, "pleroma: PATH is {d} characters even without duplicates, over cmd.exe's limit of {d}, so commands may not be found by name. Give each tool's full path.", .{ deduped.len, cmd_path_limit });
        }
    }
    if (platform.is_windows and map.get("PATHEXT") == null) try map.put("PATHEXT", default_pathext);
    return .{ .map = map, .path_note = note };
}

/// Drops empty entries and entries equal (ignoring ASCII case on Windows, exact on POSIX) to an earlier one.
pub fn dedupePath(arena: Allocator, path: []const u8) ![]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, path, std.fs.path.delimiter);
    outer: while (it.next()) |entry| {
        if (entry.len == 0) continue;
        for (out.items) |seen| {
            const same = if (platform.is_windows) std.ascii.eqlIgnoreCase(seen, entry) else std.mem.eql(u8, seen, entry);
            if (same) continue :outer;
        }
        try out.append(arena, entry);
    }
    const delim = [1]u8{std.fs.path.delimiter};
    return std.mem.join(arena, &delim, out.items);
}

pub fn commandLine(arena: Allocator, system_root: []const u8, verify: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "\"{s}\\System32\\cmd.exe\" /d /s /c \"{s}\"", .{ system_root, verify });
}

pub fn roundDir(arena: Allocator, shared: []const u8, agent_id: []const u8, round: u32) ![]const u8 {
    const id = try arena.dupe(u8, agent_id);
    std.mem.replaceScalar(u8, id, '/', '~');
    const round_name = try std.fmt.allocPrint(arena, "round-{d}", .{round});
    return std.fs.path.join(arena, &.{ shared, "reviews", id, round_name });
}

/// The text a failed verify shows, from the end of its output file. In order: when cut (the bytes
/// start mid-file) the partial first line goes; carriage returns go; trailing whitespace goes; the
/// last tail_lines lines are kept; every byte that isn't valid UTF-8 becomes '?'. No text left
/// gives "(no output)".
pub fn tail(arena: Allocator, bytes: []const u8, cut: bool) ![]const u8 {
    var s = bytes;
    if (cut) {
        if (std.mem.indexOfScalar(u8, s, '\n')) |i| s = s[i + 1 ..];
    }
    var buf: std.ArrayList(u8) = .empty;
    for (s) |c| {
        if (c != '\r') try buf.append(arena, c);
    }
    s = std.mem.trimEnd(u8, buf.items, " \t\r\n\x0b\x0c");

    var start: usize = 0;
    var seen: usize = 0;
    var i = s.len;
    while (i > 0) {
        i -= 1;
        if (s[i] == '\n') {
            seen += 1;
            if (seen == tail_lines) {
                start = i + 1;
                break;
            }
        }
    }
    s = s[start..];

    const out = try sanitizeUtf8(arena, s);
    if (out.len == 0) return "(no output)";
    return out;
}

/// The tail's first line for a run stopped at the size limit bytes, which it gives in the
/// largest unit that holds it whole: "64 MiB", "64 KiB" or "1000 bytes".
pub fn capLine(buf: *[96]u8, bytes: u64) []const u8 {
    const mib = 1024 * 1024;
    const line = if (bytes != 0 and bytes % mib == 0)
        std.fmt.bufPrint(buf, "verify stopped: its output passed {d} MiB\n", .{bytes / mib})
    else if (bytes != 0 and bytes % 1024 == 0)
        std.fmt.bufPrint(buf, "verify stopped: its output passed {d} KiB\n", .{bytes / 1024})
    else
        std.fmt.bufPrint(buf, "verify stopped: its output passed {d} bytes\n", .{bytes});
    // At most 34 + 20 + 7 bytes.
    return line catch unreachable;
}

/// A copy of s in which every byte that isn't part of valid UTF-8 is '?'.
fn sanitizeUtf8(arena: Allocator, s: []const u8) ![]const u8 {
    const out = try arena.alloc(u8, s.len);
    var j: usize = 0;
    var o: usize = 0;
    while (j < s.len) {
        const n = std.unicode.utf8ByteSequenceLength(s[j]) catch 0;
        if (n > 0 and j + n <= s.len and std.unicode.utf8ValidateSlice(s[j .. j + n])) {
            @memcpy(out[o .. o + n], s[j .. j + n]);
            j += n;
            o += n;
        } else {
            out[o] = '?';
            j += 1;
            o += 1;
        }
    }
    return out[0..o];
}

// ---- the runner ----------------------------------------------------------------

/// One verify run. A started one is in the runner's runs until it is reaped; one whose thread
/// couldn't start is in its unstarted list until the reporter has reported it.
const Run = struct {
    runner: *VerifyRunner,
    /// Holds agent, command and cwd.
    arena: std.heap.ArenaAllocator,
    agent: []const u8,
    round: u32,
    command: []const u8,
    cwd: []const u8,
    timeout_s: u32,
    /// Set by anyone; only the run's own thread acts on it, and closes its Job. For a run that
    /// never started, the reporter acts on it.
    cancel: std.atomic.Value(bool) = .init(false),
    /// The last thing the thread does, so a finished one can be joined without waiting.
    finished: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,
    /// Why its thread couldn't start, once it is in the unstarted list.
    start_error: ?anyerror = null,
    /// The next run in the unstarted list.
    next: ?*Run = null,
};

const Start = struct { agent: []const u8, round: u32, command: []const u8, cwd: []const u8, timeout_s: u32 };

/// output_capped: the run was stopped because its output passed max_log_bytes.
const Report = struct { exit_code: ?u32, timed_out: bool, output_tail: []const u8, output_capped: bool = false };

/// Runs each gated Familiar's verify on a thread of its own, and reports the result to the Hub.
/// Initialise in place. It starts stopped: run_verify is ignored until start.
pub const VerifyRunner = struct {
    gpa: Allocator,
    hub: *Hub,
    logger: Log,
    /// How often a run checks its child, its cancel flag and the stop.
    poll_ms: u32 = 50,
    /// Holds env, shared, system_root and the note lines.
    arena_state: std.heap.ArenaAllocator,
    env: Env,
    shared: []const u8,
    system_root: []const u8,
    /// path_note ++ "\r\n" (the start of every verify.log), or "".
    header: []const u8,
    /// path_note ++ "\n" (the start of every output tail), or "".
    note_line: []const u8,
    /// Guards runs and unstarted. Never held across a join, a submit or a spawned thread's work.
    mutex: Mutex = .init,
    runs: std.ArrayList(*Run) = .empty,
    /// The runs whose thread couldn't start, oldest first, each until the reporter has reported
    /// it. Queuing one allocates nothing.
    unstarted: ?*Run = null,
    /// Signalled under mutex when a run joins unstarted, and broadcast by stop.
    unstarted_cond: Condition = .init,
    /// Reports each unstarted run as a verify that couldn't start, off the Hub worker. start
    /// spawns it and stop joins it, so it is there before any run can fail to start.
    reporter: ?std.Thread = null,
    stopping: std.atomic.Value(bool) = .init(true),
    /// Tests set it to make every run thread fail to start, as when Windows refuses a thread.
    spawn_error: ?std.Thread.SpawnError = null,
    /// verify.log's size limit; a run whose output passes it is stopped. Tests set a small one.
    /// It is checked every poll_ms while the child is alive, so the log can overshoot by poll_ms
    /// of output. A child that writes past it and exits between two polls reports its real
    /// result: the limit protects the disk, and a finished run isn't filling it.
    max_log_bytes: u64 = 64 * 1024 * 1024,
    /// The pid of the newest verify child (its cmd.exe), for tests.
    last_pid: std.atomic.Value(u32) = .init(0),

    /// Only stores hub, so it can run before the server starts.
    pub fn init(self: *VerifyRunner, gpa: Allocator, hub: *Hub, env: *const std.process.Environ.Map, shared: []const u8, logger: Log) !void {
        self.* = .{
            .gpa = gpa,
            .hub = hub,
            .logger = logger,
            .arena_state = .init(gpa),
            .env = undefined,
            .shared = undefined,
            .system_root = undefined,
            .header = "",
            .note_line = "",
        };
        errdefer self.arena_state.deinit();
        const a = self.arena_state.allocator();
        self.env = try verifyEnv(a, env);
        self.shared = try a.dupe(u8, shared);
        self.system_root = if (platform.is_windows) try a.dupe(u8, env.get("SystemRoot") orelse "C:\\WINDOWS") else "";
        if (self.env.path_note) |n| {
            const eol = if (platform.is_windows) "\r\n" else "\n";
            self.header = try std.fmt.allocPrint(a, "{s}{s}", .{ n, eol });
            self.note_line = try std.fmt.allocPrint(a, "{s}\n", .{n});
        }
    }

    /// Stops, then frees everything. Call it only after the hub is stopped, its worker joined:
    /// stop can return while that worker is still in this runner (see stop).
    pub fn deinit(self: *VerifyRunner) void {
        self.stop();
        self.runs.deinit(self.gpa);
        self.arena_state.deinit();
    }

    /// Runs on the Hub worker, which it never blocks.
    pub fn sink(self: *VerifyRunner) hub_mod.Sink {
        return .{ .ctx = self, .run = runEffect };
    }

    /// Clears the stop, starts the reporter, and starts a run for each Familiar whose verify is
    /// running or was interrupted (the boot rule), unless it has a live run already.
    pub fn start(self: *VerifyRunner) !void {
        self.reap();
        self.stopping.store(false, .release);
        // An error leaves it stopped: never started with no reporter, nor a reporter left behind.
        errdefer self.stop();
        if (self.reporter == null) self.reporter = try std.Thread.spawn(.{}, reportLoop, .{self});
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const pending = try self.hub.query([]const Start, arena_state.allocator(), {}, pendingRuns);
        for (pending) |p| self.begin(p, false);
    }

    /// Cancels every run, joins the threads, and drops the runs whose thread never started.
    /// Nothing is submitted: the next start's boot rule runs those verifies again. Safe twice,
    /// and before start.
    ///
    /// It can return while the Hub worker is still in runEffect: in reap(), joining a run it took
    /// out of runs, or in begin, which then drops its run. That is harmless only because serve
    /// and the test Rig stop the hub, joining its worker, before deinit.
    pub fn stop(self: *VerifyRunner) void {
        const io = rt.io();
        self.stopping.store(true, .release);
        self.mutex.lockUncancelable(io);
        for (self.runs.items) |r| r.cancel.store(true, .release);
        self.unstarted_cond.broadcast(io);
        self.mutex.unlock(io);
        if (self.reporter) |t| t.join();
        self.reporter = null;
        while (self.take(false)) |r| self.join(r);

        self.mutex.lockUncancelable(io);
        var left = self.unstarted;
        self.unstarted = null;
        self.mutex.unlock(io);
        while (left) |r| {
            left = r.next;
            self.discard(r);
        }
    }

    fn pendingRuns(_: void, arena: Allocator, st: *const state_mod.State) anyerror![]const Start {
        var out: std.ArrayList(Start) = .empty;
        for (try st.pendingVerifies(arena)) |a| {
            const g = a.gate.?;
            try out.append(arena, .{
                .agent = try arena.dupe(u8, a.id),
                .round = g.round,
                .command = try arena.dupe(u8, g.verify.?),
                .cwd = try arena.dupe(u8, a.cwd),
                .timeout_s = g.verify_timeout_s,
            });
        }
        return out.items;
    }

    fn runEffect(ctx: ?*anyopaque, _: *Hub, effect: core.Effect) void {
        const self: *VerifyRunner = @ptrCast(@alignCast(ctx.?));
        switch (effect) {
            .run_verify => |e| {
                if (self.stopping.load(.acquire)) return;
                self.reap();
                self.begin(.{ .agent = e.agent, .round = e.round, .command = e.command, .cwd = e.cwd, .timeout_s = e.timeout_s }, true);
            },
            .cancel_verify => |e| {
                const io = rt.io();
                self.mutex.lockUncancelable(io);
                defer self.mutex.unlock(io);
                for (self.runs.items) |r| {
                    if (std.mem.eql(u8, r.agent, e.agent)) r.cancel.store(true, .release);
                }
                // So the reporter never reports a run that never started for it.
                var q = self.unstarted;
                while (q) |r| : (q = r.next) {
                    if (std.mem.eql(u8, r.agent, e.agent)) r.cancel.store(true, .release);
                }
            },
            else => {},
        }
    }

    /// Starts a run for p, from a copy. One step under the lock: the stop, the live run for the
    /// same agent (cancelled when replace, else p is dropped), and the start. A run whose thread
    /// can't start goes to the reporter, which reports it as a verify that couldn't start.
    fn begin(self: *VerifyRunner, p: Start, replace: bool) void {
        // Nothing is cancelled yet, so any live run for the agent goes on. With no memory for
        // the copy only a log line is left: a verdict or the next start's boot rule ends it.
        const run = self.newRun(p) catch |err| {
            self.logger.write(.err, "verify: can't start {s}'s verify: {t}", .{ p.agent, err });
            return;
        };

        const io = rt.io();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.stopping.load(.acquire)) return self.discard(run);
        for (self.runs.items) |r| {
            if (r.finished.load(.acquire) or r.cancel.load(.acquire) or !std.mem.eql(u8, r.agent, p.agent)) continue;
            if (!replace) return self.discard(run);
            r.cancel.store(true, .release);
        }
        // A run waiting to be reported as unstarted counts as live too.
        var q = self.unstarted;
        while (q) |r| : (q = r.next) {
            if (r.cancel.load(.acquire) or !std.mem.eql(u8, r.agent, p.agent)) continue;
            if (!replace) return self.discard(run);
            r.cancel.store(true, .release);
        }
        self.spawnRun(run) catch |err| {
            run.start_error = err;
            self.queueUnstarted(run);
        };
    }

    /// A copy of p in a new Run, in no list yet.
    fn newRun(self: *VerifyRunner, p: Start) !*Run {
        const run = try self.gpa.create(Run);
        errdefer self.gpa.destroy(run);
        run.* = .{ .runner = self, .arena = .init(self.gpa), .agent = undefined, .round = p.round, .command = undefined, .cwd = undefined, .timeout_s = p.timeout_s };
        errdefer run.arena.deinit();
        const a = run.arena.allocator();
        run.agent = try a.dupe(u8, p.agent);
        run.command = try a.dupe(u8, p.command);
        run.cwd = try a.dupe(u8, p.cwd);
        return run;
    }

    /// Starts run's thread and adds it to runs. Called with the lock held.
    fn spawnRun(self: *VerifyRunner, run: *Run) !void {
        try self.runs.ensureUnusedCapacity(self.gpa, 1);
        if (self.spawn_error) |err| return err;
        run.thread = try std.Thread.spawn(.{}, runMain, .{run});
        self.runs.appendAssumeCapacity(run);
    }

    /// Appends run to unstarted and wakes the reporter. Called with the lock held; allocates
    /// nothing.
    fn queueUnstarted(self: *VerifyRunner, run: *Run) void {
        run.next = null;
        if (self.unstarted) |head| {
            var last = head;
            while (last.next) |n| last = n;
            last.next = run;
        } else self.unstarted = run;
        self.unstarted_cond.signal(rt.io());
    }

    /// The reporter's thread: reports each unstarted run, oldest first, until stop.
    fn reportLoop(self: *VerifyRunner) void {
        const io = rt.io();
        while (true) {
            self.mutex.lockUncancelable(io);
            while (self.unstarted == null and !self.stopping.load(.acquire)) self.unstarted_cond.waitUncancelable(io, &self.mutex);
            if (self.stopping.load(.acquire)) {
                self.mutex.unlock(io);
                return;
            }
            // It stays first in the list while it is reported, so a cancel can still reach it.
            // Only this thread removes runs from the list, and stop only after joining it.
            const run = self.unstarted.?;
            self.mutex.unlock(io);

            self.reportUnstarted(run);

            self.mutex.lockUncancelable(io);
            self.unstarted = run.next;
            self.mutex.unlock(io);
            self.discard(run);
        }
    }

    fn reportUnstarted(self: *VerifyRunner, run: *const Run) void {
        const err = run.start_error.?;
        self.logger.write(.err, "verify: can't start {s}'s verify: {t}", .{ run.agent, err });
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const text = std.fmt.allocPrint(a, "{s}verify couldn't start: {t}", .{ self.note_line, err }) catch "verify couldn't start";
        self.report(a, run, .{ .exit_code = null, .timed_out = false, .output_tail = text });
    }

    fn discard(self: *VerifyRunner, run: *Run) void {
        run.arena.deinit();
        self.gpa.destroy(run);
    }

    /// Joins and frees the runs that have ended, without waiting for any other.
    fn reap(self: *VerifyRunner) void {
        while (self.take(true)) |r| self.join(r);
    }

    /// Removes and returns the first run (the first finished one, when finished_only), or null.
    fn take(self: *VerifyRunner, finished_only: bool) ?*Run {
        const io = rt.io();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (self.runs.items, 0..) |r, i| {
            if (finished_only and !r.finished.load(.acquire)) continue;
            return self.runs.orderedRemove(i);
        }
        return null;
    }

    fn join(self: *VerifyRunner, run: *Run) void {
        run.thread.?.join();
        self.discard(run);
    }

    fn stopped(self: *const VerifyRunner, run: *const Run) bool {
        return run.cancel.load(.acquire) or self.stopping.load(.acquire);
    }

    fn runMain(run: *Run) void {
        defer run.finished.store(true, .release);
        run.runner.execute(run);
    }

    fn execute(self: *VerifyRunner, run: *Run) void {
        // Nothing is made, launched or reported for a run that was stopped before it began.
        if (self.stopped(run)) return;
        if (!self.stillPending(run)) return;
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const r = (self.runChild(run, a) catch |err| blk: {
            const text = launchText(a, self.note_line, run.cwd, err) catch fallback: {
                self.logger.write(.err, "verify: {s} round {d} couldn't start: {t}", .{ run.agent, run.round, err });
                break :fallback "verify couldn't start";
            };
            break :blk Report{ .exit_code = null, .timed_out = false, .output_tail = text };
        }) orelse return;
        self.report(a, run, r);
    }

    /// Whether run's round is still the one its Familiar waits on: in_review, with its verify
    /// running, for this round. Checked before the run makes its folder or launches anything. A
    /// cancel that came before the run was in runs found nothing to cancel (a Familiar lost
    /// between start's query and its begin, or paused or given a verdict before its run_verify
    /// reached the runner), but it is in the State. Any later cancel finds the run in runs. A
    /// failed query lets the run go ahead: core ignores a stale result anyway. Takes no runner
    /// lock.
    fn stillPending(self: *VerifyRunner, run: *const Run) bool {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const pending = self.hub.query(bool, arena_state.allocator(), run, isPending) catch |err| {
            self.logger.write(.warn, "verify: can't check that {s} round {d} still waits for its verify, so it runs: {t}", .{ run.agent, run.round, err });
            return true;
        };
        if (!pending) self.logger.write(.info, "verify: {s} round {d} no longer waits for its verify, so it doesn't run", .{ run.agent, run.round });
        return pending;
    }

    fn isPending(run: *const Run, _: Allocator, st: *const state_mod.State) anyerror!bool {
        const a = st.get(run.agent) orelse return false;
        const g = a.gate orelse return false;
        return a.state == .in_review and g.verify_running and g.round == run.round;
    }

    /// Submits verify_finished for run, unless it was cancelled or the runner stopped. A report
    /// refused as bad_input (a tail core won't take) is sent once more with a short static tail,
    /// so the Familiar isn't left in review with nothing running; a second refusal, or any other
    /// refusal (the run is stale or its Familiar gone: a resend would be refused alike), is only
    /// logged once. A
    /// submit error (out of memory, a fatal hub) is only logged, as newRun's out of memory is.
    fn report(self: *VerifyRunner, a: Allocator, run: *const Run, r: Report) void {
        if (self.stopped(run)) return;
        const no = self.submitReport(a, run, r) orelse return;
        if (no.code != .bad_input) {
            self.logger.write(.warn, "verify: the report on {s} round {d} was refused ({t}): {s}", .{ run.agent, run.round, no.code, no.message });
            return;
        }
        self.logger.write(.warn, "verify: the report on {s} round {d} was refused ({t}): {s}; it is sent again with a short tail", .{ run.agent, run.round, no.code, no.message });
        if (self.stopped(run)) return;
        var short = r;
        short.output_tail = unreported_text;
        const again = self.submitReport(a, run, short) orelse return;
        self.logger.write(.warn, "verify: the report on {s} round {d} was refused again ({t}): {s}", .{ run.agent, run.round, again.code, again.message });
    }

    /// Submits r for run. Its refusal, or null when it was accepted or couldn't be submitted
    /// (logged).
    fn submitReport(self: *VerifyRunner, a: Allocator, run: *const Run, r: Report) ?routing.Refusal {
        const res = self.hub.submit(a, .system, .{ .verify_finished = .{
            .agent = run.agent,
            .round = run.round,
            .exit_code = r.exit_code,
            .timed_out = r.timed_out,
            .output_tail = r.output_tail,
            .output_capped = r.output_capped,
        } }) catch |err| {
            self.logger.write(.warn, "verify: can't report {s} round {d}: {t}", .{ run.agent, run.round, err });
            return null;
        };
        return switch (res) {
            .accepted => null,
            .refused => |no| no,
        };
    }

    /// Runs the command and returns what to report, or null when the run was cancelled or the
    /// runner stopped (nothing is reported). Its errors are the launch's, before the child ran:
    /// once it has run, its real exit code is always reported.
    fn runChild(self: *VerifyRunner, run: *Run, a: Allocator) !?Report {
        const io = rt.io();
        // A cancel that came while stillPending queried makes no folder either.
        if (self.stopped(run)) return null;
        const dir = try roundDir(a, self.shared, run.agent, run.round);
        try std.Io.Dir.cwd().createDirPath(io, dir);
        const out_path = try std.fs.path.join(a, &.{ dir, "verify.log" });
        const out_path_w = if (platform.is_windows) try std.unicode.wtf8ToWtf16LeAllocZ(a, out_path) else {};
        const cmd = if (platform.is_windows) try commandLine(a, self.system_root, run.command) else null;
        const sh_argv = [_][]const u8{ "/bin/sh", "-c", run.command };
        // A stop or cancel that came while the folder was made launches nothing.
        if (self.stopped(run)) return null;

        // Only this thread closes it: Job.close leaves the Job undefined.
        var job: ?Job = try Job.create();
        defer closeJob(&job);
        var child = try detach.start(self.gpa, .{
            .argv = if (platform.is_windows) &.{} else &sh_argv,
            .cwd = run.cwd,
            .env = &self.env.map,
            .output = out_path,
            .command_line = cmd,
            .job = &job.?,
            .header = self.header,
        });
        defer child.close();
        self.last_pid.store(child.pid, .release);

        const began = nowMs();
        var exit_code: ?u32 = null;
        var timed_out = false;
        var capped = false;
        while (true) {
            exit_code = child.exitCode();
            if (exit_code != null) break;
            if (self.stopped(run)) return null;
            timed_out = nowMs() - began >= @as(i96, run.timeout_s) * 1000;
            capped = !timed_out and if (platform.is_windows) self.pastCapWin(out_path_w) else self.pastCapPosix(out_path);
            if (timed_out or capped) {
                closeJob(&job);
                if (!self.awaitKill(run, &child)) return null;
                break;
            }
            sleepMs(self.poll_ms);
        }
        // Ends anything the child left running.
        closeJob(&job);

        // A killed child's exit code means nothing: a 0 must never read as a pass.
        if (capped) {
            var buf: [96]u8 = undefined;
            return .{ .exit_code = null, .timed_out = false, .output_capped = true, .output_tail = self.outputTail(a, out_path, capLine(&buf, self.max_log_bytes)) };
        }
        return .{
            .exit_code = if (timed_out) null else exit_code,
            .timed_out = timed_out,
            .output_tail = self.outputTail(a, out_path, ""),
        };
    }

    /// Whether verify.log has passed max_log_bytes. GetFileAttributesExW opens the file only for
    /// the check, so its size is current, and it fails at once where std's statFile would retry
    /// a sharing violation or a pending delete for seconds (a verify may delete its own log):
    /// a log that can't be checked just isn't, this time. Checked only while the child lives,
    /// see max_log_bytes.
    fn pastCapWin(self: *const VerifyRunner, path: [:0]const u16) bool {
        var data: win32.WIN32_FILE_ATTRIBUTE_DATA = undefined;
        if (win32.GetFileAttributesExW(path.ptr, 0, &data) == .FALSE) return false;
        const size = (@as(u64, data.nFileSizeHigh) << 32) | data.nFileSizeLow;
        return size > self.max_log_bytes;
    }

    fn pastCapPosix(self: *const VerifyRunner, path: []const u8) bool {
        const st = std.Io.Dir.cwd().statFile(rt.io(), path, .{}) catch return false;
        return st.size > self.max_log_bytes;
    }

    /// After the Job is closed, waits up to 2 s for the child to end. false when the run was
    /// cancelled or the runner stopped meanwhile: then nothing is reported.
    fn awaitKill(self: *const VerifyRunner, run: *const Run, child: *const detach.Child) bool {
        const kill_at = nowMs();
        while (child.exitCode() == null and nowMs() - kill_at < 2000) {
            if (self.stopped(run)) return false;
            sleepMs(10);
        }
        return true;
    }

    /// The output tail after the child ran: note_line, then first, then the tail of its output
    /// file, or why that file couldn't be read. Never fails, and is always valid UTF-8 when
    /// note_line and first are.
    fn outputTail(self: *const VerifyRunner, a: Allocator, path: []const u8, first: []const u8) []const u8 {
        const text = verifyTail(self, a, path) catch |err| {
            self.logger.write(.warn, "verify: can't read {s}: {t}", .{ path, err });
            const why = std.fmt.allocPrint(a, "{s}{s}(its output in {s} couldn't be read: {t})", .{ self.note_line, first, path, err }) catch return unreadable_text;
            // The path comes from the system, so it may not be UTF-8.
            return sanitizeUtf8(a, why) catch unreadable_text;
        };
        if (self.note_line.len == 0 and first.len == 0) return text;
        return std.fmt.allocPrint(a, "{s}{s}{s}", .{ self.note_line, first, text }) catch text;
    }
};

const win32 = struct {
    const win = std.os.windows;

    const WIN32_FILE_ATTRIBUTE_DATA = extern struct {
        dwFileAttributes: win.DWORD,
        ftCreationTime: [2]win.DWORD,
        ftLastAccessTime: [2]win.DWORD,
        ftLastWriteTime: [2]win.DWORD,
        nFileSizeHigh: win.DWORD,
        nFileSizeLow: win.DWORD,
    };

    comptime {
        std.debug.assert(@sizeOf(WIN32_FILE_ATTRIBUTE_DATA) == 36);
    }

    /// info_level 0 is GetFileExInfoStandard.
    extern "kernel32" fn GetFileAttributesExW(name: [*:0]const u16, info_level: u32, info: *WIN32_FILE_ATTRIBUTE_DATA) callconv(.winapi) win.BOOL;
};

const unreadable_text = "(its output couldn't be read)";
/// The tail sent again when core refused a report's own.
const unreported_text = "(the output of this run couldn't be reported)";

/// "verify couldn't start in <cwd>: <error>" after note_line, made valid UTF-8 (cheap insurance:
/// the cwd came through core).
fn launchText(a: Allocator, note_line: []const u8, cwd: []const u8, err: anyerror) ![]const u8 {
    return sanitizeUtf8(a, try std.fmt.allocPrint(a, "{s}verify couldn't start in {s}: {t}", .{ note_line, cwd, err }));
}

/// The tail of the output file after the header. Its errors are the file's (it couldn't be
/// opened, sized or read) or the memory's.
fn verifyTail(self: *const VerifyRunner, a: Allocator, path: []const u8) ![]const u8 {
    const io = rt.io();
    const f = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer f.close(io);
    const size = try f.length(io);
    const start = @max(self.header.len, size -| tail_bytes);
    if (size <= start) return tail(a, "", false);
    const buf = try a.alloc(u8, size - start);
    const n = try f.readPositionalAll(io, buf, start);
    return tail(a, buf[0..n], start > self.header.len);
}

fn closeJob(job: *?Job) void {
    if (job.*) |*j| {
        j.close();
        job.* = null;
    }
}

fn nowMs() i96 {
    return std.Io.Timestamp.now(rt.io(), .awake).toMilliseconds();
}

fn sleepMs(ms: i96) void {
    rt.io().sleep(.fromMilliseconds(@intCast(ms)), .awake) catch {};
}
