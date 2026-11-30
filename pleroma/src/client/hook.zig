//! pleroma hook claude <event> [--gated]: the fail-open relay between Claude Code's
//! hooks and the server's hook decisions, and the approvals gate on Bash. The relay
//! exits 0 and never writes stderr. The gate never calls the server: it classifies the
//! command in this process (approvals/classify.zig), asks git where a push goes, and
//! fails closed.

const std = @import("std");
const builtin = @import("builtin");
const rt = @import("../rt.zig");
const paths = @import("../paths.zig");
const hooks = @import("../server/hooks.zig");
const client_mod = @import("client.zig");
const run = @import("../rex/run.zig");
const approvals_config = @import("../approvals/config.zig");
const classify = @import("../approvals/classify.zig");

const Allocator = std.mem.Allocator;
const Map = std.process.Environ.Map;

const max_stdin = 4 << 20;
/// What the gate reads of each answer git gives. An answer that long may have been cut
/// (run.zig drops the rest), so it denies (final review I1).
const max_git_output = 1 << 20;
const max_trimmed = 64 << 10;
const max_prompt = 4096;

pub fn cli(gpa: Allocator, args: []const []const u8) u8 {
    if (args.len < 2) return 0;
    const kind = std.meta.stringToEnum(hooks.Kind, args[0]) orelse return 0;
    const event = hooks.parseEvent(kind, args[1]) orelse return 0;
    const inert = hooks.inertOutput(kind, event);
    const gated = for (args[2..]) |a| {
        if (std.mem.eql(u8, a, "--gated")) break true;
    } else false;

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var raw: ?[]const u8 = null;
    if (event == .pre_tool) {
        raw = readStdin(arena);
        switch (bashGate(arena, raw.?, gated)) {
            .relay => {},
            .allow => return 0,
            .deny => |reason| return deny(arena, reason),
        }
    }
    const output = decide(arena, kind, args[1], raw) orelse inert;
    print(output);
    return 0;
}

/// The server's output, or null when anything at all goes wrong. raw is the input when it was
/// read already; otherwise stdin is read once PLEROMA_AGENT is known.
fn decide(arena: Allocator, kind: hooks.Kind, wire_event: []const u8, raw: ?[]const u8) ?[]const u8 {
    const env = rt.env();
    const agent = env.get("PLEROMA_AGENT") orelse return null;
    if (agent.len == 0) return null;

    const input = trim(arena, raw orelse readStdin(arena)) catch return null;
    const body = std.fmt.allocPrint(arena, "{{\"kind\":\"{t}\",\"event\":\"{s}\",\"input\":{s}}}", .{ kind, wire_event, input }) catch return null;

    var c = client_mod.Client.fromEnv(arena, rt.io(), env) catch return null;
    c.timeout_ms = 2000;
    const reply = c.post(arena, "/v1/hook", body) catch return null;
    if (reply.status != 200 or reply.json != .object) return null;
    const out = reply.json.object.get("output") orelse return null;
    if (out != .string) return null;
    return out.string;
}

// ---------------------------------------------------------------------------
// The approvals gate.

/// What the gate makes of a pre-tool input.
const Gate = union(enum) {
    /// Not Bash: the relay decides, as before approvals.
    relay,
    /// Print nothing, so Claude Code's own permissions decide.
    allow,
    /// Print a PreToolUse deny with this reason.
    deny: []const u8,
};

const unreadable = classify.denyReason(.unreadable, true);

