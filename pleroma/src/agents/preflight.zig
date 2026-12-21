//! The spawn preflight: runs in /v1/command before the Hub, checks that Claude Code
//! trusts the folder and that a brief file reads and isn't in Pleroma's data folder
//! (outside shared), makes paths canonical, and turns a resume or wake with no
//! transcript into a fresh one. It also takes the folder fingerprint a verdict or a
//! resubmit carries, which never refuses, and fills in an Archon's approval request:
//! its rule, login, head, summary and display, from the action, gh and git.
//! "Reference: preflight" in the P4 plan. A path problem is a refusal, never an error.

const std = @import("std");
const platform = @import("../platform.zig");
const paths = @import("../paths.zig");
const config = @import("../config.zig");
const rt = @import("../rt.zig");
const core = @import("../core/core.zig");
const routing = @import("../core/routing.zig");
const model = @import("../core/model.zig");
const state_mod = @import("../core/state.zig");
const api_mod = @import("../server/api.zig");
const hub_mod = @import("../server/hub.zig");
const log_mod = @import("../log.zig");
const trust = @import("trust.zig");
const git_mod = @import("git.zig");
const files = @import("files.zig");
const billing = @import("../billing/module.zig");
const apikey = @import("../billing/apikey.zig");
const money = @import("../billing/money.zig");
const approvals = @import("../approvals/config.zig");
const gh = @import("../approvals/gh.zig");
const approval_runner = @import("../approvals/runner.zig");
const run_mod = @import("../rex/run.zig");

const Allocator = std.mem.Allocator;
const Hub = hub_mod.Hub;
const Dir = std.Io.Dir;
const Refusal = routing.Refusal;

pub const Homes = struct {
    claude_json: []const u8,
    claude_projects: []const u8,
    claude_skills: []const u8,
    /// Where each Aeon's home is made: <aeon_homes>\<id> (the spec's aeon_home default; no setting until A3).
    aeon_homes: []const u8,
};

/// From USERPROFILE (Windows) or HOME (POSIX): .claude.json, .claude/projects, .claude/skills.
pub fn homesFromEnv(arena: Allocator, env: *const std.process.Environ.Map) !Homes {
    const home = platform.homeDir(env) orelse return if (platform.is_windows) error.NoUserProfile else error.HomeNotSet;
    return homesFromHome(arena, home);
}

/// The same paths under home.
pub fn homesFromHome(arena: Allocator, home: []const u8) !Homes {
    return .{
        .claude_json = try std.fs.path.join(arena, &.{ home, ".claude.json" }),
        .claude_projects = try std.fs.path.join(arena, &.{ home, ".claude", "projects" }),
        .claude_skills = try std.fs.path.join(arena, &.{ home, ".claude", "skills" }),
        .aeon_homes = try std.fs.path.join(arena, &.{ home, "projects", "pleroma-aeons" }),
    };
}

const max_trust_bytes = 64 << 20;

const claude_summon_msg = "Claude Code hasn't trusted {s} yet. Open Claude Code there once and accept the trust prompt, then summon again.";
const claude_spawn_msg = "Claude Code hasn't trusted {s} yet. Ask the user to open Claude Code there once and accept the trust prompt, then spawn again.";
const skill_msg = "The {s} skill isn't installed in {s}. Archons start with /{s}: install it (or unset PLEROMA_ARCHON_SKILL / archon_skill), then summon again.";
const aeon_trust_msg = "Claude Code hasn't trusted {s} yet. Open Claude Code there once and accept the trust prompt, then run pleroma wake {s} again.";
const api_off_msg = "API billing is off on this machine. The user can turn it on with pleroma api-billing on.";
const no_key_msg = "no API key; the user can put one in {s}";
const approvals_off_msg = "Approvals is off.";
const requests_off_msg = "Requests are off on this machine: the user does GitHub actions by hand.";
const approvals_no_git_msg = "Approvals needs git and gh, and serve has no git: set PLEROMA_GIT to git.exe's path.";
const ungated_msg = "Approvals is on and {s} can't be gated.";
const bad_action_msg = "action: a repo, branch, tag, remote, sha, method, path or field name isn't valid.";
const api_merge_msg = "action: that API call merges; ask with pleroma_merge, which pins the head the user approves.";
const bad_gh_msg = "action: pleroma_gh runs gh workflow run, run cancel, run rerun, pr close <pr> or pr update-branch <pr>, with at most 32 arguments: no -R, --repo, -- or URL, no @file, no control or bidi character, and no option left waiting for its value at the end.";
/// The commits a push's dialog names one by one.
const max_listed = 20;

/// Resolved Aeon harness engine from config.json / PLEROMA_DEFAULT_AEON.
pub const AeonEngine = struct { kind: model.AgentKind, harness: ?[]const u8 = null };

/// What ensureAeonHome found: the home's real path, trusted or not, or why it can't be made. Each
/// caller words `untrusted` for its own reader.
pub const HomeCheck = union(enum) { ok: []const u8, untrusted: []const u8, failed: []const u8 };

