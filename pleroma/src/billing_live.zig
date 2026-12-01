//! Task 14's live script (zig build live-billing), never part of zig build test. An API Familiar end
//! to end on real Claude Code under a scratch serve: headless on the user's API key, mail by each
//! route, the tally, background work, a forced refusal and the switch back to the subscription in
//! the same conversation, and a refusal on a first turn. It costs real API money: Haiku at low
//! effort, under $0.50 across every attempt.
//!
//! - The scratch serve has agents on and its own data folder, <scratch>\data. The fake Archon
//!   (cmd /k under pleroma exec) types CLI lines into its own pleroma-test-* tab.
//! - The key is never read. <scratch>\data\anthropic-api.key is a hard link to the user's
//!   %LocalAppData%\pleroma\anthropic-api.key. Step 5 deletes the link and creates a new file with
//!   a dummy key in its place, exclusively, so it can never write through a surviving link. A
//!   defer deletes whatever is at that path: only ever the link or the dummy. The user's key is
//!   stat-ed (size and last write, without opening it) before and after.
//! - Spend is kept in <scratch>\billing-ledger.txt across attempts, since setup clears the data
//!   folder. A run stops once the ledger and this run pass $0.40, and a full run refuses to start
//!   once the ledger holds $0.30. Delete the ledger by hand to start the count again.
//! - Step 4's stream facts come from a probe: claude -p with the runner's flags, model and effort,
//!   read directly, since the runner shows no system lines and serve logs no reports. The probe's
//!   lines are replayed through billing/stream.zig to get the reports the runner would send.
//! - PLEROMA_LIVE_BILLING_FREE=1 spends no API money: step 8 with a dummy key and no link, then
//!   step 2's mail routes rehearsed on broke once it is back on the subscription, and the probe
//!   run on the subscription. Both use some of the user's subscription. PLEROMA_LIVE_BILLING_DRY=1
//!   only builds the script. A bare zig build live-billing is the paid run.
//! - Checks go to <scratch>\billing-report.txt (billing-report-free.txt in free mode) after every
//!   step, and the run's events, log, probe stream and runner tab are copied to
//!   <scratch>\evidence\<mode>-<start>. A failed setup step stops the run; a failed check is
//!   recorded and the run goes on. PLEROMA_LIVE_SCRATCH overrides the scratch folder.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const rt = @import("rt.zig");
const paths = @import("paths.zig");
const run = @import("rex/run.zig");
const cli = @import("rex/cli.zig");
const rx = @import("rex/rex.zig");
const model = @import("core/model.zig");
const store = @import("server/store.zig");
const testkit = @import("server/testkit.zig");
const stream = @import("billing/stream.zig");
const runner = @import("billing/runner.zig");

const io = std.testing.io;
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const page = std.heap.page_allocator;
/// Thread-safe: the probe's reader thread allocates too.
const shared_gpa = std.heap.smp_allocator;

const archon_id = "astaphaios";
const archon_name = "Astaphaios";
const archon_label = "pleroma-test-Archon Astaphaios";
const paid_slug = "paid";
const broke_slug = "broke";
const paid_id = archon_id ++ "/" ++ paid_slug;
const broke_id = archon_id ++ "/" ++ broke_slug;
const live_model = "claude-haiku-5-5";
const live_effort = "low";
const config_json = "{\"api_billing\":{\"enabled\":true,\"budget_usd\":0.5}}\n";
/// The run stops once the ledger and this run pass it.
const stop_usd: f64 = 0.40;
/// A full run refuses to start once the ledger holds this much.
const refuse_usd: f64 = 0.30;
const dummy_key = "sk-ant-api03-pleroma-live-dummy-not-a-key";
/// The code word the paid Familiar's brief tells it to remember. Step 1 takes it out of the
/// brief file, so only the conversation still holds it at step 7.
const remember = "ZEBRA-42";
const last_line = "LAST-LINE-OKAPI-77";
const moved_prompt = "Pleroma: you were moved from the API key to the subscription";

const Check = struct { name: []const u8, ok: bool, detail: []const u8 };
const Bound = struct { session: []const u8, window: []const u8, block: []const u8 };
const Typed = struct { ok: bool, out: []const u8 };
const Waited = struct { ok: bool, why: []const u8 };
const LogLine = struct { ms: i64, msg: []const u8 };
const Ev = struct { seq: u64 = 0, ts: i64 = 0, ev: std.json.Value = .null };
const Fam = struct { id: []const u8, state: []const u8, unread: usize = 0, billing: ?[]const u8 = null, api_cost_usd: ?f64 = null };
const Arch = struct { id: []const u8, state: []const u8, unread: usize = 0, familiars: []const Fam = &.{} };
const View = struct { archons: []const Arch = &.{} };
const Win = struct { window_id: []const u8, label: []const u8 = "" };
const BillingView = struct { enabled: bool = false, spent_usd: f64 = 0, budget_usd: f64 = 0 };
/// A mail the fake Archon sent: its seq and time in events.jsonl.
const Sent = struct { seq: u64 = 0, ts: i64 = 0 };
const Route = enum { post_tool, stop_hold, nudge, unknown };
/// The user's key file's size and last write, from its attributes: the file is never opened.
const KeyStat = struct { size: u64, written: u64 };

const FileTime = extern struct { low: u32, high: u32 };
const FileAttributeData = extern struct { attributes: u32, created: FileTime, accessed: FileTime, written: FileTime, size_high: u32, size_low: u32 };
extern "kernel32" fn GetFileAttributesExW(name: [*:0]const u16, level: c_int, info: *FileAttributeData) callconv(.winapi) std.os.windows.BOOL;
extern "kernel32" fn CreateHardLinkW(name: [*:0]const u16, existing: [*:0]const u16, attributes: ?*anyopaque) callconv(.winapi) std.os.windows.BOOL;
extern "kernel32" fn WaitForSingleObject(handle: std.os.windows.HANDLE, ms: std.os.windows.DWORD) callconv(.winapi) std.os.windows.DWORD;

fn sleepMs(ms: u32) void {
    io.sleep(.fromMilliseconds(ms), .awake) catch {};
}

fn nowMs() i64 {
    return std.Io.Clock.real.now(io).toMilliseconds();
}

fn has(haystack: []const u8, needle: []const u8) bool {
    return std.mem.find(u8, haystack, needle) != null;
}

/// Agents write freely, so their text is matched ignoring ASCII case.
fn hasI(haystack: []const u8, needle: []const u8) bool {
    return std.ascii.findIgnoreCase(haystack, needle) != null;
}

fn oneOf(s: []const u8, list: []const []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, s, x)) return true;
    return false;
}

fn exists(p: []const u8) bool {
    Dir.cwd().access(io, p, .{}) catch return false;
    return true;
}

/// A file's bytes, or null when it is missing or empty. Never given the key's path.
fn readSmall(a: Allocator, p: []const u8) ?[]const u8 {
    const t = Dir.cwd().readFileAlloc(io, p, a, .limited(16 << 20)) catch return null;
    return if (t.len == 0) null else t;
}

fn tail(s: []const u8, n: usize) []const u8 {
    return if (s.len > n) s[s.len - n ..] else s;
}

fn trim(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \r\n");
}

fn lower(a: Allocator, s: []const u8) []const u8 {
    return std.ascii.allocLowerString(a, s) catch s;
}

fn secs(ms: i64) f64 {
    return @as(f64, @floatFromInt(ms)) / 1000.0;
}

/// The file's size and last write, from GetFileAttributesExW, which opens nothing.
fn keyStat(p: []const u8) ?KeyStat {
    var buf: [1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    const w = std.unicode.wtf8ToWtf16LeAllocZ(fba.allocator(), p) catch return null;
    var d: FileAttributeData = undefined;
    if (GetFileAttributesExW(w.ptr, 0, &d) == .FALSE) return null;
    return .{ .size = (@as(u64, d.size_high) << 32) | d.size_low, .written = (@as(u64, d.written.high) << 32) | d.written.low };
}

/// A FILETIME (100 ns since 1601) as Unix milliseconds.
fn fileTimeMs(ft: u64) i64 {
    return @as(i64, @intCast(ft / 10_000)) - 11_644_473_600_000;
}

/// The event's payload when its tag is tag.
fn payload(e: Ev, tag: []const u8) ?std.json.ObjectMap {
    if (e.ev != .object) return null;
    const v = e.ev.object.get(tag) orelse return null;
    return if (v == .object) v.object else null;
}

fn str(o: std.json.ObjectMap, key: []const u8) []const u8 {
    const v = o.get(key) orelse return "";
    return if (v == .string) v.string else "";
}

/// The first mail from from whose text contains needle.
fn mailFrom(evs: []const Ev, from: []const u8, needle: []const u8) ?Ev {
    for (evs) |e| if (payload(e, "mail_sent")) |m| {
        if (std.mem.eql(u8, str(m, "from"), from) and hasI(str(m, "text"), needle)) return e;
    };
    return null;
}

/// The first mail from from to to whose text contains needle.
fn mailFromTo(evs: []const Ev, from: []const u8, to: []const u8, needle: []const u8) ?Ev {
    for (evs) |e| if (payload(e, "mail_sent")) |m| {
        if (std.mem.eql(u8, str(m, "from"), from) and std.mem.eql(u8, str(m, "to"), to) and hasI(str(m, "text"), needle)) return e;
    };
    return null;
}

/// The cause of agent's first move to state to after seq, or null.
fn causeOf(evs: []const Ev, agent: []const u8, to: []const u8, after: u64) ?[]const u8 {
    for (evs) |e| if (e.seq > after) if (payload(e, "state_changed")) |s| {
        if (std.mem.eql(u8, str(s, "agent"), agent) and std.mem.eql(u8, str(s, "to"), to)) return str(s, "cause");
    };
    return null;
}

/// The seq of agent's first move to state to with cause cause after seq, or null.
fn seqOfCause(evs: []const Ev, agent: []const u8, to: []const u8, cause: []const u8, after: u64) ?u64 {
    for (evs) |e| if (e.seq > after) if (payload(e, "state_changed")) |s| {
        if (std.mem.eql(u8, str(s, "agent"), agent) and std.mem.eql(u8, str(s, "to"), to) and std.mem.eql(u8, str(s, "cause"), cause)) return e.seq;
    };
    return null;
}

fn seqOf(evs: []const Ev, agent: []const u8, to: []const u8, after: u64) ?u64 {
    for (evs) |e| if (e.seq > after) if (payload(e, "state_changed")) |s| {
        if (std.mem.eql(u8, str(s, "agent"), agent) and std.mem.eql(u8, str(s, "to"), to)) return e.seq;
    };
    return null;
}

/// The first event tagged tag for agent after seq.
fn eventAfter(evs: []const Ev, tag: []const u8, agent: []const u8, after: u64) ?Ev {
    for (evs) |e| if (e.seq > after) if (payload(e, tag)) |o| {
        if (std.mem.eql(u8, str(o, "agent"), agent)) return e;
    };
    return null;
}

fn lastSeq(evs: []const Ev) u64 {
    return if (evs.len == 0) 0 else evs[evs.len - 1].seq;
}

/// The runner's "· turn ended · $0.0123 · ..." lines (and background ones) in a capture: how
/// many, and the sum of their amounts.
fn turnCosts(text: []const u8) struct { n: usize, sum: f64 } {
    var n: usize = 0;
    var sum: f64 = 0;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trimStart(u8, raw, " ");
        if (!std.mem.startsWith(u8, line, "· turn ended · $") and !std.mem.startsWith(u8, line, "· background turn ended · $")) continue;
        const at = std.mem.findScalar(u8, line, '$') orelse continue;
        var end = at + 1;
        while (end < line.len and (std.ascii.isDigit(line[end]) or line[end] == '.')) end += 1;
        const v = std.fmt.parseFloat(f64, line[at + 1 .. end]) catch continue;
        n += 1;
        sum += v;
    }
    return .{ .n = n, .sum = sum };
}

/// The last "· background turn ended" line in a capture, and whether the runner line before it
/// is a "· turn ended" with no typed line ("> ") between.
fn backgroundAfterTurn(text: []const u8) struct { ok: bool, why: []const u8 } {
    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(page);
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| lines.append(page, std.mem.trimEnd(u8, raw, " \r")) catch return .{ .ok = false, .why = "out of memory" };
    var i = lines.items.len;
    const bg: usize = while (i > 0) : (i -= 1) {
        if (std.mem.startsWith(u8, lines.items[i - 1], "· background turn ended")) break i - 1;
    } else return .{ .ok = false, .why = "no \"· background turn ended\" line" };
    var j = bg;
    while (j > 0) : (j -= 1) {
        const l = lines.items[j - 1];
        if (std.mem.startsWith(u8, l, "> ")) return .{ .ok = false, .why = "a typed line came between the turn's end and the background result" };
        if (std.mem.startsWith(u8, l, "· turn ended")) return .{ .ok = true, .why = "· turn ended, then · background turn ended, with no typed line between" };
    }
    return .{ .ok = false, .why = "no \"· turn ended\" line before it" };
}

