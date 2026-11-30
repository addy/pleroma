//! pleroma install: copies pleroma and pleroma-ui into a folder (default
//! %USERPROFILE%\.local\bin on Windows, $HOME/.local/bin on macOS/POSIX). Writes only those
//! two files there, each through a .new file renamed over the target, so a failed copy never
//! leaves a half-written binary (and on Apple Silicon macOS creates a fresh inode to avoid AMFI
//! code-signature invalidation on running binaries).
//!
//!   pleroma install [--to DIR]

const std = @import("std");
const platform = @import("../platform.zig");
const rt = @import("../rt.zig");
const paths = @import("../paths.zig");
const config = @import("../config.zig");
const trust = @import("../agents/trust.zig");
const preflight = @import("../agents/preflight.zig");
const launch = @import("../ui/launch.zig");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;

pub const Report = struct { copied: []const []const u8, unchanged: []const []const u8 };
/// in_use names the target that couldn't be replaced; failed names it with the OS error code.
pub const Outcome = union(enum) { done: Report, in_use: []const u8, failed: Failure, same_folder };
pub const Failure = struct { path: []const u8, code: u32 };

const usage = "usage: pleroma install [--to DIR]\n";
const exe_name = platform.pleroma_exe_name;
const ui_name = platform.ui_exe_name;

/// A rename error that means the target is a running or open exe: a sharing violation
/// (FileBusy) or AccessDenied, which a running exe's image usually gives.
pub fn isInUse(err: anyerror) bool {
    return err == error.AccessDenied or err == error.FileBusy or err == error.PermissionDenied;
}

/// True when both files exist and hold the same bytes; compared in chunks (the UI is ~133 MB).
fn sameBytes(io: std.Io, a_path: []const u8, b_path: []const u8) !bool {
    const a = Dir.cwd().openFile(io, a_path, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => |e| return e,
    };
    defer a.close(io);
    const b = Dir.cwd().openFile(io, b_path, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => |e| return e,
    };
    defer b.close(io);
    const len = try a.length(io);
    if (len != try b.length(io)) return false;
    var buf_a: [64 * 1024]u8 = undefined;
    var buf_b: [64 * 1024]u8 = undefined;
    var off: u64 = 0;
    while (off < len) {
        const want: usize = @intCast(@min(buf_a.len, len - off));
        if (try a.readPositionalAll(io, buf_a[0..want], off) != want) return false;
        if (try b.readPositionalAll(io, buf_b[0..want], off) != want) return false;
        if (!std.mem.eql(u8, buf_a[0..want], buf_b[0..want])) return false;
        off += want;
    }
    return true;
}

/// What replacing a target came to: replaced, held by a running or open exe, or failed with an OS code.
pub const Replace = union(enum) { replaced, in_use, failed: u32 };

/// Sharing violation (32), lock violation (33) and access denied (5) mean the target is in use.
/// std's rename reports a sharing violation as error.Unexpected, so the code comes from Windows itself.
pub fn classify(code: u32) Replace {
    const err: anyerror = switch (code) {
        5 => error.AccessDenied,
        32, 33 => error.FileBusy,
        else => return .{ .failed = code },
    };
    return if (isInUse(err)) .in_use else .{ .failed = code };
}

fn replaceFile(arena: Allocator, from: []const u8, to: []const u8) !Replace {
    if (platform.is_windows) {
        return win32.replaceFile(arena, from, to);
    } else {
        const from_z = try arena.dupeSentinel(u8, from, 0);
        const to_z = try arena.dupeSentinel(u8, to, 0);
        // Ensure installed binaries are executable before atomic rename.
        if (std.c.chmod(from_z.ptr, 0o755) != 0) {
            const err = std.c.errno(-1);
            return .{ .failed = @intFromEnum(err) };
        }
        const rc = std.c.rename(from_z.ptr, to_z.ptr);
        if (rc == 0) return .replaced;
        const err = std.c.errno(rc);
        return switch (err) {
            .TXTBSY, .ACCES, .PERM => .in_use,
            else => .{ .failed = @intFromEnum(err) },
        };
    }
}