/// Bash is never relayed. With approvals off (no marker, no --gated) it is allowed;
/// otherwise its command is classified here, against config's protected branches (every
/// branch when config.json can't be read). --gated
/// comes from the gated settings' Bash handler: it gates even when the marker is gone (a
/// launch keeps the settings it started with), and denies an input it can't read.
fn bashGate(arena: Allocator, raw: []const u8, gated: bool) Gate {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{}) catch
        return if (gated) .{ .deny = unreadable } else .relay;
    const tool = if (parsed == .object) parsed.object.get("tool_name") else null;
    if (tool == null or tool.? != .string) return if (gated) .{ .deny = unreadable } else .relay;
    // Another tool's own handler relays it.
    if (!std.mem.eql(u8, tool.?.string, "Bash")) return if (gated) .allow else .relay;

    const env = rt.env();
    const io = rt.io();
    const cfg: approvals_config.Config = if (paths.dataDir(arena, env)) |data| approvals_config.load(arena, io, data) else |_| .{};
    if (!gated and !cfg.on) return .allow;
    const reason = gateBash(arena, io, env, parsed.object, cfg) catch unreadable;
    return if (reason) |r| .{ .deny = r } else .allow;
}

/// The deny reason for a Bash input, or null to allow it. Any error denies as unreadable.
fn gateBash(arena: Allocator, io: std.Io, env: *const Map, input: std.json.ObjectMap, cfg: approvals_config.Config) !?[]const u8 {
    const tool_input = input.get("tool_input") orelse return error.Unreadable;
    if (tool_input != .object) return error.Unreadable;
    const command = tool_input.object.get("command") orelse return error.Unreadable;
    if (command != .string) return error.Unreadable;
    // With the marker on and rules that can't be read, the hook can't tell which branches are
    // protected, so every one is.
    // The request tools exist only while approvals is on with requests on: a gated launch whose
    // marker is gone, or whose data folder can't be found, is blocked with no tool to point at.
    const tools = cfg.on and cfg.requests;
    const protected: []const []const u8 = if (cfg.fail_closed) &.{"*"} else try approvals_config.protectedUnion(arena, cfg);
    const queries = switch (try classify.classify(arena, command.string, protected)) {
        .allow => return null,
        .deny => |shape| return classify.denyReason(shape, tools),
        .resolve => |qs| qs,
    };
    const cwd = input.get("cwd") orelse return error.Unreadable;
    if (cwd != .string or cwd.string.len == 0) return error.Unreadable;
    var pr: run.ProcessRunner = .{ .max_output = max_git_output };
    const exe = try paths.gitPath(arena, io, env);
    // One Git per folder, so each reads its push config once.
    var gits: std.ArrayList(*Git) = .empty;
    for (queries) |q| {
        const dir = (try pushDir(arena, io, cwd.string, q.dir, env.get("CDPATH"), builtin.os.tag == .windows)) orelse return unreadable;
        const git = for (gits.items) |g| {
            if (std.mem.eql(u8, g.cwd, dir)) break g;
        } else blk: {
            const g = try arena.create(Git);
            g.* = .{ .arena = arena, .runner = pr.runner(), .exe = exe, .cwd = dir, .tools = tools };
            try gits.append(arena, g);
            break :blk g;
        };
        if (try git.check(q, protected)) |reason| return reason;
    }
    return null;
}

/// The folder a push runs in, as bash's logical cd (cd -L, its default) reaches it: the
/// hook's cwd, or the query's dir (from git -C or a cd) taken from it, with '.' and '..'
/// resolved on the string so no '..' is left for git to resolve another way. On Windows Git
/// Bash's /x/... is drive X, and the result is X:/.... Null, which denies, when it can't be
/// told: ~, a relative dir while CDPATH is set (bash may have found it elsewhere), a '..'
/// above the filesystem or drive root (Git Bash's / is Git's own folder), a cwd that isn't
/// absolute (on Windows: on a drive), and on Windows a root-relative path that isn't a drive
/// (/tmp, //server, a leading backslash) or a drive-relative C:foo.
pub fn logicalDir(arena: Allocator, cwd: []const u8, dir: ?[]const u8, cdpath: ?[]const u8, windows: bool) !?[]const u8 {
    const d = dir orelse return cwd;
    const s = (try splitDir(arena, cwd, d, cdpath, windows)) orelse return null;
    var parts: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{ s.base, s.rest }) |part| {
        var it = std.mem.tokenizeAny(u8, part, s.seps);
        while (it.next()) |p| {
            if (std.mem.eql(u8, p, ".")) continue;
            if (std.mem.eql(u8, p, "..")) {
                if (parts.pop() == null) return null;
                continue;
            }
            try parts.append(arena, p);
        }
    }
    return try rootJoin(arena, s.root, parts.items);
}

