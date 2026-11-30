const std = @import("std");
const testing = std.testing;
const event = @import("event.zig");
const identity = @import("identity.zig");
const state_mod = @import("state.zig");
const routing = @import("routing.zig");
const State = state_mod.State;

const t0: i64 = 1795802460000;

const Tokens = struct { admin: [64]u8, sab: [64]u8, fix: [64]u8, old: [64]u8, iao: [64]u8, schema: [64]u8 };

/// Sabaoth with fix-auth (working) and old (done); Iao with schema (working).
const Fixture = struct {
    st: State,
    tok: Tokens,
    seq: u64 = 1,
    hex_buf: [8][64]u8 = undefined,
    hex_used: usize = 0,

    fn init(self: *Fixture) !void {
        var prng = std.Random.DefaultPrng.init(42);
        const r = prng.random();
        self.* = .{
            .st = State.init(testing.allocator),
            .tok = .{ .admin = identity.mint(r), .sab = identity.mint(r), .fix = identity.mint(r), .old = identity.mint(r), .iao = identity.mint(r), .schema = identity.mint(r) },
        };
        try self.add(.{ .archon_summoned = .{ .id = "sabaoth", .name = "Sabaoth", .goal = "g", .cwd = "C:\\w" } });
        try self.launch("sabaoth", &self.tok.sab);
        try self.spawn("sabaoth/fix-auth", "sabaoth", "fix-auth");
        try self.launch("sabaoth/fix-auth", &self.tok.fix);
        try self.move("sabaoth/fix-auth", .starting, .working);
        try self.spawn("sabaoth/old", "sabaoth", "old");
        try self.launch("sabaoth/old", &self.tok.old);
        try self.move("sabaoth/old", .starting, .done);
        try self.add(.{ .archon_summoned = .{ .id = "iao", .name = "Iao", .goal = "g", .cwd = "C:\\w" } });
        try self.launch("iao", &self.tok.iao);
        try self.spawn("iao/schema", "iao", "schema");
        try self.launch("iao/schema", &self.tok.schema);
        try self.move("iao/schema", .starting, .working);
    }

    fn deinit(self: *Fixture) void {
        self.st.deinit();
    }

    fn add(self: *Fixture, ev: event.Event) !void {
        try self.st.apply(.{ .v = event.format_version, .seq = self.seq, .ts = t0, .ev = ev });
        self.seq += 1;
    }

    fn launch(self: *Fixture, agent: []const u8, token: *const [64]u8) !void {
        const i = self.hex_used;
        self.hex_used += 1;
        self.hex_buf[i] = identity.hashToHex(identity.hash(token));
        try self.add(.{ .launched = .{ .agent = agent, .token_hash = &self.hex_buf[i], .mode = .start } });
    }

    fn spawn(self: *Fixture, id: []const u8, archon: []const u8, slug: []const u8) !void {
        try self.add(.{ .familiar_spawned = .{ .id = id, .archon = archon, .slug = slug, .agent = .claude, .cwd = "C:\\w" } });
    }

    fn move(self: *Fixture, agent: []const u8, from: @import("model.zig").AgentState, to: @import("model.zig").AgentState) !void {
        try self.add(.{ .state_changed = .{ .agent = agent, .from = from, .to = to, .cause = .program_working } });
    }

    fn adminHash(self: *const Fixture) identity.TokenHash {
        return identity.hash(&self.tok.admin);
    }
};

fn expectAgent(r: routing.Resolved, id: []const u8) !void {
    switch (r) {
        .agent => |a| try testing.expectEqualStrings(id, a.id),
        .refused => |f| {
            std.debug.print("refused {t}: {s}\n", .{ f.code, f.message });
            return error.TestUnexpectedResult;
        },
    }
}

fn expectRefused(r: routing.Resolved, code: routing.Code, contains: []const u8) !void {
    switch (r) {
        .agent => |a| {
            std.debug.print("resolved to {s}\n", .{a.id});
            return error.TestUnexpectedResult;
        },
        .refused => |f| {
            try testing.expectEqual(code, f.code);
            if (std.mem.find(u8, f.message, contains) == null) {
                std.debug.print("message: {s}\n", .{f.message});
                return error.TestUnexpectedResult;
            }
        },
    }
}

