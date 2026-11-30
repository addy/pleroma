//! The hub: the one place commands meet the State. One mutex covers core.handle
//! and the log append, so the log's order is the order commands were applied.
//! Effects are copied out and run by one worker thread, in log order, through
//! the registered sinks, holding no lock.

const std = @import("std");
const rt = @import("../rt.zig");
const core = @import("../core/core.zig");
const event = @import("../core/event.zig");
const model = @import("../core/model.zig");
const state_mod = @import("../core/state.zig");
const routing = @import("../core/routing.zig");
const log = @import("../log.zig");
const hooks = @import("hooks.zig");
const types = @import("../kamea/types.zig");

const Allocator = std.mem.Allocator;
const Log = log.Log;
const Mutex = std.Io.Mutex;
const Condition = std.Io.Condition;

pub const Appender = struct { ctx: ?*anyopaque, appendFn: *const fn (ctx: ?*anyopaque, scratch: Allocator, lines: []const event.Line) anyerror!void };
pub const Clock = struct { ctx: ?*anyopaque, nowFn: *const fn (ctx: ?*anyopaque) i64 };
pub const Sink = struct { ctx: ?*anyopaque, run: *const fn (ctx: ?*anyopaque, hub: *Hub, effect: core.Effect) void };
/// quantum: the Kamea's entropy, handed to core as Ctx.quantum; null turns the Kamea off.
/// Whatever it points at must outlive the hub and stay put.
pub const Options = struct { tick_ms: u32 = 5000, limits: model.Limits = .{}, quantum: ?types.Entropy = null };

pub const Submitted = union(enum) {
    /// A JSON array of the accepted lines, in the caller's arena, and for an
    /// oracle command its reply (core.OracleReply) as a JSON object.
    accepted: struct { events_json: []const u8, oracle_json: ?[]const u8 = null },
    /// Copied into the caller's arena.
    refused: routing.Refusal,
};

/// A command's effects, deep-copied into the job's own arena.
const Job = struct {
    arena: std.heap.ArenaAllocator,
    effects: []core.Effect,
};

