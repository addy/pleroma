const std = @import("std");
const builtin = @import("builtin");
const recipe = @import("recipe.zig");
const config = @import("../config.zig");
const configs = @import("configs.zig");
const codex = @import("../core/codex.zig");
const event = @import("../core/event.zig");
const State = @import("../core/state.zig").State;

const testing = std.testing;
const is_win = builtin.os.tag == .windows;
const sep = std.fs.path.sep_str;

const exes: recipe.Exes = .{
    .pleroma = if (is_win) "C:\\p\\pleroma.exe" else "/p/pleroma",
    .claude = if (is_win) "C:\\c\\claude.exe" else "/c/claude",
    .agy = if (is_win) "C:\\g\\agy.exe" else "/g/agy",
};
const data_root = if (is_win) "C:\\D" else "/D";
const shared_root = data_root ++ sep ++ "shared";
const dirs: recipe.Dirs = .{ .data = data_root, .shared = shared_root };
const cwd_root = if (is_win) "C:\\w" else "/w";
const sid = "11111111-1111-4111-8111-111111111111";
const archon: recipe.Agent = .{ .id = "sabaoth", .name = "Sabaoth", .role = .archon, .kind = .claude, .archon_id = "sabaoth", .cwd = cwd_root, .session_id = sid };

fn expectArgv(want: []const []const u8, got: []const []const u8) !void {
    try testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try testing.expectEqualStrings(w, g);
}

test "archon start argv" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const got = try recipe.argv(arena.allocator(), exes, dirs, archon, .start, null);
    try expectArgv(&.{
        exes.pleroma, "exec", "--env", "PLEROMA_DATA=" ++ data_root, "sabaoth", "--", exes.claude, "--session-id", sid, "--name", "Sabaoth",
        "--permission-mode", "auto", "--settings", data_root ++ sep ++ "adapters" ++ sep ++ "claude" ++ sep ++ "archon-settings.json",
        "--mcp-config", data_root ++ sep ++ "adapters" ++ sep ++ "claude" ++ sep ++ "mcp.json",
        "--disallowedTools", "SendMessage,ListAgents", "--append-system-prompt-file", data_root ++ sep ++ "adapters" ++ sep ++ "roles" ++ sep ++ "archon.md",
        "--", "Read your brief at " ++ shared_root ++ sep ++ "briefs" ++ sep ++ "sabaoth.md and start.",
    }, got);
    const fresh = try recipe.argv(arena.allocator(), exes, dirs, archon, .fresh, null);
    try testing.expectEqualStrings("--session-id", fresh[7]);
    try testing.expectEqualStrings(got[got.len - 1], fresh[fresh.len - 1]);

    // Opt-in archon_skill prepends /<skill> to Claude Archon's initial prompt.
    const skilled = try recipe.argvWith(arena.allocator(), exes, dirs, archon, .start, null, .{ .archon_skill = "i-have-adhd" });
    try testing.expectEqualStrings("/i-have-adhd Read your brief at " ++ shared_root ++ sep ++ "briefs" ++ sep ++ "sabaoth.md and start.", skilled[skilled.len - 1]);
}

test "archon wake argv" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const got = try recipe.argv(arena.allocator(), exes, dirs, archon, .@"resume", null);
    try testing.expectEqualStrings("--resume", got[7]);
    try testing.expectEqualStrings(sid, got[8]);
    try testing.expectEqualStrings("Pleroma: you were woken. Read your Codex at " ++ shared_root ++ sep ++ "codex" ++ sep ++ "sabaoth" ++ sep ++ "archon.md, then call pleroma_inbox.", got[got.len - 1]);
}

