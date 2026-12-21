const std = @import("std");
const config = @import("config.zig");
const model = @import("core/model.zig");

const testing = std.testing;
const gpa = testing.allocator;
const io = testing.io;
const Map = std.process.Environ.Map;

test "missing config.json returns empty defaults" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", arena_state.allocator());

    const cfg = try config.load(arena_state.allocator(), io, dir);
    try testing.expectEqual(@as(?[]const u8, null), cfg.default_agent);
    try testing.expectEqual(@as(?[]const u8, null), cfg.archon_skill);
    try testing.expectEqual(@as(usize, 0), cfg.harnesses.len);
    try testing.expectEqual(@as(usize, 0), cfg.extra.len);
}

test "agentEnv reads per-role pairs and skips bad ones" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const cfg = try config.parse(a,
        \\{"agent_env":{"aeon":{"REVIEW_SESSION":"1","pleroma_data":"x","PLEROMA_X":"y","bad-name":"z","1A":"q","N":3,"_ok":"v"},"archon":"nope"}}
    );
    var skipped: std.ArrayList([]const u8) = .empty;
    const env = try config.agentEnv(a, cfg, .aeon, &skipped);
    try testing.expectEqual(@as(usize, 2), env.len);
    try testing.expectEqualStrings("REVIEW_SESSION=1", env[0]);
    try testing.expectEqualStrings("_ok=v", env[1]);
    try testing.expectEqual(@as(usize, 5), skipped.items.len);
    try testing.expectEqual(@as(usize, 0), (try config.agentEnv(a, cfg, .archon, null)).len);
    try testing.expectEqual(@as(usize, 0), (try config.agentEnv(a, cfg, .familiar, null)).len);
    // The key survives a save round-trip as an unknown key.
    try testing.expect(std.mem.indexOf(u8, try config.formatJson(a, cfg), "agent_env") != null);
}

test "parse supports preset shorthand, 1-liner command string, and full object" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const raw =
        \\{
        \\  "default_agent": "copilot",
        \\  "archon_skill": "i-have-adhd",
        \\  "harnesses": {
        \\    "copilot": "preset:copilot",
        \\    "mybot": "mybot --model {model} -i {prompt}",
        \\    "custom_full": {
        \\      "command": ["mybot", "--mcp", "{mcp_config}", "-i", "{prompt}"],
        \\      "resume": ["mybot", "--resume", "-i", "{prompt}"],
        \\      "model_flag": "--model",
        \\      "add_dir_flag": "--add-dir",
        \\      "glyph": "⚡",
        \\      "description": "My custom CLI"
        \\    }
        \\  }
        \\}
    ;
    const cfg = try config.parse(a, raw);
    try testing.expectEqualStrings("copilot", cfg.default_agent.?);
    try testing.expectEqualStrings("i-have-adhd", cfg.archon_skill.?);
    try testing.expectEqual(@as(usize, 3), cfg.harnesses.len);

    const copilot = config.findHarness(cfg, "copilot").?;
    try testing.expectEqualStrings("copilot", copilot.command[0]);
    try testing.expectEqualStrings("◈", copilot.glyph.?);
    try testing.expect(copilot.@"resume" != null);
    try testing.expectEqualStrings("--model", copilot.model_flag.?);

    const mybot = config.findHarness(cfg, "mybot").?;
    try testing.expectEqual(@as(usize, 5), mybot.command.len);
    try testing.expectEqualStrings("mybot", mybot.command[0]);
    try testing.expectEqualStrings("{prompt}", mybot.command[4]);

    const full = config.findHarness(cfg, "custom_full").?;
    try testing.expectEqualStrings("⚡", full.glyph.?);
    try testing.expectEqualStrings("My custom CLI", full.description.?);
    try testing.expectEqualStrings("--add-dir", full.add_dir_flag.?);
    try testing.expectEqualStrings("--resume", full.@"resume".?[1]);
}

