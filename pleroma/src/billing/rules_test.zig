const std = @import("std");
const testing = std.testing;
const rules = @import("rules.zig");

const gpa = testing.allocator;

test "retries that switch" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try testing.expectEqualStrings("the API refused the key: authentication_failed", (try rules.retryRefusal(a, "authentication_failed")).?);
    try testing.expectEqualStrings("the API refused the key: billing_error", (try rules.retryRefusal(a, "billing_error")).?);
    try testing.expectEqualStrings("the API refused the key: account_on_hold", (try rules.retryRefusal(a, "account_on_hold")).?);
    try testing.expectEqual(@as(?[]const u8, null), try rules.retryRefusal(a, "rate_limit"));
    try testing.expectEqual(@as(?[]const u8, null), try rules.retryRefusal(a, "overloaded_error"));
    try testing.expectEqual(@as(?[]const u8, null), try rules.retryRefusal(a, ""));
}

test "results that switch" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    try testing.expectEqualStrings(
        "the API refused the key: Invalid API key · Fix external API key",
        (try rules.resultRefusal(a, .{ .is_error = true, .api_error_status = 401, .text = "Invalid API key · Fix external API key" })).?,
    );
    try testing.expectEqualStrings(
        "the API refused the key: Credit balance is too low",
        (try rules.resultRefusal(a, .{ .is_error = true, .text = "Credit balance is too low" })).?,
    );

    const unscoped = "API Error: 400 This API key is not scoped to a workspace, so this request must include the anthropic-workspace-id header with the ID of the workspace to use. Add the header, or use an API key that is scoped to a workspace.";
    try testing.expect(unscoped.len > 200);
    const got = (try rules.resultRefusal(a, .{ .is_error = true, .api_error_status = 400, .text = unscoped })).?;
    const prefix = "the API refused the key: ";
    try testing.expect(std.mem.startsWith(u8, got, prefix));
    try testing.expectEqualStrings(unscoped[0..200], got[prefix.len..]);

    try testing.expectEqualStrings(
        "the API refused the key: HTTP 402",
        (try rules.resultRefusal(a, .{ .is_error = true, .api_error_status = 402, .text = "" })).?,
    );

    try testing.expectEqual(@as(?[]const u8, null), try rules.resultRefusal(a, .{ .is_error = true, .api_error_status = 529, .text = "Overloaded" }));
    try testing.expectEqual(@as(?[]const u8, null), try rules.resultRefusal(a, .{ .is_error = true, .api_error_status = 429, .text = "Rate limited" }));
    try testing.expectEqual(@as(?[]const u8, null), try rules.resultRefusal(a, .{ .is_error = false, .api_error_status = 401, .text = "Credit balance is too low" }));
}

test "the text is cut at a UTF-8 boundary" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    // 199 ASCII bytes, then a three-byte character that would straddle byte 200.
    const text = "credit " ++ "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx" ++ "€ tail";
    const got = (try rules.resultRefusal(a, .{ .is_error = true, .text = text })).?;
    const prefix = "the API refused the key: ";
    try testing.expectEqualStrings(text[0..199], got[prefix.len..]);
    try testing.expect(std.unicode.utf8ValidateSlice(got));
}
