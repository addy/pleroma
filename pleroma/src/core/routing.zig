//! Who is calling, and who they may address. Pure: reads the State, changes nothing.

const std = @import("std");
const model = @import("model.zig");
const identity = @import("identity.zig");
const state_mod = @import("state.zig");

const Allocator = std.mem.Allocator;
const State = state_mod.State;
const Agent = state_mod.Agent;
const TokenHash = identity.TokenHash;

pub const Caller = union(enum) {
    user,
    abraxas,
    system,
    /// The agent's id.
    agent: []const u8,
};

pub const Code = enum { unauthorized, forbidden, no_such_agent, bad_route, bad_input, bad_state, limit, conflict };
pub const Refusal = struct { code: Code, message: []const u8 };
pub const Resolved = union(enum) { agent: *const Agent, refused: Refusal };

/// The user for the admin token with no agent id; the agent for its current
/// token unless it is done, failed or retired; null otherwise. Never .system.
pub fn authenticate(state: *const State, admin: TokenHash, agent_id: ?[]const u8, token: []const u8) ?Caller {
    return authenticateWithAbraxas(state, admin, null, agent_id, token);
}

/// Like `authenticate`, also recognizing an optional dedicated Abraxas token.
/// The Abraxas token strictly authenticates as `.abraxas` and can never escalate to `.user`.
pub fn authenticateWithAbraxas(state: *const State, admin: TokenHash, abraxas: ?TokenHash, agent_id: ?[]const u8, token: []const u8) ?Caller {
    const id = agent_id orelse "";
    if (id.len == 0) {
        if (identity.matches(admin, token)) return .user;
        if (abraxas) |ah| if (identity.matches(ah, token)) return .abraxas;
        return null;
    }
    if (std.ascii.eqlIgnoreCase(id, model.abraxas_sender)) {
        if (abraxas) |ah| if (identity.matches(ah, token)) return .abraxas;
        return null;
    }
    const a = state.get(id) orelse return null;
    const h = a.token_hash orelse return null;
    if (!identity.matches(h, token)) return null;
    if (model.isFinal(a.state)) return null;
    return .{ .agent = a.id };
}

/// Resolves a mail address given by the agent from.
pub fn resolveAddress(arena: Allocator, state: *const State, from: *const Agent, to: []const u8) !Resolved {
    const target = switch (from.role) {
        .familiar => blk: {
            const own = state.get(from.archon.?).?;
            if (eqlName(to, "archon") or names(own, to)) break :blk own;
            return refuse(.bad_route, "You can only message your Archon. Use to: \"archon\".");
        },
        .archon => blk: {
            if (eqlName(to, "user")) return refuse(.bad_route, "Reach the user with pleroma_ask, not mail.");
            if (eqlName(to, "archon")) return refuse(.bad_route, "Address your Familiars by slug and other Archons by name.");
            if (names(from, to)) return refuse(.bad_route, "You can't message yourself.");
            for (state.agents()) |a| {
                if (isFamiliarOf(a, from.id) and names(a, to)) break :blk a;
            }
            if (model.aeonByName(to)) |k| return refuseFmt(arena, .bad_route, "{s} is an Aeon; Aeons receive no mail.", .{k.name});
            if (state.activeArchon(to)) |other| break :blk other;
            if (otherOwner(state, from.id, to)) |owner| {
                return refuseFmt(arena, .bad_route, "{s} belongs to {s}. Message {s} instead.", .{ slugOf(state, to), owner.name, owner.name });
            }
            return refuseFmt(arena, .no_such_agent, "No agent named '{s}'. You can message: {s}.", .{ to, try reachable(arena, state, from) });
        },
        .aeon => return refuse(.bad_route, "Aeons send no mail."),
    };
    if (model.isFinal(target.state)) {
        const hint = if (target.role == .familiar) " Spawn a new Familiar to continue its work." else "";
        return refuseFmt(arena, .bad_state, "{s} is {s} and can't read mail.{s}", .{ target.name, model.stateWord(target.state), hint });
    }
    return .{ .agent = target };
}

