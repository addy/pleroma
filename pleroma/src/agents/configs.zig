//! Generators for the files that wire Claude Code and custom harnesses to Pleroma:
//! Claude's settings and MCP config, plus inline MCP JSON for custom harnesses. All JSON
//! is built with std.json.Stringify so a path with a backslash is escaped correctly. No
//! file carries a token: identity reaches the agent through its environment.

const std = @import("std");
const builtin = @import("builtin");
const model = @import("../core/model.zig");

const Allocator = std.mem.Allocator;
const Stringify = std.json.Stringify;

pub const server_name = "pleroma";

pub const Shell = enum { bash, cmd };

/// "\"<exe>\" <args joined by spaces>"; bash gets forward slashes. error.UnsafePath when exe
/// is empty or has a double quote, '%', '$', a backtick, a byte below 0x20, or 0x7f.
pub fn hookCommand(arena: Allocator, shell: Shell, exe: []const u8, args: []const []const u8) error{ UnsafePath, OutOfMemory }![]const u8 {
    if (exe.len == 0) return error.UnsafePath;
    for (exe) |c| switch (c) {
        '"', '%', '$', '`', 0x7f => return error.UnsafePath,
        else => if (c < 0x20) return error.UnsafePath,
    };
    var out: std.ArrayList(u8) = .empty;
    try out.append(arena, '"');
    for (exe) |c| try out.append(arena, if (shell == .bash and c == '\\') '/' else c);
    try out.append(arena, '"');
    for (args) |a| {
        try out.append(arena, ' ');
        try out.appendSlice(arena, a);
    }
    return out.items;
}

const Json = struct {
    aw: std.Io.Writer.Allocating,
    s: Stringify,

    fn init(arena: Allocator, self: *Json) void {
        self.aw = .init(arena);
        self.s = .{ .writer = &self.aw.writer, .options = .{} };
    }

    fn done(self: *Json) []const u8 {
        return self.aw.written();
    }
};

fn field(s: *Stringify, name: []const u8, value: []const u8) !void {
    try s.objectField(name);
    try s.write(value);
}

/// One hook command. block makes Claude Code block the tool call when the command fails or times
/// out (its "onFailure"; spike S2: Claude Code 2.1.332 takes exactly "continue" or "block", and any
/// other value drops the whole settings file).
const Handler = struct { cmd: []const u8, timeout: ?u32 = null, block: bool = false };

/// {"type":"command","command":<cmd>[,"timeout":t][,"onFailure":"block"]}
fn handler(s: *Stringify, h: Handler) !void {
    try s.beginObject();
    try field(s, "type", "command");
    try field(s, "command", h.cmd);
    if (h.timeout) |t| {
        try s.objectField("timeout");
        try s.write(t);
    }
    if (h.block) try field(s, "onFailure", "block");
    try s.endObject();
}

/// {["matcher":m,]"hooks":[handler]}
fn claudeEntry(s: *Stringify, matcher: ?[]const u8, h: Handler) !void {
    try s.beginObject();
    if (matcher) |m| try field(s, "matcher", m);
    try s.objectField("hooks");
    try s.beginArray();
    try handler(s, h);
    try s.endArray();
    try s.endObject();
}

/// "Event":[{["matcher":m,]"hooks":[handler]}]
fn claudeEvent(s: *Stringify, event: []const u8, matcher: ?[]const u8, cmd: []const u8) !void {
    try s.objectField(event);
    try s.beginArray();
    try claudeEntry(s, matcher, .{ .cmd = cmd });
    try s.endArray();
}

fn claudeCmd(arena: Allocator, exe: []const u8, event: []const u8) ![]const u8 {
    return hookCommand(arena, .bash, exe, &.{ "hook", "claude", event });
}

/// The approvals gate a settings file carries while approvals is on: its permissions.deny list
/// (static_deny, gateFileRules, then config's deny_tools) and a Bash hook that fails closed.
pub const Gate = struct { deny: []const []const u8 };

/// The gated Bash hook's bound in seconds. Its git calls take 3 s each at most; past this,
/// Claude Code blocks the command.
const gate_timeout_s = 15;

