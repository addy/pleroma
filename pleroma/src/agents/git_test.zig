//! Tests for agents/git.zig: every call's exact argv against a FakeGit runner, the why
//! strings, and one run against the real git.exe in a tmpDir.

const std = @import("std");
const builtin = @import("builtin");
const run = @import("../rex/run.zig");
const git_mod = @import("git.zig");

const testing = std.testing;
const gpa = testing.allocator;
const io = testing.io;
const Allocator = std.mem.Allocator;

/// A Runner that expects a list of calls, in order: each with its exact argv and the reply to give
/// (a result, or an error). Any other argv, a call past the list, or a call left over fails
/// finish(). Later tasks import it for the Git they hand to the packer and preflight.
pub const FakeGit = struct {
    pub const Reply = union(enum) { result: run.Result, err: anyerror };
    /// token: the GH_TOKEN the call must get through runEnv; null: it must come through run,
    /// with serve's own environment.
    pub const Call = struct { argv: []const []const u8, reply: Reply, token: ?[]const u8 = null };

    calls: []const Call,
    next: usize = 0,
    /// What went wrong at the first bad call, for finish() to print.
    bad: [1024]u8 = undefined,
    bad_len: usize = 0,

    pub fn runner(self: *FakeGit) run.Runner {
        return .{ .ctx = self, .runFn = runErased, .runEnvFn = runEnvErased };
    }

    /// A reply of exit code, stdout and stderr.
    pub fn ok(code: u8, stdout: []const u8, stderr: []const u8) Reply {
        return .{ .result = .{ .code = code, .stdout = stdout, .stderr = stderr } };
    }

    fn runErased(ctx: ?*anyopaque, arena: Allocator, argv: []const []const u8, stdin: ?[]const u8, timeout_ms: u32) anyerror!run.Result {
        const self: *FakeGit = @ptrCast(@alignCast(ctx.?));
        return self.take(arena, argv, stdin, timeout_ms, null);
    }

    fn runEnvErased(ctx: ?*anyopaque, arena: Allocator, argv: []const []const u8, stdin: ?[]const u8, timeout_ms: u32, env: *const std.process.Environ.Map) anyerror!run.Result {
        const self: *FakeGit = @ptrCast(@alignCast(ctx.?));
        return self.take(arena, argv, stdin, timeout_ms, env.get("GH_TOKEN") orelse "(none)");
    }

    /// The reply is copied into the caller's arena, as ProcessRunner's is (a token's output is
    /// zeroed after use).
    fn take(self: *FakeGit, arena: Allocator, argv: []const []const u8, stdin: ?[]const u8, timeout_ms: u32, token: ?[]const u8) anyerror!run.Result {
        if (self.next >= self.calls.len) {
            self.note("extra call #{d}: {f}", .{ self.next, Show{ .argv = argv } });
            return error.UnexpectedCall;
        }
        const call = self.calls[self.next];
        self.next += 1;
        if (!sameArgv(call.argv, argv)) {
            self.note("call #{d}: wanted {f}, got {f}", .{ self.next - 1, Show{ .argv = call.argv }, Show{ .argv = argv } });
            return error.UnexpectedCall;
        }
        if (stdin != null or timeout_ms != 30_000) {
            self.note("call #{d}: stdin or timeout wrong ({d} ms)", .{ self.next - 1, timeout_ms });
            return error.UnexpectedCall;
        }
        const same_token = if (call.token) |want| (if (token) |got| std.mem.eql(u8, want, got) else false) else token == null;
        if (!same_token) {
            self.note("call #{d}: wanted token {s}, got {s}", .{ self.next - 1, call.token orelse "(run)", token orelse "(run)" });
            return error.UnexpectedCall;
        }
        return switch (call.reply) {
            .result => |r| .{ .code = r.code, .stdout = try arena.dupe(u8, r.stdout), .stderr = try arena.dupe(u8, r.stderr) },
            .err => |e| e,
        };
    }

    const Show = struct {
        argv: []const []const u8,
        pub fn format(s: Show, w: *std.Io.Writer) std.Io.Writer.Error!void {
            for (s.argv, 0..) |a, i| {
                if (i > 0) try w.writeByte(' ');
                try w.print("[{s}]", .{a});
            }
        }
    };

    fn note(self: *FakeGit, comptime fmt: []const u8, args: anytype) void {
        if (self.bad_len != 0) return;
        const s = std.fmt.bufPrint(&self.bad, fmt, args) catch self.bad[0..];
        self.bad_len = s.len;
    }

    fn sameArgv(a: []const []const u8, b: []const []const u8) bool {
        if (a.len != b.len) return false;
        for (a, b) |x, y| if (!std.mem.eql(u8, x, y)) return false;
        return true;
    }

    /// Every expected call was made, and nothing else.
    pub fn finish(self: *FakeGit) !void {
        if (self.bad_len != 0) {
            std.debug.print("FakeGit: {s}\n", .{self.bad[0..self.bad_len]});
            return error.UnexpectedCall;
        }
        if (self.next != self.calls.len) {
            std.debug.print("FakeGit: {d} of {d} expected calls made\n", .{ self.next, self.calls.len });
            return error.MissingCall;
        }
    }
};

