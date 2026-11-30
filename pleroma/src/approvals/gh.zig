//! The actions approvals run and the PR facts conditions are judged on. An Action is
//! one gated GitHub or git operation, held as JSON in the log and turned into an argv
//! at run time. A Snapshot is what gh reports about a PR; evaluate() checks the
//! conditions of spec section 6 against it. Nothing here runs a process.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Stringify = std.json.Stringify;
const model = @import("../core/model.zig");
const config = @import("config.zig");

pub const Method = enum { merge, squash, rebase };
pub const ReviewEvent = enum { comment, approve, request_changes };
pub const Field = struct { key: []const u8, value: []const u8 };

/// One gated operation. The tag is the request's kind. A push's or tag's url is the push url
/// preflight read from the remote, and the push lands there: runArgv pushes from Pleroma's own
/// bare mirror, never from the agent's repo, whose config (url insteadOf and pushInsteadOf
/// rules, hooks, core.sshCommand, credential helpers) could send it to another repo, and whose
/// remote could be repointed after the request.
pub const Action = union(model.ApprovalKind) {
    /// base: the PR's base branch when the request was filed, preflight's to set (a caller's is
    /// dropped); the poller treats a new base as it treats a new head. null in older requests.
    merge: struct { repo: []const u8, pr: u64, method: Method, base: ?[]const u8 = null },
    comment: struct { repo: []const u8, number: u64, body: []const u8, reply_to: ?u64 = null },
    review: struct { repo: []const u8, pr: u64, event: ReviewEvent, body: []const u8 },
    push: struct { cwd: []const u8, remote: []const u8 = "origin", branch: []const u8, sha: ?[]const u8 = null, lease: ?[]const u8 = null, url: ?[]const u8 = null },
    /// target: the commit the release's tag is made at. Preflight resolves what the agent named
    /// to a full commit id, which is what runs, and keeps the name it gave in target_ref for the
    /// dialog (a caller's target_ref is dropped).
    release: struct { repo: []const u8, tag: []const u8, target: []const u8, title: []const u8, notes: []const u8, draft: bool = false, prerelease: bool = false, target_ref: ?[]const u8 = null },
    tag: struct { cwd: []const u8, remote: []const u8 = "origin", tag: []const u8, url: ?[]const u8 = null },
    api: struct { repo: []const u8, method: []const u8, path: []const u8, fields: []const Field = &.{} },
    /// One of the gh commands in gh_commands, run as gh <args> -R <repo>: args are the words
    /// after gh, without -R.
    gh: struct { repo: []const u8, args: []const []const u8 },
};

/// An action as one flat JSON object: {"kind":"merge", ...the fields...}.
pub fn actionJson(arena: Allocator, action: Action) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    var s: Stringify = .{ .writer = &aw.writer, .options = .{} };
    try s.beginObject();
    try s.objectField("kind");
    try s.write(@tagName(action));
    switch (action) {
        inline else => |payload| {
            const names = comptime std.meta.fieldNames(@TypeOf(payload));
            inline for (names) |name| {
                try s.objectField(name);
                try s.write(@field(payload, name));
            }
        },
    }
    try s.endObject();
    return aw.written();
}

/// The inverse of actionJson. Unknown keys are ignored; a missing required key, or a
/// kind that doesn't exist, is an error.
pub fn parseAction(arena: Allocator, json: []const u8) !Action {
    const root = try std.json.parseFromSliceLeaky(Value, arena, json, .{ .allocate = .alloc_always });
    if (root != .object) return error.BadAction;
    const kind_v = root.object.get("kind") orelse return error.BadAction;
    if (kind_v != .string) return error.BadAction;
    const kind = std.meta.stringToEnum(model.ApprovalKind, kind_v.string) orelse return error.BadAction;
    switch (kind) {
        inline else => |k| {
            const T = @FieldType(Action, @tagName(k));
            const payload = try std.json.parseFromValueLeaky(T, arena, root, .{ .ignore_unknown_fields = true });
            return @unionInit(Action, @tagName(k), payload);
        },
    }
}

/// One entry of a PR's check rollup: a CheckRun's name or a StatusContext's context, and how it stands.
pub const Check = struct { name: []const u8, outcome: Outcome };

/// What gh reports about a PR, reduced to what conditions and the card need. The checks_
/// counts cover every check in checks; evaluate recounts them without the ignored ones.
pub const Snapshot = struct {
    state: enum { open, closed, merged },
    head: []const u8,
    title: []const u8,
    additions: u64,
    deletions: u64,
    checks_total: u32,
    checks_pending: u32,
    checks_failed: u32,
    review_decision: []const u8,
    approvals: u32,
    changes_requested: u32,
    mergeable: enum { yes, no, unknown },
    merge_state: []const u8,
    checks: []const Check = &.{},
    /// The branch the PR merges into; "" when gh didn't say.
    base: []const u8 = "",
};

const snapshot_fields = "state,headRefOid,title,additions,deletions,statusCheckRollup,reviewDecision,latestReviews,mergeable,mergeStateStatus,baseRefName";

pub fn snapshotArgv(arena: Allocator, gh: []const u8, repo: []const u8, pr: u64) ![]const []const u8 {
    return arena.dupe([]const u8, &.{ gh, "pr", "view", try std.fmt.allocPrint(arena, "{d}", .{pr}), "-R", repo, "--json", snapshot_fields });
}

fn str(obj: std.json.ObjectMap, key: []const u8) []const u8 {
    const v = obj.get(key) orelse return "";
    return if (v == .string) v.string else "";
}

