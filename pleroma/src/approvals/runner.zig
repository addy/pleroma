//! The approval runner. A run_approval effect queues its request for the worker thread, which
//! runs the action with gh or git (a comment's, review's or release's text goes to gh in a body
//! file under <data>/approvals/bodies/<seq>/, out of agents' reach, deleted after the run) and
//! reports it done, failed, or unknown when the command ran past its timeout (it may have
//! happened). The poller thread checks each pending, waiting or queued merge every poll_s: a
//! merged PR is done and a closed one cancelled; a new head or base goes back to the user; a
//! failed CI run is reported once per head; and once the conditions hold the PR is merged,
//! pinned to the approved head. Outcomes go to core as approval_progress commands. A repo's
//! pinned account acts through its own token, which reaches only that request's children, as
//! GH_TOKEN. Pushes and tags go out from Pleroma's own bare mirror, <data>/approvals/mirror,
//! never from the agent's repo. Requests the runner drops before they run (queued at stop, or
//! come while it is stopped) are recorded, so the next start fails them as never run instead of
//! asking the user whether they happened.

const std = @import("std");
const rt = @import("../rt.zig");
const paths = @import("../paths.zig");
const log = @import("../log.zig");
const core = @import("../core/core.zig");
const model = @import("../core/model.zig");
const state_mod = @import("../core/state.zig");
const hub_mod = @import("../server/hub.zig");
const store = @import("../server/store.zig");
const run = @import("../rex/run.zig");
const config = @import("config.zig");
const gh = @import("gh.zig");

const Allocator = std.mem.Allocator;
const Map = std.process.Environ.Map;
const Hub = hub_mod.Hub;
const Log = log.Log;
const Mutex = std.Io.Mutex;
const Condition = std.Io.Condition;
const MergeAction = @FieldType(gh.Action, "merge");

/// How long an action may run before it is stopped.
pub const action_timeout_ms = 120_000;
/// How long a read may run: a snapshot, a compare or a token.
pub const read_timeout_ms = 30_000;
/// The lines of a failed command's output its detail keeps.
pub const tail_lines = 20;
/// A detail's size limit, far under core's.
pub const max_detail_bytes = 4096;
/// The new commits a re-approval names one by one.
pub const max_commits = 20;
/// The file holding a request's text, in its folder under <data>/approvals/bodies.
pub const body_name = "body.txt";
/// The record of requests dropped before they ran, under <data>/approvals: one seq a line.
pub const unstarted_name = "unstarted";
/// How long a merge GitHub refused waits before it is tried again (its PR is still checked at
/// every pass, so a new head is put to the user at once).
pub const refused_retry_ms = 10 * 60 * 1000;

/// What gh or GitHub says when it refuses a merge and the PR stays open: behind, blocked or
/// conflicting ("is not mergeable"), a head or base that moved, a branch that is out of date, a
/// review (a code owner's too), a check or a conversation or review thread still to resolve.
/// "head branch is not up to date" is covered by "is not up to date". Matched ignoring case, on stderr only. Spike S4 is to confirm them.
const refusal_words = [_][]const u8{
    "not mergeable",
    "head branch was modified",
    "base branch was modified",
    "approving review",
    "required status check",
    "is not up to date",
    "branch is out-of-date",
    "review threads",
    "conversation",
    "code owner",
};
/// Sent once in place of a detail core refused.
const unreported_detail = "(the details couldn't be reported)";

/// A request as the runner needs it, copied out of the State.
const Req = struct {
    seq: u64,
    kind: model.ApprovalKind,
    status: model.ApprovalStatus,
    repo: []const u8,
    action: []const u8,
    login: ?[]const u8,
    head: ?[]const u8,
    conditions: []const model.Condition,
    ci_mailed_head: ?[]const u8,
    /// The base approved last when the PR's base changed since it was filed; else the action's.
    base: ?[]const u8,

    fn of(a: Allocator, r: *const state_mod.Request) !Req {
        return .{
            .seq = r.seq,
            .kind = r.kind,
            .status = r.status,
            .repo = try a.dupe(u8, r.repo),
            .action = try a.dupe(u8, r.action),
            .login = try dupeOpt(a, r.login),
            .head = try dupeOpt(a, r.head),
            .conditions = try a.dupe(model.Condition, r.conditions),
            .ci_mailed_head = try dupeOpt(a, r.ci_mailed_head),
            .base = try dupeOpt(a, r.base),
        };
    }
};

/// A move to report. head goes only with pending (the new head) and with a failed CI run (the
/// approved head), base only with pending (the PR's new base): core refuses them with any other
/// move.
const Move = struct { to: model.ApprovalStatus, detail: ?[]const u8 = null, head: ?[]const u8 = null, base: ?[]const u8 = null };

/// How a request's children reach GitHub. active: as gh's active account. account: as the
/// pinned account, with this environment (serve's plus the account's GH_TOKEN). refused: not
/// at all, and the request fails with the reason. unavailable: not now (no token could be
/// had), with the reason.
const Pin = union(enum) {
    active,
    account: *Map,
    refused: []const u8,
    unavailable: []const u8,

    /// Zeroes the token once the request's children are done.
    fn forget(self: Pin) void {
        if (self == .account) forgetToken(self.account);
    }
};

/// An environment in which gh acts as account, or why there is none.
pub const AccountEnv = union(enum) { env: *Map, failed: []const u8 };

/// base's environment with account's token as GH_TOKEN, from gh auth token --user (spike S6), for
/// the children that must act as account; the copy of the token in gh's output is zeroed, and
/// forgetToken zeroes the environment's once those children are done. failed: why not (gh has no
/// token for the account, or can't run). The runner and serve's preflight both use it.
pub fn accountEnv(a: Allocator, runner: run.Runner, gh_exe: []const u8, base: *const Map, account: []const u8, timeout_ms: u32) AccountEnv {
    const res = runner.run(a, &.{ gh_exe, "auth", "token", "--user", account }, null, timeout_ms) catch |err|
        return .{ .failed = fmtOr(a, "can't get @{s}'s token: {s}", .{ account, errText(a, "gh", err, timeout_ms) }, "can't get the pinned account's token") };
    // The output's copy of the token goes too, whatever happens below.
    defer std.crypto.secureZero(u8, @constCast(res.stdout));
    const token = std.mem.trim(u8, res.stdout, &std.ascii.whitespace);
    if (res.code != 0 or !validToken(token))
        return .{ .failed = fmtOr(a, "gh has no token for @{s}: {s}", .{ account, firstLine(tailOf(a, res.stderr)) }, "gh has no token for the pinned account") };
    const env = a.create(Map) catch return .{ .failed = "out of memory" };
    env.* = base.clone(a) catch return .{ .failed = "out of memory" };
    env.put("GH_TOKEN", token) catch return .{ .failed = "out of memory" };
    return .{ .env = env };
}

/// Zeroes the GH_TOKEN accountEnv put in env.
pub fn forgetToken(env: *Map) void {
    if (env.getPtr("GH_TOKEN")) |v| std.crypto.secureZero(u8, @constCast(v.*));
}

/// The head GitHub last refused to merge for a request, and when (the hub's clock, in ms): the
/// Archon hears GitHub's reason once per head, and the merge is retried every refused_retry_ms.
const RefusedHead = struct {
    buf: [64]u8 = undefined,
    len: usize = 0,
    at: i64 = 0,

    fn init(head: []const u8, at: i64) RefusedHead {
        var r: RefusedHead = .{ .at = at };
        r.len = @min(head.len, r.buf.len);
        @memcpy(r.buf[0..r.len], head[0..r.len]);
        return r;
    }

    fn is(self: *const RefusedHead, head: []const u8) bool {
        return std.ascii.eqlIgnoreCase(self.buf[0..self.len], head);
    }
};

