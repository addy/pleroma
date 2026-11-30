//! Generators for the files that wire Claude Code and agy to Pleroma: Claude's
//! settings and MCP config, and agy's plugin. All JSON is built with
//! std.json.Stringify so a path with a backslash is escaped correctly. No file
//! carries a token: identity reaches the agent through its environment.

const std = @import("std");
const builtin = @import("builtin");
const model = @import("../core/model.zig");
const mcp = @import("../client/mcp.zig");

const Allocator = std.mem.Allocator;
const Stringify = std.json.Stringify;

pub const plugin_name = "pleroma";
pub const server_name = "pleroma";
pub const plugin_version = "0.1.0";
/// The one --settings element an agy Familiar gets (A6).
pub const agy_settings_arg = "{\"permissions\":{\"allow\":[\"mcp(pleroma_pleroma/*)\"]}}";

pub const Shell = enum { bash, cmd };
pub const agy_shell: Shell = if (builtin.os.tag == .windows) .cmd else .bash;
pub const File = struct { name: []const u8, bytes: []const u8 };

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

/// {"type":"command","command":<cmd>[,"timeout":30]}
fn handler(s: *Stringify, cmd: []const u8, timeout: ?u32) !void {
    try s.beginObject();
    try field(s, "type", "command");
    try field(s, "command", cmd);
    if (timeout) |t| {
        try s.objectField("timeout");
        try s.write(t);
    }
    try s.endObject();
}

/// "Event":[{["matcher":m,]"hooks":[handler]}]
fn claudeEvent(s: *Stringify, event: []const u8, matcher: ?[]const u8, cmd: []const u8) !void {
    try s.objectField(event);
    try s.beginArray();
    try s.beginObject();
    if (matcher) |m| try field(s, "matcher", m);
    try s.objectField("hooks");
    try s.beginArray();
    try handler(s, cmd, null);
    try s.endArray();
    try s.endObject();
    try s.endArray();
}

fn claudeCmd(arena: Allocator, exe: []const u8, event: []const u8) ![]const u8 {
    return hookCommand(arena, .bash, exe, &.{ "hook", "claude", event });
}

/// Claude Code runs apiKeyHelper under cmd on Windows, so the path keeps its backslashes there;
/// elsewhere /bin/sh reads the bash form (Ruling 27).
const helper_shell: Shell = if (builtin.os.tag == .windows) .cmd else .bash;

/// shared goes in permissions.additionalDirectories, not on the command line as --add-dir: Claude
/// Code 2.1.332 asks to trust an --add-dir folder outside a trusted one at every launch and resume,
/// and remembers the answer for that session only. The settings entry grants the same access
/// without the prompt.
pub fn claudeSettings(arena: Allocator, role: model.Role, exe: []const u8, shared: []const u8) ![]const u8 {
    return claudeSettingsWith(arena, role, exe, shared, &.{});
}

/// claudeSettings with more folders after shared in additionalDirectories: Horos's review settings
/// list the author's folder there, to read only (he keeps his allow list and disallowed tools).
pub fn claudeSettingsWith(arena: Allocator, role: model.Role, exe: []const u8, shared: []const u8, extra_dirs: []const []const u8) ![]const u8 {
    return claudeSettingsFull(arena, role, exe, shared, extra_dirs, null);
}

/// An API Familiar's settings: the Familiar's, then "apiKeyHelper", which runs `pleroma api-key`.
/// The key itself is never in this file: Claude Code reads it from the helper's stdout.
pub fn claudeApiSettings(arena: Allocator, exe: []const u8, shared: []const u8) ![]const u8 {
    return claudeSettingsFull(arena, .familiar, exe, shared, &.{}, try hookCommand(arena, helper_shell, exe, &.{"api-key"}));
}

/// claudeSettingsWith, with "apiKeyHelper" last when key_helper is given.
fn claudeSettingsFull(arena: Allocator, role: model.Role, exe: []const u8, shared: []const u8, extra_dirs: []const []const u8, key_helper: ?[]const u8) ![]const u8 {
    var j: Json = undefined;
    Json.init(arena, &j);
    const s = &j.s;
    try s.beginObject();
    try s.objectField("hooks");
    try s.beginObject();
    try claudeEvent(s, "PreToolUse", "AskUserQuestion", try claudeCmd(arena, exe, "pre-tool"));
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

/// {"mcpServers":{"pleroma":{"command":exe,"args":["mcp"][,"tools":{name:{"eager":true}}]}}}
fn mcpConfig(arena: Allocator, exe: []const u8, with_tools: bool) ![]const u8 {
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
    if (with_tools) {
        try s.objectField("tools");
        try s.beginObject();
        for (mcp.tool_names) |n| {
            try s.objectField(n);
            try s.beginObject();
            try s.objectField("eager");
            try s.write(true);
            try s.endObject();
        }
        try s.endObject();
    }
    try s.endObject();
    try s.endObject();
    try s.endObject();
    return j.done();
}

pub fn claudeMcp(arena: Allocator, exe: []const u8) ![]const u8 {
    return mcpConfig(arena, exe, false);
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

fn agyEvent(arena: Allocator, s: *Stringify, exe: []const u8, event: []const u8, wire: []const u8, nested: bool) !void {
    const cmd = try hookCommand(arena, agy_shell, exe, &.{ "hook", "agy", wire });
    try s.objectField(event);
    try s.beginArray();
    if (nested) {
        try s.beginObject();
        try field(s, "matcher", "*");
        try s.objectField("hooks");
        try s.beginArray();
        try handler(s, cmd, 30);
        try s.endArray();
        try s.endObject();
    } else try handler(s, cmd, 30);
    try s.endArray();
}

/// plugin.json, hooks.json, mcp_config.json, .gitignore, in that order.
pub fn agyPluginFiles(arena: Allocator, exe: []const u8) ![]const File {
    var pj: Json = undefined;
    Json.init(arena, &pj);
    try pj.s.beginObject();
    try field(&pj.s, "name", plugin_name);
    try field(&pj.s, "version", plugin_version);
    try pj.s.endObject();

    var hj: Json = undefined;
    Json.init(arena, &hj);
    const s = &hj.s;
    try s.beginObject();
    try s.objectField(plugin_name);
    try s.beginObject();
    try agyEvent(arena, s, exe, "SessionStart", "session-start", false);
    try agyEvent(arena, s, exe, "PreInvocation", "pre-invocation", false);
    try agyEvent(arena, s, exe, "PostInvocation", "post-invocation", false);
    try agyEvent(arena, s, exe, "Stop", "stop", false);
    try agyEvent(arena, s, exe, "PreToolUse", "pre-tool", true);
    try agyEvent(arena, s, exe, "PostToolUse", "post-tool", true);
    try s.endObject();
    try s.endObject();

    const files = try arena.alloc(File, 4);
    files[0] = .{ .name = "plugin.json", .bytes = pj.done() };
    files[1] = .{ .name = "hooks.json", .bytes = hj.done() };
    files[2] = .{ .name = "mcp_config.json", .bytes = try mcpConfig(arena, exe, true) };
    files[3] = .{ .name = ".gitignore", .bytes = "*\n" };
    return files;
}
