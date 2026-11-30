//! The seam between Pleroma and Rex: one interface, with the rex.com client (cli.zig)
//! and an in-memory fake (fake.zig) behind it. Strings in results live in the arena
//! each call is given.

const std = @import("std");
const model = @import("../core/model.zig");

const Allocator = std.mem.Allocator;

/// Deadline for every rex.com call.
pub const call_timeout_ms: u32 = 5000;

/// The label of the one Rex session that holds the UI tab and every Aeon's tab (after the label prefix).
pub const pleroma_session_label = "Pleroma";

pub const Error = error{ NotFound, RexFailed, BadRexOutput };

pub const SessionNew = struct { session: []const u8, initial_window: ?[]const u8 };
pub const Tab = struct { window: []const u8, block: []const u8 };
pub const Layer = struct { layer: []const u8, block: []const u8 };
pub const LayerState = enum { minimized, normal };
pub const StatusAnswer = union(enum) { none, unknown, record: model.ProgramStatus };
pub const SessionInfo = struct { label: []const u8, active_window: ?[]const u8 };
pub const SessionBrief = struct { id: []const u8, label: []const u8 };
pub const WindowBrief = struct { id: []const u8, label: []const u8, block: ?[]const u8 };
pub const AppClient = struct { id: []const u8, label: []const u8, sessions: []const []const u8 };

/// "2026-11-27T11:18:43.9173256-06:00" (any fraction digits, Z or an offset) to Unix ms.
pub fn rfc3339Ms(text: []const u8) error{BadTimestamp}!i64 {
    // YYYY-MM-DDTHH:MM:SS, then an optional fraction, then Z or +HH:MM / -HH:MM.
    if (text.len < 20) return error.BadTimestamp;
    if (text[4] != '-' or text[7] != '-' or (text[10] != 'T' and text[10] != 't') or text[13] != ':' or text[16] != ':') return error.BadTimestamp;
    const year = try digits(text[0..4]);
    const month = try digits(text[5..7]);
    const day = try digits(text[8..10]);
    const hour = try digits(text[11..13]);
    const minute = try digits(text[14..16]);
    const second = try digits(text[17..19]);
    if (month < 1 or month > 12 or day < 1 or day > 31 or hour > 23 or minute > 59 or second > 60) return error.BadTimestamp;

    var i: usize = 19;
    var millis: i64 = 0;
    if (text[i] == '.') {
        i += 1;
        const start = i;
        while (i < text.len and std.ascii.isDigit(text[i])) : (i += 1) {
            // Only the first three digits count; the rest is below a millisecond.
            if (i - start < 3) millis = millis * 10 + (text[i] - '0');
        }
        if (i == start) return error.BadTimestamp;
        var missing = 3 - @min(i - start, 3);
        while (missing > 0) : (missing -= 1) millis *= 10;
    }
    if (i >= text.len) return error.BadTimestamp;
    var offset_min: i64 = 0;
    if (text[i] == 'Z' or text[i] == 'z') {
        if (i + 1 != text.len) return error.BadTimestamp;
    } else if (text[i] == '+' or text[i] == '-') {
        if (text.len != i + 6 or text[i + 3] != ':') return error.BadTimestamp;
        const oh = try digits(text[i + 1 .. i + 3]);
        const om = try digits(text[i + 4 .. i + 6]);
        offset_min = (oh * 60 + om) * @as(i64, if (text[i] == '-') -1 else 1);
    } else return error.BadTimestamp;

    // Days from civil (proleptic Gregorian), counted from 1970-01-01.
    const y = if (month <= 2) year - 1 else year;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const mp = @mod(month + 9, 12);
    const doy = @divFloor(153 * mp + 2, 5) + day - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    const days = era * 146097 + doe - 719468;
    const secs = days * 86400 + hour * 3600 + minute * 60 + second - offset_min * 60;
    return secs * 1000 + millis;
}

fn digits(s: []const u8) error{BadTimestamp}!i64 {
    var n: i64 = 0;
    for (s) |ch| {
        if (!std.ascii.isDigit(ch)) return error.BadTimestamp;
        n = n * 10 + (ch - '0');
    }
    return n;
}

