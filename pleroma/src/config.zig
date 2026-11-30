//! Optional `<data>/config.json` configuration and extensible agent harnesses.
//!
//! Precedence: CLI flag > PLEROMA_* env var > `<data>/config.json` > OS default.
//! Missing `<data>/config.json` yields an empty default Config (never an error).
//! Unknown top-level JSON keys (e.g. `api_billing`) are ignored on load and
//! preserved verbatim on save so sibling modules sharing `config.json` never
//! clobber each other.

const std = @import("std");
const platform = @import("platform.zig");
const paths = @import("paths.zig");
const model = @import("core/model.zig");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const Map = std.process.Environ.Map;
const Stringify = std.json.Stringify;
const Value = std.json.Value;

pub const file_name = "config.json";
pub const default_custom_glyph = "◈";

const max_config_bytes = 1 << 20;

pub const HarnessSpec = struct {
    name: []const u8,
    command: []const []const u8,
    @"resume": ?[]const []const u8 = null,
    model_flag: ?[]const u8 = null,
    add_dir_flag: ?[]const u8 = null,
    glyph: ?[]const u8 = null,
    description: ?[]const u8 = null,
    preset: ?[]const u8 = null,
};

pub const UiMode = enum { auto, command, none };

pub const UiConfig = struct {
    mode: UiMode = .auto,
    command: []const []const u8 = &.{},
    web_dir: ?[]const u8 = null,
    allow_origins: []const []const u8 = &.{},
    rex_flavor: ?[]const u8 = null,
    rex_options: ?Value = null,
    open_in_rex: bool = true,
};

pub const UiExpandVars = struct {
    data: []const u8,
    server_json: []const u8,
    url: []const u8 = "",
    ui_url: []const u8 = "",
    port: []const u8 = "",
    pleroma: []const u8 = "",
};

pub const ExtraField = struct {
    key: []const u8,
    value: Value,
};

pub const Config = struct {
    default_agent: ?[]const u8 = null,
    archon_skill: ?[]const u8 = null,
    rex: ?[]const u8 = null,
    claude: ?[]const u8 = null,
    harnesses: []const HarnessSpec = &.{},
    ui: ?UiConfig = null,
    /// Unknown top-level JSON keys preserved verbatim across load/save round-trips.
    extra: []const ExtraField = &.{},
};

pub const AddOptions = struct {
    name: []const u8,
    cmd: ?[]const u8 = null,
    resume_cmd: ?[]const u8 = null,
    model_flag: ?[]const u8 = null,
    add_dir_flag: ?[]const u8 = null,
    glyph: ?[]const u8 = null,
    description: ?[]const u8 = null,
};

pub const ExpandVars = struct {
    prompt: []const u8,
    brief: []const u8,
    codex: []const u8,
    shared: []const u8,
    role_file: []const u8,
    mcp_config: []const u8,
    mcp_json: []const u8,
    pleroma: []const u8,
    cwd: []const u8,
    name: []const u8,
    id: []const u8,
    model: ?[]const u8 = null,
};

/// Built-in 1-liner harness presets.
pub const presets = [_]HarnessSpec{
    .{
        .name = "copilot",
        .command = &.{ "copilot", "--allow-all-tools", "--additional-mcp-config", "{mcp_json}", "--add-dir", "{shared}", "-i", "{prompt}" },
        .@"resume" = &.{ "copilot", "--resume", "--allow-all-tools", "--additional-mcp-config", "{mcp_json}", "--add-dir", "{shared}", "-i", "{prompt}" },
        .model_flag = "--model",
        .glyph = "◈",
        .description = "GitHub Copilot CLI (auto MCP & tools)",
        .preset = "copilot",
    },
    .{
        .name = "codex",
        .command = &.{ "codex", "-C", "{cwd}", "{prompt}" },
        .model_flag = "--model",
        .glyph = "◎",
        .description = "OpenAI Codex CLI",
        .preset = "codex",
    },
    .{
        .name = "opencode",
        .command = &.{ "opencode", "{cwd}", "-p", "{prompt}" },
        .model_flag = "--model",
        .glyph = "⬡",
        .description = "OpenCode CLI",
        .preset = "opencode",
    },
};

pub fn findPreset(name: []const u8) ?HarnessSpec {
    for (presets) |p| {
        if (std.mem.eql(u8, p.name, name)) return p;
    }
    return null;
}

pub fn findHarness(cfg: Config, name: []const u8) ?HarnessSpec {
    for (cfg.harnesses) |h| {
        if (std.mem.eql(u8, h.name, name)) return h;
    }
    return null;
}

pub fn isBuiltin(name: []const u8) bool {
    return std.mem.eql(u8, name, "claude");
}

pub const NameError = model.SlugError;

/// Validates a custom/preset harness slug: valid slug, and not "claude" or "custom".
pub fn validateHarnessName(name: []const u8) NameError!void {
    try model.validateSlug(name);
    if (isBuiltin(name) or std.mem.eql(u8, name, "custom")) return error.Reserved;
}