/// cwd and dir as logicalDir reads them: root is "X:" on Windows and "" on POSIX, base is
/// cwd below its root when dir is relative (else empty), rest is dir below its root, and seps
/// are the separators. Null for the forms logicalDir refuses.
const Split = struct { root: []const u8, base: []const u8, rest: []const u8, seps: []const u8 };

fn splitDir(arena: Allocator, cwd: []const u8, d: []const u8, cdpath: ?[]const u8, windows: bool) !?Split {
    if (d.len == 0 or d[0] == '~') return null;
    const relative = if (windows) d[0] != '/' and !(d.len >= 2 and d[1] == ':') else d[0] != '/';
    if (relative) if (cdpath) |c| if (c.len > 0) return null;
    var s: Split = .{ .root = "", .base = "", .rest = d, .seps = if (windows) "/\\" else "/" };
    if (windows) {
        if (d[0] == '/') {
            if (d.len < 2 or !std.ascii.isAlphabetic(d[1]) or (d.len > 2 and d[2] != '/')) return null;
            s.root = try driveRoot(arena, d[1]);
            s.rest = d[2..];
        } else if (!relative) {
            if (!std.ascii.isAlphabetic(d[0]) or d.len < 3 or (d[2] != '/' and d[2] != '\\')) return null;
            s.root = try driveRoot(arena, d[0]);
            s.rest = d[2..];
        } else {
            if (d[0] == '\\') return null;
            if (cwd.len < 3 or !std.ascii.isAlphabetic(cwd[0]) or cwd[1] != ':' or (cwd[2] != '\\' and cwd[2] != '/')) return null;
            s.root = try driveRoot(arena, cwd[0]);
            s.base = cwd[2..];
        }
    } else if (relative) {
        if (cwd.len == 0 or cwd[0] != '/') return null;
        s.base = cwd;
    }
    return s;
}

fn driveRoot(arena: Allocator, letter: u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{c}:", .{std.ascii.toUpper(letter)});
}

/// "<root>/<parts joined by '/'>".
fn rootJoin(arena: Allocator, root: []const u8, parts: []const []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{s}/{s}", .{ root, try std.mem.join(arena, "/", parts) });
}

/// The folder a push runs in (logicalDir), or null to deny. A dir with '..' in it is walked
/// on disk too, since bash and git part ways there, on Windows as on POSIX. bash's cd -L
/// fails unless each folder before a '..' exists (afile/.., nosuch/..), and the shell stays
/// where it was; git -C (Git for Windows' too) and cd -P take each '..' from where a symlink
/// or junction really leads. The classifier doesn't say whether dir came from cd or git -C,
/// so both readings must reach the logical folder. A folder that doesn't exist is git's to
/// refuse: every check runs git there before it allows.
fn pushDir(arena: Allocator, io: std.Io, cwd: []const u8, dir: ?[]const u8, cdpath: ?[]const u8, windows: bool) !?[]const u8 {
    const logical = (try logicalDir(arena, cwd, dir, cdpath, windows)) orelse return null;
    const d = dir orelse return logical;
    const s = (try splitDir(arena, cwd, d, cdpath, windows)) orelse return null;
    var climbs = std.mem.tokenizeAny(u8, d, s.seps);
    while (climbs.next()) |p| {
        if (std.mem.eql(u8, p, "..")) break;
    } else return logical;
    // parts: the logical path so far. physical: where git -C has got to.
    var parts: std.ArrayList([]const u8) = .empty;
    var physical = try rootJoin(arena, s.root, &.{});
    for ([_][]const u8{ s.base, s.rest }) |part| {
        var it = std.mem.tokenizeAny(u8, part, s.seps);
        while (it.next()) |p| {
            if (std.mem.eql(u8, p, ".")) continue;
            if (std.mem.eql(u8, p, "..")) {
                if ((try realDir(arena, io, try rootJoin(arena, s.root, parts.items))) == null) return null;
                if (parts.pop() == null) return null;
                const real = (try realDir(arena, io, physical)) orelse return null;
                physical = std.fs.path.dirname(real) orelse return null;
                continue;
            }
            try parts.append(arena, p);
            physical = try std.fs.path.join(arena, &.{ physical, p });
        }
    }
    const reached = (try realDir(arena, io, logical)) orelse return null;
    const real = (try realDir(arena, io, physical)) orelse return null;
    return if (std.mem.eql(u8, reached, real)) logical else null;
}

