//! pleroma doctor: checks the machine Pleroma runs on, one line per check. A missing exe or a
//! run that fails or hangs is that check's result, never an error. Every run gets a 10 s deadline.
//!
//!   pleroma doctor [--cwd D] [--data D] [--json]
//!
//! Exit 1 when any check fails, else 0. Read only: Rex's config.ini, ~/.claude.json, and the skills
//! folder are read, never written.

const std = @import("std");
const platform = @import("../platform.zig");
const rt = @import("../rt.zig");
const paths = @import("../paths.zig");
const config = @import("../config.zig");
const run = @import("../rex/run.zig");
const trust = @import("../agents/trust.zig");
const preflight = @import("../agents/preflight.zig");
const agents = @import("../agents/stack.zig");
const launch = @import("../ui/launch.zig");
const up = @import("up.zig");
const qrng = @import("../kamea/qrng.zig");
const codex = @import("../core/codex.zig");
const clock = @import("../server/clock.zig");
const billing_config = @import("../billing/config.zig");
const approvals_config = @import("../approvals/config.zig");
const configs = @import("../agents/configs.zig");
const billing_cli = @import("../billing/cli.zig");
const apikey = @import("../billing/apikey.zig");
const money = @import("../billing/money.zig");
const model = @import("../core/model.zig");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;

pub const Status = enum { ok, warn, fail };
pub const Check = struct { name: []const u8, status: Status, detail: []const u8 };

pub const Inputs = struct {
    runner: run.Runner,
    home: []const u8,
    /// Optional path to Rex's config.ini. When null, falls back to local_app_data\Superlogical\Rex\config.ini.
    rex_config_ini: ?[]const u8 = null,
    local_app_data: []const u8 = "",
    cwd: []const u8,
    rex: []const u8,
    claude: []const u8,
    git: []const u8,
    /// The GitHub CLI approvals runs.
    gh: []const u8 = "gh",
    /// The data folder serve is asked about, absolute; never created.
    data: []const u8,
    serve_answers: bool,
    keys_running: bool,
    /// Whether this OS uses the Windows `pleroma keys` daemon.
    keys_supported: bool = platform.is_windows,
    /// Optional Claude Archon startup skill (empty = disabled, default off).
    archon_skill: []const u8 = "",
    /// Enabled custom/preset harnesses from `<data>/config.json`.
    harnesses: []const config.HarnessSpec = &.{},
    /// Configured default Aeon harness (`"claude"` or a custom harness slug).
    default_aeon: []const u8 = "claude",
    /// Optional environment for PATH lookup of custom harnesses and PLEROMA_API_BILLING.
    env: ?*const std.process.Environ.Map = null,
    /// Resolved UI configuration from `<data>/config.json` + env.
    ui: config.UiConfig = .{},
    /// Bundled `pleroma-ui` executable path when installed, else null.
    ui_exe: ?[]const u8 = null,
    qrng: Qrng = .{},
    /// Now, for the API budget's month (in qrng.utc_offset_min's zone).
    now_ms: i64,
};

/// What doctor knows of the Kamea's entropy: where the key would come from
/// (never the key itself) and what qrng-pool.bin says. readQrng fills it.
pub const Qrng = struct {
    key: KeyState = .none,
    pool: PoolState = .missing,
    /// For the last refill's time.
    utc_offset_min: i16 = 0,

    pub const KeyState = enum { env, file, none, unreadable };
    pub const PoolState = union(enum) { missing, status: qrng.FileStatus, corrupt, unreadable };
};

/// Resolves the key only to learn its source, and wipes it at once; reads the
/// pool file's header read-only.
pub fn readQrng(arena: Allocator, env: *const std.process.Environ.Map, data: []const u8, utc_offset_min: i16) Qrng {
    var q: Qrng = .{ .utc_offset_min = utc_offset_min };
    if (qrng.resolveKey(arena, env, data)) |k| {
        if (k.value) |v| std.crypto.secureZero(u8, @constCast(v));
        q.key = switch (k.source) {
            .env => .env,
            .file => .file,
            .none => .none,
        };
    } else |_| q.key = .unreadable;
    q.pool = if (qrng.readFileStatus(rt.io(), data)) |s|
        (if (s) |st| .{ .status = st } else .missing)
    else |err| switch (err) {
        error.CorruptPool => .corrupt,
        else => .unreadable,
    };
    return q;
}

