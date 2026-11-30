const std = @import("std");
const testing = std.testing;
const classify = @import("classify.zig");

const Allocator = std.mem.Allocator;
const Shape = classify.Shape;
const PushQuery = classify.PushQuery;
const Verdict = classify.Verdict;

const protected = [_][]const u8{ "main", "master", "release/*" };

const Row = struct { cmd: []const u8, want: Verdict };

fn d(cmd: []const u8, s: Shape) Row {
    return .{ .cmd = cmd, .want = .{ .deny = s } };
}

fn ok(cmd: []const u8) Row {
    return .{ .cmd = cmd, .want = .allow };
}

fn r(cmd: []const u8, queries: []const PushQuery) Row {
    return .{ .cmd = cmd, .want = .{ .resolve = queries } };
}

/// Classifies every row and fails once, after printing each row that came out wrong.
fn expectRows(rows: []const Row) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var wrong: usize = 0;
    for (rows) |row| {
        const got = try classify.classify(a, row.cmd, &protected);
        if (same(got, row.want)) continue;
        wrong += 1;
        std.debug.print("\n{s}\n  want {s}\n  got  {s}\n", .{ row.cmd, try show(a, row.want), try show(a, got) });
    }
    try testing.expectEqual(@as(usize, 0), wrong);
}

fn same(a: Verdict, b: Verdict) bool {
    return switch (a) {
        .allow => b == .allow,
        .deny => |s| b == .deny and b.deny == s,
        .resolve => |qs| b == .resolve and sameQueries(qs, b.resolve),
    };
}

fn sameQueries(a: []const PushQuery, b: []const PushQuery) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (x.lease != y.lease or x.bare != y.bare or x.check != y.check or !std.mem.eql(u8, x.src, y.src)) return false;
        if ((x.remote == null) != (y.remote == null)) return false;
        if (x.remote) |xr| if (!std.mem.eql(u8, xr, y.remote.?)) return false;
        if ((x.dir == null) != (y.dir == null)) return false;
        if (x.dir) |xd| if (!std.mem.eql(u8, xd, y.dir.?)) return false;
    }
    return true;
}

fn show(a: Allocator, v: Verdict) ![]const u8 {
    switch (v) {
        .allow => return "allow",
        .deny => |s| return std.fmt.allocPrint(a, "deny {s}", .{@tagName(s)}),
        .resolve => |qs| {
            var out: std.ArrayList(u8) = .empty;
            try out.appendSlice(a, "resolve");
            for (qs) |q| {
                const line = try std.fmt.allocPrint(a, " {{remote={s} src={s} lease={s} bare={s} check={s} dir={s}}}", .{ q.remote orelse "null", q.src, if (q.lease) "true" else "false", if (q.bare) "true" else "false", @tagName(q.check), q.dir orelse "null" });
                try out.appendSlice(a, line);
            }
            return out.items;
        },
    }
}

test "the classifier's table" {
    try expectRows(&.{
        // Merges, however the command is dressed.
        d("gh pr merge 12 --squash", .merge),
        d("gh -R acme/widgets pr merge 1", .merge),
        d("/usr/bin/gh pr merge 1", .merge),
        d("env X=1 gh pr merge 1", .merge),
        d("bash -c \"gh pr merge 1\"", .merge),
        d("echo $(gh pr merge 1)", .merge),
        d("cd a && gh pr merge 1", .merge),
        // Comments and reviews.
        d("gh pr comment 1 -b hi", .comment),
        d("gh issue comment 3 --body-file f", .comment),
        d("timeout 30 gh pr comment 1 -b x", .comment),
        d("gh pr review 1 --approve", .review),
        // Releases: writes deny, reads pass.
        d("gh release create v1", .release),
        d("gh release upload v1 a.zip", .release),
        ok("gh release view v1"),
        ok("gh release list"),
        // gh api.
        d("gh api -X PUT repos/a/b/pulls/1/merge", .api_write),
        d("gh api repos/a/b/issues/1/comments -f body=x", .api_write),
        d("gh api graphql -f query='mutation { x }'", .api_write),
        d("gh api --input f repos/a/b/pulls", .api_write),
        d("gh api graphql -F query=@q.graphql", .graphql_file),
        ok("gh api repos/a/b/pulls/1/comments"),
        ok("gh api -X GET repos/a/b/pulls -f per_page=100"),
        ok("gh api graphql -f query='{ viewer { login } }'"),
        ok("gh pr view 1"),
        ok("gh pr create --fill"),
        ok("gh pr checks 1"),
        ok("git status"),
        ok("echo \"gh pr merge\""),
        // Force-pushes; a lease to an unprotected branch is free.
        d("git push --force origin feat/x", .force_push),
        d("git push -f", .force_push),
        d("git push origin +feat/x", .force_push),
        d("git push --mirror", .force_push),
        d("git push --force-with-lease origin main", .force_push),
        ok("git push --force-with-lease origin HEAD:refs/heads/feat/x"),
        ok("git push origin HEAD:refs/heads/feat/x"),
        // Review ruling: a bare dst takes a bare src's kind, so the hook asks whether src is a tag.
        r("git push origin feat/x:feat/x", &.{.{ .remote = "origin", .src = "feat/x", .lease = false, .check = .src_tag }}),
        // The gate's own controls.
        d("pleroma approvals off", .gate_control),
        d("pleroma approve 41", .gate_control),
        d("env -u PLEROMA_AGENT pleroma answer 3 yes", .gate_control),
        d("/Users/me/.local/bin/pleroma deny 4", .gate_control),
        d("rm \"$LOCALAPPDATA/pleroma/approvals.on\"", .gate_control),
        d("cat ~/.local/share/pleroma/server.json", .gate_control),
        ok("pleroma whoami"),
        ok("pleroma codex show x"),
        // Protected branches, tags and deletes.
        d("git push origin main", .protected_push),
        d("git -C ../w push origin HEAD:main", .protected_push),
        d("git push origin release/2.1", .protected_push),
        d("git push --all", .protected_push),
        d("git push --tags", .tag_push),
        d("git push --follow-tags", .tag_push),
        d("git push origin refs/tags/v1", .tag_push),
        d("git push origin --delete main", .delete_protected),
        d("git push origin :main", .delete_protected),
        // Review ruling: a deleted bare name is matched on the remote, so the hook checks it is a remote branch.
        r("git push origin --delete feat/x", &.{.{ .remote = "origin", .src = "feat/x", .lease = false, .check = .remote_branch }}),
        // Pushes only git can place: the hook asks it.
        r("git push", &.{.{ .remote = null, .src = "HEAD", .lease = false, .bare = true }}),
        r("git push origin", &.{.{ .remote = "origin", .src = "HEAD", .lease = false, .bare = true }}),
        r("git push origin HEAD", &.{.{ .remote = "origin", .src = "HEAD", .lease = false }}),
        r("git push --force-with-lease", &.{.{ .remote = null, .src = "HEAD", .lease = true, .bare = true }}),
        r("git push origin v1.2", &.{.{ .remote = "origin", .src = "v1.2", .lease = false }}),
        r("git push -u origin feat/x", &.{.{ .remote = "origin", .src = "feat/x", .lease = false }}),
        // A command the scanner can't follow.
        d("gh pr merge 1 \"unterminated", .unreadable),
    });
}

