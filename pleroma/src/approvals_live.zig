//! Task 12a's live script (zig build live-approvals), never part of zig build test: approvals end to
//! end against a real GitHub repo. serve's pieces are wired in-process, without Rex: a temp data
//! folder (approvals.on, and a config.json rule for the repo), a Hub over a Store there, the HTTP
//! API with the real Preflight (real git and gh), and the real ApprovalRunner (real processes).
//! An Archon is summoned in a fresh clone of the repo (its launch goes nowhere without Rex). The
//! script acts as that Archon, through the API's command path so preflight runs, and as the user,
//! and checks GitHub after each step:
//!   1. comment: a comment on a PR it opens is asked for, approved, posted, and read back byte for
//!      byte;
//!   2. merge: a squash merge with the ci condition is approved, and the poller merges it once the
//!      checks pass, at the approved head;
//!   3. re-approval: a commit pushed after the approval sends the request back to the user with a
//!      fresh ask naming it; denied, nothing merges;
//!   4. push: a new local branch is pushed from Pleroma's mirror, and the remote branch is at the
//!      local commit.
//! A protected push through the hook is left to scripts/approvals-live-check.sh.
//!
//! - It refuses to run unless PLEROMA_LIVE_APPROVALS_REPO names the repo, as owner/name: the repo
//!   comes only from there. The repo must also be private, with "scratch" in its name. It needs a
//!   workflow that checks pull requests, so a merge with the ci condition can pass.
//! - On GitHub it writes to that repo alone: branches named live-appr-<run>-<step>, a PR from three
//!   of them, one comment, and the squash merge of its own PR. At the end it closes its PRs still
//!   open and deletes its branches. gh and git act as the user's own (gh's active account, git's
//!   credentials). No token is read or printed here.
//! - Everything else is under <scratch>\<run>: the data folder (kept, with events.jsonl and
//!   pleroma.log), the clone (deleted at the end) and report.txt. The user's data folder and
//!   ~/.claude.json are never read or written. <scratch> is PLEROMA_LIVE_SCRATCH, else
//!   %TEMP%\pleroma-live-approvals.
//! - Checks go to report.txt and stderr as they happen, each step's request events with them.

const std = @import("std");
const builtin = @import("builtin");
const rt = @import("rt.zig");
const paths = @import("paths.zig");
const log_mod = @import("log.zig");
const http = @import("net/http.zig");
const identity = @import("core/identity.zig");
const core = @import("core/core.zig");
const event = @import("core/event.zig");
const model = @import("core/model.zig");
const state_mod = @import("core/state.zig");
const hub_mod = @import("server/hub.zig");
const store_mod = @import("server/store.zig");
const api_mod = @import("server/api.zig");
const clock = @import("server/clock.zig");
const run = @import("rex/run.zig");
const preflight_mod = @import("agents/preflight.zig");
const client_mod = @import("client/client.zig");
const ops = @import("client/ops.zig");
const gh = @import("approvals/gh.zig");
const approvals = @import("approvals/config.zig");
const approval_runner = @import("approvals/runner.zig");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
/// Thread-safe: the hub, the runner and the HTTP server allocate from their own threads.
const gpa = std.heap.smp_allocator;

const repo_var = "PLEROMA_LIVE_APPROVALS_REPO";
const archon_name = "Sabaoth";
/// approvals.poll_s in the run's config.json: the poller's pass, in seconds.
const poll_s = 15;
/// Unicode, a fenced code block, a tab, two spaces at a line's end and a trailing newline.
const comment_body = "Live check \u{2713} \u{e9} \u{6f22} \u{2014} approvals\n\n\x60\x60\x60zig\nconst answer = 42;\n\x60\x60\x60\n\ttabbed line, two spaces at the end  \nlast line\n";
const deny_reason = "live check: the new head is denied";

const ServeFuture = std.Io.Future(@typeInfo(@TypeOf(http.Server.serve)).@"fn".return_type.?);

fn io() std.Io {
    return rt.io();
}

fn nowMs() i64 {
    return std.Io.Clock.real.now(io()).toMilliseconds();
}

fn sleepMs(ms: u32) void {
    io().sleep(.fromMilliseconds(ms), .awake) catch {};
}

fn has(haystack: []const u8, needle: []const u8) bool {
    return std.mem.find(u8, haystack, needle) != null;
}

fn trim(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r\n");
}

fn firstLine(s: []const u8) []const u8 {
    const t = trim(s);
    return t[0 .. std.mem.findScalar(u8, t, '\n') orelse t.len];
}

fn short(sha: []const u8) []const u8 {
    return sha[0..@min(sha.len, 7)];
}

fn str(o: std.json.ObjectMap, key: []const u8) []const u8 {
    const v = o.get(key) orelse return "";
    return if (v == .string) v.string else "";
}

fn int(o: std.json.ObjectMap, key: []const u8) ?u64 {
    const v = o.get(key) orelse return null;
    return if (v == .integer and v.integer >= 0) @intCast(v.integer) else null;
}

/// The request seq in ops.request's reply: "... (request 12) ...".
fn requestSeqIn(text: []const u8) ?u64 {
    const at = std.mem.find(u8, text, "(request ") orelse return null;
    var end = at + "(request ".len;
    const start = end;
    while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
    return std.fmt.parseInt(u64, text[start..end], 10) catch null;
}

