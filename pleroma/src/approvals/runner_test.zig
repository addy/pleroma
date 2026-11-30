//! Tests for approvals/runner.zig: the ApprovalRunner over a real Hub and Store in a tmp folder,
//! with a Runner scripted by argv prefix standing in for gh, and the env seam with one real child.

const std = @import("std");
const builtin = @import("builtin");
const rt = @import("../rt.zig");
const log = @import("../log.zig");
const core = @import("../core/core.zig");
const event = @import("../core/event.zig");
const model = @import("../core/model.zig");
const routing = @import("../core/routing.zig");
const state_mod = @import("../core/state.zig");
const hub_mod = @import("../server/hub.zig");
const store_mod = @import("../server/store.zig");
const testkit = @import("../server/testkit.zig");
const run = @import("../rex/run.zig");
const config = @import("config.zig");
const gh = @import("gh.zig");
const runner_mod = @import("runner.zig");

const testing = std.testing;
const gpa = testing.allocator;
const Allocator = std.mem.Allocator;
const Map = std.process.Environ.Map;

const gh_exe = "G:\\gh\\gh.exe";
const git_exe = "G:\\git\\git.exe";
const head1 = "3f2a9c1d0e5b7a8c9f0e1d2c3b4a5f6e7d8c9b0a";
const head2 = "c41a7f2e3d4c5b6a7f8e9d0c1b2a3f4e5d6c7b8a";
const comment_body = "Fixed in 3f2a9c1 ✓\n";
const comment_action = "{\"kind\":\"comment\",\"repo\":\"acme/widgets\",\"number\":12,\"body\":\"Fixed in 3f2a9c1 ✓\\n\"}";
const merge_action = "{\"kind\":\"merge\",\"repo\":\"acme/widgets\",\"pr\":12,\"method\":\"squash\"}";
const every_condition = [_]model.Condition{ .ci, .reviewed, .mergeable };
const by_sabaoth: routing.Caller = .{ .agent = "sabaoth" };

const snapshot_prefix = [_][]const u8{ gh_exe, "pr", "view", "12" };
const merge_prefix = [_][]const u8{ gh_exe, "pr", "merge" };
const merge_argv = gh_exe ++ " pr merge 12 -R acme/widgets --squash --match-head-commit " ++ head1;
const comment_prefix = [_][]const u8{ gh_exe, "api", "repos/acme/widgets/issues/12/comments" };
const comment_reply = "{\"url\":\"https://api.github.com/repos/acme/widgets/issues/comments/1\",\"html_url\":\"https://github.com/acme/widgets/pull/12#issuecomment-1\"}\n";
const comment_url = "https://github.com/acme/widgets/pull/12#issuecomment-1";

const green = "[{\"__typename\":\"CheckRun\",\"name\":\"ci\",\"status\":\"COMPLETED\",\"conclusion\":\"SUCCESS\"}]";
const running_checks = "[{\"__typename\":\"CheckRun\",\"name\":\"ci\",\"status\":\"IN_PROGRESS\",\"conclusion\":\"\"}]";
const failing = "[{\"__typename\":\"CheckRun\",\"name\":\"ci\",\"status\":\"COMPLETED\",\"conclusion\":\"FAILURE\"}]";

/// gh pr view's JSON for acme/widgets #12, reviewed and mergeable, with these checks.
fn snap(comptime state: []const u8, comptime head: []const u8, comptime checks: []const u8, comptime merge_state: []const u8) []const u8 {
    return titled("Retry uploads on 502", state, head, checks, merge_state);
}

fn titled(comptime title: []const u8, comptime state: []const u8, comptime head: []const u8, comptime checks: []const u8, comptime merge_state: []const u8) []const u8 {
    return "{\"state\":\"" ++ state ++ "\",\"headRefOid\":\"" ++ head ++ "\",\"title\":\"" ++ title ++ "\",\"additions\":84,\"deletions\":12," ++
        "\"statusCheckRollup\":" ++ checks ++ ",\"reviewDecision\":\"APPROVED\",\"latestReviews\":[],\"mergeable\":\"MERGEABLE\",\"mergeStateStatus\":\"" ++ merge_state ++ "\"}";
}

// ---- a Runner scripted by argv prefix ------------------------------------------

/// Each call is answered by the first unused rule whose prefix its argv starts with (a kept
/// rule answers every time); a call no rule answers gets error.UnexpectedCall. Every call is
/// recorded with the GH_TOKEN its environment gave (null when it got serve's own), and a body
/// file a call names (body=@<path>) is read while it runs.
const Fake = struct {
    const Rule = struct {
        prefix: []const []const u8,
        code: u8 = 0,
        stdout: []const u8 = "",
        stderr: []const u8 = "",
        keep: bool = false,
        used: bool = false,
        /// The call fails with this error (error.Timeout: it ran past its timeout).
        err: ?anyerror = null,
        /// The call doesn't return until this is true, as a slow gh doesn't.
        hold: ?*std.atomic.Value(bool) = null,
        /// Runs once the call is answered, before it returns: something that happens meanwhile.
        then: ?Then = null,
    };
    const Then = struct { ctx: *anyopaque, run: *const fn (ctx: *anyopaque) void };
    const Call = struct { argv: []const u8, token: ?[]const u8 };

    mutex: std.Io.Mutex = .init,
    arena: std.heap.ArenaAllocator,
    rules: std.ArrayList(Rule) = .empty,
    calls: std.ArrayList(Call) = .empty,
    body: ?[]const u8 = null,
    /// The body file the last call that had one named.
    body_path: ?[]const u8 = null,

    fn init() Fake {
        return .{ .arena = .init(gpa) };
    }

    fn deinit(self: *Fake) void {
        self.arena.deinit();
    }

    fn runner(self: *Fake) run.Runner {
        return .{ .ctx = self, .runFn = runFn, .runEnvFn = runEnvFn };
    }

    fn on(self: *Fake, rule: Rule) void {
        self.mutex.lockUncancelable(rt.io());
        defer self.mutex.unlock(rt.io());
        self.rules.append(self.arena.allocator(), rule) catch @panic("oom");
    }

    fn runFn(ctx: ?*anyopaque, arena: Allocator, argv: []const []const u8, _: ?[]const u8, _: u32) anyerror!run.Result {
        const self: *Fake = @ptrCast(@alignCast(ctx.?));
        return self.answer(arena, argv, null);
    }

    fn runEnvFn(ctx: ?*anyopaque, arena: Allocator, argv: []const []const u8, _: ?[]const u8, _: u32, env: *const Map) anyerror!run.Result {
        const self: *Fake = @ptrCast(@alignCast(ctx.?));
        return self.answer(arena, argv, env.get("GH_TOKEN") orelse "(none)");
    }

    /// The reply is copied into the caller's arena, as ProcessRunner's is (the runner zeroes a
    /// token's output).
    fn answer(self: *Fake, arena: Allocator, argv: []const []const u8, token: ?[]const u8) anyerror!run.Result {
        const rule = try self.match(arena, argv, token);
        if (rule.hold) |h| while (!h.load(.acquire)) try rt.io().sleep(.fromMilliseconds(5), .awake);
        if (rule.then) |t| t.run(t.ctx);
        if (rule.err) |e| return e;
        return .{ .code = rule.code, .stdout = try arena.dupe(u8, rule.stdout), .stderr = try arena.dupe(u8, rule.stderr) };
    }

    /// Records the call and gives the rule that answers it (a copy, taken under the lock).
    fn match(self: *Fake, arena: Allocator, argv: []const []const u8, token: ?[]const u8) anyerror!Rule {
        _ = arena;
        self.mutex.lockUncancelable(rt.io());
        defer self.mutex.unlock(rt.io());
        const a = self.arena.allocator();
        try self.calls.append(a, .{ .argv = try std.mem.join(a, " ", argv), .token = if (token) |t| try a.dupe(u8, t) else null });
        for (argv) |arg| if (std.mem.startsWith(u8, arg, "body=@")) {
            self.body_path = try a.dupe(u8, arg["body=@".len..]);
            self.body = try std.Io.Dir.cwd().readFileAlloc(rt.io(), arg["body=@".len..], a, .limited(1 << 20));
        };
        for (argv, 0..) |arg, i| if (std.mem.eql(u8, arg, "--body-file") or std.mem.eql(u8, arg, "--notes-file")) if (i + 1 < argv.len) {
            self.body_path = try a.dupe(u8, argv[i + 1]);
            self.body = try std.Io.Dir.cwd().readFileAlloc(rt.io(), argv[i + 1], a, .limited(1 << 20));
        };
        for (self.rules.items) |*r| {
            if (r.used or !startsWith(argv, r.prefix)) continue;
            if (!r.keep) r.used = true;
            return r.*;
        }
        return error.UnexpectedCall;
    }

    fn startsWith(argv: []const []const u8, prefix: []const []const u8) bool {
        if (argv.len < prefix.len) return false;
        for (prefix, argv[0..prefix.len]) |p, x| if (!std.mem.eql(u8, p, x)) return false;
        return true;
    }

    /// How many calls began with prefix (argv joined with spaces).
    fn count(self: *Fake, prefix: []const u8) usize {
        self.mutex.lockUncancelable(rt.io());
        defer self.mutex.unlock(rt.io());
        var n: usize = 0;
        for (self.calls.items) |c| {
            if (std.mem.startsWith(u8, c.argv, prefix)) n += 1;
        }
        return n;
    }

    fn callCount(self: *Fake) usize {
        self.mutex.lockUncancelable(rt.io());
        defer self.mutex.unlock(rt.io());
        return self.calls.items.len;
    }

    fn call(self: *Fake, i: usize) Call {
        self.mutex.lockUncancelable(rt.io());
        defer self.mutex.unlock(rt.io());
        return self.calls.items[i];
    }
};