test "splitCmdLine handles quotes, Windows paths, and rejects unclosed quotes" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const toks = try config.splitCmdLine(a, "\"C:\\Program Files\\Bot\\bot.exe\" --msg 'hello world' -i \"{prompt}\"");
    try testing.expectEqual(@as(usize, 5), toks.len);
    try testing.expectEqualStrings("C:\\Program Files\\Bot\\bot.exe", toks[0]);
    try testing.expectEqualStrings("--msg", toks[1]);
    try testing.expectEqualStrings("hello world", toks[2]);
    try testing.expectEqualStrings("-i", toks[3]);
    try testing.expectEqualStrings("{prompt}", toks[4]);

    try testing.expectError(error.UnclosedQuote, config.splitCmdLine(a, "bot --msg \"unterminated"));
    try testing.expectError(error.UnclosedQuote, config.splitCmdLine(a, "bot 'unterminated"));
}

test "expandArgv replaces placeholders and appends model_flag and add_dir_flag cleanly" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const vars: config.ExpandVars = .{
        .prompt = "Read your brief",
        .brief = "/d/shared/briefs/s.md",
        .codex = "/d/shared/codex/s/archon.md",
        .shared = "/d/shared",
        .role_file = "/d/adapters/roles/archon.md",
        .mcp_config = "/d/adapters/claude/mcp.json",
        .mcp_json = "{\"mcpServers\":{}}",
        .pleroma = "/bin/pleroma",
        .cwd = "/repo",
        .name = "Sabaoth",
        .id = "sabaoth",
        .model = "gpt-5",
    };

    // Copilot preset: {shared} already used, {model} not in template -> appends --model gpt-5
    const copilot = config.findPreset("copilot").?;
    const start_argv = try config.expandArgv(a, copilot, .start, vars);
    try testing.expectEqualStrings("copilot", start_argv[0]);
    try testing.expectEqualStrings("{\"mcpServers\":{}}", start_argv[3]);
    try testing.expectEqualStrings("/d/shared", start_argv[5]);
    try testing.expectEqualStrings("Read your brief", start_argv[7]);
    try testing.expectEqualStrings("--model", start_argv[8]);
    try testing.expectEqualStrings("gpt-5", start_argv[9]);

    const resume_argv = try config.expandArgv(a, copilot, .@"resume", vars);
    try testing.expectEqualStrings("--resume", resume_argv[1]);

    // Custom with add_dir_flag and no {shared} in template -> appends add_dir_flag + shared
    const spec: config.HarnessSpec = .{
        .name = "bot",
        .command = &.{ "bot", "--cwd", "{cwd}", "-i", "{prompt}" },
        .add_dir_flag = "--add-dir",
        .model_flag = "-m",
    };
    const expanded = try config.expandArgv(a, spec, .start, vars);
    try testing.expectEqual(@as(usize, 9), expanded.len);
    try testing.expectEqualStrings("-m", expanded[5]);
    try testing.expectEqualStrings("gpt-5", expanded[6]);
    try testing.expectEqualStrings("--add-dir", expanded[7]);
    try testing.expectEqualStrings("/d/shared", expanded[8]);

    // 1-liner with `--model {model}` omits both tokens when model is null
    const inline_model: config.HarnessSpec = .{
        .name = "mybot",
        .command = &.{ "mybot", "--model", "{model}", "-i", "{prompt}" },
    };
    var no_model = vars;
    no_model.model = null;
    const omitted = try config.expandArgv(a, inline_model, .start, no_model);
    try testing.expectEqual(@as(usize, 3), omitted.len);
    try testing.expectEqualStrings("mybot", omitted[0]);
    try testing.expectEqualStrings("-i", omitted[1]);
    try testing.expectEqualStrings("Read your brief", omitted[2]);
}

test "validateHarnessName rejects builtins, custom, and invalid slugs" {
    try config.validateHarnessName("copilot");
    try config.validateHarnessName("my-bot-2");
    try testing.expectError(error.Reserved, config.validateHarnessName("claude"));
    try testing.expectError(error.Reserved, config.validateHarnessName("custom"));
    try testing.expectError(error.BadChar, config.validateHarnessName("MyBot"));
    try testing.expectError(error.Empty, config.validateHarnessName(""));
}