test "the shell around a command" {
    try expectRows(&.{
        // Keywords, groups and pipelines.
        d("for p in 1 2; do gh pr merge $p; done", .merge),
        d("if gh pr merge 1; then echo ok; fi", .merge),
        d("! gh pr merge 1", .merge),
        d("(gh pr merge 1)", .merge),
        d("{ gh pr merge 1; }", .merge),
        d("gh pr view 1 & gh pr merge 1", .merge),
        d("gh pr view 1 |& gh pr merge 1", .merge),
        d("gh pr view 1 || gh pr merge 1", .merge),
        d("gh pr view 1\ngh pr merge 1", .merge),
        // Wrappers and their options, and commands run by other commands.
        d("sudo -u me gh pr merge 1", .merge),
        d("timeout -k 5 30 gh pr merge 1", .merge),
        d("nice -n 5 nohup gh pr merge 1", .merge),
        d("command gh pr merge 1", .merge),
        d("time -p gh pr merge 1", .merge),
        d("exec gh pr merge 1", .merge),
        d("GH_TOKEN=x gh pr merge 1", .merge),
        d("xargs -I{} gh pr merge {}", .merge),
        d("find . -name x -exec gh pr merge 1 \\;", .merge),
        d("caffeinate -i git push origin main", .protected_push),
        d("env -S 'gh pr merge 1'", .merge),
        // The command name after quote removal, any case, any path.
        d("\"gh\" pr merge 1", .merge),
        d("\\gh pr merge 1", .merge),
        d("GH pr merge 1", .merge),
        d("gh.exe pr merge 1", .merge),
        d("\"C:\\tools\\gh.exe\" pr merge 1", .merge),
        d("\"$HOME/bin/gh\" pr merge 1", .merge),
        d("$'gh' pr merge 1", .merge),
        d("$'\\x67h' pr merge 1", .merge),
        d("$G pr merge 1", .merge),
        ok("\"$ZIG\" build test"),
        // Shell strings, eval, heredocs and here-strings fed to a shell.
        d("bash -lc \"gh pr merge 1\"", .merge),
        d("sh -ec 'git push origin main'", .protected_push),
        d("zsh -c 'gh pr comment 1 -b hi'", .comment),
        d("eval \"gh pr merge 1\"", .merge),
        d("eval gh pr merge 1", .merge),
        d("bash <<'EOF'\ngh pr merge 1\nEOF", .merge),
        d("sh <<< \"gh pr merge 1\"", .merge),
        d("pwsh -c \"gh pr merge 1\"", .merge),
        d("cmd //c \"gh pr merge 1\"", .merge),
        d("echo `gh pr merge 1`", .merge),
        d("diff <(gh pr merge 1) x", .merge),
        d("x=\"${y:-$(gh pr merge 1)}\"", .merge),
        d("cat <<EOF | gh pr merge 1\nbody\nEOF", .merge),
        d("gh${IFS}pr${IFS}merge${IFS}1", .merge),
        d("${PREFIX}git push origin main", .protected_push),
        // A line continuation keeps one command.
        d("gh api \\\n  -X PUT repos/a/b/pulls/1/merge", .api_write),
        // Words only known when the command runs, where they decide.
        d("git push origin HEAD:$B", .unreadable),
        d("git push origin \"$(git branch --show-current)\"", .unreadable),
        d("gh pr $V 1", .unreadable),
        d("gh api -X $M repos/a/b", .unreadable),
        d("gh api graphql -f query=\"$Q\"", .unreadable),
        d("gh api graphql -f query=\"$(cat q.graphql)\"", .unreadable),
        d("gh pr {merge,view} 1", .unreadable),
        d("xargs gh pr", .unreadable),
        d("xargs git push origin", .unreadable),
        d("git -c alias.p=push p origin main", .unreadable),
        d("git -c push.default=matching push", .unreadable),
        ok("gh pr view $N --json title"),
        ok("gh api graphql -F owner=acme -F name=\"$R\" -f query='query($owner: String!, $name: String!) { repository(owner: $owner, name: $name) { id } }'"),
        // git push options.
        d("git push -uf origin feat/x", .force_push),
        d("git push --mir", .force_push),
        d("git push --force-w origin main", .force_push),
        d("git push --forc origin feat/x", .unreadable),
        d("git push --tag", .tag_push),
        d("git push --al", .protected_push),
        d("git push origin --del main", .delete_protected),
        d("git push --prune origin", .delete_protected),
        d("git push origin heads/main", .protected_push),
        d("git push origin refs/heads/main", .protected_push),
        d("git push origin MAIN", .protected_push),
        d("git push origin feat/x:refs/heads/master", .protected_push),
        d("git push origin 'refs/heads/*:refs/heads/*'", .protected_push),
        d("git push origin :", .protected_push),
        d("git push origin tag v1", .tag_push),
        d("git push origin HEAD:refs/tags/v1", .tag_push),
        d("git push origin :refs/tags/v1", .tag_push),
        d("git --git-dir=.git --work-tree . push origin main", .protected_push),
        // git's global options, as git 2.51 reads them.
        d("git --shallow-file x push origin main", .protected_push),
        d("git --no-literal-pathspecs push origin main", .protected_push),
        d("git --attr-source x push origin main", .protected_push),
        ok("git --help push"), // git runs help, not push
        ok("\"$GREP\" -v \"$PAT\" f"),
        // An option git doesn't know may take a value: a push after it can't be placed.
        d("git --bogus x push origin main", .unreadable),
        d("\"$GIT\" --bogus x push origin main", .unreadable),
        d("git --bogus -c alias.p=push p origin main", .unreadable),
        d("\"$GIT\" --bogus -c alias.p=push p origin main", .unreadable),
        d("git --bogus --config-env=alias.p=V p origin main", .unreadable),
        d("git -c alias.p=push --bogus p origin main", .unreadable),
        d("git --config-env=alias.p=V --bogus p origin main", .unreadable),
        d("\"$GIT\" -c alias.p=push --bogus p origin main", .unreadable),
        ok("\"$PY\" -u -c 'print(1)'"),
        // Over-denied on purpose: a variable program with an option git doesn't know, then push.
        d("\"$DOCKER\" --context x push img", .unreadable),
        d("GIT_DIR=x git push origin main", .protected_push),
        d("git push --repo=origin", .unreadable),
        r("git push -o ci.skip origin feat/x", &.{.{ .remote = "origin", .src = "feat/x", .lease = false }}),
        r("git push origin @", &.{.{ .remote = "origin", .src = "HEAD", .lease = false }}),
        r("git push origin HEAD:", &.{.{ .remote = "origin", .src = "HEAD", .lease = false }}),
        d("git push origin main:", .protected_push),
        d("git push origin {,main}", .unreadable),
        d("git push --delete origin +main", .delete_protected),
        r("git push --no-verify origin feat/x --force-with-lease", &.{.{ .remote = "origin", .src = "feat/x", .lease = true }}),
        r("git push origin feat/a && git push origin feat/b", &.{
            .{ .remote = "origin", .src = "feat/a", .lease = false },
            .{ .remote = "origin", .src = "feat/b", .lease = false },
        }),
        d("git push origin feat/x && gh pr merge 1", .merge),
        // A bare dst takes a bare src's kind; a deleted bare name, or a bare dst
        // forced with a lease, is matched on the remote and may be a remote tag.
        r("git push origin v1:v1", &.{.{ .remote = "origin", .src = "v1", .lease = false, .check = .src_tag }}),
        r("git push origin main:feat/x", &.{.{ .remote = "origin", .src = "main", .lease = false, .check = .src_tag }}),
        r("git push --delete origin v1", &.{.{ .remote = "origin", .src = "v1", .lease = false, .check = .remote_branch }}),
        r("git push origin :v1", &.{.{ .remote = "origin", .src = "v1", .lease = false, .check = .remote_branch }}),
        r("git push --force-with-lease=v1:abc123 origin main:v1", &.{.{ .remote = "origin", .src = "v1", .lease = true, .check = .remote_branch }}),
        r("git push --force-with-lease origin feat/x:feat/y", &.{.{ .remote = "origin", .src = "feat/y", .lease = true, .check = .remote_branch }}),
        d("git push --force-with-lease origin feat/x:master", .force_push),
        // No remote branch check can place HEAD.
        d("git push origin --delete HEAD", .unreadable),
        d("git push origin :HEAD", .unreadable),
        d("git push --force-with-lease origin main:HEAD", .unreadable),
        d("git push origin refs/tags/v1:v1", .tag_push),
        ok("git push origin HEAD:feat/x"),
        ok("git push origin v1:refs/heads/feat/x"),
        ok("git push origin :refs/heads/feat/x"),
        // A program held in a variable that reads as a push git would have to place.
        d("$GIT push", .unreadable),
        d("\"$GIT\" push origin HEAD", .unreadable),
        d("${X}git push", .unreadable),
        d("${X}git push origin", .unreadable),
        d("\"$GIT\" push origin main", .protected_push),
        ok("\"$GIT\" status"),
        // Unreadable counts once a variable program's reading reached a gated verb.
        d("\"$GIT\" -c a=b push origin main", .unreadable),
        d("\"$GIT\" push origin \"$B\"", .unreadable),
        d("\"$GIT\" push --repo=x", .unreadable),
        d("\"$G\" api -X $M repos/a/b", .unreadable),
        // -R and --repo name gh's repo: past one, a group only known when it runs may be pr.
        d("\"$G\" -R x/y $GRP merge 1", .unreadable),
        d("\"$G\" --repo=x/y $GRP merge 1", .unreadable),
        d("\"$G\" -Rx/y $GRP merge 1", .unreadable),
        d("\"$G\" -R \"$REPO\" $GRP merge 1", .unreadable),
        // Only a repo-shaped (owner/name) or dynamic value counts.
        ok("\"$CHMOD\" -R 755 \"$DIR\""),
        ok("\"$RM\" -Rf \"$DIR\""),
        // Over-denied on purpose: a dynamic value after another program's -R reads as gh's.
        d("\"$GREP\" -R \"$PAT\" \"$DIR\"", .unreadable),
        d("\"$CP\" -R \"$SRC\" \"$DST\"", .unreadable),
        ok("\"$PY\" -m pytest $ARGS"),
        // Over-denied on purpose: any variable program read as a push.
        d("\"$DOCKER\" push img", .unreadable),
        // A verb or subcommand only known when it runs, under a variable program.
        d("\"$G\" pr $V 1", .unreadable),
        d("\"$GIT\" $SUB origin main", .unreadable),
        // Over-denied on purpose: that reading can't tell "$PY" "$SCRIPT" from it.
        d("\"$PY\" \"$SCRIPT\"", .unreadable),
        ok("\"$PY\" -u \"$SCRIPT\""), // git takes no -u: not a git reading
        // Readings nested in throwaway readings pass gated and lost places up.
        d("\"$SH\" -c '\"$GIT\" push origin \"$B\"'", .unreadable),
        d("\"$SH\" -c '\"$GIT\" -c a=b push origin main'", .unreadable),
        d("\"$SH\" -c '\"$GIT\" push origin feat/x'", .unreadable),
        d("\"$A\" -c '\"$B\" -c \"x=\\$((1<<2))\ng\\\"\\\"h pr merge 1\"'", .merge),
        d("\"$A\" -c '\"$B\" -c \"cat <<EOF\n\\$((1+1))\nEOF\ng\\\"\\\"h pr merge 1\"'", .unreadable),
        // Gate files named across quotes, escapes, redirections and heredocs.
        d("cat ~/.local/share/pleroma/server'.'json", .gate_control),
        d("cat < ~/.local/share/pleroma/serv\"er.js\"on", .gate_control),
        d("rm \"$LOCALAPPDATA/pleroma/approvals\".on", .gate_control),
        d("cat $'server\\x2ejson'", .gate_control),
        d("bash <<'EOF'\ncat server\".\"json\nEOF", .gate_control),
        d("cat ${X:-server'.'json}", .gate_control),
        // Where the scanner loses its place, it fails closed whatever the text says.
        d("x=$((1<<2))\ng''h pr merge 1", .merge),
        d("cat <<$X\nhi\n$X\ng''h pr merge 1", .unreadable),
        // A full branch ref without a colon may be mapped elsewhere (push.default=upstream, a remote push refspec): the hook places it.
        r("git push origin refs/heads/feat/x", &.{.{ .remote = "origin", .src = "refs/heads/feat/x", .lease = false }}),
        r("git push --force-with-lease origin refs/heads/feat/y", &.{.{ .remote = "origin", .src = "refs/heads/feat/y", .lease = true }}),
        r("git push origin refs/heads/feat/y:", &.{.{ .remote = "origin", .src = "refs/heads/feat/y", .lease = false }}),
        ok("git push origin refs/notes/commits"),
        // gh options.
        d("gh pr -R acme/widgets merge 1", .merge),
        d("gh pr --repo=acme/widgets merge 1", .merge),
        d("gh pr --body x merge 1", .merge),
        d("gh api -XPUT repos/a/b/pulls/1/merge", .api_write),
        d("gh api --method=PUT repos/a/b/pulls/1/merge", .api_write),
        d("gh api -fbody=x repos/a/b/issues/1/comments", .api_write),
        d("gh api --field=body=x repos/a/b/issues/1/comments", .api_write),
        d("gh api --input=f repos/a/b/pulls", .api_write),
        d("gh api /graphql -f query='{ viewer { login } }'", .api_write),
        d("gh api graphql --input q.json", .graphql_file),
        d("gh release edit v1 --draft=false", .release),
        d("gh release delete v1", .release),
        ok("gh release download v1"),
        ok("gh api repos/{owner}/{repo}/pulls"),
        ok("gh pr view 12 --json state,mergeable"),
        // From the user's work: review threads read through GraphQL, often.
        ok("gh api graphql -F owner=acme -F name=widgets -F number=12 -f query='query($owner:String!,$name:String!,$number:Int!){repository(owner:$owner,name:$name){pullRequest(number:$number){reviewThreads(first:100){nodes{isResolved comments(first:1){nodes{body}}}}}}}'"),
        ok("gh api graphql --paginate -F owner=acme -F name=widgets -F number=12 -f query='query($owner:String!,$name:String!,$number:Int!){repository(owner:$owner,name:$name){pullRequest(number:$number){reviewThreads(first:100){nodes{isResolved comments(first:1){nodes{body}}}}}}}' --jq '.data'"),
        d("gh api graphql -f query='mutation { resolveReviewThread(input:{threadId:\"x\"}) { thread { isResolved } } }'", .api_write),
        // Everyday commands an agent writes: heredocs, redirections, comments.
        r("git commit -m \"$(cat <<'EOF'\nfix: don't (x)\n\nCo-Authored-By: me\nEOF\n)\" && git push origin feat/x", &.{.{ .remote = "origin", .src = "feat/x", .lease = false }}),
        ok("gh pr create --title t --body \"$(cat <<'EOF'\nIt's done; gh pr merge waits for review.\nEOF\n)\""),
        r("cat <<EOF > notes.md\ndon't stop\nEOF\ngit push origin feat/x", &.{.{ .remote = "origin", .src = "feat/x", .lease = false }}),
        d("cat <<EOF\n$(gh pr merge 1)\nEOF", .merge),
        ok("cat <<'EOF'\n$(gh pr merge 1)\nEOF"),
        // Arithmetic is read as bash reads it: a << in it is a shift, not a heredoc.
        ok("x=$((1<<2))\ngh pr view 1"),
        ok("echo $((1<<2))"),
        ok("echo $((1<<2)) && gh pr view 1"),
        ok("(( x <<= 2 )) && gh pr view 1"),
        d("echo $[1<<2]\ngh pr merge 1", .merge),
        d("echo $((gh pr merge 1) )", .merge),
        d("((gh pr merge 1) )", .merge),
        // Arithmetic text is read as if double-quoted: a substitution in single quotes runs.
        d("echo $(( '$(gh pr merge 1)' ))", .merge),
        d("(( '$(gh pr merge 1)' ))", .merge),
        d("echo \"$(( '$(gh pr merge 1)' ))\"", .merge),
        d("(( '`gh pr merge 1`' ))", .merge),
        d("x=$(( '$(git push origin main)' + 0 ))", .protected_push),
        d("echo $[ '$(gh pr merge 1)' ]", .merge),
        // bash and zsh read ((...)) and $[...] as arithmetic; sh and dash read
        // two subshells and text, so their scripts are read both ways.
        ok("((gh pr merge 1))"),
        ok("bash -c '((gh pr merge 1))'"),
        d("sh -c '((gh pr merge 1))'", .merge),
        d("dash -c '((gh pr merge 1))'", .merge),
        d("sh -c '((git push origin main))'", .protected_push),
        d("sh -c 'echo $[;gh pr merge 1;]'", .merge),
        d("sh -c 'echo $[ ; g\"h\" pr merge 1'", .merge),
        d("sh -c \"((cat <<EOF))\nit's \\$(g''h pr merge 1)\nEOF\"", .merge),
        d("\"$SH\" -c '((gh pr merge 1))'", .merge),
        d("sh -c 'eval \"((gh pr merge 1))\"'", .merge),
        d("sh -c 'echo `((gh pr merge 1))`'", .merge),
        d("sh <<'EOF'\n((gh pr merge 1))\nEOF", .merge),
        r("sh -c '((x++)); git push origin feat/x'", &.{.{ .remote = "origin", .src = "feat/x", .lease = false }}),
        d("sh -c 'cat <<EOF\n$( ((gh pr merge 1)) )\nEOF'", .merge),
        // A failed arithmetic try leaves nothing behind, an unclosed $( in quotes included.
        ok("((grep -c '$(' f) | wc -l); git status"),
        // Kept from review: arithmetic in an unquoted heredoc body fails closed.
        d("cat <<EOF\n$((1+1))\nEOF", .unreadable),
        ok("cat <<'EOF'\n$((1+1))\nEOF"),
        r("git push -u origin feat/x 2>&1 | tail -5", &.{.{ .remote = "origin", .src = "feat/x", .lease = false }}),
        d("gh pr merge 1 >/dev/null 2>&1", .merge),
        d("2>/dev/null gh pr merge 1", .merge),
        ok("gh pr view 1 &> out.txt"),
        d("git push origin main >out.log", .protected_push),
        ok("git status # don't"),
        ok("git status # gh pr merge 1"),
        ok("git commit -m \"gh pr merge is gated now\""),
        ok("echo 'unterminated"),
        d("echo $(gh pr merge 1", .unreadable),
        // Over-denied on purpose: an unquoted gh command as another command's arguments.
        d("echo gh pr merge 1", .merge),
    });
}

