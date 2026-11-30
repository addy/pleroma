//! Adapter and brief files, each test in its own tmpDir.

const std = @import("std");
const files = @import("files.zig");
const configs = @import("configs.zig");
const roles = @import("roles.zig");
const billing_roles = @import("../billing/roles.zig");
const brief = @import("brief.zig");
const model = @import("../core/model.zig");

const testing = std.testing;
const io = testing.io;
const Dir = std.Io.Dir;

const exe = "C:\\p\\pleroma.exe";
const y2020: std.Io.Timestamp = .{ .nanoseconds = 1577836800 * std.time.ns_per_s };

const Tmp = struct {
    tmp: testing.TmpDir,
    path: []u8,

    fn init() !Tmp {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const p = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
        defer testing.allocator.free(p);
        return .{ .tmp = tmp, .path = try testing.allocator.dupe(u8, p) };
    }

    fn deinit(self: *Tmp) void {
        testing.allocator.free(self.path);
        self.tmp.cleanup();
    }

    fn sub(self: *Tmp, arena: std.mem.Allocator, rel: []const u8) ![]const u8 {
        return std.fs.path.join(arena, &.{ self.path, rel });
    }
};

fn setOld(dir: Dir, sub_path: []const u8) !void {
    // Dir.setTimestamps isn't implemented on Windows in Zig 0.17.1; the File one is.
    const f = try dir.openFile(io, sub_path, .{ .mode = .read_write });
    defer f.close(io);
    try f.setTimestamps(io, .{ .modify_timestamp = .{ .new = y2020 } });
}

fn mtime(dir: Dir, sub_path: []const u8) !i96 {
    return (try dir.statFile(io, sub_path, .{})).mtime.nanoseconds;
}

fn expectFile(dir: Dir, sub_path: []const u8, want: []const u8) !void {
    const got = try dir.readFileAlloc(io, sub_path, testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(want, got);
}

test "writeIfChanged writes once" {
    var t = try Tmp.init();
    defer t.deinit();
    try testing.expect(try files.writeIfChanged(io, t.tmp.dir, "a/b.txt", "one"));
    try setOld(t.tmp.dir, "a/b.txt");
    try testing.expect(!try files.writeIfChanged(io, t.tmp.dir, "a/b.txt", "one"));
    try testing.expectEqual(y2020.nanoseconds, try mtime(t.tmp.dir, "a/b.txt"));
    try testing.expect(try files.writeIfChanged(io, t.tmp.dir, "a/b.txt", "two"));
    try expectFile(t.tmp.dir, "a/b.txt", "two");
    try testing.expect(try files.writeIfChanged(io, t.tmp.dir, "a/b.txt", "twelve"));
    try expectFile(t.tmp.dir, "a/b.txt", "twelve");
}

const adapter_paths = [_][]const u8{
    "adapters/claude/archon-settings.json",
    "adapters/claude/familiar-settings.json",
    "adapters/claude/mcp.json",
    "adapters/roles/archon.md",
    "adapters/roles/familiar.md",
};

test "writeAdapters writes the Aeon's settings and role file" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var t = try Tmp.init();
    defer t.deinit();
    const shared = "C:\\D\\shared";
    try files.writeAdapters(arena, io, t.path, shared, exe);
    try expectFile(t.tmp.dir, "adapters/claude/aeon-settings.json", try configs.claudeSettings(arena, .aeon, exe, shared));
    try expectFile(t.tmp.dir, "adapters/roles/aeon-horos.md", roles.aeon_horos);
}

