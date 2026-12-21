//! The HTTP API: authentication, the Host and Origin checks, routes onto the
//! Hub, and refusal-to-status mapping. Every route is in the plan's
//! "Reference: the HTTP API".

const std = @import("std");
const rt = @import("../rt.zig");
const abraxas = @import("../abraxas.zig");
const abraxas_mcp = @import("abraxas_mcp.zig");
const config = @import("../config.zig");
const http = @import("../net/http.zig");
const core = @import("../core/core.zig");
const model = @import("../core/model.zig");
const identity = @import("../core/identity.zig");
const routing = @import("../core/routing.zig");
const state_mod = @import("../core/state.zig");
const codex = @import("../core/codex.zig");
const log = @import("../log.zig");
const hub_mod = @import("hub.zig");
const hooks = @import("hooks.zig");
const clock = @import("clock.zig");
const kamea_view = @import("kamea_view.zig");
const billing_mod = @import("../billing/module.zig");
const money = @import("../billing/money.zig");
const stream = @import("../billing/stream.zig");

const Allocator = std.mem.Allocator;
const Hub = hub_mod.Hub;
const State = state_mod.State;
const Agent = state_mod.Agent;
const Stringify = std.json.Stringify;

pub const JumpTarget = union(enum) { ask: u64, agent: []const u8 };
pub const JumpResult = struct { jumped: bool, session: ?[]const u8, message: []const u8 };
/// P3 supplies jumpFn; the default answers jumped:false, "Rex isn't connected yet."
pub const Jumper = struct { ctx: ?*anyopaque = null, jumpFn: ?*const fn (ctx: ?*anyopaque, arena: Allocator, hub: *Hub, target: JumpTarget) anyerror!JumpResult = null };

/// Runs in /v1/command after the body parses and before hub.submit. A refusal goes out like
/// core's; the hook may rewrite cmd in place. The default does nothing.
pub const Preflight = struct {
    ctx: ?*anyopaque = null,
    checkFn: ?*const fn (ctx: ?*anyopaque, arena: Allocator, hub: *Hub, caller: routing.Caller, cmd: *core.Command) anyerror!?routing.Refusal = null,
};

const max_ui_tickets = 16;
const max_static_bytes = 16 * 1024 * 1024;

const UiTicket = struct {
    token: [identity.token_len]u8 = @splat(0),
    expires_ms: i64 = 0,
    used: bool = true,
};

pub const Api = struct {
    hub: *Hub,
    admin_hash: identity.TokenHash,
    /// Optional dedicated Abraxas token hash; null when Abraxas is disabled.
    abraxas_mutex: std.Io.Mutex = .init,
    abraxas_hash: ?identity.TokenHash = null,
    /// For the Host check; set after listen.
    port: u16,
    log: log.Log,
    /// null reads the machine's current offset at each render; a value is fixed (tests).
    utc_offset_min: ?i16 = null,
    version: []const u8,
    pid: u32,
    keepalive_ms: u32 = 10_000,
    jumper: Jumper = .{},
    preflight: Preflight = .{},
    /// Data directory holding optional `config.json` (used by `/v1/harnesses` and `/v1/state`).
    data_dir: ?[]const u8 = null,
    /// Optional environment override for PATH/config resolution (defaults to `rt.env()`).
    env: ?*const std.process.Environ.Map = null,
    /// Opt-in static web UI directory served at `/ui/` when non-null.
    web_dir: ?[]const u8 = null,
    /// Opt-in exact browser origins allowed for CORS.
    allow_origins: []const []const u8 = &.{},
    /// Random hex session cookie token (initialized when `web_dir != null`).
    ui_session_token: [identity.token_len]u8 = @splat(0),
    ui_session_ready: std.atomic.Value(bool) = .init(false),
    /// Single-use UI bootstrap tickets (30 s TTL, ring buffer of 16).
    ui_tickets_mutex: std.Io.Mutex = .init,
    ui_tickets: [max_ui_tickets]UiTicket = @splat(.{}),
    ui_ticket_next: usize = 0,
    ui_ticket_ttl_ms: i64 = 30_000,
    /// The API billing module. null means it isn't wired (tests that don't ask for it): every
    /// billing route then answers as if it were off.
    billing: ?*billing_mod.Module = null,
    /// Set by POST /v1/shutdown; serve's main loop watches it.
    shutdown_requested: std.atomic.Value(bool) = .init(false),

    pub fn register(self: *Api, server: *http.Server) !void {
        const routes = .{
            .{ .GET, "/v1/health", health },
            .{ .GET, "/v1/whoami", whoami },
            .{ .POST, "/v1/command", command },
            .{ .POST, "/v1/inbox", inbox },
            .{ .GET, "/v1/asks", asks },
            .{ .GET, "/v1/approvals", approvalsRoute },
            .{ .GET, "/v1/codex", codexRoute },
            .{ .GET, "/v1/state", stateView },
            .{ .GET, "/v1/events", events },
            .{ .POST, "/v1/exited", exited },
            .{ .POST, "/v1/hook", hook },
            .{ .POST, "/v1/jump", jump },
            .{ .GET, "/v1/harnesses", getHarnesses },
            .{ .POST, "/v1/harnesses", postHarnesses },
            .{ .POST, "/v1/ui-ticket", uiTicket },
            .{ .POST, "/v1/ui-session", uiSession },
            .{ .POST, "/v1/shutdown", shutdown },
            .{ .POST, "/v1/billing/report", billingReport },
            .{ .GET, "/v1/billing", billingGet },
            .{ .POST, "/v1/billing/reload", billingReload },
            .{ .POST, "/v1/abraxas/reload", abraxasReload },
            .{ .POST, "/v1/mcp", abraxasMcpRoute },
        };
        inline for (routes) |r| try server.route(r[0], r[1], wrap(r[2]), self);
        try server.routePrefix(.GET, kamea_prefix, wrap(kamea), self);
        if (self.allow_origins.len > 0) {
            try server.routeSubtree(.OPTIONS, "/", optionsPreflight, self);
        }
        if (self.web_dir != null) {
            _ = try self.ensureUiSessionToken();
            try server.route(.GET, "/", uiRootRedirect, self);
            try server.route(.GET, "/ui", uiStatic, self);
            try server.routeSubtree(.GET, "/ui/", uiStatic, self);
        }
    }

    pub fn currentAbraxasHash(self: *Api) ?identity.TokenHash {
        const io = rt.io();
        self.abraxas_mutex.lockUncancelable(io);
        defer self.abraxas_mutex.unlock(io);
        return self.abraxas_hash;
    }

    pub fn setAbraxasHash(self: *Api, h: ?identity.TokenHash) void {
        const io = rt.io();
        self.abraxas_mutex.lockUncancelable(io);
        defer self.abraxas_mutex.unlock(io);
        self.abraxas_hash = h;
    }

    pub fn reloadAbraxas(self: *Api) bool {
        const next: ?identity.TokenHash = if (self.data_dir) |d| abraxas.loadHash(rt.io(), d) else null;
        self.setAbraxasHash(next);
        return next != null;
    }

    pub fn renderStateJson(self: *Api, arena: Allocator) ![]const u8 {
        const cfg: config.Config = if (self.data_dir) |d| config.loadBestEffort(arena, rt.io(), d) else .{};
        const clk = self.hub.clock;
        const now = clk.nowFn(clk.ctx);
        const bill: ?billing_mod.View = if (self.billing) |m| blk: {
            const v = try m.view(arena, now);
            break :blk if (v.enabled) v else null;
        } else null;
        const abraxas_on = self.currentAbraxasHash() != null;
        const Q = struct { cfg: config.Config, bill: ?billing_mod.View, abraxas_on: bool };
        return self.hub.query([]const u8, arena, Q{ .cfg = cfg, .bill = bill, .abraxas_on = abraxas_on }, struct {
            fn run(q: Q, a: Allocator, st: *const State) anyerror![]const u8 {
                return boundedView(a, st, q.cfg, q.bill, q.abraxas_on);
            }
        }.run);
    }

    pub fn renderAsksJson(self: *Api, arena: Allocator) ![]const u8 {
        return self.hub.query([]const u8, arena, {}, struct {
            fn run(_: void, a: Allocator, st: *const State) anyerror![]const u8 {
                return Stringify.valueAlloc(a, .{ .ok = true, .asks = try askViews(a, st) }, .{});
            }
        }.run);
    }

    pub fn renderApprovalsJson(self: *Api, arena: Allocator) ![]const u8 {
        return self.hub.query([]const u8, arena, {}, struct {
            fn run(_: void, a: Allocator, st: *const State) anyerror![]const u8 {
                return Stringify.valueAlloc(a, .{ .ok = true, .requests = try requestViews(a, st, try listedRequests(a, st.requests.items)) }, .{});
            }
        }.run);
    }

    fn ensureUiSessionToken(self: *Api) ![identity.token_len]u8 {
        if (self.ui_session_ready.load(.acquire)) return self.ui_session_token;
        const io = rt.io();
        self.ui_tickets_mutex.lockUncancelable(io);
        defer self.ui_tickets_mutex.unlock(io);
        if (!self.ui_session_ready.load(.acquire)) {
            self.ui_session_token = try mintSecureToken(io);
            self.ui_session_ready.store(true, .release);
        }
        return self.ui_session_token;
    }

    fn mintUiTicket(self: *Api) ![identity.token_len]u8 {
        const io = rt.io();
        const tok = try mintSecureToken(io);
        _ = try self.ensureUiSessionToken();
        self.ui_tickets_mutex.lockUncancelable(io);
        defer self.ui_tickets_mutex.unlock(io);
        self.ui_tickets[self.ui_ticket_next] = .{
            .token = tok,
            .expires_ms = clock.nowMs() + self.ui_ticket_ttl_ms,
            .used = false,
        };
        self.ui_ticket_next = (self.ui_ticket_next + 1) % max_ui_tickets;
        return tok;
    }

    fn consumeUiTicket(self: *Api, candidate: []const u8) bool {
        if (candidate.len != identity.token_len) return false;
        const io = rt.io();
        const now = clock.nowMs();
        self.ui_tickets_mutex.lockUncancelable(io);
        defer self.ui_tickets_mutex.unlock(io);
        for (&self.ui_tickets) |*slot| {
            if (slot.used) continue;
            if (now > slot.expires_ms) {
                slot.used = true;
                std.crypto.secureZero(u8, &slot.token);
                continue;
            }
            if (std.crypto.timing_safe.eql([identity.token_len]u8, slot.token, candidate[0..identity.token_len].*)) {
                slot.used = true;
                std.crypto.secureZero(u8, &slot.token);
                return true;
            }
        }
        return false;
    }
};

