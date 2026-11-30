//! Tests for agents/review.zig: the packet's files, written from a FakeGit and a tmp "author"
//! folder; reviewMd's text; and the ReviewPacker on a TestServer, with a Preflight on a tmp home.

const std = @import("std");
const model = @import("../core/model.zig");
const state_mod = @import("../core/state.zig");
const testkit = @import("../server/testkit.zig");
const git_mod = @import("git.zig");
const preflight_mod = @import("preflight.zig");
const review = @import("review.zig");
const run = @import("../rex/run.zig");
const FakeGit = @import("git_test.zig").FakeGit;

const testing = std.testing;
const gpa = testing.allocator;
const io = testing.io;
const Allocator = std.mem.Allocator;
const State = state_mod.State;

const git_exe = "G:\\git\\git.exe";
const base = "0123456789abcdef0123456789abcdef01234567";

/// A tmp folder and an arena for paths and fake git calls.
const Tmp = struct {
    tmp: testing.TmpDir,
    arena_state: std.heap.ArenaAllocator,
    root: []const u8,

    fn init(t: *Tmp) !void {
        t.tmp = testing.tmpDir(.{});
        t.arena_state = .init(gpa);
        t.root = try t.tmp.dir.realPathFileAlloc(io, ".", t.a());
    }

    fn deinit(t: *Tmp) void {
        t.tmp.cleanup();
        t.arena_state.deinit();
    }

    fn a(t: *Tmp) Allocator {
        return t.arena_state.allocator();
    }

    fn normRel(t: *Tmp, rel: []const u8) ![]const u8 {
        const norm = try t.a().dupe(u8, rel);
        std.mem.replaceScalar(u8, norm, '\\', std.fs.path.sep);
        return norm;
    }

    /// root/rel with native separators.
    fn path(t: *Tmp, rel: []const u8) ![]const u8 {
        return std.fs.path.join(t.a(), &.{ t.root, try t.normRel(rel) });
    }

    /// Writes rel under root, making its folders.
    fn put(t: *Tmp, rel: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(rel)) |d| try t.tmp.dir.createDirPath(io, d);
        try t.tmp.dir.writeFile(io, .{ .sub_path = rel, .data = data });
    }

    /// The bytes of the file at an absolute path.
    fn read(t: *Tmp, abs: []const u8) ![]const u8 {
        return std.Io.Dir.cwd().readFileAlloc(io, abs, t.a(), .limited(16 << 20));
    }

    fn readIn(t: *Tmp, dir: []const u8, rel: []const u8) ![]const u8 {
        return t.read(try std.fs.path.join(t.a(), &.{ dir, try t.normRel(rel) }));
    }

    fn exists(t: *Tmp, dir: []const u8, rel: []const u8) bool {
        const norm = t.normRel(rel) catch return false;
        _ = std.Io.Dir.cwd().statFile(io, std.fs.path.join(t.a(), &.{ dir, norm }) catch return false, .{ .follow_symlinks = false }) catch return false;
        return true;
    }

    // ---- the git calls writePacket makes, in its order ----

    fn call(t: *Tmp, argv: []const []const u8, reply: FakeGit.Reply) !FakeGit.Call {
        return .{ .argv = try t.a().dupe([]const u8, argv), .reply = reply };
    }

    fn topCall(t: *Tmp, cwd: []const u8, top: []const u8) !FakeGit.Call {
        return t.call(&.{ git_exe, "-C", cwd, "rev-parse", "--show-toplevel" }, FakeGit.ok(0, try std.fmt.allocPrint(t.a(), "{s}\n", .{top}), ""));
    }

    fn diffCall(t: *Tmp, cwd: []const u8, out: []const u8) !FakeGit.Call {
        return t.call(&.{ git_exe, "--no-optional-locks", "-C", cwd, "-c", "core.quotepath=off", "diff", "--no-textconv", "--no-ext-diff", "--no-color", base, "--", "." }, FakeGit.ok(0, out, ""));
    }

    fn changedCall(t: *Tmp, cwd: []const u8, out: []const u8) !FakeGit.Call {
        return t.call(&.{ git_exe, "--no-optional-locks", "-C", cwd, "diff", "--no-textconv", "--no-ext-diff", "--name-only", "-z", "--no-renames", base, "--", "." }, FakeGit.ok(0, out, ""));
    }

    fn untrackedCall(t: *Tmp, cwd: []const u8, out: []const u8) !FakeGit.Call {
        return t.call(&.{ git_exe, "--no-optional-locks", "-C", cwd, "ls-files", "--others", "--exclude-standard", "--full-name", "-z" }, FakeGit.ok(0, out, ""));
    }

    /// The five calls Git.fingerprint makes on cwd, in order, with no untracked file (so the top
    /// is never opened).
    fn fpCalls(t: *Tmp, cwd: []const u8) ![]const FakeGit.Call {
        return t.fpCallsPatch(cwd, "the patch");
    }

    /// fpCalls, with the tracked diff's reply as given: the folder as it was when the call ran.
    fn fpCallsPatch(t: *Tmp, cwd: []const u8, patch: []const u8) ![]const FakeGit.Call {
        const out = try t.a().alloc(FakeGit.Call, 5);
        out[0] = try t.call(&.{ git_exe, "-C", cwd, "rev-parse", "--verify", "--quiet", "HEAD" }, FakeGit.ok(0, "abc123\n", ""));
        out[1] = try t.call(&.{ git_exe, "--no-optional-locks", "-C", cwd, "status", "--porcelain=v1", "-uall", "-z", "--", "." }, FakeGit.ok(0, " M a.txt\x00", ""));
        out[2] = try t.call(&.{ git_exe, "--no-optional-locks", "-C", cwd, "-c", "core.quotepath=off", "diff", "--binary", "--no-textconv", "--no-ext-diff", "--no-color", "HEAD", "--", "." }, FakeGit.ok(0, patch, ""));
        out[3] = try t.call(&.{ git_exe, "--no-optional-locks", "-C", cwd, "ls-files", "--others", "--exclude-standard", "--full-name", "-z" }, FakeGit.ok(0, "", ""));
        out[4] = try t.topCall(cwd, cwd);
        return out;
    }

    /// calls, preceded by the fingerprint's five on cwd (it is taken before the packet).
    fn withFp(t: *Tmp, cwd: []const u8, calls: []const FakeGit.Call) ![]const FakeGit.Call {
        return std.mem.concat(t.a(), FakeGit.Call, &.{ try t.fpCalls(cwd), calls });
    }

    fn newFileCall(t: *Tmp, top: []const u8, rel: []const u8, out: []const u8) !FakeGit.Call {
        return t.call(&.{ git_exe, "--no-optional-locks", "-C", top, "-c", "core.quotepath=off", "diff", "--no-textconv", "--no-ext-diff", "--no-index", "--no-color", "--", git_mod.null_device, rel }, FakeGit.ok(1, out, ""));
    }
};

