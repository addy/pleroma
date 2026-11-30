//! RexCli: the Rex interface over rex.com, one deadline-bound process per call.
//! Output is JSON, parsed into small structs; typed text goes on stdin, never in argv.

const std = @import("std");
const run = @import("run.zig");
const log = @import("../log.zig");
const model = @import("../core/model.zig");
const rx = @import("rex.zig");
const rt = @import("../rt.zig");

const Allocator = std.mem.Allocator;

/// Pause between typing a line and its Enter. Claude Code detects a paste by input timing, so the
/// Enter must arrive as its own keystroke, not inside the burst. Not verified live.
pub const submit_pause_ms: u32 = 200;

pub const RexCli = struct {
    runner: run.Runner,
    rex_path: []const u8,
    log: log.Log = .{},
    /// Tests set 0 to skip the wait.
    submit_pause_ms: u32 = submit_pause_ms,

    pub fn rex(self: *RexCli) rx.Rex {
        return .{ .ctx = self, .vtable = &vtable };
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

    fn from(ctx: ?*anyopaque) *RexCli {
        return @ptrCast(@alignCast(ctx.?));
    }

    /// Runs rex.com with args. Exit 0 returns the output; exit 3 naming something "not found"
    /// is NotFound; anything else is RexFailed, logged with the first line of what Rex said.
    fn call(self: *RexCli, arena: Allocator, args: []const []const u8, stdin: ?[]const u8) !run.Result {
        const argv = try arena.alloc([]const u8, args.len + 1);
        argv[0] = self.rex_path;
        @memcpy(argv[1..], args);
        const res = self.runner.run(arena, argv, stdin, rx.call_timeout_ms) catch |e| {
            if (e == error.OutOfMemory) return e;
            self.log.write(.warn, "rex {s}: {t}", .{ head(arena, args), e });
            return error.RexFailed;
        };
        if (res.code == 0) return res;
        if (res.code == 3 and (namesNotFound(res.stdout) or namesNotFound(res.stderr))) return error.NotFound;
        const said = if (std.mem.trim(u8, res.stderr, " \r\n").len > 0) res.stderr else res.stdout;
        const line = std.mem.trim(u8, said[0 .. std.mem.indexOfAny(u8, said, "\r\n") orelse said.len], " ");
        self.log.write(.warn, "rex {s}: exit {d}: {s}", .{ head(arena, args), res.code, line });
        return error.RexFailed;
    }

    /// Rex's form: `... target "<id>" not found`. Other text that happens to say "not found" doesn't count.
    fn namesNotFound(text: []const u8) bool {
        const open = std.mem.find(u8, text, "target \"") orelse return false;
        return std.mem.find(u8, text[open + "target \"".len ..], "\" not found") != null;
    }

    /// The first two arguments, for log lines.
    fn head(arena: Allocator, args: []const []const u8) []const u8 {
        const n = @min(args.len, 2);
        return std.mem.join(arena, " ", args[0..n]) catch "?";
    }

    fn parse(comptime T: type, arena: Allocator, text: []const u8) !T {
        return std.json.parseFromSliceLeaky(T, arena, text, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |e| switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.BadRexOutput,
        };
    }

    // --- sessions and tabs

    fn newSession(ctx: ?*anyopaque, arena: Allocator, label: []const u8) anyerror!rx.SessionNew {
        const res = try from(ctx).call(arena, &.{ "new", label, "--json" }, null);
        const Out = struct {
            session_id: []const u8,
            initial_windows: []const struct { window_id: []const u8 } = &.{},
        };
        const out = try parse(Out, arena, res.stdout);
        return .{
            .session = out.session_id,
            .initial_window = if (out.initial_windows.len > 0) out.initial_windows[0].window_id else null,
        };
    }

    fn openTab(ctx: ?*anyopaque, arena: Allocator, session: []const u8, label: []const u8, cwd: []const u8, argv: []const []const u8) anyerror!rx.Tab {
        var args: std.ArrayList([]const u8) = .empty;
        try args.appendSlice(arena, &.{ "window", "new", label, "-s", session, "-c", cwd, "--shell", "none", "--focus=false", "--json", "--" });
        try args.appendSlice(arena, argv);
        const res = try from(ctx).call(arena, args.items, null);
        const Out = struct { window_id: []const u8, block_ids: []const []const u8 = &.{} };
        const out = try parse(Out, arena, res.stdout);
        if (out.block_ids.len == 0) return error.BadRexOutput;
        return .{ .window = out.window_id, .block = out.block_ids[0] };
    }

    fn rename(ctx: ?*anyopaque, arena: Allocator, session: []const u8, window: []const u8, label: []const u8) anyerror!void {
        _ = try from(ctx).call(arena, &.{ "window", "rename", "-s", session, window, label }, null);
    }

    fn closeWindow(ctx: ?*anyopaque, arena: Allocator, session: []const u8, window: []const u8) anyerror!void {
        _ = from(ctx).call(arena, &.{ "window", "close", "-s", session, window }, null) catch |e| switch (e) {
            error.NotFound => return,
            else => return e,
        };
    }

    fn killSession(ctx: ?*anyopaque, arena: Allocator, session: []const u8) anyerror!void {
        _ = from(ctx).call(arena, &.{ "kill", session }, null) catch |e| switch (e) {
            error.NotFound => return,
            else => return e,
        };
    }

    fn focusWindow(ctx: ?*anyopaque, arena: Allocator, session: []const u8, window: []const u8) anyerror!void {
        _ = try from(ctx).call(arena, &.{ "window", "focus", "-s", session, window }, null);
    }

    fn sessionInfo(ctx: ?*anyopaque, arena: Allocator, session: []const u8) anyerror!rx.SessionInfo {
        const res = try from(ctx).call(arena, &.{ "window", "ls", "-s", session, "--json" }, null);
        const Out = struct { label: []const u8 = "", active_window_id: ?[]const u8 = null };
        const out = try parse(Out, arena, res.stdout);
        return .{ .label = out.label, .active_window = out.active_window_id };
    }

    /// rex ls --json: every session's id and label.
    fn listSessions(ctx: ?*anyopaque, arena: Allocator) anyerror![]const rx.SessionBrief {
        const res = try from(ctx).call(arena, &.{ "ls", "--json" }, null);
        const Out = struct { sessions: []const struct { session_id: []const u8, label: []const u8 = "" } = &.{} };
        const out = try parse(Out, arena, res.stdout);
        const briefs = try arena.alloc(rx.SessionBrief, out.sessions.len);
        for (out.sessions, briefs) |s, *b| b.* = .{ .id = s.session_id, .label = s.label };
        return briefs;
    }

    /// rex window ls -s S --json: the session's windows. A session Rex doesn't know is NotFound.
    fn listWindows(ctx: ?*anyopaque, arena: Allocator, session: []const u8) anyerror![]const rx.WindowBrief {
        const res = try from(ctx).call(arena, &.{ "window", "ls", "-s", session, "--json" }, null);
        const Out = struct { windows: []const struct { window_id: []const u8, label: []const u8 = "", focused_block_id: ?[]const u8 = null } = &.{} };
        const out = try parse(Out, arena, res.stdout);
        const briefs = try arena.alloc(rx.WindowBrief, out.windows.len);
        for (out.windows, briefs) |w, *b| b.* = .{ .id = w.window_id, .label = w.label, .block = w.focused_block_id };
        return briefs;
    }

    // --- blocks

    /// Types the text in one write, then Enter in a second, so a long line is not taken as a paste
    /// that swallows the Enter. If the Enter write fails the text is already typed: the sink may
    /// retype the line (attemptLines) or count the nudge as possibly typed.
    fn typeLine(ctx: ?*anyopaque, arena: Allocator, session: []const u8, block: []const u8, text: []const u8) anyerror!void {
        const self = from(ctx);
        const argv: []const []const u8 = &.{ "block", "call", "-s", session, "-b", block, "write", "-" };
        const body = try std.json.Stringify.valueAlloc(arena, .{ .data = text }, .{});
        _ = try self.call(arena, argv, body);
        // No stop check here: once the text is typed, the Enter must follow.
        if (self.submit_pause_ms > 0) std.Io.sleep(rt.io(), .fromMilliseconds(self.submit_pause_ms), .awake) catch {};
        _ = try self.call(arena, argv, "{\"data\":\"\\r\"}");
    }

    fn programStatus(ctx: ?*anyopaque, arena: Allocator, session: []const u8, block: []const u8) anyerror!rx.StatusAnswer {
        const res = try from(ctx).call(arena, &.{ "block", "call", "-s", session, "-b", block, "program_status" }, null);
        const Record = struct { state: []const u8, kind: ?[]const u8 = null, msg: ?[]const u8 = null, updated_at: ?[]const u8 = null };
        const Out = struct { records: []const Record = &.{} };
        const out = try parse(Out, arena, res.stdout);
        if (out.records.len == 0) return .none;
        // The latest by parsed time (a record without a usable time sorts first); later wins a tie.
        var best: Record = out.records[0];
        var best_ms: i64 = stamp(best);
        for (out.records[1..]) |r| {
            const ms = stamp(r);
            if (ms >= best_ms) {
                best = r;
                best_ms = ms;
            }
        }
        const state = std.meta.stringToEnum(model.ProgramState, best.state) orelse return .unknown;
        return .{ .record = .{
            .state = state,
            .kind = if (best.kind) |k| std.meta.stringToEnum(model.ProgramKind, k) else null,
            .msg = best.msg orelse "",
        } };
    }

    fn stamp(r: anytype) i64 {
        const t = r.updated_at orelse return std.math.minInt(i64);
        return rx.rfc3339Ms(t) catch std.math.minInt(i64);
    }

    fn processAlive(ctx: ?*anyopaque, arena: Allocator, session: []const u8, block: []const u8) anyerror!bool {
        const res = try from(ctx).call(arena, &.{ "block", "call", "-s", session, "-b", block, "process" }, null);
        // last_exit is any JSON value: anything but null means the process has exited.
        const Out = struct { child: std.json.Value = .null, last_exit: std.json.Value = .null };
        const out = try parse(Out, arena, res.stdout);
        return out.child != .null and out.last_exit == .null;
    }

    // --- app clients

    fn appClients(ctx: ?*anyopaque, arena: Allocator) anyerror![]const rx.AppClient {
        const res = try from(ctx).call(arena, &.{ "client", "ls", "--json" }, null);
        const Info = struct { kind: []const u8 = "", label: ?[]const u8 = null, name: ?[]const u8 = null };
        const Client = struct {
            client_id: []const u8,
            info: Info = .{},
            connection_state: []const u8 = "",
            session_ids: []const []const u8 = &.{},
        };
        const Out = struct { clients: []const Client = &.{} };
        const out = try parse(Out, arena, res.stdout);
        var apps: std.ArrayList(rx.AppClient) = .empty;
        for (out.clients) |c| {
            if (!std.mem.eql(u8, c.info.kind, "app") or !std.mem.eql(u8, c.connection_state, "connected")) continue;
            try apps.append(arena, .{
                .id = c.client_id,
                .label = c.info.label orelse c.info.name orelse "",
                .sessions = c.session_ids,
            });
        }
        return apps.items;
    }

    fn select(ctx: ?*anyopaque, arena: Allocator, client: []const u8, session: []const u8, window: []const u8) anyerror!void {
        const s = try std.fmt.allocPrint(arena, "session_id={s}", .{session});
        const w = try std.fmt.allocPrint(arena, "window_id={s}", .{window});
        _ = try from(ctx).call(arena, &.{ "-C", client, "do", "--timeout", "4s", "session.select", s, w }, null);
    }

    // --- layers

    fn newLayer(ctx: ?*anyopaque, arena: Allocator, session: []const u8, window: []const u8, bounds: [4]f32, argv: []const []const u8) anyerror!rx.Layer {
        const body = try std.json.Stringify.valueAlloc(arena, .{
            .session_id = session,
            .window_id = window,
            .bounds = bounds,
            .focus = false,
            .layout = .{ .block = .{
                .flavor = "com.superlogical.terminal.shell",
                .options = .{ .command = argv },
            } },
        }, .{});
        const res = try from(ctx).call(arena, &.{ "api", "call", "session.new_layer", body }, null);
        const Out = struct { layer_id: []const u8, block_ids: []const []const u8 = &.{} };
        const out = try parse(Out, arena, res.stdout);
        if (out.block_ids.len == 0) return error.BadRexOutput;
        return .{ .layer = out.layer_id, .block = out.block_ids[0] };
    }

    fn setLayerState(ctx: ?*anyopaque, arena: Allocator, session: []const u8, layer: []const u8, state: rx.LayerState) anyerror!void {
        const body = try std.json.Stringify.valueAlloc(arena, .{
            .session_id = session,
            .layer_id = layer,
            .state = @tagName(state),
        }, .{});
        _ = try from(ctx).call(arena, &.{ "api", "call", "session.set_layer_state", body }, null);
    }
};