fn mintSecureToken(io: std.Io) ![identity.token_len]u8 {
    var seed: [std.Random.DefaultCsprng.secret_seed_length]u8 = undefined;
    try io.randomSecure(&seed);
    var prng = std.Random.DefaultCsprng.init(seed);
    std.crypto.secureZero(u8, &seed);
    return identity.mint(prng.random());
}

pub fn statusFor(code: routing.Code) u16 {
    return switch (code) {
        .unauthorized => 401,
        .forbidden => 403,
        .no_such_agent => 404,
        .bad_input => 400,
        .bad_route => 422,
        .bad_state, .conflict => 409,
        .limit => 429,
    };
}

/// Who a request comes from, after the checks.
const Who = union(enum) {
    anyone,
    user,
    abraxas,
    agent: []const u8,
};

const Ctx = struct { api: *Api, arena: Allocator, req: *const http.Request, res: *http.Response, who: Who, cors_headers: []const u8 = "" };
const RouteFn = fn (c: *Ctx) anyerror!void;

/// Runs the Host and Origin checks, the fatal check and authentication, then the route.
fn wrap(comptime f: RouteFn) http.Handler {
    return struct {
        fn handle(ctx: ?*anyopaque, arena: Allocator, req: *const http.Request, res: *http.Response) anyerror!void {
            const self: *Api = @ptrCast(@alignCast(ctx.?));
            if (!hostAllowed(self, req)) {
                return fail(res, arena, .forbidden, "Requests from browsers aren't accepted.");
            }
            const cors_headers: []const u8 = switch (checkOrigin(self, req)) {
                .denied => return fail(res, arena, .forbidden, "Requests from browsers aren't accepted."),
                .ok_no_cors => "",
                .ok_cors => |origin| try std.fmt.allocPrint(arena, "Access-Control-Allow-Origin: {s}\r\nVary: Origin\r\n", .{origin}),
            };
            var c: Ctx = .{ .api = self, .arena = arena, .req = req, .res = res, .who = .anyone, .cors_headers = cors_headers };
            if (f == health) return f(&c);
            if (self.hub.isFatal()) return unavailableWithHeaders(res, cors_headers);
            // A Familiar that called done mid-turn still reports that turn's cost.
            c.who = authenticate(self, arena, req, res, cors_headers, f == exited or f == billingReport) catch |err| switch (err) {
                error.Unavailable => return unavailableWithHeaders(res, cors_headers),
                else => |e| return e,
            } orelse return; // authenticate wrote the 401
            f(&c) catch |err| switch (err) {
                error.Unavailable => return unavailableWithHeaders(res, cors_headers),
                else => |e| return e,
            };
        }
    }.handle;
}

// ---- checks ----------------------------------------------------------------

const OriginCheck = union(enum) {
    ok_no_cors,
    ok_cors: []const u8,
    denied,
};

fn checkOrigin(self: *Api, req: *const http.Request) OriginCheck {
    var count: usize = 0;
    var value: []const u8 = "";
    if (std.mem.find(u8, req.head, "\r\n") != null) {
        var it = std.http.HeaderIterator.init(req.head);
        while (it.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "origin")) {
                count += 1;
                value = h.value;
            }
        }
    }
    if (count == 0) return .ok_no_cors;
    if (count > 1) return .denied;
    if (std.mem.findAny(u8, value, "\r\n") != null) return .denied;

    for (self.allow_origins) |allowed| {
        if (std.ascii.eqlIgnoreCase(allowed, value)) return .{ .ok_cors = value };
    }
    if (self.web_dir != null) {
        var buf: [48]u8 = undefined;
        for ([_][]const u8{ "127.0.0.1", "localhost" }) |name| {
            const want = std.fmt.bufPrint(&buf, "http://{s}:{d}", .{ name, self.port }) catch continue;
            if (std.ascii.eqlIgnoreCase(value, want)) return .ok_no_cors;
        }
    }
    return .denied;
}

fn hostAllowed(self: *Api, req: *const http.Request) bool {
    var count: usize = 0;
    var value: []const u8 = "";
    var it = std.http.HeaderIterator.init(req.head);
    while (it.next()) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "host")) {
            count += 1;
            value = h.value;
        }
    }
    if (count != 1) return false;
    var buf: [32]u8 = undefined;
    for ([_][]const u8{ "127.0.0.1", "localhost" }) |name| {
        const want = std.fmt.bufPrint(&buf, "{s}:{d}", .{ name, self.port }) catch return false;
        if (std.ascii.eqlIgnoreCase(value, want)) return true;
    }
    return false;
}

fn cookieValue(req: *const http.Request, name: []const u8) ?[]const u8 {
    if (std.mem.find(u8, req.head, "\r\n") == null) return null;
    var it = std.http.HeaderIterator.init(req.head);
    while (it.next()) |h| {
        if (!std.ascii.eqlIgnoreCase(h.name, "cookie")) continue;
        var pairs = std.mem.splitScalar(u8, h.value, ';');
        while (pairs.next()) |pair| {
            const trimmed = std.mem.trim(u8, pair, " \t");
            const eq = std.mem.findScalar(u8, trimmed, '=') orelse continue;
            const k = std.mem.trim(u8, trimmed[0..eq], " \t");
            if (std.mem.eql(u8, k, name)) {
                return std.mem.trim(u8, trimmed[eq + 1 ..], " \t");
            }
        }
    }
    return null;
}

fn hasBearerAuth(req: *const http.Request) bool {
    const auth = req.header("authorization") orelse return false;
    return std.mem.startsWith(u8, auth, "Bearer ");
}

/// The caller, or null after writing a 401. For exited, a finished agent's
/// current token still counts.
fn authenticate(self: *Api, arena: Allocator, req: *const http.Request, res: *http.Response, cors_headers: []const u8, allow_final: bool) !?Who {
    const auth_opt = req.header("authorization");
    if (auth_opt == null) {
        if (self.web_dir != null and self.ui_session_ready.load(.acquire)) {
            if (cookieValue(req, "pleroma_session")) |tok| {
                if (tok.len == identity.token_len and std.crypto.timing_safe.eql([identity.token_len]u8, self.ui_session_token, tok[0..identity.token_len].*)) {
                    return .user;
                }
            }
        }
        return denyWithHeaders(res, arena, cors_headers, "Missing token.");
    }
    const auth = auth_opt.?;
    const token = if (std.mem.startsWith(u8, auth, "Bearer ")) auth["Bearer ".len..] else return denyWithHeaders(res, arena, cors_headers, "Missing token.");
    const agent_id = req.header("x-pleroma-agent");
    const abraxas_h = self.currentAbraxasHash();
    const Q = struct { admin: identity.TokenHash, abraxas: ?identity.TokenHash, agent_id: ?[]const u8, token: []const u8, allow_final: bool };
    const R = union(enum) { ok: Who, denied: []const u8 };
    const r = try self.hub.query(R, arena, Q{ .admin = self.admin_hash, .abraxas = abraxas_h, .agent_id = agent_id, .token = token, .allow_final = allow_final }, struct {
        fn run(q: Q, a: Allocator, st: *const State) anyerror!R {
            if (routing.authenticateWithAbraxas(st, q.admin, q.abraxas, q.agent_id, q.token)) |caller| return switch (caller) {
                .user => .{ .ok = .user },
                .abraxas => .{ .ok = .abraxas },
                .agent => |id| .{ .ok = .{ .agent = try a.dupe(u8, id) } },
                .system => unreachable,
            };
            const id = q.agent_id orelse return .{ .denied = "Unknown agent or wrong token." };
            const agent = st.get(id) orelse return .{ .denied = "Unknown agent or wrong token." };
            const own = if (agent.token_hash) |h| identity.matches(h, q.token) else false;
            if (own and q.allow_final) return .{ .ok = .{ .agent = try a.dupe(u8, agent.id) } };
            if (own and model.isFinal(agent.state)) {
                return .{ .denied = try std.fmt.allocPrint(a, "{s} is {s}; its token no longer works.", .{ agent.name, model.stateWord(agent.state) }) };
            }
            return .{ .denied = "Unknown agent or wrong token." };
        }
    }.run);
    return switch (r) {
        .ok => |w| w,
        .denied => |msg| denyWithHeaders(res, arena, cors_headers, msg),
    };
}

