//! Adapter and brief files, each test in its own tmpDir.

const std = @import("std");
const files = @import("files.zig");
const configs = @import("configs.zig");
const roles = @import("roles.zig");
const billing_roles = @import("../billing/roles.zig");
const brief = @import("brief.zig");
const log = @import("../log.zig");
const model = @import("../core/model.zig");
const approvals_config = @import("../approvals/config.zig");
const approvals_roles = @import("../approvals/roles.zig");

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
    try expectFile(t.tmp.dir, "adapters/claude/familiar-api-settings.json", try configs.claudeApiSettings(arena, exe, shared, null));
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

test "writeAdapters gates every role while approvals is on" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var t = try Tmp.init();
    defer t.deinit();
    const shared = "C:\\D\\shared";
    const settings = [_][]const u8{ "adapters/claude/archon-settings.json", "adapters/claude/familiar-settings.json", "adapters/claude/familiar-api-settings.json", "adapters/claude/aeon-settings.json" };

    try approvals_config.setSwitch(io, t.path, true);
    try t.tmp.dir.writeFile(io, .{ .sub_path = "config.json", .data = "{\"approvals\":{\"deny_tools\":[\"mcp__github__merge_pull_request\"]}}" });
    try files.writeAdapters(arena, io, t.path, shared, exe);
    const deny = try std.mem.concat(arena, []const u8, &.{ &configs.static_deny, try configs.gateFileRules(arena, t.path), &.{"mcp__github__merge_pull_request"} });
    const gate: configs.Gate = .{ .deny = deny };
    try expectFile(t.tmp.dir, settings[0], try configs.claudeSettingsWith(arena, .archon, exe, shared, &.{}, gate));
    try expectFile(t.tmp.dir, settings[1], try configs.claudeSettingsWith(arena, .familiar, exe, shared, &.{}, gate));
    try expectFile(t.tmp.dir, settings[2], try configs.claudeApiSettings(arena, exe, shared, gate));
    try expectFile(t.tmp.dir, settings[3], try configs.claudeSettingsWith(arena, .aeon, exe, shared, &.{}, gate));
    for (settings) |p| {
        const got = try t.tmp.dir.readFileAlloc(io, p, arena, .limited(1 << 20));
        try testing.expect(std.mem.find(u8, got, "\"deny\":[\"Bash(gh pr merge *)\"") != null);
        try testing.expect(std.mem.find(u8, got, "\"mcp__github__merge_pull_request\"]") != null);
        try testing.expect(std.mem.find(u8, got, "hook claude pre-tool --gated") != null);
        try testing.expect(std.mem.find(u8, got, "\"PowerShell\"") != null);
        // Final review I4: Claude's file tools stay off the rules and the settings.
        try testing.expect(std.mem.find(u8, got, "/config.json)\"") != null);
        try testing.expect(std.mem.find(u8, got, "/adapters/**)\"") != null);
    }
    const got_gate = (try files.approvalsGate(arena, io, t.path)).?;
    try testing.expectEqual(deny.len, got_gate.deny.len);
    for (deny, got_gate.deny) |w, g| try testing.expectEqualStrings(w, g);

    // Off: the marker goes, and the next write is today's files.
    try approvals_config.setSwitch(io, t.path, false);
    try files.writeAdapters(arena, io, t.path, shared, exe);
    try expectFile(t.tmp.dir, settings[0], try configs.claudeSettings(arena, .archon, exe, shared));
    try expectFile(t.tmp.dir, settings[1], try configs.claudeSettings(arena, .familiar, exe, shared));
    try expectFile(t.tmp.dir, settings[2], try configs.claudeApiSettings(arena, exe, shared, null));
    try expectFile(t.tmp.dir, settings[3], try configs.claudeSettings(arena, .aeon, exe, shared));
    try testing.expect(try files.approvalsGate(arena, io, t.path) == null);
}

