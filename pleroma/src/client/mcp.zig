//! pleroma mcp: the stdio MCP server agents launch. The tool list follows the
//! agent's role (PLEROMA_ROLE, else one /v1/whoami at start-up, else only the
//! tools Archons and Familiars share). With PLEROMA_AGENT unset there are no tools, and no
//! file is read and no socket opened. Every tool call builds its own Client, so
//! a server that was down at launch, or restarted on a new port, is found again.

const std = @import("std");
const rt = @import("../rt.zig");
const abraxas = @import("../abraxas.zig");
const model = @import("../core/model.zig");
const log_mod = @import("../log.zig");
const mcp = @import("../mcp/server.zig");
const client_mod = @import("client.zig");
const ops = @import("ops.zig");
const paths = @import("../paths.zig");
const config = @import("../config.zig");
const billing_config = @import("../billing/config.zig");
const approvals_config = @import("../approvals/config.zig");
const gh = @import("../approvals/gh.zig");

const Allocator = std.mem.Allocator;
const Client = client_mod.Client;
const Value = std.json.Value;

pub const unreachable_text = "Pleroma's server isn't reachable right now. Try again in a moment.";

const Role = enum { archon, familiar, aeon, unknown };
/// The roles a tool is offered to.
const Who = struct { archon: bool = false, familiar: bool = false, aeon: bool = false };
const both: Who = .{ .archon = true, .familiar = true };
const every: Who = .{ .archon = true, .familiar = true, .aeon = true };

const RunFn = *const fn (c: *const Client, arena: Allocator, a: *Args) anyerror!ops.Outcome;
const Tool = struct {
    name: []const u8,
    who: Who,
    description: []const u8,
    schema: []const u8,
    run: RunFn,
    /// Replaces schema in the tool list while the API billing module is on.
    api_schema: ?[]const u8 = null,
    /// Listed only while approvals is on with requests on.
    gated: bool = false,
};

pub const billing_off_text = ops.billing_off_text;

/// Everything a tool call needs besides its arguments.
const State = struct {
    log: ?*log_mod.FileLog = null,
    /// The API billing module's switch, read once at start-up.
    api_billing: bool = false,
    /// The approvals switch with requests on, read once at start-up: the request tools are listed only then.
    approvals: bool = false,
    /// Optional `--data D` override for `pleroma mcp --abraxas`.
    data_override: ?[]const u8 = null,
};

/// args are the arguments after "mcp": optional `--abraxas` and `--data D`.
pub fn cli(gpa: Allocator, args: []const []const u8) !u8 {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const env = rt.env();

    var abraxas_mode = false;
    var data_override: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--abraxas")) {
            abraxas_mode = true;
        } else if (std.mem.eql(u8, args[i], "--data") and i + 1 < args.len) {
            i += 1;
            data_override = args[i];
        }
    }
    if (!abraxas_mode and nonEmpty(env, "PLEROMA_AGENT") == null) {
        if (nonEmpty(env, "PLEROMA_ROLE")) |r| {
            if (std.mem.eql(u8, r, "abraxas")) abraxas_mode = true;
        }
    }

    var server = mcp.Server.init(gpa, .{
        .name = if (abraxas_mode) "pleroma-abraxas" else "pleroma",
        .instructions = if (abraxas_mode)
            "You are connected to Pleroma as Abraxas, an external orchestrator above the Archons. Observe state, message Archons via pleroma_send/pleroma_reply, read replies via pleroma_inbox, and manage lifecycle (summon, wake, sleep, pause, resume). Human-only asks, GitHub approvals, and Archon retirement remain exclusively with the user."
        else
            null,
    });
    defer server.deinit();
    var state: State = .{ .data_override = data_override };
    var file_log: log_mod.FileLog = undefined;

    if (abraxas_mode) {
        if (nonEmpty(env, "PLEROMA_MCP_LOG")) |path| {
            if (log_mod.FileLog.open(rt.io(), std.Io.Dir.cwd(), path)) |l| {
                file_log = l;
                state.log = &file_log;
            } else |_| {}
        }
        for (abraxas.mcp_tools) |t| {
            try server.addTool(.{
                .name = t.name,
                .description = t.description,
                .input_schema_json = t.schema,
                .func = handleAbraxas,
                .ctx = &state,
            });
        }
    } else if (nonEmpty(env, "PLEROMA_AGENT") != null) {
        if (nonEmpty(env, "PLEROMA_MCP_LOG")) |path| {
            if (log_mod.FileLog.open(rt.io(), std.Io.Dir.cwd(), path)) |l| {
                file_log = l;
                state.log = &file_log;
            } else |_| {}
        }
        const role = resolveRole(arena_state.allocator(), env);
        // Claude Code's environment carries PLEROMA_DATA, so this is serve's config.json.
        if (paths.dataDir(arena_state.allocator(), env)) |data| {
            state.api_billing = billing_config.load(arena_state.allocator(), rt.io(), env, data).enabled;
            const ap = approvals_config.load(arena_state.allocator(), rt.io(), data);
            state.approvals = ap.on and ap.requests;
        } else |_| {}
        for (tools) |t| {
            const wanted = switch (role) {
                .archon => t.who.archon,
                .familiar => t.who.familiar,
                .aeon => t.who.aeon,
                .unknown => t.who.archon and t.who.familiar,
            };
            if (wanted and (state.approvals or !t.gated)) try server.addTool(.{ .name = t.name, .description = t.description, .input_schema_json = if (state.api_billing) t.api_schema orelse t.schema else t.schema, .func = handle, .ctx = &state });
        }
    }
    defer if (state.log) |l| l.close();

    try server.serveStdio();
    return 0;
}

