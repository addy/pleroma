const std = @import("std");
const toggle = @import("toggle.zig");
const run = @import("../rex/run.zig");
const rex_mod = @import("../rex/rex.zig");

const testing = std.testing;

const real_view =
    \\{"apps":1,"views":[{"session_id":"session:1","label":"quiet-ember","active_window_id":"window:1",
    \\  "windows":[{"window_id":"window:1","label":"Claude · Pleroma P5","focused_block_id":"block:1",
    \\    "layers":[{"layer_id":"layer:1","kind":"tiled","blocks":[{"block_id":"block:1","label":"shell"}]},
    \\              {"layer_id":"layer:2","kind":"floating","state":"minimized","blocks":[{"block_id":"block:2","label":"Pleroma"}]}]}]}]}
;

fn arenaOf(state: *std.heap.ArenaAllocator) std.mem.Allocator {
    return state.allocator();
}

test "parseGathered reads a real view" {
    var st = std.heap.ArenaAllocator.init(testing.allocator);
    defer st.deinit();
    const g = try toggle.parseGathered(arenaOf(&st), real_view);
    try testing.expectEqual(@as(u32, 1), g.apps);
    try testing.expectEqual(@as(usize, 1), g.views.len);
    const v = g.views[0];
    try testing.expectEqualStrings("session:1", v.id);
    try testing.expectEqualStrings("quiet-ember", v.label);
    try testing.expectEqualStrings("window:1", v.active_window.?);
    const w = v.windows[0];
    try testing.expectEqualStrings("window:1", w.id);
    try testing.expectEqualStrings("Claude · Pleroma P5", w.label);
    try testing.expectEqualStrings("block:1", w.focused_block.?);
    try testing.expectEqual(@as(usize, 2), w.layers.len);
    try testing.expect(!w.layers[0].floating);
    try testing.expect(!w.layers[0].minimized);
    try testing.expectEqualStrings("shell", w.layers[0].blocks[0].label);
    try testing.expect(w.layers[1].floating);
    try testing.expect(w.layers[1].minimized);
    try testing.expectEqualStrings("layer:2", w.layers[1].id);
    try testing.expectEqualStrings("Pleroma", w.layers[1].blocks[0].label);

    try testing.expectError(error.BadRexOutput, toggle.parseGathered(arenaOf(&st), "not json at all"));
    try testing.expectError(error.BadRexOutput, toggle.parseGathered(arenaOf(&st), "[1,2]"));
}

test "parseView reads one session.view reply" {
    var st = std.heap.ArenaAllocator.init(testing.allocator);
    defer st.deinit();
    const v = try toggle.parseView(arenaOf(&st),
        \\{"session_id":"session:9","label":"x","active_window_id":null,"windows":{}}
    );
    try testing.expectEqualStrings("session:9", v.id);
    try testing.expect(v.active_window == null);
    try testing.expectEqual(@as(usize, 0), v.windows.len);
    try testing.expectError(error.BadRexOutput, toggle.parseView(arenaOf(&st), "nope"));
}

test "empty lists may be objects" {
    var st = std.heap.ArenaAllocator.init(testing.allocator);
    defer st.deinit();
    const a = arenaOf(&st);
    const g0 = try toggle.parseGathered(a, "{\"apps\":0,\"views\":{}}");
    try testing.expectEqual(@as(usize, 0), g0.views.len);
    const g1 = try toggle.parseGathered(a,
        \\{"apps":1,"views":[{"session_id":"s","label":"l","windows":{}}]}
    );
    try testing.expectEqual(@as(usize, 0), g1.views[0].windows.len);
    const g2 = try toggle.parseGathered(a,
        \\{"apps":1,"views":[{"session_id":"s","label":"l","active_window_id":"w","windows":[{"window_id":"w","label":"t","layers":{}}]}]}
    );
    try testing.expectEqual(@as(usize, 0), g2.views[0].windows[0].layers.len);
    const g3 = try toggle.parseGathered(a,
        \\{"apps":1,"views":[{"session_id":"s","label":"l","active_window_id":"w","windows":[{"window_id":"w","label":"t","layers":[{"layer_id":"y","kind":"tiled","blocks":{}}]}]}]}
    );
    try testing.expectEqual(@as(usize, 0), g3.views[0].windows[0].layers[0].blocks.len);

    // A session with "windows":{} and no active window.
    var fake: Fake = .{ .gathered = .{ .apps = 1, .views = g1.views } };
    const out = toggle.toggle(a, fake.rex(), .{ .ui_argv = &.{ "p", "ui" } });
    try testing.expect(!out.changed);
    try testing.expectEqualStrings("That session has no tab to open the pane in.", out.message);
}