pub const Preflight = struct {
    gpa: Allocator,
    homes: Homes,
    /// Pleroma's data folder: a brief may come from its shared folder, never from the rest.
    data: []const u8,
    logger: log_mod.Log,
    /// Optional environment override for PATH / PLEROMA_ARCHON_SKILL lookups (defaults to rt.env()).
    env: ?*const std.process.Environ.Map = null,
    /// git, for a review spawn's base commit; null (not wired) refuses every review spawn.
    git: ?git_mod.Git = null,
    /// Skips the optional archon_skill check: set while PLEROMA_ARCHON_ARGV swaps in a fake Archon.
    skip_skill: bool = false,
    /// Optional direct override for archon_skill (primarily for tests); null resolves from env + config.json.
    archon_skill_override: ?[]const u8 = null,
    /// serve's billing module, which outlives this; null (not wired) refuses every API spawn.
    billing: ?*billing.Module = null,

    pub fn init(gpa: Allocator, homes: Homes, data: []const u8, logger: log_mod.Log) Preflight {
        return .{ .gpa = gpa, .homes = homes, .data = data, .logger = logger };
    }

    pub fn deinit(self: *Preflight) void {
        _ = self;
    }

    pub fn api(self: *Preflight) api_mod.Preflight {
        return .{ .ctx = self, .checkFn = checkErased };
    }

    fn checkErased(ctx: ?*anyopaque, arena: Allocator, hub: *Hub, caller: routing.Caller, cmd: *core.Command) anyerror!?Refusal {
        const self: *Preflight = @ptrCast(@alignCast(ctx.?));
        return self.check(arena, hub, caller, cmd);
    }

    /// Never errors for a path problem: that is a refusal.
    pub fn check(self: *Preflight, arena: Allocator, hub: *Hub, caller: routing.Caller, cmd: *core.Command) !?Refusal {
        if (caller == .system) return null;
        switch (cmd.*) {
            .summon => |s| return self.summon(arena, s.cwd, cmd),
            .spawn => return self.spawn(arena, hub, caller, cmd),
            .@"resume" => |r| {
                // Only this check sets it: a client's is dropped.
                cmd.@"resume".api_unavailable = null;
                const t = (try target(arena, hub, caller, .{ .familiar = r.familiar })) orelse return null;
                if (try self.gateHarness(arena, t)) |refusal| return refusal;
                // An API Familiar resumes on the API only with a key, fresh or not. The move by
                // hand needs no key, with the module on or off.
                if (t.billing == .api and r.billing == null and !apikey.keyPresent(rt.io(), self.data)) {
                    cmd.@"resume".api_unavailable = try self.noKeyText(arena);
                }
                if (r.fresh) return null;
                if (!self.hasTranscript(arena, t)) cmd.@"resume".fresh = true;
                return null;
            },
            .wake_aeon => return self.wakeAeon(arena, hub, caller, cmd),
            .wake => |w| {
                const t = (try target(arena, hub, caller, .{ .archon = w.archon })) orelse return null;
                if (try self.gateHarness(arena, t)) |refusal| return refusal;
                if (w.fresh) return null;
                if (!self.hasTranscript(arena, t)) cmd.wake.fresh = true;
                return null;
            },
            .send => |s| {
                if (caller == .abraxas and s.wake) {
                    const t = (try target(arena, hub, caller, .{ .archon = s.to })) orelse return null;
                    if (try self.gateHarness(arena, t)) |refusal| return refusal;
                }
                return null;
            },
            .verdict => return self.verdict(arena, hub, caller, cmd),
            .done => return self.done(arena, hub, caller, cmd),
            .approval_request => return self.approvalRequest(arena, hub, caller, cmd),
            else => return null,
        }
    }

    /// Horos's verdict carries the fingerprint of the folder he reviewed, taken now, for core's tree
    /// check; any other verdict carries none. A client's is always dropped. Never refuses: no
    /// fingerprint (git failed or missing) makes core set the verdict aside, the safe side.
    /// It is pinned to that review: naming no Familiar, it names the one fingerprinted (by id), so
    /// core refuses it if the queue moved on during the fingerprint. One Horos named is left to core.
    fn verdict(self: *Preflight, arena: Allocator, hub: *Hub, caller: routing.Caller, cmd: *core.Command) !?Refusal {
        cmd.verdict.fingerprint = null;
        const me = switch (caller) {
            .agent => |id| id,
            else => return null,
        };
        const Reviewed = struct { id: []const u8, cwd: []const u8 };
        const reviewed = (try hub.query(?Reviewed, arena, me, struct {
            fn run(id: []const u8, a: Allocator, st: *const state_mod.State) anyerror!?Reviewed {
                const agent = st.get(id) orelse return null;
                const reviewing = (agent.aeon orelse return null).reviewing orelse return null;
                const r = st.get(reviewing) orelse return null;
                return .{ .id = try a.dupe(u8, r.id), .cwd = try a.dupe(u8, r.cwd) };
            }
        }.run)) orelse return null;
        cmd.verdict.fingerprint = try self.freshFingerprint(arena, reviewed.cwd);
        if (cmd.verdict.familiar == null) cmd.verdict.familiar = reviewed.id;
        return null;
    }

    /// A Familiar's resubmit after Horos's fix carries the fingerprint of its folder, taken now, so
    /// core can tell a dispute (nothing changed) from a new round; any other done carries none. A
    /// client's is always dropped. Never refuses: none makes a normal round.
    fn done(self: *Preflight, arena: Allocator, hub: *Hub, caller: routing.Caller, cmd: *core.Command) !?Refusal {
        cmd.done.fingerprint = null;
        const me = switch (caller) {
            .agent => |id| id,
            else => return null,
        };
        const cwd = (try hub.query(?[]const u8, arena, me, struct {
            fn run(id: []const u8, a: Allocator, st: *const state_mod.State) anyerror!?[]const u8 {
                const agent = st.get(id) orelse return null;
                const g = agent.gate orelse return null;
                if (!g.review or g.fix_fingerprint == null) return null;
                return try a.dupe(u8, agent.cwd);
            }
        }.run)) orelse return null;
        cmd.done.fingerprint = try self.freshFingerprint(arena, cwd);
        return null;
    }

    /// The folder's fingerprint now, or null (logged) when git is missing or fails. No bound on its
    /// size or time. Runs outside any hub.query.
    fn freshFingerprint(self: *Preflight, arena: Allocator, cwd: []const u8) !?[]const u8 {
        const git = self.git orelse {
            self.logger.write(.warn, "preflight: no git to fingerprint {s}", .{cwd});
            return null;
        };
        const t0 = nowMs();
        var why: []const u8 = "";
        const fp = git.fingerprint(arena, cwd, &why) catch |err| switch (err) {
            error.GitFailed => {
                self.logger.write(.warn, "preflight: fingerprint of {s} failed after {d} ms: {s}", .{ cwd, nowMs() - t0, why });
                return null;
            },
            error.OutOfMemory => return error.OutOfMemory,
        };
        self.logger.write(.info, "preflight: fingerprint of {s} took {d} ms", .{ cwd, nowMs() - t0 });
        return fp;
    }

    /// An Archon's gated GitHub action. Preflight owns its rule, login, head, conditions,
    /// summary, display and refused: a caller's are dropped. kind and repo follow the action
    /// (a push's or tag's repo is where its remote pushes, an API call's the one its path
    /// names), so a request can't name a freer kind or repo than the one that runs. The action
    /// is stored as it was read, and what it is pinned to is read here, never taken from the
    /// caller: a merge's base, a push's commit (its local branch's, now) and full lease, a
    /// release's target commit, and a push's or tag's push url. gh reads (a PR, a commit) act as
    /// the repo's pinned account, through its token, never as gh's active account. An API call
    /// outside repos/ is the GitHub API's: no repo's rule or account applies, and gh's own login
    /// acts. An API call that merges is refused (only pleroma_merge pins the approved head), and
    /// one that writes a comment, a review or a release, or does what a gh action does, takes
    /// the stricter of the api rule and that kind's; a gh action's pr close that comments takes
    /// the stricter of the gh and comment rules. A bad action is refused before anything runs; a gh or git failure goes in
    /// refused, with the first line of its stderr, for core to give. A caller that isn't an
    /// Archon is left to core's refusal, and nothing runs. gh and git run through git's runner,
    /// outside any hub.query.
    fn approvalRequest(self: *Preflight, arena: Allocator, hub: *Hub, caller: routing.Caller, cmd: *core.Command) !?Refusal {
        const req = &cmd.approval_request;
        core.clearPreflightOwned(req);
        const cfg = approvals.load(arena, rt.io(), self.data);
        if (!cfg.on) {
            req.refused = approvals_off_msg;
            return null;
        }
        if (!cfg.requests) {
            req.refused = requests_off_msg;
            return null;
        }
        const me = switch (caller) {
            .agent => |id| id,
            else => return null,
        };
        const is_archon = try hub.query(bool, arena, me, struct {
            fn run(id: []const u8, _: Allocator, st: *const state_mod.State) anyerror!bool {
                const agent = st.get(id) orelse return false;
                return agent.role == .archon;
            }
        }.run);
        if (!is_archon) return null;

        var action = gh.parseAction(arena, req.action) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .{ .code = .bad_input, .message = try std.fmt.allocPrint(arena, "action: it isn't a valid action ({t}).", .{err}) },
        };
        // An API call outside repos/<owner>/<name> may reach any repo: it always needs the user.
        var any_repo = false;
        var endpoint: gh.ApiEndpoint = .other;
        switch (action) {
            .api => |*p| {
                // A percent-encoding could hide a ".." from validateAction.
                if (std.mem.findScalar(u8, p.path, '%') != null) return bad(.bad_input, "action: an API path can't hold a %; write it out plainly.");
                // Nor a '#', which could cut the path short once it is a URL.
                if (std.mem.findScalar(u8, p.path, '#') != null) return bad(.bad_input, "action: an API path can't hold a #; write it out plainly.");
                endpoint = gh.apiEndpoint(p.method, p.path, p.fields);
                if (endpoint == .merge) return bad(.bad_input, api_merge_msg);
                if (gh.apiPathRepo(p.path)) |named| p.repo = named else any_repo = true;
            },
            // What these are pinned to is preflight's to read: a caller's is dropped.
            .merge => |*m| m.base = null,
            .push => |*p| {
                p.url = null;
                p.sha = null;
            },
            .tag => |*t| t.url = null,
            .release => |*r| r.target_ref = null,
            else => {},
        }
        gh.validateAction(action) catch return bad(.bad_input, if (action == .gh) bad_gh_msg else bad_action_msg);
        switch (action) {
            // git -C runs from serve's folder: a relative one would mean another repo.
            .push => |p| if (!std.fs.path.isAbsolute(p.cwd)) return bad(.bad_input, "action: cwd must be an absolute path."),
            .tag => |t| if (!std.fs.path.isAbsolute(t.cwd)) return bad(.bad_input, "action: cwd must be an absolute path."),
            else => {},
        }

        const git = self.git orelse return refusedWith(arena, req, approvals_no_git_msg);
        const gh_exe = try paths.ghPath(arena, rt.io(), self.envMap());
        var why: []const u8 = "";
        // The repo the action lands in; a push's or tag's is where its remote pushes, read now.
        var push_url: ?[]const u8 = null;
        const repo: []const u8 = switch (action) {
            .merge => |m| m.repo,
            .comment => |c| c.repo,
            .review => |r| r.repo,
            .release => |r| r.repo,
            // Not one repo's: no repo's rule or account applies.
            .api => |p| if (any_repo) "the GitHub API" else p.repo,
            .gh => |g| g.repo,
            inline .push, .tag => |p| blk: {
                const found = (try remoteRepo(arena, git, p.cwd, p.remote, &why)) orelse return refusedWith(arena, req, why);
                push_url = found.url;
                break :blk found.repo;
            },
        };
        const kind = std.meta.activeTag(action);
        const rules = try approvals.resolve(arena, cfg, repo);
        const account = if (any_repo) null else rules.account;
        // A PR or a commit is read as the account that will act: a pinned one through its own
        // token, so gh's active account never answers for it.
        var pin_env: ?*std.process.Environ.Map = null;
        defer if (pin_env) |e| approval_runner.forgetToken(e);
        if (account) |acct| if (kind == .merge or kind == .release) {
            if (!approval_runner.validLogin(acct)) return refusedWith(arena, req, try std.fmt.allocPrint(arena, "the pinned account \"{s}\" isn't a GitHub login", .{acct}));
            switch (approval_runner.accountEnv(arena, git.runner, gh_exe, self.envMap(), acct, git.timeout_ms)) {
                .env => |e| pin_env = e,
                .failed => |w| return refusedWith(arena, req, w),
            }
        };
        var snap: ?gh.Snapshot = null;
        var head: ?[]const u8 = null;
        // Lines the dialog shows after displayText's: what a push sends, the commit a tag is at.
        var extra: []const u8 = "";
        switch (action) {
            .merge => |*m| {
                const res = (try runOkEnv(arena, git, pin_env, try gh.snapshotArgv(arena, gh_exe, m.repo, m.pr), "gh pr view", &why)) orelse return refusedWith(arena, req, why);
                const s = gh.parseSnapshot(arena, res.stdout) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return refusedWith(arena, req, "gh pr view: its output isn't a PR's state."),
                };
                // The base is pinned as the head is: the poller asks again if it changes.
                if (s.base.len == 0) return refusedWith(arena, req, "gh pr view: the PR names no base branch.");
                m.base = s.base;
                snap = s;
                head = s.head;
            },
            // The release is made at the commit its target names now, as the user sees it.
            .release => |*r| {
                const path = try std.fmt.allocPrint(arena, "repos/{s}/commits/{s}", .{ r.repo, r.target });
                const res = (try runOkEnv(arena, git, pin_env, &.{ gh_exe, "api", path, "--jq", ".sha" }, "gh api commits", &why)) orelse return refusedWith(arena, req, why);
                const sha = std.mem.trim(u8, res.stdout, " \t\r\n");
                if (!fullCommitId(sha)) return refusedWith(arena, req, try std.fmt.allocPrint(arena, "gh api commits: {s} isn't a commit in {s}.", .{ r.target, r.repo }));
                r.target_ref = r.target;
                r.target = sha;
            },
            // The commit that goes out is the local branch's of the name it pushes to, in full,
            // read now; it goes to the push url read now, not to whatever the remote names when
            // it runs. A short lease is made the full id it names here.
            .push => |*p| {
                const branch_ref = try std.fmt.allocPrint(arena, "refs/heads/{s}", .{p.branch});
                const sha = (try commitOf(arena, git, p.cwd, branch_ref, &why)) orelse
                    return refusedWith(arena, req, try std.fmt.allocPrint(arena, "{s} has no branch {s}: Pleroma pushes the local branch of that name.", .{ p.cwd, p.branch }));
                head = sha;
                p.sha = sha;
                p.url = push_url;
                if (p.lease) |l| if (!fullCommitId(l)) {
                    p.lease = (try commitOf(arena, git, p.cwd, l, &why)) orelse
                        return refusedWith(arena, req, try std.fmt.allocPrint(arena, "lease: {s} isn't a commit in {s}; give the full id of the commit the remote branch is at.", .{ l, p.cwd }));
                };
                extra = (try outgoing(arena, git, p.cwd, p.remote, p.branch, sha, &why)) orelse return refusedWith(arena, req, why);
            },
            .tag => |*t| {
                const sha = (try commitOf(arena, git, t.cwd, try std.fmt.allocPrint(arena, "refs/tags/{s}", .{t.tag}), &why)) orelse return refusedWith(arena, req, why);
                head = sha;
                t.url = push_url;
                extra = try std.fmt.allocPrint(arena, "Commit: {s}\n", .{sha});
            },
            else => {},
        }
        const login = account orelse blk: {
            const res = (try runOk(arena, git, &.{ gh_exe, "api", "user", "--jq", ".login" }, "gh api user", &why)) orelse return refusedWith(arena, req, why);
            const l = std.mem.trim(u8, res.stdout, " \t\r\n");
            if (l.len == 0) return refusedWith(arena, req, "gh api user: no login; run gh auth login.");
            break :blk l;
        };
        req.kind = kind;
        req.repo = repo;
        req.rule = if (any_repo) .approve else switch (action) {
            .api => switch (endpoint) {
                .comment => stricter(rules.api, ruleOf(rules, approvals.kindOf(.comment))),
                .review => stricter(rules.api, ruleOf(rules, approvals.kindOf(.review))),
                .release => stricter(rules.api, ruleOf(rules, approvals.kindOf(.release))),
                .gh => stricter(rules.api, ruleOf(rules, approvals.kindOf(.gh))),
                .other, .merge => rules.api,
            },
            // A close that comments posts the comment too.
            .gh => |g| if (gh.closeComment(g.args) != null) stricter(rules.gh, ruleOf(rules, approvals.kindOf(.comment))) else rules.gh,
            else => ruleOf(rules, approvals.kindOf(kind)),
        };
        req.login = login;
        req.head = head;
        req.conditions = if (kind == .merge) rules.conditions else &.{};
        req.summary = try gh.summaryLine(arena, action, snap, login);
        req.display = try std.mem.concat(arena, u8, &.{ try gh.displayText(arena, action, snap, login), extra });
        req.action = try gh.actionJson(arena, action);
        return null;
    }

    fn summon(self: *Preflight, arena: Allocator, cwd_in: []const u8, cmd: *core.Command) !?Refusal {
        if (!std.fs.path.isAbsolute(cwd_in)) return bad(.bad_input, "cwd: give an absolute path.");
        const cwd = (try folder(arena, cwd_in)) orelse return .{ .code = .bad_input, .message = try std.fmt.allocPrint(arena, "cwd: {s} isn't a folder.", .{cwd_in}) };
        switch (cmd.summon.agent) {
            .claude => {
                if (!self.claudeTrusts(arena, cwd)) return .{ .code = .bad_state, .message = try std.fmt.allocPrint(arena, claude_summon_msg, .{cwd}) };
                if (!self.skip_skill) {
                    const skill = self.resolvedArchonSkill(arena);
                    if (skill.len > 0 and !trust.skillInstalled(rt.io(), self.homes.claude_skills, cwd, skill)) {
                        return .{ .code = .bad_state, .message = try std.fmt.allocPrint(arena, skill_msg, .{ skill, self.homes.claude_skills, skill }) };
                    }
                }
            },
            .custom => {
                if (try self.checkCustomHarness(arena, cmd.summon.harness)) |r| return r;
            },
        }
        cmd.summon.cwd = cwd;
        return null;
    }

    /// pleroma wake <aeon>: resolves the configured Aeon harness (`default_aeon`), validates it
    /// if custom, and while he doesn't exist makes his home (a plain folder, never a git repo;
    /// checking Claude trust only when running on Claude) then hands core the real path as cwd.
    /// A caller other than the user, or a name that isn't an Aeon, is left to core to refuse.
    fn wakeAeon(self: *Preflight, arena: Allocator, hub: *Hub, caller: routing.Caller, cmd: *core.Command) !?Refusal {
        if (caller != .user and caller != .abraxas) return null;
        const kind = model.aeonByName(cmd.wake_aeon.aeon) orelse return null;
        const engine = self.resolvedAeonEngine(arena);
        if (engine.kind == .custom) {
            if (try self.checkCustomHarness(arena, engine.harness)) |r| return r;
        }
        cmd.wake_aeon.agent = engine.kind;
        cmd.wake_aeon.harness = engine.harness;
        const Q = struct { id: []const u8 };
        const present = try hub.query(bool, arena, Q{ .id = kind.id }, struct {
            fn run(q: Q, _: Allocator, st: *const state_mod.State) anyerror!bool {
                return st.get(q.id) != null;
            }
        }.run);
        if (present) {
            cmd.wake_aeon.cwd = null;
            return null;
        }
        switch (try self.ensureAeonHomeFor(arena, kind.id, engine.kind == .claude)) {
            .ok => |real| cmd.wake_aeon.cwd = real,
            .untrusted => |real| return .{ .code = .bad_state, .message = try std.fmt.allocPrint(arena, aeon_trust_msg, .{ real, kind.id }) },
            .failed => |text| return .{ .code = .bad_state, .message = text },
        }
        return null;
    }

    /// Resolves the configured Aeon harness engine (`PLEROMA_DEFAULT_AEON` > `config.default_aeon` > `"claude"`).
    pub fn resolvedAeonEngine(self: *const Preflight, arena: Allocator) AeonEngine {
        const cfg = config.loadBestEffort(arena, rt.io(), self.data);
        const name = config.resolveDefaultAeon(self.envMap(), cfg);
        if (std.mem.eql(u8, name, "claude")) return .{ .kind = .claude, .harness = null };
        return .{ .kind = .custom, .harness = name };
    }

    /// An Aeon's home, <aeon_homes>\<id>: made as a plain folder if it isn't there (never a git repo),
    /// then its real path, then whether Claude trusts it. The packer calls it before every review, so a
    /// deleted home is made again.
    pub fn ensureAeonHome(self: *Preflight, arena: Allocator, id: []const u8) !HomeCheck {
        return self.ensureAeonHomeFor(arena, id, true);
    }

    /// Like `ensureAeonHome`, optionally skipping the Claude trust check when the Aeon uses a custom harness.
    pub fn ensureAeonHomeFor(self: *Preflight, arena: Allocator, id: []const u8, require_claude_trust: bool) !HomeCheck {
        const home = try std.fs.path.join(arena, &.{ self.homes.aeon_homes, id });
        Dir.cwd().createDirPath(rt.io(), home) catch |err| return .{ .failed = try std.fmt.allocPrint(arena, "Can't make {s}: {t}.", .{ home, err }) };
        const real = (try folder(arena, home)) orelse return .{ .failed = try std.fmt.allocPrint(arena, "{s} isn't a folder.", .{home}) };
        if (require_claude_trust and !self.claudeTrusts(arena, real)) return .{ .untrusted = real };
        return .{ .ok = real };
    }

    fn spawn(self: *Preflight, arena: Allocator, hub: *Hub, caller: routing.Caller, cmd: *core.Command) !?Refusal {
        // Only spawnBilling sets it: a client's is dropped.
        cmd.spawn.api_unavailable = null;
        // Only a review spawn's HEAD below sets it: a client's is dropped.
        cmd.spawn.base = null;
        const me = switch (caller) {
            .agent => |id| id,
            else => return null,
        };
        const Base = struct { base: ?[]const u8 };
        const b = try hub.query(Base, arena, me, struct {
            fn run(id: []const u8, a: Allocator, st: *const state_mod.State) anyerror!Base {
                const agent = st.get(id) orelse return .{ .base = null };
                if (agent.role != .archon) return .{ .base = null };
                return .{ .base = try a.dupe(u8, agent.cwd) };
            }
        }.run);
        const base = b.base orelse return null;
        if (try self.spawnBilling(arena, hub, cmd)) |r| return r;
        const s = cmd.spawn;
        const cwd_path = try std.fs.path.resolve(arena, &.{ base, s.cwd orelse "." });
        const brief_path: ?[]const u8 = if (s.brief_file) |f| try std.fs.path.resolve(arena, &.{ base, f }) else null;
        const cwd = (try folder(arena, cwd_path)) orelse return .{ .code = .bad_input, .message = try std.fmt.allocPrint(arena, "cwd: {s} isn't a folder.", .{cwd_path}) };
        if (brief_path) |p| {
            // No brief carries a token: the Launcher copies it into shared\briefs.
            if (try self.inPrivateData(arena, p)) return .{ .code = .bad_input, .message = try std.fmt.allocPrint(arena, "brief_file: {s} is in Pleroma's data folder.", .{p}) };
            _ = files.readSource(arena, rt.io(), p) catch |err| return .{ .code = .bad_input, .message = switch (err) {
                error.TooLarge => try std.fmt.allocPrint(arena, "brief_file: {s} is larger than 64 KiB.", .{p}),
                else => try std.fmt.allocPrint(arena, "brief_file: can't read {s}.", .{p}),
            } };
        }
        switch (s.agent) {
            .claude => if (!self.claudeTrusts(arena, cwd)) return .{ .code = .bad_state, .message = try std.fmt.allocPrint(arena, claude_spawn_msg, .{cwd}) },
            .custom => {
                if (try self.checkCustomHarness(arena, s.harness)) |r| return r;
            },
        }
        if (s.review) {
            const git = self.git orelse return .{ .code = .bad_state, .message = "review needs git, and serve has none: set PLEROMA_GIT to git.exe's path." };
            var why: []const u8 = "";
            const head = git.head(arena, cwd, &why) catch |err| switch (err) {
                // A runner that can't find the exe names FileNotFound: point at the override.
                error.GitFailed => return .{ .code = .bad_state, .message = try std.fmt.allocPrint(arena, "review needs git: {s}{s}.", .{ why, if (std.mem.endsWith(u8, why, ": FileNotFound")) "; set PLEROMA_GIT to git.exe's path" else "" }) },
                error.OutOfMemory => return error.OutOfMemory,
            };
            cmd.spawn.base = head orelse return .{ .code = .bad_input, .message = try std.fmt.allocPrint(arena, "review needs a git work tree with a commit, and {s} isn't one ({s}). Give the Familiar a git worktree as its cwd.", .{ cwd, why }) };
        }
        cmd.spawn.cwd = cwd;
        if (brief_path) |p| cmd.spawn.brief_file = p;
        return null;
    }

    /// Approvals gates Claude Code alone: another harness's agent could run gh freely, so while
    /// approvals is on none is launched (summoned, spawned, woken or resumed) unless config.json
    /// allows it.
    fn ungated(self: *const Preflight, arena: Allocator, hname: []const u8) !?Refusal {
        const ap = approvals.load(arena, rt.io(), self.data);
        if (ap.on and !ap.allow_ungated_harnesses) return .{ .code = .bad_state, .message = try std.fmt.allocPrint(arena, ungated_msg, .{hname}) };
        return null;
    }

    /// A wake or a resume of a custom harness's agent, as ungated says.
    fn gateHarness(self: *const Preflight, arena: Allocator, t: Target) !?Refusal {
        if (t.kind != .custom) return null;
        return self.ungated(arena, t.harness orelse "its harness");
    }

    fn envMap(self: *const Preflight) *const std.process.Environ.Map {
        return self.env orelse rt.env();
    }

    fn resolvedArchonSkill(self: *const Preflight, arena: Allocator) []const u8 {
        if (self.archon_skill_override) |s| return s;
        const cfg = config.loadBestEffort(arena, rt.io(), self.data);
        return config.resolveArchonSkill(self.envMap(), cfg);
    }

    pub fn checkCustomHarness(self: *const Preflight, arena: Allocator, harness_opt: ?[]const u8) !?Refusal {
        const hname = harness_opt orelse return bad(.bad_input, "harness is required when agent is custom.");
        if (try self.ungated(arena, hname)) |refusal| return refusal;
        const cfg = config.loadBestEffort(arena, rt.io(), self.data);
        const spec = config.findHarness(cfg, hname) orelse return .{
            .code = .bad_state,
            .message = try std.fmt.allocPrint(arena, "Harness '{s}' isn't configured. Run: pleroma harness add {s}", .{ hname, hname }),
        };
        if (spec.command.len == 0) {
            return .{ .code = .bad_state, .message = try std.fmt.allocPrint(arena, "Harness '{s}' has an empty command.", .{hname}) };
        }
        const exe = spec.command[0];
        if ((try paths.findOnPath(arena, rt.io(), self.envMap(), exe)) == null) {
            return .{
                .code = .bad_state,
                .message = try std.fmt.allocPrint(arena, "Harness '{s}' executable '{s}' was not found on PATH.", .{ hname, exe }),
            };
        }
        return null;
    }

    /// An API spawn: refused while the module is off (or not wired); otherwise, without a key
    /// or with this month's budget used up, it goes on the subscription with the reason in
    /// api_unavailable. A custom spawn is left to core, which refuses it with its own text.
    /// Runs outside any hub.query: the module calls the hub.
    fn spawnBilling(self: *Preflight, arena: Allocator, hub: *Hub, cmd: *core.Command) !?Refusal {
        if (cmd.spawn.billing != .api) return null;
        const m = self.billing orelse return bad(.bad_state, api_off_msg);
        if (!m.enabled()) return bad(.bad_state, api_off_msg);
        if (cmd.spawn.agent == .custom) return null;
        if (!apikey.keyPresent(rt.io(), self.data)) {
            cmd.spawn.api_unavailable = try self.noKeyText(arena);
            return null;
        }
        // The hub's clock, as the routes use: the month is a calendar one, not the awake clock.
        const b = m.budget(hub.clock.nowFn(hub.clock.ctx));
        if (b.over()) cmd.spawn.api_unavailable = try money.budgetUsedText(arena, b);
        return null;
    }

    fn noKeyText(self: *Preflight, arena: Allocator) ![]const u8 {
        return std.fmt.allocPrint(arena, no_key_msg, .{try apikey.keyPath(arena, self.data)});
    }

    /// path lies in the data folder but not in its shared folder, as given or as both real paths
    /// (a junction or a short name can't hide it).
    fn inPrivateData(self: *Preflight, arena: Allocator, path: []const u8) !bool {
        if (try privateData(arena, path, self.data)) return true;
        const real = (try realFile(arena, path)) orelse return false;
        return privateData(arena, real, (try folder(arena, self.data)) orelse self.data);
    }

    pub fn claudeTrusts(self: *Preflight, arena: Allocator, cwd: []const u8) bool {
        const v = readJson(arena, self.homes.claude_json) orelse return false;
        return trust.claudeTrusted(v, cwd);
    }

    const Target = struct { kind: model.AgentKind, session_id: ?[]const u8, billing: model.Billing, harness: ?[]const u8 = null };

    /// Claude: <projects>\*\<session_id>.jsonl exists.
    fn hasTranscript(self: *Preflight, arena: Allocator, t: Target) bool {
        const io = rt.io();
        switch (t.kind) {
            .claude => {
                const id = t.session_id orelse return false;
                return claudeTranscript(arena, io, self.homes.claude_projects, id);
            },
            .custom => return true,
        }
    }
};