test "addPresetOrCustom, setDefaultAgent, removeHarness, and save round-trip" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);

    var cfg: config.Config = .{};
    try config.addPresetOrCustom(a, &cfg, .{ .name = "copilot" });
    try config.addPresetOrCustom(a, &cfg, .{
        .name = "mybot",
        .cmd = "mybot -i {prompt}",
        .model_flag = "--model",
        .glyph = "⚡",
        .description = "Custom bot",
    });
    try config.setDefaultAgent(a, &cfg, "copilot");
    try config.save(a, io, dir, cfg);

    // Reload and verify
    const loaded = try config.load(a, io, dir);
    try testing.expectEqualStrings("copilot", loaded.default_agent.?);
    try testing.expectEqual(@as(usize, 2), loaded.harnesses.len);
    try testing.expect(config.findHarness(loaded, "copilot") != null);
    try testing.expectEqualStrings("⚡", config.findHarness(loaded, "mybot").?.glyph.?);

    // Preset shorthand should be compact in saved JSON
    const file_bytes = try tmp.dir.readFileAlloc(io, config.file_name, a, .limited(64 * 1024));
    try testing.expect(std.mem.find(u8, file_bytes, "\"copilot\": \"preset:copilot\"") != null);

    // Removing the default resets default_agent
    var cfg2 = loaded;
    try testing.expect(try config.removeHarness(a, &cfg2, "copilot"));
    try testing.expectEqual(@as(?[]const u8, null), cfg2.default_agent);
    try testing.expectError(error.BuiltinHarness, config.removeHarness(a, &cfg2, "claude"));
    try testing.expectError(error.UnknownHarness, config.setDefaultAgent(a, &cfg2, "nope"));
}

test "unknown top-level keys survive load/mutate/save round-trip verbatim" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);

    // Pre-existing config.json written by sibling module (e.g. Horaios's api_billing)
    const initial =
        \\{
        \\  "api_billing": {
        \\    "enabled": false,
        \\    "budget_usd": 20
        \\  },
        \\  "custom_flag": true,
        \\  "custom_list": [1, "two", null]
        \\}
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = config.file_name, .data = initial });

    // Load -> add harness -> save
    var cfg = try config.load(a, io, dir);
    try testing.expectEqual(@as(usize, 3), cfg.extra.len);
    try config.addPresetOrCustom(a, &cfg, .{ .name = "copilot" });
    try config.setDefaultAgent(a, &cfg, "copilot");
    try config.save(a, io, dir, cfg);

    // Inspect raw JSON on disk to verify unknown top-level keys survived verbatim
    const saved = try tmp.dir.readFileAlloc(io, config.file_name, a, .limited(64 * 1024));
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, saved, .{});
    const root = parsed.object;
    try testing.expectEqualStrings("copilot", root.get("default_agent").?.string);
    const billing = root.get("api_billing").?.object;
    try testing.expectEqual(false, billing.get("enabled").?.bool);
    try testing.expectEqual(@as(i64, 20), billing.get("budget_usd").?.integer);
    try testing.expectEqual(true, root.get("custom_flag").?.bool);
    const list = root.get("custom_list").?.array.items;
    try testing.expectEqual(@as(usize, 3), list.len);
    try testing.expectEqual(@as(i64, 1), list[0].integer);
    try testing.expectEqualStrings("two", list[1].string);
    try testing.expect(list[2] == .null);

    // Also verify saving a freshly-built Config (empty extra) doesn't clobber disk unknown keys
    const fresh: config.Config = .{ .default_agent = "claude" };
    try config.save(a, io, dir, fresh);
    const saved2 = try tmp.dir.readFileAlloc(io, config.file_name, a, .limited(64 * 1024));
    const parsed2 = try std.json.parseFromSliceLeaky(std.json.Value, a, saved2, .{});
    const billing2 = parsed2.object.get("api_billing").?.object;
    try testing.expectEqual(@as(i64, 20), billing2.get("budget_usd").?.integer);
}