pub const Rex = struct {
    ctx: ?*anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        newSession: *const fn (?*anyopaque, Allocator, label: []const u8) anyerror!SessionNew,
        openTab: *const fn (?*anyopaque, Allocator, session: []const u8, label: []const u8, cwd: []const u8, argv: []const []const u8) anyerror!Tab,
        rename: *const fn (?*anyopaque, Allocator, session: []const u8, window: []const u8, label: []const u8) anyerror!void,
        closeWindow: *const fn (?*anyopaque, Allocator, session: []const u8, window: []const u8) anyerror!void,
        killSession: *const fn (?*anyopaque, Allocator, session: []const u8) anyerror!void,
        typeLine: *const fn (?*anyopaque, Allocator, session: []const u8, block: []const u8, text: []const u8) anyerror!void,
        programStatus: *const fn (?*anyopaque, Allocator, session: []const u8, block: []const u8) anyerror!StatusAnswer,
        processAlive: *const fn (?*anyopaque, Allocator, session: []const u8, block: []const u8) anyerror!bool,
        sessionInfo: *const fn (?*anyopaque, Allocator, session: []const u8) anyerror!SessionInfo,
        listSessions: *const fn (?*anyopaque, Allocator) anyerror![]const SessionBrief,
        listWindows: *const fn (?*anyopaque, Allocator, session: []const u8) anyerror![]const WindowBrief,
        appClients: *const fn (?*anyopaque, Allocator) anyerror![]const AppClient,
        select: *const fn (?*anyopaque, Allocator, client: []const u8, session: []const u8, window: []const u8) anyerror!void,
        focusWindow: *const fn (?*anyopaque, Allocator, session: []const u8, window: []const u8) anyerror!void,
        newLayer: *const fn (?*anyopaque, Allocator, session: []const u8, window: []const u8, bounds: [4]f32, argv: []const []const u8) anyerror!Layer,
        setLayerState: *const fn (?*anyopaque, Allocator, session: []const u8, layer: []const u8, state: LayerState) anyerror!void,
    };

    pub fn newSession(self: Rex, arena: Allocator, label: []const u8) !SessionNew {
        return self.vtable.newSession(self.ctx, arena, label);
    }
    pub fn openTab(self: Rex, arena: Allocator, session: []const u8, label: []const u8, cwd: []const u8, argv: []const []const u8) !Tab {
        return self.vtable.openTab(self.ctx, arena, session, label, cwd, argv);
    }
    pub fn rename(self: Rex, arena: Allocator, session: []const u8, window: []const u8, label: []const u8) !void {
        return self.vtable.rename(self.ctx, arena, session, window, label);
    }
    pub fn closeWindow(self: Rex, arena: Allocator, session: []const u8, window: []const u8) !void {
        return self.vtable.closeWindow(self.ctx, arena, session, window);
    }
    pub fn killSession(self: Rex, arena: Allocator, session: []const u8) !void {
        return self.vtable.killSession(self.ctx, arena, session);
    }
    pub fn typeLine(self: Rex, arena: Allocator, session: []const u8, block: []const u8, text: []const u8) !void {
        return self.vtable.typeLine(self.ctx, arena, session, block, text);
    }
    pub fn programStatus(self: Rex, arena: Allocator, session: []const u8, block: []const u8) !StatusAnswer {
        return self.vtable.programStatus(self.ctx, arena, session, block);
    }
    pub fn processAlive(self: Rex, arena: Allocator, session: []const u8, block: []const u8) !bool {
        return self.vtable.processAlive(self.ctx, arena, session, block);
    }
    pub fn sessionInfo(self: Rex, arena: Allocator, session: []const u8) !SessionInfo {
        return self.vtable.sessionInfo(self.ctx, arena, session);
    }
    pub fn listSessions(self: Rex, arena: Allocator) ![]const SessionBrief {
        return self.vtable.listSessions(self.ctx, arena);
    }
    pub fn listWindows(self: Rex, arena: Allocator, session: []const u8) ![]const WindowBrief {
        return self.vtable.listWindows(self.ctx, arena, session);
    }
    pub fn appClients(self: Rex, arena: Allocator) ![]const AppClient {
        return self.vtable.appClients(self.ctx, arena);
    }
    pub fn select(self: Rex, arena: Allocator, client: []const u8, session: []const u8, window: []const u8) !void {
        return self.vtable.select(self.ctx, arena, client, session, window);
    }
    pub fn focusWindow(self: Rex, arena: Allocator, session: []const u8, window: []const u8) !void {
        return self.vtable.focusWindow(self.ctx, arena, session, window);
    }
    pub fn newLayer(self: Rex, arena: Allocator, session: []const u8, window: []const u8, bounds: [4]f32, argv: []const []const u8) !Layer {
        return self.vtable.newLayer(self.ctx, arena, session, window, bounds, argv);
    }
    pub fn setLayerState(self: Rex, arena: Allocator, session: []const u8, layer: []const u8, state: LayerState) !void {
        return self.vtable.setLayerState(self.ctx, arena, session, layer, state);
    }
};
