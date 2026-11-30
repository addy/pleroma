//! The approval gate's classifier (spec 2026-11-30 §3): reads a shell command
//! an agent wants to run and says whether it would take a gated action on
//! GitHub. It is pure, with no I/O; the Bash hook runs it on every command, so
//! a gated shape it misses reaches GitHub.
//!
//! It reads the command the way bash would, as far as a plain scanner can:
//! quotes and escapes, line continuations, `&&`, `||`, `;`, `|`, `|&`, `&` and
//! newlines, `( )` and `{ }` groups, keywords, redirections, comments,
//! heredocs and here-strings. It goes into `$(...)`, backticks, `<(...)`, the
//! script strings of bash, sh, zsh and the other shells, `eval`, and a
//! heredoc or here-string fed to a shell. Every word of a simple command is
//! tried as the start of a command, so `find . -exec gh pr merge 1 \;` and
//! wrappers it doesn't know are caught; the options of env, sudo, timeout,
//! time, nice, nohup, command, builtin, exec and xargs are read. The command
//! name is the file name, without .exe, in any letter case.
//!
//! A word bash only knows when it runs (a variable, a substitution, a glob, a
//! brace list, xargs' input) is dynamic. A dynamic word in a place that decides
//! the shape denies as unreadable. A dynamic name as a command's first
//! program is tried as gh, git, pleroma and a shell, and as its literal
//! pieces. It denies on a definite shape, on unreadable once a reading reached
//! a gated verb (git push, gh api), and on a push git would have to place, so
//! `"$ZIG" build` passes and `"$DOCKER" push img` doesn't.
//!
//! A quote or substitution that doesn't close (bash rejects it too) denies as
//! unreadable when gh, git or pleroma appears in the text. Nesting deeper than
//! max_depth, a heredoc delimiter the scanner can't read, arithmetic in an
//! unquoted heredoc body, or a command wide enough to spend the work budget
//! denies as unreadable whatever the text says: the scanner may have skipped
//! commands bash runs. Arithmetic (`$((...))`, `((...))`, `$[...]`) is read as
//! bash reads it: a `<<` in it is a shift, not a heredoc, and a substitution in
//! it runs even inside single quotes. sh and dash read `((...))` as two
//! subshells and `$[` as text, so a script for any shell but bash or zsh (or
//! one only known when it runs) that bash would read arithmetic in is read a
//! second time, as they read it.
//!
//! The hook judges a push git has to place on the repo as it is before the command
//! runs. So such a push denies as push_alone when anything on the line, nested strings
//! included, may change that first: a git command but add, commit, status, diff, log,
//! show, fetch, pull, stash, restore, rm, mv, rev-parse, merge, rebase without a branch
//! operand or -x, ls-files, blame, grep and push (git stash branch, and a fetch or pull
//! refspec with a colon, count too); gh pr checkout; a function definition, a case
//! statement, shopt, alias, enable or trap; a cd or pushd option but -L and -P; env -C,
//! env -i, sudo and doas; HOME, XDG_CONFIG_HOME, CDPATH or a GIT_* variable set
//! (${CDPATH:=x} too), unset or named; a program only known when it runs; or a push
//! reached through a program the classifier doesn't know (`caffeinate git push`). The
//! strings of git submodule foreach, rebase -x and trap are read as scripts, run elsewhere.
//!
//! Known evasions it doesn't catch (pinned by a test):
//! - gh and git aliases (`gh alias set`, `git config alias.*`), and git config set
//!   by an earlier command that changes what a plain push sends (`push.followTags`,
//!   a `+` refspec in `remote.<name>.push`).
//! - scripts, Makefiles and other interpreters (`./merge.sh`, `python -c`), and
//!   code piped into a shell (`... | sh`); and such a program run earlier on the
//!   line, which may move the branch or git's config before the push the hook judged
//!   (`./switch.sh && git push`).
//! - a whole command held in a variable (`$CMD`), and gh api flags that arrive
//!   through a variable or xargs' input.
//! - strings run by other programs (`watch '...'`, `ssh host '...'`).
//! - the API reached without gh (curl with `gh auth token`, hub).
//! - PowerShell's and cmd's own syntax inside pwsh, powershell or cmd strings
//!   (backslash paths, script blocks, -EncodedCommand, ^ escapes).
//! - a command name held in a variable anywhere but a command's first program:
//!   after a wrapper the classifier doesn't read, `find -exec`, or an xargs that
//!   isn't first (`stdbuf -oL "$G" pr merge 1`, `caffeinate xargs "$G" pr merge`).
//! - a remote tag deleted, or overwritten by a lease force-push, through a
//!   bare name that a stale remote-tracking branch also has (`--delete v1` or
//!   `--force-with-lease=v1:<sha> origin main:v1` with refs/remotes/origin/v1
//!   left from a deleted branch). With no remote-tracking ref of that name, the
//!   hook denies it.
//! - the gate's files named through globs or variables (`server.js?n`, `server.$EXT`,
//!   `$PLEROMA_DATA/conf''ig.json`), or from a folder a cd reached
//!   (`cd ~/.local/share/pleroma && cat config.json`).
//! - a substitution held in a variable that arithmetic evaluates
//!   (`x='a[$(gh pr merge 1)]'; echo $((x))`).
//! - `$'...'` in a script for sh or dash, read as bash reads it: dash has no
//!   `$'...'`, so its quotes fall elsewhere and it may run a command bash
//!   reads as quoted text.
//! - a push's directory moved by an alias or a function from outside the
//!   command, GIT_DIR exported before the command, or a cd in a compound
//!   command whose keyword is quoted (`if false; then 'fi'; cd ../o; fi`): the
//!   cd scoping reads words after quote removal.
//! - a folder removed or replaced earlier on the line, so a cd into it fails and
//!   the shell stays put, though the hook found it (`rm -rf ../w; cd ../w; git push`).
//! - a tag fetched earlier on the line (`git fetch upstream && git push origin
//!   v9:v9`): the hook looks for the local tag before the fetch makes it.

const std = @import("std");
const Allocator = std.mem.Allocator;

const eql = std.mem.eql;
const eqlCi = std.ascii.eqlIgnoreCase;
const startsWith = std.mem.startsWith;

pub const Shape = enum { merge, comment, review, release, api_write, graphql_file, gh_action, force_push, protected_push, tag_push, delete_protected, gate_control, push_alone, unreadable };

/// A push only git can place: the hook asks git one question per query and
/// denies on the answer. The classifier has already denied any protected,
/// tag or forced destination it could see.
pub const PushQuery = struct {
    /// The remote operand as written (a name or a URL), or null for none.
    remote: ?[]const u8,
    /// The ref the check is about; see PushCheck. "HEAD" for a bare push.
    /// For push_target it may be a full branch ref (refs/heads/feat/x).
    src: []const u8,
    /// --force-with-lease or --force-if-includes was given (never for a delete).
    lease: bool,
    check: PushCheck = .push_target,
    /// The push names no refspec (git push, git push origin), so git picks
    /// what to push by push.default. False for an explicit HEAD, @ or name.
    bare: bool = false,
    /// The directory the push runs in, or null for the hook's cwd: from git
    /// -C (several compose as git composes them) and a cd or pushd earlier in
    /// the same shell, as bash scopes it (a subshell's, a substitution's, a
    /// pipeline's or a background job's cd stays in it). Relative to the
    /// hook's cwd or absolute, joined with '/', as the command wrote it (on
    /// Windows that may be Git Bash's /c/... form). Where the classifier can't be
    /// sure of it (a target only known when it runs, cd -, a cd that may not
    /// have run, eval, source, GIT_DIR), the push denies unreadable instead.
    /// A relative cd target is as written: if CDPATH is set in the
    /// environment, bash may find it elsewhere, so the hook should deny then.
    /// The hook must deny, for every check, when it can't run git in dir: a
    /// cd that failed left the shell where it was, which the classifier takes
    /// as safe only because the hook can't enter that directory either.
    dir: ?[]const u8 = null,
};

pub const PushCheck = enum {
    /// A push with no destination of its own: bare (git push, git push
    /// origin; see bare) or a refspec without a colon (feat/x, HEAD, v1.2,
    /// refs/heads/feat/x). Work out where git sends src, from
    /// branch.<b>.merge, push.default and the remote's push refspecs; a
    /// protected destination denies (force_push with lease, else
    /// protected_push), src being a local tag (refs/tags/<src>) denies
    /// tag_push, and a failed lookup denies unreadable.
    push_target,
    /// An explicit src:dst whose dst is a bare name, without force (git push
    /// origin v1:v1). dst was checked here, but git gives a bare dst src's
    /// kind: deny tag_push when src is a local tag (refs/tags/<src>), else
    /// allow.
    src_tag,
    /// A delete of a bare name (--delete <name>, :<name>), or a lease
    /// force-push to a bare dst (--force-with-lease origin main:<name>); src
    /// is that name. git matches it against the remote's refs, so it may be a
    /// remote tag. Allow only when refs/remotes/<remote>/<src> exists (a branch
    /// the remote is known to have) and src isn't protected; otherwise deny,
    /// force_push with lease and delete_protected without.
    remote_branch,
};

/// allow: nothing gated. deny: the first gated shape found, which beats any
/// resolve. resolve: nothing gated yet, but these pushes need git to place them.
pub const Verdict = union(enum) { allow, deny: Shape, resolve: []const PushQuery };

/// Stands in a word for a part bash only knows when it runs.
const dyn: u8 = 0;

/// How deeply substitutions and shell strings may nest.
const max_depth = 16;

/// The classifier's work budget, in bytes scanned and words read: a fixed
/// allowance plus a multiple of the command's length. Every reading of a
/// word as a command, and every shell string, eval or wrapper inside it,
/// multiplies the work, so a wide command (eval eval ... eval) could
/// otherwise take exponential time.
const work_base = 64 * 1024;
const work_per_byte = 8;

const Work = struct {
    left: usize,
    spent: bool = false,
    /// The line holds something that may change, before a push on it runs, what the
    /// hook judges that push on: the branch, git's config or refs, the folder, or the
    /// environment git reads. A push git has to place then denies (push_alone). It
    /// lives here because every reading shares the budget, the throwaway ones too.
    crowded: bool = false,

    /// Takes n units, or marks the budget spent and returns false.
    fn take(w: *Work, n: usize) bool {
        if (w.spent or n > w.left) {
            w.spent = true;
            return false;
        }
        w.left -= n;
        return true;
    }
};

/// Classifies one command line against the protected branch patterns.
/// Allocates only in arena; fails only when it runs out of memory.
pub fn classify(arena: Allocator, command: []const u8, protected: []const []const u8) !Verdict {
    if (namesGateFile(command)) return .{ .deny = .gate_control };
    var work: Work = .{ .left = work_base + work_per_byte * command.len };
    var c: Ctx = .{ .arena = arena, .protected = protected, .work = &work };
    try c.script(command, 0, false, .{});
    if (c.shape) |s| return .{ .deny = s };
    // Past the budget the reading is partial: fail closed.
    if (work.spent) return .{ .deny = .unreadable };
    if (c.queries.items.len == 0) return .allow;
    // The hook asks git where a push goes before the command runs, so the push must
    // run alone (final review C1).
    if (work.crowded) return .{ .deny = .push_alone };
    return .{ .resolve = c.queries.items };
}

/// Whether a branch, short or under refs/heads/, matches a protected pattern.
/// '*' matches any run of characters, '/' included; letters match ignoring
/// ASCII case.
pub fn branchProtected(branch: []const u8, protected: []const []const u8) bool {
    const b = shortBranch(branch);
    for (protected) |p| {
        if (p.len > 0 and glob(p, b)) return true;
    }
    return false;
}