// ---- resolution helpers ------------------------------------------------------

pub fn resolveArchonSkill(env: *const Map, cfg: Config) []const u8 {
    if (nonEmpty(env, "PLEROMA_ARCHON_SKILL")) |s| return s;
    if (cfg.archon_skill) |s| if (s.len > 0) return s;
    return "";
}

pub fn resolveDefaultAgent(env: *const Map, cfg: Config) []const u8 {
    if (nonEmpty(env, "PLEROMA_DEFAULT_AGENT")) |s| return s;
    if (cfg.default_agent) |s| if (s.len > 0) return s;
    return "claude";
}

/// Resolves the effective UI configuration with precedence:
/// PLEROMA_NO_UI=1 / PLEROMA_UI_CMD / PLEROMA_UI_DIR > config.json `"ui"` > default (`.auto`).
/// Preserves `web_dir` and `allow_origins` even when `PLEROMA_NO_UI=1`.
pub fn resolveUi(arena: Allocator, env: *const Map, cfg: Config) error{ EmptyCommand, UnclosedQuote, OutOfMemory }!UiConfig {
    var out: UiConfig = cfg.ui orelse .{};
    if (nonEmpty(env, "PLEROMA_UI_DIR")) |dir| {
        out.web_dir = try arena.dupe(u8, dir);
    }
    if (nonEmpty(env, "PLEROMA_UI_CMD")) |cmd| {
        const argv = try splitCmdLine(arena, cmd);
        if (argv.len == 0) return error.EmptyCommand;
        out.mode = .command;
        out.command = argv;
    }
    if (env.get("PLEROMA_NO_UI")) |v| {
        if (std.mem.eql(u8, v, "1")) {
            out.mode = .none;
        }
    }
    return out;
}

pub fn setUi(cfg: *Config, ui_cfg: UiConfig) void {
    cfg.ui = ui_cfg;
}

pub fn resetUi(cfg: *Config) void {
    cfg.ui = null;
}

fn nonEmpty(env: *const Map, key: []const u8) ?[]const u8 {
    const v = env.get(key) orelse return null;
    return if (v.len == 0) null else v;
}

// ---- load / parse / save -----------------------------------------------------

pub const ParseError = error{
    InvalidConfig,
    UnknownPreset,
    EmptyCommand,
    UnclosedQuote,
    OutOfMemory,
};

/// Loads `<data_dir>/config.json`. A missing file returns an empty default Config.
pub fn load(arena: Allocator, io: std.Io, data_dir: []const u8) !Config {
    const path = try std.fs.path.join(arena, &.{ data_dir, file_name });
    const bytes = Dir.cwd().readFileAlloc(io, path, arena, .limited(max_config_bytes)) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => return err,
    };
    if (std.mem.trim(u8, bytes, " \t\r\n").len == 0) return .{};
    return parse(arena, bytes);
}

/// Loads `<data_dir>/config.json`, falling back to an empty Config on any read/parse error.
pub fn loadBestEffort(arena: Allocator, io: std.Io, data_dir: []const u8) Config {
    return load(arena, io, data_dir) catch .{};
}