fn num(obj: std.json.ObjectMap, key: []const u8) u64 {
    const v = obj.get(key) orelse return 0;
    return if (v == .integer and v.integer >= 0) @intCast(v.integer) else 0;
}

fn oneOf(s: []const u8, comptime words: []const []const u8) bool {
    inline for (words) |w| if (std.mem.eql(u8, s, w)) return true;
    return false;
}

pub fn parseSnapshot(arena: Allocator, json: []const u8) !Snapshot {
    const root = try std.json.parseFromSliceLeaky(Value, arena, json, .{ .allocate = .alloc_always });
    if (root != .object) return error.BadSnapshot;
    if (str(root.object, "state").len == 0 or str(root.object, "headRefOid").len == 0) return error.BadSnapshot;
    const o = root.object;

    var snap: Snapshot = .{
        .state = .open,
        .head = str(o, "headRefOid"),
        .title = str(o, "title"),
        .additions = num(o, "additions"),
        .deletions = num(o, "deletions"),
        .checks_total = 0,
        .checks_pending = 0,
        .checks_failed = 0,
        .review_decision = str(o, "reviewDecision"),
        .approvals = 0,
        .changes_requested = 0,
        .mergeable = .unknown,
        .merge_state = str(o, "mergeStateStatus"),
        .base = str(o, "baseRefName"),
    };
    const state = str(o, "state");
    if (std.mem.eql(u8, state, "MERGED")) snap.state = .merged else if (std.mem.eql(u8, state, "CLOSED")) snap.state = .closed;
    const mergeable = str(o, "mergeable");
    if (std.mem.eql(u8, mergeable, "MERGEABLE")) snap.mergeable = .yes else if (std.mem.eql(u8, mergeable, "CONFLICTING")) snap.mergeable = .no;

    if (o.get("statusCheckRollup")) |rollup| if (rollup == .array) {
        var checks: std.ArrayList(Check) = .empty;
        for (rollup.array.items) |item| {
            if (item != .object) continue;
            const outcome = checkOutcome(item.object);
            snap.checks_total += 1;
            switch (outcome) {
                .ok => {},
                .failed => snap.checks_failed += 1,
                .pending => snap.checks_pending += 1,
            }
            const is_status = std.mem.eql(u8, str(item.object, "__typename"), "StatusContext");
            try checks.append(arena, .{ .name = str(item.object, if (is_status) "context" else "name"), .outcome = outcome });
        }
        snap.checks = checks.items;
    };
    if (o.get("latestReviews")) |reviews| if (reviews == .array) {
        for (reviews.array.items) |item| {
            if (item != .object) continue;
            const rs = str(item.object, "state");
            if (std.mem.eql(u8, rs, "APPROVED")) snap.approvals += 1;
            if (std.mem.eql(u8, rs, "CHANGES_REQUESTED")) snap.changes_requested += 1;
        }
    };
    return snap;
}

pub const Outcome = enum { ok, failed, pending };

/// A CheckRun is ok when completed as success, neutral or skipped, failed when
/// completed any other settled way, and pending until it completes. A StatusContext
/// is judged on its state alone.
fn checkOutcome(o: std.json.ObjectMap) Outcome {
    if (std.mem.eql(u8, str(o, "__typename"), "StatusContext")) {
        const s = str(o, "state");
        if (std.mem.eql(u8, s, "SUCCESS")) return .ok;
        if (oneOf(s, &.{ "FAILURE", "ERROR" })) return .failed;
        return .pending;
    }
    if (!std.mem.eql(u8, str(o, "status"), "COMPLETED")) return .pending;
    const c = str(o, "conclusion");
    if (oneOf(c, &.{ "SUCCESS", "NEUTRAL", "SKIPPED" })) return .ok;
    if (oneOf(c, &.{ "FAILURE", "CANCELLED", "TIMED_OUT", "ACTION_REQUIRED", "STARTUP_FAILURE" })) return .failed;
    return .pending;
}

/// Why an action's values can't go into a command. Everything an agent chose is
/// checked before it reaches an argv or a refspec.
pub const ArgError = error{BadArg};

fn isNameByte(c: u8, extra: []const u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '.' or c == '_' or c == '-' or std.mem.indexOfScalar(u8, extra, c) != null;
}

fn namePart(s: []const u8) bool {
    if (s.len == 0 or s[0] == '-' or std.mem.eql(u8, s, ".") or std.mem.eql(u8, s, "..")) return false;
    for (s) |c| if (!isNameByte(c, "")) return false;
    return true;
}

/// owner/name, each part letters, digits, dot, underscore or dash.
pub fn validRepo(s: []const u8) bool {
    const slash = std.mem.indexOfScalar(u8, s, '/') orelse return false;
    return namePart(s[0..slash]) and namePart(s[slash + 1 ..]);
}

/// "owner/name" of an API path repos/<owner>/<name>[/...], as a slice of it; null for any
/// other path, which may reach any repo. validateAction judges the parts.
pub fn apiPathRepo(path: []const u8) ?[]const u8 {
    const prefix = "repos/";
    if (!std.mem.startsWith(u8, path, prefix)) return null;
    const rest = path[prefix.len..];
    const owner_end = std.mem.findScalar(u8, rest, '/') orelse return null;
    const name_end = std.mem.findScalarPos(u8, rest, owner_end + 1, '/') orelse rest.len;
    if (name_end == owner_end + 1) return null;
    return rest[0..name_end];
}