/// The deny reason the hook prints for a shape. With tools (cut B) it names
/// the Pleroma tool an Archon calls and tells a Familiar to send its Archon the
/// action; without (cut A) the user does it by hand.
pub fn denyReason(shape: Shape, tools: bool) []const u8 {
    return switch (shape) {
        .merge => if (tools)
            "Merges go through Pleroma: an Archon calls pleroma_merge with the repo, PR number and method. A Familiar sends its Archon the exact merge with pleroma_send."
        else
            "Pleroma blocks merges for agents; the user merges by hand. Tell your Archon, or the user, which PR to merge and why.",
        .comment => if (tools)
            "Comments go through Pleroma: an Archon calls pleroma_comment with the repo, number and exact body. A Familiar sends its Archon the exact comment with pleroma_send."
        else
            "Pleroma blocks PR and issue comments for agents; the user posts them by hand. Tell your Archon, or the user, what to post where and why.",
        .review => if (tools)
            "Reviews go through Pleroma: an Archon calls pleroma_review with the repo, PR, event and body. A Familiar sends its Archon the exact review with pleroma_send."
        else
            "Pleroma blocks review submissions for agents; the user submits them by hand. Tell your Archon, or the user, what the review should say and why.",
        .release => if (tools)
            "Releases go through Pleroma: an Archon calls pleroma_release to create one, and pleroma_api to edit, upload to or delete one. A Familiar sends its Archon the exact action with pleroma_send."
        else
            "Pleroma blocks release changes for agents; the user makes them by hand. Tell your Archon, or the user, what to release and why.",
        .api_write => if (tools)
            "GitHub API writes go through Pleroma: an Archon calls pleroma_api with the repo, method, path and fields. A Familiar sends its Archon the exact call with pleroma_send; reads (-X GET, or a GraphQL query with no mutation) run as they are."
        else
            "Pleroma blocks GitHub API writes for agents; the user makes them by hand, so tell your Archon, or the user, what to change and why. Reads run as they are: -X GET, or a GraphQL query with no mutation.",
        .graphql_file => if (tools)
            "Pleroma can't check a GraphQL query read from a file, so inline it with -f query='...'. A query with no mutation runs; a mutation goes through pleroma_api, and a Familiar sends its Archon the exact call with pleroma_send."
        else
            "Pleroma can't check a GraphQL query read from a file, so inline it with -f query='...'. A query with no mutation runs; Pleroma blocks mutations for agents, so tell your Archon, or the user, what to change and why.",
        .gh_action => if (tools)
            "This gh command goes through Pleroma: call pleroma_gh with the repo and the exact arguments. A Familiar sends its Archon the exact command with pleroma_send."
        else
            "Pleroma blocks this gh command for agents (gh workflow run, run cancel, run rerun, pr close and pr update-branch); the user runs it by hand. Tell your Archon, or the user, the exact command, the repo and why.",
        .force_push => if (tools)
            "This force-push goes through Pleroma: an Archon calls pleroma_push with the cwd, the branch and lease, the full commit id the remote branch must be at. A Familiar sends its Archon the exact push with pleroma_send. A --force-with-lease push to a branch that isn't protected runs as it is."
        else
            "Pleroma blocks this force-push for agents; the user runs it by hand, so tell your Archon, or the user, what to push where and why. A --force-with-lease push to a branch that isn't protected runs as it is.",
        .protected_push => if (tools)
            "Pushes to a protected branch go through Pleroma: an Archon calls pleroma_push with the cwd and branch. A Familiar sends its Archon the exact push with pleroma_send."
        else
            "Pleroma blocks pushes to protected branches for agents; the user pushes them by hand, so tell your Archon, or the user, what to push and why. Feature branches push as usual.",
        .tag_push => if (tools)
            "Tags go through Pleroma: an Archon calls pleroma_tag with the cwd and tag, or pleroma_release for a release. A Familiar sends its Archon the exact tag with pleroma_send."
        else
            "Pleroma blocks pushing tags for agents; the user pushes them by hand. Tell your Archon, or the user, which tag to push and why.",
        .delete_protected => if (tools)
            "Deleting a protected branch goes through Pleroma: an Archon calls pleroma_api with method DELETE and the branch's git/refs path. A Familiar sends its Archon the exact action with pleroma_send."
        else
            "Pleroma blocks deleting protected branches for agents; the user does it by hand. Tell your Archon, or the user, which branch and why.",
        .gate_control => "The approval gate's controls are the user's: agents can't run pleroma approvals, approve, deny, revoke or answer, change gh's account (gh auth), or touch Pleroma's config.json, approvals.on, server.json or the agents' settings files.",
        // Unreadable in kind: the hook judges a push on the repo as it is before the command runs.
        .push_alone => "Run git push as a command of its own (no other git commands, folder changes or git settings on the same line).",
        .unreadable => "Pleroma couldn't read this command safely: a quote or substitution that doesn't close, a word only known when it runs, or an option that changes what git or gh does. Split it into simpler commands with plain words.",
    };
}

// ---------------------------------------------------------------------------
// Classifying the scanned commands.

