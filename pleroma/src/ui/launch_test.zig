const std = @import("std");
const platform = @import("../platform.zig");
const config = @import("../config.zig");
const kit = @import("../server/testkit.zig");
const launch = @import("launch.zig");

const testing = std.testing;
const io = testing.io;
const exe_name = platform.pleroma_exe_name;
const ui_name = platform.ui_exe_name;

fn touch(dir: std.Io.Dir, path: []const u8) !void {
    if (std.fs.path.dirname(path)) |d| try dir.createDirPath(io, d);
    try dir.writeFile(io, .{ .sub_path = path, .data = "x" });
}

test "findUiExe honours the order" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var st = std.heap.ArenaAllocator.init(testing.allocator);
    defer st.deinit();
    const a = st.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);

    // <root>/a/b/c/pleroma(.exe) is "self"; the dev path is <root>/ui/dist/pleroma-ui(.exe).
    const bin = try std.fs.path.join(a, &.{ root, "a", "b", "c" });
    const self_exe = try std.fs.path.join(a, &.{ bin, exe_name });
    const beside = try std.fs.path.join(a, &.{ bin, ui_name });
    const override = try std.fs.path.join(a, &.{ root, "override" ++ platform.exe_suffix });
    try tmp.dir.createDirPath(io, "a/b/c");

    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();

    // None present.
    try testing.expect((try launch.findUiExe(a, io, &env, self_exe)) == null);

    // The dev checkout path: <bin>/../../../ui/dist/pleroma-ui(.exe)
    try touch(tmp.dir, "ui/dist/" ++ ui_name);
    const dev_found = (try launch.findUiExe(a, io, &env, self_exe)).?;
    const expected_dev_suffix = try std.fs.path.join(a, &.{ "ui", "dist", ui_name });
    try testing.expect(std.mem.endsWith(u8, dev_found, expected_dev_suffix));

    // Beside pleroma(.exe) beats it.
    try touch(tmp.dir, "a/b/c/" ++ ui_name);
    try testing.expectEqualStrings(beside, (try launch.findUiExe(a, io, &env, self_exe)).?);

    // PLEROMA_UI_EXE beats both when it exists.
    try touch(tmp.dir, "override" ++ platform.exe_suffix);
    try env.put("PLEROMA_UI_EXE", override);
    try testing.expectEqualStrings(override, (try launch.findUiExe(a, io, &env, self_exe)).?);

    // Naming a missing file falls through to the next path.
    try env.put("PLEROMA_UI_EXE", try std.fs.path.join(a, &.{ root, "missing" ++ platform.exe_suffix }));
    try testing.expectEqualStrings(beside, (try launch.findUiExe(a, io, &env, self_exe)).?);
}

test "cli with a bad flag exits 2 and prints the usage" {
    const bad = [_][]const []const u8{
        &.{ "toggle", "--bogus" },
        &.{"--bogus"},
        &.{ "toggle", "--session" },
        &.{ "set", "--bogus" },
        &.{"set"},
        &.{ "show", "--bogus" },
        &.{ "reset", "--bogus" },
    };
    for (bad) |args| {
        var aw: std.Io.Writer.Allocating = .init(testing.allocator);
        defer aw.deinit();
        try testing.expectEqual(@as(u8, 2), try launch.cliTo(testing.allocator, args, &aw.writer));
        try testing.expectEqualStrings(launch.usage, aw.written());
    }
}