test "claude familiar flags" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const fam: recipe.Agent = .{ .id = "sabaoth/fix-auth", .name = "fix-auth", .role = .familiar, .kind = .claude, .archon_id = "sabaoth", .cwd = cwd_root, .session_id = sid, .model = "opus", .effort = .high, .worktree = true };
    const got = try recipe.agentCommand(arena.allocator(), exes, dirs, fam, .start);
    try expectArgv(&.{
        exes.claude, "--session-id", sid, "--name", "fix-auth", "--permission-mode", "auto",
        "--settings", data_root ++ sep ++ "adapters" ++ sep ++ "claude" ++ sep ++ "familiar-settings.json",
        "--mcp-config", data_root ++ sep ++ "adapters" ++ sep ++ "claude" ++ sep ++ "mcp.json",
        "--disallowedTools", "SendMessage,ListAgents", "--append-system-prompt-file", data_root ++ sep ++ "adapters" ++ sep ++ "roles" ++ sep ++ "familiar.md",
        "--model", "opus", "--effort", "high", "--worktree", "fix-auth",
        "--", "Read your brief at " ++ shared_root ++ sep ++ "briefs" ++ sep ++ "sabaoth~fix-auth.md and start.",
    }, got);
    const bare: recipe.Agent = .{ .id = "sabaoth/fix-auth", .name = "fix-auth", .role = .familiar, .kind = .claude, .archon_id = "sabaoth", .cwd = cwd_root, .session_id = sid };
    const plain = try recipe.agentCommand(arena.allocator(), exes, dirs, bare, .@"resume");
    try testing.expectEqualStrings("--", plain[plain.len - 2]);
    try testing.expectEqualStrings("--append-system-prompt-file", plain[plain.len - 4]);
    try testing.expectEqualStrings("Pleroma: you were resumed. Read your Codex at " ++ shared_root ++ sep ++ "codex" ++ sep ++ "sabaoth" ++ sep ++ "fix-auth.md, then call pleroma_inbox.", plain[plain.len - 1]);
}

test "claude argv has no --add-dir" {
    // The shared folder is in the settings file (permissions.additionalDirectories) instead: an
    // --add-dir folder outside a trusted one stops every Claude launch at a trust prompt (2.1.332).
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fam: recipe.Agent = .{ .id = "sabaoth/fix-auth", .name = "fix-auth", .role = .familiar, .kind = .claude, .archon_id = "sabaoth", .cwd = cwd_root, .session_id = sid };
    for ([_]recipe.Agent{ archon, fam }) |ag| {
        for ([_]@import("../core/model.zig").LaunchMode{ .start, .fresh, .@"resume" }) |mode| {
            const got = try recipe.argv(a, exes, dirs, ag, mode, null);
            for (got) |arg| try testing.expect(!std.mem.eql(u8, arg, "--add-dir"));
        }
    }
}

test "agy familiar start and resume" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fam: recipe.Agent = .{ .id = "sabaoth/scan", .name = "scan", .role = .familiar, .kind = .agy, .archon_id = "sabaoth", .cwd = cwd_root, .conversation_id = "c-1" };
    const start = try recipe.agentCommand(a, exes, dirs, fam, .start);
    try expectArgv(&.{
        exes.agy, "--model", "gemini-4-neon-high", "--mode", "auto", "--add-dir", shared_root,
        "--settings", configs.agy_settings_arg, "-i", "Read your brief at " ++ shared_root ++ sep ++ "briefs" ++ sep ++ "sabaoth~scan.md and start.",
    }, start);
    const res = try recipe.agentCommand(a, exes, dirs, fam, .@"resume");
    try testing.expectEqualStrings("--conversation", res[1]);
    try testing.expectEqualStrings("c-1", res[2]);
    try testing.expectEqualStrings("Pleroma: you were resumed. Read your Codex at " ++ shared_root ++ sep ++ "codex" ++ sep ++ "sabaoth" ++ sep ++ "scan.md, then call pleroma_inbox.", res[res.len - 1]);
    var lvl = fam;
    lvl.level = .xhigh;
    const x = try recipe.agentCommand(a, exes, dirs, lvl, .start);
    try testing.expectEqualStrings("gemini-4-neon-xhigh", x[2]);
}

