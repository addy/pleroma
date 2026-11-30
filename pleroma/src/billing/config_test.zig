const std = @import("std");
const testing = std.testing;
const config = @import("config.zig");
const money = @import("money.zig");

const gpa = testing.allocator;
const io = testing.io;
const Map = std.process.Environ.Map;
const Value = std.json.Value;

/// A temporary data folder, with its absolute path.
const Tmp = struct {
    tmp: testing.TmpDir,
    root: []u8,

    fn init() !Tmp {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const dir_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(dir_path);
        return .{ .tmp = tmp, .root = try std.fs.path.join(gpa, &.{ dir_path, "data" }) };
    }

    fn deinit(self: *Tmp) void {
        gpa.free(self.root);
        self.tmp.cleanup();
    }

    fn put(self: *Tmp, bytes: []const u8) !void {
        var dir = try std.Io.Dir.cwd().createDirPathOpen(io, self.root, .{});
        defer dir.close(io);
        const f = try dir.createFile(io, config.file_name, .{});
        defer f.close(io);
        try f.writeStreamingAll(io, bytes);
    }

    fn read(self: *Tmp, arena: std.mem.Allocator) ![]u8 {
        var dir = try std.Io.Dir.cwd().openDir(io, self.root, .{});
        defer dir.close(io);
        return dir.readFileAlloc(io, config.file_name, arena, .limited(1 << 20));
    }

    fn parsed(self: *Tmp, arena: std.mem.Allocator) !Value {
        return std.json.parseFromSliceLeaky(Value, arena, try self.read(arena), .{});
    }
};

test "the module is off unless config.json or the environment turns it on" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = try Tmp.init();
    defer tmp.deinit();
    var env: Map = .init(gpa);
    defer env.deinit();

    const none = config.load(a, io, &env, tmp.root);
    try testing.expectEqual(false, none.enabled);
    try testing.expectEqual(money.default_budget_musd, none.budget_musd);
    try testing.expectEqual(@as(u64, 100_000_000), none.budget_musd);
    try testing.expectEqual(config.Source.default, none.source);
    try testing.expectEqual(@as(?[]const u8, null), none.problem);

    // "1" with no file turns it on; "yes" is ignored.
    try env.put(config.env_var, "1");
    const env_on = config.load(a, io, &env, tmp.root);
    try testing.expectEqual(true, env_on.enabled);
    try testing.expectEqual(config.Source.env, env_on.source);
    try env.put(config.env_var, "yes");
    const yes = config.load(a, io, &env, tmp.root);
    try testing.expectEqual(false, yes.enabled);
    try testing.expectEqual(config.Source.default, yes.source);

    try tmp.put("{\"api_billing\":{\"enabled\":true,\"budget_usd\":150}}");
    const on = config.load(a, io, &env, tmp.root);
    try testing.expectEqual(true, on.enabled);
    try testing.expectEqual(@as(u64, 150_000_000), on.budget_musd);
    try testing.expectEqual(config.Source.config, on.source);
    try testing.expectEqual(@as(?[]const u8, null), on.problem);

    try env.put(config.env_var, "0");
    const off = config.load(a, io, &env, tmp.root);
    try testing.expectEqual(false, off.enabled);
    try testing.expectEqual(@as(u64, 150_000_000), off.budget_musd);
    try testing.expectEqual(config.Source.env, off.source);
}

