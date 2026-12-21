//! The v1 event log line: one JSON object per line of events.jsonl. Field
//! order in each struct is the JSON field order, so it is part of the format.

const std = @import("std");
const model = @import("model.zig");
const machine = @import("machine.zig");
const types = @import("../kamea/types.zig");
const square = @import("../kamea/square.zig");

const AgentKind = model.AgentKind;
const Effort = model.Effort;
const AgentState = model.AgentState;
const AskKind = model.AskKind;
const AskClose = model.AskClose;
const CodexKind = model.CodexKind;
const LaunchMode = model.LaunchMode;
const OracleMode = model.OracleMode;
const Provenance = types.Provenance;
const Transform = square.Transform;

pub const format_version: u32 = 1;

pub const ArchonSummoned = struct {
    id: []const u8,
    name: []const u8,
    goal: []const u8,
    cwd: []const u8,
    agent: ?AgentKind = null,
    harness: ?[]const u8 = null,
};
pub const FamiliarSpawned = struct {
    id: []const u8,
    archon: []const u8,
    slug: []const u8,
    agent: AgentKind,
    model: ?[]const u8 = null,
    effort: ?Effort = null,
    worktree: bool = false,
    cwd: []const u8,
    brief_file: ?[]const u8 = null,
    verify: ?[]const u8 = null,
    verify_timeout_s: ?u32 = null,
    harness: ?[]const u8 = null,
    /// Written only as "api": core never writes .subscription, so a line without billing reads as today's.
    billing: ?model.Billing = null,
    /// Written only when "api" was asked for and not given: why.
    billing_note: ?[]const u8 = null,
    /// Horos reviews the submission. Core writes true or leaves it out.
    review: ?bool = null,
};
/// A gated Familiar's pleroma_done: round counts from 1.
pub const ReviewSubmitted = struct { agent: []const u8, round: u32, summary: []const u8 };
pub const VerifyStarted = struct { agent: []const u8, round: u32 };
pub const VerifyFinished = struct {
    agent: []const u8,
    round: u32,
    exit_code: ?u32 = null,
    timed_out: bool = false,
    output_tail: []const u8,
    /// true when serve stopped the run because its output passed verify.log's size limit.
    /// Otherwise null, and left out of the line, so the lines before it read the same.
    output_capped: ?bool = null,

    pub fn passed(self: VerifyFinished) bool {
        return self.exit_code == 0 and !self.timed_out and !(self.output_capped orelse false);
    }
};
pub const ReviewEscalated = struct { agent: []const u8, round: u32, reason: model.EscalationReason };
/// `by` is the decider's agent id.
pub const ReviewFinished = struct { agent: []const u8, round: u32, verdict: model.Verdict, by: []const u8, notes: ?[]const u8 = null };
pub const ReviewCancelled = struct { agent: []const u8, round: u32, why: model.CancelReason };
pub const Launched = struct {
    agent: []const u8,
    token_hash: []const u8,
    session_id: ?[]const u8 = null,
    mode: LaunchMode,
    /// Optional engine override for Aeon relaunches when default_aeon changes.
    agent_kind: ?AgentKind = null,
    harness: ?[]const u8 = null,
};
pub const StateChanged = struct { agent: []const u8, from: AgentState, to: AgentState, cause: machine.Cause };
/// Read-only placeholder for retired v1 log lines so historical logs keep sequential replay.
pub const LegacyNoop = struct {};
/// `instruction` marks a pause or sleep request.
pub const MailSent = struct { from: []const u8, to: []const u8, text: []const u8, reply_to: ?u64 = null, instruction: bool = false };
pub const MailRead = struct { agent: []const u8, through: u64 };
pub const AskOpened = struct { archon: []const u8, agent: []const u8, kind: AskKind, text: []const u8, choices: []const []const u8 = &.{}, request: ?u64 = null };
pub const AskClosed = struct { ask: u64, how: AskClose, answer: ?[]const u8 = null };
pub const CodexAdded = struct { agent: []const u8, archon: []const u8, kind: CodexKind, text: []const u8 };
pub const LongRunReported = struct { agent: []const u8 };
pub const MailWithdrawn = struct { mail: u64 };
/// A Familiar moved from the API key to the subscription. detail is the reason as a
/// phrase. fresh is written only as true: the session has no transcript to resume, so
/// the relaunch starts a new conversation from the brief.
pub const BillingSwitched = struct { agent: []const u8, reason: model.SwitchReason, detail: []const u8, fresh: ?bool = null };
pub const RexBound = struct { agent: []const u8, session_id: []const u8, window_id: []const u8, block_id: []const u8 };
/// A square value and its z score in a cast.
pub const Anomaly = struct { value: u8, z: f64 };
/// An Archon's Kamea genesis: the transform of its planetary square and the
/// first cast on it. magic_line is a line name such as "row 2", or null.
pub const KameaGenesis = struct {
    archon: []const u8,
    provenance: Provenance,
    transform: Transform,
    samples: u32,
    attractor: Anomaly,
    void: Anomaly,
    power: f64,
    magic_line: ?[]const u8 = null,
    /// The Archon's name was drawn by lot, not given.
    name_drawn: bool = false,
};
/// An oracle cast by agent on its Archon's square. The readings are the
/// strategies (or caller options) the Attractor and Void values read.
pub const KameaCast = struct {
    archon: []const u8,
    agent: []const u8,
    mode: OracleMode,
    provenance: Provenance,
    samples: u32,
    attractor: Anomaly,
    void: Anomaly,
    power: f64,
    magic_line: ?[]const u8 = null,
    question: ?[]const u8 = null,
    reading_attractor: []const u8,
    reading_void: []const u8,
};