test "resolve helpers enforce env > config > default precedence" {
    var env = Map.init(gpa);
    defer env.deinit();
    const empty: config.Config = .{};
    try testing.expectEqualStrings("", config.resolveArchonSkill(&env, empty));
    try testing.expectEqualStrings("claude", config.resolveDefaultAgent(&env, empty));

    const cfg: config.Config = .{
        .archon_skill = "my-skill",
        .default_agent = "copilot",
    };
    try testing.expectEqualStrings("my-skill", config.resolveArchonSkill(&env, cfg));
    try testing.expectEqualStrings("copilot", config.resolveDefaultAgent(&env, cfg));

    try env.put("PLEROMA_ARCHON_SKILL", "env-skill");
    try env.put("PLEROMA_DEFAULT_AGENT", "codex");
    try testing.expectEqualStrings("env-skill", config.resolveArchonSkill(&env, cfg));
    try testing.expectEqualStrings("codex", config.resolveDefaultAgent(&env, cfg));
}

test "ui parsing supports absent, null, auto, none, false, 1-liner command, and full object" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    try testing.expect((try config.parse(a, "{}")).ui == null);
    try testing.expect((try config.parse(a, "{\"ui\":null}")).ui == null);
    try testing.expect((try config.parse(a, "{\"ui\":\"auto\"}")).ui == null);
    try testing.expectEqual(config.UiMode.none, (try config.parse(a, "{\"ui\":\"none\"}")).ui.?.mode);
    try testing.expectEqual(config.UiMode.none, (try config.parse(a, "{\"ui\":false}")).ui.?.mode);

    const oneliner = (try config.parse(a, "{\"ui\":\"ladybird-rex --url {ui_url} --data {data}\"}")).ui.?;
    try testing.expectEqual(config.UiMode.command, oneliner.mode);
    try testing.expectEqual(@as(usize, 5), oneliner.command.len);
    try testing.expectEqualStrings("ladybird-rex", oneliner.command[0]);
    try testing.expectEqualStrings("{ui_url}", oneliner.command[2]);
    try testing.expectEqualStrings("{data}", oneliner.command[4]);
    try testing.expect(oneliner.open_in_rex);

    // Object with only web_dir & allow_origins keeps mode = .auto
    const web_only = (try config.parse(a, "{\"ui\":{\"web_dir\":\"/srv/web\",\"allow_origins\":[\"http://localhost:5173\"]}}")).ui.?;
    try testing.expectEqual(config.UiMode.auto, web_only.mode);
    try testing.expectEqualStrings("/srv/web", web_only.web_dir.?);
    try testing.expectEqual(@as(usize, 1), web_only.allow_origins.len);
    try testing.expectEqualStrings("http://localhost:5173", web_only.allow_origins[0]);

    // Object with command & omitted mode infers .command
    const full = (try config.parse(a,
        \\{
        \\  "ui": {
        \\    "command": ["ladybird-rex", "--url", "{ui_url}"],
        \\    "web_dir": "/opt/pleroma-web",
        \\    "allow_origins": ["http://localhost:5173", "http://127.0.0.1:4173"],
        \\    "rex_flavor": "com.superlogical.web.ladybird",
        \\    "rex_options": { "url": "{ui_url}", "devtools": false },
        \\    "open_in_rex": false
        \\  }
        \\}
    )).ui.?;
    try testing.expectEqual(config.UiMode.command, full.mode);
    try testing.expectEqual(@as(usize, 3), full.command.len);
    try testing.expectEqualStrings("/opt/pleroma-web", full.web_dir.?);
    try testing.expectEqual(@as(usize, 2), full.allow_origins.len);
    try testing.expectEqualStrings("com.superlogical.web.ladybird", full.rex_flavor.?);
    try testing.expectEqualStrings("{ui_url}", full.rex_options.?.object.get("url").?.string);
    try testing.expect(!full.rex_options.?.object.get("devtools").?.bool);
    try testing.expect(!full.open_in_rex);
}

