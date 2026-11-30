//! The Codex as Markdown. Pure: renders the files P2 writes under the shared
//! folder, and the tail that spawn and resume briefs carry. Times need a zone,
//! and core has no clock or zone, so every render takes the UTC offset.

const std = @import("std");
const model = @import("model.zig");
const state_mod = @import("state.zig");

const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const State = state_mod.State;
const Agent = state_mod.Agent;
const Entry = state_mod.Entry;

pub const RenderError = error{ OutOfMemory, UnknownAgent };

const no_entries = "_No entries yet._\n";

/// "codex/sabaoth/archon.md" or "codex/sabaoth/fix-auth.md". archon and index
/// are reserved slugs, so these never collide.
pub fn relPath(arena: Allocator, agent: *const Agent) ![]u8 {
    return switch (agent.role) {
        .archon => std.fmt.allocPrint(arena, "codex/{s}/archon.md", .{agent.id}),
        .familiar => std.fmt.allocPrint(arena, "codex/{s}/{s}.md", .{ agent.archon.?, agent.name }),
        .aeon => std.fmt.allocPrint(arena, "codex/aeons/{s}.md", .{agent.id}),
    };
}

/// The Aeons' index: every Aeon in one table, beside their files.
pub const aeons_index_rel_path = "codex/aeons/index.md";

pub fn indexRelPath(arena: Allocator, archon_id: []const u8) ![]u8 {
    return std.fmt.allocPrint(arena, "codex/{s}/index.md", .{archon_id});
}

/// "YYYY-MM-DD HH:MM" in the zone at utc_offset_min, seconds dropped. A time
/// before 1970 once the offset is applied reads as 1970-01-01 00:00.
pub fn formatTime(buf: *[16]u8, ms: i64, utc_offset_min: i16) []const u8 {
    const local_ms = ms +| @as(i64, utc_offset_min) * std.time.ms_per_min;
    const secs: u64 = if (local_ms < 0) 0 else @intCast(@divFloor(local_ms, std.time.ms_per_s));
    const es: std.time.epoch.EpochSeconds = .{ .secs = secs };
    const year_day = es.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day_secs = es.getDaySeconds();
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}", .{
        year_day.year,
        month_day.month.numeric(),
        month_day.day_index + 1,
        day_secs.getHoursIntoDay(),
        day_secs.getMinutesIntoHour(),
    }) catch unreachable; // 16 bytes hold every year up to 9999
}

pub fn renderAgent(arena: Allocator, state: *const State, agent_id: []const u8, utc_offset_min: i16) RenderError![]u8 {
    const agent = state.get(agent_id) orelse return error.UnknownAgent;
    var aw: Writer.Allocating = .init(arena);
    writeAgent(&aw.writer, arena, state, agent, utc_offset_min) catch |err| return mapWriteError(err);
    return aw.written();
}

/// An allocating Writer fails only when it runs out of memory.
fn mapWriteError(_: anytype) error{OutOfMemory} {
    return error.OutOfMemory;
}

fn writeAgent(w: *Writer, arena: Allocator, state: *const State, agent: *const Agent, utc_offset_min: i16) !void {
    try w.print("# Codex · {s}\n\n", .{agent.name});
    switch (agent.role) {
        .familiar => {
            const owner_id = agent.archon.?;
            const owner = if (state.get(owner_id)) |o| o.name else owner_id;
            try w.print("Familiar of {s} · ", .{owner});
            try writeRunsOn(w, agent);
            try w.print(" · {s}\n\n", .{model.stateWord(agent.state)});
        },
        .archon => {
            try w.writeAll("Archon · ");
            if (agent.goal) |g| {
                try w.writeAll("goal: ");
                try writeOneLine(w, g);
                try w.writeAll(" · ");
            }
            try w.print("{s}\n\n", .{model.stateWord(agent.state)});
        },
        .aeon => {
            const job = if (model.aeonById(agent.id)) |k| k.job else "Aeon";
            try w.print("Aeon · {s} · {s}\n\n", .{ job, model.stateWord(agent.state) });
        },
    }
    const entries = try state.codexOfAgent(arena, agent.id);
    if (entries.len == 0) return w.writeAll(no_entries);
    for (entries) |e| {
        var buf: [16]u8 = undefined;
        try w.print("- {s} · {s} · ", .{ formatTime(&buf, e.ts, utc_offset_min), @tagName(e.kind) });
        try writeText(w, e.text);
        try w.writeByte('\n');
    }
}

pub fn renderIndex(arena: Allocator, state: *const State, archon_id: []const u8, utc_offset_min: i16) RenderError![]u8 {
    const archon = state.get(archon_id) orelse return error.UnknownAgent;
    var aw: Writer.Allocating = .init(arena);
    writeIndex(&aw.writer, arena, state, archon, utc_offset_min) catch |err| return mapWriteError(err);
    return aw.written();
}

fn writeIndex(w: *Writer, arena: Allocator, state: *const State, archon: *const Agent, utc_offset_min: i16) !void {
    try w.print("# Codex · {s}\n\n", .{archon.name});
    if (archon.goal) |g| {
        try w.writeAll("Goal: ");
        try writeOneLine(w, g);
        try w.writeAll("\n\n");
    }
    try w.writeAll("| Agent | Runs on | State | Entries | Last entry |\n|---|---|---|---|---|\n");
    try writeRow(w, arena, state, archon, "archon", utc_offset_min);
    for (try state.familiarsOf(arena, archon.id)) |f| {
        try writeRow(w, arena, state, f, f.name, utc_offset_min);
    }
}