/// The comment id at the end of an issue comment's URL: ...#issuecomment-<id>.
fn commentId(url: []const u8) ?[]const u8 {
    const mark = "#issuecomment-";
    const at = std.mem.find(u8, url, mark) orelse return null;
    const id = url[at + mark.len ..];
    if (id.len == 0) return null;
    for (id) |c| if (!std.ascii.isDigit(c)) return null;
    return id;
}

/// Records the latest launch token: the Archon's, as Rex would get it.
const TokenSink = struct {
    mutex: std.Io.Mutex = .init,
    token: ?[identity.token_len]u8 = null,

    fn sink(self: *TokenSink) hub_mod.Sink {
        return .{ .ctx = self, .run = runEffect };
    }

    fn runEffect(ctx: ?*anyopaque, _: *hub_mod.Hub, effect: core.Effect) void {
        const self: *TokenSink = @ptrCast(@alignCast(ctx.?));
        if (effect != .launch) return;
        self.mutex.lockUncancelable(io());
        defer self.mutex.unlock(io());
        self.token = effect.launch.token;
    }

    fn get(self: *TokenSink) ?[identity.token_len]u8 {
        self.mutex.lockUncancelable(io());
        defer self.mutex.unlock(io());
        return self.token;
    }
};

fn appendLines(ctx: ?*anyopaque, scratch: Allocator, lines: []const event.Line) anyerror!void {
    const s: *store_mod.Store = @ptrCast(@alignCast(ctx.?));
    return s.append(scratch, lines);
}

/// A request as the checks need it, copied out of the State.
const View = struct {
    status: model.ApprovalStatus,
    rule: model.ApprovalRule,
    detail: []const u8,
    head: []const u8,
    ask: ?u64,
    ask_text: []const u8,
    conditions: []const model.Condition,
    display: []const u8,
};

fn viewOf(seq: u64, a: Allocator, st: *const state_mod.State) anyerror!?View {
    const r = st.requestBySeq(seq) orelse return null;
    var ask_text: []const u8 = "";
    if (r.ask) |k| if (st.askBySeq(k)) |q| {
        ask_text = try a.dupe(u8, q.text);
    };
    return .{
        .status = r.status,
        .rule = r.rule,
        .detail = try a.dupe(u8, r.detail orelse ""),
        .head = try a.dupe(u8, r.head orelse ""),
        .ask = r.ask,
        .ask_text = ask_text,
        .conditions = try a.dupe(model.Condition, r.conditions),
        .display = try a.dupe(u8, r.display),
    };
}

fn archonOf(_: void, a: Allocator, st: *const state_mod.State) anyerror!?[]const u8 {
    for (st.agents()) |ag| if (ag.role == .archon) return try a.dupe(u8, ag.id);
    return null;
}

const Pr = struct { number: u64, branch: []const u8, head: []const u8 };
const PrState = struct { state: []const u8, head: []const u8, merge_commit: []const u8, checks: usize, pending: usize, failed: usize };

