//! Tests for agents/launcher.zig over FakeRex, a RexSink and a TestServer hub. The data folder
//! and the agents' cwd live in one tmpDir. The TestServer has no launch-file sink, so tests that
//! check deletion write the launch file themselves first.

const std = @import("std");
const core = @import("../core/core.zig");
const model = @import("../core/model.zig");
const routing = @import("../core/routing.zig");
const state_mod = @import("../core/state.zig");
const testkit = @import("../server/testkit.zig");
const FakeRex = @import("../rex/fake.zig").FakeRex;
const board_mod = @import("../rex/board.zig");
const sink_mod = @import("../rex/sink.zig");
const launcher_mod = @import("launcher.zig");
const recipe = @import("recipe.zig");
const configs = @import("configs.zig");

const testing = std.testing;
const gpa = testing.allocator;
const io = testing.io;
const Allocator = std.mem.Allocator;
const State = state_mod.State;
const sabaoth: routing.Caller = .{ .agent = "sabaoth" };

const exes: recipe.Exes = .{ .pleroma = "C:\\p\\pleroma.exe", .claude = "C:\\c\\claude.exe", .agy = "C:\\g\\agy.exe" };

/// Holds the thread making a FakeRex call (the Launcher's worker, for openTab) until released.
const Gate = struct {
    entered: std.atomic.Value(bool) = .init(false),
    release: std.atomic.Value(bool) = .init(false),

    fn hold(ctx: ?*anyopaque) void {
        const g: *Gate = @ptrCast(@alignCast(ctx.?));
        g.entered.store(true, .release);
        while (!g.release.load(.acquire)) io.sleep(.fromMilliseconds(5), .awake) catch {};
    }

    fn waitEntered(g: *Gate) !void {
        var waited: u32 = 0;
        while (!g.entered.load(.acquire)) : (waited += 5) {
            if (waited > 5000) return error.Timeout;
            try io.sleep(.fromMilliseconds(5), .awake);
        }
    }
};

const Rig = struct {
    tmp: testing.TmpDir = undefined,
    arena_state: std.heap.ArenaAllocator = undefined,
    root: []const u8 = "",
    data: []const u8 = "",
    fake: FakeRex = undefined,
    board: board_mod.Board = undefined,
    ts: testkit.TestServer = undefined,
    rex_sink: sink_mod.RexSink = undefined,
    launcher: launcher_mod.Launcher = undefined,
    started: bool = false,

    /// start_launcher false leaves the Launcher's worker unstarted (its jobs queue up).
    fn init(r: *Rig, opts: launcher_mod.Options, start_launcher: bool) !void {
        return r.initWith(opts, start_launcher, null);
    }

    /// As init, with an opener in place of the Rex sink's.
    fn initWith(r: *Rig, opts: launcher_mod.Options, start_launcher: bool, opener: ?launcher_mod.Opener) !void {
        r.* = .{};
        r.arena_state = .init(gpa);
        r.tmp = testing.tmpDir(.{});
        r.root = try r.tmp.dir.realPathFileAlloc(io, ".", r.a());
        try r.tmp.dir.createDirPath(io, "data/launch");
        try r.tmp.dir.createDirPath(io, "data/shared/briefs");
        r.data = try r.path("data");
        r.fake = FakeRex.init(gpa);
        r.board = board_mod.Board.init(gpa);
        r.rex_sink = sink_mod.RexSink.init(gpa, &r.ts.hub, r.fake.rex(), &r.board, r.ts.mlog.log(), .{ .poll_ms = 1_000_000, .retry_ms = 1_000_000 });
        r.launcher = try launcher_mod.Launcher.init(gpa, &r.ts.hub, opener orelse launcher_mod.rexOpener(&r.rex_sink), exes, r.data, r.ts.mlog.log(), opts);
        try r.ts.startWith(&.{ r.rex_sink.sink(), r.launcher.sink() });
        try r.rex_sink.start();
        if (start_launcher) try r.start();
    }

    fn start(r: *Rig) !void {
        try r.launcher.start();
        r.started = true;
    }

    fn deinit(r: *Rig) void {
        r.launcher.stop();
        r.rex_sink.stop();
        r.ts.stop();
        r.launcher.deinit();
        r.rex_sink.deinit();
        r.board.deinit();
        r.fake.deinit();
        r.tmp.cleanup();
        r.arena_state.deinit();
    }

    fn a(r: *Rig) Allocator {
        return r.arena_state.allocator();
    }

    fn path(r: *Rig, rel: []const u8) ![]const u8 {
        const norm = try r.a().dupe(u8, rel);
        std.mem.replaceScalar(u8, norm, '\\', std.fs.path.sep);
        return std.fs.path.join(r.a(), &.{ r.root, norm });
    }

    /// Lets the hub, the Launcher and the Rex sink finish, twice: an open submits bind_rex,
    /// whose effects go back through the hub.
    fn settle(r: *Rig) void {
        for (0..2) |_| {
            r.ts.hub.drain();
            r.launcher.drain();
            r.rex_sink.drain();
        }
        r.ts.hub.drain();
    }

    fn ok(r: *Rig, caller: routing.Caller, cmd: core.Command) !void {
        try r.ts.ok(caller, cmd);
    }

    fn writeLaunch(r: *Rig, name: []const u8) !void {
        const sub = try std.fmt.allocPrint(r.a(), "data/launch/{s}", .{name});
        try r.tmp.dir.writeFile(io, .{ .sub_path = sub, .data = "{}" });
    }

    fn exists(r: *Rig, rel: []const u8) bool {
        r.tmp.dir.access(io, rel, .{}) catch return false;
        return true;
    }

    fn read(r: *Rig, rel: []const u8) ![]const u8 {
        return r.tmp.dir.readFileAlloc(io, rel, r.a(), .limited(1 << 20));
    }

    fn agentState(r: *Rig, id: []const u8) !model.AgentState {
        return r.ts.hub.query(model.AgentState, r.a(), id, struct {
            fn f(agent: []const u8, _: Allocator, st: *const State) anyerror!model.AgentState {
                return st.get(agent).?.state;
            }
        }.f);
    }

    fn bound(r: *Rig, id: []const u8) !bool {
        return r.ts.hub.query(bool, r.a(), id, struct {
            fn f(agent: []const u8, _: Allocator, st: *const State) anyerror!bool {
                return st.get(agent).?.rex_block != null;
            }
        }.f);
    }

    /// The unread mail texts of an agent, joined by newlines.
    fn unread(r: *Rig, id: []const u8) ![]const u8 {
        return r.ts.hub.query([]const u8, r.a(), id, struct {
            fn f(agent: []const u8, ar: Allocator, st: *const State) anyerror![]const u8 {
                var out: std.ArrayList(u8) = .empty;
                for (try st.unread(ar, agent)) |m| {
                    try out.appendSlice(ar, m.text);
                    try out.append(ar, '\n');
                }
                return out.items;
            }
        }.f);
    }

    fn tabsFor(r: *Rig, id: []const u8) ![]const @import("../rex/fake.zig").OpenTabCall {
        var out: std.ArrayList(@import("../rex/fake.zig").OpenTabCall) = .empty;
        for (try r.fake.openTabs(r.a())) |t| {
            if (t.argv.len > 4 and std.mem.eql(u8, t.argv[4], id)) try out.append(r.a(), t);
        }
        return out.items;
    }

    fn summon(r: *Rig) !void {
        try r.ok(.user, .{ .summon = .{ .name = "Sabaoth", .goal = "ship the login", .cwd = r.root } });
    }

    fn waitLog(r: *Rig, needle: []const u8) !void {
        var waited: u32 = 0;
        while (!r.ts.mlog.contains(needle)) : (waited += 10) {
            if (waited > 5000) {
                std.debug.print("log never had \"{s}\"\n", .{needle});
                return error.Timeout;
            }
            try io.sleep(.fromMilliseconds(10), .awake);
        }
    }
};