const exe = "G:\\git\\git.exe";

fn fakeGit(fake: *FakeGit) git_mod.Git {
    return .{ .runner = fake.runner(), .exe = exe };
}

test "each git call is the exact argv" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var fake: FakeGit = .{ .calls = &.{
        .{ .argv = &.{ exe, "-C", "C:\\w", "rev-parse", "--verify", "--quiet", "HEAD" }, .reply = FakeGit.ok(0, "abc123\n", "") },
        .{ .argv = &.{ exe, "-C", "C:\\w", "rev-parse", "--show-toplevel" }, .reply = FakeGit.ok(0, "C:/w\n", "") },
        .{ .argv = &.{ exe, "--no-optional-locks", "-C", "C:\\w", "-c", "core.quotepath=off", "diff", "--no-textconv", "--no-ext-diff", "--no-color", "abc123", "--", "." }, .reply = FakeGit.ok(0, "the patch", "warning: LF will be replaced by CRLF\n") },
        .{ .argv = &.{ exe, "--no-optional-locks", "-C", "C:\\w", "diff", "--no-textconv", "--no-ext-diff", "--name-only", "-z", "--no-renames", "abc123", "--", "." }, .reply = FakeGit.ok(0, "a.txt\x00", "") },
        .{ .argv = &.{ exe, "--no-optional-locks", "-C", "C:\\w", "ls-files", "--others", "--exclude-standard", "--full-name", "-z" }, .reply = FakeGit.ok(0, "u.txt\x00", "") },
        .{ .argv = &.{ exe, "--no-optional-locks", "-C", "C:\\w", "-c", "core.quotepath=off", "diff", "--no-textconv", "--no-ext-diff", "--no-index", "--no-color", "--", git_mod.null_device, "u.txt" }, .reply = FakeGit.ok(1, "new file", "") },
    } };
    const g = fakeGit(&fake);
    var why: []const u8 = "";
    try testing.expectEqualStrings("abc123", (try g.head(a, "C:\\w", &why)).?);
    try testing.expectEqualStrings(if (builtin.os.tag == .windows) "C:\\w" else "C:/w", try g.topLevel(a, "C:\\w", &why));
    try testing.expectEqualStrings("the patch", try g.diff(a, "C:\\w", "abc123", &why));
    const changed = try g.changed(a, "C:\\w", "abc123", &why);
    try testing.expectEqual(@as(usize, 1), changed.len);
    try testing.expectEqualStrings("a.txt", changed[0]);
    const untracked = try g.untracked(a, "C:\\w", &why);
    try testing.expectEqual(@as(usize, 1), untracked.len);
    try testing.expectEqualStrings("u.txt", untracked[0]);
    // Exit 1 from --no-index means "differs", so it is the patch, not a failure.
    try testing.expectEqualStrings("new file", try g.newFileDiff(a, "C:\\w", "u.txt", &why));
    try fake.finish();
}