const deadline_ms: u32 = 10_000;
const max_file_bytes = 64 << 20;

const usage = "usage: pleroma doctor [--cwd D] [--data D] [--json]\n";

/// What a run came to: its stdout when it exited 0, else why not.
const Ran = union(enum) { ok: []const u8, failed: []const u8 };

fn runOne(arena: Allocator, runner: run.Runner, argv: []const []const u8) !Ran {
    const res = runner.run(arena, argv, null, deadline_ms) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Timeout => return .{ .failed = "didn't answer within 10 s" },
        error.FileNotFound => return .{ .failed = "not found" },
        else => return .{ .failed = try std.fmt.allocPrint(arena, "couldn't run: {t}", .{err}) },
    };
    if (res.code != 0) return .{ .failed = try std.fmt.allocPrint(arena, "exited {d}", .{res.code}) };
    return .{ .ok = res.stdout };
}

/// The folder holding a .git (file or folder) at path's nearest existing folder or above, up to and
/// including stop, else null. A prefix of path.
fn gitRootAbove(io: std.Io, path: []const u8, stop: []const u8) ?[]const u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    var dir = path;
    while (true) {
        const probe = std.fmt.bufPrint(&buf, "{s}{c}.git", .{ dir, std.fs.path.sep }) catch return null;
        if (Dir.cwd().statFile(io, probe, .{})) |_| return dir else |_| {}
        if (trust.samePath(dir, stop)) return null;
        dir = std.fs.path.dirname(dir) orelse return null;
    }
}

fn firstLine(s: []const u8) []const u8 {
    var it = std.mem.splitScalar(u8, s, '\n');
    while (it.next()) |l| {
        const t = std.mem.trim(u8, l, " \t\r");
        if (t.len > 0) return t;
    }
    return "";
}

/// The digits N of an "api: revision N ..." line, or null: "api: revision 24 (supports 0 to 24)" is 24.
fn apiRevision(s: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, s, '\n');
    while (it.next()) |l| {
        const t = std.mem.trim(u8, l, " \t\r");
        if (!std.ascii.startsWithIgnoreCase(t, "api")) continue;
        const at = std.ascii.findIgnoreCase(t, "revision") orelse continue;
        const rest = std.mem.trimStart(u8, t[at + "revision".len ..], " :\t");
        var end: usize = 0;
        while (end < rest.len and std.ascii.isDigit(rest[end])) end += 1;
        if (end > 0) return rest[0..end];
    }
    return null;
}