// ---- the rig: serve's hub, store and runner over a tmp data folder -------------

const View = struct { status: model.ApprovalStatus, detail: ?[]const u8, head: ?[]const u8, ask: ?u64 };

const Rig = struct {
    tmp: testing.TmpDir,
    /// The data folder, absolute.
    root: [:0]const u8,
    shared: []const u8,
    env: Map,
    fake: Fake,
    clock: testkit.ManualClock = .{},
    prng: std.Random.DefaultPrng,
    mlog: log.MemoryLog,
    st: state_mod.State = undefined,
    store: store_mod.Store = undefined,
    hub: hub_mod.Hub = undefined,
    runner: runner_mod.ApprovalRunner = undefined,
    up: bool = false,
    /// Real processes in place of the fake, with real_git as git.
    real: ?run.ProcessRunner = null,
    /// open leaves the runner's sink off the hub: no run_approval reaches it, as when serve died
    /// after the worker took a request and before anything recorded it.
    no_sink: bool = false,

    /// Approvals on with no rules, so nothing is pinned; then open.
    fn init(self: *Rig) !void {
        return self.initWith(null);
    }

    /// As init; with real_git set, children are real processes and that is git.
    fn initWith(self: *Rig, real_git: ?[]const u8) !void {
        self.* = .{
            .tmp = testing.tmpDir(.{}),
            .root = undefined,
            .shared = undefined,
            .env = Map.init(gpa),
            .fake = Fake.init(),
            .prng = .init(7),
            .mlog = .init(gpa),
        };
        self.root = try self.tmp.dir.realPathFileAlloc(rt.io(), ".", gpa);
        self.shared = try std.fs.path.join(gpa, &.{ self.root, "shared" });
        try self.env.put("PLEROMA_GH", gh_exe);
        try self.env.put("PLEROMA_GIT", real_git orelse git_exe);
        if (real_git != null) self.real = .{};
        try config.setSwitch(rt.io(), self.root, true);
        try self.open();
    }

    /// serve's start up to the runner: the State replayed from the log, the hub, and the
    /// runner made and its sink added, but not started.
    fn open(self: *Rig) !void {
        self.st = state_mod.State.init(gpa);
        var diag: store_mod.OpenDiag = .{};
        self.store = try store_mod.Store.open(gpa, rt.io(), self.root, &self.st, &diag);
        self.hub = hub_mod.Hub.init(gpa, &self.st, .{ .ctx = &self.store, .appendFn = append }, self.clock.clock(), self.prng.random(), self.mlog.log(), .{ .tick_ms = 0 }, diag.last_ts);
        const children = if (self.real) |*r| r.runner() else self.fake.runner();
        try self.runner.init(gpa, &self.hub, children, &self.env, self.root, self.shared, self.mlog.log());
        if (!self.no_sink) try self.hub.addSink(self.runner.sink());
        try self.hub.start();
        self.up = true;
    }

    /// serve's stop, in its order.
    fn close(self: *Rig) void {
        self.runner.stop();
        self.hub.stop();
        self.runner.deinit();
        self.hub.deinit();
        self.store.close();
        self.st.deinit();
        self.up = false;
    }

    /// Moves the hub's clock on by ms.
    fn advance(self: *Rig, ms: i64) void {
        self.clock.now.store(self.clock.now.load(.acquire) + ms, .release);
    }

    fn deinit(self: *Rig) void {
        if (self.up) self.close();
        self.fake.deinit();
        self.mlog.deinit();
        self.env.deinit();
        gpa.free(self.shared);
        gpa.free(self.root);
        self.tmp.cleanup();
    }

    fn append(ctx: ?*anyopaque, scratch: Allocator, lines: []const event.Line) anyerror!void {
        const s: *store_mod.Store = @ptrCast(@alignCast(ctx.?));
        return s.append(scratch, lines);
    }

    fn ok(self: *Rig, caller: routing.Caller, cmd: core.Command) !void {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        switch (try self.hub.submit(arena_state.allocator(), caller, cmd)) {
            .accepted => {},
            .refused => |r| {
                std.debug.print("refused {t}: {s}\n", .{ r.code, r.message });
                return error.TestUnexpectedResult;
            },
        }
    }

    fn summon(self: *Rig) !void {
        try self.ok(.user, .{ .summon = .{ .name = "Sabaoth", .goal = "ship the upload retries", .cwd = "C:\\w" } });
    }

    fn lastRequest(_: void, _: Allocator, st: *const state_mod.State) anyerror!u64 {
        return st.requests.items[st.requests.items.len - 1].seq;
    }

    fn file(self: *Rig, cmd: core.Command) !u64 {
        try self.ok(by_sabaoth, cmd);
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        return self.hub.query(u64, arena_state.allocator(), {}, lastRequest);
    }

    /// Sabaoth asks to post comment_body on acme/widgets #12, as @login.
    fn comment(self: *Rig, rule: model.ApprovalRule, login: []const u8) !u64 {
        return self.file(.{ .approval_request = .{
            .kind = .comment,
            .repo = "acme/widgets",
            .summary = "Comment on acme/widgets #12 · as @work-login",
            .display = "Reply on acme/widgets #12\n" ++ comment_body,
            .action = comment_action,
            .rule = rule,
            .login = login,
        } });
    }

    /// Sabaoth asks to squash acme/widgets #12 at head1, every condition by default.
    fn merge(self: *Rig, rule: model.ApprovalRule) !u64 {
        return self.file(.{ .approval_request = .{
            .kind = .merge,
            .repo = "acme/widgets",
            .summary = "Merge acme/widgets #12 · squash · as @work-login",
            .display = "Merge acme/widgets #12 · squash\n\"Retry uploads on 502\"  +84 −12",
            .action = merge_action,
            .rule = rule,
            .login = "work-login",
            .head = head1,
            .conditions = &every_condition,
        } });
    }

    /// The merge, approved with its default conditions: it waits on them.
    fn waitingMerge(self: *Rig) !u64 {
        const seq = try self.merge(.approve);
        try self.ok(.user, .{ .approval_decide = .{ .request = seq, .approve = true } });
        return seq;
    }

    fn viewOf(seq: u64, a: Allocator, st: *const state_mod.State) anyerror!View {
        const r = st.requestBySeq(seq) orelse return error.NoRequest;
        return .{
            .status = r.status,
            .detail = if (r.detail) |d| try a.dupe(u8, d) else null,
            .head = if (r.head) |h| try a.dupe(u8, h) else null,
            .ask = r.ask,
        };
    }

    fn view(self: *Rig, a: Allocator, seq: u64) !View {
        return self.hub.query(View, a, seq, viewOf);
    }

    fn status(self: *Rig, seq: u64) !model.ApprovalStatus {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        return (try self.view(arena_state.allocator(), seq)).status;
    }

    /// Waits up to ms for the request to reach want.
    fn waitStatus(self: *Rig, seq: u64, want: model.ApprovalStatus, ms: u32) !void {
        var waited: u32 = 0;
        while (waited < ms) : (waited += 10) {
            if (try self.status(seq) == want) return;
            try rt.io().sleep(.fromMilliseconds(10), .awake);
        }
        std.debug.print("request {d} is {t}, not {t}\n", .{ seq, try self.status(seq), want });
        return error.Timeout;
    }

    /// How many times needle occurs in events.jsonl.
    fn logCount(self: *Rig, needle: []const u8) !usize {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const bytes = try self.tmp.dir.readFileAlloc(rt.io(), "events.jsonl", arena_state.allocator(), .limited(16 << 20));
        return std.mem.count(u8, bytes, needle);
    }

    fn openAlertsFor(seq: u64, a: Allocator, st: *const state_mod.State) anyerror!usize {
        var n: usize = 0;
        for (try st.openAsks(a)) |k| {
            if (k.kind == .alert and k.request == seq) n += 1;
        }
        return n;
    }
};

// ---- the worker -----------------------------------------------------------------

test "a free comment posts the approved bytes from a body file and is done with its URL" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    rig.fake.on(.{ .prefix = &comment_prefix, .stdout = comment_reply });
    try rig.runner.start();
    try rig.summon();
    const seq = try rig.comment(.free, "work-login");
    try rig.waitStatus(seq, .done, 5000);

    try testing.expectEqualStrings(comment_url, (try rig.view(a, seq)).detail.?);
    try testing.expectEqualStrings(comment_body, rig.fake.body.?);
    // The body file is in Pleroma's private data, where agents can't write, and is gone after the run.
    const body_dir = try std.fs.path.join(a, &.{ rig.root, "approvals", "bodies", try std.fmt.allocPrint(a, "{d}", .{seq}) });
    const body_file = try std.fs.path.join(a, &.{ body_dir, "body.txt" });
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(rt.io(), body_dir, .{}));
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(rt.io(), try std.fs.path.join(a, &.{ rig.shared, "approvals" }), .{}));
    try testing.expectEqual(@as(usize, 1), rig.fake.callCount());
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "{s} api repos/acme/widgets/issues/12/comments -F body=@{s}", .{ gh_exe, body_file }), rig.fake.call(0).argv);
    try testing.expect(rig.fake.call(0).token == null);
}