/// Parses config.json bytes into Config, capturing unknown top-level keys in `extra`.
pub fn parse(arena: Allocator, bytes: []const u8) ParseError!Config {
    const root = std.json.parseFromSliceLeaky(Value, arena, bytes, .{ .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidConfig,
    };
    if (root != .object) return error.InvalidConfig;

    var cfg: Config = .{};
    var extras: std.ArrayList(ExtraField) = .empty;
    var it = root.object.iterator();
    while (it.next()) |kv| {
        const key = kv.key_ptr.*;
        const val = kv.value_ptr.*;
        if (std.mem.eql(u8, key, "default_agent")) {
            cfg.default_agent = try optNonEmptyStr(arena, val);
        } else if (std.mem.eql(u8, key, "archon_skill")) {
            cfg.archon_skill = try optNonEmptyStr(arena, val);
        } else if (std.mem.eql(u8, key, "rex")) {
            cfg.rex = try optNonEmptyStr(arena, val);
        } else if (std.mem.eql(u8, key, "claude")) {
            cfg.claude = try optNonEmptyStr(arena, val);
        } else if (std.mem.eql(u8, key, "harnesses")) {
            if (val == .null) continue;
            if (val != .object) return error.InvalidConfig;
            cfg.harnesses = try parseHarnesses(arena, val.object);
        } else if (std.mem.eql(u8, key, "ui")) {
            cfg.ui = try parseUi(arena, val);
        } else {
            try extras.append(arena, .{ .key = try arena.dupe(u8, key), .value = val });
        }
    }
    cfg.extra = extras.items;
    return cfg;
}

/// The `agent_env` pairs for one role as "K=V" strings, in file order. The key is read from `cfg.extra`
/// (config.json keeps it verbatim). A name that is not [A-Za-z_][A-Za-z0-9_]*, one that starts with
/// PLEROMA_ (any case), and a value that is not a string are left out; each one's description is added to
/// `skipped` when given, so the caller can log it. A launch never fails over this key.
pub fn agentEnv(arena: Allocator, cfg: Config, role: model.Role, skipped: ?*std.ArrayList([]const u8)) error{OutOfMemory}![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (cfg.extra) |e| {
        if (!std.mem.eql(u8, e.key, "agent_env")) continue;
        if (e.value != .object) {
            if (skipped) |s| try s.append(arena, "agent_env is not an object");
            continue;
        }
        const roles = e.value.object.get(@tagName(role)) orelse continue;
        if (roles != .object) {
            if (skipped) |s| try s.append(arena, try std.fmt.allocPrint(arena, "agent_env.{t} is not an object", .{role}));
            continue;
        }
        var it = roles.object.iterator();
        while (it.next()) |kv| {
            const k = kv.key_ptr.*;
            if (!validEnvName(k) or kv.value_ptr.* != .string) {
                if (skipped) |s| try s.append(arena, try std.fmt.allocPrint(arena, "agent_env.{t}.{s} ignored", .{ role, k }));
                continue;
            }
            try out.append(arena, try std.fmt.allocPrint(arena, "{s}={s}", .{ k, kv.value_ptr.string }));
        }
    }
    return out.items;
}

fn validEnvName(k: []const u8) bool {
    if (k.len == 0 or std.ascii.isDigit(k[0])) return false;
    for (k) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    return !(k.len >= 8 and std.ascii.eqlIgnoreCase(k[0..8], "PLEROMA_"));
}

fn optNonEmptyStr(arena: Allocator, v: Value) ParseError!?[]const u8 {
    return switch (v) {
        .null => null,
        .string => |s| if (s.len == 0) null else try arena.dupe(u8, s),
        else => error.InvalidConfig,
    };
}

fn parseHarnesses(arena: Allocator, obj: std.json.ObjectMap) ParseError![]const HarnessSpec {
    var list: std.ArrayList(HarnessSpec) = .empty;
    var it = obj.iterator();
    while (it.next()) |kv| {
        const name = try arena.dupe(u8, kv.key_ptr.*);
        const val = kv.value_ptr.*;
        switch (val) {
            .string => |s| {
                if (std.mem.startsWith(u8, s, "preset:")) {
                    const pname = s["preset:".len..];
                    const base = findPreset(pname) orelse return error.UnknownPreset;
                    var spec = base;
                    spec.name = name;
                    spec.preset = base.name;
                    try list.append(arena, spec);
                } else {
                    const argv = try splitCmdLine(arena, s);
                    if (argv.len == 0) return error.EmptyCommand;
                    try list.append(arena, .{ .name = name, .command = argv });
                }
            },
            .object => |o| {
                var spec: HarnessSpec = .{ .name = name, .command = &.{} };
                if (o.get("preset")) |pv| {
                    if (try optNonEmptyStr(arena, pv)) |pname| {
                        const base = findPreset(pname) orelse return error.UnknownPreset;
                        spec = base;
                        spec.name = name;
                        spec.preset = base.name;
                    }
                }
                if (o.get("command")) |cv| {
                    spec.command = try parseArgvValue(arena, cv);
                }
                if (spec.command.len == 0) return error.EmptyCommand;
                if (o.get("resume")) |rv| {
                    if (rv == .null) {
                        spec.@"resume" = null;
                    } else {
                        const rargv = try parseArgvValue(arena, rv);
                        spec.@"resume" = if (rargv.len == 0) null else rargv;
                    }
                }
                if (o.get("model_flag")) |v| spec.model_flag = try optNonEmptyStr(arena, v);
                if (o.get("add_dir_flag")) |v| spec.add_dir_flag = try optNonEmptyStr(arena, v);
                if (o.get("glyph")) |v| spec.glyph = try optNonEmptyStr(arena, v);
                if (o.get("description")) |v| spec.description = try optNonEmptyStr(arena, v);
                try list.append(arena, spec);
            },
            else => return error.InvalidConfig,
        }
    }
    return list.items;
}

fn parseArgvValue(arena: Allocator, v: Value) ParseError![]const []const u8 {
    switch (v) {
        .string => |s| {
            const argv = try splitCmdLine(arena, s);
            if (argv.len == 0) return error.EmptyCommand;
            return argv;
        },
        .array => |arr| {
            if (arr.items.len == 0) return error.EmptyCommand;
            const out = try arena.alloc([]const u8, arr.items.len);
            for (arr.items, out) |item, *slot| {
                if (item != .string) return error.InvalidConfig;
                slot.* = try arena.dupe(u8, item.string);
            }
            return out;
        },
        else => return error.InvalidConfig,
    }
}

fn parseUi(arena: Allocator, val: Value) ParseError!?UiConfig {
    switch (val) {
        .null => return null,
        .bool => |b| return if (b) null else .{ .mode = .none },
        .string => |s| {
            const trimmed = std.mem.trim(u8, s, " \t\r\n");
            if (trimmed.len == 0 or std.mem.eql(u8, trimmed, "auto")) return null;
            if (std.mem.eql(u8, trimmed, "none")) return .{ .mode = .none };
            const argv = try splitCmdLine(arena, trimmed);
            if (argv.len == 0) return error.EmptyCommand;
            return .{ .mode = .command, .command = argv };
        },
        .object => |o| {
            var ui: UiConfig = .{};
            var mode_explicit: ?UiMode = null;
            if (o.get("mode")) |mv| {
                if (mv != .null) {
                    if (mv != .string) return error.InvalidConfig;
                    mode_explicit = std.meta.stringToEnum(UiMode, mv.string) orelse return error.InvalidConfig;
                }
            }
            if (o.get("command")) |cv| {
                if (cv != .null) {
                    ui.command = try parseArgvValue(arena, cv);
                }
            }
            if (o.get("web_dir")) |v| ui.web_dir = try optNonEmptyStr(arena, v);
            if (o.get("allow_origins")) |ov| {
                if (ov != .null) {
                    if (ov != .array) return error.InvalidConfig;
                    var list: std.ArrayList([]const u8) = .empty;
                    for (ov.array.items) |item| {
                        if (item != .string) return error.InvalidConfig;
                        if (item.string.len > 0) try list.append(arena, try arena.dupe(u8, item.string));
                    }
                    ui.allow_origins = list.items;
                }
            }
            if (o.get("rex_flavor")) |v| ui.rex_flavor = try optNonEmptyStr(arena, v);
            if (o.get("rex_options")) |v| {
                if (v == .null) {
                    ui.rex_options = null;
                } else if (v == .object) {
                    ui.rex_options = v;
                } else {
                    return error.InvalidConfig;
                }
            }
            if (o.get("open_in_rex")) |v| {
                if (v == .null) {
                    ui.open_in_rex = true;
                } else if (v == .bool) {
                    ui.open_in_rex = v.bool;
                } else {
                    return error.InvalidConfig;
                }
            }
            if (mode_explicit) |m| {
                ui.mode = m;
                if (m == .command and ui.command.len == 0) return error.EmptyCommand;
            } else if (ui.command.len > 0) {
                ui.mode = .command;
            } else {
                ui.mode = .auto;
            }
            return ui;
        },
        else => return error.InvalidConfig,
    }
}

/// Saves `cfg` atomically to `<data_dir>/config.json` (`0o600` on POSIX), creating `<data_dir>`
/// if needed. Preserves unknown top-level keys from `cfg.extra` as well as any unknown top-level
/// keys currently present on disk.
pub fn save(arena: Allocator, io: std.Io, data_dir: []const u8, cfg: Config) !void {
    var merged = cfg;
    // Also merge unknown top-level keys currently on disk that aren't already in cfg.extra.
    if (load(arena, io, data_dir)) |disk| {
        if (disk.extra.len > 0) {
            var extras: std.ArrayList(ExtraField) = .empty;
            for (cfg.extra) |e| try extras.append(arena, e);
            for (disk.extra) |de| {
                var exists = false;
                for (extras.items) |e| {
                    if (std.mem.eql(u8, e.key, de.key)) {
                        exists = true;
                        break;
                    }
                }
                if (!exists) try extras.append(arena, de);
            }
            merged.extra = extras.items;
        }
    } else |_| {}

    const bytes = try formatJson(arena, merged);
    var dir = try Dir.cwd().createDirPathOpen(io, data_dir, .{});
    defer dir.close(io);
    const tmp = file_name ++ ".tmp";
    errdefer dir.deleteFile(io, tmp) catch {};
    {
        const f = try dir.createFile(io, tmp, .{});
        defer f.close(io);
        if (!platform.is_windows) {
            _ = std.c.fchmod(f.handle, 0o600);
        }
        try f.writeStreamingAll(io, bytes);
    }
    try dir.rename(tmp, dir, file_name, io);
}

/// Formats Config as pretty-printed JSON (ending with `\n`), preserving `cfg.extra` verbatim.
pub fn formatJson(arena: Allocator, cfg: Config) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    var s: Stringify = .{ .writer = &aw.writer, .options = .{ .whitespace = .indent_2 } };
    try s.beginObject();
    if (cfg.default_agent) |v| if (v.len > 0) {
        try s.objectField("default_agent");
        try s.write(v);
    };
    if (cfg.archon_skill) |v| if (v.len > 0) {
        try s.objectField("archon_skill");
        try s.write(v);
    };
    if (cfg.rex) |v| if (v.len > 0) {
        try s.objectField("rex");
        try s.write(v);
    };
    if (cfg.claude) |v| if (v.len > 0) {
        try s.objectField("claude");
        try s.write(v);
    };
    if (cfg.harnesses.len > 0) {
        try s.objectField("harnesses");
        try s.beginObject();
        for (cfg.harnesses) |h| {
            try s.objectField(h.name);
            if (isUnmodifiedPreset(h)) |pname| {
                const short = try std.fmt.allocPrint(arena, "preset:{s}", .{pname});
                try s.write(short);
            } else {
                try s.beginObject();
                try s.objectField("command");
                try s.write(h.command);
                if (h.@"resume") |r| {
                    try s.objectField("resume");
                    try s.write(r);
                }
                if (h.model_flag) |v| {
                    try s.objectField("model_flag");
                    try s.write(v);
                }
                if (h.add_dir_flag) |v| {
                    try s.objectField("add_dir_flag");
                    try s.write(v);
                }
                if (h.glyph) |v| {
                    try s.objectField("glyph");
                    try s.write(v);
                }
                if (h.description) |v| {
                    try s.objectField("description");
                    try s.write(v);
                }
                if (h.preset) |v| {
                    try s.objectField("preset");
                    try s.write(v);
                }
                try s.endObject();
            }
        }
        try s.endObject();
    }
    if (cfg.ui) |u| {
        try s.objectField("ui");
        const is_pure_none = u.mode == .none and
            u.command.len == 0 and
            u.web_dir == null and
            u.allow_origins.len == 0 and
            u.rex_flavor == null and
            u.rex_options == null and
            u.open_in_rex;
        if (is_pure_none) {
            try s.write("none");
        } else {
            try s.beginObject();
            if (u.mode != .auto) {
                try s.objectField("mode");
                try s.write(@tagName(u.mode));
            }
            if (u.command.len > 0) {
                try s.objectField("command");
                try s.write(u.command);
            }
            if (u.web_dir) |v| if (v.len > 0) {
                try s.objectField("web_dir");
                try s.write(v);
            };
            if (u.allow_origins.len > 0) {
                try s.objectField("allow_origins");
                try s.write(u.allow_origins);
            }
            if (u.rex_flavor) |v| if (v.len > 0) {
                try s.objectField("rex_flavor");
                try s.write(v);
            };
            if (u.rex_options) |v| {
                try s.objectField("rex_options");
                try s.write(v);
            }
            if (!u.open_in_rex) {
                try s.objectField("open_in_rex");
                try s.write(false);
            }
            try s.endObject();
        }
    }
    for (cfg.extra) |e| {
        try s.objectField(e.key);
        try s.write(e.value);
    }
    try s.endObject();
    try aw.writer.writeByte('\n');
    return aw.written();
}