fn resolveRole(arena: Allocator, env: *const std.process.Environ.Map) Role {
    if (nonEmpty(env, "PLEROMA_ROLE")) |r| {
        if (std.mem.eql(u8, r, "archon")) return .archon;
        if (std.mem.eql(u8, r, "familiar")) return .familiar;
        if (std.mem.eql(u8, r, "aeon")) return .aeon;
    }
    const c = Client.fromEnv(arena, rt.io(), env) catch return .unknown;
    const reply = c.get(arena, "/v1/whoami") catch return .unknown;
    if (reply.status != 200 or reply.json != .object) return .unknown;
    const agent = reply.json.object.get("agent") orelse return .unknown;
    if (agent != .object) return .unknown;
    const role = agent.object.get("role") orelse return .unknown;
    if (role != .string) return .unknown;
    return std.meta.stringToEnum(Role, role.string) orelse .unknown;
}

fn handle(ctx: ?*anyopaque, arena: Allocator, call: mcp.ToolCall) anyerror!mcp.ToolResult {
    const state: *State = @ptrCast(@alignCast(ctx.?));
    const tool = for (tools) |t| {
        if (std.mem.eql(u8, t.name, call.name)) break t;
    } else return .{ .text = "Unknown tool.", .is_error = true };

    const client = Client.fromEnv(arena, rt.io(), rt.env()) catch return finish(state, call.name, "unreachable", .{ .text = unreachable_text, .is_error = true });

    var args: Args = .{ .arena = arena, .obj = call.arguments.object, .api_billing = state.api_billing };
    const outcome = tool.run(&client, arena, &args) catch |err| {
        if (err == error.OutOfMemory) return err;
        _ = finish(state, call.name, "error", .{ .text = "" });
        return err;
    };
    return switch (outcome) {
        .ok => |text| finish(state, call.name, "ok", .{ .text = text }),
        .refused => |msg| finish(state, call.name, "refused", .{ .text = msg, .is_error = true }),
        .unreachable_server => finish(state, call.name, "unreachable", .{ .text = unreachable_text, .is_error = true }),
    };
}

/// Logs the tool's name and outcome, never its arguments or text.
fn finish(state: *State, name: []const u8, outcome: []const u8, result: mcp.ToolResult) mcp.ToolResult {
    if (state.log) |l| l.log().write(.info, "tool {s} {s}", .{ name, outcome });
    return result;
}

// ---- arguments ---------------------------------------------------------------------

/// Reads a tool call's arguments. The first bad one is remembered in bad and
/// the getters return placeholders, so a tool checks bad once, before running.
const out_of_memory_text = "Out of memory reading the arguments.";

