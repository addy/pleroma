//! Per-launch tokens, their hashes, UUIDs and the agy conversation check.
//! All randomness comes from the std.Random the caller passes in.

const std = @import("std");

pub const token_len = 64;
pub const TokenHash = [32]u8;

const Sha256 = std.crypto.hash.sha2.Sha256;
const hex_digits = "0123456789abcdef";

fn hexEncode(comptime n: usize, bytes: *const [n]u8) [n * 2]u8 {
    var out: [n * 2]u8 = undefined;
    for (bytes, 0..) |b, i| {
        out[i * 2] = hex_digits[b >> 4];
        out[i * 2 + 1] = hex_digits[b & 0xf];
    }
    return out;
}

/// 32 random bytes as lower-case hex.
pub fn mint(random: std.Random) [token_len]u8 {
    var raw: [token_len / 2]u8 = undefined;
    random.bytes(&raw);
    return hexEncode(raw.len, &raw);
}

pub fn hash(token: []const u8) TokenHash {
    var h: TokenHash = undefined;
    Sha256.hash(token, &h, .{});
    return h;
}

pub fn hashToHex(h: TokenHash) [64]u8 {
    return hexEncode(h.len, &h);
}

pub fn hashFromHex(hex: []const u8) error{BadHash}!TokenHash {
    if (hex.len != 64) return error.BadHash;
    var h: TokenHash = undefined;
    for (&h, 0..) |*b, i| {
        const hi = nibble(hex[i * 2]) orelse return error.BadHash;
        const lo = nibble(hex[i * 2 + 1]) orelse return error.BadHash;
        b.* = hi << 4 | lo;
    }
    return h;
}

fn nibble(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        else => null,
    };
}

/// True when `presented` is the token whose hash is `stored`.
pub fn matches(stored: TokenHash, presented: []const u8) bool {
    if (presented.len != token_len) return false;
    return std.crypto.timing_safe.eql(TokenHash, stored, hash(presented));
}

/// A random (version 4) UUID, lower-case; for Claude's --session-id.
pub fn uuidV4(random: std.Random) [36]u8 {
    var raw: [16]u8 = undefined;
    random.bytes(&raw);
    raw[6] = (raw[6] & 0x0f) | 0x40;
    raw[8] = (raw[8] & 0x3f) | 0x80;
    const hex = hexEncode(raw.len, &raw);
    var out: [36]u8 = undefined;
    var o: usize = 0;
    for (hex, 0..) |c, i| {
        if (i == 8 or i == 12 or i == 16 or i == 20) {
            out[o] = '-';
            o += 1;
        }
        out[o] = c;
        o += 1;
    }
    return out;
}

pub const ConversationCheck = enum { ok, unbound, mismatch };

/// `claimed` is the agy conversation id a call carries (null for Claude).
/// P2 refuses on .mismatch and binds on .unbound.
pub fn checkConversation(bound: ?[]const u8, claimed: ?[]const u8) ConversationCheck {
    const c = claimed orelse return .ok;
    const b = bound orelse return .unbound;
    return if (std.mem.eql(u8, b, c)) .ok else .mismatch;
}
