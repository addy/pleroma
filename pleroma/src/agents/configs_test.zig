const std = @import("std");
const builtin = @import("builtin");
const configs = @import("configs.zig");
const roles = @import("roles.zig");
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

test "no secrets in generated files" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const exe = "C:\\p\\pleroma.exe";
    var all: std.ArrayList([]const u8) = .empty;
    try all.append(a, try configs.claudeSettings(a, .archon, exe, "C:\\D\\shared"));
    try all.append(a, try configs.claudeSettings(a, .familiar, exe, "C:\\D\\shared"));
    try all.append(a, try configs.claudeApiSettings(a, exe, "C:\\D\\shared", null));
    try all.append(a, try configs.claudeMcp(a, exe));
    for (all.items) |b| {
        try testing.expect(std.mem.indexOf(u8, b, "PLEROMA_TOKEN") == null);
        try testing.expect(std.mem.indexOf(u8, b, "PLEROMA_AGENT") == null);
        try testing.expect(std.mem.indexOf(u8, b, "token") == null);
    }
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

test "the Archon's verify line fits the platform it runs on" {
    // Windows runs verify with cmd.exe; macOS and Linux with /bin/sh -c (verify.zig).
    try testing.expect(std.mem.indexOf(u8, roles.archon_windows, "a cmd.exe line") != null);
    try testing.expect(std.mem.indexOf(u8, roles.archon_windows, "tools.local.json") != null);
    try testing.expect(std.mem.indexOf(u8, roles.archon_posix, "/bin/sh -c") != null);
    for ([_][]const u8{ "cmd.exe", "tools.local.json", "C:\\", "zig.exe" }) |s| {
        try testing.expect(std.mem.indexOf(u8, roles.archon_posix, s) == null);
    }
    for ([_][]const u8{ roles.archon_windows, roles.archon_posix }) |t| {
        try testing.expect(std.mem.indexOf(u8, t, "{verify") == null);
        try testing.expect(std.mem.indexOf(u8, t, "full path") != null);
    }
    const native = if (@import("builtin").os.tag == .windows) roles.archon_windows else roles.archon_posix;
    try testing.expectEqualStrings(native, roles.archon);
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
    const api = try parse(a, try configs.claudeApiSettings(a, "C:\\p\\pleroma.exe", "C:\\D\\shared", null));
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
    try testing.expectError(error.UnsafePath, configs.claudeApiSettings(a, "C:\\%TEMP%\\p.exe", "C:\\D\\shared", null));
    try testing.expectError(error.UnsafePath, configs.claudeApiSettings(a, "", "C:\\D\\shared", null));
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
    const s = try configs.claudeSettingsWith(arena.allocator(), .aeon, "C:\\p\\pleroma.exe", "C:\\D\\shared", &.{"C:\\w\\a b"}, null);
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
    const with = try configs.claudeSettingsWith(a, .aeon, "C:\\p\\pleroma.exe", "C:\\D\\shared", &.{"C:\\w\\a b"}, null);
    try testing.expect(!std.mem.eql(u8, plain, with));
    try testing.expectEqualStrings(try withoutDirs(a, plain), try withoutDirs(a, with));
    // Still read-only: the same allow list, and no key helper.
    try testing.expect(std.mem.find(u8, with, "\"allow\":[\"mcp__pleroma__*\"]") != null);
    try testing.expect(std.mem.find(u8, with, "apiKeyHelper") == null);
}

// The settings main wrote before approvals, byte for byte: no gate must leave them so.
const golden_archon =
    \\{"hooks":{"PreToolUse":[{"matcher":"AskUserQuestion","hooks":[{"type":"command","command":"\"C:/p/pleroma.exe\" hook claude pre-tool"}]}],"PostToolUse":[{"hooks":[{"type":"command","command":"\"C:/p/pleroma.exe\" hook claude post-tool"}]}],"Stop":[{"hooks":[{"type":"command","command":"\"C:/p/pleroma.exe\" hook claude stop"}]}],"UserPromptSubmit":[{"hooks":[{"type":"command","command":"\"C:/p/pleroma.exe\" hook claude prompt"}]}]},"permissions":{"allow":["mcp__pleroma__*"],"additionalDirectories":["C:\\D\\shared"]},"crossSessionInbound":"refuse","promptSuggestionEnabled":false}