/// Resolves a Familiar named for pause or resume.
pub fn resolveFamiliar(arena: Allocator, state: *const State, caller: Caller, name: []const u8) !Resolved {
    switch (caller) {
        .agent => |id| {
            const me = state.get(id) orelse return refuse(.unauthorized, "Unknown caller.");
            switch (me.role) {
                .archon => {},
                .familiar, .aeon => return refuse(.forbidden, "Only Archons and the user can do that."),
            }
            for (state.agents()) |a| {
                if (isFamiliarOf(a, me.id) and names(a, name)) return .{ .agent = a };
            }
            for (state.agents()) |a| {
                if (a.role == .familiar and (std.mem.eql(u8, a.id, name) or eqlName(a.name, name))) {
                    const owner = state.get(a.archon.?).?;
                    return refuseFmt(arena, .forbidden, "{s} belongs to {s}.", .{ a.name, owner.name });
                }
            }
            return refuseFmt(arena, .no_such_agent, "No Familiar named '{s}'.", .{name});
        },
        .user, .abraxas, .system => {
            if (state.get(name)) |a| {
                if (a.role == .familiar) return .{ .agent = a };
            }
            var found: ?*const Agent = null;
            var count: usize = 0;
            var finished: ?*const Agent = null;
            for (state.agents()) |a| {
                if (a.role != .familiar or !eqlName(a.name, name)) continue;
                const owner = state.get(a.archon.?).?;
                if (model.isFinal(a.state) or owner.state == .retired) {
                    finished = a;
                    continue;
                }
                if (found == null) found = a;
                count += 1;
            }
            if (count == 1) return .{ .agent = found.? };
            if (count > 1) {
                var ids: std.ArrayList(u8) = .empty;
                for (state.agents()) |a| {
                    if (a.role != .familiar or !eqlName(a.name, name)) continue;
                    if (model.isFinal(a.state) or state.get(a.archon.?).?.state == .retired) continue;
                    if (ids.items.len > 0) try ids.appendSlice(arena, ", ");
                    try ids.appendSlice(arena, a.id);
                }
                return refuseFmt(arena, .conflict, "More than one Familiar is called {s}: {s}.", .{ name, ids.items });
            }
            if (finished) |a| return refuseFmt(arena, .bad_state, "{s} is {s}. Spawn a new Familiar to continue its work.", .{ a.name, model.stateWord(a.state) });
            return refuseFmt(arena, .no_such_agent, "No Familiar named '{s}'.", .{name});
        },
    }
}

/// Resolves an Archon named by the user: the active one first, else the most
/// recent retired one with that name or id.
pub fn resolveArchon(arena: Allocator, state: *const State, name: []const u8) !Resolved {
    if (state.activeArchon(name)) |a| return .{ .agent = a };
    var latest: ?*const Agent = null;
    for (state.agents()) |a| {
        if (a.role == .archon and names(a, name)) latest = a;
    }
    if (latest) |a| return .{ .agent = a };
    var active: std.ArrayList(u8) = .empty;
    for (state.agents()) |a| {
        if (a.role != .archon or a.state == .retired) continue;
        if (active.items.len > 0) try active.appendSlice(arena, ", ");
        try active.appendSlice(arena, a.name);
    }
    const list: []const u8 = if (active.items.len == 0) "none" else active.items;
    return refuseFmt(arena, .no_such_agent, "No Archon named '{s}'. Active: {s}.", .{ name, list });
}

fn refuse(code: Code, message: []const u8) Resolved {
    return .{ .refused = .{ .code = code, .message = message } };
}

fn refuseFmt(arena: Allocator, code: Code, comptime fmt: []const u8, args: anytype) !Resolved {
    return refuse(code, try std.fmt.allocPrint(arena, fmt, args));
}

fn eqlName(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

/// True when to names the agent: its display name in any case, or its exact id.
fn names(a: *const Agent, to: []const u8) bool {
    return eqlName(a.name, to) or std.mem.eql(u8, a.id, to);
}

fn isFamiliarOf(a: *const Agent, archon_id: []const u8) bool {
    return a.role == .familiar and std.mem.eql(u8, a.archon.?, archon_id);
}

/// The Archon of another Archon's unfinished Familiar named by to, if any.
fn otherOwner(state: *const State, self_id: []const u8, to: []const u8) ?*const Agent {
    for (state.agents()) |a| {
        if (a.role != .familiar or std.mem.eql(u8, a.archon.?, self_id)) continue;
        if (model.isFinal(a.state) or !names(a, to)) continue;
        const owner = state.get(a.archon.?).?;
        if (owner.state == .retired) continue;
        return owner;
    }
    return null;
}

/// The slug part of a name that may be a full Familiar id.
fn slugOf(state: *const State, to: []const u8) []const u8 {
    if (state.get(to)) |a| return a.name;
    return to;
}

/// The from Archon's unfinished Familiars, then the other active Archons.
fn reachable(arena: Allocator, state: *const State, from: *const Agent) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (state.agents()) |a| {
        if (!isFamiliarOf(a, from.id) or model.isFinal(a.state)) continue;
        if (out.items.len > 0) try out.appendSlice(arena, ", ");
        try out.appendSlice(arena, a.name);
    }
    for (state.agents()) |a| {
        if (a.role != .archon or a.state == .retired or std.mem.eql(u8, a.id, from.id)) continue;
        if (out.items.len > 0) try out.appendSlice(arena, ", ");
        try out.appendSlice(arena, a.name);
    }
    return if (out.items.len == 0) "nobody yet" else out.items;
}
