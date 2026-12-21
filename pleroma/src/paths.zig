//! Where Pleroma finds Rex, agent CLIs and its own data. Every path can be
//! overridden by an environment variable (and optionally `<data>/config.json`)
//! so probes and tests never touch the real locations.

const std = @import("std");
const platform = @import("platform.zig");
const rt = @import("rt.zig");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const Map = std.process.Environ.Map;

/// PLEROMA_DATA if set and non-empty.
/// Else Windows: %LOCALAPPDATA%\pleroma.
/// Else POSIX: $XDG_DATA_HOME/pleroma (if non-empty) else $HOME/.local/share/pleroma.
pub fn dataDir(arena: Allocator, env: *const Map) ![]const u8 {
    if (nonEmpty(env, "PLEROMA_DATA")) |p| return arena.dupe(u8, p);
    if (platform.is_windows) {
        return std.fs.path.join(arena, &.{ try localAppData(env), "pleroma" });
    } else {
        if (nonEmpty(env, "XDG_DATA_HOME")) |xdg| {
            return std.fs.path.join(arena, &.{ xdg, "pleroma" });
        }
        const home = platform.homeDir(env) orelse return error.HomeNotSet;
        return std.fs.path.join(arena, &.{ home, ".local", "share", "pleroma" });
    }
}

/// dataDir ++ sep ++ "shared".
pub fn sharedDir(arena: Allocator, env: *const Map) ![]const u8 {
    return std.fs.path.join(arena, &.{ try dataDir(arena, env), "shared" });
}

/// p as an absolute path: a relative one is taken from the working folder.
pub fn absolute(arena: Allocator, io: std.Io, p: []const u8) ![]const u8 {
    if (std.fs.path.isAbsolute(p)) return p;
    const here = try std.process.currentPathAlloc(io, arena);
    return std.fs.path.resolve(arena, &.{ here, p });
}

/// True when `path` is a regular file (and executable on POSIX).
pub fn isExecutableFile(io: std.Io, path: []const u8) bool {
    if (path.len == 0) return false;
    const st = Dir.cwd().statFile(io, path, .{}) catch return false;
    if (st.kind != .file) return false;
    if (!platform.is_windows) {
        return (st.permissions.toMode() & 0o111) != 0;
    }
    return true;
}

/// True when `path` exists as a regular file.
pub fn isFile(io: std.Io, path: []const u8) bool {
    if (path.len == 0) return false;
    const st = Dir.cwd().statFile(io, path, .{}) catch return false;
    return st.kind == .file;
}

/// Cross-platform PATH lookup using `std.fs.path.delimiter`.
/// On Windows, checks `.com` then `.exe` across PATH first (avoiding `.cmd`/`.ps1` shims
/// when a native binary exists), then falls back to `.cmd`/`.bat`. `.com` comes first, as in
/// PATHEXT: Rex ships a console `rex.com` beside its GUI `rex.exe`, and a CLI call through the
/// GUI binary opens a console window for every call.
/// On POSIX, checks regular executable files (`mode & 0o111 != 0`).
/// If `name` already contains a path separator, checks it directly without searching PATH.
pub fn findOnPath(arena: Allocator, io: std.Io, env: *const Map, name: []const u8) !?[]const u8 {
    if (name.len == 0) return null;
    if (std.mem.findAny(u8, name, "/\\") != null) {
        if (isExecutableFile(io, name)) return try arena.dupe(u8, name);
        return null;
    }
    const path_env = nonEmpty(env, "PATH") orelse return null;
    if (platform.is_windows) {
        const has_ext = hasWindowsExeExt(name);
        if (has_ext) {
            return searchPathPass(arena, io, path_env, name, &.{""});
        }
        if (try searchPathPass(arena, io, path_env, name, &.{ ".com", ".exe" })) |hit| return hit;
        return searchPathPass(arena, io, path_env, name, &.{ ".cmd", ".bat" });
    } else {
        return searchPathPass(arena, io, path_env, name, &.{""});
    }
}

fn hasWindowsExeExt(name: []const u8) bool {
    inline for (.{ ".exe", ".com", ".cmd", ".bat" }) |ext| {
        if (name.len > ext.len and std.ascii.eqlIgnoreCase(name[name.len - ext.len ..], ext)) return true;
    }
    return false;
}