fn denyWithHeaders(res: *http.Response, arena: Allocator, cors_headers: []const u8, msg: []const u8) !?Who {
    try failWithHeaders(res, arena, cors_headers, .unauthorized, msg);
    return null;
}

// ---- routes ------------------------------------------------------------------

fn health(c: *Ctx) anyerror!void {
    try reply(c, .{ .ok = true, .version = c.api.version, .pid = c.api.pid });
}

fn whoami(c: *Ctx) anyerror!void {
    switch (c.who) {
        .user => try reply(c, .{ .ok = true, .caller = "user" }),
        .abraxas => try reply(c, .{ .ok = true, .caller = "abraxas", .role = "abraxas" }),
        .agent => |id| {
            markAeonReviewTaken(c, id);
            // Read before the query: the module calls the hub.
            const bill: ?money.Budget = if (c.api.billing) |m| (if (m.enabled()) m.budget(nowMs(c)) else null) else null;
            const Q = struct { id: []const u8, bill: ?money.Budget };
            const body = try c.api.hub.query([]const u8, c.arena, Q{ .id = id, .bill = bill }, struct {
                fn run(q: Q, a: Allocator, st: *const State) anyerror![]const u8 {
                    const ag = st.get(q.id).?;
                    const owner = if (ag.ownerArchon()) |oid| st.get(oid) else null;
                    const Me = struct {
                        id: []const u8,
                        role: @FieldType(Agent, "role"),
                        name: []const u8,
                        archon: @FieldType(Agent, "archon"),
                        archon_name: ?[]const u8,
                        goal: @FieldType(Agent, "goal"),
                        kind: @FieldType(Agent, "kind"),
                        state: @FieldType(Agent, "state"),
                        /// Only with the module on.
                        billing: ?model.Billing = null,
                        pub fn jsonStringify(self: @This(), jw: anytype) !void {
                            return writeOmittingNull(self, jw, &.{"billing"});
                        }
                    };
                    const ApiLine = struct { month_name: []const u8, spent_usd: f64, budget_usd: f64 };
                    const Reply = struct {
                        ok: bool = true,
                        caller: []const u8 = "agent",
                        agent: Me,
                        /// Only for an Archon, with the module on.
                        api: ?ApiLine = null,
                        pub fn jsonStringify(self: @This(), jw: anytype) !void {
                            return writeOmittingNull(self, jw, &.{"api"});
                        }
                    };
                    return Stringify.valueAlloc(a, Reply{
                        .agent = .{
                            .id = ag.id,
                            .role = ag.role,
                            .name = ag.name,
                            .archon = ag.archon,
                            .archon_name = if (owner) |o| o.name else null,
                            .goal = if (owner) |o| o.goal else null,
                            .kind = ag.kind,
                            .state = ag.state,
                            .billing = if (q.bill != null) ag.billing else null,
                        },
                        .api = if (q.bill) |b| if (ag.role == .archon) .{
                            .month_name = money.monthName(b.at.month),
                            .spent_usd = usdOf(b.spent_musd),
                            .budget_usd = usdOf(b.budget_musd),
                        } else null else null,
                    }, .{});
                }
            }.run);
            try sendJson(c, 200, body);
        },
        .anyone => unreachable,
    }
}

fn parseCommandBody(arena: Allocator, raw: []const u8, default_agent: []const u8, default_familiar: []const u8) !core.Command {
    const Body = struct { command: core.Command };
    // Fast path when neither summon nor spawn is present (most commands).
    const maybe_summon_or_spawn = std.mem.find(u8, raw, "\"summon\"") != null or std.mem.find(u8, raw, "\"spawn\"") != null;
    if (!maybe_summon_or_spawn) {
        const parsed = try std.json.parseFromSliceLeaky(Body, arena, raw, .{ .allocate = .alloc_always });
        return parsed.command;
    }

    // Normalize summon/spawn: apply default_agent / default_familiar when `agent` is omitted,
    // and rewrite custom harness slugs (e.g. "agy", "proteus", "copilot") to agent="custom", harness="<slug>".
    var val = std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{ .allocate = .alloc_always }) catch {
        const parsed = try std.json.parseFromSliceLeaky(Body, arena, raw, .{ .allocate = .alloc_always });
        return parsed.command;
    };
    if (val != .object) {
        const parsed = try std.json.parseFromSliceLeaky(Body, arena, raw, .{ .allocate = .alloc_always });
        return parsed.command;
    }
    const cmd_ptr = val.object.getPtr("command") orelse {
        const parsed = try std.json.parseFromSliceLeaky(Body, arena, raw, .{ .allocate = .alloc_always });
        return parsed.command;
    };
    if (cmd_ptr.* != .object) {
        const parsed = try std.json.parseFromSliceLeaky(Body, arena, raw, .{ .allocate = .alloc_always });
        return parsed.command;
    }
    var rewritten = false;
    inline for (.{ .{ "summon", default_agent }, .{ "spawn", default_familiar } }) |pair| {
        const op = pair[0];
        const fallback = pair[1];
        if (cmd_ptr.object.getPtr(op)) |op_ptr| {
            if (op_ptr.* == .object) {
                const ag_opt = op_ptr.object.get("agent");
                if (ag_opt == null or ag_opt.? == .null) {
                    if (std.mem.eql(u8, fallback, "claude")) {
                        if (std.mem.eql(u8, op, "spawn")) {
                            try op_ptr.object.put(arena, "agent", .{ .string = "claude" });
                            rewritten = true;
                        }
                    } else {
                        try op_ptr.object.put(arena, "agent", .{ .string = "custom" });
                        if (op_ptr.object.get("harness") == null or op_ptr.object.get("harness").? == .null) {
                            try op_ptr.object.put(arena, "harness", .{ .string = fallback });
                        }
                        rewritten = true;
                    }
                } else if (ag_opt.? == .string) {
                    const slug = ag_opt.?.string;
                    if (!std.mem.eql(u8, slug, "claude") and !std.mem.eql(u8, slug, "custom")) {
                        try op_ptr.object.put(arena, "agent", .{ .string = "custom" });
                        if (op_ptr.object.get("harness") == null or op_ptr.object.get("harness").? == .null) {
                            try op_ptr.object.put(arena, "harness", .{ .string = slug });
                        }
                        rewritten = true;
                    }
                }
            }
        }
    }
    const src = if (rewritten) try Stringify.valueAlloc(arena, val, .{}) else raw;
    const parsed = try std.json.parseFromSliceLeaky(Body, arena, src, .{ .allocate = .alloc_always });
    return parsed.command;
}

fn command(c: *Ctx) anyerror!void {
    const env = c.api.env orelse rt.env();
    const cfg: config.Config = if (c.api.data_dir) |d| config.loadBestEffort(c.arena, rt.io(), d) else .{};
    const default_agent = config.resolveDefaultAgent(env, cfg);
    const default_familiar = config.resolveDefaultFamiliar(env, cfg);
    var cmd = parseCommandBody(c.arena, c.req.body, default_agent, default_familiar) catch |err| {
        return fail(c.res, c.arena, .bad_input, try std.fmt.allocPrint(c.arena, "Malformed command: {t}.", .{err}));
    };
    const caller = callerOf(c.who);
    if (cmd == .approval_request) {
        // Preflight fills these in: a caller's never reach it, or core.
        core.clearPreflightOwned(&cmd.approval_request);
        if (c.api.preflight.checkFn == null) return fail(c.res, c.arena, .bad_state, "Approvals needs Pleroma's agents on.");
    }
    if (cmd == .send and cmd.send.to.len == 0) {
        if (cmd.send.reply_to) |seq| {
            const me: []const u8 = switch (c.who) {
                .agent => |id| id,
                .abraxas => model.abraxas_sender,
                else => "",
            };
            const R = union(enum) { to: []const u8, refused: []const u8 };
            const r = try c.api.hub.query(R, c.arena, .{ seq, me }, struct {
                fn run(q: struct { u64, []const u8 }, a: Allocator, st: *const State) anyerror!R {
                    const m = st.mailBySeq(q[0]) orelse return .{ .refused = try std.fmt.allocPrint(a, "No mail {d}.", .{q[0]}) };
                    if (!std.mem.eql(u8, m.to, q[1])) return .{ .refused = try std.fmt.allocPrint(a, "Mail {d} isn't addressed to you.", .{q[0]}) };
                    if (std.mem.eql(u8, m.from, model.system_sender)) return .{ .refused = "Mail from pleroma can't be replied to." };
                    return .{ .to = try a.dupe(u8, m.from) };
                }
            }.run);
            switch (r) {
                .to => |to| cmd.send.to = to,
                .refused => |msg| return fail(c.res, c.arena, .bad_input, msg),
            }
        }
    }
    if (c.api.preflight.checkFn) |check| {
        if (try check(c.api.preflight.ctx, c.arena, c.api.hub, caller, &cmd)) |r| return fail(c.res, c.arena, r.code, r.message);
    }
    switch (try c.api.hub.submit(c.arena, caller, cmd)) {
        .refused => |r| return fail(c.res, c.arena, r.code, r.message),
        .accepted => |acc| {
            const names = try namesFor(c, acc.events_json);
            var out: std.ArrayList(u8) = .empty;
            try out.appendSlice(c.arena, "{\"ok\":true,\"events\":");
            try out.appendSlice(c.arena, acc.events_json);
            try out.appendSlice(c.arena, ",\"names\":");
            try out.appendSlice(c.arena, names);
            if (acc.oracle_json) |reading| {
                try out.appendSlice(c.arena, ",\"oracle\":");
                try out.appendSlice(c.arena, reading);
            }
            try out.append(c.arena, '}');
            try sendJson(c, 200, out.items);
        },
    }
}

