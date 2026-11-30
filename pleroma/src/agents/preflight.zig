//! The spawn preflight: runs in /v1/command before the Hub, checks that Claude Code or agy
//! trusts the folder, that a brief file reads and isn't in Pleroma's data folder (outside
//! shared), and that the agy plugin is installed, makes
//! paths canonical, and turns a resume or wake with no transcript into a fresh one. It also
//! takes the folder fingerprint a verdict or a resubmit carries, which never refuses.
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
const run = @import("../rex/run.zig");
const log_mod = @import("../log.zig");
const trust = @import("trust.zig");
const git_mod = @import("git.zig");
const files = @import("files.zig");
const billing = @import("../billing/module.zig");
const apikey = @import("../billing/apikey.zig");
const money = @import("../billing/money.zig");

const Allocator = std.mem.Allocator;
const Hub = hub_mod.Hub;
const Dir = std.Io.Dir;
const Refusal = routing.Refusal;

pub const Homes = struct {
    claude_json: []const u8,
    claude_projects: []const u8,
    claude_skills: []const u8,
    agy_settings: []const u8,
    agy_brain: []const u8,
    /// Where each Aeon's home is made: <aeon_homes>\<id> (the spec's aeon_home default; no setting until A3).
    aeon_homes: []const u8,
};

/// From USERPROFILE (Windows) or HOME (POSIX): .claude.json, .claude/projects, .claude/skills,
/// .gemini/antigravity-cli/settings.json, .gemini/antigravity-cli/brain.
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
        .agy_settings = try std.fs.path.join(arena, &.{ home, ".gemini", "antigravity-cli", "settings.json" }),
        .agy_brain = try std.fs.path.join(arena, &.{ home, ".gemini", "antigravity-cli", "brain" }),
        .aeon_homes = try std.fs.path.join(arena, &.{ home, "projects", "pleroma-aeons" }),
    };
}

const max_trust_bytes = 64 << 20;
const plugin_timeout_ms = 5000;
const refresh_every_ms = 30_000;
const step_ms = 25;

const claude_summon_msg = "Claude Code hasn't trusted {s} yet. Open Claude Code there once and accept the trust prompt, then summon again.";
const agy_summon_msg = "agy hasn't trusted {s} yet. Open agy there once and trust the folder, then summon again.";
const claude_spawn_msg = "Claude Code hasn't trusted {s} yet. Ask the user to open Claude Code there once and accept the trust prompt, then spawn again.";
const agy_spawn_msg = "agy hasn't trusted {s} yet. Ask the user to open agy there once and trust the folder, then spawn again.";
const skill_msg = "The {s} skill isn't installed in {s}. Archons start with /{s}: install it (or unset PLEROMA_ARCHON_SKILL / archon_skill), then summon again.";
const aeon_trust_msg = "Claude Code hasn't trusted {s} yet. Open Claude Code there once and accept the trust prompt, then run pleroma wake {s} again.";
const plugin_spawn_tail = ". Ask the user to run pleroma agy-plugin --install, then spawn again.";
const plugin_summon_tail = ". Run pleroma agy-plugin --install, then summon again.";
const api_off_msg = "API billing is off on this machine. The user can turn it on with pleroma api-billing on.";
const no_key_msg = "no API key; the user can put one in {s}";

/// What ensureAeonHome found: the home's real path, trusted or not, or why it can't be made. Each
/// caller words `untrusted` for its own reader.
pub const HomeCheck = union(enum) { ok: []const u8, untrusted: []const u8, failed: []const u8 };

