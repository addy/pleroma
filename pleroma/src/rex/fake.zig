//! An in-memory Rex for tests. Safe to call from several threads; strings it returns
//! are copied into the arena each call is given. Every call is recorded as one line,
//! "<method> <args joined by spaces>".

const std = @import("std");
const rt = @import("../rt.zig");
const rx = @import("rex.zig");

const Allocator = std.mem.Allocator;

const Session = struct { id: []const u8, label: []const u8, active: ?[]const u8, killed: bool = false };
const Block = struct { id: []const u8, session: []const u8, window: []const u8, label: []const u8 = "", closed: bool = false };

/// One successful openTab, with its argv kept element by element.
pub const OpenTabCall = struct { session: []const u8, label: []const u8, cwd: []const u8, argv: []const []const u8 };

pub const FakeRex = struct {
    gpa: Allocator,
    /// Owns every string and list below; freed whole by deinit.
    store: std.heap.ArenaAllocator,
    mutex: std.Io.Mutex = .init,
    sessions: std.ArrayList(Session) = .empty,
    blocks: std.ArrayList(Block) = .empty,
    open_tabs: std.ArrayList(OpenTabCall) = .empty,
    calls: std.ArrayList([]const u8) = .empty,
    statuses: std.StringHashMapUnmanaged(rx.StatusAnswer) = .empty,
    alive: std.StringHashMapUnmanaged(bool) = .empty,
    failures: std.StringHashMapUnmanaged(anyerror) = .empty,
    apps: []const rx.AppClient = &.{},
    select_fails: bool = false,
    session_n: usize = 0,
    tab_n: usize = 0,
    layer_n: usize = 0,
    /// A test hook: runs once, inside the next call to hook_method, after the call is recorded.
    hook_method: []const u8 = "",
    hook_ctx: ?*anyopaque = null,
    hook_fn: ?*const fn (ctx: ?*anyopaque) void = null,

    pub fn init(gpa: Allocator) FakeRex {
        return .{ .gpa = gpa, .store = .init(gpa) };
    }

    pub fn deinit(self: *FakeRex) void {
        // The lists and maps live in the store arena, which frees them whole.
        self.store.deinit();
    }

    pub fn rex(self: *FakeRex) rx.Rex {
        return .{ .ctx = self, .vtable = &vtable };
    }

    // --- test controls

    pub fn hasCall(self: *FakeRex, prefix: []const u8) bool {
        return self.callCount(prefix) > 0;
    }

    /// The position of the first call starting with prefix, for order checks.
    pub fn callIndex(self: *FakeRex, prefix: []const u8) ?usize {
        self.lock();
        defer self.unlock();
        for (self.calls.items, 0..) |c, i| {
            if (std.mem.startsWith(u8, c, prefix)) return i;
        }
        return null;
    }

    /// Every successful openTab so far, in order, copied into arena (strings and argv elements intact).
    pub fn openTabs(self: *FakeRex, arena: Allocator) ![]const OpenTabCall {
        self.lock();
        defer self.unlock();
        const out = try arena.alloc(OpenTabCall, self.open_tabs.items.len);
        for (self.open_tabs.items, out) |c, *o| {
            const argv = try arena.alloc([]const u8, c.argv.len);
            for (c.argv, argv) |s, *d| d.* = try arena.dupe(u8, s);
            o.* = .{ .session = try arena.dupe(u8, c.session), .label = try arena.dupe(u8, c.label), .cwd = try arena.dupe(u8, c.cwd), .argv = argv };
        }
        return out;
    }

    pub fn callCount(self: *FakeRex, prefix: []const u8) usize {
        self.lock();
        defer self.unlock();
        var n: usize = 0;
        for (self.calls.items) |c| {
            if (std.mem.startsWith(u8, c, prefix)) n += 1;
        }
        return n;
    }

    pub fn setStatus(self: *FakeRex, block: []const u8, answer: rx.StatusAnswer) void {
        self.lock();
        defer self.unlock();
        const a = self.store.allocator();
        var copy = answer;
        if (answer == .record) copy.record.msg = a.dupe(u8, answer.record.msg) catch @panic("oom");
        const key = a.dupe(u8, block) catch @panic("oom");
        self.statuses.put(a, key, copy) catch @panic("oom");
    }

    pub fn setAlive(self: *FakeRex, block: []const u8, alive: bool) void {
        self.lock();
        defer self.unlock();
        const a = self.store.allocator();
        self.alive.put(a, a.dupe(u8, block) catch @panic("oom"), alive) catch @panic("oom");
    }

    /// The next call to method (a Rex method name) fails with err, once.
    pub fn failNext(self: *FakeRex, method: []const u8, err: anyerror) void {
        self.lock();
        defer self.unlock();
        const a = self.store.allocator();
        self.failures.put(a, a.dupe(u8, method) catch @panic("oom"), err) catch @panic("oom");
    }

    pub fn setApps(self: *FakeRex, apps: []const rx.AppClient) void {
        self.lock();
        defer self.unlock();
        const a = self.store.allocator();
        const out = a.alloc(rx.AppClient, apps.len) catch @panic("oom");
        for (apps, out) |src, *dst| dst.* = copyApp(a, src) catch @panic("oom");
        self.apps = out;
    }

    /// Changes a session's label, as if the user had renamed it.
    pub fn setLabel(self: *FakeRex, session: []const u8, label: []const u8) void {
        self.lock();
        defer self.unlock();
        const s = self.findSession(session) orelse return;
        s.label = self.store.allocator().dupe(u8, label) catch @panic("oom");
    }

    pub fn setActive(self: *FakeRex, session: []const u8, window: ?[]const u8) void {
        self.lock();
        defer self.unlock();
        const s = self.findSession(session) orelse return;
        s.active = if (window) |w| self.store.allocator().dupe(u8, w) catch @panic("oom") else null;
    }

    /// Runs f(ctx) once, inside the next call to method, with the fake's lock released. For racing a state change against a Rex call.
    pub fn onNextCall(self: *FakeRex, method: []const u8, ctx: ?*anyopaque, f: *const fn (ctx: ?*anyopaque) void) void {
        self.lock();
        defer self.unlock();
        self.hook_method = method;
        self.hook_ctx = ctx;
        self.hook_fn = f;
    }

    pub fn setSelectFails(self: *FakeRex, fails: bool) void {
        self.lock();
        defer self.unlock();
        self.select_fails = fails;
    }

    // --- internals

    fn lock(self: *FakeRex) void {
        self.mutex.lockUncancelable(rt.io());
    }

    fn unlock(self: *FakeRex) void {
        self.mutex.unlock(rt.io());
    }

    fn copyApp(a: Allocator, src: rx.AppClient) !rx.AppClient {
        const sessions = try a.alloc([]const u8, src.sessions.len);
        for (src.sessions, sessions) |s, *d| d.* = try a.dupe(u8, s);
        return .{ .id = try a.dupe(u8, src.id), .label = try a.dupe(u8, src.label), .sessions = sessions };
    }

    /// Records the call and takes a failure queued for it. Call with the lock held.
    fn begin(self: *FakeRex, method: []const u8, parts: []const []const u8) !void {
        const a = self.store.allocator();
        var line: std.ArrayList(u8) = .empty;
        try line.appendSlice(a, method);
        for (parts) |p| {
            try line.append(a, ' ');
            try line.appendSlice(a, p);
        }
        try self.calls.append(a, line.items);
        if (self.hook_fn) |f| if (std.mem.eql(u8, self.hook_method, method)) {
            self.hook_fn = null;
            self.unlock();
            defer self.lock();
            f(self.hook_ctx);
        };
        if (self.failures.fetchRemove(method)) |kv| return kv.value;
    }

    fn findSession(self: *FakeRex, id: []const u8) ?*Session {
        for (self.sessions.items) |*s| {
            if (std.mem.eql(u8, s.id, id)) return s;
        }
        return null;
    }

    fn liveSession(self: *FakeRex, id: []const u8) !*Session {
        const s = self.findSession(id) orelse return error.NotFound;
        if (s.killed) return error.NotFound;
        return s;
    }

    fn liveBlock(self: *FakeRex, session: []const u8, block: []const u8) !*Block {
        _ = try self.liveSession(session);
        for (self.blocks.items) |*b| {
            if (std.mem.eql(u8, b.id, block) and std.mem.eql(u8, b.session, session)) {
                if (b.closed) return error.NotFound;
                return b;
            }
        }
        return error.NotFound;
    }

    fn from(ctx: ?*anyopaque) *FakeRex {
        return @ptrCast(@alignCast(ctx.?));
    }

    const vtable: rx.Rex.VTable = .{
        .newSession = newSession,
        .openTab = openTab,
        .rename = rename,
        .closeWindow = closeWindow,
        .killSession = killSession,
        .typeLine = typeLine,
        .programStatus = programStatus,
        .processAlive = processAlive,
        .sessionInfo = sessionInfo,
        .listSessions = listSessions,
        .listWindows = listWindows,
        .appClients = appClients,
        .select = select,
        .focusWindow = focusWindow,
        .newLayer = newLayer,
        .setLayerState = setLayerState,
    };

    fn newSession(ctx: ?*anyopaque, arena: Allocator, label: []const u8) anyerror!rx.SessionNew {
        const self = from(ctx);
        self.lock();
        defer self.unlock();
        try self.begin("newSession", &.{label});
        const a = self.store.allocator();
        self.session_n += 1;
        const id = try std.fmt.allocPrint(a, "session:{d}", .{self.session_n});
        const win = try std.fmt.allocPrint(a, "window:{d}.0", .{self.session_n});
        try self.sessions.append(a, .{ .id = id, .label = try a.dupe(u8, label), .active = win });
        return .{ .session = try arena.dupe(u8, id), .initial_window = try arena.dupe(u8, win) };
    }

    fn openTab(ctx: ?*anyopaque, arena: Allocator, session: []const u8, label: []const u8, cwd: []const u8, argv: []const []const u8) anyerror!rx.Tab {
        const self = from(ctx);
        self.lock();
        defer self.unlock();
        const a = self.store.allocator();
        const joined = try std.mem.join(a, " ", argv);
        try self.begin("openTab", &.{ session, label, cwd, joined });
        _ = try self.liveSession(session);
        self.tab_n += 1;
        const win = try std.fmt.allocPrint(a, "window:{d}", .{self.tab_n});
        const blk = try std.fmt.allocPrint(a, "block:{d}", .{self.tab_n});
        try self.blocks.append(a, .{ .id = blk, .session = try a.dupe(u8, session), .window = win, .label = try a.dupe(u8, label) });
        const kept = try a.alloc([]const u8, argv.len);
        for (argv, kept) |s, *d| d.* = try a.dupe(u8, s);
        try self.open_tabs.append(a, .{ .session = try a.dupe(u8, session), .label = try a.dupe(u8, label), .cwd = try a.dupe(u8, cwd), .argv = kept });
        return .{ .window = try arena.dupe(u8, win), .block = try arena.dupe(u8, blk) };
    }

    fn rename(ctx: ?*anyopaque, arena: Allocator, session: []const u8, window: []const u8, label: []const u8) anyerror!void {
        _ = arena;
        const self = from(ctx);
        self.lock();
        defer self.unlock();
        try self.begin("rename", &.{ session, window, label });
        _ = try self.liveSession(session);
    }

    fn closeWindow(ctx: ?*anyopaque, arena: Allocator, session: []const u8, window: []const u8) anyerror!void {
        _ = arena;
        const self = from(ctx);
        self.lock();
        defer self.unlock();
        try self.begin("closeWindow", &.{ session, window });
        // Gone is as good as closed.
        for (self.blocks.items) |*b| {
            if (std.mem.eql(u8, b.session, session) and std.mem.eql(u8, b.window, window)) b.closed = true;
        }
    }

    fn killSession(ctx: ?*anyopaque, arena: Allocator, session: []const u8) anyerror!void {
        _ = arena;
        const self = from(ctx);
        self.lock();
        defer self.unlock();
        try self.begin("killSession", &.{session});
        if (self.findSession(session)) |s| s.killed = true;
    }

    fn typeLine(ctx: ?*anyopaque, arena: Allocator, session: []const u8, block: []const u8, text: []const u8) anyerror!void {
        _ = arena;
        const self = from(ctx);
        self.lock();
        defer self.unlock();
        try self.begin("typeLine", &.{ session, block, text });
        _ = try self.liveBlock(session, block);
    }

    fn programStatus(ctx: ?*anyopaque, arena: Allocator, session: []const u8, block: []const u8) anyerror!rx.StatusAnswer {
        const self = from(ctx);
        self.lock();
        defer self.unlock();
        try self.begin("programStatus", &.{ session, block });
        _ = try self.liveBlock(session, block);
        var answer = self.statuses.get(block) orelse return .none;
        if (answer == .record) answer.record.msg = try arena.dupe(u8, answer.record.msg);
        return answer;
    }

    fn processAlive(ctx: ?*anyopaque, arena: Allocator, session: []const u8, block: []const u8) anyerror!bool {
        _ = arena;
        const self = from(ctx);
        self.lock();
        defer self.unlock();
        try self.begin("processAlive", &.{ session, block });
        _ = try self.liveBlock(session, block);
        return self.alive.get(block) orelse true;
    }

    fn sessionInfo(ctx: ?*anyopaque, arena: Allocator, session: []const u8) anyerror!rx.SessionInfo {
        const self = from(ctx);
        self.lock();
        defer self.unlock();
        try self.begin("sessionInfo", &.{session});
        const s = try self.liveSession(session);
        return .{
            .label = try arena.dupe(u8, s.label),
            .active_window = if (s.active) |w| try arena.dupe(u8, w) else null,
        };
    }

    fn listSessions(ctx: ?*anyopaque, arena: Allocator) anyerror![]const rx.SessionBrief {
        const self = from(ctx);
        self.lock();
        defer self.unlock();
        try self.begin("listSessions", &.{});
        var out: std.ArrayList(rx.SessionBrief) = .empty;
        for (self.sessions.items) |s| {
            if (s.killed) continue;
            try out.append(arena, .{ .id = try arena.dupe(u8, s.id), .label = try arena.dupe(u8, s.label) });
        }
        return out.items;
    }

    /// The session's open tabs, in the order they opened. The initial shell window has no block here, so it isn't listed.
    fn listWindows(ctx: ?*anyopaque, arena: Allocator, session: []const u8) anyerror![]const rx.WindowBrief {
        const self = from(ctx);
        self.lock();
        defer self.unlock();
        try self.begin("listWindows", &.{session});
        _ = try self.liveSession(session);
        var out: std.ArrayList(rx.WindowBrief) = .empty;
        for (self.blocks.items) |b| {
            if (b.closed or !std.mem.eql(u8, b.session, session)) continue;
            try out.append(arena, .{ .id = try arena.dupe(u8, b.window), .label = try arena.dupe(u8, b.label), .block = try arena.dupe(u8, b.id) });
        }
        return out.items;
    }

    fn appClients(ctx: ?*anyopaque, arena: Allocator) anyerror![]const rx.AppClient {
        const self = from(ctx);
        self.lock();
        defer self.unlock();
        try self.begin("appClients", &.{});
        const out = try arena.alloc(rx.AppClient, self.apps.len);
        for (self.apps, out) |src, *dst| dst.* = try copyApp(arena, src);
        return out;
    }

    fn select(ctx: ?*anyopaque, arena: Allocator, client: []const u8, session: []const u8, window: []const u8) anyerror!void {
        _ = arena;
        const self = from(ctx);
        self.lock();
        defer self.unlock();
        try self.begin("select", &.{ client, session, window });
        if (self.select_fails) return error.RexFailed;
    }

    fn focusWindow(ctx: ?*anyopaque, arena: Allocator, session: []const u8, window: []const u8) anyerror!void {
        _ = arena;
        const self = from(ctx);
        self.lock();
        defer self.unlock();
        try self.begin("focusWindow", &.{ session, window });
        _ = try self.liveSession(session);
    }

    fn newLayer(ctx: ?*anyopaque, arena: Allocator, session: []const u8, window: []const u8, bounds: [4]f32, argv: []const []const u8) anyerror!rx.Layer {
        const self = from(ctx);
        self.lock();
        defer self.unlock();
        const a = self.store.allocator();
        const joined = try std.mem.join(a, " ", argv);
        try self.begin("newLayer", &.{ session, window, joined });
        _ = try self.liveSession(session);
        _ = bounds;
        self.layer_n += 1;
        const layer = try std.fmt.allocPrint(a, "layer:{d}", .{self.layer_n});
        const blk = try std.fmt.allocPrint(a, "block:L{d}", .{self.layer_n});
        try self.blocks.append(a, .{ .id = blk, .session = try a.dupe(u8, session), .window = try a.dupe(u8, window) });
        return .{ .layer = try arena.dupe(u8, layer), .block = try arena.dupe(u8, blk) };
    }

    fn setLayerState(ctx: ?*anyopaque, arena: Allocator, session: []const u8, layer: []const u8, state: rx.LayerState) anyerror!void {
        _ = arena;
        const self = from(ctx);
        self.lock();
        defer self.unlock();
        try self.begin("setLayerState", &.{ session, layer, @tagName(state) });
        _ = try self.liveSession(session);
    }
};