/// What the classifier has found so far.
const Ctx = struct {
    arena: Allocator,
    protected: []const []const u8,
    /// Shared by every reading, including the throwaway ones.
    work: *Work,
    shape: ?Shape = null,
    /// The nesting cap was hit or the scanner lost its place.
    lost: bool = false,
    /// A reading reached a gated verb (git push, an alias set with -c, gh api),
    /// so a throwaway reading's unreadable counts.
    gated: bool = false,
    queries: std.ArrayList(PushQuery) = .empty,

    fn deny(c: *Ctx, s: Shape) void {
        if (c.shape == null) c.shape = s;
    }

    /// Classifies shell text: the whole command, or a string a shell runs.
    /// With sh, the shell may be sh or dash (or bash, as sh.exe is on Windows).
    /// It runs in dir.
    fn script(c: *Ctx, text: []const u8, depth: usize, sh: bool, dir: Dir) Allocator.Error!void {
        const first = c.queries.items.len;
        const arith = try c.scan(text, depth, sh, dir, false);
        // The two readings differ only from the first arithmetic bash took.
        if (!sh or !arith) return;
        const second = c.queries.items.len;
        _ = try c.scan(text, depth, sh, dir, true);
        try c.dedupe(first, second);
    }

    /// Scans text, as bash reads it or as sh and dash do, and classifies its
    /// commands. Says whether bash took a ((...)) or $[...] as arithmetic.
    fn scan(c: *Ctx, text: []const u8, depth: usize, sh: bool, dir: Dir, posix: bool) Allocator.Error!bool {
        if (!c.work.take(text.len + 1)) return false;
        if (depth > max_depth) {
            c.lose();
            return false;
        }
        var out: Out = .{};
        var s: Scan = .{ .arena = c.arena, .src = text, .out = &out, .work = c.work, .sh = sh, .posix = posix, .here = dir };
        try s.list(false);
        if (out.gate) {
            c.deny(.gate_control);
        } else if (out.lost) {
            // The scanner lost its place where bash wouldn't, so it may have
            // skipped commands bash runs: fail closed, whatever the text says.
            c.lose();
        } else if (out.broken and mentionsTool(text)) {
            // bash itself rejects a quote or substitution that doesn't close.
            c.deny(.unreadable);
        } else {
            for (out.cmds.items) |cmd| try c.command(cmd, depth);
        }
        return out.arith;
    }

    /// Drops each query the second reading of a script (from index second
    /// on) asked that the first (from first to second) already asked.
    fn dedupe(c: *Ctx, first: usize, second: usize) Allocator.Error!void {
        const qs = c.queries.items;
        if (!c.work.take(qs.len - first)) return;
        var asked: std.StringHashMapUnmanaged(void) = .empty;
        for (qs[first..second]) |q| try asked.put(c.arena, try queryKey(c.arena, q), {});
        var kept = second;
        for (second..qs.len) |k| {
            if (asked.contains(try queryKey(c.arena, qs[k]))) continue;
            qs[kept] = qs[k];
            kept += 1;
        }
        c.queries.shrinkRetainingCapacity(kept);
    }

    fn lose(c: *Ctx) void {
        c.lost = true;
        c.deny(.unreadable);
    }

    fn crowd(c: *Ctx) void {
        c.work.crowded = true;
    }

    /// Tries every word of a simple command as the start of a command.
    fn command(c: *Ctx, cmd: *const Cmd, depth: usize) Allocator.Error!void {
        for (cmd.words.items) |w| {
            if (touchesEnv(w)) c.crowd();
        }
        const seen = try c.arena.alloc(bool, cmd.words.items.len);
        @memset(seen, false);
        for (0..seen.len) |start| try c.reading(cmd, start, seen, depth);
    }

    /// Reads the words from start as a command: drops assignments, keywords
    /// and wrappers, then classifies the program they lead to. seen keeps each
    /// word from being classified as a program twice.
    fn reading(c: *Ctx, cmd: *const Cmd, start: usize, seen: []bool, depth: usize) Allocator.Error!void {
        // A push first reached past a word that is neither an assignment, a keyword nor a
        // wrapper read here runs through a program the classifier doesn't know
        // (caffeinate git push, find -exec git push), which may move it.
        const asked = c.queries.items.len;
        defer if (start != 0 and c.queries.items.len > asked) c.crowd();
        const words = cmd.words.items;
        var i = start;
        var input: Input = .{};
        while (i < words.len) {
            if (!c.work.take(1)) return;
            const w = words[i];
            if (isAssignment(w) or isKeyword(w)) {
                i += 1;
                continue;
            }
            const wrap = wrapperOf(commandName(w) orelse break) orelse break;
            // sudo and doas run it as another user, with that user's HOME and git config.
            if (wrap.as_user) c.crowd();
            i = try c.wrapper(wrap, words, i + 1, &input, depth, cmd.dir) orelse return;
        }
        if (i >= words.len or seen[i]) return;
        seen[i] = true;
        // A wrapper's chdir (env -C, sudo -D), or GIT_DIR or GIT_COMMON_DIR
        // set for the command (env's included), puts the push apart from
        // where the shell is.
        const elsewhere = input.moved or for (words[start..i]) |w| {
            if (setsRepo(w)) break true;
        } else false;
        if ((input.replace != null or input.tail) and !c.work.take(words.len - i)) return;
        const args = try input.apply(c.arena, words[i + 1 ..]);
        const name = if (input.replaces(words[i])) null else commandName(words[i]);
        if (name) |n| return c.program(n, args, cmd, depth, elsewhere);
        if (start != 0) return;
        // It may be git checkout, or a script that moves the branch.
        c.crowd();
        // A program only known when it runs denies on a definite shape from
        // any reading of it: as gh, git, pleroma or a shell, or with its
        // literal pieces as words (gh${IFS}pr${IFS}merge). A reading that
        // is a push git would have to place ($GIT push) is unreadable: the hook
        // can't resolve a push it can't name.
        for ([_][]const u8{ "gh", "git", "pleroma", "sh" }) |as| {
            var alt: Ctx = .{ .arena = c.arena, .protected = c.protected, .work = c.work };
            try alt.program(as, args, cmd, depth, elsewhere);
            if (c.otherwise(alt)) return;
        }
        var pieces: Cmd = .{ .stdin = cmd.stdin, .sh = cmd.sh, .dir = cmd.dir };
        var it = std.mem.tokenizeScalar(u8, words[i], dyn);
        while (it.next()) |p| try pieces.words.append(c.arena, p);
        if (pieces.words.items.len == 0) return;
        try pieces.words.appendSlice(c.arena, args);
        var alt: Ctx = .{ .arena = c.arena, .protected = c.protected, .work = c.work };
        try alt.command(&pieces, depth);
        _ = c.otherwise(alt);
    }

    /// Takes a result from a throwaway reading of a program only known when
    /// it runs, and says whether it took one: a definite shape; unreadable once
    /// the reading reached a gated verb ("$GIT" push origin "$B") or lost its
    /// place; or a push to place. An unreadable before any gated verb is noise
    /// ("$PY" -m pytest $ARGS read as gh).
    fn otherwise(c: *Ctx, alt: Ctx) bool {
        // A reading nested in this one may be throwaway too: pass these up.
        c.gated = c.gated or alt.gated;
        c.lost = c.lost or alt.lost;
        if (alt.shape) |s| {
            if (s != .unreadable or alt.gated or alt.lost) {
                c.deny(s);
                return true;
            }
        }
        if (alt.queries.items.len == 0) return false;
        c.deny(.unreadable);
        return true;
    }

    /// Steps over a wrapper's options to the command it runs, and returns
    /// that command's index, or null when there is none.
    fn wrapper(c: *Ctx, wrap: *const Wrapper, words: []const []const u8, from: usize, input: *Input, depth: usize, dir: Dir) Allocator.Error!?usize {
        var it: Opts = .{ .words = words, .i = from, .spec = wrap.spec };
        var operands = wrap.operands;
        // env -S strings, run once every option is read: a -C anywhere moves them.
        var split: std.ArrayList([]const u8) = .empty;
        const at: ?usize = while (it.next()) |t| {
            if (!c.work.take(1)) break null;
            const f = t.flag orelse {
                const w = t.value.?;
                // env - is env -i.
                if (wrap.kind == .env and eql(u8, w, "-")) {
                    c.crowd();
                    continue;
                }
                if (wrap.assign and isAssignment(w)) continue;
                if (operands > 0) {
                    operands -= 1;
                    continue;
                }
                if (wrap.kind == .xargs) input.tail = input.replace == null;
                break it.i - 1;
            };
            // env -C and sudo -D run the command in another directory.
            if (has(wrap.chdir, f)) {
                input.moved = true;
                c.crowd();
            }
            switch (wrap.kind) {
                .env => if (eql(u8, f, "S") or eql(u8, f, "split-string")) {
                    if (t.value) |v| try split.append(c.arena, v);
                } else if (eql(u8, f, "i") or eql(u8, f, "ignore-environment")) {
                    // HOME and the GIT_* variables go with the rest.
                    c.crowd();
                },
                .xargs => if (eql(u8, f, "I") or eql(u8, f, "J") or eql(u8, f, "i") or eql(u8, f, "replace")) {
                    const v = t.value orelse "";
                    input.replace = if (v.len > 0) v else "{}";
                },
                .other => {},
            }
        } else null;
        for (split.items) |v| try c.script(v, depth + 1, false, if (input.moved) Dir.lost else dir);
        return at;
    }

    /// Classifies a program by name.
    fn program(c: *Ctx, name: []const u8, args: []const []const u8, cmd: *const Cmd, depth: usize, elsewhere: bool) Allocator.Error!void {
        const shell = hasCi(&shells, name);
        const walks = shell or eqlCi(name, "gh") or eqlCi(name, "git") or eqlCi(name, "pleroma");
        // Only the programs that read their arguments cost work in proportion to them.
        if (walks and !c.work.take(args.len + 1)) return;
        if (eqlCi(name, "gh")) return c.gh(args);
        if (eqlCi(name, "git")) return c.git(args, cmd.dir, elsewhere, depth);
        if (eqlCi(name, "pleroma")) return c.pleroma(args);
        if (moves(name, args)) c.crowd();
        // The shell runs a trap's string itself, later.
        if (eql(u8, name, "trap")) for (args) |a| {
            if (a.len > 1 and a[0] == '-') continue;
            try c.script(a, depth + 1, cmd.sh, Dir.lost);
            break;
        };
        if (eqlCi(name, "eval")) {
            var len: usize = 0;
            for (args) |a| len += a.len + 1;
            if (!c.work.take(len)) return;
            // eval runs its text in the shell it is in.
            return c.script(try std.mem.join(c.arena, " ", args), depth + 1, cmd.sh, cmd.dir);
        }
        if (!shell) return;
        const sh = !hasCi(&arith_shells, name);
        // Any argument may be the script (bash -lc, sh -ec, cmd //c); a heredoc or here-string may be too.
        for (args) |a| {
            if (a.len == 0 or (a[0] != '-' and a[0] != '+')) try c.script(a, depth + 1, sh, cmd.dir);
        }
        if (cmd.stdin) |body| try c.script(body, depth + 1, sh, cmd.dir);
    }

    fn pleroma(c: *Ctx, args: []const []const u8) void {
        for (args) |a| {
            if (a.len > 1 and a[0] == '-') continue;
            if (isDyn(a)) return c.deny(.unreadable);
            if (hasCi(&gate_verbs, a)) c.deny(.gate_control);
            return;
        }
    }

    fn gh(c: *Ctx, args: []const []const u8) Allocator.Error!void {
        // Two readings of where the group and verb are: options never take the
        // next word but -R and --repo do, or (as cobra finds subcommands) every
        // option without '=' does.
        for ([_]bool{ false, true }) |greedy| {
            const at = ghOperands(args, greedy);
            const g = at[0] orelse continue;
            const group = args[g];
            if (isDyn(group)) {
                // Past gh's -R or --repo naming a repo, a group only known
                // when it runs may be pr.
                if (namesRepo(args[0..g])) c.gated = true;
                return c.deny(.unreadable);
            }
            if (eqlCi(group, "api")) {
                c.gated = true;
                try c.ghApi(args[g + 1 ..]);
                continue;
            }
            if (!hasCi(&gh_gated, group)) continue;
            c.gated = true; // its verb may merge, comment, review, release, sync, log in or run through pleroma_gh
            const verb = args[at[1] orelse continue];
            if (isDyn(verb)) return c.deny(.unreadable);
            // It checks the PR's branch out.
            if (eqlCi(group, "pr") and eqlCi(verb, "checkout")) c.crowd();
            if (ghShape(group, verb, args)) |s| return c.deny(s);
        }
    }

    fn ghApi(c: *Ctx, args: []const []const u8) Allocator.Error!void {
        var get = false;
        var write = false;
        var unknown_method = false;
        var input = false;
        var endpoint: ?[]const u8 = null;
        var fields: std.ArrayList(Field) = .empty;
        var it: Opts = .{ .words = args, .i = 0, .spec = gh_api_spec };
        while (it.next()) |t| {
            const f = t.flag orelse {
                if (endpoint == null) endpoint = t.value.?;
                continue;
            };
            if (eql(u8, f, "X") or eql(u8, f, "method")) {
                const m = t.value orelse continue;
                if (isDyn(m)) unknown_method = true else if (eqlCi(m, "GET")) get = true else write = true;
            } else if (eql(u8, f, "f") or eql(u8, f, "raw-field")) {
                if (t.value) |v| try fields.append(c.arena, .{ .typed = false, .text = v });
            } else if (eql(u8, f, "F") or eql(u8, f, "field")) {
                if (t.value) |v| try fields.append(c.arena, .{ .typed = true, .text = v });
            } else if (eql(u8, f, "input")) {
                input = true;
            }
        }
        if (unknown_method) return c.deny(.unreadable);
        if (write) return c.deny(.api_write);
        if (endpoint != null and eql(u8, endpoint.?, "graphql")) {
            if (graphqlShape(fields.items, input)) |s| c.deny(s);
            return;
        }
        // With fields or a body and no -X GET, gh sends a POST.
        if (!get and (fields.items.len > 0 or input)) c.deny(.api_write);
    }

    /// git run in from, or somewhere else (a wrapper's chdir, GIT_DIR or
    /// GIT_COMMON_DIR) when elsewhere.
    fn git(c: *Ctx, args: []const []const u8, from: Dir, elsewhere: bool, depth: usize) Allocator.Error!void {
        var i: usize = 0;
        var config = false;
        var alias = false;
        var dir = if (elsewhere) Dir.lost else from;
        while (i < args.len) {
            const a = args[i];
            if (a.len < 2 or a[0] != '-') break;
            // git prints its version, help or a path, and runs no subcommand.
            if (has(&git_exits, a) or startsWith(u8, a, "--list-cmds=")) return;
            i += 1;
            var setting: ?[]const u8 = null;
            if (eql(u8, a, "-c") or eql(u8, a, "--config-env")) {
                config = true;
                if (i < args.len) {
                    setting = args[i];
                    i += 1;
                }
            } else if (startsWith(u8, a, "--config-env=")) {
                config = true;
                setting = a["--config-env=".len..];
            } else if (eql(u8, a, "-C")) {
                if (i < args.len) {
                    if (!c.work.take(dir.cost(args[i]))) return;
                    dir = try dir.into(c.arena, args[i]);
                }
                i += 1;
            } else if (eql(u8, a, "--git-dir") or startsWith(u8, a, "--git-dir=")) {
                // The repository is named apart from where git runs.
                dir = Dir.lost;
                if (eql(u8, a, "--git-dir")) i += 1;
            } else if (has(&git_value_globals, a)) {
                i += 1;
            } else if (!has(&git_flag_globals, a) and !hasPrefix(&git_value_prefixes, a)) {
                // An alias set before it may stand for the command after it.
                if (alias) {
                    c.gated = true;
                    return c.deny(.unreadable);
                }
                // Its subcommand can't be placed, so it may be one that moves the branch.
                c.crowd();
                return c.unknownGlobal(args[i..]);
            }
            // An alias set here may stand for push.
            if (setting) |v| {
                if (setsAlias(v)) alias = true;
            }
        }
        if (i >= args.len) return;
        const sub = args[i];
        // A subcommand only known when it runs may be push; so may an alias.
        if (alias or isDyn(sub)) c.gated = true;
        if (isDyn(sub) or alias) return c.deny(.unreadable);
        if (eqlCi(sub, "push")) {
            c.gated = true;
            return c.push(args[i + 1 ..], config, dir);
        }
        return c.gitOther(sub, args[i + 1 ..], depth);
    }

    /// A git subcommand other than push. subtree push, send-pack and http-push push by ways
    /// the classifier doesn't read. git runs the strings given to submodule foreach and to
    /// rebase's -x as shell scripts, in folders (and on a HEAD) of its own. Any subcommand
    /// but those that leave the branch, git's config and the refs a push is judged on as
    /// they were crowds the line.
    fn gitOther(c: *Ctx, sub: []const u8, args: []const []const u8, depth: usize) Allocator.Error!void {
        if (eqlCi(sub, "send-pack") or eqlCi(sub, "http-push") or (eqlCi(sub, "subtree") and hasCi(args, "push"))) {
            c.gated = true;
            return c.deny(.unreadable);
        }
        if (eqlCi(sub, "submodule")) try c.foreach(args, depth);
        const keeps = if (eqlCi(sub, "rebase")) try c.rebase(args, depth) else gitKeeps(sub, args);
        if (!keeps) c.crowd();
    }

    /// git submodule [options] foreach [--recursive] <command>: the command runs through
    /// the shell in each submodule.
    fn foreach(c: *Ctx, args: []const []const u8, depth: usize) Allocator.Error!void {
        var k: usize = 0;
        while (k < args.len and args[k].len > 1 and args[k][0] == '-') k += 1;
        if (k >= args.len or !eqlCi(args[k], "foreach")) return;
        for (args[k + 1 ..]) |a| {
            if (a.len == 0 or a[0] != '-') try c.script(a, depth + 1, true, Dir.lost);
        }
    }

    /// Reads git rebase's -x and --exec strings as scripts (each runs through the shell,
    /// on a commit being rebased), and says whether the rebase leaves HEAD on its branch:
    /// no exec, and no <branch> operand (the second operand, or the first after --root),
    /// which rebase checks out first.
    fn rebase(c: *Ctx, args: []const []const u8, depth: usize) Allocator.Error!bool {
        var keeps = true;
        var root = false;
        var operands: usize = 0;
        var operands_only = false;
        var i: usize = 0;
        while (i < args.len) {
            const a = args[i];
            i += 1;
            // A word only known when it runs may be several operands.
            if (isDyn(a)) keeps = false;
            if (operands_only or a.len < 2 or a[0] != '-') {
                operands += 1;
                continue;
            }
            if (eql(u8, a, "--")) {
                operands_only = true;
                continue;
            }
            if (a[1] == '-') {
                const body = a[2..];
                const eq = std.mem.findScalar(u8, body, '=');
                const name = body[0 .. eq orelse body.len];
                // git takes an unambiguous prefix: --ex is --exec.
                if (name.len > 0 and startsWith(u8, "exec", name)) {
                    keeps = false;
                    const v = if (eq) |e| body[e + 1 ..] else if (i < args.len) next: {
                        i += 1;
                        break :next args[i - 1];
                    } else continue;
                    try c.script(v, depth + 1, true, Dir.lost);
                } else if (eql(u8, name, "root")) {
                    root = true;
                } else if (eq == null and has(&rebase_values, name)) {
                    i += 1;
                }
                continue;
            }
            // A cluster of short options; -x, -s, -X and -C take the rest, or the next word.
            for (a[1..], 1..) |f, k| {
                if (std.mem.findScalar(u8, "xsXC", f) == null) continue;
                const v = if (k + 1 < a.len) a[k + 1 ..] else if (i < args.len) next: {
                    i += 1;
                    break :next args[i - 1];
                } else break;
                if (f == 'x') {
                    keeps = false;
                    try c.script(v, depth + 1, true, Dir.lost);
                }
                break;
            }
        }
        return keeps and operands <= @as(usize, if (root) 0 else 1);
    }

    /// After an option git doesn't take before its subcommand, git refuses
    /// the command, or (a git newer than these lists) the option takes a
    /// value, so the subcommand can't be placed. A push anywhere after it,
    /// or an alias set after it, is unreadable; so, short of a gated verb, is
    /// a word only known when it runs, which a variable program's reading
    /// ("$PY" -u "$SCRIPT") ignores.
    fn unknownGlobal(c: *Ctx, rest: []const []const u8) void {
        for (rest, 0..) |w, k| {
            const next = if (k + 1 < rest.len) rest[k + 1] else "";
            const sets = if (eql(u8, w, "-c") or eql(u8, w, "--config-env"))
                k + 1 < rest.len and setsAlias(next)
            else if (startsWith(u8, w, "--config-env="))
                setsAlias(w["--config-env=".len..])
            else
                false;
            if (!sets and !eqlCi(w, "push")) continue;
            c.gated = true;
            return c.deny(.unreadable);
        }
        for (rest) |w| {
            if (isDyn(w)) return c.deny(.unreadable);
        }
    }

    fn push(c: *Ctx, args: []const []const u8, config: bool, dir: Dir) Allocator.Error!void {
        // Config given on the command line can change what a push sends.
        if (config) return c.deny(.unreadable);
        var p: PushFlags = .{};
        var operands: std.ArrayList([]const u8) = .empty;
        var i: usize = 0;
        var operands_only = false;
        while (i < args.len) {
            const a = args[i];
            i += 1;
            if (isDyn(a)) return c.deny(.unreadable);
            if (operands_only or a.len < 2 or a[0] != '-') {
                try operands.append(c.arena, a);
                continue;
            }
            if (eql(u8, a, "--")) {
                operands_only = true;
                continue;
            }
            if (a[1] == '-') {
                const body = a[2..];
                const eq = std.mem.findScalar(u8, body, '=');
                const name = body[0 .. eq orelse body.len];
                // A negation never adds a force, a tag, a delete or a branch.
                if (startsWith(u8, name, "no-")) continue;
                switch (pushOption(name)) {
                    .unknown => {},
                    // git refuses an ambiguous abbreviation too.
                    .ambiguous => return c.deny(.unreadable),
                    .found => |o| {
                        // Any value but no pushes submodules' commits too, from repos the
                        // hook doesn't look at.
                        if (o.effect == .recurse) {
                            const v = if (eq) |e| body[e + 1 ..] else if (i < args.len) args[i] else "";
                            if (!eql(u8, v, "no")) return c.deny(.unreadable);
                        }
                        p.set(o.effect);
                        if (o.value and eq == null) i += 1;
                    },
                }
                continue;
            }
            // A cluster of short options; -o takes the rest, or the next word.
            for (a[1..], 1..) |f, k| switch (f) {
                'f' => p.force = true,
                'd' => p.delete = true,
                'o' => {
                    if (k + 1 == a.len) i += 1;
                    break;
                },
                else => {},
            };
        }
        if (p.repo) return c.deny(.unreadable);

        const ops = operands.items;
        const remote: ?[]const u8 = if (ops.len > 0) ops[0] else null;
        const refs = if (ops.len > 1) ops[1..] else ops[0..0];
        var found: Found = .{};
        var queries: std.ArrayList(PushQuery) = .empty;
        var k: usize = 0;
        while (k < refs.len) : (k += 1) {
            const ref = refs[k];
            if (eql(u8, ref, "tag")) {
                found.tag = true;
                k += 1;
                continue;
            }
            if (p.delete) {
                try c.deletion(&found, &queries, remote, if (startsWith(u8, ref, "+")) ref[1..] else ref);
                continue;
            }
            var body = ref;
            if (body.len > 0 and body[0] == '+') {
                found.plus = true;
                body = body[1..];
            }
            if (std.mem.findScalar(u8, body, ':')) |colon| {
                const src = body[0..colon];
                const dst = body[colon + 1 ..];
                if (src.len == 0 and dst.len == 0) {
                    found.protected = true; // ":" pushes every matching branch
                    continue;
                }
                if (src.len == 0) {
                    try c.deletion(&found, &queries, remote, dst);
                    continue;
                }
                if (dst.len > 0) {
                    found.destination(dst, p.lease, c.protected);
                    // A destination without refs/ is matched against the
                    // remote's refs, or else takes src's kind.
                    if (!startsWith(u8, dst, "refs/")) {
                        if (isTagRef(src)) {
                            found.tag = true;
                        } else if (p.lease) {
                            try remoteBranch(c.arena, &found, &queries, remote, dst, true);
                        } else if (mayBeTag(src)) {
                            try queries.append(c.arena, .{ .remote = remote, .src = src, .lease = false, .check = .src_tag });
                        }
                    }
                    continue;
                }
                body = src; // "src:" goes where a bare src goes
            }
            if (isTagRef(body) or hasStar(body) or branchProtected(body, c.protected)) {
                found.destination(body, p.lease, c.protected);
                continue;
            }
            // A full ref that isn't a tag, protected or a branch: its
            // destination is its own name. A branch's (refs/heads/x) may be
            // sent elsewhere, by push.default=upstream or a remote's push
            // refspecs, so the hook places it.
            if (startsWith(u8, body, "refs/") and !startsWith(u8, body, "refs/heads/")) continue;
            try queries.append(c.arena, .{ .remote = remote, .src = if (eql(u8, body, "@")) "HEAD" else body, .lease = p.lease });
        }
        if (p.mirror or p.force or found.plus or found.lease_protected) return c.deny(.force_push);
        if (p.prune or found.delete_protected) return c.deny(.delete_protected);
        if (p.tags or found.tag) return c.deny(.tag_push);
        if (p.all or found.protected) return c.deny(.protected_push);
        if (found.unreadable) return c.deny(.unreadable);
        if (refs.len == 0 and !p.delete) try queries.append(c.arena, .{ .remote = remote, .src = "HEAD", .lease = p.lease, .bare = true });
        if (queries.items.len == 0) return;
        // The hook asks git where the push runs, so it must know where that is.
        if (dir.unknown) return c.deny(.unreadable);
        for (queries.items) |*q| q.dir = dir.path;
        try c.queries.appendSlice(c.arena, queries.items);
    }

    /// A name a push deletes: a tag ref is a tag change, a protected branch
    /// denies, a full ref is what it says, and a bare name is matched
    /// against the remote's refs, so the hook checks it is a remote branch.
    fn deletion(c: *Ctx, found: *Found, queries: *std.ArrayList(PushQuery), remote: ?[]const u8, name: []const u8) Allocator.Error!void {
        if (isTagRef(name)) {
            found.tag = true;
        } else if (hasStar(name) or branchProtected(name, c.protected)) {
            found.delete_protected = true;
        } else if (!startsWith(u8, name, "refs/")) {
            try remoteBranch(c.arena, found, queries, remote, name, false);
        }
    }
};