const Phase = enum(u8) { idle, open, closing };

/// Runs approval requests and polls approved merges. Initialise in place. It starts idle:
/// run_approval is dropped until start, whose boot rule settles what was left running.
pub const ApprovalRunner = struct {
    gpa: Allocator,
    hub: *Hub,
    runner: run.Runner,
    logger: Log,
    /// Holds env, data, shared, gh and git.
    arena_state: std.heap.ArenaAllocator,
    /// serve's environment: a pinned account's children get a copy with GH_TOKEN added.
    env: Map,
    data: []const u8,
    shared: []const u8,
    gh: []const u8,
    git: []const u8,
    /// Guards queue, refused and phase changes.
    mutex: Mutex = .init,
    /// Signalled when a request is queued or stop begins.
    cond: Condition = .init,
    /// The requests for the worker, oldest first.
    queue: std.ArrayList(u64) = .empty,
    /// The head GitHub last refused, per waiting merge. Kept in memory only: a restart costs at
    /// most one more mail.
    refused: std.AutoArrayHashMapUnmanaged(u64, RefusedHead) = .empty,
    /// idle: made or stopped, so run_approval is dropped. open: started. closing: stop has begun.
    phase: std.atomic.Value(Phase) = .init(.idle),
    /// One pass at a time: the poller's or a test's.
    poll_mutex: Mutex = .init,
    worker: ?std.Thread = null,
    poller: ?std.Thread = null,
    /// How often the poller looks for a stop while it waits.
    slice_ms: u32 = 100,
    /// How many of the mirror's push refs (gh.push_refs) are kept, newest first: enough for
    /// later fetches to send haves, few enough to keep the mirror bounded. Tests set it lower.
    keep_push_refs: usize = 5,

    /// Stores hub and copies the rest, so it can be made before the server starts. Finds gh and
    /// git but runs nothing.
    pub fn init(self: *ApprovalRunner, gpa: Allocator, hub: *Hub, runner: run.Runner, env: *const Map, data: []const u8, shared: []const u8, logger: Log) !void {
        self.* = .{
            .gpa = gpa,
            .hub = hub,
            .runner = runner,
            .logger = logger,
            .arena_state = .init(gpa),
            .env = undefined,
            .data = undefined,
            .shared = undefined,
            .gh = undefined,
            .git = undefined,
        };
        errdefer self.arena_state.deinit();
        const a = self.arena_state.allocator();
        const io = rt.io();
        self.env = try env.clone(a);
        self.data = try a.dupe(u8, data);
        self.shared = try a.dupe(u8, shared);
        self.gh = try paths.ghPath(a, io, env);
        self.git = try paths.gitPath(a, io, env);
    }

    /// Stops, then frees everything. Call it after the hub has stopped.
    pub fn deinit(self: *ApprovalRunner) void {
        self.stop();
        self.queue.deinit(self.gpa);
        self.refused.deinit(self.gpa);
        self.arena_state.deinit();
    }

    /// Runs on the Hub worker, which it never blocks: run_approval only queues the request.
    pub fn sink(self: *ApprovalRunner) hub_mod.Sink {
        return .{ .ctx = self, .run = runEffect };
    }

    /// The boot rule, then the worker and the poller. Every request left running when serve
    /// stopped is settled before any run_approval is taken, so none is both settled and run: a
    /// merge GitHub shows merged is done, any other merge waits on its conditions again, one the
    /// runner recorded as dropped before it ran is failed, and anything else is unknown (core asks
    /// the user to check, as it may have happened). Call it once the hub runs.
    pub fn start(self: *ApprovalRunner) !void {
        self.settleRunning();
        const io = rt.io();
        self.mutex.lockUncancelable(io);
        self.phase.store(.open, .release);
        self.mutex.unlock(io);
        errdefer self.stop();
        self.worker = try std.Thread.spawn(.{}, workLoop, .{self});
        self.poller = try std.Thread.spawn(.{}, pollLoop, .{self});
    }

    /// Stops taking run_approval and joins the threads, each once its current action ends (at
    /// most action_timeout_ms). Requests still queued never started: they stay running and are
    /// recorded as such, for the next start to fail them as never run. Safe twice, and before
    /// start.
    pub fn stop(self: *ApprovalRunner) void {
        const io = rt.io();
        self.mutex.lockUncancelable(io);
        if (self.phase.load(.acquire) == .open) self.phase.store(.closing, .release);
        self.cond.broadcast(io);
        self.mutex.unlock(io);
        if (self.worker) |t| t.join();
        self.worker = null;
        if (self.poller) |t| t.join();
        self.poller = null;
        self.mutex.lockUncancelable(io);
        self.noteUnstarted(self.queue.items);
        self.queue.clearRetainingCapacity();
        self.phase.store(.idle, .release);
        self.mutex.unlock(io);
    }

    /// One pass over the waiting and queued merges, oldest first (see pollMerge). The poller
    /// runs it every poll_s; public for tests.
    pub fn pollOnce(self: *ApprovalRunner) void {
        const io = rt.io();
        self.poll_mutex.lockUncancelable(io);
        defer self.poll_mutex.unlock(io);
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const merges = self.hub.query([]const Req, a, {}, polledMerges) catch |err| {
            self.logger.write(.warn, "approvals: can't list the merges to check: {t}", .{err});
            return;
        };
        self.forgetRefusals(merges);
        if (merges.len == 0) return;
        const cfg = config.load(a, io, self.data);
        for (merges) |req| {
            if (self.phase.load(.acquire) == .closing) return;
            self.pollMerge(a, cfg, req);
        }
    }

    // ---- the worker ------------------------------------------------------------------

    fn runEffect(ctx: ?*anyopaque, _: *Hub, effect: core.Effect) void {
        const self: *ApprovalRunner = @ptrCast(@alignCast(ctx.?));
        switch (effect) {
            .run_approval => |e| self.enqueue(e.request),
            else => {},
        }
    }

    fn enqueue(self: *ApprovalRunner, seq: u64) void {
        const io = rt.io();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.phase.load(.acquire) != .open) {
            self.logger.write(.info, "approvals: request {d} came while the runner is stopped; the next start settles it", .{seq});
            self.noteUnstarted(&.{seq});
            return;
        }
        self.queue.append(self.gpa, seq) catch {
            self.logger.write(.err, "approvals: can't queue request {d}: out of memory; it stays running until the next start", .{seq});
            return;
        };
        self.cond.signal(io);
    }

    fn workLoop(self: *ApprovalRunner) void {
        const io = rt.io();
        while (true) {
            self.mutex.lockUncancelable(io);
            while (self.queue.items.len == 0 and self.phase.load(.acquire) == .open) self.cond.waitUncancelable(io, &self.mutex);
            if (self.phase.load(.acquire) != .open) {
                self.mutex.unlock(io);
                return;
            }
            const seq = self.queue.orderedRemove(0);
            self.mutex.unlock(io);
            self.runQueued(seq);
        }
    }

    /// Runs a queued request, if it is still running.
    fn runQueued(self: *ApprovalRunner, seq: u64) void {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const found = self.hub.query(?Req, a, seq, findRequest) catch |err| {
            self.logger.write(.warn, "approvals: can't read request {d}, so it isn't run: {t}", .{ seq, err });
            return;
        };
        const req = found orelse return self.logger.write(.warn, "approvals: there is no request {d} to run", .{seq});
        if (req.status != .running) return self.logger.write(.info, "approvals: request {d} is {t}, so it isn't run", .{ seq, req.status });
        const cfg = config.load(a, rt.io(), self.data);
        const pin = self.pinFor(a, cfg, req);
        defer pin.forget();
        const move: Move = switch (pin) {
            .refused, .unavailable => |why| .{ .to = .failed, .detail = why },
            else => self.execute(a, req, pin),
        };
        self.report(a, seq, move);
    }

    /// Runs req's action. done: its detail is the URL gh printed. failed: the end of the
    /// command's output. A merge goes as merge() says, a push or a tag as pushOut() says.
    fn execute(self: *ApprovalRunner, a: Allocator, req: Req, pin: Pin) Move {
        const action = gh.parseAction(a, req.action) catch return .{ .to = .failed, .detail = "the request's action can't be read" };
        if (action == .merge) return self.merge(a, req, pin, action.merge);
        if (action == .push or action == .tag) return self.pushOut(a, req, pin, action);
        // The body file goes whatever happens, once gh is done with it.
        defer self.dropBody(a, req.seq, action);
        const body = self.bodyFile(a, req.seq, action) catch |err|
            return .{ .to = .failed, .detail = fmtOr(a, "can't write the text to its file: {t}", .{err}, "can't write the text to its file") };
        const argv = gh.runArgv(a, self.gh, self.git, null, action, req.head, body) catch |err|
            return .{ .to = .failed, .detail = fmtOr(a, "the action can't be run: {t}", .{err}, "the action can't be run") };
        const res = self.call(a, pin, argv, action_timeout_ms) catch |err| return outcomeOf(a, "gh", err);
        if (res.code != 0) return .{ .to = .failed, .detail = failText(a, res) };
        return .{ .to = .done, .detail = urlIn(a, res.stdout) orelse pageOf(a, action) };
    }

    /// A push or a tag, from Pleroma's bare mirror, never from the agent's repo, whose config
    /// could send it elsewhere (see gh.Action). The commit, or the tag, is fetched into the
    /// mirror from the agent repo's git dir (found from its cwd, so a subfolder or a linked
    /// worktree works); a tag must still point at the commit the request recorded ("the tag
    /// moved since approval" otherwise); then the push goes to the url preflight stored, and
    /// the mirror's old push refs are dropped. done: its detail is the commit pushed.
    fn pushOut(self: *ApprovalRunner, a: Allocator, req: Req, pin: Pin, action: gh.Action) Move {
        const commit: ?[]const u8 = switch (action) {
            .push => |p| p.sha orelse req.head,
            else => req.head,
        };
        const sha = commit orelse return .{ .to = .failed, .detail = "the request records no commit to push" };
        const cwd = switch (action) {
            .push => |p| p.cwd,
            .tag => |t| t.cwd,
            else => unreachable,
        };
        if (!std.fs.path.isAbsolute(cwd)) return .{ .to = .failed, .detail = "the request's folder isn't an absolute path" };
        const found = self.runner.run(a, &.{ self.git, "-C", cwd, "rev-parse", "--absolute-git-dir" }, null, read_timeout_ms) catch |err|
            return .{ .to = .failed, .detail = errText(a, "git", err, read_timeout_ms) };
        if (found.code != 0) return .{ .to = .failed, .detail = fmtOr(a, "can't find the git repo at {s}: {s}", .{ cwd, failText(a, found) }, "can't find the agent's git repo") };
        const source = std.mem.trim(u8, found.stdout, &std.ascii.whitespace);
        const dir = switch (self.mirror(a)) {
            .ok => |d| d,
            .failed => |why| return .{ .to = .failed, .detail = why },
        };
        const git_dir = gh.gitDirArg(a, dir) catch return .{ .to = .failed, .detail = "out of memory" };
        const fetch = (gh.fetchArgv(a, self.git, dir, source, action, req.head, req.seq) catch |err|
            return .{ .to = .failed, .detail = fmtOr(a, "the action can't be run: {t}", .{err}, "the action can't be run") }).?;
        const got = self.runner.run(a, fetch, null, action_timeout_ms) catch |err| return .{ .to = .failed, .detail = errText(a, "git", err, action_timeout_ms) };
        if (got.code != 0) return .{ .to = .failed, .detail = fmtOr(a, "can't take it from the agent's repo: {s}", .{failText(a, got)}, "can't take it from the agent's repo") };
        // Whatever happens next, the mirror keeps only its newest push refs, and no tags.
        defer if (action == .push) self.pruneRefs(a, git_dir, gh.push_refs, self.keep_push_refs) else self.pruneRefs(a, git_dir, "refs/tags/", 0);
        if (action == .tag) {
            const ref = std.fmt.allocPrint(a, "refs/tags/{s}^{{commit}}", .{action.tag.tag}) catch return .{ .to = .failed, .detail = "out of memory" };
            const peel = self.runner.run(a, &.{ self.git, git_dir, "rev-parse", ref }, null, read_timeout_ms) catch |err|
                return .{ .to = .failed, .detail = errText(a, "git", err, read_timeout_ms) };
            const at = std.mem.trim(u8, peel.stdout, &std.ascii.whitespace);
            if (peel.code != 0 or !std.ascii.startsWithIgnoreCase(at, sha)) {
                self.logger.write(.warn, "approvals: request {d}: tag {s} is at '{s}' now, not {s}", .{ req.seq, action.tag.tag, short(at), short(sha) });
                return .{ .to = .failed, .detail = "the tag moved since approval" };
            }
        }
        const argv = gh.runArgv(a, self.gh, self.git, dir, action, req.head, null) catch |err|
            return .{ .to = .failed, .detail = fmtOr(a, "the action can't be run: {t}", .{err}, "the action can't be run") };
        const res = self.call(a, pin, argv, action_timeout_ms) catch |err| return outcomeOf(a, "git", err);
        if (res.code != 0) return .{ .to = .failed, .detail = failText(a, res) };
        return .{ .to = .done, .detail = sha };
    }

    /// Drops the mirror's refs under prefix but the newest keep, by the request seq that ends a
    /// push ref's name (tags go with keep 0), in one update-ref. A failure is only logged: the
    /// next push tries again.
    fn pruneRefs(self: *ApprovalRunner, a: Allocator, git_dir: []const u8, prefix: []const u8, keep: usize) void {
        const listed = self.runner.run(a, &.{ self.git, git_dir, "for-each-ref", "--format=%(refname)", prefix }, null, read_timeout_ms) catch |err| {
            self.logger.write(.warn, "approvals: can't list the push mirror's {s} refs: {t}", .{ prefix, err });
            return;
        };
        if (listed.code != 0) return self.logger.write(.warn, "approvals: can't list the push mirror's {s} refs: {s}", .{ prefix, failText(a, listed) });
        const Ref = struct {
            name: []const u8,
            seq: u64,
            fn newer(_: void, x: @This(), y: @This()) bool {
                return x.seq > y.seq;
            }
        };
        var refs: std.ArrayList(Ref) = .empty;
        var lines = std.mem.tokenizeAny(u8, listed.stdout, "\r\n");
        while (lines.next()) |line| {
            if (!std.mem.startsWith(u8, line, prefix)) continue;
            refs.append(a, .{ .name = line, .seq = std.fmt.parseInt(u64, line[prefix.len..], 10) catch 0 }) catch return;
        }
        if (refs.items.len <= keep) return;
        std.mem.sort(Ref, refs.items, {}, Ref.newer);
        var script: std.ArrayList(u8) = .empty;
        for (refs.items[keep..]) |r| script.print(a, "delete {s}\n", .{r.name}) catch return;
        const dropped = self.runner.run(a, &.{ self.git, git_dir, "update-ref", "--stdin" }, script.items, read_timeout_ms) catch |err| {
            self.logger.write(.warn, "approvals: can't drop the push mirror's old {s} refs: {t}", .{ prefix, err });
            return;
        };
        if (dropped.code != 0) self.logger.write(.warn, "approvals: can't drop the push mirror's old {s} refs: {s}", .{ prefix, failText(a, dropped) });
    }

    const Mirror = union(enum) { ok: []const u8, failed: []const u8 };

    /// <data>/approvals/mirror, the bare repo pushes go out from: made at first use, and made
    /// again when it is missing or isn't a bare repo any more. Its own config is git init's, so
    /// only the user's global and system git config apply to a push from it.
    fn mirror(self: *ApprovalRunner, a: Allocator) Mirror {
        const oom: Mirror = .{ .failed = "out of memory" };
        const dir = std.fs.path.join(a, &.{ self.data, "approvals", "mirror" }) catch return oom;
        const git_dir = std.fmt.allocPrint(a, "--git-dir={s}", .{dir}) catch return oom;
        const probe = self.runner.run(a, &.{ self.git, git_dir, "rev-parse", "--is-bare-repository" }, null, read_timeout_ms) catch |err|
            return .{ .failed = errText(a, "git", err, read_timeout_ms) };
        if (probe.code == 0 and std.mem.eql(u8, std.mem.trim(u8, probe.stdout, &std.ascii.whitespace), "true")) return .{ .ok = dir };
        // Missing or broken: start again.
        std.Io.Dir.cwd().deleteTree(rt.io(), dir) catch |err|
            self.logger.write(.warn, "approvals: can't clear the push mirror {s}: {t}", .{ dir, err });
        const made = self.runner.run(a, &.{ self.git, "init", "--bare", "--quiet", dir }, null, read_timeout_ms) catch |err|
            return .{ .failed = errText(a, "git", err, read_timeout_ms) };
        if (made.code != 0) return .{ .failed = fmtOr(a, "can't make Pleroma's push mirror {s}: {s}", .{ dir, failText(a, made) }, "can't make Pleroma's push mirror") };
        self.logger.write(.info, "approvals: made the push mirror {s}", .{dir});
        return .{ .ok = dir };
    }

    /// Writes the text an action posts to <data>/approvals/bodies/<seq>/body.txt, atomically and
    /// 0600 where the OS has modes, and gives its path; null for an action with no text. Not in
    /// shared, which agents can write: what gh posts is the approved bytes.
    fn bodyFile(self: *ApprovalRunner, a: Allocator, seq: u64, action: gh.Action) !?[]const u8 {
        const bytes = bodyOf(action) orelse return null;
        const io = rt.io();
        const dir_path = try self.bodyDir(a, seq);
        var dir = try std.Io.Dir.cwd().createDirPathOpen(io, dir_path, .{});
        defer dir.close(io);
        try store.writeAtomicMode(io, dir, body_name, bytes, 0o600);
        return try std.fs.path.join(a, &.{ dir_path, body_name });
    }

    fn bodyDir(self: *ApprovalRunner, a: Allocator, seq: u64) ![]const u8 {
        return std.fs.path.join(a, &.{ self.data, "approvals", "bodies", try std.fmt.allocPrint(a, "{d}", .{seq}) });
    }

    /// Deletes a request's body folder after its run; a failure is only logged.
    fn dropBody(self: *ApprovalRunner, a: Allocator, seq: u64, action: gh.Action) void {
        if (bodyOf(action) == null) return;
        const dir_path = self.bodyDir(a, seq) catch return;
        std.Io.Dir.cwd().deleteTree(rt.io(), dir_path) catch |err|
            self.logger.write(.warn, "approvals: can't delete request {d}'s body file in {s}: {t}", .{ seq, dir_path, err });
    }

    /// Adds seqs to <data>/approvals/unstarted, the requests dropped before they ran. Called
    /// with the mutex held, so stop and enqueue never write it at once. A failure is logged: those
    /// requests are then unknown at the next start, the safe side.
    fn noteUnstarted(self: *ApprovalRunner, seqs: []const u64) void {
        if (seqs.len == 0) return;
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const write = struct {
            fn run(r: *ApprovalRunner, ar: Allocator, list: []const u64) !void {
                const dir_path = try std.fs.path.join(ar, &.{ r.data, "approvals" });
                var dir = try std.Io.Dir.cwd().createDirPathOpen(rt.io(), dir_path, .{});
                defer dir.close(rt.io());
                var text: std.ArrayList(u8) = .empty;
                const old: []const u8 = dir.readFileAlloc(rt.io(), unstarted_name, ar, .limited(1 << 20)) catch |err| switch (err) {
                    error.FileNotFound => "",
                    else => return err,
                };
                try text.appendSlice(ar, old);
                for (list) |seq| try text.print(ar, "{d}\n", .{seq});
                try store.writeAtomic(rt.io(), dir, unstarted_name, text.items);
            }
        }.run;
        write(self, a, seqs) catch |err|
            self.logger.write(.warn, "approvals: can't record {d} request(s) as never run: {t}; the next start treats them as unknown", .{ seqs.len, err });
    }

    /// The requests recorded as dropped before they ran (clearUnstarted drops the record). Empty
    /// when there is none or it can't be read (they are then unknown, the safe side).
    fn takeUnstarted(self: *ApprovalRunner, a: Allocator) []const u64 {
        const path = std.fs.path.join(a, &.{ self.data, "approvals", unstarted_name }) catch return &.{};
        const text = std.Io.Dir.cwd().readFileAlloc(rt.io(), path, a, .limited(1 << 20)) catch |err| {
            if (err != error.FileNotFound) self.logger.write(.warn, "approvals: can't read {s}: {t}", .{ path, err });
            return &.{};
        };
        var out: std.ArrayList(u64) = .empty;
        var it = std.mem.tokenizeAny(u8, text, " \r\n");
        while (it.next()) |word| {
            const seq = std.fmt.parseInt(u64, word, 10) catch continue;
            out.append(a, seq) catch break;
        }
        return out.items;
    }

    fn clearUnstarted(self: *ApprovalRunner, a: Allocator) void {
        const path = std.fs.path.join(a, &.{ self.data, "approvals", unstarted_name }) catch return;
        std.Io.Dir.cwd().deleteFile(rt.io(), path) catch |err| switch (err) {
            error.FileNotFound => {},
            else => self.logger.write(.warn, "approvals: can't delete {s}: {t}", .{ path, err }),
        };
    }

    /// Merges pinned to the approved head. When gh says it went through, a fresh snapshot
    /// decides, never gh's wording, which differs without a TTY: merged is done, open is queued
    /// (in GitHub's merge queue, or already there), closed is failed, and a snapshot that can't
    /// be had is queued too, for the poller to follow. waiting: GitHub refused it (on stderr)
    /// and the PR stays open, or gh timed out on a PR still open; a refused merge is tried again
    /// after refused_retry_ms, and GitHub's reason goes with the move (so core mails it) only
    /// for the first refusal of a head. failed: anything else. After an error a fresh snapshot
    /// decides first too: a PR that merged anyway is done.
    fn merge(self: *ApprovalRunner, a: Allocator, req: Req, pin: Pin, m: MergeAction) Move {
        const head = req.head orelse return .{ .to = .failed, .detail = "the request has no approved head to merge" };
        const argv = gh.runArgv(a, self.gh, self.git, null, .{ .merge = m }, head, null) catch |err|
            return .{ .to = .failed, .detail = fmtOr(a, "the merge can't be run: {t}", .{err}, "the merge can't be run") };
        var why: []const u8 = undefined;
        var refused = false;
        var timed_out = false;
        if (self.call(a, pin, argv, action_timeout_ms)) |res| {
            if (res.code == 0) return self.afterMerge(a, req, pin, m, saysAlreadyMerged(res.stderr));
            why = failText(a, res);
            refused = saysRefused(res.stderr);
        } else |err| {
            why = errText(a, "gh", err, action_timeout_ms);
            timed_out = err == error.Timeout;
        }
        switch (self.snapshot(a, pin, req.repo, m.pr)) {
            .ok => |s| {
                if (s.state == .merged) return .{ .to = .done, .detail = s.head };
                if (s.state == .open and refused) return .{ .to = .waiting, .detail = self.refusal(req.seq, head, why) };
                if (s.state == .open and timed_out) {
                    self.logger.write(.warn, "approvals: request {d}: {s}; it waits and is checked again", .{ req.seq, why });
                    return .{ .to = .waiting };
                }
            },
            .failed => |e| {
                self.logger.write(.warn, "approvals: can't check {s}#{d} after its merge failed (request {d}): {s}", .{ req.repo, m.pr, req.seq, e });
                if (refused) return .{ .to = .waiting, .detail = self.refusal(req.seq, head, why) };
                if (timed_out) return .{ .to = .waiting };
            },
        }
        return .{ .to = .failed, .detail = why };
    }

    /// Where a merge gh ran without an error goes, by a fresh snapshot (see merge). done's
    /// detail is the head merged: the snapshot has no merge commit. gh also exits 0 for a PR
    /// that was already merged (spike S4), so this call didn't merge it: unconfirmed, from gh's
    /// stderr. That one is done with mergedUnconfirmed's detail, and an open or unreadable PR
    /// waits, so the poller's next snapshot decides it the same way.
    fn afterMerge(self: *ApprovalRunner, a: Allocator, req: Req, pin: Pin, m: MergeAction, unconfirmed: bool) Move {
        return switch (self.snapshot(a, pin, req.repo, m.pr)) {
            .ok => |s| switch (s.state) {
                .merged => .{ .to = .done, .detail = if (unconfirmed) mergedUnconfirmed(a, req.head, s.head) else s.head },
                .open => if (unconfirmed) .{ .to = .waiting } else .{ .to = .queued },
                .closed => .{ .to = .failed, .detail = "GitHub closed the PR without merging" },
            },
            .failed => |why| blk: {
                const as: []const u8 = if (unconfirmed) "waiting (gh says it was already merged)" else "queued";
                self.logger.write(.warn, "approvals: can't check {s}#{d} after gh merged it (request {d}), so it is followed as {s}: {s}", .{ req.repo, m.pr, req.seq, as, why });
                break :blk if (unconfirmed) .{ .to = .waiting } else .{ .to = .queued };
            },
        };
    }

    // ---- the poller ------------------------------------------------------------------

    fn pollLoop(self: *ApprovalRunner) void {
        while (self.pause()) self.pollOnce();
    }

    /// Waits poll_s (read from config.json each time) in slices, so a stop is quick. false once
    /// stop has begun.
    fn pause(self: *ApprovalRunner) bool {
        const io = rt.io();
        const poll_s = blk: {
            var arena_state = std.heap.ArenaAllocator.init(self.gpa);
            defer arena_state.deinit();
            break :blk config.load(arena_state.allocator(), io, self.data).poll_s;
        };
        var waited: u64 = 0;
        while (waited < @as(u64, poll_s) * 1000) : (waited += self.slice_ms) {
            if (self.phase.load(.acquire) != .open) return false;
            io.sleep(.fromMilliseconds(self.slice_ms), .awake) catch {};
        }
        return self.phase.load(.acquire) == .open;
    }

    /// One pending, waiting or queued merge. Merged: done (a pending one as merged on GitHub
    /// while the user was asked, a waiting one as a merge Pleroma didn't confirm it ran); closed:
    /// cancelled (a pending one's ask closes; it is otherwise left to
    /// the user). A new head or base: a queued merge waits again
    /// (a push takes a PR out of the queue) and a waiting one goes back to the user with what
    /// changed (the new commits, the old and new base). A queued merge otherwise stays. A waiting
    /// one whose conditions don't hold reports a failed CI run once per head; once they hold it
    /// is merged, and a merge GitHub refused is tried again every refused_retry_ms until it
    /// takes it. A snapshot or a token that can't be had now is tried again at the next pass.
    fn pollMerge(self: *ApprovalRunner, a: Allocator, cfg: config.Config, req: Req) void {
        const m = mergeOf(a, req) orelse return self.logger.write(.warn, "approvals: request {d}'s action can't be read as a merge", .{req.seq});
        const pin = self.pinFor(a, cfg, req);
        defer pin.forget();
        switch (pin) {
            .refused => |why| return self.failWaiting(a, req, why),
            .unavailable => |why| return self.logger.write(.warn, "approvals: request {d} isn't checked this time: {s}", .{ req.seq, why }),
            else => {},
        }
        const snap = switch (self.snapshot(a, pin, req.repo, m.pr)) {
            .ok => |s| s,
            .failed => |why| return self.logger.write(.warn, "approvals: can't check {s}#{d} (request {d}): {s}", .{ req.repo, m.pr, req.seq, why }),
        };
        switch (snap.state) {
            // Pleroma merges only from running. A waiting merge found merged was merged by
            // someone else, or by a merge of Pleroma's whose gh call timed out, or that was left
            // running at a crash; the same login may have done either, so the detail says only
            // that Pleroma didn't confirm it. A queued one is GitHub's merge queue finishing
            // Pleroma's.
            .merged => return self.report(a, req.seq, .{ .to = .done, .detail = switch (req.status) {
                .pending => fmtOr(a, "merged on GitHub, not by Pleroma, while the user was asked (head {s})", .{short(snap.head)}, "merged on GitHub, not by Pleroma, while the user was asked"),
                .waiting => mergedUnconfirmed(a, req.head, snap.head),
                else => snap.head,
            } }),
            .closed => return self.report(a, req.seq, .{ .to = .cancelled, .detail = "the pull request was closed" }),
            .open => {},
        }
        // The user decides a pending one: any change is in front of them already.
        if (req.status == .pending) return;
        const approved = req.head orelse "";
        // The base is pinned as the head is (an older request has none to compare).
        const approved_base = req.base orelse m.base;
        const base_moved = if (approved_base) |b| snap.base.len > 0 and !std.mem.eql(u8, snap.base, b) else false;
        const base_change = if (base_moved) fmtOr(a, "the PR's base changed from {s} to {s}", .{ approved_base.?, snap.base }, "the PR's base changed") else "";
        const new_base: ?[]const u8 = if (base_moved) snap.base else null;
        if (!std.ascii.eqlIgnoreCase(snap.head, approved)) {
            if (req.status == .queued) return self.report(a, req.seq, .{ .to = .waiting, .detail = "New commits took it out of the merge queue." });
            if (!isCommitId(snap.head)) return self.logger.write(.warn, "approvals: {s}#{d}'s head isn't a commit id (request {d})", .{ req.repo, m.pr, req.seq });
            const commits = self.newCommits(a, pin, req.repo, approved, snap.head);
            const detail = if (base_moved) fmtOr(a, "{s}.\n{s}", .{ base_change, commits }, commits) else commits;
            return self.report(a, req.seq, .{ .to = .pending, .detail = detail, .head = snap.head, .base = new_base });
        }
        if (base_moved) {
            if (req.status == .queued) return self.report(a, req.seq, .{ .to = .waiting, .detail = fmtOr(a, "{s}.", .{base_change}, base_change) });
            return self.report(a, req.seq, .{ .to = .pending, .detail = base_change, .head = req.head, .base = new_base });
        }
        if (req.status == .queued) return;
        const ignore = (config.resolve(a, cfg, req.repo) catch return self.logger.write(.warn, "approvals: out of memory resolving {s}'s rule (request {d})", .{ req.repo, req.seq })).ignore_checks;
        const eval = gh.evaluate(a, snap, req.conditions, ignore) catch |err|
            return self.logger.write(.warn, "approvals: can't judge {s}#{d}'s conditions (request {d}): {t}", .{ req.repo, m.pr, req.seq, err });
        if (!eval.met) {
            const mailed = req.ci_mailed_head orelse "";
            if (eval.ci_failed and !std.ascii.eqlIgnoreCase(mailed, approved)) self.report(a, req.seq, .{ .to = .waiting, .detail = "ci_failed", .head = req.head });
            return;
        }
        if (self.refusedLately(req.seq, snap.head)) return;
        if (!self.begin(a, req.seq)) return;
        self.report(a, req.seq, self.merge(a, req, pin, m));
    }

    /// A waiting merge that can't run as its rule says fails: running, then failed with why. A
    /// queued one can't fail (GitHub has it), nor a pending one (the user hasn't decided), so
    /// either is only logged.
    fn failWaiting(self: *ApprovalRunner, a: Allocator, req: Req, why: []const u8) void {
        if (req.status != .waiting) return self.logger.write(.warn, "approvals: request {d} is {t}, but {s}", .{ req.seq, req.status, why });
        if (self.begin(a, req.seq)) self.report(a, req.seq, .{ .to = .failed, .detail = why });
    }

    /// The new commits for a re-approval: a "<sha7> <subject>" line each (at most max_commits,
    /// then how many more), then "+a −d in f files", from gh's compare of old...new. A compare
    /// that can't be had gives a line saying so: the user is asked again either way.
    fn newCommits(self: *ApprovalRunner, a: Allocator, pin: Pin, repo: []const u8, old: []const u8, new: []const u8) []const u8 {
        const fallback = fmtOr(a, "{s}..{s} (the new commits couldn't be listed)", .{ short(old), short(new) }, "(the new commits couldn't be listed)");
        if (!isCommitId(old)) return fallback;
        const path = std.fmt.allocPrint(a, "repos/{s}/compare/{s}...{s}", .{ repo, old, new }) catch return fallback;
        const out = switch (self.read(a, pin, &.{ self.gh, "api", path })) {
            .ok => |o| o,
            .failed => |why| {
                self.logger.write(.warn, "approvals: can't list {s}'s commits {s}..{s}: {s}", .{ repo, short(old), short(new), why });
                return fallback;
            },
        };
        return commitLines(a, out) catch |err| {
            self.logger.write(.warn, "approvals: can't read {s}'s commits {s}..{s}: {t}", .{ repo, short(old), short(new), err });
            return fallback;
        };
    }

    /// Records a refusal of head on seq's merge, now. why for the first one of that head, so
    /// core mails GitHub's reason; null for a repeat, which waits again with no mail.
    fn refusal(self: *ApprovalRunner, seq: u64, head: []const u8, why: []const u8) ?[]const u8 {
        const now = self.clockMs();
        const io = rt.io();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const again = if (self.refused.getPtr(seq)) |r| r.is(head) else false;
        // Out of memory only costs a second mail and an earlier retry.
        self.refused.put(self.gpa, seq, .init(head, now)) catch {};
        return if (again) null else why;
    }

    /// Whether GitHub refused seq's merge at head less than refused_retry_ms ago. The hub's
    /// clock is the wall clock (so tests can move it): one set forward retries early, and one
    /// set back counts as the wait being over, so a clock change never holds a merge longer.
    fn refusedLately(self: *ApprovalRunner, seq: u64, head: []const u8) bool {
        const now = self.clockMs();
        const io = rt.io();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const r = self.refused.getPtr(seq) orelse return false;
        const elapsed = now - r.at;
        return r.is(head) and elapsed >= 0 and elapsed < refused_retry_ms;
    }

    /// The hub's clock, in ms.
    fn clockMs(self: *ApprovalRunner) i64 {
        return self.hub.clock.nowFn(self.hub.clock.ctx);
    }

    /// Drops the refused heads of requests no longer waiting.
    fn forgetRefusals(self: *ApprovalRunner, merges: []const Req) void {
        const io = rt.io();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        var i = self.refused.count();
        while (i > 0) {
            i -= 1;
            const seq = self.refused.keys()[i];
            const waiting = for (merges) |m| {
                if (m.seq == seq and m.status == .waiting) break true;
            } else false;
            if (!waiting) self.refused.swapRemoveAt(i);
        }
    }

    // ---- boot ------------------------------------------------------------------------

    /// A request left running that the runner recorded as dropped before it ran is failed, as
    /// nothing was done; any other but a merge may have happened, so it is unknown.
    fn settleRunning(self: *ApprovalRunner) void {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const unstarted = self.takeUnstarted(a);
        const left = self.hub.query([]const Req, a, {}, runningRequests) catch |err| {
            self.logger.write(.warn, "approvals: can't list the requests left running: {t}", .{err});
            return;
        };
        const cfg = config.load(a, rt.io(), self.data);
        for (left) |req| {
            const never_ran = std.mem.indexOfScalar(u64, unstarted, req.seq) != null;
            const move: Move = if (req.kind == .merge)
                self.settleMerge(a, cfg, req)
            else if (never_ran)
                .{ .to = .failed, .detail = fmtOr(a, "Pleroma stopped before it ran request {d}; nothing was done.", .{req.seq}, "Pleroma stopped before it ran this request; nothing was done.") }
            else
                .{ .to = .unknown };
            self.logger.write(.info, "approvals: request {d} was running when serve stopped; it is {t} now", .{ req.seq, move.to });
            self.report(a, req.seq, move);
        }
        // Settled: the record has done its work.
        self.clearUnstarted(a);
    }

    /// A merge left running: done when GitHub shows it merged, else it waits on its conditions
    /// again, with no detail, as nothing refused it. The poller then treats it as any other.
    fn settleMerge(self: *ApprovalRunner, a: Allocator, cfg: config.Config, req: Req) Move {
        const again: Move = .{ .to = .waiting };
        const m = mergeOf(a, req) orelse return again;
        const pin = self.pinFor(a, cfg, req);
        defer pin.forget();
        if (pin == .refused or pin == .unavailable) return again;
        return switch (self.snapshot(a, pin, req.repo, m.pr)) {
            .ok => |s| if (s.state == .merged) .{ .to = .done, .detail = s.head } else again,
            .failed => again,
        };
    }

    // ---- children ----------------------------------------------------------------------

    /// How req's children act. Trusted rules pin the account the repo's rule names, refused when
    /// the request was approved as another login (spec section 2). Rules that can't be trusted
    /// (approvals off, or a config.json that failed closed) pin the login the request was
    /// approved as, so a config that can't be read never makes Pleroma act as gh's active
    /// account. The token comes from gh auth token --user (spike S6 is to confirm it), once
    /// per request and pass.
    fn pinFor(self: *ApprovalRunner, a: Allocator, cfg: config.Config, req: Req) Pin {
        const trusted = cfg.on and !cfg.fail_closed;
        const account = if (trusted) blk: {
            const rule = config.resolve(a, cfg, req.repo) catch return .{ .unavailable = "out of memory" };
            break :blk rule.account orelse return .active;
        } else req.login orelse return .{ .refused = "approvals' rules can't be read and the request names no account, so Pleroma can't tell which account to act as" };
        if (trusted) if (req.login) |approved| if (!std.ascii.eqlIgnoreCase(approved, account))
            return .{ .refused = fmtOr(a, "{s} must act as @{s}, but the request was approved as @{s}", .{ req.repo, account, approved }, "the request was approved as another account than its repo's rule pins") };
        if (!validLogin(account)) return .{ .refused = fmtOr(a, "the pinned account \"{s}\" isn't a GitHub login", .{account}, "the pinned account isn't a GitHub login") };
        return switch (accountEnv(a, self.runner, self.gh, &self.env, account, read_timeout_ms)) {
            .env => |env| .{ .account = env },
            .failed => |why| .{ .unavailable = why },
        };
    }

    fn call(self: *ApprovalRunner, a: Allocator, pin: Pin, argv: []const []const u8, timeout_ms: u32) !run.Result {
        return switch (pin) {
            .account => |env| self.runner.runEnv(a, argv, null, timeout_ms, env),
            else => self.runner.run(a, argv, null, timeout_ms),
        };
    }

    const Read = union(enum) { ok: []const u8, failed: []const u8 };

    /// The stdout of a read that exited 0, or why it failed.
    fn read(self: *ApprovalRunner, a: Allocator, pin: Pin, argv: []const []const u8) Read {
        const res = self.call(a, pin, argv, read_timeout_ms) catch |err| return .{ .failed = errText(a, "gh", err, read_timeout_ms) };
        if (res.code != 0) return .{ .failed = failText(a, res) };
        return .{ .ok = res.stdout };
    }

    const Snap = union(enum) { ok: gh.Snapshot, failed: []const u8 };

    fn snapshot(self: *ApprovalRunner, a: Allocator, pin: Pin, repo: []const u8, pr: u64) Snap {
        const argv = gh.snapshotArgv(a, self.gh, repo, pr) catch return .{ .failed = "out of memory" };
        const out = switch (self.read(a, pin, argv)) {
            .ok => |o| o,
            .failed => |why| return .{ .failed = why },
        };
        return .{ .ok = gh.parseSnapshot(a, out) catch return .{ .failed = "gh pr view's output can't be read" } };
    }

    // ---- reports -----------------------------------------------------------------------

    /// Reports m. A detail core refuses as bad input is sent once more as a short one, so the
    /// request doesn't stay where it was; any other refusal or error is logged.
    fn report(self: *ApprovalRunner, a: Allocator, seq: u64, m: Move) void {
        _ = self.submitMove(a, seq, m);
    }

    /// Reports running, and says whether the request runs now: an accepted move isn't enough,
    /// as core may have made it another (a retired Archon's request is cancelled).
    fn begin(self: *ApprovalRunner, a: Allocator, seq: u64) bool {
        if (!self.submitMove(a, seq, .{ .to = .running })) return false;
        const now = self.hub.query(?model.ApprovalStatus, a, seq, statusOf) catch |err| {
            self.logger.write(.warn, "approvals: request {d} was reported running but can't be read back, so it isn't run: {t}", .{ seq, err });
            return false;
        };
        return if (now) |s| s == .running else false;
    }

    /// Submits m with its detail made valid UTF-8 and cut to max_detail_bytes; whether core
    /// accepted it.
    fn submitMove(self: *ApprovalRunner, a: Allocator, seq: u64, m: Move) bool {
        var detail: ?[]const u8 = if (m.detail) |d| clampDetail(a, d) else null;
        var again = false;
        while (true) {
            const res = self.hub.submit(a, .system, .{ .approval_progress = .{ .request = seq, .to = m.to, .detail = detail, .head = m.head, .base = m.base } }) catch |err| {
                self.logger.write(.warn, "approvals: can't report request {d} as {t}: {t}", .{ seq, m.to, err });
                return false;
            };
            const no = switch (res) {
                .accepted => return true,
                .refused => |r| r,
            };
            if (no.code == .bad_input and detail != null and !again) {
                self.logger.write(.warn, "approvals: request {d}'s report as {t} was refused ({s}); it is sent again with a short detail", .{ seq, m.to, no.message });
                detail = unreported_detail;
                again = true;
                continue;
            }
            self.logger.write(.warn, "approvals: request {d}'s report as {t} was refused ({t}): {s}", .{ seq, m.to, no.code, no.message });
            return false;
        }
    }
};