/// The deny rules every gated settings file starts with (spec section 3). They catch only the
/// plain forms (spike S1: not `bash -c`, not `gh -R x pr merge`), so they are the backstop; the
/// Bash hook is the gate. A --force-with-lease push isn't here: it is free to a branch that
/// isn't protected, so the hook judges it. PowerShell is denied whole: neither the rules nor
/// the hook read its commands, so a gated agent runs shell commands through Bash only. So are
/// Monitor and REPL, which run shell commands the Bash hook never sees (final review I3).
pub const static_deny = [_][]const u8{
    "Bash(gh pr merge *)",
    "Bash(gh pr comment *)",
    "Bash(gh pr review *)",
    "Bash(gh issue comment *)",
    "Bash(gh release create *)",
    "Bash(gh release edit *)",
    "Bash(gh release delete *)",
    "Bash(gh release upload *)",
    "Bash(gh workflow run *)",
    "Bash(gh run cancel *)",
    "Bash(gh run rerun *)",
    "Bash(gh pr close *)",
    "Bash(gh pr update-branch *)",
    "Bash(git push --force *)",
    "Bash(git push -f *)",
    "Bash(git push --mirror *)",
    "Bash(pleroma approvals *)",
    "Bash(pleroma approve *)",
    "Bash(pleroma deny *)",
    "Bash(pleroma revoke *)",
    "Bash(pleroma answer *)",
    "PowerShell",
    "Monitor",
    "REPL",
};

/// The gate's files under the data folder, which Claude's file tools may neither read nor change
/// (final review I4): the rules, the switch, the server's file with its admin token, and the
/// agents' settings and roles.
const gate_files = [_][]const u8{ "config.json", "approvals.on", "server.json", "adapters/**" };

/// A Read and an Edit deny rule for each of gate_files under data. Claude Code matches an Edit rule
/// for every tool that writes a file (a Write, MultiEdit or NotebookEdit rule with a path matches
/// nothing), and a Read rule for Read, Grep and Glob. The path is in its absolute form: //<path> on
/// POSIX, and //c/<path> for C:\<path>, since on Windows it matches paths in POSIX form.
/// error.UnsafePath when data isn't an absolute POSIX or drive path, has a . or .. folder, or holds
/// a character a gitignore pattern reads as syntax (* ? [ ] { } !, a backslash on POSIX), a quote
/// or a control byte: better no settings than settings without these rules.
pub fn gateFileRules(arena: Allocator, data: []const u8) error{ UnsafePath, OutOfMemory }![]const []const u8 {
    const base = try rulePath(arena, data);
    var out: std.ArrayList([]const u8) = .empty;
    for (gate_files) |name| {
        for ([_][]const u8{ "Read", "Edit" }) |tool| {
            try out.append(arena, try std.fmt.allocPrint(arena, "{s}({s}/{s})", .{ tool, base, name }));
        }
    }
    return out.items;
}

/// data in a rule's absolute form (see gateFileRules), with no '/' at the end.
fn rulePath(arena: Allocator, data: []const u8) error{ UnsafePath, OutOfMemory }![]const u8 {
    const drive = data.len >= 3 and std.ascii.isAlphabetic(data[0]) and data[1] == ':' and (data[2] == '\\' or data[2] == '/');
    // A share (//server or \\server) has no form here.
    if (!drive and (data.len == 0 or data[0] != '/' or (data.len > 1 and data[1] == '/'))) return error.UnsafePath;
    var out: std.ArrayList(u8) = .empty;
    try out.append(arena, '/');
    if (drive) try out.appendSlice(arena, &.{ '/', std.ascii.toLower(data[0]) });
    var parts = std.mem.tokenizeAny(u8, if (drive) data[2..] else data, if (drive) "/\\" else "/");
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return error.UnsafePath;
        for (part) |c| switch (c) {
            '*', '?', '[', ']', '{', '}', '!', '\\', '"', 0x7f => return error.UnsafePath,
            else => if (c < 0x20) return error.UnsafePath,
        };
        try out.append(arena, '/');
        try out.appendSlice(arena, part);
    }
    return out.items;
}

/// Whether a deny_tools entry is a name Claude Code reads as one whole rule: an MCP server or
/// tool (mcp__<server>[__<tool>], where only the tool may hold '*'), or a built-in tool's bare
/// name. Anything else (a parenthesised specifier, a quote, a space) is kept out of the
/// settings: a rule Claude Code can't read may cost the whole file, hooks included (spike S2
/// saw that for a bad onFailure).
pub fn denyToolName(name: []const u8) bool {
    const prefix = "mcp__";
    if (!std.mem.startsWith(u8, name, prefix)) {
        if (name.len == 0) return false;
        for (name) |c| if (!std.ascii.isAlphabetic(c)) return false;
        return true;
    }
    const rest = name[prefix.len..];
    for (rest) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '*')) return false;
    // The server is one or more characters without '*' (it may hold "__"); a '*' needs a
    // "__" before it that starts the tool.
    const star = std.mem.findScalar(u8, rest, '*') orelse return rest.len > 0;
    if (star == 0) return false;
    return std.mem.find(u8, rest[1..star], "__") != null;
}

/// Claude Code runs apiKeyHelper under cmd on Windows, so the path keeps its backslashes there;
/// elsewhere /bin/sh reads the bash form (Ruling 27).
const helper_shell: Shell = if (builtin.os.tag == .windows) .cmd else .bash;