test "head is null outside a work tree, and errors say which call failed" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const head_argv: []const []const u8 = &.{ exe, "-C", "C:\\w", "rev-parse", "--verify", "--quiet", "HEAD" };
    var fake: FakeGit = .{ .calls = &.{
        .{ .argv = head_argv, .reply = FakeGit.ok(128, "", "fatal: not a git repository (or any of the parent directories): .git\r\nmore\n") },
        .{ .argv = head_argv, .reply = FakeGit.ok(1, "", "") },
        .{ .argv = head_argv, .reply = .{ .err = error.FileNotFound } },
        .{ .argv = &.{ exe, "-C", "C:\\w", "rev-parse", "--show-toplevel" }, .reply = FakeGit.ok(128, "", "fatal: not a git repository\n") },
        .{ .argv = &.{ exe, "--no-optional-locks", "-C", "C:\\w", "-c", "core.quotepath=off", "diff", "--no-textconv", "--no-ext-diff", "--no-color", "b", "--", "." }, .reply = FakeGit.ok(3, "", "") },
        .{ .argv = &.{ exe, "--no-optional-locks", "-C", "C:\\w", "ls-files", "--others", "--exclude-standard", "--full-name", "-z" }, .reply = .{ .err = error.Timeout } },
        .{ .argv = &.{ exe, "--no-optional-locks", "-C", "C:\\w", "-c", "core.quotepath=off", "diff", "--no-textconv", "--no-ext-diff", "--no-index", "--no-color", "--", git_mod.null_device, "u" }, .reply = FakeGit.ok(2, "", "error: Could not access 'u'\n") },
        .{ .argv = &.{ exe, "--no-optional-locks", "-C", "C:\\w", "diff", "--no-textconv", "--no-ext-diff", "--name-only", "-z", "--no-renames", "b", "--", "." }, .reply = .{ .err = error.OutOfMemory } },
    } };
    const g = fakeGit(&fake);
    var why: []const u8 = "";
    try testing.expectEqual(@as(?[]const u8, null), try g.head(a, "C:\\w", &why));
    try testing.expectEqualStrings("git rev-parse: fatal: not a git repository (or any of the parent directories): .git", why);
    try testing.expectEqual(@as(?[]const u8, null), try g.head(a, "C:\\w", &why));
    try testing.expectEqualStrings("git rev-parse: it has no commit yet", why);
    try testing.expectError(error.GitFailed, g.head(a, "C:\\w", &why));
    try testing.expectEqualStrings("git rev-parse: FileNotFound", why);
    try testing.expectError(error.GitFailed, g.topLevel(a, "C:\\w", &why));
    try testing.expectEqualStrings("git rev-parse: fatal: not a git repository", why);
    try testing.expectError(error.GitFailed, g.diff(a, "C:\\w", "b", &why));
    try testing.expectEqualStrings("git diff: exit 3", why);
    try testing.expectError(error.GitFailed, g.untracked(a, "C:\\w", &why));
    try testing.expectEqualStrings("git ls-files: Timeout", why);
    try testing.expectError(error.GitFailed, g.newFileDiff(a, "C:\\w", "u", &why));
    try testing.expectEqualStrings("git diff: error: Could not access 'u'", why);
    // Running out of memory is not a git failure.
    try testing.expectError(error.OutOfMemory, g.changed(a, "C:\\w", "b", &why));
    try fake.finish();
}

test "lists split on NUL and the top level uses backslashes" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var fake: FakeGit = .{ .calls = &.{
        .{ .argv = &.{ exe, "--no-optional-locks", "-C", "C:\\w", "diff", "--no-textconv", "--no-ext-diff", "--name-only", "-z", "--no-renames", "b", "--", "." }, .reply = FakeGit.ok(0, "sub/x.txt\x00dir/with space.txt\x00ünï.txt\x00", "") },
        .{ .argv = &.{ exe, "--no-optional-locks", "-C", "C:\\w", "ls-files", "--others", "--exclude-standard", "--full-name", "-z" }, .reply = FakeGit.ok(0, "", "") },
        .{ .argv = &.{ exe, "-C", "C:\\w", "rev-parse", "--show-toplevel" }, .reply = FakeGit.ok(0, "C:/Users/me/proj/sub\r\n", "") },
    } };
    const g = fakeGit(&fake);
    var why: []const u8 = "";
    const changed = try g.changed(a, "C:\\w", "b", &why);
    try testing.expectEqual(@as(usize, 3), changed.len);
    try testing.expectEqualStrings("sub/x.txt", changed[0]);
    try testing.expectEqualStrings("dir/with space.txt", changed[1]);
    try testing.expectEqualStrings("ünï.txt", changed[2]);
    try testing.expectEqual(@as(usize, 0), (try g.untracked(a, "C:\\w", &why)).len);
    try testing.expectEqualStrings(if (builtin.os.tag == .windows) "C:\\Users\\me\\proj\\sub" else "C:/Users/me/proj/sub", try g.topLevel(a, "C:\\w", &why));
    try fake.finish();
}