fn fakeGit(fake: *FakeGit) git_mod.Git {
    return .{ .runner = fake.runner(), .exe = git_exe };
}

/// The Input the first test packs: round 2 of a Claude Familiar, with history.
fn fullInput(t: *Tmp, cwd: []const u8) !review.Input {
    return .{
        .familiar_id = "sabaoth/fix-auth",
        .slug = "fix-auth",
        .archon_name = "Sabaoth",
        .cwd = cwd,
        .base = base,
        .round = 2,
        .brief_path = try t.path("briefs\\sabaoth~fix-auth.md"),
        .summary = "Fixed the login redirect.",
        .verify = "Command: zig build test\nExit code: 0\n\nLast lines of its output:\nall 12 passed",
        .history = "# Codex · fix-auth\n\n- 2026-11-29 10:00 · note · round 1 came back with a fix\n",
        .same_model = true,
    };
}

test "writePacket writes every file" {
    var t: Tmp = undefined;
    try t.init();
    defer t.deinit();
    try t.put("author/a.txt", "a2\n");
    try t.put("author/sub/x.txt", "x1\nnew\n");
    try t.put("author/sub/deep/u2.txt", "u2\n");
    try t.put("briefs/sabaoth~fix-auth.md", "# Brief\n\nFix the login redirect.\n");
    const author = try t.path("author");
    const dir = try t.path("packet\\round-2");
    const tracked = "diff --git a/a.txt b/a.txt\n-a1\n+a2\ndiff --git a/sub/x.txt b/sub/x.txt\n+new\n";
    const added = "diff --git a/sub/deep/u2.txt b/sub/deep/u2.txt\nnew file mode 100644\n+u2\n";
    var fake: FakeGit = .{ .calls = &.{
        try t.topCall(author, author),
        try t.diffCall(author, tracked),
        try t.changedCall(author, "a.txt\x00sub/x.txt\x00"),
        try t.untrackedCall(author, "sub/deep/u2.txt\x00"),
        try t.newFileCall(author, "sub/deep/u2.txt", added),
    } };
    const in = try fullInput(&t, author);
    try review.writePacket(t.a(), io, fakeGit(&fake), dir, in);
    try fake.finish();

    try testing.expectEqualStrings("# Brief\n\nFix the login redirect.\n", try t.readIn(dir, "brief.md"));
    try testing.expectEqualStrings(in.summary, try t.readIn(dir, "summary.md"));
    try testing.expectEqualStrings(in.verify, try t.readIn(dir, "verify.txt"));
    try testing.expectEqualStrings(tracked ++ added, try t.readIn(dir, "diff.patch"));
    try testing.expectEqualStrings("a2\n", try t.readIn(dir, "files\\a.txt"));
    try testing.expectEqualStrings("x1\nnew\n", try t.readIn(dir, "files\\sub\\x.txt"));
    try testing.expectEqualStrings("u2\n", try t.readIn(dir, "files\\sub\\deep\\u2.txt"));
    try testing.expectEqualStrings(in.history.?, try t.readIn(dir, "history.md"));

    // The template, line by line, with this Input.
    const lines = [_][]const u8{
        "# Review: Sabaoth's fix-auth, round 2",
        "",
        try std.fmt.allocPrint(t.a(), "fix-auth is a Familiar of Sabaoth, working in {s}. You can't open that folder: everything you need is in {s}.", .{ author, dir }),
        "",
        try std.fmt.allocPrint(t.a(), "- The brief, what it was asked to do: {s}\\brief.md", .{dir}),
        try std.fmt.allocPrint(t.a(), "- Its summary of the work: {s}\\summary.md", .{dir}),
        try std.fmt.allocPrint(t.a(), "- Its verify run: {s}\\verify.txt", .{dir}),
        try std.fmt.allocPrint(t.a(), "- Every change since its base commit 0123456789ab: {s}\\diff.patch", .{dir}),
        try std.fmt.allocPrint(t.a(), "- The whole current text of each changed file: {s}\\files\\", .{dir}),
        try std.fmt.allocPrint(t.a(), "- The earlier rounds: {s}\\history.md", .{dir}),
        "",
        "Review it against the brief: what it asked for, whether the change does it, and what will break. Then give exactly one pleroma_verdict:",
        "- pass, when it does what the brief asks and nothing you found has to change;",
        "- fix, with notes: each thing to change, where, and why.",
        "",
        "The author ran on Claude, as you do: this is a same-model review, so look hardest at what you would miss in your own work.",
        "",
        "Then end your turn.",
    };
    const want = try std.fmt.allocPrint(t.a(), "{s}\n", .{try std.mem.join(t.a(), "\n", &lines)});
    const md = try review.reviewMd(t.a(), in, dir, &.{});
    try testing.expectEqualStrings(want, md);
    try testing.expectEqualStrings(md, try t.readIn(dir, "review.md"));
}

