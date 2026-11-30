//! git, through a Runner: the few read-only calls the review packet needs. Every call runs
//! `<exe> [--no-optional-locks] -C <dir> ...` through run.Runner, so tests swap in a fake and
//! nothing here runs a process or calls Win32 directly. The one other thing it touches is the disk:
//! fingerprint reads the bytes of untracked files. A call that can't run, times out or exits
//! non-zero is error.GitFailed, with `why` saying which call and how.

const std = @import("std");
const builtin = @import("builtin");
const run = @import("../rex/run.zig");
const rt = @import("../rt.zig");

const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;

/// git's name for "no file", for `diff --no-index`. The only place the device name lives.
pub const null_device = if (builtin.os.tag == .windows) "NUL" else "/dev/null";

pub const Error = error{ GitFailed, OutOfMemory };

pub const Git = struct {
    runner: run.Runner,
    exe: []const u8,
    timeout_ms: u32 = 30_000,
    /// The packer's stop flag: once it is raised, a call fails before it runs. Null for the
    /// preflight's Git.
    stop: ?*const std.atomic.Value(bool) = null,

    /// HEAD's id in the work tree at cwd, or null (with `why` set) when there is no work tree or
    /// no commit yet.
    pub fn head(self: Git, arena: Allocator, cwd: []const u8, why: *[]const u8) Error!?[]const u8 {
        const res = try self.call(arena, &.{ "-C", cwd, "rev-parse", "--verify", "--quiet", "HEAD" }, "rev-parse", why);
        if (res.code != 0) {
            try setWhy(arena, why, "rev-parse", res, "it has no commit yet");
            return null;
        }
        const id = trim(res.stdout);
        if (id.len == 0) {
            why.* = try std.fmt.allocPrint(arena, "git rev-parse: it has no commit yet", .{});
            return null;
        }
        return id;
    }

    /// The work tree's root, with OS path separators.
    pub fn topLevel(self: Git, arena: Allocator, cwd: []const u8, why: *[]const u8) Error![]const u8 {
        const res = try self.checked(arena, &.{ "-C", cwd, "rev-parse", "--show-toplevel" }, "rev-parse", 0, why);
        const out = try arena.dupe(u8, trim(res.stdout));
        if (builtin.os.tag == .windows) std.mem.replaceScalar(u8, out, '/', '\\');
        return out;
    }

    /// What changed under cwd since base, in the work tree, as a text patch for reading: a binary
    /// file shows as "Binary files ... differ".
    pub fn diff(self: Git, arena: Allocator, cwd: []const u8, base: []const u8, why: *[]const u8) Error![]const u8 {
        const res = try self.checked(arena, &.{ "--no-optional-locks", "-C", cwd, "-c", "core.quotepath=off", "diff", "--no-textconv", "--no-ext-diff", "--no-color", base, "--", "." }, "diff", 0, why);
        return res.stdout;
    }

    /// The paths changed under cwd since base, repo-relative.
    pub fn changed(self: Git, arena: Allocator, cwd: []const u8, base: []const u8, why: *[]const u8) Error![]const []const u8 {
        const res = try self.checked(arena, &.{ "--no-optional-locks", "-C", cwd, "diff", "--no-textconv", "--no-ext-diff", "--name-only", "-z", "--no-renames", base, "--", "." }, "diff", 0, why);
        return splitNul(arena, res.stdout);
    }

    /// The untracked, not-ignored files under cwd, repo-relative.
    pub fn untracked(self: Git, arena: Allocator, cwd: []const u8, why: *[]const u8) Error![]const []const u8 {
        const res = try self.checked(arena, &.{ "--no-optional-locks", "-C", cwd, "ls-files", "--others", "--exclude-standard", "--full-name", "-z" }, "ls-files", 0, why);
        return splitNul(arena, res.stdout);
    }

    /// The patch that adds the untracked file rel (relative to top), built with --no-index so the
    /// author's index is never touched. Exit 1 only means "differs".
    pub fn newFileDiff(self: Git, arena: Allocator, top: []const u8, rel: []const u8, why: *[]const u8) Error![]const u8 {
        const res = try self.checked(arena, &.{ "--no-optional-locks", "-C", top, "-c", "core.quotepath=off", "diff", "--no-textconv", "--no-ext-diff", "--no-index", "--no-color", "--", null_device, rel }, "diff", 1, why);
        return res.stdout;
    }

    /// A hash of the state of the folder cwd: 64 lowercase hex characters, the SHA-256 of HEAD's id,
    /// `status --porcelain=v1 -uall -z`, `diff HEAD` and each untracked file's size and bytes, in
    /// that order. Horos's tree check and a dispute compare two of these to see whether the folder
    /// changed. The diff has `--binary` where Git.diff has not: that one is cut at 256 KiB for a
    /// reader, but a hash has no cut. With it a binary file's whole content is hashed; without it
    /// the patch holds only "Binary files ... differ" and the abbreviated blob ids. `status` shows
    /// an untracked file's name but not its content, so those are read here: an unsafe path or a
    /// nested repository is skipped, and a file that can't be read (or isn't a plain file) counts
    /// as "unreadable". The top folder is opened at the first such file, and one that can't be
    /// opened fails the call (GitFailed), so two trees never hash alike for want of a readable
    /// folder. Nothing here writes to the work tree or takes the index lock.
    pub fn fingerprint(self: Git, arena: Allocator, cwd: []const u8, why: *[]const u8) Error![]const u8 {
        const id = (try self.head(arena, cwd, why)) orelse return error.GitFailed;
        const status = try self.checked(arena, &.{ "--no-optional-locks", "-C", cwd, "status", "--porcelain=v1", "-uall", "-z", "--", "." }, "status", 0, why);
        const patch = try self.checked(arena, &.{ "--no-optional-locks", "-C", cwd, "-c", "core.quotepath=off", "diff", "--binary", "--no-textconv", "--no-ext-diff", "--no-color", "HEAD", "--", "." }, "diff", 0, why);
        const files = try self.untracked(arena, cwd, why);
        const top = try self.topLevel(arena, cwd, why);

        var h = Sha256.init(.{});
        h.update("HEAD ");
        h.update(id);
        h.update("\n");
        h.update(status.stdout);
        h.update("\n--diff--\n");
        h.update(patch.stdout);

        const io = rt.io();
        var top_dir: ?std.Io.Dir = null;
        defer if (top_dir) |*d| d.close(io);
        for (files) |p| {
            if (!safePath(p) or isNested(p)) continue;
            if (self.stop) |s| if (s.load(.acquire)) {
                why.* = try std.fmt.allocPrint(arena, "git fingerprint: stopped", .{});
                return error.GitFailed;
            };
            if (top_dir == null) {
                top_dir = std.Io.Dir.cwd().openDir(io, top, .{}) catch |e| {
                    why.* = try std.fmt.allocPrint(arena, "git fingerprint: {s}: {s}", .{ top, @errorName(e) });
                    return error.GitFailed;
                };
            }
            const local = try arena.dupe(u8, p);
            if (builtin.os.tag == .windows) std.mem.replaceScalar(u8, local, '/', '\\');
            // Hashed into a copy, which replaces h only once the whole file was read.
            var fh = h;
            if (hashFile(io, top_dir.?, local, p, &fh, arena)) |_| {
                h = fh;
                continue;
            } else |e| if (e == error.OutOfMemory) return error.OutOfMemory;
            h.update("\n--file ");
            h.update(p);
            h.update(" unreadable\n");
        }
        var digest: [Sha256.digest_length]u8 = undefined;
        h.final(&digest);
        return arena.dupe(u8, &std.fmt.bytesToHex(digest, .lower));
    }

    /// Runs git with args; a runner error is GitFailed, and so is a raised stop flag, before git
    /// runs. The exit code is the caller's to judge.
    fn call(self: Git, arena: Allocator, args: []const []const u8, sub: []const u8, why: *[]const u8) Error!run.Result {
        if (self.stop) |s| if (s.load(.acquire)) {
            why.* = try std.fmt.allocPrint(arena, "git {s}: stopped", .{sub});
            return error.GitFailed;
        };
        const argv = try arena.alloc([]const u8, args.len + 1);
        argv[0] = self.exe;
        @memcpy(argv[1..], args);
        return self.runner.run(arena, argv, null, self.timeout_ms) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                why.* = try std.fmt.allocPrint(arena, "git {s}: {s}", .{ sub, @errorName(e) });
                return error.GitFailed;
            },
        };
    }

    /// call, and a code above max_ok is GitFailed.
    fn checked(self: Git, arena: Allocator, args: []const []const u8, sub: []const u8, max_ok: u8, why: *[]const u8) Error!run.Result {
        const res = try self.call(arena, args, sub, why);
        if (res.code > max_ok) {
            try setWhy(arena, why, sub, res, null);
            return error.GitFailed;
        }
        return res;
    }
};