fn expectArgvEql(want: []const []const u8, got: []const []const u8) !void {
    if (want.len != got.len) {
        std.debug.print("argv length {d}, want {d}\n", .{ got.len, want.len });
        return error.TestExpectedEqual;
    }
    for (want, got) |w, g| try testing.expectEqualStrings(w, g);
}

fn recipeAgent(r: *Rig, id: []const u8) !recipe.Agent {
    return r.ts.hub.query(recipe.Agent, r.a(), id, struct {
        fn f(agent: []const u8, ar: Allocator, st: *const State) anyerror!recipe.Agent {
            const ag = st.get(agent).?;
            return .{
                .id = try ar.dupe(u8, ag.id),
                .role = ag.role,
                .name = try ar.dupe(u8, ag.name),
                .kind = ag.kind,
                .archon_id = try ar.dupe(u8, ag.archon orelse ag.id),
                .level = ag.level,
                .model = if (ag.model) |m| try ar.dupe(u8, m) else null,
                .effort = ag.effort,
                .worktree = ag.worktree,
                .cwd = try ar.dupe(u8, ag.cwd),
                .session_id = if (ag.session_id) |s| try ar.dupe(u8, s) else null,
                .conversation_id = if (ag.conversation_id) |c| try ar.dupe(u8, c) else null,
            };
        }
    }.f);
}

test "summon opens the Archon's tab" {
    var r: Rig = undefined;
    try r.init(.{ .attempts_ms = &.{0} }, true);
    defer r.deinit();
    try r.writeLaunch("sabaoth.json");
    try r.summon();
    r.settle();

    const tabs = try r.fake.openTabs(r.a());
    try testing.expectEqual(@as(usize, 1), tabs.len);
    try testing.expectEqualStrings(r.root, tabs[0].cwd);
    const want = try recipe.argv(r.a(), exes, .{ .data = r.data, .shared = try std.fs.path.join(r.a(), &.{ r.data, "shared" }) }, try recipeAgent(&r, "sabaoth"), .start, null);
    try expectArgvEql(want, tabs[0].argv);
    try testing.expect(try r.bound("sabaoth"));

    const b = try r.read("data/shared/briefs/sabaoth.md");
    try testing.expect(std.mem.find(u8, b, "ship the login") != null);
    try testing.expect(std.mem.find(u8, b, "## Codex so far\n\n(nothing yet)") != null);
    for ([_][]const u8{ "data/adapters/claude/archon-settings.json", "data/adapters/claude/familiar-settings.json", "data/adapters/claude/mcp.json", "data/adapters/roles/archon.md", "data/adapters/roles/familiar.md" }) |f| {
        try testing.expect(r.exists(f));
    }
    // pleroma exec consumes the launch file, not the Launcher.
    try testing.expect(r.exists("data/launch/sabaoth.json"));
    try testing.expect(r.ts.mlog.contains("launch: sabaoth opened in window:1 (start)"));
}

test "spawn agy writes the workspace copy" {
    var r: Rig = undefined;
    try r.init(.{ .attempts_ms = &.{0} }, true);
    defer r.deinit();
    try r.summon();
    try r.ok(sabaoth, .{ .codex_add = .{ .kind = .decision, .text = "use JWT for sessions" } });
    try r.tmp.dir.writeFile(io, .{ .sub_path = "scan.md", .data = "Scan the logs for errors." });
    try r.ok(sabaoth, .{ .spawn = .{ .slug = "scan", .agent = .agy, .brief_file = try r.path("scan.md") } });
    r.settle();

    try testing.expect(r.exists(".agents/plugins/pleroma/hooks.json"));
    const listed = try @import("files.zig").loadWorkspaces(r.a(), io, r.data);
    try testing.expectEqual(@as(usize, 1), listed.len);
    try testing.expectEqualStrings(r.root, listed[0]);

    const tabs = try r.tabsFor("sabaoth/scan");
    try testing.expectEqual(@as(usize, 1), tabs.len);
    var settings_elements: usize = 0;
    for (tabs[0].argv) |e| {
        if (std.mem.eql(u8, e, configs.agy_settings_arg)) settings_elements += 1;
    }
    try testing.expectEqual(@as(usize, 1), settings_elements);

    const b = try r.read("data/shared/briefs/sabaoth~scan.md");
    try testing.expect(std.mem.find(u8, b, "Scan the logs for errors.") != null);
    try testing.expect(std.mem.find(u8, b, "## Your Archon's Codex so far") != null);
    // The tail's entries, under the brief's own heading only.
    try testing.expect(std.mem.find(u8, b, "use JWT for sessions") != null);
    try testing.expect(std.mem.find(u8, b, "## Codex so far") == null);
}

