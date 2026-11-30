//! Spawns the built exe's hook against no server, a stalled one and a live one.

const std = @import("std");
const build_options = @import("build_options");
const rt = @import("../rt.zig");
const hooks = @import("../server/hooks.zig");
const testkit = @import("../server/testkit.zig");
const classify = @import("../approvals/classify.zig");
const approvals_config = @import("../approvals/config.zig");
const run_mod = @import("../rex/run.zig");
const paths = @import("../paths.zig");
const hook_mod = @import("hook.zig");
const net = std.Io.net;

const testing = std.testing;
const io = testing.io;
const gpa = testing.allocator;

const Result = struct { code: u8, out: []const u8, err: []const u8 };

const Run = struct {
    /// PLEROMA_DATA for the child.
    data: []const u8,
    agent: ?[]const u8 = null,
    token: ?[]const u8 = null,
    stdin: []const u8 = "",
    wait_ms: u32 = 8000,
    /// Arguments after the event, such as --gated.
    args: []const []const u8 = &.{},
    /// More environment for the child.
    env: []const [2][]const u8 = &.{},
};

/// Runs "pleroma hook <kind> <event> [args]" with run's environment and stdin through
/// rex/run.zig's ProcessRunner, the runner Pleroma uses for its own children, so the same
/// test runs on Windows and POSIX. error.Timeout past run.wait_ms.
fn runHook(arena: std.mem.Allocator, kind: []const u8, ev: []const u8, run: Run) !Result {
    var env = try rt.env().clone(gpa);
    defer env.deinit();
    _ = env.swapRemove("PLEROMA_AGENT");
    _ = env.swapRemove("PLEROMA_TOKEN");
    try env.put("PLEROMA_DATA", run.data);
    if (run.agent) |a| try env.put("PLEROMA_AGENT", a);
    if (run.token) |t| try env.put("PLEROMA_TOKEN", t);
    for (run.env) |kv| try env.put(kv[0], kv[1]);
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ build_options.pleroma_exe, "hook", kind, ev });
    try argv.appendSlice(arena, run.args);
    var pr: run_mod.ProcessRunner = .{};
    const res = try pr.runner().runEnv(arena, argv.items, run.stdin, run.wait_ms, &env);
    return .{ .code = res.code, .out = res.stdout, .err = res.stderr };
}

fn expectInert(r: Result, expected: []const u8) !void {
    try testing.expectEqual(@as(u8, 0), r.code);
    try testing.expectEqualStrings(expected, r.out);
    try testing.expectEqualStrings("", r.err);
}

const claude_events = [_][]const u8{ "pre-tool", "post-tool", "stop", "prompt" };

test "with PLEROMA_AGENT unset every event prints its inert output" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const absent = try std.fs.path.join(arena, &.{ root, "absent" });

    for (claude_events) |e| {
        const want = hooks.inertOutput(.claude, hooks.parseEvent(.claude, e).?);
        try expectInert(try runHook(arena, "claude", e, .{ .data = absent }), want);
    }
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "absent", .{}));
    // An unknown pair prints nothing and exits 0.
    try expectInert(try runHook(arena, "claude", "nope", .{ .data = absent }), "");
}

test "with PLEROMA_AGENT unset a hook reads no server.json and opens no socket" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tw = try testkit.Tripwire.open();
    defer tw.deinit();
    try tw.writeServerJson(tmp.dir);
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);

    for (claude_events) |e| {
        const want = hooks.inertOutput(.claude, hooks.parseEvent(.claude, e).?);
        try expectInert(try runHook(arena, "claude", e, .{ .data = root }), want);
    }
    try testing.expect(!tw.connected(500));

    // The same wiring with an agent set does connect, so the check can see one.
    _ = try runHook(arena, "claude", "stop", .{ .data = root, .agent = "sabaoth", .token = "t", .wait_ms = 4000 });
    try testing.expect(tw.connected(500));
}

test "no server prints the inert output" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const run: Run = .{ .data = root, .agent = "sabaoth", .token = "t" };
    try expectInert(try runHook(arena, "claude", "pre-tool", run), "");
    try expectInert(try runHook(arena, "claude", "stop", run), "");
}

test "a stalled server prints the inert output within 3 s" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const addr: net.IpAddress = .{ .ip4 = .loopback(0) };
    var l = try addr.listen(io, .{});
    defer l.deinit(io);
    const text = try std.fmt.allocPrint(arena, "{{\"port\":{d},\"pid\":1,\"admin_token\":\"a\",\"version\":\"0.0.0\",\"started_ms\":1}}", .{l.socket.address.getPort()});
    try tmp.dir.writeFile(io, .{ .sub_path = "server.json", .data = text });
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);

    const start = std.Io.Timestamp.now(io, .awake);
    const r = try runHook(arena, "claude", "stop", .{ .data = root, .agent = "sabaoth", .token = "t", .wait_ms = 3000 });
    try expectInert(r, "");
    try testing.expect(start.durationTo(std.Io.Timestamp.now(io, .awake)).toMilliseconds() < 3000);
}

test "a refused token prints the inert output" {
    var ts: testkit.TestServer = undefined;
    try ts.start();
    defer ts.stop();
    try ts.world();
    try ts.ok(.{ .agent = "sabaoth/fix-auth" }, .{ .done = .{ .summary = "finished" } });
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try ts.writeServerJson(tmp.dir);
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const tok = ts.sink.token("sabaoth/fix-auth");
    const r = try runHook(arena, "claude", "stop", .{ .data = root, .agent = "sabaoth/fix-auth", .token = &tok });
    try expectInert(r, "");
}

const notice = "{\"hookSpecificOutput\":{\"hookEventName\":\"PostToolUse\",\"additionalContext\":\"\u{1F4EC} 1 new message from Sabaoth. Call pleroma_inbox.\"}}";

fn mailedWorld(ts: *testkit.TestServer) !void {
    try ts.world();
    try ts.ok(.{ .agent = "sabaoth" }, .{ .send = .{ .to = "fix-auth", .text = "one" } });
    ts.hub.drain();
}