test "the diff is cut, and big, binary, linked and deleted files are listed" {
    var t: Tmp = undefined;
    try t.init();
    defer t.deinit();
    const mib = 1024 * 1024;
    const big = try t.a().alloc(u8, mib);
    @memset(big, 'x');
    try t.put("author/big1.txt", big[0 .. mib - 1000]);
    try t.put("author/big2.txt", big[0 .. mib - 500]);
    try t.put("author/big3.txt", big);
    try t.put("author/bin.dat", "GIF89a\x00\x01\x02");
    try t.put("author/keep.txt", "k\n");
    // A folder git names (a submodule) isn't a plain file either, on any machine.
    try t.tmp.dir.createDirPath(io, "author/mod");
    // Windows refuses a symlink without the privilege: then only its assertion is skipped.
    const linked = if (t.tmp.dir.symLink(io, "keep.txt", "author/link.txt", .{})) |_| true else |_| false;
    const author = try t.path("author");
    const dir = try t.path("packet");

    // 3072 lines of 100 bytes: 300 KiB.
    var diff: std.ArrayList(u8) = .empty;
    for (0..3072) |i| try diff.print(t.a(), "+{d:0>98}\n", .{i});
    try testing.expectEqual(@as(usize, 300 * 1024), diff.items.len);
    const changed = try std.fmt.allocPrint(t.a(), "../x\x00/top.txt\x00big1.txt\x00big2.txt\x00big3.txt\x00bin.dat\x00gone.txt\x00keep.txt\x00mod\x00{s}", .{if (linked) "link.txt\x00" else ""});
    var fake: FakeGit = .{ .calls = &.{
        try t.topCall(author, author),
        try t.diffCall(author, diff.items),
        try t.changedCall(author, changed),
        try t.untrackedCall(author, ""),
    } };
    var in = try fullInput(&t, author);
    in.round = 1;
    in.history = null;
    in.same_model = false;
    try review.writePacket(t.a(), io, fakeGit(&fake), dir, in);
    try fake.finish();

    // Cut back to a line end, with the closing line, at 256 KiB or less.
    const patch = try t.readIn(dir, "diff.patch");
    const note = "\n[diff.patch was cut at 256 KiB. The whole files are under files\\.]\n";
    try testing.expect(patch.len <= review.diff_cap);
    try testing.expect(patch.len > review.diff_cap - 100 - note.len);
    try testing.expect(std.mem.endsWith(u8, patch, note));
    const body = patch[0 .. patch.len - note.len];
    try testing.expect(std.mem.endsWith(u8, body, "\n"));
    try testing.expect(std.mem.startsWith(u8, diff.items, body));

    // Smallest first: the two smaller big files fit in 2 MiB, the largest doesn't.
    try testing.expectEqual(@as(usize, mib - 1000), (try t.readIn(dir, "files\\big1.txt")).len);
    try testing.expectEqual(@as(usize, mib - 500), (try t.readIn(dir, "files\\big2.txt")).len);
    try testing.expectEqualStrings("k\n", try t.readIn(dir, "files\\keep.txt"));
    for ([_][]const u8{ "files\\big3.txt", "files\\bin.dat", "files\\gone.txt", "files\\link.txt", "files\\mod", "x", "files\\x", "top.txt", "files\\top.txt" }) |p| try testing.expect(!t.exists(dir, p));

    const md = try t.readIn(dir, "review.md");
    const listed = try std.fmt.allocPrint(t.a(),
        \\
        \\
        \\Left out of files\ (read them in diff.patch):
        \\- ../x: unsafe path
        \\- /top.txt: unsafe path
        \\- big3.txt: over the 2 MiB limit
        \\- bin.dat: binary
        \\- gone.txt: deleted
        \\{s}- mod: not a plain file
        \\
        \\Review it against the brief:
    , .{if (linked) "- link.txt: not a plain file\n" else ""});
    try testing.expect(std.mem.find(u8, md, listed) != null);
    // Round 1 of another model: no history, no same-model line.
    try testing.expect(std.mem.find(u8, md, "earlier rounds") == null);
    try testing.expect(std.mem.find(u8, md, "same-model") == null);
    try testing.expect(!t.exists(dir, "history.md"));
}

test "a Windows device name or a trailing dot or space is an unsafe path" {
    var t: Tmp = undefined;
    try t.init();
    defer t.deinit();
    try t.put("author/ok.txt", "k\n");
    try t.put("author/console.txt", "c\n");
    try t.put("author/com10.txt", "c10\n");
    const author = try t.path("author");
    const dir = try t.path("packet");
    const bad = [_][]const u8{ "CON", "nul.txt", "sub/COM1.log", "a/lpt9", "Aux.tar.gz", "con.d/ok.txt", "COM\xC2\xB9", "lpt\xC2\xB3.x", "x.", "y ", "d./z", "PRN .txt", "COM0", "lpt0.txt", "CONIN$", "conout$.x" };
    var changed: std.ArrayList(u8) = .empty;
    for (bad) |p| try changed.print(t.a(), "{s}\x00", .{p});
    try changed.appendSlice(t.a(), "com10.txt\x00console.txt\x00ok.txt\x00");
    var fake: FakeGit = .{ .calls = &.{
        try t.topCall(author, author),
        try t.diffCall(author, ""),
        try t.changedCall(author, changed.items),
        try t.untrackedCall(author, "aux.txt\x00"),
    } };
    var in = try fullInput(&t, author);
    in.history = null;
    try review.writePacket(t.a(), io, fakeGit(&fake), dir, in);
    try fake.finish();

    try testing.expectEqualStrings("k\n", try t.readIn(dir, "files\\ok.txt"));
    try testing.expectEqualStrings("c\n", try t.readIn(dir, "files\\console.txt"));
    try testing.expectEqualStrings("c10\n", try t.readIn(dir, "files\\com10.txt"));
    const md = try t.readIn(dir, "review.md");
    for (bad ++ .{"aux.txt"}) |p| {
        const line = try std.fmt.allocPrint(t.a(), "- {s}: unsafe path\n", .{p});
        try testing.expect(std.mem.find(u8, md, line) != null);
    }
}

test "a nested git repository is left out, not diffed or copied" {
    var t: Tmp = undefined;
    try t.init();
    defer t.deinit();
    try t.put("author/u.txt", "u\n");
    try t.tmp.dir.createDirPath(io, "author/sub");
    const author = try t.path("author");
    const dir = try t.path("packet");
    // No newFileCall for "sub/": FakeGit fails any call it wasn't told of.
    var fake: FakeGit = .{ .calls = &.{
        try t.topCall(author, author),
        try t.diffCall(author, ""),
        try t.changedCall(author, ""),
        try t.untrackedCall(author, "sub/\x00u.txt\x00"),
        try t.newFileCall(author, "u.txt", "diff --git a/u.txt b/u.txt\nnew file mode 100644\n+u\n"),
    } };
    var in = try fullInput(&t, author);
    in.history = null;
    try review.writePacket(t.a(), io, fakeGit(&fake), dir, in);
    try fake.finish();

    try testing.expectEqualStrings("u\n", try t.readIn(dir, "files\\u.txt"));
    try testing.expect(!t.exists(dir, "files\\sub"));
    const md = try t.readIn(dir, "review.md");
    try testing.expect(std.mem.find(u8, md, "- sub/: a nested git repository\n") != null);
}

