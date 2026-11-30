//! Hook decisions: what each Claude and agy hook prints, and which commands it
//! submits, given the State and the agent's hook memory. Pure: reads the State,
//! changes nothing. The Hub stores the memory and submits the commands.

const std = @import("std");
const model = @import("../core/model.zig");
const core = @import("../core/core.zig");
const state_mod = @import("../core/state.zig");
const identity = @import("../core/identity.zig");
const roles = @import("../agents/roles.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const Kind = enum { claude, agy };
pub const Event = enum { pre_tool, post_tool, stop, prompt, pre_invocation, post_invocation, session_start };

/// hook_count: the agent's accepted hook calls other than stop, so a typed nudge can tell it
/// was taken (P6 Task 1).
pub const Memory = struct { announced_through: u64 = 0, stop_blocks: u8 = 0, hook_count: u64 = 0 };
pub const max_stop_blocks: u8 = 2;
/// accepted: false when an agy hook came from another conversation and was ignored.
pub const Decision = struct { output: []const u8, commands: []const core.Command, memory: Memory, accepted: bool = true };

const claude_events = [_]struct { []const u8, Event }{
    .{ "pre-tool", .pre_tool }, .{ "post-tool", .post_tool }, .{ "stop", .stop }, .{ "prompt", .prompt },
};
const agy_events = [_]struct { []const u8, Event }{
    .{ "pre-tool", .pre_tool },             .{ "post-tool", .post_tool },             .{ "stop", .stop },
    .{ "pre-invocation", .pre_invocation }, .{ "post-invocation", .post_invocation }, .{ "session-start", .session_start },
};

/// The event for a wire name, or null for one that kind doesn't have.
pub fn parseEvent(kind: Kind, wire: []const u8) ?Event {
    const table: []const struct { []const u8, Event } = switch (kind) {
        .claude => &claude_events,
        .agy => &agy_events,
    };
    for (table) |e| if (std.mem.eql(u8, e[0], wire)) return e[1];
    return null;
}

/// The wire name of an event for a kind (the inverse of parseEvent), as the hook command line spells it.
pub fn wireName(kind: Kind, event: Event) []const u8 {
    const table: []const struct { []const u8, Event } = switch (kind) {
        .claude => &claude_events,
        .agy => &agy_events,
    };
    for (table) |e| if (e[1] == event) return e[0];
    return @tagName(event);
}

/// What a hook prints when it can't ask the server: nothing for Claude and for
/// agy's PreToolUse (where {} would deny the tool), {} for agy's other events.
pub fn inertOutput(kind: Kind, event: Event) []const u8 {
    return switch (kind) {
        .claude => "",
        .agy => if (event == .pre_tool) "" else "{}",
    };
}

const familiar_ask_denial = "Familiars don't ask the user. Message your Archon with pleroma_send, then end your turn.";
const aeon_ask_denial = "Aeons don't ask the user. Finish your work, then end your turn.";
const agy_archon_style =
    \\## Output style
    \\- Lead with the decision or next action; skip preambles, recaps, and closing pleasantries.
    \\- Restate current state briefly across turns; keep lists to at most 5 items.
    \\- Give concrete time estimates and make completed wins visible.
;

pub fn decide(arena: Allocator, state: *const state_mod.State, agent: *const state_mod.Agent, memory: Memory, kind: Kind, event: Event, input: Value) !Decision {
    var mem = memory;
    var commands: std.ArrayList(core.Command) = .empty;
    const unread = try state.unread(arena, agent.id);
    if (unread.len == 0 and reviewOf(agent) == null) mem.stop_blocks = 0;

    if (kind == .agy) {
        if (str(input, "conversationId")) |conv| {
            switch (identity.checkConversation(agent.conversation_id, conv)) {
                .mismatch => return .{ .output = inertOutput(kind, event), .commands = &.{}, .memory = memory, .accepted = false },
                .unbound => try commands.append(arena, .{ .bind_conversation = .{ .conversation_id = conv } }),
                .ok => {},
            }
        }
    }

    const output: []const u8 = switch (kind) {
        .claude => switch (event) {
            .post_tool => blk: {
                if (isTool(input, "AskUserQuestion") and agent.role == .archon and agent.state == .asking) {
                    try commands.append(arena, .{ .set_state = .{ .state = .working } });
                }
                if (agent.state == .in_review) break :blk "";
                const notice = try announce(arena, state, unread, &mem) orelse break :blk "";
                break :blk try json(arena, .{ .hookSpecificOutput = .{ .hookEventName = "PostToolUse", .additionalContext = notice } });
            },
            .stop => blk: {
                if (boolean(input, "stop_hook_active")) break :blk "";
                const reason = try stopReason(arena, state, agent, unread, &mem) orelse break :blk "";
                break :blk try json(arena, .{ .decision = "block", .reason = reason });
            },
            .prompt => blk: {
                const prompt = std.mem.trimStart(u8, str(input, "prompt") orelse "", " \t\r\n");
                const automated = std.mem.startsWith(u8, prompt, "📬") or std.mem.startsWith(u8, prompt, "<task-notification>");
                if (!automated) {
                    mem.stop_blocks = 0;
                    if (agent.role == .archon or agent.role == .aeon) try commands.append(arena, .prompt_submitted);
                }
                break :blk "";
            },
            .pre_tool => blk: {
                if (!isTool(input, "AskUserQuestion")) break :blk "";
                const denial = switch (agent.role) {
                    .familiar => familiar_ask_denial,
                    .aeon => aeon_ask_denial,
                    .archon => {
                        if (try askFrom(arena, input)) |cmd| try commands.append(arena, cmd);
                        break :blk "";
                    },
                };
                break :blk try json(arena, .{ .hookSpecificOutput = .{ .hookEventName = "PreToolUse", .permissionDecision = "deny", .permissionDecisionReason = denial } });
            },
            else => "",
        },
        .agy => switch (event) {
            .pre_invocation => blk: {
                if (agent.state == .in_review) break :blk "{}";
                const notice = try announce(arena, state, unread, &mem) orelse break :blk "{}";
                break :blk try json(arena, .{ .injectSteps = .{.{ .systemMessage = .{ .systemMessage = notice } }} });
            },
            .stop => blk: {
                const reason = try stopReason(arena, state, agent, unread, &mem) orelse break :blk "{}";
                break :blk try json(arena, .{ .decision = "continue", .reason = reason });
            },
            .pre_tool => "",
            .session_start => blk: {
                if (agent.kind != .agy) break :blk "{}";
                const text = switch (agent.role) {
                    .familiar => blk2: {
                        const archon = if (agent.archon) |id| state.get(id) else null;
                        break :blk2 try std.fmt.allocPrint(arena, "{s}\n\nYour Archon is {s}.", .{ roles.familiar, if (archon) |a| a.name else "unknown" });
                    },
                    .archon => try std.fmt.allocPrint(arena, "{s}\n\nYou are Archon {s}.\n\n{s}", .{ roles.archon, agent.name, agy_archon_style }),
                    .aeon => try std.fmt.allocPrint(arena, "{s}\n\nYou are {s}, an Aeon.", .{ roles.aeonRole(agent.id) orelse "", agent.name }),
                };
                break :blk try json(arena, .{ .injectSteps = .{.{ .systemMessage = .{ .systemMessage = text } }} });
            },
            .post_tool, .post_invocation => "{}",
            .prompt => "{}",
        },
    };
    return .{ .output = output, .commands = commands.items, .memory = mem };
}

/// "📬 <n> new message<s> from <names>. Call pleroma_inbox." for unread (n >= 1): the text
/// the hooks announce, and the idle nudge P3 types.
pub fn mailNotice(arena: Allocator, state: *const state_mod.State, unread: []const *const state_mod.Mail) ![]const u8 {
    return std.fmt.allocPrint(arena, "📬 {d} new message{s} from {s}. Call pleroma_inbox.", .{ unread.len, plural(unread.len), try senders(arena, state, unread) });
}

/// The notice for unread mail newer than what was announced, updating memory.
fn announce(arena: Allocator, state: *const state_mod.State, unread: []const *const state_mod.Mail, mem: *Memory) !?[]const u8 {
    if (unread.len == 0) return null;
    const newest = unread[unread.len - 1].seq;
    if (newest <= mem.announced_through) return null;
    mem.announced_through = newest;
    return try mailNotice(arena, state, unread);
}

/// The review an Aeon holds: the Familiar's id and the round, or null.
fn reviewOf(agent: *const state_mod.Agent) ?struct { id: []const u8, round: u32 } {
    const rec = agent.aeon orelse return null;
    return .{ .id = rec.reviewing orelse return null, .round = rec.round };
}

/// "<Archon>'s <slug>, round <n>", as the Aeon's brief names it.
fn reviewLabel(arena: Allocator, state: *const state_mod.State, id: []const u8, round: u32) ![]const u8 {
    const fam = state.get(id) orelse return std.fmt.allocPrint(arena, "{s}, round {d}", .{ id, round });
    const owner = if (fam.ownerArchon()) |o| state.get(o) else null;
    return std.fmt.allocPrint(arena, "{s}'s {s}, round {d}", .{ if (owner) |o| o.name else "unknown", fam.name, round });
}

/// The stop reason when the agent should be held back, counting the block.
fn stopReason(arena: Allocator, state: *const state_mod.State, agent: *const state_mod.Agent, unread: []const *const state_mod.Mail, mem: *Memory) !?[]const u8 {
    switch (agent.state) {
        .asking, .in_review, .pausing, .paused, .sleeping_requested, .sleeping, .done, .failed, .retired => return null,
        else => {},
    }
    const review = reviewOf(agent);
    if ((unread.len == 0 and review == null) or mem.stop_blocks >= max_stop_blocks) return null;
    mem.stop_blocks += 1;
    if (review) |r| {
        const label = try reviewLabel(arena, state, r.id, r.round);
        // The verdict comes first; mail, if any, is named after it.
        const verdict = try std.fmt.allocPrint(arena, "You hold the review of {s}. Give your pleroma_verdict (pass or fix) before you stop.", .{label});
        if (unread.len == 0) return verdict;
        return try std.fmt.allocPrint(arena, "{s} You also have {d} unread message{s} from {s}.", .{ verdict, unread.len, plural(unread.len), try senders(arena, state, unread) });
    }
    return try std.fmt.allocPrint(arena, "📬 You have {d} unread message{s} from {s}. Call pleroma_inbox before you stop.", .{ unread.len, plural(unread.len), try senders(arena, state, unread) });
}

fn plural(n: usize) []const u8 {
    return if (n == 1) "" else "s";
}

/// Distinct senders' display names, in order; pleroma shows as Pleroma.
fn senders(arena: Allocator, state: *const state_mod.State, unread: []const *const state_mod.Mail) ![]const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    for (unread) |m| {
        const name = if (std.mem.eql(u8, m.from, model.system_sender)) "Pleroma" else if (state.get(m.from)) |a| a.name else m.from;
        for (names.items) |n| {
            if (std.mem.eql(u8, n, name)) break;
        } else try names.append(arena, name);
    }
    return std.mem.join(arena, ", ", names.items);
}