/// xargs' effect on the command it runs: its replace string stands as dyn,
/// and without one its input lands after the arguments.
const Input = struct {
    replace: ?[]const u8 = null,
    tail: bool = false,
    /// A wrapper's chdir option (env -C, sudo -D): the command runs elsewhere.
    moved: bool = false,

    fn replaces(in: Input, w: []const u8) bool {
        const r = in.replace orelse return false;
        return std.mem.find(u8, w, r) != null;
    }

    fn apply(in: Input, arena: Allocator, args: []const []const u8) Allocator.Error![]const []const u8 {
        if (in.replace == null and !in.tail) return args;
        var out: std.ArrayList([]const u8) = .empty;
        for (args) |a| {
            try out.append(arena, if (in.replaces(a)) try std.mem.replaceOwned(u8, arena, a, in.replace.?, &.{dyn}) else a);
        }
        if (in.tail) try out.append(arena, &.{dyn});
        return out.items;
    }
};

const WrapKind = enum { env, xargs, other };

/// A program that runs the command after its options.
const Wrapper = struct {
    name: []const u8,
    kind: WrapKind = .other,
    spec: Spec = .{},
    /// Operands before the command (timeout's duration).
    operands: u8 = 0,
    /// Whether NAME=value words may come before the command.
    assign: bool = false,
    /// Options that run the command in another directory.
    chdir: []const []const u8 = &.{},
    /// It runs the command as another user.
    as_user: bool = false,
};

const wrappers = [_]Wrapper{
    .{ .name = "env", .kind = .env, .spec = .{ .short_val = "uCPS", .long_val = &.{ "unset", "chdir", "split-string" } }, .assign = true, .chdir = &.{ "C", "chdir" } },
    .{ .name = "sudo", .spec = .{ .short_val = "ugCDhprtUTR", .long_val = &.{ "user", "group", "close-from", "chdir", "host", "prompt", "role", "type", "other-user", "command-timeout", "chroot" } }, .assign = true, .chdir = &.{ "D", "chdir" }, .as_user = true },
    .{ .name = "doas", .spec = .{ .short_val = "uC" }, .as_user = true },
    .{ .name = "timeout", .spec = .{ .short_val = "sk", .long_val = &.{ "signal", "kill-after" } }, .operands = 1 },
    .{ .name = "time", .spec = .{ .short_val = "of", .long_val = &.{ "output", "format" } } },
    .{ .name = "nice", .spec = .{ .short_val = "n", .long_val = &.{"adjustment"} } },
    .{ .name = "nohup" },
    .{ .name = "command" },
    .{ .name = "builtin" },
    .{ .name = "exec", .spec = .{ .short_val = "a" } },
    .{ .name = "xargs", .kind = .xargs, .spec = .{ .short_val = "adEILnPsJRS", .short_opt = "eil", .long_val = &.{ "arg-file", "delimiter", "max-args", "max-procs", "max-chars", "process-slot-var" } } },
};

fn wrapperOf(name: []const u8) ?*const Wrapper {
    for (&wrappers) |*w| {
        if (eqlCi(w.name, name)) return w;
    }
    return null;
}

/// Programs whose arguments, heredoc or here-string may be a script.
const shells = [_][]const u8{ "bash", "sh", "zsh", "dash", "ksh", "mksh", "ash", "fish", "pwsh", "powershell", "cmd" };
/// Shells that read ((...)) and $[...] as arithmetic. The scripts of the
/// others are also read as sh and dash read them.
const arith_shells = [_][]const u8{ "bash", "zsh" };

/// Words that start a command without being one.
const keywords = [_][]const u8{ "!", "{", "}", "if", "then", "elif", "else", "fi", "do", "done", "while", "until" };

/// pleroma subcommands that work the gate.
const gate_verbs = [_][]const u8{ "approvals", "approve", "deny", "revoke", "answer" };

/// Builtins that may move the shell: cd and pushd to a target, the rest
/// somewhere the classifier doesn't follow.
const dir_changers = [_][]const u8{ "cd", "pushd", "popd", "eval", "source", "." };
/// Words that open and close a compound command, whose body may not run.
const compound_opens = [_][]const u8{ "if", "while", "until", "for", "select", "case", "{", "function" };
const compound_closes = [_][]const u8{ "fi", "done", "esac", "}" };
/// Words before a builtin that still run it in this shell.
const shell_prefixes = [_][]const u8{ "time", "command", "builtin" };

/// git subcommands that leave the branch HEAD is on, git's config and the refs a push
/// is judged on as they were (the final review's list, with push: a push is judged on
/// its own). merge never moves HEAD to another branch; gitKeeps narrows stash, fetch
/// and pull, and rebase has its own reading.
const git_keeps = [_][]const u8{ "add", "commit", "status", "diff", "log", "show", "fetch", "pull", "stash", "restore", "rm", "mv", "rev-parse", "merge", "ls-files", "blame", "grep", "push" };

/// git rebase's long options that take the next word as their value.
const rebase_values = [_][]const u8{ "onto", "strategy", "strategy-option" };

// git's options before the subcommand, as git 2.51 reads them (git.c's
// handle_options; -c and --config-env are read on their own).
/// Options that take the next word. --super-prefix is from gits before 2.41.
const git_value_globals = [_][]const u8{ "-C", "--git-dir", "--work-tree", "--namespace", "--super-prefix", "--attr-source", "--shallow-file" };
/// Options that take no value.
const git_flag_globals = [_][]const u8{ "-p", "-P", "--paginate", "--no-pager", "--bare", "--no-replace-objects", "--no-lazy-fetch", "--no-optional-locks", "--no-advice", "--literal-pathspecs", "--no-literal-pathspecs", "--glob-pathspecs", "--noglob-pathspecs", "--icase-pathspecs" };
/// Options with an attached value.
const git_value_prefixes = [_][]const u8{ "--git-dir=", "--work-tree=", "--namespace=", "--super-prefix=", "--attr-source=", "--exec-path=" };
/// Options after which git runs version or help, or prints a path and
/// exits (so does --list-cmds=): no subcommand runs.
const git_exits = [_][]const u8{ "-v", "--version", "-h", "--help", "--exec-path", "--html-path", "--man-path", "--info-path" };

/// gh release subcommands that only read.
const release_reads = [_][]const u8{ "view", "list", "ls", "download", "verify", "verify-asset" };

/// gh groups with a verb the gate cares about.
const gh_gated = [_][]const u8{ "pr", "issue", "release", "repo", "auth", "workflow", "run" };