test "labelFromTitle" {
    try testing.expectEqualStrings("Claude · Pleroma P5", toggle.labelFromTitle("Claude · Pleroma P5 - Rex"));
    try testing.expectEqualStrings("Claude · Pleroma P5", toggle.labelFromTitle("Claude · Pleroma P5"));
    try testing.expectEqualStrings("Rex", toggle.labelFromTitle("Rex"));
}

fn blk(comptime id: []const u8, comptime label: []const u8) toggle.BlockInfo {
    return .{ .id = id, .label = label };
}

fn win(id: []const u8, label: []const u8, focused: ?[]const u8, layers: []const toggle.LayerInfo) toggle.WindowInfo {
    return .{ .id = id, .label = label, .focused_block = focused, .layers = layers };
}

fn sess(id: []const u8, label: []const u8, active: ?[]const u8, windows: []const toggle.WindowInfo) toggle.SessionView {
    return .{ .id = id, .label = label, .active_window = active, .windows = windows };
}

const no_layers: []const toggle.LayerInfo = &.{};

test "pickSession" {
    const a = sess("s1", "a", "w1", &.{win("w1", "Alpha", null, no_layers)});
    const b = sess("s2", "b", "w2", &.{win("w2", "Beta", null, no_layers)});
    const b2 = sess("s3", "b2", "w3", &.{win("w3", "Beta", null, no_layers)});
    const views = [_]toggle.SessionView{ a, b };

    // only wins; only naming no view gives none.
    const p1 = toggle.pickSession(&views, "s2", "Alpha", 2);
    try testing.expectEqualStrings("s2", p1.view.id);
    try testing.expect(toggle.pickSession(&views, "s9", null, 2) == .none);
    // One attached session wins with no title.
    const one = [_]toggle.SessionView{a};
    try testing.expectEqualStrings("s1", toggle.pickSession(&one, null, null, 1).view.id);
    // One view of two attached sessions doesn't: the title must match it (P6 checkpoint).
    try testing.expect(toggle.pickSession(&one, null, "Gamma", 2) == .none);
    try testing.expect(toggle.pickSession(&one, null, null, 2) == .none);
    try testing.expectEqualStrings("s1", toggle.pickSession(&one, null, "Alpha", 2).view.id);
    // The title picks among two (and the trailing " - Rex" is dropped).
    try testing.expectEqualStrings("s2", toggle.pickSession(&views, null, "Beta - Rex", 2).view.id);
    // No tab label equal: a focused block labelled like the title wins.
    const f1 = sess("s1", "a", "w1", &.{win("w1", "Alpha", "bk", &.{.{ .id = "l", .floating = true, .minimized = false, .blocks = &.{blk("bk", "Pleroma")} }})});
    const fv = [_]toggle.SessionView{ f1, b };
    try testing.expectEqualStrings("s1", toggle.pickSession(&fv, null, "Pleroma", 2).view.id);
    // Two with the same label.
    const dup = [_]toggle.SessionView{ b, b2 };
    try testing.expectEqual(@as(usize, 2), toggle.pickSession(&dup, null, "Beta", 2).ambiguous);
    // No match, and no title with two views.
    try testing.expect(toggle.pickSession(&views, null, "Gamma", 2) == .none);
    try testing.expect(toggle.pickSession(&views, null, null, 2) == .none);
    try testing.expect(toggle.pickSession(&.{}, null, null, 0) == .none);
}

fn layer(comptime id: []const u8, comptime floating: bool, comptime minimized: bool, comptime label: []const u8, comptime block: []const u8) toggle.LayerInfo {
    return .{ .id = id, .floating = floating, .minimized = minimized, .blocks = &.{comptime blk(block, label)} };
}