test "no change at all" {
    var t: Tmp = undefined;
    try t.init();
    defer t.deinit();
    try t.tmp.dir.createDirPath(io, "author");
    // Left from an earlier attempt at this round: files\ starts empty, verify.log stays.
    try t.put("packet/files/old.txt", "stale");
    try t.put("packet/verify.log", "ok\n");
    const author = try t.path("author");
    const dir = try t.path("packet");
    var fake: FakeGit = .{ .calls = &.{
        try t.topCall(author, author),
        try t.diffCall(author, ""),
        try t.changedCall(author, ""),
        try t.untrackedCall(author, ""),
    } };
    var in = try fullInput(&t, author);
    in.round = 1;
    in.history = null;
    try review.writePacket(t.a(), io, fakeGit(&fake), dir, in);
    try fake.finish();

    try testing.expectEqualStrings("(No changes since the base commit 0123456789ab.)\n", try t.readIn(dir, "diff.patch"));
    var files = try std.Io.Dir.cwd().openDir(io, try std.fs.path.join(t.a(), &.{ dir, "files" }), .{ .iterate = true });
    defer files.close(io);
    var it = files.iterate();
    try testing.expectEqual(@as(?std.Io.Dir.Entry, null), try it.next(io));
    try testing.expectEqualStrings("ok\n", try t.readIn(dir, "verify.log"));
    // No brief file: brief.md says so.
    const want = try std.fmt.allocPrint(t.a(), "(The Familiar's brief couldn't be read: {s}: FileNotFound.)", .{in.brief_path});
    try testing.expectEqualStrings(want, try t.readIn(dir, "brief.md"));
    try testing.expect(std.mem.find(u8, try t.readIn(dir, "review.md"), "Left out") == null);
}

// ---- the packer ----------------------------------------------------------------

test "the untracked diffs stop once the patch is past diff_cap" {
    var t: Tmp = undefined;
    try t.init();
    defer t.deinit();
    try t.put("author/u1.txt", "u1\n");
    try t.put("author/u2.txt", "u2\n");
    const author = try t.path("author");
    const dir = try t.path("packet");
    // 4096 lines of 64 bytes: the tracked patch is exactly diff_cap, so it isn't past it yet.
    var tracked: std.ArrayList(u8) = .empty;
    for (0..4096) |i| try tracked.print(t.a(), "+{d:0>62}\n", .{i});
    try testing.expectEqual(@as(usize, review.diff_cap), tracked.items.len);
    const add1 = "diff --git a/u1.txt b/u1.txt\nnew file mode 100644\n+u1\n";
    const add2 = "diff --git a/u2.txt b/u2.txt\nnew file mode 100644\n+u2\n";
    // u1.txt's diff takes the patch past the cap, so u2.txt's is never asked for.
    var fake: FakeGit = .{ .calls = &.{
        try t.topCall(author, author),
        try t.diffCall(author, tracked.items),
        try t.changedCall(author, ""),
        try t.untrackedCall(author, "u1.txt\x00u2.txt\x00"),
        try t.newFileCall(author, "u1.txt", add1),
    } };
    var in = try fullInput(&t, author);
    in.history = null;
    try review.writePacket(t.a(), io, fakeGit(&fake), dir, in);
    try fake.finish();

    // The same cut the whole patch would get: to a line end before the closing line.
    const note = "\n[diff.patch was cut at 256 KiB. The whole files are under files\\.]\n";
    const whole = try std.mem.concat(t.a(), u8, &.{ tracked.items, add1, add2 });
    const room = review.diff_cap - note.len;
    const keep = std.mem.findScalarLast(u8, whole[0..room], '\n').? + 1;
    const want = try std.mem.concat(t.a(), u8, &.{ whole[0..keep], note });
    try testing.expectEqualStrings(want, try t.readIn(dir, "diff.patch"));
    // Both new files are still in files\, and neither is listed as left out.
    try testing.expectEqualStrings("u1\n", try t.readIn(dir, "files\\u1.txt"));
    try testing.expectEqualStrings("u2\n", try t.readIn(dir, "files\\u2.txt"));
    try testing.expect(std.mem.find(u8, try t.readIn(dir, "review.md"), "Left out") == null);
}