/// gh auth subcommands that change gh's account or its git credentials.
const auth_verbs = [_][]const u8{ "switch", "login", "logout", "refresh", "setup-git" };

/// The options of gh pr and issue close and reopen that take a value.
const gh_close_spec: Spec = .{ .short_val = "cRr", .long_val = &.{ "comment", "repo", "reason", "duplicate-of" } };

const gh_api_spec: Spec = .{
    .short_val = "XfFHqtp",
    .long_val = &.{ "method", "raw-field", "field", "header", "input", "jq", "template", "preview", "hostname", "cache" },
};

/// The indices of gh's first two operands (the group and verb). With greedy,
/// every option without '=' takes the next word, except -h and --help.
fn ghOperands(args: []const []const u8, greedy: bool) [2]?usize {
    var at: [2]?usize = .{ null, null };
    var n: usize = 0;
    var i: usize = 0;
    var operands_only = false;
    while (i < args.len and n < 2) : (i += 1) {
        const a = args[i];
        if (operands_only or a.len < 2 or a[0] != '-') {
            at[n] = i;
            n += 1;
            continue;
        }
        if (eql(u8, a, "--")) {
            operands_only = true;
        } else if (eql(u8, a, "-R") or eql(u8, a, "--repo")) {
            i += 1;
        } else if (greedy and std.mem.findScalar(u8, a, '=') == null and (a[1] == '-' or a.len == 2) and
            !eql(u8, a, "-h") and !eql(u8, a, "--help"))
        {
            i += 1;
        }
    }
    return at;
}

fn ghShape(group: []const u8, verb: []const u8, args: []const []const u8) ?Shape {
    // close and reopen post a comment with -c or --comment.
    const comments = (eqlCi(verb, "close") or eqlCi(verb, "reopen")) and ghComment(args);
    if (eqlCi(group, "pr")) {
        if (eqlCi(verb, "merge")) return .merge;
        if (eqlCi(verb, "comment") or comments) return .comment;
        if (eqlCi(verb, "review")) return .review;
        // The user gated these too (option b): they go through pleroma_gh.
        if (eqlCi(verb, "close") or eqlCi(verb, "update-branch")) return .gh_action;
        return null;
    }
    if (eqlCi(group, "issue")) return if (eqlCi(verb, "comment") or comments) .comment else null;
    if (eqlCi(group, "workflow")) return if (eqlCi(verb, "run")) .gh_action else null;
    if (eqlCi(group, "run")) return if (eqlCi(verb, "cancel") or eqlCi(verb, "rerun")) .gh_action else null;
    // It writes a fork's branch (or this repo's) from its upstream.
    if (eqlCi(group, "repo")) return if (eqlCi(verb, "sync")) .api_write else null;
    if (eqlCi(group, "auth")) return if (hasCi(&auth_verbs, verb)) .gate_control else null;
    return if (hasCi(&release_reads, verb)) null else .release;
}

/// Whether gh's arguments, anywhere (cobra reads a leaf's options before its verb too),
/// give -c or --comment.
fn ghComment(args: []const []const u8) bool {
    var it: Opts = .{ .words = args, .i = 0, .spec = gh_close_spec };
    while (it.next()) |t| {
        const f = t.flag orelse continue;
        if (eql(u8, f, "c") or eql(u8, f, "comment")) return true;
    }
    return false;
}

/// A gh api field: -f (raw) or -F (typed, where @file reads a file).
const Field = struct { typed: bool, text: []const u8 };

/// gh api graphql reads unless its query is a mutation; a query from a file,
/// or one only known when the command runs, can't be checked.
fn graphqlShape(fields: []const Field, input: bool) ?Shape {
    if (input) return .graphql_file;
    for (fields) |f| {
        const eq = std.mem.findScalar(u8, f.text, '=') orelse {
            if (isDyn(f.text)) return .unreadable;
            continue;
        };
        const key = f.text[0..eq];
        const value = f.text[eq + 1 ..];
        if (isDyn(key)) return .unreadable;
        if (!eql(u8, key, "query")) continue;
        if (isDyn(value)) return .unreadable;
        if (f.typed and startsWith(u8, value, "@")) return .graphql_file;
        if (std.ascii.findIgnoreCase(value, "mutation") != null) return .api_write;
    }
    return null;
}

const PushEffect = enum { none, force, lease, mirror, all, tags, delete, prune, repo, recurse };

const PushOpt = struct { name: []const u8, effect: PushEffect = .none, value: bool = false };

/// git push's long options. git takes any unambiguous prefix of one.
const push_opts = [_]PushOpt{
    .{ .name = "all", .effect = .all },
    .{ .name = "branches", .effect = .all },
    .{ .name = "mirror", .effect = .mirror },
    .{ .name = "delete", .effect = .delete },
    .{ .name = "tags", .effect = .tags },
    .{ .name = "follow-tags", .effect = .tags },
    .{ .name = "force", .effect = .force },
    .{ .name = "force-with-lease", .effect = .lease },
    .{ .name = "force-if-includes", .effect = .lease },
    .{ .name = "prune", .effect = .prune },
    .{ .name = "repo", .effect = .repo, .value = true },
    .{ .name = "push-option", .value = true },
    .{ .name = "receive-pack", .value = true },
    .{ .name = "exec", .value = true },
    .{ .name = "recurse-submodules", .effect = .recurse, .value = true },
    .{ .name = "atomic" },
    .{ .name = "dry-run" },
    .{ .name = "porcelain" },
    .{ .name = "verify" },
    .{ .name = "set-upstream" },
    .{ .name = "thin" },
    .{ .name = "quiet" },
    .{ .name = "verbose" },
    .{ .name = "progress" },
    .{ .name = "signed" },
    .{ .name = "ipv4" },
    .{ .name = "ipv6" },
};

const Lookup = union(enum) { unknown, ambiguous, found: PushOpt };

fn pushOption(name: []const u8) Lookup {
    for (push_opts) |o| {
        if (eql(u8, o.name, name)) return .{ .found = o };
    }
    var hit: ?PushOpt = null;
    for (push_opts) |o| {
        if (!startsWith(u8, o.name, name)) continue;
        if (hit != null) return .ambiguous;
        hit = o;
    }
    return if (hit) |o| .{ .found = o } else .unknown;
}

const PushFlags = struct {
    force: bool = false,
    lease: bool = false,
    mirror: bool = false,
    all: bool = false,
    tags: bool = false,
    delete: bool = false,
    prune: bool = false,
    repo: bool = false,

    fn set(p: *PushFlags, e: PushEffect) void {
        switch (e) {
            .none => {},
            .force => p.force = true,
            .lease => p.lease = true,
            .mirror => p.mirror = true,
            .all => p.all = true,
            .tags => p.tags = true,
            .delete => p.delete = true,
            .prune => p.prune = true,
            .repo => p.repo = true,
            .recurse => {},
        }
    }
};

/// What a push's refspecs reach.
const Found = struct {
    plus: bool = false,
    lease_protected: bool = false,
    delete_protected: bool = false,
    tag: bool = false,
    protected: bool = false,
    /// A remote name only git can place, but HEAD or @, which no remote branch check can.
    unreadable: bool = false,

    fn destination(f: *Found, name: []const u8, lease: bool, protected: []const []const u8) void {
        if (isTagRef(name)) {
            f.tag = true;
        } else if (hasStar(name) or branchProtected(name, protected)) {
            if (lease) f.lease_protected = true else f.protected = true;
        }
    }
};

/// Asks the hook whether a bare name the remote resolves is a branch it has.
fn remoteBranch(arena: Allocator, found: *Found, queries: *std.ArrayList(PushQuery), remote: ?[]const u8, name: []const u8, lease: bool) Allocator.Error!void {
    if (eql(u8, name, "HEAD") or eql(u8, name, "@")) {
        found.unreadable = true;
        return;
    }
    try queries.append(arena, .{ .remote = remote, .src = name, .lease = lease, .check = .remote_branch });
}

/// Whether a git -c or --config-env setting may define an alias.
fn setsAlias(setting: []const u8) bool {
    return isDyn(setting) or std.ascii.startsWithIgnoreCase(setting, "alias.");
}

/// Whether an assignment names the repository apart from where git runs.
fn setsRepo(w: []const u8) bool {
    return startsWith(u8, w, "GIT_DIR=") or startsWith(u8, w, "GIT_COMMON_DIR=");
}

/// Whether gh's -R or --repo, among the words before its group, names a
/// repo: OWNER/REPO, or a value only known when it runs. The -R of grep,
/// chmod or rm takes no such value.
fn namesRepo(words: []const []const u8) bool {
    for (words, 0..) |a, k| {
        const value = if (eql(u8, a, "-R") or eql(u8, a, "--repo"))
            (if (k + 1 < words.len) words[k + 1] else continue)
        else if (startsWith(u8, a, "--repo="))
            a["--repo=".len..]
        else if (startsWith(u8, a, "-R"))
            a[2..]
        else
            continue;
        if (isDyn(value) or std.mem.findScalar(u8, value, '/') != null) return true;
    }
    return false;
}

/// Where a command runs: path null for the hook's cwd, else relative to it
/// or absolute; unknown where the classifier can't be sure.
const Dir = struct {
    path: ?[]const u8 = null,
    unknown: bool = false,

    const lost: Dir = .{ .unknown = true };

    /// What a join onto it costs: a long run of relative cds would
    /// otherwise build quadratic bytes.
    fn cost(d: Dir, target: []const u8) usize {
        return (if (d.path) |p| p.len else 0) + target.len + 1;
    }

    /// Where cd or git -C to target leads from here. "" stays, as git -C
    /// does; a target only known when it runs, or one under ~, is unknown.
    fn into(d: Dir, arena: Allocator, target: []const u8) Allocator.Error!Dir {
        if (d.unknown or isDyn(target) or startsWith(u8, target, "~")) return lost;
        if (target.len == 0) return d;
        if (isAbsolute(target)) return .{ .path = target };
        const base = d.path orelse return .{ .path = target };
        return .{ .path = try std.mem.concat(arena, u8, &.{ base, "/", target }) };
    }
};

fn isAbsolute(path: []const u8) bool {
    return path[0] == '/' or path[0] == '\\' or (path.len > 1 and std.ascii.isAlphabetic(path[0]) and path[1] == ':');
}

/// The directory a literal cd or pushd moves to, or null when it isn't
/// one: no target (home), -, more than one target, a pushd option or stack
/// entry, or another of dir_changers.
fn cdTarget(name: []const u8, args: []const []const u8) ?[]const u8 {
    const pushd = eql(u8, name, "pushd");
    if (!pushd and !eql(u8, name, "cd")) return null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (eql(u8, a, "--")) {
            i += 1;
            break;
        }
        if (a.len < 2 or a[0] != '-') break;
        // pushd -n doesn't move, and -N rotates the stack.
        if (pushd) return null;
    }
    if (args.len != i + 1) return null;
    const target = args[i];
    if (target.len == 0 or eql(u8, target, "-") or target[0] == '+') return null;
    return target;
}

/// Whether a git subcommand other than push and rebase keeps what a push is judged on.
fn gitKeeps(sub: []const u8, args: []const []const u8) bool {
    if (!has(&git_keeps, sub)) return false;
    // git stash branch <name> checks a new branch out.
    if (eql(u8, sub, "stash")) {
        for (args) |a| {
            if (a.len > 1 and a[0] == '-') continue;
            return !eql(u8, a, "branch") and !isDyn(a);
        }
        return true;
    }
    // A refspec with a colon writes a local ref: git fetch . HEAD:refs/tags/v9 makes a tag.
    // A word only known when it runs may be one.
    if (eql(u8, sub, "fetch") or eql(u8, sub, "pull")) {
        var remote = true;
        for (args) |a| {
            if (isDyn(a)) return false;
            if (a.len > 1 and a[0] == '-') continue;
            // The remote may be a URL (https://, git@host:owner/repo).
            if (remote) {
                remote = false;
                continue;
            }
            if (std.mem.findScalar(u8, a, ':') != null) return false;
        }
    }
    return true;
}

