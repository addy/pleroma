//! One line of `rex-server.exe events --json --all`, reduced to what Pleroma uses.
const std = @import("std");
const model = @import("../core/model.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const Event = union(enum) {
    status: struct { session: []const u8, block: []const u8, status: model.ProgramStatus },
    block_closed: struct { session: []const u8, block: []const u8 },
    window_closed: struct { session: []const u8, window: []const u8 },
    session_destroyed: struct { session: []const u8 },
    other,
};

/// Never fails: anything it can't use, out of memory included, is .other.
/// Strings in the result live in `arena`.
pub fn parse(arena: Allocator, line: []const u8) Event {
    const root = std.json.parseFromSliceLeaky(Value, arena, line, .{ .allocate = .alloc_always }) catch return .other;
    return fromValue(root) orelse .other;
}

fn field(v: Value, name: []const u8) ?Value {
    if (v != .object) return null;
    return v.object.get(name);
}

fn str(v: ?Value) ?[]const u8 {
    const x = v orelse return null;
    return if (x == .string) x.string else null;
}

fn fromValue(root: Value) ?Event {
    const kind = str(field(root, "type")) orelse return null;
    const payload = field(root, "payload") orelse return null;
    if (std.mem.eql(u8, kind, "session_destroyed")) {
        return .{ .session_destroyed = .{ .session = str(field(payload, "session_id")) orelse return null } };
    }
    if (!std.mem.eql(u8, kind, "session_event")) return null;
    const session = str(field(payload, "session_id")) orelse return null;
    const ev = field(payload, "event") orelse return null;
    const ev_type = str(field(ev, "type")) orelse return null;
    const ev_payload = field(ev, "payload") orelse return null;
    if (std.mem.eql(u8, ev_type, "block_closed")) {
        return .{ .block_closed = .{ .session = session, .block = str(field(ev_payload, "block_id")) orelse return null } };
    }
    if (std.mem.eql(u8, ev_type, "window_closed")) {
        return .{ .window_closed = .{ .session = session, .window = str(field(ev_payload, "window_id")) orelse return null } };
    }
    if (!std.mem.eql(u8, ev_type, "block_event")) return null;
    const name = str(field(ev_payload, "name")) orelse return null;
    if (!std.mem.eql(u8, name, "program_status_changed")) return null;
    const block = str(field(ev_payload, "block_id")) orelse return null;
    const record = field(field(ev_payload, "payload") orelse return null, "record") orelse return null;
    const state = std.meta.stringToEnum(model.ProgramState, str(field(record, "state")) orelse return null) orelse return null;
    const kind_enum: ?model.ProgramKind = if (str(field(record, "kind"))) |k| std.meta.stringToEnum(model.ProgramKind, k) else null;
    return .{ .status = .{
        .session = session,
        .block = block,
        .status = .{ .state = state, .kind = kind_enum, .msg = str(field(record, "msg")) orelse "" },
    } };
}