pub fn renderAeonIndex(arena: Allocator, state: *const State, utc_offset_min: i16) RenderError![]u8 {
    var aw: Writer.Allocating = .init(arena);
    writeAeonIndex(&aw.writer, arena, state, utc_offset_min) catch |err| return mapWriteError(err);
    return aw.written();
}

fn writeAeonIndex(w: *Writer, arena: Allocator, state: *const State, utc_offset_min: i16) !void {
    try w.writeAll("# Codex · Aeons\n\n| Aeon | Runs on | State | Entries | Last entry |\n|---|---|---|---|---|\n");
    for (try state.aeons(arena)) |a| try writeRow(w, arena, state, a, a.id, utc_offset_min);
}

fn writeRow(w: *Writer, arena: Allocator, state: *const State, agent: *const Agent, file: []const u8, utc_offset_min: i16) !void {
    try w.print("| [{s}]({s}.md) | ", .{ agent.name, file });
    try writeRunsOn(w, agent);
    const entries = try state.codexOfAgent(arena, agent.id);
    try w.print(" | {s} | {d} | ", .{ model.stateWord(agent.state), entries.len });
    if (entries.len == 0) {
        try w.writeAll("–");
    } else {
        const last = entries[entries.len - 1];
        var buf: [16]u8 = undefined;
        try w.print("{s} {s}", .{ formatTime(&buf, last.ts, utc_offset_min), @tagName(last.kind) });
    }
    try w.writeAll(" |\n");
}

/// The last max_entries entries of the Archon's whole tree, oldest first.
pub fn renderTail(arena: Allocator, state: *const State, archon_id: []const u8, max_entries: usize, utc_offset_min: i16) RenderError![]u8 {
    if (state.get(archon_id) == null) return error.UnknownAgent;
    const entries = try state.codexOf(arena, archon_id);
    var aw: Writer.Allocating = .init(arena);
    writeTail(&aw.writer, state, entries, max_entries, utc_offset_min) catch |err| return mapWriteError(err);
    return aw.written();
}

fn writeTail(w: *Writer, state: *const State, entries: []const *const Entry, max_entries: usize, utc_offset_min: i16) !void {
    if (entries.len == 0) return w.writeAll("## Codex so far\n\n" ++ no_entries);
    const shown = entries[entries.len -| max_entries..];
    if (shown.len == entries.len) {
        try w.print("## Codex so far ({d} entries)\n\n", .{entries.len});
    } else {
        try w.print("## Codex so far (last {d} of {d})\n\n", .{ shown.len, entries.len });
    }
    for (shown) |e| {
        const who = if (state.get(e.agent)) |a| a.name else e.agent;
        var buf: [16]u8 = undefined;
        try w.print("- {s} · {s} · {s} · ", .{ formatTime(&buf, e.ts, utc_offset_min), who, @tagName(e.kind) });
        try writeText(w, e.text);
        try w.writeByte('\n');
    }
}

/// "claude" or the custom harness name (fallback "custom").
fn writeRunsOn(w: *Writer, agent: *const Agent) !void {
    if (agent.kind == .custom) {
        if (agent.harness) |h| {
            try w.writeAll(h);
            return;
        }
    }
    try w.writeAll(@tagName(agent.kind));
}

/// Entry text after its prefix: trailing whitespace trimmed, and every line
/// after the first indented by two spaces (an empty line stays empty). "\r\n",
/// "\r" and "\n" all end a line, as in CommonMark, so nothing an agent writes
/// can start a line at column 0.
fn writeText(w: *Writer, text: []const u8) !void {
    const trimmed = std.mem.trimEnd(u8, text, " \t\r\n");
    var lines: LineIterator = .{ .text = trimmed };
    var first = true;
    while (lines.next()) |l| {
        if (!first) {
            try w.writeByte('\n');
            if (l.len > 0) try w.writeAll("  ");
        }
        try w.writeAll(l);
        first = false;
    }
}

/// Splits on "\r\n", "\r" and "\n".
const LineIterator = struct {
    text: []const u8,
    pos: usize = 0,
    done: bool = false,

    fn next(it: *LineIterator) ?[]const u8 {
        if (it.done) return null;
        const start = it.pos;
        while (it.pos < it.text.len) : (it.pos += 1) {
            const c = it.text[it.pos];
            if (c == '\n' or c == '\r') {
                const line = it.text[start..it.pos];
                it.pos += if (c == '\r' and it.pos + 1 < it.text.len and it.text[it.pos + 1] == '\n') 2 else 1;
                return line;
            }
        }
        it.done = true;
        return it.text[start..];
    }
};

/// Header text: every line break ("\r\n", "\r" or "\n") becomes one space.
fn writeOneLine(w: *Writer, text: []const u8) !void {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    var lines: LineIterator = .{ .text = trimmed };
    var first = true;
    while (lines.next()) |l| {
        if (!first) try w.writeByte(' ');
        try w.writeAll(l);
        first = false;
    }
}