fn validRemote(s: []const u8) bool {
    if (s.len == 0 or s[0] == '-') return false;
    for (s) |c| if (!isNameByte(c, "")) return false;
    return true;
}

/// The git ref-name rules that matter for a branch or tag put in a refspec or argv.
fn validRef(s: []const u8) bool {
    if (s.len == 0 or s[0] == '-' or s[0] == '/') return false;
    if (std.mem.indexOf(u8, s, "..") != null or std.mem.indexOf(u8, s, "@{") != null) return false;
    if (std.mem.endsWith(u8, s, ".lock") or std.mem.endsWith(u8, s, "/") or std.mem.endsWith(u8, s, ".")) return false;
    for (s) |c| {
        if (c <= ' ' or c == 0x7f) return false;
        if (std.mem.indexOfScalar(u8, ":~^?*[\\", c) != null) return false;
    }
    return true;
}

/// A push url: not empty, not a flag, no whitespace or control characters.
fn validUrl(s: []const u8) bool {
    if (s.len == 0 or s[0] == '-') return false;
    for (s) |c| if (c <= ' ' or c == 0x7f) return false;
    return true;
}

fn validHex(s: []const u8) bool {
    if (s.len < 7 or s.len > 64) return false;
    for (s) |c| if (!std.ascii.isHex(c)) return false;
    return true;
}

fn validApiPath(s: []const u8) bool {
    if (s.len == 0 or s[0] == '-' or s[0] == '/' or std.mem.indexOf(u8, s, "..") != null) return false;
    for (s) |c| if (c <= ' ' or c == 0x7f) return false;
    return true;
}

fn validFieldKey(s: []const u8) bool {
    if (s.len == 0 or s[0] == '-') return false;
    for (s) |c| if (!isNameByte(c, "[]")) return false;
    return true;
}

/// The options gh reads for one command: the letters and names that take a value, and those
/// that take none (gh's own --help is one too). -R and --repo are refused before it is asked.
const GhSpec = struct {
    value_short: []const u8 = "",
    value_long: []const []const u8 = &.{},
    bool_short: []const u8 = "",
    bool_long: []const []const u8 = &.{},
};

/// A gh command a gh action may run, named by its first two arguments, with the options gh
/// 2.103 gives it. needs_pr: gh refuses it under -R unless it names the PR (a number or a
/// branch; a URL is refused anyway).
const GhCommand = struct { group: []const u8, verb: []const u8, spec: GhSpec, needs_pr: bool = false };

const pr_close_spec: GhSpec = .{ .value_short = "c", .value_long = &.{"comment"}, .bool_short = "d", .bool_long = &.{"delete-branch"} };

/// The ones the user gated besides merges, comments, reviews and releases.
const gh_commands = [_]GhCommand{
    .{ .group = "workflow", .verb = "run", .spec = .{ .value_short = "Ffr", .value_long = &.{ "field", "raw-field", "ref" }, .bool_long = &.{"json"} } },
    .{ .group = "run", .verb = "cancel", .spec = .{ .bool_long = &.{"force"} } },
    .{ .group = "run", .verb = "rerun", .spec = .{ .value_short = "j", .value_long = &.{"job"}, .bool_short = "d", .bool_long = &.{ "debug", "failed" } } },
    .{ .group = "pr", .verb = "close", .spec = pr_close_spec, .needs_pr = true },
    .{ .group = "pr", .verb = "update-branch", .spec = .{ .bool_long = &.{"rebase"} }, .needs_pr = true },
};
const max_gh_args = 32;
const max_gh_arg_len = 4096;

fn ghCommand(args: []const []const u8) ?GhCommand {
    if (args.len < 2) return null;
    for (gh_commands) |c| {
        if (std.mem.eql(u8, args[0], c.group) and std.mem.eql(u8, args[1], c.verb)) return c;
    }
    return null;
}

fn named(names: []const []const u8, name: []const u8) bool {
    for (names) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

/// How gh reads a run of short options (-d, -dc, -cbye, -j=77), as its flag parser does.
const ShortRun = struct {
    /// It reaches R before any value: a second repo.
    repo: bool = false,
    /// It holds a letter the command doesn't have.
    unknown: bool = false,
    /// The letter whose value it ends on, if any.
    letter: ?u8 = null,
    /// Where that value starts in the word; null when it is the next word.
    at: ?usize = null,
};

fn shortRun(word: []const u8, spec: GhSpec) ShortRun {
    var out: ShortRun = .{};
    var i: usize = 1;
    while (i < word.len) : (i += 1) {
        const ch = word[i];
        if (ch == 'R') return .{ .repo = true };
        const rest = word[i..];
        const takes = std.mem.findScalar(u8, spec.value_short, ch) != null;
        if (!takes and std.mem.findScalar(u8, spec.bool_short, ch) == null) out.unknown = true;
        // -x=value gives x the rest of the word, a value letter or not.
        if (rest.len > 2 and rest[1] == '=') {
            if (takes) {
                out.letter = ch;
                out.at = i + 2;
            }
            return out;
        }
        if (!takes) continue;
        out.letter = ch;
        out.at = if (rest.len > 1) i + 1 else null;
        return out;
    }
    return out;
}

/// How many operands gh reads after the command: the words that are neither options nor
/// their values.
fn ghOperands(args: []const []const u8, spec: GhSpec) usize {
    var n: usize = 0;
    var i: usize = 2;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (a.len < 2 or a[0] != '-') {
            n += 1;
        } else if (a[1] == '-') {
            if (std.mem.findScalar(u8, a, '=') == null and named(spec.value_long, a[2..])) i += 1;
        } else {
            const run = shortRun(a, spec);
            if (run.letter != null and run.at == null) i += 1;
        }
    }
    return n;
}