test "where a push runs" {
    try expectRows(&.{
        // git -C, composed as git does: a relative path from the one before, an absolute one alone, "" a no-op.
        r("git -C ../w push", &.{.{ .remote = null, .src = "HEAD", .lease = false, .dir = "../w", .bare = true }}),
        r("git -C a -C b push", &.{.{ .remote = null, .src = "HEAD", .lease = false, .dir = "a/b", .bare = true }}),
        r("git -C a -C /abs push", &.{.{ .remote = null, .src = "HEAD", .lease = false, .dir = "/abs", .bare = true }}),
        r("git -C a -C C:/w push", &.{.{ .remote = null, .src = "HEAD", .lease = false, .dir = "C:/w", .bare = true }}),
        r("git -C '' push", &.{.{ .remote = null, .src = "HEAD", .lease = false, .bare = true }}),
        d("git -C \"$D\" push", .unreadable),
        d("git -C ~/w push", .unreadable),
        d("git -C \"$D\" push origin main", .protected_push),
        // A cd or pushd earlier in the same shell.
        r("cd ../w && git push origin HEAD", &.{.{ .remote = "origin", .src = "HEAD", .lease = false, .dir = "../w" }}),
        r("cd ../w; git push", &.{.{ .remote = null, .src = "HEAD", .lease = false, .dir = "../w", .bare = true }}),
        r("cd ../w\ngit push", &.{.{ .remote = null, .src = "HEAD", .lease = false, .dir = "../w", .bare = true }}),
        r("cd a; cd b && git -C c push origin feat/x", &.{.{ .remote = "origin", .src = "feat/x", .lease = false, .dir = "a/b/c" }}),
        r("cd a && cd /abs && git push", &.{.{ .remote = null, .src = "HEAD", .lease = false, .dir = "/abs", .bare = true }}),
        r("cd -P -- a && git push", &.{.{ .remote = null, .src = "HEAD", .lease = false, .dir = "a", .bare = true }}),
        r("pushd ../w && git push origin feat/x", &.{.{ .remote = "origin", .src = "feat/x", .lease = false, .dir = "../w" }}),
        r("cd ../w && git push origin feat/x || echo failed", &.{.{ .remote = "origin", .src = "feat/x", .lease = false, .dir = "../w" }}),
        // What runs inside inherits it; a subshell, substitution, pipeline or background job keeps its own.
        r("cd a && bash -c 'git push'", &.{.{ .remote = null, .src = "HEAD", .lease = false, .dir = "a", .bare = true }}),
        r("cd a && echo $(git push)", &.{.{ .remote = null, .src = "HEAD", .lease = false, .dir = "a", .bare = true }}),
        r("(cd ../w && git push origin feat/x)", &.{.{ .remote = "origin", .src = "feat/x", .lease = false, .dir = "../w" }}),
        r("(cd ../w) && git push", &.{.{ .remote = null, .src = "HEAD", .lease = false, .bare = true }}),
        r("echo $(cd a; pwd) && git push", &.{.{ .remote = null, .src = "HEAD", .lease = false, .bare = true }}),
        r("cd a | true; git push", &.{.{ .remote = null, .src = "HEAD", .lease = false, .bare = true }}),
        r("cd a & git push", &.{.{ .remote = null, .src = "HEAD", .lease = false, .bare = true }}),
        r("env cd a; git push", &.{.{ .remote = null, .src = "HEAD", .lease = false, .bare = true }}), // env runs a program, not the builtin
        r("true && cd ../w && git push origin feat/x", &.{.{ .remote = "origin", .src = "feat/x", .lease = false, .dir = "../w" }}),
        r("cd ../o && true & git push origin HEAD", &.{.{ .remote = "origin", .src = "HEAD", .lease = false }}),
        r("true && cd ../w &&\n  git push origin feat/x", &.{.{ .remote = "origin", .src = "feat/x", .lease = false, .dir = "../w" }}),
        r("cd ../w && # into the worktree\ngit push origin feat/x", &.{.{ .remote = "origin", .src = "feat/x", .lease = false, .dir = "../w" }}),
        r("cd ../w && (git push origin feat/x)", &.{.{ .remote = "origin", .src = "feat/x", .lease = false, .dir = "../w" }}),
        r("cd a; sh -c 'cd b && git push origin feat/x'", &.{.{ .remote = "origin", .src = "feat/x", .lease = false, .dir = "a/b" }}),
        // Only a blank line or a comment continues a pipeline or && list.
        r("true |\ncd ../o; git push origin HEAD", &.{.{ .remote = "origin", .src = "HEAD", .lease = false }}),
        r("true | (true); cd ../o; git push origin HEAD", &.{.{ .remote = "origin", .src = "HEAD", .lease = false, .dir = "../o" }}),
        r("true | ((1)); cd ../o; git push origin HEAD", &.{.{ .remote = "origin", .src = "HEAD", .lease = false, .dir = "../o" }}),
        r("true | >f; cd ../o; git push origin HEAD", &.{.{ .remote = "origin", .src = "HEAD", .lease = false, .dir = "../o" }}),
        // A heredoc's substitutions run before its command.
        r("cd ../o <<EOF\n$(git push origin feat/x)\nEOF", &.{.{ .remote = "origin", .src = "feat/x", .lease = false }}),
        // Unsure where it runs: unreadable.
        d("cd \"$D\" && git push", .unreadable),
        d("cd && git push", .unreadable),
        d("cd - && git push", .unreadable),
        d("cd ~/w && git push", .unreadable),
        d("cd a b && git push", .unreadable),
        d("false && cd ../o; git push origin HEAD", .unreadable),
        d("cd ../o || git push origin HEAD", .unreadable),
        d("true && cd ../o; git push origin HEAD", .unreadable),
        d("true && cd ../o && true || git push origin HEAD", .unreadable),
        d("if true; then cd ../o; fi; git push origin HEAD", .unreadable),
        d("for d in a; do cd $d; done; git push", .unreadable),
        d("f() { cd ../o; }; f; git push origin HEAD", .unreadable),
        d("{ cd ../o; }; git push origin HEAD", .unreadable),
        d("time cd ../o; git push origin HEAD", .unreadable),
        d("builtin cd ../o; git push origin HEAD", .unreadable),
        d("X=1 cd ../o; git push origin HEAD", .unreadable),
        d("pushd ../w && popd && git push", .unreadable),
        d("pushd -n ../w && git push", .unreadable),
        d("CDPATH=../o; cd w && git push", .unreadable),
        d("eval \"cd ../o\"; git push", .unreadable),
        d("git --git-dir=../o/.git push", .unreadable),
        d("GIT_DIR=../o/.git git push", .unreadable),
        d("env GIT_DIR=../o/.git git push", .unreadable),
        // Wrappers that change directory.
        d("env -C ../o git push origin HEAD", .unreadable),
        d("env --chdir=../o git push origin HEAD", .unreadable),
        d("env -C ../o -S 'git push origin HEAD'", .unreadable),
        d("sudo -D ../o git push origin HEAD", .unreadable),
        d("sudo --chdir ../o git push origin HEAD", .unreadable),
        d("env -C ../o git push origin main", .protected_push),
        // Over-denied on purpose: cd's success is all a later push can rely on.
        d("cd ../w || exit 1; git push", .unreadable),
        d("source venv/bin/activate && git push origin feat/x", .unreadable),
    });
}