pub const Hub = struct {
    gpa: Allocator,
    state: *state_mod.State,
    appender: Appender,
    clock: Clock,
    random: std.Random,
    logger: Log,
    opts: Options,

    /// Guards state, last_ts and memory.
    mutex: Mutex = .init,
    last_ts: i64,
    memory: std.StringHashMapUnmanaged(hooks.Memory) = .empty,

    last_seq: std.atomic.Value(u64),
    fatal: std.atomic.Value(bool) = .init(false),

    sinks: std.ArrayList(Sink) = .empty,

    /// Guards queue, pending and stopping.
    q_mutex: Mutex = .init,
    q_cond: Condition = .init,
    idle_cond: Condition = .init,
    queue: std.ArrayList(*Job) = .empty,
    /// Jobs queued and not yet finished.
    pending: usize = 0,
    stopping: bool = false,
    stop_ticker: std.atomic.Value(bool) = .init(false),

    worker: ?std.Thread = null,
    ticker: ?std.Thread = null,

    /// last_ts: Store.open's diag.last_ts, so time never runs back across restarts.
    pub fn init(gpa: Allocator, state: *state_mod.State, appender: Appender, clock: Clock, random: std.Random, logger: Log, opts: Options, last_ts: i64) Hub {
        return .{
            .gpa = gpa,
            .state = state,
            .appender = appender,
            .clock = clock,
            .random = random,
            .logger = logger,
            .opts = opts,
            .last_ts = last_ts,
            .last_seq = .init(state.nextSeq() - 1),
        };
    }

    /// Call after stop (or when start was never called).
    pub fn deinit(self: *Hub) void {
        var it = self.memory.keyIterator();
        while (it.next()) |k| self.gpa.free(k.*);
        self.memory.deinit(self.gpa);
        for (self.queue.items) |job| self.freeJob(job);
        self.queue.deinit(self.gpa);
        self.sinks.deinit(self.gpa);
    }

    /// Add every sink before start.
    pub fn addSink(self: *Hub, sink: Sink) !void {
        try self.sinks.append(self.gpa, sink);
    }

    pub fn start(self: *Hub) !void {
        self.worker = try std.Thread.spawn(.{}, workerLoop, .{self});
        if (self.opts.tick_ms > 0) self.ticker = try std.Thread.spawn(.{}, tickerLoop, .{self});
    }

    /// Stops the ticker, runs the effects already queued, and joins the threads.
    pub fn stop(self: *Hub) void {
        const io = rt.io();
        self.stop_ticker.store(true, .release);
        if (self.ticker) |t| t.join();
        self.ticker = null;
        self.q_mutex.lockUncancelable(io);
        self.stopping = true;
        self.q_cond.broadcast(io);
        self.q_mutex.unlock(io);
        if (self.worker) |w| w.join();
        self.worker = null;
    }

    /// Runs one command. error.Unavailable once the hub is fatal.
    pub fn submit(self: *Hub, arena: Allocator, caller: routing.Caller, cmd: core.Command) !Submitted {
        if (self.isFatal()) return error.Unavailable;
        const io = rt.io();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.isFatal()) return error.Unavailable;

        var call = std.heap.ArenaAllocator.init(self.gpa);
        defer call.deinit();
        const now = @max(self.clock.nowFn(self.clock.ctx), self.last_ts);
        const result = try core.handle(self.state, call.allocator(), .{ .now_ms = now, .random = self.random, .limits = self.opts.limits, .quantum = self.opts.quantum }, caller, cmd);
        switch (result) {
            .refused => |r| return .{ .refused = .{ .code = r.code, .message = try arena.dupe(u8, r.message) } },
            .accepted => |o| {
                if (o.events.len > 0) {
                    self.appender.appendFn(self.appender.ctx, call.allocator(), o.events) catch |err| {
                        self.fatal.store(true, .release);
                        self.logger.write(.err, "fatal: the event log can't be written: {t}", .{err});
                        return error.Unavailable;
                    };
                    self.last_ts = now;
                    self.last_seq.store(o.events[o.events.len - 1].seq, .release);
                }
                // The command is durable now, so its effects are queued before anything
                // else can fail. If they can't be queued they will never run: fatal.
                if (o.effects.len > 0) self.enqueue(o.effects) catch |err| {
                    self.fatal.store(true, .release);
                    self.logger.write(.err, "fatal: the effects of a logged command can't be queued: {t}", .{err});
                    return error.Unavailable;
                };
                self.forgetConversations(o.events);
                const events_json = try encodeLines(arena, o.events);
                const oracle_json = if (o.oracle) |r| try std.json.Stringify.valueAlloc(arena, r, .{ .emit_null_optional_fields = false }) else null;
                return .{ .accepted = .{ .events_json = events_json, .oracle_json = oracle_json } };
            },
        }
    }

    /// Runs f under the lock. f must copy what it returns into arena.
    /// error.Unavailable once the hub is fatal.
    pub fn query(self: *Hub, comptime R: type, arena: Allocator, ctx: anytype, comptime f: fn (@TypeOf(ctx), Allocator, *const state_mod.State) anyerror!R) !R {
        if (self.isFatal()) return error.Unavailable;
        const io = rt.io();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.isFatal()) return error.Unavailable;
        return f(ctx, arena, self.state);
    }

    /// Decides under the lock, stores the memory, then submits the decision's
    /// commands as the agent (refusals ignored). Returns the output to print.
    /// An unknown agent gets the inert output. error.Unavailable once fatal.
    pub fn hook(self: *Hub, arena: Allocator, agent_id: []const u8, kind: hooks.Kind, ev: hooks.Event, input: std.json.Value) ![]const u8 {
        if (self.isFatal()) return error.Unavailable;
        const io = rt.io();
        const decision = blk: {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            if (self.isFatal()) return error.Unavailable;
            const agent = self.state.get(agent_id) orelse return hooks.inertOutput(kind, ev);
            const mem = self.memory.get(agent.id) orelse hooks.Memory{};
            const d = try hooks.decide(arena, self.state, agent, mem, kind, ev, input);
            const gop = try self.memory.getOrPut(self.gpa, agent.id);
            if (!gop.found_existing) gop.key_ptr.* = try self.gpa.dupe(u8, agent.id);
            gop.value_ptr.* = d.memory;
            // A stop can come from the turn a nudge just followed, so it never counts as taking one.
            gop.value_ptr.hook_count = mem.hook_count + @intFromBool(ev != .stop and d.accepted);
            self.logger.write(.debug, "hook {s} {t} {s}", .{ agent.id, kind, hooks.wireName(kind, ev) });
            if (d.memory.announced_through > mem.announced_through) {
                self.logger.write(.info, "hook {s} {t} {s}: announced mail through {d}", .{ agent.id, kind, hooks.wireName(kind, ev), d.memory.announced_through });
            }
            break :blk d;
        };
        for (decision.commands) |cmd| {
            _ = try self.submit(arena, .{ .agent = agent_id }, cmd);
        }
        return decision.output;
    }

    /// hooks: the agent's hook count now, for nudgeTaken. instruction: an unread pause or sleep
    /// request is among the mail, and no notice has announced it yet.
    pub const Nudge = struct { text: []const u8, newest_seq: u64, hooks: u64, instruction: bool };

    /// The nudge for an agent's unread mail, or null when nothing is unread. Changes nothing.
    /// error.Unavailable once fatal.
    pub fn nudgeText(self: *Hub, arena: Allocator, agent_id: []const u8) !?Nudge {
        if (self.isFatal()) return error.Unavailable;
        const io = rt.io();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const unread = try self.state.unread(arena, agent_id);
        if (unread.len == 0) return null;
        const mem = self.memory.get(agent_id) orelse hooks.Memory{};
        var instruction = false;
        for (unread) |m| instruction = instruction or (m.instruction and m.seq > mem.announced_through);
        return .{ .text = try hooks.mailNotice(arena, self.state, unread), .newest_seq = unread[unread.len - 1].seq, .hooks = mem.hook_count, .instruction = instruction };
    }

    /// True when the agent took a nudge for mail through `through`, typed when its hook count was
    /// hooks_before (Nudge.hooks): no unread mail with seq <= through is left, or an accepted hook
    /// other than stop came since (P6 Task 1). An unknown agent counts as taken. error.Unavailable once fatal.
    pub fn nudgeTaken(self: *Hub, arena: Allocator, agent_id: []const u8, through: u64, hooks_before: u64) !bool {
        if (self.isFatal()) return error.Unavailable;
        const io = rt.io();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.memory.get(agent_id)) |m| {
            if (m.hook_count > hooks_before) return true;
        }
        for (try self.state.unread(arena, agent_id)) |m| {
            if (m.seq <= through) return false;
        }
        return true;
    }

    /// Records seq as announced in the agent's hook memory, so the PostToolUse hook doesn't
    /// repeat a notice the idle nudge typed (P3 call 10). An unknown agent is ignored.
    pub fn markAnnounced(self: *Hub, agent_id: []const u8, through: u64) !void {
        if (self.isFatal()) return error.Unavailable;
        const io = rt.io();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const agent = self.state.get(agent_id) orelse return;
        const gop = try self.memory.getOrPut(self.gpa, agent.id);
        if (!gop.found_existing) {
            gop.key_ptr.* = try self.gpa.dupe(u8, agent.id);
            gop.value_ptr.* = .{};
        }
        gop.value_ptr.announced_through = @max(gop.value_ptr.announced_through, through);
    }

    /// Drops the hook memory of each agent a launch that isn't a resume started: a new
    /// conversation hasn't seen the old one's notices. Call with the lock held; can't fail.
    fn forgetConversations(self: *Hub, lines: []const event.Line) void {
        for (lines) |l| switch (l.ev) {
            .launched => |e| if (e.mode != .@"resume") {
                if (self.memory.fetchRemove(e.agent)) |kv| self.gpa.free(kv.key);
            },
            else => {},
        };
    }

    /// The last appended seq. Lock-free, for event streams.
    pub fn seq(self: *const Hub) u64 {
        return self.last_seq.load(.acquire);
    }

    pub fn isFatal(self: *const Hub) bool {
        return self.fatal.load(.acquire);
    }

    /// Waits until every effect queued so far has run. Needs start.
    pub fn drain(self: *Hub) void {
        const io = rt.io();
        self.q_mutex.lockUncancelable(io);
        defer self.q_mutex.unlock(io);
        while (self.pending > 0) self.idle_cond.waitUncancelable(io, &self.q_mutex);
    }

    // ---- effects --------------------------------------------------------

    /// Called with the state lock held, so jobs are queued in log order.
    fn enqueue(self: *Hub, effects: []const core.Effect) !void {
        const job = try self.gpa.create(Job);
        job.* = .{ .arena = .init(self.gpa), .effects = &.{} };
        errdefer self.freeJob(job);
        const a = job.arena.allocator();
        const copy = try a.alloc(core.Effect, effects.len);
        for (effects, copy) |e, *c| c.* = try dupeEffect(a, e);
        job.effects = copy;

        const io = rt.io();
        self.q_mutex.lockUncancelable(io);
        defer self.q_mutex.unlock(io);
        try self.queue.append(self.gpa, job);
        self.pending += 1;
        self.q_cond.signal(io);
    }

    fn freeJob(self: *Hub, job: *Job) void {
        job.arena.deinit();
        self.gpa.destroy(job);
    }

    fn workerLoop(self: *Hub) void {
        const io = rt.io();
        while (true) {
            self.q_mutex.lockUncancelable(io);
            while (self.queue.items.len == 0 and !self.stopping) self.q_cond.waitUncancelable(io, &self.q_mutex);
            if (self.queue.items.len == 0) {
                self.q_mutex.unlock(io);
                return;
            }
            const job = self.queue.orderedRemove(0);
            self.q_mutex.unlock(io);

            for (job.effects) |e| {
                for (self.sinks.items) |s| s.run(s.ctx, self, e);
            }
            self.freeJob(job);

            self.q_mutex.lockUncancelable(io);
            self.pending -= 1;
            if (self.pending == 0) self.idle_cond.broadcast(io);
            self.q_mutex.unlock(io);
        }
    }

    fn tickerLoop(self: *Hub) void {
        const io = rt.io();
        while (!self.stop_ticker.load(.acquire)) {
            var waited: u32 = 0;
            while (waited < self.opts.tick_ms and !self.stop_ticker.load(.acquire)) : (waited += 10) {
                std.Io.sleep(io, .fromMilliseconds(10), .awake) catch return;
            }
            if (self.stop_ticker.load(.acquire)) return;
            var arena_state = std.heap.ArenaAllocator.init(self.gpa);
            defer arena_state.deinit();
            _ = self.submit(arena_state.allocator(), .system, .tick) catch |err| switch (err) {
                error.Unavailable => return,
                else => self.logger.write(.warn, "tick failed: {t}", .{err}),
            };
        }
    }
};

