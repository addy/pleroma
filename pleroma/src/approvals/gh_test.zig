const std = @import("std");
const testing = std.testing;
const gh = @import("gh.zig");
const model = @import("../core/model.zig");

fn fixture(arena: std.mem.Allocator, name: []const u8) !gh.Snapshot {
    const path = try std.fmt.allocPrint(arena, "test/fixtures/approvals/{s}", .{name});
    const bytes = try std.Io.Dir.cwd().readFileAlloc(testing.io, path, arena, .limited(1 << 20));
    return gh.parseSnapshot(arena, bytes);
}

fn expectArgv(want: []const []const u8, got: []const []const u8) !void {
    try testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try testing.expectEqualStrings(w, g);
}

const all = [_]model.Condition{ .ci, .reviewed, .mergeable };

test "parseSnapshot reads a ready PR" {
    var arena_s = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_s.deinit();
    const s = try fixture(arena_s.allocator(), "pr_ready.json");
    try testing.expect(s.state == .open);
    try testing.expectEqualStrings("a1b2c3d4e5f60718293a4b5c6d7e8f9012345678", s.head);
    try testing.expectEqualStrings("Add widget cache", s.title);
    try testing.expectEqual(@as(u64, 120), s.additions);
    try testing.expectEqual(@as(u64, 14), s.deletions);
    try testing.expectEqual(@as(u32, 4), s.checks_total);
    try testing.expectEqual(@as(u32, 0), s.checks_pending);
    try testing.expectEqual(@as(u32, 0), s.checks_failed);
    try testing.expectEqualStrings("APPROVED", s.review_decision);
    try testing.expectEqual(@as(u32, 1), s.approvals);
    try testing.expectEqual(@as(u32, 0), s.changes_requested);
    try testing.expect(s.mergeable == .yes);
    try testing.expectEqualStrings("CLEAN", s.merge_state);
}

test "parseSnapshot counts pending and failed checks" {
    var arena_s = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_s.deinit();
    const p = try fixture(arena_s.allocator(), "pr_pending.json");
    try testing.expectEqual(@as(u32, 3), p.checks_total);
    try testing.expectEqual(@as(u32, 2), p.checks_pending);
    try testing.expectEqual(@as(u32, 0), p.checks_failed);
    try testing.expect(p.mergeable == .unknown);
    const f = try fixture(arena_s.allocator(), "pr_failed.json");
    try testing.expectEqual(@as(u32, 3), f.checks_failed);
    try testing.expectEqual(@as(u32, 0), f.checks_pending);
    try testing.expectEqual(@as(u32, 1), f.changes_requested);
    try testing.expectEqual(@as(u32, 0), f.approvals);
    try testing.expect(f.mergeable == .no);
    const m = try fixture(arena_s.allocator(), "pr_merged.json");
    try testing.expect(m.state == .merged);
    try testing.expectEqual(@as(u32, 0), m.checks_total);
}

test "parseSnapshot rejects what isn't a JSON object" {
    var arena_s = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_s.deinit();
    try testing.expectError(error.BadSnapshot, gh.parseSnapshot(arena_s.allocator(), "[]"));
    try testing.expect(std.meta.isError(gh.parseSnapshot(arena_s.allocator(), "not json")));
}

test "snapshotArgv asks gh for the snapshot fields" {
    var arena_s = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_s.deinit();
    const argv = try gh.snapshotArgv(arena_s.allocator(), "gh", "acme/widgets", 7);
    try expectArgv(&.{ "gh", "pr", "view", "7", "-R", "acme/widgets", "--json", "state,headRefOid,title,additions,deletions,statusCheckRollup,reviewDecision,latestReviews,mergeable,mergeStateStatus,baseRefName" }, argv);
}

test "evaluate: a ready PR meets every condition" {
    var arena_s = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_s.deinit();
    const a = arena_s.allocator();
    const e = try gh.evaluate(a, try fixture(a, "pr_ready.json"), &all, &.{});
    try testing.expect(e.met);
    try testing.expectEqual(@as(usize, 0), e.unmet.len);
    try testing.expect(!e.ci_failed);
}

test "evaluate: no checks leaves ci unmet, and no conditions are always met" {
    var arena_s = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_s.deinit();
    const a = arena_s.allocator();
    const s = try fixture(a, "pr_merged.json");
    const e = try gh.evaluate(a, s, &.{.ci}, &.{});
    try testing.expect(!e.met);
    try testing.expectEqualSlices(model.Condition, &.{.ci}, e.unmet);
    try testing.expect(!e.ci_failed);
    const none = try gh.evaluate(a, s, &.{}, &.{});
    try testing.expect(none.met);
}

test "evaluate: a pending check leaves ci unmet without ci_failed; unknown mergeable is unmet" {
    var arena_s = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_s.deinit();
    const a = arena_s.allocator();
    const e = try gh.evaluate(a, try fixture(a, "pr_pending.json"), &all, &.{});
    try testing.expect(!e.met);
    try testing.expectEqualSlices(model.Condition, &.{ .ci, .reviewed, .mergeable }, e.unmet);
    try testing.expect(!e.ci_failed);
}

