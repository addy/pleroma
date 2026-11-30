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
/// every launch, so a change of the switch reaches the next Archon launch or wake.
pub fn writeAdapters(arena: Allocator, io: std.Io, data: []const u8, shared: []const u8, exe: []const u8) !void {
    var dir = try Dir.cwd().createDirPathOpen(io, data, .{});
    defer dir.close(io);
    _ = try writeIfChanged(io, dir, "adapters/claude/archon-settings.json", try configs.claudeSettings(arena, .archon, exe, shared));
    _ = try writeIfChanged(io, dir, "adapters/claude/familiar-settings.json", try configs.claudeSettings(arena, .familiar, exe, shared));
    _ = try writeIfChanged(io, dir, "adapters/claude/familiar-api-settings.json", try configs.claudeApiSettings(arena, exe, shared));
    _ = try writeIfChanged(io, dir, "adapters/claude/aeon-settings.json", try configs.claudeSettings(arena, .aeon, exe, shared));
    _ = try writeIfChanged(io, dir, "adapters/claude/mcp.json", try configs.claudeMcp(arena, exe));
    const api_on = billing_config.load(arena, io, rt.env(), data).enabled;
    _ = try writeIfChanged(io, dir, "adapters/roles/archon.md", if (api_on) roles.archon ++ "\n" ++ billing_roles.archon_lines else roles.archon);
    _ = try writeIfChanged(io, dir, "adapters/roles/familiar.md", roles.familiar);
    for (roles.aeon_roles) |role| {
        const sub = try std.fmt.allocPrint(arena, "adapters/roles/aeon-{s}.md", .{role.id});
        _ = try writeIfChanged(io, dir, sub, role.text);
    }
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