test "adapters land" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var t = try Tmp.init();
    defer t.deinit();
    const shared = "C:\\D\\shared";
    try files.writeAdapters(arena, io, t.path, shared, exe);
    try expectFile(t.tmp.dir, adapter_paths[0], try configs.claudeSettings(arena, .archon, exe, shared));
    try expectFile(t.tmp.dir, adapter_paths[1], try configs.claudeSettings(arena, .familiar, exe, shared));
    try expectFile(t.tmp.dir, adapter_paths[2], try configs.claudeMcp(arena, exe));
    try expectFile(t.tmp.dir, adapter_paths[3], roles.archon);
    try expectFile(t.tmp.dir, adapter_paths[4], roles.familiar);
    for (adapter_paths) |p| try setOld(t.tmp.dir, p);
    try files.writeAdapters(arena, io, t.path, shared, exe);
    for (adapter_paths) |p| try testing.expectEqual(y2020.nanoseconds, try mtime(t.tmp.dir, p));
}

test "brief path" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var t = try Tmp.init();
    defer t.deinit();
    const shared = try t.sub(arena, "shared");
    const got = try files.writeBrief(arena, io, shared, "sabaoth/fix-auth", "x");
    const want = try std.fs.path.join(arena, &.{ shared, "briefs", "sabaoth~fix-auth.md" });
    try testing.expectEqualStrings(want, got);
    try expectFile(t.tmp.dir, "shared/briefs/sabaoth~fix-auth.md", "x");
    try testing.expectError(error.InvalidAgentId, files.writeBrief(arena, io, shared, "Bad Id", "x"));
}

test "readSource limits" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var t = try Tmp.init();
    defer t.deinit();
    const big = try arena.alloc(u8, brief.max_source_bytes + 1);
    @memset(big, 'a');
    try t.tmp.dir.writeFile(io, .{ .sub_path = "ok.md", .data = big[0..brief.max_source_bytes] });
    try t.tmp.dir.writeFile(io, .{ .sub_path = "big.md", .data = big });
    const ok = try files.readSource(arena, io, try t.sub(arena, "ok.md"));
    try testing.expectEqual(@as(usize, brief.max_source_bytes), ok.len);
    try testing.expectError(error.TooLarge, files.readSource(arena, io, try t.sub(arena, "big.md")));
    try testing.expectError(error.FileNotFound, files.readSource(arena, io, try t.sub(arena, "none.md")));
}

test "writeAdapters writes the API settings, and the API lines only with the module on" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var t = try Tmp.init();
    defer t.deinit();
    const shared = "C:\\D\\shared";
    const archon_settings = try configs.claudeSettings(arena, .archon, exe, shared);
    const familiar_settings = try configs.claudeSettings(arena, .familiar, exe, shared);

    try files.writeAdapters(arena, io, t.path, shared, exe);
    try expectFile(t.tmp.dir, "adapters/claude/familiar-api-settings.json", try configs.claudeApiSettings(arena, exe, shared));
    try expectFile(t.tmp.dir, "adapters/roles/archon.md", roles.archon);
    try expectFile(t.tmp.dir, "adapters/claude/archon-settings.json", archon_settings);
    try expectFile(t.tmp.dir, "adapters/claude/familiar-settings.json", familiar_settings);

    try t.tmp.dir.writeFile(io, .{ .sub_path = "config.json", .data = "{\"api_billing\":{\"enabled\":true}}" });
    try files.writeAdapters(arena, io, t.path, shared, exe);
    const got = try t.tmp.dir.readFileAlloc(io, "adapters/roles/archon.md", arena, .limited(1 << 20));
    try testing.expect(std.mem.endsWith(u8, got, billing_roles.archon_lines));
    try testing.expectEqualStrings(roles.archon ++ "\n" ++ billing_roles.archon_lines, got);
    try expectFile(t.tmp.dir, "adapters/claude/archon-settings.json", archon_settings);
    try expectFile(t.tmp.dir, "adapters/claude/familiar-settings.json", familiar_settings);

    // Off again: the section goes at the next write.
    try t.tmp.dir.writeFile(io, .{ .sub_path = "config.json", .data = "{\"api_billing\":{\"enabled\":false}}" });
    try files.writeAdapters(arena, io, t.path, shared, exe);
    try expectFile(t.tmp.dir, "adapters/roles/archon.md", roles.archon);
}
