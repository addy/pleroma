//! The agent state machine: one pure function from (role, state, input,
//! context) to what happens next. No I/O, no clock; the caller applies it.

const std = @import("std");
const model = @import("model.zig");

const Role = model.Role;
const AgentState = model.AgentState;

pub const Input = union(enum) {
    declare: AgentState, // pleroma_state
    program_working, // the pane's OSC 7501 says working
    program_idle, // it says idle, done or error
    ask_opened, // a question ask from this Archon
    asks_cleared, // its last open question ask closed
    finish_done,
    finish_failed,
    pause,
    sleep,
    checkpoint, // a Codex checkpoint entry arrived
    timeout, // the checkpoint wait ran out
    @"resume",
    wake,
    retire,
    exited, // the process ended or the tab closed
    alive, // an accepted command came from this agent
    familiars_changed, // one of this Archon's Familiars left the live states
    submit, // a gated Familiar's pleroma_done: held in review while verify runs
    rework, // a failed verify or a fix verdict: back to work
    relaunch, // the process is relaunched while the Familiar stays live: a billing switch
    server_stop, // serve is stopping: an awake Aeon sleeps until pleroma up wakes him
    review, // a review starts, so an Aeon starts a fresh conversation for it
};

pub const Cause = std.meta.Tag(Input);

pub const Context = struct { has_live_familiars: bool = false };

/// `.to` only when the state changes; a move to the current state is `.same`.
pub const Transition = union(enum) { to: AgentState, same, refused };

pub fn declarable(role: Role, s: AgentState) bool {
    return switch (role) {
        .archon => s == .working or s == .waiting or s == .idle,
        .familiar => s == .working or s == .waiting or s == .blocked,
        .aeon => false,
    };
}

pub fn next(role: Role, from: AgentState, input: Input, ctx: Context) Transition {
    if (!model.validFor(from, role)) return .refused;
    return switch (role) {
        .archon => archon(from, input, ctx),
        .familiar => familiar(from, input),
        .aeon => aeon(from, input),
    };
}

fn go(from: AgentState, target: AgentState) Transition {
    return if (from == target) .same else .{ .to = target };
}

fn familiar(from: AgentState, input: Input) Transition {
    const held = from == .in_review;
    const closing = from == .pausing or from == .paused;
    const ended = from == .done or from == .failed;
    const active = from == .starting or from == .working or from == .waiting or from == .blocked;
    return switch (input) {
        .declare => |x| if ((active or from == .lost) and declarable(.familiar, x)) go(from, x) else .refused,
        .program_working => if (closing or ended or held) .same else go(from, .working),
        .program_idle => if (from == .working) .{ .to = .waiting } else .same,
        .finish_done => if (from == .paused or ended) .refused else .{ .to = .done },
        .finish_failed => if (from == .paused or ended) .refused else .{ .to = .failed },
        .pause => if (active or held) .{ .to = .pausing } else if (closing) .same else .refused,
        .checkpoint, .timeout => if (from == .pausing) .{ .to = .paused } else .same,
        .@"resume" => if (from == .paused or from == .lost) .{ .to = .starting } else .refused,
        .exited => if (active or held) .{ .to = .lost } else if (from == .pausing) .{ .to = .paused } else .same,
        .alive => if (from == .lost) .{ .to = .working } else .same,
        .ask_opened, .asks_cleared, .familiars_changed => .same,
        .submit => if (active or from == .lost) .{ .to = .in_review } else .refused,
        .rework => if (held) .{ .to = .working } else .refused,
        .relaunch => if (active) go(from, .starting) else .refused,
        .sleep, .wake, .retire, .server_stop, .review => .refused,
    };
}

fn archon(from: AgentState, input: Input, ctx: Context) Transition {
    const open = from == .working or from == .waiting or from == .idle;
    const quiet = if (ctx.has_live_familiars) AgentState.waiting else AgentState.idle;
    return switch (input) {
        .declare => |x| switch (from) {
            .asking => if (x == .working) .{ .to = .working } else .refused,
            .working, .waiting, .idle, .lost => if (declarable(.archon, x)) go(from, x) else .refused,
            else => .refused,
        },
        .program_working => switch (from) {
            .waiting, .idle, .lost => .{ .to = .working },
            else => .same,
        },
        .program_idle => if (open) go(from, quiet) else .same,
        .ask_opened => if (open) .{ .to = .asking } else if (from == .asking) .same else .refused,
        .asks_cleared => if (from == .asking) .{ .to = .working } else .same,
        .sleep => switch (from) {
            .working, .waiting, .idle, .asking => .{ .to = .sleeping_requested },
            .sleeping_requested, .sleeping => .same,
            else => .refused,
        },
        .checkpoint, .timeout => if (from == .sleeping_requested) .{ .to = .sleeping } else .same,
        .wake => if (from == .sleeping or from == .lost) .{ .to = .working } else .refused,
        .retire => if (from == .retired) .refused else .{ .to = .retired },
        .exited => switch (from) {
            .working, .waiting, .idle, .asking => .{ .to = .lost },
            .sleeping_requested => .{ .to = .sleeping },
            else => .same,
        },
        .alive => if (from == .lost) .{ .to = .working } else .same,
        .familiars_changed => if (from == .waiting and !ctx.has_live_familiars) .{ .to = .idle } else .same,
        .finish_done, .finish_failed, .pause, .@"resume", .submit, .rework, .relaunch, .server_stop, .review => .refused,
    };
}

/// An Aeon's states come from his tab and from Pleroma; he declares none.
fn aeon(from: AgentState, input: Input) Transition {
    const awake = from == .starting or from == .working or from == .idle;
    return switch (input) {
        .declare => .refused,
        .program_working => if (from == .sleeping) .same else go(from, .working),
        .program_idle => if (from == .working) .{ .to = .idle } else .same,
        .sleep, .server_stop => if (from == .sleeping) .same else .{ .to = .sleeping },
        .wake => if (awake) .refused else .{ .to = .starting },
        .review => if (from == .sleeping) .refused else go(from, .starting),
        .exited => if (awake) .{ .to = .lost } else .same,
        .alive => if (from == .lost) .{ .to = .working } else .same,
        .checkpoint, .timeout, .ask_opened, .asks_cleared, .familiars_changed => .same,
        .finish_done, .finish_failed, .pause, .@"resume", .retire, .submit, .rework, .relaunch => .refused,
    };
}
