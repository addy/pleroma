//! Start-up reconcile (P3 call 13, "Reference: reconcile").
//!
//! resync runs after every events-child start and touches live agents only: a
//! bound agent whose process is gone becomes gone, and one that is alive has its
//! pane's status resent once. The first start's pass is the boot pass; every later
//! one is a reconnect pass, whose gone carries reconnect so core may move the review
//! queue. Each gone carries the block found gone, so core ignores one for a tab the
//! agent no longer has (a relaunch earlier in the pass replaced it).
//!
//! cleanup runs once at boot: it closes the leftover tabs of finished agents and
//! kills the sessions of retired Archons, each only while its label is still
//! Pleroma's (P4 call 10).
//!
//! An unbound agent is never touched. A Rex error other than NotFound skips the
//! agent. The stop flag is checked before every Rex call.

const std = @import("std");
const core = @import("../core/core.zig");
const model = @import("../core/model.zig");
const state_mod = @import("../core/state.zig");
const hub_mod = @import("../server/hub.zig");
const log = @import("../log.zig");
const rex_mod = @import("rex.zig");
const board_mod = @import("board.zig");

const Allocator = std.mem.Allocator;
const State = state_mod.State;
const Hub = hub_mod.Hub;
const Rex = rex_mod.Rex;
const Board = board_mod.Board;
const Log = log.Log;

pub const Report = struct { gone: u32 = 0, resynced: u32 = 0, closed: u32 = 0, killed: u32 = 0, skipped: u32 = 0 };

/// Pleroma's label for one of an Archon's sessions (P4 call 10), as the Rex sink knows it. A
/// kill needs sessionInfo's label to equal it: a session whose label the user changed is the user's.
pub const Labels = struct {
    ctx: ?*anyopaque,
    labelFn: *const fn (ctx: ?*anyopaque, arena: Allocator, archon: []const u8, session: []const u8) anyerror![]const u8,

    pub fn of(self: Labels, arena: Allocator, archon: []const u8, session: []const u8) ![]const u8 {
        return self.labelFn(self.ctx, arena, archon, session);
    }
};

const Snap = struct { id: []const u8, role: model.Role, state: model.AgentState, session: []const u8, window: []const u8, block: []const u8 };

/// A Familiar in starting working waiting blocked in_review pausing, an Archon in working waiting asking idle sleeping_requested,
/// or an Aeon in starting working idle.
pub fn expectsProcess(role: model.Role, s: model.AgentState) bool {
    return switch (role) {
        .familiar => switch (s) {
            .starting, .working, .waiting, .blocked, .in_review, .pausing => true,
            else => false,
        },
        .archon => switch (s) {
            .working, .waiting, .asking, .idle, .sleeping_requested => true,
            else => false,
        },
        .aeon => model.isLiveAeon(s),
    };
}

/// A Familiar in paused done failed, an Archon in sleeping retired, or a sleeping Aeon.
fn isClosed(role: model.Role, s: model.AgentState) bool {
    return switch (role) {
        .familiar => switch (s) {
            .paused, .done, .failed => true,
            else => false,
        },
        .archon => switch (s) {
            .sleeping, .retired => true,
            else => false,
        },
        .aeon => s == .sleeping,
    };
}

fn boundSnaps(arena: Allocator, st: *const State, comptime want: fn (model.Role, model.AgentState) bool) ![]const Snap {
    var out: std.ArrayList(Snap) = .empty;
    for (st.agents()) |a| {
        if (!want(a.role, a.state)) continue;
        const session = a.rex_session orelse continue;
        const window = a.rex_window orelse continue;
        const block = a.rex_block orelse continue;
        try out.append(arena, .{
            .id = try arena.dupe(u8, a.id),
            .role = a.role,
            .state = a.state,
            .session = try arena.dupe(u8, session),
            .window = try arena.dupe(u8, window),
            .block = try arena.dupe(u8, block),
        });
    }
    return out.items;
}

fn liveSnaps(_: void, arena: Allocator, st: *const State) anyerror![]const Snap {
    return boundSnaps(arena, st, expectsProcess);
}

fn closedSnaps(_: void, arena: Allocator, st: *const State) anyerror![]const Snap {
    return boundSnaps(arena, st, isClosed);
}

const Retired = struct { archon: []const u8, session: []const u8 };