/// shared goes in permissions.additionalDirectories, not on the command line as --add-dir: Claude
/// Code 2.1.332 asks to trust an --add-dir folder outside a trusted one at every launch and resume,
/// and remembers the answer for that session only. The settings entry grants the same access
/// without the prompt.
pub fn claudeSettings(arena: Allocator, role: model.Role, exe: []const u8, shared: []const u8) ![]const u8 {
    return claudeSettingsWith(arena, role, exe, shared, &.{}, null);
}

/// claudeSettings with more folders after shared in additionalDirectories: Horos's review settings
/// list the author's folder there, to read only (he keeps his allow list and disallowed tools).
/// A gate adds its deny rules and the Bash hook; a null gate gives the ungated bytes.
pub fn claudeSettingsWith(arena: Allocator, role: model.Role, exe: []const u8, shared: []const u8, extra_dirs: []const []const u8, gate: ?Gate) ![]const u8 {
    return claudeSettingsFull(arena, role, exe, shared, extra_dirs, gate, null);
}

/// An API Familiar's settings: the Familiar's, then "apiKeyHelper", which runs `pleroma api-key`.
/// The key itself is never in this file: Claude Code reads it from the helper's stdout.
pub fn claudeApiSettings(arena: Allocator, exe: []const u8, shared: []const u8, gate: ?Gate) ![]const u8 {
    return claudeSettingsFull(arena, .familiar, exe, shared, &.{}, gate, try hookCommand(arena, helper_shell, exe, &.{"api-key"}));
}

/// claudeSettingsWith, with "apiKeyHelper" last when key_helper is given.
fn claudeSettingsFull(arena: Allocator, role: model.Role, exe: []const u8, shared: []const u8, extra_dirs: []const []const u8, gate: ?Gate, key_helper: ?[]const u8) ![]const u8 {
    var j: Json = undefined;
    Json.init(arena, &j);
    const s = &j.s;
    try s.beginObject();
    try s.objectField("hooks");
    try s.beginObject();
    const pre_tool = try claudeCmd(arena, exe, "pre-tool");
    if (gate == null) {
        try claudeEvent(s, "PreToolUse", "AskUserQuestion", pre_tool);
    } else {
        // The approvals gate: every Bash command goes past the hook, which classifies it in its own
        // process. A hook that crashes or times out blocks the command too.
        try s.objectField("PreToolUse");
        try s.beginArray();
        try claudeEntry(s, "AskUserQuestion", .{ .cmd = pre_tool });
        try claudeEntry(s, "Bash", .{ .cmd = try hookCommand(arena, .bash, exe, &.{ "hook", "claude", "pre-tool", "--gated" }), .timeout = gate_timeout_s, .block = true });
        try s.endArray();
    }
    try claudeEvent(s, "PostToolUse", null, try claudeCmd(arena, exe, "post-tool"));
    try claudeEvent(s, "Stop", null, try claudeCmd(arena, exe, "stop"));
    // Core learns an Archon's typed prompt, and that Horos's launch took his review.
    if (role == .archon or role == .aeon) try claudeEvent(s, "UserPromptSubmit", null, try claudeCmd(arena, exe, "prompt"));
    try s.endObject();
    try s.objectField("permissions");
    try s.beginObject();
    try s.objectField("allow");
    try s.beginArray();
    // An Aeon's allow list is the MCP tools alone. Under dontAsk, Read, Grep and Glob (his only
    // other tools, recipe.aeon_tools) work in his working folders, his home and additionalDirectories
    // below, and were denied outside them (a decoy in %TEMP%): A3b's probe SX showed it live.
    // A3a's unscoped "Read", "Grep" and "Glob" entries let him read any path (that decoy), so
    // they are gone.
    try s.write("mcp__" ++ server_name ++ "__*");
    try s.endArray();
    if (gate) |g| {
        try s.objectField("deny");
        try s.beginArray();
        for (g.deny) |rule| try s.write(rule);
        try s.endArray();
    }
    try s.objectField("additionalDirectories");
    try s.beginArray();
    try s.write(shared);
    for (extra_dirs) |dir| try s.write(dir);
    try s.endArray();
    try s.endObject();
    try field(s, "crossSessionInbound", "refuse");
    // P6: no grey suggestion in the input, since Pleroma types into these panes (live run 4).
    try s.objectField("promptSuggestionEnabled");
    try s.write(false);
    if (key_helper) |h| try field(s, "apiKeyHelper", h);
    try s.endObject();
    return j.done();
}