test "rex failure marks gone and deletes the token" {
    var r: Rig = undefined;
    try r.init(.{ .attempts_ms = &.{0} }, true);
    defer r.deinit();
    try r.summon();
    r.settle();
    try r.writeLaunch("sabaoth~fix-auth.json");
    r.fake.failNext("openTab", error.RexFailed);
    try r.ok(sabaoth, .{ .spawn = .{ .slug = "fix-auth", .agent = .claude } });
    r.settle();

    try testing.expectEqual(model.AgentState.lost, try r.agentState("sabaoth/fix-auth"));
    try testing.expect(!r.exists("data/launch/sabaoth~fix-auth.json"));
    try testing.expect(std.mem.find(u8, try r.unread("sabaoth"), "fix-auth's process ended unexpectedly.") != null);
    try testing.expect(r.ts.mlog.contains("launch: sabaoth/fix-auth failed:"));
}

test "attempts retry" {
    var r: Rig = undefined;
    try r.init(.{ .attempts_ms = &.{ 0, 10 } }, true);
    defer r.deinit();
    try r.summon();
    r.settle();
    try r.writeLaunch("sabaoth~fix-auth.json");
    r.fake.failNext("openTab", error.RexFailed);
    try r.ok(sabaoth, .{ .spawn = .{ .slug = "fix-auth", .agent = .claude } });
    r.settle();

    try testing.expectEqual(model.AgentState.starting, try r.agentState("sabaoth/fix-auth"));
    try testing.expect(try r.bound("sabaoth/fix-auth"));
    try testing.expect(r.exists("data/launch/sabaoth~fix-auth.json"));
    try testing.expect(r.ts.mlog.contains("launch: sabaoth/fix-auth attempt 1 failed:"));
}

test "paused before its tab opens" {
    var r: Rig = undefined;
    try r.init(.{ .attempts_ms = &.{0} }, true);
    defer r.deinit();
    try r.summon();
    r.settle();
    var gate: Gate = .{};
    r.fake.onNextCall("openTab", &gate, Gate.hold);
    try r.ok(sabaoth, .{ .spawn = .{ .slug = "a", .agent = .claude } });
    try gate.waitEntered();
    try r.writeLaunch("sabaoth~b.json");
    try r.ok(sabaoth, .{ .spawn = .{ .slug = "b", .agent = .claude } });
    try r.ok(.user, .{ .pause = .{ .familiar = "sabaoth/b" } });
    gate.release.store(true, .release);
    r.settle();

    try testing.expectEqual(@as(usize, 0), (try r.tabsFor("sabaoth/b")).len);
    try testing.expect(!r.exists("data/launch/sabaoth~b.json"));
    try testing.expect(r.ts.mlog.contains("launch: dropped sabaoth/b: it is pausing"));
}

test "a stale job doesn't touch a newer launch" {
    var r: Rig = undefined;
    try r.init(.{ .attempts_ms = &.{0} }, true);
    defer r.deinit();
    try r.summon();
    r.settle();
    var gate: Gate = .{};
    r.fake.onNextCall("openTab", &gate, Gate.hold);
    try r.ok(sabaoth, .{ .spawn = .{ .slug = "a", .agent = .claude } });
    try gate.waitEntered();
    // Job 1 for c queues behind a; then c is lost and resumed: launch 2, a new token hash.
    try r.ok(sabaoth, .{ .spawn = .{ .slug = "c", .agent = .claude } });
    try r.ok(.system, .{ .gone = .{ .agent = "sabaoth/c" } });
    try r.ok(sabaoth, .{ .@"resume" = .{ .familiar = "c" } });
    try r.writeLaunch("sabaoth~c.json");
    gate.release.store(true, .release);
    r.settle();

    try testing.expect(r.ts.mlog.contains("launch: dropped sabaoth/c: a newer launch replaced it"));
    try testing.expectEqual(@as(usize, 1), (try r.tabsFor("sabaoth/c")).len);
    try testing.expectEqual(model.AgentState.starting, try r.agentState("sabaoth/c"));
    try testing.expect(try r.bound("sabaoth/c"));
    try testing.expect(r.exists("data/launch/sabaoth~c.json"));
}

test "stopping isn't a failure" {
    var r: Rig = undefined;
    try r.init(.{ .attempts_ms = &.{0} }, true);
    defer r.deinit();
    try r.summon();
    r.settle();
    try r.writeLaunch("sabaoth~fix-auth.json");
    var gate: Gate = .{};
    r.fake.onNextCall("openTab", &gate, Gate.hold);
    try r.ok(sabaoth, .{ .spawn = .{ .slug = "fix-auth", .agent = .claude } });
    try gate.waitEntered();
    r.launcher.requestStop();
    // The held openTab fails once released (failures are checked after the hook runs).
    r.fake.failNext("openTab", error.RexFailed);
    gate.release.store(true, .release);
    r.launcher.stop();
    r.ts.hub.drain();

    try testing.expectEqual(model.AgentState.starting, try r.agentState("sabaoth/fix-auth"));
    try testing.expect(r.exists("data/launch/sabaoth~fix-auth.json"));
    try testing.expect(!r.ts.mlog.contains("launch: sabaoth/fix-auth failed:"));
    try testing.expectEqual(@as(usize, 0), (try r.tabsFor("sabaoth/fix-auth")).len);
    // After stop, run() queues nothing.
    const s = r.launcher.sink();
    s.run(s.ctx, &r.ts.hub, .{ .launch = .{ .agent = "sabaoth/fix-auth", .token = @splat('x'), .mode = .start } });
    try testing.expectEqual(@as(usize, 0), r.launcher.queued());
}