test "resolveUi enforces PLEROMA_NO_UI, PLEROMA_UI_CMD, and PLEROMA_UI_DIR precedence" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var env = Map.init(gpa);
    defer env.deinit();

    const cfg: config.Config = .{
        .ui = .{
            .mode = .command,
            .command = &.{ "my-ui", "{url}" },
            .web_dir = "/cfg/web",
            .allow_origins = &.{"http://localhost:5173"},
        },
    };
    const r0 = try config.resolveUi(a, &env, cfg);
    try testing.expectEqual(config.UiMode.command, r0.mode);
    try testing.expectEqualStrings("my-ui", r0.command[0]);
    try testing.expectEqualStrings("/cfg/web", r0.web_dir.?);

    try env.put("PLEROMA_UI_DIR", "/env/web");
    try env.put("PLEROMA_UI_CMD", "other-ui --port {port}");
    const r1 = try config.resolveUi(a, &env, cfg);
    try testing.expectEqual(config.UiMode.command, r1.mode);
    try testing.expectEqualStrings("other-ui", r1.command[0]);
    try testing.expectEqualStrings("{port}", r1.command[2]);
    try testing.expectEqualStrings("/env/web", r1.web_dir.?);

    // PLEROMA_NO_UI=1 forces .none while preserving web_dir and allow_origins
    try env.put("PLEROMA_NO_UI", "1");
    const r2 = try config.resolveUi(a, &env, cfg);
    try testing.expectEqual(config.UiMode.none, r2.mode);
    try testing.expectEqualStrings("/env/web", r2.web_dir.?);
    try testing.expectEqual(@as(usize, 1), r2.allow_origins.len);
}

test "expandUiArgv and expandUiJsonValue replace placeholders safely" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const vars: config.UiExpandVars = .{
        .data = "/tmp/data dir",
        .server_json = "/tmp/data dir/server.json",
        .url = "http://127.0.0.1:4040",
        .ui_url = "http://127.0.0.1:4040/ui/?ticket=abc",
        .port = "4040",
        .pleroma = "/bin/pleroma",
    };

    const argv = try config.expandUiArgv(a, &.{
        "ladybird-rex",
        "--url={ui_url}",
        "--api",
        "{url}",
        "--port",
        "{port}",
        "--data",
        "{data}",
        "--server",
        "{server_json}",
        "--bin",
        "{pleroma}",
        "{admin_token}",
    }, vars);
    try testing.expectEqualStrings("ladybird-rex", argv[0]);
    try testing.expectEqualStrings("--url=http://127.0.0.1:4040/ui/?ticket=abc", argv[1]);
    try testing.expectEqualStrings("http://127.0.0.1:4040", argv[3]);
    try testing.expectEqualStrings("4040", argv[5]);
    try testing.expectEqualStrings("/tmp/data dir", argv[7]);
    try testing.expectEqualStrings("/tmp/data dir/server.json", argv[9]);
    try testing.expectEqualStrings("/bin/pleroma", argv[11]);
    // admin_token is NEVER expanded
    try testing.expectEqualStrings("{admin_token}", argv[12]);

    const raw_opts = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"url\":\"{ui_url}\",\"args\":[\"{data}\",42]}", .{});
    const exp_opts = try config.expandUiJsonValue(a, raw_opts, vars);
    try testing.expectEqualStrings("http://127.0.0.1:4040/ui/?ticket=abc", exp_opts.object.get("url").?.string);
    try testing.expectEqualStrings("/tmp/data dir", exp_opts.object.get("args").?.array.items[0].string);
    try testing.expectEqual(@as(i64, 42), exp_opts.object.get("args").?.array.items[1].integer);
}