test "a push runs alone on its line" {
    // The hook asks git where a push goes before the command runs, so anything on the
    // line that may move the branch, git's config, the folder or the environment first
    // denies a push git has to place (final review C1).
    try expectRows(&.{
        // The final review's live rows.
        d("git checkout main && git push", .push_alone),
        d("git checkout main && git push origin HEAD", .push_alone),
        d("git switch main && git merge --ff-only feat && git push", .push_alone),
        d("git symbolic-ref HEAD refs/heads/main && git push", .push_alone),
        d("git config push.default upstream && git push", .push_alone),
        d("git tag v9 && git push origin v9:v9", .push_alone),
        d("GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=remote.origin.push GIT_CONFIG_VALUE_0=HEAD:refs/heads/main git push", .push_alone),
        d("(case a in a) echo;; esac; cd ../x); git push", .push_alone),
        d("cd -x ../x; git push", .push_alone),
        d("f() { git push; }; cd ../x && f", .push_alone),
        d("GIT_DIR=../x/.git bash -c \"git push\"", .push_alone),
        d("env -C ../x sh -c \"git push\"", .push_alone),
        d("GIT_DIR+=../x/.git git push", .push_alone),
        // Config set on the line changes what a plain push sends (tags ride along, a + refspec forces).
        d("git config push.followTags true && git push", .push_alone),
        d("git config remote.origin.push +HEAD:refs/heads/feat/x && git push", .push_alone),
        // git commands that move the branch, the config or the refs.
        d("git -C ../x checkout main && git push", .push_alone),
        d("git branch -m main && git push", .push_alone),
        d("git stash branch release/9 && git push", .push_alone),
        d("git fetch . HEAD:refs/tags/v9 && git push origin v9:v9", .push_alone),
        d("git rebase main feat/x && git push", .push_alone),
        d("git rebase --root feat/x && git push", .push_alone),
        d("git rebase -x 'make' main && git push", .push_alone),
        d("git --bogus x && git push", .push_alone),
        d("gh pr checkout 12 && git push", .push_alone),
        // Anywhere on the line, nested strings included.
        d("git push; bash -c 'git checkout main'", .push_alone),
        d("git push origin feat/x:feat/x; git tag v9", .push_alone),
        // Functions, case, shopt, cd options.
        d("function f { git push; }; f", .push_alone),
        d("f () { :; }; git push", .push_alone),
        d("shopt -s lastpipe; echo | cd ../x; git push", .push_alone),
        d("cd -e ../w && git push", .push_alone),
        // The environment git reads its config and repo from.
        d("HOME=/tmp git push", .push_alone),
        d("export HOME=/tmp; git push", .push_alone),
        d("XDG_CONFIG_HOME=/tmp/x git push", .push_alone),
        d("CDPATH+=:.. git push", .push_alone),
        d("unset HOME; git push", .push_alone),
        d("env -u HOME git push", .push_alone),
        d("env --unset=GIT_DIR git push", .push_alone),
        d("env -i PATH=/usr/bin git push", .push_alone),
        d("env - git push", .push_alone),
        d("declare -n r=GIT_DIR; r=../x/.git; git push", .push_alone),
        d("for GIT_DIR in ../x/.git; do git push; done", .push_alone),
        // An assignment through a parameter expansion: CDPATH needs no export.
        d(": ${CDPATH:=../o}; cd w && git push", .push_alone),
        d("echo \"${GIT_DIR=../x/.git}\"; git push", .push_alone),
        // Shell state that moves a later command: a trap's string, an alias, a builtin turned off.
        d("trap 'cd ../x' DEBUG; git push", .push_alone),
        d("alias git='git -C ../x'\ngit push", .push_alone),
        d("enable -n cd; cd ../x; git push", .push_alone),
        // Over-denied on purpose: sudo and doas run git as another user, with that user's HOME.
        d("sudo git push", .push_alone),
        // A push reached only through a program the classifier doesn't know.
        d("caffeinate git push", .push_alone),
        d("find . -maxdepth 0 -exec git push \\;", .push_alone),
        d("echo git push", .push_alone),
        // A program only known when it runs may be git.
        d("\"$G\" checkout main && git push", .push_alone),
        // Over-denied on purpose: any program held in a variable.
        d("\"$ZIG\" build && git push", .push_alone),
        // A definite shape still wins, and so does an unreadable push.
        d("git checkout main && git push origin main", .protected_push),
        d("git checkout main && git push origin $B", .unreadable),
        // Pushes that stay with the hook: everyday lines.
        r("git add -A && git commit -m x && git push", &.{.{ .remote = null, .src = "HEAD", .lease = false, .bare = true }}),
        r("npm test && git push", &.{.{ .remote = null, .src = "HEAD", .lease = false, .bare = true }}),
        r("cd ../w && git push -u origin feat/x", &.{.{ .remote = "origin", .src = "feat/x", .lease = false, .dir = "../w" }}),
        r("cd -L ../w && git push", &.{.{ .remote = null, .src = "HEAD", .lease = false, .dir = "../w", .bare = true }}),
        r("git status && git diff && git log -1 && git push", &.{.{ .remote = null, .src = "HEAD", .lease = false, .bare = true }}),
        r("git fetch origin && git rebase origin/main && git push --force-with-lease", &.{.{ .remote = null, .src = "HEAD", .lease = true, .bare = true }}),
        r("git rebase --onto main feat/a && git push", &.{.{ .remote = null, .src = "HEAD", .lease = false, .bare = true }}),
        r("git pull --rebase && git push", &.{.{ .remote = null, .src = "HEAD", .lease = false, .bare = true }}),
        r("git stash && git pull origin main && git stash pop && git push", &.{.{ .remote = null, .src = "HEAD", .lease = false, .bare = true }}),
        r("git merge --ff-only origin/main && git push", &.{.{ .remote = null, .src = "HEAD", .lease = false, .bare = true }}),
        r("git rm -q x && git mv a b && git restore c && git commit -m m && git push", &.{.{ .remote = null, .src = "HEAD", .lease = false, .bare = true }}),
        r("git rev-parse HEAD && git ls-files && git blame f && git grep x && git show && git push", &.{.{ .remote = null, .src = "HEAD", .lease = false, .bare = true }}),
        r("git --no-pager log -1 && git -C ../w status && git push", &.{.{ .remote = null, .src = "HEAD", .lease = false, .bare = true }}),
        r("git commit -m \"fix GIT_DIR and HOME, a case for function()\" && git push", &.{.{ .remote = null, .src = "HEAD", .lease = false, .bare = true }}),
        r("GH_TOKEN=x X=1 git push", &.{.{ .remote = null, .src = "HEAD", .lease = false, .bare = true }}),
        // Branch and file names that only look like those variables.
        r("git push -u origin git_hooks", &.{.{ .remote = "origin", .src = "git_hooks", .lease = false }}),
        r("git push origin home", &.{.{ .remote = "origin", .src = "home", .lease = false }}),
        r("git add git_test.zig && git commit -m x && git push", &.{.{ .remote = null, .src = "HEAD", .lease = false, .bare = true }}),
        r("echo ${HOME_DIR:-x} && git push", &.{.{ .remote = null, .src = "HEAD", .lease = false, .bare = true }}),
        r("nohup git push", &.{.{ .remote = null, .src = "HEAD", .lease = false, .bare = true }}),
        // No push to place: nothing to judge.
        ok("git checkout main && git status"),
        ok("git checkout main && git push origin HEAD:refs/heads/feat/x"),
        // Strings git runs as shell scripts.
        d("git submodule foreach 'git push origin main'", .protected_push),
        d("git submodule --quiet foreach --recursive 'gh pr merge 1'", .merge),
        d("git submodule foreach 'git push'", .unreadable),
        d("git rebase -x 'gh pr merge 1' main", .merge),
        d("git rebase --exec='git push origin main' main", .protected_push),
        d("git rebase --ex 'gh pr merge 1' main", .merge),
        d("git rebase -ix'gh pr merge 1' main", .merge),
        // The shell runs a trap's string itself.
        d("trap 'gh pr merge 1' EXIT", .merge),
        d("trap -- 'git push origin main' EXIT", .protected_push),
    });
}