pub const Args = struct {
    arena: Allocator,
    obj: std.json.ObjectMap,
    bad: ?[]const u8 = null,
    /// The module's switch: with it off, billing is refused.
    api_billing: bool = false,

    fn fault(self: *Args, key: []const u8, what: []const u8) void {
        if (self.bad == null) self.bad = std.fmt.allocPrint(self.arena, "Argument '{s}' {s}.", .{ key, what }) catch "Bad argument.";
    }

    fn value(self: *Args, key: []const u8, required: bool) ?Value {
        const v = self.obj.get(key) orelse {
            if (required) self.fault(key, "is required");
            return null;
        };
        if (v == .null) {
            if (required) self.fault(key, "is required");
            return null;
        }
        return v;
    }

    fn string(self: *Args, key: []const u8) []const u8 {
        const v = self.value(key, true) orelse return "";
        if (v != .string) {
            self.fault(key, "must be a string");
            return "";
        }
        return v.string;
    }

    fn optString(self: *Args, key: []const u8) ?[]const u8 {
        const v = self.value(key, false) orelse return null;
        if (v != .string) {
            self.fault(key, "must be a string");
            return null;
        }
        return v.string;
    }

    fn optUint(self: *Args, key: []const u8, comptime T: type) ?T {
        const v = self.value(key, false) orelse return null;
        if (v != .integer or v.integer < 0 or v.integer > std.math.maxInt(T)) {
            self.fault(key, "must be a non-negative integer");
            return null;
        }
        return @intCast(v.integer);
    }

    fn uint(self: *Args, key: []const u8, comptime T: type) T {
        if (self.value(key, true) == null) return 0;
        return self.optUint(key, T) orelse 0;
    }

    fn flag(self: *Args, key: []const u8) bool {
        const v = self.value(key, false) orelse return false;
        if (v != .bool) {
            self.fault(key, "must be true or false");
            return false;
        }
        return v.bool;
    }

    fn optEnum(self: *Args, comptime E: type, key: []const u8) ?E {
        const s = self.optString(key) orelse return null;
        return std.meta.stringToEnum(E, s) orelse {
            self.fault(key, "isn't a known value");
            return null;
        };
    }

    fn enumOf(self: *Args, comptime E: type, key: []const u8) E {
        if (self.value(key, true) == null) return @enumFromInt(0);
        return self.optEnum(E, key) orelse @enumFromInt(0);
    }

    /// An object of string values, as the fields of a gh api call, in the order given.
    pub fn fields(self: *Args, key: []const u8) []const gh.Field {
        const v = self.value(key, false) orelse return &.{};
        if (v != .object) {
            self.fault(key, "must be an object of strings");
            return &.{};
        }
        const out = self.arena.alloc(gh.Field, v.object.count()) catch {
            self.bad = out_of_memory_text;
            return &.{};
        };
        for (v.object.keys(), v.object.values(), out) |k, item, *o| {
            if (item != .string) {
                self.fault(key, "must be an object of strings");
                return &.{};
            }
            o.* = .{ .key = k, .value = item.string };
        }
        return out;
    }

    pub fn strings(self: *Args, key: []const u8) []const []const u8 {
        const v = self.value(key, false) orelse return &.{};
        if (v != .array) {
            self.fault(key, "must be a list of strings");
            return &.{};
        }
        const out = self.arena.alloc([]const u8, v.array.items.len) catch {
            self.bad = out_of_memory_text;
            return &.{};
        };
        for (v.array.items, out) |item, *o| {
            if (item != .string) {
                self.fault(key, "must be a list of strings");
                return &.{};
            }
            o.* = item.string;
        }
        return out;
    }

    /// billing, refused while the module is off.
    fn billing(self: *Args) ?model.Billing {
        const b = self.optEnum(model.Billing, "billing") orelse return null;
        if (!self.api_billing and self.bad == null) self.bad = billing_off_text;
        return b;
    }

    pub fn check(self: *Args) ?ops.Outcome {
        return if (self.bad) |m| .{ .refused = m } else null;
    }
};

// ---- tools -------------------------------------------------------------------------

/// Every tool's name, in table order.
pub const tool_names: []const []const u8 = blk: {
    var names: [tools.len][]const u8 = undefined;
    for (tools, 0..) |t, i| names[i] = t.name;
    const final = names;
    break :blk &final;
};

