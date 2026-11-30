//! pleroma ui toggle: finds the Rex tab in front and opens, hides or shows the floating
//! "Pleroma" pane there. Rex is reached through ToggleRex, so tests drive a fake.

const std = @import("std");
const run = @import("../rex/run.zig");
const rex_mod = @import("../rex/rex.zig");

const Allocator = std.mem.Allocator;

pub const pane_label = "Pleroma";
pub const pane_bounds = [4]f32{ 0.06, 0.06, 0.88, 0.88 };
const shell_flavor = "com.superlogical.terminal.shell";

/// Goes to "rex do - --json" on stdin. It returns every session id a connected app client is
/// attached to, and session.view for those the script may view. rex.call returns two values, so its
/// result is kept in a local. A script's session.view answers only for the session its caller is
/// in (409 "stream is not attached to session" otherwise; P6 checkpoint), so toggle asks
/// "rex api call session.view" for the rest.
pub const gather_script: []const u8 =
    \\local apps, seen, ids = 0, {}, {}
    \\local list = rex.call("client.list")
    \\for _, c in ipairs(list.clients or {}) do
    \\  local st = c.connection_state
    \\  if c.info and c.info.kind == "app" and (st == nil or st == "connected") then
    \\    apps = apps + 1
    \\    for _, s in ipairs(c.session_ids or {}) do
    \\      if not seen[s] then seen[s] = true; table.insert(ids, s) end
    \\    end
    \\  end
    \\end
    \\local views = {}
    \\for _, s in ipairs(ids) do
    \\  local ok, v = pcall(rex.call, "session.view", { session_id = s })
    \\  if ok and v then table.insert(views, v) end
    \\end
    \\return { apps = apps, ids = ids, views = views }
    \\
;

pub const BlockInfo = struct { id: []const u8, label: []const u8 };
pub const LayerInfo = struct { id: []const u8, floating: bool, minimized: bool, blocks: []const BlockInfo };
pub const WindowInfo = struct { id: []const u8, label: []const u8, focused_block: ?[]const u8, layers: []const LayerInfo };
pub const SessionView = struct { id: []const u8, label: []const u8, active_window: ?[]const u8, windows: []const WindowInfo };
/// ids: every session a connected app is attached to; views: those the gather script could view.
pub const Gathered = struct { apps: u32, views: []const SessionView, ids: []const []const u8 = &.{} };

pub const ToggleRex = struct {
    ctx: ?*anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        gather: *const fn (?*anyopaque, Allocator) anyerror!Gathered,
        view: *const fn (?*anyopaque, Allocator, session: []const u8) anyerror!SessionView,
        newLayer: *const fn (?*anyopaque, Allocator, session: []const u8, window: []const u8, argv: []const []const u8) anyerror!void,
        setLayerState: *const fn (?*anyopaque, Allocator, session: []const u8, layer: []const u8, minimized: bool) anyerror!void,
        /// Optional override for custom Rex block flavors/options (e.g. headless Ladybird web block).
        newLayerCustom: ?*const fn (?*anyopaque, Allocator, session: []const u8, window: []const u8, flavor: []const u8, options: std.json.Value) anyerror!void = null,
    };
};

