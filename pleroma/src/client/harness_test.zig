const std = @import("std");
const testing = std.testing;
const harness = @import("harness.zig");
const config = @import("../config.zig");

const gpa = testing.allocator;
const io = testing.io;
const Map = std.process.Environ.Map;

test "harness list, add preset, add custom, default, remove, and --json" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const data = try tmp.dir.realPathFileAlloc(io, ".", a);

    // Pre-populate an unknown top-level key to verify CLI saves preserve it too
    try tmp.dir.writeFile(io, .{ .sub_path = config.file_name, .data = "{\"api_billing\":{\"enabled\":false,\"budget_usd\":20}}\n" });

    var env = Map.init(gpa);
    defer env.deinit();
    try env.put("PLEROMA_DATA", data);

    // 1. list --json shows builtins + 4 presets
    const list0 = try harness.execute(a, io, &env, &.{ "list", "--json" });
    try testing.expectEqual(@as(u8, 0), list0.code);
    const v0 = try std.json.parseFromSliceLeaky(std.json.Value, a, list0.stdout, .{});
    try testing.expectEqual(true, v0.object.get("ok").?.bool);
    try testing.expectEqualStrings("claude", v0.object.get("default_agent").?.string);
    try testing.expectEqual(@as(usize, 6), v0.object.get("harnesses").?.array.items.len);

    // 2. add preset copilot
    const add_cp = try harness.execute(a, io, &env, &.{ "add", "copilot" });
    try testing.expectEqual(@as(u8, 0), add_cp.code);
    try testing.expect(std.mem.find(u8, add_cp.stdout, "Added preset harness 'copilot'") != null);

    // 3. add custom harness with flags
    const add_my = try harness.execute(a, io, &env, &.{
        "add", "mybot",
        "--cmd", "mybot -i {prompt}",
        "--resume", "mybot --resume -i {prompt}",
        "--model-flag", "--model",
        "--add-dir-flag", "--add-dir",
        "--glyph", "⚡",
        "--desc", "My custom bot",
    });
    try testing.expectEqual(@as(u8, 0), add_my.code);

    // 4. default copilot
    const def_cp = try harness.execute(a, io, &env, &.{ "default", "copilot" });
    try testing.expectEqual(@as(u8, 0), def_cp.code);
    try testing.expect(std.mem.find(u8, def_cp.stdout, "Default agent set to 'copilot'") != null);

    // 5. list human text shows default + enabled + custom
    const list_txt = try harness.execute(a, io, &env, &.{"list"});
    try testing.expectEqual(@as(u8, 0), list_txt.code);
    try testing.expect(std.mem.find(u8, list_txt.stdout, "Default agent: copilot") != null);
    try testing.expect(std.mem.find(u8, list_txt.stdout, "mybot") != null);
    try testing.expect(std.mem.find(u8, list_txt.stdout, "⚡") != null);

    // 6. remove copilot resets default_agent cleanly and refuses builtin
    const rm_builtin = try harness.execute(a, io, &env, &.{ "remove", "claude" });
    try testing.expectEqual(@as(u8, 1), rm_builtin.code);
    const rm_cp = try harness.execute(a, io, &env, &.{ "remove", "copilot", "--json" });
    try testing.expectEqual(@as(u8, 0), rm_cp.code);
    const v_rm = try std.json.parseFromSliceLeaky(std.json.Value, a, rm_cp.stdout, .{});
    try testing.expectEqualStrings("claude", v_rm.object.get("default_agent").?.string);

    // 7. Verify unknown key `api_billing` survived all CLI mutations
    const raw = try tmp.dir.readFileAlloc(io, config.file_name, a, .limited(64 * 1024));
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{});
    try testing.expectEqual(@as(i64, 20), parsed.object.get("api_billing").?.object.get("budget_usd").?.integer);
}

test "harness rejects bad subcommands, unknown presets without --cmd, and unenabled defaults" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const data = try tmp.dir.realPathFileAlloc(io, ".", a);
    var env = Map.init(gpa);
    defer env.deinit();
    try env.put("PLEROMA_DATA", data);

    try testing.expectEqual(@as(u8, 2), (try harness.execute(a, io, &env, &.{})).code);
    try testing.expectEqual(@as(u8, 2), (try harness.execute(a, io, &env, &.{"bogus"})).code);
    try testing.expectEqual(@as(u8, 1), (try harness.execute(a, io, &env, &.{ "add", "unknown-bot" })).code);
    try testing.expectEqual(@as(u8, 1), (try harness.execute(a, io, &env, &.{ "default", "copilot" })).code);
    try testing.expectEqual(@as(u8, 1), (try harness.execute(a, io, &env, &.{ "remove", "copilot" })).code);
}