test "a live server's decision is printed" {
    var ts: testkit.TestServer = undefined;
    try ts.start();
    defer ts.stop();
    try mailedWorld(&ts);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try ts.writeServerJson(tmp.dir);
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const tok = ts.sink.token("sabaoth/fix-auth");
    const r = try runHook(arena, "claude", "post-tool", .{ .data = root, .agent = "sabaoth/fix-auth", .token = &tok, .stdin = "{\"tool_name\":\"Bash\"}" });
    try expectInert(r, notice);
}

test "empty and huge stdin still get the decision" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const huge_len = 2 << 20;
    const head = "{\"tool_name\":\"Bash\",\"tool_response\":\"";
    const huge = try arena.alloc(u8, head.len + huge_len + 2);
    @memcpy(huge[0..head.len], head);
    @memset(huge[head.len..][0..huge_len], 'x');
    @memcpy(huge[head.len + huge_len ..][0..2], "\"}");
    const payloads = [_][]const u8{ "", huge, "not json" };

    for (payloads) |payload| {
        var ts: testkit.TestServer = undefined;
        try ts.start();
        defer ts.stop();
        try mailedWorld(&ts);
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try ts.writeServerJson(tmp.dir);
        const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
        const tok = ts.sink.token("sabaoth/fix-auth");
        const r = try runHook(arena, "claude", "post-tool", .{ .data = root, .agent = "sabaoth/fix-auth", .token = &tok, .stdin = payload });
        try expectInert(r, notice);
    }
}

test "PLEROMA_AGENT without a token prints the inert output" {
    var ts: testkit.TestServer = undefined;
    try ts.start();
    defer ts.stop();
    try mailedWorld(&ts);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // server.json holds the admin token; the relay must not use it for an agent.
    try ts.writeServerJson(tmp.dir);
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try expectInert(try runHook(arena, "claude", "stop", .{ .data = root, .agent = "sabaoth/fix-auth" }), "");
    try expectInert(try runHook(arena, "claude", "post-tool", .{ .data = root, .agent = "sabaoth/fix-auth" }), "");
}

// ---------------------------------------------------------------------------
// The approvals gate on Bash: decided in the hook process, never by the server.

/// Claude Code's PreToolUse input for a Bash command (spike S2's shape).
fn bashInput(a: std.mem.Allocator, command: []const u8, cwd: []const u8) ![]const u8 {
    return std.json.Stringify.valueAlloc(a, .{
        .session_id = "s",
        .cwd = cwd,
        .hook_event_name = "PreToolUse",
        .tool_name = "Bash",
        .tool_input = .{ .command = command, .description = "d" },
    }, .{});
}

fn denied(a: std.mem.Allocator, reason: []const u8) ![]const u8 {
    return std.json.Stringify.valueAlloc(a, .{ .hookSpecificOutput = .{ .hookEventName = "PreToolUse", .permissionDecision = "deny", .permissionDecisionReason = reason } }, .{});
}

fn deniedAs(a: std.mem.Allocator, shape: classify.Shape) ![]const u8 {
    return denied(a, classify.denyReason(shape, true));
}

/// The deny with no request tool named: requests off, a failed-closed config, or approvals off.
fn deniedGateOnly(a: std.mem.Allocator, shape: classify.Shape) ![]const u8 {
    return denied(a, classify.denyReason(shape, false));
}

const gated: []const []const u8 = &.{"--gated"};

test "a gated Bash command is denied without a server" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try approvals_config.setSwitch(io, root, true);
    const input = try bashInput(arena, "gh pr merge 1", root);
    for ([_][]const []const u8{ &.{}, gated }) |args| {
        const r = try runHook(arena, "claude", "pre-tool", .{ .data = root, .agent = "sabaoth/fix-auth", .token = "t", .stdin = input, .args = args });
        try expectInert(r, try deniedAs(arena, .merge));
    }
    // Every shape the classifier denies comes out with its reason.
    const cases = [_]struct { []const u8, classify.Shape }{
        .{ "cd x && bash -c 'gh pr comment 3 -b hi'", .comment },
        .{ "git push --force origin feat/x", .force_push },
        .{ "git push origin main", .protected_push },
        .{ "pleroma approvals off", .gate_control },
        .{ "gh pr close 12 -d", .gh_action },
        .{ "gh pr $V 1", .unreadable },
        // The hook would judge the push before the checkout runs (final review C1).
        .{ "git checkout main && git push", .push_alone },
    };
    for (cases) |c| {
        const r = try runHook(arena, "claude", "pre-tool", .{ .data = root, .agent = "sabaoth/fix-auth", .token = "t", .stdin = try bashInput(arena, c[0], root), .args = gated });
        try expectInert(r, try deniedAs(arena, c[1]));
    }
    try expectInert(try runHook(arena, "claude", "pre-tool", .{ .data = root, .agent = "sabaoth/fix-auth", .token = "t", .stdin = try bashInput(arena, "zig build test", root), .args = gated }), "");
}

test "the Bash gate never calls the server" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tw = try testkit.Tripwire.open();
    defer tw.deinit();
    try tw.writeServerJson(tmp.dir);
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try approvals_config.setSwitch(io, root, true);
    const run: Run = .{ .data = root, .agent = "sabaoth/fix-auth", .token = "t" };

    var denied_run = run;
    denied_run.stdin = try bashInput(arena, "gh pr merge 1", root);
    denied_run.args = gated;
    try expectInert(try runHook(arena, "claude", "pre-tool", denied_run), try deniedAs(arena, .merge));
    var allowed = run;
    allowed.stdin = try bashInput(arena, "git status", root);
    allowed.args = gated;
    try expectInert(try runHook(arena, "claude", "pre-tool", allowed), "");
    // With the marker on, Bash isn't relayed by the ungated pre-tool either.
    allowed.args = &.{};
    try expectInert(try runHook(arena, "claude", "pre-tool", allowed), "");
    try testing.expect(!tw.connected(500));

    // AskUserQuestion still goes to the server, so the check can see one.
    var ask = run;
    ask.stdin = "{\"tool_name\":\"AskUserQuestion\",\"tool_input\":{}}";
    ask.wait_ms = 4000;
    _ = try runHook(arena, "claude", "pre-tool", ask);
    try testing.expect(tw.connected(500));
}