test "a config approvals can't read still gates, with the built-in rules alone" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var t = try Tmp.init();
    defer t.deinit();
    const shared = "C:\\D\\shared";
    try approvals_config.setSwitch(io, t.path, true);
    try t.tmp.dir.writeFile(io, .{ .sub_path = "config.json", .data = "{not json" });
    try files.writeAdapters(arena, io, t.path, shared, exe);
    const deny = try std.mem.concat(arena, []const u8, &.{ &configs.static_deny, try configs.gateFileRules(arena, t.path) });
    try expectFile(t.tmp.dir, "adapters/claude/archon-settings.json", try configs.claudeSettingsWith(arena, .archon, exe, shared, &.{}, .{ .deny = deny }));
    const got = try t.tmp.dir.readFileAlloc(io, "adapters/claude/archon-settings.json", arena, .limited(1 << 20));
    try testing.expect(std.mem.find(u8, got, "\"deny\":[\"Bash(gh pr merge *)\"") != null);
    try testing.expect(std.mem.find(u8, got, "hook claude pre-tool --gated") != null);
}

test "the GitHub lines follow the approvals switch" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var t = try Tmp.init();
    defer t.deinit();
    const shared = "C:\\D\\shared";

    try files.writeAdapters(arena, io, t.path, shared, exe);
    try expectFile(t.tmp.dir, "adapters/roles/archon.md", roles.archon);
    try expectFile(t.tmp.dir, "adapters/roles/familiar.md", roles.familiar);

    try approvals_config.setSwitch(io, t.path, true);
    try files.writeAdapters(arena, io, t.path, shared, exe);
    try expectFile(t.tmp.dir, "adapters/roles/archon.md", roles.archon ++ "\n" ++ approvals_roles.archon_approvals);
    const familiar = try t.tmp.dir.readFileAlloc(io, "adapters/roles/familiar.md", arena, .limited(1 << 20));
    try testing.expect(std.mem.endsWith(u8, familiar, approvals_roles.familiar_approvals));
    try testing.expectEqualStrings(roles.familiar ++ approvals_roles.familiar_approvals, familiar);
    // An Aeon's role is his own.
    try expectFile(t.tmp.dir, "adapters/roles/aeon-horos.md", roles.aeon_horos);

    // With the API module on too, the GitHub section comes after the API one.
    try t.tmp.dir.writeFile(io, .{ .sub_path = "config.json", .data = "{\"api_billing\":{\"enabled\":true}}" });
    try files.writeAdapters(arena, io, t.path, shared, exe);
    try expectFile(t.tmp.dir, "adapters/roles/archon.md", roles.archon ++ "\n" ++ billing_roles.archon_lines ++ "\n" ++ approvals_roles.archon_approvals);

    // Off: both sections of approvals go at the next write.
    try approvals_config.setSwitch(io, t.path, false);
    try files.writeAdapters(arena, io, t.path, shared, exe);
    try expectFile(t.tmp.dir, "adapters/roles/archon.md", roles.archon ++ "\n" ++ billing_roles.archon_lines);
    try expectFile(t.tmp.dir, "adapters/roles/familiar.md", roles.familiar);
}

test "the GitHub lines name the tools and forbid wrapping a gated command" {
    const archon = approvals_roles.archon_approvals;
    try testing.expect(std.mem.startsWith(u8, archon, "## GitHub actions"));
    for ([_][]const u8{ "pleroma_merge", "pleroma_comment", "pleroma_review", "pleroma_release", "pleroma_tag", "pleroma_push", "pleroma_api", "pleroma_gh", "by mail", "never retry a denied command another way", "--force-with-lease", "with its exact text" }) |s| {
        try testing.expect(std.mem.find(u8, archon, s) != null);
    }
    const familiar = approvals_roles.familiar_approvals;
    try testing.expect(std.mem.find(u8, familiar, "## GitHub actions") != null);
    try testing.expect(std.mem.find(u8, familiar, "pleroma_send") != null);
    // The five gh commands Pleroma runs are named in every text, the gate-only ones too.
    for ([_][]const u8{ archon, familiar, approvals_roles.archon_gate_only, approvals_roles.familiar_gate_only }) |text| {
        for ([_][]const u8{ "workflow run", "run cancel", "run rerun", "pr close", "pr update-branch" }) |s| {
            try testing.expect(std.mem.find(u8, text, s) != null);
        }
    }
    // Work feedback: the gate reads only the command line, so wrapping one is forbidden in both.
    for ([_][]const u8{ archon, familiar }) |text| {
        try testing.expect(std.mem.find(u8, text, "Never put a gated gh or git command in a script, alias or function") != null);
        try testing.expect(std.mem.find(u8, text, "the gate reads only the command line you run") != null);
        try testing.expect(std.unicode.utf8ValidateSlice(text));
        try testing.expect(text.len < 2048);
    }
}

