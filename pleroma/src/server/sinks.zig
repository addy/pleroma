//! The sinks P2 registers on the Hub: launch files, Codex files, and the log.
//! P3 and P4 register theirs after these.

const std = @import("std");
const core = @import("../core/core.zig");
const model = @import("../core/model.zig");
const codex = @import("../core/codex.zig");
const state_mod = @import("../core/state.zig");
const log = @import("../log.zig");
const hub_mod = @import("hub.zig");
const store_mod = @import("store.zig");
const clock = @import("clock.zig");
const kamea_view = @import("kamea_view.zig");
const seal = @import("../kamea/seal.zig");

const Allocator = std.mem.Allocator;
const Hub = hub_mod.Hub;
const Sink = hub_mod.Sink;
const State = state_mod.State;
const Store = store_mod.Store;

/// On launch, writes the agent's launch file for pleroma exec.
pub const LaunchFileSink = struct {
    store: *Store,
    log: log.Log,

    pub fn sink(self: *LaunchFileSink) Sink {
        return .{ .ctx = self, .run = run };
    }

    fn run(ctx: ?*anyopaque, hub: *Hub, effect: core.Effect) void {
        const self: *LaunchFileSink = @ptrCast(@alignCast(ctx.?));
        if (effect != .launch) return;
        const l = effect.launch;
        var arena_state = std.heap.ArenaAllocator.init(hub.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const Kinds = struct { role: model.Role, kind: model.AgentKind };
        const k = hub.query(?Kinds, a, l.agent, struct {
            fn get(id: []const u8, _: Allocator, st: *const State) anyerror!?Kinds {
                const ag = st.get(id) orelse return null;
                return .{ .role = ag.role, .kind = ag.kind };
            }
        }.get) catch |err| {
            self.log.write(.err, "launch file for {s}: {t}", .{ l.agent, err });
            return;
        } orelse return;
        self.store.writeLaunch(a, .{ .agent = l.agent, .token = &l.token, .role = k.role, .kind = k.kind }) catch |err| {
            self.log.write(.err, "launch file for {s}: {t}", .{ l.agent, err });
        };
    }
};

/// On refresh_codex, renders an Archon's files, or an Aeon's file plus codex/aeons/index.md (by the
/// role of the id), under the lock and writes them outside it.
pub const CodexSink = struct {
    store: *Store,
    log: log.Log,
    /// null reads the machine's current offset at each render (it can change with DST);
    /// a value is fixed, for tests.
    utc_offset_min: ?i16 = null,

    pub fn sink(self: *CodexSink) Sink {
        return .{ .ctx = self, .run = run };
    }

    fn run(ctx: ?*anyopaque, hub: *Hub, effect: core.Effect) void {
        const self: *CodexSink = @ptrCast(@alignCast(ctx.?));
        if (effect != .refresh_codex) return;
        const archon_id = effect.refresh_codex.archon;
        var arena_state = std.heap.ArenaAllocator.init(hub.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const files = hub.query([]const store_mod.CodexFile, a, .{ archon_id, clock.resolveOffset(self.utc_offset_min) }, struct {
            fn render(q: struct { []const u8, i16 }, ar: Allocator, st: *const State) anyerror![]const store_mod.CodexFile {
                var out: std.ArrayList(store_mod.CodexFile) = .empty;
                const agent = st.get(q[0]) orelse return out.items;
                switch (agent.role) {
                    .archon => {
                        try out.append(ar, .{ .rel_path = try codex.relPath(ar, agent), .bytes = try codex.renderAgent(ar, st, agent.id, q[1]) });
                        for (try st.familiarsOf(ar, agent.id)) |f| {
                            try out.append(ar, .{ .rel_path = try codex.relPath(ar, f), .bytes = try codex.renderAgent(ar, st, f.id, q[1]) });
                        }
                        try out.append(ar, .{ .rel_path = try codex.indexRelPath(ar, agent.id), .bytes = try codex.renderIndex(ar, st, agent.id, q[1]) });
                    },
                    .aeon => {
                        try out.append(ar, .{ .rel_path = try codex.relPath(ar, agent), .bytes = try codex.renderAgent(ar, st, agent.id, q[1]) });
                        try out.append(ar, .{ .rel_path = codex.aeons_index_rel_path, .bytes = try codex.renderAeonIndex(ar, st, q[1]) });
                    },
                    .familiar => {},
                }
                return out.items;
            }
        }.render) catch |err| {
            self.log.write(.err, "codex for {s}: {t}", .{ archon_id, err });
            return;
        };
        if (files.len == 0) return;
        self.store.writeCodex(files) catch |err| self.log.write(.err, "codex for {s}: {t}", .{ archon_id, err });
    }
};

/// On write_seal, renders the retired Archon's Seal of Completion under the lock
/// and writes shared/codex/<archon>/seal.svg and seal.txt outside it. The date
/// is the retire's time, in the zone the Codex sink renders in.
pub const SealSink = struct {
    store: *Store,
    log: log.Log,
    codex: *const CodexSink,

    pub fn sink(self: *SealSink) Sink {
        return .{ .ctx = self, .run = run };
    }

    fn run(ctx: ?*anyopaque, hub: *Hub, effect: core.Effect) void {
        const self: *SealSink = @ptrCast(@alignCast(ctx.?));
        if (effect != .write_seal) return;
        const e = effect.write_seal;
        var arena_state = std.heap.ArenaAllocator.init(hub.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const Q = struct { archon: []const u8, summary: []const u8, offset: i16 };
        const files = hub.query([]const store_mod.CodexFile, a, Q{ .archon = e.archon, .summary = e.summary, .offset = clock.resolveOffset(self.codex.utc_offset_min) }, struct {
            fn render(q: Q, ar: Allocator, st: *const State) anyerror![]const store_mod.CodexFile {
                const archon = st.get(q.archon) orelse return &.{};
                const date = try ar.dupe(u8, codex.formatTime(try ar.create([16]u8), archon.state_since_ms, q.offset));
                const input = try kamea_view.sealInput(ar, st, archon.id, if (q.summary.len == 0) null else q.summary, date) orelse return &.{};
                const out = try ar.alloc(store_mod.CodexFile, 2);
                out[0] = .{ .rel_path = try std.fmt.allocPrint(ar, "codex/{s}/seal.svg", .{archon.id}), .bytes = try seal.renderSvg(ar, input) };
                out[1] = .{ .rel_path = try std.fmt.allocPrint(ar, "codex/{s}/seal.txt", .{archon.id}), .bytes = try seal.renderAscii(ar, input) };
                return out;
            }
        }.render) catch |err| {
            self.log.write(.err, "seal for {s}: {t}", .{ e.archon, err });
            return;
        };
        if (files.len == 0) return;
        self.store.writeCodex(files) catch |err| self.log.write(.err, "seal for {s}: {t}", .{ e.archon, err });
    }
};

/// Logs every effect at debug level. Tokens are never written.
pub const LogSink = struct {
    log: log.Log,

    pub fn sink(self: *LogSink) Sink {
        return .{ .ctx = self, .run = run };
    }

    fn run(ctx: ?*anyopaque, hub: *Hub, effect: core.Effect) void {
        _ = hub;
        const self: *LogSink = @ptrCast(@alignCast(ctx.?));
        const who = switch (effect) {
            .create_session => |e| e.archon,
            .close_session => |e| e.archon,
            .refresh_codex => |e| e.archon,
            .write_seal => |e| e.archon,
            .launch => |e| e.agent,
            .set_title => |e| e.agent,
            .close_tab => |e| e.agent,
            .type_line => |e| e.agent,
            .notify_mail => |e| e.agent,
            .run_verify => |e| e.agent,
            .cancel_verify => |e| e.agent,
            .write_packet => |e| e.agent,
            .run_approval => |e| return self.log.write(.debug, "effect {t} {d}", .{ effect, e.request }),
        };
        self.log.write(.debug, "effect {t} {s}", .{ effect, who });
    }
};