test "evaluate: a failed check leaves ci unmet and sets ci_failed" {
    var arena_s = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_s.deinit();
    const a = arena_s.allocator();
    const e = try gh.evaluate(a, try fixture(a, "pr_failed.json"), &all, &.{});
    try testing.expect(!e.met);
    try testing.expect(e.ci_failed);
    try testing.expectEqualSlices(model.Condition, &.{ .ci, .reviewed, .mergeable }, e.unmet);
}

test "evaluate: an empty decision with an approval and no change requests counts as reviewed" {
    var arena_s = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_s.deinit();
    const a = arena_s.allocator();
    var s = try fixture(a, "pr_noreviewdecision.json");
    try testing.expectEqualStrings("", s.review_decision);
    try testing.expect((try gh.evaluate(a, s, &.{.reviewed}, &.{})).met);
    s.changes_requested = 1;
    try testing.expect(!(try gh.evaluate(a, s, &.{.reviewed}, &.{})).met);
    s.changes_requested = 0;
    s.approvals = 0;
    try testing.expect(!(try gh.evaluate(a, s, &.{.reviewed}, &.{})).met);
    s.review_decision = "REVIEW_REQUIRED";
    s.approvals = 1;
    try testing.expect(!(try gh.evaluate(a, s, &.{.reviewed}, &.{})).met);
}

test "runArgv per kind" {
    var arena_s = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_s.deinit();
    const a = arena_s.allocator();
    const head = "abc1234";
    try expectArgv(&.{ "gh", "pr", "merge", "12", "-R", "acme/widgets", "--squash", "--match-head-commit", head }, try gh.runArgv(a, "gh", "git", "/m", .{ .merge = .{ .repo = "acme/widgets", .pr = 12, .method = .squash } }, head, null));
    try expectArgv(&.{ "gh", "pr", "merge", "12", "-R", "acme/widgets", "--merge", "--match-head-commit", head }, try gh.runArgv(a, "gh", "git", "/m", .{ .merge = .{ .repo = "acme/widgets", .pr = 12, .method = .merge } }, head, null));
    try expectArgv(&.{ "gh", "pr", "merge", "12", "-R", "acme/widgets", "--rebase", "--match-head-commit", head }, try gh.runArgv(a, "gh", "git", "/m", .{ .merge = .{ .repo = "acme/widgets", .pr = 12, .method = .rebase } }, head, null));
    try testing.expectError(error.MissingHead, gh.runArgv(a, "gh", "git", "/m", .{ .merge = .{ .repo = "acme/widgets", .pr = 12, .method = .squash } }, null, null));

    try expectArgv(&.{ "gh", "api", "repos/acme/widgets/issues/5/comments", "-F", "body=@/t/b.txt" }, try gh.runArgv(a, "gh", "git", "/m", .{ .comment = .{ .repo = "acme/widgets", .number = 5, .body = "hi" } }, null, "/t/b.txt"));
    try expectArgv(&.{ "gh", "api", "repos/acme/widgets/pulls/5/comments/99/replies", "-F", "body=@/t/b.txt" }, try gh.runArgv(a, "gh", "git", "/m", .{ .comment = .{ .repo = "acme/widgets", .number = 5, .body = "hi", .reply_to = 99 } }, null, "/t/b.txt"));
    try testing.expectError(error.MissingBodyFile, gh.runArgv(a, "gh", "git", "/m", .{ .comment = .{ .repo = "acme/widgets", .number = 5, .body = "hi" } }, null, null));

    try expectArgv(&.{ "gh", "pr", "review", "3", "-R", "acme/widgets", "--approve", "--body-file", "/t/b.txt" }, try gh.runArgv(a, "gh", "git", "/m", .{ .review = .{ .repo = "acme/widgets", .pr = 3, .event = .approve, .body = "" } }, null, "/t/b.txt"));
    try expectArgv(&.{ "gh", "pr", "review", "3", "-R", "acme/widgets", "--request-changes", "--body-file", "/t/b.txt" }, try gh.runArgv(a, "gh", "git", "/m", .{ .review = .{ .repo = "acme/widgets", .pr = 3, .event = .request_changes, .body = "x" } }, null, "/t/b.txt"));
    try expectArgv(&.{ "gh", "pr", "review", "3", "-R", "acme/widgets", "--comment", "--body-file", "/t/b.txt" }, try gh.runArgv(a, "gh", "git", "/m", .{ .review = .{ .repo = "acme/widgets", .pr = 3, .event = .comment, .body = "x" } }, null, "/t/b.txt"));

    // A push or a tag goes to the url preflight stored: never to a remote by name.
    try testing.expectError(error.MissingUrl, gh.runArgv(a, "gh", "git", "/m", .{ .push = .{ .cwd = "/w/repo", .branch = "feat" } }, "abc1234", null));
    try testing.expectError(error.MissingHead, gh.runArgv(a, "gh", "git", "/m", .{ .push = .{ .cwd = "/w/repo", .branch = "feat" } }, null, null));

    try expectArgv(&.{ "gh", "release", "create", "v1.0", "-R", "acme/widgets", "--target", "main", "--title", "One", "--notes-file", "/t/n.md" }, try gh.runArgv(a, "gh", "git", "/m", .{ .release = .{ .repo = "acme/widgets", .tag = "v1.0", .target = "main", .title = "One", .notes = "n" } }, null, "/t/n.md"));
    try expectArgv(&.{ "gh", "release", "create", "v1.0", "-R", "acme/widgets", "--target", "main", "--title", "One", "--notes-file", "/t/n.md", "--draft", "--prerelease" }, try gh.runArgv(a, "gh", "git", "/m", .{ .release = .{ .repo = "acme/widgets", .tag = "v1.0", .target = "main", .title = "One", .notes = "n", .draft = true, .prerelease = true } }, null, "/t/n.md"));

    try testing.expectError(error.MissingUrl, gh.runArgv(a, "gh", "git", "/m", .{ .tag = .{ .cwd = "/w/repo", .tag = "v1.0" } }, null, null));

    try expectArgv(&.{ "gh", "api", "-X", "POST", "repos/acme/widgets/labels", "-f", "name=bug", "-f", "color=ff0000" }, try gh.runArgv(a, "gh", "git", "/m", .{ .api = .{ .repo = "acme/widgets", .method = "POST", .path = "repos/acme/widgets/labels", .fields = &.{ .{ .key = "name", .value = "bug" }, .{ .key = "color", .value = "ff0000" } } } }, null, null));
    try expectArgv(&.{ "gh", "api", "-X", "DELETE", "repos/acme/widgets/git/refs/heads/old" }, try gh.runArgv(a, "gh", "git", "/m", .{ .api = .{ .repo = "acme/widgets", .method = "DELETE", .path = "repos/acme/widgets/git/refs/heads/old" } }, null, null));
}