test "approvals off: Bash passes" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tw = try testkit.Tripwire.open();
    defer tw.deinit();
    try tw.writeServerJson(tmp.dir);
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    for ([_][]const u8{ "gh pr merge 1", "git push --force origin main", "git status" }) |cmd| {
        const r = try runHook(arena, "claude", "pre-tool", .{ .data = root, .agent = "sabaoth/fix-auth", .token = "t", .stdin = try bashInput(arena, cmd, root) });
        try expectInert(r, "");
    }
    // Nor is Bash relayed.
    try testing.expect(!tw.connected(500));
}

test "a gated launch stays gated after approvals is turned off" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try approvals_config.setSwitch(io, root, true);
    try approvals_config.setSwitch(io, root, false);
    // With the marker gone there is no request tool to point at.
    const merge = try bashInput(arena, "gh pr merge 1", root);
    try expectInert(try runHook(arena, "claude", "pre-tool", .{ .data = root, .agent = "sabaoth/fix-auth", .token = "t", .stdin = merge, .args = gated }), try deniedGateOnly(arena, .merge));
    // With no marker the protected branches are main and master.
    for ([_][]const u8{ "git push origin main", "git push origin HEAD:master" }) |cmd| {
        const r = try runHook(arena, "claude", "pre-tool", .{ .data = root, .agent = "sabaoth/fix-auth", .token = "t", .stdin = try bashInput(arena, cmd, root), .args = gated });
        try expectInert(r, try deniedGateOnly(arena, .protected_push));
    }
    // Without --gated it is off.
    try expectInert(try runHook(arena, "claude", "pre-tool", .{ .data = root, .agent = "sabaoth/fix-auth", .token = "t", .stdin = merge }), "");
}

test "with rules approvals can't read, every branch is protected" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try approvals_config.setSwitch(io, root, true);
    try tmp.dir.writeFile(io, .{ .sub_path = "config.json", .data = "{not json" });
    const cases = [_]struct { []const u8, ?classify.Shape }{
        .{ "git push origin feat/x", .protected_push },
        .{ "git push origin HEAD:refs/heads/feat/x", .protected_push },
        .{ "git push --force-with-lease origin feat/x", .force_push },
        .{ "git push origin --delete feat/x", .delete_protected },
        .{ "git status", null },
    };
    for (cases) |c| {
        // A failed-closed config has requests off.
        const want = if (c[1]) |shape| try deniedGateOnly(arena, shape) else "";
        try expectInert(try runHook(arena, "claude", "pre-tool", .{ .data = root, .stdin = try bashInput(arena, c[0], root), .args = gated }), want);
    }
}

test "a gated hook denies what it can't read" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const unreadable = try deniedAs(arena, .unreadable);
    for ([_][]const u8{ "", "not json", "[1]", "{\"tool_input\":{\"command\":\"ls\"}}", "{\"tool_name\":\"Bash\",\"tool_input\":{}}", "{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":7}}" }) |stdin| {
        try expectInert(try runHook(arena, "claude", "pre-tool", .{ .data = root, .stdin = stdin, .args = gated }), unreadable);
    }
    // A push git has to place needs the folder.
    try expectInert(try runHook(arena, "claude", "pre-tool", .{ .data = root, .stdin = "{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"git push\"}}", .args = gated }), unreadable);
    // Another tool reaching the Bash handler is left alone (its own handler relays it).
    try expectInert(try runHook(arena, "claude", "pre-tool", .{ .data = root, .stdin = "{\"tool_name\":\"Read\",\"tool_input\":{}}", .args = gated }), "");
}

// ---------------------------------------------------------------------------
// Pushes only git can place, against a real repo and a bare remote.

const GitRig = struct {
    arena: std.mem.Allocator,
    tmp: *testing.TmpDir,
    pr: run_mod.ProcessRunner = .{},
    /// git on PATH (or PLEROMA_GIT), as paths.gitPath finds it.
    exe: []const u8,
    root: []const u8,
    work: []const u8,
    plain: []const u8,
    /// What the hook's environment adds: this git, and none of the machine's git config.
    env: [4][2][]const u8,
    /// The test's own git calls run with the same isolation.
    git_env: std.process.Environ.Map,

    /// Runs git in dir with a fixed identity and no system or global config; the call must exit 0.
    fn git(self: *GitRig, dir: []const u8, args: []const []const u8) !void {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(self.arena, &.{ self.exe, "-C", dir, "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false", "-c", "tag.gpgsign=false" });
        try argv.appendSlice(self.arena, args);
        const res = try self.pr.runner().runEnv(self.arena, argv.items, null, 30_000, &self.git_env);
        if (res.code != 0) std.debug.print("git {s} exited {d}: {s}\n", .{ args[0], res.code, res.stderr });
        try testing.expectEqual(@as(u8, 0), res.code);
    }

    fn commit(self: *GitRig, text: []const u8) !void {
        try self.tmp.dir.writeFile(io, .{ .sub_path = "work/a.txt", .data = text });
        try self.git(self.work, &.{ "add", "-A" });
        try self.git(self.work, &.{ "commit", "-q", "-m", text });
    }

    /// The hook's output for command run in cwd, gated, with approvals on.
    fn hook(self: *GitRig, cwd: []const u8, command: []const u8) !Result {
        return runHook(self.arena, "claude", "pre-tool", .{ .data = self.root, .agent = "sabaoth/fix-auth", .token = "t", .stdin = try bashInput(self.arena, command, cwd), .args = gated, .env = &self.env });
    }

    fn expect(self: *GitRig, cwd: []const u8, command: []const u8, want: ?classify.Shape) !void {
        const r = try self.hook(cwd, command);
        const out = if (want) |shape| try deniedAs(self.arena, shape) else "";
        if (!std.mem.eql(u8, out, r.out)) std.debug.print("{s}: got {s}\n", .{ command, r.out });
        try expectInert(r, out);
    }

    /// The hook's output with more environment: env goes after the rig's, so it wins.
    fn hookWith(self: *GitRig, cwd: []const u8, command: []const u8, env: []const [2][]const u8) !Result {
        const all = try std.mem.concat(self.arena, [2][]const u8, &.{ &self.env, env });
        return runHook(self.arena, "claude", "pre-tool", .{ .data = self.root, .agent = "sabaoth/fix-auth", .token = "t", .stdin = try bashInput(self.arena, command, cwd), .args = gated, .env = all });
    }

    /// A deny whose reason holds needle (a reason of the hook's own, not a shape's).
    fn expectReason(self: *GitRig, cwd: []const u8, command: []const u8, needle: []const u8) !void {
        const r = try self.hook(cwd, command);
        try testing.expectEqual(@as(u8, 0), r.code);
        try testing.expectEqualStrings("", r.err);
        const v = try std.json.parseFromSliceLeaky(std.json.Value, self.arena, r.out, .{});
        const o = v.object.get("hookSpecificOutput").?.object;
        try testing.expectEqualStrings("PreToolUse", o.get("hookEventName").?.string);
        try testing.expectEqualStrings("deny", o.get("permissionDecision").?.string);
        const reason = o.get("permissionDecisionReason").?.string;
        if (std.mem.find(u8, reason, needle) == null) std.debug.print("{s}: {s}\n", .{ command, reason });
        try testing.expect(std.mem.find(u8, reason, needle) != null);
    }
};