test "deny_tools that aren't tool names are logged and left out" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var t = try Tmp.init();
    defer t.deinit();
    const shared = "C:\\D\\shared";
    var mem = log.MemoryLog.init(testing.allocator);
    defer mem.deinit();
    try approvals_config.setSwitch(io, t.path, true);
    try t.tmp.dir.writeFile(io, .{ .sub_path = "config.json", .data = "{\"approvals\":{\"deny_tools\":[\"mcp__github__merge_pull_request\",\"mcp__x(foo)\",\"Bash(\",\"WebFetch\",\"\"]}}" });
    try files.writeAdaptersWith(arena, io, t.path, shared, exe, mem.log());
    const deny = try std.mem.concat(arena, []const u8, &.{ &configs.static_deny, try configs.gateFileRules(arena, t.path), &.{ "mcp__github__merge_pull_request", "WebFetch" } });
    try expectFile(t.tmp.dir, "adapters/claude/archon-settings.json", try configs.claudeSettingsWith(arena, .archon, exe, shared, &.{}, .{ .deny = deny }));
    const got = try t.tmp.dir.readFileAlloc(io, "adapters/claude/familiar-settings.json", arena, .limited(1 << 20));
    try testing.expect(std.mem.find(u8, got, "mcp__x(foo)") == null);
    try testing.expect(std.mem.find(u8, got, "\"Bash(\"") == null);
    try testing.expect(std.mem.find(u8, got, "\"Bash(gh pr merge *)\"") != null);
    try testing.expect(mem.contains("mcp__x(foo)"));
    try testing.expect(mem.contains("\"Bash(\""));
    try testing.expect(!mem.contains("WebFetch"));
    // The review settings' gate drops them too.
    const g = (try files.approvalsGate(arena, io, t.path)).?;
    try testing.expectEqual(deny.len, g.deny.len);
    for (deny, g.deny) |w, d| try testing.expectEqualStrings(w, d);
}

test "while approvals is on, a data folder the file rules can't name fails the write" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var t = try Tmp.init();
    defer t.deinit();
    const shared = "C:\\D\\shared";
    // '[' is gitignore syntax: rather than settings without the file rules, none.
    const data = try std.fs.path.join(arena, &.{ t.path, "da[ta]" });
    try approvals_config.setSwitch(io, data, true);
    try testing.expectError(error.UnsafePath, files.writeAdapters(arena, io, data, shared, exe));
    try testing.expectError(error.UnsafePath, files.approvalsGate(arena, io, data));
    try testing.expectError(error.FileNotFound, t.tmp.dir.access(io, "da[ta]/adapters/claude/archon-settings.json", .{}));
    // Off, the same folder writes as before.
    try approvals_config.setSwitch(io, data, false);
    try files.writeAdapters(arena, io, data, shared, exe);
}

