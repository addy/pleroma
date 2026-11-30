const std = @import("std");
const testing = std.testing;
const trust = @import("trust.zig");

fn parse(arena: std.mem.Allocator, text: []const u8) !std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{});
}

test "samePath ignores case, slash direction and a trailing separator" {
    try testing.expect(trust.samePath("C:\\Users\\A\\x", "c:/users/a/x/"));
    try testing.expect(!trust.samePath("C:\\x", "C:\\xy"));
}

test "within is root or under it" {
    try testing.expect(trust.within("C:\\a\\b", "C:\\a"));
    try testing.expect(trust.within("C:\\a\\b", "C:\\a\\b"));
    try testing.expect(!trust.within("C:\\ab", "C:\\a"));
    try testing.expect(!trust.within("C:\\a", "C:\\a\\b"));
}

test "claudeTrusted walks to an ancestor entry" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const yes = try parse(a, "{\"projects\":{\"C:/Users/alice/projects\":{\"hasTrustDialogAccepted\":true}}}");
    try testing.expect(trust.claudeTrusted(yes, "C:\\Users\\alice\\projects\\x\\y"));
    try testing.expect(!trust.claudeTrusted(yes, "C:\\Users\\alice\\other"));
    const no = try parse(a, "{\"projects\":{\"C:/Users/alice/projects\":{\"hasTrustDialogAccepted\":false}}}");
    try testing.expect(!trust.claudeTrusted(no, "C:\\Users\\alice\\projects"));
    try testing.expect(!trust.claudeTrusted(try parse(a, "{}"), "C:\\x"));
    try testing.expect(!trust.claudeTrusted(try parse(a, "[1]"), "C:\\x"));
    try testing.expect(!trust.claudeTrusted(try parse(a, "{\"projects\":3}"), "C:\\x"));
}

test "agyTrusted is exact" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const v = try parse(arena_state.allocator(), "{\"trustedWorkspaces\":[\"C:\\\\Users\\\\alice\\\\ws\"]}");
    try testing.expect(trust.agyTrusted(v, "c:/users/alice/ws"));
    try testing.expect(!trust.agyTrusted(v, "C:\\Users\\alice\\ws\\sub"));
    try testing.expect(!trust.agyTrusted(try parse(arena_state.allocator(), "{}"), "C:\\x"));
}

test "pluginListed finds pleroma in a listing over 64 KiB" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const pad: [60]u8 = @splat('x');
    var list: std.ArrayList(u8) = .empty;
    try list.append(a, '[');
    for (0..1000) |i| try list.print(a, "{{\"name\":\"plugin-{d}\",\"description\":\"{s}\"}},", .{ i, &pad });
    try list.appendSlice(a, "{\"name\":\"pleroma\"}]");
    try testing.expect(list.items.len > 64 * 1024);
    try testing.expect(trust.pluginListed(a, list.items, "pleroma"));
}

test "pluginListed reads leniently" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try testing.expect(trust.pluginListed(a, "[{\"name\":\"pleroma\",\"version\":\"0.1.0\"}]", "pleroma"));
    try testing.expect(trust.pluginListed(a, "{\"plugins\":[{\"name\":\"pleroma\"}]}", "pleroma"));
    try testing.expect(trust.pluginListed(a, "[\"pleroma\"]", "pleroma"));
    try testing.expect(!trust.pluginListed(a, "[]", "pleroma"));
    try testing.expect(!trust.pluginListed(a, "[{\"name\":\"pleroma-spike\"}]", "pleroma"));
    try testing.expect(!trust.pluginListed(a, "not json", "pleroma"));
    try testing.expect(!trust.pluginListed(a, "", "pleroma"));
}

test "adhdInstalled finds the user's skill or a project skill" {
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "skills");
    try tmp.dir.createDirPath(io, "work");
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const skills = try std.fs.path.join(a, &.{ root, "skills" });
    const work = try std.fs.path.join(a, &.{ root, "work" });
    try testing.expect(!trust.adhdInstalled(io, skills, work));
    try testing.expect(!trust.adhdInstalled(io, skills, null));
    // A project skill counts for its folder only.
    try tmp.dir.createDirPath(io, "work/.claude/skills/i-have-adhd");
    try tmp.dir.writeFile(io, .{ .sub_path = "work/.claude/skills/i-have-adhd/SKILL.md", .data = "x" });
    try testing.expect(trust.adhdInstalled(io, skills, work));
    try testing.expect(!trust.adhdInstalled(io, skills, null));
    // The user's skill counts anywhere; a folder named SKILL.md doesn't.
    try tmp.dir.createDirPath(io, "skills/i-have-adhd/SKILL.md");
    try testing.expect(!trust.adhdInstalled(io, skills, null));
    try tmp.dir.deleteDir(io, "skills/i-have-adhd/SKILL.md");
    try tmp.dir.writeFile(io, .{ .sub_path = "skills/i-have-adhd/SKILL.md", .data = "# skill" });
    try testing.expect(trust.adhdInstalled(io, skills, null));
    try testing.expect(trust.skillInstalled(io, skills, null, "i-have-adhd"));
    try testing.expect(!trust.skillInstalled(io, skills, null, "other-skill"));
    try testing.expect(!trust.skillInstalled(io, skills, null, ""));
}