const tools = [_]Tool{
    .{ .name = "pleroma_whoami", .who = every, .description = "Say who you are in Pleroma: your name, role, goal and state.", .schema = "{\"type\":\"object\",\"properties\":{}}", .run = runWhoami },
    .{ .name = "pleroma_send", .who = both, .description = "Send a message to another agent. A Familiar can address only its own Archon: 'archon', or the Archon's name. An Archon can address its own Familiars by slug, and other Archons by name. Mail never reaches the user: an Archon reaches the user with pleroma_ask.", .schema = 
    \\{"type":"object","properties":{"to":{"type":"string","description":"Who gets the message."},"text":{"type":"string"},"reply_to":{"type":"integer","description":"The mail number this answers."}},"required":["to","text"]}
    , .run = runSend },
    .{ .name = "pleroma_reply", .who = both, .description = "Answer a message you received, by its mail number.", .schema = 
    \\{"type":"object","properties":{"mail":{"type":"integer","description":"The mail number you are answering."},"text":{"type":"string"}},"required":["mail","text"]}
    , .run = runReply },
    .{ .name = "pleroma_inbox", .who = both, .description = "Read your unread messages.", .schema = 
    \\{"type":"object","properties":{"peek":{"type":"boolean","description":"Read without marking the messages read."}}}
    , .run = runInbox },
    .{ .name = "pleroma_state", .who = both, .description = "Declare your own state.", .schema = 
    \\{"type":"object","properties":{"state":{"type":"string","enum":["working","waiting","idle","blocked"]}},"required":["state"]}
    , .run = runState },
    .{ .name = "pleroma_codex_add", .who = every, .description = "Record a note, decision, result, checkpoint or file list in your Codex. A Familiar's entries go in its Archon's Codex; an Aeon's are his own.", .schema = 
    \\{"type":"object","properties":{"kind":{"type":"string","enum":["note","decision","result","checkpoint","files"]},"text":{"type":"string"}},"required":["kind","text"]}
    , .run = runCodexAdd },
    .{ .name = "pleroma_codex_show", .who = every, .description = "Show the latest entries of your Codex. A Familiar sees its Archon's Codex; an Aeon sees his own.", .schema = 
    \\{"type":"object","properties":{"last":{"type":"integer","description":"How many entries; 20 by default."}}}
    , .run = runCodexShow },
    .{ .name = "pleroma_oracle", .who = both, .description = "Consult the oracle on your Archon's Kamea. cast reads its Attractor and Void as two strategies (or two of your options); lot picks one of your options fairly; seed gives a 32-byte seed and a balanced matrix.", .schema = 
    \\{"type":"object","properties":{"mode":{"type":"string","enum":["cast","lot","seed"]},"options":{"type":"array","items":{"type":"string"},"description":"For cast, what the values read; for lot, 2 or more to pick from."},"question":{"type":"string","description":"What you are asking, for the Codex."}},"required":["mode"]}
    , .run = runOracle },
    .{ .name = "pleroma_ask", .who = .{ .archon = true }, .description = "Ask the user a question. End your turn right after.", .schema = 
    \\{"type":"object","properties":{"text":{"type":"string"},"choices":{"type":"array","items":{"type":"string"}}},"required":["text"]}
    , .run = runAsk },
    .{ .name = "pleroma_spawn", .who = .{ .archon = true }, .description = "Spawn a Familiar to work for you.", .schema = 
    \\{"type":"object","properties":{"slug":{"type":"string"},"agent":{"type":"string","description":"claude, or any configured harness (e.g. proteus, agy, copilot — see pleroma harness list). Omit to use the configured default Familiar harness."},"model":{"type":"string"},"effort":{"type":"string","enum":["low","medium","high","xhigh","max"]},"worktree":{"type":"boolean"},"cwd":{"type":"string"},"brief_file":{"type":"string"},"verify":{"type":"string","description":"A shell command Pleroma runs in the Familiar's folder when it calls pleroma_done, such as zig build test."},"verify_timeout_s":{"type":"integer","description":"Seconds before verify is stopped: 600 by default, at most 3600."},"review":{"type":"boolean","description":"Have Horos, the Verifier, review the work after verify passes (or at once, with no verify). The folder must be a git work tree with a commit: give the Familiar a git worktree of its own."}},"required":["slug"]}
    , .run = runSpawn, .api_schema = 
    \\{"type":"object","properties":{"slug":{"type":"string"},"agent":{"type":"string","description":"claude, or any configured harness (e.g. proteus, agy, copilot — see pleroma harness list). Omit to use the configured default Familiar harness."},"model":{"type":"string"},"effort":{"type":"string","enum":["low","medium","high","xhigh","max"]},"worktree":{"type":"boolean"},"cwd":{"type":"string"},"brief_file":{"type":"string"},"verify":{"type":"string","description":"A shell command Pleroma runs in the Familiar's folder when it calls pleroma_done, such as zig build test."},"verify_timeout_s":{"type":"integer","description":"Seconds before verify is stopped: 600 by default, at most 3600."},"review":{"type":"boolean","description":"Have Horos, the Verifier, review the work after verify passes (or at once, with no verify). The folder must be a git work tree with a commit: give the Familiar a git worktree of its own."},"billing":{"type":"string","enum":["subscription","api"],"description":"Who pays for a Claude Familiar: the subscription (the default) or the user's API key. An API Familiar runs headless; Pleroma moves it to the subscription when the month's budget runs out."}},"required":["slug"]}
    },
    .{ .name = "pleroma_pause", .who = .{ .archon = true }, .description = "Ask one of your Familiars to pause.", .schema = 
    \\{"type":"object","properties":{"familiar":{"type":"string"}},"required":["familiar"]}
    , .run = runPause },
    .{ .name = "pleroma_resume", .who = .{ .archon = true }, .description = "Resume a paused Familiar.", .schema = 
    \\{"type":"object","properties":{"familiar":{"type":"string"},"fresh":{"type":"boolean","description":"Start a new conversation, after a failed resume."}},"required":["familiar"]}
    , .run = runResume, .api_schema = 
    \\{"type":"object","properties":{"familiar":{"type":"string"},"fresh":{"type":"boolean","description":"Start a new conversation, after a failed resume."},"billing":{"type":"string","enum":["subscription"],"description":"Resume a paused API Familiar on the subscription, for example when it is blocked on an action it isn't permitted to take."}},"required":["familiar"]}
    },
    .{ .name = "pleroma_done", .who = .{ .familiar = true }, .description = "Report your work finished. End your turn right after.", .schema = 
    \\{"type":"object","properties":{"summary":{"type":"string"}},"required":["summary"]}
    , .run = runDone },
    .{ .name = "pleroma_fail", .who = .{ .familiar = true }, .description = "Report that you cannot finish. End your turn right after.", .schema = 
    \\{"type":"object","properties":{"reason":{"type":"string"}},"required":["reason"]}
    , .run = runFail },
    .{ .name = "pleroma_verdict", .who = .{ .archon = true, .aeon = true }, .description = "Give your verdict on work held in review. An Archon decides on one of its Familiars: pass (it is done), fix (it goes back to work with your notes) or fail; Pleroma mails you when one needs your decision. Horos gives pass or fix on the review he was given, then ends his turn.", .schema = 
    \\{"type":"object","properties":{"verdict":{"type":"string","enum":["pass","fix","fail"]},"notes":{"type":"string","description":"What to change, for fix; optional for pass and fail."},"familiar":{"type":"string","description":"The Familiar's slug. An Archon names it; Horos may leave it out."}},"required":["verdict"]}
    , .run = runVerdict },
    .{ .name = "pleroma_merge", .who = .{ .archon = true }, .gated = true, .description = "Ask Pleroma to merge a pull request. Pleroma runs it after the user approves, when the conditions hold, and the result comes by mail. Don't merge any other way.", .schema = 
    \\{"type":"object","properties":{"repo":{"type":"string","description":"owner/name"},"pr":{"type":"integer"},"method":{"type":"string","enum":["merge","squash","rebase"]}},"required":["repo","pr","method"]}
    , .run = runMerge },
    .{ .name = "pleroma_comment", .who = .{ .archon = true }, .gated = true, .description = "Ask Pleroma to comment on a pull request or issue, or to reply to a review comment. The text is approved as written; the result comes by mail.", .schema = 
    \\{"type":"object","properties":{"repo":{"type":"string","description":"owner/name"},"number":{"type":"integer","description":"The pull request or issue number."},"body":{"type":"string"},"reply_to":{"type":"integer","description":"The id of the review comment this replies to."}},"required":["repo","number","body"]}
    , .run = runComment },
    .{ .name = "pleroma_review", .who = .{ .archon = true }, .gated = true, .description = "Ask Pleroma to submit a review on a pull request. The text is approved as written; the result comes by mail.", .schema = 
    \\{"type":"object","properties":{"repo":{"type":"string","description":"owner/name"},"pr":{"type":"integer"},"event":{"type":"string","enum":["comment","approve","request_changes"]},"body":{"type":"string"}},"required":["repo","pr","event","body"]}
    , .run = runReview },
    .{ .name = "pleroma_push", .who = .{ .archon = true }, .gated = true, .description = "Ask Pleroma to push a branch from a folder. Pushes your local branch <branch>'s current commit to <remote>/<branch> (Pleroma reads the commit when you ask). A force is only ever a lease on the commit you expect the remote to be at.", .schema = 
    \\{"type":"object","properties":{"cwd":{"type":"string","description":"The repo folder."},"branch":{"type":"string"},"remote":{"type":"string","description":"origin by default."},"lease":{"type":"string","description":"The commit the remote branch is expected to be at; makes the push a force-with-lease."}},"required":["cwd","branch"]}
    , .run = runPush },
    .{ .name = "pleroma_release", .who = .{ .archon = true }, .gated = true, .description = "Ask Pleroma to create a GitHub release. The notes are approved as written; the result comes by mail.", .schema = 
    \\{"type":"object","properties":{"repo":{"type":"string","description":"owner/name"},"tag":{"type":"string"},"target":{"type":"string","description":"The commit the tag points at."},"title":{"type":"string"},"notes":{"type":"string"},"draft":{"type":"boolean"},"prerelease":{"type":"boolean"}},"required":["repo","tag","target","title","notes"]}
    , .run = runRelease },
    .{ .name = "pleroma_tag", .who = .{ .archon = true }, .gated = true, .description = "Ask Pleroma to push a tag from a folder.", .schema = 
    \\{"type":"object","properties":{"cwd":{"type":"string","description":"The repo folder."},"tag":{"type":"string"},"remote":{"type":"string","description":"origin by default."}},"required":["cwd","tag"]}
    , .run = runTag },
    .{ .name = "pleroma_api", .who = .{ .archon = true }, .gated = true, .description = "Ask Pleroma to make any other GitHub write call: resolving a review thread, requesting reviewers, labels, editing or deleting a release. To run, re-run or cancel a workflow, or close a pull request or update its branch, use pleroma_gh. The user sees the method, path and fields.", .schema = 
    \\{"type":"object","properties":{"repo":{"type":"string","description":"owner/name; a repos/<owner>/<name>/... path decides it."},"method":{"type":"string","description":"POST, PATCH, PUT or DELETE."},"path":{"type":"string","description":"The API path, such as repos/acme/widgets/labels."},"fields":{"type":"object","additionalProperties":{"type":"string"},"description":"The call's fields."}},"required":["repo","method","path"]}
    , .run = runApi },
    .{ .name = "pleroma_gh", .who = .{ .archon = true }, .gated = true, .description = "Ask Pleroma to run gh workflow run, gh run cancel, gh run rerun, gh pr close or gh pr update-branch on a repo. args are the words after gh, without -R: Pleroma adds -R <repo>. The user sees the exact command; the result comes by mail.", .schema = 
    \\{"type":"object","properties":{"repo":{"type":"string","description":"owner/name"},"args":{"type":"array","items":{"type":"string"},"description":"The arguments after gh, such as [\"pr\",\"close\",\"12\",\"--delete-branch\"]; pr close and pr update-branch name the PR (a number or branch). No -R, --repo, URL or @file, and no option left waiting for its value at the end."}},"required":["repo","args"]}
    , .run = runGh },
    .{ .name = "pleroma_requests", .who = .{ .archon = true }, .gated = true, .description = "List your GitHub requests and where each stands.", .schema = "{\"type\":\"object\",\"properties\":{}}", .run = runRequests },
    .{ .name = "pleroma_withdraw", .who = .{ .archon = true }, .gated = true, .description = "Withdraw a request that is still pending or waiting.", .schema = 
    \\{"type":"object","properties":{"request":{"type":"integer","description":"The request number."}},"required":["request"]}
    , .run = runWithdraw },
};