fn inbox(c: *Ctx) anyerror!void {
    const id = switch (c.who) {
        .agent => |id| id,
        .abraxas => model.abraxas_sender,
        else => return fail(c.res, c.arena, .forbidden, "Only agents and Abraxas have an inbox."),
    };
    const Body = struct { peek: bool = false };
    const body: Body = if (std.mem.trim(u8, c.req.body, " \t\r\n").len == 0) .{} else std.json.parseFromSliceLeaky(Body, c.arena, c.req.body, .{}) catch {
        return fail(c.res, c.arena, .bad_input, "Malformed inbox request.");
    };
    const Mail = struct { seq: u64, ts: i64, from: []const u8, from_name: []const u8, text: []const u8, reply_to: ?u64 };
    const mail = try c.api.hub.query([]const Mail, c.arena, id, struct {
        fn run(agent_id: []const u8, a: Allocator, st: *const State) anyerror![]const Mail {
            const unread = try st.unread(a, agent_id);
            const out = try a.alloc(Mail, unread.len);
            for (unread, out) |m, *o| o.* = .{
                .seq = m.seq,
                .ts = m.ts,
                .from = try a.dupe(u8, m.from),
                .from_name = try a.dupe(u8, displayName(st, m.from)),
                .text = try a.dupe(u8, m.text),
                .reply_to = m.reply_to,
            };
            return out;
        }
    }.run);
    if (!body.peek and mail.len > 0) {
        _ = try c.api.hub.submit(c.arena, callerOf(c.who), .{ .mark_read = .{ .through = mail[mail.len - 1].seq } });
    }
    try reply(c, .{ .ok = true, .mail = mail });
}

fn asks(c: *Ctx) anyerror!void {
    if (c.who != .user and c.who != .abraxas) return fail(c.res, c.arena, .forbidden, "Only the user or Abraxas reads the ask queue.");
    const body = try c.api.renderAsksJson(c.arena);
    try sendJson(c, 200, body);
}

/// GET /v1/approvals: the open requests and the newest 50 closed ones, oldest first, for the user;
/// for an agent, its Archon's. Only an open request carries its display text.
fn approvalsRoute(c: *Ctx) anyerror!void {
    const body = try c.api.hub.query([]const u8, c.arena, c.who, struct {
        fn run(who: Who, a: Allocator, st: *const State) anyerror![]const u8 {
            const list: []const *const state_mod.Request = switch (who) {
                .agent => |id| blk: {
                    const ag = st.get(id).?;
                    break :blk try st.requestsOf(a, ag.ownerArchon() orelse ag.id);
                },
                else => st.requests.items,
            };
            return Stringify.valueAlloc(a, .{ .ok = true, .requests = try requestViews(a, st, try listedRequests(a, list)) }, .{});
        }
    }.run);
    try sendJson(c, 200, body);
}

fn codexRoute(c: *Ctx) anyerror!void {
    if (c.who == .agent) markAeonReviewTaken(c, c.who.agent);
    const last_param = try queryParam(c.arena, c.req.query, "last");
    const last: usize = if (last_param) |s| std.fmt.parseInt(usize, s, 10) catch return fail(c.res, c.arena, .bad_input, "last must be a number.") else 20;
    const archon_param = try queryParam(c.arena, c.req.query, "archon");
    if ((c.who == .user or c.who == .abraxas) and archon_param == null) return fail(c.res, c.arena, .bad_input, "archon is required.");
    const Q = struct { who: Who, archon: ?[]const u8, last: usize, offset: i16 };
    const R = union(enum) { markdown: []const u8, refused: routing.Refusal };
    const r = try c.api.hub.query(R, c.arena, Q{ .who = c.who, .archon = archon_param, .last = last, .offset = clock.resolveOffset(c.api.utc_offset_min) }, struct {
        fn run(q: Q, a: Allocator, st: *const State) anyerror!R {
            const archon_id = switch (q.who) {
                .agent => |id| blk: {
                    const ag = st.get(id).?;
                    break :blk ag.ownerArchon() orelse ag.id;
                },
                else => switch (try routing.resolveArchon(a, st, q.archon.?)) {
                    .agent => |ag| ag.id,
                    .refused => |ref| return .{ .refused = ref },
                },
            };
            return .{ .markdown = try codex.renderTail(a, st, archon_id, q.last, q.offset) };
        }
    }.run);
    switch (r) {
        .markdown => |md| try reply(c, .{ .ok = true, .markdown = md }),
        .refused => |ref| try fail(c.res, c.arena, ref.code, ref.message),
    }
}

fn stateView(c: *Ctx) anyerror!void {
    if (c.who != .user and c.who != .abraxas) return fail(c.res, c.arena, .forbidden, "Only the user or Abraxas reads the whole state.");
    const body = try c.api.renderStateJson(c.arena);
    try sendJson(c, 200, body);
}

fn events(c: *Ctx) anyerror!void {
    if (c.who != .user and c.who != .abraxas) return failCtx(c, .forbidden, "Only the user or Abraxas follows the event stream.");
    var last: u64 = 0;
    // With no since, the first frame goes out at once, even on an empty log.
    var send_now = true;
    if (try queryParam(c.arena, c.req.query, "since")) |s| {
        last = std.fmt.parseInt(u64, s, 10) catch return failCtx(c, .bad_input, "since must be a number.");
        send_now = false;
    }
    const io = rt.io();
    const sse = try c.res.startSseWithHeaders(c.cors_headers);
    var since_keepalive: u32 = 0;
    while (!c.api.hub.isFatal()) {
        const cur = c.api.hub.seq();
        if (send_now or cur > last) {
            send_now = false;
            last = cur;
            var buf: [48]u8 = undefined;
            const data = try std.fmt.bufPrint(&buf, "{{\"seq\":{d}}}", .{cur});
            sse.send("changed", data) catch |err| switch (err) {
                error.Closed => return,
                else => |e| return e,
            };
        }
        std.Io.sleep(io, .fromMilliseconds(250), .awake) catch return;
        since_keepalive += 250;
        if (since_keepalive >= c.api.keepalive_ms) {
            since_keepalive = 0;
            sse.comment("keepalive") catch |err| switch (err) {
                error.Closed => return,
                else => |e| return e,
            };
        }
    }
}

fn exited(c: *Ctx) anyerror!void {
    const id = switch (c.who) {
        .agent => |id| id,
        else => return fail(c.res, c.arena, .forbidden, "Only an agent's own exec reports its exit."),
    };
    const Body = struct { code: u32 };
    const body = std.json.parseFromSliceLeaky(Body, c.arena, c.req.body, .{}) catch {
        return fail(c.res, c.arena, .bad_input, "Malformed exit report.");
    };
    c.api.log.write(.info, "{s} exited with code {d}", .{ id, body.code });
    _ = try c.api.hub.submit(c.arena, .system, .{ .gone = .{ .agent = id } });
    try reply(c, .{ .ok = true });
}

fn hook(c: *Ctx) anyerror!void {
    const id = switch (c.who) {
        .agent => |id| id,
        else => return fail(c.res, c.arena, .forbidden, "Only agents run hooks."),
    };
    const Body = struct { kind: []const u8, event: []const u8, input: std.json.Value = .null };
    const body = std.json.parseFromSliceLeaky(Body, c.arena, c.req.body, .{ .allocate = .alloc_always }) catch {
        return fail(c.res, c.arena, .bad_input, "Malformed hook request.");
    };
    const kind = std.meta.stringToEnum(hooks.Kind, body.kind) orelse return fail(c.res, c.arena, .bad_input, "kind must be claude.");
    const ev = hooks.parseEvent(kind, body.event) orelse {
        return fail(c.res, c.arena, .bad_input, try std.fmt.allocPrint(c.arena, "Unknown hook event {s} for {s}.", .{ body.event, body.kind }));
    };
    const output = try c.api.hub.hook(c.arena, id, kind, ev, body.input);
    try reply(c, .{ .ok = true, .output = output });
}