test "repoFromRemote" {
    try testing.expectEqualStrings("acme/widgets", gh.repoFromRemote("git@github.com:acme/widgets.git").?);
    try testing.expectEqualStrings("acme/widgets", gh.repoFromRemote("https://github.com/acme/widgets").?);
    try testing.expectEqualStrings("acme/widgets", gh.repoFromRemote("https://github.com/acme/widgets/").?);
    try testing.expectEqualStrings("acme/widgets", gh.repoFromRemote("ssh://git@github.com/acme/widgets.git").?);
    try testing.expectEqualStrings("me/scratch", gh.repoFromRemote("https://github.com/me/scratch.git\n").?);
    try testing.expect(gh.repoFromRemote("git@gitlab.com:acme/widgets.git") == null);
    try testing.expect(gh.repoFromRemote("https://example.com/github.com/acme/widgets") == null);
    try testing.expect(gh.repoFromRemote("https://github.com/acme") == null);
    try testing.expect(gh.repoFromRemote("https://github.com/acme/widgets/extra") == null);
    try testing.expect(gh.repoFromRemote("") == null);
}

test "actionJson and parseAction round-trip every kind" {
    var arena_s = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_s.deinit();
    const a = arena_s.allocator();
    const actions = [_]gh.Action{
        .{ .merge = .{ .repo = "acme/widgets", .pr = 12, .method = .rebase } },
        .{ .comment = .{ .repo = "acme/widgets", .number = 5, .body = "héllo \"wörld\" ✓ 日本語\n", .reply_to = 99 } },
        .{ .review = .{ .repo = "acme/widgets", .pr = 3, .event = .request_changes, .body = "no\n" } },
        .{ .push = .{ .cwd = "C:\\w\\repo", .branch = "feat", .sha = "abc", .lease = "def" } },
        .{ .release = .{ .repo = "me/scratch", .tag = "v1", .target = "main", .title = "T", .notes = "- a\n- b\n", .draft = true } },
        .{ .tag = .{ .cwd = "/w/repo", .tag = "v1" } },
        .{ .api = .{ .repo = "acme/widgets", .method = "POST", .path = "repos/acme/widgets/labels", .fields = &.{.{ .key = "name", .value = "bug" }} } },
    };
    for (actions) |act| {
        const json = try gh.actionJson(a, act);
        const back = try gh.parseAction(a, json);
        try testing.expectEqualStrings(json, try gh.actionJson(a, back));
        try testing.expect(std.meta.activeTag(back) == std.meta.activeTag(act));
    }
    const back = try gh.parseAction(a, try gh.actionJson(a, actions[1]));
    try testing.expectEqualStrings("héllo \"wörld\" ✓ 日本語\n", back.comment.body);
    try testing.expectEqual(@as(?u64, 99), back.comment.reply_to);
}

test "parseAction fills defaults and rejects a bad kind" {
    var arena_s = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_s.deinit();
    const a = arena_s.allocator();
    const p = try gh.parseAction(a, "{\"kind\":\"push\",\"cwd\":\"/w\",\"branch\":\"b\"}");
    try testing.expectEqualStrings("origin", p.push.remote);
    try testing.expect(p.push.sha == null);
    try testing.expectError(error.BadAction, gh.parseAction(a, "{\"kind\":\"nuke\"}"));
    try testing.expectError(error.BadAction, gh.parseAction(a, "{}"));
    try testing.expect(std.meta.isError(gh.parseAction(a, "{\"kind\":\"merge\",\"repo\":\"x\"}")));
}