/// The checks, in order.
pub fn checks(arena: Allocator, in: Inputs) ![]const Check {
    const io = rt.io();
    const env = in.env orelse rt.env();
    var list: std.ArrayList(Check) = .empty;
    const homes = try preflight.homesFromHome(arena, in.home);

    // rex
    switch (try runOne(arena, in.runner, &.{ in.rex, "version" })) {
        .ok => |out| {
            const first = firstLine(out);
            const detail = if (apiRevision(out)) |n| try std.fmt.allocPrint(arena, "{s} (api revision {s})", .{ first, n }) else first;
            try list.append(arena, .{ .name = "rex", .status = .ok, .detail = detail });
        },
        .failed => |why| try list.append(arena, .{ .name = "rex", .status = .fail, .detail = try std.fmt.allocPrint(arena, "rex {s} ({s})", .{ why, in.rex }) }),
    }

    // Probe all agent harnesses (claude and any configured custom harnesses).
    const claude_res = try runOne(arena, in.runner, &.{ in.claude, "--version" });
    const claude_ok = claude_res == .ok;

    const CustomProbe = struct { name: []const u8, exe: []const u8, found: ?[]const u8 };
    var custom_probes: std.ArrayList(CustomProbe) = .empty;
    var any_custom_ok = false;
    for (in.harnesses) |h| {
        const exe = if (h.command.len > 0) h.command[0] else "";
        const found = if (exe.len > 0) try paths.findOnPath(arena, io, env, exe) else null;
        if (found != null) any_custom_ok = true;
        try custom_probes.append(arena, .{ .name = h.name, .exe = exe, .found = found });
    }

    const any_agent = claude_ok or any_custom_ok;

    // claude
    switch (claude_res) {
        .ok => |out| try list.append(arena, .{ .name = "claude", .status = .ok, .detail = firstLine(out) }),
        .failed => |why| {
            if (any_agent) {
                try list.append(arena, .{ .name = "claude", .status = .ok, .detail = "not installed — optional" });
            } else {
                try list.append(arena, .{ .name = "claude", .status = .warn, .detail = try std.fmt.allocPrint(arena, "claude {s} ({s})", .{ why, in.claude }) });
            }
        },
    }
    // custom harnesses from config.json
    var agy_configured = false;
    for (custom_probes.items) |cp| {
        if (std.mem.eql(u8, cp.name, "agy") or std.mem.eql(u8, cp.exe, "agy")) agy_configured = true;
        const label = try std.fmt.allocPrint(arena, "harness {s}", .{cp.name});
        if (cp.found) |p| {
            try list.append(arena, .{ .name = label, .status = .ok, .detail = p });
        } else {
            try list.append(arena, .{ .name = label, .status = .warn, .detail = try std.fmt.allocPrint(arena, "{s} not found on PATH", .{cp.exe}) });
        }
    }
    if (agy_configured) {
        const agy_mcp_path = try std.fs.path.join(arena, &.{ in.home, ".gemini", "config", "mcp_config.json" });
        const has_pleroma = blk: {
            const v = readJson(arena, agy_mcp_path) orelse break :blk false;
            if (v != .object) break :blk false;
            const servers = v.object.get("mcpServers") orelse break :blk false;
            if (servers != .object) break :blk false;
            break :blk servers.object.get("pleroma") != null;
        };
        if (has_pleroma) {
            try list.append(arena, .{ .name = "agy mcp", .status = .ok, .detail = try std.fmt.allocPrint(arena, "pleroma registered ({s})", .{agy_mcp_path}) });
        } else {
            try list.append(arena, .{ .name = "agy mcp", .status = .warn, .detail = "pleroma not registered in ~/.gemini/config/mcp_config.json (run: agy mcp add pleroma pleroma mcp)" });
        }
    }
    // Fail ONLY if zero agent harnesses are found.
    if (!any_agent) {
        try list.append(arena, .{
            .name = "agents",
            .status = .fail,
            .detail = "install Claude Code or add a harness (e.g. pleroma harness add copilot)",
        });
    }

    // remote control
    const ini_path = in.rex_config_ini orelse try std.fs.path.join(arena, &.{ in.local_app_data, "Superlogical", "Rex", "config.ini" });
    const ini = Dir.cwd().readFileAlloc(io, ini_path, arena, .limited(max_file_bytes)) catch "";
    if (remoteControlOn(ini)) {
        try list.append(arena, .{ .name = "remote control", .status = .ok, .detail = "on" });
    } else {
        try list.append(arena, .{ .name = "remote control", .status = .warn, .detail = "off: a jump focuses the tab and names the session. Turn on Remote control in Rex's settings." });
    }

    // optional archon_skill (checked only when explicitly configured and Claude is installed)
    if (in.archon_skill.len > 0 and claude_ok) {
        if (trust.skillInstalled(io, homes.claude_skills, in.cwd, in.archon_skill)) {
            try list.append(arena, .{ .name = in.archon_skill, .status = .ok, .detail = "installed" });
        } else {
            try list.append(arena, .{
                .name = in.archon_skill,
                .status = .fail,
                .detail = try std.fmt.allocPrint(arena, "Archons start with /{s} (not in {s}; install it or unset PLEROMA_ARCHON_SKILL / archon_skill)", .{ in.archon_skill, homes.claude_skills }),
            });
        }
    }

    // zig, bun
    inline for (.{ .{ "zig", "version" }, .{ "bun", "--version" } }) |t| {
        switch (try runOne(arena, in.runner, &.{ t[0], t[1] })) {
            .ok => |out| try list.append(arena, .{ .name = t[0], .status = .ok, .detail = firstLine(out) }),
            .failed => try list.append(arena, .{ .name = t[0], .status = .warn, .detail = "not on PATH (only needed to build Pleroma)" }),
        }
    }

    // claude trust (skipped when claude isn't installed)
    const claude_json = readJson(arena, homes.claude_json);
    if (claude_ok) {
        const claude_trusted = if (claude_json) |v| trust.claudeTrusted(v, in.cwd) else false;
        if (claude_trusted) {
            try list.append(arena, .{ .name = "claude trust", .status = .ok, .detail = in.cwd });
        } else {
            try list.append(arena, .{ .name = "claude trust", .status = .warn, .detail = try std.fmt.allocPrint(arena, "Claude doesn't trust {s}: summons and Claude spawns there are refused until you open claude there once and accept", .{in.cwd}) });
        }
    }

    // git
    switch (try runOne(arena, in.runner, &.{ in.git, "--version" })) {
        .ok => |out| try list.append(arena, .{ .name = "git", .status = .ok, .detail = firstLine(out) }),
        .failed => |why| try list.append(arena, .{ .name = "git", .status = .warn, .detail = try std.fmt.allocPrint(arena, "review spawns are refused until git runs (git {s}: {s}; set PLEROMA_GIT)", .{ why, in.git }) }),
    }
    // aeon home: Claude asks to trust a new folder inside a git repo, so Horos couldn't start
    const aeon_home = try std.fs.path.join(arena, &.{ homes.aeon_homes, model.aeons[0].id });
    const aeon_is_claude = std.mem.eql(u8, in.default_aeon, "claude");
    const claude_ok_aeon = if (claude_json) |v| trust.claudeTrusted(v, aeon_home) else false;
    if (gitRootAbove(io, aeon_home, in.home)) |root| {
        try list.append(arena, .{ .name = "aeon home", .status = .fail, .detail = try std.fmt.allocPrint(arena, "{s} is inside the git repo at {s}, where Claude asks to trust a new folder, so Horos couldn't start. Horos's home must not be in a git repo.", .{ aeon_home, root }) });
    } else if (aeon_is_claude and !claude_ok_aeon) {
        try list.append(arena, .{ .name = "aeon home", .status = .warn, .detail = try std.fmt.allocPrint(arena, "Claude doesn't trust {s}: the first review is refused until you open Claude Code there once and accept", .{aeon_home}) });
    } else {
        const made = if (Dir.cwd().statFile(io, aeon_home, .{})) |_| true else |_| false;
        const suffix = if (!aeon_is_claude) try std.fmt.allocPrint(arena, " ({s})", .{in.default_aeon}) else "";
        try list.append(arena, .{ .name = "aeon home", .status = .ok, .detail = if (made) try std.fmt.allocPrint(arena, "{s}{s}", .{ aeon_home, suffix }) else try std.fmt.allocPrint(arena, "{s}{s} (made at the first review)", .{ aeon_home, suffix }) });
    }

    // qrng: never a fail, since every draw falls back to the OS CSPRNG
    const capacity = (qrng.Options{}).capacity;
    switch (in.qrng.key) {
        .env => try list.append(arena, .{ .name = "qrng key", .status = .ok, .detail = "present (env)" }),
        .file => try list.append(arena, .{ .name = "qrng key", .status = .ok, .detail = "present (file)" }),
        .none => try list.append(arena, .{ .name = "qrng key", .status = .ok, .detail = "not configured (using OS CSPRNG; optional ANU key in PLEROMA_ANU_QRNG_KEY or <data>/anu-qrng.key)" }),
        .unreadable => try list.append(arena, .{ .name = "qrng key", .status = .warn, .detail = try std.fmt.allocPrint(arena, "{s} can't be read: os_fallback", .{qrng.key_file_name}) }),
    }
    switch (in.qrng.pool) {
        .missing => try list.append(arena, .{ .name = "qrng pool", .status = .ok, .detail = try std.fmt.allocPrint(arena, "0 of {d} bytes, last refill never", .{capacity}) }),
        .status => |s| {
            var buf: [16]u8 = undefined;
            const when = if (s.last_refill_ms) |ms| codex.formatTime(&buf, ms, in.qrng.utc_offset_min) else "never";
            try list.append(arena, .{ .name = "qrng pool", .status = .ok, .detail = try std.fmt.allocPrint(arena, "{d} of {d} bytes, last refill {s}", .{ s.bytes, capacity, when }) });
        },
        .corrupt => try list.append(arena, .{ .name = "qrng pool", .status = .warn, .detail = try std.fmt.allocPrint(arena, "{s} is corrupt: serve starts it empty", .{qrng.pool_file_name}) }),
        .unreadable => try list.append(arena, .{ .name = "qrng pool", .status = .warn, .detail = try std.fmt.allocPrint(arena, "{s} can't be read", .{qrng.pool_file_name}) }),
    }
    // ui: never a fail — Pleroma core works standalone without a bundled UI
    const ui_detail: []const u8 = switch (in.ui.mode) {
        .command => blk: {
            const bin = if (in.ui.command.len > 0) in.ui.command[0] else "(empty)";
            break :blk if (in.ui.web_dir) |wd|
                try std.fmt.allocPrint(arena, "custom ({s}), web_dir {s}", .{ bin, wd })
            else
                try std.fmt.allocPrint(arena, "custom ({s})", .{bin});
        },
        .none => if (in.ui.web_dir) |wd|
            try std.fmt.allocPrint(arena, "disabled (headless), web_dir {s}", .{wd})
        else
            "disabled (headless)",
        .auto => if (in.ui_exe) |p|
            (if (in.ui.web_dir) |wd|
                try std.fmt.allocPrint(arena, "bundled pleroma-ui ({s}), web_dir {s}", .{ p, wd })
            else
                try std.fmt.allocPrint(arena, "bundled pleroma-ui ({s})", .{p}))
        else if (in.ui.web_dir) |wd|
            try std.fmt.allocPrint(arena, "core-only (optional: build ui/ or run 'pleroma ui set <cmd>'), web_dir {s}", .{wd})
        else
            "core-only (optional: build ui/ or run 'pleroma ui set <cmd>')",
    };
    try list.append(arena, .{ .name = "ui", .status = .ok, .detail = ui_detail });

    // api billing: never a fail, and never the key's bytes
    try apiChecks(arena, &list, in);
    // approvals: never a fail, since it only gates what agents ask for
    try approvalsChecks(arena, &list, in);
    try configCheck(arena, &list, in);
    // serve, keys: never a fail, so a stopped Pleroma doesn't make doctor exit 1
    if (in.serve_answers) {
        try list.append(arena, .{ .name = "serve", .status = .ok, .detail = try std.fmt.allocPrint(arena, "answers for {s}", .{in.data}) });
    } else {
        try list.append(arena, .{ .name = "serve", .status = .warn, .detail = try std.fmt.allocPrint(arena, "not running for {s}: pleroma up starts it", .{in.data}) });
    }
    if (!in.keys_supported) {
        try list.append(arena, .{ .name = "keys", .status = .ok, .detail = "not used on macOS (use Pleroma · UI tab, pleroma ui toggle, or Rex init.lua)" });
    } else if (in.keys_running) {
        try list.append(arena, .{ .name = "keys", .status = .ok, .detail = "running" });
    } else {
        try list.append(arena, .{ .name = "keys", .status = .warn, .detail = "not running: Ctrl+Shift+J does nothing until pleroma up starts it" });
    }
    return list.toOwnedSlice(arena);
}

