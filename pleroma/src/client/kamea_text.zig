//! pleroma kamea: contract K (GET /v1/kamea/{id}) as text. The square with the
//! Genesis sigil (*) and the Attractor (A) and Void (V) of the latest cast, or
//! of the genesis when there is no cast; the balance; and with replay, one line
//! per stroke. Rows and columns are 1-based, for people.

const std = @import("std");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Object = std.json.ObjectMap;

pub const Error = error{ BadReply, OutOfMemory };

fn obj(v: ?Value) ?Object {
    const x = v orelse return null;
    return if (x == .object) x.object else null;
}

fn arr(v: ?Value) ?[]const Value {
    const x = v orelse return null;
    return if (x == .array) x.array.items else null;
}

fn str(o: Object, key: []const u8) ?[]const u8 {
    const v = o.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

fn int(v: ?Value) i64 {
    const x = v orelse return 0;
    return switch (x) {
        .integer => |i| i,
        .float => |f| @intFromFloat(f),
        else => 0,
    };
}

fn num(v: ?Value) f64 {
    const x = v orelse return 0;
    return switch (x) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => 0,
    };
}

/// "Attractor 9 at row 2, col 3 (z 2.31)"
fn writeCell(out: *std.ArrayList(u8), arena: Allocator, label: []const u8, c: Object) !void {
    try out.print(arena, "{s} {d} at row {d}, col {d} (z {d:.2})", .{ label, int(c.get("value")), int(c.get("row")) + 1, int(c.get("col")) + 1, num(c.get("z")) });
}

/// "Genesis · anu_qrng · Attractor ... · Void ... · power 2.31[ · magic line row 2]"
fn writeField(out: *std.ArrayList(u8), arena: Allocator, label: []const u8, f: Object) !void {
    try out.print(arena, "{s} · {s} · ", .{ label, str(f, "provenance") orelse "?" });
    try writeCell(out, arena, "Attractor", obj(f.get("attractor")) orelse return error.BadReply);
    try out.appendSlice(arena, " · ");
    try writeCell(out, arena, "Void", obj(f.get("void")) orelse return error.BadReply);
    try out.print(arena, " · power {d:.2}", .{num(f.get("power"))});
    if (str(f, "magic_line")) |l| try out.print(arena, " · magic line {s}", .{l});
    try out.append(arena, '\n');
}

/// k is the reply's "kamea" object.
pub fn render(arena: Allocator, k: Object, replay: bool) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const planet = str(k, "planet") orelse return error.BadReply;
    const n: usize = @intCast(@max(0, int(k.get("order"))));
    if (n == 0 or n > 9 or planet.len == 0) return error.BadReply;
    try out.print(arena, "{s} ({s}) · {c}{s}, order {d} · magic {d}", .{
        str(k, "name") orelse "?",
        str(k, "archon") orelse "?",
        std.ascii.toUpper(planet[0]),
        planet[1..],
        n,
        int(k.get("magic")),
    });
    if (obj(k.get("transform"))) |t| try out.print(arena, " · transform {s}", .{str(t, "name") orelse "?"});
    try out.append(arena, '\n');

    const genesis = obj(k.get("genesis"));
    const cast = obj(k.get("cast"));
    if (genesis) |g| try writeField(&out, arena, "Genesis", g) else try out.appendSlice(arena, "No genesis yet: the plain square.\n");
    if (cast) |c| {
        try writeField(&out, arena, "Cast", c);
        if (obj(c.get("reading"))) |r| try out.print(arena, "Reading · Attractor: {s} · Void: {s}\n", .{ str(r, "attractor") orelse "", str(r, "void") orelse "" });
    }

    // The marks: the sigil, then the Attractor and Void of the field shown.
    var marks: [81]u8 = @splat(' ');
    if (genesis) |g| for (arr(g.get("sigil")) orelse &.{}) |cell| {
        const rc = arr(cell) orelse continue;
        if (rc.len != 2) continue;
        const i = @as(usize, @intCast(@max(0, int(rc[0])))) * n + @as(usize, @intCast(@max(0, int(rc[1]))));
        if (i < n * n) marks[i] = '*';
    };
    if (cast orelse genesis) |f| inline for (.{ "attractor", "void" }, .{ 'A', 'V' }) |key, m| {
        if (obj(f.get(key))) |c| {
            const i = @as(usize, @intCast(@max(0, int(c.get("row"))))) * n + @as(usize, @intCast(@max(0, int(c.get("col")))));
            if (i < n * n) marks[i] = m;
        }
    };

    try out.append(arena, '\n');
    const rows = arr(k.get("square")) orelse return error.BadReply;
    if (rows.len != n) return error.BadReply;
    for (rows, 0..) |row, r| {
        const cells = arr(row) orelse return error.BadReply;
        if (cells.len != n) return error.BadReply;
        for (cells, 0..) |v, c| try out.print(arena, " {d:>3}{c}", .{ @as(u64, @intCast(@max(0, int(v)))), marks[r * n + c] });
        while (out.items.len > 0 and out.items[out.items.len - 1] == ' ') out.items.len -= 1;
        try out.append(arena, '\n');
    }
    try out.append(arena, '\n');
    if (genesis != null) {
        try out.appendSlice(arena, "* sigil · A Attractor · V Void\n");
    } else if (cast != null) {
        try out.appendSlice(arena, "A Attractor · V Void\n");
    }

    const bal = obj(k.get("balance")) orelse return error.BadReply;
    try out.appendSlice(arena, "Balance · rows");
    for (arr(bal.get("rows")) orelse &.{}) |v| try out.print(arena, " {d}", .{int(v)});
    try out.appendSlice(arena, " · cols");
    for (arr(bal.get("cols")) orelse &.{}) |v| try out.print(arena, " {d}", .{int(v)});
    try out.print(arena, " · harmony {d:.2} · {s}\n", .{ num(bal.get("harmony")), str(bal, "word") orelse "?" });

    if (replay) {
        const strokes = arr(k.get("strokes")) orelse return error.BadReply;
        try out.appendSlice(arena, "\nStrokes\n");
        if (strokes.len == 0) try out.appendSlice(arena, "none yet\n");
        for (strokes) |sv| {
            const s = obj(sv) orelse continue;
            try out.print(arena, "{d} {s} {s} → {d} ({d}, {d})\n", .{
                int(s.get("seq")),
                str(s, "kind") orelse "?",
                str(s, "agent_name") orelse str(s, "agent") orelse "?",
                int(s.get("value")),
                int(s.get("row")) + 1,
                int(s.get("col")) + 1,
            });
        }
    }
    return std.mem.trimEnd(u8, out.items, "\n");
}