test "why skips git's warning: lines" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const diff_argv: []const []const u8 = &.{ exe, "--no-optional-locks", "-C", "C:\\w", "-c", "core.quotepath=off", "diff", "--no-textconv", "--no-ext-diff", "--no-color", "b", "--", "." };
    const head_argv: []const []const u8 = &.{ exe, "-C", "C:\\w", "rev-parse", "--verify", "--quiet", "HEAD" };
    var fake: FakeGit = .{ .calls = &.{
        .{ .argv = diff_argv, .reply = FakeGit.ok(128, "", "warning: in the working copy of 'a.txt', LF will be replaced by CRLF the next time Git touches it\r\n\r\nwarning: in the working copy of 'b.txt', LF will be replaced by CRLF\r\nfatal: bad revision 'b'\r\n") },
        .{ .argv = diff_argv, .reply = FakeGit.ok(128, "", "warning: in the working copy of 'a.txt', LF will be replaced by CRLF\r\n\r\n") },
        .{ .argv = head_argv, .reply = FakeGit.ok(1, "", "warning: in the working copy of 'a.txt', LF will be replaced by CRLF\n") },
    } };
    const g = fakeGit(&fake);
    var why: []const u8 = "";
    // The first line that isn't a warning, past blank lines.
    try testing.expectError(error.GitFailed, g.diff(a, "C:\\w", "b", &why));
    try testing.expectEqualStrings("git diff: fatal: bad revision 'b'", why);
    // Only warnings: as if stderr were empty.
    try testing.expectError(error.GitFailed, g.diff(a, "C:\\w", "b", &why));
    try testing.expectEqualStrings("git diff: exit 128", why);
    try testing.expectEqual(@as(?[]const u8, null), try g.head(a, "C:\\w", &why));
    try testing.expectEqualStrings("git rev-parse: it has no commit yet", why);
    try fake.finish();
}

test "a raised stop flag fails a call before the runner runs it" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var flag: std.atomic.Value(bool) = .init(false);
    var fake: FakeGit = .{ .calls = &.{
        .{
            .argv = &.{ exe, "-C", "C:\\w", "rev-parse", "--show-toplevel" },
            .reply = FakeGit.ok(0, "C:/w\n", ""),
        },
    } };
    var g = fakeGit(&fake);
    g.stop = &flag;
    var why: []const u8 = "";
    // Lowered, the call runs.
    try testing.expectEqualStrings(if (builtin.os.tag == .windows) "C:\\w" else "C:/w", try g.topLevel(a, "C:\\w", &why));
    // Raised, nothing more runs: a call here would fail finish().
    flag.store(true, .release);
    try testing.expectError(error.GitFailed, g.topLevel(a, "C:\\w", &why));
    try testing.expectEqualStrings("git rev-parse: stopped", why);
    try testing.expectError(error.GitFailed, g.newFileDiff(a, "C:\\w", "u", &why));
    try testing.expectEqualStrings("git diff: stopped", why);
    try testing.expectError(error.GitFailed, g.head(a, "C:\\w", &why));
    try fake.finish();
}

const real_git = if (builtin.os.tag == .windows) "C:\\Program Files\\Git\\cmd\\git.exe" else "/usr/bin/git";

/// Runs the real git in root with a fixed identity; the call must exit 0.
fn must(pr: *run.ProcessRunner, a: Allocator, root: []const u8, args: []const []const u8) !void {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(a, &.{ real_git, "-C", root, "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false" });
    try argv.appendSlice(a, args);
    const res = try pr.runner().run(a, argv.items, null, 30_000);
    if (res.code != 0) std.debug.print("git {s} exited {d}: {s}\n", .{ args[0], res.code, res.stderr });
    try testing.expectEqual(@as(u8, 0), res.code);
}

