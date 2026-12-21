const std = @import("std");
const model = @import("../core/model.zig");
const config = @import("../config.zig");
const configs = @import("configs.zig");
const store = @import("../server/store.zig");

const Allocator = std.mem.Allocator;

pub const Exes = struct { pleroma: []const u8, claude: []const u8, git: []const u8 = "" };
/// data: the data folder; shared is data/shared.
pub const Dirs = struct { data: []const u8, shared: []const u8 };
/// What a recipe needs to know about one agent, copied out of the State.
pub const Agent = struct {
    id: []const u8,
    role: model.Role,
    /// Pool name for an Archon, slug for a Familiar.
    name: []const u8,
    kind: model.AgentKind,
    /// Harness slug when kind == .custom (e.g. "copilot").
    harness: ?[]const u8 = null,
    /// The Archon's id: its own for an Archon.
    archon_id: []const u8,
    model: ?[]const u8 = null,
    effort: ?model.Effort = null,
    worktree: bool = false,
    cwd: []const u8,
    session_id: ?[]const u8 = null,
    billing: model.Billing = .subscription,
    /// The launch's own prompt (a relaunch's, Ruling 8): the text whatever the mode, in place of the recipe's.
    prompt: ?[]const u8 = null,
    /// For an Aeon on a review: the path of its review.md.
    review: ?[]const u8 = null,
    /// For an Aeon whose launch may read the author's folder: that folder (the reviewed Familiar's cwd).
    author_dir: ?[]const u8 = null,
};

pub const Options = struct {
    /// Optional Claude Archon startup skill (default disabled / null).
    archon_skill: ?[]const u8 = null,
    /// Resolved harness specification when `a.kind == .custom`.
    custom_harness: ?config.HarnessSpec = null,
    /// "K=V" pairs from config's agent_env for this agent's role, passed as more `--env` pairs.
    env: []const []const u8 = &.{},
};

/// The only built-in tools an Aeon has (--tools): A3b's probe (ST) left him Read, Grep, Glob, the
/// mcp__ tools, EndConversation and advisor, and no tool that publishes or schedules anything.
pub const aeon_tools = "Read,Grep,Glob";
/// What an Aeon may not use: Horos reads the packet and reports, and changes nothing. With
/// aeon_tools this is belt and braces; the tail is what SW's tool list showed beyond it.
pub const aeon_disallowed_tools = "SendMessage,ListAgents,Agent,Task,NotebookEdit,Edit,Write,Bash,PowerShell,REPL,Workflow,Monitor,Artifact,ArtifactComments,ArtifactData,DesignSync,EnterWorktree,ExitWorktree,CronCreate,CronDelete,CronList,RemoteTrigger,ScheduleWakeup,PushNotification,SendToProject,SendToProjectContext,SendFeedback,WebFetch,WebSearch,TaskStop";
pub const Error = error{ NoSession, InvalidAgentId, MissingHarness, OutOfMemory };

fn join(arena: Allocator, parts: []const []const u8) Error![]const u8 {
    return std.fs.path.join(arena, parts) catch return error.OutOfMemory;
}

/// D/shared/briefs/<launch file name with .md>.
pub fn briefPath(arena: Allocator, dirs: Dirs, agent_id: []const u8) Error![]const u8 {
    const json_name = store.launchFileName(arena, agent_id) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidAgentId,
    };
    const stem = json_name[0 .. json_name.len - ".json".len];
    const file = std.fmt.allocPrint(arena, "{s}.md", .{stem}) catch return error.OutOfMemory;
    return join(arena, &.{ dirs.shared, "briefs", file });
}

/// D/shared/codex/<archon>/archon.md for an Archon, <slug>.md for a Familiar, and
/// D/shared/codex/aeons/<id>.md for an Aeon.
pub fn codexPath(arena: Allocator, dirs: Dirs, a: Agent) Error![]const u8 {
    return switch (a.role) {
        .archon => join(arena, &.{ dirs.shared, "codex", a.archon_id, "archon.md" }),
        .familiar => join(arena, &.{ dirs.shared, "codex", a.archon_id, std.fmt.allocPrint(arena, "{s}.md", .{a.name}) catch return error.OutOfMemory }),
        .aeon => join(arena, &.{ dirs.shared, "codex", "aeons", std.fmt.allocPrint(arena, "{s}.md", .{a.id}) catch return error.OutOfMemory }),
    };
}

pub fn settingsPath(arena: Allocator, dirs: Dirs, role: model.Role) Error![]const u8 {
    const file = switch (role) {
        .archon => "archon-settings.json",
        .familiar => "familiar-settings.json",
        .aeon => "aeon-settings.json",
    };
    return join(arena, &.{ dirs.data, "adapters", "claude", file });
}