test "a failed action is failed with the end of gh's error output" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var err_out: std.ArrayList(u8) = .empty;
    for (1..26) |i| try err_out.print(a, "line {d}\r\n", .{i});
    rig.fake.on(.{ .prefix = &comment_prefix, .code = 1, .stderr = err_out.items });
    try rig.runner.start();
    try rig.summon();
    const seq = try rig.comment(.free, "work-login");
    try rig.waitStatus(seq, .failed, 5000);

    var want: std.ArrayList(u8) = .empty;
    for (6..26) |i| try want.print(a, "{s}line {d}", .{ if (i == 6) "" else "\n", i });
    try testing.expectEqualStrings(want.items, (try rig.view(a, seq)).detail.?);
}

test "a pinned account's token reaches only the child that acts" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();

    try rig.tmp.dir.writeFile(rt.io(), .{ .sub_path = "config.json", .data = "{\"approvals\":{\"repos\":{\"acme/*\":{\"account\":\"work-login\"}}}}" });
    rig.fake.on(.{ .prefix = &.{ gh_exe, "auth", "token", "--user", "work-login" }, .stdout = "gho_probe\n" });
    rig.fake.on(.{ .prefix = &comment_prefix, .stdout = comment_reply });
    try rig.runner.start();
    try rig.summon();
    const seq = try rig.comment(.free, "work-login");
    try rig.waitStatus(seq, .done, 5000);

    try testing.expectEqual(@as(usize, 2), rig.fake.callCount());
    try testing.expectEqualStrings(gh_exe ++ " auth token --user work-login", rig.fake.call(0).argv);
    try testing.expect(rig.fake.call(0).token == null);
    try testing.expect(std.mem.startsWith(u8, rig.fake.call(1).argv, gh_exe ++ " api repos/acme/widgets/issues/12/comments"));
    try testing.expectEqualStrings("gho_probe", rig.fake.call(1).token.?);
    try testing.expect(!rig.mlog.contains("gho_probe"));
}

test "with rules that can't be read the request's own login is pinned, never gh's active one" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();

    try rig.tmp.dir.writeFile(rt.io(), .{ .sub_path = "config.json", .data = "{\"approvals\": not json" });
    rig.fake.on(.{ .prefix = &.{ gh_exe, "auth", "token", "--user", "work-login" }, .stdout = "gho_probe\n" });
    rig.fake.on(.{ .prefix = &comment_prefix, .stdout = comment_reply });
    try rig.runner.start();
    try rig.summon();
    const seq = try rig.comment(.free, "work-login");
    try rig.waitStatus(seq, .done, 5000);

    try testing.expectEqual(@as(usize, 2), rig.fake.callCount());
    try testing.expectEqualStrings(gh_exe ++ " auth token --user work-login", rig.fake.call(0).argv);
    try testing.expectEqualStrings("gho_probe", rig.fake.call(1).token.?);
}

test "a request approved as another account than the rule pins fails, and nothing runs" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    try rig.tmp.dir.writeFile(rt.io(), .{ .sub_path = "config.json", .data = "{\"approvals\":{\"repos\":{\"acme/*\":{\"account\":\"work-login\"}}}}" });
    try rig.runner.start();
    try rig.summon();
    const seq = try rig.comment(.free, "someone-else");
    try rig.waitStatus(seq, .failed, 5000);

    try testing.expectEqual(@as(usize, 0), rig.fake.callCount());
    const detail = (try rig.view(a, seq)).detail.?;
    try testing.expect(std.mem.indexOf(u8, detail, "@work-login") != null);
    try testing.expect(std.mem.indexOf(u8, detail, "@someone-else") != null);
}

/// The agent's folder in tests: absolute on this OS, as preflight requires.
const work_cwd = if (builtin.os.tag == .windows) "C:\\w" else "/w";

test "a tag goes out from the mirror only while it still points at the commit the request recorded" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const mirror = try std.fs.path.join(a, &.{ rig.root, "approvals", "mirror" });
    const git_dir = try std.fmt.allocPrint(a, "--git-dir={s}", .{mirror});
    const source = try std.fs.path.join(a, &.{ work_cwd, ".git" });
    rig.fake.on(.{ .prefix = &.{ git_exe, "-C", work_cwd, "rev-parse", "--absolute-git-dir" }, .stdout = try std.fmt.allocPrint(a, "{s}\n", .{source}), .keep = true });
    rig.fake.on(.{ .prefix = try a.dupe([]const u8, &.{ git_exe, git_dir, "rev-parse", "--is-bare-repository" }), .stdout = "true\n", .keep = true });
    rig.fake.on(.{ .prefix = try a.dupe([]const u8, &.{ git_exe, git_dir, "fetch" }), .keep = true });
    const peel = try a.dupe([]const u8, &.{ git_exe, git_dir, "rev-parse", "refs/tags/v1.2.0^{commit}" });
    rig.fake.on(.{ .prefix = peel, .stdout = head1 ++ "\n" });
    rig.fake.on(.{ .prefix = try a.dupe([]const u8, &.{ git_exe, git_dir, "push" }) });
    rig.fake.on(.{ .prefix = peel, .stdout = head2 ++ "\n" });
    rig.fake.on(.{ .prefix = try a.dupe([]const u8, &.{ git_exe, git_dir, "for-each-ref", "--format=%(refname)", "refs/tags/" }), .stdout = "refs/tags/v1.2.0\n", .keep = true });
    rig.fake.on(.{ .prefix = try a.dupe([]const u8, &.{ git_exe, git_dir, "update-ref", "--stdin" }), .keep = true });
    try rig.runner.start();
    try rig.summon();
    const tag: core.Command = .{ .approval_request = .{
        .kind = .tag,
        .repo = "acme/widgets",
        .summary = "push tag v1.2.0 to acme/widgets",
        .display = "push tag v1.2.0 to acme/widgets",
        .action = try gh.actionJson(a, .{ .tag = .{ .cwd = work_cwd, .tag = "v1.2.0", .url = "git@github.com:acme/widgets.git" } }),
        .rule = .free,
        .login = "work-login",
        .head = head1,
    } };

    const pushed = try rig.file(tag);
    try rig.waitStatus(pushed, .done, 5000);
    try testing.expectEqualStrings(head1, (try rig.view(a, pushed)).detail.?);
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "{s} {s} fetch --no-tags --no-write-fetch-head {s} +refs/tags/v1.2.0:refs/tags/v1.2.0", .{ git_exe, git_dir, source }), rig.fake.call(2).argv);
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "{s} {s} push --no-follow-tags -- git@github.com:acme/widgets.git refs/tags/v1.2.0", .{ git_exe, git_dir }), rig.fake.call(4).argv);

    const moved = try rig.file(tag);
    try rig.waitStatus(moved, .failed, 5000);
    try testing.expectEqualStrings("the tag moved since approval", (try rig.view(a, moved)).detail.?);
    // Each time the mirror's tags are dropped after use.
    try testing.expectEqual(@as(usize, 13), rig.fake.callCount());
    try testing.expectEqual(@as(usize, 2), rig.fake.count(try std.fmt.allocPrint(a, "{s} {s} update-ref --stdin", .{ git_exe, git_dir })));
    try testing.expectEqual(@as(usize, 1), rig.fake.count(try std.fmt.allocPrint(a, "{s} {s} push", .{ git_exe, git_dir })));
}

/// Runs a real git and gives its trimmed stdout, failing the test on a non-zero exit.
fn gitMust(pr: *run.ProcessRunner, a: Allocator, argv: []const []const u8) ![]const u8 {
    const res = try pr.runner().run(a, argv, null, 30_000);
    if (res.code != 0) {
        std.debug.print("git failed ({d}): {s}\n{s}\n", .{ res.code, res.stdout, res.stderr });
        return error.GitFailed;
    }
    return std.mem.trim(u8, res.stdout, " \r\n");
}

/// The commit ref names in the bare repo at dir, or null.
fn refIn(pr: *run.ProcessRunner, a: Allocator, git: []const u8, dir: []const u8, ref: []const u8) !?[]const u8 {
    const res = try pr.runner().run(a, &.{ git, try std.fmt.allocPrint(a, "--git-dir={s}", .{dir}), "rev-parse", "--verify", "-q", ref }, null, 30_000);
    return if (res.code == 0) std.mem.trim(u8, res.stdout, " \r\n") else null;
}