test "decide" {
    // A floating shell and the tiled layer are ignored.
    const base = [_]toggle.LayerInfo{ layer("lt", false, false, "Pleroma", "b0"), layer("lf", true, false, "shell", "b1") };
    const v0 = sess("s", "s", "w", &.{win("w", "t", "b0", &base)});
    try testing.expectEqualStrings("w", toggle.decide(&v0).?.create);

    // minimized restores.
    const mn = [_]toggle.LayerInfo{layer("lp", true, true, "Pleroma", "bp")};
    const v1 = sess("s", "s", "w", &.{win("w", "t", "b0", &mn)});
    try testing.expectEqualStrings("lp", toggle.decide(&v1).?.restore);

    // normal and focused minimizes.
    const nm = [_]toggle.LayerInfo{layer("lp", true, false, "Pleroma", "bp")};
    const v2 = sess("s", "s", "w", &.{win("w", "t", "bp", &nm)});
    try testing.expectEqualStrings("lp", toggle.decide(&v2).?.minimize);

    // normal with focus elsewhere focuses.
    const v3 = sess("s", "s", "w", &.{win("w", "t", "b0", &nm)});
    try testing.expectEqualStrings("lp", toggle.decide(&v3).?.focus);

    // A Pleroma layer in another window doesn't count.
    const v4 = sess("s", "s", "w", &.{ win("w", "t", "b0", no_layers), win("w2", "t2", "bp", &nm) });
    try testing.expectEqualStrings("w", toggle.decide(&v4).?.create);

    // No active window.
    const v5 = sess("s", "s", null, &.{win("w", "t", "b0", &nm)});
    try testing.expect(toggle.decide(&v5) == null);
}

const Fake = struct {
    gathered: toggle.Gathered = .{ .apps = 1, .views = &.{} },
    view_reply: ?toggle.SessionView = null,
    /// Replies by session id, tried before view_reply.
    view_replies: []const toggle.SessionView = &.{},
    gather_err: ?anyerror = null,
    view_err: ?anyerror = null,
    gathers: usize = 0,
    views_asked: usize = 0,
    created: usize = 0,
    state_calls: usize = 0,
    last_session: []const u8 = "",
    last_window: []const u8 = "",
    last_layer: []const u8 = "",
    last_argv: []const []const u8 = &.{},
    last_minimized: bool = false,

    fn rex(self: *Fake) toggle.ToggleRex {
        return .{ .ctx = self, .vtable = &vt };
    }
    const vt: toggle.ToggleRex.VTable = .{ .gather = gatherFn, .view = viewFn, .newLayer = newLayerFn, .setLayerState = stateFn };
    fn me(c: ?*anyopaque) *Fake {
        return @ptrCast(@alignCast(c.?));
    }
    fn gatherFn(c: ?*anyopaque, _: std.mem.Allocator) anyerror!toggle.Gathered {
        const s = me(c);
        s.gathers += 1;
        if (s.gather_err) |e| return e;
        return s.gathered;
    }
    fn viewFn(c: ?*anyopaque, _: std.mem.Allocator, session: []const u8) anyerror!toggle.SessionView {
        const s = me(c);
        s.views_asked += 1;
        s.last_session = session;
        if (s.view_err) |e| return e;
        for (s.view_replies) |v| if (std.mem.eql(u8, v.id, session)) return v;
        return s.view_reply.?;
    }
    fn newLayerFn(c: ?*anyopaque, _: std.mem.Allocator, session: []const u8, window: []const u8, argv: []const []const u8) anyerror!void {
        const s = me(c);
        s.created += 1;
        s.last_session = session;
        s.last_window = window;
        s.last_argv = argv;
    }
    fn stateFn(c: ?*anyopaque, _: std.mem.Allocator, session: []const u8, layer_id: []const u8, minimized: bool) anyerror!void {
        const s = me(c);
        s.state_calls += 1;
        s.last_session = session;
        s.last_layer = layer_id;
        s.last_minimized = minimized;
    }
};