/// Whether gh would give an option in word the word after it.
fn waitsForValue(word: []const u8, spec: GhSpec) bool {
    if (word.len < 2 or word[0] != '-') return false;
    if (word[1] == '-') {
        const name = word[2..];
        // An option it doesn't know may take one.
        return std.mem.findScalar(u8, name, '=') == null and !named(spec.bool_long, name) and !std.mem.eql(u8, name, "help");
    }
    const run = shortRun(word, spec);
    return run.unknown or (run.letter != null and run.at == null);
}

/// Text an approver can read as it is: valid UTF-8 with no control character (C0, DEL or C1)
/// and no bidi control that could make it read as something else.
fn plainText(s: []const u8) bool {
    const view = std.unicode.Utf8View.init(s) catch return false;
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| switch (cp) {
        0...0x1f, 0x7f...0x9f, 0x200e, 0x200f, 0x202a...0x202e, 0x2066...0x2069 => return false,
        else => {},
    };
    return true;
}

/// A gh action's arguments: one of gh_commands, written exactly, then the rest, at most
/// max_gh_args in all and each at most max_gh_arg_len bytes. None may name the repo (-R,
/// --repo, or an R in a run of short options before any value: runArgv adds it), end the
/// options ("--" would make that -R an operand), give a URL (gh takes a PR's repo from one over
/// -R), read a file (@file, key=@file) or hold a control or bidi character. The last may not be
/// an option waiting for its value, which would be runArgv's -R. pr close and pr update-branch
/// name the PR.
fn validGhArgs(args: []const []const u8) bool {
    if (args.len > max_gh_args) return false;
    const command = ghCommand(args) orelse return false;
    for (args) |arg| {
        if (arg.len > max_gh_arg_len) return false;
        if (std.mem.startsWith(u8, arg, "-R") or std.mem.startsWith(u8, arg, "--repo") or std.mem.eql(u8, arg, "--")) return false;
        if (arg.len > 1 and arg[0] == '-' and arg[1] != '-' and shortRun(arg, command.spec).repo) return false;
        if (std.mem.startsWith(u8, arg, "@") or std.mem.find(u8, arg, "=@") != null) return false;
        if (std.mem.find(u8, arg, "://") != null or std.ascii.startsWithIgnoreCase(arg, "http:") or std.ascii.startsWithIgnoreCase(arg, "https:")) return false;
        if (!plainText(arg)) return false;
    }
    if (waitsForValue(args[args.len - 1], command.spec)) return false;
    if (command.needs_pr and ghOperands(args, command.spec) == 0) return false;
    return true;
}

fn check(ok: bool) ArgError!void {
    if (!ok) return error.BadArg;
}

/// Refuses an action whose values could be read as a flag or point somewhere else.
/// runArgv applies it too; call it early to refuse a request before it is queued.
pub fn validateAction(action: Action) ArgError!void {
    switch (action) {
        .merge => |m| {
            try check(validRepo(m.repo));
            if (m.base) |b| try check(validRef(b));
        },
        .comment => |c| try check(validRepo(c.repo)),
        .review => |r| try check(validRepo(r.repo)),
        .push => |p| {
            try check(validRemote(p.remote) and validRef(p.branch));
            if (p.sha) |s| try check(validHex(s));
            if (p.lease) |l| try check(validHex(l));
            if (p.url) |u| try check(validUrl(u));
        },
        // The target goes into an API path (preflight reads the commit it names) and after
        // --target: a ref's rules, and no '%' or '#' to hide another path.
        .release => |r| try check(validRepo(r.repo) and validRef(r.tag) and validRef(r.target) and std.mem.findAny(u8, r.target, "%#") == null),
        .tag => |t| {
            try check(validRemote(t.remote) and validRef(t.tag));
            if (t.url) |u| try check(validUrl(u));
        },
        .api => |p| {
            try check(validRepo(p.repo) and validApiPath(p.path));
            try check(oneOf(p.method, &.{ "GET", "POST", "PUT", "PATCH", "DELETE" }));
            for (p.fields) |f| try check(validFieldKey(f.key));
        },
        .gh => |g| try check(validRepo(g.repo) and validGhArgs(g.args)),
    }
}

/// What a pleroma_api call does that another kind's rule governs. merge: it merges a pull
/// request or a branch, which only pleroma_merge may do. comment, review, release: a write to
/// those endpoints, which the stricter of the api rule and that kind's rule governs. gh: what
/// gh workflow run, run cancel, run rerun, pr close or pr update-branch does (re-running,
/// cancelling or dispatching a workflow run, editing a PR or updating its branch), which the
/// stricter of the api rule and the gh rule governs.
pub const ApiEndpoint = enum { other, merge, comment, review, release, gh };