/// rex.com through a Runner: gather is "rex do - --json" with gather_script on stdin; view,
/// newLayer and setLayerState are "rex api call <method> <json>". The bodies hold only ids,
/// numbers, the fixed label and pleroma.exe's own path, so they may go in argv.
pub const CliToggleRex = struct {
    runner: run.Runner,
    rex_path: []const u8,
    flavor: ?[]const u8 = null,
    options_json: ?std.json.Value = null,

    pub fn rex(self: *CliToggleRex) ToggleRex {
        return .{ .ctx = self, .vtable = &vtable };
    }

    const vtable: ToggleRex.VTable = .{
        .gather = gatherFn,
        .view = viewFn,
        .newLayer = newLayerFn,
        .setLayerState = setLayerStateFn,
        .newLayerCustom = newLayerCustomFn,
    };

    fn me(ctx: ?*anyopaque) *CliToggleRex {
        return @ptrCast(@alignCast(ctx.?));
    }

    fn exec(self: *CliToggleRex, arena: Allocator, argv: []const []const u8, stdin: ?[]const u8) ![]const u8 {
        const res = try self.runner.run(arena, argv, stdin, rex_mod.call_timeout_ms);
        if (res.code != 0) return error.RexFailed;
        return res.stdout;
    }

    fn api(self: *CliToggleRex, arena: Allocator, method: []const u8, body: []const u8) ![]const u8 {
        return self.exec(arena, &.{ self.rex_path, "api", "call", method, body }, null);
    }

    fn gatherFn(ctx: ?*anyopaque, arena: Allocator) anyerror!Gathered {
        const self = me(ctx);
        const out = try self.exec(arena, &.{ self.rex_path, "do", "-", "--json" }, gather_script);
        return parseGathered(arena, out);
    }

    fn viewFn(ctx: ?*anyopaque, arena: Allocator, session: []const u8) anyerror!SessionView {
        const self = me(ctx);
        const body = try std.json.Stringify.valueAlloc(arena, .{ .session_id = session }, .{});
        return parseView(arena, try self.api(arena, "session.view", body));
    }

    fn newLayerFn(ctx: ?*anyopaque, arena: Allocator, session: []const u8, window: []const u8, argv: []const []const u8) anyerror!void {
        const self = me(ctx);
        if (self.flavor != null or self.options_json != null) {
            const flv = self.flavor orelse shell_flavor;
            const opts = self.options_json orelse try defaultOptionsValue(arena, argv);
            return newLayerCustomFn(ctx, arena, session, window, flv, opts);
        }
        const body = try std.json.Stringify.valueAlloc(arena, .{
            .session_id = session,
            .window_id = window,
            .bounds = pane_bounds,
            .focus = true,
            .layout = .{ .block = .{
                .flavor = shell_flavor,
                .label = pane_label,
                .options = .{ .command = argv },
            } },
        }, .{});
        _ = try self.api(arena, "session.new_layer", body);
    }

    fn newLayerCustomFn(ctx: ?*anyopaque, arena: Allocator, session: []const u8, window: []const u8, flavor: []const u8, options: std.json.Value) anyerror!void {
        const self = me(ctx);
        const body = try std.json.Stringify.valueAlloc(arena, .{
            .session_id = session,
            .window_id = window,
            .bounds = pane_bounds,
            .focus = true,
            .layout = .{ .block = .{
                .flavor = flavor,
                .label = pane_label,
                .options = options,
            } },
        }, .{});
        _ = try self.api(arena, "session.new_layer", body);
    }

    fn setLayerStateFn(ctx: ?*anyopaque, arena: Allocator, session: []const u8, layer: []const u8, minimized: bool) anyerror!void {
        const self = me(ctx);
        // focus goes only with normal.
        const body = if (minimized)
            try std.json.Stringify.valueAlloc(arena, .{ .session_id = session, .layer_id = layer, .state = "minimized" }, .{})
        else
            try std.json.Stringify.valueAlloc(arena, .{ .session_id = session, .layer_id = layer, .state = "normal", .focus = true }, .{});
        _ = try self.api(arena, "session.set_layer_state", body);
    }
};

const Value = std.json.Value;

/// A Lua list may come back as an array, or as {} when empty. Anything else reads as empty.
fn items(v: ?Value) []const Value {
    const x = v orelse return &.{};
    return switch (x) {
        .array => |a| a.items,
        else => &.{},
    };
}

fn str(v: ?Value) ?[]const u8 {
    const x = v orelse return null;
    return switch (x) {
        .string => |s| s,
        else => null,
    };
}

fn field(v: Value, key: []const u8) ?Value {
    return switch (v) {
        .object => |o| o.get(key),
        else => null,
    };
}

fn parseRoot(arena: Allocator, json: []const u8) !Value {
    const root = std.json.parseFromSliceLeaky(Value, arena, json, .{ .allocate = .alloc_always }) catch return error.BadRexOutput;
    if (root != .object) return error.BadRexOutput;
    return root;
}