test "toggle drives the fake" {
    var st = std.heap.ArenaAllocator.init(testing.allocator);
    defer st.deinit();
    const a = arenaOf(&st);
    const argv: []const []const u8 = &.{ "C:\\p\\pleroma.exe", "ui" };

    const none_layers = sess("s1", "quiet-ember", "w1", &.{win("w1", "Tab", "b0", no_layers)});
    const mn = [_]toggle.LayerInfo{layer("lp", true, true, "Pleroma", "bp")};
    const nm = [_]toggle.LayerInfo{layer("lp", true, false, "Pleroma", "bp")};

    // create
    var f: Fake = .{ .gathered = .{ .apps = 1, .views = &.{none_layers} } };
    var out = toggle.toggle(a, f.rex(), .{ .ui_argv = argv });
    try testing.expect(out.changed);
    try testing.expectEqualStrings("Opened the Pleroma pane in quiet-ember.", out.message);
    try testing.expectEqual(@as(usize, 1), f.created);
    try testing.expectEqual(@as(usize, 0), f.state_calls);
    try testing.expectEqualStrings("s1", f.last_session);
    try testing.expectEqualStrings("w1", f.last_window);
    try testing.expectEqual(@as(usize, 2), f.last_argv.len);
    try testing.expectEqualStrings("C:\\p\\pleroma.exe", f.last_argv[0]);

    // restore
    const v_mn = sess("s1", "q", "w1", &.{win("w1", "Tab", "b0", &mn)});
    f = .{ .gathered = .{ .apps = 1, .views = &.{v_mn} } };
    out = toggle.toggle(a, f.rex(), .{ .ui_argv = argv });
    try testing.expect(out.changed);
    try testing.expectEqualStrings("Showed the Pleroma pane.", out.message);
    try testing.expectEqualStrings("lp", f.last_layer);
    try testing.expect(!f.last_minimized);

    // minimize
    const v_nm = sess("s1", "q", "w1", &.{win("w1", "Tab", "bp", &nm)});
    f = .{ .gathered = .{ .apps = 1, .views = &.{v_nm} } };
    out = toggle.toggle(a, f.rex(), .{ .ui_argv = argv });
    try testing.expect(out.changed);
    try testing.expectEqualStrings("Hid the Pleroma pane.", out.message);
    try testing.expect(f.last_minimized);

    // focus
    const v_fo = sess("s1", "q", "w1", &.{win("w1", "Tab", "b0", &nm)});
    f = .{ .gathered = .{ .apps = 1, .views = &.{v_fo} } };
    out = toggle.toggle(a, f.rex(), .{ .ui_argv = argv });
    try testing.expectEqualStrings("Showed the Pleroma pane.", out.message);
    try testing.expect(!f.last_minimized);

    // apps 0
    f = .{ .gathered = .{ .apps = 0, .views = &.{none_layers} } };
    out = toggle.toggle(a, f.rex(), .{ .ui_argv = argv });
    try testing.expect(!out.changed);
    try testing.expectEqualStrings("Rex's app isn't connected.", out.message);
    try testing.expectEqual(@as(usize, 0), f.created);

    // gather error
    f = .{ .gather_err = error.RexFailed };
    out = toggle.toggle(a, f.rex(), .{ .ui_argv = argv });
    try testing.expect(!out.changed);
    try testing.expectEqualStrings("Rex didn't answer: RexFailed.", out.message);

    // session set: view, never gather, apps doesn't matter.
    f = .{ .gathered = .{ .apps = 0, .views = &.{} }, .view_reply = none_layers };
    out = toggle.toggle(a, f.rex(), .{ .session = "s1", .ui_argv = argv });
    try testing.expect(out.changed);
    try testing.expectEqual(@as(usize, 0), f.gathers);
    try testing.expectEqual(@as(usize, 1), f.created);
    try testing.expectEqualStrings("s1", f.last_session);
    f = .{ .view_err = error.RexFailed };
    out = toggle.toggle(a, f.rex(), .{ .session = "s1", .ui_argv = argv });
    try testing.expectEqualStrings("Rex didn't answer: RexFailed.", out.message);

    // No session matches, with a detail naming the title and every label compared.
    const two = [_]toggle.SessionView{
        sess("s1", "a", "w1", &.{win("w1", "Alpha", "bk1", &.{layer("l", true, false, "Pleroma", "bk1")})}),
        sess("s2", "b", "w2", &.{win("w2", "Beta", "bk2", &.{layer("l", true, false, "shell", "bk2")})}),
    };
    f = .{ .gathered = .{ .apps = 1, .views = &two } };
    out = toggle.toggle(a, f.rex(), .{ .title = "Gamma - Rex", .ui_argv = argv });
    try testing.expect(!out.changed);
    try testing.expectEqualStrings("Can't tell which session Rex is showing.", out.message);
    try testing.expect(std.mem.indexOf(u8, out.detail, "\"Gamma\"") != null);
    try testing.expect(std.mem.indexOf(u8, out.detail, "\"Alpha\"") != null);
    try testing.expect(std.mem.indexOf(u8, out.detail, "\"Beta\"") != null);
    try testing.expectEqualStrings("title \"Gamma\"; tabs \"Alpha\", \"Beta\"; blocks \"Pleroma\", \"shell\"", out.detail);

    // Ambiguous.
    const dup = [_]toggle.SessionView{
        sess("s1", "a", "w1", &.{win("w1", "Same", "b", no_layers)}),
        sess("s2", "b", "w2", &.{win("w2", "Same", "b", no_layers)}),
    };
    f = .{ .gathered = .{ .apps = 1, .views = &dup } };
    out = toggle.toggle(a, f.rex(), .{ .title = "Same", .ui_argv = argv });
    try testing.expect(!out.changed);
    try testing.expectEqualStrings("Can't tell which session Rex is showing: 2 tabs match the title.", out.message);
}