/// A TestServer with the packer's sink, a Preflight on <tmp>\home (not started: the packer only
/// calls ensureAeonHome), Sabaoth in <tmp>\app, and the FakeGit the test fills.
const Rig = struct {
    t: Tmp,
    ts: testkit.TestServer,
    fake: FakeGit,
    pf: preflight_mod.Preflight,
    packer: review.ReviewPacker,

    fn init(r: *Rig, trusted: bool) !void {
        try r.t.init();
        errdefer r.t.deinit();
        r.fake = .{ .calls = &.{} };
        try r.t.tmp.dir.createDirPath(io, "app");
        try r.t.tmp.dir.createDirPath(io, "data/shared");
        const claude_json = if (trusted)
            try std.fmt.allocPrint(r.t.a(), "{{\"projects\":{{{s}:{{\"hasTrustDialogAccepted\":true}}}}}}", .{try std.json.Stringify.valueAlloc(r.t.a(), try r.t.path("home\\projects"), .{})})
        else
            "{\"projects\":{}}";
        try r.t.put("home/.claude.json", claude_json);
        const homes = try preflight_mod.homesFromHome(r.t.a(), try r.t.path("home"));
        r.pf = preflight_mod.Preflight.init(gpa, homes, try r.t.path("data"), "C:\\fake\\agy.exe", r.fake.runner(), .{});
        // Initialised before the server starts: it only stores the hub.
        try r.packer.init(gpa, &r.ts.hub, fakeGit(&r.fake), &r.pf, try r.t.path("data\\shared"), r.ts.mlog.log());
        r.packer.utc_offset_min = -360;
        try r.ts.startWith(&.{r.packer.sink()});
        try r.ts.ok(.user, .{ .summon = .{ .name = "Sabaoth", .goal = "ship it", .cwd = try r.t.path("app") } });
    }

    fn deinit(r: *Rig) void {
        r.packer.stop();
        r.ts.stop();
        r.packer.deinit();
        r.pf.deinit();
        r.t.deinit();
    }

    /// A review Familiar in <tmp>\<folder>, working, then done: its packet is to be written. Once
    /// the packer has started, its worker may already be packing it when this returns.
    /// With verify, its verify passes with output_tail.
    fn submit(r: *Rig, slug: []const u8, folder: []const u8, verify: ?[]const u8, output_tail: []const u8) ![]const u8 {
        const id = try model.familiarId(r.t.a(), "sabaoth", slug);
        try r.ts.ok(.{ .agent = "sabaoth" }, .{ .spawn = .{ .slug = slug, .agent = .claude, .cwd = try r.t.path(folder), .verify = verify, .review = true, .base = base } });
        try r.ts.ok(.system, .{ .program_status = .{ .agent = id, .status = .{ .state = .working } } });
        try r.ts.ok(.{ .agent = id }, .{ .done = .{ .summary = "did it" } });
        if (verify != null) try r.ts.ok(.system, .{ .verify_finished = .{ .agent = id, .round = 1, .exit_code = 0, .timed_out = false, .output_tail = output_tail } });
        return id;
    }

    /// The packer's jobs, then the hub's effects.
    fn settle(r: *Rig) void {
        r.packer.drain();
        r.ts.hub.drain();
    }

    fn gate(r: *Rig, id: []const u8) !state_mod.Gate {
        return r.ts.hub.query(state_mod.Gate, r.t.a(), id, struct {
            fn f(i: []const u8, _: Allocator, st: *const State) anyerror!state_mod.Gate {
                return st.get(i).?.gate.?;
            }
        }.f);
    }

    const Horos = struct { cwd: []const u8, reviewing: ?[]const u8 };

    fn horos(r: *Rig) !?Horos {
        return r.ts.hub.query(?Horos, r.t.a(), {}, struct {
            fn f(_: void, a: Allocator, st: *const State) anyerror!?Horos {
                const h = st.get("horos") orelse return null;
                return .{ .cwd = try a.dupe(u8, h.cwd), .reviewing = if (h.aeon.?.reviewing) |x| try a.dupe(u8, x) else null };
            }
        }.f);
    }

    /// The texts of Sabaoth's unread mail.
    fn mail(r: *Rig) ![]const []const u8 {
        return r.ts.hub.query([]const []const u8, r.t.a(), {}, struct {
            fn f(_: void, a: Allocator, st: *const State) anyerror![]const []const u8 {
                var out: std.ArrayList([]const u8) = .empty;
                for (try st.unread(a, "sabaoth")) |m| try out.append(a, try a.dupe(u8, m.text));
                return out.items;
            }
        }.f);
    }

    fn packet(r: *Rig, slug: []const u8) ![]const u8 {
        return r.t.path(try std.fmt.allocPrint(r.t.a(), "data\\shared\\reviews\\sabaoth~{s}\\round-1", .{slug}));
    }
};

test "the packer answers with packet_written, and boot re-runs a packet left packing" {
    var r: Rig = undefined;
    try r.init(true);
    defer r.deinit();
    // The Familiar works in a subfolder of a larger repo: git's paths are the repo's.
    try r.t.put("repo/pkg/m.txt", "m2\n");
    try r.t.tmp.dir.createDirPath(io, "repo2");
    const repo = try r.t.path("repo");
    const pkg = try r.t.path("repo\\pkg");
    const repo2 = try r.t.path("repo2");
    r.fake.calls = try std.mem.concat(r.t.a(), FakeGit.Call, &.{
        try r.t.withFp(pkg, &.{
            try r.t.topCall(pkg, repo),
            try r.t.diffCall(pkg, "diff --git a/pkg/m.txt b/pkg/m.txt\n+m2\n"),
            try r.t.changedCall(pkg, "pkg/m.txt\x00"),
            try r.t.untrackedCall(pkg, ""),
        }),
        try r.t.withFp(repo2, &.{
            try r.t.topCall(repo2, repo2),
            try r.t.diffCall(repo2, ""),
            try r.t.changedCall(repo2, ""),
            try r.t.untrackedCall(repo2, ""),
        }),
    });

    // Submitted before start: its write_packet is dropped, and the boot rule finds it packing.
    const id = try r.submit("rev", "repo\\pkg", "zig build test", "the runner's tail");
    try testing.expectEqual(state_mod.ReviewStep.packing, (try r.gate(id)).review_step);
    try r.t.put("data/shared/reviews/sabaoth~rev/round-1/verify.log", "building\r\nall 12 passed\r\n");
    try r.packer.start();
    r.settle();

    const home = try r.t.path("home\\projects\\pleroma-aeons\\horos");
    const h = (try r.horos()) orelse return error.NoHoros;
    try testing.expectEqualStrings(home, h.cwd);
    try testing.expectEqualStrings(id, h.reviewing orelse return error.NotReviewing);
    try testing.expectEqual(state_mod.ReviewStep.reviewing, (try r.gate(id)).review_step);
    const dir = try r.packet("rev");
    for ([_][]const u8{ "brief.md", "summary.md", "diff.patch", "review.md" }) |f| try testing.expect(r.t.exists(dir, f));
    try testing.expectEqualStrings("did it", try r.t.readIn(dir, "summary.md"));
    try testing.expectEqualStrings("m2\n", try r.t.readIn(dir, "files\\pkg\\m.txt"));
    // The boot job's verify.txt is core's text, with the tail read back from verify.log.
    try testing.expectEqualStrings("Command: zig build test\nExit code: 0\n\nLast lines of its output:\nbuilding\nall 12 passed", try r.t.readIn(dir, "verify.txt"));

    // Once started, a write_packet through the sink is packed and queued behind the first.
    const id2 = try r.submit("rev2", "repo2", null, "");
    r.settle();
    try testing.expectEqual(state_mod.ReviewStep.queued, (try r.gate(id2)).review_step);
    try testing.expectEqualStrings("no verify command", try r.t.readIn(try r.packet("rev2"), "verify.txt"));
    try testing.expectEqualStrings(id, ((try r.horos()) orelse return error.NoHoros).reviewing orelse return error.NotReviewing);
    try r.fake.finish();
}