fn expectNotContains(r: routing.Resolved, needle: []const u8) !void {
    try testing.expect(r == .refused);
    try testing.expect(std.mem.find(u8, r.refused.message, needle) == null);
}

test "authenticate" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const admin = f.adminHash();

    try testing.expectEqual(routing.Caller.user, routing.authenticate(&f.st, admin, null, &f.tok.admin).?);
    try testing.expectEqual(routing.Caller.user, routing.authenticate(&f.st, admin, "", &f.tok.admin).?);
    try testing.expect(routing.authenticate(&f.st, admin, null, &f.tok.sab) == null);

    const fix = routing.authenticate(&f.st, admin, "sabaoth/fix-auth", &f.tok.fix).?;
    try testing.expectEqualStrings("sabaoth/fix-auth", fix.agent);
    try testing.expect(routing.authenticate(&f.st, admin, "sabaoth/fix-auth", &f.tok.iao) == null);
    try testing.expect(routing.authenticate(&f.st, admin, "sabaoth/old", &f.tok.old) == null);
    try testing.expect(routing.authenticate(&f.st, admin, "nobody", &f.tok.fix) == null);
    try testing.expect(routing.authenticate(&f.st, admin, "sabaoth/fix-auth", "") == null);
    try testing.expect(routing.authenticate(&f.st, admin, "sabaoth/fix-auth", &f.tok.admin) == null);

    var prng = std.Random.DefaultPrng.init(9);
    const second = identity.mint(prng.random());
    try f.launch("sabaoth/fix-auth", &second);
    try testing.expect(routing.authenticate(&f.st, admin, "sabaoth/fix-auth", &f.tok.fix) == null);
    try testing.expect(routing.authenticate(&f.st, admin, "sabaoth/fix-auth", &second) != null);
}

test "a Familiar reaches only its Archon" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const from = f.st.get("sabaoth/fix-auth").?;

    try expectAgent(try routing.resolveAddress(a, &f.st, from, "archon"), "sabaoth");
    try expectAgent(try routing.resolveAddress(a, &f.st, from, "Sabaoth"), "sabaoth");
    try expectAgent(try routing.resolveAddress(a, &f.st, from, "SABAOTH"), "sabaoth");
    try expectAgent(try routing.resolveAddress(a, &f.st, from, "sabaoth"), "sabaoth");
    try expectRefused(try routing.resolveAddress(a, &f.st, from, "Iao"), .bad_route, "\"archon\"");
    try expectRefused(try routing.resolveAddress(a, &f.st, from, "schema"), .bad_route, "\"archon\"");
    try expectRefused(try routing.resolveAddress(a, &f.st, from, "user"), .bad_route, "You can only message your Archon. Use to: \"archon\".");
}

test "an Archon reaches its Familiars and other Archons" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const from = f.st.get("sabaoth").?;

    try expectAgent(try routing.resolveAddress(a, &f.st, from, "fix-auth"), "sabaoth/fix-auth");
    try expectAgent(try routing.resolveAddress(a, &f.st, from, "sabaoth/fix-auth"), "sabaoth/fix-auth");
    try expectAgent(try routing.resolveAddress(a, &f.st, from, "iao"), "iao");
    try expectAgent(try routing.resolveAddress(a, &f.st, from, "Iao"), "iao");
    try expectRefused(try routing.resolveAddress(a, &f.st, from, "schema"), .bad_route, "schema belongs to Iao. Message Iao instead.");
    try expectRefused(try routing.resolveAddress(a, &f.st, from, "iao/schema"), .bad_route, "belongs to Iao");
    try expectRefused(try routing.resolveAddress(a, &f.st, from, "user"), .bad_route, "Reach the user with pleroma_ask, not mail.");
    try expectRefused(try routing.resolveAddress(a, &f.st, from, "archon"), .bad_route, "Address your Familiars by slug and other Archons by name.");
    try expectRefused(try routing.resolveAddress(a, &f.st, from, "sabaoth"), .bad_route, "You can't message yourself.");
    const nobody = try routing.resolveAddress(a, &f.st, from, "nobody");
    try expectRefused(nobody, .no_such_agent, "No agent named 'nobody'. You can message: fix-auth, Iao.");
    try expectNotContains(nobody, "old");
}

