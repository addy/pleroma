//! The server's state, rebuilt from the event log. apply is the only code that
//! changes it; replay is apply over every line of the log. Pure: no I/O.

const std = @import("std");
const model = @import("model.zig");
const identity = @import("identity.zig");
const event = @import("event.zig");

const Allocator = std.mem.Allocator;
const Role = model.Role;
const AgentKind = model.AgentKind;
const Effort = model.Effort;
const AgentState = model.AgentState;
const AskKind = model.AskKind;
const AskClose = model.AskClose;
const CodexKind = model.CodexKind;
const TokenHash = identity.TokenHash;

/// Where a submission is on its way to Horos: none, its packet being written, waiting in the queue, or under review.
pub const ReviewStep = enum { none, packing, queued, reviewing };
/// What the API and the pane show for a Familiar in review.
pub const ReviewPhase = enum { verifying, packing, queued, reviewing, deciding };

/// A gated Familiar's review record: its verify command, whether Horos reviews it, and the state
/// of the current submission.
pub const Gate = struct {
    verify: ?[]const u8 = null,
    verify_timeout_s: u32 = 0,
    /// The latest submission's number, starting at 1.
    round: u32 = 0,
    /// That submission's `done` text.
    summary: ?[]const u8 = null,
    /// A `verify_started` for `round` with no `verify_finished`, `review_finished` or `review_cancelled` since. Boot re-runs it.
    verify_running: bool = false,
    /// Failures in a row, 0 after a pass.
    verify_fails: u32 = 0,
    /// An Archon's fix granted one more round, so the next failure goes straight back to the Archon.
    granted: bool = false,
    /// Waiting for the Archon's verdict, and why.
    escalated: ?model.EscalationReason = null,
    /// Horos reviews each submission.
    review: bool = false,
    /// The commit the review's diff starts from.
    base: ?[]const u8 = null,
    review_step: ReviewStep = .none,
    /// The seq of this round's first `review_queued`: the queue's order.
    queued_seq: u64 = 0,
    /// Horos's fix verdicts so far.
    horos_fixes: u32 = 0,
    /// The folder's fingerprint from this round's packet (its `review_queued`), for the tree check.
    fingerprint: ?[]const u8 = null,
    /// This round's Horos may read the author's folder.
    author_dir: bool = false,
    /// The fingerprint and notes of Horos's last fix verdict: a resubmit at the same
    /// fingerprint disputes it. Any other `review_finished` clears both.
    fix_fingerprint: ?[]const u8 = null,
    fix_notes: ?[]const u8 = null,
};

/// An Aeon's own record: why he last slept, and the review he is on.
pub const AeonRecord = struct {
    /// He was put to sleep because serve stopped (cause server_stop), so wake_aeons wakes him.
    server_slept: bool = false,
    /// The Familiar he is reviewing.
    reviewing: ?[]const u8 = null,
    /// That review's round.
    round: u32 = 0,
    /// How many times he was lost on that review.
    lost: u32 = 0,
    /// When he started it.
    started_ms: i64 = 0,
    /// That review's launch may read the author's folder.
    author_dir: bool = false,
    /// He took his first prompt on it (review_taken): his launch didn't stall.
    taken: bool = false,
};

pub const Agent = struct {
    id: []const u8,
    role: Role,
    /// Display name: "Sabaoth", or the slug.
    name: []const u8,
    /// A Familiar's Archon id; null for an Archon and for an Aeon.
    archon: ?[]const u8,
    /// .claude or .custom.
    kind: AgentKind,
    /// Configured harness name when kind == .custom (e.g. "copilot").
    harness: ?[]const u8 = null,
    model: ?[]const u8 = null,
    effort: ?Effort = null,
    worktree: bool = false,
    cwd: []const u8,
    goal: ?[]const u8 = null,
    brief_file: ?[]const u8 = null,
    /// Null for every Archon, and for every Familiar spawned with neither verify nor review.
    gate: ?Gate = null,
    /// Null for every Archon and Familiar.
    aeon: ?AeonRecord = null,
    state: AgentState,
    state_since_ms: i64,
    launched_ms: i64 = 0,
    token_hash: ?TokenHash = null,
    session_id: ?[]const u8 = null,
    read_through: u64 = 0,
    long_run_reported: bool = false,
    rex_session: ?[]const u8 = null,
    rex_window: ?[]const u8 = null,
    rex_block: ?[]const u8 = null,
    /// What the next launch uses.
    billing: model.Billing = .subscription,
    /// What the running process was launched with.
    launched_billing: model.Billing = .subscription,
    /// The latest switch to the subscription, if any.
    switch_reason: ?model.SwitchReason = null,
    switch_detail: ?[]const u8 = null,
    /// That switch relaunches a new conversation from the brief.
    switch_fresh: bool = false,

    /// A process still running on the key after a switch. Derived: no event stores it.
    pub fn switchPending(self: *const Agent) bool {
        return self.role == .familiar and self.billing == .subscription and self.launched_billing == .api;
    }

    /// The Archon this agent belongs to: an Archon's own id, a Familiar's Archon,
    /// and null for an Aeon, who belongs to no Archon.
    pub fn ownerArchon(self: *const Agent) ?[]const u8 {
        return switch (self.role) {
            .archon => self.id,
            .familiar => self.archon.?,
            .aeon => null,
        };
    }

    /// Where a Familiar held in review is: null unless it is a Familiar in in_review with a gate.
    pub fn reviewPhase(self: *const Agent) ?ReviewPhase {
        if (self.role != .familiar or self.state != .in_review) return null;
        const g = self.gate orelse return null;
        if (g.escalated != null) return .deciding;
        if (g.verify_running) return .verifying;
        return switch (g.review_step) {
            .none => .deciding,
            .packing => .packing,
            .queued => .queued,
            .reviewing => .reviewing,
        };
    }
};