fn bad(code: routing.Code, message: []const u8) Refusal {
    return .{ .code = code, .message = message };
}

/// The most of a refusal's text kept: gh's and git's stderr can be long.
const max_refused_bytes = 300;

/// Sets why the approval request can't be filed, for core to refuse it with: valid UTF-8 (a bad
/// sequence becomes U+FFFD), cut to max_refused_bytes.
fn refusedWith(arena: Allocator, req: *@FieldType(core.Command, "approval_request"), why: []const u8) Allocator.Error!?Refusal {
    const text = try std.fmt.allocPrint(arena, "{f}", .{std.unicode.fmtUtf8(why)});
    var end = @min(text.len, max_refused_bytes);
    while (end < text.len and end > 0 and (text[end] & 0xC0) == 0x80) end -= 1;
    req.refused = text[0..end];
    return null;
}

/// Runs argv through git's runner and returns its result when it exits 0. Otherwise null, with
/// why naming the call and the first line of its stderr (else its exit code or error).
fn runOk(arena: Allocator, git: git_mod.Git, argv: []const []const u8, name: []const u8, why: *[]const u8) !?run_mod.Result {
    return runOkEnv(arena, git, null, argv, name, why);
}

/// As runOk, with env as the child's whole environment when given (a pinned account's).
fn runOkEnv(arena: Allocator, git: git_mod.Git, env: ?*const std.process.Environ.Map, argv: []const []const u8, name: []const u8, why: *[]const u8) !?run_mod.Result {
    const ran = if (env) |e| git.runner.runEnv(arena, argv, null, git.timeout_ms, e) else git.runner.run(arena, argv, null, git.timeout_ms);
    const res = ran catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            // A runner that can't find the exe names FileNotFound: point at the override.
            const hint: []const u8 = if (err != error.FileNotFound) "" else if (std.mem.startsWith(u8, name, "gh ")) "; set PLEROMA_GH to gh's path" else "; set PLEROMA_GIT to git.exe's path";
            why.* = try std.fmt.allocPrint(arena, "{s}: {t}{s}", .{ name, err, hint });
            return null;
        },
    };
    if (res.code == 0) return res;
    const line = firstLine(res.stderr);
    why.* = if (line.len > 0)
        try std.fmt.allocPrint(arena, "{s}: {s}", .{ name, line })
    else
        try std.fmt.allocPrint(arena, "{s}: exit {d}", .{ name, res.code });
    return null;
}