fn runWhoami(c: *const Client, arena: Allocator, a: *Args) anyerror!ops.Outcome {
    _ = a;
    return ops.whoami(c, arena);
}

fn runSend(c: *const Client, arena: Allocator, a: *Args) anyerror!ops.Outcome {
    const to = a.string("to");
    const text = a.string("text");
    const reply_to = a.optUint("reply_to", u64);
    if (a.check()) |o| return o;
    return ops.send(c, arena, to, text, reply_to);
}

fn runReply(c: *const Client, arena: Allocator, a: *Args) anyerror!ops.Outcome {
    const mail = a.uint("mail", u64);
    const text = a.string("text");
    if (a.check()) |o| return o;
    return ops.reply(c, arena, mail, text);
}

fn runInbox(c: *const Client, arena: Allocator, a: *Args) anyerror!ops.Outcome {
    const peek = a.flag("peek");
    if (a.check()) |o| return o;
    return ops.inbox(c, arena, peek);
}

fn runState(c: *const Client, arena: Allocator, a: *Args) anyerror!ops.Outcome {
    const state = a.enumOf(model.AgentState, "state");
    if (a.check()) |o| return o;
    return ops.setState(c, arena, state);
}

fn runCodexAdd(c: *const Client, arena: Allocator, a: *Args) anyerror!ops.Outcome {
    const kind = a.enumOf(model.CodexKind, "kind");
    if (!kind.agentWritable()) a.fault("kind", "must be note, decision, result, checkpoint or files");
    const text = a.string("text");
    if (a.check()) |o| return o;
    return ops.codexAdd(c, arena, kind, text);
}

