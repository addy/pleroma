const std = @import("std");
const model = @import("../core/model.zig");

const Allocator = std.mem.Allocator;

pub const max_source_bytes = 64 * 1024;
pub const no_brief = "Your Archon gave no brief you can read. Ask it for your task with pleroma_send, call pleroma_state with waiting, and end your turn.";
pub const empty_tail = "(nothing yet)";

const archon_note = "**Note:** Your earlier conversation couldn't be resumed. Read your Codex first: it has your decisions, what each Familiar was doing, and your last checkpoint.\n\n";
const familiar_note = "**Note:** You are continuing earlier work: your last conversation couldn't be resumed. Read your Codex first.\n\n";

const inline_role_note = "\n\n**Tools:** Call Pleroma through its MCP tools (`pleroma_*`) or via the `pleroma` CLI (`pleroma inbox`, `pleroma send`, `pleroma codex add`, `pleroma done`, etc.).\n\n";

/// A tail ends with its own newline; the placeholder gets one.
fn tailText(tail: []const u8) []const u8 {
    return if (tail.len == 0) empty_tail ++ "\n" else tail;
}

/// codex_tail: codex.renderTail's text; an empty one prints empty_tail.
pub fn archonBrief(arena: Allocator, name: []const u8, goal: []const u8, cwd: []const u8, codex_path: []const u8, codex_tail: []const u8, fresh: bool) ![]const u8 {
    return archonBriefWithRole(arena, name, goal, cwd, codex_path, codex_tail, fresh, null);
}

/// Like `archonBrief`, optionally embedding an inline role block for custom harnesses
/// that don't load `{role_file}` via a system-prompt flag.
pub fn archonBriefWithRole(arena: Allocator, name: []const u8, goal: []const u8, cwd: []const u8, codex_path: []const u8, codex_tail: []const u8, fresh: bool, inline_role: ?[]const u8) ![]const u8 {
    const role_block = if (inline_role) |r|
        (if (r.len > 0) try std.fmt.allocPrint(arena, "{s}{s}", .{ std.mem.trimEnd(u8, r, "\r\n"), inline_role_note }) else "")
    else
        "";
    return std.fmt.allocPrint(arena,
        \\# Brief: Archon {s}
        \\
        \\**Goal:** {s}
        \\
        \\**Working folder:** {s}
        \\
        \\**Your Codex:** {s}
        \\
        \\{s}{s}Plan the goal, spawn Familiars for substantial work, and ask the user with pleroma_ask when they must decide or when the goal is met. Only the user retires you.
        \\
        \\## Codex so far
        \\
        \\{s}
    , .{ name, goal, cwd, codex_path, role_block, if (fresh) archon_note else "", tailText(codex_tail) });
}

/// source null: the no_brief text.
pub fn familiarBrief(arena: Allocator, slug: []const u8, archon_name: []const u8, cwd: []const u8, codex_path: []const u8, source: ?[]const u8, codex_tail: []const u8, fresh: bool) ![]const u8 {
    return familiarBriefWithRole(arena, slug, archon_name, cwd, codex_path, source, codex_tail, fresh, null);
}

/// Like `familiarBrief`, optionally embedding an inline role block for custom harnesses
/// that don't load `{role_file}` via a system-prompt flag.
pub fn familiarBriefWithRole(arena: Allocator, slug: []const u8, archon_name: []const u8, cwd: []const u8, codex_path: []const u8, source: ?[]const u8, codex_tail: []const u8, fresh: bool, inline_role: ?[]const u8) ![]const u8 {
    const task = source orelse no_brief;
    const gap = if (std.mem.endsWith(u8, task, "\n")) "\n" else "\n\n";
    const role_block = if (inline_role) |r|
        (if (r.len > 0) try std.fmt.allocPrint(arena, "{s}{s}", .{ std.mem.trimEnd(u8, r, "\r\n"), inline_role_note }) else "")
    else
        "";
    return std.fmt.allocPrint(arena,
        \\# Brief: Familiar {s}
        \\
        \\**Your Archon:** {s}
        \\
        \\**Working folder:** {s}
        \\
        \\**Your Codex:** {s}
        \\
        \\{s}{s}## Task
        \\
        \\{s}{s}## Your Archon's Codex so far
        \\
        \\{s}
    , .{ slug, archon_name, cwd, codex_path, role_block, if (fresh) familiar_note else "", task, gap, tailText(codex_tail) });
}

/// The review an Aeon is on: where its review.md is, and who and what it is about.
pub const AeonReview = struct { path: []const u8, label: []const u8 };

/// kind: the Aeon's entry in model.aeons. codex_tail as for archonBrief. review: the review he is on, if any.
pub fn aeonBrief(arena: Allocator, kind: model.AeonKind, cwd: []const u8, codex_path: []const u8, codex_tail: []const u8, review: ?AeonReview) ![]const u8 {
    return aeonBriefWithRole(arena, kind, cwd, codex_path, codex_tail, review, null);
}

/// Like `aeonBrief`, optionally embedding an inline role block for custom harnesses
/// that don't load `{role_file}` via a system-prompt flag.
pub fn aeonBriefWithRole(arena: Allocator, kind: model.AeonKind, cwd: []const u8, codex_path: []const u8, codex_tail: []const u8, review: ?AeonReview, inline_role: ?[]const u8) ![]const u8 {
    const work = if (review) |rv|
        try std.fmt.allocPrint(arena, "**Your review:** {s} ({s}). Read it and start.", .{ rv.path, rv.label })
    else
        "No review is waiting. Read your Codex, then end your turn. Pleroma starts you again when there is work.";
    const role_block = if (inline_role) |r|
        (if (r.len > 0) try std.fmt.allocPrint(arena, "{s}\n\n**Tools:** Call Pleroma through its MCP tools (`pleroma_whoami`, `pleroma_codex_show`, `pleroma_codex_add`, `pleroma_verdict`).\n\n", .{std.mem.trimEnd(u8, r, "\r\n")}) else "")
    else
        "";
    return std.fmt.allocPrint(arena,
        \\# Brief: Aeon {s}
        \\
        \\**Your job:** {s}
        \\
        \\**Working folder:** {s}
        \\
        \\**Your Codex:** {s}
        \\
        \\{s}{s}
        \\
        \\## Your Codex so far
        \\
        \\{s}
    , .{ kind.name, kind.job, cwd, codex_path, role_block, work, tailText(codex_tail) });
}