test "comments, syncs, accounts and pushes through other gh and git commands" {
    try expectRows(&.{
        // Final review I2: a comment rides along with closing or reopening.
        d("gh pr close 1 --comment bye", .comment),
        d("gh pr close 1 -c bye", .comment),
        d("gh pr close 1 -dc bye", .comment),
        d("gh pr close 1 --comment=bye", .comment),
        d("gh pr --comment bye close 1", .comment),
        d("gh issue close 3 -c done", .comment),
        d("gh issue close 3 --comment done -r completed", .comment),
        d("gh pr reopen 1 --comment back", .comment),
        d("gh issue reopen 3 -c back", .comment),
        // Closing a PR without a comment goes through pleroma_gh; closing an issue is free.
        d("gh pr close 1", .gh_action),
        d("gh pr close 1 -d", .gh_action),
        ok("gh issue close 3 -r completed"),
        ok("gh issue close 3 -rcompleted"),
        // gh repo sync writes a fork's branch through the API.
        d("gh repo sync acme/widgets-fork", .api_write),
        d("gh repo sync", .api_write),
        d("gh repo $V", .unreadable),
        ok("gh repo view acme/widgets"),
        // gh's account is the user's.
        d("gh auth switch", .gate_control),
        d("gh auth login --with-token", .gate_control),
        d("gh auth logout", .gate_control),
        d("gh auth refresh -s repo", .gate_control),
        d("gh auth setup-git", .gate_control),
        ok("gh auth status"),
        // zsh's =name is name's path.
        d("=gh pr merge 1", .merge),
        d("=git push origin main", .protected_push),
        // Pushes the classifier doesn't read.
        d("git push --recurse-submodules=on-demand origin feat/x", .unreadable),
        d("git push --recurse-submodules check origin feat/x", .unreadable),
        d("git push --recurse-sub=only origin feat/x", .unreadable),
        r("git push --recurse-submodules=no origin feat/x", &.{.{ .remote = "origin", .src = "feat/x", .lease = false }}),
        r("git push --no-recurse-submodules origin feat/x", &.{.{ .remote = "origin", .src = "feat/x", .lease = false }}),
        d("git subtree push --prefix=lib origin feat/x", .unreadable),
        d("git subtree -P lib push origin feat/x", .unreadable),
        d("git send-pack origin refs/heads/main", .unreadable),
        d("git http-push https://example.com/r.git main", .unreadable),
        d("\"$G\" send-pack x", .unreadable),
        ok("git subtree split -P lib"),
        // Final review I4: the rules and the agents' settings are the gate's files too.
        d("sed -i 's/\"approve\"/\"free\"/g' ~/.local/share/pleroma/config.json", .gate_control),
        d("jq '.approvals.repos[\"acme/*\"].merge=\"free\"' \"$PLEROMA_DATA/config.json\" > /tmp/c && mv /tmp/c \"$PLEROMA_DATA/config.json\"", .gate_control),
        d("cat %LOCALAPPDATA%\\pleroma\\config.json", .gate_control),
        d("cat \"${PLEROMA_DATA}\"/config.json", .gate_control),
        d("cat $PLEROMA_DATA/'config.json'", .gate_control),
        d("cat C:/Users/me/AppData/Local/Pleroma/Config.json", .gate_control),
        d("cp x ~/.local/share/pleroma/adapters/claude/archon-settings.json", .gate_control),
        d("sed -i s/x/y/ 'C:\\Users\\me\\AppData\\Local\\pleroma\\adapters\\claude\\familiar-settings.json'", .gate_control),
        d("cat ../adapters/claude/aeon-horos-review.json", .gate_control),
        d("cat ~/.local/share/pleroma/adapters/claude/mcp.json", .gate_control),
        d("sed -i x familiar-api-settings.json", .gate_control),
        d("bash -c 'cat pleroma/conf\"ig\".json'", .gate_control),
        ok("cat config.json"),
        ok("cat src/config.json"),
        ok("cat ui/tsconfig.json"),
        ok("cat .claude/settings.json"),
        ok("cat pleroma/src/config.zig"),
    });
}