const win32 = struct {
    const win = std.os.windows;
    const MOVEFILE_REPLACE_EXISTING: u32 = 1;

    fn replaceFile(arena: Allocator, from: []const u8, to: []const u8) !Replace {
        const wfrom = try std.unicode.wtf8ToWtf16LeAllocZ(arena, from);
        const wto = try std.unicode.wtf8ToWtf16LeAllocZ(arena, to);
        if (MoveFileExW(wfrom, wto, MOVEFILE_REPLACE_EXISTING) != .FALSE) return .replaced;
        return classify(@intFromEnum(win.GetLastError()));
    }

    extern "kernel32" fn MoveFileExW(from: [*:0]const u16, to: [*:0]const u16, flags: u32) callconv(.winapi) win.BOOL;
};

const Step = union(enum) { copied, unchanged, in_use, failed: u32 };

/// Copies src over dest unless equal: to dest.new, then renamed. The .new file is gone on every path.
fn place(arena: Allocator, io: std.Io, src: []const u8, dest: []const u8) !Step {
    if (try sameBytes(io, src, dest)) return .unchanged;
    const tmp = try std.fmt.allocPrint(arena, "{s}.new", .{dest});
    Dir.cwd().deleteFile(io, tmp) catch {}; // a stale one from an earlier run
    errdefer removeNew(io, tmp);
    try Dir.cwd().copyFile(src, Dir.cwd(), tmp, io, .{});
    const res = try replaceFile(arena, tmp, dest);
    if (res == .replaced) return .copied;
    removeNew(io, tmp);
    return switch (res) {
        .in_use => .in_use,
        .failed => |code| .{ .failed = code },
        .replaced => unreachable,
    };
}

/// Deletes the .new file (or an empty folder in its place).
fn removeNew(io: std.Io, tmp: []const u8) void {
    Dir.cwd().deleteFile(io, tmp) catch Dir.cwd().deleteDir(io, tmp) catch {};
}

/// Creates to_dir when missing, then installs from_exe as pleroma(.exe) and ui_exe (when found) as
/// pleroma-ui(.exe). Stops at the first target in use; nothing already placed is undone.
pub fn install(io: std.Io, arena: Allocator, from_exe: []const u8, ui_exe: ?[]const u8, to_dir: []const u8) !Outcome {
    try Dir.cwd().createDirPath(io, to_dir);
    const to = (try preflight.folder(arena, to_dir)) orelse return error.NotADirectory;
    const from_dir = (try preflight.folder(arena, std.fs.path.dirname(from_exe) orelse ".")) orelse return error.NotADirectory;
    if (trust.samePath(from_dir, to)) return .same_folder;

    var copied: std.ArrayList([]const u8) = .empty;
    var unchanged: std.ArrayList([]const u8) = .empty;
    const sources = [_]struct { name: []const u8, src: ?[]const u8 }{
        .{ .name = exe_name, .src = from_exe },
        .{ .name = ui_name, .src = ui_exe },
    };
    for (sources) |s| {
        const src = s.src orelse continue;
        const dest = try std.fs.path.join(arena, &.{ to, s.name });
        switch (try place(arena, io, src, dest)) {
            .copied => try copied.append(arena, dest),
            .unchanged => try unchanged.append(arena, dest),
            .in_use => return .{ .in_use = dest },
            .failed => |code| return .{ .failed = .{ .path = dest, .code = code } },
        }
    }
    return .{ .done = .{ .copied = copied.items, .unchanged = unchanged.items } };
}

/// What the user reads when a target is in use: every pleroma binary holds it, agents' tabs included.
pub fn inUseMessage(arena: Allocator, path: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{s} is in use. Stop it first: pleroma down, close any Pleroma pane (q), and let running agents finish or pause them (their tabs run {s}). Then run install again.", .{ path, exe_name });
}

/// True when one of PATH's OS-delimited entries (quotes and spaces trimmed) is dir.
pub fn onPath(path_env: []const u8, dir: []const u8) bool {
    var it = std.mem.splitScalar(u8, path_env, std.fs.path.delimiter);
    while (it.next()) |entry| {
        const e = std.mem.trim(u8, entry, " \t\"");
        if (e.len > 0 and trust.samePath(e, dir)) return true;
    }
    return false;
}