test "the GitHub lines say the user does gated actions while requests are off" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var t = try Tmp.init();
    defer t.deinit();
    const shared = "C:\\D\\shared";

    try approvals_config.setSwitch(io, t.path, true);
    try t.tmp.dir.writeFile(io, .{ .sub_path = "config.json", .data = "{\"approvals\":{\"requests\":false}}" });
    try files.writeAdapters(arena, io, t.path, shared, exe);
    try expectFile(t.tmp.dir, "adapters/roles/archon.md", roles.archon ++ "\n" ++ approvals_roles.archon_gate_only);
    try expectFile(t.tmp.dir, "adapters/roles/familiar.md", roles.familiar ++ approvals_roles.familiar_gate_only);
    // A Familiar still mails its Archon, but neither text names a request tool.
    try testing.expect(std.mem.find(u8, approvals_roles.archon_gate_only, "pleroma_") == null);
    for ([_][]const u8{ approvals_roles.archon_gate_only, approvals_roles.familiar_gate_only }) |text| {
        try testing.expect(std.mem.find(u8, text, "pleroma_merge") == null);
        try testing.expect(std.mem.find(u8, text, "pleroma_api") == null);
        try testing.expect(std.mem.find(u8, text, "by hand") != null);
    }

    // Back on: the request lines return.
    try t.tmp.dir.writeFile(io, .{ .sub_path = "config.json", .data = "{\"approvals\":{\"requests\":true}}" });
    try files.writeAdapters(arena, io, t.path, shared, exe);
    try expectFile(t.tmp.dir, "adapters/roles/archon.md", roles.archon ++ "\n" ++ approvals_roles.archon_approvals);
}

test "writeAdapters writes proteus direct MCP config and renders configured harnesses in archon.md" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var t = try Tmp.init();
    defer t.deinit();
    const shared = "C:\\D\\shared";

    try files.writeAdapters(arena, io, t.path, shared, exe);
    const pmcp = try t.tmp.dir.readFileAlloc(io, "adapters/proteus/mcp.json", arena, .limited(64 * 1024));
    try testing.expect(std.mem.find(u8, pmcp, "\"command\":\"/C/p/pleroma.exe\"") != null);
    try testing.expect(std.mem.find(u8, pmcp, "\"expose\":\"direct\"") != null);
    try testing.expect(std.mem.find(u8, pmcp, "\"args\":[\"mcp\"]") != null);
    try testing.expectEqualStrings("/usr/local/bin/pleroma", try configs.proteusExePath(arena, "/usr/local/bin/pleroma"));
    const agy_agent = try t.tmp.dir.readFileAlloc(io, "adapters/agy/agent-settings.json", arena, .limited(64 * 1024));
    try testing.expectEqualStrings(try configs.agyAgentSettings(arena), agy_agent);
    try testing.expect(std.mem.find(u8, agy_agent, "\"mcp(pleroma/*)\"") != null);
    const agy_aeon = try t.tmp.dir.readFileAlloc(io, "adapters/agy/aeon-settings.json", arena, .limited(64 * 1024));
    try testing.expectEqualStrings(try configs.agyAeonSettings(arena), agy_aeon);
    try testing.expect(std.mem.find(u8, agy_aeon, "\"allowNonWorkspaceAccess\":false") != null);
    try testing.expect(std.mem.find(u8, agy_aeon, "\"mcp(pleroma/*)\"") != null);
    try testing.expect(std.mem.find(u8, agy_aeon, "\"write_file(*)\"") != null);
    try testing.expect(std.mem.find(u8, agy_aeon, "\"command(*)\"") != null);

    try t.tmp.dir.writeFile(io, .{ .sub_path = "config.json", .data = "{\"default_agent\":\"agy\",\"default_familiar\":\"proteus\",\"harnesses\":{\"agy\":\"preset:agy\",\"proteus\":\"preset:proteus\"}}\n" });
    try files.writeAdapters(arena, io, t.path, shared, exe);
    const archon = try t.tmp.dir.readFileAlloc(io, "adapters/roles/archon.md", arena, .limited(64 * 1024));
    try testing.expect(std.mem.find(u8, archon, "## Configured harnesses") != null);
    try testing.expect(std.mem.find(u8, archon, "Default Familiar harness: `proteus`") != null);
    try testing.expect(std.mem.find(u8, archon, "`agy`") != null);
    try testing.expect(std.mem.find(u8, archon, "`proteus`") != null);
}
