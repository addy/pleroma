const std = @import("std");
const machine = @import("machine.zig");
const model = @import("model.zig");

const Input = machine.Input;
const Transition = machine.Transition;
const AgentState = model.AgentState;

const S: Transition = .same;
const R: Transition = .refused;

fn to(s: AgentState) Transition {
    return .{ .to = s };
}

const Col = struct { input: Input, live: bool = false };

fn expectEq(role: model.Role, from: AgentState, col: Col, want: Transition) !void {
    const got = machine.next(role, from, col.input, .{ .has_live_familiars = col.live });
    const ok = switch (want) {
        .to => |w| got == .to and got.to == w,
        .same => got == .same,
        .refused => got == .refused,
    };
    if (!ok) {
        std.debug.print("{s} {s} {any} live={}: want {any}, got {any}\n", .{ @tagName(role), @tagName(from), col.input, col.live, want, got });
        return error.TestUnexpectedResult;
    }
}

fn Row(comptime n: usize) type {
    return struct { from: AgentState, want: [n]Transition };
}

const fam_cols = [_]Col{
    .{ .input = .{ .declare = .working } },
    .{ .input = .{ .declare = .waiting } },
    .{ .input = .{ .declare = .blocked } },
    .{ .input = .{ .declare = .asking } },
    .{ .input = .program_working },
    .{ .input = .program_idle },
    .{ .input = .finish_done },
    .{ .input = .finish_failed },
    .{ .input = .pause },
    .{ .input = .checkpoint },
    .{ .input = .timeout },
    .{ .input = .@"resume" },
    .{ .input = .exited },
    .{ .input = .alive },
    .{ .input = .ask_opened },
    .{ .input = .asks_cleared },
    .{ .input = .familiars_changed },
    .{ .input = .sleep },
    .{ .input = .wake },
    .{ .input = .retire },
    .{ .input = .submit },
    .{ .input = .rework },
    .{ .input = .relaunch },
    .{ .input = .server_stop },
    .{ .input = .review },
};

const fam_rows = [_]Row(fam_cols.len){
    .{ .from = .starting, .want = .{ to(.working), to(.waiting), to(.blocked), R, to(.working), S, to(.done), to(.failed), to(.pausing), S, S, R, to(.lost), S, S, S, S, R, R, R, to(.in_review), R, S, R, R } },
    .{ .from = .working, .want = .{ S, to(.waiting), to(.blocked), R, S, to(.waiting), to(.done), to(.failed), to(.pausing), S, S, R, to(.lost), S, S, S, S, R, R, R, to(.in_review), R, to(.starting), R, R } },
    .{ .from = .waiting, .want = .{ to(.working), S, to(.blocked), R, to(.working), S, to(.done), to(.failed), to(.pausing), S, S, R, to(.lost), S, S, S, S, R, R, R, to(.in_review), R, to(.starting), R, R } },
    .{ .from = .blocked, .want = .{ to(.working), to(.waiting), S, R, to(.working), S, to(.done), to(.failed), to(.pausing), S, S, R, to(.lost), S, S, S, S, R, R, R, to(.in_review), R, to(.starting), R, R } },
    .{ .from = .pausing, .want = .{ R, R, R, R, S, S, to(.done), to(.failed), S, to(.paused), to(.paused), R, to(.paused), S, S, S, S, R, R, R, R, R, R, R, R } },
    .{ .from = .paused, .want = .{ R, R, R, R, S, S, R, R, S, S, S, to(.starting), S, S, S, S, S, R, R, R, R, R, R, R, R } },
    .{ .from = .done, .want = .{ R, R, R, R, S, S, R, R, R, S, S, R, S, S, S, S, S, R, R, R, R, R, R, R, R } },
    .{ .from = .failed, .want = .{ R, R, R, R, S, S, R, R, R, S, S, R, S, S, S, S, S, R, R, R, R, R, R, R, R } },
    .{ .from = .in_review, .want = .{ R, R, R, R, S, S, to(.done), to(.failed), to(.pausing), S, S, R, to(.lost), S, S, S, S, R, R, R, R, to(.working), R, R, R } },
    .{ .from = .lost, .want = .{ to(.working), to(.waiting), to(.blocked), R, to(.working), S, to(.done), to(.failed), R, S, S, to(.starting), S, to(.working), S, S, S, R, R, R, to(.in_review), R, R, R, R } },
};