test "an untrusted home sends the review to the Archon" {
    var r: Rig = undefined;
    try r.init(false);
    defer r.deinit();
    try r.t.tmp.dir.createDirPath(io, "repo");
    const repo = try r.t.path("repo");
    r.fake.calls = try r.t.withFp(repo, &.{
        try r.t.topCall(repo, repo),
        try r.t.diffCall(repo, ""),
        try r.t.changedCall(repo, ""),
        try r.t.untrackedCall(repo, ""),
    });
    const id = try r.submit("rev", "repo", null, "");
    try testing.expectEqual(state_mod.ReviewStep.packing, (try r.gate(id)).review_step);
    try r.packer.start();
    r.settle();
    try r.fake.finish();

    try testing.expectEqual(@as(?model.EscalationReason, .packet_failed), (try r.gate(id)).escalated);
    try testing.expectEqual(@as(?Rig.Horos, null), try r.horos());
    const home = try r.t.path("home\\projects\\pleroma-aeons\\horos");
    const text = try std.fmt.allocPrint(r.t.a(), "Claude Code hasn't trusted {s} yet, so Horos can't start. Ask the user to open Claude Code there once and accept the trust prompt.", .{home});
    var found = false;
    for (try r.mail()) |m| {
        if (std.mem.find(u8, m, text) != null) found = true;
        try testing.expect(std.mem.find(u8, m, "pleroma wake") == null);
    }
    try testing.expect(found);
}

test "a packet git can't write goes to the Archon, with one line of UTF-8" {
    var r: Rig = undefined;
    try r.init(true);
    defer r.deinit();
    try r.t.tmp.dir.createDirPath(io, "repo");
    const repo = try r.t.path("repo");
    r.fake.calls = try r.t.withFp(repo, &.{
        try r.t.topCall(repo, repo),
        try r.t.call(&.{ git_exe, "--no-optional-locks", "-C", repo, "-c", "core.quotepath=off", "diff", "--no-textconv", "--no-ext-diff", "--no-color", base, "--", "." }, FakeGit.ok(128, "", "warning: in the working copy of 'a.txt', LF will be replaced by CRLF\r\nfatal: bad \xff rev\r\nmore\n")),
    });
    const id = try r.submit("rev", "repo", null, "");
    try r.packer.start();
    r.settle();
    try r.fake.finish();

    try testing.expectEqual(@as(?model.EscalationReason, .packet_failed), (try r.gate(id)).escalated);
    try testing.expectEqual(@as(?Rig.Horos, null), try r.horos());
    // The home is made only for a packet that was written.
    try testing.expect(!r.t.exists(r.t.root, "home\\projects\\pleroma-aeons\\horos"));
    var found = false;
    for (try r.mail()) |m| {
        if (std.mem.find(u8, m, "(round 1): git diff: fatal: bad ? rev\nReview it yourself") != null) found = true;
    }
    try testing.expect(found);
}

/// Runs one real packet to the end, so the Familiar is reviewing and Horos exists; then removes
/// the packet folder, so a later write is seen.
fn packedAndCleared(r: *Rig) ![]const u8 {
    try r.t.tmp.dir.createDirPath(io, "repo");
    const repo = try r.t.path("repo");
    r.fake.calls = try r.t.withFp(repo, &.{
        try r.t.topCall(repo, repo),
        try r.t.diffCall(repo, ""),
        try r.t.changedCall(repo, ""),
        try r.t.untrackedCall(repo, ""),
    });
    const id = try r.submit("rev", "repo", null, "");
    try r.packer.start();
    r.settle();
    try testing.expectEqual(state_mod.ReviewStep.reviewing, (try r.gate(id)).review_step);
    try r.fake.finish();
    try r.t.tmp.dir.deleteTree(io, "data/shared/reviews");
    return id;
}

/// A write_packet for the Familiar through the packer's sink, as the Hub worker would run it.
fn inject(r: *Rig, id: []const u8, round: u32) void {
    const s = r.packer.sink();
    s.run(s.ctx, &r.ts.hub, .{ .write_packet = .{ .agent = id, .round = round, .cwd = "C:\\nowhere", .base = base, .verify = "late" } });
}

test "a stale write_packet is dropped: no packet, no packet_written" {
    var r: Rig = undefined;
    try r.init(true);
    defer r.deinit();
    const id = try packedAndCleared(&r);
    const before = try r.gate(id);
    const mail = (try r.mail()).len;

    // The Familiar is reviewing round 1 now: a job for round 1, for another round, or for a
    // Familiar that doesn't exist is stale. A FakeGit call here would fail finish().
    inject(&r, id, 1);
    inject(&r, id, 2);
    inject(&r, "sabaoth/nobody", 1);
    r.settle();

    try testing.expect(!r.t.exists(r.t.root, "data\\shared\\reviews"));
    const after = try r.gate(id);
    try testing.expectEqual(before.review_step, after.review_step);
    try testing.expectEqual(before.round, after.round);
    try testing.expectEqual(before.escalated, after.escalated);
    try testing.expectEqual(mail, (try r.mail()).len);
    try testing.expectEqual(@as(usize, 3), r.ts.mlog.count("is no longer being packed"));
    try testing.expectEqual(@as(usize, 0), r.ts.mlog.count("packet failed"));
    try r.fake.finish();
}

test "stop is safe twice, and a write_packet after it is dropped" {
    var r: Rig = undefined;
    try r.init(true);
    defer r.deinit();
    const id = try packedAndCleared(&r);
    const before = try r.gate(id);
    const mail = (try r.mail()).len;

    const dropped = r.ts.mlog.count("stopped; dropped");
    r.packer.stop();
    r.packer.stop();
    inject(&r, id, 1);
    r.packer.drain();
    r.ts.hub.drain();

    try testing.expect(!r.t.exists(r.t.root, "data\\shared\\reviews"));
    try testing.expectEqual(before.review_step, (try r.gate(id)).review_step);
    try testing.expectEqual(mail, (try r.mail()).len);
    try testing.expect(r.ts.mlog.count("stopped; dropped") > dropped);
    try testing.expectEqual(@as(usize, 0), r.ts.mlog.count("is no longer being packed"));
    try r.fake.finish();
}

/// The Rig's FakeGit, with the packer's stop raised as call number `after` (from 1, the fingerprint's five first) returns:
/// a stop that lands while that call runs.
const StopAfter = struct {
    fake: *FakeGit,
    packer: *review.ReviewPacker,
    after: usize,

    fn runner(s: *StopAfter) run.Runner {
        return .{ .ctx = s, .runFn = runErased };
    }

    fn runErased(
        ctx: ?*anyopaque,
        arena: Allocator,
        argv: []const []const u8,
        stdin: ?[]const u8,
        timeout_ms: u32,
    ) anyerror!run.Result {
        const s: *StopAfter = @ptrCast(@alignCast(ctx.?));
        const res = s.fake.runner().run(arena, argv, stdin, timeout_ms);
        if (s.fake.next == s.after) s.packer.requestStop();
        return res;
    }
};