test "agy archon start and wake" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const agy_archon: recipe.Agent = .{ .id = "iao", .name = "Iao", .role = .archon, .kind = .agy, .archon_id = "iao", .level = .xhigh, .cwd = cwd_root, .conversation_id = "c-9" };
    const start = try recipe.agentCommand(a, exes, dirs, agy_archon, .start);
    try expectArgv(&.{
        exes.agy, "--model", "gemini-4-neon-xhigh", "--mode", "auto", "--add-dir", shared_root,
        "--settings", configs.agy_settings_arg, "-i", "Read your brief at " ++ shared_root ++ sep ++ "briefs" ++ sep ++ "iao.md and start.",
    }, start);
    const wake = try recipe.agentCommand(a, exes, dirs, agy_archon, .@"resume");
    try testing.expectEqualStrings("--conversation", wake[1]);
    try testing.expectEqualStrings("c-9", wake[2]);
    try testing.expectEqualStrings("Pleroma: you were woken. Read your Codex at " ++ shared_root ++ sep ++ "codex" ++ sep ++ "iao" ++ sep ++ "archon.md, then call pleroma_inbox.", wake[wake.len - 1]);
}

test "missing ids" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var c = archon;
    c.session_id = null;
    try testing.expectError(error.NoSession, recipe.agentCommand(a, exes, dirs, c, .@"resume"));
    const g: recipe.Agent = .{ .id = "sabaoth/scan", .name = "scan", .role = .familiar, .kind = .agy, .archon_id = "sabaoth", .cwd = cwd_root };
    try testing.expectError(error.NoConversation, recipe.agentCommand(a, exes, dirs, g, .@"resume"));
    var bad = g;
    bad.id = "Bad/Id";
    try testing.expectError(error.InvalidAgentId, recipe.agentCommand(a, exes, dirs, bad, .start));
}

test "archon override" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const got = try recipe.argv(a, exes, dirs, archon, .start, &.{ "cmd", "/k" });
    try expectArgv(&.{ exes.pleroma, "exec", "--env", "PLEROMA_DATA=" ++ data_root, "sabaoth", "--", "cmd", "/k" }, got);
    const fam: recipe.Agent = .{ .id = "sabaoth/scan", .name = "scan", .role = .familiar, .kind = .agy, .archon_id = "sabaoth", .cwd = cwd_root };
    const f = try recipe.argv(a, exes, dirs, fam, .start, &.{ "cmd", "/k" });
    try testing.expectEqualStrings(exes.agy, f[6]);
}

test "paths with spaces and non-ASCII" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const odd_base = if (is_win) "C:\\Users\\a b\\D \u{2726}" else "/Users/a b/D \u{2726}";
    const odd: recipe.Dirs = .{ .data = odd_base, .shared = odd_base ++ sep ++ "shared" };
    const got = try recipe.argv(a, exes, odd, archon, .start, null);
    // One element each, so the data folder reaches exec unsplit.
    try testing.expectEqualStrings("PLEROMA_DATA=" ++ odd_base, got[3]);
    try testing.expectEqualStrings(odd_base ++ sep ++ "adapters" ++ sep ++ "claude" ++ sep ++ "archon-settings.json", got[14]);
    try testing.expectEqualStrings(odd_base ++ sep ++ "adapters" ++ sep ++ "claude" ++ sep ++ "mcp.json", got[16]);
    try testing.expectEqualStrings(odd_base ++ sep ++ "adapters" ++ sep ++ "roles" ++ sep ++ "archon.md", got[20]);
    try testing.expectEqual(@as(usize, 23), got.len);
    try testing.expectEqualStrings("Read your brief at " ++ odd_base ++ sep ++ "shared" ++ sep ++ "briefs" ++ sep ++ "sabaoth.md and start.", got[22]);
}