test "ui set, show, and reset round-trip config.json and preserve unknown keys" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var st = std.heap.ArenaAllocator.init(testing.allocator);
    defer st.deinit();
    const a = st.allocator();
    const data_dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = config.file_name, .data = "{\"api_billing\":{\"enabled\":false,\"budget_usd\":20}}\n" });

    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    const self_exe = try std.fs.path.join(a, &.{ data_dir, exe_name });

    // set custom command with web_dir, allow_origin, rex_flavor, external
    const r_set = try launch.executeSubcommand(a, io, &env, self_exe, &.{
        "set",
        "ladybird-rex --url {ui_url} --data {data}",
        "--data",
        data_dir,
        "--web-dir",
        "/srv/web",
        "--rex-flavor",
        "com.superlogical.web.ladybird",
        "--allow-origin",
        "http://localhost:5173",
        "--allow-origin",
        "http://127.0.0.1:4173",
        "--external",
    });
    try testing.expectEqual(@as(u8, 0), r_set.code);
    try testing.expect(std.mem.find(u8, r_set.stdout, "ladybird-rex") != null);

    // show --json reflects saved config
    const r_show = try launch.executeSubcommand(a, io, &env, self_exe, &.{ "show", "--data", data_dir, "--json" });
    try testing.expectEqual(@as(u8, 0), r_show.code);
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, r_show.stdout, .{});
    try testing.expectEqualStrings("command", v.object.get("mode").?.string);
    try testing.expectEqualStrings("/srv/web", v.object.get("web_dir").?.string);
    try testing.expectEqualStrings("com.superlogical.web.ladybird", v.object.get("rex_flavor").?.string);
    try testing.expect(!v.object.get("open_in_rex").?.bool);
    try testing.expectEqual(@as(usize, 2), v.object.get("allow_origins").?.array.items.len);

    // set none
    const r_none = try launch.executeSubcommand(a, io, &env, self_exe, &.{ "set", "none", "--data", data_dir });
    try testing.expectEqual(@as(u8, 0), r_none.code);
    const cfg_none = try config.load(a, io, data_dir);
    try testing.expectEqual(config.UiMode.none, cfg_none.ui.?.mode);

    // reset back to auto, api_billing still intact
    const r_reset = try launch.executeSubcommand(a, io, &env, self_exe, &.{ "reset", "--data", data_dir });
    try testing.expectEqual(@as(u8, 0), r_reset.code);
    const raw = try tmp.dir.readFileAlloc(io, config.file_name, a, .limited(64 * 1024));
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{});
    try testing.expect(parsed.object.get("ui") == null);
    try testing.expectEqual(@as(i64, 20), parsed.object.get("api_billing").?.object.get("budget_usd").?.integer);
}

test "prepareCommandLaunch expands placeholders, mints single-use ticket for {ui_url}, and never leaks admin_token" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var st = std.heap.ArenaAllocator.init(testing.allocator);
    defer st.deinit();
    const a = st.allocator();
    try tmp.dir.createDirPath(io, "web");
    try tmp.dir.writeFile(io, .{ .sub_path = "web/index.html", .data = "<h1>ok</h1>" });
    const data_dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    const web_dir = try tmp.dir.realPathFileAlloc(io, "web", a);

    var srv: kit.TestServer = undefined;
    try srv.startOpts(.{ .web_dir = web_dir });
    defer srv.stop();
    try srv.writeServerJson(tmp.dir);

    const ui_cfg: config.UiConfig = .{
        .mode = .command,
        .command = &.{ "ladybird-rex", "--url", "{ui_url}", "--api", "{url}", "--port", "{port}", "--data", "{data}", "--server", "{server_json}", "--bin", "{pleroma}" },
        .web_dir = web_dir,
    };
    const plan = try launch.prepareCommandLaunch(a, io, data_dir, "/bin/pleroma", ui_cfg);

    // {ui_url} contains a minted single-use ticket, NOT the admin_token!
    const prefix = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/ui/?ticket=", .{srv.port});
    try testing.expect(std.mem.startsWith(u8, plan.argv[2], prefix));
    try testing.expectEqual(prefix.len + 64, plan.argv[2].len);
    for (plan.argv) |arg| {
        try testing.expect(std.mem.find(u8, arg, &srv.admin_token) == null);
    }
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{srv.port}), plan.argv[4]);
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "{d}", .{srv.port}), plan.argv[6]);
    try testing.expectEqualStrings(data_dir, plan.argv[8]);
    try testing.expectEqualStrings("/bin/pleroma", plan.argv[12]);

    // Env injects PLEROMA_DATA, PLEROMA_SERVER_JSON, PLEROMA_URL, PLEROMA_PORT and never admin_token
    var saw_url = false;
    var saw_port = false;
    var saw_data = false;
    var saw_srv_json = false;
    for (plan.env) |p| {
        try testing.expect(std.mem.find(u8, p.value, &srv.admin_token) == null);
        if (std.mem.eql(u8, p.key, "PLEROMA_URL")) saw_url = true;
        if (std.mem.eql(u8, p.key, "PLEROMA_PORT")) saw_port = true;
        if (std.mem.eql(u8, p.key, "PLEROMA_DATA")) saw_data = true;
        if (std.mem.eql(u8, p.key, "PLEROMA_SERVER_JSON")) saw_srv_json = true;
    }
    try testing.expect(saw_url and saw_port and saw_data and saw_srv_json);
}