/// The approvals lines: the switch and its rules, then gh while it is on, and the config problem when the rules failed closed.
fn approvalsChecks(arena: Allocator, list: *std.ArrayList(Check), in: Inputs) !void {
    const cfg = approvals_config.load(arena, rt.io(), in.data);
    if (!cfg.on) {
        try list.append(arena, .{ .name = "approvals", .status = .ok, .detail = "off" });
        return;
    }
    const on_detail = if (cfg.requests) try std.fmt.allocPrint(arena, "on ({d} repo rules)", .{cfg.repos.len}) else "on (gate only \u{2014} requests off)";
    try list.append(arena, .{ .name = "approvals", .status = .ok, .detail = on_detail });
    for (cfg.warnings) |w| try list.append(arena, .{ .name = "approvals", .status = .warn, .detail = w });
    for (cfg.deny_tools) |name| {
        if (configs.denyToolName(name)) continue;
        try list.append(arena, .{ .name = "approvals", .status = .warn, .detail = try std.fmt.allocPrint(arena, "deny_tools entry {f} isn't a tool name: agents' settings leave it out", .{std.json.fmt(name, .{})}) });
    }
    if (cfg.problem) |p| {
        try list.append(arena, .{ .name = "approvals", .status = .warn, .detail = try std.fmt.allocPrint(arena, "config problem: {s}; every action needs approval", .{p}) });
    }
    switch (try runOne(arena, in.runner, &.{ in.gh, "--version" })) {
        .ok => |out| try list.append(arena, .{ .name = "gh", .status = .ok, .detail = try std.fmt.allocPrint(arena, "{s} ({s})", .{ in.gh, ghVersion(out) }) }),
        .failed => |why| try list.append(arena, .{ .name = "gh", .status = .warn, .detail = try std.fmt.allocPrint(arena, "approved actions can't run until gh does (gh {s}: {s}; set PLEROMA_GH)", .{ why, in.gh }) }),
    }
}

