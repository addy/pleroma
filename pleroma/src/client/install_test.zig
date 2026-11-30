//! pleroma install into temporary folders, with small fake exes.

const std = @import("std");
const platform = @import("../platform.zig");
const testing = std.testing;
const install = @import("install.zig");

const gpa = testing.allocator;
const io = testing.io;
const exe_name = platform.pleroma_exe_name;
const ui_name = platform.ui_exe_name;

const Rig = struct {
    tmp: testing.TmpDir = undefined,
    arena_state: std.heap.ArenaAllocator = undefined,
    root: []const u8 = "",
    from: []const u8 = "",
    ui: []const u8 = "",
    to: []const u8 = "",

    fn init(r: *Rig) !void {
        r.* = .{};
        r.arena_state = .init(gpa);
        r.tmp = testing.tmpDir(.{});
        try r.tmp.dir.createDirPath(io, "src");
        try r.tmp.dir.writeFile(io, .{ .sub_path = "src/" ++ exe_name, .data = "pleroma v1" });
        try r.tmp.dir.writeFile(io, .{ .sub_path = "src/" ++ ui_name, .data = &@as([25000]u8, @splat('u')) });
        r.root = try r.tmp.dir.realPathFileAlloc(io, ".", r.a());
        r.from = try std.fs.path.join(r.a(), &.{ r.root, "src", exe_name });
        r.ui = try std.fs.path.join(r.a(), &.{ r.root, "src", ui_name });
        r.to = try std.fs.path.join(r.a(), &.{ r.root, "dest", "bin" });
    }

    fn deinit(r: *Rig) void {
        r.tmp.cleanup();
        r.arena_state.deinit();
    }

    fn a(r: *Rig) std.mem.Allocator {
        return r.arena_state.allocator();
    }

    fn read(r: *Rig, sub: []const u8) ![]u8 {
        return r.tmp.dir.readFileAlloc(io, sub, r.a(), .limited(1 << 20));
    }

    fn exists(r: *Rig, sub: []const u8) bool {
        r.tmp.dir.access(io, sub, .{}) catch return false;
        return true;
    }
};

const win32 = struct {
    const win = std.os.windows;
    extern "kernel32" fn CreateFileW(name: [*:0]const u16, access: u32, share: u32, sec: ?*anyopaque, disposition: u32, flags: u32, template: ?win.HANDLE) callconv(.winapi) win.HANDLE;
    extern "kernel32" fn CloseHandle(h: win.HANDLE) callconv(.winapi) win.BOOL;

    /// Opens path for reading, sharing read and write but not delete, so a rename over it fails.
    fn holdOpen(path: []const u8) !win.HANDLE {
        const w = try std.unicode.utf8ToUtf16LeAllocZ(gpa, path);
        defer gpa.free(w);
        const GENERIC_READ = 0x80000000;
        const SHARE_READ_WRITE = 0x1 | 0x2;
        const OPEN_EXISTING = 3;
        const h = CreateFileW(w, GENERIC_READ, SHARE_READ_WRITE, null, OPEN_EXISTING, 0x80, null);
        if (h == win.INVALID_HANDLE_VALUE) return error.HoldFailed;
        return h;
    }
};

test "install copies both exes and a second install copies nothing" {
    var rig: Rig = .{};
    try rig.init();
    defer rig.deinit();
    const first = try install.install(io, rig.a(), rig.from, rig.ui, rig.to);
    try testing.expectEqual(@as(usize, 2), first.done.copied.len);
    try testing.expectEqual(@as(usize, 0), first.done.unchanged.len);
    try testing.expectEqualStrings("pleroma v1", try rig.read("dest/bin/" ++ exe_name));
    try testing.expectEqual(@as(usize, 25000), (try rig.read("dest/bin/" ++ ui_name)).len);
    const second = try install.install(io, rig.a(), rig.from, rig.ui, rig.to);
    try testing.expectEqual(@as(usize, 0), second.done.copied.len);
    try testing.expectEqual(@as(usize, 2), second.done.unchanged.len);
}