;
const golden_familiar =
    \\{"hooks":{"PreToolUse":[{"matcher":"AskUserQuestion","hooks":[{"type":"command","command":"\"C:/p/pleroma.exe\" hook claude pre-tool"}]}],"PostToolUse":[{"hooks":[{"type":"command","command":"\"C:/p/pleroma.exe\" hook claude post-tool"}]}],"Stop":[{"hooks":[{"type":"command","command":"\"C:/p/pleroma.exe\" hook claude stop"}]}]},"permissions":{"allow":["mcp__pleroma__*"],"additionalDirectories":["C:\\D\\shared"]},"crossSessionInbound":"refuse","promptSuggestionEnabled":false}
;

test "no gate, no change" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const exe = "C:\\p\\pleroma.exe";
    const shared = "C:\\D\\shared";
    try testing.expectEqualStrings(golden_archon, try configs.claudeSettings(a, .archon, exe, shared));
    try testing.expectEqualStrings(golden_familiar, try configs.claudeSettings(a, .familiar, exe, shared));
    // An Aeon's file has the Archon's events.
    try testing.expectEqualStrings(golden_archon, try configs.claudeSettings(a, .aeon, exe, shared));
    try testing.expectEqualStrings(golden_archon, try configs.claudeSettingsWith(a, .archon, exe, shared, &.{}, null));
    const api = try configs.claudeApiSettings(a, exe, shared, null);
    try testing.expect(std.mem.startsWith(u8, api, golden_familiar[0 .. golden_familiar.len - 1] ++ ",\"apiKeyHelper\":"));
    try testing.expect(std.mem.find(u8, api, "\"deny\"") == null);
    try testing.expect(std.mem.find(u8, api, "--gated") == null);
}

test "static_deny is the plan's list" {
    const want = [_][]const u8{
        "Bash(gh pr merge *)",         "Bash(gh pr comment *)",    "Bash(gh pr review *)",      "Bash(gh issue comment *)",
        "Bash(gh release create *)",   "Bash(gh release edit *)",  "Bash(gh release delete *)", "Bash(gh release upload *)",
        // The user's option b: five more gh commands go through pleroma_gh.
        "Bash(gh workflow run *)",     "Bash(gh run cancel *)",    "Bash(gh run rerun *)",      "Bash(gh pr close *)",
        "Bash(gh pr update-branch *)", "Bash(git push --force *)", "Bash(git push -f *)",       "Bash(git push --mirror *)",
        "Bash(pleroma approvals *)",   "Bash(pleroma approve *)",  "Bash(pleroma deny *)",      "Bash(pleroma revoke *)",
        "Bash(pleroma answer *)",
        // Controller ruling: while approvals is on, agents get Bash only.
             "PowerShell",
        // Final review I3: these run shell commands the Bash hook never sees.
                      "Monitor",                   "REPL",
    };
    try testing.expectEqual(want.len, configs.static_deny.len);
    for (want, 0..) |w, i| try testing.expectEqualStrings(w, configs.static_deny[i]);
}

const gate_deny = configs.static_deny ++ [_][]const u8{"mcp__github__merge_pull_request"};

/// gated carries gate_deny and the Bash hook after AskUserQuestion's; without the two it is
/// the ungated file.
fn expectGated(a: std.mem.Allocator, gated: []const u8, ungated: []const u8) !void {
    var v = try parse(a, gated);
    const perms = v.object.getPtr("permissions").?;
    const deny = perms.object.get("deny").?.array.items;
    try testing.expectEqual(gate_deny.len, deny.len);
    for (gate_deny, deny) |w, g| try testing.expectEqualStrings(w, g.string);
    try testing.expectEqualStrings("mcp__pleroma__*", perms.object.get("allow").?.array.items[0].string);

    const pre = v.object.getPtr("hooks").?.object.getPtr("PreToolUse").?;
    try testing.expectEqual(@as(usize, 2), pre.array.items.len);
    try testing.expectEqualStrings("AskUserQuestion", pre.array.items[0].object.get("matcher").?.string);
    const bash = pre.array.items[1].object;
    try testing.expectEqualStrings("Bash", bash.get("matcher").?.string);
    const hs = bash.get("hooks").?.array.items;
    try testing.expectEqual(@as(usize, 1), hs.len);
    const h = hs[0].object;
    try testing.expectEqualStrings("command", h.get("type").?.string);
    try testing.expectEqualStrings("\"C:/p/pleroma.exe\" hook claude pre-tool --gated", h.get("command").?.string);
    // Spike S2: exactly "block" (any other value drops the whole file), so a crash or a
    // timeout blocks.
    try testing.expectEqualStrings("block", h.get("onFailure").?.string);
    try testing.expectEqual(@as(i64, 15), h.get("timeout").?.integer);

    try testing.expect(perms.object.orderedRemove("deny"));
    _ = pre.array.orderedRemove(1);
    try testing.expectEqualStrings(ungated, try jsonText(a, v));
}