const FakeRunner = struct {
    calls: std.ArrayList([]const []const u8) = .empty,
    stdins: std.ArrayList(?[]const u8) = .empty,
    timeouts: std.ArrayList(u32) = .empty,
    stdout: []const u8 = "{}",
    code: u8 = 0,

    fn runner(self: *FakeRunner) run.Runner {
        return .{ .ctx = self, .runFn = runFn };
    }
    fn runFn(ctx: ?*anyopaque, arena: std.mem.Allocator, argv: []const []const u8, stdin: ?[]const u8, timeout_ms: u32) anyerror!run.Result {
        const self: *FakeRunner = @ptrCast(@alignCast(ctx.?));
        try self.calls.append(arena, try arena.dupe([]const u8, argv));
        try self.stdins.append(arena, stdin);
        try self.timeouts.append(arena, timeout_ms);
        return .{ .code = self.code, .stdout = self.stdout, .stderr = "" };
    }
};

test "CliToggleRex runs what the reference says" {
    var st = std.heap.ArenaAllocator.init(testing.allocator);
    defer st.deinit();
    const a = arenaOf(&st);
    var fr: FakeRunner = .{ .stdout = real_view };
    var cli: toggle.CliToggleRex = .{ .runner = fr.runner(), .rex_path = "C:\\rex\\rex.com" };
    const rex = cli.rex();

    const g = try rex.vtable.gather(rex.ctx, a);
    try testing.expectEqual(@as(u32, 1), g.apps);
    try testing.expectEqual(@as(usize, 4), fr.calls.items[0].len);
    try testing.expectEqualStrings("C:\\rex\\rex.com", fr.calls.items[0][0]);
    try testing.expectEqualStrings("do", fr.calls.items[0][1]);
    try testing.expectEqualStrings("-", fr.calls.items[0][2]);
    try testing.expectEqualStrings("--json", fr.calls.items[0][3]);
    try testing.expectEqualStrings(toggle.gather_script, fr.stdins.items[0].?);

    // newLayer
    try rex.vtable.newLayer(rex.ctx, a, "session:1", "window:1", &.{ "C:\\p\\pleroma.exe", "ui", "--data", "D:\\d" });
    const c1 = fr.calls.items[1];
    try testing.expectEqual(@as(usize, 5), c1.len);
    try testing.expectEqualStrings("api", c1[1]);
    try testing.expectEqualStrings("call", c1[2]);
    try testing.expectEqualStrings("session.new_layer", c1[3]);
    try testing.expect(fr.stdins.items[1] == null);
    const j = try std.json.parseFromSliceLeaky(std.json.Value, a, c1[4], .{});
    try testing.expectEqualStrings("session:1", j.object.get("session_id").?.string);
    try testing.expectEqualStrings("window:1", j.object.get("window_id").?.string);
    try testing.expect(j.object.get("focus").?.bool);
    const bounds = j.object.get("bounds").?.array.items;
    const want = [4]f64{ 0.06, 0.06, 0.88, 0.88 };
    try testing.expectEqual(@as(usize, 4), bounds.len);
    for (bounds, want) |b, w| {
        const x: f64 = switch (b) {
            .float => |f| f,
            .integer => |i| @floatFromInt(i),
            else => return error.TestUnexpectedResult,
        };
        try testing.expectApproxEqAbs(w, x, 1e-6);
    }
    const block = j.object.get("layout").?.object.get("block").?.object;
    try testing.expectEqualStrings("com.superlogical.terminal.shell", block.get("flavor").?.string);
    try testing.expectEqualStrings("Pleroma", block.get("label").?.string);
    const cmd = block.get("options").?.object.get("command").?.array.items;
    try testing.expectEqual(@as(usize, 4), cmd.len);
    try testing.expectEqualStrings("C:\\p\\pleroma.exe", cmd[0].string);
    try testing.expectEqualStrings("D:\\d", cmd[3].string);

    // setLayerState: focus only for normal.
    try rex.vtable.setLayerState(rex.ctx, a, "session:1", "layer:2", false);
    try rex.vtable.setLayerState(rex.ctx, a, "session:1", "layer:2", true);
    try testing.expectEqualStrings("session.set_layer_state", fr.calls.items[2][3]);
    const n = try std.json.parseFromSliceLeaky(std.json.Value, a, fr.calls.items[2][4], .{});
    try testing.expectEqualStrings("normal", n.object.get("state").?.string);
    try testing.expect(n.object.get("focus").?.bool);
    try testing.expectEqualStrings("layer:2", n.object.get("layer_id").?.string);
    const m = try std.json.parseFromSliceLeaky(std.json.Value, a, fr.calls.items[3][4], .{});
    try testing.expectEqualStrings("minimized", m.object.get("state").?.string);
    try testing.expect(m.object.get("focus") == null);

    // view
    fr.stdout = "{\"session_id\":\"session:1\",\"label\":\"x\",\"windows\":[]}";
    const v = try rex.vtable.view(rex.ctx, a, "session:1");
    try testing.expectEqualStrings("session:1", v.id);
    try testing.expectEqualStrings("session.view", fr.calls.items[4][3]);
    const vj = try std.json.parseFromSliceLeaky(std.json.Value, a, fr.calls.items[4][4], .{});
    try testing.expectEqualStrings("session:1", vj.object.get("session_id").?.string);

    for (fr.timeouts.items) |t| try testing.expectEqual(rex_mod.call_timeout_ms, t);

    // A failing rex.com is RexFailed.
    fr.code = 1;
    try testing.expectError(error.RexFailed, rex.vtable.gather(rex.ctx, a));
}