test "install replaces a changed exe through a .new file" {
    var rig: Rig = .{};
    try rig.init();
    defer rig.deinit();
    _ = try install.install(io, rig.a(), rig.from, rig.ui, rig.to);
    try rig.tmp.dir.writeFile(io, .{ .sub_path = "src/" ++ exe_name, .data = "pleroma v2" });
    const out = try install.install(io, rig.a(), rig.from, rig.ui, rig.to);
    try testing.expectEqual(@as(usize, 1), out.done.copied.len);
    try testing.expect(std.mem.endsWith(u8, out.done.copied[0], exe_name));
    try testing.expectEqual(@as(usize, 1), out.done.unchanged.len);
    try testing.expectEqualStrings("pleroma v2", try rig.read("dest/bin/" ++ exe_name));
    try testing.expect(!rig.exists("dest/bin/" ++ exe_name ++ ".new"));
}

test "install refuses its own folder" {
    var rig: Rig = .{};
    try rig.init();
    defer rig.deinit();
    const own = try std.fs.path.join(rig.a(), &.{ rig.root, "src" });
    const out = try install.install(io, rig.a(), rig.from, rig.ui, own);
    try testing.expect(out == .same_folder);
}

test "a target held open is in_use, names the path, and leaves no .new file" {
    if (!platform.is_windows) return error.SkipZigTest;
    var rig: Rig = .{};
    try rig.init();
    defer rig.deinit();
    _ = try install.install(io, rig.a(), rig.from, rig.ui, rig.to);
    try rig.tmp.dir.writeFile(io, .{ .sub_path = "src/" ++ exe_name, .data = "pleroma v2" });
    const target = try std.fs.path.join(rig.a(), &.{ rig.root, "dest", "bin", exe_name });
    const h = try win32.holdOpen(target);
    defer _ = win32.CloseHandle(h);
    const out = try install.install(io, rig.a(), rig.from, rig.ui, rig.to);
    try testing.expect(out == .in_use);
    try testing.expect(std.mem.endsWith(u8, out.in_use, "dest\\bin\\pleroma.exe"));
    try testing.expect(!rig.exists("dest/bin/" ++ exe_name ++ ".new"));
    try testing.expectEqualStrings("pleroma v1", try rig.read("dest/bin/" ++ exe_name));
}

test "the in-use mapping covers AccessDenied and a sharing violation" {
    try testing.expect(install.isInUse(error.AccessDenied));
    try testing.expect(install.isInUse(error.FileBusy));
    try testing.expect(install.isInUse(error.PermissionDenied));
    try testing.expect(!install.isInUse(error.FileNotFound));
    try testing.expect(!install.isInUse(error.OutOfMemory));
}

test "a failed copy leaves no .new file" {
    var rig: Rig = .{};
    try rig.init();
    defer rig.deinit();
    // A folder where the .new file must go makes the copy fail.
    try rig.tmp.dir.createDirPath(io, "dest/bin/" ++ exe_name ++ ".new");
    try testing.expect(std.meta.isError(install.install(io, rig.a(), rig.from, rig.ui, rig.to)));
    try testing.expect(!rig.exists("dest/bin/" ++ exe_name ++ ".new"));
    try testing.expect(!rig.exists("dest/bin/" ++ exe_name));
}

test "an unmapped Windows code is a failure that carries the code" {
    try testing.expectEqual(install.Replace{ .failed = 1234 }, install.classify(1234));
    try testing.expectEqual(install.Replace.in_use, install.classify(5));
    try testing.expectEqual(install.Replace.in_use, install.classify(32));
}

test "install creates a missing target folder, and refuses its own folder given as a relative path" {
    var rig: Rig = .{};
    try rig.init();
    defer rig.deinit();
    const out = try install.install(io, rig.a(), rig.from, rig.ui, rig.to);
    try testing.expect(out == .done);
    try testing.expect(rig.exists("dest/bin/" ++ exe_name));
    // testing.tmpDir's sub_path is relative to the working directory; src is the exes' folder.
    const rel = try std.fs.path.join(rig.a(), &.{ ".zig-cache", "tmp", &rig.tmp.sub_path, "src" });
    const same = try install.install(io, rig.a(), rig.from, rig.ui, rel);
    try testing.expect(same == .same_folder);
}

