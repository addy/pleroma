//! pleroma api-billing, run as the built exe on a tmp data folder.

const std = @import("std");
const builtin = @import("builtin");
const testkit = @import("../server/testkit.zig");
const money = @import("money.zig");
const clock = @import("../server/clock.zig");
const apikey = @import("apikey.zig");

const testing = std.testing;
const gpa = testing.allocator;
const io = testing.io;

/// The CLI's own PLEROMA_API_BILLING, ignored: so an ambient one can't reach these tests.
const neutral = [_][2][]const u8{.{ "PLEROMA_API_BILLING", "" }};

fn expectHas(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.find(u8, haystack, needle) == null) {
        std.debug.print("missing \"{s}\" in:\n{s}\n", .{ needle, haystack });
        return error.TestExpectedSubstring;
    }
}

/// This month, as the child sees it: the test's clock and zone.
fn thisMonth() money.YearMonth {
    return money.monthOf(clock.nowMs(), clock.resolveOffset(null));
}

fn notSet(arena: std.mem.Allocator, data: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "api key: " ++ apikey.not_set_text, .{try apikey.keyPath(arena, data)});
}

const Billing = struct { enabled: ?bool = null, budget_usd: ?f64 = null };
const Config = struct { api_billing: Billing = .{} };

fn readConfig(arena: std.mem.Allocator, d: *testkit.ExeDir) !Config {
    return std.json.parseFromSliceLeaky(Config, arena, try d.read(arena, "data/config.json"), .{ .ignore_unknown_fields = true });
}

test "api-billing shows the switch, turns it on and off, and sets the budget, with no serve" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var d = try testkit.ExeDir.init();
    defer d.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const month = money.monthName(thisMonth().month);

    const off = try testkit.runExe(a, &d, &.{"api-billing"}, .{ .env = &neutral });
    try testing.expectEqual(@as(u8, 0), off.code);
    try testing.expectEqualStrings("api billing: off\n", off.out);
    try testing.expect(!d.exists("data/config.json"));

    const on = try testkit.runExe(a, &d, &.{ "api-billing", "on" }, .{ .env = &neutral });
    try testing.expectEqual(@as(u8, 0), on.code);
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "api billing: on (config.json)\n{s}\n{s}: $0.00 of $100\n", .{ try notSet(a, d.data), month }), on.out);
    try testing.expectEqual(true, (try readConfig(a, &d)).api_billing.enabled.?);

    const budget = try testkit.runExe(a, &d, &.{ "api-billing", "budget", "12.5" }, .{ .env = &neutral });
    try testing.expectEqual(@as(u8, 0), budget.code);
    try expectHas(budget.out, try std.fmt.allocPrint(a, "{s}: $0.00 of $12.50\n", .{month}));
    const cfg = try readConfig(a, &d);
    try testing.expectEqual(@as(f64, 12.5), cfg.api_billing.budget_usd.?);
    try testing.expectEqual(true, cfg.api_billing.enabled.?);

    for ([_][]const u8{ "-1", "1000001", "lots", "nan" }) |v| {
        const bad = try testkit.runExe(a, &d, &.{ "api-billing", "budget", v }, .{ .env = &neutral });
        try testing.expectEqual(@as(u8, 2), bad.code);
        try expectHas(bad.err, "budget must be 0 to 1000000 USD.");
    }
    try testing.expectEqual(@as(f64, 12.5), (try readConfig(a, &d)).api_billing.budget_usd.?);
    try testing.expectEqual(@as(u8, 2), (try testkit.runExe(a, &d, &.{ "api-billing", "maybe" }, .{ .env = &neutral })).code);
    try testing.expectEqual(@as(u8, 2), (try testkit.runExe(a, &d, &.{ "api-billing", "budget" }, .{ .env = &neutral })).code);

    // The override is named last, and the status follows it.
    const forced = try testkit.runExe(a, &d, &.{ "api-billing", "on" }, .{ .env = &.{.{ "PLEROMA_API_BILLING", "0" }} });
    try testing.expectEqual(@as(u8, 0), forced.code);
    try testing.expectEqualStrings("api billing: off\nPLEROMA_API_BILLING=0 overrides config.json where it is set.\n", forced.out);

    const turned_off = try testkit.runExe(a, &d, &.{ "api-billing", "off" }, .{ .env = &neutral });
    try testing.expectEqual(@as(u8, 0), turned_off.code);
    try testing.expectEqualStrings("api billing: off\n", turned_off.out);
    try testing.expectEqual(false, (try readConfig(a, &d)).api_billing.enabled.?);
}