const Live = struct {
    arena_state: std.heap.ArenaAllocator,
    repo: []const u8 = "",
    base: []const u8 = "main",
    prefix: []const u8 = "",
    dir: []const u8 = "",
    data: []const u8 = "",
    clone: []const u8 = "",
    report_path: []const u8 = "",
    gh_exe: []const u8 = "",
    git_exe: []const u8 = "",
    t0: i64 = 0,
    lines: std.ArrayList([]const u8) = .empty,
    passed: usize = 0,
    failed: usize = 0,
    /// The script's own gh and git: a clone and a log can be large.
    proc: run.ProcessRunner = .{ .max_output = 16 << 20 },
    /// What the run made on GitHub, for the cleanup.
    prs: std.ArrayList(u64) = .empty,

    // serve's pieces, in place: they point at each other.
    st: state_mod.State = undefined,
    store: store_mod.Store = undefined,
    file_log: log_mod.FileLog = undefined,
    csprng: std.Random.DefaultCsprng = undefined,
    hub: hub_mod.Hub = undefined,
    tokens: TokenSink = .{},
    approval_process: run.ProcessRunner = .{},
    runner: approval_runner.ApprovalRunner = undefined,
    git_runner: run.ProcessRunner = .{ .max_output = 64 << 20 },
    preflight: preflight_mod.Preflight = undefined,
    server: http.Server = undefined,
    api: api_mod.Api = undefined,
    serve_task: ?ServeFuture = null,
    port: u16 = 0,
    admin_token: [identity.token_len]u8 = undefined,
    agent_token: [identity.token_len]u8 = undefined,
    archon_id: []const u8 = "",
    /// How far setup got, for teardown.
    stage: enum { none, store, hub, http } = .none,

    fn init(self: *Live, repo: []const u8) !void {
        self.* = .{ .arena_state = .init(std.heap.page_allocator) };
        const a = self.mem();
        const env = rt.env();
        self.t0 = nowMs();
        self.repo = try a.dupe(u8, repo);
        const s = env.get("PLEROMA_LIVE_SCRATCH") orelse "";
        const scratch = if (s.len > 0) try a.dupe(u8, s) else blk: {
            const base = env.get("TEMP") orelse env.get("TMPDIR") orelse env.get("TMP") orelse return error.NoTempFolder;
            break :blk try std.fs.path.join(a, &.{ base, "pleroma-live-approvals" });
        };
        const run_id = try std.fmt.allocPrint(a, "{d}", .{self.t0});
        self.prefix = try std.fmt.allocPrint(a, "live-appr-{s}", .{run_id});
        self.dir = try std.fs.path.join(a, &.{ scratch, run_id });
        self.data = try std.fs.path.join(a, &.{ self.dir, "data" });
        self.clone = try std.fs.path.join(a, &.{ self.dir, "clone" });
        self.report_path = try std.fs.path.join(a, &.{ self.dir, "report.txt" });
        // The run writes a data folder of its own: never the user's.
        const user_data = try paths.dataDir(a, env);
        if (std.ascii.findIgnoreCase(self.data, user_data) != null or std.ascii.findIgnoreCase(user_data, self.data) != null) return error.ScratchInTheUsersData;
        self.gh_exe = try paths.ghPath(a, io(), env);
        self.git_exe = try paths.gitPath(a, io(), env);
        try Dir.cwd().createDirPath(io(), self.dir);
    }

    fn deinit(self: *Live) void {
        self.writeReport();
        std.debug.print("report: {s}\n", .{self.report_path});
        self.arena_state.deinit();
    }

    fn mem(self: *Live) Allocator {
        return self.arena_state.allocator();
    }

    // ---- the report ------------------------------------------------------------------

    fn note(self: *Live, comptime fmt: []const u8, args: anytype) void {
        const body = std.fmt.allocPrint(self.mem(), fmt, args) catch return;
        const secs = @as(f64, @floatFromInt(nowMs() - self.t0)) / 1000.0;
        const line = std.fmt.allocPrint(self.mem(), "[{d:.1} s] {s}", .{ secs, body }) catch return;
        std.debug.print("{s}\n", .{line});
        self.lines.append(self.mem(), line) catch {};
        self.writeReport();
    }

    /// Records one check; ok back, so a step can and its checks.
    fn check(self: *Live, name: []const u8, ok: bool, comptime fmt: []const u8, args: anytype) bool {
        const detail = std.fmt.allocPrint(self.mem(), fmt, args) catch "";
        self.note("  {s} {s}: {s}", .{ if (ok) "ok  " else "FAIL", name, detail });
        return ok;
    }

    fn writeReport(self: *Live) void {
        var out: std.Io.Writer.Allocating = .init(self.mem());
        for (self.lines.items) |l| out.writer.print("{s}\n", .{l}) catch return;
        Dir.cwd().writeFile(io(), .{ .sub_path = self.report_path, .data = out.written() }) catch {};
    }

    /// Runs one step: PASS or FAIL, and the reason when it stopped on an error.
    fn step(self: *Live, name: []const u8, comptime f: anytype) void {
        self.note("", .{});
        self.note("== step {s}", .{name});
        const ok = f(self) catch |err| blk: {
            self.note("  the step stopped: {t}", .{err});
            break :blk false;
        };
        if (ok) self.passed += 1 else self.failed += 1;
        self.note("{s} step {s}", .{ if (ok) "PASS" else "FAIL", name });
    }

    /// The request's events from events.jsonl: its approval_requested line, every line naming it,
    /// and the closing of its asks.
    fn events(self: *Live, seq: u64) void {
        var tmp = std.heap.ArenaAllocator.init(gpa);
        defer tmp.deinit();
        const a = tmp.allocator();
        const path = std.fs.path.join(a, &.{ self.data, "events.jsonl" }) catch return;
        const bytes = Dir.cwd().readFileAlloc(io(), path, a, .limited(64 << 20)) catch |err| {
            self.note("  (events.jsonl can't be read: {t})", .{err});
            return;
        };
        self.note("  request {d}'s events:", .{seq});
        var asks: std.ArrayList(u64) = .empty;
        var it = std.mem.splitScalar(u8, bytes, '\n');
        while (it.next()) |raw| {
            const line = trim(raw);
            if (line.len == 0) continue;
            const v = std.json.parseFromSliceLeaky(std.json.Value, a, line, .{ .allocate = .alloc_always }) catch continue;
            if (v != .object) continue;
            const lseq = int(v.object, "seq") orelse continue;
            const ev = v.object.get("ev") orelse continue;
            if (ev != .object) continue;
            var eit = ev.object.iterator();
            const e = eit.next() orelse continue;
            const tag = e.key_ptr.*;
            const body = e.value_ptr.*;
            if (body != .object) continue;
            const req = int(body.object, "request");
            var mine = lseq == seq or req == seq;
            if (std.mem.eql(u8, tag, "ask_opened") and req == seq) asks.append(a, lseq) catch {};
            if (std.mem.eql(u8, tag, "ask_closed")) if (int(body.object, "ask")) |k| {
                for (asks.items) |x| if (x == k) {
                    mine = true;
                };
            };
            if (mine) self.note("    #{d} {s} {s}", .{ lseq, tag, brief(a, body.object) });
        }
    }

    // ---- processes ---------------------------------------------------------------------

    const Ran = struct { code: u8, out: []const u8, err: []const u8 };

    fn exec(self: *Live, a: Allocator, argv: []const []const u8) !Ran {
        const r = try self.proc.runner().run(a, argv, null, 180_000);
        return .{ .code = r.code, .out = r.stdout, .err = r.stderr };
    }

    /// stdout of a command that must exit 0; otherwise the failure is noted and an error returned.
    fn must(self: *Live, a: Allocator, argv: []const []const u8) ![]const u8 {
        const r = try self.exec(a, argv);
        if (r.code == 0) return r.out;
        const shown = std.mem.join(a, " ", argv[1..]) catch "";
        self.note("  {s} {s} failed (exit {d}): {s}", .{ std.fs.path.basename(argv[0]), shown, r.code, firstLine(r.err) });
        return error.CommandFailed;
    }

    fn git(self: *Live, a: Allocator, args: []const []const u8) ![]const u8 {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(a, &.{ self.git_exe, "-C", self.clone });
        try argv.appendSlice(a, args);
        return self.must(a, argv.items);
    }

    fn ghJson(self: *Live, a: Allocator, args: []const []const u8) !std.json.Value {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.append(a, self.gh_exe);
        try argv.appendSlice(a, args);
        const out = try self.must(a, argv.items);
        const v = try std.json.parseFromSliceLeaky(std.json.Value, a, out, .{ .allocate = .alloc_always });
        if (v != .object) return error.NotAnObject;
        return v;
    }

    // ---- setup -----------------------------------------------------------------------

    /// The repo is private and named as a scratch repo; its default branch is the base.
    fn guardRepo(self: *Live) !void {
        const a = self.mem();
        const v = try self.ghJson(a, &.{ "api", try std.fmt.allocPrint(a, "repos/{s}", .{self.repo}) });
        const private = if (v.object.get("private")) |p| p == .bool and p.bool else false;
        const name = str(v.object, "name");
        if (!private or std.ascii.findIgnoreCase(name, "scratch") == null) {
            self.note("refused: {s} must be private and have \"scratch\" in its name (private: {}, name: {s})", .{ self.repo, private, name });
            return error.NotAScratchRepo;
        }
        const base = str(v.object, "default_branch");
        if (base.len > 0) self.base = try a.dupe(u8, base);
        self.note("repo {s}: private, default branch {s}; this run's branches start with {s}", .{ self.repo, self.base, self.prefix });
    }

    /// The clone, the data folder and its rules, then serve's pieces, then the Archon.
    fn setup(self: *Live) !void {
        const a = self.mem();
        _ = try self.must(a, &.{ self.gh_exe, "repo", "clone", self.repo, self.clone, "--", "--quiet" });
        // The real path, as preflight gives a summon's cwd.
        self.clone = (try preflight_mod.folder(a, self.clone)) orelse return error.NoClone;
        self.note("cloned into {s}", .{self.clone});

        try Dir.cwd().createDirPath(io(), self.data);
        try approvals.setSwitch(io(), self.data, true);
        const cfg = try std.fmt.allocPrint(a,
            \\{{"approvals":{{"poll_s":{d},"repos":{{"{s}":{{"merge":"approve","push":"approve","comment":"approve","conditions":["ci"],"protected":["{s}"]}}}}}}}}
            \\
        , .{ poll_s, self.repo, self.base });
        try Dir.cwd().writeFile(io(), .{ .sub_path = try std.fs.path.join(a, &.{ self.data, approvals.file_name }), .data = cfg });
        const loaded = approvals.load(a, io(), self.data);
        if (!loaded.on or loaded.fail_closed or !loaded.requests) return error.RulesNotRead;
        self.note("data folder {s}: approvals on; {s}: merge, push and comment approve, conditions [ci], protected [{s}], poll_s {d}", .{ self.data, self.repo, self.base, poll_s });

        // serve's start, without Rex: the store, the hub, the runner, then HTTP.
        var dir = try Dir.cwd().createDirPathOpen(io(), self.data, .{});
        defer dir.close(io());
        self.file_log = try log_mod.FileLog.open(io(), dir, "pleroma.log");
        const logger = self.file_log.log();
        self.st = state_mod.State.init(gpa);
        var diag: store_mod.OpenDiag = .{};
        self.store = try store_mod.Store.open(gpa, io(), self.data, &self.st, &diag);
        self.stage = .store;
        var seed: [std.Random.DefaultCsprng.secret_seed_length]u8 = undefined;
        try io().randomSecure(&seed);
        self.csprng = std.Random.DefaultCsprng.init(seed);
        std.crypto.secureZero(u8, &seed);
        self.hub = hub_mod.Hub.init(gpa, &self.st, .{ .ctx = &self.store, .appendFn = appendLines }, clock.clock(), self.csprng.random(), logger, .{ .tick_ms = 0 }, diag.last_ts);
        try self.hub.addSink(self.tokens.sink());
        const shared = try std.fs.path.join(a, &.{ self.data, "shared" });
        try self.runner.init(gpa, &self.hub, self.approval_process.runner(), rt.env(), self.data, shared, logger);
        try self.hub.addSink(self.runner.sink());
        self.preflight = preflight_mod.Preflight.init(gpa, try preflight_mod.homesFromHome(a, try std.fs.path.join(a, &.{ self.dir, "home" })), self.data, logger);
        self.preflight.env = rt.env();
        self.preflight.git = .{ .runner = self.git_runner.runner(), .exe = self.git_exe };
        self.preflight.skip_skill = true;
        try self.hub.start();
        self.stage = .hub;
        try self.runner.start();

        self.admin_token = identity.mint(self.csprng.random());
        self.server = http.Server.init(gpa, .{ .log = logger });
        self.api = .{
            .hub = &self.hub,
            .admin_hash = identity.hash(&self.admin_token),
            .port = 0,
            .log = logger,
            .version = "live",
            .pid = 0,
            .preflight = self.preflight.api(),
            .data_dir = self.data,
            .env = rt.env(),
        };
        try self.api.register(&self.server);
        self.port = try self.server.listen();
        self.api.port = self.port;
        self.serve_task = try io().concurrent(http.Server.serve, .{&self.server});
        self.stage = .http;
        self.note("serve's pieces are up: API on 127.0.0.1:{d}, gh {s}, git {s}", .{ self.port, self.gh_exe, self.git_exe });

        // The Archon, summoned by the user in the clone. Its launch goes to no Rex; its token
        // comes from the launch effect, as Rex's tab would get it.
        switch (try self.hub.submit(a, .user, .{ .summon = .{ .name = archon_name, .goal = "the approvals live check", .cwd = self.clone } })) {
            .accepted => {},
            .refused => |r| {
                self.note("the summon was refused: {s}", .{r.message});
                return error.SummonRefused;
            },
        }
        self.hub.drain();
        self.archon_id = (try self.hub.query(?[]const u8, a, {}, archonOf)) orelse return error.NoArchon;
        self.agent_token = self.tokens.get() orelse return error.NoLaunchToken;
        self.note("summoned {s} ({s}) in the clone", .{ archon_name, self.archon_id });
    }

    /// serve's stop, in its order: HTTP, the runner, the hub, the store.
    fn teardown(self: *Live) void {
        if (self.stage == .http) {
            self.server.stop();
            if (self.serve_task) |*t| t.await(io()) catch {};
            self.server.deinit();
        }
        if (@intFromEnum(self.stage) >= @intFromEnum(@as(@TypeOf(self.stage), .hub))) {
            self.runner.stop();
            self.hub.stop();
            self.runner.deinit();
            self.preflight.deinit();
            self.hub.deinit();
        }
        if (self.stage != .none) {
            self.store.close();
            self.st.deinit();
            self.file_log.close();
        }
        self.stage = .none;
    }

    /// Deletes the clone; a failure (git's read-only files) is only noted.
    fn removeClone(self: *Live) void {
        Dir.cwd().deleteTree(io(), self.clone) catch |err| self.note("can't delete the clone {s}: {t}", .{ self.clone, err });
    }

    // ---- acting as the Archon and as the user ----------------------------------------

    fn agentClient(self: *Live) client_mod.Client {
        return .{ .port = self.port, .identity = .{ .agent = .{ .id = self.archon_id, .token = &self.agent_token } }, .timeout_ms = 30_000 };
    }

    fn userClient(self: *Live) client_mod.Client {
        return .{ .port = self.port, .identity = .{ .user = &self.admin_token }, .timeout_ms = 30_000 };
    }

    /// The Archon asks for action through POST /v1/command, as its pleroma_* tools do; the
    /// request's seq.
    fn request(self: *Live, a: Allocator, action: gh.Action) !u64 {
        const c = self.agentClient();
        switch (try ops.request(&c, a, action)) {
            .ok => |text| {
                self.note("  the Archon asked: {s}", .{text});
                return requestSeqIn(text) orelse error.NoRequestSeq;
            },
            .refused => |text| {
                self.note("  the Archon's request was refused: {s}", .{text});
                return error.RequestRefused;
            },
            .unreachable_server => return error.ServerUnreachable,
        }
    }

    /// The user approves or denies an approval ask, through POST /v1/command.
    fn decide(self: *Live, a: Allocator, ask: u64, approve: bool, reason: ?[]const u8) !void {
        const c = self.userClient();
        const r = try c.command(a, .{ .approval_decide = .{ .ask = ask, .approve = approve, .reason = reason } });
        if (r.status != 200) {
            self.note("  the user's answer to ask {d} was refused ({d}): {s}", .{ ask, r.status, r.body });
            return error.DecideRefused;
        }
        self.note("  the user {s} ask {d}", .{ if (approve) "approved" else "denied", ask });
    }

    fn view(self: *Live, a: Allocator, seq: u64) !View {
        return (try self.hub.query(?View, a, seq, viewOf)) orelse error.NoSuchRequest;
    }

    /// Waits up to ms for the request to reach one of want, noting each move; the last view.
    fn waitFor(self: *Live, a: Allocator, seq: u64, want: []const model.ApprovalStatus, ms: i64) !View {
        const deadline = nowMs() + ms;
        var last: ?model.ApprovalStatus = null;
        while (true) {
            var tmp = std.heap.ArenaAllocator.init(gpa);
            defer tmp.deinit();
            const now = try self.view(tmp.allocator(), seq);
            if (last != now.status) {
                self.note("  request {d} is {t}{s}{s}", .{ seq, now.status, if (now.detail.len > 0) ": " else "", firstLine(now.detail) });
                last = now.status;
            }
            const done = for (want) |w| {
                if (now.status == w) break true;
            } else false;
            if (done or nowMs() >= deadline) return self.view(a, seq);
            sleepMs(1000);
        }
    }

    // ---- GitHub, as the user's own gh and git ------------------------------------------

    /// A commit on the clone's current branch adding live/<prefix>-<name>.txt (round n); its id.
    fn commit(self: *Live, a: Allocator, name: []const u8, n: u32) ![]const u8 {
        const rel = try std.fmt.allocPrint(a, "live/{s}-{s}.txt", .{ self.prefix, name });
        const dir = try std.fs.path.join(a, &.{ self.clone, "live" });
        try Dir.cwd().createDirPath(io(), dir);
        const text = try std.fmt.allocPrint(a, "{s} round {d}\n", .{ name, n });
        try Dir.cwd().writeFile(io(), .{ .sub_path = try std.fs.path.join(a, &.{ self.clone, rel }), .data = text });
        _ = try self.git(a, &.{ "add", "--", rel });
        _ = try self.git(a, &.{ "commit", "-q", "-m", try std.fmt.allocPrint(a, "live: {s} round {d}", .{ name, n }) });
        return try a.dupe(u8, trim(try self.git(a, &.{ "rev-parse", "HEAD" })));
    }

    /// A branch <prefix>-<name> off the base with one commit, made locally.
    fn branchOff(self: *Live, a: Allocator, name: []const u8) !struct { branch: []const u8, head: []const u8 } {
        const branch = try std.fmt.allocPrint(self.mem(), "{s}-{s}", .{ self.prefix, name });
        _ = try self.git(a, &.{ "fetch", "-q", "origin", self.base });
        _ = try self.git(a, &.{ "checkout", "-q", "-B", branch, try std.fmt.allocPrint(a, "origin/{s}", .{self.base}) });
        return .{ .branch = branch, .head = try self.commit(a, name, 1) };
    }

    /// A PR from a new branch with one commit, pushed by the script itself (not a gated action).
    fn openPr(self: *Live, a: Allocator, name: []const u8) !Pr {
        const b = try self.branchOff(a, name);
        _ = try self.git(a, &.{ "push", "-q", "origin", b.branch });
        const v = try self.ghJson(a, &.{
            "api",                                                     "-X", "POST", try std.fmt.allocPrint(a, "repos/{s}/pulls", .{self.repo}),
            "-f",                                                      try std.fmt.allocPrint(a, "title=live check: {s}", .{name}),
            "-f",                                                      try std.fmt.allocPrint(a, "head={s}", .{b.branch}),
            "-f",                                                      try std.fmt.allocPrint(a, "base={s}", .{self.base}),
            "-f",                                                      "body=Opened by Pleroma's approvals live check; closed or merged when it ends.",
        });
        const number = int(v.object, "number") orelse return error.NoPrNumber;
        try self.prs.append(self.mem(), number);
        self.note("  opened PR #{d} from {s} at {s}", .{ number, b.branch, short(b.head) });
        return .{ .number = number, .branch = b.branch, .head = b.head };
    }

    fn prState(self: *Live, a: Allocator, number: u64) !PrState {
        const v = try self.ghJson(a, &.{ "pr", "view", try std.fmt.allocPrint(a, "{d}", .{number}), "-R", self.repo, "--json", "state,headRefOid,mergeCommit,statusCheckRollup" });
        var out: PrState = .{ .state = str(v.object, "state"), .head = str(v.object, "headRefOid"), .merge_commit = "", .checks = 0, .pending = 0, .failed = 0 };
        if (v.object.get("mergeCommit")) |m| if (m == .object) {
            out.merge_commit = str(m.object, "oid");
        };
        if (v.object.get("statusCheckRollup")) |r| if (r == .array) for (r.array.items) |c| {
            if (c != .object) continue;
            out.checks += 1;
            if (!std.mem.eql(u8, str(c.object, "status"), "COMPLETED")) {
                out.pending += 1;
            } else if (!std.mem.eql(u8, str(c.object, "conclusion"), "SUCCESS")) out.failed += 1;
        };
        return out;
    }

    /// Waits up to ms for the PR's checks at head to have all completed; its state then.
    fn checksSettled(self: *Live, a: Allocator, number: u64, head: []const u8, ms: i64) !PrState {
        const deadline = nowMs() + ms;
        while (true) {
            const s = try self.prState(a, number);
            if ((std.ascii.eqlIgnoreCase(s.head, head) and s.checks > 0 and s.pending == 0) or nowMs() >= deadline) return s;
            sleepMs(5000);
        }
    }

    /// Closes the run's PRs still open and deletes its branches. Failures are noted, never fatal.
    fn cleanGitHub(self: *Live) void {
        var tmp = std.heap.ArenaAllocator.init(gpa);
        defer tmp.deinit();
        const a = tmp.allocator();
        self.note("", .{});
        self.note("== cleanup", .{});
        for (self.prs.items) |n| {
            const s = self.prState(a, n) catch continue;
            if (!std.mem.eql(u8, s.state, "OPEN")) continue;
            _ = self.must(a, &.{ self.gh_exe, "pr", "close", std.fmt.allocPrint(a, "{d}", .{n}) catch continue, "-R", self.repo }) catch continue;
            self.note("  closed PR #{d}", .{n});
        }
        if (self.clone.len == 0) return;
        const heads = self.exec(a, &.{ self.git_exe, "-C", self.clone, "ls-remote", "--heads", "origin" }) catch return;
        if (heads.code != 0) return self.note("  can't list the remote's branches: {s}", .{firstLine(heads.err)});
        const mine = std.fmt.allocPrint(a, "refs/heads/{s}-", .{self.prefix}) catch return;
        var it = std.mem.tokenizeAny(u8, heads.out, "\r\n");
        while (it.next()) |line| {
            const at = std.mem.find(u8, line, mine) orelse continue;
            const branch = trim(line[at + "refs/heads/".len ..]);
            _ = self.must(a, &.{ self.git_exe, "-C", self.clone, "push", "-q", "origin", "--delete", branch }) catch continue;
            self.note("  deleted branch {s}", .{branch});
        }
    }
};