/// Packs the Familiar's boot job with the stop raised as call number after returns, then joins
/// the worker. The job must end there: nothing submitted, its packet left for the next start.
fn stopAt(r: *Rig, after: usize) !void {
    var stopper: StopAfter = .{ .fake = &r.fake, .packer = &r.packer, .after = after };
    // Only the runner: the packer's own stop flag stays on its Git.
    r.packer.git.runner = stopper.runner();
    const id = try r.submit("rev", "repo", null, "");
    const mail = (try r.mail()).len;
    try r.packer.start();
    // drain returns once the stop is raised; stop joins the job in flight.
    r.packer.drain();
    r.packer.stop();
    r.ts.hub.drain();
    try r.fake.finish();

    const g = try r.gate(id);
    try testing.expectEqual(state_mod.ReviewStep.packing, g.review_step);
    try testing.expectEqual(@as(?model.EscalationReason, null), g.escalated);
    try testing.expectEqual(@as(?Rig.Horos, null), try r.horos());
    try testing.expectEqual(mail, (try r.mail()).len);
    try testing.expect(!r.t.exists(try r.packet("rev"), "review.md"));
    try testing.expectEqual(@as(usize, 1), r.ts.mlog.count("is written again at the next start"));
    try testing.expectEqual(@as(usize, 0), r.ts.mlog.count("packet failed"));
}

test "a stop in the untracked loop asks git for nothing more and submits nothing" {
    var r: Rig = undefined;
    try r.init(true);
    defer r.deinit();
    try r.t.put("repo/u1.txt", "u1\n");
    try r.t.put("repo/u2.txt", "u2\n");
    try r.t.put("repo/u3.txt", "u3\n");
    const repo = try r.t.path("repo");
    // The stop lands during u1.txt's diff: u2.txt's and u3.txt's never start.
    r.fake.calls = try r.t.withFp(repo, &.{
        try r.t.topCall(repo, repo),
        try r.t.diffCall(repo, ""),
        try r.t.changedCall(repo, ""),
        try r.t.untrackedCall(repo, "u1.txt\x00u2.txt\x00u3.txt\x00"),
        try r.t.newFileCall(repo, "u1.txt", "+u1\n"),
    });
    try stopAt(&r, 10);
}

test "a stop during the last git call copies no file" {
    var r: Rig = undefined;
    try r.init(true);
    defer r.deinit();
    try r.t.put("repo/a.txt", "a2\n");
    try r.t.put("repo/u1.txt", "u1\n");
    const repo = try r.t.path("repo");
    r.fake.calls = try r.t.withFp(repo, &.{
        try r.t.topCall(repo, repo),
        try r.t.diffCall(repo, "+a2\n"),
        try r.t.changedCall(repo, "a.txt\x00"),
        try r.t.untrackedCall(repo, "u1.txt\x00"),
        try r.t.newFileCall(repo, "u1.txt", "+u1\n"),
    });
    try stopAt(&r, 10);
    const dir = try r.packet("rev");
    try testing.expect(!r.t.exists(dir, "files\\a.txt"));
    try testing.expect(!r.t.exists(dir, "files\\u1.txt"));
}

// ---- the folder fingerprint and the author's folder ----------------------------------

/// What Git.fingerprint says about the fake's fpCalls on cwd: a second FakeGit with the same replies.
fn expectedFingerprint(r: *Rig, cwd: []const u8) ![]const u8 {
    var again: FakeGit = .{ .calls = try r.t.fpCalls(cwd) };
    var why: []const u8 = "";
    const fp = try fakeGit(&again).fingerprint(r.t.a(), cwd, &why);
    try again.finish();
    return fp;
}

/// One packet for a Familiar in <tmp>\repo, with the switch as given (null: the packer's default) and
/// the folder trusted or not. Gives its gate, and whether the review_queued line says author_dir.
fn grantRig(switch_on: ?bool, folder_trusted: bool, line_has_author_dir: *bool) !void {
    var r: Rig = undefined;
    try r.init(true);
    defer r.deinit();
    if (switch_on) |on| r.packer.grant_author_folder = on;
    try r.t.tmp.dir.createDirPath(io, "repo");
    const repo = try r.t.path("repo");
    if (folder_trusted) {
        const projects = try std.json.Stringify.valueAlloc(r.t.a(), try r.t.path("home\\projects"), .{});
        const folder = try std.json.Stringify.valueAlloc(r.t.a(), repo, .{});
        try r.t.put("home/.claude.json", try std.fmt.allocPrint(r.t.a(), "{{\"projects\":{{{s}:{{\"hasTrustDialogAccepted\":true}},{s}:{{\"hasTrustDialogAccepted\":true}}}}}}", .{ projects, folder }));
    }
    r.fake.calls = try r.t.withFp(repo, &.{
        try r.t.topCall(repo, repo),
        try r.t.diffCall(repo, ""),
        try r.t.changedCall(repo, ""),
        try r.t.untrackedCall(repo, ""),
    });
    const id = try r.submit("rev", "repo", null, "");
    try r.packer.start();
    r.settle();
    try r.fake.finish();

    const g = try r.gate(id);
    try testing.expectEqual(state_mod.ReviewStep.reviewing, g.review_step);
    try testing.expectEqualStrings(try expectedFingerprint(&r, repo), g.fingerprint orelse return error.NoFingerprint);
    line_has_author_dir.* = g.author_dir;
    var queued: usize = 0;
    for (r.ts.appender.lines.items) |l| {
        if (std.mem.find(u8, l, "\"review_queued\"") == null) continue;
        queued += 1;
        try testing.expect(std.mem.find(u8, l, "\"fingerprint\":\"") != null);
        try testing.expectEqual(g.author_dir, std.mem.find(u8, l, "\"author_dir\":true") != null);
        try testing.expect(std.mem.find(u8, l, "\"author_dir\":false") == null);
    }
    try testing.expectEqual(@as(usize, 1), queued);
}

test "the packer grants the folder only when the switch is on and Claude trusts it" {
    var granted = true;
    try grantRig(false, true, &granted);
    try testing.expect(!granted);
    try grantRig(true, true, &granted);
    try testing.expect(granted);
    try grantRig(true, false, &granted);
    try testing.expect(!granted);
    // The switch ships on (A3b Task 7): the packer's default grants a trusted folder, and only that.
    try testing.expect(review.default_grant_author_folder);
    try grantRig(null, true, &granted);
    try testing.expect(granted);
    try grantRig(null, false, &granted);
    try testing.expect(!granted);
}