/// The real path of the folder at path, symlinks and junctions resolved, or null when there
/// is no folder there.
fn realDir(arena: Allocator, io: std.Io, path: []const u8) !?[]const u8 {
    var dir = std.Io.Dir.cwd().openDir(io, path, .{}) catch return null;
    defer dir.close(io);
    return dir.realPathFileAlloc(io, ".", arena) catch null;
}

/// git in the folder a push runs in (pushDir), asked one question per call, each
/// bounded to 3 s. Only an exit git documents as an answer counts as one (see gitAnswer);
/// anything else is error.GitFailed, which denies. So is an answer of max_git_output bytes
/// or more: the push config past the cut could send the push elsewhere.
const Git = struct {
    arena: Allocator,
    runner: run.Runner,
    exe: []const u8,
    cwd: []const u8,
    /// Whether deny reasons point agents at the request tools (requests on).
    tools: bool = true,
    /// What this repo's push config says, read at the first need.
    push_config: ?PushConfig = null,

    const timeout_ms = 3000;

    fn call(self: *Git, args: []const []const u8) !run.Result {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(self.arena, &.{ self.exe, "-C", self.cwd });
        try argv.appendSlice(self.arena, args);
        const res = try self.runner.run(self.arena, argv.items, null, timeout_ms);
        if (res.stdout.len >= max_git_output or res.stderr.len >= max_git_output) return error.GitFailed;
        return res;
    }

    /// Whether the ref exists (rev-parse --verify --quiet).
    fn has(self: *Git, full_ref: []const u8) !bool {
        return gitAnswer(try self.call(&.{ "rev-parse", "--verify", "--quiet", full_ref }));
    }

    /// The deny reason for one push the classifier left to git, or null when it passes. Each
    /// check is the one its classify.PushCheck names.
    fn check(self: *Git, q: classify.PushQuery, protected: []const []const u8) !?[]const u8 {
        if (!plainName(q.src)) return unreadable;
        return switch (q.check) {
            .push_target => try self.pushTarget(q, protected),
            .src_tag => if (try self.has(try refPath(self.arena, "refs/tags/", q.src))) classify.denyReason(.tag_push, self.tools) else null,
            .remote_branch => try self.remoteBranch(q, protected),
        };
    }

    /// Where a push with no destination of its own goes, read from config as git push reads
    /// it, not from remote-tracking refs. An explicit HEAD goes to the current branch's own
    /// name. A named branch (feat/x or refs/heads/feat/x) goes to its own name, or under
    /// push.default upstream (or tracking) to its upstream (branch.<name>.merge). A bare push
    /// goes where push.default sends the current branch: its own name, its upstream, or under
    /// matching every branch the remote has by name. The local name always counts too, and a
    /// protected destination denies. A local tag of src's name denies, as does push config
    /// that can send more than one branch or under another name. Under upstream a branch with
    /// no upstream denies, and so does a detached HEAD.
    fn pushTarget(self: *Git, q: classify.PushQuery, protected: []const []const u8) !?[]const u8 {
        const heads = "refs/heads/";
        const head = std.mem.eql(u8, q.src, "HEAD");
        const full_ref = std.mem.startsWith(u8, q.src, heads);
        const shape: classify.Shape = if (q.lease) .force_push else .protected_push;
        if (!head and !full_ref and try self.has(try refPath(self.arena, "refs/tags/", q.src))) return classify.denyReason(.tag_push, self.tools);
        const cfg = try self.pushConfig();
        if (cfg.refspecs or (q.bare and cfg.mode == .matching)) return wide_push;
        if (cfg.mode == .unknown) return error.GitFailed;
        const branch = if (head) (try self.currentBranch()) orelse return detached else blk: {
            const name = if (full_ref) q.src[heads.len..] else q.src;
            if (name.len == 0 or !try self.has(try refPath(self.arena, heads, name))) return error.GitFailed;
            break :blk name;
        };
        if (classify.branchProtected(branch, protected) or classify.branchProtected(q.src, protected)) return classify.denyReason(shape, self.tools);
        // An explicit HEAD isn't mapped to an upstream: git sends it to its own name.
        if (cfg.mode != .upstream or (head and !q.bare)) return null;
        var found = false;
        for (cfg.merges) |m| {
            if (!std.mem.eql(u8, m.branch, branch)) continue;
            found = true;
            // An upstream that isn't a branch can't be judged here.
            if (m.ref.len == 0 or (std.mem.startsWith(u8, m.ref, "refs/") and !std.mem.startsWith(u8, m.ref, heads))) return error.GitFailed;
            if (classify.branchProtected(m.ref, protected)) return classify.denyReason(shape, self.tools);
        }
        if (!found) return try std.fmt.allocPrint(self.arena, "Under push.default upstream, git pushes {s} to its upstream, and it has none. Name both sides: git push -u origin {s}:{s}.", .{ branch, branch, branch });
        return null;
    }

    /// The branch HEAD is on, or null when HEAD is detached.
    fn currentBranch(self: *Git) !?[]const u8 {
        const res = try self.call(&.{ "symbolic-ref", "-q", "HEAD" });
        if (!try gitAnswer(res)) return null;
        const full = std.mem.trim(u8, res.stdout, " \t\r\n");
        const prefix = "refs/heads/";
        if (!std.mem.startsWith(u8, full, prefix) or full.len == prefix.len) return error.GitFailed;
        return full[prefix.len..];
    }

    /// This repo's push config, the user's included, in one `git config -z --get-regexp`:
    /// push.default (its last value wins, as in git), each remote's push refspecs and mirror
    /// flag, and each branch's upstream. With -z each entry is "key\nvalue\0" (no "\nvalue"
    /// for a bare key), so a value with a newline in it stays one value.
    fn pushConfig(self: *Git) !PushConfig {
        if (self.push_config) |c| return c;
        const res = try self.call(&.{ "config", "-z", "--get-regexp", "^(push\\.default|remote\\..+\\.(push|mirror)|branch\\..+\\.merge)$" });
        var c: PushConfig = .{};
        // false: none of these is set.
        if (try gitAnswer(res)) {
            var push_default: ?[]const u8 = null;
            var merges: std.ArrayList(Merge) = .empty;
            var entries = std.mem.splitScalar(u8, res.stdout, 0);
            while (entries.next()) |entry| {
                if (entry.len == 0) continue;
                const nl = std.mem.findScalar(u8, entry, '\n');
                const key = entry[0 .. nl orelse entry.len];
                const value: ?[]const u8 = if (nl) |i| entry[i + 1 ..] else null;
                const branch_prefix = "branch.";
                const merge_suffix = ".merge";
                if (std.mem.eql(u8, key, "push.default")) {
                    // A bare key isn't a mode git knows.
                    push_default = value orelse "";
                } else if (std.mem.startsWith(u8, key, branch_prefix) and std.mem.endsWith(u8, key, merge_suffix) and key.len > branch_prefix.len + merge_suffix.len) {
                    try merges.append(self.arena, .{ .branch = key[branch_prefix.len .. key.len - merge_suffix.len], .ref = value orelse "" });
                } else if (std.mem.endsWith(u8, key, ".mirror")) {
                    // A bare key is true; only a false value leaves it out.
                    if (value == null or !isFalse(value.?)) c.refspecs = true;
                } else {
                    c.refspecs = true;
                }
            }
            c.mode = pushMode(push_default);
            c.merges = merges.items;
        }
        self.push_config = c;
        return c;
    }

    /// A bare name a push deletes or leases passes only when the remote is known to have it
    /// as a branch (refs/remotes/<remote>/<name>) and it isn't protected.
    fn remoteBranch(self: *Git, q: classify.PushQuery, protected: []const []const u8) !?[]const u8 {
        const no = classify.denyReason(if (q.lease) .force_push else .delete_protected, self.tools);
        const remote = q.remote orelse return no;
        // refs/remotes/<remote>/HEAD names the remote's default branch, not a branch called HEAD.
        if (!plainName(remote) or std.mem.eql(u8, q.src, "HEAD") or classify.branchProtected(q.src, protected)) return no;
        return if (try self.has(try std.fmt.allocPrint(self.arena, "refs/remotes/{s}/{s}", .{ remote, q.src }))) null else no;
    }
};

