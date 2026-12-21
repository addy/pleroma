const std = @import("std");
const platform = @import("platform.zig");
const paths = @import("paths.zig");

const testing = std.testing;
const Map = std.process.Environ.Map;

test "dataDir uses PLEROMA_DATA first, then OS default" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var env = Map.init(testing.allocator);
    defer env.deinit();
    try env.put("PLEROMA_DATA", if (platform.is_windows) "C:\\custom" else "/tmp/custom");
    try testing.expectEqualStrings(
        if (platform.is_windows) "C:\\custom" else "/tmp/custom",
        try paths.dataDir(arena, &env),
    );

    var env2 = Map.init(testing.allocator);
    defer env2.deinit();
    if (platform.is_windows) {
        try env2.put("LOCALAPPDATA", "C:\\L");
        try testing.expectEqualStrings("C:\\L\\pleroma", try paths.dataDir(arena, &env2));
    } else {
        try env2.put("HOME", "/Users/alice");
        try testing.expectEqualStrings("/Users/alice/.local/share/pleroma", try paths.dataDir(arena, &env2));
        try env2.put("XDG_DATA_HOME", "/Users/alice/.xdg");
        try testing.expectEqualStrings("/Users/alice/.xdg/pleroma", try paths.dataDir(arena, &env2));
    }
}

test "rexPath default and overrides" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var env = Map.init(testing.allocator);
    defer env.deinit();
    if (platform.is_windows) {
        try env.put("LOCALAPPDATA", "C:\\L");
        try testing.expectEqualStrings(
            "C:\\L\\Superlogical\\Rex\\rex.com",
            try paths.rexPath(arena, &env),
        );
        try testing.expectEqualStrings(
            "C:\\cfg\\rex.com",
            try paths.rexPathWith(arena, testing.io, &env, "C:\\cfg\\rex.com"),
        );
        try env.put("PLEROMA_REX", "D:\\r.com");
        try testing.expectEqualStrings(
            "D:\\r.com",
            try paths.rexPathWith(arena, testing.io, &env, "C:\\cfg\\rex.com"),
        );
    } else {
        try testing.expectEqualStrings(
            "/Applications/Rex.app/Contents/MacOS/rex",
            try paths.rexPath(arena, &env),
        );
        try testing.expectEqualStrings(
            "/opt/rex/bin/rex",
            try paths.rexPathWith(arena, testing.io, &env, "/opt/rex/bin/rex"),
        );
        try env.put("PLEROMA_REX", "/usr/local/bin/rex");
        try testing.expectEqualStrings(
            "/usr/local/bin/rex",
            try paths.rexPathWith(arena, testing.io, &env, "/opt/rex/bin/rex"),
        );
    }
}

test "rexServerPath follows PLEROMA_REX and OS layout" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    if (platform.is_windows) {
        var env = Map.init(testing.allocator);
        defer env.deinit();
        try env.put("PLEROMA_REX", "C:\\x\\rex.com");
        try testing.expectEqualStrings("C:\\x\\bin\\rex-server.exe", try paths.rexServerPath(arena, &env));

        var env2 = Map.init(testing.allocator);
        defer env2.deinit();
        try env2.put("LOCALAPPDATA", "C:\\L");
        try testing.expectEqualStrings("C:\\L\\Superlogical\\Rex\\bin\\rex-server.exe", try paths.rexServerPath(arena, &env2));

        var env3 = Map.init(testing.allocator);
        defer env3.deinit();
        try env3.put("PLEROMA_REX", "rex.com");
        try testing.expectEqualStrings("bin\\rex-server.exe", try paths.rexServerPath(arena, &env3));

        // Rex 1.1+ layout: rex.exe and rex-server.exe sit side by side in bin\.
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
        try tmp.dir.createDirPath(testing.io, "bin");
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "bin/rex.exe", .data = "MZ" });
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "bin/rex-server.exe", .data = "MZ" });
        const bin_rex = try std.fs.path.join(arena, &.{ root, "bin", "rex.exe" });
        const bin_srv = try std.fs.path.join(arena, &.{ root, "bin", "rex-server.exe" });
        try testing.expectEqualStrings(bin_srv, try paths.rexServerPathFor(arena, testing.io, bin_rex));
    } else {
        var env = Map.init(testing.allocator);
        defer env.deinit();
        try env.put("PLEROMA_REX", "/nonexistent/rex");
        try testing.expectEqualStrings("/nonexistent/rex", try paths.rexServerPath(arena, &env));
    }
}

test "rexAppPath and rexConfigIniPath" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env = Map.init(testing.allocator);
    defer env.deinit();
    if (platform.is_windows) {
        try testing.expectEqualStrings("C:\\x\\rex.exe", try paths.rexAppPath(arena, "C:\\x\\rex.com"));
        try env.put("LOCALAPPDATA", "C:\\L");
        try testing.expectEqualStrings("C:\\L\\Superlogical\\Rex\\config.ini", try paths.rexConfigIniPath(arena, testing.io, &env));
    } else {
        try testing.expectEqualStrings("/Applications/Rex.app/Contents/MacOS/rex", try paths.rexAppPath(arena, "/Applications/Rex.app/Contents/MacOS/rex"));
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const home = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
        try env.put("HOME", home);
        const xdg_ini = try std.fs.path.join(arena, &.{ home, ".config", "rex", "config.ini" });
        try testing.expectEqualStrings(xdg_ini, try paths.rexConfigIniPath(arena, testing.io, &env));
        try tmp.dir.createDirPath(testing.io, "Library/Application Support/Superlogical/Rex");
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "Library/Application Support/Superlogical/Rex/config.ini", .data = "remote_control = true\n" });
        const mac_ini = try std.fs.path.join(arena, &.{ home, "Library", "Application Support", "Superlogical", "Rex", "config.ini" });
        try testing.expectEqualStrings(mac_ini, try paths.rexConfigIniPath(arena, testing.io, &env));
    }
}