fn searchPathPass(arena: Allocator, io: std.Io, path_env: []const u8, name: []const u8, exts: []const []const u8) !?[]const u8 {
    var it = std.mem.splitScalar(u8, path_env, std.fs.path.delimiter);
    while (it.next()) |raw_dir| {
        const dir = std.mem.trim(u8, raw_dir, " \t\"");
        if (dir.len == 0) continue;
        for (exts) |ext| {
            const leaf = if (ext.len == 0) name else try std.fmt.allocPrint(arena, "{s}{s}", .{ name, ext });
            const candidate = try std.fs.path.join(arena, &.{ dir, leaf });
            if (isExecutableFile(io, candidate)) return candidate;
        }
    }
    return null;
}

/// PLEROMA_REX -> PATH (`rex`) -> OS default.
pub fn rexPath(arena: Allocator, env: *const Map) ![]const u8 {
    return rexPathWith(arena, rt.io(), env, null);
}

/// PLEROMA_REX -> config override -> PATH (`rex`) -> Windows %LOCALAPPDATA%\Superlogical\Rex\rex.com
/// or macOS/POSIX `/Applications/Rex.app/Contents/MacOS/rex`.
pub fn rexPathWith(arena: Allocator, io: std.Io, env: *const Map, override: ?[]const u8) ![]const u8 {
    if (nonEmpty(env, "PLEROMA_REX")) |p| return arena.dupe(u8, p);
    if (override) |p| if (p.len > 0) return arena.dupe(u8, p);
    if (try findOnPath(arena, io, env, "rex")) |p| return p;
    if (platform.is_windows) {
        return std.fs.path.join(arena, &.{ try localAppData(env), "Superlogical", "Rex", "rex.com" });
    } else {
        return arena.dupe(u8, "/Applications/Rex.app/Contents/MacOS/rex");
    }
}

/// Resolves the Rex events server binary from `rex_path`.
/// Windows: checks sibling `<dirname(rex_path)>\rex-server.exe` first (Rex 1.1+ puts both
/// `rex.exe` and `rex-server.exe` in `bin\`), else `<dirname(rex_path)>\bin\rex-server.exe`.
/// macOS/POSIX: checks sibling `rex-server` or `bin/rex-server` beside `rex_path`,
/// else falls back directly to `rex_path`.
pub fn rexServerPathFor(arena: Allocator, io: std.Io, rex_path: []const u8) ![]const u8 {
    const dir = std.fs.path.dirname(rex_path) orelse "";
    if (platform.is_windows) {
        const sibling = try std.fs.path.join(arena, &.{ dir, "rex-server.exe" });
        if (isExecutableFile(io, sibling)) return sibling;
        return std.fs.path.join(arena, &.{ dir, "bin", "rex-server.exe" });
    } else {
        const sibling = try std.fs.path.join(arena, &.{ dir, "rex-server" });
        if (isExecutableFile(io, sibling)) return sibling;
        const bin_child = try std.fs.path.join(arena, &.{ dir, "bin", "rex-server" });
        if (isExecutableFile(io, bin_child)) return bin_child;
        return arena.dupe(u8, rex_path);
    }
}

/// `rexServerPathFor` applied to `rexPath(arena, env)`.
pub fn rexServerPath(arena: Allocator, env: *const Map) ![]const u8 {
    const rex = try rexPath(arena, env);
    return rexServerPathFor(arena, rt.io(), rex);
}

/// The Rex GUI app beside `rex_path`: `<dir>\rex.exe` on Windows, `rex_path` on macOS/POSIX.
pub fn rexAppPath(arena: Allocator, rex_path: []const u8) ![]const u8 {
    if (platform.is_windows) {
        return std.fs.path.join(arena, &.{ std.fs.path.dirname(rex_path) orelse "", "rex.exe" });
    } else {
        return arena.dupe(u8, rex_path);
    }
}

/// Rex's `config.ini`.
/// Windows: `%LOCALAPPDATA%\Superlogical\Rex\config.ini`.
/// macOS/POSIX: `$HOME/Library/Application Support/Superlogical/Rex/config.ini` if it exists,
/// else `$HOME/.config/rex/config.ini`.
pub fn rexConfigIniPath(arena: Allocator, io: std.Io, env: *const Map) ![]const u8 {
    if (platform.is_windows) {
        return std.fs.path.join(arena, &.{ try localAppData(env), "Superlogical", "Rex", "config.ini" });
    } else {
        const home = platform.homeDir(env) orelse return error.HomeNotSet;
        const app_support = try std.fs.path.join(arena, &.{ home, "Library", "Application Support", "Superlogical", "Rex", "config.ini" });
        if (isFile(io, app_support)) return app_support;
        return std.fs.path.join(arena, &.{ home, ".config", "rex", "config.ini" });
    }
}