const PushTarget = struct { repo: []const u8, url: []const u8 };

/// The GitHub repo ("owner/name") a push to remote lands in, from the repo at cwd, and the push
/// url that names it. Its push urls are read (a pushurl or a pushInsteadOf can send a push
/// somewhere other than the fetch url), and every one must name the same repo; the first is
/// kept. Null with why set when git fails, a url isn't GitHub's or names no plain repo, or the
/// push goes to more than one repo.
fn remoteRepo(arena: Allocator, git: git_mod.Git, cwd: []const u8, remote: []const u8, why: *[]const u8) !?PushTarget {
    const res = (try runOk(arena, git, &.{ git.exe, "-C", cwd, "remote", "get-url", "--push", "--all", remote }, "git remote get-url", why)) orelse return null;
    var found: ?PushTarget = null;
    var it = std.mem.splitScalar(u8, res.stdout, '\n');
    while (it.next()) |raw| {
        const url = std.mem.trim(u8, raw, " \t\r");
        if (url.len == 0) continue;
        const repo = gh.repoFromRemote(url) orelse "";
        if (!gh.validRepo(repo)) {
            why.* = try std.fmt.allocPrint(arena, "{s} in {s} isn't a GitHub remote ({s}).", .{ remote, cwd, url });
            return null;
        }
        if (found) |first| if (!std.ascii.eqlIgnoreCase(first.repo, repo)) {
            why.* = try std.fmt.allocPrint(arena, "{s} in {s} pushes to more than one repo ({s} and {s}).", .{ remote, cwd, first.repo, repo });
            return null;
        };
        if (found == null) found = .{ .repo = repo, .url = url };
    }
    if (found == null) why.* = try std.fmt.allocPrint(arena, "{s} in {s} has no url.", .{ remote, cwd });
    return found;
}