test "api-billing reads the key and the tally, never prints the key, and takes --data" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var d = try testkit.ExeDir.init();
    defer d.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const ym = thisMonth();
    var key_buf: [7]u8 = undefined;
    const key = money.monthKey(&key_buf, ym);

    // Another folder than PLEROMA_DATA, given with --data.
    try d.tmp.dir.createDirPath(io, "other");
    const other = try std.fs.path.join(a, &.{ d.root, "other" });
    const canary = "CANARY-KEY-DO-NOT-LEAK-api-billing";
    try d.tmp.dir.writeFile(io, .{ .sub_path = "other/anthropic-api.key", .data = canary ++ "\r\n" });
    try d.tmp.dir.writeFile(io, .{ .sub_path = "other/config.json", .data = "{\"keep\":[1,2],\"api_billing\":{\"enabled\":true,\"budget_usd\":100}}" });
    try d.tmp.dir.writeFile(io, .{ .sub_path = "other/api-spend.json", .data = try std.fmt.allocPrint(a, "{{\"v\":1,\"months\":[{{\"month\":\"2001-01\",\"spent_musd\":5}},{{\"month\":\"{s}\",\"spent_musd\":12400000}}],\"agents\":[]}}", .{key}) });

    const r = try testkit.runExe(a, &d, &.{ "api-billing", "--data", other }, .{ .env = &neutral });
    try testing.expectEqual(@as(u8, 0), r.code);
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "api billing: on (config.json)\napi key: found\n{s}: $12.40 of $100\n", .{money.monthName(ym.month)}), r.out);
    try testing.expect(std.mem.find(u8, r.out, "CANARY") == null);
    try testing.expect(std.mem.find(u8, r.err, "CANARY") == null);
    // PLEROMA_DATA's folder was neither read for this nor written.
    try testing.expect(!d.exists("data/config.json"));

    // budget keeps config.json's other keys.
    try testing.expectEqual(@as(u8, 0), (try testkit.runExe(a, &d, &.{ "api-billing", "budget", "10", "--data", other }, .{ .env = &neutral })).code);
    const after = try d.read(a, "other/config.json");
    try expectHas(after, "\"keep\"");
    try expectHas(after, "\"budget_usd\": 10");

    // Over the budget, the month line says so; a corrupt tally is named.
    const over = try testkit.runExe(a, &d, &.{ "api-billing", "--data", other }, .{ .env = &neutral });
    try expectHas(over.out, try std.fmt.allocPrint(a, "{s}: $12.40 of $10: used up, so API Familiars move to the subscription\n", .{money.monthName(ym.month)}));
    try d.tmp.dir.writeFile(io, .{ .sub_path = "other/api-spend.json", .data = "{not json" });
    const corrupt = try testkit.runExe(a, &d, &.{ "api-billing", "--data", other }, .{ .env = &neutral });
    try testing.expectEqual(@as(u8, 0), corrupt.code);
    try expectHas(corrupt.out, "api-spend.json can't be read; serve keeps it as api-spend.json.bad and starts from $0\n");
}