/// A deny that says the repo's push config can push more than the one branch.
fn expectWide(g: *GitRig, cwd: []const u8, command: []const u8) !void {
    try g.expectReason(cwd, command, "push config");
    try g.expectReason(cwd, command, "git push origin <branch>:<branch>");
}

/// work: main, feat/x and release/2 pushed with upstreams to remote.git (push.default simple), a
/// local tag v1, and feat/new checked out with no upstream. plain is a folder outside any repo.
fn gitRig(arena: std.mem.Allocator, tmp: *testing.TmpDir) !GitRig {
    // Skipped on a machine without git.
    const exe = try paths.gitPath(arena, io, rt.env());
    if (!paths.isExecutableFile(io, exe)) return error.SkipZigTest;
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try tmp.dir.createDirPath(io, "work");
    try tmp.dir.createDirPath(io, "plain");
    try tmp.dir.writeFile(io, .{ .sub_path = "empty.gitconfig", .data = "" });
    var g: GitRig = .{
        .arena = arena,
        .tmp = tmp,
        .exe = exe,
        .root = root,
        .work = try std.fs.path.join(arena, &.{ root, "work" }),
        .plain = try std.fs.path.join(arena, &.{ root, "plain" }),
        .env = .{
            .{ "PLEROMA_GIT", exe },
            .{ "GIT_CONFIG_NOSYSTEM", "1" },
            .{ "GIT_CONFIG_GLOBAL", try std.fs.path.join(arena, &.{ root, "empty.gitconfig" }) },
            // tmp is inside this checkout: plain must not find its repo.
            .{ "GIT_CEILING_DIRECTORIES", root },
        },
        .git_env = try rt.env().clone(arena),
    };
    for (g.env) |kv| try g.git_env.put(kv[0], kv[1]);
    try approvals_config.setSwitch(io, root, true);
    try tmp.dir.writeFile(io, .{ .sub_path = "config.json", .data = "{\"approvals\":{\"repos\":{\"acme/*\":{\"protected\":[\"release/*\"]}}}}" });

    const remote = try std.fs.path.join(arena, &.{ root, "remote.git" });
    try g.git(root, &.{ "init", "-q", "--bare", "-b", "main", remote });
    try g.git(g.work, &.{ "init", "-q", "-b", "main" });
    try g.git(g.work, &.{ "config", "push.default", "simple" });
    try g.git(g.work, &.{ "remote", "add", "origin", remote });
    try g.commit("base");
    try g.git(g.work, &.{ "push", "-q", "-u", "origin", "main" });
    try g.git(g.work, &.{ "tag", "v1" });
    try g.git(g.work, &.{ "checkout", "-q", "-b", "feat/x" });
    try g.commit("x");
    try g.git(g.work, &.{ "push", "-q", "-u", "origin", "feat/x" });
    try g.git(g.work, &.{ "checkout", "-q", "-b", "release/2" });
    try g.git(g.work, &.{ "push", "-q", "-u", "origin", "release/2" });
    try g.git(g.work, &.{ "checkout", "-q", "-b", "feat/new" });
    return g;
}

test "a bare git push on main is denied, on a feature branch allowed" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var g = try gitRig(arena_state.allocator(), &tmp);
    try g.git(g.work, &.{ "checkout", "-q", "main" });
    try g.expect(g.work, "git push", .protected_push);
    try g.expect(g.work, "git push origin", .protected_push);
    try g.git(g.work, &.{ "checkout", "-q", "feat/x" });
    try g.expect(g.work, "git push", null);
    try g.expect(g.work, "git push origin", null);
    try g.expect(g.work, "git add -A && git commit -m x && git push", null);
    // From feat/x, git would judge the push on feat/x though it runs on main (final review C1).
    try g.expect(g.work, "git checkout main && git push", .push_alone);
    try g.expect(g.work, "git switch main && git merge --ff-only feat/x && git push", .push_alone);
}

