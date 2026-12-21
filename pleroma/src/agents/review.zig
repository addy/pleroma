//! The ReviewPacker (A3a): writes a round's review packet for Horos, then makes his home.
//!
//! sink().run only copies a write_packet effect into a FIFO queue. One worker thread runs each
//! job: it copies the Familiar's Input out of the State (a job whose Familiar is no longer packing
//! that round is dropped), takes the folder's fingerprint (before the packet, so a change while
//! packing sets the review aside), writes the packet into the round's folder (verify.roundDir, which
//! holds verify.log too), makes Horos's home through the Preflight, and submits packet_written as
//! .system. It starts stopped: an effect before start() is dropped, and start's boot rule queues a
//! job for every Familiar left packing (serve stopped between a verify pass and the queue).

const std = @import("std");
const builtin = @import("builtin");
const rt = @import("../rt.zig");
const core = @import("../core/core.zig");
const state_mod = @import("../core/state.zig");
const codex = @import("../core/codex.zig");
const hub_mod = @import("../server/hub.zig");
const clock = @import("../server/clock.zig");
const verify = @import("../server/verify.zig");
const log = @import("../log.zig");
const recipe = @import("recipe.zig");
const git_mod = @import("git.zig");
const preflight_mod = @import("preflight.zig");

const Allocator = std.mem.Allocator;
const State = state_mod.State;
const Hub = hub_mod.Hub;
const Log = log.Log;
const Dir = std.Io.Dir;
const Mutex = std.Io.Mutex;
const Condition = std.Io.Condition;

/// Whether Horos may read the author's folder (when Claude trusts it). On since A3b Task 7's live probe
/// (SW): under dontAsk with his allow list, the folder in additionalDirectories showed no dialog, the
/// read worked and no write tool was there.
pub const default_grant_author_folder = true;

/// diff.patch's size limit, its closing line included.
pub const diff_cap = 256 * 1024;
/// The total size of the files copied into files\.
pub const files_cap = 2 * 1024 * 1024;

/// A file with a NUL in this many first bytes is binary.
const binary_probe = 8000;
/// brief.md copies at most this much of the brief.
const max_brief_bytes = 1 << 20;
const cut_line = "\n[diff.patch was cut at 256 KiB. The whole files are under files\\.]\n";
const untrusted_msg = "Claude Code hasn't trusted {s} yet, so Horos can't start. Ask the user to open Claude Code there once and accept the trust prompt.";
const horos = "horos";

/// What a packet is written from, copied out of the State by the worker.
pub const Input = struct {
    familiar_id: []const u8,
    slug: []const u8,
    archon_name: []const u8,
    cwd: []const u8,
    /// The commit the diff starts from.
    base: []const u8,
    round: u32,
    /// recipe.briefPath of the Familiar.
    brief_path: []const u8,
    summary: []const u8,
    /// verify.txt's text.
    verify: []const u8,
    /// codex.renderAgent of the Familiar, for round 2 and later.
    history: ?[]const u8 = null,
    /// The author ran on the same harness/engine as Horos.
    same_model: bool = false,
    /// Configured custom harness name for Horos when not Claude (null for Claude).
    aeon_harness: ?[]const u8 = null,
    /// Horos may read the author's folder (cwd): the switch is on and (for Claude) Claude trusts it.
    author_dir: bool = false,
};

/// A changed file that isn't in files\, and why.
pub const LeftOut = struct { path: []const u8, why: []const u8 };

/// Writes the packet under dir: brief.md, summary.md, verify.txt, diff.patch, files\,
/// history.md (when in.history is set) and review.md.
pub fn writePacket(arena: Allocator, io: std.Io, git: git_mod.Git, dir: []const u8, in: Input) !void {
    var why: []const u8 = "";
    return writeWhy(arena, io, git, dir, in, &why);
}