/// Adds "\n--file <rel> <size>\n" and the bytes of the plain file local (under dir) to h, read in
/// chunks. Anything but a plain file, or any open, stat or read error, is an error.
fn hashFile(io: std.Io, dir: std.Io.Dir, local: []const u8, rel: []const u8, h: *Sha256, arena: Allocator) !void {
    const st = try dir.statFile(io, local, .{ .follow_symlinks = false });
    if (st.kind != .file) return error.NotPlainFile;
    const f = try dir.openFile(io, local, .{});
    defer f.close(io);
    const head_line = try std.fmt.allocPrint(arena, "\n--file {s} {d}\n", .{ rel, st.size });
    h.update(head_line);
    var buf: [32 * 1024]u8 = undefined;
    var at: u64 = 0;
    while (true) {
        const n = try f.readPositionalAll(io, &buf, at);
        h.update(buf[0..n]);
        if (n < buf.len) return;
        at += n;
    }
}

/// A repo path that stays under the repo's top: no ".." part, no ':' and no leading slash, and no
/// part Windows would read as a device (CON, NUL, COM1...) or end in a dot or a space.
pub fn safePath(rel: []const u8) bool {
    if (rel.len == 0 or rel[0] == '/' or rel[0] == '\\') return false;
    if (std.mem.findScalar(u8, rel, ':') != null) return false;
    var it = std.mem.tokenizeAny(u8, rel, "/\\");
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, "..")) return false;
        if (part[part.len - 1] == '.' or part[part.len - 1] == ' ') return false;
        if (isDevice(part)) return false;
    }
    return true;
}