test "summaryLine and displayText" {
    var arena_s = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_s.deinit();
    const a = arena_s.allocator();
    const snap = try fixture(a, "pr_ready.json");
    const act: gh.Action = .{ .merge = .{ .repo = "acme/widgets", .pr = 12, .method = .squash } };
    const line = try gh.summaryLine(a, act, snap, "work-login");
    try testing.expect(std.mem.indexOf(u8, line, "squash acme/widgets#12") != null);
    try testing.expect(std.mem.indexOf(u8, line, "Add widget cache") != null);
    try testing.expect(std.mem.indexOf(u8, line, "@work-login") != null);
    try testing.expect(std.mem.indexOfScalar(u8, line, '\n') == null);
    const bare = try gh.summaryLine(a, act, null, null);
    try testing.expectEqualStrings("squash acme/widgets#12", bare);

    const c: gh.Action = .{ .comment = .{ .repo = "acme/widgets", .number = 5, .body = "line one\n\nline  two\n" } };
    const text = try gh.displayText(a, c, null, null);
    try testing.expect(std.mem.endsWith(u8, text, "\nline one\n\nline  two\n"));
    try testing.expect(std.mem.indexOfScalar(u8, text, '\n').? == (try gh.summaryLine(a, c, null, null)).len);
}

test "runArgv refuses values that would be read as flags or redirect the call" {
    var arena_s = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_s.deinit();
    const a = arena_s.allocator();
    const bad = [_]gh.Action{
        .{ .push = .{ .cwd = "/w", .remote = "--receive-pack=calc", .branch = "feat", .sha = "abc1234" } },
        .{ .push = .{ .cwd = "/w", .remote = "--upload-pack=calc", .branch = "feat", .sha = "abc1234" } },
        .{ .push = .{ .cwd = "/w", .branch = "-x", .sha = "abc1234" } },
        .{ .push = .{ .cwd = "/w", .branch = "a..b", .sha = "abc1234" } },
        .{ .push = .{ .cwd = "/w", .branch = "a b", .sha = "abc1234" } },
        .{ .push = .{ .cwd = "/w", .branch = "x.lock", .sha = "abc1234" } },
        .{ .push = .{ .cwd = "/w", .branch = "feat", .sha = "--force" } },
        .{ .push = .{ .cwd = "/w", .branch = "feat", .sha = "abc1234", .lease = "zzzzzzz" } },
        .{ .tag = .{ .cwd = "/w", .tag = "-x" } },
        .{ .tag = .{ .cwd = "/w", .remote = "--receive-pack=calc", .tag = "v1" } },
        .{ .release = .{ .repo = "acme/widgets", .tag = "-x", .target = "main", .title = "T", .notes = "n" } },
        .{ .merge = .{ .repo = "acme/../x", .pr = 1, .method = .merge } },
        .{ .merge = .{ .repo = "-acme/widgets", .pr = 1, .method = .merge } },
        .{ .comment = .{ .repo = "acme/widgets/extra", .number = 1, .body = "x" } },
        .{ .review = .{ .repo = "acme", .pr = 1, .event = .comment, .body = "x" } },
        .{ .api = .{ .repo = "acme/widgets", .method = "GET", .path = "repos/acme/../x" } },
        .{ .api = .{ .repo = "acme/widgets", .method = "GET", .path = "/user" } },
        .{ .api = .{ .repo = "acme/widgets", .method = "GET", .path = "-X" } },
        .{ .api = .{ .repo = "acme/widgets", .method = "TRACE", .path = "repos/acme/widgets" } },
        .{ .api = .{ .repo = "acme/widgets", .method = "GET", .path = "repos/a b" } },
        .{ .api = .{ .repo = "acme/widgets", .method = "POST", .path = "x", .fields = &.{.{ .key = "-f", .value = "v" }} } },
    };
    for (bad) |act| {
        try testing.expectError(error.BadArg, gh.validateAction(act));
        try testing.expectError(error.BadArg, gh.runArgv(a, "gh", "git", "/m", act, "abc1234", "/t/b.txt"));
    }
    try gh.validateAction(.{ .api = .{ .repo = "me/scratch", .method = "PATCH", .path = "repos/me/scratch/issues/1", .fields = &.{.{ .key = "labels[]", .value = "x" }} } });
}

test "parseSnapshot requires a state and a head" {
    var arena_s = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_s.deinit();
    const a = arena_s.allocator();
    try testing.expectError(error.BadSnapshot, gh.parseSnapshot(a, "{\"headRefOid\":\"abc\"}"));
    try testing.expectError(error.BadSnapshot, gh.parseSnapshot(a, "{\"state\":\"OPEN\"}"));
    try testing.expectError(error.BadSnapshot, gh.parseSnapshot(a, "{\"state\":\"\",\"headRefOid\":\"abc\"}"));
    try testing.expectError(error.BadSnapshot, gh.parseSnapshot(a, "{\"state\":\"OPEN\",\"headRefOid\":\"\"}"));
}