/// writePacket, with why set to "<what>: <why or error name>" when it fails. A git failure's
/// why is git's own ("git diff: ..."); a file's is "<file>: <error name>".
fn writeWhy(arena: Allocator, io: std.Io, git: git_mod.Git, dir: []const u8, in: Input, why: *[]const u8) !void {
    const files_dir = try std.fs.path.join(arena, &.{ dir, "files" });
    // A re-run (the boot rule after a crash) may find this round half written: files\ starts
    // empty. verify.log, in the same folder, is never touched.
    Dir.cwd().deleteTree(io, files_dir) catch |err| return fail(arena, why, "files\\", err);
    Dir.cwd().createDirPath(io, files_dir) catch |err| return fail(arena, why, "files\\", err);

    const brief = Dir.cwd().readFileAlloc(io, in.brief_path, arena, .limited(max_brief_bytes)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => try std.fmt.allocPrint(arena, "(The Familiar's brief couldn't be read: {s}: {t}.)", .{ in.brief_path, err }),
    };
    try put(arena, io, dir, "brief.md", brief, why);
    try put(arena, io, dir, "summary.md", in.summary, why);
    try put(arena, io, dir, "verify.txt", in.verify, why);

    // git's paths are the repo's, so files\ and the untracked files' diffs start at its top.
    const top = try git.topLevel(arena, in.cwd, why);
    const tracked = try git.diff(arena, in.cwd, in.base, why);
    const changed = try git.changed(arena, in.cwd, in.base, why);
    const untracked = try sorted(arena, try git.untracked(arena, in.cwd, why));
    var patch: std.ArrayList(u8) = .empty;
    try patch.appendSlice(arena, tracked);
    for (untracked) |rel| {
        try checkStop(git.stop, why);
        // Past diff_cap the rest is cut anyway; every file still goes to files\ below.
        if (patch.items.len > diff_cap) break;
        // A nested git repository is listed as "dir/": it has no diff of its own to take.
        if (!git_mod.safePath(rel) or git_mod.isNested(rel)) continue;
        try patch.appendSlice(arena, try git.newFileDiff(arena, top, rel, why));
    }
    try put(arena, io, dir, "diff.patch", try capDiff(arena, patch.items, in.base), why);

    const all = try sorted(arena, try std.mem.concat(arena, []const u8, &.{ changed, untracked }));
    const left_out = try copyFiles(arena, io, top, files_dir, all, git.stop, why);
    if (in.history) |h| try put(arena, io, dir, "history.md", h, why);
    try put(arena, io, dir, "review.md", try reviewMd(arena, in, dir, left_out), why);
}

/// Horos's instructions, as review.md holds them.
pub fn reviewMd(arena: Allocator, in: Input, dir: []const u8, left_out: []const LeftOut) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    writeReview(&aw.writer, in, dir, left_out) catch return error.OutOfMemory;
    return aw.written();
}

fn writeReview(w: *std.Io.Writer, in: Input, dir: []const u8, left_out: []const LeftOut) std.Io.Writer.Error!void {
    try w.print("# Review: {s}'s {s}, round {d}\n\n", .{ in.archon_name, in.slug, in.round });
    if (in.author_dir) {
        try w.print("{s} is a Familiar of {s}, working in {s}. You may read that folder too, but never change anything in it: Pleroma checks it before and after your review. If you can't open it, the packet below is enough.\n\n", .{ in.slug, in.archon_name, in.cwd });
    } else {
        try w.print("{s} is a Familiar of {s}, working in {s}. You can't open that folder: everything you need is in {s}.\n\n", .{ in.slug, in.archon_name, in.cwd, dir });
    }
    try w.print("- The brief, what it was asked to do: {s}\\brief.md\n", .{dir});
    try w.print("- Its summary of the work: {s}\\summary.md\n", .{dir});
    try w.print("- Its verify run: {s}\\verify.txt\n", .{dir});
    try w.print("- Every change since its base commit {s}: {s}\\diff.patch\n", .{ short(in.base), dir });
    try w.print("- The whole current text of each changed file: {s}\\files\\\n", .{dir});
    // history.md is written only then.
    if (in.history != null) try w.print("- The earlier rounds: {s}\\history.md\n", .{dir});
    if (in.author_dir) try w.print("- The author's folder, to read only: {s}\n", .{in.cwd});
    if (left_out.len > 0) {
        try w.writeAll("\nLeft out of files\\ (read them in diff.patch):\n");
        for (left_out) |l| try w.print("- {s}: {s}\n", .{ l.path, l.why });
    }
    try w.writeAll("\nReview it against the brief: what it asked for, whether the change does it, and what will break. Then give exactly one pleroma_verdict:\n" ++
        "- pass, when it does what the brief asks and nothing you found has to change;\n" ++
        "- fix, with notes: each thing to change, where, and why.\n");
    if (in.same_model) {
        if (in.aeon_harness) |h| {
            try w.print("\nThe author ran on {s}, as you do: this is a same-model review, so look hardest at what you would miss in your own work.\n", .{h});
        } else {
            try w.writeAll("\nThe author ran on Claude, as you do: this is a same-model review, so look hardest at what you would miss in your own work.\n");
        }
    }
    try w.writeAll("\nThen end your turn.\n");
}