fn readBlocks(arena: Allocator, v: ?Value) ![]const BlockInfo {
    const src = items(v);
    const out = try arena.alloc(BlockInfo, src.len);
    for (src, out) |b, *o| o.* = .{ .id = str(field(b, "block_id")) orelse "", .label = str(field(b, "label")) orelse "" };
    return out;
}

fn readLayers(arena: Allocator, v: ?Value) ![]const LayerInfo {
    const src = items(v);
    const out = try arena.alloc(LayerInfo, src.len);
    for (src, out) |l, *o| {
        const kind = str(field(l, "kind")) orelse "";
        const state = str(field(l, "state")) orelse "";
        o.* = .{
            .id = str(field(l, "layer_id")) orelse "",
            .floating = std.mem.eql(u8, kind, "floating"),
            .minimized = std.mem.eql(u8, state, "minimized"),
            .blocks = try readBlocks(arena, field(l, "blocks")),
        };
    }
    return out;
}

fn readWindows(arena: Allocator, v: ?Value) ![]const WindowInfo {
    const src = items(v);
    const out = try arena.alloc(WindowInfo, src.len);
    for (src, out) |w, *o| o.* = .{
        .id = str(field(w, "window_id")) orelse "",
        .label = str(field(w, "label")) orelse "",
        .focused_block = str(field(w, "focused_block_id")),
        .layers = try readLayers(arena, field(w, "layers")),
    };
    return out;
}

fn readView(arena: Allocator, v: Value) !SessionView {
    return .{
        .id = str(field(v, "session_id")) orelse return error.BadRexOutput,
        .label = str(field(v, "label")) orelse "",
        .active_window = str(field(v, "active_window_id")),
        .windows = try readWindows(arena, field(v, "windows")),
    };
}

/// Parses gather's stdout. {} reads as an empty list for views, windows, layers and blocks.
pub fn parseGathered(arena: Allocator, json: []const u8) !Gathered {
    const root = try parseRoot(arena, json);
    const src = items(root.object.get("views"));
    const views = try arena.alloc(SessionView, src.len);
    for (src, views) |v, *o| o.* = try readView(arena, v);
    const apps: u32 = switch (root.object.get("apps") orelse Value{ .integer = 0 }) {
        .integer => |i| std.math.cast(u32, i) orelse 0,
        .float => |f| if (f >= 0 and f < 1e9) @intFromFloat(f) else 0,
        else => 0,
    };
    const id_src = items(root.object.get("ids"));
    var ids: std.ArrayList([]const u8) = .empty;
    for (id_src) |v| if (str(v)) |s| try ids.append(arena, s);
    return .{ .apps = apps, .views = views, .ids = ids.items };
}

/// Parses one session.view reply, with the same leniency.
pub fn parseView(arena: Allocator, json: []const u8) !SessionView {
    return readView(arena, try parseRoot(arena, json));
}

/// title without a trailing " - Rex".
pub fn labelFromTitle(title: []const u8) []const u8 {
    const suffix = " - Rex";
    return if (std.mem.endsWith(u8, title, suffix)) title[0 .. title.len - suffix.len] else title;
}

fn activeWindow(view: *const SessionView) ?*const WindowInfo {
    const id = view.active_window orelse return null;
    for (view.windows) |*w| if (std.mem.eql(u8, w.id, id)) return w;
    return null;
}

fn focusedBlockLabel(w: *const WindowInfo) ?[]const u8 {
    const id = w.focused_block orelse return null;
    for (w.layers) |l| for (l.blocks) |b| if (std.mem.eql(u8, b.id, id)) return b.label;
    return null;
}

pub const Pick = union(enum) { view: *const SessionView, none, ambiguous: usize };