/// The distinct sessions bound on each retired Archon (or sleeping one with no live Familiars) and its Familiars.
fn retiredSessions(_: void, arena: Allocator, st: *const State) anyerror![]const Retired {
    var out: std.ArrayList(Retired) = .empty;
    for (st.agents()) |a| {
        if (a.role != .archon) continue;
        const retire = a.state == .retired or (a.state == .sleeping and st.liveFamiliars(a.id) == 0);
        if (!retire) continue;
        const members = try st.familiarsOf(arena, a.id);
        try addSession(arena, &out, a.id, a.rex_session);
        for (members) |f| try addSession(arena, &out, a.id, f.rex_session);
    }
    return out.items;
}

fn addSession(arena: Allocator, out: *std.ArrayList(Retired), archon: []const u8, session: ?[]const u8) !void {
    const s = session orelse return;
    for (out.items) |have| if (std.mem.eql(u8, have.session, s)) return;
    try out.append(arena, .{ .archon = try arena.dupe(u8, archon), .session = try arena.dupe(u8, s) });
}

const Recheck = struct { id: []const u8, window: []const u8 = "" };

/// Right before a close: the agent is still closed and still bound to this window.
fn stillClosedHere(q: Recheck, _: Allocator, st: *const State) anyerror!bool {
    const a = st.get(q.id) orelse return false;
    if (!isClosed(a.role, a.state)) return false;
    const w = a.rex_window orelse return false;
    return std.mem.eql(u8, w, q.window);
}

/// Right before a kill (call 12): the Archon is retired, or sleeping with no live Familiars.
fn stillRetired(q: Recheck, _: Allocator, st: *const State) anyerror!bool {
    const a = st.get(q.id) orelse return false;
    return a.role == .archon and (a.state == .retired or (a.state == .sleeping and st.liveFamiliars(a.id) == 0));
}

fn logReport(logger: Log, what: []const u8, r: Report) void {
    logger.write(.info, "rex: {s}: {d} gone, {d} resynced, {d} closed, {d} killed, {d} skipped", .{ what, r.gone, r.resynced, r.closed, r.killed, r.skipped });
}

fn isStop(stop: *const std.atomic.Value(bool)) bool {
    return stop.load(.acquire);
}

/// Submits gone for a snapshot agent, with the block it found gone (core ignores a stale one)
/// and whether this is a reconnect pass; counts it as gone, or as skipped when refused.
fn sendGone(hub: *Hub, arena: Allocator, logger: Log, board: ?*Board, s: Snap, reconnect: bool, rep: *Report) void {
    if (board) |b| b.remove(s.block);
    const res = hub.submit(arena, .system, .{ .gone = .{ .agent = s.id, .resync = true, .reconnect = reconnect, .block = s.block } }) catch |err| {
        logger.write(.warn, "rex: resync: gone for {s} failed: {t}", .{ s.id, err });
        rep.skipped += 1;
        return;
    };
    switch (res) {
        .accepted => rep.gone += 1,
        .refused => |r| {
            logger.write(.warn, "rex: resync: gone for {s} refused: {s}", .{ s.id, r.message });
            rep.skipped += 1;
        },
    }
}

pub fn resync(gpa: Allocator, hub: *Hub, rex: Rex, board: *Board, logger: Log, stop: *const std.atomic.Value(bool), reconnect: bool) Report {
    var rep: Report = .{};
    var snap_arena = std.heap.ArenaAllocator.init(gpa);
    defer snap_arena.deinit();
    var call_arena = std.heap.ArenaAllocator.init(gpa);
    defer call_arena.deinit();

    const snaps = hub.query([]const Snap, snap_arena.allocator(), {}, liveSnaps) catch |err| {
        logger.write(.warn, "rex: resync: can't read the agents: {t}", .{err});
        return rep;
    };
    for (snaps) |s| {
        _ = call_arena.reset(.retain_capacity);
        const arena = call_arena.allocator();
        if (isStop(stop)) break;
        const alive = rex.processAlive(arena, s.session, s.block) catch |err| {
            if (err == error.NotFound) {
                sendGone(hub, arena, logger, board, s, reconnect, &rep);
            } else {
                logger.write(.warn, "rex: resync: {s}: {t}", .{ s.id, err });
                rep.skipped += 1;
            }
            continue;
        };
        if (!alive) {
            sendGone(hub, arena, logger, board, s, reconnect, &rep);
            continue;
        }
        if (isStop(stop)) break;
        const answer = rex.programStatus(arena, s.session, s.block) catch |err| {
            if (err == error.NotFound) {
                sendGone(hub, arena, logger, board, s, reconnect, &rep);
            } else {
                logger.write(.warn, "rex: resync: {s}: {t}", .{ s.id, err });
                rep.skipped += 1;
            }
            continue;
        };
        const status = switch (answer) {
            .record => |st| st,
            else => continue,
        };
        const now = hub.clock.nowFn(hub.clock.ctx);
        _ = board.set(s.block, status, now) catch {
            rep.skipped += 1;
            continue;
        };
        const unsent = board.takeUnforwarded(arena, s.block) catch {
            rep.skipped += 1;
            continue;
        } orelse continue;
        const res = hub.submit(arena, .system, .{ .program_status = .{ .agent = s.id, .status = unsent } }) catch |err| {
            logger.write(.warn, "rex: resync: status for {s} failed: {t}", .{ s.id, err });
            rep.skipped += 1;
            continue;
        };
        switch (res) {
            .accepted => rep.resynced += 1,
            .refused => |r| {
                logger.write(.debug, "rex: resync: status for {s} refused: {s}", .{ s.id, r.message });
                rep.skipped += 1;
            },
        }
    }
    logReport(logger, "resync", rep);
    return rep;
}