/// The dialog's lines for what a push of sha to remote's branch sends: the commits the repo's
/// remote-tracking ref for that branch doesn't have, max_listed of them by name and then how many
/// more, or that it is a new branch when the repo has no such ref. Null with why set when git
/// fails.
fn outgoing(arena: Allocator, git: git_mod.Git, cwd: []const u8, remote: []const u8, branch: []const u8, sha: []const u8, why: *[]const u8) !?[]const u8 {
    const tracking = try std.fmt.allocPrint(arena, "refs/remotes/{s}/{s}^{{commit}}", .{ remote, branch });
    const found = git.runner.run(arena, &.{ git.exe, "-C", cwd, "rev-parse", "--verify", "--quiet", tracking }, null, git.timeout_ms) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            why.* = try std.fmt.allocPrint(arena, "git rev-parse: {t}", .{err});
            return null;
        },
    };
    // --quiet: a ref that isn't there exits 1 and says nothing.
    if (found.code == 1 and firstLine(found.stderr).len == 0)
        return try std.fmt.allocPrint(arena, "New branch: {s} has no {s}/{s}.\n", .{ cwd, remote, branch });
    if (found.code != 0) {
        const line = firstLine(found.stderr);
        why.* = try std.fmt.allocPrint(arena, "git rev-parse: {s}", .{if (line.len > 0) line else "it failed"});
        return null;
    }
    const theirs = std.mem.trim(u8, found.stdout, " \t\r\n");
    const range = try std.fmt.allocPrint(arena, "{s}..{s}", .{ theirs, sha });
    const counted = (try runOk(arena, git, &.{ git.exe, "-C", cwd, "rev-list", "--count", range }, "git rev-list", why)) orelse return null;
    const total = std.fmt.parseInt(u64, std.mem.trim(u8, counted.stdout, " \t\r\n"), 10) catch {
        why.* = "git rev-list: its count isn't a number";
        return null;
    };
    const listed = (try runOk(arena, git, &.{ git.exe, "-C", cwd, "log", "--no-color", "--format=%h %s", "-n", std.fmt.comptimePrint("{d}", .{max_listed}), range }, "git log", why)) orelse return null;
    var aw: std.Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    try w.print("{d} commit{s} not on {s}/{s}:\n", .{ total, if (total == 1) "" else "s", remote, branch });
    var shown: u64 = 0;
    var it = std.mem.splitScalar(u8, listed.stdout, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, " \t\r");
        if (line.len == 0 or shown == max_listed) continue;
        try w.print("{s}\n", .{line});
        shown += 1;
    }
    if (total > shown) try w.print("and {d} more\n", .{total - shown});
    return aw.written();
}