test "push_target: git places a bare push or a bare refspec" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var g = try gitRig(arena_state.allocator(), &tmp);
    // feat/new has no upstream. Under simple a bare push of it is git's own error, and HEAD or
    // its name goes to feat/new: neither is protected.
    try g.expect(g.work, "git push", null);
    try g.expect(g.work, "git push origin HEAD", null);
    try g.expect(g.work, "git push -u origin feat/new", null);
    try g.expect(g.work, "git push origin feat/x", null);
    // A bare refspec that is a local tag pushes a tag.
    try g.expect(g.work, "git push origin v1", .tag_push);
    // A name git knows neither as a branch nor as a tag can't be placed.
    try g.expect(g.work, "git push origin nosuch", .unreadable);
    // git takes short forms of full ref names: tags/v1 is the tag, heads/main the branch.
    try g.expect(g.work, "git push origin tags/v1", .tag_push);
    try g.expect(g.work, "git push origin heads/main", .protected_push);
    try g.expect(g.work, "git push origin HEAD:heads/main", .protected_push);
    // A lease to an unprotected branch is free; to a protected one it is a force-push.
    try g.git(g.work, &.{ "checkout", "-q", "feat/x" });
    try g.expect(g.work, "git push --force-with-lease", null);
    try g.git(g.work, &.{ "checkout", "-q", "main" });
    try g.expect(g.work, "git push --force-with-lease", .force_push);
    // config's protected patterns count.
    try g.git(g.work, &.{ "checkout", "-q", "release/2" });
    try g.expect(g.work, "git push", .protected_push);
    // A remote whose name holds a '/' doesn't hide an upstream: under upstream, feat/z
    // tracking team/up's main lands on main.
    try g.git(g.work, &.{ "remote", "add", "team/up", try std.fs.path.join(g.arena, &.{ g.root, "remote.git" }) });
    try g.git(g.work, &.{ "fetch", "-q", "team/up" });
    try g.git(g.work, &.{ "checkout", "-q", "-b", "feat/z", "feat/x" });
    try g.git(g.work, &.{ "branch", "-q", "-u", "team/up/main", "feat/z" });
    try g.git(g.work, &.{ "config", "push.default", "upstream" });
    try g.expect(g.work, "git push", .protected_push);
    try g.expect(g.work, "git push team/up feat/z", .protected_push);
    try g.git(g.work, &.{ "config", "push.default", "simple" });
    try g.git(g.work, &.{ "checkout", "-q", "main" });
    try g.expect(g.work, "git push", .protected_push);
    // Remote-tracking refs don't decide: a fetch refspec that renames them changes nothing.
    try g.git(g.work, &.{ "config", "remote.origin.fetch", "+refs/heads/*:refs/remotes/elsewhere/*" });
    try g.expect(g.work, "git push origin", .protected_push);
    try g.git(g.work, &.{ "checkout", "-q", "feat/x" });
    try g.expect(g.work, "git push origin", null);
    // A detached HEAD has no branch to push.
    try g.git(g.work, &.{ "checkout", "-q", "--detach" });
    try g.expectReason(g.work, "git push origin HEAD", "HEAD:<branch>");
    // Outside a repo nothing can be placed.
    try g.expect(g.plain, "git push", .unreadable);
}

test "push_target under push.default upstream: the upstream decides too" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var g = try gitRig(arena_state.allocator(), &tmp);
    try g.git(g.work, &.{ "config", "push.default", "upstream" });
    // feat/x's upstream is origin/feat/x.
    try g.git(g.work, &.{ "checkout", "-q", "feat/x" });
    try g.expect(g.work, "git push", null);
    try g.expect(g.work, "git push origin feat/x", null);
    // Review probe 1: main tracking origin/feat/x. A bare push lands on feat/x, but
    // git push origin HEAD lands on main, and the classifier asks the same for both.
    try g.git(g.work, &.{ "checkout", "-q", "main" });
    try g.git(g.work, &.{ "branch", "-q", "-u", "origin/feat/x", "main" });
    try g.expect(g.work, "git push origin HEAD", .protected_push);
    try g.expect(g.work, "git push", .protected_push);
    // Review probe 2: feat/y's upstream is main, with no remote-tracking ref for it: git push
    // origin feat/y lands on main.
    try g.git(g.work, &.{ "checkout", "-q", "-b", "feat/y" });
    try g.git(g.work, &.{ "config", "branch.feat/y.remote", "origin" });
    try g.git(g.work, &.{ "config", "branch.feat/y.merge", "refs/heads/main" });
    try g.expect(g.work, "git push origin feat/y", .protected_push);
    try g.expect(g.work, "git push --force-with-lease origin feat/y", .force_push);
    // A branch with no upstream can't be placed under upstream; naming both sides can.
    try g.expectReason(g.work, "git push origin feat/new", "git push -u origin feat/new:feat/new");
    try g.git(g.work, &.{ "checkout", "-q", "feat/new" });
    try g.expectReason(g.work, "git push", "has none");
    try g.expect(g.work, "git push -u origin feat/new:feat/new", null);
}

test "a git that fails or can't run denies" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var g = try gitRig(arena_state.allocator(), &tmp);
    const unreadable = try deniedAs(g.arena, .unreadable);
    const missing = try std.fs.path.join(g.arena, &.{ g.root, "no-such-git" });
    // pleroma itself stands in for a git that exits 2 with a message.
    for ([_][]const u8{ missing, build_options.pleroma_exe }) |exe| {
        for ([_][]const u8{ "git push", "git push origin feat/x", "git push origin v1:v1", "git push origin --delete feat/x" }) |cmd| {
            try expectInert(try g.hookWith(g.work, cmd, &.{.{ "PLEROMA_GIT", exe }}), unreadable);
        }
    }
}

test "push config is read whole, or the push denies" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var g = try gitRig(arena_state.allocator(), &tmp);
    // feat/z: an unprotected branch whose upstream is main.
    try g.git(g.work, &.{ "checkout", "-q", "-b", "feat/z", "feat/x" });
    try g.git(g.work, &.{ "branch", "-q", "-u", "origin/main", "feat/z" });
    try g.expect(g.work, "git push", null);
    // Final review I1: 96 KB of other branches' upstreams, then push.default upstream after
    // them. Read whole, the bare push lands on main. Long values, so a cut falls in one and
    // leaves every key it kept whole.
    const config = try std.fs.path.join(g.arena, &.{ g.work, ".git", "config" });
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(g.arena, try std.Io.Dir.cwd().readFileAlloc(io, config, g.arena, .limited(1 << 20)));
    const long: [2000]u8 = @splat('x');
    var n: usize = 0;
    while (text.items.len < 96 << 10) : (n += 1) {
        try text.print(g.arena, "[branch \"pad-{d}\"]\n\tmerge = refs/heads/pad-{d}-{s}\n", .{ n, n, &long });
    }
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = config, .data = try std.mem.concat(g.arena, u8, &.{ text.items, "[push]\n\tdefault = upstream\n" }) });
    try g.expect(g.work, "git push", .protected_push);
    // Past what the hook reads of git's answer, it can't know the rest: it denies.
    while (text.items.len < 2 << 20) : (n += 1) {
        try text.print(g.arena, "[branch \"pad-{d}\"]\n\tmerge = refs/heads/pad-{d}-{s}\n", .{ n, n, &long });
    }
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = config, .data = try std.mem.concat(g.arena, u8, &.{ text.items, "[push]\n\tdefault = upstream\n" }) });
    try g.expect(g.work, "git push", .unreadable);
}