/// The first 12 characters of a commit id.
fn short(base: []const u8) []const u8 {
    return base[0..@min(12, base.len)];
}

/// error.Stopped once the packer's stop flag is raised: the job ends at the next step.
fn checkStop(stop: ?*const std.atomic.Value(bool), why: *[]const u8) error{Stopped}!void {
    const s = stop orelse return;
    if (!s.load(.acquire)) return;
    why.* = "stopped";
    return error.Stopped;
}

/// Sets why to "<what>: <error name>" and gives err back.
fn fail(arena: Allocator, why: *[]const u8, what: []const u8, err: anyerror) anyerror {
    why.* = std.fmt.allocPrint(arena, "{s}: {t}", .{ what, err }) catch @errorName(err);
    return err;
}

/// Writes dir\name.
fn put(arena: Allocator, io: std.Io, dir: []const u8, name: []const u8, data: []const u8, why: *[]const u8) !void {
    const p = try std.fs.path.join(arena, &.{ dir, name });
    Dir.cwd().writeFile(io, .{ .sub_path = p, .data = data }) catch |err| return fail(arena, why, name, err);
}

/// The patch as diff.patch holds it: past diff_cap, cut back to a line end with the closing line
/// added, the whole at most diff_cap; none at all is the "No changes" line.
fn capDiff(arena: Allocator, patch: []const u8, base: []const u8) ![]const u8 {
    if (patch.len == 0) return std.fmt.allocPrint(arena, "(No changes since the base commit {s}.)\n", .{short(base)});
    if (patch.len <= diff_cap) return patch;
    const room = diff_cap - cut_line.len;
    // A line longer than room is cut where room ends.
    const keep = if (std.mem.findScalarLast(u8, patch[0..room], '\n')) |i| i + 1 else room;
    return std.mem.concat(arena, u8, &.{ patch[0..keep], cut_line });
}

/// A copy of paths in byte order, without repeats.
fn sorted(arena: Allocator, paths: []const []const u8) ![]const []const u8 {
    const out = try arena.dupe([]const u8, paths);
    std.mem.sort([]const u8, out, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lt);
    var n: usize = 0;
    for (out) |p| {
        if (n > 0 and std.mem.eql(u8, out[n - 1], p)) continue;
        out[n] = p;
        n += 1;
    }
    return out[0..n];
}

const Candidate = struct { path: []const u8, local: []const u8, size: u64 };