const arc_cols = [_]Col{
    .{ .input = .{ .declare = .working } },
    .{ .input = .{ .declare = .waiting } },
    .{ .input = .{ .declare = .idle } },
    .{ .input = .{ .declare = .blocked } },
    .{ .input = .program_working },
    .{ .input = .program_idle, .live = false },
    .{ .input = .program_idle, .live = true },
    .{ .input = .ask_opened },
    .{ .input = .asks_cleared },
    .{ .input = .sleep },
    .{ .input = .checkpoint },
    .{ .input = .timeout },
    .{ .input = .wake },
    .{ .input = .retire },
    .{ .input = .exited },
    .{ .input = .alive },
    .{ .input = .familiars_changed, .live = false },
    .{ .input = .familiars_changed, .live = true },
    .{ .input = .finish_done },
    .{ .input = .finish_failed },
    .{ .input = .pause },
    .{ .input = .@"resume" },
    .{ .input = .submit },
    .{ .input = .rework },
    .{ .input = .relaunch },
    .{ .input = .server_stop },
    .{ .input = .review },
};

const arc_rows = [_]Row(arc_cols.len){
    .{ .from = .working, .want = .{ S, to(.waiting), to(.idle), R, S, to(.idle), to(.waiting), to(.asking), S, to(.sleeping_requested), S, S, R, to(.retired), to(.lost), S, S, S, R, R, R, R, R, R, R, R, R } },
    .{ .from = .waiting, .want = .{ to(.working), S, to(.idle), R, to(.working), to(.idle), S, to(.asking), S, to(.sleeping_requested), S, S, R, to(.retired), to(.lost), S, to(.idle), S, R, R, R, R, R, R, R, R, R } },
    .{ .from = .idle, .want = .{ to(.working), to(.waiting), S, R, to(.working), S, to(.waiting), to(.asking), S, to(.sleeping_requested), S, S, R, to(.retired), to(.lost), S, S, S, R, R, R, R, R, R, R, R, R } },
    .{ .from = .asking, .want = .{ to(.working), R, R, R, S, S, S, S, to(.working), to(.sleeping_requested), S, S, R, to(.retired), to(.lost), S, S, S, R, R, R, R, R, R, R, R, R } },
    .{ .from = .sleeping_requested, .want = .{ R, R, R, R, S, S, S, R, S, S, to(.sleeping), to(.sleeping), R, to(.retired), to(.sleeping), S, S, S, R, R, R, R, R, R, R, R, R } },
    .{ .from = .sleeping, .want = .{ R, R, R, R, S, S, S, R, S, S, S, S, to(.working), to(.retired), S, S, S, S, R, R, R, R, R, R, R, R, R } },
    .{ .from = .retired, .want = .{ R, R, R, R, S, S, S, R, S, R, S, S, R, R, S, S, S, S, R, R, R, R, R, R, R, R, R } },
    .{ .from = .lost, .want = .{ to(.working), to(.waiting), to(.idle), R, to(.working), S, S, R, S, R, S, S, to(.working), to(.retired), S, to(.working), S, S, R, R, R, R, R, R, R, R, R } },
};

const aeon_cols = [_]Col{
    .{ .input = .{ .declare = .working } },
    .{ .input = .{ .declare = .idle } },
    .{ .input = .{ .declare = .sleeping } },
    .{ .input = .program_working },
    .{ .input = .program_idle },
    .{ .input = .sleep },
    .{ .input = .server_stop },
    .{ .input = .wake },
    .{ .input = .exited },
    .{ .input = .alive },
    .{ .input = .checkpoint },
    .{ .input = .timeout },
    .{ .input = .ask_opened },
    .{ .input = .asks_cleared },
    .{ .input = .familiars_changed },
    .{ .input = .finish_done },
    .{ .input = .finish_failed },
    .{ .input = .pause },
    .{ .input = .@"resume" },
    .{ .input = .retire },
    .{ .input = .submit },
    .{ .input = .rework },
    .{ .input = .relaunch },
    .{ .input = .review },
};