test "a push lands where preflight resolved, whatever the agent's repo's pushInsteadOf rules say" {
    const real_git = if (builtin.os.tag == .windows) "C:\\Program Files\\Git\\cmd\\git.exe" else "/usr/bin/git";
    const found = std.Io.Dir.openFileAbsolute(rt.io(), real_git, .{}) catch return error.SkipZigTest;
    found.close(rt.io());
    var rig: Rig = undefined;
    try rig.initWith(real_git);
    defer rig.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var pr: run.ProcessRunner = .{};

    // Two bare "remotes", S (where preflight resolved the push) and W, and the agent's repo
    // with a subfolder and a linked worktree.
    const base = try a.dupe(u8, rig.root);
    std.mem.replaceScalar(u8, base, '\\', '/');
    const s_repo = try std.fmt.allocPrint(a, "{s}/S.git", .{base});
    const w_repo = try std.fmt.allocPrint(a, "{s}/W.git", .{base});
    const work = try std.fmt.allocPrint(a, "{s}/work", .{base});
    const sub = try std.fmt.allocPrint(a, "{s}/work/sub", .{base});
    const wt = try std.fmt.allocPrint(a, "{s}/wt", .{base});
    const mirror = try std.fs.path.join(a, &.{ rig.root, "approvals", "mirror" });
    const id = [_][]const u8{ "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false", "-c", "tag.gpgsign=false" };
    _ = try gitMust(&pr, a, &.{ real_git, "init", "-q", "--bare", s_repo });
    _ = try gitMust(&pr, a, &.{ real_git, "init", "-q", "--bare", w_repo });
    _ = try gitMust(&pr, a, &.{ real_git, "init", "-q", work });
    try rig.tmp.dir.createDirPath(rt.io(), "work/sub");
    try rig.tmp.dir.writeFile(rt.io(), .{ .sub_path = "work/sub/a.txt", .data = "a\n" });
    _ = try gitMust(&pr, a, &.{ real_git, "-C", work, "add", "-A" });
    _ = try gitMust(&pr, a, &(.{ real_git, "-C", work } ++ id ++ .{ "commit", "-q", "-m", "one" }));
    const sha = try a.dupe(u8, try gitMust(&pr, a, &.{ real_git, "-C", work, "rev-parse", "HEAD" }));
    // The agent's repo sends anything for S on to W, as a chain of pushInsteadOf rules.
    _ = try gitMust(&pr, a, &.{ real_git, "-C", work, "remote", "add", "origin", "x:" });
    _ = try gitMust(&pr, a, &.{ real_git, "-C", work, "config", try std.fmt.allocPrint(a, "url.{s}.pushInsteadOf", .{s_repo}), "x:" });
    _ = try gitMust(&pr, a, &.{ real_git, "-C", work, "config", try std.fmt.allocPrint(a, "url.{s}.pushInsteadOf", .{w_repo}), s_repo });
    _ = try gitMust(&pr, a, &.{ real_git, "-C", work, "push", "-q", "--", s_repo, try std.fmt.allocPrint(a, "{s}:refs/heads/control", .{sha}) });
    try testing.expectEqualStrings(sha, (try refIn(&pr, a, real_git, w_repo, "refs/heads/control")).?);
    try testing.expect((try refIn(&pr, a, real_git, s_repo, "refs/heads/control")) == null);

    rig.runner.keep_push_refs = 1;
    try rig.runner.start();
    try rig.summon();
    // From a subfolder of the repo.
    const push = try rig.file(.{ .approval_request = .{
        .kind = .push,
        .repo = "acme/widgets",
        .summary = "push to feat/x",
        .display = "push to feat/x",
        .action = try gh.actionJson(a, .{ .push = .{ .cwd = sub, .branch = "feat/x", .sha = sha, .url = s_repo } }),
        .rule = .free,
        .login = "work-login",
        .head = sha,
    } });
    try rig.waitStatus(push, .done, 30_000);
    try testing.expectEqualStrings(sha, (try refIn(&pr, a, real_git, s_repo, "refs/heads/feat/x")).?);
    try testing.expect((try refIn(&pr, a, real_git, w_repo, "refs/heads/feat/x")) == null);

    // From a linked worktree; the mirror keeps only the newest push ref.
    _ = try gitMust(&pr, a, &.{ real_git, "-C", work, "worktree", "add", "-q", wt, "-b", "wtb" });
    _ = try gitMust(&pr, a, &(.{ real_git, "-C", wt } ++ id ++ .{ "commit", "-q", "--allow-empty", "-m", "in the worktree" }));
    const wsha = try a.dupe(u8, try gitMust(&pr, a, &.{ real_git, "-C", wt, "rev-parse", "HEAD" }));
    const from_wt = try rig.file(.{ .approval_request = .{
        .kind = .push,
        .repo = "acme/widgets",
        .summary = "push to feat/wt",
        .display = "push to feat/wt",
        .action = try gh.actionJson(a, .{ .push = .{ .cwd = wt, .branch = "feat/wt", .sha = wsha, .url = s_repo } }),
        .rule = .free,
        .login = "work-login",
        .head = wsha,
    } });
    try rig.waitStatus(from_wt, .done, 30_000);
    try testing.expectEqualStrings(wsha, (try refIn(&pr, a, real_git, s_repo, "refs/heads/feat/wt")).?);
    try testing.expect((try refIn(&pr, a, real_git, w_repo, "refs/heads/feat/wt")) == null);
    const push_refs = try gitMust(&pr, a, &.{ real_git, try std.fmt.allocPrint(a, "--git-dir={s}", .{mirror}), "for-each-ref", "--format=%(refname)", "refs/pleroma/push/" });
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "refs/pleroma/push/{d}", .{from_wt}), push_refs);

    // A tag that moved since approval isn't pushed; one still where it was is, to S, with no
    // other tag along.
    _ = try gitMust(&pr, a, &(.{ real_git, "-C", work } ++ id ++ .{ "commit", "-q", "--allow-empty", "-m", "two" }));
    const sha2 = try a.dupe(u8, try gitMust(&pr, a, &.{ real_git, "-C", work, "rev-parse", "HEAD" }));
    _ = try gitMust(&pr, a, &(.{ real_git, "-C", work } ++ id ++ .{ "tag", "v1" }));
    _ = try gitMust(&pr, a, &(.{ real_git, "-C", work } ++ id ++ .{ "tag", "v0", sha }));
    const tag_action = try gh.actionJson(a, .{ .tag = .{ .cwd = wt, .tag = "v1", .url = s_repo } });
    var tag: core.Command = .{ .approval_request = .{ .kind = .tag, .repo = "acme/widgets", .summary = "push tag v1", .display = "push tag v1", .action = tag_action, .rule = .free, .login = "work-login", .head = sha } };
    const moved = try rig.file(tag);
    try rig.waitStatus(moved, .failed, 30_000);
    try testing.expectEqualStrings("the tag moved since approval", (try rig.view(a, moved)).detail.?);
    try testing.expect((try refIn(&pr, a, real_git, s_repo, "refs/tags/v1")) == null);
    tag.approval_request.head = sha2;
    const kept = try rig.file(tag);
    try rig.waitStatus(kept, .done, 30_000);
    try testing.expectEqualStrings(sha2, (try refIn(&pr, a, real_git, s_repo, "refs/tags/v1")).?);
    try testing.expect((try refIn(&pr, a, real_git, w_repo, "refs/tags/v1")) == null);
    try testing.expect((try refIn(&pr, a, real_git, mirror, "refs/tags/v0")) == null);
    try testing.expect((try refIn(&pr, a, real_git, mirror, "refs/tags/v1")) == null);
    try testing.expect((try refIn(&pr, a, real_git, s_repo, "refs/tags/v0")) == null);
}

// ---- the poller -------------------------------------------------------------------

test "a waiting merge with no checks yet stays waiting" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();

    rig.fake.on(.{ .prefix = &snapshot_prefix, .stdout = snap("OPEN", head1, "[]", "BLOCKED"), .keep = true });
    try rig.summon();
    const seq = try rig.waitingMerge();
    rig.runner.pollOnce();
    rig.runner.pollOnce();

    try testing.expectEqual(model.ApprovalStatus.waiting, try rig.status(seq));
    try testing.expectEqual(@as(usize, 2), rig.fake.callCount());
    try testing.expectEqualStrings(gh_exe ++ " pr view 12 -R acme/widgets --json state,headRefOid,title,additions,deletions,statusCheckRollup,reviewDecision,latestReviews,mergeable,mergeStateStatus,baseRefName", rig.fake.call(0).argv);
    try testing.expectEqual(@as(usize, 0), rig.fake.count(gh_exe ++ " pr merge"));
    try testing.expectEqual(@as(usize, 0), try rig.logCount("ci_failed"));
}

test "a merge whose checks turn green merges pinned to the approved head and is done" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    rig.fake.on(.{ .prefix = &snapshot_prefix, .stdout = snap("OPEN", head1, running_checks, "BLOCKED") });
    rig.fake.on(.{ .prefix = &snapshot_prefix, .stdout = snap("OPEN", head1, green, "CLEAN") });
    rig.fake.on(.{ .prefix = &merge_prefix, .stderr = "✓ Squashed and merged pull request acme/widgets#12 (Retry uploads on 502)\n" });
    rig.fake.on(.{ .prefix = &snapshot_prefix, .stdout = snap("MERGED", head1, green, "UNKNOWN") });
    try rig.summon();
    const seq = try rig.waitingMerge();

    rig.runner.pollOnce();
    try testing.expectEqual(model.ApprovalStatus.waiting, try rig.status(seq));
    try testing.expectEqual(@as(usize, 0), rig.fake.count(gh_exe ++ " pr merge"));

    rig.runner.pollOnce();
    const v = try rig.view(a, seq);
    try testing.expectEqual(model.ApprovalStatus.done, v.status);
    try testing.expectEqualStrings(head1, v.detail.?);
    try testing.expectEqual(@as(usize, 4), rig.fake.callCount());
    try testing.expectEqualStrings(merge_argv, rig.fake.call(2).argv);
}