pub const Mail = struct {
    seq: u64,
    ts: i64,
    from: []const u8,
    to: []const u8,
    text: []const u8,
    reply_to: ?u64,
    instruction: bool,
    withdrawn: bool = false,
};

pub const Ask = struct {
    seq: u64,
    ts: i64,
    archon: []const u8,
    agent: []const u8,
    kind: AskKind,
    text: []const u8,
    choices: []const []const u8,
    closed: ?AskClose = null,
    answer: ?[]const u8 = null,
    /// The request an approval ask is about.
    request: ?u64 = null,
};

/// A gated action an agent asked to run. Strings are the State's.
pub const Request = struct {
    seq: u64,
    ts: i64,
    archon: []const u8,
    requester: []const u8,
    kind: model.ApprovalKind,
    repo: []const u8,
    summary: []const u8,
    display: []const u8,
    action: []const u8,
    rule: model.ApprovalRule,
    login: ?[]const u8,
    head: ?[]const u8,
    conditions: []const model.Condition,
    note: ?[]const u8 = null,
    status: model.ApprovalStatus,
    detail: ?[]const u8 = null,
    /// The open approval ask for this request, if any.
    ask: ?u64 = null,
    /// The head a CI-failed mail was already sent for.
    ci_mailed_head: ?[]const u8 = null,
    /// A merge's base branch as last approved, when the PR's base changed since it was filed
    /// (null: the action's base holds).
    base: ?[]const u8 = null,
    status_since: i64,
};

pub const Entry = struct { seq: u64, ts: i64, agent: []const u8, archon: []const u8, kind: CodexKind, text: []const u8 };

/// An Archon's Kamea genesis, with the seq and ts of its line. Strings are the State's.
pub const Genesis = struct { seq: u64, ts: i64, ev: event.KameaGenesis };
/// The latest oracle cast on an Archon's square. Strings are the State's.
pub const Cast = struct { seq: u64, ts: i64, ev: event.KameaCast };

pub const ApplyError = error{ OutOfMemory, OutOfOrder, UnknownAgent, DuplicateAgent, UnknownAsk, UnknownMail, BadHash, BadTransition };
pub const ReplayError = ApplyError || error{ CorruptLine, UnsupportedVersion };

pub const ReplayDiag = struct {
    /// Lines applied.
    lines: usize = 0,
    /// The last line was cut off and skipped.
    torn_tail: bool = false,
    /// The last line was applied but has no line end.
    needs_newline: bool = false,
    /// Length of the prefix holding every applied line and its line end.
    valid_bytes: usize = 0,
    /// Physical 1-based line number, counting empty lines.
    bad_line: ?usize = null,
};