/// Copies the current bytes of each of paths (repo paths, sorted) from top into files_dir, and
/// gives the ones left out, in path order. Files are taken smallest first, so past files_cap the
/// largest go. A file that can't be read is left out with its error; only a write fails, and a
/// raised stop, checked between files.
fn copyFiles(
    arena: Allocator,
    io: std.Io,
    top: []const u8,
    files_dir: []const u8,
    paths: []const []const u8,
    stop: ?*const std.atomic.Value(bool),
    why: *[]const u8,
) ![]const LeftOut {
    var left: std.ArrayList(LeftOut) = .empty;
    var cands: std.ArrayList(Candidate) = .empty;
    var top_dir = Dir.cwd().openDir(io, top, .{}) catch |err| return fail(arena, why, top, err);
    defer top_dir.close(io);

    for (paths) |p| {
        try checkStop(stop, why);
        if (!git_mod.safePath(p)) {
            try left.append(arena, .{ .path = p, .why = "unsafe path" });
            continue;
        }
        if (git_mod.isNested(p)) {
            try left.append(arena, .{ .path = p, .why = "a nested git repository" });
            continue;
        }
        const local = try arena.dupe(u8, p);
        if (builtin.os.tag == .windows) std.mem.replaceScalar(u8, local, '/', '\\');
        const st = top_dir.statFile(io, local, .{ .follow_symlinks = false }) catch |err| {
            try left.append(arena, .{ .path = p, .why = switch (err) {
                error.FileNotFound, error.NotDir => "deleted",
                error.IsDir => "not a plain file",
                else => try std.fmt.allocPrint(arena, "can't be read ({t})", .{err}),
            } });
            continue;
        };
        // A link or junction is .sym_link; a folder (a submodule) is .directory.
        if (st.kind != .file) {
            try left.append(arena, .{ .path = p, .why = "not a plain file" });
            continue;
        }
        const binary = hasNul(io, top_dir, local, st.size) catch |err| {
            try left.append(arena, .{ .path = p, .why = try std.fmt.allocPrint(arena, "can't be read ({t})", .{err}) });
            continue;
        };
        if (binary) {
            try left.append(arena, .{ .path = p, .why = "binary" });
            continue;
        }
        try cands.append(arena, .{ .path = p, .local = local, .size = st.size });
    }

    std.mem.sort(Candidate, cands.items, {}, struct {
        fn lt(_: void, x: Candidate, y: Candidate) bool {
            if (x.size != y.size) return x.size < y.size;
            return std.mem.lessThan(u8, x.path, y.path);
        }
    }.lt);
    var total: u64 = 0;
    for (cands.items) |c| {
        try checkStop(stop, why);
        const over: LeftOut = .{ .path = c.path, .why = "over the 2 MiB limit" };
        if (total + c.size > files_cap) {
            try left.append(arena, over);
            continue;
        }
        // It may have grown since its stat: the limit still holds.
        const bytes = top_dir.readFileAlloc(io, c.local, arena, .limited(@intCast(files_cap - total + 1))) catch |err| {
            try left.append(arena, switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.StreamTooLong => over,
                else => .{ .path = c.path, .why = try std.fmt.allocPrint(arena, "can't be read ({t})", .{err}) },
            });
            continue;
        };
        const out = try std.fs.path.join(arena, &.{ files_dir, c.local });
        const name = try std.fmt.allocPrint(arena, "files\\{s}", .{c.local});
        if (std.fs.path.dirname(out)) |d| Dir.cwd().createDirPath(io, d) catch |err| return fail(arena, why, name, err);
        Dir.cwd().writeFile(io, .{ .sub_path = out, .data = bytes }) catch |err| return fail(arena, why, name, err);
        total += bytes.len;
    }

    std.mem.sort(LeftOut, left.items, {}, struct {
        fn lt(_: void, x: LeftOut, y: LeftOut) bool {
            return std.mem.lessThan(u8, x.path, y.path);
        }
    }.lt);
    return left.items;
}

/// A NUL in the file's first binary_probe bytes.
fn hasNul(io: std.Io, dir: Dir, local: []const u8, size: u64) !bool {
    const f = try dir.openFile(io, local, .{});
    defer f.close(io);
    var buf: [binary_probe]u8 = undefined;
    const n = try f.readPositionalAll(io, buf[0..@intCast(@min(size, binary_probe))], 0);
    return std.mem.findScalar(u8, buf[0..n], 0) != null;
}

// ---- the packer ----------------------------------------------------------------

/// verify: verify.txt's text from the effect; null for a boot job, which builds it.
const Job = struct {
    agent: []u8,
    round: u32,
    verify: ?[]u8,

    fn free(job: Job, gpa: Allocator) void {
        gpa.free(job.agent);
        if (job.verify) |v| gpa.free(v);
    }
};