test "gh workflow run, run cancel and rerun, pr close and update-branch go through Pleroma" {
    try expectRows(&.{
        d("gh workflow run ci.yml", .gh_action),
        d("gh workflow run ci.yml --ref feat/x -f level=2", .gh_action),
        d("gh -R acme/widgets workflow run ci.yml", .gh_action),
        d("gh workflow run ci.yml -R acme/widgets", .gh_action),
        d("gh run cancel 4242", .gh_action),
        d("gh --repo acme/widgets run cancel 4242", .gh_action),
        d("gh run cancel 4242 --repo=acme/widgets", .gh_action),
        d("gh run rerun 4242 --failed", .gh_action),
        d("gh -R acme/widgets run rerun 4242 --debug", .gh_action),
        d("gh run rerun --job 77 -R acme/widgets", .gh_action),
        // A value option between the group and the verb.
        d("gh run -j 77 rerun", .gh_action),
        d("gh workflow -r main run ci.yml", .gh_action),
        d("gh pr close 12", .gh_action),
        d("gh pr close 12 -d", .gh_action),
        d("gh pr close 12 --delete-branch -R acme/widgets", .gh_action),
        d("gh -R acme/widgets pr close 12", .gh_action),
        d("gh pr update-branch 12", .gh_action),
        d("gh pr update-branch 12 --rebase -R acme/widgets", .gh_action),
        d("gh -R acme/widgets pr update-branch", .gh_action),
        // However the command is dressed.
        d("bash -c 'gh run cancel 4242'", .gh_action),
        d("cd x && gh pr close 12", .gh_action),
        d("\"$G\" run rerun 4242", .gh_action),
        // A comment on close is still a comment.
        d("gh pr close 12 --comment bye", .comment),
        // A verb only known when it runs may be one of them.
        d("gh run $V 4242", .unreadable),
        d("gh workflow $V ci.yml", .unreadable),
        // A program only known when it runs is tried as gh, so a verb only known then is too.
        d("\"$DOCKER\" run \"$IMG\"", .unreadable),
        // The rest of these groups stays free.
        ok("gh pr create --fill"),
        ok("gh pr ready 12"),
        ok("gh pr edit 12 --add-label bug"),
        ok("gh run list"),
        ok("gh run view 4242 --log"),
        ok("gh run watch 4242"),
        ok("gh workflow list"),
        ok("gh workflow view ci.yml"),
        ok("gh -R acme/widgets run list"),
        ok("\"$BUN\" run test"),
        ok("npm run build"),
        ok("docker run --rm img"),
    });
}