test "a push or a tag goes from Pleroma's mirror to its url, after --" {
    var arena_s = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_s.deinit();
    const a = arena_s.allocator();
    try expectArgv(&.{ "git", "--git-dir=/m", "push", "--no-follow-tags", "--", "git@github.com:acme/widgets.git", "abc1234:refs/heads/feat" }, try gh.runArgv(a, "gh", "git", "/m", .{ .push = .{ .cwd = "/w/repo", .branch = "feat", .url = "git@github.com:acme/widgets.git" } }, "abc1234", null));
    try expectArgv(&.{ "git", "--git-dir=/m", "push", "--no-follow-tags", "--force-with-lease=refs/heads/feat:0a0a0a0", "--", "https://github.com/acme/widgets", "def4567:refs/heads/feat" }, try gh.runArgv(a, "gh", "git", "/m", .{ .push = .{ .cwd = "/w/repo", .remote = "up", .branch = "feat", .sha = "def4567", .lease = "0a0a0a0", .url = "https://github.com/acme/widgets" } }, null, null));
    try expectArgv(&.{ "git", "--git-dir=/m", "push", "--no-follow-tags", "--", "https://github.com/acme/widgets", "refs/tags/v1.0" }, try gh.runArgv(a, "gh", "git", "/m", .{ .tag = .{ .cwd = "/w/repo", .tag = "v1.0", .url = "https://github.com/acme/widgets" } }, null, null));
    try testing.expectError(error.MissingMirror, gh.runArgv(a, "gh", "git", null, .{ .tag = .{ .cwd = "/w/repo", .tag = "v1.0", .url = "https://github.com/acme/widgets" } }, null, null));

    // The commit, into a ref of its own, or the tag comes into the mirror first, from the
    // agent repo's git dir, and no other tag with it.
    try expectArgv(&.{ "git", "--git-dir=/m", "fetch", "--no-tags", "--no-write-fetch-head", "/w/repo/.git", "+def4567:refs/pleroma/push/41" }, (try gh.fetchArgv(a, "git", "/m", "/w/repo/.git", .{ .push = .{ .cwd = "/w/repo/sub", .branch = "feat", .sha = "def4567" } }, "abc1234", 41)).?);
    try expectArgv(&.{ "git", "--git-dir=/m", "fetch", "--no-tags", "--no-write-fetch-head", "/w/repo/.git", "+abc1234:refs/pleroma/push/41" }, (try gh.fetchArgv(a, "git", "/m", "/w/repo/.git", .{ .push = .{ .cwd = "/w/repo", .branch = "feat" } }, "abc1234", 41)).?);
    try expectArgv(&.{ "git", "--git-dir=/m", "fetch", "--no-tags", "--no-write-fetch-head", "/w/repo/.git/worktrees/wt", "+refs/tags/v1.0:refs/tags/v1.0" }, (try gh.fetchArgv(a, "git", "/m", "/w/repo/.git/worktrees/wt", .{ .tag = .{ .cwd = "/w/wt", .tag = "v1.0" } }, null, 41)).?);
    try testing.expectError(error.BadArg, gh.fetchArgv(a, "git", "/m", "-repo", .{ .push = .{ .cwd = "/w/repo", .branch = "feat", .sha = "def4567" } }, null, 41));
    try testing.expectError(error.BadArg, gh.fetchArgv(a, "git", "/m", "repo/.git", .{ .tag = .{ .cwd = "/w/repo", .tag = "v1.0" } }, null, 41));
    try testing.expect((try gh.fetchArgv(a, "git", "/m", "/w/repo/.git", .{ .merge = .{ .repo = "acme/widgets", .pr = 1, .method = .squash } }, "abc1234", 41)) == null);

    // A summary names the repo the push lands in, not the remote.
    try testing.expectEqualStrings("push def4567 to feat on acme/widgets (force with lease)", try gh.summaryLine(a, .{ .push = .{ .cwd = "/w/repo", .remote = "up", .branch = "feat", .sha = "def4567", .lease = "0a0a0a0", .url = "https://github.com/acme/widgets" } }, null, null));
    try testing.expectEqualStrings("push tag v1.0 to acme/widgets", try gh.summaryLine(a, .{ .tag = .{ .cwd = "/w/repo", .tag = "v1.0", .url = "git@github.com:acme/widgets.git" } }, null, null));
    try testing.expectEqualStrings("push tag v1.0 to /srv/git/widgets.git", try gh.summaryLine(a, .{ .tag = .{ .cwd = "/w/repo", .tag = "v1.0", .url = "/srv/git/widgets.git" } }, null, null));
    for ([_][]const u8{ "--upload-pack=calc", "-x", "", "git@github.com:acme/widgets.git --mirror", "a\tb", "a\nb", "a\x7fb" }) |url| {
        try testing.expectError(error.BadArg, gh.validateAction(.{ .push = .{ .cwd = "/w", .branch = "feat", .sha = "abc1234", .url = url } }));
        try testing.expectError(error.BadArg, gh.validateAction(.{ .tag = .{ .cwd = "/w", .tag = "v1", .url = url } }));
    }
}