test "git's yes-or-no answers: exit 1 counts only when git said nothing" {
    try testing.expect(try hook_mod.gitAnswer(.{ .code = 0, .stdout = "x", .stderr = "" }));
    try testing.expect(try hook_mod.gitAnswer(.{ .code = 0, .stdout = "", .stderr = "warning: ambiguous" }));
    try testing.expect(!try hook_mod.gitAnswer(.{ .code = 1, .stdout = "", .stderr = "" }));
    try testing.expectError(error.GitFailed, hook_mod.gitAnswer(.{ .code = 1, .stdout = "", .stderr = "error: something" }));
    try testing.expectError(error.GitFailed, hook_mod.gitAnswer(.{ .code = 128, .stdout = "", .stderr = "fatal: not a git repository" }));
    try testing.expectError(error.GitFailed, hook_mod.gitAnswer(.{ .code = 2, .stdout = "", .stderr = "" }));
}

test "src_tag: a bare dst takes src's kind" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var g = try gitRig(arena_state.allocator(), &tmp);
    try g.expect(g.work, "git push origin v1:v1", .tag_push);
    try g.expect(g.work, "git push origin v1:feat/z", .tag_push);
    // git creates refs/tags/feat/z here (probed): tags/v1 is v1.
    try g.expect(g.work, "git push origin tags/v1:feat/z", .tag_push);
    try g.expect(g.work, "git push origin feat/new:feat/other", null);
    try g.expect(g.plain, "git push origin feat/a:feat/b", .unreadable);
}

test "remote_branch: a bare name deleted or leased must be a remote branch" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var g = try gitRig(arena_state.allocator(), &tmp);
    try g.expect(g.work, "git push origin --delete feat/x", null);
    try g.expect(g.work, "git push origin :feat/x", null);
    // v1 is no remote branch here (it may be a remote tag).
    try g.expect(g.work, "git push origin --delete v1", .delete_protected);
    try g.expect(g.work, "git push origin --delete gone", .delete_protected);
    try g.expect(g.work, "git push --force-with-lease origin feat/new:feat/x", null);
    try g.expect(g.work, "git push --force-with-lease origin feat/new:feat/y", .force_push);
    // refs/remotes/origin/HEAD is the remote's default branch, not a branch called HEAD. The
    // classifier denies a deleted HEAD itself (unreadable); the hook's own guard stays behind it.
    try g.git(g.work, &.{ "remote", "set-head", "origin", "main" });
    try g.expect(g.work, "git push origin :HEAD", .unreadable);
    try g.expect(g.work, "git push origin --delete HEAD", .unreadable);
    try g.expect(g.plain, "git push origin --delete feat/x", .unreadable);
}

test "push_target: push config that can push several branches is denied" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var g = try gitRig(arena_state.allocator(), &tmp);
    try g.git(g.work, &.{ "checkout", "-q", "feat/x" });
    try g.expect(g.work, "git push", null);
    // matching pushes every branch the remote has by name, main included.
    try g.git(g.work, &.{ "config", "push.default", "matching" });
    try expectWide(&g, g.work, "git push");
    try expectWide(&g, g.work, "git push origin");
    // A named branch is its own refspec: matching doesn't widen it.
    try g.expect(g.work, "git push origin feat/x", null);
    try g.expect(g.work, "git push origin feat/x:feat/x", null);
    try g.git(g.work, &.{ "config", "push.default", "simple" });
    try g.expect(g.work, "git push", null);
    // A remote's push refspecs place a bare push and a bare refspec alike.
    try g.git(g.work, &.{ "config", "remote.origin.push", "refs/heads/feat/x:refs/heads/main" });
    try expectWide(&g, g.work, "git push");
    try expectWide(&g, g.work, "git push origin feat/x");
    try g.expect(g.work, "git push origin feat/x:feat/x", null);
    try g.git(g.work, &.{ "config", "--unset", "remote.origin.push" });
    // A mirror remote is git push --mirror.
    try g.git(g.work, &.{ "config", "remote.origin.mirror", "true" });
    try expectWide(&g, g.work, "git push");
    try g.git(g.work, &.{ "config", "remote.origin.mirror", "false" });
    try g.expect(g.work, "git push", null);
}

test "push_target: bare pushes follow push.default, an explicit HEAD its own name" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var g = try gitRig(arena_state.allocator(), &tmp);
    // feat/z: an unprotected branch whose upstream is main.
    try g.git(g.work, &.{ "checkout", "-q", "-b", "feat/z", "feat/x" });
    try g.git(g.work, &.{ "branch", "-q", "-u", "origin/main", "feat/z" });
    for ([_][]const u8{ "upstream", "tracking" }) |mode| {
        try g.git(g.work, &.{ "config", "push.default", mode });
        try g.expect(g.work, "git push", .protected_push);
        try g.expect(g.work, "git push origin", .protected_push);
        try g.expect(g.work, "git push --force-with-lease", .force_push);
        // A named branch goes to its upstream, a full branch ref too; HEAD to its own name.
        try g.expect(g.work, "git push origin feat/z", .protected_push);
        try g.expect(g.work, "git push origin refs/heads/feat/z", .protected_push);
        try g.expect(g.work, "git push origin HEAD", null);
    }
    // matching widens a bare push only.
    try g.git(g.work, &.{ "config", "push.default", "matching" });
    try expectWide(&g, g.work, "git push");
    try expectWide(&g, g.work, "git push origin");
    try g.expect(g.work, "git push origin HEAD", null);
    try g.expect(g.work, "git push origin feat/z", null);
    // A full branch ref is a branch: its own name under simple, and it must exist.
    try g.git(g.work, &.{ "config", "push.default", "simple" });
    try g.expect(g.work, "git push origin refs/heads/feat/z", null);
    try g.expect(g.work, "git push origin refs/heads/nosuch", .unreadable);
}

test "push config is read whole: no line from a value, no panic on an odd name" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var g = try gitRig(arena_state.allocator(), &tmp);
    try g.git(g.work, &.{ "checkout", "-q", "feat/x" });
    // A branch name with a space in its config section.
    try g.git(g.work, &.{ "config", "branch.a b.merge", "refs/heads/main" });
    try g.expect(g.work, "git push", null);
    // matching, then a value whose newline would read as push.default simple line by line.
    try g.git(g.work, &.{ "config", "push.default", "matching" });
    try g.git(g.work, &.{ "config", "branch.feat/x.merge", "refs/heads/feat/x\npush.default simple" });
    try expectWide(&g, g.work, "git push");
}