/// An opener that reports the Rex sink stopping.
const StoppingOpener = struct {
    fn open(_: ?*anyopaque, _: Allocator, _: []const u8, _: []const u8, _: []const []const u8) anyerror!@import("../rex/rex.zig").Tab {
        return error.Stopping;
    }
};

test "the Rex sink stopping isn't a failure" {
    var r: Rig = undefined;
    try r.initWith(.{ .attempts_ms = &.{0} }, true, .{ .ctx = null, .openFn = StoppingOpener.open });
    defer r.deinit();
    try r.writeLaunch("sabaoth.json");
    try r.summon();
    r.settle();
    try testing.expectEqual(model.AgentState.working, try r.agentState("sabaoth"));
    try testing.expect(r.exists("data/launch/sabaoth.json"));
    try testing.expect(!r.ts.mlog.contains("launch: sabaoth failed:"));
}

test "a stale job failing in flight doesn't touch a newer launch" {
    var r: Rig = undefined;
    try r.init(.{ .attempts_ms = &.{0} }, true);
    defer r.deinit();
    try r.summon();
    r.settle();
    var gate: Gate = .{};
    r.fake.onNextCall("openTab", &gate, Gate.hold);
    try r.ok(sabaoth, .{ .spawn = .{ .slug = "c", .agent = .claude } });
    try gate.waitEntered();
    // c's own open is held; c is lost and resumed (launch 2), then the held open fails.
    try r.ok(.system, .{ .gone = .{ .agent = "sabaoth/c" } });
    try r.ok(sabaoth, .{ .@"resume" = .{ .familiar = "c" } });
    try r.writeLaunch("sabaoth~c.json");
    r.fake.failNext("openTab", error.RexFailed);
    gate.release.store(true, .release);
    r.settle();

    try testing.expect(r.ts.mlog.contains("launch: sabaoth/c failed: RexFailed; a newer launch replaced it"));
    try testing.expect(!r.ts.mlog.contains("marked gone"));
    try testing.expectEqual(model.AgentState.starting, try r.agentState("sabaoth/c"));
    try testing.expect(try r.bound("sabaoth/c"));
    try testing.expect(r.exists("data/launch/sabaoth~c.json"));
}

test "archon override" {
    var r: Rig = undefined;
    try r.init(.{ .attempts_ms = &.{0}, .archon_argv = &.{ "cmd", "/k" } }, true);
    defer r.deinit();
    try r.summon();
    r.settle();
    const tabs = try r.tabsFor("sabaoth");
    try testing.expectEqual(@as(usize, 1), tabs.len);
    const data_arg = try std.fmt.allocPrint(r.a(), "PLEROMA_DATA={s}", .{r.data});
    try expectArgvEql(&.{ "C:\\p\\pleroma.exe", "exec", "--env", data_arg, "sabaoth", "--", "cmd", "/k" }, tabs[0].argv);
}

test "a cwd with spaces and non-ASCII" {
    var r: Rig = undefined;
    try r.init(.{ .attempts_ms = &.{0} }, true);
    defer r.deinit();
    try r.tmp.dir.createDirPath(io, "my app \u{2726}");
    const cwd = try r.path("my app \u{2726}");
    try r.ok(.user, .{ .summon = .{ .name = "Sabaoth", .goal = "g", .cwd = cwd } });
    r.settle();
    const tabs = try r.tabsFor("sabaoth");
    try testing.expectEqual(@as(usize, 1), tabs.len);
    try testing.expectEqualStrings(cwd, tabs[0].cwd);
    const brief_path = try std.fs.path.join(r.a(), &.{ r.data, "shared", "briefs", "sabaoth.md" });
    const last = tabs[0].argv[tabs[0].argv.len - 1];
    try testing.expect(std.mem.find(u8, last, brief_path) != null);
}

test "boot marks unbound launches gone" {
    var r: Rig = undefined;
    try r.init(.{ .attempts_ms = &.{0} }, false);
    defer r.deinit();
    try r.summon();
    // Sabaoth is bound (as if its tab had opened), so boot leaves it alone.
    try r.ok(.system, .{ .bind_rex = .{ .agent = "sabaoth", .session_id = "session:9", .window_id = "window:9", .block_id = "block:9" } });
    try r.writeLaunch("sabaoth~x.json");
    try r.ok(sabaoth, .{ .spawn = .{ .slug = "x", .agent = .claude } });
    try r.writeLaunch("iao.json");
    try r.ok(.user, .{ .summon = .{ .name = "Iao", .goal = "g", .cwd = r.root } });
    try r.start();
    r.settle();

    try testing.expectEqual(model.AgentState.lost, try r.agentState("sabaoth/x"));
    try testing.expectEqual(model.AgentState.lost, try r.agentState("iao"));
    try testing.expectEqual(model.AgentState.working, try r.agentState("sabaoth"));
    try testing.expect(!r.exists("data/launch/sabaoth~x.json"));
    try testing.expect(!r.exists("data/launch/iao.json"));
    try testing.expect(r.ts.mlog.contains("launch: sabaoth/x had no tab at boot; marked gone"));
    try testing.expectEqual(@as(usize, 0), (try r.fake.openTabs(r.a())).len);
}