fn isUnmodifiedPreset(h: HarnessSpec) ?[]const u8 {
    const pname = h.preset orelse return null;
    const p = findPreset(pname) orelse return null;
    if (!eqlArgv(h.command, p.command)) return null;
    if (!eqlOptArgv(h.@"resume", p.@"resume")) return null;
    if (!eqlOptStr(h.model_flag, p.model_flag)) return null;
    if (!eqlOptStr(h.add_dir_flag, p.add_dir_flag)) return null;
    if (!eqlOptStr(h.glyph, p.glyph)) return null;
    if (!eqlOptStr(h.description, p.description)) return null;
    return pname;
}

fn eqlArgv(a: []const []const u8, b: []const []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (!std.mem.eql(u8, x, y)) return false;
    return true;
}

fn eqlOptArgv(a: ?[]const []const u8, b: ?[]const []const u8) bool {
    if (a == null and b == null) return true;
    if (a == null or b == null) return false;
    return eqlArgv(a.?, b.?);
}

fn eqlOptStr(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null and b == null) return true;
    if (a == null or b == null) return false;
    return std.mem.eql(u8, a.?, b.?);
}

// ---- config mutation helpers -------------------------------------------------

pub const MutateError = NameError || error{
    MissingCommand,
    EmptyCommand,
    UnclosedQuote,
    BuiltinHarness,
    UnknownHarness,
    OutOfMemory,
};

