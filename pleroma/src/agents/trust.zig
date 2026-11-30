//! Trust check for Claude Code, and whether an optional Claude Code skill is
//! installed. claudeTrusted is pure (reads parsed JSON); skillInstalled looks
//! for a file.

const std = @import("std");
const model = @import("../core/model.zig");

const Value = std.json.Value;

pub const samePath = model.samePath;
pub const within = model.pathWithin;

/// ~/.claude.json: an entry of projects, for path or an ancestor, with hasTrustDialogAccepted true.
pub fn claudeTrusted(claude_json: Value, path: []const u8) bool {
    if (claude_json != .object) return false;
    const projects = claude_json.object.get("projects") orelse return false;
    if (projects != .object) return false;
    var it = projects.object.iterator();
    while (it.next()) |e| {
        if (!within(path, e.key_ptr.*)) continue;
        if (e.value_ptr.* != .object) continue;
        const t = e.value_ptr.object.get("hasTrustDialogAccepted") orelse continue;
        if (t == .bool and t.bool) return true;
    }
    return false;
}

/// True when `<skills_dir>/<skill_name>/SKILL.md` is a file, or so is
/// `<cwd>/.claude/skills/<skill_name>/SKILL.md` (a project skill).
pub fn skillInstalled(io: std.Io, skills_dir: []const u8, cwd: ?[]const u8, skill_name: []const u8) bool {
    if (skill_name.len == 0) return false;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const sep = std.fs.path.sep;
    if (isFile(io, std.fmt.bufPrint(&buf, "{s}{c}{s}{c}SKILL.md", .{ skills_dir, sep, skill_name, sep }) catch return false)) return true;
    const c = cwd orelse return false;
    return isFile(io, std.fmt.bufPrint(&buf, "{s}{c}.claude{c}skills{c}{s}{c}SKILL.md", .{ c, sep, sep, sep, skill_name, sep }) catch return false);
}

/// Thin wrapper for checking the optional `i-have-adhd` skill.
pub fn adhdInstalled(io: std.Io, skills_dir: []const u8, cwd: ?[]const u8) bool {
    return skillInstalled(io, skills_dir, cwd, "i-have-adhd");
}

fn isFile(io: std.Io, path: []const u8) bool {
    const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return st.kind == .file;
}
