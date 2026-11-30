//! OSC 7501, the program-status sequence Rex reads to light a tab and play its sound:
//!
//!   ESC ] 7501 ; state=<s>[:kind=<k>][:app=<a>][:id=<i>][:msg=<base64>] ESC \
//!
//! Pairs come in that order, separated by ':'; null fields are left out. msg is standard
//! base64 with padding. app and id go out as they are, so they may not contain control
//! characters or the separators ':' and ';'.

const std = @import("std");
const rt = @import("rt.zig");

pub const State = enum { idle, working, done, blocked, @"error", clear };
pub const Kind = enum { permission, question, auth };
pub const Report = struct { state: State, kind: ?Kind = null, app: ?[]const u8 = "pleroma", msg: ?[]const u8 = null, id: ?[]const u8 = null };

pub const FormatError = error{
    /// A field holds a C0 control character or DEL.
    ControlCharacter,
    /// app or id holds ':' or ';', which would split the sequence.
    ReservedCharacter,
} || std.mem.Allocator.Error;

/// The whole sequence, from ESC ] to the ST (ESC \), allocated in arena.
pub fn format(arena: std.mem.Allocator, r: Report) FormatError![]const u8 {
    if (r.app) |a| try checkRaw(a);
    if (r.id) |i| try checkRaw(i);
    if (r.msg) |m| try checkControl(m);

    var aw: std.Io.Writer.Allocating = .init(arena);
    errdefer aw.deinit();
    write(&aw.writer, r) catch return error.OutOfMemory; // Allocating fails only when out of memory
    return aw.toOwnedSlice();
}

fn write(w: *std.Io.Writer, r: Report) std.Io.Writer.Error!void {
    try w.print("\x1b]7501;state={t}", .{r.state});
    if (r.kind) |k| try w.print(":kind={t}", .{k});
    if (r.app) |a| try w.print(":app={s}", .{a});
    if (r.id) |i| try w.print(":id={s}", .{i});
    if (r.msg) |m| {
        try w.writeAll(":msg=");
        try std.base64.standard.Encoder.encodeWriter(w, m);
    }
    try w.writeAll("\x1b\\");
}

fn checkControl(s: []const u8) error{ControlCharacter}!void {
    for (s) |c| if (c < 0x20 or c == 0x7f) return error.ControlCharacter;
}

fn checkRaw(s: []const u8) error{ ControlCharacter, ReservedCharacter }!void {
    try checkControl(s);
    if (std.mem.findAny(u8, s, ":;") != null) return error.ReservedCharacter;
}

const usage =
    \\usage: pleroma spike-osc --state S [--kind K] [--msg TEXT] [--id ID] [--hold-ms N]
    \\  S: idle, working, done, blocked, error or clear
    \\  K: permission, question or auth
    \\  --hold-ms N: stay in the foreground N ms afterwards, so the record stays (P3's live script)
    \\
;

pub const Args = struct { report: Report, hold_ms: u32 = 0 };

/// The flags after "spike-osc". error.Usage for anything else, or without --state.
pub fn parseArgs(args: []const []const u8) error{Usage}!Args {
    var out: Args = .{ .report = .{ .state = .idle } };
    var have_state = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const flag = args[i];
        if (i + 1 >= args.len) return error.Usage;
        const value = args[i + 1];
        i += 1;
        if (std.mem.eql(u8, flag, "--state")) {
            out.report.state = std.meta.stringToEnum(State, value) orelse return error.Usage;
            have_state = true;
        } else if (std.mem.eql(u8, flag, "--kind")) {
            out.report.kind = std.meta.stringToEnum(Kind, value) orelse return error.Usage;
        } else if (std.mem.eql(u8, flag, "--msg")) {
            out.report.msg = value;
        } else if (std.mem.eql(u8, flag, "--id")) {
            out.report.id = value;
        } else if (std.mem.eql(u8, flag, "--hold-ms")) {
            out.hold_ms = std.fmt.parseInt(u32, value, 10) catch return error.Usage;
        } else return error.Usage;
    }
    if (!have_state) return error.Usage;
    return out;
}

/// pleroma spike-osc: writes format(..) to stdout, with nothing after it, then holds.
pub fn cli(gpa: std.mem.Allocator, args: []const []const u8) !u8 {
    const parsed = parseArgs(args) catch return usageError();
    const report = parsed.report;

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const seq = try format(arena_state.allocator(), report);

    const io = rt.io();
    const out = rt.stdout();
    // A console passes the sequence on to the terminal (Rex, through ConPTY) only with
    // virtual terminal processing on, and a parent such as cmd.exe may have left it off
    // (not verified here). Not a console (a pipe or a file): nothing to do.
    out.enableAnsiEscapeCodes(io) catch |err| switch (err) {
        error.Canceled => |e| return e,
        error.NotTerminalDevice, error.Unexpected => {},
    };
    var buf: [256]u8 = undefined;
    var w = out.writerStreaming(io, &buf);
    w.interface.writeAll(seq) catch return w.err orelse error.WriteFailed;
    w.interface.flush() catch return w.err orelse error.WriteFailed;
    if (parsed.hold_ms > 0) try io.sleep(.fromMilliseconds(parsed.hold_ms), .awake);
    return 0;
}

fn usageError() u8 {
    std.debug.print("{s}", .{usage});
    return 2;
}