test "setUi, resetUi, and save round-trip preserve unknown top-level keys (api_billing)" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);

    try tmp.dir.writeFile(io, .{ .sub_path = config.file_name, .data = "{\"api_billing\":{\"enabled\":true,\"budget_usd\":50}}\n" });

    var cfg = try config.load(a, io, dir);
    config.setUi(&cfg, .{ .mode = .none });
    try config.save(a, io, dir, cfg);

    // Pure .none emits shorthand "none"
    const raw1 = try tmp.dir.readFileAlloc(io, config.file_name, a, .limited(64 * 1024));
    try testing.expect(std.mem.find(u8, raw1, "\"ui\": \"none\"") != null);
    const loaded1 = try config.load(a, io, dir);
    try testing.expectEqual(config.UiMode.none, loaded1.ui.?.mode);

    // Full object round-trip
    var cfg2 = loaded1;
    config.setUi(&cfg2, .{
        .mode = .command,
        .command = &.{ "ladybird-rex", "--url", "{ui_url}" },
        .web_dir = "/srv/ui",
        .allow_origins = &.{"http://localhost:5173"},
        .rex_flavor = "com.superlogical.web",
        .open_in_rex = false,
    });
    try config.save(a, io, dir, cfg2);
    const loaded2 = try config.load(a, io, dir);
    try testing.expectEqual(config.UiMode.command, loaded2.ui.?.mode);
    try testing.expectEqualStrings("ladybird-rex", loaded2.ui.?.command[0]);
    try testing.expectEqualStrings("/srv/ui", loaded2.ui.?.web_dir.?);
    try testing.expectEqualStrings("http://localhost:5173", loaded2.ui.?.allow_origins[0]);
    try testing.expectEqualStrings("com.superlogical.web", loaded2.ui.?.rex_flavor.?);
    try testing.expect(!loaded2.ui.?.open_in_rex);

    // Reset removes ui key while keeping api_billing
    var cfg3 = loaded2;
    config.resetUi(&cfg3);
    try config.save(a, io, dir, cfg3);
    const raw3 = try tmp.dir.readFileAlloc(io, config.file_name, a, .limited(64 * 1024));
    const parsed3 = try std.json.parseFromSliceLeaky(std.json.Value, a, raw3, .{});
    try testing.expect(parsed3.object.get("ui") == null);
    try testing.expectEqual(@as(i64, 50), parsed3.object.get("api_billing").?.object.get("budget_usd").?.integer);
}

test "preset overrides serialize compactly and default_familiar resolves with env > config > default" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);

    var cfg: config.Config = .{};
    try config.addPresetOrCustom(a, &cfg, .{ .name = "agy", .default_model = "gemini-4-neon-high" });
    try config.addPresetOrCustom(a, &cfg, .{ .name = "proteus", .default_model = "gemini-helium", .default_effort = "high" });
    try config.setDefaultAgent(a, &cfg, "agy");
    try config.setDefaultFamiliar(a, &cfg, "proteus");
    try config.save(a, io, dir, cfg);

    // Compact JSON uses "preset" plus only the overridden defaults (no dumped command array)
    const raw = try tmp.dir.readFileAlloc(io, config.file_name, a, .limited(64 * 1024));
    try testing.expect(std.mem.find(u8, raw, "\"default_agent\": \"agy\"") != null);
    try testing.expect(std.mem.find(u8, raw, "\"default_familiar\": \"proteus\"") != null);
    try testing.expect(std.mem.find(u8, raw, "\"preset\": \"agy\"") != null);
    try testing.expect(std.mem.find(u8, raw, "\"default_model\": \"gemini-4-neon-high\"") != null);
    try testing.expect(std.mem.find(u8, raw, "\"default_effort\": \"high\"") != null);
    try testing.expect(std.mem.find(u8, raw, "\"command\":") == null);

    // Reload round-trips full preset command + overridden defaults
    const loaded = try config.load(a, io, dir);
    const agy = config.findHarness(loaded, "agy").?;
    try testing.expectEqualStrings("agy", agy.command[0]);
    try testing.expectEqualStrings("gemini-4-neon-high", agy.default_model.?);
    const prot = config.findHarness(loaded, "proteus").?;
    try testing.expectEqualStrings("proteus", prot.command[0]);
    try testing.expectEqualStrings("gemini-helium", prot.default_model.?);
    try testing.expectEqualStrings("high", prot.default_effort.?);

    var env = Map.init(gpa);
    defer env.deinit();
    try testing.expectEqualStrings("proteus", config.resolveDefaultFamiliar(&env, loaded));
    try env.put("PLEROMA_DEFAULT_FAMILIAR", "claude");
    try testing.expectEqualStrings("claude", config.resolveDefaultFamiliar(&env, loaded));
}