test "a bad config.json gives the defaults and says why, and is never overwritten" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = try Tmp.init();
    defer tmp.deinit();
    var env: Map = .init(gpa);
    defer env.deinit();
    const path = try std.fs.path.join(a, &.{ tmp.root, config.file_name });

    try tmp.put("{not json");
    const bad = config.load(a, io, &env, tmp.root);
    try testing.expectEqual(false, bad.enabled);
    try testing.expectEqual(money.default_budget_musd, bad.budget_musd);
    try testing.expect(std.mem.indexOf(u8, bad.problem.?, path) != null);

    try tmp.put("{\"api_billing\":{\"enabled\":true,\"budget_usd\":\"lots\"}}");
    const lots = config.load(a, io, &env, tmp.root);
    try testing.expectEqual(false, lots.enabled);
    try testing.expectEqual(money.default_budget_musd, lots.budget_musd);
    try testing.expect(std.mem.indexOf(u8, lots.problem.?, "budget_usd") != null);
    try testing.expect(std.mem.indexOf(u8, lots.problem.?, path) != null);

    try tmp.put("{\"api_billing\":{\"budget_usd\":1000001}}");
    try testing.expect(std.mem.indexOf(u8, config.load(a, io, &env, tmp.root).problem.?, "budget_usd") != null);

    try tmp.put("{\"api_billing\":{\"enabled\":\"yes\"}}");
    try testing.expect(std.mem.indexOf(u8, config.load(a, io, &env, tmp.root).problem.?, "enabled") != null);

    try tmp.put("[1,2]");
    try testing.expect(config.load(a, io, &env, tmp.root).problem != null);
    try testing.expectError(error.BadConfig, config.setEnabled(a, io, tmp.root, true));
    try testing.expectError(error.BadConfig, config.setBudget(a, io, tmp.root, 5_000_000));
    try testing.expectEqualStrings("[1,2]", try tmp.read(a));

    try tmp.put("{not json");
    try testing.expectError(error.BadConfig, config.setEnabled(a, io, tmp.root, true));
    try testing.expectEqualStrings("{not json", try tmp.read(a));
}

test "writes keep every other key" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = try Tmp.init();
    defer tmp.deinit();

    // With no file (and no data folder yet), the write makes just the one field.
    try config.setEnabled(a, io, tmp.root, true);
    {
        const v = try tmp.parsed(a);
        try testing.expectEqual(@as(usize, 1), v.object.count());
        const ab = v.object.get("api_billing").?.object;
        try testing.expectEqual(@as(usize, 1), ab.count());
        try testing.expectEqual(true, ab.get("enabled").?.bool);
    }

    try tmp.put("{\"default_agent\":\"claude\",\"harnesses\":{\"mybot\":\"mybot -i {prompt}\"},\"ui\":{\"mode\":\"none\",\"web_dir\":\"/srv/ui\"},\"api_billing\":{\"enabled\":false,\"note\":\"x\"}}");
    try config.setEnabled(a, io, tmp.root, true);
    try config.setBudget(a, io, tmp.root, 12_500_000);
    {
        const v = try tmp.parsed(a);
        const keys = v.object.keys();
        try testing.expectEqual(@as(usize, 4), keys.len);
        try testing.expectEqualStrings("default_agent", keys[0]);
        try testing.expectEqualStrings("harnesses", keys[1]);
        try testing.expectEqualStrings("ui", keys[2]);
        try testing.expectEqualStrings("api_billing", keys[3]);
        try testing.expectEqualStrings("claude", v.object.get("default_agent").?.string);
        const h = v.object.get("harnesses").?.object;
        try testing.expectEqual(@as(usize, 1), h.count());
        try testing.expectEqualStrings("mybot -i {prompt}", h.get("mybot").?.string);
        const u = v.object.get("ui").?.object;
        try testing.expectEqualStrings("none", u.get("mode").?.string);
        try testing.expectEqualStrings("/srv/ui", u.get("web_dir").?.string);
        const ab = v.object.get("api_billing").?.object;
        const ab_keys = ab.keys();
        try testing.expectEqual(@as(usize, 3), ab_keys.len);
        try testing.expectEqualStrings("enabled", ab_keys[0]);
        try testing.expectEqualStrings("note", ab_keys[1]);
        try testing.expectEqualStrings("budget_usd", ab_keys[2]);
        try testing.expectEqual(true, ab.get("enabled").?.bool);
        try testing.expectEqualStrings("x", ab.get("note").?.string);
        try testing.expectEqual(@as(f64, 12.5), ab.get("budget_usd").?.float);
    }

    // Indented by 2.
    try testing.expect(std.mem.indexOf(u8, try tmp.read(a), "\n  \"default_agent\"") != null);

    try config.setBudget(a, io, tmp.root, 100_000_000);
    try testing.expect(std.mem.indexOf(u8, try tmp.read(a), "\"budget_usd\": 100\n") != null);
    try testing.expectEqual(@as(i64, 100), (try tmp.parsed(a)).object.get("api_billing").?.object.get("budget_usd").?.integer);

    // What it wrote, it reads back.
    var env: Map = .init(gpa);
    defer env.deinit();
    const back = config.load(a, io, &env, tmp.root);
    try testing.expectEqual(true, back.enabled);
    try testing.expectEqual(@as(u64, 100_000_000), back.budget_musd);
    try testing.expectEqual(config.Source.config, back.source);
}