/// Judged on the path's segments, any case, with empty and "." ones and a query string or
/// fragment left out (GitHub or the URL may read a path either way), whatever repo it names:
/// repos/<owner>/<name>/... or repositories/<id>/.... A read (GET) is never one of these.
/// GraphQL: any field naming a merge mutation is a merge.
pub fn apiEndpoint(method: []const u8, path: []const u8, fields: []const Field) ApiEndpoint {
    if (std.ascii.eqlIgnoreCase(method, "GET")) return .other;
    const bare = path[0 .. std.mem.findAny(u8, path, "?#") orelse path.len];
    var segs: [8][]const u8 = undefined;
    var n: usize = 0;
    var it = std.mem.tokenizeScalar(u8, bare, '/');
    while (it.next()) |s| {
        if (std.mem.eql(u8, s, ".")) continue;
        if (n == segs.len) break;
        segs[n] = s;
        n += 1;
    }
    const seg = segs[0..n];
    if (seg.len == 1 and std.ascii.eqlIgnoreCase(seg[0], "graphql")) {
        const mutations = [_][]const u8{ "mergePullRequest", "enablePullRequestAutoMerge", "enqueuePullRequest", "mergeBranch" };
        for (fields) |f| for (mutations) |m| if (std.ascii.findIgnoreCase(f.value, m) != null) return .merge;
        // updatePullRequest covers updatePullRequestBranch, and a state: CLOSED edit.
        for (fields) |f| for ([_][]const u8{ "closePullRequest", "updatePullRequest" }) |m| if (std.ascii.findIgnoreCase(f.value, m) != null) return .gh;
        return .other;
    }
    const prefix: usize = if (seg.len > 0 and std.ascii.eqlIgnoreCase(seg[0], "repos")) 3 else if (seg.len > 0 and std.ascii.eqlIgnoreCase(seg[0], "repositories")) 2 else return .other;
    if (seg.len <= prefix) return .other;
    const rest = seg[prefix..];
    const is = struct {
        fn at(s: []const []const u8, i: usize, word: []const u8) bool {
            return i < s.len and std.ascii.eqlIgnoreCase(s[i], word);
        }
    }.at;
    // repos/o/n/merges merges one branch into another; pulls/<n>/merge merges a PR.
    if (is(rest, 0, "merges")) return .merge;
    if (is(rest, 0, "pulls") and is(rest, 2, "merge")) return .merge;
    if (is(rest, 0, "releases")) return .release;
    if (is(rest, 0, "pulls") and is(rest, 2, "reviews")) return .review;
    // Issue and PR comments (and their edits and replies), and commit comments.
    if ((is(rest, 0, "issues") or is(rest, 0, "pulls")) and (is(rest, 1, "comments") or is(rest, 2, "comments"))) return .comment;
    if (is(rest, 0, "commits") and is(rest, 2, "comments")) return .comment;
    if (is(rest, 0, "comments")) return .comment;
    // Actions runs re-run or cancelled, jobs re-run, workflows dispatched.
    if (is(rest, 0, "actions")) {
        if (is(rest, 1, "runs") and rest.len == 4) for ([_][]const u8{ "rerun", "rerun-failed-jobs", "cancel", "force-cancel" }) |v| if (is(rest, 3, v)) return .gh;
        if (is(rest, 1, "jobs") and rest.len == 4 and is(rest, 3, "rerun")) return .gh;
        if (is(rest, 1, "workflows") and rest.len == 4 and is(rest, 3, "dispatches")) return .gh;
    }
    // Any edit of a PR (closing it is one), and updating its branch. A PR is an issue too, so
    // an issue edit that sets the state may close one.
    if (is(rest, 0, "pulls") and rest.len == 2) return .gh;
    if (is(rest, 0, "issues") and rest.len == 2) for (fields) |f| if (std.ascii.eqlIgnoreCase(f.key, "state")) return .gh;
    if (is(rest, 0, "pulls") and is(rest, 2, "update-branch")) return .gh;
    return .other;
}

pub const Evaluation = struct { met: bool, unmet: []const model.Condition, ci_failed: bool };

/// The merge states GitHub lets a merge through in: clean, with hooks to run, or unstable (only
/// checks that aren't required fail). BEHIND, BLOCKED, DIRTY, DRAFT and UNKNOWN are not among
/// them, though gh reports mergeable as MERGEABLE for the first two.
fn mergeStateAllows(state: []const u8) bool {
    return oneOf(state, &.{ "CLEAN", "HAS_HOOKS", "UNSTABLE" });
}

/// Whether a check's name fits one of the ignore patterns (exact names or '*' globs, any case).
fn ignored(name: []const u8, ignore: []const []const u8) bool {
    for (ignore) |p| if (config.matches(p, name)) return true;
    return false;
}

/// Which of the conditions the snapshot doesn't meet. Checks whose names fit ignore are left
/// out of the ci count (a PR left with no check has no ci), and out of ci_failed. ci_failed is
/// about the snapshot, whatever the conditions are.
pub fn evaluate(arena: Allocator, snap: Snapshot, conditions: []const model.Condition, ignore: []const []const u8) !Evaluation {
    var total = snap.checks_total;
    var pending = snap.checks_pending;
    var failed = snap.checks_failed;
    if (ignore.len > 0) {
        total = 0;
        pending = 0;
        failed = 0;
        for (snap.checks) |c| {
            if (ignored(c.name, ignore)) continue;
            total += 1;
            switch (c.outcome) {
                .ok => {},
                .failed => failed += 1,
                .pending => pending += 1,
            }
        }
    }
    var unmet: std.ArrayList(model.Condition) = .empty;
    for (conditions) |c| {
        const ok = switch (c) {
            .ci => total > 0 and pending == 0 and failed == 0,
            .reviewed => std.mem.eql(u8, snap.review_decision, "APPROVED") or
                (snap.review_decision.len == 0 and snap.approvals > 0 and snap.changes_requested == 0),
            .mergeable => snap.mergeable == .yes and mergeStateAllows(snap.merge_state),
        };
        if (!ok) try unmet.append(arena, c);
    }
    return .{ .met = unmet.items.len == 0, .unmet = unmet.items, .ci_failed = failed > 0 };
}