/// A commit's full id: 40 hex characters (64 in a SHA-256 repo).
fn fullCommitId(s: []const u8) bool {
    if (s.len != 40 and s.len != 64) return false;
    for (s) |c| if (!std.ascii.isHex(c)) return false;
    return true;
}

/// approve when either is.
fn stricter(a: model.ApprovalRule, b: model.ApprovalRule) model.ApprovalRule {
    return if (a == .approve or b == .approve) .approve else .free;
}

/// The rule rules sets for kind.
fn ruleOf(rules: approvals.Resolved, kind: approvals.Kind) model.ApprovalRule {
    return switch (kind) {
        .merge => rules.merge,
        .push => rules.push,
        .release => rules.release,
        .comment => rules.comment,
        .api => rules.api,
        .gh => rules.gh,
    };
}

/// The full id of the commit rev names in the repo at cwd; null with why set when git fails.
fn commitOf(arena: Allocator, git: git_mod.Git, cwd: []const u8, rev: []const u8, why: *[]const u8) !?[]const u8 {
    const spec = try std.fmt.allocPrint(arena, "{s}^{{commit}}", .{rev});
    const res = (try runOk(arena, git, &.{ git.exe, "-C", cwd, "rev-parse", "--verify", spec }, "git rev-parse", why)) orelse return null;
    const id = std.mem.trim(u8, res.stdout, " \t\r\n");
    if (id.len > 0) return id;
    why.* = "git rev-parse: no commit";
    return null;
}

