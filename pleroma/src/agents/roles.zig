//! The role files Pleroma writes into each agent's workspace.

const std = @import("std");

pub const archon: []const u8 = @embedFile("roles/archon.md");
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