/// only names the session; else the one attached session (attached counts the app's sessions, not
/// the views in hand); else the sessions whose active tab's label equals the title, and failing
/// that whose active window's focused block does.
pub fn pickSession(views: []const SessionView, only: ?[]const u8, title: ?[]const u8, attached: usize) Pick {
    if (only) |id| {
        for (views) |*v| if (std.mem.eql(u8, v.id, id)) return .{ .view = v };
        return .none;
    }
    if (attached == 1 and views.len == 1) return .{ .view = &views[0] };
    const t = labelFromTitle(title orelse return .none);
    for ([_]bool{ false, true }) |by_block| {
        var count: usize = 0;
        var found: ?*const SessionView = null;
        for (views) |*v| {
            const w = activeWindow(v) orelse continue;
            const label: ?[]const u8 = if (by_block) focusedBlockLabel(w) else w.label;
            if (label) |l| if (std.mem.eql(u8, l, t)) {
                count += 1;
                found = v;
            };
        }
        if (count == 1) return .{ .view = found.? };
        if (count > 1) return .{ .ambiguous = count };
    }
    return .none;
}

pub const Action = union(enum) { create: []const u8, minimize: []const u8, restore: []const u8, focus: []const u8 }; // a window id, or a layer id

/// null when the session has no active window.
pub fn decide(view: *const SessionView) ?Action {
    const w = activeWindow(view) orelse return null;
    for (w.layers) |l| {
        if (!l.floating or l.blocks.len == 0) continue;
        if (!std.mem.eql(u8, l.blocks[0].label, pane_label)) continue;
        if (l.minimized) return .{ .restore = l.id };
        const focused = w.focused_block orelse return .{ .focus = l.id };
        if (std.mem.eql(u8, focused, l.blocks[0].id)) return .{ .minimize = l.id };
        return .{ .focus = l.id };
    }
    return .{ .create = w.id };
}

pub const Options = struct {
    session: ?[]const u8 = null,
    title: ?[]const u8 = null,
    ui_argv: []const []const u8,
    flavor: ?[]const u8 = null,
    options_json: ?std.json.Value = null,
};
pub const Outcome = struct { changed: bool, message: []const u8, detail: []const u8 = "" };

fn defaultOptionsValue(arena: Allocator, argv: []const []const u8) !std.json.Value {
    var cmd = std.json.Array.init(arena);
    try cmd.ensureTotalCapacity(argv.len);
    for (argv) |a| cmd.appendAssumeCapacity(.{ .string = a });
    var obj: std.json.ObjectMap = .empty;
    try obj.put(arena, "command", .{ .array = cmd });
    return .{ .object = obj };
}

fn fail(arena: Allocator, err: anyerror) Outcome {
    const msg = std.fmt.allocPrint(arena, "Rex didn't answer: {s}.", .{@errorName(err)}) catch "Rex didn't answer.";
    return .{ .changed = false, .message = msg };
}

fn noMatchDetail(arena: Allocator, views: []const SessionView, title: ?[]const u8) []const u8 {
    var buf: std.Io.Writer.Allocating = .init(arena);
    const w = &buf.writer;
    detailInto(w, views, title) catch return "";
    return buf.written();
}

fn detailInto(w: *std.Io.Writer, views: []const SessionView, title: ?[]const u8) !void {
    if (title) |t| try w.print("title \"{s}\"", .{labelFromTitle(t)}) else try w.writeAll("title none");
    try w.writeAll("; tabs ");
    var first = true;
    for (views) |*v| {
        const win = activeWindow(v) orelse continue;
        if (!first) try w.writeAll(", ");
        first = false;
        try w.print("\"{s}\"", .{win.label});
    }
    try w.writeAll("; blocks ");
    first = true;
    for (views) |*v| {
        const win = activeWindow(v) orelse continue;
        const label = focusedBlockLabel(win) orelse continue;
        if (!first) try w.writeAll(", ");
        first = false;
        try w.print("\"{s}\"", .{label});
    }
}

/// Never fails: every Rex error becomes a message.
/// g.views plus a view of each attached session the gather script couldn't view, asked one by one
/// through rex.view. A session whose view fails is left out, so the pick can't land on it.
fn completeViews(arena: Allocator, rex: ToggleRex, g: Gathered) ![]const SessionView {
    var out: std.ArrayList(SessionView) = .empty;
    try out.appendSlice(arena, g.views);
    for (g.ids) |id| {
        const have = for (g.views) |v| {
            if (std.mem.eql(u8, v.id, id)) break true;
        } else false;
        if (have) continue;
        var v = rex.vtable.view(rex.ctx, arena, id) catch continue;
        v.id = id; // the reply need not repeat what was asked for
        try out.append(arena, v);
    }
    return out.items;
}