/// The first line of text that isn't blank, without its line end; "" when none is.
fn firstLine(text: []const u8) []const u8 {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len > 0) return line;
    }
    return "";
}

fn nowMs() i64 {
    return std.Io.Timestamp.now(rt.io(), .awake).toMilliseconds();
}

/// Claude Code keeps a transcript for session id: <projects>\*\<id>.jsonl exists. Any file
/// error reads as no transcript. The billing module asks this too (a switch's fresh).
pub fn claudeTranscript(arena: Allocator, io: std.Io, claude_projects: []const u8, id: []const u8) bool {
    if (!plainName(id)) return false;
    var projects = Dir.cwd().openDir(io, claude_projects, .{ .iterate = true }) catch return false;
    defer projects.close(io);
    const leaf = std.fmt.allocPrint(arena, "{s}.jsonl", .{id}) catch return false;
    var it = projects.iterate();
    while (it.next(io) catch return false) |e| {
        if (e.kind != .directory) continue;
        const p = std.fs.path.join(arena, &.{ e.name, leaf }) catch return false;
        const st = projects.statFile(io, p, .{}) catch continue;
        if (st.kind == .file) return true;
    }
    return false;
}

/// An id that is a single plain file name, safe to join under a folder.
fn plainName(id: []const u8) bool {
    if (id.len == 0 or std.mem.eql(u8, id, ".") or std.mem.eql(u8, id, "..")) return false;
    return std.mem.findAny(u8, id, "/\\:") == null;
}