test "custom harness expands placeholders and supports resume and model" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fam: recipe.Agent = .{
        .id = "sabaoth/cp",
        .name = "cp",
        .role = .familiar,
        .kind = .custom,
        .harness = "copilot",
        .archon_id = "sabaoth",
        .model = "claude-sonnet-4",
        .cwd = cwd_root,
    };
    const spec = config.findPreset("copilot").?;
    try testing.expectError(error.MissingHarness, recipe.agentCommand(a, exes, dirs, fam, .start));
    const start = try recipe.agentCommandWith(a, exes, dirs, fam, .start, .{ .custom_harness = spec });
    try testing.expectEqualStrings("copilot", start[0]);
    try testing.expectEqualStrings("--allow-all-tools", start[1]);
    try testing.expectEqualStrings("--additional-mcp-config", start[2]);
    try testing.expect(std.mem.find(u8, start[3], "\"type\":\"local\"") != null);
    try testing.expectEqualStrings("--add-dir", start[4]);
    try testing.expectEqualStrings(shared_root, start[5]);
    try testing.expectEqualStrings("-i", start[6]);
    try testing.expectEqualStrings("Read your brief at " ++ shared_root ++ sep ++ "briefs" ++ sep ++ "sabaoth~cp.md and start.", start[7]);
    try testing.expectEqualStrings("--model", start[8]);
    try testing.expectEqualStrings("claude-sonnet-4", start[9]);

    const res = try recipe.agentCommandWith(a, exes, dirs, fam, .@"resume", .{ .custom_harness = spec });
    try testing.expectEqualStrings("--resume", res[1]);
    try testing.expect(std.mem.find(u8, res[8], "Pleroma: you were resumed.") != null);
}

test "agy_model_prefix is configurable" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fam: recipe.Agent = .{ .id = "sabaoth/scan", .name = "scan", .role = .familiar, .kind = .agy, .archon_id = "sabaoth", .level = .medium, .cwd = cwd_root };
    const got = try recipe.agentCommandWith(a, exes, dirs, fam, .start, .{ .agy_model_prefix = "gemini-5-pro" });
    try testing.expectEqualStrings("gemini-5-pro-medium", got[2]);
}

test "the Codex path a brief names is the file the Codex sink writes" {
    var st = State.init(testing.allocator);
    defer st.deinit();
    try st.apply(.{ .v = event.format_version, .seq = 1, .ts = 1, .ev = .{ .archon_summoned = .{ .id = "sabaoth", .name = "Sabaoth", .goal = "g", .cwd = cwd_root } } });
    try st.apply(.{ .v = event.format_version, .seq = 2, .ts = 1, .ev = .{ .familiar_spawned = .{ .id = "sabaoth/fix-auth", .archon = "sabaoth", .slug = "fix-auth", .agent = .claude, .cwd = cwd_root } } });
    try st.apply(.{ .v = event.format_version, .seq = 3, .ts = 1, .ev = .{ .aeon_created = .{ .id = "horos", .name = "Horos", .cwd = if (is_win) "C:\\h" else "/h" } } });
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "sabaoth", "sabaoth/fix-auth", "horos" }) |id| {
        const ag = st.get(id).?;
        const ra: recipe.Agent = .{ .id = ag.id, .name = ag.name, .role = ag.role, .kind = ag.kind, .archon_id = ag.archon orelse ag.id, .cwd = ag.cwd };
        const rel = try a.dupe(u8, try codex.relPath(a, ag));
        if (is_win) std.mem.replaceScalar(u8, rel, '/', '\\');
        const want = try std.fs.path.join(a, &.{ dirs.shared, rel });
        try testing.expectEqualStrings(want, try recipe.codexPath(a, dirs, ra));
    }
}