pub fn toggle(arena: Allocator, rex: ToggleRex, opts: Options) Outcome {
    var detail: []const u8 = "";
    var single: SessionView = undefined;
    var view: *const SessionView = undefined;

    if (opts.session) |s| {
        single = rex.vtable.view(rex.ctx, arena, s) catch |e| return fail(arena, e);
        single.id = s; // the reply need not repeat what was asked for
        view = &single;
    } else {
        var g = rex.vtable.gather(rex.ctx, arena) catch |e| return fail(arena, e);
        if (g.apps == 0) return .{ .changed = false, .message = "Rex's app isn't connected." };
        g.views = completeViews(arena, rex, g) catch |e| return fail(arena, e);
        const attached = if (g.ids.len > 0) g.ids.len else g.views.len;
        switch (pickSession(g.views, null, opts.title, attached)) {
            .view => |v| view = v,
            .none => {
                detail = noMatchDetail(arena, g.views, opts.title);
                return .{ .changed = false, .message = "Can't tell which session Rex is showing.", .detail = detail };
            },
            .ambiguous => |n| {
                detail = noMatchDetail(arena, g.views, opts.title);
                const msg = std.fmt.allocPrint(arena, "Can't tell which session Rex is showing: {d} tabs match the title.", .{n}) catch
                    "Can't tell which session Rex is showing.";
                return .{ .changed = false, .message = msg, .detail = detail };
            },
        }
    }

    const action = decide(view) orelse
        return .{ .changed = false, .message = "That session has no tab to open the pane in." };
    switch (action) {
        .create => |window| {
            if (opts.flavor != null or opts.options_json != null) {
                if (rex.vtable.newLayerCustom) |custom_fn| {
                    const flv = opts.flavor orelse shell_flavor;
                    const opt_val = opts.options_json orelse (defaultOptionsValue(arena, opts.ui_argv) catch |e| return fail(arena, e));
                    custom_fn(rex.ctx, arena, view.id, window, flv, opt_val) catch |e| return fail(arena, e);
                } else {
                    rex.vtable.newLayer(rex.ctx, arena, view.id, window, opts.ui_argv) catch |e| return fail(arena, e);
                }
            } else {
                rex.vtable.newLayer(rex.ctx, arena, view.id, window, opts.ui_argv) catch |e| return fail(arena, e);
            }
            const msg = std.fmt.allocPrint(arena, "Opened the Pleroma pane in {s}.", .{view.label}) catch "Opened the Pleroma pane.";
            return .{ .changed = true, .message = msg };
        },
        .minimize => |layer| {
            rex.vtable.setLayerState(rex.ctx, arena, view.id, layer, true) catch |e| return fail(arena, e);
            return .{ .changed = true, .message = "Hid the Pleroma pane." };
        },
        .restore, .focus => |layer| {
            rex.vtable.setLayerState(rex.ctx, arena, view.id, layer, false) catch |e| return fail(arena, e);
            return .{ .changed = true, .message = "Showed the Pleroma pane." };
        },
    }
}

/// [self exe, "ui"], plus ["--data", data] when data is non-null.
pub fn uiArgv(arena: Allocator, data: ?[]const u8, self_exe: []const u8) ![]const []const u8 {
    if (data) |d| return arena.dupe([]const u8, &.{ self_exe, "ui", "--data", d });
    return arena.dupe([]const u8, &.{ self_exe, "ui" });
}

/// The --data flag when given, else PLEROMA_DATA when set and non-empty, else null.
pub fn dataFolder(env: *const std.process.Environ.Map, flag: ?[]const u8) ?[]const u8 {
    if (flag) |f| return f;
    const v = env.get("PLEROMA_DATA") orelse return null;
    return if (v.len == 0) null else v;
}