/// Adds or replaces a preset or custom harness in `cfg`.
pub fn addPresetOrCustom(arena: Allocator, cfg: *Config, opts: AddOptions) MutateError!void {
    try validateHarnessName(opts.name);
    var spec: HarnessSpec = undefined;
    const cmd_text = if (opts.cmd) |c| std.mem.trim(u8, c, " \t\r\n") else "";
    if (cmd_text.len == 0) {
        const base = findPreset(opts.name) orelse return error.MissingCommand;
        spec = base;
        spec.name = try arena.dupe(u8, opts.name);
        spec.preset = base.name;
    } else {
        const argv = try splitCmdLine(arena, cmd_text);
        if (argv.len == 0) return error.EmptyCommand;
        spec = .{
            .name = try arena.dupe(u8, opts.name),
            .command = argv,
            .preset = if (findPreset(opts.name)) |p| p.name else null,
        };
    }
    if (opts.resume_cmd) |rc| {
        const trimmed = std.mem.trim(u8, rc, " \t\r\n");
        if (trimmed.len > 0) {
            const rargv = try splitCmdLine(arena, trimmed);
            if (rargv.len == 0) return error.EmptyCommand;
            spec.@"resume" = rargv;
        }
    }
    if (opts.model_flag) |v| if (v.len > 0) {
        spec.model_flag = try arena.dupe(u8, v);
    };
    if (opts.add_dir_flag) |v| if (v.len > 0) {
        spec.add_dir_flag = try arena.dupe(u8, v);
    };
    if (opts.glyph) |v| if (v.len > 0) {
        spec.glyph = try arena.dupe(u8, v);
    };
    if (opts.description) |v| if (v.len > 0) {
        spec.description = try arena.dupe(u8, v);
    };

    var list: std.ArrayList(HarnessSpec) = .empty;
    var replaced = false;
    for (cfg.harnesses) |h| {
        if (std.mem.eql(u8, h.name, spec.name)) {
            try list.append(arena, spec);
            replaced = true;
        } else {
            try list.append(arena, h);
        }
    }
    if (!replaced) try list.append(arena, spec);
    cfg.harnesses = list.items;
}