test "a push is judged in the folder it runs in (git -C, cd)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var g = try gitRig(arena_state.allocator(), &tmp);
    // other: a clone with main checked out, tracking origin/main. work is on feat/new.
    try g.git(g.root, &.{ "clone", "-q", try std.fs.path.join(g.arena, &.{ g.root, "remote.git" }), "other" });
    const other = try std.fs.path.join(g.arena, &.{ g.root, "other" });
    try g.expect(g.work, "git push", null);
    try g.expect(other, "git push", .protected_push);
    try g.expect(g.work, "git -C ../other push", .protected_push);
    try g.expect(g.work, "cd ../other && git push", .protected_push);
    try g.expect(g.work, "cd ../other; git push --force-with-lease", .force_push);
    try g.expect(other, "git -C ../work push", null);
    try g.expect(other, "cd ../work && git push", null);
    // An absolute folder, with forward slashes, and on Windows in Git Bash's /c/... form.
    const fwd = try g.arena.dupe(u8, other);
    std.mem.replaceScalar(u8, fwd, '\\', '/');
    try g.expect(g.work, try std.fmt.allocPrint(g.arena, "git -C '{s}' push", .{fwd}), .protected_push);
    if (fwd.len > 2 and fwd[1] == ':') {
        const bash = try std.fmt.allocPrint(g.arena, "/{c}{s}", .{ std.ascii.toLower(fwd[0]), fwd[2..] });
        try g.expect(g.work, try std.fmt.allocPrint(g.arena, "cd '{s}' && git push", .{bash}), .protected_push);
    }
    // '..' is resolved on the string first, as bash's cd -L does.
    try g.expect(g.work, "git -C ../work/../other push", .protected_push);
    try g.expect(other, "cd ../other/./../work && git push", null);
    // A '..' above the filesystem (or drive) root denies: one level more than work has below it.
    var up: std.ArrayList(u8) = .empty;
    var parts = std.mem.tokenizeAny(u8, g.work, "/\\");
    while (parts.next()) |p| {
        if (!std.mem.endsWith(u8, p, ":")) try up.appendSlice(g.arena, "../");
    }
    try g.expect(g.work, try std.fmt.allocPrint(g.arena, "git -C {s}../x push", .{up.items}), .unreadable);
    try g.expect(g.work, try std.fmt.allocPrint(g.arena, "git -C {s}x push", .{up.items}), .unreadable);
    // Windows: Git Bash's root (/) is Git's own folder, not a drive, so /c/.. leaves the drive; a
    // leading backslash isn't the drive form; C:foo is relative to drive C's own folder.
    if (fwd.len > 2 and fwd[1] == ':') {
        const drive = std.ascii.toLower(fwd[0]);
        try g.expect(g.work, try std.fmt.allocPrint(g.arena, "git -C '/{c}/..{s}' push", .{ drive, fwd[2..] }), .unreadable);
        try g.expect(g.work, try std.fmt.allocPrint(g.arena, "cd '/{c}/..' && git push", .{drive}), .unreadable);
        try g.expect(g.work, try std.fmt.allocPrint(g.arena, "git -C '\\{c}{s}' push", .{ drive, fwd[2..] }), .unreadable);
        try g.expect(g.work, try std.fmt.allocPrint(g.arena, "git -C '{c}:other' push", .{fwd[0]}), .unreadable);
        try g.expect(g.work, "git -C /tmp push", .unreadable);
    }
    try g.expect(g.work, "cd ~/x && git push", .unreadable);
    // A folder git can't enter denies, whatever the check.
    try g.expect(g.work, "git -C ../nope push", .unreadable);
    try g.expect(g.work, "cd ../nope && git push origin feat/a:feat/b", .unreadable);
    try g.expect(g.work, "cd ../nope && git push origin --delete feat/x", .unreadable);
    // With CDPATH set, bash may find a relative cd elsewhere.
    const unreadable = try deniedAs(g.arena, .unreadable);
    try expectInert(try g.hookWith(other, "cd ../work && git push", &.{.{ "CDPATH", "." }}), unreadable);
    try expectInert(try g.hookWith(g.work, try std.fmt.allocPrint(g.arena, "git -C '{s}' push", .{fwd}), &.{.{ "CDPATH", "." }}), try deniedAs(g.arena, .protected_push));
}