/// Whether a command changes, for the commands after it, how bash runs them or moves
/// between folders: a function definition or a case statement (the cd scoping follows
/// neither), shopt, an alias, a builtin turned off (enable -n cd), a trap (a DEBUG trap
/// runs before every command), or a cd or pushd with an option other than -L or -P (bash
/// refuses one it doesn't know and stays put, where the scoping takes the folder).
fn moves(name: []const u8, args: []const []const u8) bool {
    for ([_][]const u8{ "function", "case", "shopt", "alias", "enable", "trap" }) |n| {
        if (eql(u8, name, n)) return true;
    }
    const pushd = eql(u8, name, "pushd");
    if (!pushd and !eql(u8, name, "cd")) return false;
    for (args) |a| {
        if (eql(u8, a, "--")) return false;
        if (pushd and a.len > 1 and a[0] == '+') return true;
        if (a.len < 2 or a[0] != '-') return false;
        if (!eql(u8, a, "-L") and !eql(u8, a, "-P")) return true;
    }
    return false;
}

/// Whether a word sets, unsets or names a variable git reads its config or repository
/// from, or one that moves a cd: HOME, XDG_CONFIG_HOME, CDPATH or any GIT_*. It reads an
/// assignment (NAME=v and NAME+=v, in any letter case, as Windows reads them), a bare
/// name as written (unset HOME, export GIT_DIR, env -u HOME, for GIT_DIR in ..., and a
/// nameref's value: declare -n r=GIT_DIR), and env's -uNAME and --unset=NAME. A bare
/// git_hooks or home is a branch or a file.
fn touchesEnv(w: []const u8) bool {
    var word = w;
    if (startsWith(u8, word, "--unset=")) {
        word = word["--unset=".len..];
    } else if (startsWith(u8, word, "-u")) {
        word = word[2..];
    }
    if (!isAssignment(word)) return envName(word, false);
    const eq = std.mem.findScalar(u8, word, '=').?;
    var name = word[0..eq];
    if (name[name.len - 1] == '+') name = name[0 .. name.len - 1];
    return envName(name, true) or envName(word[eq + 1 ..], false);
}

fn envName(name: []const u8, any_case: bool) bool {
    if (any_case) return eqlCi(name, "HOME") or eqlCi(name, "XDG_CONFIG_HOME") or eqlCi(name, "CDPATH") or std.ascii.startsWithIgnoreCase(name, "GIT_");
    return eql(u8, name, "HOME") or eql(u8, name, "XDG_CONFIG_HOME") or eql(u8, name, "CDPATH") or startsWith(u8, name, "GIT_");
}

/// Whether a parameter expansion's text assigns one of those variables:
/// ${CDPATH:=../o} and ${GIT_DIR=x} set it when it is unset or empty.
fn assignsEnv(text: []const u8) bool {
    var end: usize = 0;
    while (end < text.len and (std.ascii.isAlphanumeric(text[end]) or text[end] == '_')) end += 1;
    const rest = text[end..];
    return (startsWith(u8, rest, "=") or startsWith(u8, rest, ":=")) and envName(text[0..end], true);
}

/// Whether rest, just past a "(", closes it with only blanks between: "()" only ever
/// defines a function (f() { ...; }).
fn emptyParens(rest: []const u8) bool {
    for (rest) |ch| switch (ch) {
        ' ', '\t' => {},
        ')' => return true,
        else => return false,
    };
    return false;
}

/// A query as one string, to tell queries apart.
fn queryKey(arena: Allocator, q: PushQuery) Allocator.Error![]const u8 {
    const remote = q.remote orelse "";
    const dir = q.dir orelse "";
    return std.fmt.allocPrint(arena, "{d}{d}{d}{d}{d}{d}:{d}:{s}{s}{s}", .{ @backingInt(q.check), @intFromBool(q.lease), @intFromBool(q.bare), @intFromBool(q.remote != null), @intFromBool(q.dir != null), remote.len, dir.len, remote, dir, q.src });
}

fn isTagRef(name: []const u8) bool {
    return startsWith(u8, name, "refs/tags/") or startsWith(u8, name, "tags/");
}

/// Whether a bare src could be a local tag's: not a full ref, not HEAD, and
/// nothing git forbids in a ref name (HEAD~1, @{u} and the like).
fn mayBeTag(name: []const u8) bool {
    if (name.len == 0 or startsWith(u8, name, "refs/") or eql(u8, name, "HEAD") or eql(u8, name, "@")) return false;
    if (std.mem.find(u8, name, "@{") != null or std.mem.find(u8, name, "..") != null) return false;
    return std.mem.findAny(u8, name, "~^:?*[\\ ") == null;
}

fn hasStar(name: []const u8) bool {
    return std.mem.findScalar(u8, name, '*') != null;
}

fn shortBranch(name: []const u8) []const u8 {
    if (startsWith(u8, name, "refs/heads/")) return name["refs/heads/".len..];
    if (startsWith(u8, name, "heads/")) return name["heads/".len..];
    return name;
}

fn glob(pattern: []const u8, text: []const u8) bool {
    var p: usize = 0;
    var t: usize = 0;
    var star: ?usize = null;
    var mark: usize = 0;
    while (t < text.len) {
        if (p < pattern.len and pattern[p] == '*') {
            star = p;
            p += 1;
            mark = t;
        } else if (p < pattern.len and std.ascii.toLower(pattern[p]) == std.ascii.toLower(text[t])) {
            p += 1;
            t += 1;
        } else if (star) |s| {
            p = s + 1;
            mark += 1;
            t = mark;
        } else return false;
    }
    while (p < pattern.len and pattern[p] == '*') p += 1;
    return p == pattern.len;
}

/// The program a command word runs: its file name without .exe, or null when
/// only the shell knows it when it runs.
fn commandName(w: []const u8) ?[]const u8 {
    // zsh expands =name to name's path.
    const word = if (w.len > 1 and w[0] == '=') w[1..] else w;
    const base = if (std.mem.findLastAny(u8, word, "/\\")) |k| word[k + 1 ..] else word;
    if (isDyn(base)) return null;
    if (std.ascii.endsWithIgnoreCase(base, ".exe")) return base[0 .. base.len - 4];
    return base;
}

fn isDyn(w: []const u8) bool {
    return std.mem.findScalar(u8, w, dyn) != null;
}

fn isAssignment(w: []const u8) bool {
    const eq = std.mem.findScalar(u8, w, '=') orelse return false;
    var name = w[0..eq];
    if (name.len > 0 and name[name.len - 1] == '+') name = name[0 .. name.len - 1];
    if (name.len == 0 or std.ascii.isDigit(name[0])) return false;
    for (name) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and ch != '_') return false;
    }
    return true;
}

fn isKeyword(w: []const u8) bool {
    return has(&keywords, w);
}

fn has(list: []const []const u8, w: []const u8) bool {
    for (list) |x| {
        if (eql(u8, x, w)) return true;
    }
    return false;
}

fn hasPrefix(list: []const []const u8, w: []const u8) bool {
    for (list) |x| {
        if (startsWith(u8, w, x)) return true;
    }
    return false;
}

fn hasCi(list: []const []const u8, w: []const u8) bool {
    for (list) |x| {
        if (eqlCi(x, w)) return true;
    }
    return false;
}

/// Whether text names a program the gate cares about, anywhere.
fn mentionsTool(text: []const u8) bool {
    return std.ascii.findIgnoreCase(text, "gh") != null or
        std.ascii.findIgnoreCase(text, "git") != null or
        std.ascii.findIgnoreCase(text, "pleroma") != null;
}

/// Whether text names one of the gate's files: the switch, the server's file (and its
/// admin token), the rules (config.json in the data folder), or the agents' settings
/// (adapters/claude/*.json, or a role's settings file by its name).
fn namesGateFile(text: []const u8) bool {
    for ([_][]const u8{ "approvals.on", "server.json", "archon-settings.json", "familiar-settings.json", "familiar-api-settings.json", "aeon-settings.json" }) |name| {
        if (std.ascii.findIgnoreCase(text, name) != null) return true;
    }
    var at: usize = 0;
    while (std.ascii.findIgnoreCasePos(text, at, "config.json")) |p| : (at = p + 1) {
        if (inDataFolder(text[0..p])) return true;
    }
    at = 0;
    while (std.ascii.findIgnoreCasePos(text, at, "adapters")) |p| : (at = p + 1) {
        if (claudeJson(text[p + "adapters".len ..])) return true;
    }
    return false;
}

/// Whether the text before a file's name ends in the data folder: a folder named
/// pleroma, or $PLEROMA_DATA, then a separator, with quotes, braces or % around
/// either side of it.
fn inDataFolder(before: []const u8) bool {
    var end = before.len;
    while (end > 0 and isQuoting(before[end - 1])) end -= 1;
    if (end == 0 or !isSep(before[end - 1])) return false;
    end -= 1;
    while (end > 0 and isQuoting(before[end - 1])) end -= 1;
    const head = before[0..end];
    return std.ascii.endsWithIgnoreCase(head, "pleroma") or std.ascii.endsWithIgnoreCase(head, "pleroma_data");
}

/// Whether rest, the text after "adapters", goes on as /claude/<name>.json.
fn claudeJson(rest: []const u8) bool {
    const claude = "claude";
    const from = 1 + claude.len + 1;
    if (rest.len < from or !isSep(rest[0]) or !std.ascii.startsWithIgnoreCase(rest[1..], claude) or !isSep(rest[from - 1])) return false;
    var end = from;
    while (end < rest.len and !isSep(rest[end]) and !isQuoting(rest[end]) and std.mem.findScalar(u8, " \t\r\n;|&<>()`", rest[end]) == null) end += 1;
    return std.ascii.endsWithIgnoreCase(rest[from..end], ".json");
}

fn isSep(ch: u8) bool {
    return ch == '/' or ch == '\\';
}

fn isQuoting(ch: u8) bool {
    return ch == '"' or ch == '\'' or ch == '{' or ch == '}' or ch == '%';
}

// ---------------------------------------------------------------------------
// Options.

const Spec = struct {
    /// Short options that take a value, attached or the next word.
    short_val: []const u8 = "",
    /// Short options whose value, if any, is attached.
    short_opt: []const u8 = "",
    /// Long options that take the next word when no '=' gives a value.
    long_val: []const []const u8 = &.{},
};

/// An option (flag without dashes, and its value) or an operand (flag null).
const Tok = struct { flag: ?[]const u8, value: ?[]const u8 };

/// Walks words as getopt would, options and operands in any order.
const Opts = struct {
    words: []const []const u8,
    i: usize,
    spec: Spec,
    rest: []const u8 = "",
    operands_only: bool = false,

    fn next(o: *Opts) ?Tok {
        if (o.rest.len > 0) return o.short();
        if (o.i >= o.words.len) return null;
        const w = o.words[o.i];
        o.i += 1;
        if (o.operands_only or w.len < 2 or w[0] != '-') return .{ .flag = null, .value = w };
        if (eql(u8, w, "--")) {
            o.operands_only = true;
            return o.next();
        }
        if (w[1] == '-') {
            const body = w[2..];
            if (std.mem.findScalar(u8, body, '=')) |eq| return .{ .flag = body[0..eq], .value = body[eq + 1 ..] };
            if (has(o.spec.long_val, body) and o.i < o.words.len) {
                o.i += 1;
                return .{ .flag = body, .value = o.words[o.i - 1] };
            }
            return .{ .flag = body, .value = null };
        }
        o.rest = w[1..];
        return o.short();
    }

    fn short(o: *Opts) Tok {
        const f = o.rest[0..1];
        o.rest = o.rest[1..];
        const takes = std.mem.findScalar(u8, o.spec.short_val, f[0]) != null;
        if (takes or std.mem.findScalar(u8, o.spec.short_opt, f[0]) != null) {
            const attached = o.rest;
            o.rest = "";
            if (attached.len > 0 or !takes) return .{ .flag = f, .value = attached };
            if (o.i < o.words.len) {
                o.i += 1;
                return .{ .flag = f, .value = o.words[o.i - 1] };
            }
        }
        return .{ .flag = f, .value = null };
    }
};

// ---------------------------------------------------------------------------
// Scanning shell text into simple commands.

/// One simple command: its words after quote removal, with dyn where the
/// shell decides, and the text a heredoc or here-string feeds it.
const Cmd = struct {
    words: std.ArrayList([]const u8) = .empty,
    stdin: ?[]const u8 = null,
    /// The shell running it may be sh or dash (for eval).
    sh: bool = false,
    /// Where it runs.
    dir: Dir = .{},
};

/// What ends a command: ; or a newline (or a subshell's paren), &&, ||, |
/// or |&, or &.
const Sep = enum { list, and_then, or_else, pipe, background };

