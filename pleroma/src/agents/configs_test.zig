const std = @import("std");
const builtin = @import("builtin");
const configs = @import("configs.zig");
const roles = @import("roles.zig");
const mcp = @import("../client/mcp.zig");
const model = @import("../core/model.zig");

const testing = std.testing;
const Value = std.json.Value;

fn parse(a: std.mem.Allocator, s: []const u8) !Value {
    return std.json.parseFromSliceLeaky(Value, a, s, .{ .allocate = .alloc_always });
}

fn str(v: Value) []const u8 {
    return v.string;
}

test "hookCommand quotes the exe" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const args: []const []const u8 = &.{ "hook", "claude", "stop" };
    try testing.expectEqualStrings("\"C:/Users/a b/pleroma.exe\" hook claude stop", try configs.hookCommand(a, .bash, "C:\\Users\\a b\\pleroma.exe", args));
    try testing.expectEqualStrings("\"C:\\Users\\a b\\pleroma.exe\" hook claude stop", try configs.hookCommand(a, .cmd, "C:\\Users\\a b\\pleroma.exe", args));
}

test "hookCommand refuses unsafe paths" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bad = [_][]const u8{ "C:\\x\"y.exe", "C:\\%TEMP%\\p.exe", "C:\\$x\\p.exe", "C:\\`x\\p.exe", "C:\\x\np.exe", "C:\\x\x7fp.exe", "" };
    for (bad) |exe| {
        try testing.expectError(error.UnsafePath, configs.hookCommand(a, .bash, exe, &.{"hook"}));
    }
}

fn hookCmd(v: Value, event: []const u8, idx: usize) []const u8 {
    return v.object.get("hooks").?.object.get(event).?.array.items[idx].object.get("hooks").?.array.items[0].object.get("command").?.string;
}

fn checkClaude(a: std.mem.Allocator, role: model.Role) !void {
    const v = try parse(a, try configs.claudeSettings(a, role, "C:\\p\\pleroma.exe", "C:\\D\\shared"));
    const hooks = v.object.get("hooks").?.object;
    // The shared folder comes in through settings, not --add-dir: Claude Code 2.1.332 asks to trust
    // every --add-dir folder outside a trusted one, each session, and stops the launch until answered.
    const perms = v.object.get("permissions").?.object;
    const dirs = perms.get("additionalDirectories").?.array.items;
    try testing.expectEqual(@as(usize, 1), dirs.len);
    try testing.expectEqualStrings("C:\\D\\shared", dirs[0].string);
    try testing.expectEqualStrings("mcp__pleroma__*", perms.get("allow").?.array.items[0].string);
    try testing.expectEqual(@as(usize, if (role == .archon) 4 else 3), hooks.count());
    try testing.expectEqualStrings("AskUserQuestion", hooks.get("PreToolUse").?.array.items[0].object.get("matcher").?.string);
    const cases = [_][2][]const u8{ .{ "PreToolUse", "hook claude pre-tool" }, .{ "PostToolUse", "hook claude post-tool" }, .{ "Stop", "hook claude stop" } };
    for (cases) |c| {
        const cmd = hookCmd(v, c[0], 0);
        try testing.expect(std.mem.startsWith(u8, cmd, "\"C:/p/pleroma.exe\""));
        try testing.expect(std.mem.endsWith(u8, cmd, c[1]));
        try testing.expectEqualStrings("command", hooks.get(c[0]).?.array.items[0].object.get("hooks").?.array.items[0].object.get("type").?.string);
    }
    if (role == .archon) {
        const cmd = hookCmd(v, "UserPromptSubmit", 0);
        try testing.expect(std.mem.endsWith(u8, cmd, "hook claude prompt"));
    } else try testing.expect(hooks.get("UserPromptSubmit") == null);
    const allow = v.object.get("permissions").?.object.get("allow").?.array;
    try testing.expectEqual(@as(usize, 1), allow.items.len);
    try testing.expectEqualStrings("mcp__pleroma__*", allow.items[0].string);
    try testing.expectEqualStrings("refuse", v.object.get("crossSessionInbound").?.string);
}

test "familiar settings" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try checkClaude(arena.allocator(), .familiar);
}

test "archon settings" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try checkClaude(arena.allocator(), .archon);
}