fn runCodexShow(c: *const Client, arena: Allocator, a: *Args) anyerror!ops.Outcome {
    const last = a.optUint("last", u32);
    if (a.check()) |o| return o;
    return ops.codexShow(c, arena, last);
}

fn runOracle(c: *const Client, arena: Allocator, a: *Args) anyerror!ops.Outcome {
    const mode = a.enumOf(model.OracleMode, "mode");
    const options = a.strings("options");
    const question = a.optString("question");
    if (a.check()) |o| return o;
    return ops.oracle(c, arena, mode, options, question);
}

fn runAsk(c: *const Client, arena: Allocator, a: *Args) anyerror!ops.Outcome {
    const text = a.string("text");
    const choices = a.strings("choices");
    if (a.check()) |o| return o;
    return ops.ask(c, arena, text, choices);
}

fn defaultFamiliarFromConfig(arena: Allocator) []const u8 {
    const env = rt.env();
    const data_dir = paths.dataDir(arena, env) catch return config.resolveDefaultFamiliar(env, .{});
    const cfg = config.loadBestEffort(arena, rt.io(), data_dir);
    return config.resolveDefaultFamiliar(env, cfg);
}

fn runSpawn(c: *const Client, arena: Allocator, a: *Args) anyerror!ops.Outcome {
    const agent_raw = a.optString("agent") orelse defaultFamiliarFromConfig(arena);
    var kind: model.AgentKind = .claude;
    var harness: ?[]const u8 = null;
    if (a.bad == null) {
        if (std.mem.eql(u8, agent_raw, "claude")) {
            kind = .claude;
        } else if (std.mem.eql(u8, agent_raw, "custom")) {
            kind = .custom;
            harness = a.optString("harness");
            if (harness == null) a.fault("harness", "is required when agent is 'custom'");
        } else if (agent_raw.len == 0) {
            a.fault("agent", "must not be empty");
        } else {
            kind = .custom;
            harness = agent_raw;
        }
    }
    const spawn_args: ops.SpawnArgs = .{
        .slug = a.string("slug"),
        .agent = kind,
        .harness = harness,
        .model = a.optString("model"),
        .effort = a.optEnum(model.Effort, "effort"),
        .worktree = a.flag("worktree"),
        .cwd = a.optString("cwd"),
        .brief_file = a.optString("brief_file"),
        .verify = a.optString("verify"),
        .verify_timeout_s = a.optUint("verify_timeout_s", u32),
        .review = a.flag("review"),
        .billing = a.billing() orelse .subscription,
    };
    if (a.check()) |o| return o;
    return ops.spawn(c, arena, spawn_args);
}