fn jump(c: *Ctx) anyerror!void {
    if (c.who != .user) return fail(c.res, c.arena, .forbidden, "Only the user jumps to tabs.");
    const Body = struct { ask: ?u64 = null, agent: ?[]const u8 = null };
    const body = std.json.parseFromSliceLeaky(Body, c.arena, c.req.body, .{ .allocate = .alloc_always }) catch {
        return fail(c.res, c.arena, .bad_input, "Malformed jump request.");
    };
    const target: JumpTarget = if (body.ask) |k| .{ .ask = k } else if (body.agent) |a| .{ .agent = a } else {
        return fail(c.res, c.arena, .bad_input, "Give an ask or an agent.");
    };
    const r: JumpResult = if (c.api.jumper.jumpFn) |f| try f(c.api.jumper.ctx, c.arena, c.api.hub, target) else .{ .jumped = false, .session = null, .message = "Rex isn't connected yet." };
    try reply(c, .{ .ok = true, .jumped = r.jumped, .session = r.session, .message = r.message });
}

// ---- API billing -------------------------------------------------------------

/// POST /v1/billing/report: one runner report (Ruling 11). Without a module, an empty line.
fn billingReport(c: *Ctx) anyerror!void {
    const id = switch (c.who) {
        .agent => |id| id,
        else => return fail(c.res, c.arena, .forbidden, "Only an API Familiar's runner reports to the tally."),
    };
    const Body = struct {
        event: []const u8,
        cost_usd: ?f64 = null,
        is_error: ?bool = null,
        api_error_status: ?u16 = null,
        terminal_reason: ?[]const u8 = null,
        text: ?[]const u8 = null,
        background: ?bool = null,
        unprompted: ?bool = null,
        @"error": ?[]const u8 = null,
    };
    const body = std.json.parseFromSliceLeaky(Body, c.arena, c.req.body, .{ .allocate = .alloc_always, .ignore_unknown_fields = true }) catch {
        return fail(c.res, c.arena, .bad_input, "Malformed billing report.");
    };
    const Event = enum { turn, result, retry };
    const ev = std.meta.stringToEnum(Event, body.event) orelse return fail(c.res, c.arena, .bad_input, "event must be turn, result or retry.");
    const cost: ?u64 = if (body.cost_usd) |usd| money.musdFromUsd(usd) orelse {
        return fail(c.res, c.arena, .bad_input, "cost_usd must be a number from 0 to 1000000.");
    } else null;
    const r: stream.Report = switch (ev) {
        .turn => .turn,
        .retry => .{ .retry = body.@"error" orelse "" },
        .result => .{ .result = .{
            .cost_musd = cost,
            .is_error = body.is_error orelse false,
            .api_error_status = body.api_error_status,
            .terminal_reason = body.terminal_reason,
            .text = body.text,
            .background = body.background orelse false,
            .unprompted = body.unprompted orelse false,
        } },
    };
    const m = c.api.billing orelse return reply(c, .{ .ok = true, .line = "", .switching = false, .why = @as(?[]const u8, null) });
    const out = try m.report(c.arena, nowMs(c), id, r);
    try reply(c, .{ .ok = true, .line = out.line, .switching = out.switching, .why = out.why });
}

/// GET /v1/billing: the switch, the key and the month, for the user.
fn billingGet(c: *Ctx) anyerror!void {
    if (c.who != .user) return fail(c.res, c.arena, .forbidden, "Only the user reads the API billing switch.");
    try billingStatus(c);
}

/// POST /v1/billing/reload: config.json read again (which may switch API Familiars), then the status.
fn billingReload(c: *Ctx) anyerror!void {
    if (c.who != .user) return fail(c.res, c.arena, .forbidden, "Only the user reloads the API billing switch.");
    if (c.api.billing) |m| try m.reload(c.arena, nowMs(c));
    try billingStatus(c);
}

fn billingStatus(c: *Ctx) !void {
    const m = c.api.billing orelse return reply(c, .{ .ok = true, .enabled = false });
    const v = try m.view(c.arena, nowMs(c));
    var month_buf: [7]u8 = undefined;
    try reply(c, .{
        .ok = true,
        .enabled = v.enabled,
        .source = v.source,
        .key = v.key,
        .month = money.monthKey(&month_buf, v.budget.at),
        .month_name = money.monthName(v.budget.at.month),
        .spent_usd = usdOf(v.budget.spent_musd),
        .budget_usd = usdOf(v.budget.budget_musd),
    });
}

/// POST /v1/abraxas/reload: re-reads `<data>/abraxas.token` without restarting serve.
fn abraxasReload(c: *Ctx) anyerror!void {
    if (c.who != .user) return fail(c.res, c.arena, .forbidden, "Only the user reloads Abraxas.");
    const enabled = c.api.reloadAbraxas();
    try reply(c, .{ .ok = true, .enabled = enabled });
}

/// POST /v1/mcp: Streamable HTTP JSON-RPC 2.0 MCP endpoint for Abraxas.
fn abraxasMcpRoute(c: *Ctx) anyerror!void {
    if (c.who != .abraxas) return fail(c.res, c.arena, .forbidden, "Use the Abraxas token for /v1/mcp.");
    if (std.mem.trim(u8, c.req.body, " \t\r\n").len == 0) {
        return fail(c.res, c.arena, .bad_input, "Empty MCP request body.");
    }
    const line = try abraxas_mcp.handleRequest(c.api, c.arena, c.req.body);
    if (line) |resp| {
        try sendJson(c, 200, resp);
    } else {
        try c.res.empty(202, c.cors_headers);
    }
}

/// The hub's clock: a ManualClock in tests, so the month is fixed.
fn nowMs(c: *Ctx) i64 {
    const clk = c.api.hub.clock;
    return clk.nowFn(clk.ctx);
}

/// Micro-dollars as USD, for JSON.
fn usdOf(musd: u64) f64 {
    return @as(f64, @floatFromInt(musd)) / 1e6;
}

const kamea_prefix = "/v1/kamea/";

/// GET /v1/kamea/{archon_id}: contract K, for the user or Abraxas.
fn kamea(c: *Ctx) anyerror!void {
    if (c.who != .user and c.who != .abraxas) return fail(c.res, c.arena, .forbidden, "Only the user or Abraxas reads the Kamea.");
    const id = try percentDecode(c.arena, c.req.path[kamea_prefix.len..], false);
    const body = try c.api.hub.query(?[]const u8, c.arena, id, struct {
        fn run(archon_id: []const u8, a: Allocator, st: *const State) anyerror!?[]const u8 {
            return kamea_view.contractK(a, st, archon_id);
        }
    }.run) orelse return failCtx(c, .no_such_agent, try std.fmt.allocPrint(c.arena, "No Archon {s}.", .{id}));
    try sendJson(c, 200, body);
}

fn getHarnesses(c: *Ctx) anyerror!void {
    if (c.who != .user) return fail(c.res, c.arena, .forbidden, "Only the user reads harnesses.");
    const env = c.api.env orelse rt.env();
    const cfg: config.Config = if (c.api.data_dir) |d| config.loadBestEffort(c.arena, rt.io(), d) else .{};
    const view = try config.buildHarnessesView(c.arena, rt.io(), env, cfg);
    try reply(c, view);
}

