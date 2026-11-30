const std = @import("std");
const testing = std.testing;
const rt = @import("../rt.zig");
const identity = @import("../core/identity.zig");
const routing = @import("../core/routing.zig");
const state_mod = @import("../core/state.zig");
const log = @import("../log.zig");
const kit = @import("testkit.zig");
const hub_mod = @import("hub.zig");
const store_mod = @import("store.zig");
const sinks = @import("sinks.zig");

const gpa = testing.allocator;

/// A Hub over a real Store in a tmpDir, with the three P2 sinks.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []const u8,
    st: state_mod.State,
    store: store_mod.Store,
    prng: std.Random.DefaultPrng,
    clock: kit.ManualClock = .{},
    mlog: log.MemoryLog,
    hub: hub_mod.Hub = undefined,
    launch_sink: sinks.LaunchFileSink = undefined,
    codex_sink: sinks.CodexSink = undefined,
    log_sink: sinks.LogSink = undefined,
    seal_sink: sinks.SealSink = undefined,
    arena_state: std.heap.ArenaAllocator,

    fn init(f: *Fixture) !void {
        return f.initWith(null);
    }

    /// quantum null keeps the Kamea off, as init does.
    fn initWith(f: *Fixture, quantum: ?@import("../kamea/types.zig").Entropy) !void {
        f.tmp = std.testing.tmpDir(.{});
        f.arena_state = .init(gpa);
        f.root = try f.tmp.dir.realPathFileAlloc(rt.io(), ".", f.arena_state.allocator());
        f.st = state_mod.State.init(gpa);
        var diag: store_mod.OpenDiag = .{};
        f.store = try store_mod.Store.open(gpa, rt.io(), f.root, &f.st, &diag);
        f.prng = .init(42);
        f.mlog = .init(gpa);
        f.hub = hub_mod.Hub.init(gpa, &f.st, .{ .ctx = &f.store, .appendFn = appendToStore }, f.clock.clock(), f.prng.random(), f.mlog.log(), .{ .tick_ms = 0, .quantum = quantum }, 0);
        f.launch_sink = .{ .store = &f.store, .log = f.mlog.log() };
        f.codex_sink = .{ .store = &f.store, .log = f.mlog.log(), .utc_offset_min = -360 };
        f.log_sink = .{ .log = f.mlog.log() };
        f.seal_sink = .{ .store = &f.store, .log = f.mlog.log(), .codex = &f.codex_sink };
        try f.hub.addSink(f.launch_sink.sink());
        try f.hub.addSink(f.codex_sink.sink());
        try f.hub.addSink(f.seal_sink.sink());
        try f.hub.addSink(f.log_sink.sink());
        try f.hub.start();
    }

    fn appendToStore(ctx: ?*anyopaque, scratch: std.mem.Allocator, lines: []const @import("../core/event.zig").Line) anyerror!void {
        const s: *store_mod.Store = @ptrCast(@alignCast(ctx.?));
        try s.append(scratch, lines);
    }

    fn deinit(f: *Fixture) void {
        f.hub.stop();
        f.hub.deinit();
        f.store.close();
        f.st.deinit();
        f.mlog.deinit();
        f.arena_state.deinit();
        f.tmp.cleanup();
    }

    fn ok(f: *Fixture, caller: routing.Caller, cmd: @import("../core/core.zig").Command) !void {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        switch (try f.hub.submit(arena_state.allocator(), caller, cmd)) {
            .accepted => {},
            .refused => |r| {
                std.debug.print("refused {t}: {s}\n", .{ r.code, r.message });
                return error.TestUnexpectedResult;
            },
        }
        f.hub.drain();
    }
};

test "the launch sink writes a launch file" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.ok(.user, .{ .summon = .{ .name = "Sabaoth", .goal = "g", .cwd = "C:\\w" } });
    try f.ok(.{ .agent = "sabaoth" }, .{ .spawn = .{ .slug = "fix-auth", .agent = .claude } });
    const a = f.arena_state.allocator();
    const l = try store_mod.takeLaunch(a, rt.io(), f.root, "sabaoth/fix-auth");
    try testing.expectEqual(@import("../core/model.zig").Role.familiar, l.role);
    try testing.expectEqual(@import("../core/model.zig").AgentKind.claude, l.kind);
    try testing.expect(routing.authenticate(&f.st, identity.hash("x"), "sabaoth/fix-auth", l.token) != null);
}

test "the Codex sink writes the Archon's files" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.ok(.user, .{ .summon = .{ .name = "Sabaoth", .goal = "g", .cwd = "C:\\w" } });
    try f.ok(.{ .agent = "sabaoth" }, .{ .codex_add = .{ .kind = .decision, .text = "keep the session" } });
    const a = f.arena_state.allocator();
    const archon_md = try f.tmp.dir.readFileAlloc(rt.io(), "shared/codex/sabaoth/archon.md", a, .limited(1 << 20));
    try testing.expect(std.mem.find(u8, archon_md, "keep the session") != null);
    _ = try f.tmp.dir.readFileAlloc(rt.io(), "shared/codex/sabaoth/index.md", a, .limited(1 << 20));
}