/// A config.json that can't be parsed: everything read from it (agent_env, harnesses, ui, ...) is then missing.
fn configCheck(arena: Allocator, list: *std.ArrayList(Check), in: Inputs) !void {
    _ = config.load(arena, rt.io(), in.data) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => try list.append(arena, .{ .name = "config", .status = .warn, .detail = try std.fmt.allocPrint(arena, "config.json can't be read ({t}): agent_env, harnesses and the other settings in it are missing until it is fixed", .{err}) }),
    };
}

/// The version in gh's first line, "gh version 2.63.0 (2025-01-08)"; the line itself when it has another shape.
fn ghVersion(out: []const u8) []const u8 {
    const line = firstLine(out);
    const prefix = "gh version ";
    if (!std.mem.startsWith(u8, line, prefix)) return line;
    const rest = line[prefix.len..];
    return rest[0 .. std.mem.findScalar(u8, rest, ' ') orelse rest.len];
}

/// The API billing module's lines: one while it is off, else the switch, the key and the budget.
fn apiChecks(arena: Allocator, list: *std.ArrayList(Check), in: Inputs) !void {
    const io = rt.io();
    const no_env: std.process.Environ.Map = .init(arena);
    const cfg = billing_config.load(arena, io, in.env orelse &no_env, in.data);
    if (cfg.problem) |p| {
        try list.append(arena, .{ .name = "api billing", .status = .warn, .detail = p });
    } else if (cfg.enabled) {
        try list.append(arena, .{ .name = "api billing", .status = .ok, .detail = try std.fmt.allocPrint(arena, "on ({s})", .{billing_cli.sourceText(cfg.source)}) });
    } else {
        try list.append(arena, .{ .name = "api billing", .status = .ok, .detail = "off" });
    }
    if (!cfg.enabled) return;

    if (apikey.keyPresent(io, in.data)) {
        try list.append(arena, .{ .name = "api key", .status = .ok, .detail = "found" });
    } else {
        try list.append(arena, .{ .name = "api key", .status = .warn, .detail = try std.fmt.allocPrint(arena, apikey.not_set_text, .{try apikey.keyPath(arena, in.data)}) });
    }

    const ym = money.monthOf(in.now_ms, in.qrng.utc_offset_min);
    const spent = billing_cli.spentIn(arena, io, in.data, ym);
    switch (spent) {
        .musd => |musd| {
            const b: money.Budget = .{ .at = ym, .spent_musd = musd, .budget_musd = cfg.budget_musd };
            const month = try std.fmt.allocPrint(arena, " ({s})", .{money.monthName(ym.month)});
            try list.append(arena, .{ .name = "api budget", .status = if (b.over()) .warn else .ok, .detail = try billing_cli.budgetText(arena, b, month) });
        },
        else => try list.append(arena, .{ .name = "api budget", .status = .warn, .detail = try billing_cli.spentProblem(arena, in.data, spent) }),
    }
}