fn postHarnesses(c: *Ctx) anyerror!void {
    if (c.who != .user) return fail(c.res, c.arena, .forbidden, "Only the user modifies harnesses.");
    const data_dir = c.api.data_dir orelse return fail(c.res, c.arena, .bad_state, "No data directory is configured for config.json.");
    const Body = struct {
        action: []const u8,
        name: []const u8,
        cmd: ?[]const u8 = null,
        @"resume": ?[]const u8 = null,
        model_flag: ?[]const u8 = null,
        effort_flag: ?[]const u8 = null,
        add_dir_flag: ?[]const u8 = null,
        default_model: ?[]const u8 = null,
        default_effort: ?[]const u8 = null,
        glyph: ?[]const u8 = null,
        description: ?[]const u8 = null,
    };
    const body = std.json.parseFromSliceLeaky(Body, c.arena, c.req.body, .{ .allocate = .alloc_always }) catch {
        return fail(c.res, c.arena, .bad_input, "Malformed harness request.");
    };
    const io = rt.io();
    var cfg = config.load(c.arena, io, data_dir) catch |err| {
        return fail(c.res, c.arena, .bad_state, try std.fmt.allocPrint(c.arena, "Can't read config.json: {t}.", .{err}));
    };
    if (std.mem.eql(u8, body.action, "add")) {
        config.addPresetOrCustom(c.arena, &cfg, .{
            .name = body.name,
            .cmd = body.cmd,
            .resume_cmd = body.@"resume",
            .model_flag = body.model_flag,
            .effort_flag = body.effort_flag,
            .add_dir_flag = body.add_dir_flag,
            .default_model = body.default_model,
            .default_effort = body.default_effort,
            .glyph = body.glyph,
            .description = body.description,
        }) catch |err| {
            return fail(c.res, c.arena, .bad_input, switch (err) {
                error.Empty => "Harness name is empty.",
                error.TooLong => "Harness name is longer than 24 characters.",
                error.BadChar => "Harness name must use only a-z, 0-9 and -.",
                error.BadEdge => "Harness name can't start or end with -.",
                error.Reserved => "That harness name is reserved.",
                error.MissingCommand => "Unknown preset: provide a command (cmd) for a custom harness.",
                error.EmptyCommand => "Command is empty.",
                error.UnclosedQuote => "Command has an unclosed quote.",
                else => "Invalid harness configuration.",
            });
        };
    } else if (std.mem.eql(u8, body.action, "remove")) {
        const removed = config.removeHarness(c.arena, &cfg, body.name) catch |err| switch (err) {
            error.BuiltinHarness => return fail(c.res, c.arena, .bad_input, "Built-in harness (claude) can't be removed."),
            else => return err,
        };
        if (!removed) return fail(c.res, c.arena, .bad_input, try std.fmt.allocPrint(c.arena, "Harness '{s}' isn't configured.", .{body.name}));
    } else if (std.mem.eql(u8, body.action, "default")) {
        config.setDefaultAgent(c.arena, &cfg, body.name) catch |err| switch (err) {
            error.UnknownHarness => return fail(c.res, c.arena, .bad_input, try std.fmt.allocPrint(c.arena, "Harness '{s}' isn't enabled. Add it first.", .{body.name})),
            else => return err,
        };
    } else if (std.mem.eql(u8, body.action, "default_familiar")) {
        config.setDefaultFamiliar(c.arena, &cfg, body.name) catch |err| switch (err) {
            error.UnknownHarness => return fail(c.res, c.arena, .bad_input, try std.fmt.allocPrint(c.arena, "Harness '{s}' isn't enabled. Add it first.", .{body.name})),
            else => return err,
        };
    } else if (std.mem.eql(u8, body.action, "default_aeon")) {
        config.setDefaultAeon(c.arena, &cfg, body.name) catch |err| switch (err) {
            error.UnknownHarness => return fail(c.res, c.arena, .bad_input, try std.fmt.allocPrint(c.arena, "Harness '{s}' isn't enabled. Add it first.", .{body.name})),
            else => return err,
        };
    } else {
        return fail(c.res, c.arena, .bad_input, "action must be add, remove, default, default_familiar or default_aeon.");
    }
    try config.save(c.arena, io, data_dir, cfg);
    const env = c.api.env orelse rt.env();
    const view = try config.buildHarnessesView(c.arena, io, env, cfg);
    try reply(c, view);
}

fn uiTicket(c: *Ctx) anyerror!void {
    if (c.who != .user) return failCtx(c, .forbidden, "Only the user mints UI tickets.");
    if (!hasBearerAuth(c.req)) return failCtx(c, .unauthorized, "Bearer token required.");
    if (c.api.web_dir == null) return failCtx(c, .bad_state, "Web UI hosting is not enabled.");
    const ticket = try c.api.mintUiTicket();
    const url = try std.fmt.allocPrint(c.arena, "http://127.0.0.1:{d}/ui/?ticket={s}", .{ c.api.port, ticket });
    try reply(c, .{ .ok = true, .ticket = ticket[0..], .url = url });
}

fn uiSession(c: *Ctx) anyerror!void {
    if (c.who != .user) return failCtx(c, .forbidden, "Only the user starts a UI session.");
    if (!hasBearerAuth(c.req)) return failCtx(c, .unauthorized, "Bearer token required.");
    if (c.api.web_dir == null) return failCtx(c, .bad_state, "Web UI hosting is not enabled.");
    const tok = try c.api.ensureUiSessionToken();
    const hdrs = try std.fmt.allocPrint(
        c.arena,
        "{s}Set-Cookie: pleroma_session={s}; Path=/; HttpOnly; SameSite=Strict\r\n",
        .{ c.cors_headers, tok },
    );
    try c.res.jsonWithHeaders(200, hdrs, "{\"ok\":true}");
}

fn optionsPreflight(ctx: ?*anyopaque, arena: Allocator, req: *const http.Request, res: *http.Response) anyerror!void {
    const self: *Api = @ptrCast(@alignCast(ctx.?));
    if (!hostAllowed(self, req)) {
        return fail(res, arena, .forbidden, "Requests from browsers aren't accepted.");
    }
    switch (checkOrigin(self, req)) {
        .ok_cors => |origin| {
            const hdrs = try std.fmt.allocPrint(
                arena,
                "Access-Control-Allow-Origin: {s}\r\nVary: Origin\r\nAccess-Control-Allow-Methods: GET, POST, OPTIONS\r\nAccess-Control-Allow-Headers: Authorization, Content-Type\r\nAccess-Control-Max-Age: 600\r\n",
                .{origin},
            );
            try res.empty(204, hdrs);
        },
        .ok_no_cors => {
            if (req.header("origin") == null) {
                return fail(res, arena, .forbidden, "Requests from browsers aren't accepted.");
            }
            try res.empty(204, "Access-Control-Allow-Methods: GET, POST, OPTIONS\r\nAccess-Control-Allow-Headers: Authorization, Content-Type\r\nAccess-Control-Max-Age: 600\r\n");
        },
        .denied => return fail(res, arena, .forbidden, "Requests from browsers aren't accepted."),
    }
}

fn uiRootRedirect(ctx: ?*anyopaque, arena: Allocator, req: *const http.Request, res: *http.Response) anyerror!void {
    const self: *Api = @ptrCast(@alignCast(ctx.?));
    if (!hostAllowed(self, req) or checkOrigin(self, req) == .denied) {
        return fail(res, arena, .forbidden, "Requests from browsers aren't accepted.");
    }
    try res.empty(302, "Location: /ui/\r\n");
}

fn uiStatic(ctx: ?*anyopaque, arena: Allocator, req: *const http.Request, res: *http.Response) anyerror!void {
    const self: *Api = @ptrCast(@alignCast(ctx.?));
    if (!hostAllowed(self, req) or checkOrigin(self, req) == .denied) {
        return fail(res, arena, .forbidden, "Requests from browsers aren't accepted.");
    }
    const web_dir = self.web_dir orelse return res.json(404, "{\"error\":\"not_found\"}");

    // Exchange single-use bootstrap ticket for HttpOnly SameSite=Strict session cookie and redirect.
    if (try queryParam(arena, req.query, "ticket")) |ticket| {
        if (!self.consumeUiTicket(ticket)) {
            return fail(res, arena, .unauthorized, "Invalid or expired UI ticket.");
        }
        const session_tok = try self.ensureUiSessionToken();
        const hdrs = try std.fmt.allocPrint(
            arena,
            "Location: /ui/\r\nSet-Cookie: pleroma_session={s}; Path=/; HttpOnly; SameSite=Strict\r\n",
            .{session_tok},
        );
        return res.empty(302, hdrs);
    }

    const raw_sub: []const u8 = if (std.mem.eql(u8, req.path, "/ui"))
        ""
    else if (std.mem.startsWith(u8, req.path, "/ui/"))
        req.path["/ui/".len..]
    else
        return res.json(404, "{\"error\":\"not_found\"}");

    const decoded = try percentDecode(arena, raw_sub, false);
    for (decoded) |ch| {
        if (ch < 0x20 or ch == 0x7f or ch == '\\') {
            return fail(res, arena, .forbidden, "Invalid UI path.");
        }
    }
    const rel: []const u8 = if (decoded.len == 0 or std.mem.eql(u8, decoded, "/"))
        "index.html"
    else blk: {
        if (decoded[0] == '/') return fail(res, arena, .forbidden, "Invalid UI path.");
        var segs = std.mem.splitScalar(u8, decoded, '/');
        while (segs.next()) |seg| {
            if (std.mem.eql(u8, seg, "..") or std.mem.eql(u8, seg, ".")) {
                return fail(res, arena, .forbidden, "Invalid UI path.");
            }
        }
        break :blk decoded;
    };

    const io = rt.io();
    const real_web_dir = std.Io.Dir.cwd().realPathFileAlloc(io, web_dir, arena) catch {
        return res.json(404, "{\"error\":\"not_found\"}");
    };
    const candidate = try std.fs.path.join(arena, &.{ real_web_dir, rel });
    const real_file = std.Io.Dir.cwd().realPathFileAlloc(io, candidate, arena) catch {
        return res.json(404, "{\"error\":\"not_found\"}");
    };
    if (!model.pathWithin(real_file, real_web_dir) or model.samePath(real_file, real_web_dir)) {
        return fail(res, arena, .forbidden, "Invalid UI path.");
    }
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, real_file, arena, .limited(max_static_bytes)) catch |err| switch (err) {
        error.FileNotFound, error.IsDir, error.NotDir => return res.json(404, "{\"error\":\"not_found\"}"),
        error.StreamTooLong => return res.json(413, "{\"error\":\"too_large\"}"),
        else => return err,
    };
    const ct = contentTypeForPath(real_file);
    try res.raw(200, ct, "X-Content-Type-Options: nosniff\r\nCache-Control: no-cache\r\n", bytes);
}