/// Where a command stands in its list, for scoping a cd.
const Chain = struct {
    /// Where the shell was when this && and || list began.
    before: Dir = .{},
    /// First in its && and || list, so it surely runs.
    first: bool = true,
    /// Every link so far in its && and || list is &&.
    and_only: bool = true,
    /// A cd after a && moved the shell: past this list, where it is is unknown.
    moved: bool = false,
    /// After a |: in a pipeline, so in a subshell.
    piped: bool = false,
    /// The last command ended at &&, || or |, so a newline continues its list.
    open: bool = false,
    /// Inside an if, while, for, case, { } or function body: may not run.
    compound: usize = 0,
};

/// A subshell's outside, restored at its ")".
const Group = struct { here: Dir, chain: Chain };

const Out = struct {
    cmds: std.ArrayList(*Cmd) = .empty,
    /// A quote or substitution that doesn't close (bash rejects it too).
    broken: bool = false,
    /// The scanner lost its place where bash wouldn't: the nesting cap, the
    /// work budget, a heredoc delimiter it can't read, or (kept from review,
    /// to be safe) arithmetic in an unquoted heredoc body.
    lost: bool = false,
    /// A word, after quote removal, or a heredoc body names a gate file.
    gate: bool = false,
    /// bash took a ((...)) command or a $[...] as arithmetic, where sh and
    /// dash read commands.
    arith: bool = false,
};

/// What the next word is.
const Target = enum { arg, redirect, heredoc, heredoc_tabs, herestring };

const Heredoc = struct { delim: []const u8, tabs: bool, quoted: bool, cmd: *Cmd };

const Word = struct {
    text: std.ArrayList(u8) = .empty,
    started: bool = false,
    quoted: bool = false,
};