/// Removes a configured harness. Returns true if it existed and was removed.
/// Refuses to remove builtin harness (`claude`).
pub fn removeHarness(arena: Allocator, cfg: *Config, name: []const u8) MutateError!bool {
    if (isBuiltin(name)) return error.BuiltinHarness;
    var list: std.ArrayList(HarnessSpec) = .empty;
    var removed = false;
    for (cfg.harnesses) |h| {
        if (std.mem.eql(u8, h.name, name)) {
            removed = true;
        } else {
            try list.append(arena, h);
        }
    }
    cfg.harnesses = list.items;
    if (removed) {
        if (cfg.default_agent) |d| {
            if (std.mem.eql(u8, d, name)) cfg.default_agent = null;
        }
    }
    return removed;
}

/// Sets `default_agent` to `"claude"` or any currently enabled harness.
pub fn setDefaultAgent(arena: Allocator, cfg: *Config, name: []const u8) MutateError!void {
    if (!isBuiltin(name) and findHarness(cfg.*, name) == null) return error.UnknownHarness;
    cfg.default_agent = try arena.dupe(u8, name);
}

// ---- tokenizer & placeholder expansion ---------------------------------------

/// Splits a command string into argv tokens, honoring single and double quotes.
/// Inside double quotes, `\"` and `\\` unescape to `"` and `\`; other backslashes
/// (such as Windows paths) are kept verbatim.
pub fn splitCmdLine(arena: Allocator, raw: []const u8) error{ UnclosedQuote, OutOfMemory }![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var cur: std.ArrayList(u8) = .empty;
    var in_token = false;
    var quote: u8 = 0;
    var i: usize = 0;

    while (i < raw.len) : (i += 1) {
        const c = raw[i];
        if (quote != 0) {
            if (quote == '"' and c == '\\' and i + 1 < raw.len and (raw[i + 1] == '"' or raw[i + 1] == '\\')) {
                i += 1;
                try cur.append(arena, raw[i]);
                continue;
            }
            if (c == quote) {
                quote = 0;
                continue;
            }
            try cur.append(arena, c);
            continue;
        }
        switch (c) {
            ' ', '\t', '\r', '\n' => {
                if (in_token) {
                    try out.append(arena, try cur.toOwnedSlice(arena));
                    in_token = false;
                }
            },
            '\'', '"' => {
                quote = c;
                in_token = true;
            },
            else => {
                in_token = true;
                try cur.append(arena, c);
            },
        }
    }
    if (quote != 0) return error.UnclosedQuote;
    if (in_token) try out.append(arena, try cur.toOwnedSlice(arena));
    return out.items;
}

/// Returns true when the template chosen for `mode` contains `placeholder` (e.g. `"{role_file}"`).
pub fn usesPlaceholder(spec: HarnessSpec, mode: model.LaunchMode, placeholder: []const u8) bool {
    const tmpl = if (mode == .@"resume") (spec.@"resume" orelse spec.command) else spec.command;
    for (tmpl) |arg| {
        if (std.mem.find(u8, arg, placeholder) != null) return true;
    }
    return false;
}