fn contentTypeForPath(path: []const u8) []const u8 {
    const ext = std.fs.path.extension(path);
    if (std.ascii.eqlIgnoreCase(ext, ".html") or std.ascii.eqlIgnoreCase(ext, ".htm")) return "text/html; charset=utf-8";
    if (std.ascii.eqlIgnoreCase(ext, ".css")) return "text/css; charset=utf-8";
    if (std.ascii.eqlIgnoreCase(ext, ".js") or std.ascii.eqlIgnoreCase(ext, ".mjs")) return "application/javascript; charset=utf-8";
    if (std.ascii.eqlIgnoreCase(ext, ".json")) return "application/json; charset=utf-8";
    if (std.ascii.eqlIgnoreCase(ext, ".svg")) return "image/svg+xml";
    if (std.ascii.eqlIgnoreCase(ext, ".png")) return "image/png";
    if (std.ascii.eqlIgnoreCase(ext, ".jpg") or std.ascii.eqlIgnoreCase(ext, ".jpeg")) return "image/jpeg";
    if (std.ascii.eqlIgnoreCase(ext, ".webp")) return "image/webp";
    if (std.ascii.eqlIgnoreCase(ext, ".woff2")) return "font/woff2";
    if (std.ascii.eqlIgnoreCase(ext, ".wasm")) return "application/wasm";
    if (std.ascii.eqlIgnoreCase(ext, ".txt")) return "text/plain; charset=utf-8";
    return "application/octet-stream";
}

fn shutdown(c: *Ctx) anyerror!void {
    if (c.who != .user) return fail(c.res, c.arena, .forbidden, "Only the user stops the server.");
    c.api.shutdown_requested.store(true, .release);
    c.api.log.write(.info, "shutdown requested", .{});
    try reply(c, .{ .ok = true });
}

// ---- views -----------------------------------------------------------------

/// request: the request an approval ask is about; left out when there is none, so the view
/// with no approvals is as it was before them.
const AskView = struct {
    seq: u64,
    ts: i64,
    archon: []const u8,
    archon_name: []const u8,
    agent: []const u8,
    agent_name: []const u8,
    kind: model.AskKind,
    text: []const u8,
    choices: []const []const u8,
    request: ?u64 = null,
    pub fn jsonStringify(self: @This(), jw: anytype) !void {
        return writeOmittingNull(self, jw, &.{"request"});
    }
};

const RequestView = struct { seq: u64, archon: []const u8, archon_name: []const u8, kind: model.ApprovalKind, repo: []const u8, summary: []const u8, display: []const u8, status: model.ApprovalStatus, head: ?[]const u8, conditions: []const model.Condition, ask: ?u64, detail: ?[]const u8, login: ?[]const u8, note: ?[]const u8, number: ?u64 };

/// The pull request or issue an action names, in its top-level "pr" or "number", else null.
fn actionNumber(a: Allocator, action: []const u8) ?u64 {
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, action, .{}) catch return null;
    if (v != .object) return null;
    for ([_][]const u8{ "pr", "number" }) |key| {
        const n = v.object.get(key) orelse continue;
        if (n == .integer and n.integer > 0) return @intCast(n.integer);
    }
    return null;
}

/// How many closed requests GET /v1/approvals lists, the newest.
const closed_listed = 50;

/// Every open request and the newest closed_listed closed ones, in their order.
fn listedRequests(a: Allocator, all: []const *const state_mod.Request) ![]const *const state_mod.Request {
    var closed: usize = 0;
    for (all) |r| {
        if (!model.approvalOpen(r.status)) closed += 1;
    }
    var skip = closed -| closed_listed;
    var out: std.ArrayList(*const state_mod.Request) = .empty;
    for (all) |r| {
        if (!model.approvalOpen(r.status)) {
            if (skip > 0) {
                skip -= 1;
                continue;
            }
        }
        try out.append(a, r);
    }
    return out.items;
}

fn requestViews(a: Allocator, st: *const State, list: []const *const state_mod.Request) ![]const RequestView {
    const out = try a.alloc(RequestView, list.len);
    for (list, out) |r, *o| o.* = .{
        .seq = r.seq,
        .archon = r.archon,
        .archon_name = displayName(st, r.archon),
        .kind = r.kind,
        .repo = r.repo,
        .summary = r.summary,
        .display = if (model.approvalOpen(r.status)) r.display else "",
        .status = r.status,
        .head = r.head,
        .conditions = r.conditions,
        .ask = r.ask,
        .detail = r.detail,
        .login = r.login,
        .note = r.note,
        .number = actionNumber(a, r.action),
    };
    return out;
}

fn askViews(a: Allocator, st: *const State) ![]const AskView {
    const open = try st.openAsks(a);
    const out = try a.alloc(AskView, open.len);
    for (open, out) |k, *o| o.* = .{
        .seq = k.seq,
        .ts = k.ts,
        .archon = k.archon,
        .archon_name = displayName(st, k.archon),
        .agent = k.agent,
        .agent_name = displayName(st, k.agent),
        .kind = k.kind,
        .text = k.text,
        .choices = k.choices,
        .request = k.request,
    };
    return out;
}

/// bill is the billing module's view while it is on, else null: then the view is byte for byte
/// as it was before the module.
fn boundedView(a: Allocator, st: *const State, cfg: config.Config, bill: ?billing_mod.View, abraxas_on: bool) ![]const u8 {
    const Fam = struct {
        id: []const u8,
        name: []const u8,
        kind: model.AgentKind,
        harness: ?[]const u8,
        glyph: ?[]const u8,
        state: model.AgentState,
        state_since_ms: i64,
        unread: usize,
        rex_session: ?[]const u8,
        rex_window: ?[]const u8,
        review: ?state_mod.ReviewPhase,
        billing: ?model.Billing = null,
        api_cost_usd: ?f64 = null,
        pub fn jsonStringify(self: @This(), jw: anytype) !void {
            return writeOmittingNull(self, jw, &.{ "billing", "api_cost_usd" });
        }
    };
    const Entry = struct { seq: u64, ts: i64, agent: []const u8, kind: model.CodexKind, text: []const u8 };
    const Arch = struct { id: []const u8, name: []const u8, kind: model.AgentKind, harness: ?[]const u8, glyph: ?[]const u8, goal: ?[]const u8, state: model.AgentState, state_since_ms: i64, unread: usize, rex_session: ?[]const u8, rex_window: ?[]const u8, familiars: []const Fam, codex: []const Entry };
    const AeonView = struct {
        id: []const u8,
        name: []const u8,
        job: []const u8,
        kind: model.AgentKind,
        harness: ?[]const u8 = null,
        glyph: ?[]const u8 = null,
        state: model.AgentState,
        state_since_ms: i64,
        rex_session: ?[]const u8,
        rex_window: ?[]const u8,
        reviewing: ?[]const u8,
        round: ?u32,
        queued: usize,
        pub fn jsonStringify(self: @This(), jw: anytype) !void {
            return writeOmittingNull(self, jw, &.{ "harness", "glyph" });
        }
    };
    var archons: std.ArrayList(Arch) = .empty;
    for (st.agents()) |ag| {
        if (ag.role != .archon or ag.state == .retired) continue;
        var fams: std.ArrayList(Fam) = .empty;
        for (try st.familiarsOf(a, ag.id)) |f| try fams.append(a, .{
            .id = f.id,
            .name = f.name,
            .kind = f.kind,
            .harness = f.harness,
            .glyph = if (f.kind == .custom) config.glyphForCustom(cfg, f.harness) else null,
            .state = f.state,
            .state_since_ms = f.state_since_ms,
            .unread = (try st.unread(a, f.id)).len,
            .rex_session = f.rex_session,
            .rex_window = f.rex_window,
            .review = f.reviewPhase(),
            .billing = if (bill != null) f.billing else null,
            .api_cost_usd = if (bill) |b| usdOf(spentBy(b.agents, f.id)) else null,
        });
        const all = try st.codexOf(a, ag.id);
        const tail = all[all.len -| 5..];
        const entries = try a.alloc(Entry, tail.len);
        for (tail, entries) |e, *o| o.* = .{ .seq = e.seq, .ts = e.ts, .agent = e.agent, .kind = e.kind, .text = cutUtf8(e.text, 500) };
        try archons.append(a, .{
            .id = ag.id,
            .name = ag.name,
            .kind = ag.kind,
            .harness = ag.harness,
            .glyph = if (ag.kind == .custom) config.glyphForCustom(cfg, ag.harness) else null,
            .goal = ag.goal,
            .state = ag.state,
            .state_since_ms = ag.state_since_ms,
            .unread = (try st.unread(a, ag.id)).len,
            .rex_session = ag.rex_session,
            .rex_window = ag.rex_window,
            .familiars = fams.items,
            .codex = entries,
        });
    }
    const ApiView = struct { month: []const u8, month_name: []const u8, spent_usd: f64, budget_usd: f64, key: bool };
    const AbraxasView = struct { enabled: bool, unread: usize };
    const View = struct {
        ok: bool = true,
        seq: u64,
        archons: []const Arch,
        aeons: []const AeonView,
        asks: []const AskView,
        /// The open requests; left out when there are none.
        requests: ?[]const RequestView = null,
        api: ?ApiView = null,
        abraxas: ?AbraxasView = null,
        pub fn jsonStringify(self: @This(), jw: anytype) !void {
            return writeOmittingNull(self, jw, &.{ "requests", "api", "abraxas" });
        }
    };
    const aeon_agents = try st.aeons(a);
    const queued = (try st.reviewQueue(a)).len;
    const aeons = try a.alloc(AeonView, aeon_agents.len);
    for (aeon_agents, aeons) |ag, *o| {
        // An Aeon with no record is not reviewing; round means nothing then.
        var reviewing: ?[]const u8 = null;
        var round: ?u32 = null;
        if (ag.aeon) |rec| if (rec.reviewing) |r| {
            reviewing = r;
            round = rec.round;
        };
        o.* = .{
            .id = ag.id,
            .name = ag.name,
            .job = if (model.aeonById(ag.id)) |k| k.job else "",
            .kind = ag.kind,
            .harness = if (ag.kind == .custom) ag.harness else null,
            .glyph = if (ag.kind == .custom) config.glyphForCustom(cfg, ag.harness) else null,
            .state = ag.state,
            .state_since_ms = ag.state_since_ms,
            .rex_session = ag.rex_session,
            .rex_window = ag.rex_window,
            .reviewing = reviewing,
            .round = round,
            .queued = queued,
        };
    }
    const open_requests = try st.openRequests(a);
    var month_buf: [7]u8 = undefined;
    return Stringify.valueAlloc(a, View{
        .seq = st.nextSeq() - 1,
        .archons = archons.items,
        .aeons = aeons,
        .asks = try askViews(a, st),
        .requests = if (open_requests.len > 0) try requestViews(a, st, open_requests) else null,
        .api = if (bill) |b| .{
            .month = try a.dupe(u8, money.monthKey(&month_buf, b.budget.at)),
            .month_name = money.monthName(b.budget.at.month),
            .spent_usd = usdOf(b.budget.spent_musd),
            .budget_usd = usdOf(b.budget.budget_musd),
            .key = b.key,
        } else null,
        .abraxas = if (abraxas_on) .{
            .enabled = true,
            .unread = (try st.unread(a, model.abraxas_sender)).len,
        } else null,
    }, .{});
}