test "settings carry a shared path with spaces and non-ASCII" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const odd = "C:\\Users\\a b\\D \u{2726}\\shared";
    const v = try parse(a, try configs.claudeSettings(a, .archon, "C:\\p\\pleroma.exe", odd));
    try testing.expectEqualStrings(odd, v.object.get("permissions").?.object.get("additionalDirectories").?.array.items[0].string);
}

test "mcp inline json for custom harnesses" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const v = try parse(a, try configs.mcpInlineJson(a, "C:\\p\\pleroma.exe"));
    const s = v.object.get("mcpServers").?.object.get("pleroma").?.object;
    try testing.expectEqualStrings("local", s.get("type").?.string);
    try testing.expectEqualStrings("C:\\p\\pleroma.exe", s.get("command").?.string);
    try testing.expectEqualStrings("mcp", s.get("args").?.array.items[0].string);
    try testing.expectEqualStrings("*", s.get("tools").?.array.items[0].string);
}

test "mcp config" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const v = try parse(a, try configs.claudeMcp(a, "C:\\p\\pleroma.exe"));
    const s = v.object.get("mcpServers").?.object.get("pleroma").?.object;
    try testing.expectEqualStrings("C:\\p\\pleroma.exe", s.get("command").?.string);
    try testing.expectEqual(@as(usize, 1), s.get("args").?.array.items.len);
    try testing.expectEqualStrings("mcp", s.get("args").?.array.items[0].string);
    try testing.expect(s.get("env") == null);
}

test "agy plugin files" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const exe = "C:\\p\\pleroma.exe";
    const files = try configs.agyPluginFiles(a, exe);
    const names = [_][]const u8{ "plugin.json", "hooks.json", "mcp_config.json", ".gitignore" };
    try testing.expectEqual(names.len, files.len);
    for (names, files) |n, f| try testing.expectEqualStrings(n, f.name);

    const plugin = try parse(a, files[0].bytes);
    try testing.expectEqualStrings("pleroma", plugin.object.get("name").?.string);
    try testing.expectEqualStrings("0.1.0", plugin.object.get("version").?.string);

    const hooks = (try parse(a, files[1].bytes)).object.get("pleroma").?.object;
    try testing.expectEqual(@as(usize, 6), hooks.count());
    const flat = [_][2][]const u8{ .{ "SessionStart", "session-start" }, .{ "PreInvocation", "pre-invocation" }, .{ "PostInvocation", "post-invocation" }, .{ "Stop", "stop" } };
    for (flat) |c| {
        const arr = hooks.get(c[0]).?.array;
        try testing.expectEqual(@as(usize, 1), arr.items.len);
        try checkHandler(a, arr.items[0], c[1]);
    }
    const nested = [_][2][]const u8{ .{ "PreToolUse", "pre-tool" }, .{ "PostToolUse", "post-tool" } };
    for (nested) |c| {
        const arr = hooks.get(c[0]).?.array;
        try testing.expectEqual(@as(usize, 1), arr.items.len);
        try testing.expectEqualStrings("*", arr.items[0].object.get("matcher").?.string);
        const inner = arr.items[0].object.get("hooks").?.array;
        try testing.expectEqual(@as(usize, 1), inner.items.len);
        try checkHandler(a, inner.items[0], c[1]);
    }

    const srv = (try parse(a, files[2].bytes)).object.get("mcpServers").?.object.get("pleroma").?.object;
    try testing.expectEqualStrings(exe, srv.get("command").?.string);
    try testing.expectEqualStrings("mcp", srv.get("args").?.array.items[0].string);
    const tools = srv.get("tools").?.object;
    try testing.expectEqual(mcp.tool_names.len, tools.count());
    for (mcp.tool_names) |n| {
        const t = tools.get(n).?.object;
        try testing.expectEqual(@as(usize, 1), t.count());
        try testing.expectEqual(true, t.get("eager").?.bool);
    }
    try testing.expectEqualStrings("*\n", files[3].bytes);
}