test "a new head asks the user again with only the new commits, and nothing is merged" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const compare =
        \\{"status":"ahead","ahead_by":2,"total_commits":2,
        \\ "commits":[{"sha":"9be01d4c41a7f2e3d4c5b6a7f8e9d0c1b2a3f4e5","commit":{"message":"Fix flaky upload test\n\nIt raced the retry timer."}},
        \\            {"sha":"c41a7f2e3d4c5b6a7f8e9d0c1b2a3f4e5d6c7b8a","commit":{"message":"Bump retry limit to 5"}}],
        \\ "files":[{"filename":"upload.go","additions":4,"deletions":1},{"filename":"upload_test.go","additions":2,"deletions":1}]}
    ;
    rig.fake.on(.{ .prefix = &snapshot_prefix, .stdout = snap("OPEN", head2, green, "CLEAN") });
    rig.fake.on(.{ .prefix = &.{ gh_exe, "api", "repos/acme/widgets/compare/" ++ head1 ++ "..." ++ head2 }, .stdout = compare });
    try rig.summon();
    const seq = try rig.waitingMerge();
    rig.runner.pollOnce();

    const v = try rig.view(a, seq);
    try testing.expectEqual(model.ApprovalStatus.pending, v.status);
    try testing.expectEqualStrings(head2, v.head.?);
    try testing.expectEqualStrings("9be01d4 Fix flaky upload test\nc41a7f2 Bump retry limit to 5\n+6 −2 in 2 files", v.detail.?);
    try testing.expect(v.ask != null);
    try testing.expectEqual(@as(usize, 2), rig.fake.callCount());
    try testing.expectEqual(@as(usize, 0), rig.fake.count(gh_exe ++ " pr merge"));
}

test "CI failing twice on one head is reported once" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();

    rig.fake.on(.{ .prefix = &snapshot_prefix, .stdout = snap("OPEN", head1, failing, "BLOCKED"), .keep = true });
    try rig.summon();
    const seq = try rig.waitingMerge();
    rig.runner.pollOnce();
    rig.runner.pollOnce();

    try testing.expectEqual(model.ApprovalStatus.waiting, try rig.status(seq));
    try testing.expectEqual(@as(usize, 1), try rig.logCount("\"detail\":\"ci_failed\""));
    try testing.expectEqual(@as(usize, 0), rig.fake.count(gh_exe ++ " pr merge"));
}

test "a merge GitHub refuses because the head moved waits again with the approved head kept" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    rig.fake.on(.{ .prefix = &snapshot_prefix, .stdout = snap("OPEN", head1, green, "CLEAN") });
    rig.fake.on(.{ .prefix = &merge_prefix, .code = 1, .stderr = "GraphQL: Head branch was modified. Review and try the merge again. (mergePullRequest)\n" });
    rig.fake.on(.{ .prefix = &snapshot_prefix, .stdout = snap("OPEN", head2, running_checks, "BLOCKED") });
    try rig.summon();
    const seq = try rig.waitingMerge();
    rig.runner.pollOnce();

    const v = try rig.view(a, seq);
    try testing.expectEqual(model.ApprovalStatus.waiting, v.status);
    try testing.expectEqualStrings(head1, v.head.?);
    try testing.expect(std.mem.indexOf(u8, v.detail.?, "Head branch was modified") != null);
    try testing.expectEqualStrings(merge_argv, rig.fake.call(1).argv);

    // A minute on, inside the wait after a refusal, the new head goes to the user at once.
    rig.fake.on(.{ .prefix = &snapshot_prefix, .stdout = snap("OPEN", head2, running_checks, "BLOCKED") });
    rig.fake.on(.{ .prefix = &.{ gh_exe, "api", "repos/acme/widgets/compare/" ++ head1 ++ "..." ++ head2 }, .stdout = "{\"commits\":[],\"files\":[]}" });
    rig.advance(60_000);
    rig.runner.pollOnce();
    const p = try rig.view(a, seq);
    try testing.expectEqual(model.ApprovalStatus.pending, p.status);
    try testing.expectEqualStrings(head2, p.head.?);
}

test "a merge GitHub keeps refusing is tried again every 10 minutes, its reason mailed once" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();

    const refusal = "GraphQL: At least 1 approving review is required by reviewers with write access. (mergePullRequest)\n";
    // Before and after each try, and once between them; then merged.
    for (0..6) |_| rig.fake.on(.{ .prefix = &snapshot_prefix, .stdout = snap("OPEN", head1, green, "CLEAN") });
    rig.fake.on(.{ .prefix = &snapshot_prefix, .stdout = snap("MERGED", head1, green, "UNKNOWN") });
    rig.fake.on(.{ .prefix = &merge_prefix, .code = 1, .stderr = refusal });
    rig.fake.on(.{ .prefix = &merge_prefix, .code = 1, .stderr = refusal });
    rig.fake.on(.{ .prefix = &merge_prefix });
    try rig.summon();
    const seq = try rig.waitingMerge();
    const merges = gh_exe ++ " pr merge";

    rig.runner.pollOnce();
    try testing.expectEqual(model.ApprovalStatus.waiting, try rig.status(seq));
    try testing.expectEqual(@as(usize, 1), rig.fake.count(merges));
    try testing.expectEqual(@as(usize, 1), try rig.logCount("GitHub refused the merge"));
    // A minute on, while the state stays CLEAN: the PR is checked, but not merged again.
    rig.advance(60_000);
    rig.runner.pollOnce();
    try testing.expectEqual(@as(usize, 1), rig.fake.count(merges));
    try testing.expectEqual(@as(usize, 3), rig.fake.count(gh_exe ++ " pr view"));
    // Ten minutes after the refusal it is tried again; the same refusal mails nothing.
    rig.advance(runner_mod.refused_retry_ms);
    rig.runner.pollOnce();
    try testing.expectEqual(model.ApprovalStatus.waiting, try rig.status(seq));
    try testing.expectEqual(@as(usize, 2), rig.fake.count(merges));
    try testing.expectEqual(@as(usize, 1), try rig.logCount("GitHub refused the merge"));
    rig.advance(runner_mod.refused_retry_ms);
    rig.runner.pollOnce();
    try testing.expectEqual(model.ApprovalStatus.done, try rig.status(seq));
    try testing.expectEqual(@as(usize, 3), rig.fake.count(merges));
    try testing.expectEqual(@as(usize, 3), try rig.logCount("\"to\":\"running\""));
}

/// One pass over a waiting merge whose conditions hold: gh merges with exit 0 and stderr, and the
/// snapshot after it is after (null: it fails). Where the request goes, with its detail in a.
fn mergeThen(a: Allocator, stderr: []const u8, after: ?[]const u8) !View {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    rig.fake.on(.{ .prefix = &snapshot_prefix, .stdout = snap("OPEN", head1, green, "CLEAN") });
    rig.fake.on(.{ .prefix = &merge_prefix, .stderr = stderr });
    if (after) |s| {
        rig.fake.on(.{ .prefix = &snapshot_prefix, .stdout = s });
    } else rig.fake.on(.{ .prefix = &snapshot_prefix, .code = 1, .stderr = "HTTP 502: Bad Gateway\n" });
    try rig.summon();
    const seq = try rig.waitingMerge();
    rig.runner.pollOnce();
    try testing.expectEqual(@as(usize, 1), rig.fake.count(gh_exe ++ " pr merge"));
    return rig.view(a, seq);
}

test "after gh merges, the PR's state decides where the request goes, not gh's words" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    // Merged: done, with the head merged.
    const merged = try mergeThen(a, "✓ Squashed and merged pull request acme/widgets#12 (Retry uploads on 502)\n", snap("MERGED", head1, green, "UNKNOWN"));
    try testing.expectEqual(model.ApprovalStatus.done, merged.status);
    try testing.expectEqualStrings(head1, merged.detail.?);
    // gh without a TTY, as Pleroma runs it, joining the merge queue: only its warning line.
    const joined = try mergeThen(a, "! The merge strategy for main is set by the merge queue\n", snap("OPEN", head1, green, "CLEAN"));
    try testing.expectEqual(model.ApprovalStatus.queued, joined.status);
    // Already in the queue: gh exits 0 saying so.
    const already = try mergeThen(a, "! Pull request acme/widgets#12 is already queued to merge\n", snap("OPEN", head1, green, "CLEAN"));
    try testing.expectEqual(model.ApprovalStatus.queued, already.status);
    // A title can't make it done: only the PR's state does.
    const titled_merge = try mergeThen(a, "✓ Squashed and merged pull request acme/widgets#12 (merged)\n", titled("merged", "OPEN", head1, green, "CLEAN"));
    try testing.expectEqual(model.ApprovalStatus.queued, titled_merge.status);
    // Closed instead of merged: failed.
    const closed = try mergeThen(a, "", snap("CLOSED", head1, green, "UNKNOWN"));
    try testing.expectEqual(model.ApprovalStatus.failed, closed.status);
    try testing.expectEqualStrings("GitHub closed the PR without merging", closed.detail.?);
    // No snapshot to be had: queued, for the poller to follow, never done.
    const unknown = try mergeThen(a, "", null);
    try testing.expectEqual(model.ApprovalStatus.queued, unknown.status);
}

test "a PR merged after the approval without a merge Pleroma saw through is done as one Pleroma didn't confirm" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    // gh exits 0 for a PR that is already merged (spike S4); the snapshot after it says merged.
    const already = try mergeThen(a, "! Pull request acme/widgets#12 was already merged\n", snap("MERGED", head1, green, "UNKNOWN"));
    try testing.expectEqual(model.ApprovalStatus.done, already.status);
    try testing.expectEqualStrings("merged on GitHub (Pleroma didn't confirm it ran this merge) at head 3f2a9c1", already.detail.?);
    // A read that still shows it open waits, with no mail: the poller's next snapshot decides.
    const stale = try mergeThen(a, "! Pull request acme/widgets#12 was already merged\n", snap("OPEN", head1, green, "CLEAN"));
    try testing.expectEqual(model.ApprovalStatus.waiting, stale.status);
    try testing.expect(stale.detail == null);

    // The poller finds a waiting merge's PR merged, at another head: done as such, nothing merged.
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    rig.fake.on(.{ .prefix = &snapshot_prefix, .stdout = snap("MERGED", head2, green, "UNKNOWN") });
    try rig.summon();
    const seq = try rig.waitingMerge();
    rig.runner.pollOnce();
    const v = try rig.view(a, seq);
    try testing.expectEqual(model.ApprovalStatus.done, v.status);
    try testing.expectEqualStrings("merged on GitHub (Pleroma didn't confirm it ran this merge) at head c41a7f2, not the approved 3f2a9c1", v.detail.?);
    try testing.expectEqual(@as(usize, 0), rig.fake.count(gh_exe ++ " pr merge"));
}