test "logicalDir: the folder bash's logical cd reaches, with no '..' left" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const Row = struct { windows: bool, cwd: []const u8, dir: ?[]const u8, cdpath: ?[]const u8 = null, want: ?[]const u8 };
    const rows = [_]Row{
        // POSIX.
        .{ .windows = false, .cwd = "/w/repo", .dir = null, .want = "/w/repo" },
        .{ .windows = false, .cwd = "/w/repo", .dir = "../other", .want = "/w/other" },
        .{ .windows = false, .cwd = "/w/repo", .dir = "link/../other", .want = "/w/repo/other" },
        .{ .windows = false, .cwd = "/w/repo", .dir = "/x/./y/../z", .want = "/x/z" },
        .{ .windows = false, .cwd = "/w/repo", .dir = "/", .want = "/" },
        .{ .windows = false, .cwd = "/w/repo", .dir = "../../..", .want = null },
        .{ .windows = false, .cwd = "/w/repo", .dir = "/..", .want = null },
        .{ .windows = false, .cwd = "/w/repo", .dir = "~/x", .want = null },
        .{ .windows = false, .cwd = "/w/repo", .dir = "~", .want = null },
        .{ .windows = false, .cwd = "/w/repo", .dir = "", .want = null },
        .{ .windows = false, .cwd = "/w/repo", .dir = "sub", .cdpath = ".", .want = null },
        .{ .windows = false, .cwd = "/w/repo", .dir = "/abs", .cdpath = ".", .want = "/abs" },
        .{ .windows = false, .cwd = "/w/repo", .dir = "sub", .cdpath = "", .want = "/w/repo/sub" },
        .{ .windows = false, .cwd = "w/repo", .dir = "sub", .want = null },
        // Windows: Git Bash's /x/... is drive X; '..' never climbs off a drive.
        .{ .windows = true, .cwd = "C:\\w\\repo", .dir = null, .want = "C:\\w\\repo" },
        .{ .windows = true, .cwd = "C:\\w\\repo", .dir = "../other", .want = "C:/w/other" },
        .{ .windows = true, .cwd = "C:\\w\\repo", .dir = "/c/w/x/../y", .want = "C:/w/y" },
        .{ .windows = true, .cwd = "C:\\w\\repo", .dir = "/d", .want = "D:/" },
        .{ .windows = true, .cwd = "C:\\w\\repo", .dir = "/c/../X", .want = null },
        .{ .windows = true, .cwd = "C:\\w\\repo", .dir = "/c/..", .want = null },
        .{ .windows = true, .cwd = "C:\\w\\repo", .dir = "../../..", .want = null },
        .{ .windows = true, .cwd = "C:\\w\\repo", .dir = "\\c/X", .want = null },
        .{ .windows = true, .cwd = "C:\\w\\repo", .dir = "/tmp/x", .want = null },
        .{ .windows = true, .cwd = "C:\\w\\repo", .dir = "//server/share", .want = null },
        .{ .windows = true, .cwd = "C:\\w\\repo", .dir = "C:foo", .want = null },
        .{ .windows = true, .cwd = "C:\\w\\repo", .dir = "C:", .want = null },
        .{ .windows = true, .cwd = "C:\\w\\repo", .dir = "C:/x/../y", .want = "C:/y" },
        .{ .windows = true, .cwd = "C:\\w\\repo", .dir = "d:\\x", .want = "D:/x" },
        .{ .windows = true, .cwd = "C:\\w\\repo", .dir = "~", .want = null },
        .{ .windows = true, .cwd = "\\\\server\\share\\repo", .dir = "sub", .want = null },
        .{ .windows = true, .cwd = "C:\\w\\repo", .dir = "sub", .cdpath = "C:\\x", .want = null },
    };
    for (rows) |r| {
        const got = try hook_mod.logicalDir(a, r.cwd, r.dir, r.cdpath, r.windows);
        if (r.want) |w| {
            if (got == null) std.debug.print("{s} + {?s}: got null\n", .{ r.cwd, r.dir });
            try testing.expectEqualStrings(w, got orelse "(null)");
        } else {
            if (got) |x| std.debug.print("{s} + {?s}: got {s}\n", .{ r.cwd, r.dir, x });
            try testing.expect(got == null);
        }
    }
}

test "a cd through a symlink or junction: where cd and git -C part ways, the push denies" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var g = try gitRig(arena_state.allocator(), &tmp);
    const remote = try std.fs.path.join(g.arena, &.{ g.root, "remote.git" });
    // other: a clone on main. real/other: a clone on a feature branch. link -> real/inner.
    try g.git(g.root, &.{ "clone", "-q", remote, "other" });
    try tmp.dir.createDirPath(io, "real/inner");
    try g.git(g.root, &.{ "clone", "-q", remote, "real/other" });
    try g.git(try std.fs.path.join(g.arena, &.{ g.root, "real", "other" }), &.{ "checkout", "-q", "-b", "feat/q" });
    if (@import("builtin").os.tag == .windows) {
        // A junction needs no privilege; Git for Windows' chdir resolves it as POSIX resolves
        // a symlink.
        const link = try std.fs.path.join(g.arena, &.{ g.root, "link" });
        const target = try std.fs.path.join(g.arena, &.{ g.root, "real", "inner" });
        const res = g.pr.runner().run(g.arena, &.{ "cmd.exe", "/c", "mklink", "/J", link, target }, null, 30_000) catch return error.SkipZigTest;
        if (res.code != 0) return error.SkipZigTest;
    } else {
        try tmp.dir.symLink(io, "real/inner", "link", .{ .is_directory = true });
    }
    // cd link/.. is the root (logical); git -C link/.. and cd -P are real (physical): they
    // disagree.
    try g.expect(g.work, "cd ../link/../other && git push", .unreadable);
    try g.expect(g.work, "git -C ../link/../other push", .unreadable);
    try g.expect(g.work, "cd ../link && git -C ../other push", .unreadable);
    // Through the link with no '..', both land in the same folder; a '..' before it is fine.
    try g.expect(g.work, "cd ../real/other && git push", null);
    try g.expect(g.work, "cd ../link/../../other && git push", .unreadable);
}

test "a cd bash refuses leaves the push where the shell was" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var g = try gitRig(arena_state.allocator(), &tmp);
    // other: a clone on main, with a file in it. work is on feat/new.
    try g.git(g.root, &.{ "clone", "-q", try std.fs.path.join(g.arena, &.{ g.root, "remote.git" }), "other" });
    try tmp.dir.writeFile(io, .{ .sub_path = "other/afile", .data = "x" });
    const other = try std.fs.path.join(g.arena, &.{ g.root, "other" });
    // bash's cd -L needs every folder before a '..' to exist: these cds fail and the push runs
    // in other, on main, though the string resolves to work.
    try g.expect(other, "cd afile/../../work; git push", .unreadable);
    try g.expect(other, "cd nosuch/../../work; git push", .unreadable);
    try g.expect(other, "git -C afile/../../work push", .unreadable);
    // The same climb through real folders is judged in work.
    try g.expect(other, "cd ../other/../work; git push", null);
}

test "with requests off, deny reasons name no Pleroma tool" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try approvals_config.setSwitch(io, root, true);
    try tmp.dir.writeFile(io, .{ .sub_path = "config.json", .data = "{\"approvals\":{\"requests\":false}}" });
    const cases = [_]struct { []const u8, classify.Shape }{
        .{ "gh pr merge 1", .merge },
        .{ "gh pr comment 3 -b hi", .comment },
        .{ "git push origin main", .protected_push },
        .{ "git push --force origin feat/x", .force_push },
        .{ "gh run cancel 4242", .gh_action },
    };
    for (cases) |c| {
        const r = try runHook(arena, "claude", "pre-tool", .{ .data = root, .agent = "sabaoth/fix-auth", .token = "t", .stdin = try bashInput(arena, c[0], root), .args = gated });
        try expectInert(r, try denied(arena, classify.denyReason(c[1], false)));
        try testing.expect(std.mem.find(u8, r.out, "pleroma_") == null);
    }
}