/// Whether git listed the path as a folder (a nested repository), which ends in a slash.
pub fn isNested(rel: []const u8) bool {
    return rel[rel.len - 1] == '/';
}

/// Whether Windows opens a path part as a device: its name before the first dot (spaces at the
/// end dropped) is CON, PRN, AUX, NUL, CONIN$, CONOUT$, or COM or LPT with 0 to 9 (also 1 to 3
/// as a superscript).
pub fn isDevice(part: []const u8) bool {
    const stem = std.mem.trimEnd(u8, part[0 .. std.mem.findScalar(u8, part, '.') orelse part.len], " ");
    if (stem.len == 3) {
        for ([_][]const u8{ "CON", "PRN", "AUX", "NUL" }) |d| if (std.ascii.eqlIgnoreCase(stem, d)) return true;
    }
    if (std.ascii.eqlIgnoreCase(stem, "CONIN$") or std.ascii.eqlIgnoreCase(stem, "CONOUT$")) return true;
    if (stem.len < 4) return false;
    const port = std.ascii.eqlIgnoreCase(stem[0..3], "COM") or std.ascii.eqlIgnoreCase(stem[0..3], "LPT");
    if (!port) return false;
    const n = stem[3..];
    if (n.len == 1) return n[0] >= '0' and n[0] <= '9';
    // The superscripts 1, 2 and 3 (U+00B9, U+00B2, U+00B3) count as digits too.
    return n.len == 2 and n[0] == 0xC2 and (n[1] == 0xB9 or n[1] == 0xB2 or n[1] == 0xB3);
}

/// `git <sub>: <first stderr line>`, else `<empty_why>`, else `exit <n>`. Blank lines and git's
/// `warning:` lines (its CRLF notes, say) are skipped: they never say why a call failed.
fn setWhy(arena: Allocator, why: *[]const u8, sub: []const u8, res: run.Result, empty_why: ?[]const u8) Allocator.Error!void {
    const line = firstReason(res.stderr);
    if (line.len > 0) {
        why.* = try std.fmt.allocPrint(arena, "git {s}: {s}", .{ sub, line });
    } else if (empty_why) |w| {
        why.* = try std.fmt.allocPrint(arena, "git {s}: {s}", .{ sub, w });
    } else {
        why.* = try std.fmt.allocPrint(arena, "git {s}: exit {d}", .{ sub, res.code });
    }
}

/// stderr's first line that is neither blank nor a `warning:`, without its line end; "" when none is.
fn firstReason(stderr: []const u8) []const u8 {
    var it = std.mem.splitScalar(u8, stderr, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0 or std.mem.startsWith(u8, line, "warning:")) continue;
        return line;
    }
    return "";
}

fn trim(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r\n");
}

/// The non-empty NUL-separated items of s, slices of s.
fn splitNul(arena: Allocator, s: []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, s, 0);
    while (it.next()) |p| {
        if (p.len > 0) try out.append(arena, p);
    }
    return out.items;
}