/// The command that runs an action. head is the PR head the user approved (the merge
/// is pinned to it; a push without its own sha pushes it). body_file holds the text
/// of a comment, review or release, written by the caller. A push or a tag runs in mirror,
/// Pleroma's bare repo (named with --git-dir, which safe.bareRepository=explicit allows), after
/// fetchArgv has brought its commit or tag in, and goes to the action's url (error.MissingUrl
/// without one), so only the user's global and system git config apply; --no-follow-tags
/// keeps a push.followTags there from sending other tags along. Values are validated first
/// (error.BadArg). git gets "--" before its positionals; gh release create is left to the
/// validation, which keeps a tag from starting with a dash.
pub fn runArgv(arena: Allocator, gh: []const u8, git: []const u8, mirror: ?[]const u8, action: Action, head: ?[]const u8, body_file: ?[]const u8) ![]const []const u8 {
    try validateAction(action);
    var a: std.ArrayList([]const u8) = .empty;
    switch (action) {
        .merge => |m| {
            try a.appendSlice(arena, &.{ gh, "pr", "merge", try num_s(arena, m.pr), "-R", m.repo });
            try a.append(arena, switch (m.method) {
                .merge => "--merge",
                .squash => "--squash",
                .rebase => "--rebase",
            });
            try a.appendSlice(arena, &.{ "--match-head-commit", head orelse return error.MissingHead });
        },
        .comment => |c| {
            const f = try bodyArg(arena, body_file);
            if (c.reply_to) |id| {
                const path = try std.fmt.allocPrint(arena, "repos/{s}/pulls/{d}/comments/{d}/replies", .{ c.repo, c.number, id });
                try a.appendSlice(arena, &.{ gh, "api", path, "-F", f });
            } else {
                const path = try std.fmt.allocPrint(arena, "repos/{s}/issues/{d}/comments", .{ c.repo, c.number });
                try a.appendSlice(arena, &.{ gh, "api", path, "-F", f });
            }
        },
        .review => |r| {
            const flag = switch (r.event) {
                .comment => "--comment",
                .approve => "--approve",
                .request_changes => "--request-changes",
            };
            try a.appendSlice(arena, &.{ gh, "pr", "review", try num_s(arena, r.pr), "-R", r.repo, flag, "--body-file", body_file orelse return error.MissingBodyFile });
        },
        .push => |p| {
            const sha = p.sha orelse head orelse return error.MissingHead;
            try check(validHex(sha));
            const url = p.url orelse return error.MissingUrl;
            try a.appendSlice(arena, &.{ git, try gitDirArg(arena, mirror orelse return error.MissingMirror), "push", "--no-follow-tags" });
            if (p.lease) |l| try a.append(arena, try std.fmt.allocPrint(arena, "--force-with-lease=refs/heads/{s}:{s}", .{ p.branch, l }));
            try a.appendSlice(arena, &.{ "--", url, try std.fmt.allocPrint(arena, "{s}:refs/heads/{s}", .{ sha, p.branch }) });
        },
        .release => |r| {
            try a.appendSlice(arena, &.{ gh, "release", "create", r.tag, "-R", r.repo, "--target", r.target, "--title", r.title, "--notes-file", body_file orelse return error.MissingBodyFile });
            if (r.draft) try a.append(arena, "--draft");
            if (r.prerelease) try a.append(arena, "--prerelease");
        },
        .tag => |t| {
            const url = t.url orelse return error.MissingUrl;
            try a.appendSlice(arena, &.{ git, try gitDirArg(arena, mirror orelse return error.MissingMirror), "push", "--no-follow-tags", "--", url, try std.fmt.allocPrint(arena, "refs/tags/{s}", .{t.tag}) });
        },
        .api => |p| {
            try a.appendSlice(arena, &.{ gh, "api", "-X", p.method, p.path });
            // -F types true, false, null and integers, and reads a value starting with '@' from
            // a file: only those plain literals go with -F, everything else as text with -f.
            for (p.fields) |f| try a.appendSlice(arena, &.{ if (typedLiteral(f.value)) "-F" else "-f", try std.fmt.allocPrint(arena, "{s}={s}", .{ f.key, f.value }) });
        },
        .gh => |g| {
            try a.append(arena, gh);
            try a.appendSlice(arena, g.args);
            try a.appendSlice(arena, &.{ "-R", g.repo });
        },
    }
    return a.items;
}

/// Where a push's commit is kept in the mirror: refs/pleroma/push/<request seq>. Later fetches
/// send these refs as haves, so only new objects come across; the runner keeps the newest few.
pub const push_refs = "refs/pleroma/push/";

/// The command that brings a push's commit, or a tag, into mirror from the agent's repo, whose
/// git dir source is (git -C <cwd> rev-parse --absolute-git-dir, so a cwd in a subfolder or a
/// linked worktree works; it must be absolute). A push's commit goes to push_refs ++ seq, a tag
/// to its own name (forced, so the mirror holds what the repo has now); no other tag comes
/// along, and nothing goes to FETCH_HEAD. head is as for runArgv. null for any other action.
pub fn fetchArgv(arena: Allocator, git: []const u8, mirror: []const u8, source: []const u8, action: Action, head: ?[]const u8, seq: u64) !?[]const []const u8 {
    try validateAction(action);
    const spec = switch (action) {
        .push => |p| blk: {
            const sha = p.sha orelse head orelse return error.MissingHead;
            try check(validHex(sha));
            break :blk try std.fmt.allocPrint(arena, "+{s}:{s}{d}", .{ sha, push_refs, seq });
        },
        .tag => |t| try std.fmt.allocPrint(arena, "+refs/tags/{s}:refs/tags/{s}", .{ t.tag, t.tag }),
        else => return null,
    };
    try check(std.fs.path.isAbsolute(source));
    return try arena.dupe([]const u8, &.{ git, try gitDirArg(arena, mirror), "fetch", "--no-tags", "--no-write-fetch-head", source, spec });
}

