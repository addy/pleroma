//! The files Pleroma writes for agents: adapter and role files under the data folder,
//! and briefs under shared\briefs.

const std = @import("std");
const rt = @import("../rt.zig");
const configs = @import("configs.zig");
const roles = @import("roles.zig");
const recipe = @import("recipe.zig");
const brief = @import("brief.zig");
const store = @import("../server/store.zig");
const billing_config = @import("../billing/config.zig");
const billing_roles = @import("../billing/roles.zig");
const approvals_config = @import("../approvals/config.zig");
const approvals_roles = @import("../approvals/roles.zig");
const config = @import("../config.zig");
const log = @import("../log.zig");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;

/// Writes sub_path (creating directories) only when its bytes differ. True when it wrote.
pub fn writeIfChanged(io: std.Io, dir: Dir, sub_path: []const u8, bytes: []const u8) !bool {
    if (try same(io, dir, sub_path, bytes)) return false;
    if (std.fs.path.dirname(sub_path)) |d| try dir.createDirPath(io, d);
    try store.writeAtomic(io, dir, sub_path, bytes);
    return true;
}

/// True when sub_path exists and holds exactly bytes.
fn same(io: std.Io, dir: Dir, sub_path: []const u8, bytes: []const u8) !bool {
    const f = dir.openFile(io, sub_path, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => |e| return e,
    };
    defer f.close(io);
    if (try f.length(io) != bytes.len) return false;
    var buf: [4096]u8 = undefined;
    var off: usize = 0;
    while (off < bytes.len) {
        const want = @min(buf.len, bytes.len - off);
        const got = try f.readPositionalAll(io, buf[0..want], off);
        if (got != want or !std.mem.eql(u8, buf[0..want], bytes[off..][0..want])) return false;
        off += want;
    }
    return true;
}

/// adapters\claude\{archon,familiar,familiar-api,aeon}-settings.json, adapters\claude\mcp.json, adapters\roles\{archon,familiar}.md
/// and adapters\roles\aeon-<id>.md for each Aeon, under data. The settings name shared as an additional directory.
/// archon.md carries the API section while the billing module is on (Ruling 29); the Launcher calls this before
/// every launch, so a change of the switch reaches the next Archon launch or wake. While approvals is on, every
/// settings file carries the gate (the deny rules and the fail-closed Bash hook), and archon.md (after the API
/// section) and familiar.md carry their GitHub lines.
pub fn writeAdapters(arena: Allocator, io: std.Io, data: []const u8, shared: []const u8, exe: []const u8) !void {
    return writeAdaptersWith(arena, io, data, shared, exe, .{});
}

/// writeAdapters, logging each deny_tools entry it leaves out of the settings.
pub fn writeAdaptersWith(arena: Allocator, io: std.Io, data: []const u8, shared: []const u8, exe: []const u8, logger: log.Log) !void {
    var dir = try Dir.cwd().createDirPathOpen(io, data, .{});
    defer dir.close(io);
    const approvals = approvals_config.load(arena, io, data);
    const gate = try gateOf(arena, data, approvals, logger);
    _ = try writeIfChanged(io, dir, "adapters/claude/archon-settings.json", try configs.claudeSettingsWith(arena, .archon, exe, shared, &.{}, gate));
    _ = try writeIfChanged(io, dir, "adapters/claude/familiar-settings.json", try configs.claudeSettingsWith(arena, .familiar, exe, shared, &.{}, gate));
    _ = try writeIfChanged(io, dir, "adapters/claude/familiar-api-settings.json", try configs.claudeApiSettings(arena, exe, shared, gate));
    _ = try writeIfChanged(io, dir, "adapters/claude/aeon-settings.json", try configs.claudeSettingsWith(arena, .aeon, exe, shared, &.{}, gate));
    _ = try writeIfChanged(io, dir, "adapters/claude/mcp.json", try configs.claudeMcp(arena, exe));
    _ = try writeIfChanged(io, dir, "adapters/proteus/mcp.json", try configs.proteusMcp(arena, exe));
    _ = try writeIfChanged(io, dir, "adapters/agy/agent-settings.json", try configs.agyAgentSettings(arena));
    _ = try writeIfChanged(io, dir, "adapters/agy/aeon-settings.json", try configs.agyAeonSettings(arena));
    const archon = try renderArchonRole(arena, io, rt.env(), data, approvals);
    const familiar = renderFamiliarRole(approvals);
    _ = try writeIfChanged(io, dir, "adapters/roles/archon.md", archon);
    _ = try writeIfChanged(io, dir, "adapters/roles/familiar.md", familiar);
    for (roles.aeon_roles) |role| {
        const sub = try std.fmt.allocPrint(arena, "adapters/roles/aeon-{s}.md", .{role.id});
        _ = try writeIfChanged(io, dir, sub, role.text);
    }
}

