//! Abraxas: opt-in external orchestration principal.
//!
//! Manages the dedicated revocable token at `<data>/abraxas.token` (0600 on POSIX)
//! and defines the shared 13-tool MCP schema table used by both `pleroma mcp --abraxas`
//! (stdio) and `POST /v1/mcp` (Streamable HTTP inside `pleroma serve`).

const std = @import("std");
const platform = @import("platform.zig");
const identity = @import("core/identity.zig");

const Allocator = std.mem.Allocator;

pub const token_filename = "abraxas.token";

pub const ToolMeta = struct {
    name: []const u8,
    description: []const u8,
    schema: []const u8,
};

pub const mcp_tools = [_]ToolMeta{
    .{
        .name = "pleroma_whoami",
        .description = "Confirm your Abraxas identity and connection to Pleroma.",
        .schema = "{\"type\":\"object\",\"properties\":{}}",
    },
    .{
        .name = "pleroma_status",
        .description = "Read the full Pleroma state: active Archons, Familiars, Aeons, open asks, and open GitHub approval requests.",
        .schema = "{\"type\":\"object\",\"properties\":{}}",
    },
    .{
        .name = "pleroma_codex_show",
        .description = "Read the latest entries of an Archon's Codex.",
        .schema = "{\"type\":\"object\",\"properties\":{\"archon\":{\"type\":\"string\",\"description\":\"Archon name or id (e.g. iao-2)\"},\"last\":{\"type\":\"integer\",\"minimum\":1,\"description\":\"Number of recent entries (default 20)\"}},\"required\":[\"archon\"]}",
    },
    .{
        .name = "pleroma_asks",
        .description = "List open asks waiting on the human user (read-only; Abraxas cannot answer human asks).",
        .schema = "{\"type\":\"object\",\"properties\":{}}",
    },
    .{
        .name = "pleroma_approvals",
        .description = "List open and recent GitHub approval requests across all Archons (read-only; Abraxas cannot approve or deny).",
        .schema = "{\"type\":\"object\",\"properties\":{}}",
    },
    .{
        .name = "pleroma_inbox",
        .description = "Read unread replies and messages sent by Archons to Abraxas.",
        .schema = "{\"type\":\"object\",\"properties\":{\"peek\":{\"type\":\"boolean\",\"description\":\"When true, read without marking messages as read\"}}}",
    },
    .{
        .name = "pleroma_send",
        .description = "Send a message to an active or sleeping Archon (Archons only; Familiars stay behind their Archon). Delivered safely via Pleroma's inbox and nudge system.",
        .schema = "{\"type\":\"object\",\"properties\":{\"to\":{\"type\":\"string\",\"description\":\"Target Archon name or id\"},\"text\":{\"type\":\"string\",\"description\":\"Message body\"},\"wake\":{\"type\":\"boolean\",\"description\":\"When true, wake the Archon if it is currently sleeping\"},\"reply_to\":{\"type\":\"integer\",\"minimum\":1,\"description\":\"Optional mail sequence number being replied to\"}},\"required\":[\"to\",\"text\"]}",
    },
    .{
        .name = "pleroma_reply",
        .description = "Reply to an Archon's message by its mail sequence number.",
        .schema = "{\"type\":\"object\",\"properties\":{\"mail\":{\"type\":\"integer\",\"minimum\":1,\"description\":\"Mail sequence number from pleroma_inbox\"},\"text\":{\"type\":\"string\",\"description\":\"Reply body\"}},\"required\":[\"mail\",\"text\"]}",
    },
    .{
        .name = "pleroma_summon",
        .description = "Summon a new Archon for a goal in a workspace directory.",
        .schema = "{\"type\":\"object\",\"properties\":{\"name\":{\"type\":\"string\",\"description\":\"Optional pool name (Ialdabaoth, Iao, Sabaoth, Adonaios, Astaphaios, Ailoaios, Horaios); omitted draws one\"},\"goal\":{\"type\":\"string\",\"description\":\"The Archon's goal\"},\"cwd\":{\"type\":\"string\",\"description\":\"Absolute workspace directory path\"},\"agent\":{\"type\":\"string\",\"description\":\"Optional harness slug (claude or configured custom harness); omitted uses default_agent\"}},\"required\":[\"goal\",\"cwd\"]}",
    },
    .{
        .name = "pleroma_wake",
        .description = "Wake a sleeping or lost Archon (or an Aeon such as horos).",
        .schema = "{\"type\":\"object\",\"properties\":{\"target\":{\"type\":\"string\",\"description\":\"Archon name/id or Aeon name (e.g. iao-2, horos)\"},\"fresh\":{\"type\":\"boolean\",\"description\":\"Start a fresh conversation instead of resuming (Archons only)\"}},\"required\":[\"target\"]}",
    },
    .{
        .name = "pleroma_sleep",
        .description = "Put an Archon or Aeon to sleep, or omit target to put all Archons, Familiars, and Aeons to sleep.",
        .schema = "{\"type\":\"object\",\"properties\":{\"target\":{\"type\":\"string\",\"description\":\"Optional Archon name/id or Aeon name; omit to sleep all\"}}}",
    },
    .{
        .name = "pleroma_pause",
        .description = "Pause a live Familiar.",
        .schema = "{\"type\":\"object\",\"properties\":{\"familiar\":{\"type\":\"string\",\"description\":\"Familiar id (archon/slug) or unambiguous slug\"}},\"required\":[\"familiar\"]}",
    },
    .{
        .name = "pleroma_resume",
        .description = "Resume a paused or lost Familiar.",
        .schema = "{\"type\":\"object\",\"properties\":{\"familiar\":{\"type\":\"string\",\"description\":\"Familiar id (archon/slug) or unambiguous slug\"},\"fresh\":{\"type\":\"boolean\",\"description\":\"Start a fresh conversation instead of resuming\"},\"subscription\":{\"type\":\"boolean\",\"description\":\"Move an API-billed Familiar onto the subscription\"}},\"required\":[\"familiar\"]}",
    },
};