// ---- State queries ---------------------------------------------------------------------

fn findRequest(seq: u64, a: Allocator, st: *const state_mod.State) anyerror!?Req {
    const r = st.requestBySeq(seq) orelse return null;
    return try Req.of(a, r);
}

fn statusOf(seq: u64, _: Allocator, st: *const state_mod.State) anyerror!?model.ApprovalStatus {
    return if (st.requestBySeq(seq)) |r| r.status else null;
}

fn runningRequests(_: void, a: Allocator, st: *const state_mod.State) anyerror![]const Req {
    var out: std.ArrayList(Req) = .empty;
    for (try st.openRequests(a)) |r| {
        if (r.status == .running) try out.append(a, try Req.of(a, r));
    }
    return out.items;
}

fn polledMerges(_: void, a: Allocator, st: *const state_mod.State) anyerror![]const Req {
    var out: std.ArrayList(Req) = .empty;
    for (try st.openRequests(a)) |r| {
        if (r.kind == .merge and (r.status == .pending or r.status == .waiting or r.status == .queued)) try out.append(a, try Req.of(a, r));
    }
    return out.items;
}

// ---- text ------------------------------------------------------------------------------

fn mergeOf(a: Allocator, req: Req) ?MergeAction {
    const action = gh.parseAction(a, req.action) catch return null;
    return if (action == .merge) action.merge else null;
}