test "an API Familiar runs under pleroma headless with the API settings" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const paid: recipe.Agent = .{ .id = "sabaoth/paid", .name = "paid", .role = .familiar, .kind = .claude, .archon_id = "sabaoth", .cwd = cwd_root, .session_id = sid, .billing = .api };
    const got = try recipe.agentCommand(a, exes, dirs, paid, .start);
    try expectArgv(&.{ exes.pleroma, "headless", "--", exes.claude }, got[0..4]);
    var settings: ?[]const u8 = null;
    for (got[0 .. got.len - 1], 1..) |arg, i| {
        if (std.mem.eql(u8, arg, "--settings")) settings = got[i];
    }
    try testing.expectEqualStrings(data_root ++ sep ++ "adapters" ++ sep ++ "claude" ++ sep ++ "familiar-api-settings.json", settings.?);
    try testing.expectEqualStrings("--", got[got.len - 2]);
    try testing.expectEqualStrings("Read your brief at " ++ shared_root ++ sep ++ "briefs" ++ sep ++ "sabaoth~paid.md and start.", got[got.len - 1]);

    // A subscription Familiar: today's argv, with familiar-settings.json.
    var sub = paid;
    sub.billing = .subscription;
    const plain = try recipe.agentCommand(a, exes, dirs, sub, .start);
    try expectArgv(&.{
        exes.claude, "--session-id", sid, "--name", "paid", "--permission-mode", "auto",
        "--settings", data_root ++ sep ++ "adapters" ++ sep ++ "claude" ++ sep ++ "familiar-settings.json",
        "--mcp-config", data_root ++ sep ++ "adapters" ++ sep ++ "claude" ++ sep ++ "mcp.json",
        "--disallowedTools", "SendMessage,ListAgents", "--append-system-prompt-file", data_root ++ sep ++ "adapters" ++ sep ++ "roles" ++ sep ++ "familiar.md",
        "--", "Read your brief at " ++ shared_root ++ sep ++ "briefs" ++ sep ++ "sabaoth~paid.md and start.",
    }, plain);
    // The API argv is the same after the runner's prefix, but for the settings file.
    try testing.expectEqual(plain.len + 3, got.len);
    for (plain, got[3..]) |p, g| {
        if (std.mem.endsWith(u8, p, "familiar-settings.json")) continue;
        try testing.expectEqualStrings(p, g);
    }

    // An Archon: archon-settings.json, whatever its billing.
    var arc = archon;
    arc.billing = .api;
    const arc_argv = try recipe.argv(a, exes, dirs, arc, .start, null);
    try testing.expectEqualStrings(exes.claude, arc_argv[6]);
    try testing.expectEqualStrings(data_root ++ sep ++ "adapters" ++ sep ++ "claude" ++ sep ++ "archon-settings.json", arc_argv[14]);
    for (arc_argv) |arg| try testing.expect(!std.mem.eql(u8, arg, "headless"));
    try testing.expectEqualStrings(data_root ++ sep ++ "adapters" ++ sep ++ "claude" ++ sep ++ "archon-settings.json", try recipe.settingsPathFor(a, dirs, arc));
    try testing.expectEqualStrings(data_root ++ sep ++ "adapters" ++ sep ++ "claude" ++ sep ++ "familiar-api-settings.json", try recipe.settingsPathFor(a, dirs, paid));

    // A set prompt is the text, whatever the mode.
    var p = sub;
    p.prompt = "P";
    const res = try recipe.agentCommand(a, exes, dirs, p, .@"resume");
    try testing.expectEqualStrings("--resume", res[1]);
    try testing.expectEqualStrings(sid, res[2]);
    try testing.expectEqualStrings("--", res[res.len - 2]);
    try testing.expectEqualStrings("P", res[res.len - 1]);
}

test "an Aeon's paths and argv" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const horos: recipe.Agent = .{ .id = "horos", .name = "Horos", .role = .aeon, .kind = .claude, .archon_id = "horos", .cwd = if (is_win) "C:\\Users\\u\\projects\\pleroma-aeons\\horos" else "/Users/u/projects/pleroma-aeons/horos", .session_id = sid };
    try testing.expectEqualStrings(shared_root ++ sep ++ "codex" ++ sep ++ "aeons" ++ sep ++ "horos.md", try recipe.codexPath(a, dirs, horos));
    try testing.expectEqualStrings(data_root ++ sep ++ "adapters" ++ sep ++ "claude" ++ sep ++ "aeon-settings.json", try recipe.settingsPath(a, dirs, .aeon));
    try testing.expectEqualStrings(data_root ++ sep ++ "adapters" ++ sep ++ "roles" ++ sep ++ "aeon-horos.md", try recipe.rolePath(a, dirs, horos));
    const got = try recipe.argv(a, exes, dirs, horos, .start, null);
    try expectArgv(&.{
        exes.pleroma, "exec", "--env", "PLEROMA_DATA=" ++ data_root, "horos", "--", exes.claude, "--session-id", sid, "--name", "Horos",
        "--permission-mode", "dontAsk", "--settings", data_root ++ sep ++ "adapters" ++ sep ++ "claude" ++ sep ++ "aeon-settings.json",
        "--mcp-config", data_root ++ sep ++ "adapters" ++ sep ++ "claude" ++ sep ++ "mcp.json", "--strict-mcp-config", "--tools", "Read,Grep,Glob",
        "--disallowedTools", recipe.aeon_disallowed_tools, "--append-system-prompt-file", data_root ++ sep ++ "adapters" ++ sep ++ "roles" ++ sep ++ "aeon-horos.md",
        "--", "Read your brief at " ++ shared_root ++ sep ++ "briefs" ++ sep ++ "horos.md and start.",
    }, got);
    const fresh = try recipe.argv(a, exes, dirs, horos, .fresh, null);
    try testing.expectEqualStrings("--session-id", fresh[7]);
    try testing.expectEqualStrings("Read your brief at " ++ shared_root ++ sep ++ "briefs" ++ sep ++ "horos.md and start.", fresh[fresh.len - 1]);
}