pub fn mintToken(io: std.Io) ![identity.token_len]u8 {
    var seed: [std.Random.DefaultCsprng.secret_seed_length]u8 = undefined;
    try io.randomSecure(&seed);
    var prng = std.Random.DefaultCsprng.init(seed);
    std.crypto.secureZero(u8, &seed);
    return identity.mint(prng.random());
}

/// Reads `<data_dir>/abraxas.token` if present and valid (64 lowercase hex chars).
/// Returns null when the file does not exist or is malformed.
pub fn loadToken(io: std.Io, data_dir: []const u8) ?[identity.token_len]u8 {
    var dir = std.Io.Dir.cwd().openDir(io, data_dir, .{}) catch return null;
    defer dir.close(io);
    var buf: [128]u8 = undefined;
    const raw = dir.readFile(io, token_filename, &buf) catch return null;
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len != identity.token_len) return null;
    for (trimmed) |c| {
        if (!((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'))) return null;
    }
    var out: [identity.token_len]u8 = undefined;
    @memcpy(&out, trimmed);
    std.crypto.secureZero(u8, &buf);
    return out;
}

/// Loads and hashes `<data_dir>/abraxas.token`, zeroing the plaintext buffer.
pub fn loadHash(io: std.Io, data_dir: []const u8) ?identity.TokenHash {
    var tok = loadToken(io, data_dir) orelse return null;
    defer std.crypto.secureZero(u8, &tok);
    return identity.hash(&tok);
}

/// Atomically writes `<data_dir>/abraxas.token` with mode 0600 on POSIX.
pub fn writeToken(io: std.Io, data_dir: []const u8, token: *const [identity.token_len]u8) !void {
    var dir = try std.Io.Dir.cwd().createDirPathOpen(io, data_dir, .{});
    defer dir.close(io);
    var tmp_name_buf: [64]u8 = undefined;
    const tmp_name = try std.fmt.bufPrint(&tmp_name_buf, "{s}.tmp", .{token_filename});
    {
        const f = try dir.createFile(io, tmp_name, .{ .truncate = true });
        defer f.close(io);
        if (!platform.is_windows) _ = std.c.fchmod(f.handle, 0o600);
        var line: [identity.token_len + 1]u8 = undefined;
        @memcpy(line[0..identity.token_len], token);
        line[identity.token_len] = '\n';
        defer std.crypto.secureZero(u8, &line);
        try f.writePositionalAll(io, &line, 0);
    }
    try dir.rename(tmp_name, dir, token_filename, io);
}

/// Deletes `<data_dir>/abraxas.token` if present.
pub fn deleteToken(io: std.Io, data_dir: []const u8) void {
    var dir = std.Io.Dir.cwd().openDir(io, data_dir, .{}) catch return;
    defer dir.close(io);
    dir.deleteFile(io, token_filename) catch {};
}