/// A line of an event's fields, long texts cut, newlines shown as " | ".
fn brief(a: Allocator, o: std.json.ObjectMap) []const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    var it = o.iterator();
    var first = true;
    while (it.next()) |e| {
        if (std.mem.eql(u8, e.key_ptr.*, "display")) continue;
        if (!first) out.writer.writeAll(" ") catch {};
        first = false;
        out.writer.print("{s}=", .{e.key_ptr.*}) catch {};
        switch (e.value_ptr.*) {
            .string => |s| {
                var cut = s[0..@min(s.len, 160)];
                while (cut.len < s.len and cut.len > 0 and (s[cut.len] & 0xC0) == 0x80) cut = cut[0 .. cut.len - 1];
                for (cut) |c| {
                    if (c == '\n') out.writer.writeAll(" | ") catch {} else out.writer.writeByte(c) catch {};
                }
                if (cut.len < s.len) out.writer.writeAll("...") catch {};
            },
            else => std.json.Stringify.value(e.value_ptr.*, .{}, &out.writer) catch {},
        }
    }
    return out.written();
}

// ---- the steps -----------------------------------------------------------------------

fn stepComment(l: *Live) !bool {
    const a = l.mem();
    const pr = try l.openPr(a, "comment");
    const seq = try l.request(a, .{ .comment = .{ .repo = l.repo, .number = pr.number, .body = comment_body } });
    defer l.events(seq);
    var v = try l.view(a, seq);
    var ok = l.check("1a. the comment needs the user: an approval ask is open", v.status == .pending and v.rule == .approve and v.ask != null, "status {t}, rule {t}, ask {d}", .{ v.status, v.rule, v.ask orelse 0 });
    const ask = v.ask orelse return false;
    try l.decide(a, ask, true, null);
    v = try l.waitFor(a, seq, &.{ .done, .failed, .unknown }, 120_000);
    ok = l.check("1b. approved, the runner posts it: done, with the comment's URL", v.status == .done and commentId(v.detail) != null, "{t}: {s}", .{ v.status, v.detail }) and ok;
    const id = commentId(v.detail) orelse return false;
    const got = try l.ghJson(a, &.{ "api", try std.fmt.allocPrint(a, "repos/{s}/issues/comments/{s}", .{ l.repo, id }) });
    const body = str(got.object, "body");
    const same = std.mem.eql(u8, body, comment_body);
    const first_diff = std.mem.indexOfDiff(u8, body, comment_body) orelse 0;
    ok = l.check("1c. read back with gh api, the comment is the approved bytes", same, "{d} bytes approved, {d} read back{s}", .{ comment_body.len, body.len, if (same) ", identical" else std.fmt.allocPrint(a, ", first difference at byte {d}", .{first_diff}) catch "" }) and ok;
    return ok;
}