test "a real repo" {
    // Skipped on a machine without Git for Windows.
    const probe = std.Io.Dir.openFileAbsolute(io, real_git, .{}) catch return error.SkipZigTest;
    probe.close(io);
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var pr: run.ProcessRunner = .{ .max_output = 64 << 20 };
    const g: git_mod.Git = .{ .runner = pr.runner(), .exe = real_git };
    var why: []const u8 = "";

    try must(&pr, a, root, &.{ "init", "-q" });
    try tmp.dir.createDirPath(io, "sub/deep");
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "a1\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/x.txt", .data = "x1\n" });
    try must(&pr, a, root, &.{ "add", "-A" });
    try must(&pr, a, root, &.{ "commit", "-q", "-m", "base" });
    const base = (try g.head(a, root, &why)).?;
    try testing.expectEqual(@as(usize, 40), base.len);
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "a2\n" });
    try must(&pr, a, root, &.{ "commit", "-q", "-a", "-m", "change a" });
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/x.txt", .data = "x1\nnew\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/deep/u2.txt", .data = "u2\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "u1.txt", .data = "u1\n" });

    const index_before = try tmp.dir.readFileAlloc(io, ".git/index", a, .limited(1 << 20));
    const sub = try std.fs.path.join(a, &.{ root, "sub" });

    const changed = try g.changed(a, sub, base, &why);
    try testing.expectEqual(@as(usize, 1), changed.len);
    try testing.expectEqualStrings("sub/x.txt", changed[0]);
    const untracked = try g.untracked(a, sub, &why);
    try testing.expectEqual(@as(usize, 1), untracked.len);
    try testing.expectEqualStrings("sub/deep/u2.txt", untracked[0]);
    const patch = try g.diff(a, sub, base, &why);
    try testing.expect(std.mem.find(u8, patch, "+new") != null);
    try testing.expect(std.mem.find(u8, patch, "a.txt") == null);
    const top = try g.topLevel(a, sub, &why);
    if (builtin.os.tag == .windows) try testing.expect(std.mem.find(u8, top, "/") == null);
    try testing.expect(std.ascii.eqlIgnoreCase(root, top));
    const added = try g.newFileDiff(a, top, untracked[0], &why);
    try testing.expect(std.mem.find(u8, added, "new file mode") != null);
    try testing.expect(std.mem.find(u8, added, "+u2") != null);

    // Reading the author's work tree never rewrites the author's index.
    const index_after = try tmp.dir.readFileAlloc(io, ".git/index", a, .limited(1 << 20));
    try testing.expectEqualSlices(u8, index_before, index_after);

    // A tracked binary file reads as one line, not as base85.
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/b.bin", .data = "\x00\x01\x02binary" });
    try must(&pr, a, root, &.{ "add", "sub/b.bin" });
    const with_bin = try g.diff(a, sub, base, &why);
    try testing.expect(std.mem.find(u8, with_bin, "Binary files") != null);
    try testing.expect(std.mem.find(u8, with_bin, "differ") != null);
    try testing.expect(std.mem.find(u8, with_bin, "GIT binary patch") == null);
}

const Sha256 = std.crypto.hash.sha2.Sha256;

/// The 64 lowercase hex characters of the SHA-256 of bytes.
fn sha(a: Allocator, bytes: []const u8) ![]const u8 {
    var d: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(bytes, &d, .{});
    return a.dupe(u8, &std.fmt.bytesToHex(d, .lower));
}

const fp_head: []const []const u8 = &.{ exe, "-C", "C:\\w", "rev-parse", "--verify", "--quiet", "HEAD" };
const fp_status: []const []const u8 = &.{ exe, "--no-optional-locks", "-C", "C:\\w", "status", "--porcelain=v1", "-uall", "-z", "--", "." };
const fp_diff: []const []const u8 = &.{ exe, "--no-optional-locks", "-C", "C:\\w", "-c", "core.quotepath=off", "diff", "--binary", "--no-textconv", "--no-ext-diff", "--no-color", "HEAD", "--", "." };
const fp_ls: []const []const u8 = &.{ exe, "--no-optional-locks", "-C", "C:\\w", "ls-files", "--others", "--exclude-standard", "--full-name", "-z" };
const fp_top: []const []const u8 = &.{ exe, "-C", "C:\\w", "rev-parse", "--show-toplevel" };