test "deep nesting is unreadable, not a crash" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    for ([_][]const u8{ "$(", "\"${a:-", "\"$(" }) |open| {
        var cmd: std.ArrayList(u8) = .empty;
        try cmd.appendSlice(a, "echo ");
        for (0..5000) |_| try cmd.appendSlice(a, open);
        try cmd.appendSlice(a, "gh pr view 1");
        const got = try classify.classify(a, cmd.items, &protected);
        try testing.expect(got == .deny and got.deny == .unreadable);
    }
}

test "a wide command stays cheap" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const io = testing.io;
    const Case = struct { head: []const u8 = "", word: []const u8, times: usize, tail: []const u8, want: Verdict };
    const cases = [_]Case{
        // Every eval is a reading of the rest: without a budget this doubles per
        // word. Past the nesting cap or the budget it fails closed, whatever the
        // rest says, even a name split by quotes or escapes.
        .{ .word = "eval ", .times = 40, .tail = "true", .want = .{ .deny = .unreadable } },
        .{ .word = "eval ", .times = 40, .tail = "gh pr view 1", .want = .{ .deny = .unreadable } },
        .{ .word = "eval ", .times = 40, .tail = "true; g''h pr merge 1", .want = .{ .deny = .unreadable } },
        .{ .word = "eval ", .times = 40, .tail = "true; g\\h pr merge 1", .want = .{ .deny = .unreadable } },
        .{ .word = "eval ", .times = 40, .tail = "true; $'\\x67it' push origin v1", .want = .{ .deny = .unreadable } },
        .{ .word = "eval ", .times = 40, .tail = "true; p''leroma approve 1", .want = .{ .deny = .unreadable } },
        // Substitutions nested past the cap, then a quote-split name.
        .{ .head = "echo ", .word = "$(echo ", .times = 20, .tail = "x)))))))))))))))))))); g''h pr merge 1", .want = .{ .deny = .unreadable } },
        // The same, two variable shells deep: the lost place is passed up.
        .{ .head = "\"$A\" -c '\"$B\" -c \"echo ", .word = "\\$(echo ", .times = 20, .tail = "x)))))))))))))))))))); g\\h pr merge 1\"'", .want = .{ .deny = .unreadable } },
        // Each wrapper reading walks the rest: quadratic, so the budget runs out after the first reading found the merge.
        .{ .word = "nohup ", .times = 2000, .tail = "gh pr merge 1", .want = .{ .deny = .merge } },
        // A long plain command is not wide: it stays within the budget.
        .{ .head = "git add ", .word = "f.txt ", .times = 5000, .tail = "&& git push origin feat/x", .want = .{ .resolve = &.{.{ .remote = "origin", .src = "feat/x", .lease = false }} } },
        // Each "((" is tried as arithmetic to the end of the text: charged to the budget.
        .{ .word = "((", .times = 60000, .tail = "", .want = .{ .deny = .unreadable } },
        // Each relative cd joins onto the path before it: charged to the budget.
        .{ .word = "cd a; ", .times = 20000, .tail = "git push", .want = .{ .deny = .unreadable } },
        // Each "{" looks ahead for a brace list: charged to the budget too.
        .{ .word = "{", .times = 60000, .tail = "", .want = .{ .deny = .unreadable } },
    };
    for (cases) |case| {
        var cmd: std.ArrayList(u8) = .empty;
        try cmd.appendSlice(a, case.head);
        for (0..case.times) |_| try cmd.appendSlice(a, case.word);
        try cmd.appendSlice(a, case.tail);
        const t0 = std.Io.Clock.awake.now(io).toMilliseconds();
        const got = try classify.classify(a, cmd.items, &protected);
        const ms = std.Io.Clock.awake.now(io).toMilliseconds() - t0;
        if (!same(got, case.want) or ms > 1000) {
            std.debug.print("\n{s} x{d} {s}: want {s}, got {s} in {d} ms\n", .{ case.word, case.times, case.tail, try show(a, case.want), try show(a, got), ms });
            return error.TestUnexpectedResult;
        }
    }
}