test "uiArgv adds --data only when set" {
    var st = std.heap.ArenaAllocator.init(testing.allocator);
    defer st.deinit();
    const a = arenaOf(&st);
    const plain = try toggle.uiArgv(a, null, "C:\\p\\pleroma.exe");
    try testing.expectEqual(@as(usize, 2), plain.len);
    try testing.expectEqualStrings("C:\\p\\pleroma.exe", plain[0]);
    try testing.expectEqualStrings("ui", plain[1]);
    const with = try toggle.uiArgv(a, "D:\\d", "C:\\p\\pleroma.exe");
    try testing.expectEqual(@as(usize, 4), with.len);
    try testing.expectEqualStrings("--data", with[2]);
    try testing.expectEqualStrings("D:\\d", with[3]);
}

test "dataFolder prefers the flag to PLEROMA_DATA" {
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try testing.expect(toggle.dataFolder(&env, null) == null);
    try env.put("PLEROMA_DATA", "");
    try testing.expect(toggle.dataFolder(&env, null) == null);
    try env.put("PLEROMA_DATA", "E");
    try testing.expectEqualStrings("E", toggle.dataFolder(&env, null).?);
    try testing.expectEqualStrings("F", toggle.dataFolder(&env, "F").?);
}

test "parseGathered reads every attached session's id" {
    var st = std.heap.ArenaAllocator.init(testing.allocator);
    defer st.deinit();
    const g = try toggle.parseGathered(arenaOf(&st),
        \\{"apps":1,"ids":["session:1","session:2"],"views":[]}
    );
    try testing.expectEqual(@as(usize, 2), g.ids.len);
    try testing.expectEqualStrings("session:2", g.ids[1]);
    const empty = try toggle.parseGathered(arenaOf(&st),
        \\{"apps":1,"ids":{},"views":{}}
    );
    try testing.expectEqual(@as(usize, 0), empty.ids.len);
}

