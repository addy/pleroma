//! Trust checks for Claude Code and agy, the agy plugin listing, and whether an optional
//! Claude Code skill is installed. All but skillInstalled are pure: they read parsed JSON
//! or text and answer yes or no; skillInstalled looks for a file.

const std = @import("std");
const model = @import("../core/model.zig");

const Allocator = std.mem.Allocator;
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

/// agy's settings.json: trustedWorkspaces lists exactly path.
pub fn agyTrusted(agy_settings: Value, path: []const u8) bool {
    if (agy_settings != .object) return false;
    const list = agy_settings.object.get("trustedWorkspaces") orelse return false;
    if (list != .array) return false;
    for (list.array.items) |w| if (w == .string and samePath(w.string, path)) return true;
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

/// Lenient: any JSON in which some array element is the string name, or an object whose "name"
/// is name. The parse goes into arena, which the caller frees.
pub fn pluginListed(arena: Allocator, list_output: []const u8, name: []const u8) bool {
    const v = std.json.parseFromSliceLeaky(Value, arena, list_output, .{}) catch return false;
    return listed(v, name);
}

fn listed(v: Value, name: []const u8) bool {
    switch (v) {
        .array => |arr| for (arr.items) |e| {
            switch (e) {
                .string => |s| if (std.mem.eql(u8, s, name)) return true,
                .object => |o| if (o.get("name")) |n| {
                    if (n == .string and std.mem.eql(u8, n.string, name)) return true;
                },
                else => {},
            }
            if (listed(e, name)) return true;
        },
        .object => |o| for (o.values()) |e| if (listed(e, name)) return true,
        else => {},
    }
    return false;
}
