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