test "a config.json that isn't a JSON object is exit 1 and stays as it is" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var d = try testkit.ExeDir.init();
    defer d.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try d.tmp.dir.writeFile(io, .{ .sub_path = "data/config.json", .data = "[1]" });
    const path = try std.fs.path.join(a, &.{ d.data, "config.json" });
    for ([_][]const []const u8{ &.{ "api-billing", "on" }, &.{ "api-billing", "budget", "5" } }) |args| {
        const r = try testkit.runExe(a, &d, args, .{ .env = &neutral });
        try testing.expectEqual(@as(u8, 1), r.code);
        try expectHas(r.err, try std.fmt.allocPrint(a, "{s} isn't a JSON object; fix it by hand first.", .{path}));
        try testing.expectEqualStrings("[1]", try d.read(a, "data/config.json"));
    }
    // The status names the problem.
    const st = try testkit.runExe(a, &d, &.{"api-billing"}, .{ .env = &neutral });
    try testing.expectEqual(@as(u8, 0), st.code);
    try expectHas(st.out, "api billing: off (");
    try expectHas(st.out, "isn't a JSON object");
}

test "with serve answering, api-billing on reloads it and shows serve's status" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var d = try testkit.ExeDir.init();
    defer d.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var serve = try testkit.ServeProc.startEnv(&d, "serve.err", &neutral, &.{});
    defer serve.kill();
    const info = try d.waitServerJson(a, null);

    const Got = struct { enabled: bool };
    const before = try testkit.fetch(a, info.port, .GET, "/v1/billing", info.admin_token, null);
    try testing.expect(!(try std.json.parseFromSliceLeaky(Got, a, before.body, .{ .ignore_unknown_fields = true })).enabled);

    const on = try testkit.runExe(a, &d, &.{ "api-billing", "on" }, .{ .env = &neutral });
    try testing.expectEqual(@as(u8, 0), on.code);
    try expectHas(on.out, "api billing: on (config.json)\n");
    // serve read config.json again without a restart.
    const after = try testkit.fetch(a, info.port, .GET, "/v1/billing", info.admin_token, null);
    try testing.expect((try std.json.parseFromSliceLeaky(Got, a, after.body, .{ .ignore_unknown_fields = true })).enabled);

    try testing.expectEqual(@as(u8, 0), (try testkit.runExe(a, &d, &.{ "api-billing", "off" }, .{ .env = &neutral })).code);
    const off = try testkit.fetch(a, info.port, .GET, "/v1/billing", info.admin_token, null);
    try testing.expect(!(try std.json.parseFromSliceLeaky(Got, a, off.body, .{ .ignore_unknown_fields = true })).enabled);
}

test "with serve answering, the status is serve's own" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var d = try testkit.ExeDir.init();
    defer d.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    // serve's environment turns the module on; this process's files say off.
    var serve = try testkit.ServeProc.startEnv(&d, "serve.err", &.{.{ "PLEROMA_API_BILLING", "1" }}, &.{});
    defer serve.kill();
    _ = try d.waitServerJson(a, null);

    const r = try testkit.runExe(a, &d, &.{"api-billing"}, .{ .env = &neutral });
    try testing.expectEqual(@as(u8, 0), r.code);
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "api billing: on (PLEROMA_API_BILLING)\n{s}\n{s}: $0.00 of $100\n", .{ try notSet(a, d.data), money.monthName(thisMonth().month) }), r.out);
}

test "an agent reads the status from the files but never changes the switch" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var d = try testkit.ExeDir.init();
    defer d.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const agent = [_][2][]const u8{ .{ "PLEROMA_API_BILLING", "" }, .{ "PLEROMA_AGENT", "sabaoth/paid" } };

    for ([_][]const []const u8{ &.{ "api-billing", "on" }, &.{ "api-billing", "off" }, &.{ "api-billing", "budget", "5" } }) |args| {
        const r = try testkit.runExe(a, &d, args, .{ .env = &agent });
        try testing.expectEqual(@as(u8, 1), r.code);
        try expectHas(r.err, "only the user changes API billing");
        try testing.expect(!d.exists("data/config.json"));
    }
    const status = try testkit.runExe(a, &d, &.{"api-billing"}, .{ .env = &agent });
    try testing.expectEqual(@as(u8, 0), status.code);
    try testing.expectEqualStrings("api billing: off\n", status.out);
}