fn checkHandler(a: std.mem.Allocator, h: Value, wire: []const u8) !void {
    try testing.expectEqualStrings("command", h.object.get("type").?.string);
    try testing.expectEqual(@as(i64, 30), h.object.get("timeout").?.integer);
    const exe_str = if (configs.agy_shell == .cmd) "C:\\p\\pleroma.exe" else "C:/p/pleroma.exe";
    const want = try std.fmt.allocPrint(a, "\"{s}\" hook agy {s}", .{ exe_str, wire });
    try testing.expectEqualStrings(want, h.object.get("command").?.string);
}

test "no secrets in generated files" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const exe = "C:\\p\\pleroma.exe";
    var all: std.ArrayList([]const u8) = .empty;
    try all.append(a, try configs.claudeSettings(a, .archon, exe, "C:\\D\\shared"));
    try all.append(a, try configs.claudeSettings(a, .familiar, exe, "C:\\D\\shared"));
    try all.append(a, try configs.claudeApiSettings(a, exe, "C:\\D\\shared"));
    try all.append(a, try configs.claudeMcp(a, exe));
    for (try configs.agyPluginFiles(a, exe)) |f| try all.append(a, f.bytes);
    for (all.items) |b| {
        try testing.expect(std.mem.indexOf(u8, b, "PLEROMA_TOKEN") == null);
        try testing.expect(std.mem.indexOf(u8, b, "PLEROMA_AGENT") == null);
        try testing.expect(std.mem.indexOf(u8, b, "token") == null);
    }
}

test "agy settings arg is valid json" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const v = try parse(arena.allocator(), configs.agy_settings_arg);
    try testing.expectEqualStrings("mcp(pleroma_pleroma/*)", v.object.get("permissions").?.object.get("allow").?.array.items[0].string);
}

test "role texts" {
    try testing.expect(std.mem.indexOf(u8, roles.archon, "pleroma_ask") != null);
    try testing.expect(std.mem.indexOf(u8, roles.archon, "pleroma_retire") == null);
    try testing.expect(std.mem.indexOf(u8, roles.archon, "Only the user retires") != null);
    for ([_][]const u8{ "pleroma_oracle with mode cast", "mode lot", "mode seed", "instead of asking the user" }) |s| {
        try testing.expect(std.mem.indexOf(u8, roles.archon, s) != null);
    }
    for ([_][]const u8{ "pleroma_verdict", "git worktree", "full path" }) |s| {
        try testing.expect(std.mem.indexOf(u8, roles.archon, s) != null);
    }
    try testing.expect(std.mem.indexOf(u8, roles.familiar, "held for review") != null);
    try testing.expect(std.mem.indexOf(u8, roles.familiar, "pleroma_done") != null);
    try testing.expect(std.mem.indexOf(u8, roles.familiar, "dispatched as a subagent to execute a specific task") != null);
    for (model.aeons) |k| try testing.expect(roles.aeonRole(k.id) != null);
    for ([_][]const u8{ "pleroma_verdict", "pleroma_codex_show", "send no mail", "end your turn" }) |s| {
        try testing.expect(std.mem.indexOf(u8, roles.aeon_horos, s) != null);
    }
    for ([_][]const u8{ "review: true", "Horos" }) |s| {
        try testing.expect(std.mem.indexOf(u8, roles.archon, s) != null);
    }
    try testing.expect(std.mem.indexOf(u8, roles.familiar, "Horos") != null);
    try testing.expect(std.mem.indexOf(u8, roles.familiar, "Horos's notes are wrong") != null);
    for ([_][]const u8{ roles.archon, roles.familiar, roles.aeon_horos }) |t| {
        try testing.expect(std.unicode.utf8ValidateSlice(t));
        try testing.expect(t.len < 8 * 1024);
    }
}

test "both Claude settings files turn prompt suggestions off" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    for ([_]model.Role{ .archon, .familiar }) |role| {
        const v = try parse(a, try configs.claudeSettings(a, role, "C:\\p\\pleroma.exe", "C:\\D\\shared"));
        try testing.expect(v.object.get("promptSuggestionEnabled").? == .bool);
        try testing.expect(!v.object.get("promptSuggestionEnabled").?.bool);
    }
}

fn jsonText(a: std.mem.Allocator, v: Value) ![]const u8 {
    return std.json.Stringify.valueAlloc(a, v, .{});
}