test "summaryLine leaves out the checks, which go stale" {
    var arena_s = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_s.deinit();
    const a = arena_s.allocator();
    const snap = try fixture(a, "pr_ready.json");
    const act: gh.Action = .{ .merge = .{ .repo = "acme/widgets", .pr = 12, .method = .squash } };
    const want = try std.fmt.allocPrint(a, "squash acme/widgets#12 \"{s}\" (+{d}/-{d}) as @work-login", .{ snap.title, snap.additions, snap.deletions });
    try testing.expectEqualStrings(want, try gh.summaryLine(a, act, snap, "work-login"));
    const review: gh.Action = .{ .review = .{ .repo = "acme/widgets", .pr = 12, .event = .approve, .body = "ok" } };
    try testing.expect(std.mem.indexOf(u8, try gh.summaryLine(a, review, snap, null), "check") == null);
}

test "an API call's summary names the repo its path writes to, or the GitHub API" {
    var arena_s = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_s.deinit();
    const a = arena_s.allocator();
    const one = [_]gh.Field{.{ .key = "name", .value = "bug" }};
    try testing.expectEqualStrings("gh api POST repos/acme/widgets/labels on acme/widgets with 1 field as @work-login", try gh.summaryLine(a, .{ .api = .{ .repo = "me/scratch", .method = "POST", .path = "repos/acme/widgets/labels", .fields = &one } }, null, "work-login"));
    try testing.expectEqualStrings("gh api POST graphql on the GitHub API with 1 field", try gh.summaryLine(a, .{ .api = .{ .repo = "me/scratch", .method = "POST", .path = "graphql", .fields = &one } }, null, null));
}

test "apiPathRepo" {
    for ([_][]const u8{ "repos/acme/widgets", "repos/acme/widgets/labels", "repos/acme/widgets/issues/1/comments" }) |p| {
        try testing.expectEqualStrings("acme/widgets", gh.apiPathRepo(p).?);
    }
    for ([_][]const u8{ "graphql", "user/repos", "orgs/acme/repos", "repos/acme", "repos/acme/", "Repos/acme/widgets/labels", "repositories/123/labels" }) |p| {
        try testing.expectEqual(@as(?[]const u8, null), gh.apiPathRepo(p));
    }
}

fn prWith(a: std.mem.Allocator, mergeable: []const u8, merge_state: []const u8, checks: []const u8) !gh.Snapshot {
    const json = try std.fmt.allocPrint(a, "{{\"state\":\"OPEN\",\"headRefOid\":\"abc1234\",\"title\":\"t\",\"additions\":1,\"deletions\":1,\"statusCheckRollup\":{s},\"reviewDecision\":\"APPROVED\",\"latestReviews\":[],\"mergeable\":\"{s}\",\"mergeStateStatus\":\"{s}\"}}", .{ checks, mergeable, merge_state });
    return gh.parseSnapshot(a, json);
}

const green_check = "{\"__typename\":\"CheckRun\",\"name\":\"build\",\"status\":\"COMPLETED\",\"conclusion\":\"SUCCESS\"}";
const preview_failing = "{\"__typename\":\"CheckRun\",\"name\":\"preview-deploy\",\"status\":\"COMPLETED\",\"conclusion\":\"FAILURE\"}";
const preview_status = "{\"__typename\":\"StatusContext\",\"context\":\"Preview-Env\",\"state\":\"FAILURE\"}";

test "evaluate: mergeable needs MERGEABLE and a merge state GitHub allows" {
    var arena_s = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_s.deinit();
    const a = arena_s.allocator();
    const met = [_][]const u8{ "CLEAN", "HAS_HOOKS", "UNSTABLE" };
    for (met) |ms| try testing.expect((try gh.evaluate(a, try prWith(a, "MERGEABLE", ms, "[]"), &.{.mergeable}, &.{})).met);
    const unmet = [_][]const u8{ "BEHIND", "BLOCKED", "DIRTY", "DRAFT", "UNKNOWN", "", "SOMETHING_NEW" };
    for (unmet) |ms| try testing.expect(!(try gh.evaluate(a, try prWith(a, "MERGEABLE", ms, "[]"), &.{.mergeable}, &.{})).met);
    // A clean state doesn't help a PR GitHub calls conflicting or hasn't judged.
    try testing.expect(!(try gh.evaluate(a, try prWith(a, "CONFLICTING", "CLEAN", "[]"), &.{.mergeable}, &.{})).met);
    try testing.expect(!(try gh.evaluate(a, try prWith(a, "UNKNOWN", "CLEAN", "[]"), &.{.mergeable}, &.{})).met);
}

test "evaluate: ignored checks are left out of the ci count" {
    var arena_s = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_s.deinit();
    const a = arena_s.allocator();
    const s = try prWith(a, "MERGEABLE", "UNSTABLE", "[" ++ green_check ++ "," ++ preview_failing ++ "]");
    const plain = try gh.evaluate(a, s, &.{.ci}, &.{});
    try testing.expect(!plain.met);
    try testing.expect(plain.ci_failed);
    const ignored = try gh.evaluate(a, s, &.{.ci}, &.{"preview-*"});
    try testing.expect(ignored.met);
    try testing.expect(!ignored.ci_failed);
    // Exact names match too, and a name that isn't there changes nothing.
    try testing.expect((try gh.evaluate(a, s, &.{.ci}, &.{"PREVIEW-DEPLOY"})).met);
    try testing.expect(!(try gh.evaluate(a, s, &.{.ci}, &.{"preview"})).met);
    // A status context is matched on its context.
    const t = try prWith(a, "MERGEABLE", "UNSTABLE", "[" ++ green_check ++ "," ++ preview_status ++ "]");
    try testing.expect((try gh.evaluate(a, t, &.{.ci}, &.{"preview-*"})).met);
}