/// What a job found in the State: its Input (verify still to fill), and the verify command for a
/// boot job's verify.txt.
const Found = struct { in: Input, verify_command: ?[]const u8, author_kind: @import("../core/model.zig").AgentKind, author_harness: ?[]const u8 };

/// Writes each review packet on a worker thread of its own, and reports it to the Hub.
/// Initialise in place.
pub const ReviewPacker = struct {
    gpa: Allocator,
    hub: *Hub,
    git: git_mod.Git,
    preflight: *preflight_mod.Preflight,
    /// Owned: Pleroma's shared folder, which holds reviews\.
    shared: []const u8,
    logger: Log,
    /// The zone of history.md's Codex times; null is the machine's (tests fix it).
    utc_offset_min: ?i16 = null,
    /// The switch: Horos may read the author's folder, if Claude trusts it too.
    grant_author_folder: bool = default_grant_author_folder,

    /// Raised until start, and from stop on: effects are dropped meanwhile.
    stopping: std.atomic.Value(bool) = .init(true),
    worker: ?std.Thread = null,
    q_mutex: Mutex = .init,
    q_cond: Condition = .init,
    idle_cond: Condition = .init,
    queue: std.ArrayList(Job) = .empty,
    busy: bool = false,

    /// Only stores hub, so it can run before the server starts.
    pub fn init(self: *ReviewPacker, gpa: Allocator, hub: *Hub, git: git_mod.Git, preflight: *preflight_mod.Preflight, shared: []const u8, logger: Log) !void {
        self.* = .{ .gpa = gpa, .hub = hub, .git = git, .preflight = preflight, .shared = try gpa.dupe(u8, shared), .logger = logger };
        // This copy only: a stop fails its next git call, so a job in flight ends soon.
        self.git.stop = &self.stopping;
    }

    /// Stops, then frees the queue and shared.
    pub fn deinit(self: *ReviewPacker) void {
        self.stop();
        for (self.queue.items) |job| job.free(self.gpa);
        self.queue.deinit(self.gpa);
        self.gpa.free(self.shared);
    }

    /// Runs on the Hub worker, which it never blocks: it only queues a copy.
    pub fn sink(self: *ReviewPacker) hub_mod.Sink {
        return .{ .ctx = self, .run = runEffect };
    }

    /// Clears the stop, queues a job for each Familiar whose packet is still to be written (the
    /// boot rule), then starts the worker. The stop is cleared first, so an effect can't fall
    /// between the query and the sink; a job queued twice finds itself stale and is dropped.
    pub fn start(self: *ReviewPacker) !void {
        if (self.worker != null) return;
        self.stopping.store(false, .release);
        errdefer self.stopping.store(true, .release);
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const Pending = struct { agent: []const u8, round: u32 };
        const pending = try self.hub.query([]const Pending, arena_state.allocator(), {}, struct {
            fn f(_: void, a: Allocator, st: *const State) anyerror![]const Pending {
                var out: std.ArrayList(Pending) = .empty;
                for (try st.pendingPackets(a)) |ag| try out.append(a, .{ .agent = try a.dupe(u8, ag.id), .round = ag.gate.?.round });
                return out.items;
            }
        }.f);
        for (pending) |p| self.enqueue(p.agent, p.round, null);
        self.worker = try std.Thread.spawn(.{}, workerLoop, .{self});
    }

    /// Raises the stop flag: effects are dropped from then on, and a job in flight submits
    /// nothing (the next start's boot rule writes its packet again).
    pub fn requestStop(self: *ReviewPacker) void {
        const io = rt.io();
        self.stopping.store(true, .release);
        self.q_mutex.lockUncancelable(io);
        self.q_cond.broadcast(io);
        self.idle_cond.broadcast(io);
        self.q_mutex.unlock(io);
    }

    /// Raises the stop flag and joins the worker, which may be in a git call. Safe twice, and
    /// before start.
    pub fn stop(self: *ReviewPacker) void {
        self.requestStop();
        if (self.worker) |t| t.join();
        self.worker = null;
    }

    /// Tests: waits until every queued job ran.
    pub fn drain(self: *ReviewPacker) void {
        const io = rt.io();
        self.q_mutex.lockUncancelable(io);
        defer self.q_mutex.unlock(io);
        while ((self.queue.items.len > 0 or self.busy) and self.worker != null and !self.isStopping()) self.idle_cond.waitUncancelable(io, &self.q_mutex);
    }

    fn runEffect(ctx: ?*anyopaque, _: *Hub, effect: core.Effect) void {
        const self: *ReviewPacker = @ptrCast(@alignCast(ctx.?));
        const e = switch (effect) {
            .write_packet => |e| e,
            else => return,
        };
        if (self.isStopping()) return self.logger.write(.debug, "review: stopped; dropped {s} round {d}'s packet", .{ e.agent, e.round });
        self.enqueue(e.agent, e.round, e.verify);
    }

    /// Queues a copy, unless stopping.
    fn enqueue(self: *ReviewPacker, agent: []const u8, round: u32, verify_text: ?[]const u8) void {
        const job = self.newJob(agent, round, verify_text) catch return self.logger.write(.err, "review: out of memory queueing {s} round {d}'s packet", .{ agent, round });
        const io = rt.io();
        self.q_mutex.lockUncancelable(io);
        defer self.q_mutex.unlock(io);
        if (self.isStopping()) return job.free(self.gpa);
        self.queue.append(self.gpa, job) catch {
            job.free(self.gpa);
            return self.logger.write(.err, "review: out of memory queueing {s} round {d}'s packet", .{ agent, round });
        };
        self.q_cond.signal(io);
    }

    fn newJob(self: *ReviewPacker, agent: []const u8, round: u32, verify_text: ?[]const u8) !Job {
        const a = try self.gpa.dupe(u8, agent);
        errdefer self.gpa.free(a);
        const v: ?[]u8 = if (verify_text) |t| try self.gpa.dupe(u8, t) else null;
        return .{ .agent = a, .round = round, .verify = v };
    }

    fn workerLoop(self: *ReviewPacker) void {
        const io = rt.io();
        while (true) {
            self.q_mutex.lockUncancelable(io);
            while (self.queue.items.len == 0 and !self.isStopping()) self.q_cond.waitUncancelable(io, &self.q_mutex);
            if (self.isStopping()) {
                self.idle_cond.broadcast(io);
                self.q_mutex.unlock(io);
                return;
            }
            const job = self.queue.orderedRemove(0);
            self.busy = true;
            self.q_mutex.unlock(io);

            self.runJob(job);
            job.free(self.gpa);

            self.q_mutex.lockUncancelable(io);
            self.busy = false;
            if (self.queue.items.len == 0) self.idle_cond.broadcast(io);
            self.q_mutex.unlock(io);
        }
    }

    // ---- one packet -----------------------------------------------------------

    fn runJob(self: *ReviewPacker, job: Job) void {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const io = rt.io();
        if (self.isStopping()) return;

        const found = (self.find(a, job) catch |err| {
            return self.logger.write(.warn, "review: can't read {s} round {d} from the State, so its packet waits for the next start: {t}", .{ job.agent, job.round, err });
        }) orelse return self.logger.write(.info, "review: dropped {s} round {d}'s packet: it is no longer being packed", .{ job.agent, job.round });
        const engine = self.preflight.resolvedAeonEngine(a);
        var in = found.in;
        in.aeon_harness = engine.harness;
        in.same_model = if (engine.kind == .claude)
            found.author_kind == .claude
        else
            found.author_kind == .custom and std.mem.eql(u8, found.author_harness orelse "", engine.harness orelse "");
        // The switch first: with it off nothing of the folder's trust is read.
        // Non-Claude harnesses (e.g. agy) don't have Claude's trust prompt.
        in.author_dir = self.grant_author_folder and (engine.kind != .claude or self.preflight.claudeTrusts(a, in.cwd));

        var why: []const u8 = "";
        var failed: ?[]const u8 = null;
        var home: ?[]const u8 = null;
        var fingerprint: ?[]const u8 = null;
        // Taken before the packet: if the folder changes while packing, the packet is newer than the
        // fingerprint, so Horos's verdict finds the folder different and the review is set aside. Taken
        // after, the verdict would match a folder whose newest work he never saw.
        if (self.git.fingerprint(a, in.cwd, &why)) |fp| {
            if (self.pack(a, io, job, &in, found.verify_command, &why)) |_| {
                if (self.isStopping()) return self.stoppedNote(job);
                fingerprint = fp;
                self.checkHome(a, engine, &home, &failed);
            } else |err| failed = if (why.len > 0) why else @errorName(err);
        } else |err| {
            // A stop fails the fingerprint's git calls too: that is no failure to report.
            if (self.isStopping()) return self.stoppedNote(job);
            // Nothing is packed for a folder that can't be fingerprinted: the Archon reviews it himself.
            failed = std.fmt.allocPrint(a, "fingerprint: {s}", .{if (why.len > 0) why else @errorName(err)}) catch "fingerprint: out of memory";
        }
        if (self.isStopping()) return self.stoppedNote(job);

        const report: ?[]const u8 = if (failed) |f| reportText(a, f) catch "out of memory" else null;
        const res = self.hub.submit(a, .system, .{ .packet_written = .{ .agent = job.agent, .round = job.round, .aeon_home = home, .failed = report, .fingerprint = fingerprint, .author_dir = in.author_dir, .aeon_agent = engine.kind, .aeon_harness = engine.harness } }) catch |err| {
            return self.logger.write(.warn, "review: can't report {s} round {d}'s packet: {t}", .{ job.agent, job.round, err });
        };
        switch (res) {
            .accepted => if (report) |f|
                self.logger.write(.warn, "review: {s} round {d}'s packet failed: {s}", .{ job.agent, job.round, f })
            else
                self.logger.write(.info, "review: wrote {s} round {d}'s packet", .{ job.agent, job.round }),
            .refused => |no| self.logger.write(.warn, "review: the report on {s} round {d}'s packet was refused ({t}): {s}", .{ job.agent, job.round, no.code, no.message }),
        }
    }

    /// Horos's home, made and checked: home is its path, or failed says why not.
    fn checkHome(self: *ReviewPacker, a: Allocator, engine: preflight_mod.AeonEngine, home: *?[]const u8, failed: *?[]const u8) void {
        if (engine.kind == .custom) {
            const hcheck = self.preflight.checkCustomHarness(a, engine.harness) catch |err| {
                failed.* = @errorName(err);
                return;
            };
            if (hcheck) |refusal| {
                failed.* = refusal.message;
                return;
            }
        }
        const check = self.preflight.ensureAeonHomeFor(a, horos, engine.kind == .claude) catch |err| preflight_mod.HomeCheck{ .failed = @errorName(err) };
        switch (check) {
            // A path with its bytes changed would be a cwd that doesn't exist.
            .ok => |p| if (std.unicode.utf8ValidateSlice(p)) {
                home.* = p;
            } else {
                failed.* = std.fmt.allocPrint(a, "Horos's home {s} isn't a valid UTF-8 path, so Horos can't start there.", .{p}) catch "Horos's home isn't a valid UTF-8 path, so Horos can't start there.";
            },
            .failed => |text| failed.* = text,
            .untrusted => |p| failed.* = std.fmt.allocPrint(a, untrusted_msg, .{p}) catch "Claude Code hasn't trusted Horos's home yet, so Horos can't start.",
        }
    }

    /// The round's folder, verify.txt's text, then writeWhy.
    fn pack(self: *ReviewPacker, a: Allocator, io: std.Io, job: Job, in: *Input, verify_command: ?[]const u8, why: *[]const u8) !void {
        const dir = try verify.roundDir(a, self.shared, job.agent, job.round);
        in.verify = if (job.verify) |v| v else try bootVerify(a, io, dir, verify_command);
        try writeWhy(a, io, self.git, dir, in.*, why);
    }

    fn stoppedNote(self: *ReviewPacker, job: Job) void {
        self.logger.write(.info, "review: stopped; {s} round {d}'s packet is written again at the next start", .{ job.agent, job.round });
    }

    /// The job's Input, or null when its Familiar is no longer packing that round (the test
    /// core's packetWritten makes).
    fn find(self: *ReviewPacker, a: Allocator, job: Job) !?Found {
        const Q = struct { agent: []const u8, round: u32, offset: i16, dirs: recipe.Dirs };
        const q: Q = .{
            .agent = job.agent,
            .round = job.round,
            .offset = clock.resolveOffset(self.utc_offset_min),
            .dirs = .{ .data = std.fs.path.dirname(self.shared) orelse self.shared, .shared = self.shared },
        };
        return self.hub.query(?Found, a, q, struct {
            fn f(qq: Q, ar: Allocator, st: *const State) anyerror!?Found {
                const ag = st.get(qq.agent) orelse return null;
                const g = ag.gate orelse return null;
                if (ag.role != .familiar or ag.state != .in_review or g.review_step != .packing or g.round != qq.round) return null;
                const archon = st.get(ag.archon.?) orelse return null;
                return .{
                    .in = .{
                        .familiar_id = try ar.dupe(u8, ag.id),
                        .slug = try ar.dupe(u8, ag.name),
                        .archon_name = try ar.dupe(u8, archon.name),
                        .cwd = try ar.dupe(u8, ag.cwd),
                        .base = try ar.dupe(u8, g.base orelse ""),
                        .round = g.round,
                        .brief_path = try recipe.briefPath(ar, qq.dirs, ag.id),
                        .summary = try ar.dupe(u8, g.summary orelse ""),
                        .verify = "",
                        .history = if (g.round >= 2) try codex.renderAgent(ar, st, ag.id, qq.offset) else null,
                        .same_model = ag.kind == .claude,
                    },
                    .verify_command = if (g.verify) |v| try ar.dupe(u8, v) else null,
                    .author_kind = ag.kind,
                    .author_harness = if (ag.harness) |h| try ar.dupe(u8, h) else null,
                };
            }
        }.f);
    }

    fn isStopping(self: *const ReviewPacker) bool {
        return self.stopping.load(.acquire);
    }
};