/// The new commits and their size, from gh api's compare JSON.
fn commitLines(a: Allocator, json: []const u8) ![]const u8 {
    const root = try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{});
    if (root != .object) return error.BadCompare;
    var w: std.Io.Writer.Allocating = .init(a);
    const commits = arrayOf(root.object, "commits");
    for (commits, 0..) |c, i| {
        if (i == max_commits) {
            const more = commits.len - i;
            try w.writer.print("and {d} more commit{s}\n", .{ more, plural(more) });
            break;
        }
        if (c != .object) continue;
        const message = if (c.object.get("commit")) |cm| (if (cm == .object) strOf(cm.object, "message") else "") else "";
        try w.writer.print("{s} {s}\n", .{ short(strOf(c.object, "sha")), std.mem.trim(u8, firstLine(message), " \t\r") });
    }
    var adds: u64 = 0;
    var dels: u64 = 0;
    const files = arrayOf(root.object, "files");
    for (files) |f| {
        if (f != .object) continue;
        adds += numOf(f.object, "additions");
        dels += numOf(f.object, "deletions");
    }
    try w.writer.print("+{d} −{d} in {d} file{s}", .{ adds, dels, files.len, plural(files.len) });
    return w.written();
}

fn arrayOf(o: std.json.ObjectMap, key: []const u8) []const std.json.Value {
    const v = o.get(key) orelse return &.{};
    return if (v == .array) v.array.items else &.{};
}