pub const State = struct {
    gpa: Allocator,
    /// Owns every record and every string the State keeps.
    arena_state: std.heap.ArenaAllocator,
    by_id: std.StringArrayHashMapUnmanaged(*Agent) = .empty,
    mail: std.ArrayList(*Mail) = .empty,
    asks: std.ArrayList(*Ask) = .empty,
    requests: std.ArrayList(*Request) = .empty,
    request_by_seq: std.AutoHashMapUnmanaged(u64, *Request) = .empty,
    codex: std.ArrayList(*Entry) = .empty,
    mail_by_seq: std.AutoHashMapUnmanaged(u64, *Mail) = .empty,
    ask_by_seq: std.AutoHashMapUnmanaged(u64, *Ask) = .empty,
    /// By Archon id. An Archon summoned before the Kamea has none.
    genesis: std.StringArrayHashMapUnmanaged(*Genesis) = .empty,
    /// The latest cast, by Archon id.
    casts: std.StringArrayHashMapUnmanaged(*Cast) = .empty,
    /// Mail read cursor for the external Abraxas principal.
    abraxas_read_through: u64 = 0,
    next_seq: u64 = 1,

    pub fn init(gpa: Allocator) State {
        return .{ .gpa = gpa, .arena_state = .init(gpa) };
    }

    pub fn deinit(self: *State) void {
        self.by_id.deinit(self.gpa);
        self.mail.deinit(self.gpa);
        self.asks.deinit(self.gpa);
        self.requests.deinit(self.gpa);
        self.request_by_seq.deinit(self.gpa);
        self.codex.deinit(self.gpa);
        self.mail_by_seq.deinit(self.gpa);
        self.ask_by_seq.deinit(self.gpa);
        self.genesis.deinit(self.gpa);
        self.casts.deinit(self.gpa);
        self.arena_state.deinit();
        self.* = undefined;
    }

    /// Applies one log line. On an error nothing has changed.
    pub fn apply(self: *State, line: event.Line) ApplyError!void {
        if (line.seq != self.next_seq) return error.OutOfOrder;
        try self.applyEvent(line.seq, line.ts, line.ev);
        self.next_seq += 1;
    }

    fn applyEvent(self: *State, seq: u64, ts: i64, ev: event.Event) ApplyError!void {
        switch (ev) {
            .archon_summoned => |e| {
                if (self.by_id.contains(e.id)) return error.DuplicateAgent;
                try self.addAgent(.{
                    .id = e.id,
                    .role = .archon,
                    .name = e.name,
                    .archon = null,
                    .kind = e.agent orelse .claude,
                    .harness = e.harness,
                    .cwd = e.cwd,
                    .goal = e.goal,
                    .state = .working,
                    .state_since_ms = ts,
                });
            },
            .familiar_spawned => |e| {
                const archon = self.mut(e.archon) orelse return error.UnknownAgent;
                if (archon.role != .archon) return error.UnknownAgent;
                if (self.by_id.contains(e.id)) return error.DuplicateAgent;
                const review = e.review orelse false;
                try self.addAgent(.{
                    .id = e.id,
                    .role = .familiar,
                    .name = e.slug,
                    .archon = e.archon,
                    .kind = e.agent,
                    .harness = e.harness,
                    .model = e.model,
                    .effort = e.effort,
                    .worktree = e.worktree,
                    .cwd = e.cwd,
                    .brief_file = e.brief_file,
                    .gate = if (e.verify != null or review) .{
                        .verify = e.verify,
                        .verify_timeout_s = if (e.verify != null) e.verify_timeout_s orelse (model.Limits{}).verify_timeout_default_s else 0,
                        .review = review,
                    } else null,
                    .billing = e.billing orelse .subscription,
                    .state = .starting,
                    .state_since_ms = ts,
                });
            },
            .launched => |e| {
                const a = self.mut(e.agent) orelse return error.UnknownAgent;
                const h = identity.hashFromHex(e.token_hash) catch return error.BadHash;
                const session = if (e.session_id) |s| try self.dupe(s) else a.session_id;
                a.token_hash = h;
                a.session_id = session;
                a.launched_ms = ts;
                a.long_run_reported = false;
                a.launched_billing = a.billing;
                if (e.agent_kind) |k| {
                    a.kind = k;
                    a.harness = if (e.harness) |hs| try self.dupe(hs) else null;
                }
                // Every launch gets a new tab: the old one's ids no longer name this agent (P3 call 18).
                a.rex_session = null;
                a.rex_window = null;
                a.rex_block = null;
            },
            .state_changed => |e| {
                const a = self.mut(e.agent) orelse return error.UnknownAgent;
                if (a.state != e.from) return error.BadTransition;
                // Core only reaches in_review through a gated submit; a log that says otherwise is refused.
                // A review-only Familiar (review without verify) has a gate too, so it passes.
                if (e.to == .in_review and a.gate == null) return error.BadTransition;
                a.state = e.to;
                a.state_since_ms = ts;
                if (a.aeon) |*r| r.server_slept = e.to == .sleeping and e.cause == .server_stop;
            },
            .legacy_noop => {},
            .mail_sent => |e| {
                const to_abraxas = std.mem.eql(u8, e.to, model.abraxas_sender);
                const from_special = std.mem.eql(u8, e.from, model.system_sender) or std.mem.eql(u8, e.from, model.abraxas_sender);
                if (!to_abraxas and !self.by_id.contains(e.to)) return error.UnknownAgent;
                if (!from_special and !self.by_id.contains(e.from)) return error.UnknownAgent;
                const m = try self.mem().create(Mail);
                m.* = .{
                    .seq = seq,
                    .ts = ts,
                    .from = try self.dupe(e.from),
                    .to = try self.dupe(e.to),
                    .text = try self.dupe(e.text),
                    .reply_to = e.reply_to,
                    .instruction = e.instruction,
                };
                try self.mail.ensureUnusedCapacity(self.gpa, 1);
                try self.mail_by_seq.put(self.gpa, seq, m);
                self.mail.appendAssumeCapacity(m);
            },
            .mail_read => |e| {
                if (std.mem.eql(u8, e.agent, model.abraxas_sender)) {
                    self.abraxas_read_through = @max(self.abraxas_read_through, e.through);
                } else {
                    const a = self.mut(e.agent) orelse return error.UnknownAgent;
                    a.read_through = @max(a.read_through, e.through);
                }
            },
            .ask_opened => |e| {
                if (!self.by_id.contains(e.archon) or !self.by_id.contains(e.agent)) return error.UnknownAgent;
                const req = if (e.request) |rs| (self.request_by_seq.get(rs) orelse return error.UnknownAsk) else null;
                const choices = try self.mem().alloc([]const u8, e.choices.len);
                for (e.choices, choices) |c, *out| out.* = try self.dupe(c);
                const k = try self.mem().create(Ask);
                k.* = .{
                    .seq = seq,
                    .ts = ts,
                    .archon = try self.dupe(e.archon),
                    .agent = try self.dupe(e.agent),
                    .kind = e.kind,
                    .text = try self.dupe(e.text),
                    .choices = choices,
                    .request = e.request,
                };
                try self.asks.ensureUnusedCapacity(self.gpa, 1);
                try self.ask_by_seq.put(self.gpa, seq, k);
                self.asks.appendAssumeCapacity(k);
                if (req) |r| r.ask = seq;
            },
            .ask_closed => |e| {
                const k = self.ask_by_seq.get(e.ask) orelse return error.UnknownAsk;
                if (k.closed != null) return error.UnknownAsk;
                const answer = if (e.answer) |s| try self.dupe(s) else null;
                k.closed = e.how;
                k.answer = answer;
                if (k.request) |rs| if (self.request_by_seq.get(rs)) |r| {
                    if (r.ask == e.ask) r.ask = null;
                };
            },
            .approval_requested => |e| {
                if (!self.by_id.contains(e.archon)) return error.UnknownAgent;
                const conditions = try self.mem().dupe(model.Condition, e.conditions);
                const r = try self.mem().create(Request);
                r.* = .{
                    .seq = seq,
                    .ts = ts,
                    .archon = try self.dupe(e.archon),
                    .requester = try self.dupe(e.requester),
                    .kind = e.kind,
                    .repo = try self.dupe(e.repo),
                    .summary = try self.dupe(e.summary),
                    .display = try self.dupe(e.display),
                    .action = try self.dupe(e.action),
                    .rule = e.rule,
                    .login = if (e.login) |s| try self.dupe(s) else null,
                    .head = if (e.head) |s| try self.dupe(s) else null,
                    .conditions = conditions,
                    .status = .pending,
                    .status_since = ts,
                };
                try self.requests.ensureUnusedCapacity(self.gpa, 1);
                try self.request_by_seq.put(self.gpa, seq, r);
                self.requests.appendAssumeCapacity(r);
            },
            .approval_decided => |e| {
                const r = self.request_by_seq.get(e.request) orelse return error.UnknownAsk;
                if (e.approved) {
                    const conditions = try self.mem().dupe(model.Condition, e.conditions);
                    const note = if (e.note) |s| try self.dupe(s) else null;
                    r.conditions = conditions;
                    r.note = note;
                }
            },
            .approval_moved => |e| {
                const r = self.request_by_seq.get(e.request) orelse return error.UnknownAsk;
                const detail = if (e.detail) |s| try self.dupe(s) else null;
                const head = if (e.head) |s| try self.dupe(s) else null;
                r.status = e.to;
                r.detail = detail;
                r.status_since = ts;
                if (head != null) {
                    if (e.to == .waiting and std.mem.eql(u8, e.detail orelse "", "ci_failed")) r.ci_mailed_head = head else r.head = head;
                }
                if (e.base) |b| r.base = try self.dupe(b);
            },
            .codex_added => |e| {
                if (!self.by_id.contains(e.agent) or !self.by_id.contains(e.archon)) return error.UnknownAgent;
                const entry = try self.mem().create(Entry);
                entry.* = .{
                    .seq = seq,
                    .ts = ts,
                    .agent = try self.dupe(e.agent),
                    .archon = try self.dupe(e.archon),
                    .kind = e.kind,
                    .text = try self.dupe(e.text),
                };
                try self.codex.append(self.gpa, entry);
            },
            .long_run_reported => |e| {
                const a = self.mut(e.agent) orelse return error.UnknownAgent;
                a.long_run_reported = true;
            },
            .mail_withdrawn => |e| {
                const m = self.mail_by_seq.get(e.mail) orelse return error.UnknownMail;
                m.withdrawn = true;
            },
            .rex_bound => |e| {
                const a = self.mut(e.agent) orelse return error.UnknownAgent;
                const session = try self.dupe(e.session_id);
                const window = try self.dupe(e.window_id);
                const block = try self.dupe(e.block_id);
                a.rex_session = session;
                a.rex_window = window;
                a.rex_block = block;
            },
            .kamea_genesis => |e| {
                const a = self.mut(e.archon) orelse return error.UnknownAgent;
                if (a.role != .archon) return error.UnknownAgent;
                if (self.genesis.contains(a.id)) return error.DuplicateAgent;
                var copy = e;
                copy.archon = a.id;
                copy.magic_line = if (e.magic_line) |s| try self.dupe(s) else null;
                const g = try self.mem().create(Genesis);
                g.* = .{ .seq = seq, .ts = ts, .ev = copy };
                try self.genesis.put(self.gpa, a.id, g);
            },
            .review_submitted => |e| {
                const g = try self.gateOf(e.agent);
                g.round = e.round;
                g.summary = try self.dupe(e.summary);
                g.escalated = null;
                g.review_step = .none;
            },
            .verify_started => |e| (try self.gateOf(e.agent)).verify_running = true,
            .verify_finished => |e| {
                const g = try self.gateOf(e.agent);
                g.verify_running = false;
                if (e.passed()) {
                    g.verify_fails = 0;
                    // With review on, the Archon's grant carries through to Horos's verdict.
                    if (!g.review) g.granted = false;
                } else g.verify_fails += 1;
            },
            .review_escalated => |e| {
                const g = try self.gateOf(e.agent);
                g.escalated = e.reason;
                g.granted = false;
                g.review_step = .none;
                self.clearReviewer(e.agent);
            },
            .review_finished => |e| {
                const g = try self.gateOf(e.agent);
                // An unknown `by` is neither an Archon nor an Aeon.
                const by: ?Role = if (self.by_id.get(e.by)) |b| b.role else null;
                // Horos's fix records this round's fingerprint and his notes, for a dispute; any
                // other verdict clears them.
                const horos_fix = by == .aeon and e.verdict == .fix;
                const fix_notes: ?[]const u8 = if (horos_fix and e.notes != null) try self.dupe(e.notes.?) else null;
                g.verify_running = false;
                g.escalated = null;
                g.review_step = .none;
                self.clearReviewer(e.agent);
                g.fix_fingerprint = if (horos_fix) g.fingerprint else null;
                g.fix_notes = fix_notes;
                if (by == .archon and e.verdict == .fix) g.granted = true;
                if (by == .aeon) switch (e.verdict) {
                    .fix => g.horos_fixes += 1,
                    .pass => g.granted = false,
                    .fail => {},
                };
            },
            .review_cancelled => |e| {
                const g = try self.gateOf(e.agent);
                g.verify_running = false;
                g.escalated = null;
                g.review_step = .none;
                self.clearReviewer(e.agent);
            },
            .billing_switched => |e| {
                const a = self.mut(e.agent) orelse return error.UnknownAgent;
                if (a.role != .familiar or a.billing != .api) return error.BadTransition;
                const detail = try self.dupe(e.detail);
                a.billing = .subscription;
                a.switch_reason = e.reason;
                a.switch_detail = detail;
                a.switch_fresh = e.fresh orelse false;
            },
            .aeon_created => |e| {
                if (model.aeonById(e.id) == null) return error.UnknownAgent;
                if (self.by_id.contains(e.id)) return error.DuplicateAgent;
                // A3 sets the engine per launch.
                try self.addAgent(.{
                    .id = e.id,
                    .role = .aeon,
                    .name = e.name,
                    .archon = null,
                    .kind = e.agent orelse .claude,
                    .harness = e.harness,
                    .cwd = e.cwd,
                    .state = .starting,
                    .state_since_ms = ts,
                    .aeon = .{},
                });
            },
            .base_recorded => |e| {
                const g = try self.gateOf(e.agent);
                g.base = try self.dupe(e.base);
            },
            .packet_requested => |e| (try self.gateOf(e.agent)).review_step = .packing,
            .review_queued => |e| {
                const g = try self.gateOf(e.agent);
                // A new packet sets this round's fingerprint and grant afresh, so a later round
                // never inherits an earlier one's; a requeue keeps them.
                const new_packet = g.review_step == .packing;
                const fingerprint: ?[]const u8 = if (new_packet and e.fingerprint != null) try self.dupe(e.fingerprint.?) else null;
                if (new_packet) {
                    g.fingerprint = fingerprint;
                    g.author_dir = e.author_dir orelse false;
                }
                // A requeued review keeps its place.
                if (!(g.review_step == .reviewing and g.queued_seq != 0)) g.queued_seq = seq;
                g.review_step = .queued;
                self.clearReviewer(e.agent);
            },
            .review_started => |e| {
                const g = try self.gateOf(e.agent);
                const h = self.mut(e.aeon) orelse return error.UnknownAgent;
                if (h.role != .aeon) return error.UnknownAgent;
                const reviewing = try self.dupe(e.agent);
                g.review_step = .reviewing;
                if (h.aeon) |*r| {
                    r.reviewing = reviewing;
                    r.round = e.round;
                    r.lost = e.lost orelse 0;
                    r.started_ms = ts;
                    r.author_dir = e.author_dir orelse false;
                    r.taken = false;
                }
            },
            .review_taken => |e| {
                const r = self.reviewRecordOf(e.agent) orelse return error.BadTransition;
                if (r.round != e.round) return error.BadTransition;
                r.taken = true;
            },
            .kamea_cast => |e| {
                const a = self.mut(e.archon) orelse return error.UnknownAgent;
                if (a.role != .archon) return error.UnknownAgent;
                const by = self.mut(e.agent) orelse return error.UnknownAgent;
                var copy = e;
                copy.archon = a.id;
                copy.agent = by.id;
                copy.magic_line = if (e.magic_line) |s| try self.dupe(s) else null;
                copy.question = if (e.question) |s| try self.dupe(s) else null;
                copy.reading_attractor = try self.dupe(e.reading_attractor);
                copy.reading_void = try self.dupe(e.reading_void);
                const c = try self.mem().create(Cast);
                c.* = .{ .seq = seq, .ts = ts, .ev = copy };
                try self.casts.put(self.gpa, a.id, c);
            },
        }
    }

    /// Replays a whole log. See ReplayDiag for what it reports.
    pub fn replay(self: *State, log: []const u8, diag: *ReplayDiag) ReplayError!void {
        diag.* = .{};
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        var pos: usize = 0;
        var line_no: usize = 0;
        while (pos < log.len) {
            line_no += 1;
            const nl = std.mem.findScalarPos(u8, log, pos, '\n');
            const end = nl orelse log.len;
            const next = if (nl) |i| i + 1 else log.len;
            var text = log[pos..end];
            if (text.len > 0 and text[text.len - 1] == '\r') text = text[0 .. text.len - 1];
            if (text.len == 0) {
                pos = next;
                diag.valid_bytes = next;
                continue;
            }
            _ = scratch.reset(.retain_capacity);
            const line = event.decode(scratch.allocator(), text) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.UnsupportedVersion => {
                    diag.bad_line = line_no;
                    return error.UnsupportedVersion;
                },
                else => {
                    // Only a line cut off mid-write is torn; a complete bad line is corrupt.
                    if (nl == null and err == error.UnexpectedEndOfInput) {
                        diag.torn_tail = true;
                        return;
                    }
                    diag.bad_line = line_no;
                    return error.CorruptLine;
                },
            };
            self.apply(line) catch |err| {
                diag.bad_line = line_no;
                return err;
            };
            diag.lines += 1;
            if (nl == null) diag.needs_newline = true;
            diag.valid_bytes = next;
            pos = next;
        }
    }

    pub fn nextSeq(self: *const State) u64 {
        return self.next_seq;
    }

    pub fn get(self: *const State, id: []const u8) ?*const Agent {
        return self.by_id.get(id);
    }

    pub fn agentByBlock(self: *const State, block_id: []const u8) ?*const Agent {
        for (self.by_id.values()) |a| {
            if (a.rex_block) |b| if (std.mem.eql(u8, b, block_id)) return a;
        }
        return null;
    }

    /// Every agent, in creation order.
    pub fn agents(self: *const State) []const *const Agent {
        return self.by_id.values();
    }

    /// Every Aeon, in creation order.
    pub fn aeons(self: *const State, arena: Allocator) ![]const *const Agent {
        var out: std.ArrayList(*const Agent) = .empty;
        for (self.by_id.values()) |a| {
            if (a.role == .aeon) try out.append(arena, a);
        }
        return out.items;
    }

    pub fn familiarsOf(self: *const State, arena: Allocator, archon_id: []const u8) ![]const *const Agent {
        var out: std.ArrayList(*const Agent) = .empty;
        for (self.by_id.values()) |a| {
            if (a.archon) |owner| if (std.mem.eql(u8, owner, archon_id)) try out.append(arena, a);
        }
        return out.items;
    }

    /// The Familiars in in_review waiting for Horos, by the seq of their round's first review_queued.
    pub fn reviewQueue(self: *const State, arena: Allocator) ![]const *const Agent {
        var out: std.ArrayList(*const Agent) = .empty;
        for (self.by_id.values()) |a| {
            const g = a.gate orelse continue;
            if (a.role == .familiar and a.state == .in_review and g.review_step == .queued) try out.append(arena, a);
        }
        std.mem.sort(*const Agent, out.items, {}, queuedBefore);
        return out.items;
    }

    fn queuedBefore(_: void, x: *const Agent, y: *const Agent) bool {
        return x.gate.?.queued_seq < y.gate.?.queued_seq;
    }

    /// The Familiars in in_review whose packet is still to be written, in creation order.
    pub fn pendingPackets(self: *const State, arena: Allocator) ![]const *const Agent {
        var out: std.ArrayList(*const Agent) = .empty;
        for (self.by_id.values()) |a| {
            const g = a.gate orelse continue;
            if (a.role == .familiar and a.state == .in_review and g.review_step == .packing) try out.append(arena, a);
        }
        return out.items;
    }

    /// The Aeon reviewing this Familiar, or null.
    pub fn reviewerOf(self: *const State, familiar_id: []const u8) ?*const Agent {
        for (self.by_id.values()) |a| {
            const r = a.aeon orelse continue;
            if (r.reviewing) |id| if (std.mem.eql(u8, id, familiar_id)) return a;
        }
        return null;
    }

    /// The Familiars in in_review whose verify is running or was interrupted, in creation order.
    pub fn pendingVerifies(self: *const State, arena: Allocator) ![]const *const Agent {
        var out: std.ArrayList(*const Agent) = .empty;
        for (self.by_id.values()) |a| {
            const g = a.gate orelse continue;
            if (a.role == .familiar and a.state == .in_review and g.verify_running) try out.append(arena, a);
        }
        return out.items;
    }

    /// Live Familiars under one Archon, or under every Archon when archon_id is null.
    pub fn liveFamiliars(self: *const State, archon_id: ?[]const u8) u32 {
        var n: u32 = 0;
        for (self.by_id.values()) |a| {
            if (a.role != .familiar or !model.isLiveFamiliar(a.state)) continue;
            if (archon_id) |want| if (!std.mem.eql(u8, a.archon.?, want)) continue;
            n += 1;
        }
        return n;
    }

    /// The Archon that isn't retired with this display name (any case) or this exact id.
    pub fn activeArchon(self: *const State, name_or_id: []const u8) ?*const Agent {
        for (self.by_id.values()) |a| {
            if (a.role != .archon or a.state == .retired) continue;
            if (std.ascii.eqlIgnoreCase(a.name, name_or_id) or std.mem.eql(u8, a.id, name_or_id)) return a;
        }
        return null;
    }

    /// 1 + the number of Archons ever summoned with this pool name.
    pub fn generationFor(self: *const State, pool_name: []const u8) u32 {
        var n: u32 = 1;
        for (self.by_id.values()) |a| {
            if (a.role == .archon and std.ascii.eqlIgnoreCase(a.name, pool_name)) n += 1;
        }
        return n;
    }

    /// Mail to the agent (or "abraxas") after its read_through, skipping withdrawn mail.
    pub fn unread(self: *const State, arena: Allocator, agent_id: []const u8) ![]const *const Mail {
        var out: std.ArrayList(*const Mail) = .empty;
        const read_through: u64 = if (std.mem.eql(u8, agent_id, model.abraxas_sender))
            self.abraxas_read_through
        else
            (self.by_id.get(agent_id) orelse return out.items).read_through;
        for (self.mail.items) |m| {
            if (m.withdrawn or m.seq <= read_through) continue;
            if (std.mem.eql(u8, m.to, agent_id)) try out.append(arena, m);
        }
        return out.items;
    }

    pub fn mailBySeq(self: *const State, seq: u64) ?*const Mail {
        return self.mail_by_seq.get(seq);
    }

    /// Open asks, oldest first.
    pub fn openAsks(self: *const State, arena: Allocator) ![]const *const Ask {
        var out: std.ArrayList(*const Ask) = .empty;
        for (self.asks.items) |k| {
            if (k.closed == null) try out.append(arena, k);
        }
        return out.items;
    }

    pub fn requestBySeq(self: *const State, seq: u64) ?*const Request {
        return self.request_by_seq.get(seq);
    }

    /// Requests still in play (pending, waiting, queued, running), oldest first.
    pub fn openRequests(self: *const State, arena: Allocator) ![]const *const Request {
        var out: std.ArrayList(*const Request) = .empty;
        for (self.requests.items) |r| {
            if (model.approvalOpen(r.status)) try out.append(arena, r);
        }
        return out.items;
    }

    /// Every request of an Archon, oldest first.
    pub fn requestsOf(self: *const State, arena: Allocator, archon: []const u8) ![]const *const Request {
        var out: std.ArrayList(*const Request) = .empty;
        for (self.requests.items) |r| {
            if (std.mem.eql(u8, r.archon, archon)) try out.append(arena, r);
        }
        return out.items;
    }

    pub fn askBySeq(self: *const State, seq: u64) ?*const Ask {
        return self.ask_by_seq.get(seq);
    }

    /// The Archon's Kamea genesis, or null (none yet, or summoned before the Kamea).
    pub fn genesisOf(self: *const State, archon_id: []const u8) ?*const Genesis {
        return self.genesis.get(archon_id);
    }

    /// The latest oracle cast on the Archon's square, or null.
    pub fn castOf(self: *const State, archon_id: []const u8) ?*const Cast {
        return self.casts.get(archon_id);
    }

    /// Codex entries of the Archon and its Familiars, oldest first.
    pub fn codexOf(self: *const State, arena: Allocator, archon_id: []const u8) ![]const *const Entry {
        var out: std.ArrayList(*const Entry) = .empty;
        for (self.codex.items) |e| {
            if (std.mem.eql(u8, e.archon, archon_id)) try out.append(arena, e);
        }
        return out.items;
    }

    pub fn codexOfAgent(self: *const State, arena: Allocator, agent_id: []const u8) ![]const *const Entry {
        var out: std.ArrayList(*const Entry) = .empty;
        for (self.codex.items) |e| {
            if (std.mem.eql(u8, e.agent, agent_id)) try out.append(arena, e);
        }
        return out.items;
    }

    /// The full state as one JSON object, without token hashes. For tests and
    /// debugging; it grows with history.
    pub fn writeSnapshot(self: *const State, w: *std.Io.Writer) std.Io.Writer.Error!void {
        var s: std.json.Stringify = .{ .writer = w };
        try s.beginObject();
        try s.objectField("next_seq");
        try s.write(self.next_seq);
        try s.objectField("agents");
        try s.beginArray();
        for (self.by_id.values()) |a| {
            try s.beginObject();
            inline for (@typeInfo(Agent).@"struct".field_names) |name| {
                if (comptime std.mem.eql(u8, name, "token_hash")) continue;
                try s.objectField(name);
                try s.write(@field(a.*, name));
            }
            try s.endObject();
        }
        try s.endArray();
        try writeRecords(&s, "mail", self.mail.items);
        try writeAsks(&s, self.asks.items);
        try writeRecords(&s, "codex", self.codex.items);
        if (self.requests.items.len > 0) try writeRecords(&s, "requests", self.requests.items);
        // Only when there are any, so a state from before the Kamea reads as it did.
        if (self.genesis.count() > 0) try writeRecords(&s, "genesis", self.genesis.values());
        if (self.casts.count() > 0) try writeRecords(&s, "casts", self.casts.values());
        try s.endObject();
    }

    fn mem(self: *State) Allocator {
        return self.arena_state.allocator();
    }

    fn dupe(self: *State, s: []const u8) Allocator.Error![]const u8 {
        return self.mem().dupe(u8, s);
    }

    fn mut(self: *State, id: []const u8) ?*Agent {
        return self.by_id.get(id);
    }

    /// The gate of a gated agent: UnknownAgent for an unknown id, BadTransition for an agent without a gate.
    fn gateOf(self: *State, id: []const u8) ApplyError!*Gate {
        const a = self.mut(id) orelse return error.UnknownAgent;
        return if (a.gate) |*g| g else error.BadTransition;
    }

    /// Frees the Aeon reviewing this Familiar, if any.
    fn clearReviewer(self: *State, familiar_id: []const u8) void {
        for (self.by_id.values()) |a| {
            const r = if (a.aeon) |*r| r else continue;
            if (r.reviewing) |id| if (std.mem.eql(u8, id, familiar_id)) {
                r.reviewing = null;
                r.lost = 0;
                r.author_dir = false;
                r.taken = false;
            };
        }
    }

    /// The record of the Aeon reviewing this Familiar, or null.
    fn reviewRecordOf(self: *State, familiar_id: []const u8) ?*AeonRecord {
        for (self.by_id.values()) |a| {
            const r = if (a.aeon) |*r| r else continue;
            if (r.reviewing) |id| if (std.mem.eql(u8, id, familiar_id)) return r;
        }
        return null;
    }

    /// Copies every string of a into the arena and registers it.
    fn addAgent(self: *State, a: Agent) ApplyError!void {
        const rec = try self.mem().create(Agent);
        rec.* = a;
        rec.id = try self.dupe(a.id);
        rec.name = try self.dupe(a.name);
        rec.archon = if (a.archon) |s| try self.dupe(s) else null;
        rec.harness = if (a.harness) |s| try self.dupe(s) else null;
        rec.model = if (a.model) |s| try self.dupe(s) else null;
        rec.cwd = try self.dupe(a.cwd);
        rec.goal = if (a.goal) |s| try self.dupe(s) else null;
        rec.brief_file = if (a.brief_file) |s| try self.dupe(s) else null;
        if (rec.gate) |*g| {
            g.verify = if (g.verify) |s| try self.dupe(s) else null;
            g.base = if (g.base) |s| try self.dupe(s) else null;
            g.fingerprint = if (g.fingerprint) |s| try self.dupe(s) else null;
            g.fix_fingerprint = if (g.fix_fingerprint) |s| try self.dupe(s) else null;
            g.fix_notes = if (g.fix_notes) |s| try self.dupe(s) else null;
        }
        try self.by_id.put(self.gpa, rec.id, rec);
    }
};

/// Like writeRecords, but leaves out an ask's request when it has none, so a state with
/// no approvals reads as it did before them.
fn writeAsks(s: *std.json.Stringify, items: []const *Ask) std.Io.Writer.Error!void {
    try s.objectField("asks");
    try s.beginArray();
    for (items) |k| {
        try s.beginObject();
        inline for (@typeInfo(Ask).@"struct".field_names) |name| {
            const omit = comptime std.mem.eql(u8, name, "request");
            if (!omit or k.request != null) {
                try s.objectField(name);
                try s.write(@field(k.*, name));
            }
        }
        try s.endObject();
    }
    try s.endArray();
}

fn writeRecords(s: *std.json.Stringify, name: []const u8, items: anytype) std.Io.Writer.Error!void {
    try s.objectField(name);
    try s.beginArray();
    for (items) |r| try s.write(r.*);
    try s.endArray();
}