test "fingerprint is the SHA-256 of HEAD, status, diff HEAD and the untracked files" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var fake: FakeGit = .{
        .calls = &.{
            .{ .argv = fp_head, .reply = FakeGit.ok(0, "abc123\n", "") },
            .{ .argv = fp_status, .reply = FakeGit.ok(0, " M a.txt\x00", "warning: LF will be replaced by CRLF\n") },
            .{ .argv = fp_diff, .reply = FakeGit.ok(0, "the patch", "") },
            .{ .argv = fp_ls, .reply = FakeGit.ok(0, "", "") },
            .{ .argv = fp_top, .reply = FakeGit.ok(0, "C:/w\n", "") },
            // The same answers again.
            .{ .argv = fp_head, .reply = FakeGit.ok(0, "abc123\n", "") },
            .{ .argv = fp_status, .reply = FakeGit.ok(0, " M a.txt\x00", "") },
            .{ .argv = fp_diff, .reply = FakeGit.ok(0, "the patch", "") },
            .{ .argv = fp_ls, .reply = FakeGit.ok(0, "", "") },
            .{ .argv = fp_top, .reply = FakeGit.ok(0, "C:/w\n", "") },
            // A changed status.
            .{ .argv = fp_head, .reply = FakeGit.ok(0, "abc123\n", "") },
            .{ .argv = fp_status, .reply = FakeGit.ok(0, " M b.txt\x00", "") },
            .{ .argv = fp_diff, .reply = FakeGit.ok(0, "the patch", "") },
            .{ .argv = fp_ls, .reply = FakeGit.ok(0, "", "") },
            .{ .argv = fp_top, .reply = FakeGit.ok(0, "C:/w\n", "") },
        },
    };
    const g = fakeGit(&fake);
    var why: []const u8 = "";
    const one = try g.fingerprint(a, "C:\\w", &why);
    try testing.expectEqualStrings(try sha(a, "HEAD abc123\n M a.txt\x00\n--diff--\nthe patch"), one);
    try testing.expectEqual(@as(usize, 64), one.len);
    for (one) |c| try testing.expect(std.ascii.isDigit(c) or (c >= 'a' and c <= 'f'));
    try testing.expectEqualStrings(one, try g.fingerprint(a, "C:\\w", &why));
    try testing.expect(!std.mem.eql(u8, one, try g.fingerprint(a, "C:\\w", &why)));
    try fake.finish();
}

test "fingerprint hashes each safe untracked file's size and bytes, and skips the rest" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "u.txt", .data = "hello\x00bytes" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    // git answers with forward slashes; the fingerprint reads through the backslash form.
    const slashed = try std.mem.concat(a, u8, &.{ root, "\n" });
    std.mem.replaceScalar(u8, slashed, '\\', '/');
    var fake: FakeGit = .{ .calls = &.{
        .{ .argv = fp_head, .reply = FakeGit.ok(0, "abc123\n", "") },
        .{ .argv = fp_status, .reply = FakeGit.ok(0, "?? u.txt\x00", "") },
        .{ .argv = fp_diff, .reply = FakeGit.ok(0, "", "") },
        .{ .argv = fp_ls, .reply = FakeGit.ok(0, "u.txt\x00gone.txt\x00n/\x00../x\x00", "") },
        .{ .argv = fp_top, .reply = FakeGit.ok(0, slashed, "") },
    } };
    const g = fakeGit(&fake);
    var why: []const u8 = "";
    const got = try g.fingerprint(a, "C:\\w", &why);
    const want = "HEAD abc123\n?? u.txt\x00\n--diff--\n\n--file u.txt 11\nhello\x00bytes\n--file gone.txt unreadable\n";
    try testing.expectEqualStrings(try sha(a, want), got);
    try fake.finish();
}

test "fingerprint fails when the top folder can't be opened, but only if there is a file to read" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const missing = try std.mem.concat(a, u8, &.{ root, "\\never_made\n" });
    std.mem.replaceScalar(u8, missing, '\\', '/');
    var fake: FakeGit = .{ .calls = &.{
        .{ .argv = fp_head, .reply = FakeGit.ok(0, "abc123\n", "") },
        .{ .argv = fp_status, .reply = FakeGit.ok(0, "?? u.txt\x00", "") },
        .{ .argv = fp_diff, .reply = FakeGit.ok(0, "", "") },
        .{ .argv = fp_ls, .reply = FakeGit.ok(0, "u.txt\x00", "") },
        .{ .argv = fp_top, .reply = FakeGit.ok(0, missing, "") },
        .{ .argv = fp_head, .reply = FakeGit.ok(0, "abc123\n", "") },
        .{ .argv = fp_status, .reply = FakeGit.ok(0, "", "") },
        .{ .argv = fp_diff, .reply = FakeGit.ok(0, "", "") },
        .{ .argv = fp_ls, .reply = FakeGit.ok(0, "", "") },
        .{ .argv = fp_top, .reply = FakeGit.ok(0, missing, "") },
    } };
    const g = fakeGit(&fake);
    var why: []const u8 = "";
    try testing.expectError(error.GitFailed, g.fingerprint(a, "C:\\w", &why));
    try testing.expect(std.mem.startsWith(u8, why, "git fingerprint: "));
    const got = try g.fingerprint(a, "C:\\w", &why);
    try testing.expectEqual(@as(usize, 64), got.len);
    try fake.finish();
}