test "a merge whose gh timed out with the PR open waits, and once GitHub shows it merged it is done as unconfirmed" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    // Pleroma's own merge: gh runs past its timeout, and the PR still reads open after it.
    rig.fake.on(.{ .prefix = &snapshot_prefix, .stdout = snap("OPEN", head1, green, "CLEAN") });
    rig.fake.on(.{ .prefix = &merge_prefix, .err = error.Timeout });
    rig.fake.on(.{ .prefix = &snapshot_prefix, .stdout = snap("OPEN", head1, green, "CLEAN") });
    // GitHub finishes that merge later: the next pass finds it merged.
    rig.fake.on(.{ .prefix = &snapshot_prefix, .stdout = snap("MERGED", head1, green, "UNKNOWN") });
    try rig.summon();
    const seq = try rig.waitingMerge();

    rig.runner.pollOnce();
    const w = try rig.view(a, seq);
    try testing.expectEqual(model.ApprovalStatus.waiting, w.status);
    try testing.expect(w.detail == null);
    rig.runner.pollOnce();

    // Pleroma may well have made it, so the detail claims neither its merge nor someone else's.
    const v = try rig.view(a, seq);
    try testing.expectEqual(model.ApprovalStatus.done, v.status);
    try testing.expectEqualStrings("merged on GitHub (Pleroma didn't confirm it ran this merge) at head 3f2a9c1", v.detail.?);
    try testing.expectEqual(@as(usize, 1), rig.fake.count(gh_exe ++ " pr merge"));
}

test "a done review records its PR's URL, as gh pr review prints none without a TTY" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    rig.fake.on(.{ .prefix = &.{ gh_exe, "pr", "review" } });
    try rig.runner.start();
    try rig.summon();
    const seq = try rig.file(.{ .approval_request = .{
        .kind = .review,
        .repo = "acme/widgets",
        .summary = "review (comment) acme/widgets#12 as @work-login",
        .display = "review (comment) acme/widgets#12 as @work-login\n" ++ comment_body,
        .action = "{\"kind\":\"review\",\"repo\":\"acme/widgets\",\"pr\":12,\"event\":\"comment\",\"body\":\"Fixed in 3f2a9c1 ✓\\n\"}",
        .rule = .free,
        .login = "work-login",
    } });
    try rig.waitStatus(seq, .done, 5000);

    try testing.expectEqualStrings("https://github.com/acme/widgets/pull/12", (try rig.view(a, seq)).detail.?);
    try testing.expectEqualStrings(comment_body, rig.fake.body.?);
}

test "a pinned merge's snapshot, compare and merge all act as the pinned account" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();

    try rig.tmp.dir.writeFile(rt.io(), .{ .sub_path = "config.json", .data = "{\"approvals\":{\"repos\":{\"acme/*\":{\"account\":\"work-login\"}}}}" });
    rig.fake.on(.{ .prefix = &.{ gh_exe, "auth", "token", "--user", "work-login" }, .stdout = "gho_probe\n", .keep = true });
    rig.fake.on(.{ .prefix = &snapshot_prefix, .stdout = snap("OPEN", head2, green, "CLEAN") });
    rig.fake.on(.{ .prefix = &.{ gh_exe, "api", "repos/acme/widgets/compare/" ++ head1 ++ "..." ++ head2 }, .stdout = "{\"commits\":[],\"files\":[]}" });
    rig.fake.on(.{ .prefix = &snapshot_prefix, .stdout = snap("OPEN", head2, green, "CLEAN") });
    rig.fake.on(.{ .prefix = &merge_prefix });
    rig.fake.on(.{ .prefix = &snapshot_prefix, .stdout = snap("MERGED", head2, green, "UNKNOWN") });
    try rig.summon();
    const seq = try rig.waitingMerge();

    rig.runner.pollOnce();
    try testing.expectEqual(model.ApprovalStatus.pending, try rig.status(seq));
    try rig.ok(.user, .{ .approval_decide = .{ .request = seq, .approve = true } });
    rig.runner.pollOnce();
    try testing.expectEqual(model.ApprovalStatus.done, try rig.status(seq));

    try testing.expectEqual(@as(usize, 7), rig.fake.callCount());
    for (0..7) |i| {
        const c = rig.fake.call(i);
        if (std.mem.startsWith(u8, c.argv, gh_exe ++ " auth token")) {
            try testing.expect(c.token == null);
        } else {
            try testing.expectEqualStrings("gho_probe", c.token.?);
        }
    }
    try testing.expectEqual(@as(usize, 2), rig.fake.count(gh_exe ++ " auth token --user work-login"));
    try testing.expectEqual(@as(usize, 1), rig.fake.count(gh_exe ++ " api repos/acme/widgets/compare/"));
    try testing.expectEqualStrings(gh_exe ++ " pr merge 12 -R acme/widgets --squash --match-head-commit " ++ head2, rig.fake.call(5).argv);
}

test "a waiting merge whose PR was closed is cancelled" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();

    rig.fake.on(.{ .prefix = &snapshot_prefix, .stdout = snap("CLOSED", head1, green, "UNKNOWN") });
    try rig.summon();
    const seq = try rig.waitingMerge();
    rig.runner.pollOnce();

    const v = try rig.view(arena_state.allocator(), seq);
    try testing.expectEqual(model.ApprovalStatus.cancelled, v.status);
    try testing.expectEqualStrings("the pull request was closed", v.detail.?);
    try testing.expectEqual(@as(usize, 0), rig.fake.count(gh_exe ++ " pr merge"));
}

test "a queued merge with a new head waits again, its approved head kept" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();

    rig.fake.on(.{ .prefix = &snapshot_prefix, .stdout = snap("OPEN", head1, green, "CLEAN") });
    rig.fake.on(.{ .prefix = &merge_prefix, .stderr = "! The merge strategy for main is set by the merge queue\n" });
    rig.fake.on(.{ .prefix = &snapshot_prefix, .stdout = snap("OPEN", head1, green, "CLEAN") });
    rig.fake.on(.{ .prefix = &snapshot_prefix, .stdout = snap("OPEN", head2, running_checks, "BLOCKED") });
    try rig.summon();
    const seq = try rig.waitingMerge();
    rig.runner.pollOnce();
    try testing.expectEqual(model.ApprovalStatus.queued, try rig.status(seq));
    rig.runner.pollOnce();

    const v = try rig.view(arena_state.allocator(), seq);
    try testing.expectEqual(model.ApprovalStatus.waiting, v.status);
    try testing.expectEqualStrings(head1, v.head.?);
    try testing.expectEqualStrings("New commits took it out of the merge queue.", v.detail.?);
    try testing.expectEqual(@as(usize, 1), rig.fake.count(gh_exe ++ " pr merge"));
}

test "a merge GitHub puts in its merge queue is queued, then done once merged" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();

    rig.fake.on(.{ .prefix = &snapshot_prefix, .stdout = snap("OPEN", head1, green, "CLEAN") });
    rig.fake.on(.{ .prefix = &merge_prefix, .stderr = "! The merge strategy for main is set by the merge queue\n" });
    rig.fake.on(.{ .prefix = &snapshot_prefix, .stdout = snap("OPEN", head1, green, "CLEAN") });
    rig.fake.on(.{ .prefix = &snapshot_prefix, .stdout = snap("OPEN", head1, green, "CLEAN") });
    rig.fake.on(.{ .prefix = &snapshot_prefix, .stdout = snap("MERGED", head1, green, "UNKNOWN") });
    try rig.summon();
    const seq = try rig.waitingMerge();

    rig.runner.pollOnce();
    try testing.expectEqual(model.ApprovalStatus.queued, try rig.status(seq));
    rig.runner.pollOnce();
    try testing.expectEqual(model.ApprovalStatus.queued, try rig.status(seq));
    rig.runner.pollOnce();
    try testing.expectEqual(model.ApprovalStatus.done, try rig.status(seq));
    try testing.expectEqual(@as(usize, 1), rig.fake.count(gh_exe ++ " pr merge"));
}

// ---- boot ---------------------------------------------------------------------------

test "at boot a comment left running is unknown and isn't posted again" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();

    // No runner sees the request, as when serve died after the worker took it: nothing records
    // that it never started, so it may have happened.
    rig.close();
    rig.no_sink = true;
    try rig.open();
    try rig.summon();
    const seq = try rig.comment(.free, "work-login");
    try testing.expectEqual(model.ApprovalStatus.running, try rig.status(seq));
    rig.close();
    rig.no_sink = false;

    try rig.open();
    try rig.runner.start();
    try testing.expectEqual(model.ApprovalStatus.unknown, try rig.status(seq));
    try testing.expectEqual(@as(usize, 1), try rig.hub.query(usize, arena_state.allocator(), seq, Rig.openAlertsFor));
    try testing.expectEqual(@as(usize, 0), rig.fake.callCount());
}