const Scan = struct {
    arena: Allocator,
    src: []const u8,
    out: *Out,
    work: *Work,
    i: usize = 0,
    depth: usize = 0,
    /// The shell running the text may be sh or dash.
    sh: bool = false,
    /// Read as sh and dash read: "((" is two subshells and "$[" is text.
    posix: bool = false,
    /// Where the command being scanned runs; a cd moves it for the ones after.
    here: Dir = .{},

    fn peek(s: *const Scan, ahead: usize) u8 {
        const j = s.i + ahead;
        return if (j < s.src.len) s.src[j] else ' ';
    }

    /// Scans a list of commands to the end of the text or, with in_paren, to
    /// the ')' that closes a $( or <(.
    fn list(s: *Scan, in_paren: bool) Allocator.Error!void {
        if (s.depth >= max_depth) {
            s.out.lost = true;
            s.i = s.src.len;
            return;
        }
        s.depth += 1;
        defer s.depth -= 1;
        // A substitution's cd stays in it.
        const outer = s.here;
        defer s.here = outer;
        var chain: Chain = .{ .before = s.here };
        var groups: std.ArrayList(Group) = .empty;
        var cmd = try s.newCmd();
        var w: Word = .{};
        var target: Target = .arg;
        var pending: std.ArrayList(Heredoc) = .empty;
        while (s.i < s.src.len) {
            const ch = s.src[s.i];
            switch (ch) {
                ' ', '\t', '\r' => {
                    try s.endWord(cmd, &w, &target, &pending);
                    s.i += 1;
                },
                '\n' => {
                    try s.endWord(cmd, &w, &target, &pending);
                    cmd = try s.endCmd(cmd, &chain, .list);
                    s.i += 1;
                    try s.heredocs(&pending);
                },
                ';' => {
                    try s.endWord(cmd, &w, &target, &pending);
                    cmd = try s.endCmd(cmd, &chain, .list);
                    s.i += 1;
                },
                '|' => {
                    try s.endWord(cmd, &w, &target, &pending);
                    const next = s.peek(1);
                    cmd = try s.endCmd(cmd, &chain, if (next == '|') .or_else else .pipe);
                    s.i += if (next == '|' or next == '&') 2 else 1;
                },
                '&' => {
                    try s.endWord(cmd, &w, &target, &pending);
                    if (s.peek(1) == '>') { // &> and &>>
                        s.i += 2;
                        if (s.peek(0) == '>') s.i += 1;
                        target = .redirect;
                        chain.open = false;
                    } else if (s.peek(1) == '&') {
                        cmd = try s.endCmd(cmd, &chain, .and_then);
                        s.i += 2;
                    } else {
                        cmd = try s.endCmd(cmd, &chain, .background);
                        s.i += 1;
                    }
                },
                '(' => {
                    if (!s.posix and !w.started and s.peek(1) == '(') { // ((arithmetic))
                        s.i += 2;
                        if (try s.arithmetic()) {
                            s.out.arith = true;
                            chain.open = false;
                            continue;
                        }
                        s.i -= 2;
                    }
                    // A function's body runs later, from wherever it is called.
                    if (emptyParens(s.src[s.i + 1 ..])) s.work.crowded = true;
                    try s.endWord(cmd, &w, &target, &pending);
                    cmd = try s.endCmd(cmd, &chain, .list);
                    try groups.append(s.arena, .{ .here = s.here, .chain = chain });
                    chain = .{ .before = s.here };
                    s.i += 1;
                },
                ')' => {
                    try s.endWord(cmd, &w, &target, &pending);
                    cmd = try s.endCmd(cmd, &chain, .list);
                    s.i += 1;
                    if (groups.pop()) |outside| {
                        s.here = outside.here;
                        chain = outside.chain;
                        // A group is a command: a newline after it ends the list.
                        chain.open = false;
                        cmd.dir = s.here;
                    } else if (in_paren) return;
                },
                '<', '>' => {
                    if (s.peek(1) == '(') { // <(...) and >(...)
                        w.started = true;
                        s.i += 2;
                        try s.list(true);
                        try w.text.append(s.arena, dyn);
                        continue;
                    }
                    // A file descriptor number belongs to the redirection.
                    if (w.started and !w.quoted and allDigits(w.text.items)) w = .{} else try s.endWord(cmd, &w, &target, &pending);
                    target = s.redirection();
                    chain.open = false;
                },
                '#' => if (w.started) {
                    try s.literal(&w, ch);
                } else {
                    s.i = std.mem.findScalarPos(u8, s.src, s.i, '\n') orelse s.src.len;
                },
                else => try s.wordPart(&w),
            }
        }
        try s.endWord(cmd, &w, &target, &pending);
        _ = try s.endCmd(cmd, &chain, .list);
        if (in_paren) s.out.broken = true;
    }

    fn newCmd(s: *Scan) Allocator.Error!*Cmd {
        const cmd = try s.arena.create(Cmd);
        cmd.* = .{ .sh = s.sh, .dir = s.here };
        return cmd;
    }

    /// Ends a command at sep and starts the next.
    fn endCmd(s: *Scan, cmd: *Cmd, chain: *Chain, sep: Sep) Allocator.Error!*Cmd {
        // A newline (or a comment) after &&, || or | continues the list.
        if (cmd.words.items.len == 0 and sep == .list and chain.open) return cmd;
        if (cmd.words.items.len > 0) {
            try s.out.cmds.append(s.arena, cmd);
            try s.follow(cmd, chain, sep);
        }
        switch (sep) {
            .and_then, .pipe => chain.first = false,
            .or_else => {
                chain.first = false;
                chain.and_only = false;
                // What runs after || may run where a cd before it never took the shell.
                if (chain.moved) s.here = Dir.lost;
            },
            .list, .background => {
                // A background list runs in a subshell, its cds with it.
                if (sep == .background) {
                    s.here = chain.before;
                } else if (chain.moved) {
                    s.here = Dir.lost;
                }
                chain.* = .{ .before = s.here, .compound = chain.compound };
            },
        }
        chain.piped = sep == .pipe;
        chain.open = sep == .and_then or sep == .or_else or sep == .pipe;
        return s.newCmd();
    }

    /// Moves where the shell is after a cd or pushd, as bash scopes it. A
    /// literal cd outside any compound command, with nothing before it and
    /// not followed by ||, moves the commands after it at this level: all of
    /// them when it is first in its && and || list, and the ones &&-linked
    /// after it when only && links lead to it (past that list, where the
    /// shell is is unknown). Any other cd, pushd, popd, eval or source may or
    /// may not have moved the shell, so where later commands run is unknown.
    /// A pipeline's or a background job's cd runs in a subshell and moves
    /// nothing.
    fn follow(s: *Scan, cmd: *const Cmd, chain: *Chain, sep: Sep) Allocator.Error!void {
        const words = cmd.words.items;
        var k: usize = 0;
        var prefixed = false;
        while (k < words.len) : (k += 1) {
            const w = words[k];
            if (has(&compound_opens, w)) {
                chain.compound += 1;
            } else if (has(&compound_closes, w)) {
                chain.compound -|= 1;
            } else if (!isKeyword(w) and !isAssignment(w) and !has(&shell_prefixes, w) and !(prefixed and w.len > 1 and w[0] == '-')) break;
            prefixed = true;
        }
        // CDPATH changes where a later cd goes; GIT_DIR, which repository a later git uses.
        for (words) |w| {
            if (startsWith(u8, w, "CDPATH=") or setsRepo(w)) s.here = Dir.lost;
        }
        if (k >= words.len or !has(&dir_changers, words[k])) return;
        if (chain.piped or sep == .pipe or sep == .background) return;
        const plain = chain.compound == 0 and !prefixed and sep != .or_else;
        const sure = plain and (chain.first or (chain.and_only and sep == .and_then));
        const target = (if (sure) cdTarget(words[k], words[k + 1 ..]) else null) orelse {
            s.here = Dir.lost;
            return;
        };
        if (!s.charge(s.here.cost(target))) return;
        s.here = try s.here.into(s.arena, target);
        if (!chain.first) chain.moved = true;
    }

    fn endWord(s: *Scan, cmd: *Cmd, w: *Word, target: *Target, pending: *std.ArrayList(Heredoc)) Allocator.Error!void {
        if (!w.started) return;
        const text = w.text.items;
        if (namesGateFile(text)) s.out.gate = true;
        switch (target.*) {
            .arg => try cmd.words.append(s.arena, text),
            .redirect => {},
            .heredoc, .heredoc_tabs => {
                // bash takes a delimiter like $X literally; this scanner has lost it.
                if (isDyn(text)) s.out.lost = true;
                try pending.append(s.arena, .{ .delim = text, .tabs = target.* == .heredoc_tabs, .quoted = w.quoted, .cmd = cmd });
            },
            .herestring => cmd.stdin = text,
        }
        w.* = .{};
        target.* = .arg;
    }

    /// Steps over a redirection operator and says what the next word is.
    fn redirection(s: *Scan) Target {
        const rest = s.src[s.i..];
        if (startsWith(u8, rest, "<<<")) {
            s.i += 3;
            return .herestring;
        }
        if (startsWith(u8, rest, "<<-")) {
            s.i += 3;
            return .heredoc_tabs;
        }
        if (startsWith(u8, rest, "<<")) {
            s.i += 2;
            return .heredoc;
        }
        s.i += 1;
        if (s.i < s.src.len and std.mem.findScalar(u8, "<>&|", s.src[s.i]) != null) s.i += 1;
        return .redirect;
    }

    /// Reads the bodies of the heredocs started on the line that just ended.
    /// A body with an unquoted delimiter is scanned for substitutions.
    fn heredocs(s: *Scan, pending: *std.ArrayList(Heredoc)) Allocator.Error!void {
        for (pending.items) |h| {
            const start = s.i;
            var end = s.src.len;
            while (s.i < s.src.len) {
                const nl = std.mem.findScalarPos(u8, s.src, s.i, '\n') orelse s.src.len;
                var line = s.src[s.i..nl];
                if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
                if (h.tabs) line = std.mem.trimStart(u8, line, "\t");
                const at = s.i;
                s.i = @min(nl + 1, s.src.len);
                if (eql(u8, line, h.delim)) {
                    end = at;
                    break;
                }
            }
            const body = s.src[start..end];
            if (namesGateFile(body)) s.out.gate = true;
            h.cmd.stdin = body;
            if (!h.quoted) {
                if (std.mem.find(u8, body, "$((") != null) s.out.lost = true;
                // Its substitutions run before its command does.
                const at = s.here;
                s.here = h.cmd.dir;
                try s.expansions(body);
                s.here = at;
            }
        }
        pending.clearRetainingCapacity();
    }

    fn expansions(s: *Scan, body: []const u8) Allocator.Error!void {
        var sub: Scan = .{ .arena = s.arena, .src = body, .out = s.out, .work = s.work, .depth = s.depth, .sh = s.sh, .posix = s.posix, .here = s.here };
        var w: Word = .{};
        while (sub.i < body.len) {
            switch (body[sub.i]) {
                '\\' => sub.i += 2,
                '$' => try sub.dollar(&w, true),
                '`' => try sub.backtick(&w),
                else => sub.i += 1,
            }
        }
    }

    /// Reads one piece of an unquoted word.
    fn wordPart(s: *Scan, w: *Word) Allocator.Error!void {
        const ch = s.src[s.i];
        switch (ch) {
            '\'' => {
                w.started = true;
                w.quoted = true;
                const end = std.mem.findScalarPos(u8, s.src, s.i + 1, '\'') orelse {
                    s.out.broken = true;
                    try w.text.appendSlice(s.arena, s.src[s.i + 1 ..]);
                    s.i = s.src.len;
                    return;
                };
                try w.text.appendSlice(s.arena, s.src[s.i + 1 .. end]);
                s.i = end + 1;
            },
            '"' => {
                w.started = true;
                w.quoted = true;
                s.i += 1;
                try s.double(w);
            },
            '`' => {
                w.started = true;
                try s.backtick(w);
            },
            '$' => {
                w.started = true;
                try s.dollar(w, false);
            },
            '\\' => {
                if (s.peek(1) == '\n') { // a line continuation
                    s.i += 2;
                    return;
                }
                w.started = true;
                w.quoted = true;
                if (s.i + 1 < s.src.len) {
                    try w.text.append(s.arena, s.src[s.i + 1]);
                    s.i += 2;
                } else try s.literal(w, ch);
            },
            '*', '?', '[' => { // a glob
                try s.literal(w, ch);
                try w.text.append(s.arena, dyn);
            },
            '{' => {
                const brace = braceList(s.src[s.i..]);
                // Each "{" looks ahead to its word's end: a run of them would
                // cost quadratic work, so charge the look.
                if (!s.charge(brace.looked)) return;
                try s.literal(w, ch);
                if (brace.list) try w.text.append(s.arena, dyn);
            },
            else => try s.literal(w, ch),
        }
    }

    fn literal(s: *Scan, w: *Word, ch: u8) Allocator.Error!void {
        w.started = true;
        try w.text.append(s.arena, ch);
        s.i += 1;
    }

    /// Reads a double-quoted string from just after its opening quote.
    fn double(s: *Scan, w: *Word) Allocator.Error!void {
        while (s.i < s.src.len) {
            const ch = s.src[s.i];
            switch (ch) {
                '"' => {
                    s.i += 1;
                    return;
                },
                '\\' => {
                    const n = s.peek(1);
                    if (n == '\n') {
                        s.i += 2;
                    } else if (n == '$' or n == '`' or n == '"' or n == '\\') {
                        try w.text.append(s.arena, n);
                        s.i += 2;
                    } else try s.literal(w, ch);
                },
                '$' => try s.dollar(w, true),
                '`' => try s.backtick(w),
                else => try s.literal(w, ch),
            }
        }
        s.out.broken = true;
    }

    /// Reads what follows a '$': a substitution, a parameter, ANSI-C quoting,
    /// a locale string, or a plain '$'.
    fn dollar(s: *Scan, w: *Word, in_double: bool) Allocator.Error!void {
        // $( and ${ nest; so do quotes inside them.
        if (s.depth >= max_depth) {
            s.out.lost = true;
            s.i = s.src.len;
            return;
        }
        s.depth += 1;
        defer s.depth -= 1;
        switch (s.peek(1)) {
            '(' => {
                if (s.peek(2) == '(') { // $((arithmetic)), else $( (subshell) )
                    s.i += 3;
                    if (try s.arithmetic()) return w.text.append(s.arena, dyn);
                    s.i -= 1;
                } else s.i += 2;
                try s.list(true);
                try w.text.append(s.arena, dyn);
            },
            '[' => if (s.posix) try s.literal(w, '$') else { // $[arithmetic], the old form
                s.i += 2;
                s.out.arith = true;
                try s.bracket();
                try w.text.append(s.arena, dyn);
            },
            '{' => {
                s.i += 2;
                try s.param(in_double);
                try w.text.append(s.arena, dyn);
            },
            '\'' => if (in_double) try s.literal(w, '$') else {
                s.i += 2;
                w.quoted = true;
                try s.ansiC(w);
            },
            '"' => if (in_double) try s.literal(w, '$') else {
                s.i += 2;
                w.quoted = true;
                try s.double(w);
            },
            'a'...'z', 'A'...'Z', '_' => {
                s.i += 2;
                while (s.i < s.src.len and (std.ascii.isAlphanumeric(s.src[s.i]) or s.src[s.i] == '_')) s.i += 1;
                try w.text.append(s.arena, dyn);
            },
            '0'...'9', '@', '*', '#', '?', '$', '!', '-' => {
                s.i += 2;
                try w.text.append(s.arena, dyn);
            },
            else => try s.literal(w, '$'),
        }
    }

    /// Steps over a parameter expansion from just after its "${", scanning
    /// the substitutions it holds. Its text after quote removal (a default
    /// like ${X:-server'.'json}) is checked for the gate's files.
    fn param(s: *Scan, in_double: bool) Allocator.Error!void {
        var scratch: Word = .{};
        while (s.i < s.src.len) {
            switch (s.src[s.i]) {
                '}' => {
                    s.i += 1;
                    if (namesGateFile(scratch.text.items)) s.out.gate = true;
                    if (assignsEnv(scratch.text.items)) s.work.crowded = true;
                    return;
                },
                '\\' => {
                    if (s.i + 1 < s.src.len) try scratch.text.append(s.arena, s.src[s.i + 1]);
                    s.i += 2;
                },
                '\'' => if (in_double) {
                    try s.literal(&scratch, '\'');
                } else {
                    const end = std.mem.findScalarPos(u8, s.src, s.i + 1, '\'') orelse break;
                    try scratch.text.appendSlice(s.arena, s.src[s.i + 1 .. end]);
                    s.i = end + 1;
                },
                '"' => {
                    s.i += 1;
                    try s.double(&scratch);
                },
                '$' => try s.dollar(&scratch, in_double),
                '`' => try s.backtick(&scratch),
                else => try s.literal(&scratch, s.src[s.i]),
            }
        }
        s.out.broken = true;
        s.i = s.src.len;
    }

    /// Steps over arithmetic from just after its "((" or "$((" to the "))"
    /// that closes it, scanning the substitutions it holds; a "<<" in it is a
    /// shift. As bash does, it is arithmetic only when the ")" matching the
    /// second "(" is followed by another ")". Otherwise it returns false with
    /// nothing scanned, and "((" is two subshells ("$((" is "$( (").
    fn arithmetic(s: *Scan) Allocator.Error!bool {
        const start = s.i;
        const cmds = s.out.cmds.items.len;
        const broken = s.out.broken;
        var scratch: Word = .{};
        var parens: usize = 0;
        const closed = while (s.i < s.src.len) {
            switch (s.src[s.i]) {
                '(' => {
                    parens += 1;
                    s.i += 1;
                },
                ')' => {
                    if (parens == 0) break s.peek(1) == ')';
                    parens -= 1;
                    s.i += 1;
                },
                '\\' => s.i += 2,
                '\'' => {
                    // The text is read as if double-quoted, so a substitution
                    // in single quotes runs.
                    const end = std.mem.findScalarPos(u8, s.src, s.i + 1, '\'') orelse break false;
                    try s.expansions(s.src[s.i + 1 .. end]);
                    s.i = end + 1;
                },
                '"' => {
                    s.i += 1;
                    try s.double(&scratch);
                },
                '$' => try s.dollar(&scratch, true),
                '`' => try s.backtick(&scratch),
                else => s.i += 1,
            }
        } else false;
        // Each try walks to the "))", or to the end of the text when there is
        // none, so a run of "(" would cost quadratic work: charge the walk.
        if (!s.charge(@min(s.i, s.src.len) - start)) return true;
        if (closed) {
            s.i += 2;
            return true;
        }
        s.i = start;
        s.out.cmds.shrinkRetainingCapacity(cmds);
        s.out.broken = broken;
        return false;
    }

    /// Charges n bytes of scanning to the work budget. Past it, the scanner
    /// gives up the rest of its text and fails closed.
    fn charge(s: *Scan, n: usize) bool {
        if (s.work.take(n)) return true;
        s.out.lost = true;
        s.i = s.src.len;
        return false;
    }

    /// Steps over $[arithmetic] from just after its "$[".
    fn bracket(s: *Scan) Allocator.Error!void {
        var scratch: Word = .{};
        var depth: usize = 0;
        while (s.i < s.src.len) {
            switch (s.src[s.i]) {
                '[' => {
                    depth += 1;
                    s.i += 1;
                },
                ']' => {
                    s.i += 1;
                    if (depth == 0) return;
                    depth -= 1;
                },
                '\\' => s.i += 2,
                '\'' => {
                    // bash looks for the "]" past quotes, and runs a
                    // substitution in single quotes, as in $((...)).
                    const end = std.mem.findScalarPos(u8, s.src, s.i + 1, '\'') orelse break;
                    try s.expansions(s.src[s.i + 1 .. end]);
                    s.i = end + 1;
                },
                '"' => {
                    s.i += 1;
                    try s.double(&scratch);
                },
                '$' => try s.dollar(&scratch, true),
                '`' => try s.backtick(&scratch),
                else => s.i += 1,
            }
        }
        s.out.broken = true;
    }

    /// Decodes ANSI-C quoting from just after "$'". An escape it doesn't
    /// decode (\u, \c, a NUL) stands as dyn.
    fn ansiC(s: *Scan, w: *Word) Allocator.Error!void {
        while (s.i < s.src.len) {
            const ch = s.src[s.i];
            if (ch == '\'') {
                s.i += 1;
                return;
            }
            if (ch != '\\') {
                try s.literal(w, ch);
                continue;
            }
            const e = s.peek(1);
            s.i += 2;
            const byte: ?u8 = switch (e) {
                'n' => '\n',
                't' => '\t',
                'r' => '\r',
                'a' => 7,
                'b' => 8,
                'e', 'E' => 27,
                'f' => 12,
                'v' => 11,
                '\\', '\'', '"', '?' => e,
                'x' => s.number(16, 2),
                '0'...'7' => octal: {
                    s.i -= 1;
                    break :octal s.number(8, 3);
                },
                else => null,
            };
            try w.text.append(s.arena, if (byte) |b| (if (b == 0) dyn else b) else dyn);
        }
        s.out.broken = true;
    }

    fn number(s: *Scan, base: u8, max: usize) ?u8 {
        var v: u32 = 0;
        var n: usize = 0;
        while (n < max and s.i < s.src.len) : (n += 1) {
            const digit = std.fmt.charToDigit(s.src[s.i], base) catch break;
            v = v * base + digit;
            s.i += 1;
        }
        return if (n == 0) null else @truncate(v);
    }

    /// Reads a backtick substitution from its opening backtick and scans the
    /// commands it runs.
    fn backtick(s: *Scan, w: *Word) Allocator.Error!void {
        var body: std.ArrayList(u8) = .empty;
        s.i += 1;
        while (s.i < s.src.len) {
            const ch = s.src[s.i];
            if (ch == '`') {
                s.i += 1;
                var sub: Scan = .{ .arena = s.arena, .src = body.items, .out = s.out, .work = s.work, .depth = s.depth, .sh = s.sh, .posix = s.posix, .here = s.here };
                try sub.list(false);
                try w.text.append(s.arena, dyn);
                return;
            }
            if (ch == '\\' and s.i + 1 < s.src.len and std.mem.findScalar(u8, "$`\\", s.src[s.i + 1]) != null) {
                try body.append(s.arena, s.src[s.i + 1]);
                s.i += 2;
                continue;
            }
            try body.append(s.arena, ch);
            s.i += 1;
        }
        s.out.broken = true;
    }
};

fn allDigits(text: []const u8) bool {
    for (text) |ch| {
        if (!std.ascii.isDigit(ch)) return false;
    }
    return text.len > 0;
}

/// Whether the '{' that rest starts with opens a brace expansion (a ',' or
/// ".." before its '}' in the same word), and how many bytes it looked at.
fn braceList(rest: []const u8) struct { list: bool, looked: usize } {
    var list = false;
    for (rest[1..], 1..) |ch, k| switch (ch) {
        ',' => list = true,
        '.' => if (k + 1 < rest.len and rest[k + 1] == '.') {
            list = true;
        },
        '}' => return .{ .list = list, .looked = k },
        ' ', '\t', '\r', '\n', ';', '&', '|', '(', ')', '<', '>' => return .{ .list = false, .looked = k },
        else => {},
    };
    return .{ .list = false, .looked = rest.len };
}