fn stepMerge(l: *Live) !bool {
    const a = l.mem();
    const pr = try l.openPr(a, "merge");
    const seq = try l.request(a, .{ .merge = .{ .repo = l.repo, .pr = pr.number, .method = .squash } });
    defer l.events(seq);
    var v = try l.view(a, seq);
    const ci_only = v.conditions.len == 1 and v.conditions[0] == .ci;
    var ok = l.check("2a. the merge needs the user, pinned to the PR's head, with the ci condition", v.status == .pending and v.ask != null and std.ascii.eqlIgnoreCase(v.head, pr.head) and ci_only, "status {t}, ask {d}, head {s} (PR at {s}), conditions {d}", .{ v.status, v.ask orelse 0, short(v.head), short(pr.head), v.conditions.len });
    const ask = v.ask orelse return false;
    const approved = try a.dupe(u8, v.head);
    try l.decide(a, ask, true, null);
    v = try l.view(a, seq);
    ok = l.check("2b. approved, it waits on its conditions", v.status == .waiting, "{t}", .{v.status}) and ok;
    v = try l.waitFor(a, seq, &.{ .done, .failed, .cancelled, .unknown, .pending, .denied }, 8 * 60_000);
    ok = l.check("2c. once the checks pass, the poller merges it: done at the approved head", v.status == .done and std.ascii.eqlIgnoreCase(v.detail, approved), "{t}: {s}", .{ v.status, v.detail }) and ok;
    const s = try l.prState(a, pr.number);
    ok = l.check("2d. GitHub shows the PR merged at the approved head, its checks passed", std.mem.eql(u8, s.state, "MERGED") and std.ascii.eqlIgnoreCase(s.head, approved) and s.checks > 0 and s.pending == 0 and s.failed == 0, "state {s}, head {s}, approved {s}, merge commit {s}, checks {d} ({d} pending, {d} failed)", .{ s.state, short(s.head), short(approved), short(s.merge_commit), s.checks, s.pending, s.failed }) and ok;
    return ok;
}