/// Renders the Archon role Markdown (base + optional API billing, approvals, and configured harnesses).
pub fn renderArchonRole(arena: Allocator, io: std.Io, env: *const std.process.Environ.Map, data: []const u8, approvals: approvals_config.Config) ![]const u8 {
    const api_on = billing_config.load(arena, io, env, data).enabled;
    var archon: []const u8 = roles.archon;
    if (api_on) archon = try std.mem.concat(arena, u8, &.{ archon, "\n", billing_roles.archon_lines });
    if (approvals.on) archon = try std.mem.concat(arena, u8, &.{ archon, "\n", if (approvals.requests) approvals_roles.archon_approvals else approvals_roles.archon_gate_only });
    const cfg = config.loadBestEffort(arena, io, data);
    const env_fam = env.get("PLEROMA_DEFAULT_FAMILIAR");
    const has_custom_fam = (env_fam != null and env_fam.?.len > 0) or cfg.default_familiar != null or cfg.harnesses.len > 0;
    if (has_custom_fam) {
        const def_fam = config.resolveDefaultFamiliar(env, cfg);
        var buf: std.ArrayList(u8) = .empty;
        try buf.appendSlice(arena, archon);
        try buf.print(arena, "\n## Configured harnesses\n- Default Familiar harness: `{s}` (omit `agent` in `pleroma_spawn` to use it; its configured model and effort apply automatically unless overridden).\n- Available harnesses: `claude`", .{def_fam});
        for (cfg.harnesses) |h| {
            try buf.print(arena, ", `{s}`", .{h.name});
        }
        try buf.appendSlice(arena, ".\n");
        archon = buf.items;
    }
    return archon;
}

/// Renders the Familiar role Markdown (base + optional approvals lines).
pub fn renderFamiliarRole(approvals: approvals_config.Config) []const u8 {
    return if (!approvals.on) roles.familiar else if (approvals.requests) roles.familiar ++ approvals_roles.familiar_approvals else roles.familiar ++ approvals_roles.familiar_gate_only;
}

/// The approvals gate for Claude settings under data: null while approvals is off.
pub fn approvalsGate(arena: Allocator, io: std.Io, data: []const u8) !?configs.Gate {
    return gateOf(arena, data, approvals_config.load(arena, io, data), .{});
}

/// While approvals is on, every Claude settings file denies static_deny, the file rules that keep
/// Claude's file tools off the gate's files under data (configs.gateFileRules: error.UnsafePath,
/// and no settings written, when data is a path they can't name), and config's deny_tools, those
/// that are tool names (configs.denyToolName); the rest are logged and left out.
fn gateOf(arena: Allocator, data: []const u8, cfg: approvals_config.Config, logger: log.Log) !?configs.Gate {
    if (!cfg.on) return null;
    var deny: std.ArrayList([]const u8) = .empty;
    try deny.appendSlice(arena, &configs.static_deny);
    try deny.appendSlice(arena, try configs.gateFileRules(arena, data));
    for (cfg.deny_tools) |name| {
        if (configs.denyToolName(name)) {
            try deny.append(arena, name);
        } else {
            logger.write(.warn, "approvals: deny_tools entry {f} isn't a tool name; agents' settings leave it out", .{std.json.fmt(name, .{})});
        }
    }
    return .{ .deny = deny.items };
}

/// Writes shared\briefs\<file> and returns its absolute path.
pub fn writeBrief(arena: Allocator, io: std.Io, shared: []const u8, agent_id: []const u8, bytes: []const u8) ![]const u8 {
    const dirs: recipe.Dirs = .{ .data = std.fs.path.dirname(shared) orelse shared, .shared = shared };
    const path = try recipe.briefPath(arena, dirs, agent_id);
    var dir = try Dir.cwd().createDirPathOpen(io, std.fs.path.dirname(path).?, .{});
    defer dir.close(io);
    try store.writeAtomic(io, dir, std.fs.path.basename(path), bytes);
    return path;
}

/// The file at path, at most brief.max_source_bytes: error.TooLarge past that.
pub fn readSource(arena: Allocator, io: std.Io, path: []const u8) ![]const u8 {
    return Dir.cwd().readFileAlloc(io, path, arena, .limited(brief.max_source_bytes + 1)) catch |err| switch (err) {
        error.StreamTooLong => return error.TooLarge,
        else => |e| return e,
    };
}