fn readJson(arena: Allocator, path: []const u8) ?std.json.Value {
    const bytes = Dir.cwd().readFileAlloc(rt.io(), path, arena, .limited(max_file_bytes)) catch return null;
    return std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{}) catch null;
}

/// Rex's config.ini: remote_control = true in [client], or client.remote_control = true in the
/// global section (before any header, or after [] or [*]). The last assignment wins.
fn remoteControlOn(ini: []const u8) bool {
    const Section = enum { global, client, other };
    var section: Section = .global;
    var on = false;
    var lines = std.mem.splitScalar(u8, std.mem.trimStart(u8, ini, "\xEF\xBB\xBF"), '\n');
    while (lines.next()) |raw| {
        var line = raw;
        if (std.mem.findAny(u8, line, "#;")) |at| line = line[0..at];
        line = std.mem.trim(u8, line, " \t\r");
        if (line.len == 0) continue;
        if (line[0] == '[') {
            const end = std.mem.findScalar(u8, line, ']') orelse continue;
            const name = std.mem.trim(u8, line[1..end], " \t");
            section = if (name.len == 0 or std.mem.eql(u8, name, "*")) .global else if (std.ascii.eqlIgnoreCase(name, "client")) .client else .other;
            continue;
        }
        const eq = std.mem.findScalar(u8, line, '=') orelse continue;
        const key = std.mem.trim(u8, line[0..eq], " \t");
        const value = std.mem.trim(u8, line[eq + 1 ..], " \t");
        const wanted = switch (section) {
            .client => std.ascii.eqlIgnoreCase(key, "remote_control"),
            .global => std.ascii.eqlIgnoreCase(key, "client.remote_control"),
            .other => false,
        };
        if (wanted) on = std.ascii.eqlIgnoreCase(value, "true");
    }
    return on;
}