/// What git's answer to a yes-or-no question is: exit 0 is yes, and exit 1 with nothing on
/// stderr is no (rev-parse --verify --quiet, symbolic-ref -q, config --get-regexp with no
/// match). Anything else, exit 1 with a message included, is error.GitFailed.
pub fn gitAnswer(res: run.Result) error{GitFailed}!bool {
    return switch (res.code) {
        0 => true,
        1 => if (res.stderr.len == 0) false else error.GitFailed,
        else => error.GitFailed,
    };
}

/// What push config says about a push with no destination of its own. refspecs: a remote's
/// push refspecs (they place a bare push and a bare refspec alike) or its mirror flag (git
/// push --mirror). mode: push.default. merges: each branch.<name>.merge.
const PushConfig = struct {
    refspecs: bool = false,
    mode: PushMode = .same_name,
    merges: []const Merge = &.{},
};

/// push.default, by where a push lands: same_name for simple (git's default), current and
/// nothing; upstream for upstream and tracking; matching; unknown for a value git refuses.
const PushMode = enum { same_name, upstream, matching, unknown };

const Merge = struct { branch: []const u8, ref: []const u8 };

fn pushMode(value: ?[]const u8) PushMode {
    const v = value orelse return .same_name;
    for ([_][]const u8{ "simple", "current", "nothing" }) |m| if (std.mem.eql(u8, v, m)) return .same_name;
    if (std.mem.eql(u8, v, "upstream") or std.mem.eql(u8, v, "tracking")) return .upstream;
    if (std.mem.eql(u8, v, "matching")) return .matching;
    return .unknown;
}