/// --git-dir=<dir>: a bare repo named this way is used even under safe.bareRepository=explicit.
pub fn gitDirArg(arena: Allocator, dir: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "--git-dir={s}", .{dir});
}

/// Where a push goes, for a summary: the GitHub repo its url names, else the url, else the
/// remote's name (a request from before urls were stored).
fn pushTarget(url: ?[]const u8, remote: []const u8) []const u8 {
    const u = url orelse return remote;
    return repoFromRemote(u) orelse u;
}

fn num_s(arena: Allocator, n: u64) ![]const u8 {
    return std.fmt.allocPrint(arena, "{d}", .{n});
}

fn bodyArg(arena: Allocator, body_file: ?[]const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "body=@{s}", .{body_file orelse return error.MissingBodyFile});
}

fn plural(n: u64) []const u8 {
    return if (n == 1) "" else "s";
}

/// A short phrase for the PR's title and size, or "" with no snapshot. Its checks are left to
/// displayText: a summary is reused in later mail, where they would be stale.
fn snapPhrase(arena: Allocator, snap: ?Snapshot) ![]const u8 {
    const s = snap orelse return "";
    return std.fmt.allocPrint(arena, " \"{s}\" (+{d}/-{d})", .{ s.title, s.additions, s.deletions });
}

fn intoPhrase(arena: Allocator, base: ?[]const u8) ![]const u8 {
    return if (base) |b| std.fmt.allocPrint(arena, " into {s}", .{b}) else "";
}

/// A value gh api's -F sends typed: exactly true, false or null, or a plain integer (an optional
/// minus, then digits with no leading zero). Never one starting with '@', which -F reads as a file.
fn typedLiteral(v: []const u8) bool {
    if (oneOf(v, &.{ "true", "false", "null" })) return true;
    const digits = if (std.mem.startsWith(u8, v, "-")) v[1..] else v;
    if (digits.len == 0 or digits.len > 18) return false;
    if (digits.len > 1 and digits[0] == '0') return false;
    for (digits) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

fn asPhrase(arena: Allocator, login: ?[]const u8) ![]const u8 {
    return if (login) |l| std.fmt.allocPrint(arena, " as @{s}", .{l}) else "";
}

/// A gh action's command line as runArgv runs it, gh <args> -R <repo>. An argument that isn't a
/// plain word is in single quotes (a quote in it as '\''), so the approver sees where each ends.
/// A pr close's comments are cut to summary_comment_max characters: displayText shows the one
/// gh posts in full.
fn ghLine(arena: Allocator, repo: []const u8, args: []const []const u8) ![]const u8 {
    const shown = try arena.dupe([]const u8, args);
    if (isPrClose(args)) {
        var i: usize = 2;
        while (nextComment(args, &i)) |c| {
            const word = args[c.arg];
            shown[c.arg] = try std.mem.concat(arena, u8, &.{ word[0..c.start], try capText(arena, word[c.start..]) });
        }
    }
    var aw: std.Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    try w.writeAll("gh");
    for (shown) |arg| {
        try w.writeByte(' ');
        if (plainWord(arg)) {
            try w.writeAll(arg);
            continue;
        }
        try w.writeByte('\'');
        for (arg) |c| if (c == '\'') try w.writeAll("'\\''") else try w.writeByte(c);
        try w.writeByte('\'');
    }
    try w.print(" -R {s}", .{repo});
    return aw.written();
}

fn plainWord(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, "-_./:=,+@%#", c) == null) return false;
    return true;
}

/// Where a comment a pr close posts sits in its arguments: the argument holding its text and
/// where the text starts in it (the argument's end for an option given no text).
const CommentAt = struct { arg: usize, start: usize };

/// The next comment from args[i.*] on, reading pr close's options as gh does: --comment <text>,
/// --comment=<text>, -c <text>, or -c in a run of short options, ending it (-dc <text>) or
/// followed by its text (-cbye, -dcbye, -c=bye).
fn nextComment(args: []const []const u8, i: *usize) ?CommentAt {
    while (i.* < args.len) {
        const k = i.*;
        const a = args[k];
        i.* += 1;
        if (std.mem.startsWith(u8, a, "--comment=")) return .{ .arg = k, .start = "--comment=".len };
        const run: ShortRun = if (std.mem.eql(u8, a, "--comment"))
            .{ .letter = 'c' }
        else if (a.len > 1 and a[0] == '-' and a[1] != '-')
            shortRun(a, pr_close_spec)
        else
            continue;
        if (run.letter == null or run.letter.? != 'c') continue;
        if (run.at) |at| return .{ .arg = k, .start = at };
        if (k + 1 == args.len) return .{ .arg = k, .start = a.len };
        i.* += 1;
        return .{ .arg = k + 1, .start = 0 };
    }
    return null;
}

fn isPrClose(args: []const []const u8) bool {
    return args.len >= 2 and std.mem.eql(u8, args[0], "pr") and std.mem.eql(u8, args[1], "close");
}

