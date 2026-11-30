const std = @import("std");
const identity = @import("identity.zig");

test "mint is 64 lower-case hex characters and varies" {
    var prng = std.Random.DefaultPrng.init(1);
    const r = prng.random();
    const a = identity.mint(r);
    const b = identity.mint(r);
    try std.testing.expect(!std.mem.eql(u8, &a, &b));
    for (a ++ b) |c| {
        try std.testing.expect((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'));
    }
}

test "hash matches the SHA-256 test vector" {
    const hex = identity.hashToHex(identity.hash("abc"));
    try std.testing.expectEqualStrings("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", &hex);
}

test "hash round-trips through hex" {
    const h = identity.hash("x");
    const back = try identity.hashFromHex(&identity.hashToHex(h));
    try std.testing.expectEqualSlices(u8, &h, &back);
    try std.testing.expectError(error.BadHash, identity.hashFromHex("zz"));
    try std.testing.expectError(error.BadHash, identity.hashFromHex(&@as([63]u8, @splat('a'))));
    try std.testing.expectError(error.BadHash, identity.hashFromHex(&(@as([63]u8, @splat('a')) ++ "g".*)));
}

test "matches" {
    var prng = std.Random.DefaultPrng.init(1);
    var t = identity.mint(prng.random());
    const h = identity.hash(&t);
    try std.testing.expect(identity.matches(h, &t));
    var changed = t;
    changed[changed.len - 1] = if (t[t.len - 1] == 'a') 'b' else 'a';
    try std.testing.expect(!identity.matches(h, &changed));
    try std.testing.expect(!identity.matches(h, ""));
    const longer = t ++ "a".*;
    try std.testing.expect(!identity.matches(h, &longer));
}

test "uuidV4 format" {
    var prng = std.Random.DefaultPrng.init(1);
    const r = prng.random();
    const a = identity.uuidV4(r);
    const b = identity.uuidV4(r);
    try std.testing.expectEqual(@as(usize, 36), a.len);
    for ([_]usize{ 8, 13, 18, 23 }) |i| try std.testing.expectEqual(@as(u8, '-'), a[i]);
    try std.testing.expectEqual(@as(u8, '4'), a[14]);
    try std.testing.expect(std.mem.indexOfScalar(u8, "89ab", a[19]) != null);
    try std.testing.expect(!std.mem.eql(u8, &a, &b));
}

test "the same seed gives the same tokens and ids" {
    var p1 = std.Random.DefaultPrng.init(7);
    var p2 = std.Random.DefaultPrng.init(7);
    try std.testing.expectEqualSlices(u8, &identity.mint(p1.random()), &identity.mint(p2.random()));
    try std.testing.expectEqualSlices(u8, &identity.uuidV4(p1.random()), &identity.uuidV4(p2.random()));
}

test "checkConversation" {
    try std.testing.expectEqual(identity.ConversationCheck.ok, identity.checkConversation(null, null));
    try std.testing.expectEqual(identity.ConversationCheck.ok, identity.checkConversation("c1", null));
    try std.testing.expectEqual(identity.ConversationCheck.ok, identity.checkConversation("c1", "c1"));
    try std.testing.expectEqual(identity.ConversationCheck.unbound, identity.checkConversation(null, "c1"));
    try std.testing.expectEqual(identity.ConversationCheck.mismatch, identity.checkConversation("c1", "c2"));
}