test "evaluate: a PR whose every check is ignored has no ci to speak of" {
    var arena_s = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_s.deinit();
    const a = arena_s.allocator();
    const s = try prWith(a, "MERGEABLE", "CLEAN", "[" ++ preview_failing ++ "]");
    const e = try gh.evaluate(a, s, &.{.ci}, &.{"*"});
    try testing.expect(!e.met);
    try testing.expect(!e.ci_failed);
}

// ---- final review fixes (core) --------------------------------------------------

test "parseSnapshot reads the PR's base, and the snapshot asks gh for it" {
    var arena_s = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_s.deinit();
    const a = arena_s.allocator();
    const s = try gh.parseSnapshot(a, "{\"state\":\"OPEN\",\"headRefOid\":\"abc1234\",\"baseRefName\":\"release/1.x\"}");
    try testing.expectEqualStrings("release/1.x", s.base);
    const none = try gh.parseSnapshot(a, "{\"state\":\"OPEN\",\"headRefOid\":\"abc1234\"}");
    try testing.expectEqualStrings("", none.base);
    const argv = try gh.snapshotArgv(a, "gh", "acme/widgets", 12);
    try testing.expect(std.mem.indexOf(u8, argv[argv.len - 1], "baseRefName") != null);
}

test "a merge's summary names the base it merges into" {
    var arena_s = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_s.deinit();
    const a = arena_s.allocator();
    const act: gh.Action = .{ .merge = .{ .repo = "acme/widgets", .pr = 12, .method = .squash, .base = "main" } };
    try testing.expectEqualStrings("squash acme/widgets#12 into main", try gh.summaryLine(a, act, null, null));
    const text = try gh.displayText(a, act, null, "work-login");
    try testing.expect(std.mem.startsWith(u8, text, "squash acme/widgets#12 into main as @work-login\n"));
    // An older request, with no base, reads as before.
    try testing.expectEqualStrings("squash acme/widgets#12", try gh.summaryLine(a, .{ .merge = .{ .repo = "acme/widgets", .pr = 12, .method = .squash } }, null, null));
    // A base that could be read as something else is refused.
    for ([_][]const u8{ "-x", "a..b", "a b", "" }) |b| {
        try testing.expectError(error.BadArg, gh.validateAction(.{ .merge = .{ .repo = "acme/widgets", .pr = 12, .method = .squash, .base = b } }));
    }
}

test "a release's dialog shows the commit it is made at, and the name the agent gave" {
    var arena_s = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_s.deinit();
    const a = arena_s.allocator();
    const sha = "3f2a9c1d0e5b7a8c9f0e1d2c3b4a5f6e7d8c9b0a";
    const act: gh.Action = .{ .release = .{ .repo = "acme/widgets", .tag = "v1.0", .target = sha, .target_ref = "main", .title = "One", .notes = "n" } };
    const text = try gh.displayText(a, act, null, null);
    try testing.expect(std.mem.indexOf(u8, text, "Target: " ++ sha ++ " (main)\n") != null);
    // A target that could leave the commits path, or be read as a flag, is refused.
    for ([_][]const u8{ "-x", "a/../b", "main?x=1", "ma%69n", "main#x", "a b", "" }) |t| {
        try testing.expectError(error.BadArg, gh.validateAction(.{ .release = .{ .repo = "acme/widgets", .tag = "v1.0", .target = t, .title = "T", .notes = "n" } }));
    }
}

test "an API call's fields go typed only when they are true, false, null or a plain integer" {
    var arena_s = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_s.deinit();
    const a = arena_s.allocator();
    const fields = [_]gh.Field{
        .{ .key = "draft", .value = "true" },
        .{ .key = "locked", .value = "false" },
        .{ .key = "milestone", .value = "null" },
        .{ .key = "count", .value = "3" },
        .{ .key = "offset", .value = "-12" },
        .{ .key = "body", .value = "@C:/Users/me/.ssh/id_ed25519" },
        .{ .key = "name", .value = "bug" },
        .{ .key = "ratio", .value = "1.5" },
        .{ .key = "zip", .value = "007" },
        .{ .key = "word", .value = "True" },
        .{ .key = "empty", .value = "" },
    };
    try expectArgv(&.{
        "gh",                  "api",          "-X", "PATCH",         "repos/acme/widgets/issues/1",
        "-F",                  "draft=true",   "-F", "locked=false",  "-F",
        "milestone=null",      "-F",           "count=3", "-F",       "offset=-12",
        "-f",                  "body=@C:/Users/me/.ssh/id_ed25519", "-f", "name=bug", "-f",
        "ratio=1.5",           "-f",           "zip=007", "-f",       "word=True",
        "-f",                  "empty=",
    }, try gh.runArgv(a, "gh", "git", "/m", .{ .api = .{ .repo = "acme/widgets", .method = "PATCH", .path = "repos/acme/widgets/issues/1", .fields = &fields } }, null, null));
}