pub const Preflight = struct {
    gpa: Allocator,
    homes: Homes,
    /// Pleroma's data folder: a brief may come from its shared folder, never from the rest.
    data: []const u8,
    agy_exe: []const u8,
    runner: run.Runner,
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
    /// Guards plugin and plugin_ms; never held while the listing runs.
    mutex: std.Io.Mutex = .init,
    plugin: ?bool = null,
    plugin_ms: i64 = 0,
    poked: std.atomic.Value(bool) = .init(false),
    stopping: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,

    pub fn init(gpa: Allocator, homes: Homes, data: []const u8, agy_exe: []const u8, runner: run.Runner, logger: log_mod.Log) Preflight {
        return .{ .gpa = gpa, .homes = homes, .data = data, .agy_exe = agy_exe, .runner = runner, .logger = logger };
    }

    pub fn deinit(self: *Preflight) void {
        self.stop();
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
                if (w.fresh) return null;
                const t = (try target(arena, hub, caller, .{ .archon = w.archon })) orelse return null;
                if (!self.hasTranscript(arena, t)) cmd.wake.fresh = true;
                return null;
            },
            .verdict => return self.verdict(arena, hub, caller, cmd),
            .done => return self.done(arena, hub, caller, cmd),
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
            .agy => {
                if (!self.agyTrusts(arena, cwd)) return .{ .code = .bad_state, .message = try std.fmt.allocPrint(arena, agy_summon_msg, .{cwd}) };
                if (try self.pluginRefusal(arena, plugin_summon_tail)) |r| return r;
            },
            .custom => {
                if (try self.checkCustomHarness(arena, cmd.summon.harness)) |r| return r;
            },
        }
        cmd.summon.cwd = cwd;
        return null;
    }

    /// pleroma wake <aeon>: while he doesn't exist, makes his home (a plain folder, never a git repo)
    /// and checks Claude trusts it, then hands core the real path as the cwd. A caller other than the
    /// user, or a name that isn't an Aeon, is left to core to refuse.
    fn wakeAeon(self: *Preflight, arena: Allocator, hub: *Hub, caller: routing.Caller, cmd: *core.Command) !?Refusal {
        if (caller != .user) return null;
        const kind = model.aeonByName(cmd.wake_aeon.aeon) orelse return null;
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
        switch (try self.ensureAeonHome(arena, kind.id)) {
            .ok => |real| cmd.wake_aeon.cwd = real,
            .untrusted => |real| return .{ .code = .bad_state, .message = try std.fmt.allocPrint(arena, aeon_trust_msg, .{ real, kind.id }) },
            .failed => |text| return .{ .code = .bad_state, .message = text },
        }
        return null;
    }

    /// An Aeon's home, <aeon_homes>\<id>: made as a plain folder if it isn't there (never a git repo),
    /// then its real path, then whether Claude trusts it. The packer calls it before every review, so a
    /// deleted home is made again.
    pub fn ensureAeonHome(self: *Preflight, arena: Allocator, id: []const u8) !HomeCheck {
        const home = try std.fs.path.join(arena, &.{ self.homes.aeon_homes, id });
        Dir.cwd().createDirPath(rt.io(), home) catch |err| return .{ .failed = try std.fmt.allocPrint(arena, "Can't make {s}: {t}.", .{ home, err }) };
        const real = (try folder(arena, home)) orelse return .{ .failed = try std.fmt.allocPrint(arena, "{s} isn't a folder.", .{home}) };
        if (!self.claudeTrusts(arena, real)) return .{ .untrusted = real };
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
            .agy => {
                if (!self.agyTrusts(arena, cwd)) return .{ .code = .bad_state, .message = try std.fmt.allocPrint(arena, agy_spawn_msg, .{cwd}) };
                if (try self.pluginRefusal(arena, plugin_spawn_tail)) |r| return r;
            },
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

    fn envMap(self: *const Preflight) *const std.process.Environ.Map {
        return self.env orelse rt.env();
    }

    fn resolvedArchonSkill(self: *const Preflight, arena: Allocator) []const u8 {
        if (self.archon_skill_override) |s| return s;
        const cfg = config.loadBestEffort(arena, rt.io(), self.data);
        return config.resolveArchonSkill(self.envMap(), cfg);
    }

    fn checkCustomHarness(self: *const Preflight, arena: Allocator, harness_opt: ?[]const u8) !?Refusal {
        const hname = harness_opt orelse return bad(.bad_input, "harness is required when agent is custom.");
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
    /// api_unavailable. An agy or custom spawn is left to core, which refuses it with its own text.
    /// Runs outside any hub.query: the module calls the hub.
    fn spawnBilling(self: *Preflight, arena: Allocator, hub: *Hub, cmd: *core.Command) !?Refusal {
        if (cmd.spawn.billing != .api) return null;
        const m = self.billing orelse return bad(.bad_state, api_off_msg);
        if (!m.enabled()) return bad(.bad_state, api_off_msg);
        if (cmd.spawn.agent == .agy or cmd.spawn.agent == .custom) return null;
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
    /// The refusal for a missing agy plugin, from the cached answer; null when installed.
    fn pluginRefusal(self: *Preflight, arena: Allocator, tail: []const u8) !?Refusal {
        const io = rt.io();
        self.mutex.lockUncancelable(io);
        const known = self.plugin;
        const at = self.plugin_ms;
        self.mutex.unlock(io);
        if (known == true) return null;
        self.poked.store(true, .release);
        const msg = if (known == null)
            try std.fmt.allocPrint(arena, "The Pleroma agy plugin isn't installed{s}", .{tail})
        else
            try std.fmt.allocPrint(arena, "The Pleroma agy plugin isn't installed (checked {d} s ago){s}", .{ @divFloor(@max(0, nowMs() - at), 1000), tail });
        return .{ .code = .bad_state, .message = msg };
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

    fn agyTrusts(self: *Preflight, arena: Allocator, cwd: []const u8) bool {
        const v = readJson(arena, self.homes.agy_settings) orelse return false;
        return trust.agyTrusted(v, cwd);
    }

    const Target = struct { kind: model.AgentKind, session_id: ?[]const u8, conversation_id: ?[]const u8, billing: model.Billing };

    /// Claude: <projects>\*\<session_id>.jsonl exists. agy: the folder <brain>\<conversation_id>.
    /// An agy agent with no conversation id yet is left to core, which launches it fresh.
    fn hasTranscript(self: *Preflight, arena: Allocator, t: Target) bool {
        const io = rt.io();
        switch (t.kind) {
            .claude => {
                const id = t.session_id orelse return false;
                return claudeTranscript(arena, io, self.homes.claude_projects, id);
            },
            .agy => {
                const id = t.conversation_id orelse return true;
                if (!plainName(id)) return false;
                var brain = Dir.cwd().openDir(io, self.homes.agy_brain, .{}) catch return false;
                defer brain.close(io);
                var d = brain.openDir(io, id, .{}) catch return false;
                d.close(io);
                return true;
            },
            .custom => return true,
        }
    }

    /// Runs the plugin listing now (5 s deadline) and stores the answer and its time.
    pub fn refreshPlugin(self: *Preflight) void {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const argv = [_][]const u8{ self.agy_exe, "plugin", "list", "--json" };
        const installed = blk: {
            const res = self.runner.run(arena, &argv, null, plugin_timeout_ms) catch |err| {
                self.logger.write(.warn, "preflight: agy plugin list failed: {t}", .{err});
                break :blk false;
            };
            break :blk res.code == 0 and trust.pluginListed(arena, res.stdout, "pleroma");
        };
        const io = rt.io();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.plugin = installed;
        self.plugin_ms = nowMs();
    }

    /// The refresher thread: refreshPlugin at start, every 30 s, and when check pokes it.
    pub fn start(self: *Preflight) !void {
        if (self.thread != null) return;
        self.stopping.store(false, .release);
        self.thread = try std.Thread.spawn(.{}, refresher, .{self});
    }

    pub fn requestStop(self: *Preflight) void {
        self.stopping.store(true, .release);
    }

    pub fn stop(self: *Preflight) void {
        self.requestStop();
        if (self.thread) |t| t.join();
        self.thread = null;
    }

    fn refresher(self: *Preflight) void {
        const io = rt.io();
        self.refreshPlugin();
        var waited: u32 = 0;
        while (!self.stopping.load(.acquire)) {
            std.Io.sleep(io, .fromMilliseconds(step_ms), .awake) catch return;
            waited += step_ms;
            if (self.stopping.load(.acquire)) return;
            if (self.poked.swap(false, .acq_rel) or waited >= refresh_every_ms) {
                waited = 0;
                self.refreshPlugin();
            }
        }
    }
};

fn bad(code: routing.Code, message: []const u8) Refusal {
    return .{ .code = code, .message = message };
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
                .conversation_id = if (agent.conversation_id) |s| try a.dupe(u8, s) else null,
                .billing = agent.billing,
            };
        }
    }.run);
}