fn strOf(o: std.json.ObjectMap, key: []const u8) []const u8 {
    const v = o.get(key) orelse return "";
    return if (v == .string) v.string else "";
}

fn numOf(o: std.json.ObjectMap, key: []const u8) u64 {
    const v = o.get(key) orelse return 0;
    return if (v == .integer and v.integer >= 0) @intCast(v.integer) else 0;
}

/// The page a command's output names: the html_url of the object gh api printed, or else the
/// first http(s) URL in the text (gh release create prints one).
fn urlIn(a: Allocator, out: []const u8) ?[]const u8 {
    if (std.json.parseFromSliceLeaky(std.json.Value, a, out, .{}) catch null) |v| {
        if (v != .object) return null;
        const url = strOf(v.object, "html_url");
        return if (url.len > 0) url else null;
    }
    var it = std.mem.tokenizeAny(u8, out, " \t\r\n\"'<>");
    while (it.next()) |t| {
        if (std.mem.startsWith(u8, t, "https://") or std.mem.startsWith(u8, t, "http://")) return t;
    }
    return null;
}

/// Whether gh's stderr says the PR was merged before gh tried: gh pr merge exits 0 then, with
/// "! Pull request <repo>#<n> was already merged" (spike S4), whatever head it was asked to match.
fn saysAlreadyMerged(stderr: []const u8) bool {
    return std.ascii.findIgnoreCase(stderr, "was already merged") != null;
}