// ---- the probe (step 4) -------------------------------------------------------

/// One line of the probe: a message the script sent, or a line of claude's stdout.
const ProbeItem = struct { ms: i64, sent: bool, text: []const u8 };
/// owned: a subagent's own task (owned_by_subagent), not the main agent's background work.
const Kind = struct { type: []const u8 = "", subtype: []const u8 = "", owned: bool = false };

const Probe = struct {
    mutex: std.Io.Mutex = .init,
    items: std.ArrayList(ProbeItem) = .empty,
    ended: bool = false,
    t0: i64,

    fn add(p: *Probe, sent: bool, text: []const u8) void {
        const copy = shared_gpa.dupe(u8, text) catch return;
        p.mutex.lockUncancelable(io);
        defer p.mutex.unlock(io);
        p.items.append(shared_gpa, .{ .ms = nowMs() - p.t0, .sent = sent, .text = copy }) catch shared_gpa.free(copy);
    }

    /// Appends the items from index from on to out. Their texts stay owned by the Probe.
    fn takeFrom(p: *Probe, a: Allocator, from: usize, out: *std.ArrayList(ProbeItem)) bool {
        p.mutex.lockUncancelable(io);
        defer p.mutex.unlock(io);
        if (from < p.items.items.len) out.appendSlice(a, p.items.items[from..]) catch {};
        return p.ended;
    }

    fn deinit(p: *Probe) void {
        for (p.items.items) |it| shared_gpa.free(it.text);
        p.items.deinit(shared_gpa);
    }
};

/// The probe's reader thread: claude's stdout, line by line, until it ends.
fn probeReader(p: *Probe, out: std.Io.File) void {
    defer {
        p.mutex.lockUncancelable(io);
        p.ended = true;
        p.mutex.unlock(io);
    }
    var buf: [64 * 1024]u8 = undefined;
    var file_reader = out.readerStreaming(io, &buf);
    const r = &file_reader.interface;
    var line: std.Io.Writer.Allocating = .init(shared_gpa);
    defer line.deinit();
    while (true) {
        line.clearRetainingCapacity();
        _ = r.streamDelimiterLimit(&line.writer, '\n', .limited(16 << 20)) catch |err| switch (err) {
            error.StreamTooLong => {
                _ = r.discardDelimiterInclusive('\n') catch return;
                continue;
            },
            error.ReadFailed, error.WriteFailed => return,
        };
        const at_end = if (r.takeByte()) |_| false else |_| true;
        var text = line.written();
        if (std.mem.endsWith(u8, text, "\r")) text = text[0 .. text.len - 1];
        if (text.len != 0) p.add(false, text);
        if (at_end) return;
    }
}

fn kindOf(a: Allocator, text: []const u8) Kind {
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}) catch return .{ .type = "(not json)" };
    if (v != .object) return .{ .type = "(not an object)" };
    const owned = if (v.object.get("owned_by_subagent")) |o| o == .bool and o.bool else false;
    return .{ .type = str(v.object, "type"), .subtype = str(v.object, "subtype"), .owned = owned };
}

/// The probe as the script drives it: the items so far, their kinds, and counts.
const ProbeRun = struct {
    p: *Probe,
    child: *std.process.Child,
    a: Allocator,
    items: std.ArrayList(ProbeItem) = .empty,
    kinds: std.ArrayList(Kind) = .empty,
    results: usize = 0,
    starts: usize = 0,
    notes: usize = 0,
    /// task_notifications of the main agent's own background tasks.
    outer_notes: usize = 0,
    ended: bool = false,

    fn sync(r: *ProbeRun) void {
        r.ended = r.p.takeFrom(r.a, r.items.items.len, &r.items);
        while (r.kinds.items.len < r.items.items.len) {
            const it = r.items.items[r.kinds.items.len];
            const k: Kind = if (it.sent) .{ .type = "sent" } else kindOf(r.a, it.text);
            r.kinds.append(r.a, k) catch return;
            if (std.mem.eql(u8, k.type, "result")) r.results += 1;
            if (std.mem.eql(u8, k.type, "system") and std.mem.eql(u8, k.subtype, "task_started")) r.starts += 1;
            if (std.mem.eql(u8, k.type, "system") and std.mem.eql(u8, k.subtype, "task_notification")) {
                r.notes += 1;
                if (!k.owned) r.outer_notes += 1;
            }
        }
    }

    fn send(r: *ProbeRun, text: []const u8) void {
        const json = std.json.Stringify.valueAlloc(r.a, .{ .type = "user", .message = .{ .role = "user", .content = text } }, .{}) catch return;
        r.p.add(true, text);
        if (r.child.stdin) |f| {
            f.writeStreamingAll(io, json) catch {};
            f.writeStreamingAll(io, "\n") catch {};
        }
        r.sync();
    }

    /// Until there are n results, or ms run out (false), or claude's stdout ends.
    fn waitResults(r: *ProbeRun, n: usize, ms: u32) bool {
        const start = nowMs();
        while (nowMs() - start < ms) : (sleepMs(100)) {
            r.sync();
            if (r.results >= n) return true;
            if (r.ended) return false;
        }
        return false;
    }

    /// Until the main agent's background tasks have sent n task_notifications in all.
    fn waitOuterNotes(r: *ProbeRun, n: usize, ms: u32) bool {
        const start = nowMs();
        while (nowMs() - start < ms) : (sleepMs(50)) {
            r.sync();
            if (r.outer_notes >= n) return true;
            if (r.ended) return false;
        }
        return false;
    }
};

/// What the runner would report for each result of the probe, in order: the probe's items
/// replayed through billing/stream.zig, the sent ones as user messages.
const Replayed = struct { item: usize, background: bool, unprompted: bool, cost_musd: ?u64 };

fn replay(a: Allocator, items: []const ProbeItem) []const Replayed {
    var s: stream.Stream = .{};
    var out: std.ArrayList(Replayed) = .empty;
    for (items, 0..) |it, i| {
        if (it.sent) {
            _ = s.userMessage(a, it.text) catch continue;
            continue;
        }
        const o = s.onLine(a, it.text) catch continue;
        const rep = o.report orelse continue;
        switch (rep) {
            .result => |res| out.append(a, .{ .item = i, .background = res.background, .unprompted = res.unprompted, .cost_musd = res.cost_musd }) catch {},
            else => {},
        }
    }
    return out.items;
}

fn replayedAt(reps: []const Replayed, item: usize) ?Replayed {
    for (reps) |r| if (r.item == item) return r;
    return null;
}

/// One result line, short: its text, cost, turns and every field that may tell the order.
fn resultSummary(a: Allocator, text: []const u8) []const u8 {
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}) catch return "(not json)";
    if (v != .object) return "(not an object)";
    var w: std.Io.Writer.Allocating = .init(a);
    const result_text = str(v.object, "result");
    const one = std.mem.replaceOwned(u8, a, tail(result_text, 60), "\n", " ") catch "";
    w.writer.print("\"{s}\"", .{one}) catch {};
    if (v.object.get("total_cost_usd")) |c| w.writer.print(", total_cost_usd {f}", .{std.json.fmt(c, .{})}) catch {};
    if (v.object.get("is_error")) |c| w.writer.print(", is_error {f}", .{std.json.fmt(c, .{})}) catch {};
    if (v.object.get("num_turns")) |c| w.writer.print(", num_turns {f}", .{std.json.fmt(c, .{})}) catch {};
    var it = v.object.iterator();
    while (it.next()) |e| {
        const k = e.key_ptr.*;
        if (has(k, "index") or has(k, "queue") or has(k, "turn_count")) w.writer.print(", {s} {f}", .{ k, std.json.fmt(e.value_ptr.*, .{}) }) catch {};
    }
    return w.written();
}

/// A result line's text; "" when it has none.
fn resultText(a: Allocator, text: []const u8) []const u8 {
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}) catch return "";
    if (v != .object) return "";
    return str(v.object, "result");
}

/// The result line's top-level keys, in order.
fn resultKeys(a: Allocator, text: []const u8) []const u8 {
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}) catch return "";
    if (v != .object) return "";
    return std.mem.join(a, ",", v.object.keys()) catch "";
}

fn totalCost(a: Allocator, text: []const u8) ?f64 {
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}) catch return null;
    if (v != .object) return null;
    const c = v.object.get("total_cost_usd") orelse return null;
    return switch (c) {
        .float => |f| f,
        .integer => |i| @floatFromInt(i),
        else => null,
    };
}

const probe_a = "Use the Agent tool with run_in_background set to true and subagent_type general-purpose. Tell the subagent to run the Bash command sleep 15, then read big.txt in this folder and report its last line. Don't wait for it: as soon as it has started, reply with the single word started and end your turn. When it reports back, reply with the line it found and nothing else.";
const probe_b = "Do the same again with a new background subagent (Agent tool, run_in_background true, general-purpose): it runs sleep 15, then reports line 1000 of big.txt. Don't wait for it: as soon as it has started, reply with the single word started and end your turn. When it reports back, reply with the line it found and nothing else.";
const probe_c = "Reply with the single word ping.";
const probe_d = "Reply with the single word pong.";

// ---- the run ------------------------------------------------------------------