pub fn anyFailed(list: []const Check) bool {
    for (list) |c| if (c.status == .fail) return true;
    return false;
}

pub fn formatText(arena: Allocator, list: []const Check) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    for (list) |c| try out.writer.print("{s:<4} {s}: {s}\n", .{ @tagName(c.status), c.name, c.detail });
    return out.written();
}

pub fn formatJson(arena: Allocator, list: []const Check) ![]const u8 {
    return std.fmt.allocPrint(arena, "{f}\n", .{std.json.fmt(.{ .checks = list }, .{})});
}

const Args = struct { cwd: ?[]const u8 = null, data: ?[]const u8 = null, json: bool = false };

fn parseArgs(args: []const []const u8) ?Args {
    var a: Args = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--cwd") and i + 1 < args.len) {
            i += 1;
            a.cwd = args[i];
        } else if (std.mem.eql(u8, args[i], "--data") and i + 1 < args.len) {
            i += 1;
            a.data = args[i];
        } else if (std.mem.eql(u8, args[i], "--json")) {
            a.json = true;
        } else return null;
    }
    return a;
}

pub fn cli(gpa: Allocator, args: []const []const u8) !u8 {
    const parsed = parseArgs(args) orelse {
        std.debug.print("{s}", .{usage});
        return 2;
    };
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = rt.io();
    const env = rt.env();

    const given = parsed.cwd orelse try Dir.cwd().realPathFileAlloc(io, ".", arena);
    const cwd = (try preflight.folder(arena, given)) orelse {
        std.debug.print("pleroma doctor: {s} isn't a folder.\n", .{given});
        return 2;
    };
    const data = try up.absoluteData(arena, io, parsed.data orelse try paths.dataDir(arena, env));
    const cfg = config.loadBestEffort(arena, io, data);
    const exes = try agents.exesFromEnvWithConfig(arena, env, cfg);
    const home = platform.homeDir(env) orelse return if (platform.is_windows) error.UserProfileNotSet else error.HomeNotSet;
    const rex_ini = paths.rexConfigIniPath(arena, io, env) catch null;
    const ui_cfg = config.resolveUi(arena, env, cfg) catch config.UiConfig{};
    const self_exe = std.process.executablePathAlloc(io, arena) catch "";
    const ui_exe = if (self_exe.len > 0) (launch.findUiExe(arena, io, env, self_exe) catch null) else null;
    var runner: run.ProcessRunner = .{};
    const list = try checks(arena, .{
        .runner = runner.runner(),
        .home = home,
        .rex_config_ini = rex_ini,
        .local_app_data = env.get("LOCALAPPDATA") orelse "",
        .cwd = cwd,
        .rex = try paths.rexPathWith(arena, io, env, cfg.rex),
        .claude = exes.claude,
        .git = exes.git,
        .gh = paths.ghPath(arena, io, env) catch "gh",
        .data = data,
        .serve_answers = up.serveAnswers(gpa, data),
        .keys_running = up.keysHeld(),
        .keys_supported = platform.is_windows,
        .archon_skill = config.resolveArchonSkill(env, cfg),
        .harnesses = cfg.harnesses,
        .default_aeon = config.resolveDefaultAeon(env, cfg),
        .env = env,
        .ui = ui_cfg,
        .ui_exe = ui_exe,
        .qrng = readQrng(arena, env, data, clock.resolveOffset(null)),
        .now_ms = clock.nowMs(),
    });
    const text = if (parsed.json) try formatJson(arena, list) else try formatText(arena, list);
    var buf: [1024]u8 = undefined;
    var stdout = rt.stdout().writerStreaming(io, &buf);
    stdout.interface.writeAll(text) catch return stdout.err orelse error.WriteFailed;
    stdout.interface.flush() catch return stdout.err orelse error.WriteFailed;
    return if (anyFailed(list)) 1 else 0;
}