/// A done merge's detail when GitHub shows the PR merged but Pleroma has no merge of its own to
/// show for it: someone else's, or Pleroma's own whose gh call timed out or was cut by a crash.
/// What it was merged at, and the approved head when that differs.
fn mergedUnconfirmed(a: Allocator, approved: ?[]const u8, merged: []const u8) []const u8 {
    const fallback = "merged on GitHub (Pleroma didn't confirm it ran this merge)";
    if (approved) |h| if (!std.ascii.eqlIgnoreCase(h, merged))
        return fmtOr(a, "merged on GitHub (Pleroma didn't confirm it ran this merge) at head {s}, not the approved {s}", .{ short(merged), short(h) }, fallback);
    return fmtOr(a, "merged on GitHub (Pleroma didn't confirm it ran this merge) at head {s}", .{short(merged)}, fallback);
}

/// The page a done action is on when gh printed none: a review's PR (gh pr review prints nothing
/// without a TTY, spike S5). null for any other action. github.com only: approvals supports no
/// other host (repoFromRemote accepts only github.com remotes), so no GHES URL is made here.
fn pageOf(a: Allocator, action: gh.Action) ?[]const u8 {
    return switch (action) {
        .review => |r| fmtOr(a, "https://github.com/{s}/pull/{d}", .{ r.repo, r.pr }, "https://github.com/"),
        else => null,
    };
}