const Live = struct {
    arena_state: std.heap.ArenaAllocator,
    runner: run.ProcessRunner = .{},
    client: cli.RexCli = undefined,
    rex_path: []const u8 = "",
    claude: []const u8 = "",
    scratch: []const u8 = "",
    exe: []const u8 = "",
    data: []const u8 = "",
    live: []const u8 = "",
    probe_dir: []const u8 = "",
    report_path: []const u8 = "",
    ledger_path: []const u8 = "",
    /// %LocalAppData%\pleroma\anthropic-api.key: stat-ed and linked to, never opened.
    user_key: []const u8 = "",
    /// <data>\anthropic-api.key: the hard link, then the dummy.
    key_path: []const u8 = "",
    key_before: ?KeyStat = null,
    port: u16 = 0,
    admin: []const u8 = "",
    t0: i64 = 0,
    checks: std.ArrayList(Check) = .empty,
    notes: std.ArrayList([]const u8) = .empty,
    labels: std.StringArrayHashMapUnmanaged(void) = .empty,
    inbox: std.ArrayList(u8) = .empty,
    /// The Archon's session and block.
    session: []const u8 = "",
    block: []const u8 = "",
    typed: u32 = 0,
    serve: ?std.process.Child = null,
    serve_reaped: bool = false,
    /// PLEROMA_LIVE_BILLING_FREE=1: only step 8, with a dummy key and no link.
    free: bool = false,
    /// What earlier attempts spent, from the ledger, and the ledger's lines.
    previous_usd: f64 = 0,
    ledger_prev: []const u8 = "",
    tally_usd: f64 = 0,
    probe_usd: f64 = 0,
    stopped: ?[]const u8 = null,
    /// The paid Familiar's first launch's session id, and its runner tab.
    paid_session: []const u8 = "",
    paid_tab: Bound = .{ .session = "", .window = "", .block = "" },

    fn init(self: *Live) !void {
        self.* = .{ .arena_state = .init(page) };
        const a = self.mem();
        const env = rt.env();
        const s = env.get("PLEROMA_LIVE_SCRATCH") orelse "";
        self.scratch = if (s.len > 0) try a.dupe(u8, s) else blk: {
            const base = env.get("TEMP") orelse env.get("TMPDIR") orelse env.get("TMP") orelse "/tmp";
            break :blk try std.fs.path.join(a, &.{ base, "pleroma-billing-scratch" });
        };
        self.free = std.mem.eql(u8, env.get("PLEROMA_LIVE_BILLING_FREE") orelse "", "1");
        self.rex_path = try paths.rexPath(a, env);
        self.client = .{ .runner = self.runner.runner(), .rex_path = self.rex_path };
        const claude_env = env.get("PLEROMA_CLAUDE") orelse "";
        self.claude = if (claude_env.len > 0) try a.dupe(u8, claude_env) else try std.fs.path.join(a, &.{ env.get("USERPROFILE") orelse return error.UserProfileNotSet, ".local", "bin", "claude.exe" });
        self.exe = try self.path(&.{ "bin", "pleroma-billing.exe" });
        self.data = try self.path(&.{"data"});
        self.live = try self.path(&.{"live"});
        self.probe_dir = try self.path(&.{"probe"});
        self.report_path = try self.path(&.{if (self.free) "billing-report-free.txt" else "billing-report.txt"});
        self.ledger_path = try self.path(&.{"billing-ledger.txt"});
        self.user_key = try std.fs.path.join(a, &.{ env.get("LOCALAPPDATA") orelse return error.LocalAppDataNotSet, "pleroma", "anthropic-api.key" });
        self.key_path = try std.fs.path.join(a, &.{ self.data, "anthropic-api.key" });
        // The run deletes key_path: it must never be the user's key or in the user's data folder.
        const user_data = std.fs.path.dirname(self.user_key) orelse return error.BadKeyPath;
        if (std.ascii.findIgnoreCase(self.data, user_data) != null or std.ascii.eqlIgnoreCase(self.key_path, self.user_key)) return error.ScratchInTheUsersData;
        if (env.get("PLEROMA_DATA")) |real| if (std.ascii.eqlIgnoreCase(trim(real), self.data)) return error.ScratchIsPleromaData;
        self.t0 = nowMs();
    }

    fn deinit(self: *Live) void {
        self.writeReport();
        std.debug.print("report: {s}\n", .{self.report_path});
        self.arena_state.deinit();
    }

    fn mem(self: *Live) Allocator {
        return self.arena_state.allocator();
    }

    fn path(self: *Live, parts: []const []const u8) ![]const u8 {
        var all: std.ArrayList([]const u8) = .empty;
        try all.append(self.mem(), self.scratch);
        try all.appendSlice(self.mem(), parts);
        return std.fs.path.join(self.mem(), all.items);
    }

    fn rex(self: *Live) rx.Rex {
        return self.client.rex();
    }

    // ---- the report ----------------------------------------------------------

    fn note(self: *Live, comptime fmt: []const u8, args: anytype) void {
        const body = std.fmt.allocPrint(self.mem(), fmt, args) catch return;
        const line = std.fmt.allocPrint(self.mem(), "[{d:.1} s] {s}", .{ secs(nowMs() - self.t0), body }) catch return;
        std.debug.print("{s}\n", .{line});
        self.notes.append(self.mem(), line) catch {};
        self.writeReport();
    }

    fn check(self: *Live, name: []const u8, ok: bool, comptime fmt: []const u8, args: anytype) void {
        const detail = std.fmt.allocPrint(self.mem(), fmt, args) catch "";
        self.checks.append(self.mem(), .{ .name = self.mem().dupe(u8, name) catch name, .ok = ok, .detail = detail }) catch {};
        self.note("{s} {s}: {s}", .{ if (ok) "PASS" else "FAIL", name, detail });
    }

    fn failed(self: *Live) usize {
        var n: usize = 0;
        for (self.checks.items) |c| if (!c.ok) {
            n += 1;
        };
        return n;
    }

    fn writeReport(self: *Live) void {
        var tmp = std.heap.ArenaAllocator.init(page);
        defer tmp.deinit();
        var out: std.Io.Writer.Allocating = .init(tmp.allocator());
        const w = &out.writer;
        w.print("Task 14 live run (zig build live-billing{s}): {d} checks, {d} failed\n", .{ if (self.free) ", free mode" else "", self.checks.items.len, self.failed() }) catch return;
        w.print("Spend: tally ${d:.4}, probe ${d:.4}, this run ${d:.4}; earlier attempts ${d:.4} (ledger); in all ${d:.4} of the $0.50 allowed\n", .{ self.tally_usd, self.probe_usd, self.tally_usd + self.probe_usd, self.previous_usd, self.previous_usd + self.tally_usd + self.probe_usd }) catch return;
        if (self.stopped) |why| w.print("STOPPED: {s}\n", .{why}) catch return;
        w.writeAll("\n") catch return;
        for (self.checks.items) |c| w.print("{s} {s}: {s}\n", .{ if (c.ok) "PASS" else "FAIL", c.name, c.detail }) catch return;
        w.print("\nLog:\n", .{}) catch return;
        for (self.notes.items) |n| w.print("{s}\n", .{n}) catch return;
        Dir.cwd().writeFile(io, .{ .sub_path = self.report_path, .data = out.written() }) catch {};
    }

    // ---- the ledger ----------------------------------------------------------

    /// The earlier attempts' lines, and the sum of their totals.
    fn readLedger(self: *Live) void {
        const text = readSmall(self.mem(), self.ledger_path) orelse "";
        self.ledger_prev = text;
        var sum: f64 = 0;
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |line| {
            const at = std.mem.find(u8, line, "total=") orelse continue;
            const rest = line[at + "total=".len ..];
            const end = std.mem.findScalar(u8, rest, ' ') orelse rest.len;
            sum += std.fmt.parseFloat(f64, rest[0..end]) catch 0;
        }
        self.previous_usd = sum;
    }

    fn writeLedger(self: *Live) void {
        var tmp = std.heap.ArenaAllocator.init(page);
        defer tmp.deinit();
        const text = std.fmt.allocPrint(tmp.allocator(), "{s}{d} {s} total={d:.6} tally={d:.6} probe={d:.6}\n", .{ self.ledger_prev, self.t0, if (self.free) "free" else "full", self.tally_usd + self.probe_usd, self.tally_usd, self.probe_usd }) catch return;
        Dir.cwd().writeFile(io, .{ .sub_path = self.ledger_path, .data = text }) catch {};
    }

    /// Reads the tally, writes the ledger, and stops the run once the spend passes stop_usd.
    fn spendOk(self: *Live, after: []const u8) bool {
        var tmp = std.heap.ArenaAllocator.init(page);
        defer tmp.deinit();
        if (self.billing(tmp.allocator())) |b| self.tally_usd = b.spent_usd else |_| {}
        self.writeLedger();
        const all = self.previous_usd + self.tally_usd + self.probe_usd;
        self.note("spend after {s}: tally ${d:.4}, probe ${d:.4}, earlier attempts ${d:.4}, in all ${d:.4}", .{ after, self.tally_usd, self.probe_usd, self.previous_usd, all });
        if (all <= stop_usd) return true;
        self.stopped = std.fmt.allocPrint(self.mem(), "the spend passed $0.40 after {s} (${d:.4} in all), so the run stopped there", .{ after, all }) catch "the spend passed $0.40";
        self.note("STOPPED: {s}", .{self.stopped.?});
        return false;
    }

    // ---- the key -------------------------------------------------------------

    fn keyBefore(self: *Live) void {
        self.key_before = keyStat(self.user_key);
        if (self.key_before) |k| {
            self.note("the user's key before the run (attributes only): size {d}, last write {d} (Unix ms; FILETIME {d})", .{ k.size, fileTimeMs(k.written), k.written });
        } else {
            self.note("the user's key before the run: no attributes for {s}", .{self.user_key});
        }
    }

    fn keyAfter(self: *Live) void {
        const after = keyStat(self.user_key);
        const same = self.key_before != null and after != null and self.key_before.?.size == after.?.size and self.key_before.?.written == after.?.written;
        const b = self.key_before orelse KeyStat{ .size = 0, .written = 0 };
        const x = after orelse KeyStat{ .size = 0, .written = 0 };
        self.check("the user's key file is unchanged (size and last write, from its attributes)", same, "before: size {d}, last write {d}; after: size {d}, last write {d}", .{ b.size, fileTimeMs(b.written), x.size, fileTimeMs(x.written) });
    }

    /// Creates the dummy key as a new file. Exclusive: when anything is still at the path, this
    /// fails rather than writing through it.
    fn writeDummy(self: *Live) !void {
        if (exists(self.key_path)) return error.KeyPathTaken;
        var f = try Dir.cwd().createFile(io, self.key_path, .{ .exclusive = true });
        defer f.close(io);
        try f.writeStreamingAll(io, dummy_key ++ "\n");
    }

    /// The link to the user's key, or (free mode) the dummy.
    fn placeKey(self: *Live) !void {
        if (exists(self.key_path)) return error.KeyPathTaken;
        if (self.free) {
            try self.writeDummy();
            return self.note("setup: free mode: {s} is a new file holding the dummy key; no link", .{self.key_path});
        }
        var buf: [4096]u8 = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&buf);
        const new_w = try std.unicode.wtf8ToWtf16LeAllocZ(fba.allocator(), self.key_path);
        const old_w = try std.unicode.wtf8ToWtf16LeAllocZ(fba.allocator(), self.user_key);
        if (CreateHardLinkW(new_w.ptr, old_w.ptr, null) == .FALSE) {
            std.debug.print("can't hard-link {s} to the user's key\n", .{self.key_path});
            return error.HardLinkFailed;
        }
        const k = keyStat(self.key_path);
        self.note("setup: {s} is a hard link to the user's key (never opened); its attributes say size {?d}", .{ self.key_path, if (k) |x| x.size else null });
    }

    /// Deletes whatever is at key_path, which is only ever the link or the dummy: deleting a
    /// link removes that name only.
    fn removeKey(self: *Live) void {
        if (!exists(self.key_path)) return;
        Dir.cwd().deleteFile(io, self.key_path) catch |err| return self.note("teardown: can't delete {s}: {t}", .{ self.key_path, err });
        self.note("teardown: deleted {s}; still there: {}", .{ self.key_path, exists(self.key_path) });
    }

    // ---- Rex -----------------------------------------------------------------

    fn rexRaw(self: *Live, a: Allocator, args: []const []const u8) ![]const u8 {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.append(a, self.rex_path);
        try argv.appendSlice(a, args);
        const r = try self.runner.runner().run(a, argv.items, null, rx.call_timeout_ms);
        if (r.code != 0) return error.RexFailed;
        return r.stdout;
    }

    fn capture(self: *Live, a: Allocator, b: Bound) []const u8 {
        if (b.block.len == 0) return "";
        return self.rexRaw(a, &.{ "capture", "-s", b.session, "-b", b.block, "--trim", "--unwrap" }) catch "";
    }

    /// The tab's capture once it holds needle, or the last one after ms. The runner prints a
    /// result's line after the report's round trip, so it can trail the OSC and the tally.
    fn captureWith(self: *Live, a: Allocator, b: Bound, needle: []const u8, ms: u32) []const u8 {
        const start = nowMs();
        while (true) : (sleepMs(500)) {
            const cap = self.capture(a, b);
            if (has(cap, needle) or nowMs() - start >= ms) return cap;
        }
    }

    /// Saves the runner tab's log (the runner's own lines and the model's text; no account
    /// line) for the record, before a pause closes the tab.
    fn saveRunnerTab(self: *Live) void {
        var tmp = std.heap.ArenaAllocator.init(page);
        defer tmp.deinit();
        const p = self.path(&.{"runner-tab.txt"}) catch return;
        Dir.cwd().writeFile(io, .{ .sub_path = p, .data = self.capture(tmp.allocator(), self.paid_tab) }) catch {};
        self.note("the runner's tab, as captured: {s}", .{p});
    }

    fn sessionsLabelled(self: *Live, a: Allocator, label: []const u8) ![]const []const u8 {
        const Ls = struct { sessions: []const struct { session_id: []const u8, label: []const u8 = "" } = &.{} };
        const ls = try std.json.parseFromSliceLeaky(Ls, a, try self.rexRaw(a, &.{ "ls", "--json" }), .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
        var out: std.ArrayList([]const u8) = .empty;
        for (ls.sessions) |s| if (std.mem.eql(u8, s.label, label)) try out.append(a, s.session_id);
        return out.items;
    }

    fn windows(self: *Live, a: Allocator, session: []const u8) ![]const Win {
        const Ls = struct { windows: []const Win = &.{} };
        const ls = try std.json.parseFromSliceLeaky(Ls, a, try self.rexRaw(a, &.{ "window", "ls", "-s", session, "--json" }), .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
        return ls.windows;
    }

    fn labelOf(self: *Live, a: Allocator, b: Bound) ?[]const u8 {
        const ws = self.windows(a, b.session) catch return null;
        for (ws) |w| if (std.mem.eql(u8, w.window_id, b.window)) return w.label;
        return null;
    }

    /// Records every new tab label in the Archon's session.
    fn sampleLabels(self: *Live, a: Allocator) void {
        if (self.session.len == 0) return;
        const ws = self.windows(a, self.session) catch return;
        for (ws) |w| {
            if (self.labels.contains(w.label)) continue;
            const copy = self.mem().dupe(u8, w.label) catch continue;
            self.labels.put(self.mem(), copy, {}) catch continue;
            self.note("label seen: {s}", .{copy});
        }
    }

    fn labelSeen(self: *Live, needle: []const u8) bool {
        for (self.labels.keys()) |k| if (has(k, needle)) return true;
        return false;
    }

    /// Kills each Archon session that wasn't there before the run.
    fn killNew(self: *Live, before: []const []const u8) void {
        var tmp = std.heap.ArenaAllocator.init(page);
        defer tmp.deinit();
        const now = self.sessionsLabelled(tmp.allocator(), archon_label) catch return;
        for (now) |id| {
            for (before) |b| {
                if (std.mem.eql(u8, b, id)) break;
            } else {
                self.rex().killSession(tmp.allocator(), id) catch {};
                self.note("teardown: killed session {s}", .{id});
            }
        }
    }

    // ---- the server ----------------------------------------------------------

    fn command(self: *Live, a: Allocator, cmd: anytype) !testkit.TestServer.Reply {
        const body = try std.json.Stringify.valueAlloc(a, .{ .command = cmd }, .{});
        return testkit.fetch(a, self.port, .POST, "/v1/command", self.admin, body);
    }

    fn view(self: *Live, a: Allocator) !View {
        const r = try testkit.fetch(a, self.port, .GET, "/v1/state", self.admin, null);
        if (r.status != 200) return error.StateFailed;
        return std.json.parseFromSliceLeaky(View, a, r.body, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    }

    fn billing(self: *Live, a: Allocator) !BillingView {
        const r = try testkit.fetch(a, self.port, .GET, "/v1/billing", self.admin, null);
        if (r.status != 200) return error.BillingFailed;
        return std.json.parseFromSliceLeaky(BillingView, a, r.body, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    }

    fn famOf(self: *Live, a: Allocator, id: []const u8) ?Fam {
        const v = self.view(a) catch return null;
        for (v.archons) |ar| for (ar.familiars) |f| {
            if (std.mem.eql(u8, f.id, id)) return f;
        };
        return null;
    }

    fn stateOf(self: *Live, a: Allocator, id: []const u8) ?[]const u8 {
        const v = self.view(a) catch return null;
        for (v.archons) |ar| {
            if (std.mem.eql(u8, ar.id, id)) return ar.state;
            for (ar.familiars) |f| if (std.mem.eql(u8, f.id, id)) return f.state;
        }
        return null;
    }

    fn events(self: *Live, a: Allocator) ![]const Ev {
        const p = try std.fs.path.join(a, &.{ self.data, "events.jsonl" });
        const text = readSmall(a, p) orelse return &.{};
        var out: std.ArrayList(Ev) = .empty;
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |line| {
            const l = trim(line);
            if (l.len == 0) continue;
            const e = std.json.parseFromSliceLeaky(Ev, a, l, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch continue;
            try out.append(a, e);
        }
        return out.items;
    }

    fn logText(self: *Live, a: Allocator) []const u8 {
        const p = std.fs.path.join(a, &.{ self.data, "pleroma.log" }) catch return "";
        return readSmall(a, p) orelse "";
    }

    /// "<ISO time> <level> <message>" lines, as messages with their time.
    fn logLines(self: *Live, a: Allocator) []const LogLine {
        var out: std.ArrayList(LogLine) = .empty;
        var it = std.mem.splitScalar(u8, self.logText(a), '\n');
        while (it.next()) |raw| {
            const line = trim(raw);
            const sp1 = std.mem.findScalar(u8, line, ' ') orelse continue;
            const rest = line[sp1 + 1 ..];
            const sp2 = std.mem.findScalar(u8, rest, ' ') orelse continue;
            out.append(a, .{ .ms = rx.rfc3339Ms(line[0..sp1]) catch 0, .msg = rest[sp2 + 1 ..] }) catch {};
        }
        return out.items;
    }

    /// The time of the first log line at or after since_ms that starts with prefix, waiting up to ms.
    fn waitLog(self: *Live, prefix: []const u8, since_ms: i64, ms: u32) ?i64 {
        const start = nowMs();
        while (nowMs() - start < ms) : (sleepMs(150)) {
            var tmp = std.heap.ArenaAllocator.init(page);
            defer tmp.deinit();
            for (self.logLines(tmp.allocator())) |l| {
                if (l.ms >= since_ms and std.mem.startsWith(u8, l.msg, prefix)) return l.ms;
            }
        }
        return null;
    }

    /// The newest rex_bound for agent after seq.
    fn boundAfter(self: *Live, a: Allocator, agent: []const u8, after: u64) ?Bound {
        const evs = self.events(a) catch return null;
        var got: ?Bound = null;
        for (evs) |e| if (e.seq > after) if (payload(e, "rex_bound")) |b| {
            if (std.mem.eql(u8, str(b, "agent"), agent)) got = .{ .session = str(b, "session_id"), .window = str(b, "window_id"), .block = str(b, "block_id") };
        };
        return got;
    }

    fn keep(self: *Live, b: Bound) Bound {
        return .{
            .session = self.mem().dupe(u8, b.session) catch b.session,
            .window = self.mem().dupe(u8, b.window) catch b.window,
            .block = self.mem().dupe(u8, b.block) catch b.block,
        };
    }

    // ---- the fake Archon -----------------------------------------------------

    /// Types "<exe>" <args> > out\NN-<name>.txt into the fake Archon's cmd, with a marker file
    /// for the outcome, and waits up to wait_ms for the marker.
    fn archonWait(self: *Live, name: []const u8, args: []const u8, wait_ms: u32) !Typed {
        if (self.session.len == 0) return error.NoArchonTab;
        self.typed += 1;
        const a = self.mem();
        const stem = try std.fmt.allocPrint(a, "{d:0>2}-{s}", .{ self.typed, name });
        const line = try std.fmt.allocPrint(a, "\"{s}\" {s} > out\\{s}.txt 2>&1 && echo ok> out\\{s}.code || echo fail> out\\{s}.code", .{ self.exe, args, stem, stem, stem });
        try self.rex().typeLine(a, self.session, self.block, line);
        const code_path = try std.fmt.allocPrint(a, "{s}\\out\\{s}.code", .{ self.live, stem });
        const out_path = try std.fmt.allocPrint(a, "{s}\\out\\{s}.txt", .{ self.live, stem });
        const start = nowMs();
        while (nowMs() - start < wait_ms) {
            if (readSmall(a, code_path)) |code| {
                const out = readSmall(a, out_path) orelse "";
                const ok = std.mem.startsWith(u8, trim(code), "ok");
                self.note("archon> {s}: {s}: {s}", .{ args, if (ok) "ok" else "FAILED", tail(trim(out), 600) });
                return .{ .ok = ok, .out = out };
            }
            sleepMs(100);
        }
        self.note("archon> {s}: no outcome within {d} s", .{ args, wait_ms / 1000 });
        return error.ArchonLineTimeout;
    }

    fn archon(self: *Live, name: []const u8, comptime fmt: []const u8, args: anytype) !Typed {
        return self.archonWait(name, try std.fmt.allocPrint(self.mem(), fmt, args), 60_000);
    }

    /// The fake Archon sends text to slug; returns the mail's seq and time.
    fn mail(self: *Live, slug: []const u8, id: []const u8, code: []const u8, text: []const u8) !Sent {
        const t = try self.archon(code, "send {s} \"{s}\"", .{ slug, text });
        if (!t.ok) return error.SendFailed;
        var tmp = std.heap.ArenaAllocator.init(page);
        defer tmp.deinit();
        const e = mailFromTo(try self.events(tmp.allocator()), archon_id, id, code) orelse return error.MailNotLogged;
        return .{ .seq = e.seq, .ts = e.ts };
    }

    fn readInbox(self: *Live) void {
        const t = self.archon("inbox", "inbox", .{}) catch return;
        self.inbox.appendSlice(self.mem(), t.out) catch {};
    }

    /// One poll step: new tab labels, and the Archon's mail read, so the Rex sink never has a
    /// reason to type a nudge into the fake Archon's cmd.
    fn pump(self: *Live) void {
        var tmp = std.heap.ArenaAllocator.init(page);
        defer tmp.deinit();
        self.sampleLabels(tmp.allocator());
        if (self.session.len == 0) return;
        const v = self.view(tmp.allocator()) catch return;
        for (v.archons) |ar| {
            if (!std.mem.eql(u8, ar.id, archon_id) or ar.unread == 0) continue;
            if (!oneOf(ar.state, &.{ "working", "waiting", "idle", "asking", "blocked", "sleeping_requested" })) continue;
            self.readInbox();
        }
    }

    // ---- waits ---------------------------------------------------------------

    /// Until id's state is one of want (returned) or ms run out (null).
    fn waitState(self: *Live, id: []const u8, want: []const []const u8, ms: u32) ?[]const u8 {
        const start = nowMs();
        while (nowMs() - start < ms) {
            {
                var tmp = std.heap.ArenaAllocator.init(page);
                defer tmp.deinit();
                if (self.stateOf(tmp.allocator(), id)) |s| {
                    if (oneOf(s, want)) return self.mem().dupe(u8, s) catch null;
                }
            }
            self.pump();
            sleepMs(1000);
        }
        return null;
    }

    /// Until a mail from from contains needle (its time); stops early when from reaches a state
    /// it can't send from.
    fn waitMail(self: *Live, from: []const u8, needle: []const u8, ms: u32) struct { ok: bool, why: []const u8, ts: i64 } {
        const start = nowMs();
        while (nowMs() - start < ms) {
            {
                var tmp = std.heap.ArenaAllocator.init(page);
                defer tmp.deinit();
                const evs = self.events(tmp.allocator()) catch &.{};
                if (mailFrom(evs, from, needle)) |e| return .{ .ok = true, .why = "", .ts = e.ts };
                if (self.stateOf(tmp.allocator(), from)) |s| {
                    if (oneOf(s, &.{ "lost", "failed", "done", "paused" })) return .{ .ok = false, .why = self.mem().dupe(u8, s) catch "", .ts = 0 };
                }
            }
            self.pump();
            sleepMs(500);
        }
        return .{ .ok = false, .why = "timeout", .ts = 0 };
    }

    /// Until the pane reports idle or done, or (with no record) the agent says waiting.
    fn waitIdle(self: *Live, id: []const u8, b: Bound, ms: u32) bool {
        const start = nowMs();
        while (nowMs() - start < ms) {
            {
                var tmp = std.heap.ArenaAllocator.init(page);
                defer tmp.deinit();
                const ta = tmp.allocator();
                if (self.rex().programStatus(ta, b.session, b.block)) |ans| switch (ans) {
                    .record => |r| if (r.state == .idle or r.state == .done) return true,
                    .none => if (self.stateOf(ta, id)) |s| {
                        if (oneOf(s, &.{ "waiting", "idle" })) return true;
                    },
                    else => {},
                } else |_| {}
            }
            self.pump();
            sleepMs(1000);
        }
        return false;
    }

    fn waitWindowGone(self: *Live, session: []const u8, window: []const u8, ms: u32) ?i64 {
        const start = nowMs();
        while (nowMs() - start < ms) {
            {
                var tmp = std.heap.ArenaAllocator.init(page);
                defer tmp.deinit();
                const ws = self.windows(tmp.allocator(), session) catch &.{};
                var open = false;
                for (ws) |w| {
                    if (std.mem.eql(u8, w.window_id, window)) open = true;
                }
                if (!open) return nowMs() - start;
            }
            self.pump();
            sleepMs(500);
        }
        return null;
    }

    /// Until agent has a rex_bound after seq.
    fn waitBound(self: *Live, agent: []const u8, after: u64, ms: u32) ?Bound {
        const start = nowMs();
        while (nowMs() - start < ms) {
            {
                var tmp = std.heap.ArenaAllocator.init(page);
                defer tmp.deinit();
                if (self.boundAfter(tmp.allocator(), agent, after)) |b| return self.keep(b);
            }
            self.pump();
            sleepMs(500);
        }
        return null;
    }

    /// Until an event tagged tag for agent comes after seq.
    fn waitEvent(self: *Live, tag: []const u8, agent: []const u8, after: u64, ms: u32) ?Ev {
        const start = nowMs();
        while (nowMs() - start < ms) {
            {
                var tmp = std.heap.ArenaAllocator.init(page);
                defer tmp.deinit();
                const evs = self.events(tmp.allocator()) catch &.{};
                if (eventAfter(evs, tag, agent, after)) |e| {
                    // Kept: its payload lives in the run's arena.
                    const line = std.json.Stringify.valueAlloc(tmp.allocator(), e.ev, .{}) catch return null;
                    const v = std.json.parseFromSliceLeaky(std.json.Value, self.mem(), line, .{ .allocate = .alloc_always }) catch return null;
                    return .{ .seq = e.seq, .ts = e.ts, .ev = v };
                }
            }
            self.pump();
            sleepMs(500);
        }
        return null;
    }

    /// A live Familiar after a failed step has its tab closed, which costs nothing: a pause would
    /// be one more paid turn on the API.
    fn settle(self: *Live, id: []const u8) void {
        var tmp = std.heap.ArenaAllocator.init(page);
        defer tmp.deinit();
        const s = self.stateOf(tmp.allocator(), id) orelse return;
        if (oneOf(s, &.{ "done", "failed", "lost", "paused", "retired" })) return;
        const b = self.boundAfter(tmp.allocator(), id, 0) orelse return;
        self.rex().closeWindow(tmp.allocator(), b.session, b.window) catch |err| return self.note("settle {s}: window close failed: {t}", .{ id, err });
        const after = self.waitState(id, &.{ "done", "failed", "lost", "paused" }, 60_000) orelse "still live";
        self.note("settle {s} (was {s}): closed its tab; now {s}", .{ id, s, after });
    }

    // ---- setup ---------------------------------------------------------------

    fn setupFolders(self: *Live) !void {
        const cwd = Dir.cwd();
        try cwd.createDirPath(io, try self.path(&.{"bin"}));
        cwd.copyFile(build_options.pleroma_exe, cwd, self.exe, io, .{}) catch |err| {
            std.debug.print("can't copy the exe to {s} (is a serve from an earlier run still running?): {t}\n", .{ self.exe, err });
            return err;
        };
        // The key's path first, by name, so deleteTree never meets the link.
        self.removeKey();
        if (exists(self.key_path)) return error.KeyPathStuck;
        cwd.deleteTree(io, self.data) catch {};
        cwd.deleteTree(io, self.live) catch {};
        cwd.deleteTree(io, self.probe_dir) catch {};
        try cwd.createDirPath(io, self.data);
        try cwd.createDirPath(io, try self.path(&.{ "live", "out" }));
        try cwd.createDirPath(io, try self.path(&.{ "live", "briefs" }));
        try cwd.createDirPath(io, self.probe_dir);
        try cwd.writeFile(io, .{ .sub_path = try std.fs.path.join(self.mem(), &.{ self.data, "config.json" }), .data = config_json });
        // The background subagents' file: 2500 lines, the last one a marker.
        var big: std.Io.Writer.Allocating = .init(self.mem());
        for (1..2500) |i| try big.writer.print("line {d}\n", .{i});
        try big.writer.print("{s}\n", .{last_line});
        for ([_][]const u8{ self.live, self.probe_dir }) |dir| {
            try cwd.writeFile(io, .{ .sub_path = try std.fs.path.join(self.mem(), &.{ dir, "big.txt" }), .data = big.written() });
        }
        self.note("setup: exe {s}, data {s} (config.json: API billing on, budget $0.50), Archon folder {s}", .{ self.exe, self.data, self.live });
    }

    fn startServe(self: *Live) !void {
        var env = try rt.env().clone(page);
        defer env.deinit();
        for ([_][]const u8{ "PLEROMA_AGENT", "PLEROMA_TOKEN", "PLEROMA_ROLE", "PLEROMA_NO_REX", "PLEROMA_NO_AGENTS", "PLEROMA_REX", "PLEROMA_ARCHON_ARGV", "PLEROMA_API_BILLING" }) |k| _ = env.swapRemove(k);
        try env.put("PLEROMA_DATA", self.data);
        try env.put("PLEROMA_EXE", self.exe);
        try env.put("PLEROMA_REX_LABEL_PREFIX", "pleroma-test-");
        _ = env.swapRemove("PLEROMA_ANU_QRNG_KEY");
        try env.put("PLEROMA_NO_QRNG", "1");
        try env.put("PLEROMA_ARCHON_ARGV", "[\"cmd\",\"/k\"]");
        const err_file = try Dir.cwd().createFile(io, try self.path(&.{"serve.err"}), .{});
        defer err_file.close(io);
        self.serve = try std.process.spawn(io, .{
            .argv = &.{ self.exe, "serve" },
            .environ_map = &env,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .{ .file = err_file },
        });
        const start = nowMs();
        while (nowMs() - start < 15_000) : (sleepMs(100)) {
            const info = store.readServerInfo(self.mem(), io, self.data) catch continue;
            self.port = info.port;
            self.admin = info.admin_token;
            break;
        } else return error.NoServerJson;
        sleepMs(1000);
        var tmp = std.heap.ArenaAllocator.init(page);
        defer tmp.deinit();
        const b = self.billing(tmp.allocator()) catch BillingView{};
        self.note("serve: port {d}; agents on: {}; API billing on: {}, budget ${d:.2}", .{ self.port, has(self.logText(tmp.allocator()), "agents: on"), b.enabled, b.budget_usd });
        if (!b.enabled) return error.BillingOff;
    }

    fn stopServe(self: *Live) void {
        if (self.serve) |*c| if (!self.serve_reaped) {
            c.kill(io);
            self.serve_reaped = true;
        };
    }

    fn shutdown(self: *Live) void {
        var tmp = std.heap.ArenaAllocator.init(page);
        defer tmp.deinit();
        const r = testkit.fetch(tmp.allocator(), self.port, .POST, "/v1/shutdown", self.admin, null) catch |err| return self.check("shutdown", false, "{t}", .{err});
        var code: ?u8 = null;
        if (self.serve) |*c| {
            if (WaitForSingleObject(c.id.?, 15_000) == 0) {
                if (c.wait(io)) |term| switch (term) {
                    .exited => |x| code = x,
                    else => {},
                } else |_| {}
                self.serve_reaped = true;
            }
        }
        self.check("shutdown: serve exited 0", r.status == 200 and code != null and code.? == 0, "HTTP {d}, exit {?d}", .{ r.status, code });
    }

    fn summon(self: *Live) !void {
        var tmp = std.heap.ArenaAllocator.init(page);
        defer tmp.deinit();
        const r = try self.command(tmp.allocator(), .{ .summon = .{ .name = archon_name, .goal = "Task 14 live billing run", .cwd = self.live } });
        if (r.status != 200) {
            std.debug.print("summon refused: HTTP {d} {s}\n", .{ r.status, r.body });
            return error.SummonRefused;
        }
        const b = self.waitBound(archon_id, 0, 60_000) orelse {
            std.debug.print("the Archon never got a tab. Log:\n{s}\n", .{tail(self.logText(tmp.allocator()), 3000)});
            return error.ArchonNotBound;
        };
        self.session = b.session;
        self.block = b.block;
        self.note("Archon bound: session {s}, window {s}, block {s}", .{ b.session, b.window, b.block });
        sleepMs(2500);
        const who = try self.archon("whoami", "whoami", .{});
        const ok = who.ok and has(lower(tmp.allocator(), who.out), archon_id) and has(who.out, "API: $");
        self.check("gate: the fake Archon's CLI reaches the scratch serve, and whoami shows the API line", ok, "{s}", .{trim(who.out)});
        if (!ok) return error.ArchonCliFailed;
    }

    fn writeBrief(self: *Live, slug: []const u8, text: []const u8) ![]const u8 {
        const p = try std.fmt.allocPrint(self.mem(), "{s}\\briefs\\{s}.md", .{ self.live, slug });
        try Dir.cwd().writeFile(io, .{ .sub_path = p, .data = text });
        return std.fmt.allocPrint(self.mem(), "briefs\\{s}.md", .{slug});
    }

    fn spawnApi(self: *Live, slug: []const u8, brief_rel: []const u8) !Typed {
        return self.archon("spawn", "spawn {s} --agent claude --billing api --model " ++ live_model ++ " --effort " ++ live_effort ++ " --brief {s}", .{ slug, brief_rel });
    }

    /// How mail m reached id before its reply at reply_ts, from the log: a PostToolUse notice,
    /// the Stop hold, or a typed nudge.
    fn routeOf(self: *Live, a: Allocator, id: []const u8, m: Sent, reply_ts: i64) Route {
        const announce = std.fmt.allocPrint(a, "hook {s} claude post-tool: announced mail through ", .{id}) catch return .unknown;
        const typed = std.fmt.allocPrint(a, "rex: typed a nudge for {s} (", .{id}) catch return .unknown;
        const stop = std.fmt.allocPrint(a, "hook {s} claude stop", .{id}) catch return .unknown;
        var post = false;
        var nudged = false;
        var held = false;
        for (self.logLines(a)) |l| {
            if (l.ms + 50 < m.ts or l.ms > reply_ts + 50) continue;
            if (std.mem.startsWith(u8, l.msg, announce)) {
                const n = std.fmt.parseInt(u64, trim(l.msg[announce.len..]), 10) catch 0;
                if (n >= m.seq) post = true;
            } else if (std.mem.startsWith(u8, l.msg, typed)) {
                nudged = true;
            } else if (std.mem.eql(u8, l.msg, stop)) {
                held = true;
            }
        }
        return if (post) .post_tool else if (nudged) .nudge else if (held) .stop_hold else .unknown;
    }

    // ---- steps 1-3: spawn, mail by each route, the tally -----------------------

    const paid_brief =
        \\You are a test Familiar in a live run of Pleroma's API billing. Keep every message short.
        \\
        \\Remember the code word ZEBRA-42: your Archon will ask you for it later. Don't write it in any file or message until then.
        \\
        \\Mail: whenever a message from your Archon arrives, read it with pleroma_inbox and answer it at once with pleroma_send to archon, quoting the message's code word exactly. Then carry on with what you were doing.
        \\
        \\Your first task: for each number N from 1 to 6, in order, run the Bash command "sleep 3 && echo N >> count.txt" in your folder, as its own tool call (one number per call, each after the last one finished).
        \\
        \\When all six are written, call pleroma_send to archon with the text: counted. After that send, make no more tool calls, not even pleroma_state or pleroma_codex_add: write a 30-line poem about lighthouses as your final message, and end your turn.
        \\
        \\After that, wait for mail, and do only what each message asks. Don't call pleroma_done until a message asks you to.
        \\
    ;

    /// Steps 1 and 2. False when the Familiar never came up, so the paid steps stop.
    fn stepsSpawnAndMail(self: *Live) !bool {
        const a = self.mem();
        const brief_rel = try self.writeBrief(paid_slug, paid_brief);
        const t_spawn = nowMs();
        const sp = try self.spawnApi(paid_slug, brief_rel);
        self.check("1. the spawn says headless on the API key", sp.ok and has(sp.out, "on the API key, headless"), "{s}", .{trim(sp.out)});
        if (!sp.ok) return false;
        const b = self.waitBound(paid_id, 0, 90_000) orelse {
            self.check("1. the API Familiar got a tab", false, "no rex_bound within 90 s", .{});
            return false;
        };
        self.paid_tab = b;
        const working = self.waitState(paid_id, &.{ "working", "done", "failed", "lost" }, 180_000) orelse "timeout";
        if (!std.mem.eql(u8, working, "working")) {
            self.check("1. the API Familiar reached working", false, "{s}", .{working});
            return false;
        }

        try self.mailRoutes(paid_slug, paid_id, b, t_spawn, "", true);

        // Step 1's checks, now its first turns are over.
        {
            var tmp = std.heap.ArenaAllocator.init(page);
            defer tmp.deinit();
            const ta = tmp.allocator();
            const cap = self.captureWith(ta, b, "· turn ended · $", 30_000);
            self.check("1. the tab shows the runner's \"> Read your brief\" and a \"· turn ended · $\" line", has(cap, "> Read your brief") and has(cap, "· turn ended · $"), "\"> Read your brief\": {}, \"· turn ended · $\": {}", .{ has(cap, "> Read your brief"), has(cap, "· turn ended · $") });
            self.pump();
            self.check("1. its tab title has the $ mark", self.labelSeen(model.familiar_icon ++ " " ++ paid_slug ++ " $"), "labels seen: {d}", .{self.labels.count()});
        }
        // From here only the conversation holds the code word.
        const p = try std.fmt.allocPrint(a, "{s}\\{s}", .{ self.live, brief_rel });
        const without = try std.mem.replaceOwned(u8, a, paid_brief, remember, "(a code word, now gone from this file)");
        try Dir.cwd().writeFile(io, .{ .sub_path = p, .data = without });
        self.note("1: {s} no longer holds {s}", .{ p, remember });
        return true;
    }

    /// Step 2 for id, whose tab is b and whose brief's first turn began at since_ms: a mail
    /// mid-turn, one just before the turn ends, and one while idle. headless: the tab is the
    /// runner's log, which shows a typed nudge as "> 📬".
    fn mailRoutes(self: *Live, slug: []const u8, id: []const u8, b: Bound, since_ms: i64, prefix: []const u8, headless: bool) !void {
        const a = self.mem();
        const post_prefix = try std.fmt.allocPrint(a, "hook {s} claude post-tool", .{id});
        // 2a. Mid-turn: a mail after its first tool call reaches it as a PostToolUse notice.
        if (self.waitLog(post_prefix, since_ms, 180_000) == null) self.note("2a: no PostToolUse hook for {s} within 180 s; sending anyway", .{id});
        const apple = try self.mail(slug, id, "APPLE-17", "Code word APPLE-17. Reply quoting it.");
        const apple_reply = self.waitMail(id, "APPLE-17", 240_000);

        // 2b. Just before its turn ends: a mail after its last tool call, while it writes its poem,
        // is held at Stop.
        const counted = self.waitMail(id, "counted", 300_000);
        var banana: Sent = .{};
        var banana_reply: @TypeOf(apple_reply) = .{ .ok = false, .why = "not sent", .ts = 0 };
        if (counted.ok) {
            const after_send = self.waitLog(post_prefix, counted.ts, 20_000);
            self.note("2b: the PostToolUse after \"counted\" came {?d} ms after it", .{if (after_send) |t| t - counted.ts else null});
            banana = try self.mail(slug, id, "BANANA-23", "Code word BANANA-23. Reply quoting it.");
            banana_reply = self.waitMail(id, "BANANA-23", 240_000);
        } else self.note("2b: no \"counted\" from {s} ({s})", .{ id, counted.why });
        const idle1 = self.waitIdle(id, b, 180_000);
        self.note("2: {s}'s first turn is over (idle: {})", .{ id, idle1 });

        {
            var tmp = std.heap.ArenaAllocator.init(page);
            defer tmp.deinit();
            const ta = tmp.allocator();
            const r1 = if (apple_reply.ok) self.routeOf(ta, id, apple, apple_reply.ts) else .unknown;
            self.check(try std.fmt.allocPrint(a, "{s}2a. a mail mid-turn reaches it as a PostToolUse notice, and its reply quotes the code word", .{prefix}), apple_reply.ok and r1 == .post_tool, "reply: {} ({s}); route: {t}", .{ apple_reply.ok, apple_reply.why, r1 });
            const r2 = if (banana_reply.ok) self.routeOf(ta, id, banana, banana_reply.ts) else .unknown;
            if (banana_reply.ok and r2 == .stop_hold) {
                self.check(try std.fmt.allocPrint(a, "{s}2b. a mail just before its turn ends is delivered by the Stop hold, and its reply quotes the code word", .{prefix}), true, "route: {t}", .{r2});
            } else {
                self.note("2b: the first try went by {t} (reply: {}, {s}); trying once more", .{ r2, banana_reply.ok, banana_reply.why });
                try self.stopHoldAgain(slug, id, b, prefix);
            }
        }

        // 2c. Idle: a mail reaches it as Pleroma's typed nudge.
        _ = self.waitIdle(id, b, 120_000);
        const cherry = try self.mail(slug, id, "CHERRY-5", "Code word CHERRY-5. Reply quoting it.");
        const cherry_reply = self.waitMail(id, "CHERRY-5", 240_000);
        _ = self.waitIdle(id, b, 180_000);
        var tmp = std.heap.ArenaAllocator.init(page);
        defer tmp.deinit();
        const ta = tmp.allocator();
        const r3 = if (cherry_reply.ok) self.routeOf(ta, id, cherry, cherry_reply.ts) else .unknown;
        const name = try std.fmt.allocPrint(a, "{s}2c. a mail while idle reaches it as the typed nudge{s}, and its reply quotes the code word", .{ prefix, if (headless) " (the tab shows \"> 📬\")" else "" });
        if (headless) {
            const cap = self.captureWith(ta, b, "> \u{1F4EC}", 10_000);
            self.check(name, cherry_reply.ok and r3 == .nudge and has(cap, "> \u{1F4EC}"), "reply: {} ({s}); route: {t}; \"> 📬\" in the tab: {}", .{ cherry_reply.ok, cherry_reply.why, r3, has(cap, "> \u{1F4EC}") });
        } else {
            self.check(name, cherry_reply.ok and r3 == .nudge, "reply: {} ({s}); route: {t}", .{ cherry_reply.ok, cherry_reply.why, r3 });
        }
    }

    /// 2b's second try: a mail asks for a reply and then a poem, and the code word goes right
    /// after that reply's PostToolUse.
    fn stopHoldAgain(self: *Live, slug: []const u8, id: []const u8, b: Bound, prefix: []const u8) !void {
        const a = self.mem();
        const name = try std.fmt.allocPrint(a, "{s}2b. a mail just before its turn ends is delivered by the Stop hold, and its reply quotes the code word", .{prefix});
        _ = self.waitIdle(id, b, 120_000);
        _ = try self.mail(slug, id, "READY-9", "Code word READY-9. Reply quoting it with pleroma_send. After that send, make no more tool calls, not even pleroma_state: write a 30-line poem about rivers as your final message, and end your turn.");
        const ready = self.waitMail(id, "READY-9", 240_000);
        if (!ready.ok) return self.check(name, false, "second try: no READY-9 reply ({s})", .{ready.why});
        const post_prefix = try std.fmt.allocPrint(a, "hook {s} claude post-tool", .{id});
        _ = self.waitLog(post_prefix, ready.ts, 20_000);
        const m = try self.mail(slug, id, "BANANA-29", "Code word BANANA-29. Reply quoting it.");
        const reply = self.waitMail(id, "BANANA-29", 240_000);
        var tmp = std.heap.ArenaAllocator.init(page);
        defer tmp.deinit();
        const r = if (reply.ok) self.routeOf(tmp.allocator(), id, m, reply.ts) else .unknown;
        self.check(name, reply.ok and r == .stop_hold, "second try: reply {} ({s}); route: {t}", .{ reply.ok, reply.why, r });
    }

    /// Step 3: serve's tally against the turn costs the tab shows, api-spend.json and the state view.
    fn stepTally(self: *Live) !void {
        var tmp = std.heap.ArenaAllocator.init(page);
        defer tmp.deinit();
        const ta = tmp.allocator();
        var b = try self.billing(ta);
        var costs = turnCosts(self.capture(ta, self.paid_tab));
        // usd4 rounds each turn's cost to $0.0001, so n turns may drift by n * $0.00005.
        var tol = @max(0.0001, @as(f64, @floatFromInt(costs.n)) * 0.00005) + 1e-9;
        // A turn's line follows its report's round trip: wait a little for the two to agree.
        const start = nowMs();
        while (@abs(b.spent_usd - costs.sum) > tol and nowMs() - start < 20_000) : (sleepMs(1000)) {
            b = try self.billing(ta);
            costs = turnCosts(self.capture(ta, self.paid_tab));
            tol = @max(0.0001, @as(f64, @floatFromInt(costs.n)) * 0.00005) + 1e-9;
        }
        self.tally_usd = b.spent_usd;
        self.check("3. GET /v1/billing's spent_usd is above 0 and equals the turn costs the tab shows", b.spent_usd > 0 and @abs(b.spent_usd - costs.sum) <= tol, "spent_usd {d:.6}; {d} turn lines summing to {d:.4}; tolerance {d:.5}", .{ b.spent_usd, costs.n, costs.sum, tol });
        const spend = readSmall(ta, try std.fs.path.join(ta, &.{ self.data, "api-spend.json" })) orelse "";
        self.check("3. api-spend.json holds the Familiar", has(spend, "\"" ++ paid_id ++ "\""), "{d} bytes", .{spend.len});
        const f = self.famOf(ta, paid_id);
        const cost = if (f) |x| x.api_cost_usd else null;
        const bill = if (f) |x| x.billing orelse "" else "";
        self.check("3. the state view's api_cost_usd matches, and its billing is api", cost != null and @abs(cost.? - b.spent_usd) < 1e-6 and std.mem.eql(u8, bill, "api"), "api_cost_usd {?d:.6}, billing {s}", .{ cost, bill });
    }

    // ---- step 4: background work ------------------------------------------------

    fn stepBackground(self: *Live) !void {
        _ = self.waitIdle(paid_id, self.paid_tab, 60_000);
        _ = try self.mail(paid_slug, paid_id, "DATE-31", "Code word DATE-31. Start one background subagent: call the Agent tool with run_in_background set to true and subagent_type general-purpose, and tell it to run the Bash command sleep 15, then read big.txt in your folder and report its last line. Don't wait for it: right after starting it, reply quoting DATE-31 and end your turn. When the subagent reports back, send me its last line with pleroma_send, then end your turn.");
        const started = self.waitMail(paid_id, "DATE-31", 240_000);
        const line = self.waitMail(paid_id, last_line, 300_000);
        _ = self.waitIdle(paid_id, self.paid_tab, 120_000);
        var tmp = std.heap.ArenaAllocator.init(page);
        defer tmp.deinit();
        const ta = tmp.allocator();
        self.check("4. the Familiar started a background subagent and sent its last line back by mail", started.ok and line.ok, "DATE-31 reply: {} ({s}); {s}: {} ({s})", .{ started.ok, started.why, last_line, line.ok, line.why });
        // The pane reads working through the hand-back turn only from that turn's echo: wait for
        // the result's line itself.
        const order = backgroundAfterTurn(self.captureWith(ta, self.paid_tab, "· background turn ended", 120_000));
        self.check("4. the runner's log: the turn ended, then an unprompted result (\"· background turn ended\")", order.ok, "{s}", .{order.why});
        self.saveRunnerTab();
        try self.stateCheck();
    }

    /// Step 1's state check, over the headless launch's steps 1-4: the Familiar often declares
    /// waiting itself (pleroma_state) before a turn's OSC idle arrives, which then changes
    /// nothing, so the OSC's waiting shows at a turn it ends without declaring.
    fn stateCheck(self: *Live) !void {
        var tmp = std.heap.ArenaAllocator.init(page);
        defer tmp.deinit();
        const ta = tmp.allocator();
        const start = nowMs();
        while (true) : (sleepMs(1000)) {
            const evs = try self.events(ta);
            // A spawn starts in starting with no state_changed: its first launch is the anchor.
            const s0 = if (eventAfter(evs, "launched", paid_id, 0)) |e| e.seq else null;
            const s1 = if (s0) |s| seqOf(evs, paid_id, "working", s) else null;
            const c1 = if (s0) |s| causeOf(evs, paid_id, "working", s) orelse "none" else "none";
            const first_wait = if (s1) |s| seqOf(evs, paid_id, "waiting", s) else null;
            const c_first = if (s1) |s| causeOf(evs, paid_id, "waiting", s) orelse "none" else "none";
            const s2 = if (s1) |s| seqOfCause(evs, paid_id, "waiting", "program_idle", s) else null;
            if (s2 == null and nowMs() - start < 15_000) continue;
            return self.check("1. its state went starting, working, waiting through the runner's OSC 7501 (over steps 1-4)", s2 != null and std.mem.eql(u8, c1, "program_working"), "launched (starting) at seq {?d}; working at {?d} (cause {s}); first waiting at {?d} (cause {s}); waiting by program_idle at {?d}", .{ s0, s1, c1, first_wait, c_first, s2 });
        }
    }

    /// Step 4's stream facts (Ruling 13; Task 8's three questions), from claude -p read directly.
    /// on_api: on the user's key through the scratch exe's api-key; else on the subscription
    /// (free mode's rehearsal), whose cost is no money and stays out of the ledger.
    fn stepProbe(self: *Live, on_api: bool) !void {
        const a = self.mem();
        const settings_path = try std.fs.path.join(a, &.{ self.probe_dir, "settings.json" });
        // Only the apiKeyHelper, as configs.zig writes it for cmd: no hooks, nothing else.
        const helper = try std.fmt.allocPrint(a, "\"{s}\" api-key", .{self.exe});
        try Dir.cwd().writeFile(io, .{ .sub_path = settings_path, .data = try std.json.Stringify.valueAlloc(a, .{ .apiKeyHelper = helper }, .{}) });
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(a, &.{ self.claude, "--permission-mode", "auto" });
        if (on_api) try argv.appendSlice(a, &.{ "--settings", settings_path });
        try argv.appendSlice(a, &.{ "--strict-mcp-config", "--model", live_model, "--effort", live_effort });
        // The runner's own flags, so the replay through stream.zig reads what the runner reads.
        try argv.appendSlice(a, &runner.stream_flags);
        const tag: []const u8 = if (on_api) "probe" else "probe (subscription rehearsal)";

        var env = try rt.env().clone(page);
        defer env.deinit();
        var drop: std.ArrayList([]const u8) = .empty;
        for (env.keys()) |k| {
            if (std.ascii.startsWithIgnoreCase(k, "CLAUDE") or std.ascii.startsWithIgnoreCase(k, "ANTHROPIC") or std.ascii.startsWithIgnoreCase(k, "PLEROMA")) try drop.append(a, try a.dupe(u8, k));
        }
        for (drop.items) |k| _ = env.swapRemove(k);
        try env.put("PLEROMA_DATA", self.data);

        const err_file = try Dir.cwd().createFile(io, try std.fs.path.join(a, &.{ self.probe_dir, "stderr.txt" }), .{});
        defer err_file.close(io);
        var child = try std.process.spawn(io, .{
            .argv = argv.items,
            .cwd = .{ .path = self.probe_dir },
            .environ_map = &env,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .{ .file = err_file },
        });
        var reaped = false;
        defer if (!reaped) child.kill(io);
        // On the heap: a reader thread that never ends is detached, and the Probe leaks with it.
        const p = try page.create(Probe);
        p.* = .{ .t0 = nowMs() };
        const reader = try std.Thread.spawn(.{}, probeReader, .{ p, child.stdout.? });
        var r: ProbeRun = .{ .p = p, .child = &child, .a = a };
        self.note("{s}: claude -p in {s}, model {s}, effort {s}", .{ tag, self.probe_dir, live_model, live_effort });

        // A: a background task with nothing sent after the turn: does it end with a result?
        r.send(probe_a);
        const a1 = r.waitResults(1, 180_000);
        const a_first = r.items.items.len;
        const a2 = a1 and r.waitResults(2, 240_000);
        sleepMs(3000);
        r.sync();
        const b_mark = r.items.items.len;
        // B: a second task, a message while it runs (C), and one sent the moment the task's own
        // task_notification arrives (D), as its result's turn starts: the order the runner may
        // misread. A subagent's own tools send task_* lines too (owned_by_subagent); D waits
        // for the main agent's.
        const results_b = r.results;
        const notes_b = r.outer_notes;
        r.send(probe_b);
        const b1 = r.waitResults(results_b + 1, 180_000);
        sleepMs(2000);
        r.sync();
        r.send(probe_c);
        const c1 = r.waitResults(results_b + 2, 120_000);
        const n_b = r.waitOuterNotes(notes_b + 1, 240_000);
        if (n_b) r.send(probe_d);
        const d1 = n_b and r.waitResults(results_b + 4, 180_000);
        sleepMs(5000);
        r.sync();
        if (child.stdin) |f| {
            f.close(io);
            child.stdin = null;
        }
        const t_close = nowMs();
        while (!r.ended and nowMs() - t_close < 60_000) : (sleepMs(200)) r.sync();
        if (!r.ended) {
            child.kill(io);
            reaped = true;
            const t_kill = nowMs();
            while (!r.ended and nowMs() - t_kill < 10_000) : (sleepMs(200)) r.sync();
        }
        if (r.ended) {
            reader.join();
            if (!reaped) {
                _ = child.wait(io) catch {};
                reaped = true;
            }
        } else {
            // Something still holds claude's stdout: leave the reader and its Probe behind.
            reader.detach();
            self.note("{s}: claude's stdout never ended; its reader is left running", .{tag});
        }
        r.sync();
        self.note("{s}: A started {}, unprompted {}; B started {}, ping {}, notification {}, both after pong {}", .{ tag, a1, a2, b1, c1, n_b, d1 });

        // The raw stream, for the record.
        var raw: std.Io.Writer.Allocating = .init(a);
        for (r.items.items) |it| raw.writer.print("{d} {s} {s}\n", .{ it.ms, if (it.sent) "sent" else "out", it.text }) catch {};
        const raw_path = try std.fs.path.join(a, &.{ self.probe_dir, if (on_api) "stream.jsonl" else "stream-subscription.jsonl" });
        Dir.cwd().writeFile(io, .{ .sub_path = raw_path, .data = raw.written() }) catch {};

        const items = r.items.items;
        const kinds = r.kinds.items;
        const reps = replay(a, items);
        var last_cost: ?f64 = null;
        var subtypes: std.Io.Writer.Allocating = .init(a);
        var keys: []const u8 = "";
        for (items, kinds) |it, k| {
            if (std.mem.eql(u8, k.type, "system")) subtypes.writer.print("{s}@{d:.1}s ", .{ k.subtype, secs(it.ms) }) catch {};
            if (std.mem.eql(u8, k.type, "result")) {
                if (totalCost(a, it.text)) |c| last_cost = c;
                if (keys.len == 0) keys = resultKeys(a, it.text);
            }
        }
        if (on_api) self.probe_usd = last_cost orelse 0;
        self.note("{s}: system subtypes in order: {s}", .{ tag, subtypes.written() });
        self.note("{s}: a result line's keys: {s}", .{ tag, keys });
        self.note("{s}: raw stream in {s}; its last total_cost_usd ${d:.4}{s}", .{ tag, raw_path, last_cost orelse 0, if (on_api) "" else " (the subscription: not money, not in the ledger)" });

        // Fact 1: real claude emits task_started and task_notification.
        self.check(try std.fmt.allocPrint(a, "4. FACT 1: the stream carries system task_started and task_notification ({s})", .{tag}), r.starts > 0 and r.notes > 0, "task_started: {d}, task_notification: {d}, of which the main agent's own: {d}", .{ r.starts, r.notes, r.outer_notes });

        // Fact 2: an idle background task ends with a result no message started.
        var a_seq: std.Io.Writer.Allocating = .init(a);
        var a_results: usize = 0;
        var a_ok = false;
        var a_note_seen = false;
        for (items[0..b_mark], kinds[0..b_mark], 0..) |it, k, i| {
            if (std.mem.eql(u8, k.type, "system") and std.mem.eql(u8, k.subtype, "task_notification")) {
                a_note_seen = true;
                a_seq.writer.print("task_notification; ", .{}) catch {};
            } else if (std.mem.eql(u8, k.type, "system") and std.mem.eql(u8, k.subtype, "task_started")) {
                a_seq.writer.print("task_started; ", .{}) catch {};
            } else if (it.sent) {
                a_seq.writer.print("sent A; ", .{}) catch {};
            } else if (std.mem.eql(u8, k.type, "result")) {
                a_results += 1;
                const rep = replayedAt(reps, i);
                a_seq.writer.print("result {s} (runner would report background {?}, unprompted {?}); ", .{ resultSummary(a, it.text), if (rep) |x| x.background else null, if (rep) |x| x.unprompted else null }) catch {};
                if (a_results == 2 and a_note_seen and i >= a_first) a_ok = if (rep) |x| x.unprompted else false;
            }
        }
        self.check(try std.fmt.allocPrint(a, "4. FACT 2: an idle Familiar's background work ends with a result ({s}, nothing sent after the turn)", .{tag}), a_ok, "{s}", .{a_seq.written()});
        // The runner's reports for A: background true at the turn's end, then unprompted with
        // background false.
        var first_rep: ?Replayed = null;
        var second_rep: ?Replayed = null;
        for (reps) |x| {
            if (x.item >= b_mark) break;
            if (first_rep == null) first_rep = x else if (second_rep == null) second_rep = x;
        }
        const reports_ok = first_rep != null and second_rep != null and first_rep.?.background and !first_rep.?.unprompted and second_rep.?.unprompted and !second_rep.?.background;
        self.check(try std.fmt.allocPrint(a, "4. the runner's reports: background true at the turn's end, then an unprompted result with background false ({s} replayed through stream.zig)", .{tag}), reports_ok, "first: background {?}, unprompted {?}; second: background {?}, unprompted {?}", .{ if (first_rep) |x| x.background else null, if (first_rep) |x| x.unprompted else null, if (second_rep) |x| x.background else null, if (second_rep) |x| x.unprompted else null });

        // Fact 3: the order of results when messages go while background work runs.
        var b_seq: std.Io.Writer.Allocating = .init(a);
        for (items[b_mark..], kinds[b_mark..], b_mark..) |it, k, i| {
            if (it.sent) {
                const which = if (std.mem.eql(u8, it.text, probe_b)) "B (start a task)" else if (std.mem.eql(u8, it.text, probe_c)) "C (ping)" else if (std.mem.eql(u8, it.text, probe_d)) "D (pong)" else "?";
                b_seq.writer.print("\n  {d:.1}s sent {s}", .{ secs(it.ms), which }) catch {};
            } else if (std.mem.eql(u8, k.type, "system") and (std.mem.startsWith(u8, k.subtype, "task_") or std.mem.eql(u8, k.subtype, "background_tasks_changed"))) {
                b_seq.writer.print("\n  {d:.1}s system {s}{s}", .{ secs(it.ms), k.subtype, if (k.owned) " (the subagent's own)" else "" }) catch {};
            } else if (std.mem.eql(u8, k.type, "result")) {
                const rep = replayedAt(reps, i);
                b_seq.writer.print("\n  {d:.1}s result {s}; the runner would report background {?}, unprompted {?}", .{ secs(it.ms), resultSummary(a, it.text), if (rep) |x| x.background else null, if (rep) |x| x.unprompted else null }) catch {};
            }
        }
        self.note("4. FACT 3 ({s}): the result order with messages sent while background work runs:{s}", .{ tag, b_seq.written() });

        // Whatever that order, the replay ends ping's and pong's turns at their own results, and
        // no result between pong's send and its own ends pong's turn (t14b).
        var ping_own: ?bool = null;
        var pong_own: ?bool = null;
        var early = false;
        var pong_sent = false;
        for (items[b_mark..], kinds[b_mark..], b_mark..) |it, k, i| {
            if (it.sent and std.mem.eql(u8, it.text, probe_d)) pong_sent = true;
            if (!std.mem.eql(u8, k.type, "result")) continue;
            const rep = replayedAt(reps, i);
            const prompted = if (rep) |x| !x.unprompted else false;
            const said = resultText(a, it.text);
            if (ping_own == null and hasI(said, "ping")) ping_own = prompted;
            if (pong_sent and pong_own == null) {
                if (hasI(said, "pong")) pong_own = prompted else if (prompted) early = true;
            }
        }
        self.check(try std.fmt.allocPrint(a, "4. the replay ends ping's and pong's turns at their own results ({s})", .{tag}), ping_own == true and pong_own == true and !early, "ping's result prompted {?}, pong's {?}, a result between pong's send and its own prompted: {}", .{ ping_own, pong_own, early });
    }

    // ---- steps 5-7: the forced refusal, the switch, back interactive --------------

    const Resumed = struct { mark: u64, t_resume: i64 };

    /// Step 5. Pauses first, then swaps the key, then resumes: a checkpoint turn that met the
    /// dummy would only flip the Familiar (Ruling 25's intent, in a safe order).
    fn stepPauseSwap(self: *Live) !?Resumed {
        var tmp = std.heap.ArenaAllocator.init(page);
        defer tmp.deinit();
        const ta = tmp.allocator();
        const before = lastSeq(try self.events(ta));
        _ = try self.archon("pause", "pause {s}", .{paid_slug});
        const st = self.waitState(paid_id, &.{ "paused", "done", "failed", "lost" }, 300_000) orelse "timeout";
        const cause = causeOf(try self.events(ta), paid_id, "paused", before) orelse "none";
        self.check("5. the API Familiar paused (on the real key)", std.mem.eql(u8, st, "paused"), "state {s}, cause {s}", .{ st, cause });
        if (!std.mem.eql(u8, st, "paused")) return null;
        const gone = self.waitWindowGone(self.paid_tab.session, self.paid_tab.window, 60_000);
        self.note("5: its tab closed {?d} ms after paused", .{gone});
        if (!self.spendOk("the pause")) return null;

        // The swap: delete the link, see it gone, then a new file. Never a write through the link.
        Dir.cwd().deleteFile(io, self.key_path) catch |err| {
            self.check("5. the link was deleted", false, "{t}", .{err});
            return error.LinkNotDeleted;
        };
        if (exists(self.key_path)) {
            self.check("5. the link was deleted", false, "{s} is still there", .{self.key_path});
            return error.LinkNotDeleted;
        }
        try self.writeDummy();
        const now = keyStat(self.user_key);
        const same = self.key_before != null and now != null and now.?.size == self.key_before.?.size and now.?.written == self.key_before.?.written;
        self.check("5. the link is gone, a new file holds the dummy key, and the user's key is untouched", same, "user's key now: size {?d}", .{if (now) |k| k.size else null});

        const mark = lastSeq(try self.events(ta));
        const t_resume = nowMs();
        const res = try self.archon("resume", "resume {s}", .{paid_slug});
        self.check("5. resumed, still on the API (a key file exists)", res.ok and !has(res.out, "subscription"), "{s}", .{trim(res.out)});
        if (!res.ok) return null;
        return .{ .mark = mark, .t_resume = t_resume };
    }

    /// Step 6: the refusal switches it within 60 s, without waiting out claude's retries.
    const Switched = struct { seq: u64, ts: i64 };

    fn stepSwitch(self: *Live, mark: u64, t_resume: i64) !?Switched {
        var refusing = false;
        var runner_tab: ?Bound = null;
        var switched: ?Ev = null;
        const start = nowMs();
        while (nowMs() - start < 120_000 and switched == null) : (sleepMs(500)) {
            {
                var tmp = std.heap.ArenaAllocator.init(page);
                defer tmp.deinit();
                const ta = tmp.allocator();
                if (runner_tab == null) {
                    if (self.boundAfter(ta, paid_id, mark)) |b| runner_tab = self.keep(b);
                }
                if (!refusing) if (runner_tab) |b| {
                    refusing = has(self.capture(ta, b), "· the API is refusing the key (authentication_failed)");
                };
            }
            switched = self.waitEvent("billing_switched", paid_id, mark, 1);
        }
        const sw = switched orelse {
            self.check("6. the api_retry authentication_failed switched it within 60 s of the resume", false, "no billing_switched within 120 s", .{});
            return null;
        };
        const o = payload(sw, "billing_switched").?;
        const after_ms = sw.ts - t_resume;
        self.check("6. the api_retry authentication_failed switched it within 60 s of the resume", after_ms <= 60_000 and std.mem.eql(u8, str(o, "reason"), "api_refused") and has(str(o, "detail"), "authentication_failed"), "{d} ms after the resume; reason {s}; detail {s}; the runner's tab showed the refusal line: {}", .{ after_ms, str(o, "reason"), str(o, "detail"), refusing });
        var tmp = std.heap.ArenaAllocator.init(page);
        defer tmp.deinit();
        const ta = tmp.allocator();
        const evs = try self.events(ta);
        const moved = mailFromTo(evs, "pleroma", archon_id, paid_slug ++ " moved to the subscription");
        const log_line = has(self.logText(ta), "api billing: " ++ paid_id ++ " moves to the subscription (api_refused");
        self.check("6. billing_switched is in the log, and the Archon has the \"moved to the subscription\" mail", moved != null and log_line, "mail: {s}; serve's log line: {}", .{ if (moved) |m| str(payload(m, "mail_sent").?, "text") else "none", log_line });
        return .{ .seq = sw.seq, .ts = sw.ts };
    }

    /// Step 7: Claude Code's screen, in the same conversation, on the subscription.
    fn stepInteractive(self: *Live, switch_seq: u64, t_switch: i64) !void {
        const b = self.waitBound(paid_id, switch_seq, 120_000) orelse {
            self.check("7. the relaunched tab is Claude Code's screen, with no $ in its title", false, "no new tab within 120 s", .{});
            return;
        };
        var tmp = std.heap.ArenaAllocator.init(page);
        defer tmp.deinit();
        const ta = tmp.allocator();
        // Only a new session's launch carries a session_id: a resume reuses the agent's own, the
        // first launch's.
        const evs0 = try self.events(ta);
        const first = eventAfter(evs0, "launched", paid_id, 0);
        const sid = if (first) |e| str(payload(e, "launched").?, "session_id") else "";
        const launched = eventAfter(evs0, "launched", paid_id, switch_seq);
        const mode = if (launched) |e| str(payload(e, "launched").?, "mode") else "none";
        const new_sid = if (launched) |e| str(payload(e, "launched").?, "session_id") else "";
        self.check("7. relaunched in mode resume, in the first launch's session (no new session)", std.mem.eql(u8, mode, "resume") and new_sid.len == 0 and sid.len > 0, "mode {s}; new session id: {s}; the first launch's session {s}", .{ mode, if (new_sid.len == 0) "none" else new_sid, sid });
        const st = self.waitState(paid_id, &.{ "working", "waiting", "done", "failed", "lost" }, 120_000) orelse "timeout";
        sleepMs(3000);
        const label = self.labelOf(ta, b) orelse "";
        const cap = self.capture(ta, b);
        // The screen carries the user's account line: only these marks go in the report.
        const prompt_shown = has(cap, "you were moved from the API key to the subscription");
        const runner_lines = has(cap, "· turn ended") or has(cap, "· claude exited");
        self.check("7. the relaunched tab is Claude Code's screen, with no $ in its title", label.len > 0 and !has(label, "$") and prompt_shown and !runner_lines, "state {s}; title {s}; the relaunch prompt on screen: {}; runner lines on screen: {}", .{ st, label, prompt_shown, runner_lines });
        const typed = self.submittedSince(ta, sid, t_switch - 500);
        self.check("7. the typed prompt starts \"" ++ moved_prompt ++ "\"", std.mem.startsWith(u8, typed, moved_prompt), "the prompts Claude Code took since the switch: {s}", .{tail(typed, 400)});

        _ = try self.mail(paid_slug, paid_id, "FIG-8", "Code word FIG-8. What code word were you told to remember at the start of your task? Reply with pleroma_send quoting it and FIG-8, then call pleroma_done with the summary paid done.");
        // The answer quotes FIG-8 too, so an earlier mail can't stand in for it.
        const answer = self.waitMail(paid_id, "FIG-8", 300_000);
        var text: []const u8 = "";
        if (answer.ok) {
            if (mailFrom(try self.events(ta), paid_id, "FIG-8")) |e| text = str(payload(e, "mail_sent").?, "text");
        }
        self.check("7. asked by mail for the code word it was told to remember, it answers " ++ remember, answer.ok and hasI(text, remember), "{s}{s}", .{ answer.why, tail(text, 200) });
        const done = self.waitState(paid_id, &.{ "done", "failed", "lost", "paused" }, 180_000) orelse "timeout";
        self.note("7: {s} is {s}", .{ paid_id, done });
    }

    /// The prompts Claude Code took for session sid since since_ms, from
    /// %USERPROFILE%\.claude\history.jsonl (read only), joined with " | ".
    fn submittedSince(self: *Live, a: Allocator, sid: []const u8, since_ms: i64) []const u8 {
        _ = self;
        if (sid.len == 0) return "(no session)";
        const home = rt.env().get("USERPROFILE") orelse return "(no USERPROFILE)";
        const p = std.fs.path.join(a, &.{ home, ".claude", "history.jsonl" }) catch return "";
        const text = readSmall(a, p) orelse return "(no history.jsonl)";
        const H = struct { display: []const u8 = "", timestamp: i64 = 0, sessionId: []const u8 = "" };
        var out: std.Io.Writer.Allocating = .init(a);
        var n: usize = 0;
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |line| {
            const l = trim(line);
            if (l.len == 0) continue;
            const h = std.json.parseFromSliceLeaky(H, a, l, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch continue;
            if (!std.mem.eql(u8, h.sessionId, sid) or h.timestamp < since_ms) continue;
            if (n > 0) out.writer.writeAll(" | ") catch {};
            out.writer.writeAll(h.display) catch {};
            n += 1;
        }
        if (n == 0) return "(none)";
        return out.written();
    }

    // ---- step 8: a refusal on the first turn ----------------------------------------

    const broke_brief =
        \\You are a test Familiar in a live run of Pleroma's API billing.
        \\
        \\Send your Archon the message "broke here" with pleroma_send, then call pleroma_done with the summary "broke done".
        \\
    ;

    /// rehearse (free mode): broke's brief is the paid one, so once it is back on the
    /// subscription it walks step 2's mail routes, at no cost in money.
    fn stepBroke(self: *Live, rehearse: bool) !void {
        var tmp = std.heap.ArenaAllocator.init(page);
        defer tmp.deinit();
        const ta = tmp.allocator();
        const brief_rel = try self.writeBrief(broke_slug, if (rehearse) paid_brief else broke_brief);
        const mark = lastSeq(try self.events(ta));
        const sp = try self.spawnApi(broke_slug, brief_rel);
        self.check("8. broke is spawned headless on the API key (the dummy is a key file)", sp.ok and has(sp.out, "on the API key, headless"), "{s}", .{trim(sp.out)});
        if (!sp.ok) return;
        const sw = self.waitEvent("billing_switched", broke_id, mark, 180_000) orelse {
            self.check("8. its first turn's api_retry switches it", false, "no billing_switched within 180 s", .{});
            return self.settle(broke_id);
        };
        const o = payload(sw, "billing_switched").?;
        const fresh = if (o.get("fresh")) |f| f == .bool and f.bool else false;
        // Ruling 30 as built: fresh only when the session has no transcript. claude writes one
        // before the first api_retry, so this switch usually resumes.
        self.check("8. its first turn's api_retry switches it", std.mem.eql(u8, str(o, "reason"), "api_refused") and has(str(o, "detail"), "authentication_failed"), "reason {s}; detail {s}; fresh {}", .{ str(o, "reason"), str(o, "detail"), fresh });
        const launched = self.waitEvent("launched", broke_id, sw.seq, 120_000);
        const mode = if (launched) |e| str(payload(e, "launched").?, "mode") else "none";
        if (rehearse) rehearsal: {
            const b = self.waitBound(broke_id, sw.seq, 120_000) orelse break :rehearsal self.note("rehearsal: broke never got its new tab", .{});
            _ = self.waitState(broke_id, &.{ "working", "waiting", "done", "failed", "lost" }, 120_000);
            try self.mailRoutes(broke_slug, broke_id, b, if (launched) |e| e.ts else nowMs(), "rehearsal on the subscription: ", false);
            _ = self.waitIdle(broke_id, b, 120_000);
            _ = try self.mail(broke_slug, broke_id, "FIN-1", "Code word FIN-1. Call pleroma_done with the summary broke done.");
        }
        const here = self.waitMail(broke_id, if (rehearse) "counted" else "broke here", 300_000);
        const done = self.waitState(broke_id, &.{ "done", "failed", "lost", "paused" }, 240_000) orelse "timeout";
        const evs = try self.events(ta);
        const moved = mailFromTo(evs, "pleroma", archon_id, broke_slug ++ " moved to the subscription");
        self.check("8. it relaunches (fresh with no transcript, else resume) and does its brief, and the Archon has the \"moved to the subscription\" mail", std.mem.eql(u8, mode, if (fresh) "fresh" else "resume") and here.ok and moved != null, "relaunch mode {s}; its brief's first mail: {} ({s}); state {s}; mail: {s}", .{ mode, here.ok, here.why, done, if (moved) |m| str(payload(m, "mail_sent").?, "text") else "none" });
        if (!std.mem.eql(u8, done, "done")) self.settle(broke_id);
    }

    // ---- the whole run ---------------------------------------------------------------

    /// A step's error is recorded as a failed check, and the run goes on to the next step.
    fn failedStep(self: *Live, step: []const u8, err: anyerror) void {
        self.check(step, false, "the step stopped: {t}", .{err});
    }

    fn paidRun(self: *Live) !void {
        if (!try self.stepsSpawnAndMail()) return self.settle(paid_id);
        if (!self.spendOk("steps 1-2")) return self.settle(paid_id);
        self.stepTally() catch |err| self.failedStep("3. the tally", err);
        self.stepBackground() catch |err| self.failedStep("4. background work", err);
        if (!self.spendOk("step 4")) return self.settle(paid_id);
        self.stepProbe(true) catch |err| self.failedStep("4. the probe", err);
        if (!self.spendOk("the probe")) return self.settle(paid_id);
        const resumed = (try self.stepPauseSwap()) orelse return self.settle(paid_id);
        const sw = (try self.stepSwitch(resumed.mark, resumed.t_resume)) orelse return self.settle(paid_id);
        self.stepInteractive(sw.seq, sw.ts) catch |err| self.failedStep("7. back interactive", err);
        self.settle(paid_id);
        self.stepBroke(false) catch |err| self.failedStep("8. a refusal on the first turn", err);
    }

    /// Free mode: step 8 with step 2's routes rehearsed on the subscription, then the probe on
    /// the subscription. No money.
    fn freeRun(self: *Live) void {
        self.stepBroke(true) catch |err| self.failedStep("8. a refusal on the first turn", err);
        self.settle(broke_id);
        self.stepProbe(false) catch |err| self.failedStep("4. the probe (subscription rehearsal)", err);
    }

    /// Copies this run's files out of the folders the next run's setup clears.
    fn keepEvidence(self: *Live) void {
        const a = self.mem();
        const dir = std.fmt.allocPrint(a, "{s}\\evidence\\{s}-{d}", .{ self.scratch, if (self.free) "free" else "full", self.t0 }) catch return;
        Dir.cwd().createDirPath(io, dir) catch return;
        const files = [_][2][]const u8{
            .{ self.data, "events.jsonl" },   .{ self.data, "pleroma.log" },          .{ self.data, "api-spend.json" },
            .{ self.probe_dir, "stream.jsonl" }, .{ self.probe_dir, "stream-subscription.jsonl" }, .{ self.scratch, "runner-tab.txt" },
        };
        for (files) |f| {
            const from = std.fs.path.join(a, &.{ f[0], f[1] }) catch continue;
            if (!exists(from)) continue;
            const to = std.fs.path.join(a, &.{ dir, f[1] }) catch continue;
            Dir.cwd().copyFile(from, Dir.cwd(), to, io, .{}) catch {};
        }
        self.note("evidence kept in {s}", .{dir});
    }
};

test "live: API billing (an API Familiar end to end, through Rex and real Claude Code)" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    if (std.mem.eql(u8, rt.env().get("PLEROMA_LIVE_BILLING_DRY") orelse "", "1")) return error.SkipZigTest;
    var l: Live = undefined;
    try l.init();
    defer l.deinit();
    l.keyBefore();
    defer l.keyAfter();
    defer l.removeKey();
    l.readLedger();
    if (!l.free and l.previous_usd >= refuse_usd) {
        std.debug.print("{s} says earlier attempts spent ${d:.4}, so a paid run would pass the $0.50 allowed. Delete it by hand to count again.\n", .{ l.ledger_path, l.previous_usd });
        return error.LedgerFull;
    }
    const before = try l.sessionsLabelled(l.mem(), archon_label);
    defer l.killNew(before);

    try l.setupFolders();
    try l.placeKey();
    try l.startServe();
    defer l.stopServe();
    try l.summon();
    if (l.free) {
        l.freeRun();
    } else {
        l.paidRun() catch |err| l.failedStep("the paid steps", err);
    }
    _ = l.spendOk("the run");
    l.shutdown();
    l.keepEvidence();
    if (l.failed() > 0) return error.LiveChecksFailed;
}