fn stepReapproval(l: *Live) !bool {
    const a = l.mem();
    const pr = try l.openPr(a, "reapprove");
    const seq = try l.request(a, .{ .merge = .{ .repo = l.repo, .pr = pr.number, .method = .squash } });
    defer l.events(seq);
    var v = try l.view(a, seq);
    var ok = l.check("3a. the merge needs the user, pinned to the PR's head", v.status == .pending and v.ask != null and std.ascii.eqlIgnoreCase(v.head, pr.head), "status {t}, ask {d}, head {s}", .{ v.status, v.ask orelse 0, short(v.head) });
    const first_ask = v.ask orelse return false;
    try l.decide(a, first_ask, true, null);
    // At once, while the checks still run (one takes 45 s), so the poller can't merge it first.
    const new_head = try l.commit(a, "reapprove", 2);
    _ = try l.git(a, &.{ "push", "-q", "origin", pr.branch });
    v = try l.view(a, seq);
    ok = l.check("3b. approved while the checks are pending, it waits", v.status == .waiting, "{t}; then {s} was pushed to {s}", .{ v.status, short(new_head), pr.branch }) and ok;
    v = try l.waitFor(a, seq, &.{ .pending, .done, .failed, .cancelled, .unknown, .running }, 4 * 60_000);
    ok = l.check("3c. the new commit sends it back to pending, pinned to the new head", v.status == .pending and std.ascii.eqlIgnoreCase(v.head, new_head), "{t}, head {s}", .{ v.status, short(v.head) }) and ok;
    const fresh = v.ask != null and v.ask.? != first_ask and has(v.ask_text, short(new_head));
    ok = l.check("3d. with a fresh ask naming the new commit", fresh, "ask {d} (the first was {d}): {s}", .{ v.ask orelse 0, first_ask, v.ask_text }) and ok;
    const ask = v.ask orelse return false;
    try l.decide(a, ask, false, deny_reason);
    v = try l.view(a, seq);
    ok = l.check("3e. denied", v.status == .denied, "{t}: {s}", .{ v.status, v.detail }) and ok;
    // Nothing merges, even once the new head's checks pass and the poller has had its passes.
    const settled = try l.checksSettled(a, pr.number, new_head, 5 * 60_000);
    l.note("  the PR's checks at {s}: {d}, {d} pending, {d} failed; waiting {d} s for the poller", .{ short(settled.head), settled.checks, settled.pending, settled.failed, 2 * poll_s + 5 });
    sleepMs((2 * poll_s + 5) * 1000);
    const s = try l.prState(a, pr.number);
    v = try l.view(a, seq);
    ok = l.check("3f. nothing merges: the PR is still open at the new head, the request still denied", std.mem.eql(u8, s.state, "OPEN") and std.ascii.eqlIgnoreCase(s.head, new_head) and v.status == .denied, "PR {s} at {s}, checks {d} ({d} pending, {d} failed); request {t}", .{ s.state, short(s.head), s.checks, s.pending, s.failed, v.status }) and ok;
    return ok;
}