/// familiar-api-settings.json for a Familiar on the API key; aeon-<id>-review.json for an Aeon with
/// author_dir; else settingsPath for its role.
pub fn settingsPathFor(arena: Allocator, dirs: Dirs, a: Agent) Error![]const u8 {
    if (a.role == .familiar and a.billing == .api) return join(arena, &.{ dirs.data, "adapters", "claude", "familiar-api-settings.json" });
    if (a.role == .aeon and a.author_dir != null) return aeonReviewSettingsPath(arena, dirs, a.id);
    return settingsPath(arena, dirs, a.role);
}

/// D\adapters\claude\aeon-<id>-review.json: an Aeon's settings with the author's folder added.
pub fn aeonReviewSettingsPath(arena: Allocator, dirs: Dirs, id: []const u8) Error![]const u8 {
    const file = std.fmt.allocPrint(arena, "aeon-{s}-review.json", .{id}) catch return error.OutOfMemory;
    return join(arena, &.{ dirs.data, "adapters", "claude", file });
}

pub fn mcpPath(arena: Allocator, dirs: Dirs) Error![]const u8 {
    return join(arena, &.{ dirs.data, "adapters", "claude", "mcp.json" });
}

pub fn proteusMcpPath(arena: Allocator, dirs: Dirs) Error![]const u8 {
    return join(arena, &.{ dirs.data, "adapters", "proteus", "mcp.json" });
}

pub fn agyAgentSettingsPath(arena: Allocator, dirs: Dirs) Error![]const u8 {
    return join(arena, &.{ dirs.data, "adapters", "agy", "agent-settings.json" });
}

pub fn agyAeonSettingsPath(arena: Allocator, dirs: Dirs) Error![]const u8 {
    return join(arena, &.{ dirs.data, "adapters", "agy", "aeon-settings.json" });
}

/// D\adapters\roles\archon.md, familiar.md, or aeon-<id>.md.
pub fn rolePath(arena: Allocator, dirs: Dirs, a: Agent) Error![]const u8 {
    const file = switch (a.role) {
        .archon => "archon.md",
        .familiar => "familiar.md",
        .aeon => std.fmt.allocPrint(arena, "aeon-{s}.md", .{a.id}) catch return error.OutOfMemory,
    };
    return join(arena, &.{ dirs.data, "adapters", "roles", file });
}

pub fn prompt(arena: Allocator, dirs: Dirs, a: Agent, mode: model.LaunchMode) Error![]const u8 {
    return promptWith(arena, dirs, a, mode, .{});
}

pub fn promptWith(arena: Allocator, dirs: Dirs, a: Agent, mode: model.LaunchMode, opts: Options) Error![]const u8 {
    const oom = error.OutOfMemory;
    if (a.prompt) |text| return text;
    if (mode == .@"resume") {
        const codex = try codexPath(arena, dirs, a);
        return switch (a.role) {
            .archon => std.fmt.allocPrint(arena, "Pleroma: you were woken. Read your Codex at {s}, then call pleroma_inbox.", .{codex}) catch oom,
            .familiar => std.fmt.allocPrint(arena, "Pleroma: you were resumed. Read your Codex at {s}, then call pleroma_inbox.", .{codex}) catch oom,
            // Never used: core launches Aeons start or fresh.
            .aeon => std.fmt.allocPrint(arena, "Pleroma: you were woken. Read your Codex at {s}, then end your turn.", .{codex}) catch oom,
        };
    }
    const brief = try briefPath(arena, dirs, a.id);
    return switch (a.role) {
        .archon => blk: {
            if (a.kind == .claude) {
                if (opts.archon_skill) |skill| {
                    if (skill.len > 0) {
                        break :blk std.fmt.allocPrint(arena, "/{s} Read your brief at {s} and start.", .{ skill, brief }) catch oom;
                    }
                }
            }
            break :blk std.fmt.allocPrint(arena, "Read your brief at {s} and start.", .{brief}) catch oom;
        },
        .familiar => std.fmt.allocPrint(arena, "Read your brief at {s} and start.", .{brief}) catch oom,
        .aeon => blk: {
            if (a.review) |review| {
                const inline_role = if (a.kind == .custom)
                    (if (opts.custom_harness) |spec| !config.usesPlaceholderForRole(spec, .aeon, mode, "{role_file}") else false)
                else
                    false;
                if (inline_role) {
                    break :blk std.fmt.allocPrint(arena, "Read your brief at {s} and your review at {s}, then start.", .{ brief, review }) catch oom;
                }
                break :blk std.fmt.allocPrint(arena, "Read your review at {s} and start.", .{review}) catch oom;
            }
            break :blk std.fmt.allocPrint(arena, "Read your brief at {s} and start.", .{brief}) catch oom;
        },
    };
}

/// The agent command: what follows "exec <id> --". A claude Familiar on the API key runs under the
/// runner, "<pleroma> headless --" then the claude argv (Ruling 10); the runner takes the argv's
/// final "-- <prompt>" as its first user message.
pub fn agentCommand(arena: Allocator, exes: Exes, dirs: Dirs, a: Agent, mode: model.LaunchMode) Error![]const []const u8 {
    return agentCommandWith(arena, exes, dirs, a, mode, .{});
}