fn runPause(c: *const Client, arena: Allocator, a: *Args) anyerror!ops.Outcome {
    const familiar = a.string("familiar");
    if (a.check()) |o| return o;
    return ops.pause(c, arena, familiar);
}

fn runResume(c: *const Client, arena: Allocator, a: *Args) anyerror!ops.Outcome {
    const familiar = a.string("familiar");
    const fresh = a.flag("fresh");
    const billing = a.billing();
    if (a.check()) |o| return o;
    return ops.resumeFamiliar(c, arena, familiar, fresh, billing);
}

fn runDone(c: *const Client, arena: Allocator, a: *Args) anyerror!ops.Outcome {
    const summary = a.string("summary");
    if (a.check()) |o| return o;
    return ops.done(c, arena, summary);
}

fn runFail(c: *const Client, arena: Allocator, a: *Args) anyerror!ops.Outcome {
    const reason = a.string("reason");
    if (a.check()) |o| return o;
    return ops.fail(c, arena, reason);
}

fn runVerdict(c: *const Client, arena: Allocator, a: *Args) anyerror!ops.Outcome {
    const verdict = a.enumOf(model.Verdict, "verdict");
    const familiar = a.optString("familiar");
    const notes = a.optString("notes");
    if (a.check()) |o| return o;
    return ops.verdict(c, arena, .{ .verdict = verdict, .familiar = familiar, .notes = notes });
}

fn runMerge(c: *const Client, arena: Allocator, a: *Args) anyerror!ops.Outcome {
    const repo = a.string("repo");
    const pr = a.uint("pr", u64);
    const method = a.enumOf(gh.Method, "method");
    if (a.check()) |o| return o;
    return ops.request(c, arena, .{ .merge = .{ .repo = repo, .pr = pr, .method = method } });
}

fn runComment(c: *const Client, arena: Allocator, a: *Args) anyerror!ops.Outcome {
    const repo = a.string("repo");
    const number = a.uint("number", u64);
    const body = a.string("body");
    const reply_to = a.optUint("reply_to", u64);
    if (a.check()) |o| return o;
    return ops.request(c, arena, .{ .comment = .{ .repo = repo, .number = number, .body = body, .reply_to = reply_to } });
}

fn runReview(c: *const Client, arena: Allocator, a: *Args) anyerror!ops.Outcome {
    const repo = a.string("repo");
    const pr = a.uint("pr", u64);
    const event = a.enumOf(gh.ReviewEvent, "event");
    const body = a.string("body");
    if (a.check()) |o| return o;
    return ops.request(c, arena, .{ .review = .{ .repo = repo, .pr = pr, .event = event, .body = body } });
}

fn runPush(c: *const Client, arena: Allocator, a: *Args) anyerror!ops.Outcome {
    const cwd = a.string("cwd");
    const branch = a.string("branch");
    const remote = a.optString("remote") orelse "origin";
    const lease = a.optString("lease");
    if (a.check()) |o| return o;
    return ops.request(c, arena, .{ .push = .{ .cwd = cwd, .remote = remote, .branch = branch, .lease = lease } });
}

fn runRelease(c: *const Client, arena: Allocator, a: *Args) anyerror!ops.Outcome {
    const repo = a.string("repo");
    const tag = a.string("tag");
    const target = a.string("target");
    const title = a.string("title");
    const notes = a.string("notes");
    const draft = a.flag("draft");
    const prerelease = a.flag("prerelease");
    if (a.check()) |o| return o;
    return ops.request(c, arena, .{ .release = .{ .repo = repo, .tag = tag, .target = target, .title = title, .notes = notes, .draft = draft, .prerelease = prerelease } });
}

fn runTag(c: *const Client, arena: Allocator, a: *Args) anyerror!ops.Outcome {
    const cwd = a.string("cwd");
    const tag = a.string("tag");
    const remote = a.optString("remote") orelse "origin";
    if (a.check()) |o| return o;
    return ops.request(c, arena, .{ .tag = .{ .cwd = cwd, .remote = remote, .tag = tag } });
}

fn runApi(c: *const Client, arena: Allocator, a: *Args) anyerror!ops.Outcome {
    const repo = a.string("repo");
    const method = a.string("method");
    const path = a.string("path");
    const fields = a.fields("fields");
    if (a.check()) |o| return o;
    return ops.request(c, arena, .{ .api = .{ .repo = repo, .method = method, .path = path, .fields = fields } });
}

fn runGh(c: *const Client, arena: Allocator, a: *Args) anyerror!ops.Outcome {
    const repo = a.string("repo");
    // strings reads a missing list as empty; here the list is required.
    const args = if (a.value("args", true) != null) a.strings("args") else &.{};
    if (a.check()) |o| return o;
    return ops.request(c, arena, .{ .gh = .{ .repo = repo, .args = args } });
}