test "sweep keeps a copy in use" {
    var r: Rig = undefined;
    try r.init(.{ .attempts_ms = &.{0}, .sweep_ms = 1_000_000_000, .keep_ms = 60_000 }, true);
    defer r.deinit();
    try r.summon();
    try r.ok(sabaoth, .{ .spawn = .{ .slug = "x", .agent = .agy } });
    try r.ok(sabaoth, .{ .spawn = .{ .slug = "y", .agent = .agy } });
    r.settle();
    try testing.expect(r.exists(".agents/plugins/pleroma/hooks.json"));

    try r.ok(.{ .agent = "sabaoth/x" }, .{ .done = .{ .summary = "x done" } });
    r.settle();
    r.launcher.sweepOnce();
    try testing.expect(r.exists(".agents/plugins/pleroma/hooks.json"));
    // Past x's keep window, y is still live: the copy stays.
    r.ts.clock.now.store(r.ts.clock.now.load(.acquire) + 60_001, .release);
    r.launcher.sweepOnce();
    try testing.expect(r.exists(".agents/plugins/pleroma/hooks.json"));

    try r.ok(.{ .agent = "sabaoth/y" }, .{ .done = .{ .summary = "y done" } });
    r.settle();
    r.launcher.sweepOnce();
    try testing.expect(r.exists(".agents/plugins/pleroma/hooks.json"));

    r.ts.clock.now.store(r.ts.clock.now.load(.acquire) + 60_001, .release);
    r.launcher.sweepOnce();
    try testing.expect(!r.exists(".agents"));
    try testing.expectEqual(@as(usize, 0), (try @import("files.zig").loadWorkspaces(r.a(), io, r.data)).len);
    try testing.expect(r.ts.mlog.contains("launch: removed the agy plugin copy in "));
}

test "the record comes before the copy" {
    var r: Rig = undefined;
    try r.init(.{ .attempts_ms = &.{0} }, true);
    defer r.deinit();
    try r.summon();
    r.settle();
    // A file where the .agents folder would go: the copy can't be written.
    try r.tmp.dir.writeFile(io, .{ .sub_path = ".agents", .data = "not a folder" });
    try r.ok(sabaoth, .{ .spawn = .{ .slug = "scan", .agent = .agy } });
    r.settle();

    const listed = try @import("files.zig").loadWorkspaces(r.a(), io, r.data);
    try testing.expectEqual(@as(usize, 1), listed.len);
    try testing.expectEqual(model.AgentState.lost, try r.agentState("sabaoth/scan"));
}

test "agy archon writes workspace copy and sweep keeps it while live" {
    var r: Rig = undefined;
    try r.init(.{ .attempts_ms = &.{0}, .sweep_ms = 1_000_000_000, .keep_ms = 60_000 }, true);
    defer r.deinit();
    try r.ok(.user, .{ .summon = .{ .name = "Iao", .goal = "neon", .cwd = r.root, .agent = .agy, .level = .xhigh } });
    r.settle();

    try testing.expect(r.exists(".agents/plugins/pleroma/hooks.json"));
    const tabs = try r.tabsFor("iao");
    try testing.expectEqual(@as(usize, 1), tabs.len);
    try testing.expectEqualStrings("C:\\g\\agy.exe", tabs[0].argv[6]);
    try testing.expectEqualStrings("gemini-4-neon-xhigh", tabs[0].argv[8]);

    r.ts.clock.now.store(r.ts.clock.now.load(.acquire) + 60_001, .release);
    r.launcher.sweepOnce();
    try testing.expect(r.exists(".agents/plugins/pleroma/hooks.json"));

    try r.ok(.user, .{ .retire = .{ .archon = "iao" } });
    r.settle();
    r.ts.clock.now.store(r.ts.clock.now.load(.acquire) + 60_001, .release);
    r.launcher.sweepOnce();
    try testing.expect(!r.exists(".agents"));
}

test "a launch's prompt and billing reach the argv" {
    var r: Rig = undefined;
    try r.init(.{ .attempts_ms = &.{0} }, true);
    defer r.deinit();
    try r.summon();
    r.settle();
    try r.ok(sabaoth, .{ .spawn = .{ .slug = "paid", .agent = .claude, .billing = .api } });
    r.settle();

    // An API Familiar runs under the runner: headless right after "exec <id> --".
    const first = try r.tabsFor("sabaoth/paid");
    try testing.expectEqual(@as(usize, 1), first.len);
    try testing.expectEqualStrings("--", first[0].argv[5]);
    try expectArgvEql(&.{ "C:\\p\\pleroma.exe", "headless", "--", "C:\\c\\claude.exe" }, first[0].argv[6..10]);
    try testing.expect(r.exists("data/adapters/claude/familiar-api-settings.json"));

    // The switch closes its tab; the gone that follows relaunches it on the subscription with the prompt.
    try r.ok(.system, .{ .switch_billing = .{ .agent = "sabaoth/paid", .reason = .budget, .detail = "the budget is used up" } });
    r.settle();
    try r.ok(.system, .{ .gone = .{ .agent = "sabaoth/paid" } });
    r.settle();

    const tabs = try r.tabsFor("sabaoth/paid");
    try testing.expectEqual(@as(usize, 2), tabs.len);
    const argv = tabs[1].argv;
    try testing.expectEqualStrings("C:\\c\\claude.exe", argv[6]);
    try testing.expectEqualStrings("--resume", argv[7]);
    for (argv) |arg| try testing.expect(!std.mem.eql(u8, arg, "headless"));
    try testing.expectEqualStrings("Pleroma: you were moved from the API key to the subscription (the budget is used up). Your conversation is intact; carry on with your task.", argv[argv.len - 1]);
}

/// An opener that records what the Launcher asked for and opens nothing.
const RecordingOpener = struct {
    agent: []const u8 = "",
    cwd: []const u8 = "",
    argv: []const []const u8 = &.{},

    fn opener(self: *RecordingOpener) launcher_mod.Opener {
        return .{ .ctx = self, .openFn = open };
    }

    fn open(ctx: ?*anyopaque, _: Allocator, agent_id: []const u8, cwd: []const u8, argv: []const []const u8) anyerror!@import("../rex/rex.zig").Tab {
        const self: *RecordingOpener = @ptrCast(@alignCast(ctx.?));
        self.deinit();
        self.* = .{};
        self.agent = try gpa.dupe(u8, agent_id);
        self.cwd = try gpa.dupe(u8, cwd);
        const copy = try gpa.alloc([]const u8, argv.len);
        for (argv, copy) |arg, *c| c.* = try gpa.dupe(u8, arg);
        self.argv = copy;
        return .{ .window = "w", .block = "b" };
    }

    fn deinit(self: *RecordingOpener) void {
        gpa.free(self.agent);
        gpa.free(self.cwd);
        for (self.argv) |arg| gpa.free(arg);
        gpa.free(self.argv);
    }
};