const aeon_rows = [_]Row(aeon_cols.len){
    .{ .from = .starting, .want = .{ R, R, R, to(.working), S, to(.sleeping), to(.sleeping), R, to(.lost), S, S, S, S, S, S, R, R, R, R, R, R, R, R, S } },
    .{ .from = .working, .want = .{ R, R, R, S, to(.idle), to(.sleeping), to(.sleeping), R, to(.lost), S, S, S, S, S, S, R, R, R, R, R, R, R, R, to(.starting) } },
    .{ .from = .idle, .want = .{ R, R, R, to(.working), S, to(.sleeping), to(.sleeping), R, to(.lost), S, S, S, S, S, S, R, R, R, R, R, R, R, R, to(.starting) } },
    .{ .from = .sleeping, .want = .{ R, R, R, S, S, S, S, to(.starting), S, S, S, S, S, S, S, R, R, R, R, R, R, R, R, R } },
    .{ .from = .lost, .want = .{ R, R, R, to(.working), S, to(.sleeping), to(.sleeping), to(.starting), S, to(.working), S, S, S, S, S, R, R, R, R, R, R, R, R, to(.starting) } },
};

test "familiar table" {
    for (fam_rows) |row| {
        for (fam_cols, row.want) |col, want| try expectEq(.familiar, row.from, col, want);
    }
}

test "archon table" {
    for (arc_rows) |row| {
        for (arc_cols, row.want) |col, want| try expectEq(.archon, row.from, col, want);
    }
}

test "aeon table" {
    for (aeon_rows) |row| {
        for (aeon_cols, row.want) |col, want| try expectEq(.aeon, row.from, col, want);
    }
}

test "declarable" {
    for (std.enums.values(AgentState)) |s| {
        const arc = switch (s) {
            .working, .waiting, .idle => true,
            else => false,
        };
        const fam = switch (s) {
            .working, .waiting, .blocked => true,
            else => false,
        };
        try std.testing.expectEqual(arc, machine.declarable(.archon, s));
        try std.testing.expectEqual(fam, machine.declarable(.familiar, s));
        try std.testing.expect(!machine.declarable(.aeon, s));
    }
}

const plain_inputs = [_]Input{
    .program_working, .program_idle,      .ask_opened, .asks_cleared, .finish_done, .finish_failed, .pause,
    .sleep,           .checkpoint,        .timeout,    .@"resume",    .wake,        .retire,        .exited,
    .alive,           .familiars_changed, .submit,     .rework,       .relaunch,    .server_stop,   .review,
};

fn eachInput(comptime f: anytype, role: model.Role, from: AgentState, live: bool) !void {
    const ctx: machine.Context = .{ .has_live_familiars = live };
    for (std.enums.values(AgentState)) |x| try f(role, from, machine.next(role, from, .{ .declare = x }, ctx));
    for (plain_inputs) |in| try f(role, from, machine.next(role, from, in, ctx));
}

fn checkValid(role: model.Role, from: AgentState, t: Transition) !void {
    _ = from;
    switch (t) {
        .to => |s| try std.testing.expect(model.validFor(s, role)),
        .same, .refused => {},
    }
}

fn checkRefused(role: model.Role, from: AgentState, t: Transition) !void {
    _ = role;
    _ = from;
    try std.testing.expect(t == .refused);
}

test "next never yields a state invalid for the role" {
    for ([_]model.Role{ .archon, .familiar, .aeon }) |role| {
        for (std.enums.values(AgentState)) |from| {
            for ([_]bool{ false, true }) |live| {
                if (model.validFor(from, role)) {
                    try eachInput(checkValid, role, from, live);
                } else {
                    try eachInput(checkRefused, role, from, live);
                }
            }
        }
    }
}

test "exited never turns a closing or final state lost" {
    for ([_]model.Role{ .archon, .familiar }) |role| {
        for (std.enums.values(AgentState)) |s| {
            if (!model.validFor(s, role) or !model.expectsExit(s)) continue;
            const t = machine.next(role, s, .exited, .{});
            try std.testing.expect(!(t == .to and t.to == .lost));
        }
    }
    for ([_]AgentState{ .starting, .working, .waiting, .blocked, .in_review }) |s| {
        try std.testing.expectEqual(to(.lost), machine.next(.familiar, s, .exited, .{}));
    }
    for ([_]AgentState{ .working, .waiting, .idle, .asking }) |s| {
        try std.testing.expectEqual(to(.lost), machine.next(.archon, s, .exited, .{}));
    }
}
