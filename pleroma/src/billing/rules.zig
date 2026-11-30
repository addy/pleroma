//! Which API errors move an API Familiar to the subscription (trigger 2).
//! Overloads (529), rate limits (429) and server errors don't.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// An api_retry error that switches at once.
pub const retry_errors = [_][]const u8{ "authentication_failed", "billing_error", "account_on_hold" };
/// An error result's api_error_status that switches.
pub const refusal_statuses = [_]u16{ 401, 402, 403 };
/// Words in an error result's text that switch, matched ignoring ASCII case.
pub const refusal_words = [_][]const u8{ "billing", "credit", "spend limit", "spending limit", "api key", "workspace", "on hold" };

/// The longest part of a result's text that goes in the reason.
pub const max_text_bytes = 200;

/// "the API refused the key: <err>" for one of retry_errors; else null.
pub fn retryRefusal(arena: Allocator, err: []const u8) !?[]const u8 {
    for (retry_errors) |e| {
        if (std.mem.eql(u8, e, err)) return try std.fmt.allocPrint(arena, "the API refused the key: {s}", .{err});
    }
    return null;
}

pub const Result = struct { is_error: bool, api_error_status: ?u16 = null, text: []const u8 = "" };

/// For an error result whose status is a refusal or whose text holds a refusal
/// word: "the API refused the key: <text>", the text cut to 200 bytes at a
/// UTF-8 boundary, or "HTTP <status>" when it is empty. Else null.
pub fn resultRefusal(arena: Allocator, r: Result) !?[]const u8 {
    if (!r.is_error) return null;
    if (!refusalStatus(r.api_error_status) and !hasRefusalWord(r.text)) return null;
    if (r.text.len == 0) {
        return try std.fmt.allocPrint(arena, "the API refused the key: HTTP {d}", .{r.api_error_status.?});
    }
    return try std.fmt.allocPrint(arena, "the API refused the key: {s}", .{cut(r.text, max_text_bytes)});
}

fn refusalStatus(status: ?u16) bool {
    const s = status orelse return false;
    return std.mem.findScalar(u16, &refusal_statuses, s) != null;
}

fn hasRefusalWord(text: []const u8) bool {
    for (refusal_words) |w| {
        if (std.ascii.findIgnoreCase(text, w) != null) return true;
    }
    return false;
}

/// text's first max bytes at most, never ending inside a UTF-8 sequence.
fn cut(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    var n = max;
    while (n > 0 and (text[n] & 0xC0) == 0x80) n -= 1;
    return text[0..n];
}