/// Whether gh's stderr says GitHub refused the merge (stdout may echo a title).
fn saysRefused(stderr: []const u8) bool {
    for (refusal_words) |w| {
        if (std.ascii.findIgnoreCase(stderr, w) != null) return true;
    }
    return false;
}

/// A failed command's detail: the end of its stderr, else of its stdout (see tailOf), else its
/// exit code.
fn failText(a: Allocator, res: run.Result) []const u8 {
    const err_tail = tailOf(a, res.stderr);
    if (err_tail.len > 0) return err_tail;
    const out_tail = tailOf(a, res.stdout);
    if (out_tail.len > 0) return out_tail;
    return fmtOr(a, "it exited with code {d} and printed nothing", .{res.code}, "it failed and printed nothing");
}

/// The text an action posts, from a body file; null for one with none.
fn bodyOf(action: gh.Action) ?[]const u8 {
    return switch (action) {
        .comment => |c| c.body,
        .review => |r| r.body,
        .release => |r| r.notes,
        else => null,
    };
}

/// Where an action whose command didn't run to its end goes: one stopped at its timeout may have
/// happened, so it is unknown (the user checks, and it isn't run again); any other error is failed.
fn outcomeOf(a: Allocator, tool: []const u8, err: anyerror) Move {
    const why = errText(a, tool, err, action_timeout_ms);
    return .{ .to = if (err == error.Timeout) .unknown else .failed, .detail = why };
}