test "a fingerprint that fails sends the review to the Archon" {
    var r: Rig = undefined;
    try r.init(true);
    defer r.deinit();
    try r.t.tmp.dir.createDirPath(io, "repo");
    const repo = try r.t.path("repo");
    const fp = try r.t.fpCalls(repo);
    // The packet is not packed for a folder that can't be fingerprinted: no pack call follows.
    r.fake.calls = try std.mem.concat(r.t.a(), FakeGit.Call, &.{
        fp[0..1],
        &.{try r.t.call(fp[1].argv, FakeGit.ok(128, "", "fatal: bad index\n"))},
    });
    const id = try r.submit("rev", "repo", null, "");
    try r.packer.start();
    r.settle();
    try r.fake.finish();

    const g = try r.gate(id);
    try testing.expectEqual(@as(?model.EscalationReason, .packet_failed), g.escalated);
    try testing.expect(g.fingerprint == null);
    try testing.expectEqual(@as(?Rig.Horos, null), try r.horos());
    // The home isn't made for a failed packet, and no packet is written.
    try testing.expect(!r.t.exists(r.t.root, "home\\projects\\pleroma-aeons\\horos"));
    try testing.expect(!r.t.exists(try r.packet("rev"), "review.md"));
    var found = false;
    for (try r.mail()) |m| {
        if (std.mem.find(u8, m, "fingerprint: git status: fatal: bad index") != null) found = true;
    }
    try testing.expect(found);
}

test "review.md names the author's folder when he gets it" {
    var t: Tmp = undefined;
    try t.init();
    defer t.deinit();
    var in = try fullInput(&t, "C:\\work\\app");
    const dir = "C:\\packet";
    in.author_dir = true;
    const md = try review.reviewMd(t.a(), in, dir, &.{});
    var lines = std.mem.splitScalar(u8, md, '\n');
    try testing.expectEqualStrings("# Review: Sabaoth's fix-auth, round 2", lines.next().?);
    try testing.expectEqualStrings("", lines.next().?);
    try testing.expectEqualStrings("fix-auth is a Familiar of Sabaoth, working in C:\\work\\app. You may read that folder too, but never change anything in it: Pleroma checks it before and after your review. If you can't open it, the packet below is enough.", lines.next().?);
    try testing.expectEqualStrings("", lines.next().?);
    for (0..5) |_| _ = lines.next().?;
    try testing.expectEqualStrings("- The earlier rounds: C:\\packet\\history.md", lines.next().?);
    try testing.expectEqualStrings("- The author's folder, to read only: C:\\work\\app", lines.next().?);
    try testing.expectEqualStrings("", lines.next().?);
    try testing.expect(std.mem.startsWith(u8, lines.next().?, "Review it against the brief"));

    // Without the grant the text is the old one: no folder line, and he can't open the folder.
    in.author_dir = false;
    const plain = try review.reviewMd(t.a(), in, dir, &.{});
    try testing.expect(std.mem.find(u8, plain, "You can't open that folder: everything you need is in C:\\packet.") != null);
    try testing.expect(std.mem.find(u8, plain, "author's folder") == null);
}

test "the fingerprint is taken before the packet, so a change while packing sets the review aside" {
    var r: Rig = undefined;
    try r.init(true);
    defer r.deinit();
    try r.t.tmp.dir.createDirPath(io, "repo");
    const repo = try r.t.path("repo");
    // The tracked diff changes between the fingerprint's diff call ("the patch") and the packet's.
    r.fake.calls = try r.t.withFp(repo, &.{
        try r.t.topCall(repo, repo),
        try r.t.diffCall(repo, "newer patch\n"),
        try r.t.changedCall(repo, ""),
        try r.t.untrackedCall(repo, ""),
    });
    const id = try r.submit("rev", "repo", null, "");
    try r.packer.start();
    r.settle();
    try r.fake.finish();

    const g = try r.gate(id);
    try testing.expectEqual(state_mod.ReviewStep.reviewing, g.review_step);
    // The stored fingerprint is the older folder's, never the newer one the packet holds.
    try testing.expectEqualStrings(try expectedFingerprint(&r, repo), g.fingerprint orelse return error.NoFingerprint);
    var newer: FakeGit = .{ .calls = try r.t.fpCallsPatch(repo, "newer patch\n") };
    var why: []const u8 = "";
    const newer_fp = try fakeGit(&newer).fingerprint(r.t.a(), repo, &why);
    try testing.expect(!std.mem.eql(u8, newer_fp, g.fingerprint.?));
    try testing.expect(std.mem.find(u8, try r.t.readIn(try r.packet("rev"), "diff.patch"), "newer patch") != null);
}

test "a stop during the fingerprint submits nothing" {
    var r: Rig = undefined;
    try r.init(true);
    defer r.deinit();
    try r.t.tmp.dir.createDirPath(io, "repo");
    const repo = try r.t.path("repo");
    const fp = try r.t.fpCalls(repo);
    // The stop lands while the fingerprint's diff runs (call 3): its ls-files never starts, nor does the pack.
    r.fake.calls = fp[0..3];
    var stopper: StopAfter = .{ .fake = &r.fake, .packer = &r.packer, .after = 3 };
    r.packer.git.runner = stopper.runner();
    const id = try r.submit("rev", "repo", null, "");
    const mail = (try r.mail()).len;
    try r.packer.start();
    r.packer.drain();
    r.packer.stop();
    r.ts.hub.drain();
    try r.fake.finish();

    const g = try r.gate(id);
    try testing.expectEqual(state_mod.ReviewStep.packing, g.review_step);
    try testing.expectEqual(@as(?model.EscalationReason, null), g.escalated);
    try testing.expect(g.fingerprint == null);
    try testing.expectEqual(@as(?Rig.Horos, null), try r.horos());
    try testing.expectEqual(mail, (try r.mail()).len);
    for (try r.mail()) |m| try testing.expect(std.mem.find(u8, m, "fingerprint") == null);
    for (r.ts.appender.lines.items) |l| try testing.expect(std.mem.find(u8, l, "review_queued") == null);
    try testing.expectEqual(@as(usize, 1), r.ts.mlog.count("is written again at the next start"));
    try testing.expectEqual(@as(usize, 0), r.ts.mlog.count("packet failed"));
}