/// id's total in the tally; 0 when it has none.
fn spentBy(agents: []const @import("../billing/tally.zig").AgentSpend, id: []const u8) u64 {
    for (agents) |s| {
        if (std.mem.eql(u8, s.id, id)) return s.total_musd;
    }
    return 0;
}

/// At most max bytes, cut back to a UTF-8 boundary.
fn cutUtf8(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var end = max;
    while (end > 0 and (s[end] & 0xC0) == 0x80) end -= 1;
    return s[0..end];
}

pub fn displayNameOf(st: *const State, id: []const u8) []const u8 {
    return displayName(st, id);
}

fn displayName(st: *const State, id: []const u8) []const u8 {
    if (std.mem.eql(u8, id, model.system_sender)) return "Pleroma";
    if (std.mem.eql(u8, id, model.abraxas_sender)) return model.abraxas_name;
    return if (st.get(id)) |ag| ag.name else id;
}

/// {"<id>":"<display name>"} for every agent id in the accepted lines.
fn namesFor(c: *Ctx, events_json: []const u8) ![]const u8 {
    const lines = try std.json.parseFromSliceLeaky(std.json.Value, c.arena, events_json, .{});
    var ids: std.ArrayList([]const u8) = .empty;
    for (lines.array.items) |l| {
        const ev = l.object.get("ev") orelse continue;
        var it = ev.object.iterator();
        while (it.next()) |kv| {
            if (kv.value_ptr.* != .object) continue;
            var fit = kv.value_ptr.object.iterator();
            while (fit.next()) |f| {
                const key = f.key_ptr.*;
                const is_id = std.mem.eql(u8, key, "agent") or std.mem.eql(u8, key, "archon") or std.mem.eql(u8, key, "from") or std.mem.eql(u8, key, "to") or std.mem.eql(u8, key, "id");
                if (is_id and f.value_ptr.* == .string) try ids.append(c.arena, f.value_ptr.string);
            }
        }
    }
    return c.api.hub.query([]const u8, c.arena, ids.items, struct {
        fn run(list: []const []const u8, a: Allocator, st: *const State) anyerror![]const u8 {
            var aw: std.Io.Writer.Allocating = .init(a);
            var s: Stringify = .{ .writer = &aw.writer };
            try s.beginObject();
            var seen: std.StringHashMapUnmanaged(void) = .empty;
            for (list) |id| {
                if (std.mem.eql(u8, id, model.abraxas_sender)) {
                    if ((try seen.getOrPut(a, model.abraxas_sender)).found_existing) continue;
                    try s.objectField(model.abraxas_sender);
                    try s.write(model.abraxas_name);
                    continue;
                }
                const ag = st.get(id) orelse continue;
                if ((try seen.getOrPut(a, ag.id)).found_existing) continue;
                try s.objectField(ag.id);
                try s.write(ag.name);
            }
            try s.endObject();
            return aw.written();
        }
    }.run);
}

// ---- helpers -----------------------------------------------------------------

/// Writes value's fields as one object, as Stringify would, but leaves out each optional field
/// named in omit while it is null. The billing fields use it, so the view with the module off
/// is byte for byte as before.
fn writeOmittingNull(value: anytype, jw: anytype, comptime omit: []const []const u8) !void {
    try jw.beginObject();
    inline for (@typeInfo(@TypeOf(value)).@"struct".field_names) |name| {
        const v = @field(value, name);
        if (comptime isNamed(name, omit)) {
            if (v) |x| {
                try jw.objectField(name);
                try jw.write(x);
            }
        } else {
            try jw.objectField(name);
            try jw.write(v);
        }
    }
    try jw.endObject();
}

fn isNamed(comptime name: []const u8, comptime names: []const []const u8) bool {
    for (names) |n| {
        if (std.mem.eql(u8, n, name)) return true;
    }
    return false;
}

/// For custom Aeon harnesses without Claude's UserPromptSubmit hook, a read-only MCP call
/// (`whoami` or `codex_show`) while holding an untaken review proves the Aeon took his review.
fn markAeonReviewTaken(c: *Ctx, id: []const u8) void {
    const needs = c.api.hub.query(bool, c.arena, id, struct {
        fn run(agent_id: []const u8, _: Allocator, st: *const State) anyerror!bool {
            const ag = st.get(agent_id) orelse return false;
            if (ag.role != .aeon or ag.kind != .custom) return false;
            const rec = ag.aeon orelse return false;
            return rec.reviewing != null and !rec.taken;
        }
    }.run) catch return;
    if (needs) {
        _ = c.api.hub.submit(c.arena, .{ .agent = id }, .prompt_submitted) catch {};
    }
}

fn callerOf(who: Who) routing.Caller {
    return switch (who) {
        .user => .user,
        .abraxas => .abraxas,
        .agent => |id| .{ .agent = id },
        .anyone => unreachable,
    };
}

fn reply(c: *Ctx, value: anytype) !void {
    try c.res.jsonWithHeaders(200, c.cors_headers, try Stringify.valueAlloc(c.arena, value, .{}));
}

fn sendJson(c: *Ctx, status: u16, body: []const u8) !void {
    try c.res.jsonWithHeaders(status, c.cors_headers, body);
}

fn failCtx(c: *Ctx, code: routing.Code, message: []const u8) !void {
    try failWithHeaders(c.res, c.arena, c.cors_headers, code, message);
}

fn fail(res: *http.Response, arena: Allocator, code: routing.Code, message: []const u8) !void {
    try failWithHeaders(res, arena, "", code, message);
}

fn failWithHeaders(res: *http.Response, arena: Allocator, extra_headers: []const u8, code: routing.Code, message: []const u8) !void {
    const body = try Stringify.valueAlloc(arena, .{ .ok = false, .code = code, .message = message }, .{});
    try res.jsonWithHeaders(statusFor(code), extra_headers, body);
}

fn unavailableWithHeaders(res: *http.Response, extra_headers: []const u8) !void {
    try res.jsonWithHeaders(503, extra_headers, "{\"ok\":false,\"code\":\"unavailable\",\"message\":\"Pleroma can't write its event log and is shutting down.\"}");
}

/// The percent-decoded value of name in a query string, or null.
fn queryParam(arena: Allocator, query: []const u8, name: []const u8) !?[]const u8 {
    var it = std.mem.splitScalar(u8, query, '&');
    while (it.next()) |pair| {
        const eq = std.mem.findScalar(u8, pair, '=') orelse continue;
        if (!std.mem.eql(u8, pair[0..eq], name)) continue;
        return try percentDecode(arena, pair[eq + 1 ..], true);
    }
    return null;
}

/// %XX escapes decoded; with plus_is_space (query strings) '+' is a space.
fn percentDecode(arena: Allocator, raw: []const u8, plus_is_space: bool) ![]const u8 {
    var out = try arena.alloc(u8, raw.len);
    var n: usize = 0;
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        if (raw[i] == '%' and i + 2 < raw.len) {
            if (std.fmt.parseInt(u8, raw[i + 1 .. i + 3], 16)) |b| {
                out[n] = b;
                n += 1;
                i += 2;
                continue;
            } else |_| {}
        }
        out[n] = if (plus_is_space and raw[i] == '+') ' ' else raw[i];
        n += 1;
    }
    return out[0..n];
}