test "known evasions it doesn't catch, written down" {
    // Each of these reaches GitHub, or reads the gate's files, and passes the
    // classifier today. They are listed in classify.zig's header; a row that
    // starts failing means a hole closed, so move it to the tables above.
    try expectRows(&.{
        ok("gh pm 1"), // a gh alias
        ok("git p origin main"), // a git alias
        ok("./merge.sh"),
        ok("python -c \"import os; os.system('gh pr merge 1')\""),
        ok("echo 'gh pr merge 1' | sh"),
        ok("CMD='gh pr merge 1'; $CMD"),
        ok("watch -n 60 'gh pr merge 1'"),
        ok("curl -X PUT -H \"Authorization: token $(gh auth token)\" https://api.github.com/repos/acme/widgets/pulls/1/merge"),
        ok("gh alias set pm 'pr merge'"),
        ok("git config alias.p push"),
        ok("make release"),
        ok("echo '-X PUT' | xargs gh api repos/acme/widgets/pulls/1/merge"),
        ok("gh api $FLAGS repos/acme/widgets/pulls/1/merge"),
        ok("ssh host 'gh pr merge 1'"),
        ok("hub api -X PUT repos/acme/widgets/pulls/1/merge"),
        ok("pwsh -c \"& {gh pr merge 1}\""),
        ok("pwsh -EncodedCommand ZwBoACAAcAByACAAbQBlAHIAZwBlACAAMQA="),
        ok("cmd //c g^h pr merge 1"),
        ok("find . -exec \"$G\" pr merge 1 \\;"),
        ok("caffeinate xargs \"$G\" pr merge 1"),
        ok("stdbuf -oL \"$G\" pr merge 1"), // a variable program after a wrapper it doesn't read
        ok("pwsh -c \"C:\\tools\\gh.exe pr merge 1\""), // a PowerShell backslash path
        r("git push --delete origin v1", &.{.{ .remote = "origin", .src = "v1", .lease = false, .check = .remote_branch }}), // the hook allows it when a stale refs/remotes/origin/v1 exists
        ok("x='a[$(gh pr merge 1)]'; echo $((x))"), // arithmetic evaluates the subscript held in x
        // A quoted keyword closes the compound for the cd scoping, which reads words after quote removal:
        // bash never runs this cd, but the push is placed in ../o.
        r("if false; then 'fi'; cd ../o; fi; git push origin HEAD", &.{.{ .remote = "origin", .src = "HEAD", .lease = false, .dir = "../o" }}),
        ok("sh <<'EOF'\necho $'\\' ; g\\h pr merge 1 ; echo \\'\nEOF"), // dash has no $'...': its quotes fall elsewhere
        ok("cat ~/.local/share/pleroma/server.js?n"),
        ok("cat ~/.local/share/pleroma/server.$EXT"),
        // The hook judges a push on the repo as it is before the command runs. A program or
        // script run earlier on the line may move the branch or the config; a folder removed
        // earlier fails the cd the hook found; a tag fetched earlier isn't local yet.
        r("./switch-branch.sh && git push", &.{.{ .remote = null, .src = "HEAD", .lease = false, .bare = true }}),
        r("rm -rf ../w; cd ../w; git push", &.{.{ .remote = null, .src = "HEAD", .lease = false, .dir = "../w", .bare = true }}),
        r("git fetch upstream && git push origin v9:v9", &.{.{ .remote = "origin", .src = "v9", .lease = false, .check = .src_tag }}),
        // The gate's files named from a folder a cd reached, or past a variable with the name quoted apart.
        ok("cd ~/.local/share/pleroma && sed -i s/a/b/ config.json"),
        ok("cat $PLEROMA_DATA/conf''ig.json"),
    });
}

test "branchProtected matches patterns with '*'" {
    try testing.expect(classify.branchProtected("main", &protected));
    try testing.expect(classify.branchProtected("master", &protected));
    try testing.expect(classify.branchProtected("release/2.1", &protected));
    try testing.expect(classify.branchProtected("release/2.1/hotfix", &protected));
    try testing.expect(classify.branchProtected("refs/heads/main", &protected));
    try testing.expect(classify.branchProtected("Main", &protected));
    try testing.expect(!classify.branchProtected("release", &protected));
    try testing.expect(!classify.branchProtected("mainline", &protected));
    try testing.expect(!classify.branchProtected("feat/main", &protected));
    try testing.expect(!classify.branchProtected("main", &.{}));
    try testing.expect(classify.branchProtected("anything", &.{"*"}));
    try testing.expect(classify.branchProtected("hotfix-12", &.{"hot*-*"}));
}

test "every shape has deny copy for both cuts" {
    const tools = [_]struct { Shape, []const u8 }{
        .{ .merge, "pleroma_merge" },
        .{ .comment, "pleroma_comment" },
        .{ .review, "pleroma_review" },
        .{ .release, "pleroma_release" },
        .{ .api_write, "pleroma_api" },
        .{ .graphql_file, "pleroma_api" },
        .{ .force_push, "pleroma_push" },
        .{ .protected_push, "pleroma_push" },
        .{ .tag_push, "pleroma_tag" },
        .{ .delete_protected, "pleroma_api" },
        .{ .gh_action, "pleroma_gh" },
    };
    for (tools) |t| {
        const with = classify.denyReason(t[0], true);
        try testing.expect(std.mem.find(u8, with, t[1]) != null);
        try testing.expect(std.mem.find(u8, with, "pleroma_send") != null);
    }
    for (std.enums.values(Shape)) |s| {
        try testing.expect(classify.denyReason(s, true).len > 0);
        const without = classify.denyReason(s, false);
        try testing.expect(without.len > 0);
        // Cut A ships before the request tools exist.
        try testing.expect(std.mem.find(u8, without, "pleroma_") == null);
    }
    try testing.expect(std.mem.find(u8, classify.denyReason(.graphql_file, false), "-f query=") != null);
    try testing.expect(std.mem.find(u8, classify.denyReason(.unreadable, true), "simpler commands") != null);
    // pleroma_push takes lease, the full commit id the remote branch must be at.
    const lease = classify.denyReason(.force_push, true);
    try testing.expect(std.mem.find(u8, lease, "force set to lease") == null);
    try testing.expect(std.mem.find(u8, lease, "full commit id") != null);
    for ([_]bool{ true, false }) |cut_b| {
        const gate = classify.denyReason(.gate_control, cut_b);
        for ([_][]const u8{ "config.json", "gh auth", "settings" }) |s| try testing.expect(std.mem.find(u8, gate, s) != null);
    }
}