/// Resolves the Claude Code CLI binary:
/// `PLEROMA_CLAUDE` -> `override` -> `PATH` (`claude`) -> OS fallback paths.
pub fn claudePath(arena: Allocator, io: std.Io, env: *const Map, override: ?[]const u8) ![]const u8 {
    if (nonEmpty(env, "PLEROMA_CLAUDE")) |p| return arena.dupe(u8, p);
    if (override) |p| if (p.len > 0) return arena.dupe(u8, p);
    if (try findOnPath(arena, io, env, "claude")) |p| return p;
    if (platform.is_windows) {
        const home = platform.homeDir(env) orelse return error.UserProfileNotSet;
        return std.fs.path.join(arena, &.{ home, ".local", "bin", "claude.exe" });
    } else {
        if (platform.homeDir(env)) |home| {
            const local = try std.fs.path.join(arena, &.{ home, ".local", "bin", "claude" });
            if (isExecutableFile(io, local)) return local;
            for ([_][]const u8{ "/opt/homebrew/bin/claude", "/usr/local/bin/claude" }) |p| {
                if (isExecutableFile(io, p)) return arena.dupe(u8, p);
            }
            return local;
        }
        for ([_][]const u8{ "/opt/homebrew/bin/claude", "/usr/local/bin/claude" }) |p| {
            if (isExecutableFile(io, p)) return arena.dupe(u8, p);
        }
        return arena.dupe(u8, "claude");
    }
}

/// Resolves the `git` CLI binary:
/// `PLEROMA_GIT` -> `PATH` (`git`) -> Windows `%ProgramFiles%\Git\cmd\git.exe` (defaulting
/// `ProgramFiles` to `C:\Program Files`) or macOS/POSIX `/usr/bin/git` fallback.
pub fn gitPath(arena: Allocator, io: std.Io, env: *const Map) ![]const u8 {
    if (nonEmpty(env, "PLEROMA_GIT")) |p| return arena.dupe(u8, p);
    if (try findOnPath(arena, io, env, "git")) |p| return p;
    if (platform.is_windows) {
        return std.fs.path.join(arena, &.{ nonEmpty(env, "ProgramFiles") orelse "C:\\Program Files", "Git", "cmd", "git.exe" });
    } else {
        for ([_][]const u8{ "/opt/homebrew/bin/git", "/usr/local/bin/git", "/usr/bin/git" }) |p| {
            if (isExecutableFile(io, p)) return arena.dupe(u8, p);
        }
        return arena.dupe(u8, "/usr/bin/git");
    }
}

/// Resolves the GitHub CLI for approvals:
/// `PLEROMA_GH` -> `PATH` (`gh`) -> Windows `%ProgramFiles%\GitHub CLI\gh.exe` (defaulting
/// `ProgramFiles` to `C:\Program Files`) or macOS/POSIX Homebrew and /usr/local, defaulting to
/// `/opt/homebrew/bin/gh`.
pub fn ghPath(arena: Allocator, io: std.Io, env: *const Map) ![]const u8 {
    if (nonEmpty(env, "PLEROMA_GH")) |p| return arena.dupe(u8, p);
    if (try findOnPath(arena, io, env, "gh")) |p| return p;
    if (platform.is_windows) {
        return std.fs.path.join(arena, &.{ nonEmpty(env, "ProgramFiles") orelse "C:\\Program Files", "GitHub CLI", "gh.exe" });
    } else {
        for ([_][]const u8{ "/opt/homebrew/bin/gh", "/usr/local/bin/gh", "/usr/bin/gh" }) |p| {
            if (isExecutableFile(io, p)) return arena.dupe(u8, p);
        }
        return arena.dupe(u8, "/opt/homebrew/bin/gh");
    }
}

fn localAppData(env: *const Map) error{LocalAppDataNotSet}![]const u8 {
    return nonEmpty(env, "LOCALAPPDATA") orelse error.LocalAppDataNotSet;
}

/// An unset and an empty variable mean the same thing.
fn nonEmpty(env: *const Map, key: []const u8) ?[]const u8 {
    const v = env.get(key) orelse return null;
    return if (v.len == 0) null else v;
}