/// An Aeon's first appearance. id is a model.aeons id.
pub const AeonCreated = struct {
    id: []const u8,
    name: []const u8,
    cwd: []const u8,
    agent: ?AgentKind = null,
    harness: ?[]const u8 = null,
};

/// The commit the review's diff starts from.
pub const BaseRecorded = struct { agent: []const u8, base: []const u8 };
/// The round's packet is to be written.
pub const PacketRequested = struct { agent: []const u8, round: u32 };
/// The packet is written and the review waits, or waits again after Horos slept or was lost.
/// fingerprint: the folder's, taken just before the packet; author_dir: Horos may read the folder.
/// A requeue carries neither, and keeps the gate's.
pub const ReviewQueued = struct { agent: []const u8, round: u32, fingerprint: ?[]const u8 = null, author_dir: ?bool = null };
/// An Aeon takes a review. `lost` counts how many times he was lost on this review; null is 0.
/// author_dir: this launch may read the author's folder. Core writes true or leaves it out.
pub const ReviewStarted = struct { agent: []const u8, round: u32, aeon: []const u8, lost: ?u32 = null, author_dir: ?bool = null };
/// The Aeon reviewing this Familiar took his first prompt: the review's launch didn't stall.
pub const ReviewTaken = struct { agent: []const u8, round: u32 };

/// An agent asked to run a gated action. display is what the user sees, action is what runs
/// (JSON), login is the GitHub login it runs as, head the PR head it was filed against.
pub const ApprovalRequested = struct {
    archon: []const u8,
    requester: []const u8,
    kind: model.ApprovalKind,
    repo: []const u8,
    summary: []const u8,
    display: []const u8,
    action: []const u8,
    rule: model.ApprovalRule,
    login: ?[]const u8 = null,
    head: ?[]const u8 = null,
    conditions: []const model.Condition = &.{},
};
/// The user's answer. conditions and note apply to an approval; reason to a denial.
pub const ApprovalDecided = struct { request: u64, approved: bool, conditions: []const model.Condition = &.{}, note: ?[]const u8 = null, reason: ?[]const u8 = null };
/// A request moved to a new status. head is the PR head seen at the move.
/// base: a merge's new base branch, with a move to pending (older logs have none).
pub const ApprovalMoved = struct { request: u64, to: model.ApprovalStatus, detail: ?[]const u8 = null, head: ?[]const u8 = null, base: ?[]const u8 = null };

