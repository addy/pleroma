//! The role files Pleroma writes into each agent's workspace.

const std = @import("std");

const builtin = @import("builtin");

/// archon.md's verify bullet ends in this marker, filled per platform: verify runs under cmd.exe on
/// Windows and /bin/sh -c elsewhere (server/verify.zig).
const verify_marker = "{verify_command}";
const archon_src: []const u8 = @embedFile("roles/archon.md");
const verify_windows = "a cmd.exe line Pleroma runs in its folder when it calls pleroma_done, with each tool given by full path, such as C:\\…\\zig.exe build test (cmd.exe may not find tools by name; for zig in this repo, the path in tools.local.json)";
const verify_posix = "a shell line Pleroma runs with /bin/sh -c in its folder when it calls pleroma_done, such as zig build test. It gets the PATH Pleroma's server started with, so give a tool's full path when it isn't on that PATH";

pub const archon_windows: []const u8 = withVerify(verify_windows);
pub const archon_posix: []const u8 = withVerify(verify_posix);
pub const archon: []const u8 = if (builtin.os.tag == .windows) archon_windows else archon_posix;

fn withVerify(comptime line: []const u8) []const u8 {
    @setEvalBranchQuota(100_000);
    const i = comptime std.mem.indexOf(u8, archon_src, verify_marker) orelse @compileError("archon.md has no " ++ verify_marker);
    return archon_src[0..i] ++ line ++ archon_src[i + verify_marker.len ..];
}
pub const familiar: []const u8 = @embedFile("roles/familiar.md");
pub const aeon_horos: []const u8 = @embedFile("roles/aeon-horos.md");

/// An Aeon's role text, by his model.aeons id.
pub const AeonRole = struct { id: []const u8, text: []const u8 };
pub const aeon_roles = [_]AeonRole{.{ .id = "horos", .text = aeon_horos }};

/// The role text for an Aeon id, or null for an id with no role file.
pub fn aeonRole(id: []const u8) ?[]const u8 {
    for (aeon_roles) |r| {
        if (std.mem.eql(u8, r.id, id)) return r.text;
    }
    return null;
}