test "toggle views each attached session the gather couldn't, then matches the title" {
    // P6 checkpoint: a script's session.view works only for the session its caller is in, so
    // pleroma keys (in the Pleroma session) gathered only Pleroma, and every press went there.
    var st = std.heap.ArenaAllocator.init(testing.allocator);
    defer st.deinit();
    const a = arenaOf(&st);
    const argv: []const []const u8 = &.{ "C:\\p\\pleroma.exe", "ui" };
    const here = sess("s1", "quiet-ember", "w1", &.{win("w1", "Claude · Pleroma P6", "b1", no_layers)});
    const keys_own = sess("s2", "Pleroma", "w2", &.{win("w2", "Pleroma · keys", "b2", no_layers)});

    var f: Fake = .{ .gathered = .{ .apps = 1, .views = &.{keys_own}, .ids = &.{ "s1", "s2" } }, .view_replies = &.{here} };
    var out = toggle.toggle(a, f.rex(), .{ .title = "Claude · Pleroma P6 - Rex", .ui_argv = argv });
    try testing.expect(out.changed);
    try testing.expectEqualStrings("Opened the Pleroma pane in quiet-ember.", out.message);
    try testing.expectEqualStrings("s1", f.last_session);
    try testing.expectEqual(@as(usize, 1), f.views_asked);

    // The missing view fails: it can't tell, and acts on nothing rather than on the lone view.
    f = .{ .gathered = .{ .apps = 1, .views = &.{keys_own}, .ids = &.{ "s1", "s2" } }, .view_err = error.RexFailed };
    out = toggle.toggle(a, f.rex(), .{ .title = "Claude · Pleroma P6 - Rex", .ui_argv = argv });
    try testing.expect(!out.changed);
    try testing.expectEqualStrings("Can't tell which session Rex is showing.", out.message);
    try testing.expectEqual(@as(usize, 0), f.created);
    try testing.expectEqual(@as(usize, 0), f.state_calls);
}

test "CliToggleRex supports custom rex_flavor and rex_options" {
    var st = std.heap.ArenaAllocator.init(testing.allocator);
    defer st.deinit();
    const a = arenaOf(&st);

    const custom_opts = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"url\":\"http://127.0.0.1:4040/ui/?ticket=xyz\"}", .{});
    const no_float_view =
        \\{"apps":1,"views":[{"session_id":"session:1","label":"quiet-ember","active_window_id":"window:1",
        \\  "windows":[{"window_id":"window:1","label":"Tab","focused_block_id":"block:1",
        \\    "layers":[{"layer_id":"layer:1","kind":"tiled","blocks":[{"block_id":"block:1","label":"shell"}]}]}]}]}
    ;
    var fr: FakeRunner = .{ .stdout = no_float_view };
    var cli: toggle.CliToggleRex = .{ .runner = fr.runner(), .rex_path = "rex" };
    const out = toggle.toggle(a, cli.rex(), .{
        .ui_argv = &.{ "pleroma", "ui" },
        .flavor = "com.superlogical.web.ladybird",
        .options_json = custom_opts,
    });
    try testing.expect(out.changed);
    try testing.expectEqualStrings("session.new_layer", fr.calls.items[1][3]);
    const j = try std.json.parseFromSliceLeaky(std.json.Value, a, fr.calls.items[1][4], .{});
    const block = j.object.get("layout").?.object.get("block").?.object;
    try testing.expectEqualStrings("com.superlogical.web.ladybird", block.get("flavor").?.string);
    try testing.expectEqualStrings("Pleroma", block.get("label").?.string);
    try testing.expectEqualStrings("http://127.0.0.1:4040/ui/?ticket=xyz", block.get("options").?.object.get("url").?.string);
}