const wide_push = "This repo's push config can push several branches, or a branch under another name (push.default matching, or a remote's push or mirror setting). Name the branch on both sides: git push origin <branch>:<branch>.";

const detached = "Pleroma couldn't tell where this push goes: HEAD isn't on a branch. Name the destination, as in git push origin HEAD:<branch>.";

/// git's false: false, no, off or 0, in any letter case.
fn isFalse(value: []const u8) bool {
    for ([_][]const u8{ "false", "no", "off", "0" }) |f| {
        if (std.ascii.eqlIgnoreCase(value, f)) return true;
    }
    return false;
}

fn refPath(arena: Allocator, prefix: []const u8, name: []const u8) ![]const u8 {
    return std.mem.concat(arena, u8, &.{ prefix, name });
}

/// Whether name can go into a ref path as it is: no option, and none of the characters git
/// reads as revision syntax or forbids in a ref name (HEAD~1, x@{u}, a:b).
fn plainName(name: []const u8) bool {
    if (name.len == 0 or name[0] == '-') return false;
    if (std.mem.find(u8, name, "..") != null or std.mem.find(u8, name, "@{") != null) return false;
    for (name) |c| switch (c) {
        ' ', '~', '^', ':', '?', '*', '[', '\\', 0x7f => return false,
        else => if (c < 0x20) return false,
    };
    return true;
}