/// The ask an Archon's AskUserQuestion files, or null when the input has no question.
fn askFrom(arena: Allocator, input: Value) !?core.Command {
    const tool_input = field(input, "tool_input") orelse return null;
    const questions = field(tool_input, "questions") orelse return null;
    if (questions != .array or questions.array.items.len == 0) return null;
    const first = questions.array.items[0];
    const text = str(first, "question") orelse return null;
    var choices: std.ArrayList([]const u8) = .empty;
    if (field(first, "options")) |opts| if (opts == .array) {
        for (opts.array.items) |o| {
            if (choices.items.len == (model.Limits{}).max_choices) break;
            if (str(o, "label")) |label| try choices.append(arena, label);
        }
    };
    return .{ .ask = .{ .text = text, .choices = choices.items } };
}

fn json(arena: Allocator, value: anytype) ![]const u8 {
    return std.json.Stringify.valueAlloc(arena, value, .{});
}

fn field(v: Value, name: []const u8) ?Value {
    if (v != .object) return null;
    return v.object.get(name);
}

fn str(v: Value, name: []const u8) ?[]const u8 {
    const f = field(v, name) orelse return null;
    return if (f == .string) f.string else null;
}

fn boolean(v: Value, name: []const u8) bool {
    const f = field(v, name) orelse return false;
    return f == .bool and f.bool;
}

fn isTool(input: Value, name: []const u8) bool {
    const t = str(input, "tool_name") orelse return false;
    return std.mem.eql(u8, t, name);
}