/// The comment a gh action's pr close posts: the last one given, as gh reads them (see
/// nextComment). null for no comment, and for any other command.
pub fn closeComment(args: []const []const u8) ?[]const u8 {
    if (!isPrClose(args)) return null;
    var i: usize = 2;
    var last: ?CommentAt = null;
    while (nextComment(args, &i)) |c| last = c;
    const c = last orelse return null;
    return args[c.arg][c.start..];
}

/// How many characters of a comment a summary shows.
const summary_comment_max = 80;

/// text, cut after summary_comment_max characters with "…".
fn capText(arena: Allocator, text: []const u8) ![]const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (n += 1) {
        if (n == summary_comment_max) return std.mem.concat(arena, u8, &.{ text[0..i], "…" });
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        i = @min(text.len, i + len);
    }
    return text;
}

/// One line saying what an action does, for a list or a notification.
pub fn summaryLine(arena: Allocator, action: Action, snap: ?Snapshot, login: ?[]const u8) ![]const u8 {
    const who = try asPhrase(arena, login);
    const pr = try snapPhrase(arena, snap);
    return switch (action) {
        .merge => |m| std.fmt.allocPrint(arena, "{s} {s}#{d}{s}{s}{s}", .{ @tagName(m.method), m.repo, m.pr, try intoPhrase(arena, m.base), pr, who }),
        .comment => |c| if (c.reply_to) |id|
            std.fmt.allocPrint(arena, "reply to comment {d} on {s}#{d}{s}", .{ id, c.repo, c.number, who })
        else
            std.fmt.allocPrint(arena, "comment on {s}#{d}{s}", .{ c.repo, c.number, who }),
        .review => |r| std.fmt.allocPrint(arena, "review ({s}) {s}#{d}{s}{s}", .{ @tagName(r.event), r.repo, r.pr, pr, who }),
        .push => |p| std.fmt.allocPrint(arena, "push {s} to {s} on {s}{s}", .{ p.sha orelse "HEAD", p.branch, pushTarget(p.url, p.remote), if (p.lease != null) " (force with lease)" else "" }),
        .release => |r| std.fmt.allocPrint(arena, "release {s} on {s}{s}{s}{s}", .{ r.tag, r.repo, if (r.draft) " (draft)" else "", if (r.prerelease) " (prerelease)" else "", who }),
        .tag => |t| std.fmt.allocPrint(arena, "push tag {s} to {s}", .{ t.tag, pushTarget(t.url, t.remote) }),
        // Named by its path: an API call reaches the repo the path names, or anything.
        .api => |p| std.fmt.allocPrint(arena, "gh api {s} {s} on {s} with {d} field{s}{s}", .{ p.method, p.path, apiPathRepo(p.path) orelse "the GitHub API", p.fields.len, plural(p.fields.len), who }),
        // The command line that runs.
        .gh => |g| std.fmt.allocPrint(arena, "{s}{s}", .{ try ghLine(arena, g.repo, g.args), who }),
    };
}

/// The full text an approver reads: the summary line, then the details, with any
/// body verbatim at the end.
pub fn displayText(arena: Allocator, action: Action, snap: ?Snapshot, login: ?[]const u8) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    try w.print("{s}\n", .{try summaryLine(arena, action, snap, login)});
    if (snap) |s| {
        try w.print("PR state: {s}, head {s}\nChecks: {d} total, {d} pending, {d} failed\nReview: {s}, {d} approval{s}, {d} requesting changes\nMergeable: {s} ({s})\n", .{
            @tagName(s.state),       s.head,
            s.checks_total,          s.checks_pending,
            s.checks_failed,         if (s.review_decision.len == 0) "none" else s.review_decision,
            s.approvals,             plural(s.approvals),
            s.changes_requested,     @tagName(s.mergeable),
            if (s.merge_state.len == 0) "unknown" else s.merge_state,
        });
    }
    switch (action) {
        .comment => |c| try w.print("\n{s}", .{c.body}),
        .review => |r| try w.print("\n{s}", .{r.body}),
        .release => |r| {
            try w.print("Target: {s}", .{r.target});
            if (r.target_ref) |name| if (!std.mem.eql(u8, name, r.target)) try w.print(" ({s})", .{name});
            try w.print("\nTitle: {s}\n\n{s}", .{ r.title, r.notes });
        },
        .api => |p| for (p.fields) |f| try w.print("{s}={s}\n", .{ f.key, f.value }),
        // A close's comment is posted as written.
        .gh => |g| if (closeComment(g.args)) |text| try w.print("\n{s}", .{text}),
        else => {},
    }
    return aw.written();
}

/// "owner/name" from a GitHub remote url (ssh, scp-like or https, with or without
/// .git), as a slice of the url; null for any other host or shape.
pub fn repoFromRemote(url: []const u8) ?[]const u8 {
    var rest = std.mem.trim(u8, url, " \t\r\n");
    const prefixes = [_][]const u8{ "https://github.com/", "http://github.com/", "ssh://git@github.com/", "git@github.com:" };
    var matched = false;
    for (prefixes) |p| if (std.mem.startsWith(u8, rest, p)) {
        rest = rest[p.len..];
        matched = true;
        break;
    };
    if (!matched) return null;
    while (std.mem.endsWith(u8, rest, "/")) rest = rest[0 .. rest.len - 1];
    if (std.mem.endsWith(u8, rest, ".git")) rest = rest[0 .. rest.len - 4];
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return null;
    if (slash == 0 or slash + 1 >= rest.len) return null;
    if (std.mem.indexOfScalar(u8, rest[slash + 1 ..], '/') != null) return null;
    return rest;
}