/// Expands a harness command template into exact argv elements (no shell evaluation).
/// Replaces `{prompt}`, `{brief}`, `{codex}`, `{shared}`, `{role_file}`, `{mcp_config}`,
/// `{mcp_json}`, `{pleroma}`, `{cwd}`, `{name}`, `{id}`, `{model}`.
/// If `vars.model` is null and the template has a flag followed by `"{model}"` (e.g. `--model {model}`),
/// both elements are omitted cleanly.
/// If `vars.model` is non-empty and `{model}` wasn't expanded in the template and `spec.model_flag` is set,
/// appends `[model_flag, model]`.
/// If `spec.add_dir_flag` is set and `{shared}` wasn't expanded in the template,
/// appends `[add_dir_flag, vars.shared]`.
pub fn expandArgv(arena: Allocator, spec: HarnessSpec, mode: model.LaunchMode, vars: ExpandVars) error{OutOfMemory}![]const []const u8 {
    const tmpl = if (mode == .@"resume") (spec.@"resume" orelse spec.command) else spec.command;
    var out: std.ArrayList([]const u8) = .empty;
    var used_model = false;
    var used_shared = false;

    var i: usize = 0;
    while (i < tmpl.len) : (i += 1) {
        const arg = tmpl[i];
        // Handle optional "--model {model}" pair when no model was supplied.
        if (vars.model == null or vars.model.?.len == 0) {
            if (i + 1 < tmpl.len and std.mem.eql(u8, tmpl[i + 1], "{model}") and std.mem.startsWith(u8, arg, "-")) {
                used_model = true;
                i += 1;
                continue;
            }
            if (std.mem.eql(u8, arg, "{model}")) {
                used_model = true;
                continue;
            }
        }
        const expanded = try expandOne(arena, arg, vars, &used_model, &used_shared);
        try out.append(arena, expanded);
    }

    if (vars.model) |m| {
        if (m.len > 0 and !used_model) {
            if (spec.model_flag) |flag| {
                if (flag.len > 0) {
                    try out.append(arena, try arena.dupe(u8, flag));
                    try out.append(arena, try arena.dupe(u8, m));
                }
            }
        }
    }
    if (!used_shared) {
        if (spec.add_dir_flag) |flag| {
            if (flag.len > 0 and vars.shared.len > 0) {
                try out.append(arena, try arena.dupe(u8, flag));
                try out.append(arena, try arena.dupe(u8, vars.shared));
            }
        }
    }

    return out.items;
}

fn expandOne(arena: Allocator, arg: []const u8, vars: ExpandVars, used_model: *bool, used_shared: *bool) error{OutOfMemory}![]const u8 {
    const replacements = [_]struct { key: []const u8, val: []const u8, is_model: bool = false, is_shared: bool = false }{
        .{ .key = "{prompt}", .val = vars.prompt },
        .{ .key = "{brief}", .val = vars.brief },
        .{ .key = "{codex}", .val = vars.codex },
        .{ .key = "{shared}", .val = vars.shared, .is_shared = true },
        .{ .key = "{role_file}", .val = vars.role_file },
        .{ .key = "{mcp_config}", .val = vars.mcp_config },
        .{ .key = "{mcp_json}", .val = vars.mcp_json },
        .{ .key = "{pleroma}", .val = vars.pleroma },
        .{ .key = "{cwd}", .val = vars.cwd },
        .{ .key = "{name}", .val = vars.name },
        .{ .key = "{id}", .val = vars.id },
        .{ .key = "{model}", .val = vars.model orelse "", .is_model = true },
    };

    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < arg.len) {
        if (arg[i] == '{') {
            var matched = false;
            for (replacements) |r| {
                if (std.mem.startsWith(u8, arg[i..], r.key)) {
                    try out.appendSlice(arena, r.val);
                    if (r.is_model) used_model.* = true;
                    if (r.is_shared) used_shared.* = true;
                    i += r.key.len;
                    matched = true;
                    break;
                }
            }
            if (matched) continue;
        }
        try out.append(arena, arg[i]);
        i += 1;
    }
    return out.items;
}

/// Expands UI placeholders `{data}`, `{server_json}`, `{url}`, `{ui_url}`, `{port}`, `{pleroma}`
/// in a single string (single-pass, no shell evaluation, never exposes `admin_token`).
pub fn expandUiString(arena: Allocator, raw: []const u8, vars: UiExpandVars) error{OutOfMemory}![]const u8 {
    const replacements = [_]struct { key: []const u8, val: []const u8 }{
        .{ .key = "{data}", .val = vars.data },
        .{ .key = "{server_json}", .val = vars.server_json },
        .{ .key = "{url}", .val = vars.url },
        .{ .key = "{ui_url}", .val = vars.ui_url },
        .{ .key = "{port}", .val = vars.port },
        .{ .key = "{pleroma}", .val = vars.pleroma },
    };

    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] == '{') {
            var matched = false;
            for (replacements) |r| {
                if (std.mem.startsWith(u8, raw[i..], r.key)) {
                    try out.appendSlice(arena, r.val);
                    i += r.key.len;
                    matched = true;
                    break;
                }
            }
            if (matched) continue;
        }
        try out.append(arena, raw[i]);
        i += 1;
    }
    return out.items;
}

/// Expands a UI command template into exact argv elements (no shell evaluation).
pub fn expandUiArgv(arena: Allocator, template: []const []const u8, vars: UiExpandVars) error{OutOfMemory}![]const []const u8 {
    const out = try arena.alloc([]const u8, template.len);
    for (template, out) |arg, *slot| {
        slot.* = try expandUiString(arena, arg, vars);
    }
    return out;
}