test "fingerprint reads a file bigger than its chunk, and a folder is unreadable" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const big = try a.alloc(u8, 100_000);
    for (big, 0..) |*b, i| b.* = @truncate(i *% 7);
    try tmp.dir.writeFile(io, .{ .sub_path = "big.bin", .data = big });
    try tmp.dir.createDirPath(io, "d");
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var fake: FakeGit = .{ .calls = &.{
        .{ .argv = fp_head, .reply = FakeGit.ok(0, "h\n", "") },
        .{ .argv = fp_status, .reply = FakeGit.ok(0, "", "") },
        .{ .argv = fp_diff, .reply = FakeGit.ok(0, "", "") },
        .{ .argv = fp_ls, .reply = FakeGit.ok(0, "big.bin\x00d\x00", "") },
        .{ .argv = fp_top, .reply = FakeGit.ok(0, root, "") },
    } };
    const g = fakeGit(&fake);
    var why: []const u8 = "";
    const got = try g.fingerprint(a, "C:\\w", &why);
    const want = try std.mem.concat(a, u8, &.{ "HEAD h\n\n--diff--\n\n--file big.bin 100000\n", big, "\n--file d unreadable\n" });
    try testing.expectEqualStrings(try sha(a, want), got);
    try fake.finish();
}

test "fingerprint fails with GitFailed and a why" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var fake: FakeGit = .{ .calls = &.{
        .{ .argv = fp_head, .reply = FakeGit.ok(1, "", "") },
        .{ .argv = fp_head, .reply = FakeGit.ok(0, "abc\n", "") },
        .{ .argv = fp_status, .reply = FakeGit.ok(128, "", "fatal: bad index\n") },
        .{ .argv = fp_head, .reply = FakeGit.ok(0, "abc\n", "") },
        .{ .argv = fp_status, .reply = FakeGit.ok(0, "", "") },
        .{ .argv = fp_diff, .reply = FakeGit.ok(2, "", "") },
    } };
    const g = fakeGit(&fake);
    var why: []const u8 = "";
    try testing.expectError(error.GitFailed, g.fingerprint(a, "C:\\w", &why));
    try testing.expectEqualStrings("git rev-parse: it has no commit yet", why);
    try testing.expectError(error.GitFailed, g.fingerprint(a, "C:\\w", &why));
    try testing.expectEqualStrings("git status: fatal: bad index", why);
    try testing.expectError(error.GitFailed, g.fingerprint(a, "C:\\w", &why));
    try testing.expectEqualStrings("git diff: exit 2", why);
    try fake.finish();
}

test "fingerprint stops before any call, and between untracked files" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var flag: std.atomic.Value(bool) = .init(true);
    var none: FakeGit = .{ .calls = &.{} };
    var g = fakeGit(&none);
    g.stop = &flag;
    var why: []const u8 = "";
    try testing.expectError(error.GitFailed, g.fingerprint(a, "C:\\w", &why));
    try testing.expectEqualStrings("git rev-parse: stopped", why);
    try none.finish();

    // Raised by the last call, so it is the loop over the files that notices.
    const Raise = struct {
        fake: *FakeGit,
        flag: *std.atomic.Value(bool),
        fn runner(self: *@This()) run.Runner {
            return .{ .ctx = self, .runFn = runFn };
        }
        fn runFn(ctx: ?*anyopaque, arena: Allocator, argv: []const []const u8, stdin: ?[]const u8, timeout_ms: u32) anyerror!run.Result {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            const res = self.fake.runner().run(arena, argv, stdin, timeout_ms);
            if (self.fake.next == self.fake.calls.len) self.flag.store(true, .release);
            return res;
        }
    };
    flag.store(false, .release);
    var fake: FakeGit = .{ .calls = &.{
        .{ .argv = fp_head, .reply = FakeGit.ok(0, "h\n", "") },
        .{ .argv = fp_status, .reply = FakeGit.ok(0, "", "") },
        .{ .argv = fp_diff, .reply = FakeGit.ok(0, "", "") },
        .{ .argv = fp_ls, .reply = FakeGit.ok(0, "u.txt\x00", "") },
        .{ .argv = fp_top, .reply = FakeGit.ok(0, "C:/w\n", "") },
    } };
    var raise: Raise = .{ .fake = &fake, .flag = &flag };
    g = .{ .runner = raise.runner(), .exe = exe, .stop = &flag };
    try testing.expectError(error.GitFailed, g.fingerprint(a, "C:\\w", &why));
    try testing.expectEqualStrings("git fingerprint: stopped", why);
    try fake.finish();
}