test "findOnPath prefers exe over cmd shim on Windows and checks PATH" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    try tmp.dir.createDirPath(testing.io, "shims");
    try tmp.dir.createDirPath(testing.io, "real");

    const shims = try std.fs.path.join(arena, &.{ root, "shims" });
    const real = try std.fs.path.join(arena, &.{ root, "real" });
    var env = Map.init(testing.allocator);
    defer env.deinit();
    const delim = [_]u8{std.fs.path.delimiter};
    try env.put("PATH", try std.mem.join(arena, &delim, &.{ shims, real }));

    if (platform.is_windows) {
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "shims/claude.cmd", .data = "@echo off\r\n" });
        // Only .cmd exists -> finds .cmd
        const first = (try paths.findOnPath(arena, testing.io, &env, "claude")).?;
        try testing.expectEqualStrings(try std.fs.path.join(arena, &.{ shims, "claude.cmd" }), first);
        // Once .exe exists even later on PATH -> prefers .exe
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "real/claude.exe", .data = "MZ" });
        const second = (try paths.findOnPath(arena, testing.io, &env, "claude")).?;
        try testing.expectEqualStrings(try std.fs.path.join(arena, &.{ real, "claude.exe" }), second);
    } else {
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "real/claude", .data = "#!/bin/sh\n" });
        const p = try std.fs.path.join(arena, &.{ real, "claude" });
        // Not executable yet -> null
        try testing.expectEqual(@as(?[]const u8, null), try paths.findOnPath(arena, testing.io, &env, "claude"));
        const pz = try arena.dupeSentinel(u8, p, 0);
        _ = std.c.chmod(pz.ptr, 0o755);
        const hit = (try paths.findOnPath(arena, testing.io, &env, "claude")).?;
        try testing.expectEqualStrings(p, hit);
    }
}

test "findOnPath prefers rex.com over the GUI rex.exe in one folder on Windows" {
    if (!platform.is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "rex.exe", .data = "MZ" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "rex.com", .data = "MZ" });
    var env = Map.init(testing.allocator);
    defer env.deinit();
    try env.put("PATH", root);
    const hit = (try paths.findOnPath(arena, testing.io, &env, "rex")).?;
    try testing.expectEqualStrings(try std.fs.path.join(arena, &.{ root, "rex.com" }), hit);
    const via = try paths.rexPathWith(arena, testing.io, &env, null);
    try testing.expectEqualStrings(try std.fs.path.join(arena, &.{ root, "rex.com" }), via);
}

test "claudePath follows env > override > PATH > default" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var env = Map.init(testing.allocator);
    defer env.deinit();
    if (platform.is_windows) {
        try env.put("USERPROFILE", "C:\\U");
        try testing.expectEqualStrings("C:\\U\\.local\\bin\\claude.exe", try paths.claudePath(arena, testing.io, &env, null));
        try testing.expectEqualStrings("C:\\cfg\\claude.exe", try paths.claudePath(arena, testing.io, &env, "C:\\cfg\\claude.exe"));
        try env.put("PLEROMA_CLAUDE", "C:\\env\\claude.exe");
        try testing.expectEqualStrings("C:\\env\\claude.exe", try paths.claudePath(arena, testing.io, &env, "C:\\cfg\\claude.exe"));
    } else {
        try env.put("HOME", "/Users/alice");
        try testing.expectEqualStrings("/cfg/claude", try paths.claudePath(arena, testing.io, &env, "/cfg/claude"));
        try env.put("PLEROMA_CLAUDE", "/env/claude");
        try testing.expectEqualStrings("/env/claude", try paths.claudePath(arena, testing.io, &env, "/cfg/claude"));
    }
}

test "sharedDir under dataDir override" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var env = Map.init(testing.allocator);
    defer env.deinit();
    const d = if (platform.is_windows) "C:\\d" else "/d";
    const want = if (platform.is_windows) "C:\\d\\shared" else "/d/shared";
    try env.put("PLEROMA_DATA", d);

    try testing.expectEqualStrings(want, try paths.sharedDir(arena_state.allocator(), &env));
}

test "ghPath: PLEROMA_GH first, then a fallback that names gh" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;

    var env = Map.init(testing.allocator);
    defer env.deinit();
    try env.put("PLEROMA_GH", "/opt/x/gh");
    try testing.expectEqualStrings("/opt/x/gh", try paths.ghPath(arena, io, &env));

    var bare = Map.init(testing.allocator);
    defer bare.deinit();
    try bare.put("PATH", "");
    try bare.put("ProgramFiles", "C:\\PF");
    const got = try paths.ghPath(arena, io, &bare);
    if (platform.is_windows) {
        try testing.expectEqualStrings("C:\\PF\\GitHub CLI\\gh.exe", got);
    } else {
        try testing.expect(std.mem.endsWith(u8, got, "/gh"));
    }
}