fn hasArg(argv: []const []const u8, flag: []const u8, value: []const u8) bool {
    for (argv[0 .. argv.len - 1], argv[1..]) |f, v| {
        if (std.mem.eql(u8, f, flag) and std.mem.eql(u8, v, value)) return true;
    }
    return false;
}

test "an Aeon's launch writes his brief and opens with his own settings and role file" {
    var rec: RecordingOpener = .{};
    var r: Rig = undefined;
    try r.initWith(.{ .attempts_ms = &.{0} }, true, rec.opener());
    defer r.deinit();
    defer rec.deinit();
    try r.ts.horos();
    r.ts.hub.drain();
    r.launcher.drain();

    try testing.expectEqualStrings("horos", rec.agent);
    try testing.expectEqualStrings(testkit.horos_home, rec.cwd);
    try testing.expect(hasArg(rec.argv, "--name", "Horos"));
    try testing.expect(hasArg(rec.argv, "--settings", try r.path("data\\adapters\\claude\\aeon-settings.json")));
    try testing.expect(hasArg(rec.argv, "--append-system-prompt-file", try r.path("data\\adapters\\roles\\aeon-horos.md")));
    for (rec.argv) |arg| try testing.expect(!std.mem.eql(u8, arg, "--model"));

    try testing.expect(std.mem.startsWith(u8, try r.read("data/shared/briefs/horos.md"), "# Brief: Aeon Horos\n\n**Your job:** Verifier"));
    try testing.expect(r.exists("data/adapters/roles/aeon-horos.md"));
}

test "Horos's review launch names the packet" {
    var rec: RecordingOpener = .{};
    var r: Rig = undefined;
    try r.initWith(.{ .attempts_ms = &.{0} }, true, rec.opener());
    defer r.deinit();
    defer rec.deinit();
    try r.summon();
    r.settle();
    // A review Familiar with a cwd of its own and a base (preflight doesn't run in this Rig),
    // working, done, then its packet is written.
    try r.ok(sabaoth, .{ .spawn = .{ .slug = "rev", .agent = .claude, .cwd = "C:\\work\\app-rev", .review = true, .base = "b0b0" } });
    r.settle();
    try r.ok(.system, .{ .program_status = .{ .agent = "sabaoth/rev", .status = .{ .state = .working } } });
    try r.ok(.{ .agent = "sabaoth/rev" }, .{ .done = .{ .summary = "s1" } });
    try r.ok(.system, .{ .packet_written = .{ .agent = "sabaoth/rev", .round = 1, .aeon_home = testkit.horos_home } });
    r.settle();

    try testing.expectEqualStrings("horos", rec.agent);
    try testing.expectEqualStrings(testkit.horos_home, rec.cwd);
    const review = try r.path("data\\shared\\reviews\\sabaoth~rev\\round-1\\review.md");
    const want = try std.fmt.allocPrint(r.a(), "Read your review at {s} and start.", .{review});
    try testing.expectEqualStrings(want, rec.argv[rec.argv.len - 1]);
    try testing.expect(hasArg(rec.argv, "--permission-mode", "dontAsk"));
    try testing.expect(hasArg(rec.argv, "--disallowedTools", recipe.aeon_disallowed_tools));

    const b = try r.read("data/shared/briefs/horos.md");
    try testing.expect(std.mem.find(u8, b, "**Your review:** ") != null);
    const line = try std.fmt.allocPrint(r.a(), "**Your review:** {s} (Sabaoth's rev, round 1). Read it and start.", .{review});
    try testing.expect(std.mem.find(u8, b, line) != null);
}

/// The value after "--settings" in a launch's argv.
fn settingsArg(argv: []const []const u8) ?[]const u8 {
    for (argv[0 .. argv.len - 1], argv[1..]) |f, v| {
        if (std.mem.eql(u8, f, "--settings")) return v;
    }
    return null;
}

/// Sabaoth's review Familiar in cwd, done, with its round-1 packet written (author_dir as given); Horos takes or queues it.
fn packReview(r: *Rig, slug: []const u8, cwd: []const u8, author_dir: bool) !void {
    const id = try std.fmt.allocPrint(r.a(), "sabaoth/{s}", .{slug});
    try r.ok(sabaoth, .{ .spawn = .{ .slug = slug, .agent = .claude, .cwd = cwd, .review = true, .base = "b0b0" } });
    r.settle();
    try r.ok(.system, .{ .program_status = .{ .agent = id, .status = .{ .state = .working } } });
    try r.ok(.{ .agent = id }, .{ .done = .{ .summary = "s1" } });
    try r.ok(.system, .{ .packet_written = .{ .agent = id, .round = 1, .aeon_home = testkit.horos_home, .author_dir = author_dir } });
    r.settle();
}

/// Horos passes the review he holds, from a tab bound to him and working (the RecordingOpener binds none).
fn horosPasses(r: *Rig) !void {
    try r.ok(.system, .{ .bind_rex = .{ .agent = "horos", .session_id = "s1", .window_id = "w1", .block_id = "b1" } });
    try r.ok(.system, .{ .program_status = .{ .agent = "horos", .status = .{ .state = .working } } });
    try r.ok(.{ .agent = "horos" }, .{ .verdict = .{ .verdict = .pass } });
    r.settle();
}

/// The file the launch's --settings names, as the launch left it.
fn readSettings(r: *Rig, argv: []const []const u8) ![]const u8 {
    const path = settingsArg(argv) orelse return error.NoSettings;
    return std.Io.Dir.cwd().readFileAlloc(io, path, r.a(), .limited(1 << 20));
}