/// Boot cleanup. The first Rex error that isn't NotFound ends it (the rest waits for the next boot),
/// so a hung Rex costs one deadline, not one per agent. Each action is re-checked against the hub
/// first, because a wake or resume can race it. A session is killed only while sessionInfo's label
/// equals labels' answer for it.
pub fn cleanup(gpa: Allocator, hub: *Hub, rex: Rex, labels: Labels, logger: Log, stop: *const std.atomic.Value(bool)) Report {
    var rep: Report = .{};
    var snap_arena = std.heap.ArenaAllocator.init(gpa);
    defer snap_arena.deinit();
    var call_arena = std.heap.ArenaAllocator.init(gpa);
    defer call_arena.deinit();

    const closed = hub.query([]const Snap, snap_arena.allocator(), {}, closedSnaps) catch |err| {
        logger.write(.warn, "rex: cleanup: can't read the agents: {t}", .{err});
        return rep;
    };
    for (closed) |s| {
        _ = call_arena.reset(.retain_capacity);
        const arena = call_arena.allocator();
        if (isStop(stop)) break;
        // A tab that is still there is a leftover; NotFound means it already closed.
        _ = rex.processAlive(arena, s.session, s.block) catch |err| {
            if (err == error.NotFound) continue;
            return endedBy(logger, &rep, s.id, err);
        };
        if (isStop(stop)) break;
        const still = hub.query(bool, arena, Recheck{ .id = s.id, .window = s.window }, stillClosedHere) catch false;
        if (!still) {
            rep.skipped += 1;
            continue;
        }
        rex.closeWindow(arena, s.session, s.window) catch |err| {
            if (err != error.NotFound) return endedBy(logger, &rep, s.id, err);
        };
        rep.closed += 1;
    }

    const sessions = hub.query([]const Retired, snap_arena.allocator(), {}, retiredSessions) catch |err| {
        logger.write(.warn, "rex: cleanup: can't read the Archons: {t}", .{err});
        return rep;
    };
    for (sessions) |r| {
        _ = call_arena.reset(.retain_capacity);
        const arena = call_arena.allocator();
        if (isStop(stop)) break;
        const si = rex.sessionInfo(arena, r.session) catch |err| {
            if (err == error.NotFound) continue;
            return endedBy(logger, &rep, r.session, err);
        };
        // P4 call 10: a session whose label the user changed is the user's. No label, no kill.
        const want = labels.of(arena, r.archon, r.session) catch |err| {
            logger.write(.warn, "rex: cleanup: no label for {s}: {t}", .{ r.session, err });
            rep.skipped += 1;
            continue;
        };
        if (!std.mem.eql(u8, si.label, want)) {
            logger.write(.info, "rex: kept session {s} of {s}: its label changed", .{ r.session, r.archon });
            rep.skipped += 1;
            continue;
        }
        if (isStop(stop)) break;
        const still = hub.query(bool, arena, Recheck{ .id = r.archon }, stillRetired) catch false;
        if (!still) {
            rep.skipped += 1;
            continue;
        }
        rex.killSession(arena, r.session) catch |err| {
            if (err != error.NotFound) return endedBy(logger, &rep, r.session, err);
            continue;
        };
        rep.killed += 1;
    }
    logReport(logger, "cleanup", rep);
    return rep;
}

/// A Rex error other than NotFound: log it and the report so far; the rest waits for the next boot.
fn endedBy(logger: Log, rep: *Report, what: []const u8, err: anyerror) Report {
    logger.write(.warn, "rex: cleanup: {s}: {t}; the rest waits for the next boot", .{ what, err });
    rep.skipped += 1;
    logReport(logger, "cleanup", rep.*);
    return rep.*;
}