/// {"mcpServers":{"pleroma":{"command":exe,"args":["mcp"]}}}
pub fn claudeMcp(arena: Allocator, exe: []const u8) ![]const u8 {
    var j: Json = undefined;
    Json.init(arena, &j);
    const s = &j.s;
    try s.beginObject();
    try s.objectField("mcpServers");
    try s.beginObject();
    try s.objectField(server_name);
    try s.beginObject();
    try field(s, "command", exe);
    try s.objectField("args");
    try s.beginArray();
    try s.write("mcp");
    try s.endArray();
    try s.endObject();
    try s.endObject();
    try s.endObject();
    return j.done();
}

/// Converts a Windows drive path (`C:\a\b`) to Cosmopolitan Libc's POSIX form (`/C/a/b`)
/// so Proteus (an APE binary using `posix_spawnp`) spawns `pleroma mcp` cleanly on Windows.
/// Non-drive paths (POSIX `/usr/bin/pleroma` or bare names) are returned unchanged.
pub fn proteusExePath(arena: Allocator, exe: []const u8) ![]const u8 {
    if (exe.len >= 3 and std.ascii.isAlphabetic(exe[0]) and exe[1] == ':' and (exe[2] == '\\' or exe[2] == '/')) {
        var out = try arena.alloc(u8, exe.len);
        out[0] = '/';
        out[1] = std.ascii.toUpper(exe[0]);
        for (exe[2..], 2..) |c, i| {
            out[i] = if (c == '\\') '/' else c;
        }
        return out;
    }
    return exe;
}

/// {"mcpServers":{"pleroma":{"command":exe,"args":["mcp"],"expose":"direct"}}}
/// Proteus defaults MCP servers to "codemode" (hidden behind code_exec); "direct" surfaces
/// pleroma_* tools directly to the model with zero extra round-trips.
pub fn proteusMcp(arena: Allocator, exe: []const u8) ![]const u8 {
    const cmd = try proteusExePath(arena, exe);
    var j: Json = undefined;
    Json.init(arena, &j);
    const s = &j.s;
    try s.beginObject();
    try s.objectField("mcpServers");
    try s.beginObject();
    try s.objectField(server_name);
    try s.beginObject();
    try field(s, "command", cmd);
    try s.objectField("args");
    try s.beginArray();
    try s.write("mcp");
    try s.endArray();
    try field(s, "expose", "direct");
    try s.endObject();
    try s.endObject();
    try s.endObject();
    return j.done();
}

/// Session settings for an Archon or Familiar running on `agy --settings <file>`.
/// Auto-allows all `pleroma` MCP tools so the user never has to approve them one by one.
pub fn agyAgentSettings(arena: Allocator) ![]const u8 {
    var j: Json = undefined;
    Json.init(arena, &j);
    const s = &j.s;
    try s.beginObject();
    try s.objectField("permissions");
    try s.beginObject();
    try s.objectField("allow");
    try s.beginArray();
    try s.write("mcp(" ++ server_name ++ "/*)");
    try s.endArray();
    try s.endObject();
    try s.endObject();
    return j.done();
}

/// Read-only session settings for an Aeon (Horos) running on `agy --sandbox --settings <file>`.
/// Auto-allows `pleroma` MCP tools while denying writes, shell commands, unsandboxed execution,
/// and network fetches (reads inside his home and `--add-dir` folders stay allowed; spike A10-D).
pub fn agyAeonSettings(arena: Allocator) ![]const u8 {
    var j: Json = undefined;
    Json.init(arena, &j);
    const s = &j.s;
    try s.beginObject();
    try s.objectField("allowNonWorkspaceAccess");
    try s.write(false);
    try s.objectField("permissions");
    try s.beginObject();
    try s.objectField("allow");
    try s.beginArray();
    try s.write("mcp(" ++ server_name ++ "/*)");
    try s.endArray();
    try s.objectField("deny");
    try s.beginArray();
    for ([_][]const u8{ "write_file(*)", "command(*)", "unsandboxed(*)", "read_url(*)", "execute_url(*)" }) |rule| {
        try s.write(rule);
    }
    try s.endArray();
    try s.endObject();
    try s.endObject();
    return j.done();
}

/// Inline JSON for custom harnesses such as Copilot CLI (`--additional-mcp-config`):
/// `{"mcpServers":{"pleroma":{"type":"local","command":"...","args":["mcp"],"tools":["*"]}}}`
pub fn mcpInlineJson(arena: Allocator, exe: []const u8) ![]const u8 {
    var j: Json = undefined;
    Json.init(arena, &j);
    const s = &j.s;
    try s.beginObject();
    try s.objectField("mcpServers");
    try s.beginObject();
    try s.objectField(server_name);
    try s.beginObject();
    try field(s, "type", "local");
    try field(s, "command", exe);
    try s.objectField("args");
    try s.beginArray();
    try s.write("mcp");
    try s.endArray();
    try s.objectField("tools");
    try s.beginArray();
    try s.write("*");
    try s.endArray();
    try s.endObject();
    try s.endObject();
    try s.endObject();
    return j.done();
}