const horos_review = shared_root ++ sep ++ "reviews" ++ sep ++ "sabaoth~rev" ++ sep ++ "round-1" ++ sep ++ "review.md";

fn horosAgent() recipe.Agent {
    return .{ .id = "horos", .name = "Horos", .role = .aeon, .kind = .claude, .archon_id = "horos", .cwd = if (is_win) "C:\\h" else "/h", .session_id = sid, .review = horos_review };
}

test "an Aeon's argv is read-only" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("SendMessage,ListAgents,Agent,Task,NotebookEdit,Edit,Write,Bash,PowerShell,REPL,Workflow,Monitor,Artifact,ArtifactComments,ArtifactData,DesignSync,EnterWorktree,ExitWorktree,CronCreate,CronDelete,CronList,RemoteTrigger,ScheduleWakeup,PushNotification,SendToProject,SendToProjectContext,SendFeedback,WebFetch,WebSearch,TaskStop", recipe.aeon_disallowed_tools);
    try testing.expectEqualStrings("Read,Grep,Glob", recipe.aeon_tools);
    const horos = horosAgent();
    const want: []const []const u8 = &.{
        exes.claude, "--session-id", sid, "--name", "Horos",
        "--permission-mode", "dontAsk", "--settings", data_root ++ sep ++ "adapters" ++ sep ++ "claude" ++ sep ++ "aeon-settings.json",
        "--mcp-config", data_root ++ sep ++ "adapters" ++ sep ++ "claude" ++ sep ++ "mcp.json", "--strict-mcp-config", "--tools", "Read,Grep,Glob",
        "--disallowedTools", "SendMessage,ListAgents,Agent,Task,NotebookEdit,Edit,Write,Bash,PowerShell,REPL,Workflow,Monitor,Artifact,ArtifactComments,ArtifactData,DesignSync,EnterWorktree,ExitWorktree,CronCreate,CronDelete,CronList,RemoteTrigger,ScheduleWakeup,PushNotification,SendToProject,SendToProjectContext,SendFeedback,WebFetch,WebSearch,TaskStop",
        "--append-system-prompt-file", data_root ++ sep ++ "adapters" ++ sep ++ "roles" ++ sep ++ "aeon-horos.md",
        "--", "Read your review at " ++ horos_review ++ " and start.",
    };
    // Start and fresh: the whole argv, byte for byte; never "auto", never a second --disallowedTools.
    try expectArgv(want, try recipe.agentCommand(a, exes, dirs, horos, .start));
    try expectArgv(want, try recipe.agentCommand(a, exes, dirs, horos, .fresh));
    for (want) |arg| try testing.expect(!std.mem.eql(u8, arg, "auto"));

    // No review: today's brief prompt.
    var idle = horos;
    idle.review = null;
    const got = try recipe.agentCommand(a, exes, dirs, idle, .start);
    try testing.expectEqualStrings("Read your brief at " ++ shared_root ++ sep ++ "briefs" ++ sep ++ "horos.md and start.", got[got.len - 1]);

    // Archons and Familiars keep auto, no --strict-mcp-config, no --tools and the short deny list.
    for ([_]recipe.Agent{ archon, .{ .id = "sabaoth/f", .name = "f", .role = .familiar, .kind = .claude, .archon_id = "sabaoth", .cwd = cwd_root, .session_id = sid } }) |other| {
        const o = try recipe.agentCommand(a, exes, dirs, other, .start);
        var denies: usize = 0;
        for (o, 0..) |arg, i| {
            try testing.expect(!std.mem.eql(u8, arg, "--strict-mcp-config"));
            try testing.expect(!std.mem.eql(u8, arg, "dontAsk"));
            try testing.expect(!std.mem.eql(u8, arg, "--tools"));
            if (std.mem.eql(u8, arg, "--disallowedTools")) {
                denies += 1;
                try testing.expectEqualStrings("SendMessage,ListAgents", o[i + 1]);
            }
        }
        try testing.expectEqual(@as(usize, 1), denies);
    }
}