/// A boot job's verify.txt, which no effect carried: core's text for a passed verify, with the
/// tail read back from dir\verify.log as the VerifyRunner reads it; "no verify command" without one.
fn bootVerify(a: Allocator, io: std.Io, dir: []const u8, command: ?[]const u8) ![]const u8 {
    const cmd = command orelse return "no verify command";
    const path = try std.fs.path.join(a, &.{ dir, "verify.log" });
    const text = logTail(a, io, path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => "(no output)",
    };
    return std.fmt.allocPrint(a, "Command: {s}\nExit code: 0\n\nLast lines of its output:\n{s}", .{ cmd, text });
}

/// verify.tail of the last verify.tail_bytes of the file.
fn logTail(a: Allocator, io: std.Io, path: []const u8) ![]const u8 {
    const f = try Dir.cwd().openFile(io, path, .{});
    defer f.close(io);
    const size = try f.length(io);
    const start = size -| verify.tail_bytes;
    const buf = try a.alloc(u8, @intCast(size - start));
    const n = try f.readPositionalAll(io, buf, start);
    return verify.tail(a, buf[0..n], start > 0);
}

/// packet_written.failed: s up to its first line break, with every byte that isn't valid UTF-8
/// as '?'. core logs it as it is, and it may hold git's stderr.
fn reportText(a: Allocator, s: []const u8) ![]const u8 {
    const line = s[0 .. std.mem.findAny(u8, s, "\r\n") orelse s.len];
    const out = try a.alloc(u8, line.len);
    var i: usize = 0;
    var o: usize = 0;
    while (i < line.len) {
        const n = std.unicode.utf8ByteSequenceLength(line[i]) catch 0;
        if (n > 0 and i + n <= line.len and std.unicode.utf8ValidateSlice(line[i .. i + n])) {
            @memcpy(out[o .. o + n], line[i .. i + n]);
            i += n;
            o += n;
        } else {
            out[o] = '?';
            i += 1;
            o += 1;
        }
    }
    return out[0..o];
}