test "safePath, isNested and isDevice" {
    const bad = [_][]const u8{ "", "..", "a/../b", "../x", "/abs", "\\abs", "C:x", "a:b", "CON", "nul.txt", "sub/COM1.log", "a/lpt9", "Aux.tar.gz", "con.d/ok.txt", "COM\xC2\xB9", "lpt\xC2\xB3.x", "COM0", "lpt0.txt", "CONIN$", "conout$.x", "x.", "y ", "d./z", "PRN .txt" };
    for (bad) |p| {
        testing.expect(!git_mod.safePath(p)) catch |e| {
            std.debug.print("should be unsafe: {s}\n", .{p});
            return e;
        };
    }
    for ([_][]const u8{ "a/b.txt", "a.txt", "console.txt", "com10.txt", "sub\\x.txt", "..a", "dir/ok.txt" }) |p| {
        testing.expect(git_mod.safePath(p)) catch |e| {
            std.debug.print("should be safe: {s}\n", .{p});
            return e;
        };
    }
    try testing.expect(git_mod.isNested("dir/"));
    try testing.expect(!git_mod.isNested("a/b.txt"));
    try testing.expect(git_mod.isDevice("con"));
    try testing.expect(git_mod.isDevice("NUL.txt"));
    try testing.expect(git_mod.isDevice("com9"));
    try testing.expect(!git_mod.isDevice("com10"));
    try testing.expect(!git_mod.isDevice("console"));
}

test "fingerprint of a real repo follows the folder, not the rest of the repo" {
    // Skipped on a machine without Git for Windows.
    const probe = std.Io.Dir.openFileAbsolute(io, real_git, .{}) catch return error.SkipZigTest;
    probe.close(io);
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var pr: run.ProcessRunner = .{ .max_output = 64 << 20 };
    const g: git_mod.Git = .{ .runner = pr.runner(), .exe = real_git };
    var why: []const u8 = "";

    try must(&pr, a, root, &.{ "init", "-q" });
    try tmp.dir.createDirPath(io, "sub/deep");
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "a1\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/x.txt", .data = "x1\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/b.bin", .data = "\x00\x01\x02bin1" });
    try must(&pr, a, root, &.{ "add", "-A" });
    try must(&pr, a, root, &.{ "commit", "-q", "-m", "base" });
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/deep/u2.txt", .data = "u2a\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "u1.txt", .data = "u1\n" });
    const sub = try std.fs.path.join(a, &.{ root, "sub" });
    const index_before = try tmp.dir.readFileAlloc(io, ".git/index", a, .limited(1 << 20));

    const f0 = try g.fingerprint(a, sub, &why);
    try testing.expectEqual(@as(usize, 64), f0.len);
    try testing.expectEqualStrings(f0, try g.fingerprint(a, sub, &why));

    // A tracked file in the folder.
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/x.txt", .data = "x2\n" });
    const f1 = try g.fingerprint(a, sub, &why);
    try testing.expect(!std.mem.eql(u8, f0, f1));

    // An untracked file in the folder, with the same size: only its bytes differ.
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/deep/u2.txt", .data = "u2b\n" });
    const f2 = try g.fingerprint(a, sub, &why);
    try testing.expect(!std.mem.eql(u8, f1, f2));

    // A tracked binary file, edited twice to the same size. This passes even without --binary
    // (the diff's "index a..b" line already changes); the argv test above is what pins --binary.
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/b.bin", .data = "\x00\x01\x02bin2" });
    const f3 = try g.fingerprint(a, sub, &why);
    try testing.expect(!std.mem.eql(u8, f2, f3));
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/b.bin", .data = "\x00\x01\x02bin3" });
    const f4 = try g.fingerprint(a, sub, &why);
    try testing.expect(!std.mem.eql(u8, f3, f4));

    // Outside the folder, tracked or not: the same.
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "a2\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "u1.txt", .data = "u2\n" });
    try testing.expectEqualStrings(f4, try g.fingerprint(a, sub, &why));

    // Taking it never rewrites the author's index.
    const index_after = try tmp.dir.readFileAlloc(io, ".git/index", a, .limited(1 << 20));
    try testing.expectEqualSlices(u8, index_before, index_after);
}