/// Recursively expands UI placeholders in string leaves of a `std.json.Value` (e.g. `rex_options`).
pub fn expandUiJsonValue(arena: Allocator, val: Value, vars: UiExpandVars) error{OutOfMemory}!Value {
    return switch (val) {
        .string => |s| .{ .string = try expandUiString(arena, s, vars) },
        .array => |arr| blk: {
            var out = std.json.Array.init(arena);
            try out.ensureTotalCapacity(arr.items.len);
            for (arr.items) |item| {
                out.appendAssumeCapacity(try expandUiJsonValue(arena, item, vars));
            }
            break :blk .{ .array = out };
        },
        .object => |obj| blk: {
            var out: std.json.ObjectMap = .empty;
            var it = obj.iterator();
            while (it.next()) |kv| {
                try out.put(arena, try arena.dupe(u8, kv.key_ptr.*), try expandUiJsonValue(arena, kv.value_ptr.*, vars));
            }
            break :blk .{ .object = out };
        },
        else => val,
    };
}

/// Returns true when any element of `template` contains `placeholder` (e.g. `"{ui_url}"`).
pub fn uiUsesPlaceholder(template: []const []const u8, placeholder: []const u8) bool {
    for (template) |arg| {
        if (std.mem.find(u8, arg, placeholder) != null) return true;
    }
    return false;
}

/// Returns true when any string leaf of `val` contains `placeholder`.
pub fn uiJsonUsesPlaceholder(val: Value, placeholder: []const u8) bool {
    return switch (val) {
        .string => |s| std.mem.find(u8, s, placeholder) != null,
        .array => |arr| blk: {
            for (arr.items) |item| if (uiJsonUsesPlaceholder(item, placeholder)) break :blk true;
            break :blk false;
        },
        .object => |obj| blk: {
            var it = obj.iterator();
            while (it.next()) |kv| if (uiJsonUsesPlaceholder(kv.value_ptr.*, placeholder)) break :blk true;
            break :blk false;
        },
        else => false,
    };
}

// ---- /v1/harnesses & CLI view ------------------------------------------------

pub const HarnessInfo = struct {
    name: []const u8,
    builtin: bool,
    preset: bool,
    enabled: bool,
    available: bool,
    glyph: []const u8,
    description: []const u8,
    command: []const []const u8,
};

pub const HarnessesView = struct {
    ok: bool = true,
    default_agent: []const u8,
    harnesses: []const HarnessInfo,
};

/// Builds the canonical harnesses list shared by `GET/POST /v1/harnesses` and `pleroma harness list`:
/// `claude`, the 3 built-in presets (`copilot`, `codex`, `opencode`),
/// plus any user-added custom harnesses.
pub fn buildHarnessesView(arena: Allocator, io: std.Io, env: *const Map, cfg: Config) !HarnessesView {
    var list: std.ArrayList(HarnessInfo) = .empty;

    const claude_exe = paths.claudePath(arena, io, env, cfg.claude) catch null;
    const claude_avail = if (claude_exe) |p| paths.isExecutableFile(io, p) else false;
    try list.append(arena, .{
        .name = "claude",
        .builtin = true,
        .preset = false,
        .enabled = true,
        .available = claude_avail,
        .glyph = "",
        .description = "Claude Code (native hooks & MCP)",
        .command = &.{"claude"},
    });

    for (presets) |p| {
        const active = findHarness(cfg, p.name);
        const spec = active orelse p;
        const avail = if (spec.command.len > 0) (try paths.findOnPath(arena, io, env, spec.command[0])) != null else false;
        try list.append(arena, .{
            .name = spec.name,
            .builtin = false,
            .preset = true,
            .enabled = active != null,
            .available = avail,
            .glyph = spec.glyph orelse p.glyph orelse default_custom_glyph,
            .description = spec.description orelse p.description orelse "",
            .command = spec.command,
        });
    }

    for (cfg.harnesses) |h| {
        if (findPreset(h.name) != null) continue;
        const avail = if (h.command.len > 0) (try paths.findOnPath(arena, io, env, h.command[0])) != null else false;
        try list.append(arena, .{
            .name = h.name,
            .builtin = false,
            .preset = false,
            .enabled = true,
            .available = avail,
            .glyph = h.glyph orelse default_custom_glyph,
            .description = h.description orelse "",
            .command = h.command,
        });
    }

    return .{
        .ok = true,
        .default_agent = resolveDefaultAgent(env, cfg),
        .harnesses = list.items,
    };
}

/// Resolves display glyph for an agent when `kind == .custom`; null for `.claude`.
pub fn glyphForCustom(cfg: Config, harness_name: ?[]const u8) ?[]const u8 {
    const name = harness_name orelse return default_custom_glyph;
    if (findHarness(cfg, name)) |spec| {
        if (spec.glyph) |g| if (g.len > 0) return g;
    }
    if (findPreset(name)) |p| {
        if (p.glyph) |g| if (g.len > 0) return g;
    }
    return default_custom_glyph;
}