/// The real path of path when it is a folder; null otherwise (including any file error).
pub fn folder(arena: Allocator, path: []const u8) !?[]const u8 {
    const io = rt.io();
    var d = Dir.cwd().openDir(io, path, .{}) catch return null;
    defer d.close(io);
    const real = d.realPathFileAlloc(io, ".", arena) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    return noVerbatim(real);
}

/// The real path of the file at path; null on any file error.
fn realFile(arena: Allocator, path: []const u8) !?[]const u8 {
    const real = Dir.cwd().realPathFileAlloc(rt.io(), path, arena) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    return noVerbatim(real);
}

/// A verbatim path (\\?\C:\...) as a plain one (C:\...).
fn noVerbatim(real: []const u8) []const u8 {
    const verbatim = "\\\\?\\";
    if (std.mem.startsWith(u8, real, verbatim) and real.len > verbatim.len + 1 and real[verbatim.len + 1] == ':') return real[verbatim.len..];
    return real;
}

/// path lies in data but not in data\shared.
fn privateData(arena: Allocator, path: []const u8, data: []const u8) !bool {
    if (!trust.within(path, data)) return false;
    return !trust.within(path, try std.fs.path.join(arena, &.{ data, "shared" }));
}

/// The parsed JSON file, or null when it is missing, unreadable or doesn't parse.
fn readJson(arena: Allocator, path: []const u8) ?std.json.Value {
    const bytes = Dir.cwd().readFileAlloc(rt.io(), path, arena, .limited(max_trust_bytes)) catch return null;
    return std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{}) catch null;
}

const Who = union(enum) { familiar: []const u8, archon: []const u8 };

/// What a resume or wake names, copied out of the State; null when it can't be resolved.
fn target(arena: Allocator, hub: *Hub, caller: routing.Caller, who: Who) !?Preflight.Target {
    const Q = struct { caller: routing.Caller, who: Who };
    return hub.query(?Preflight.Target, arena, Q{ .caller = caller, .who = who }, struct {
        fn run(q: Q, a: Allocator, st: *const state_mod.State) anyerror!?Preflight.Target {
            const res = switch (q.who) {
                .familiar => |n| try routing.resolveFamiliar(a, st, q.caller, n),
                .archon => |n| try routing.resolveArchon(a, st, n),
            };
            const agent = switch (res) {
                .agent => |x| x,
                .refused => return null,
            };
            return .{
                .kind = agent.kind,
                .session_id = if (agent.session_id) |s| try a.dupe(u8, s) else null,
                .billing = agent.billing,
                .harness = if (agent.harness) |h| try a.dupe(u8, h) else null,
            };
        }
    }.run);
}