test "a missing UI exe installs pleroma alone" {
    var rig: Rig = .{};
    try rig.init();
    defer rig.deinit();
    const out = try install.install(io, rig.a(), rig.from, null, rig.to);
    try testing.expectEqual(@as(usize, 1), out.done.copied.len);
    try testing.expect(rig.exists("dest/bin/" ++ exe_name));
    try testing.expect(!rig.exists("dest/bin/" ++ ui_name));
}

test "the in-use message says what to stop, agents included" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    if (platform.is_windows) {
        try testing.expectEqualStrings(
            "C:\\x\\pleroma.exe is in use. Stop it first: pleroma down, close any Pleroma pane (q), and let running agents finish or pause them (their tabs run pleroma.exe). Then run install again.",
            try install.inUseMessage(arena_state.allocator(), "C:\\x\\pleroma.exe"),
        );
    } else {
        try testing.expectEqualStrings(
            "/usr/local/bin/pleroma is in use. Stop it first: pleroma down, close any Pleroma pane (q), and let running agents finish or pause them (their tabs run pleroma). Then run install again.",
            try install.inUseMessage(arena_state.allocator(), "/usr/local/bin/pleroma"),
        );
    }
}

test "the next steps run the installed exe, and say when its folder isn't on PATH" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    if (platform.is_windows) {
        const to = "C:\\Users\\a\\.local\\bin";
        const steps = "\nnext:\n" ++
            "  \"C:\\Users\\a\\.local\\bin\\pleroma.exe\" agy-plugin --install\n" ++
            "  \"C:\\Users\\a\\.local\\bin\\pleroma.exe\" doctor\n" ++
            "  \"C:\\Users\\a\\.local\\bin\\pleroma.exe\" up\n";
        const off_path = "\nC:\\Users\\a\\.local\\bin isn't on PATH; add it to run pleroma by name.\n";
        // On PATH, written another way (case, slash, trailing separator, quotes).
        try testing.expectEqualStrings(steps, try install.nextSteps(a, to, "C:\\Windows;\"c:/users/a/.local/bin/\";C:\\Tools"));
        try testing.expectEqualStrings(steps ++ off_path, try install.nextSteps(a, to, "C:\\Windows;C:\\Users\\a\\.local\\bin\\sub"));
        try testing.expectEqualStrings(steps ++ off_path, try install.nextSteps(a, to, null));
    } else {
        const to = "/Users/a/.local/bin";
        const steps = "\nnext:\n" ++
            "  \"/Users/a/.local/bin/pleroma\" agy-plugin --install\n" ++
            "  \"/Users/a/.local/bin/pleroma\" doctor\n" ++
            "  \"/Users/a/.local/bin/pleroma\" up\n";
        const off_path = "\n/Users/a/.local/bin isn't on PATH; add it to run pleroma by name:\n  export PATH=\"$HOME/.local/bin:$PATH\"\n";
        try testing.expectEqualStrings(steps, try install.nextSteps(a, to, "/usr/bin:/Users/a/.local/bin/:/bin"));
        try testing.expectEqualStrings(steps ++ off_path, try install.nextSteps(a, to, "/usr/bin:/bin"));
        try testing.expectEqualStrings(steps ++ off_path, try install.nextSteps(a, to, null));
    }
}

test "missingUiNote is silent for custom command or none, and helpful for auto" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    try testing.expect((try install.missingUiNote(a, .{ .mode = .none })) == null);
    try testing.expect((try install.missingUiNote(a, .{ .mode = .command, .command = &.{"ladybird-rex"} })) == null);
    const auto_note = (try install.missingUiNote(a, .{ .mode = .auto })).?;
    try testing.expect(std.mem.find(u8, auto_note, "optional: build ui/ with bun, or run 'pleroma ui set <cmd|none>'") != null);
}