test "Horos runs on the subscription whatever his billing says" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sub = horosAgent();
    var paid = sub;
    paid.billing = .api;
    const got = try recipe.agentCommand(a, exes, dirs, paid, .start);
    for (got) |arg| try testing.expect(!std.mem.eql(u8, arg, "headless"));
    try testing.expectEqualStrings(data_root ++ sep ++ "adapters" ++ sep ++ "claude" ++ sep ++ "aeon-settings.json", try recipe.settingsPathFor(a, dirs, paid));
    try expectArgv(try recipe.agentCommand(a, exes, dirs, sub, .start), got);
}

test "an Aeon with the author's folder names his review settings, and nothing else changes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings(data_root ++ sep ++ "adapters" ++ sep ++ "claude" ++ sep ++ "aeon-horos-review.json", try recipe.aeonReviewSettingsPath(a, dirs, "horos"));
    const plain = horosAgent();
    var with = plain;
    with.author_dir = if (is_win) "C:\\work\\app-rev" else "/work/app-rev";
    const want = try recipe.agentCommand(a, exes, dirs, plain, .start);
    const got = try recipe.agentCommand(a, exes, dirs, with, .start);
    try testing.expectEqual(want.len, got.len);
    var changed: usize = 0;
    for (want, got) |w, g| {
        if (!std.mem.eql(u8, w, g)) {
            changed += 1;
            try testing.expectEqualStrings(data_root ++ sep ++ "adapters" ++ sep ++ "claude" ++ sep ++ "aeon-settings.json", w);
            try testing.expectEqualStrings(data_root ++ sep ++ "adapters" ++ sep ++ "claude" ++ sep ++ "aeon-horos-review.json", g);
        }
    }
    try testing.expectEqual(@as(usize, 1), changed);
    var flags: usize = 0;
    for (got) |arg| {
        if (std.mem.eql(u8, arg, "dontAsk") or std.mem.eql(u8, arg, "--strict-mcp-config") or std.mem.eql(u8, arg, recipe.aeon_disallowed_tools)) flags += 1;
    }
    try testing.expectEqual(@as(usize, 3), flags);
    // Every mode names it, resume included.
    const resumed = try recipe.agentCommand(a, exes, dirs, with, .@"resume");
    var named = false;
    for (resumed) |arg| named = named or std.mem.eql(u8, arg, data_root ++ sep ++ "adapters" ++ sep ++ "claude" ++ sep ++ "aeon-horos-review.json");
    try testing.expect(named);
    // A Familiar's author_dir is ignored.
    const fam: recipe.Agent = .{ .id = "sabaoth/x", .name = "x", .role = .familiar, .kind = .claude, .archon_id = "sabaoth", .cwd = cwd_root, .session_id = sid, .author_dir = cwd_root };
    try testing.expectEqualStrings(data_root ++ sep ++ "adapters" ++ sep ++ "claude" ++ sep ++ "familiar-settings.json", try recipe.settingsPathFor(a, dirs, fam));
}