pub fn agentCommandWith(arena: Allocator, exes: Exes, dirs: Dirs, a: Agent, mode: model.LaunchMode, opts: Options) Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const text = try promptWith(arena, dirs, a, mode, opts);
    switch (a.kind) {
        .claude => {
            const session = a.session_id orelse return error.NoSession;
            if (a.role == .familiar and a.billing == .api) try out.appendSlice(arena, &.{ exes.pleroma, "headless", "--" });
            try out.append(arena, exes.claude);
            try out.append(arena, if (mode == .@"resume") "--resume" else "--session-id");
            try out.append(arena, session);
            try out.appendSlice(arena, &.{ "--name", a.name, "--permission-mode", if (a.role == .aeon) "dontAsk" else "auto" });
            try out.appendSlice(arena, &.{ "--settings", try settingsPathFor(arena, dirs, a) });
            try out.appendSlice(arena, &.{ "--mcp-config", try mcpPath(arena, dirs) });
            // An Aeon runs on pleroma's server alone, and denies everything that changes anything.
            if (a.role == .aeon) try out.append(arena, "--strict-mcp-config");
            // No --add-dir: the shared folder is in the settings file (configs.claudeSettings).
            if (a.role == .aeon) try out.appendSlice(arena, &.{ "--tools", aeon_tools });
            try out.appendSlice(arena, &.{ "--disallowedTools", if (a.role == .aeon) aeon_disallowed_tools else "SendMessage,ListAgents" });
            try out.appendSlice(arena, &.{ "--append-system-prompt-file", try rolePath(arena, dirs, a) });
            if (a.role == .familiar) {
                if (a.model) |m| try out.appendSlice(arena, &.{ "--model", m });
                if (a.effort) |e| try out.appendSlice(arena, &.{ "--effort", @tagName(e) });
                if (a.worktree) try out.appendSlice(arena, &.{ "--worktree", a.name });
            }
            try out.appendSlice(arena, &.{ "--", text });
        },
        .custom => {
            const spec = opts.custom_harness orelse return error.MissingHarness;
            const brief_p = try briefPath(arena, dirs, a.id);
            const codex_p = try codexPath(arena, dirs, a);
            const role_p = try rolePath(arena, dirs, a);
            const mcp_p = try mcpPath(arena, dirs);
            const proteus_mcp_p = try proteusMcpPath(arena, dirs);
            const agy_agent_p = try agyAgentSettingsPath(arena, dirs);
            const agy_aeon_p = try agyAeonSettingsPath(arena, dirs);
            const mcp_inline = configs.mcpInlineJson(arena, exes.pleroma) catch return error.OutOfMemory;
            const custom_sid: ?[]const u8 = if (mode == .fresh)
                a.session_id
            else
                a.session_id orelse (std.fmt.allocPrint(arena, "pleroma-{s}", .{a.id}) catch return error.OutOfMemory);
            return config.expandArgv(arena, spec, mode, .{
                .prompt = text,
                .brief = brief_p,
                .codex = codex_p,
                .shared = dirs.shared,
                .role_file = role_p,
                .mcp_config = mcp_p,
                .proteus_mcp_config = proteus_mcp_p,
                .agy_agent_settings = agy_agent_p,
                .agy_aeon_settings = agy_aeon_p,
                .mcp_json = mcp_inline,
                .pleroma = exes.pleroma,
                .cwd = a.cwd,
                .name = a.name,
                .id = a.id,
                .role = a.role,
                .author_dir = a.author_dir,
                .model = a.model,
                .effort = if (a.effort) |e| @tagName(e) else null,
                .session_id = custom_sid,
            });
        },
    }
    return out.items;
}

/// { exes.pleroma, "exec", "--env", "PLEROMA_DATA=<dirs.data>", a.id, "--" } ++ (archon_override
/// for an Archon when given, else agentCommand). A Rex tab gets Rex's environment, not serve's,
/// so the data folder travels in the argv; it is no secret.
pub fn argv(arena: Allocator, exes: Exes, dirs: Dirs, a: Agent, mode: model.LaunchMode, archon_override: ?[]const []const u8) Error![]const []const u8 {
    return argvWith(arena, exes, dirs, a, mode, archon_override, .{});
}

pub fn argvWith(arena: Allocator, exes: Exes, dirs: Dirs, a: Agent, mode: model.LaunchMode, archon_override: ?[]const []const u8, opts: Options) Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const data_arg = std.fmt.allocPrint(arena, "PLEROMA_DATA={s}", .{dirs.data}) catch return error.OutOfMemory;
    try out.appendSlice(arena, &.{ exes.pleroma, "exec", "--env", data_arg });
    for (opts.env) |pair| try out.appendSlice(arena, &.{ "--env", pair });
    try out.appendSlice(arena, &.{ a.id, "--" });
    if (a.role == .archon and archon_override != null) {
        try out.appendSlice(arena, archon_override.?);
    } else {
        try out.appendSlice(arena, try agentCommandWith(arena, exes, dirs, a, mode, opts));
    }
    return out.items;
}