test "Horos's launch with the folder writes his review settings" {
    var rec: RecordingOpener = .{};
    var r: Rig = undefined;
    try r.initWith(.{ .attempts_ms = &.{0} }, true, rec.opener());
    defer r.deinit();
    defer rec.deinit();
    try r.summon();
    r.settle();
    try packReview(&r, "rev", "C:\\work\\app-rev", true);

    try testing.expectEqualStrings("horos", rec.agent);
    const named = settingsArg(rec.argv).?;
    try testing.expectEqualStrings(try r.path("data\\adapters\\claude\\aeon-horos-review.json"), named);
    const bytes = try readSettings(&r, rec.argv);
    const shared = try r.path("data\\shared");
    try testing.expectEqualStrings(try configs.claudeSettingsWith(r.a(), .aeon, exes.pleroma, shared, &.{"C:\\work\\app-rev"}), bytes);
    // The Familiar's folder follows shared, and he is still read-only.
    const dirs_at = std.mem.find(u8, bytes, "\"additionalDirectories\":[").?;
    const folder_at = std.mem.find(u8, bytes[dirs_at..], "\"C:\\\\work\\\\app-rev\"").?;
    const shared_at = std.mem.find(u8, bytes[dirs_at..], "shared\"").?;
    try testing.expect(shared_at < folder_at);
    try testing.expect(std.mem.find(u8, bytes, "\"allow\":[\"mcp__pleroma__*\"]") != null);
    try testing.expect(hasArg(rec.argv, "--disallowedTools", recipe.aeon_disallowed_tools));
    try testing.expect(hasArg(rec.argv, "--permission-mode", "dontAsk"));
    // His packet-only settings are written too, untouched by the folder.
    try testing.expect(r.exists("data/adapters/claude/aeon-settings.json"));
    const plain = try r.read("data/adapters/claude/aeon-settings.json");
    try testing.expect(std.mem.find(u8, plain, "app-rev") == null);
}

test "Horos's stalled launch is retried packet-only, with no review settings" {
    var rec: RecordingOpener = .{};
    var r: Rig = undefined;
    try r.initWith(.{ .attempts_ms = &.{0} }, true, rec.opener());
    defer r.deinit();
    defer rec.deinit();
    try r.summon();
    r.settle();
    try packReview(&r, "rev", "C:\\work\\app-rev", true);
    try testing.expect(std.mem.endsWith(u8, settingsArg(rec.argv).?, "aeon-horos-review.json"));
    // The Familiar's gate keeps author_dir; Horos's own record is what the retry clears.
    const Q = struct { gate: bool, horos: bool };
    const before = try r.ts.hub.query(Q, r.a(), {}, struct {
        fn f(_: void, _: Allocator, st: *const State) anyerror!Q {
            return .{ .gate = st.get("sabaoth/rev").?.gate.?.author_dir, .horos = st.get("horos").?.aeon.?.author_dir };
        }
    }.f);
    try testing.expect(before.gate and before.horos);

    try r.tmp.dir.deleteFile(io, "data/adapters/claude/aeon-horos-review.json");
    _ = r.ts.clock.now.fetchAdd((model.Limits{}).review_stall_ms, .acq_rel);
    try r.ok(.system, .tick);
    r.settle();

    const after = try r.ts.hub.query(Q, r.a(), {}, struct {
        fn f(_: void, _: Allocator, st: *const State) anyerror!Q {
            return .{ .gate = st.get("sabaoth/rev").?.gate.?.author_dir, .horos = st.get("horos").?.aeon.?.author_dir };
        }
    }.f);
    try testing.expect(after.gate);
    try testing.expect(!after.horos);
    try testing.expectEqualStrings(try r.path("data\\adapters\\claude\\aeon-settings.json"), settingsArg(rec.argv).?);
    try testing.expect(!r.exists("data/adapters/claude/aeon-horos-review.json"));
}

test "Horos's review settings stay after the review, and the next folder launch rewrites them" {
    var rec: RecordingOpener = .{};
    var r: Rig = undefined;
    try r.initWith(.{ .attempts_ms = &.{0} }, true, rec.opener());
    defer r.deinit();
    defer rec.deinit();
    try r.summon();
    r.settle();
    const review_file = "data/adapters/claude/aeon-horos-review.json";

    try packReview(&r, "a", "C:\\work\\app-a", true);
    try testing.expect(std.mem.endsWith(u8, settingsArg(rec.argv).?, "aeon-horos-review.json"));
    const first = try r.read(review_file);
    try testing.expect(std.mem.find(u8, first, "app-a") != null);
    try horosPasses(&r);

    // A packet-only launch names his plain settings and leaves the old file alone.
    try packReview(&r, "b", "C:\\work\\app-b", false);
    try testing.expectEqualStrings(try r.path("data\\adapters\\claude\\aeon-settings.json"), settingsArg(rec.argv).?);
    try testing.expectEqualStrings(first, try r.read(review_file));
    try horosPasses(&r);

    // The next folder launch is for another Familiar: the file now lists its folder, not the first's.
    try packReview(&r, "c", "C:\\work\\app-c", true);
    try testing.expectEqualStrings(try r.path("data\\adapters\\claude\\aeon-horos-review.json"), settingsArg(rec.argv).?);
    const second = try r.read(review_file);
    try testing.expect(std.mem.find(u8, second, "app-c") != null);
    try testing.expect(std.mem.find(u8, second, "app-a") == null);
}