fn stepPush(l: *Live) !bool {
    const a = l.mem();
    const b = try l.branchOff(a, "push");
    const seq = try l.request(a, .{ .push = .{ .cwd = l.clone, .remote = "origin", .branch = b.branch } });
    defer l.events(seq);
    var v = try l.view(a, seq);
    var ok = l.check("4a. the push needs the user, pinned to the local commit, shown as a new branch", v.status == .pending and v.ask != null and std.ascii.eqlIgnoreCase(v.head, b.head) and has(v.display, "New branch"), "status {t}, ask {d}, head {s} (local {s})", .{ v.status, v.ask orelse 0, short(v.head), short(b.head) });
    const ask = v.ask orelse return false;
    try l.decide(a, ask, true, null);
    v = try l.waitFor(a, seq, &.{ .done, .failed, .unknown }, 120_000);
    ok = l.check("4b. approved, the runner pushes it: done with the commit pushed", v.status == .done and std.ascii.eqlIgnoreCase(v.detail, b.head), "{t}: {s}", .{ v.status, v.detail }) and ok;
    const listed = try l.git(a, &.{ "ls-remote", "origin", try std.fmt.allocPrint(a, "refs/heads/{s}", .{b.branch}) });
    const remote = trim(listed[0 .. std.mem.findAny(u8, listed, " \t") orelse listed.len]);
    ok = l.check("4c. the remote branch is at the local commit", std.ascii.eqlIgnoreCase(remote, b.head), "remote {s}, local {s}", .{ if (remote.len > 0) short(remote) else "(none)", short(b.head) }) and ok;
    const mirror = try std.fs.path.join(a, &.{ l.data, "approvals", "mirror" });
    const ref = try std.fmt.allocPrint(a, "{s}{d}", .{ gh.push_refs, seq });
    const kept = l.exec(a, &.{ l.git_exe, try std.fmt.allocPrint(a, "--git-dir={s}", .{mirror}), "rev-parse", "--verify", "--quiet", ref }) catch Live.Ran{ .code = 1, .out = "", .err = "" };
    ok = l.check("4d. it went out from Pleroma's mirror, which holds the commit for it", kept.code == 0 and std.ascii.eqlIgnoreCase(trim(kept.out), b.head), "{s} {s}: {s}", .{ mirror, ref, if (kept.code == 0) short(trim(kept.out)) else "(missing)" }) and ok;
    return ok;
}

test "live: approvals against a scratch GitHub repo (real gh and git, serve's pieces without Rex)" {
    const repo = rt.env().get(repo_var) orelse "";
    if (repo.len == 0 or !gh.validRepo(repo)) {
        std.debug.print("refused: set {s} to the scratch repo, as owner/name ({s}). It is the only repo this script writes to.\n", .{ repo_var, if (repo.len == 0) "it is unset" else "it isn't owner/name" });
        return error.NoScratchRepo;
    }
    var l: Live = undefined;
    try l.init(repo);
    defer l.deinit();
    l.note("approvals live check on {s}; files in {s}", .{ repo, l.dir });
    try l.guardRepo();
    defer l.removeClone();
    defer l.cleanGitHub();
    defer l.teardown();
    l.setup() catch |err| {
        l.note("setup failed: {t}", .{err});
        return err;
    };
    l.step("1 (comment)", stepComment);
    l.step("2 (merge)", stepMerge);
    l.step("3 (re-approval)", stepReapproval);
    l.step("4 (push)", stepPush);
    l.note("", .{});
    l.note("{d} step(s) passed, {d} failed", .{ l.passed, l.failed });
    if (l.failed > 0) return error.LiveChecksFailed;
}