test "a finished agent can't receive mail" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const from = f.st.get("sabaoth").?;
    try expectRefused(try routing.resolveAddress(arena_state.allocator(), &f.st, from, "old"), .bad_state, "old is done and can't read mail.");
}

test "an Archon with nobody to message says so" {
    var st = State.init(testing.allocator);
    defer st.deinit();
    try st.apply(.{ .v = 1, .seq = 1, .ts = t0, .ev = .{ .archon_summoned = .{ .id = "iao", .name = "Iao", .goal = "g", .cwd = "C:\\w" } } });
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    try expectRefused(try routing.resolveAddress(arena_state.allocator(), &st, st.get("iao").?, "x"), .no_such_agent, "You can message: nobody yet.");
}

test "resolveFamiliar" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    try expectAgent(try routing.resolveFamiliar(a, &f.st, .user, "sabaoth/fix-auth"), "sabaoth/fix-auth");
    try expectAgent(try routing.resolveFamiliar(a, &f.st, .user, "fix-auth"), "sabaoth/fix-auth");
    try expectRefused(try routing.resolveFamiliar(a, &f.st, .user, "old"), .bad_state, "old is done.");
    try expectRefused(try routing.resolveFamiliar(a, &f.st, .user, "nobody"), .no_such_agent, "nobody");

    try f.spawn("iao/fix-auth", "iao", "fix-auth");
    try f.move("iao/fix-auth", .starting, .working);
    try expectRefused(try routing.resolveFamiliar(a, &f.st, .user, "fix-auth"), .conflict, "More than one Familiar is called fix-auth: sabaoth/fix-auth, iao/fix-auth.");
    try f.move("iao/fix-auth", .working, .done);
    try expectAgent(try routing.resolveFamiliar(a, &f.st, .user, "fix-auth"), "sabaoth/fix-auth");

    try expectAgent(try routing.resolveFamiliar(a, &f.st, .{ .agent = "sabaoth" }, "fix-auth"), "sabaoth/fix-auth");
    try expectAgent(try routing.resolveFamiliar(a, &f.st, .{ .agent = "sabaoth" }, "sabaoth/fix-auth"), "sabaoth/fix-auth");
    try expectRefused(try routing.resolveFamiliar(a, &f.st, .{ .agent = "iao" }, "sabaoth/fix-auth"), .forbidden, "fix-auth belongs to Sabaoth.");
    try expectRefused(try routing.resolveFamiliar(a, &f.st, .{ .agent = "sabaoth/fix-auth" }, "old"), .forbidden, "Only Archons and the user can do that.");
}

test "resolveArchon" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try expectAgent(try routing.resolveArchon(a, &f.st, "Sabaoth"), "sabaoth");
    try expectAgent(try routing.resolveArchon(a, &f.st, "sabaoth"), "sabaoth");
    try expectAgent(try routing.resolveArchon(a, &f.st, "IAO"), "iao");
    try expectRefused(try routing.resolveArchon(a, &f.st, "Barbelo"), .no_such_agent, "No Archon named 'Barbelo'. Active: Sabaoth, Iao.");
    try expectRefused(try routing.resolveArchon(a, &f.st, "fix-auth"), .no_such_agent, "Active: Sabaoth, Iao.");
}

test "resolveArchon finds a retired Archon when no active one has the name" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.move("iao", .working, .retired);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    try expectAgent(try routing.resolveArchon(arena_state.allocator(), &f.st, "Iao"), "iao");
}

test "an Aeon sends no mail" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    try f.add(.{ .aeon_created = .{ .id = "horos", .name = "Horos", .cwd = "C:\\Users\\u\\projects\\pleroma-aeons\\horos" } });
    const from = f.st.get("horos").?;
    const r = try routing.resolveAddress(arena_state.allocator(), &f.st, from, "sabaoth");
    try expectRefused(r, .bad_route, "Aeons send no mail.");
    try testing.expectEqualStrings("Aeons send no mail.", r.refused.message);
}