test "Horos's first prompt, taken from his launch, marks the review taken through the hub" {
    var rec: RecordingOpener = .{};
    var r: Rig = undefined;
    try r.initWith(.{ .attempts_ms = &.{0} }, true, rec.opener());
    defer r.deinit();
    defer rec.deinit();
    try r.summon();
    r.settle();
    try packReview(&r, "rev", "C:\\work\\app-rev", true);

    const taken = struct {
        fn f(_: void, _: Allocator, st: *const State) anyerror!bool {
            return st.get("horos").?.aeon.?.taken;
        }
    }.f;
    try testing.expect(!try r.ts.hub.query(bool, r.a(), {}, taken));

    // The prompt his claude receives is the argv's text after "--"; his prompt hook runs it through the hub.
    const prompt = rec.argv[rec.argv.len - 1];
    try testing.expect(std.mem.startsWith(u8, prompt, "Read your review at "));
    var mail: std.json.ObjectMap = .empty;
    try mail.put(r.a(), "prompt", .{ .string = "📬 You have mail." });
    _ = try r.ts.hub.hook(r.a(), "horos", .claude, .prompt, .{ .object = mail });
    r.settle();
    try testing.expect(!try r.ts.hub.query(bool, r.a(), {}, taken));

    var obj: std.json.ObjectMap = .empty;
    try obj.put(r.a(), "prompt", .{ .string = prompt });
    _ = try r.ts.hub.hook(r.a(), "horos", .claude, .prompt, .{ .object = obj });
    r.settle();
    try testing.expect(try r.ts.hub.query(bool, r.a(), {}, taken));
    // A taken review never stalls, and a second prompt is accepted with nothing.
    _ = try r.ts.hub.hook(r.a(), "horos", .claude, .prompt, .{ .object = obj });
    _ = r.ts.clock.now.fetchAdd(10 * (model.Limits{}).review_stall_ms, .acq_rel);
    try r.ok(.system, .tick);
    r.settle();
    try testing.expectEqual(model.AgentState.starting, try r.agentState("horos"));
}

test "boot's gone carries resync" {
    const cmd = launcher_mod.bootGone("horos");
    try testing.expectEqualStrings("horos", cmd.gone.agent);
    try testing.expect(cmd.gone.resync);
}

// The outcome only: boot picks unbound agents, and core requeues an unbound reviewer either way, so this doesn't tell resync apart; "boot's gone carries resync" does.
test "boot sends an unbound reviewing Horos's review back to the queue" {
    var r: Rig = undefined;
    try r.init(.{ .attempts_ms = &.{0} }, false);
    defer r.deinit();
    try r.summon();
    try r.ok(.system, .{ .bind_rex = .{ .agent = "sabaoth", .session_id = "session:9", .window_id = "window:9", .block_id = "block:9" } });
    try r.ok(sabaoth, .{ .spawn = .{ .slug = "rev", .agent = .claude, .cwd = "C:\\work\\app-rev", .review = true, .base = "b0b0" } });
    try r.ok(.system, .{ .bind_rex = .{ .agent = "sabaoth/rev", .session_id = "session:9", .window_id = "window:8", .block_id = "block:8" } });
    try r.ok(.system, .{ .program_status = .{ .agent = "sabaoth/rev", .status = .{ .state = .working } } });
    try r.ok(.{ .agent = "sabaoth/rev" }, .{ .done = .{ .summary = "s1" } });
    try r.ok(.system, .{ .packet_written = .{ .agent = "sabaoth/rev", .round = 1, .aeon_home = testkit.horos_home } });
    // Horos holds the review, starting, with no tab (the Launcher hasn't run).
    try testing.expectEqual(model.AgentState.starting, try r.agentState("horos"));
    try testing.expect(!try r.bound("horos"));

    try r.start();
    r.settle();

    try testing.expectEqual(model.AgentState.lost, try r.agentState("horos"));
    const Q = struct { queued: usize, reviewing_null: bool };
    const q = try r.ts.hub.query(Q, r.a(), {}, struct {
        fn f(_: void, ar: Allocator, st: *const State) anyerror!Q {
            return .{
                .queued = (try st.reviewQueue(ar)).len,
                .reviewing_null = st.get("horos").?.aeon.?.reviewing == null,
            };
        }
    }.f);
    try testing.expectEqual(@as(usize, 1), q.queued);
    try testing.expect(q.reviewing_null);
    try testing.expectEqual(@as(usize, 0), (try r.tabsFor("horos")).len);
}

test "stopFor gives up while an open is in flight, and stop joins it after" {
    var r: Rig = undefined;
    try r.init(.{ .attempts_ms = &.{0} }, true);
    defer r.deinit();
    try r.summon();
    r.settle();
    var gate: Gate = .{};
    defer gate.release.store(true, .release);
    r.fake.onNextCall("openTab", &gate, Gate.hold);
    try r.ok(sabaoth, .{ .spawn = .{ .slug = "c", .agent = .claude } });
    try gate.waitEntered();

    // c's open is held in Rex: the bounded stop raises the flag and gives up at its limit.
    const started = std.Io.Clock.awake.now(io).toMilliseconds();
    try testing.expect(!r.launcher.stopFor(50));
    const took = std.Io.Clock.awake.now(io).toMilliseconds() - started;
    try testing.expect(took >= 45 and took < 2000);
    try testing.expect(r.launcher.stopping.load(.acquire));
    try testing.expect(r.launcher.worker != null);

    // Released, the open finishes and binds, and the later stop joins the worker.
    gate.release.store(true, .release);
    r.launcher.stop();
    try testing.expect(r.launcher.worker == null);
    r.ts.hub.drain();
    r.rex_sink.drain();
    r.ts.hub.drain();
    try testing.expect(try r.bound("sabaoth/c"));
}

test "stopFor joins an idle Launcher at once, and one never started" {
    var r: Rig = undefined;
    try r.init(.{ .attempts_ms = &.{0} }, true);
    defer r.deinit();
    try r.summon();
    r.settle();
    const started = std.Io.Clock.awake.now(io).toMilliseconds();
    try testing.expect(r.launcher.stopFor(5000));
    try testing.expect(std.Io.Clock.awake.now(io).toMilliseconds() - started < 1000);
    try testing.expect(r.launcher.worker == null);
    // A second bounded stop, and the plain one, are still safe.
    try testing.expect(r.launcher.stopFor(5000));
    r.launcher.stop();

    var u: Rig = undefined;
    try u.init(.{ .attempts_ms = &.{0} }, false);
    defer u.deinit();
    try testing.expect(u.launcher.stopFor(5000));
}