test "the API settings are the Familiar's plus the key helper" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fam = try parse(a, try configs.claudeSettings(a, .familiar, "C:\\p\\pleroma.exe", "C:\\D\\shared"));
    const api = try parse(a, try configs.claudeApiSettings(a, "C:\\p\\pleroma.exe", "C:\\D\\shared"));
    // Claude Code runs the helper under cmd on Windows, so the path keeps its backslashes there.
    const want = if (builtin.os.tag == .windows) "\"C:\\p\\pleroma.exe\" api-key" else "\"C:/p/pleroma.exe\" api-key";
    try testing.expectEqualStrings(want, api.object.get("apiKeyHelper").?.string);
    for ([_][]const u8{ "hooks", "permissions", "crossSessionInbound", "promptSuggestionEnabled" }) |k| {
        try testing.expectEqualStrings(try jsonText(a, fam.object.get(k).?), try jsonText(a, api.object.get(k).?));
    }
    try testing.expect(api.object.get("statusLine") == null);
    try testing.expect(api.object.get("env") == null);
    // The Familiar's keys in their order, then the helper.
    try testing.expectEqual(fam.object.count() + 1, api.object.count());
    for (fam.object.keys(), api.object.keys()[0..fam.object.count()]) |f, g| try testing.expectEqualStrings(f, g);
    try testing.expectEqualStrings("apiKeyHelper", api.object.keys()[fam.object.count()]);
    try testing.expectError(error.UnsafePath, configs.claudeApiSettings(a, "C:\\%TEMP%\\p.exe", "C:\\D\\shared"));
    try testing.expectError(error.UnsafePath, configs.claudeApiSettings(a, "", "C:\\D\\shared"));
}

test "an Aeon's settings deny the picker and report his prompt" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const s = try configs.claudeSettings(arena.allocator(), .aeon, "C:\\p\\pleroma.exe", "C:\\D\\shared");
    try testing.expect(std.mem.indexOf(u8, s, "AskUserQuestion") != null);
    try testing.expect(std.mem.indexOf(u8, s, "PostToolUse") != null);
    try testing.expect(std.mem.indexOf(u8, s, "Stop") != null);
    const v = try parse(arena.allocator(), s);
    try testing.expect(std.mem.endsWith(u8, hookCmd(v, "UserPromptSubmit", 0), "hook claude prompt"));
    try testing.expectEqual(@as(usize, 4), v.object.get("hooks").?.object.count());
    // His allow list is the MCP tools alone: dontAsk keeps his reads to his working folders (A3b's SX).
    // He never runs on a key helper (his billing is the subscription's).
    try testing.expect(std.mem.indexOf(u8, s, "\"allow\":[\"mcp__pleroma__*\"]") != null);
    try testing.expect(std.mem.indexOf(u8, s, "apiKeyHelper") == null);
}

test "extra directories follow shared" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const s = try configs.claudeSettingsWith(arena.allocator(), .aeon, "C:\\p\\pleroma.exe", "C:\\D\\shared", &.{"C:\\w\\a b"});
    try testing.expect(std.mem.find(u8, s, "\"additionalDirectories\":[\"C:\\\\D\\\\shared\",\"C:\\\\w\\\\a b\"]") != null);
}

fn withoutDirs(a: std.mem.Allocator, s: []const u8) ![]const u8 {
    var v = try parse(a, s);
    try testing.expect(v.object.getPtr("permissions").?.object.orderedRemove("additionalDirectories"));
    return std.json.Stringify.valueAlloc(a, v, .{});
}

test "an Aeon's settings with a folder differ only in additionalDirectories" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const plain = try configs.claudeSettings(a, .aeon, "C:\\p\\pleroma.exe", "C:\\D\\shared");
    const with = try configs.claudeSettingsWith(a, .aeon, "C:\\p\\pleroma.exe", "C:\\D\\shared", &.{"C:\\w\\a b"});
    try testing.expect(!std.mem.eql(u8, plain, with));
    try testing.expectEqualStrings(try withoutDirs(a, plain), try withoutDirs(a, with));
    // Still read-only: the same allow list, and no key helper.
    try testing.expect(std.mem.find(u8, with, "\"allow\":[\"mcp__pleroma__*\"]") != null);
    try testing.expect(std.mem.find(u8, with, "apiKeyHelper") == null);
}