test "an Aeon's Codex goes under codex/aeons, never codex/horos" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.ok(.user, .{ .wake_aeon = .{ .aeon = "horos", .cwd = "C:\\h" } });
    try f.ok(.{ .agent = "horos" }, .{ .codex_add = .{ .text = "x" } });
    f.hub.drain();
    const a = f.arena_state.allocator();
    const md = try f.tmp.dir.readFileAlloc(rt.io(), "shared/codex/aeons/horos.md", a, .limited(1 << 20));
    try testing.expect(std.mem.startsWith(u8, md, "# Codex · Horos\n\nAeon · Verifier"));
    const idx = try f.tmp.dir.readFileAlloc(rt.io(), "shared/codex/aeons/index.md", a, .limited(1 << 20));
    try testing.expect(std.mem.find(u8, idx, "| [Horos](horos.md) | ") != null);
    try testing.expectError(error.FileNotFound, f.tmp.dir.openDir(rt.io(), "shared/codex/horos", .{}));
}

test "the log sink logs effects without tokens" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.ok(.user, .{ .summon = .{ .name = "Sabaoth", .goal = "g", .cwd = "C:\\w" } });
    try testing.expect(f.mlog.contains("effect create_session sabaoth"));
    try testing.expect(f.mlog.contains("effect launch sabaoth"));
    const a = f.arena_state.allocator();
    const l = try store_mod.takeLaunch(a, rt.io(), f.root, "sabaoth");
    try testing.expect(!f.mlog.contains(l.token));
}

test "the Codex sink with no fixed offset renders in the machine's current offset" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.codex_sink.utc_offset_min = null;
    f.clock.now.store(kit.t0, .release);
    try f.ok(.user, .{ .summon = .{ .name = "Sabaoth", .goal = "g", .cwd = "C:\\w" } });
    try f.ok(.{ .agent = "sabaoth" }, .{ .codex_add = .{ .kind = .decision, .text = "keep the session" } });
    const a = f.arena_state.allocator();
    const md = try f.tmp.dir.readFileAlloc(rt.io(), "shared/codex/sabaoth/archon.md", a, .limited(1 << 20));
    var buf: [16]u8 = undefined;
    const want = @import("../core/codex.zig").formatTime(&buf, kit.t0, @import("clock.zig").utcOffsetMinutes(rt.env()));
    try testing.expect(std.mem.find(u8, md, want) != null);
}

test "retire draws the Seal of Completion" {
    const types = @import("../kamea/types.zig");
    var bytes: [1025]u8 = @splat(0);
    bytes[0] = 1; // r90
    var fixed: types.FixedEntropy = .{ .bytes = &bytes };
    var f: Fixture = undefined;
    try f.initWith(fixed.entropy());
    defer f.deinit();
    try f.ok(.user, .{ .summon = .{ .name = "Ialdabaoth", .goal = "weave the Kamea", .cwd = "C:\\w" } });
    try f.ok(.{ .agent = "ialdabaoth" }, .{ .codex_add = .{ .kind = .decision, .text = "use Agrippa's squares" } });
    f.clock.now.store(kit.t0 + 3_600_000, .release);
    try f.ok(.user, .{ .retire = .{ .archon = "ialdabaoth", .summary = "the Kamea <shipped>" } });

    const a = f.arena_state.allocator();
    const svg = try f.tmp.dir.readFileAlloc(rt.io(), "shared/codex/ialdabaoth/seal.svg", a, .limited(1 << 20));
    const txt = try f.tmp.dir.readFileAlloc(rt.io(), "shared/codex/ialdabaoth/seal.txt", a, .limited(1 << 20));
    try testing.expect(std.mem.find(u8, svg, "<svg") != null);
    try testing.expect(std.mem.find(u8, svg, "Ialdabaoth") != null);
    try testing.expect(std.mem.find(u8, svg, "the Kamea &lt;shipped&gt;") != null);
    try testing.expect(std.mem.find(u8, svg, "<shipped>") == null);
    try testing.expect(std.mem.find(u8, txt, "Ialdabaoth") != null);
    try testing.expect(std.mem.find(u8, txt, "the Kamea <shipped>") != null);
    // The date is the retire's, in the Codex sink's zone (UTC-6 here).
    var buf: [16]u8 = undefined;
    const date = @import("../core/codex.zig").formatTime(&buf, kit.t0 + 3_600_000, -360);
    try testing.expect(std.mem.find(u8, txt, date) != null);
    // The Seal is the same as kamea_view gives for this state.
    const archon_md = try f.tmp.dir.readFileAlloc(rt.io(), "shared/codex/ialdabaoth/archon.md", a, .limited(1 << 20));
    try testing.expect(std.mem.find(u8, archon_md, "result · Retired: the Kamea <shipped> · Seal: codex/ialdabaoth/seal.svg") != null);
    try testing.expect(f.mlog.contains("effect write_seal ialdabaoth"));
}

test "an Archon from before the Kamea still gets its Seal" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.ok(.user, .{ .summon = .{ .name = "Sabaoth", .goal = "g", .cwd = "C:\\w" } });
    try f.ok(.user, .{ .retire = .{ .archon = "Sabaoth" } });
    const a = f.arena_state.allocator();
    const svg = try f.tmp.dir.readFileAlloc(rt.io(), "shared/codex/sabaoth/seal.svg", a, .limited(1 << 20));
    try testing.expect(std.mem.find(u8, svg, "<svg") != null);
    const txt = try f.tmp.dir.readFileAlloc(rt.io(), "shared/codex/sabaoth/seal.txt", a, .limited(1 << 20));
    try testing.expect(std.mem.find(u8, txt, "Sabaoth") != null);
    const archon_md = try f.tmp.dir.readFileAlloc(rt.io(), "shared/codex/sabaoth/archon.md", a, .limited(1 << 20));
    try testing.expect(std.mem.find(u8, archon_md, "result · Seal of Completion: codex/sabaoth/seal.svg") != null);
}