fn encodeLines(arena: Allocator, lines: []const event.Line) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(arena, '[');
    for (lines, 0..) |l, i| {
        if (i > 0) try out.append(arena, ',');
        try out.appendSlice(arena, try event.encode(arena, l));
    }
    try out.append(arena, ']');
    return out.items;
}

/// Whether T is, or optionally is, a pointer or slice.
fn holdsPointer(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .pointer => true,
        .optional => |o| holdsPointer(o.child),
        else => false,
    };
}

/// Copies every string in an effect into arena. A payload field that is any other
/// pointer, slice or optional pointer would be copied shallowly and dangle once the
/// command's arena is gone, so it is a compile error until this learns to copy it.
fn dupeEffect(arena: Allocator, e: core.Effect) !core.Effect {
    switch (e) {
        inline else => |payload, tag| {
            var copy = payload;
            inline for (@typeInfo(@TypeOf(payload)).@"struct".field_names) |name| {
                const T = @FieldType(@TypeOf(payload), name);
                if (T == []const u8) {
                    @field(copy, name) = try arena.dupe(u8, @field(payload, name));
                } else if (comptime holdsPointer(T)) {
                    @compileError("Effect." ++ @tagName(tag) ++ "." ++ name ++ " is a " ++ @typeName(T) ++ ": teach dupeEffect to copy it");
                }
            }
            return @unionInit(core.Effect, @tagName(tag), copy);
        },
    }
}