test "at boot a merge left running that GitHub shows merged is done" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();

    try rig.summon();
    const seq = try rig.merge(.free);
    try testing.expectEqual(model.ApprovalStatus.running, try rig.status(seq));
    rig.close();

    rig.fake.on(.{ .prefix = &snapshot_prefix, .stdout = snap("MERGED", head1, green, "UNKNOWN") });
    try rig.open();
    try rig.runner.start();
    try testing.expectEqual(model.ApprovalStatus.done, try rig.status(seq));
    try testing.expectEqual(@as(usize, 1), rig.fake.callCount());
    try testing.expectEqual(@as(usize, 0), rig.fake.count(gh_exe ++ " pr merge"));
}

test "at boot a merge left running that isn't merged waits again, with no mail" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();

    try rig.summon();
    const seq = try rig.merge(.free);
    try testing.expectEqual(model.ApprovalStatus.running, try rig.status(seq));
    rig.close();

    rig.fake.on(.{ .prefix = &snapshot_prefix, .stdout = snap("OPEN", head1, green, "CLEAN") });
    try rig.open();
    try rig.runner.start();
    const v = try rig.view(arena_state.allocator(), seq);
    try testing.expectEqual(model.ApprovalStatus.waiting, v.status);
    try testing.expect(v.detail == null);
    try testing.expectEqualStrings(head1, v.head.?);
    try testing.expectEqual(@as(usize, 1), rig.fake.callCount());
    try testing.expectEqual(@as(usize, 0), try rig.logCount("GitHub refused the merge"));
}

// ---- the env seam -------------------------------------------------------------------

test "a ProcessRunner gives runEnv's environment to that child alone" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var env = try rt.env().clone(gpa);
    defer env.deinit();
    try env.put("GH_TOKEN", "probe-token");
    var pr: run.ProcessRunner = .{};
    const argv: []const []const u8 = if (builtin.os.tag == .windows)
        &.{ "cmd", "/d", "/c", "echo %GH_TOKEN%" }
    else
        &.{ "/bin/sh", "-c", "echo \"$GH_TOKEN\"" };
    const with = try pr.runner().runEnv(a, argv, null, 10_000, &env);
    try testing.expectEqualStrings("probe-token", std.mem.trim(u8, with.stdout, " \r\n"));
    const without = try pr.runner().run(a, argv, null, 10_000);
    try testing.expect(std.mem.indexOf(u8, without.stdout, "probe-token") == null);

    var plain: Fake = .init();
    defer plain.deinit();
    const no_env: run.Runner = .{ .ctx = &plain, .runFn = Fake.runFn };
    try testing.expectError(error.EnvUnsupported, no_env.runEnv(a, argv, null, 10_000, &env));
}

/// One pass over a waiting merge whose conditions hold, but which gh refuses with stderr.
fn refusedWith(a: Allocator, stderr: []const u8) !View {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    rig.fake.on(.{ .prefix = &snapshot_prefix, .stdout = snap("OPEN", head1, green, "CLEAN") });
    rig.fake.on(.{ .prefix = &merge_prefix, .code = 1, .stderr = stderr });
    rig.fake.on(.{ .prefix = &snapshot_prefix, .stdout = snap("OPEN", head1, green, "CLEAN") });
    try rig.summon();
    const seq = try rig.waitingMerge();
    rig.runner.pollOnce();
    return rig.view(a, seq);
}

test "a merge refused for an out-of-date branch or open review threads waits, it doesn't fail" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const refusals = [_][]const u8{
        "GraphQL: Head branch is not up to date with the base branch. (mergePullRequest)\n",
        "X Pull request acme/widgets#12 is not up to date with the base branch\n",
        "GraphQL: Branch is out-of-date. (mergePullRequest)\n",
        "GraphQL: All comments must be resolved: unresolved review threads. (mergePullRequest)\n",
        "GraphQL: Waiting for conversation resolution. (mergePullRequest)\n",
        "GraphQL: Review required from a code owner. (mergePullRequest)\n",
        "GraphQL: Required status check \"build\" is expected. (mergePullRequest)\n",
    };
    for (refusals) |stderr| {
        const v = try refusedWith(a, stderr);
        try testing.expectEqual(model.ApprovalStatus.waiting, v.status);
    }
}

test "a failing check an ignore_checks pattern names doesn't hold the merge back" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    try rig.tmp.dir.writeFile(rt.io(), .{ .sub_path = "config.json", .data = "{\"approvals\":{\"repos\":{\"acme/*\":{\"ignore_checks\":[\"preview-*\"]}}}}" });
    const checks = "[{\"__typename\":\"CheckRun\",\"name\":\"ci\",\"status\":\"COMPLETED\",\"conclusion\":\"SUCCESS\"},{\"__typename\":\"CheckRun\",\"name\":\"preview-deploy\",\"status\":\"COMPLETED\",\"conclusion\":\"FAILURE\"}]";
    rig.fake.on(.{ .prefix = &snapshot_prefix, .stdout = snap("OPEN", head1, checks, "UNSTABLE") });
    rig.fake.on(.{ .prefix = &merge_prefix });
    rig.fake.on(.{ .prefix = &snapshot_prefix, .stdout = snap("MERGED", head1, checks, "UNKNOWN") });
    try rig.summon();
    const seq = try rig.waitingMerge();
    rig.runner.pollOnce();
    try testing.expectEqual(model.ApprovalStatus.done, try rig.status(seq));
    try testing.expectEqual(@as(usize, 0), try rig.logCount("ci_failed"));
}

// ---- final review fixes (core) ------------------------------------------------------

test "a comment whose gh runs past its timeout is unknown, not failed, so it isn't posted twice" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    rig.fake.on(.{ .prefix = &comment_prefix, .err = error.Timeout });
    try rig.runner.start();
    try rig.summon();
    const seq = try rig.comment(.free, "work-login");
    try rig.waitStatus(seq, .unknown, 5000);
    try testing.expect(std.mem.indexOf(u8, (try rig.view(a, seq)).detail.?, "didn't finish within 120 s") != null);
    try testing.expectEqual(@as(usize, 1), try rig.hub.query(usize, a, seq, Rig.openAlertsFor));
    try testing.expectEqual(@as(usize, 1), rig.fake.callCount());
    // Its body file goes even so.
    const body_dir = try std.fs.path.join(a, &.{ rig.root, "approvals", "bodies", try std.fmt.allocPrint(a, "{d}", .{seq}) });
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(rt.io(), body_dir, .{}));
}

test "a push whose git push runs past its timeout is unknown; a fetch that does is failed" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const mirror = try std.fs.path.join(a, &.{ rig.root, "approvals", "mirror" });
    const git_dir = try std.fmt.allocPrint(a, "--git-dir={s}", .{mirror});
    const source = try std.fs.path.join(a, &.{ work_cwd, ".git" });
    rig.fake.on(.{ .prefix = &.{ git_exe, "-C", work_cwd, "rev-parse", "--absolute-git-dir" }, .stdout = try std.fmt.allocPrint(a, "{s}\n", .{source}), .keep = true });
    rig.fake.on(.{ .prefix = try a.dupe([]const u8, &.{ git_exe, git_dir, "rev-parse", "--is-bare-repository" }), .stdout = "true\n", .keep = true });
    rig.fake.on(.{ .prefix = try a.dupe([]const u8, &.{ git_exe, git_dir, "fetch" }) });
    rig.fake.on(.{ .prefix = try a.dupe([]const u8, &.{ git_exe, git_dir, "push" }), .err = error.Timeout });
    rig.fake.on(.{ .prefix = try a.dupe([]const u8, &.{ git_exe, git_dir, "fetch" }), .err = error.Timeout });
    rig.fake.on(.{ .prefix = try a.dupe([]const u8, &.{ git_exe, git_dir, "for-each-ref" }), .keep = true });
    try rig.runner.start();
    try rig.summon();
    const push: core.Command = .{ .approval_request = .{
        .kind = .push,
        .repo = "acme/widgets",
        .summary = "push to feat/x",
        .display = "push to feat/x",
        .action = try gh.actionJson(a, .{ .push = .{ .cwd = work_cwd, .branch = "feat/x", .sha = head1, .url = "git@github.com:acme/widgets.git" } }),
        .rule = .free,
        .login = "work-login",
        .head = head1,
    } };
    const pushed = try rig.file(push);
    try rig.waitStatus(pushed, .unknown, 5000);
    // Nothing went out if the fetch didn't finish: that one is failed.
    const fetched = try rig.file(push);
    try rig.waitStatus(fetched, .failed, 5000);
    try testing.expectEqual(@as(usize, 1), rig.fake.count(try std.fmt.allocPrint(a, "{s} {s} push", .{ git_exe, git_dir })));
}