fn runRequests(c: *const Client, arena: Allocator, a: *Args) anyerror!ops.Outcome {
    _ = a;
    return ops.requests(c, arena, false);
}

fn runWithdraw(c: *const Client, arena: Allocator, a: *Args) anyerror!ops.Outcome {
    const request = a.uint("request", u64);
    if (a.check()) |o| return o;
    return ops.withdraw(c, arena, request);
}

fn handleAbraxas(ctx: ?*anyopaque, arena: Allocator, call: mcp.ToolCall) anyerror!mcp.ToolResult {
    const state: *State = @ptrCast(@alignCast(ctx.?));
    const client = Client.fromAbraxas(arena, rt.io(), rt.env(), state.data_override) catch |err| switch (err) {
        error.MissingToken => return finish(state, call.name, "refused", .{ .text = "Abraxas is not enabled. Run 'pleroma abraxas enable' (or set PLEROMA_ABRAXAS_TOKEN).", .is_error = true }),
        else => return finish(state, call.name, "unreachable", .{ .text = unreachable_text, .is_error = true }),
    };

    var args: Args = .{ .arena = arena, .obj = call.arguments.object };
    const outcome = runAbraxasTool(&client, arena, call.name, &args) catch |err| {
        if (err == error.OutOfMemory) return err;
        _ = finish(state, call.name, "error", .{ .text = "" });
        return err;
    };
    return switch (outcome) {
        .ok => |text| finish(state, call.name, "ok", .{ .text = text }),
        .refused => |msg| finish(state, call.name, "refused", .{ .text = msg, .is_error = true }),
        .unreachable_server => finish(state, call.name, "unreachable", .{ .text = unreachable_text, .is_error = true }),
    };
}

fn runAbraxasTool(c: *const Client, arena: Allocator, name: []const u8, a: *Args) anyerror!ops.Outcome {
    if (std.mem.eql(u8, name, "pleroma_whoami")) return ops.whoami(c, arena);
    if (std.mem.eql(u8, name, "pleroma_status")) return ops.rawGet(c, arena, "/v1/state");
    if (std.mem.eql(u8, name, "pleroma_asks")) return ops.rawGet(c, arena, "/v1/asks");
    if (std.mem.eql(u8, name, "pleroma_approvals")) return ops.rawGet(c, arena, "/v1/approvals");
    if (std.mem.eql(u8, name, "pleroma_codex_show")) {
        const archon = a.string("archon");
        const last = a.optUint("last", u32);
        if (a.check()) |o| return o;
        return ops.codexShowFor(c, arena, archon, last);
    }
    if (std.mem.eql(u8, name, "pleroma_inbox")) {
        const peek = a.flag("peek");
        if (a.check()) |o| return o;
        return ops.inbox(c, arena, peek);
    }
    if (std.mem.eql(u8, name, "pleroma_send")) {
        const to = a.string("to");
        const text = a.string("text");
        const wake = a.flag("wake");
        const reply_to = a.optUint("reply_to", u64);
        if (a.check()) |o| return o;
        return ops.sendWithWake(c, arena, to, text, reply_to, wake);
    }
    if (std.mem.eql(u8, name, "pleroma_reply")) {
        const mail = a.uint("mail", u64);
        const text = a.string("text");
        if (a.check()) |o| return o;
        return ops.reply(c, arena, mail, text);
    }
    if (std.mem.eql(u8, name, "pleroma_summon")) {
        const name_opt = a.optString("name");
        const goal = a.string("goal");
        const cwd = a.string("cwd");
        const agent = a.optString("agent");
        if (a.check()) |o| return o;
        return ops.summon(c, arena, name_opt, goal, cwd, agent);
    }
    if (std.mem.eql(u8, name, "pleroma_wake")) {
        const target = a.string("target");
        const fresh = a.flag("fresh");
        if (a.check()) |o| return o;
        return ops.wakeTarget(c, arena, target, fresh);
    }
    if (std.mem.eql(u8, name, "pleroma_sleep")) {
        const target = a.optString("target");
        if (a.check()) |o| return o;
        return ops.sleepTarget(c, arena, target);
    }
    if (std.mem.eql(u8, name, "pleroma_pause")) {
        const familiar = a.string("familiar");
        if (a.check()) |o| return o;
        return ops.pause(c, arena, familiar);
    }
    if (std.mem.eql(u8, name, "pleroma_resume")) {
        const familiar = a.string("familiar");
        const fresh = a.flag("fresh");
        const sub = a.flag("subscription");
        if (a.check()) |o| return o;
        return ops.resumeFamiliar(c, arena, familiar, fresh, if (sub) .subscription else null);
    }
    return .{ .refused = "Unknown tool." };
}

fn nonEmpty(env: *const std.process.Environ.Map, key: []const u8) ?[]const u8 {
    const v = env.get(key) orelse return null;
    return if (v.len == 0) null else v;
}
