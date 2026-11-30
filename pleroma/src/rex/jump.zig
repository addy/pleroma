//! Jumping to an agent's Rex tab for /v1/jump (P3 call 14). Rex errors never
//! escape the Jumper: each becomes a JumpResult with jumped:false and a message.

const std = @import("std");
const state_mod = @import("../core/state.zig");
const hub_mod = @import("../server/hub.zig");
const api = @import("../server/api.zig");
const log = @import("../log.zig");
const rex_mod = @import("rex.zig");

const Allocator = std.mem.Allocator;
const State = state_mod.State;
const Hub = hub_mod.Hub;
const Rex = rex_mod.Rex;
const Log = log.Log;

const Resolved = union(enum) {
    no_ask: u64,
    no_agent: []const u8,
    no_tab: []const u8,
    tab: struct { name: []const u8, session: []const u8, window: []const u8 },
};

fn resolve(target: api.JumpTarget, arena: Allocator, st: *const State) anyerror!Resolved {
    const agent_id = switch (target) {
        .ask => |seq| (st.askBySeq(seq) orelse return .{ .no_ask = seq }).agent,
        .agent => |id| id,
    };
    const agent = st.get(agent_id) orelse return .{ .no_agent = try arena.dupe(u8, agent_id) };
    const name = try arena.dupe(u8, agent.name);
    const session = agent.rex_session orelse return .{ .no_tab = name };
    const window = agent.rex_window orelse return .{ .no_tab = name };
    return .{ .tab = .{ .name = name, .session = try arena.dupe(u8, session), .window = try arena.dupe(u8, window) } };
}

pub const RexJumper = struct {
    hub: *Hub,
    rex: Rex,
    logger: Log,

    pub fn jumper(self: *RexJumper) api.Jumper {
        return .{ .ctx = self, .jumpFn = jump };
    }

    fn jump(ctx: ?*anyopaque, arena: Allocator, hub: *Hub, target: api.JumpTarget) anyerror!api.JumpResult {
        const self: *RexJumper = @ptrCast(@alignCast(ctx.?));
        const resolved = try hub.query(Resolved, arena, target, struct {
            fn f(t: api.JumpTarget, a: Allocator, st: *const State) anyerror!Resolved {
                return resolve(t, a, st);
            }
        }.f);
        switch (resolved) {
            .no_ask => |n| return refuse(try std.fmt.allocPrint(arena, "No ask {d}.", .{n})),
            .no_agent => |id| return refuse(try std.fmt.allocPrint(arena, "No agent {s}.", .{id})),
            .no_tab => |name| return refuse(try std.fmt.allocPrint(arena, "{s} has no tab yet.", .{name})),
            .tab => |t| return self.show(arena, t.name, t.session, t.window),
        }
    }

    fn refuse(message: []const u8) api.JumpResult {
        return .{ .jumped = false, .session = null, .message = message };
    }

    fn show(self: *RexJumper, arena: Allocator, name: []const u8, session: []const u8, window: []const u8) !api.JumpResult {
        const clients = self.rex.appClients(arena) catch |err| blk: {
            self.logger.write(.warn, "rex: jump: app clients: {t}", .{err});
            break :blk &[_]rex_mod.AppClient{};
        };
        var select_failed = false;
        if (pickClient(clients, session)) |client| {
            if (self.rex.select(arena, client.id, session, window)) |_| {
                return .{ .jumped = true, .session = session, .message = try std.fmt.allocPrint(arena, "Showing {s}'s tab.", .{name}) };
            } else |err| {
                if (err == error.NotFound) return self.gone(arena, name);
                self.logger.write(.warn, "rex: jump: select: {t}", .{err});
                select_failed = true;
            }
        }
        self.rex.focusWindow(arena, session, window) catch |err| {
            if (err == error.NotFound) return self.gone(arena, name);
            self.logger.write(.warn, "rex: jump: focus: {t}", .{err});
            const label = self.sessionLabel(arena, session);
            return .{ .jumped = false, .session = session, .message = try std.fmt.allocPrint(arena, "{s}'s tab couldn't be focused. It is in session {s}.", .{ name, label }) };
        };
        const label = self.sessionLabel(arena, session);
        const message = if (select_failed)
            try std.fmt.allocPrint(arena, "Rex didn't switch to it. Turn on Remote Control in Rex's settings to jump straight there. {s}'s tab is now active in session {s}.", .{ name, label })
        else
            try std.fmt.allocPrint(arena, "Rex's app isn't open. {s}'s tab is in session {s}.", .{ name, label });
        return .{ .jumped = false, .session = session, .message = message };
    }

    fn gone(self: *RexJumper, arena: Allocator, name: []const u8) !api.JumpResult {
        _ = self;
        return refuse(try std.fmt.allocPrint(arena, "{s}'s tab is gone.", .{name}));
    }

    /// The session's label, or its id when Rex can't say.
    fn sessionLabel(self: *RexJumper, arena: Allocator, session: []const u8) []const u8 {
        const info = self.rex.sessionInfo(arena, session) catch |err| {
            self.logger.write(.warn, "rex: jump: session info: {t}", .{err});
            return session;
        };
        return info.label;
    }
};

/// The app client showing the session, else the first one.
fn pickClient(clients: []const rex_mod.AppClient, session: []const u8) ?rex_mod.AppClient {
    for (clients) |c| {
        for (c.sessions) |s| if (std.mem.eql(u8, s, session)) return c;
    }
    return if (clients.len > 0) clients[0] else null;
}