/// Why a command didn't run to its end.
fn errText(a: Allocator, tool: []const u8, err: anyerror, timeout_ms: u32) []const u8 {
    return switch (err) {
        error.Timeout => fmtOr(a, "{s} didn't finish within {d} s and was stopped, so it may or may not have happened", .{ tool, timeout_ms / 1000 }, "it didn't finish in time and was stopped"),
        error.FileNotFound => fmtOr(a, "can't run {s}: it wasn't found", .{tool}, "the command wasn't found"),
        else => fmtOr(a, "can't run {s}: {t}", .{ tool, err }, "the command can't be run"),
    };
}

/// The end of a command's output: carriage returns and trailing blanks dropped, the last
/// tail_lines lines, at most max_detail_bytes (the end kept), invalid UTF-8 as '?'. "" for
/// blank output.
fn tailOf(a: Allocator, bytes: []const u8) []const u8 {
    const buf = a.alloc(u8, bytes.len) catch return "";
    var n: usize = 0;
    for (bytes) |c| {
        if (c == '\r') continue;
        buf[n] = c;
        n += 1;
    }
    var s = std.mem.trimEnd(u8, buf[0..n], &std.ascii.whitespace);
    var seen: usize = 0;
    var i = s.len;
    while (i > 0) {
        i -= 1;
        if (s[i] != '\n') continue;
        seen += 1;
        if (seen == tail_lines) {
            s = s[i + 1 ..];
            break;
        }
    }
    if (s.len > max_detail_bytes) {
        var start = s.len - max_detail_bytes;
        while (start < s.len and s[start] & 0xC0 == 0x80) start += 1;
        s = s[start..];
    }
    return validUtf8(a, s);
}

/// d as valid UTF-8 of at most max_detail_bytes, the start kept.
fn clampDetail(a: Allocator, d: []const u8) []const u8 {
    const s = validUtf8(a, d);
    if (s.len <= max_detail_bytes) return s;
    var end: usize = max_detail_bytes;
    while (end > 0 and s[end] & 0xC0 == 0x80) end -= 1;
    return s[0..end];
}

/// A copy of s in which every byte that isn't part of valid UTF-8 is '?' (s itself when valid).
fn validUtf8(a: Allocator, s: []const u8) []const u8 {
    if (std.unicode.utf8ValidateSlice(s)) return s;
    const out = a.alloc(u8, s.len) catch return "(output that isn't text)";
    var i: usize = 0;
    var o: usize = 0;
    while (i < s.len) {
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch 0;
        if (n > 0 and i + n <= s.len and std.unicode.utf8ValidateSlice(s[i .. i + n])) {
            @memcpy(out[o .. o + n], s[i .. i + n]);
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

/// A GitHub login: letters, digits, dashes and underscores, not starting with a dash.
pub fn validLogin(s: []const u8) bool {
    if (s.len == 0 or s.len > 64 or s[0] == '-') return false;
    for (s) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return false;
    return true;
}

/// A token as gh prints it: one word of printable ASCII.
fn validToken(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| if (c <= ' ' or c >= 0x7f) return false;
    return true;
}

/// Whether s is 4 to 64 hex characters, as core takes a head.
fn isCommitId(s: []const u8) bool {
    if (s.len < 4 or s.len > 64) return false;
    for (s) |c| if (!std.ascii.isHex(c)) return false;
    return true;
}

fn short(sha: []const u8) []const u8 {
    return sha[0..@min(sha.len, 7)];
}

fn firstLine(text: []const u8) []const u8 {
    return text[0 .. std.mem.findScalar(u8, text, '\n') orelse text.len];
}

fn plural(n: usize) []const u8 {
    return if (n == 1) "" else "s";
}

fn dupeOpt(a: Allocator, s: ?[]const u8) !?[]const u8 {
    return if (s) |x| try a.dupe(u8, x) else null;
}

/// allocPrint, or fallback when there is no memory for it.
fn fmtOr(a: Allocator, comptime fmt: []const u8, args: anytype, fallback: []const u8) []const u8 {
    return std.fmt.allocPrint(a, fmt, args) catch fallback;
}