test "a request still queued when Pleroma stops is failed at the next start as never run" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var hold = std.atomic.Value(bool).init(false);
    rig.fake.on(.{ .prefix = &comment_prefix, .stdout = comment_reply, .hold = &hold });
    rig.fake.on(.{ .prefix = &comment_prefix, .stdout = comment_reply });
    try rig.runner.start();
    try rig.summon();
    const first = try rig.comment(.free, "work-login");
    var waited: u32 = 0;
    while (rig.fake.callCount() == 0 and waited < 5000) : (waited += 5) try rt.io().sleep(.fromMilliseconds(5), .awake);
    try testing.expectEqual(@as(usize, 1), rig.fake.callCount());
    // The second waits behind the first, whose gh is still running when stop begins.
    const second = try rig.comment(.free, "work-login");
    const stopper = try std.Thread.spawn(.{}, runner_mod.ApprovalRunner.stop, .{&rig.runner});
    waited = 0;
    while (rig.runner.phase.load(.acquire) != .closing and waited < 5000) : (waited += 5) try rt.io().sleep(.fromMilliseconds(5), .awake);
    hold.store(true, .release);
    stopper.join();
    try testing.expectEqual(model.ApprovalStatus.done, try rig.status(first));
    try testing.expectEqual(model.ApprovalStatus.running, try rig.status(second));
    rig.close();

    try rig.open();
    try rig.runner.start();
    const v = try rig.view(a, second);
    try testing.expectEqual(model.ApprovalStatus.failed, v.status);
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "Pleroma stopped before it ran request {d}; nothing was done.", .{second}), v.detail.?);
    try testing.expectEqual(@as(usize, 0), try rig.hub.query(usize, a, second, Rig.openAlertsFor));
    try testing.expectEqual(@as(usize, 1), rig.fake.callCount());
}

test "a request that reaches the runner while it is stopped is failed at the next start as never run" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    // The runner isn't started: run_approval reaches it and is dropped.
    try rig.summon();
    const seq = try rig.comment(.free, "work-login");
    try testing.expectEqual(model.ApprovalStatus.running, try rig.status(seq));
    rig.close();

    try rig.open();
    try rig.runner.start();
    const v = try rig.view(a, seq);
    try testing.expectEqual(model.ApprovalStatus.failed, v.status);
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "Pleroma stopped before it ran request {d}; nothing was done.", .{seq}), v.detail.?);
    try testing.expectEqual(@as(usize, 0), rig.fake.callCount());
    // The record is used once: a later start finds nothing left to settle.
    rig.close();
    try rig.open();
    try rig.runner.start();
    try testing.expectEqual(model.ApprovalStatus.failed, try rig.status(seq));
}

test "a pending merge whose PR merges or closes on GitHub ends, and its ask closes; an open one waits for the user" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    try rig.summon();
    const merged = try rig.merge(.approve);
    rig.fake.on(.{ .prefix = &snapshot_prefix, .stdout = snap("MERGED", head1, green, "UNKNOWN") });
    rig.runner.pollOnce();
    const mv = try rig.view(a, merged);
    try testing.expectEqual(model.ApprovalStatus.done, mv.status);
    try testing.expect(std.mem.indexOf(u8, mv.detail.?, "not by Pleroma") != null);
    try testing.expect(mv.ask == null);

    const closed = try rig.merge(.approve);
    rig.fake.on(.{ .prefix = &snapshot_prefix, .stdout = snap("CLOSED", head1, green, "UNKNOWN") });
    rig.runner.pollOnce();
    const cv = try rig.view(a, closed);
    try testing.expectEqual(model.ApprovalStatus.cancelled, cv.status);
    try testing.expectEqualStrings("the pull request was closed", cv.detail.?);
    try testing.expect(cv.ask == null);

    // Still open, even with a new head: it stays pending for the user, and nothing else runs.
    const open = try rig.merge(.approve);
    rig.fake.on(.{ .prefix = &snapshot_prefix, .stdout = snap("OPEN", head2, green, "CLEAN") });
    const before = rig.fake.callCount();
    rig.runner.pollOnce();
    const ov = try rig.view(a, open);
    try testing.expectEqual(model.ApprovalStatus.pending, ov.status);
    try testing.expectEqualStrings(head1, ov.head.?);
    try testing.expect(ov.ask != null);
    try testing.expectEqual(before + 1, rig.fake.callCount());
    try testing.expectEqual(@as(usize, 0), rig.fake.count(gh_exe ++ " pr merge"));
}

/// gh pr view's JSON for acme/widgets #12 as snap gives it, with a base branch.
fn based(comptime state: []const u8, comptime head: []const u8, comptime checks: []const u8, comptime merge_state: []const u8, comptime base: []const u8) []const u8 {
    return "{\"state\":\"" ++ state ++ "\",\"headRefOid\":\"" ++ head ++ "\",\"baseRefName\":\"" ++ base ++ "\",\"title\":\"Retry uploads on 502\",\"additions\":84,\"deletions\":12," ++
        "\"statusCheckRollup\":" ++ checks ++ ",\"reviewDecision\":\"APPROVED\",\"latestReviews\":[],\"mergeable\":\"MERGEABLE\",\"mergeStateStatus\":\"" ++ merge_state ++ "\"}";
}

const based_merge_action = "{\"kind\":\"merge\",\"repo\":\"acme/widgets\",\"pr\":12,\"method\":\"squash\",\"base\":\"main\"}";

test "a new base asks the user again with the head kept; approved again, it merges with no second ask" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    rig.fake.on(.{ .prefix = &snapshot_prefix, .stdout = based("OPEN", head1, green, "CLEAN", "release/2") });
    rig.fake.on(.{ .prefix = &snapshot_prefix, .stdout = based("OPEN", head1, green, "CLEAN", "release/2") });
    rig.fake.on(.{ .prefix = &merge_prefix });
    rig.fake.on(.{ .prefix = &snapshot_prefix, .stdout = based("MERGED", head1, green, "UNKNOWN", "release/2") });
    try rig.summon();
    const seq = try rig.file(.{ .approval_request = .{
        .kind = .merge,
        .repo = "acme/widgets",
        .summary = "squash acme/widgets#12 into main",
        .display = "squash acme/widgets#12 into main",
        .action = based_merge_action,
        .rule = .approve,
        .login = "work-login",
        .head = head1,
        .conditions = &every_condition,
    } });
    try rig.ok(.user, .{ .approval_decide = .{ .request = seq, .approve = true } });

    rig.runner.pollOnce();
    const p = try rig.view(a, seq);
    try testing.expectEqual(model.ApprovalStatus.pending, p.status);
    try testing.expectEqualStrings("the PR's base changed from main to release/2", p.detail.?);
    try testing.expectEqualStrings(head1, p.head.?);
    try testing.expectEqual(@as(usize, 0), rig.fake.count(gh_exe ++ " pr merge"));

    try rig.ok(.user, .{ .approval_decide = .{ .request = seq, .approve = true } });
    rig.runner.pollOnce();
    try testing.expectEqual(model.ApprovalStatus.done, try rig.status(seq));
    try testing.expectEqual(@as(usize, 1), rig.fake.count(gh_exe ++ " pr merge"));
    // One ask about the base, none after the approval.
    try testing.expectEqual(@as(usize, 1), try rig.logCount("\"to\":\"pending\""));
}

test "a queued merge whose base changed waits again first" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    rig.fake.on(.{ .prefix = &snapshot_prefix, .stdout = based("OPEN", head1, green, "CLEAN", "main") });
    rig.fake.on(.{ .prefix = &merge_prefix, .stderr = "! The merge strategy for main is set by the merge queue\n" });
    rig.fake.on(.{ .prefix = &snapshot_prefix, .stdout = based("OPEN", head1, green, "CLEAN", "main") });
    rig.fake.on(.{ .prefix = &snapshot_prefix, .stdout = based("OPEN", head1, green, "CLEAN", "release/2") });
    rig.fake.on(.{ .prefix = &snapshot_prefix, .stdout = based("OPEN", head1, green, "CLEAN", "release/2") });
    try rig.summon();
    const seq = try rig.file(.{ .approval_request = .{
        .kind = .merge,
        .repo = "acme/widgets",
        .summary = "squash acme/widgets#12 into main",
        .display = "squash acme/widgets#12 into main",
        .action = based_merge_action,
        .rule = .approve,
        .login = "work-login",
        .head = head1,
        .conditions = &every_condition,
    } });
    try rig.ok(.user, .{ .approval_decide = .{ .request = seq, .approve = true } });
    rig.runner.pollOnce();
    try testing.expectEqual(model.ApprovalStatus.queued, try rig.status(seq));
    rig.runner.pollOnce();
    const w = try rig.view(a, seq);
    try testing.expectEqual(model.ApprovalStatus.waiting, w.status);
    try testing.expectEqualStrings("the PR's base changed from main to release/2.", w.detail.?);
    rig.runner.pollOnce();
    try testing.expectEqual(model.ApprovalStatus.pending, try rig.status(seq));
    try testing.expectEqual(@as(usize, 1), rig.fake.count(gh_exe ++ " pr merge"));
}

/// Revokes a request as the user, from inside a gh call: the user acting while the poller works.
const Revoke = struct {
    rig: *Rig,
    seq: u64 = 0,

    fn run(ctx: *anyopaque) void {
        const self: *Revoke = @ptrCast(@alignCast(ctx));
        self.rig.ok(.user, .{ .approval_withdraw = .{ .request = self.seq } }) catch @panic("the revoke was refused");
    }
};

test "a revoke landing between the poller's snapshot and the merge's start runs nothing" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var revoke: Revoke = .{ .rig = &rig };
    rig.fake.on(.{ .prefix = &snapshot_prefix, .stdout = snap("OPEN", head1, green, "CLEAN"), .then = .{ .ctx = &revoke, .run = Revoke.run } });
    try rig.summon();
    revoke.seq = try rig.waitingMerge();
    rig.runner.pollOnce();
    const v = try rig.view(a, revoke.seq);
    try testing.expectEqual(model.ApprovalStatus.cancelled, v.status);
    try testing.expectEqualStrings("revoked by the user", v.detail.?);
    try testing.expectEqual(@as(usize, 1), rig.fake.callCount());
    try testing.expectEqual(@as(usize, 0), rig.fake.count(gh_exe ++ " pr merge"));
}