/// The next steps after an install into to (an absolute folder), each through the installed exe,
/// and a line when to isn't on path_env (PATH).
pub fn nextSteps(arena: Allocator, to: []const u8, path_env: ?[]const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    try out.writer.writeAll("\nnext:\n");
    for ([_][]const u8{ "agy-plugin --install", "doctor", "up" }) |step| {
        try out.writer.print("  \"{s}{c}{s}\" {s}\n", .{ to, std.fs.path.sep, exe_name, step });
    }
    if (!onPath(path_env orelse "", to)) {
        if (platform.is_windows) {
            try out.writer.print("\n{s} isn't on PATH; add it to run pleroma by name.\n", .{to});
        } else if (std.mem.endsWith(u8, to, "/.local/bin")) {
            try out.writer.print("\n{s} isn't on PATH; add it to run pleroma by name:\n  export PATH=\"$HOME/.local/bin:$PATH\"\n", .{to});
        } else {
            try out.writer.print("\n{s} isn't on PATH; add it to run pleroma by name:\n  export PATH=\"{s}:$PATH\"\n", .{ to, to });
        }
    }
    return out.written();
}

/// Optional guidance printed when bundled `pleroma-ui` isn't present during install.
/// Silent (null) when the user explicitly configured a custom UI command or headless mode (`none`).
pub fn missingUiNote(arena: Allocator, ui_cfg: config.UiConfig) !?[]const u8 {
    return switch (ui_cfg.mode) {
        .command, .none => null,
        .auto => try std.fmt.allocPrint(
            arena,
            "{s} not found (optional: build ui/ with bun, or run 'pleroma ui set <cmd|none>')\n",
            .{ui_name},
        ),
    };
}

pub fn cli(gpa: Allocator, args: []const []const u8) !u8 {
    var to_arg: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--to") and i + 1 < args.len) {
            i += 1;
            to_arg = args[i];
        } else {
            std.debug.print("{s}", .{usage});
            return 2;
        }
    }
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = rt.io();
    const env = rt.env();

    const to_dir = to_arg orelse blk: {
        const home = platform.homeDir(env) orelse return if (platform.is_windows) error.UserProfileNotSet else error.HomeNotSet;
        break :blk try std.fs.path.join(arena, &.{ home, ".local", "bin" });
    };
    const self_exe = try std.process.executablePathAlloc(io, arena);
    const ui_exe = try launch.findUiExe(arena, io, env, self_exe);

    var buf: [1024]u8 = undefined;
    var stdout = rt.stdout().writerStreaming(io, &buf);
    const w = &stdout.interface;
    const out = try install(io, arena, self_exe, ui_exe, to_dir);
    switch (out) {
        .same_folder => {
            std.debug.print("pleroma install: {s} is the folder {s} already runs from. Pick another with --to.\n", .{ to_dir, exe_name });
            return 2;
        },
        .in_use => |path| {
            std.debug.print("{s}\n", .{try inUseMessage(arena, path)});
            return 1;
        },
        .failed => |f| {
            const os_label = if (platform.is_windows) "Windows" else "OS";
            std.debug.print("pleroma install: can't replace {s}: {s} error {d}\n", .{ f.path, os_label, f.code });
            return 1;
        },
        .done => |rep| {
            if (ui_exe == null) {
                const ui_cfg: config.UiConfig = blk: {
                    const data_dir = paths.dataDir(arena, env) catch break :blk .{};
                    const cfg = config.loadBestEffort(arena, io, data_dir);
                    break :blk config.resolveUi(arena, env, cfg) catch .{};
                };
                if (try missingUiNote(arena, ui_cfg)) |note| {
                    std.debug.print("{s}", .{note});
                }
            }
            for (rep.copied) |p| w.print("copied     {s}\n", .{p}) catch {};
            for (rep.unchanged) |p| w.print("unchanged  {s}\n", .{p}) catch {};
            const to = (try preflight.folder(arena, to_dir)) orelse to_dir;
            w.writeAll(try nextSteps(arena, to, env.get("PATH"))) catch {};
        },
    }
    stdout.interface.flush() catch return stdout.err orelse error.WriteFailed;
    return 0;
}