/// The deny printed when building one fails: the unreadable reason, which needs no escaping.
const fallback_deny = blk: {
    for (unreadable) |c| if (c == '"' or c == '\\' or c < 0x20) @compileError("the unreadable reason needs escaping");
    break :blk "{\"hookSpecificOutput\":{\"hookEventName\":\"PreToolUse\",\"permissionDecision\":\"deny\",\"permissionDecisionReason\":\"" ++ unreadable ++ "\"}}";
};

/// Prints a PreToolUse deny and exits 0: Claude Code blocks the call and shows the agent the
/// reason (spike S2). When it can't be written, exit 2 blocks the call without it.
fn deny(arena: Allocator, reason: []const u8) u8 {
    const out = std.json.Stringify.valueAlloc(arena, .{ .hookSpecificOutput = .{
        .hookEventName = "PreToolUse",
        .permissionDecision = "deny",
        .permissionDecisionReason = reason,
    } }, .{}) catch fallback_deny;
    return if (write(out)) 0 else 2;
}

// ---------------------------------------------------------------------------

/// Up to 4 MiB of stdin; the rest is read and dropped. Errors end the read.
fn readStdin(arena: Allocator) []const u8 {
    var rbuf: [16 * 1024]u8 = undefined;
    var reader = rt.stdin().readerStreaming(rt.io(), &rbuf);
    var all: std.ArrayList(u8) = .empty;
    var chunk: [16 * 1024]u8 = undefined;
    while (true) {
        const n = reader.interface.readSliceShort(&chunk) catch break;
        if (n == 0) break;
        if (all.items.len < max_stdin) {
            const take = @min(n, max_stdin - all.items.len);
            all.appendSlice(arena, chunk[0..take]) catch break;
        }
    }
    return all.items;
}

/// The fields decisions use, at most 64 KiB. Empty or invalid input is {}.
fn trim(arena: Allocator, raw: []const u8) ![]const u8 {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{ .allocate = .alloc_always }) catch return "{}";
    if (parsed != .object) return "{}";
    const full = try build(arena, parsed.object, true);
    if (full.len <= max_trimmed) return full;
    const without = try build(arena, parsed.object, false);
    if (without.len <= max_trimmed) return without;
    return "{}";
}

fn build(arena: Allocator, obj: std.json.ObjectMap, with_tool_input: bool) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var s: std.json.Stringify = .{ .writer = &out.writer };
    try s.beginObject();
    for ([_][]const u8{ "hook_event_name", "hookEventName", "tool_name", "stop_hook_active", "prompt" }) |key| {
        var value = obj.get(key) orelse continue;
        if (std.mem.eql(u8, key, "prompt") and value == .string) value = .{ .string = cut(value.string, max_prompt) };
        try s.objectField(key);
        try s.write(value);
    }
    if (with_tool_input) {
        if (obj.get("tool_name")) |t| if (t == .string and std.mem.eql(u8, t.string, "AskUserQuestion")) {
            if (obj.get("tool_input")) |ti| {
                try s.objectField("tool_input");
                try s.write(ti);
            }
        };
    }
    try s.endObject();
    return out.written();
}

/// s cut to at most n bytes, not inside a UTF-8 sequence.
fn cut(s: []const u8, n: usize) []const u8 {
    if (s.len <= n) return s;
    var end = n;
    while (end > 0 and (s[end] & 0xC0) == 0x80) end -= 1;
    return s[0..end];
}

fn print(text: []const u8) void {
    _ = write(text);
}

/// Writes text to stdout; false when it couldn't.
fn write(text: []const u8) bool {
    if (text.len == 0) return true;
    var buf: [4096]u8 = undefined;
    var w = rt.stdout().writerStreaming(rt.io(), &buf);
    w.interface.writeAll(text) catch return false;
    w.interface.flush() catch return false;
    return true;
}