test "apiEndpoint names the merges, comments, reviews and releases an API call writes" {
    const no_fields: []const gh.Field = &.{};
    const Case = struct { method: []const u8, path: []const u8, want: gh.ApiEndpoint };
    const cases = [_]Case{
        .{ .method = "PUT", .path = "repos/acme/widgets/pulls/12/merge", .want = .merge },
        .{ .method = "PUT", .path = "repos/acme/widgets/pulls/12/merge/", .want = .merge },
        .{ .method = "PUT", .path = "repos/acme/widgets/pulls/12/merge?merge_method=squash", .want = .merge },
        .{ .method = "PUT", .path = "Repos/acme/widgets/Pulls/12/MERGE", .want = .merge },
        .{ .method = "PUT", .path = "repos//acme/widgets//pulls/12//merge", .want = .merge },
        .{ .method = "POST", .path = "repos/acme/widgets/merges", .want = .merge },
        .{ .method = "PUT", .path = "repos/acme/widgets/pulls/12/merge#x", .want = .merge },
        .{ .method = "PUT", .path = "repos/acme/widgets/pulls/12/./merge", .want = .merge },
        .{ .method = "PUT", .path = "./repos/acme/widgets/pulls/12/merge", .want = .merge },
        .{ .method = "PUT", .path = "repositories/123/pulls/12/merge", .want = .merge },
        .{ .method = "POST", .path = "Repositories/123/merges", .want = .merge },
        .{ .method = "POST", .path = "repositories/123/issues/5/comments", .want = .comment },
        .{ .method = "PATCH", .path = "repositories/123/releases/7", .want = .release },
        .{ .method = "GET", .path = "repos/acme/widgets/pulls/12/merge", .want = .other },
        .{ .method = "POST", .path = "repos/acme/widgets/issues/12/comments", .want = .comment },
        .{ .method = "PATCH", .path = "repos/acme/widgets/issues/comments/99", .want = .comment },
        .{ .method = "POST", .path = "repos/acme/widgets/pulls/12/comments", .want = .comment },
        .{ .method = "POST", .path = "repos/acme/widgets/pulls/12/comments/99/replies", .want = .comment },
        .{ .method = "DELETE", .path = "repos/acme/widgets/pulls/comments/99", .want = .comment },
        .{ .method = "POST", .path = "repos/acme/widgets/commits/abc1234/comments", .want = .comment },
        .{ .method = "PATCH", .path = "repos/acme/widgets/comments/99", .want = .comment },
        .{ .method = "GET", .path = "repos/acme/widgets/issues/12/comments", .want = .other },
        .{ .method = "POST", .path = "repos/acme/widgets/pulls/12/reviews", .want = .review },
        .{ .method = "POST", .path = "repos/acme/widgets/pulls/12/reviews/5/events", .want = .review },
        .{ .method = "PUT", .path = "repos/acme/widgets/pulls/12/reviews/5/dismissals", .want = .review },
        .{ .method = "POST", .path = "repos/acme/widgets/releases", .want = .release },
        .{ .method = "PATCH", .path = "repos/acme/widgets/releases/7", .want = .release },
        .{ .method = "DELETE", .path = "repos/acme/widgets/releases/7", .want = .release },
        .{ .method = "POST", .path = "repos/acme/widgets/labels", .want = .other },
        .{ .method = "POST", .path = "repos/acme/widgets/pulls/12/requested_reviewers", .want = .other },
        .{ .method = "POST", .path = "repos/acme/widgets/issues/12/labels", .want = .other },
    };
    for (cases) |k| {
        const got = gh.apiEndpoint(k.method, k.path, no_fields);
        if (got != k.want) std.debug.print("{s} {s}: {t}, not {t}\n", .{ k.method, k.path, got, k.want });
        try testing.expectEqual(k.want, got);
    }
    // GraphQL: a merge mutation anywhere in a field is a merge; anything else isn't.
    const merges = [_][]const u8{ "mutation { mergePullRequest(input: {pullRequestId: \"x\"}) { clientMutationId } }", "mutation{enablePullRequestAutoMerge(input:{}){clientMutationId}}", "mutation { enqueuePullRequest(input: {}) { clientMutationId } }", "mutation { mergeBranch(input: {}) { clientMutationId } }", "mutation { MERGEPULLREQUEST(input: {}) { x } }" };
    for (merges) |q| {
        const f = [_]gh.Field{.{ .key = "query", .value = q }};
        try testing.expectEqual(gh.ApiEndpoint.merge, gh.apiEndpoint("POST", "graphql", &f));
        try testing.expectEqual(gh.ApiEndpoint.merge, gh.apiEndpoint("POST", "GraphQL/", &f));
    }
    const resolve = [_]gh.Field{.{ .key = "query", .value = "mutation { resolveReviewThread(input: {threadId: \"x\"}) { thread { id } } }" }};
    try testing.expectEqual(gh.ApiEndpoint.other, gh.apiEndpoint("POST", "graphql", &resolve));
}