pub const Event = union(enum) {
    archon_summoned: ArchonSummoned,
    familiar_spawned: FamiliarSpawned,
    launched: Launched,
    state_changed: StateChanged,
    legacy_noop: LegacyNoop,
    mail_sent: MailSent,
    mail_read: MailRead,
    ask_opened: AskOpened,
    ask_closed: AskClosed,
    codex_added: CodexAdded,
    long_run_reported: LongRunReported,
    mail_withdrawn: MailWithdrawn,
    rex_bound: RexBound,
    kamea_genesis: KameaGenesis,
    kamea_cast: KameaCast,
    review_submitted: ReviewSubmitted,
    verify_started: VerifyStarted,
    verify_finished: VerifyFinished,
    review_escalated: ReviewEscalated,
    review_finished: ReviewFinished,
    review_cancelled: ReviewCancelled,
    billing_switched: BillingSwitched,
    aeon_created: AeonCreated,
    base_recorded: BaseRecorded,
    packet_requested: PacketRequested,
    review_queued: ReviewQueued,
    review_started: ReviewStarted,
    review_taken: ReviewTaken,
    approval_requested: ApprovalRequested,
    approval_decided: ApprovalDecided,
    approval_moved: ApprovalMoved,
};

/// `v` has no default, so a line without it fails to decode.
pub const Line = struct { v: u32, seq: u64, ts: i64, ev: Event };

/// One JSON object, no newline at the end.
pub fn encode(arena: std.mem.Allocator, line: Line) ![]u8 {
    return std.json.Stringify.valueAlloc(arena, line, .{ .emit_null_optional_fields = false });
}

/// Strings in the result are copies, not slices of `bytes`.
pub fn decode(arena: std.mem.Allocator, bytes: []const u8) !Line {
    const line = std.json.parseFromSliceLeaky(Line, arena, bytes, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = false,
    }) catch |err| {
        const Probe = struct { v: u32 };
        const probe = std.json.parseFromSliceLeaky(Probe, arena, bytes, .{ .ignore_unknown_fields = true }) catch return err;
        if (probe.v != format_version) return error.UnsupportedVersion;
        if (decodeLegacy(arena, bytes)) |legacy| return legacy;
        return err;
    };
    if (line.v != format_version) return error.UnsupportedVersion;
    return line;
}

/// Read-only decoder for historical v1 lines written before Antigravity support was removed:
/// - `conversation_bound` -> `.legacy_noop` (keeps seq monotonic on replay)
/// - `archon_summoned` / `familiar_spawned` carrying `"agent":"agy"` and/or `"level"` ->
///   remapped to `"agent":"custom"` with `"level"` stripped, then parsed strictly.
fn decodeLegacy(arena: std.mem.Allocator, bytes: []const u8) ?Line {
    var parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{ .allocate = .alloc_always }) catch return null;
    if (parsed != .object) return null;
    const v_val = parsed.object.get("v") orelse return null;
    if (v_val != .integer or v_val.integer != format_version) return null;
    const seq_val = parsed.object.get("seq") orelse return null;
    if (seq_val != .integer or seq_val.integer < 0) return null;
    const ts_val = parsed.object.get("ts") orelse return null;
    if (ts_val != .integer) return null;
    const ev_ptr = parsed.object.getPtr("ev") orelse return null;
    if (ev_ptr.* != .object or ev_ptr.object.count() != 1) return null;
    if (ev_ptr.object.get("conversation_bound")) |cb| {
        if (cb != .object) return null;
        return .{ .v = format_version, .seq = @intCast(seq_val.integer), .ts = ts_val.integer, .ev = .{ .legacy_noop = .{} } };
    }
    var changed = false;
    for ([_][]const u8{ "archon_summoned", "familiar_spawned" }) |tag| {
        if (ev_ptr.object.getPtr(tag)) |payload| {
            if (payload.* != .object) return null;
            if (payload.object.swapRemove("level")) changed = true;
            if (payload.object.getPtr("agent")) |ag| {
                if (ag.* == .string and std.mem.eql(u8, ag.string, "agy")) {
                    ag.* = .{ .string = "custom" };
                    changed = true;
                }
            }
        }
    }
    if (!changed) return null;
    const rewritten = std.json.Stringify.valueAlloc(arena, parsed, .{}) catch return null;
    return std.json.parseFromSliceLeaky(Line, arena, rewritten, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = false,
    }) catch null;
}