test "a gate adds deny rules and a fail-closed Bash hook" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const exe = "C:\\p\\pleroma.exe";
    const shared = "C:\\D\\shared";
    const gate: configs.Gate = .{ .deny = &gate_deny };
    for ([_]model.Role{ .archon, .familiar, .aeon }) |role| {
        try expectGated(a, try configs.claudeSettingsWith(a, role, exe, shared, &.{}, gate), try configs.claudeSettings(a, role, exe, shared));
    }
    try expectGated(a, try configs.claudeApiSettings(a, exe, shared, gate), try configs.claudeApiSettings(a, exe, shared, null));
    // Horos's review settings keep their folder.
    try expectGated(a, try configs.claudeSettingsWith(a, .aeon, exe, shared, &.{"C:\\w\\a b"}, gate), try configs.claudeSettingsWith(a, .aeon, exe, shared, &.{"C:\\w\\a b"}, null));
    // An empty deny list still gates Bash.
    const bare = try parse(a, try configs.claudeSettingsWith(a, .familiar, exe, shared, &.{}, .{ .deny = &.{} }));
    try testing.expectEqual(@as(usize, 0), bare.object.get("permissions").?.object.get("deny").?.array.items.len);
    try testing.expectEqual(@as(usize, 2), bare.object.get("hooks").?.object.get("PreToolUse").?.array.items.len);
}

test "gateFileRules: Read and Edit rules for the gate's files, in Claude Code's absolute form" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Final review I4. An Edit rule covers Write, MultiEdit and NotebookEdit (a rule naming
    // those with a path matches nothing); on Windows Claude Code matches C:\x as /c/x.
    const names = [_][]const u8{ "config.json", "approvals.on", "server.json", "adapters/**" };
    const Case = struct { data: []const u8, base: []const u8 };
    for ([_]Case{
        .{ .data = "C:\\Users\\me\\AppData\\Local\\pleroma", .base = "//c/Users/me/AppData/Local/pleroma" },
        .{ .data = "D:/data//pleroma/", .base = "//d/data/pleroma" },
        .{ .data = "/home/me/.local/share/pleroma", .base = "//home/me/.local/share/pleroma" },
        .{ .data = "C:\\Users\\O'Brien (2)\\Jos\u{e9}\\pleroma", .base = "//c/Users/O'Brien (2)/Jos\u{e9}/pleroma" },
    }) |case| {
        const got = try configs.gateFileRules(a, case.data);
        try testing.expectEqual(names.len * 2, got.len);
        for (names, 0..) |n, k| {
            try testing.expectEqualStrings(try std.fmt.allocPrint(a, "Read({s}/{s})", .{ case.base, n }), got[2 * k]);
            try testing.expectEqualStrings(try std.fmt.allocPrint(a, "Edit({s}/{s})", .{ case.base, n }), got[2 * k + 1]);
        }
    }
    // A path the rules can't name: not absolute (or a share), a . or .. folder, a gitignore
    // pattern character, a POSIX backslash, a control byte or a quote.
    for ([_][]const u8{ "", "pleroma", "./pleroma", "C:pleroma", "\\\\server\\share\\pleroma", "//server/share/pleroma", "C:\\x\\..\\pleroma", "/home/./pleroma", "/home/a*b", "/home/a?b", "/home/[x]", "/home/{a,b}", "/home/!x", "/home/x\\y", "/home/x\ny", "C:\\a\"b" }) |bad| {
        if (configs.gateFileRules(a, bad)) |got| {
            std.debug.print("{s}: {d} rules\n", .{ bad, got.len });
            return error.TestUnexpectedResult;
        } else |err| try testing.expectEqual(error.UnsafePath, err);
    }
}

test "denyToolName keeps names Claude Code reads as one rule" {
    for ([_][]const u8{ "mcp__github__merge_pull_request", "mcp__github", "mcp__github__*", "mcp__my-server__tool_x", "mcp__a__b*c", "WebFetch", "PowerShell" }) |name| {
        if (!configs.denyToolName(name)) std.debug.print("refused {s}\n", .{name});
        try testing.expect(configs.denyToolName(name));
    }
    for ([_][]const u8{ "", "mcp__", "mcp__x(foo)", "Bash(", "Bash(gh pr merge *)", "mcp__*", "mcp__a*__b", "mcp__a__b c", "mcp__a__b\"", "Web_Fetch", "web fetch", "mcp__a__b\n", "Read(./x)" }) |name| {
        if (configs.denyToolName(name)) std.debug.print("kept {s}\n", .{name});
        try testing.expect(!configs.denyToolName(name));
    }
}
