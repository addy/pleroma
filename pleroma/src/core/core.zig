//! The commands: the entry point P2 calls. handle checks a command against
//! the State and, only when it is accepted, emits event lines (applied as they
//! are made and returned for the log) and effects (data P2-P4 carry out).
//! Pure: time, randomness and limits arrive in Ctx.

const std = @import("std");
const model = @import("model.zig");
const machine = @import("machine.zig");
const identity = @import("identity.zig");
const event = @import("event.zig");
const state_mod = @import("state.zig");
const routing = @import("routing.zig");
const types = @import("../kamea/types.zig");
const square = @import("../kamea/square.zig");
const anomaly = @import("../kamea/anomaly.zig");
const oracle = @import("../kamea/oracle.zig");
const seal = @import("../kamea/seal.zig");

const Allocator = std.mem.Allocator;
const State = state_mod.State;
const Agent = state_mod.Agent;
const AgentKind = model.AgentKind;
const Effort = model.Effort;
const AgentState = model.AgentState;
const CodexKind = model.CodexKind;
const LaunchMode = model.LaunchMode;
const Refusal = routing.Refusal;
const Code = routing.Code;

/// quantum null: no Kamea. Summon takes the first free name and casts no
/// genesis, and the oracle is refused. A value is drawn from only after a
/// command's checks pass, so a refused command spends no entropy.
pub const Ctx = struct { now_ms: i64, random: std.Random, limits: model.Limits = .{}, quantum: ?types.Entropy = null };

/// The most options an oracle command takes: one per value of the largest square.
pub const max_oracle_options = 81;

pub const Command = union(enum) {
    summon: struct { name: ?[]const u8 = null, goal: []const u8, cwd: []const u8, agent: AgentKind = .claude, harness: ?[]const u8 = null },
    spawn: struct {
        slug: []const u8,
        agent: AgentKind,
        harness: ?[]const u8 = null,
        model: ?[]const u8 = null,
        effort: ?Effort = null,
        worktree: bool = false,
        cwd: ?[]const u8 = null,
        brief_file: ?[]const u8 = null,
        verify: ?[]const u8 = null,
        verify_timeout_s: ?u32 = null,
        review: bool = false,
        /// The folder's HEAD, where a review's diff starts. serve's preflight sets it for a review
        /// spawn and clears it otherwise (a caller's value is replaced).
        base: ?[]const u8 = null,
        billing: model.Billing = .subscription,
        /// Set by serve's preflight: why the API can't be used now. An API spawn then runs on the subscription.
        api_unavailable: ?[]const u8 = null,
    },
    send: struct { to: []const u8, text: []const u8, reply_to: ?u64 = null, wake: bool = false },
    mark_read: struct { through: u64 },
    ask: struct { text: []const u8, choices: []const []const u8 = &.{} },
    answer: struct { ask: u64, text: []const u8 },
    dismiss: struct { ask: u64 },
    prompt_submitted,
    set_state: struct { state: AgentState },
    /// fingerprint: set by serve's preflight for a resubmit after Horos's fix; the same one
    /// as at that fix makes the done a dispute.
    done: struct { summary: []const u8, fingerprint: ?[]const u8 = null },
    fail: struct { reason: []const u8 },
    pause: struct { familiar: []const u8 },
    /// fresh: a new conversation, after a failed resume.
    /// billing: only .subscription, the move by hand. api_unavailable: set by serve's
    /// preflight when the API can't be used now, which moves an API Familiar too.
    @"resume": struct { familiar: []const u8, fresh: bool = false, billing: ?model.Billing = null, api_unavailable: ?[]const u8 = null },
    /// archon null: every Archon, and pause every live Familiar.
    sleep: struct { archon: ?[]const u8 = null },
    /// fresh: a new conversation, after a missing transcript.
    wake: struct { archon: []const u8, fresh: bool = false },
    retire: struct { archon: []const u8, summary: ?[]const u8 = null },
    codex_add: struct { kind: CodexKind = .note, text: []const u8 },
    bind_rex: struct { agent: []const u8, session_id: []const u8, window_id: []const u8, block_id: []const u8 },
    program_status: struct { agent: []const u8, status: model.ProgramStatus },
    /// The process ended or the tab closed. resync: a reconcile pass found it gone (at boot, or
    /// after Rex reconnects), not a watched exit; it never relaunches a reviewing Aeon.
    /// reconnect: set only by reconcile's reconnect pass (a later events-child start, not the
    /// first), so the queue may move. block: the Rex block the pass found gone.
    gone: struct { agent: []const u8, resync: bool = false, reconnect: bool = false, block: ?[]const u8 = null },
    tick,
    /// P6: the agent didn't take a typed nudge in time; its tab may be showing a dialog.
    nudge_missed: struct { agent: []const u8 },
    /// An agent consults the oracle on its Archon's square. Needs Ctx.quantum.
    oracle: struct { mode: model.OracleMode, options: []const []const u8 = &.{}, question: ?[]const u8 = null },
    /// A verify run ended; serve reports it. A stale round changes nothing.
    /// output_capped: serve stopped it because its output passed verify.log's size limit.
    verify_finished: struct { agent: []const u8, round: u32, exit_code: ?u32 = null, timed_out: bool = false, output_tail: []const u8, output_capped: bool = false },
    /// An Archon's decision on a Familiar in review. familiar is required from an Archon.
    /// fingerprint: set by serve's preflight for an Aeon's verdict, for the tree check.
    verdict: struct { verdict: model.Verdict, notes: ?[]const u8 = null, familiar: ?[]const u8 = null, fingerprint: ?[]const u8 = null },
    /// The billing module moves an API Familiar to the subscription, in its conversation.
    /// fresh: its session has no transcript to resume, so its relaunch starts from its brief.
    switch_billing: struct { agent: []const u8, reason: model.SwitchReason, detail: []const u8, fresh: bool = false },
    /// The user wakes an Aeon. A missing one is created in cwd and launched; a sleeping or lost
    /// one starts a fresh conversation. serve's preflight sets cwd to the Aeon's home while he is
    /// missing (a caller's value is replaced), and clears it once he exists.
    wake_aeon: struct { aeon: []const u8, cwd: ?[]const u8 = null, agent: AgentKind = .claude, harness: ?[]const u8 = null },
    /// The user puts an Aeon to sleep: his tab closes now.
    sleep_aeon: struct { aeon: []const u8 },
    /// serve is stopping: every Aeon not asleep sleeps, with cause server_stop.
    stop_aeons,
    /// pleroma up: wakes the Aeons stop_aeons put to sleep.
    wake_aeons,
    /// The packer wrote a round's review packet, or couldn't (failed says why).
    /// aeon_home: Horos's home, made and trusted by the packer.
    /// fingerprint: the folder's, taken before Horos launches. author_dir: he may read the folder.
    packet_written: struct { agent: []const u8, round: u32, aeon_home: ?[]const u8 = null, failed: ?[]const u8 = null, fingerprint: ?[]const u8 = null, author_dir: bool = false, aeon_agent: AgentKind = .claude, aeon_harness: ?[]const u8 = null },
    /// An Archon asks Pleroma to run a gated GitHub action. action is what runs (JSON), display
    /// what the user sees, summary its one line. serve's preflight sets rule (null: approvals is
    /// off), login, head, conditions (a merge's defaults), summary, display and refused (why it
    /// can't be filed); a caller's are dropped (clearPreflightOwned), so a client may leave
    /// summary and display out.
    approval_request: struct { kind: model.ApprovalKind, repo: []const u8, summary: []const u8 = "", display: []const u8 = "", action: []const u8, rule: ?model.ApprovalRule = null, login: ?[]const u8 = null, head: ?[]const u8 = null, conditions: []const model.Condition = &.{}, refused: ?[]const u8 = null },
    /// The user approves or denies a pending request, named by its ask or by its seq.
    /// conditions: a merge's, in place of the request's defaults. note: an approval's; reason: a denial's.
    approval_decide: struct { ask: ?u64 = null, request: ?u64 = null, approve: bool, conditions: ?[]const model.Condition = null, note: ?[]const u8 = null, reason: ?[]const u8 = null },
    /// Its Archon withdraws an open request, or the user revokes it. Not while it runs.
    approval_withdraw: struct { request: u64 },
    /// The approval runner reports a request's move. head: the PR's new head, for a move to
    /// pending. On any other move it may only repeat the approved head, and isn't recorded.
    /// base: the PR's new base branch, with a move to pending (the head may then be the same).
    approval_progress: struct { request: u64, to: model.ApprovalStatus, detail: ?[]const u8 = null, head: ?[]const u8 = null, base: ?[]const u8 = null },
};

/// Clears what serve's preflight fills in on an approval_request, so a caller's values never
/// reach core: api.zig calls it before preflight runs, and preflight again before it fills them.
pub fn clearPreflightOwned(req: *@FieldType(Command, "approval_request")) void {
    req.rule = null;
    req.login = null;
    req.head = null;
    req.conditions = &.{};
    req.summary = "";
    req.display = "";
    req.refused = null;
}

pub const Effect = union(enum) {
    /// Make sure the Archon's Rex session exists.
    create_session: struct { archon: []const u8 },
    /// prompt: this launch's first prompt; "" for the recipe's own.
    launch: struct { agent: []const u8, token: [identity.token_len]u8, mode: LaunchMode, prompt: []const u8 = "" },
    set_title: struct { agent: []const u8, title: []const u8 },
    /// wait_idle_ms 0: close now.
    /// session and window: the tab to close when it isn't the agent's bound one. A fresh relaunch
    /// carries the old tab's ids, because launched clears the binding before this effect runs.
    /// Empty: the agent's bound tab.
    close_tab: struct { agent: []const u8, wait_idle_ms: i64, session: []const u8 = "", window: []const u8 = "" },
    /// Waits for every pane in the session to go idle, up to wait_idle_ms.
    close_session: struct { archon: []const u8, wait_idle_ms: i64 },
    type_line: struct { agent: []const u8, text: []const u8 },
    notify_mail: struct { agent: []const u8 },
    /// Re-render this Archon's (or Aeon's) Codex files.
    refresh_codex: struct { archon: []const u8 },
    /// Draw the retired Archon's Seal of Completion: codex/<archon>/seal.svg and
    /// seal.txt. summary is the retire summary, "" for none.
    write_seal: struct { archon: []const u8, summary: []const u8 },
    /// Run the Familiar's verify command for this round, in cwd, ending it after timeout_s.
    run_verify: struct { agent: []const u8, round: u32, command: []const u8, cwd: []const u8, timeout_s: u32 },
    /// End this agent's running verify and report nothing.
    cancel_verify: struct { agent: []const u8 },
    /// Write this round's review packet for Horos, diffing cwd against base. verify: verify.txt's text.
    write_packet: struct { agent: []const u8, round: u32, cwd: []const u8, base: []const u8, verify: []const u8 },
    /// Run this request's action now: a free request, or one the user approved that doesn't wait.
    run_approval: struct { request: u64 },
};

/// One square cell an oracle cast read: its place, value, z and reading.
pub const OracleCell = struct { row: u8, col: u8, value: u8, z: f64, reading: []const u8 };

/// What an accepted oracle command gives its caller, by mode: cast fills
/// samples to magic_line, lot index and choice, seed seed and matrix (n rows).
pub const OracleReply = struct {
    mode: model.OracleMode,
    provenance: types.Provenance,
    question: ?[]const u8 = null,
    samples: ?u32 = null,
    attractor: ?OracleCell = null,
    void: ?OracleCell = null,
    power: ?f64 = null,
    magic_line: ?[]const u8 = null,
    index: ?usize = null,
    choice: ?[]const u8 = null,
    seed: ?[]const u8 = null,
    matrix: ?[]const []const f64 = null,
};

/// oracle is set only for an accepted oracle command; it lives in the call's arena.
pub const Outcome = struct { events: []const event.Line, effects: []const Effect, oracle: ?OracleReply = null };
pub const Result = union(enum) { accepted: Outcome, refused: Refusal };

pub fn handle(state: *State, arena: Allocator, ctx: Ctx, caller: routing.Caller, cmd: Command) error{OutOfMemory}!Result {
    var h: Handler = .{ .state = state, .arena = arena, .ctx = ctx, .caller = caller };
    return h.run(cmd);
}

/// What a command function returns: null once it has emitted, or why it refused.
const Verdict = error{OutOfMemory}!?Refusal;
const Error = error{OutOfMemory};

const Handler = struct {
    state: *State,
    arena: Allocator,
    ctx: Ctx,
    caller: routing.Caller,
    events: std.ArrayList(event.Line) = .empty,
    effects: std.ArrayList(Effect) = .empty,
    /// Archons and Aeons whose Codex files this command changed.
    touched: std.ArrayList([]const u8) = .empty,
    /// A lost agent whose command, once accepted, first moves it to working.
    revive: ?[]const u8 = null,
    /// The reading an oracle command hands back.
    oracle: ?OracleReply = null,
    /// The review queue may move: run calls advanceQueue once, after the command and its
    /// revive, unless the command is a boot reconcile pass's gone (resync without reconnect).
    /// A Horos leaving lost with no review sets it too (changeState).
    queue_moved: bool = false,
    /// Horos's home, from packet_written: what creates him for his first review.
    aeon_home: ?[]const u8 = null,
    aeon_agent: AgentKind = .claude,
    aeon_harness: ?[]const u8 = null,
    aeon_engine_set: bool = false,

    fn run(h: *Handler, cmd: Command) error{OutOfMemory}!Result {
        if (h.caller == .agent) {
            const me = h.state.get(h.caller.agent) orelse return refusedResult(.unauthorized, "Unknown agent.");
            if (me.state == .lost) h.revive = me.id;
        }
        switch (cmd) {
            .program_status, .bind_rex, .gone, .tick, .nudge_missed, .verify_finished, .switch_billing, .stop_aeons, .packet_written, .approval_progress => if (h.caller != .system) return refusedResult(.forbidden, "Only Pleroma itself can do that."),
            else => {},
        }
        const verdict: ?Refusal = switch (cmd) {
            .summon => |c| try h.summon(c),
            .spawn => |c| try h.spawn(c),
            .send => |c| try h.send(c),
            .mark_read => |c| try h.markRead(c),
            .ask => |c| try h.ask(c),
            .answer => |c| try h.answer(c),
            .dismiss => |c| try h.dismiss(c),
            .prompt_submitted => try h.promptSubmitted(),
            .set_state => |c| try h.setState(c),
            .done => |c| try h.finish(.finish_done, c.summary, c.fingerprint),
            .fail => |c| try h.finish(.finish_failed, c.reason, null),
            .pause => |c| try h.pause(c),
            .@"resume" => |c| try h.resumeFamiliar(c),
            .sleep => |c| try h.sleep(c),
            .wake => |c| try h.wake(c),
            .retire => |c| try h.retire(c),
            .codex_add => |c| try h.codexAdd(c),
            .gone => |c| try h.gone(c),
            .tick => try h.tick(),
            .bind_rex => |c| try h.bindRex(c),
            .program_status => |c| try h.programStatus(c),
            .nudge_missed => |c| try h.nudgeMissed(c),
            .oracle => |c| try h.oracleCommand(c),
            .verify_finished => |c| try h.verifyFinished(c),
            .verdict => |c| try h.giveVerdict(c),
            .switch_billing => |c| try h.switchBilling(c),
            .wake_aeon => |c| try h.wakeAeon(c),
            .sleep_aeon => |c| try h.sleepAeonCmd(c),
            .stop_aeons => try h.stopAeons(),
            .wake_aeons => try h.wakeStoppedAeons(),
            .packet_written => |c| try h.packetWritten(c),
            .approval_request => |c| try h.approvalRequest(c),
            .approval_decide => |c| try h.approvalDecide(c),
            .approval_withdraw => |c| try h.approvalWithdraw(c),
            .approval_progress => |c| try h.approvalProgress(c),
        };
        if (verdict) |r| return .{ .refused = r };
        // The revive first: a lost Horos's own command that emitted nothing takes him out of
        // lost here, so the queue's one advance below sees him working.
        try h.reviveIfPending();
        // A boot reconcile pass's gone (resync without reconnect) gives Horos nothing: a launch at
        // boot could race up's UI step, so the queue waits for a wake or its next move. A
        // reconnect pass's gone moves it: no up UI step can race it, and the Pleroma session exists.
        const boot_pass = cmd == .gone and cmd.gone.resync and !cmd.gone.reconnect;
        if (h.queue_moved and !boot_pass) try h.advanceQueue();
        try h.refreshCodex();
        return .{ .accepted = .{ .events = h.events.items, .effects = h.effects.items, .oracle = h.oracle } };
    }

    // ---- commands -------------------------------------------------------

    fn summon(h: *Handler, c: @FieldType(Command, "summon")) Verdict {
        if (h.caller != .user and h.caller != .abraxas) return refusal(.forbidden, "Only the user or Abraxas summons Archons.");
        // With quantum and no name, the name is drawn among these, after every check.
        var free: std.ArrayList([]const u8) = .empty;
        const given: ?[]const u8 = if (c.name) |wanted| blk: {
            const canonical = model.poolName(wanted) orelse
                return try h.refuseFmt(.bad_input, "Archon names come from the pool: {s}.", .{try poolList(h.arena)});
            if (h.state.activeArchon(canonical) != null) return try h.refuseFmt(.conflict, "{s} is already summoned.", .{canonical});
            break :blk canonical;
        } else blk: {
            for (model.archon_pool) |p| {
                if (h.state.activeArchon(p) != null) continue;
                if (h.ctx.quantum == null) break :blk p;
                try free.append(h.arena, p);
            }
            if (free.items.len == 0) return refusal(.limit, "All seven Archon names are in use. Retire an Archon first.");
            break :blk null;
        };
        switch (c.agent) {
            .claude => {
                if (c.harness != null) return refusal(.bad_input, "harness is only for custom agents.");
            },
            .custom => {
                const h_name = c.harness orelse return refusal(.bad_input, "harness is required when agent is custom.");
                if (try h.checkHarnessSlug(h_name)) |r| return r;
            },
        }
        if (try h.checkText("goal", c.goal)) |r| return r;
        if (try h.checkLine("cwd", c.cwd)) |r| return r;

        // Every check has passed: only now is entropy spent.
        var name_drawn: ?types.Provenance = null;
        const name = given orelse blk: {
            const pick = oracle.lot(free.items.len, h.ctx.quantum.?);
            name_drawn = pick.provenance;
            break :blk free.items[pick.index];
        };
        const id = try model.archonId(h.arena, name, h.state.generationFor(name));
        try h.emit(.{ .archon_summoned = .{
            .id = id,
            .name = name,
            .goal = c.goal,
            .cwd = c.cwd,
            .agent = if (c.agent == .claude) null else c.agent,
            .harness = if (c.agent == .custom) c.harness else null,
        } });
        try h.effect(.{ .create_session = .{ .archon = id } });
        try h.launch(id, .start, c.agent == .claude);
        if (h.ctx.quantum) |q| try h.genesis(q, id, name, name_drawn);
        return null;
    }

    /// The Archon's Kamea: one draw of a transform byte and a cast burst, so both
    /// share one provenance. Emits kamea_genesis and the genesis Codex entry.
    fn genesis(h: *Handler, q: types.Entropy, id: []const u8, name: []const u8, name_drawn: ?types.Provenance) Error!void {
        const n = types.orderFor(name).?;
        var bytes: [1 + anomaly.default_burst]u8 = undefined;
        const provenance = q.draw(&bytes);
        const transform = square.fromByte(bytes[0]);
        const sq = square.apply(square.agrippa(n), transform);
        const cs = anomaly.cast(n, bytes[1..]);
        const reading = try readCast(h.arena, sq, cs);
        try h.emit(.{ .kamea_genesis = .{
            .archon = id,
            .provenance = provenance,
            .transform = transform,
            .samples = cs.samples,
            .attractor = .{ .value = reading.attractor.value, .z = cs.attractor.z },
            .void = .{ .value = reading.void.value, .z = cs.void.z },
            .power = cs.power,
            .magic_line = reading.magic_line,
            .name_drawn = name_drawn != null,
        } });
        var text: std.ArrayList(u8) = .empty;
        try text.print(h.arena, "Genesis: {s}, order {d} · transform {s} · ", .{ seal.planetName(n), n, square.transformName(transform) });
        try writeAnomaly(h.arena, &text, "Attractor", reading.attractor, cs.attractor.z);
        try text.appendSlice(h.arena, " · ");
        try writeAnomaly(h.arena, &text, "Void", reading.void, cs.void.z);
        try text.print(h.arena, " · power {d:.2} · ", .{cs.power});
        if (reading.magic_line) |l| try text.print(h.arena, "magic line {s}", .{l}) else try text.appendSlice(h.arena, "no magic line");
        try text.print(h.arena, " · {t}", .{provenance});
        if (name_drawn) |p| try text.print(h.arena, " · name drawn by {t}", .{p});
        try h.emit(.{ .codex_added = .{ .agent = id, .archon = id, .kind = .genesis, .text = text.items } });
    }

    fn oracleCommand(h: *Handler, c: @FieldType(Command, "oracle")) Verdict {
        const me = h.callerAgent() orelse return refusal(.forbidden, "Only agents consult the oracle.");
        if (me.role == .aeon) return refusal(.forbidden, "Aeons have no Kamea square: the oracle is for Archons and Familiars.");
        const q = h.ctx.quantum orelse return refusal(.bad_state, "The oracle is off: this server has no entropy source.");
        if (c.options.len > max_oracle_options) return try h.refuseFmt(.bad_input, "At most {d} options.", .{max_oracle_options});
        for (c.options) |o| if (try h.checkLine("option", o)) |r| return r;
        if (c.question) |text| if (try h.checkText("question", text)) |r| return r;
        if (c.mode == .lot and c.options.len < 2) return refusal(.bad_input, "A lot needs 2 or more options.");

        // A Familiar reads its Archon's square; an Archon without genesis has the plain one.
        const archon_id = me.ownerArchon().?;
        const agent_id = me.id;
        const archon = h.state.get(archon_id).?;
        const n = types.orderFor(archon.name).?;
        const transform: square.Transform = if (h.state.genesisOf(archon_id)) |g| g.ev.transform else .id;
        const sq = square.apply(square.agrippa(n), transform);

        var text: std.ArrayList(u8) = .empty;
        try text.print(h.arena, "Oracle {t}", .{c.mode});
        if (c.question) |question| try text.print(h.arena, " · {s}", .{question});
        switch (c.mode) {
            .cast => {
                var bytes: [anomaly.default_burst]u8 = undefined;
                const provenance = q.draw(&bytes);
                const cs = anomaly.cast(n, &bytes);
                const reading = try readCast(h.arena, sq, cs);
                const on_attractor = readingFor(reading.attractor.value, c.options);
                const on_void = readingFor(reading.void.value, c.options);
                try h.emit(.{ .kamea_cast = .{
                    .archon = archon_id,
                    .agent = agent_id,
                    .mode = .cast,
                    .provenance = provenance,
                    .samples = cs.samples,
                    .attractor = .{ .value = reading.attractor.value, .z = cs.attractor.z },
                    .void = .{ .value = reading.void.value, .z = cs.void.z },
                    .power = cs.power,
                    .magic_line = reading.magic_line,
                    .question = c.question,
                    .reading_attractor = on_attractor,
                    .reading_void = on_void,
                } });
                try text.appendSlice(h.arena, " · ");
                try writeAnomaly(h.arena, &text, "Attractor", reading.attractor, cs.attractor.z);
                try text.print(h.arena, ": {s} · ", .{on_attractor});
                try writeAnomaly(h.arena, &text, "Void", reading.void, cs.void.z);
                try text.print(h.arena, ": {s} · power {d:.2}", .{ on_void, cs.power });
                if (reading.magic_line) |l| try text.print(h.arena, " · magic line {s}", .{l});
                try text.print(h.arena, " · {t}", .{provenance});
                h.oracle = .{
                    .mode = .cast,
                    .provenance = provenance,
                    .question = c.question,
                    .samples = cs.samples,
                    .attractor = .{ .row = reading.attractor.cell.row, .col = reading.attractor.cell.col, .value = reading.attractor.value, .z = cs.attractor.z, .reading = on_attractor },
                    .void = .{ .row = reading.void.cell.row, .col = reading.void.cell.col, .value = reading.void.value, .z = cs.void.z, .reading = on_void },
                    .power = cs.power,
                    .magic_line = reading.magic_line,
                };
            },
            .lot => {
                const pick = oracle.lot(c.options.len, q);
                const choice = c.options[pick.index];
                try text.print(h.arena, " · chose \"{s}\" (option {d} of {d}) · {t}", .{ choice, pick.index + 1, c.options.len, pick.provenance });
                h.oracle = .{ .mode = .lot, .provenance = pick.provenance, .question = c.question, .index = pick.index, .choice = choice };
            },
            .seed => {
                const seed = oracle.seedHex(q);
                const hex = try h.arena.dupe(u8, &seed.hex);
                const flat = try h.arena.alloc(f64, sq.len());
                oracle.balancedMatrix(sq.cells[0..sq.len()], n, flat);
                const rows = try h.arena.alloc([]const f64, n);
                for (rows, 0..) |*r, i| r.* = flat[i * n ..][0..n];
                try text.print(h.arena, " · seed {s} · {t}", .{ hex, seed.provenance });
                h.oracle = .{ .mode = .seed, .provenance = seed.provenance, .question = c.question, .seed = hex, .matrix = rows };
            },
        }
        try h.emit(.{ .codex_added = .{ .agent = agent_id, .archon = archon_id, .kind = .oracle, .text = text.items } });
        return null;
    }

    fn spawn(h: *Handler, c: @FieldType(Command, "spawn")) Verdict {
        const archon = h.callerAgent() orelse return refusal(.forbidden, "Only Archons spawn Familiars.");
        if (archon.role != .archon) return refusal(.forbidden, "Only Archons spawn Familiars.");
        switch (h.stateOf(archon)) {
            .working, .waiting, .idle, .asking => {},
            else => return try h.refuseFmt(.bad_state, "You're {s}; you can't spawn now.", .{model.stateWord(archon.state)}),
        }
        model.validateSlug(c.slug) catch |err| return try h.refuseFmt(.bad_input, "slug: {s}", .{switch (err) {
            error.Empty => "it is empty.",
            error.TooLong => "it is longer than 24 characters.",
            error.BadChar => "use only a-z, 0-9 and -.",
            error.BadEdge => "it can't start or end with -.",
            error.Reserved => "that name is reserved.",
        }});
        switch (c.agent) {
            .claude => {
                if (c.harness != null) return refusal(.bad_input, "harness is only for custom agents.");
            },
            .custom => {
                const h_name = c.harness orelse return refusal(.bad_input, "harness is required when agent is custom.");
                if (try h.checkHarnessSlug(h_name)) |r| return r;
                if (c.effort != null) return refusal(.bad_input, "effort is for Claude Familiars.");
                if (c.worktree) return refusal(.bad_input, "worktree is for Claude Familiars.");
            },
        }
        if (c.billing == .api) {
            if (c.agent == .custom) return refusal(.bad_input, "billing \"api\" is for Claude Familiars.");
            if (c.worktree) return refusal(.bad_input, "worktree can't be used with billing \"api\": give the Familiar a git worktree as its cwd.");
        }
        if (c.api_unavailable) |u| if (try h.checkLine("api_unavailable", u)) |r| return r;
        if ((c.verify != null or c.review) and c.worktree) return refusal(.bad_input, "worktree can't be used with verify or review: give the Familiar a git worktree as its cwd.");
        if (c.base) |b| if (!isCommitId(b)) return refusal(.bad_input, "base must be a commit id: 4 to 64 hex characters.");
        if (c.review and c.base == null) return refusal(.bad_state, "review needs the folder's base commit, which serve records when agents are on.");
        if (c.verify_timeout_s != null and c.verify == null) return refusal(.bad_input, "verify_timeout_s needs verify.");
        if (c.verify_timeout_s) |s| if (s == 0 or s > h.ctx.limits.verify_timeout_max_s) {
            return try h.refuseFmt(.bad_input, "verify_timeout_s must be 1 to {d}.", .{h.ctx.limits.verify_timeout_max_s});
        };
        if (c.verify) |v| if (try h.checkLine("verify", v)) |r| return r;
        if (c.model) |m| if (try h.checkLine("model", m)) |r| return r;
        if (c.cwd) |d| if (try h.checkLine("cwd", d)) |r| return r;
        if (c.brief_file) |b| if (try h.checkLine("brief_file", b)) |r| return r;
        for (h.state.agents()) |a| {
            if (a.role == .familiar and std.mem.eql(u8, a.archon.?, archon.id) and std.mem.eql(u8, a.name, c.slug)) {
                return try h.refuseFmt(.conflict, "{s} was used before; pick another slug.", .{c.slug});
            }
        }
        const cwd = c.cwd orelse archon.cwd;
        if (c.verify != null and cwd.len >= 2 and Handler.isSlash(cwd[0]) and Handler.isSlash(cwd[1])) {
            return try h.refuseFmt(.bad_input, "verify can't run in a UNC folder ({s}): cmd.exe won't use one as its current folder. Give a gated Familiar a folder on a drive letter.", .{cwd});
        }
        if (try h.checkOwnFolder(archon, c.slug, cwd, c.verify != null or c.review)) |r| return r;
        if (try h.checkSpawnLimits(archon)) |r| return r;

        const archon_id = archon.id;
        const id = try model.familiarId(h.arena, archon_id, c.slug);
        try h.emit(.{ .familiar_spawned = .{
            .id = id,
            .archon = archon_id,
            .slug = c.slug,
            .agent = c.agent,
            .model = c.model,
            .effort = c.effort,
            .worktree = c.worktree,
            .cwd = cwd,
            .brief_file = c.brief_file,
            .verify = c.verify,
            .verify_timeout_s = if (c.verify != null) c.verify_timeout_s orelse h.ctx.limits.verify_timeout_default_s else null,
            .harness = if (c.agent == .custom) c.harness else null,
            // Only "api" is written, so a subscription spawn's line reads as before.
            .billing = if (c.billing == .api and c.api_unavailable == null) .api else null,
            .billing_note = if (c.billing == .api) c.api_unavailable else null,
            .review = if (c.review) true else null,
        } });
        if (c.review) try h.emit(.{ .base_recorded = .{ .agent = id, .base = c.base.? } });
        try h.launch(id, .start, c.agent == .claude);
        return null;
    }

    fn send(h: *Handler, c: @FieldType(Command, "send")) Verdict {
        if (h.caller == .abraxas) return h.sendFromAbraxas(c);
        const from = h.callerAgent() orelse return switch (h.caller) {
            .user => refusal(.forbidden, "Answer in the Archon's chat, or with pleroma answer."),
            else => refusal(.forbidden, "Only agents send mail."),
        };
        if (try h.checkText("text", c.text)) |r| return r;
        if (from.role == .archon and std.ascii.eqlIgnoreCase(c.to, model.abraxas_sender)) {
            if (c.reply_to) |seq| {
                const m = h.state.mailBySeq(seq) orelse return try h.refuseFmt(.bad_input, "No mail {d} to reply to.", .{seq});
                if (std.mem.eql(u8, m.from, model.system_sender)) return refusal(.bad_input, "Mail from pleroma can't be replied to.");
                if (!std.mem.eql(u8, m.to, from.id) or !std.mem.eql(u8, m.from, model.abraxas_sender)) {
                    return try h.refuseFmt(.bad_input, "Mail {d} isn't from {s} to you.", .{ seq, model.abraxas_name });
                }
            }
            try h.emit(.{ .mail_sent = .{ .from = from.id, .to = model.abraxas_sender, .text = c.text, .reply_to = c.reply_to } });
            return null;
        }
        const target = switch (try routing.resolveAddress(h.arena, h.state, from, c.to)) {
            .agent => |a| a,
            .refused => |r| return r,
        };
        if (c.reply_to) |seq| {
            const m = h.state.mailBySeq(seq) orelse return try h.refuseFmt(.bad_input, "No mail {d} to reply to.", .{seq});
            if (std.mem.eql(u8, m.from, model.system_sender)) return refusal(.bad_input, "Mail from pleroma can't be replied to.");
            if (!std.mem.eql(u8, m.to, from.id) or !std.mem.eql(u8, m.from, target.id)) {
                return try h.refuseFmt(.bad_input, "Mail {d} isn't from {s} to you.", .{ seq, target.name });
            }
        }
        const to = target.id;
        try h.emit(.{ .mail_sent = .{ .from = from.id, .to = to, .text = c.text, .reply_to = c.reply_to } });
        try h.effect(.{ .notify_mail = .{ .agent = to } });
        return null;
    }

    fn sendFromAbraxas(h: *Handler, c: @FieldType(Command, "send")) Verdict {
        if (try h.checkText("text", c.text)) |r| return r;
        if (std.ascii.eqlIgnoreCase(c.to, model.abraxas_sender)) return refusal(.bad_route, "You can't message yourself.");
        if (model.aeonByName(c.to)) |k| return try h.refuseFmt(.bad_route, "{s} is an Aeon; Aeons receive no mail.", .{k.name});
        for (h.state.agents()) |a| {
            if (a.role != .familiar) continue;
            if (std.mem.eql(u8, a.id, c.to) or std.ascii.eqlIgnoreCase(a.name, c.to)) {
                const owner = h.state.get(a.archon.?).?;
                return try h.refuseFmt(.bad_route, "{s} belongs to {s}. Message {s} instead.", .{ a.name, owner.name, owner.name });
            }
        }
        const target = switch (try routing.resolveArchon(h.arena, h.state, c.to)) {
            .agent => |a| a,
            .refused => |r| return r,
        };
        if (model.isFinal(target.state)) {
            return try h.refuseFmt(.bad_state, "{s} is {s} and can't read mail.", .{ target.name, model.stateWord(target.state) });
        }
        if (c.reply_to) |seq| {
            const m = h.state.mailBySeq(seq) orelse return try h.refuseFmt(.bad_input, "No mail {d} to reply to.", .{seq});
            if (!std.mem.eql(u8, m.to, model.abraxas_sender) or !std.mem.eql(u8, m.from, target.id)) {
                return try h.refuseFmt(.bad_input, "Mail {d} isn't from {s} to Abraxas.", .{ seq, target.name });
            }
        }
        const to = target.id;
        const was_sleeping = target.state == .sleeping;
        if (was_sleeping and c.wake) {
            const mode: LaunchMode = if (target.session_id != null) .@"resume" else .fresh;
            try h.withdrawInstructions(to);
            try h.effect(.{ .create_session = .{ .archon = to } });
            try h.launch(to, mode, mode == .fresh and target.kind == .claude);
            try h.step(to, .wake);
        }
        try h.emit(.{ .mail_sent = .{ .from = model.abraxas_sender, .to = to, .text = c.text, .reply_to = c.reply_to } });
        if (!was_sleeping or c.wake) {
            try h.effect(.{ .notify_mail = .{ .agent = to } });
        }
        return null;
    }

    fn markRead(h: *Handler, c: @FieldType(Command, "mark_read")) Verdict {
        if (h.caller == .abraxas) {
            if (c.through >= h.state.nextSeq()) return try h.refuseFmt(.bad_input, "through {d} is past the last line.", .{c.through});
            if (c.through > h.state.abraxas_read_through) {
                try h.emit(.{ .mail_read = .{ .agent = model.abraxas_sender, .through = c.through } });
            }
            return null;
        }
        const me = h.callerAgent() orelse return refusal(.forbidden, "Only agents read mail.");
        if (c.through >= h.state.nextSeq()) return try h.refuseFmt(.bad_input, "through {d} is past the last line.", .{c.through});
        const id = me.id;
        if (c.through > me.read_through) try h.emit(.{ .mail_read = .{ .agent = id, .through = c.through } });
        // An agent reading its mail isn't stuck (P6: a missed nudge's ask).
        try h.closeAsks(id, .prompt, .resolved);
        return null;
    }

    fn ask(h: *Handler, c: @FieldType(Command, "ask")) Verdict {
        const me = h.callerAgent() orelse return refusal(.forbidden, "Only Archons ask the user.");
        switch (me.role) {
            .archon => {},
            .familiar => return refusal(.forbidden, "Only Archons ask the user. Message your Archon with pleroma_send."),
            .aeon => return refusal(.forbidden, "Aeons don't ask the user."),
        }
        if (try h.openQuestion(me.id)) |open| return try h.refuseFmt(.conflict, "You already have an open ask ({d}). Wait for the user's reply.", .{open.seq});
        switch (h.stateOf(me)) {
            .working, .waiting, .idle => {},
            else => return try h.refuseFmt(.bad_state, "You're {s}; you can't ask now.", .{model.stateWord(me.state)}),
        }
        if (try h.checkText("text", c.text)) |r| return r;
        if (c.choices.len > h.ctx.limits.max_choices) return try h.refuseFmt(.bad_input, "At most {d} choices.", .{h.ctx.limits.max_choices});
        for (c.choices) |choice| if (try h.checkLine("choice", choice)) |r| return r;
        const id = me.id;
        try h.emit(.{ .ask_opened = .{ .archon = id, .agent = id, .kind = .question, .text = c.text, .choices = c.choices } });
        try h.step(id, .ask_opened);
        return null;
    }

    fn answer(h: *Handler, c: @FieldType(Command, "answer")) Verdict {
        if (h.caller != .user) return refusal(.forbidden, "Only the user answers asks.");
        const k = h.state.askBySeq(c.ask) orelse return try h.refuseFmt(.bad_input, "No ask {d}.", .{c.ask});
        if (k.closed != null) return try h.refuseFmt(.bad_input, "Ask {d} is already closed.", .{c.ask});
        if (k.kind == .approval) return try h.refuseFmt(.bad_input, "Approve or deny it: pleroma approve|deny {d}.", .{c.ask});
        if (k.kind != .question) return refusal(.bad_input, "That ask is a stuck prompt or an alert. Jump to the tab, pause the Familiar, or dismiss it.");
        model.checkLine(c.text, h.ctx.limits.max_line_bytes) catch |err| return switch (err) {
            error.ControlChar => refusal(.bad_input, "Answers are one line, without control characters."),
            else => try h.textRefusal("answer", err, h.ctx.limits.max_line_bytes),
        };
        const archon = k.archon;
        try h.emit(.{ .ask_closed = .{ .ask = c.ask, .how = .answered, .answer = c.text } });
        try h.effect(.{ .type_line = .{ .agent = archon, .text = try h.arena.dupe(u8, c.text) } });
        if (try h.openQuestion(archon) == null) try h.step(archon, .asks_cleared);
        return null;
    }

    fn dismiss(h: *Handler, c: @FieldType(Command, "dismiss")) Verdict {
        if (h.caller != .user) return refusal(.forbidden, "Only the user dismisses asks.");
        const k = h.state.askBySeq(c.ask) orelse return try h.refuseFmt(.bad_input, "No ask {d}.", .{c.ask});
        if (k.closed != null) return try h.refuseFmt(.bad_input, "Ask {d} is already closed.", .{c.ask});
        if (k.kind == .approval) return try h.refuseFmt(.bad_input, "Approve or deny it: pleroma approve|deny {d}.", .{c.ask});
        if (k.kind == .question) return refusal(.bad_input, "Questions close with an answer, or when the Archon clears them.");
        try h.emit(.{ .ask_closed = .{ .ask = c.ask, .how = .dismissed } });
        return null;
    }

    /// A typed prompt. An Aeon's first one on a review takes it (review_taken), so the tick's
    /// stall check leaves it; any other of his is accepted with nothing.
    fn promptSubmitted(h: *Handler) Verdict {
        const me = h.callerAgent() orelse return refusal(.forbidden, "Only Archons get typed prompts.");
        switch (me.role) {
            .archon => {},
            .aeon => {
                const r = me.aeon.?;
                const reviewing = r.reviewing orelse return null;
                if (r.taken) return null;
                const familiar_id = try h.arena.dupe(u8, reviewing);
                try h.emit(.{ .review_taken = .{ .agent = familiar_id, .round = r.round } });
                return null;
            },
            .familiar => return refusal(.forbidden, "Only Archons get typed prompts."),
        }
        const id = me.id;
        const was_asking = me.state == .asking;
        try h.closeQuestions(id, .answered);
        if (was_asking) try h.step(id, .asks_cleared);
        return null;
    }

    fn setState(h: *Handler, c: @FieldType(Command, "set_state")) Verdict {
        const me = h.callerAgent() orelse return refusal(.forbidden, "Only agents set their own state.");
        const who: [2][]const u8 = switch (me.role) {
            .archon => .{ "Archons", "working, waiting, idle" },
            .familiar => .{ "Familiars", "working, waiting, blocked" },
            .aeon => return refusal(.forbidden, "Aeons don't declare a state: Pleroma reads it from your tab."),
        };
        if (!machine.declarable(me.role, c.state)) {
            return try h.refuseFmt(.bad_input, "{s} can declare: {s}.", .{ who[0], who[1] });
        }
        const input: machine.Input = .{ .declare = c.state };
        if (h.peek(me, input) == .refused) {
            if (h.stateOf(me) == .in_review) return refusal(.bad_state, in_review_text);
            if (h.stateOf(me) == .asking) return refusal(.bad_state, "You have an open ask. Call pleroma_state working after you read the user's reply.");
            return try h.refuseFmt(.bad_state, "You're {s}; you can't switch to {s} now.", .{ model.stateWord(me.state), model.stateWord(c.state) });
        }
        const id = me.id;
        if (h.stateOf(me) == .asking and c.state == .working) try h.closeQuestions(id, .cleared);
        try h.step(id, input);
        return null;
    }

    /// fingerprint: done's, for a dispute; fail passes null.
    fn finish(h: *Handler, input: machine.Input, text: []const u8, fingerprint: ?[]const u8) Verdict {
        const me = h.callerAgent() orelse return refusal(.forbidden, "Only Familiars finish with done or fail.");
        switch (me.role) {
            .familiar => {},
            .archon => return refusal(.forbidden, "Only Familiars finish with done or fail; report completion to the user with pleroma_ask."),
            .aeon => return refusal(.forbidden, "Only Familiars finish with done or fail."),
        }
        const failed = input == .finish_failed;
        if (try h.checkText(if (failed) "reason" else "summary", text)) |r| return r;
        if (h.stateOf(me) == .in_review) {
            if (failed) return refusal(.bad_state, in_review_text);
            return refusal(.bad_state, "Already submitted. End your turn; mail will come if fixes are needed.");
        }
        const gated_done = !failed and me.gate != null;
        if (h.peek(me, if (gated_done) .submit else input) == .refused) {
            if (model.isFinal(me.state)) return try h.refuseFmt(.bad_state, "You're already {s}. End your turn.", .{model.stateWord(me.state)});
            return try h.refuseFmt(.bad_state, "You're {s}; you can't finish now.", .{model.stateWord(me.state)});
        }
        if (gated_done) {
            try h.submit(me, text, fingerprint);
            return null;
        }
        const body = if (failed) try std.fmt.allocPrint(h.arena, "Failed: {s}", .{text}) else text;
        const note = if (failed) body else try std.fmt.allocPrint(h.arena, "Done: {s}", .{text});
        try h.complete(me.id, input, body, note);
        return null;
    }

    /// A Familiar's end: the Codex result, the mail to its Archon (when mail_text
    /// is set), the move to input's state and its tab's close.
    fn complete(h: *Handler, id: []const u8, input: machine.Input, codex_text: []const u8, mail_text: ?[]const u8) Error!void {
        const archon_id = h.state.get(id).?.archon.?;
        try h.emit(.{ .codex_added = .{ .agent = id, .archon = archon_id, .kind = .result, .text = codex_text } });
        if (mail_text) |t| {
            try h.emit(.{ .mail_sent = .{ .from = id, .to = archon_id, .text = t } });
            try h.effect(.{ .notify_mail = .{ .agent = archon_id } });
        }
        try h.step(id, input);
        try h.closeFamiliar(id, h.ctx.limits.done_idle_wait_ms);
    }

    /// A gated Familiar's done: it waits in review while its verify runs, or, with
    /// no verify, while its review packet is written. A resubmit after Horos's fix at the
    /// fingerprint of that fix disputes his notes: it goes to the Archon, with no verify and
    /// no packet.
    fn submit(h: *Handler, me: *const Agent, summary: []const u8, fingerprint: ?[]const u8) Error!void {
        const id = me.id;
        const g0 = me.gate.?;
        const n = g0.round + 1;
        const disputed = g0.review and g0.fix_fingerprint != null and fingerprint != null and std.mem.eql(u8, g0.fix_fingerprint.?, fingerprint.?);
        // Copied before the first emit.
        const fix_notes = if (disputed) try h.arena.dupe(u8, g0.fix_notes orelse "") else "";
        try h.submitted(me, n, summary);
        if (disputed) return h.dispute(id, n, fix_notes, summary);
        if (h.state.get(id).?.gate.?.verify == null) return h.requestPacket(id, n, "no verify command");
        try h.emit(.{ .verify_started = .{ .agent = id, .round = n } });
        const g = h.state.get(id).?.gate.?;
        try h.effect(.{ .run_verify = .{ .agent = id, .round = n, .command = g.verify.?, .cwd = me.cwd, .timeout_s = g.verify_timeout_s } });
    }

    /// A submission's start: the Codex note, review_submitted, and the move to in_review.
    fn submitted(h: *Handler, me: *const Agent, n: u32, summary: []const u8) Error!void {
        const id = me.id;
        try h.emit(.{ .codex_added = .{ .agent = id, .archon = me.archon.?, .kind = .note, .text = try std.fmt.allocPrint(h.arena, "Submitted for review (round {d}): {s}", .{ n, summary }) } });
        try h.emit(.{ .review_submitted = .{ .agent = id, .round = n, .summary = summary } });
        try h.step(id, .submit);
    }

    /// The Familiar changed nothing since Horos's fix and says why in its summary: its
    /// Archon decides, with his notes and its reasons.
    fn dispute(h: *Handler, id: []const u8, n: u32, fix_notes: []const u8, reasons: []const u8) Error!void {
        const a = h.state.get(id).?;
        const slug = try h.arena.dupe(u8, a.name);
        const archon_name = try h.arena.dupe(u8, h.state.get(a.archon.?).?.name);
        const note = try std.fmt.allocPrint(h.arena, "{s} disputes Horos's fix notes and changed nothing (round {d}); waiting for {s}'s verdict.", .{ slug, n, archon_name });
        const mail = try std.fmt.allocPrint(h.arena, "{s} disputes Horos's fix notes and changed nothing (round {d}).\nHoros's notes: {s}\nIts reasons: {s}\nDecide with pleroma_verdict (familiar \"{s}\"): pass, fix with notes, or fail.", .{ slug, n, fix_notes, reasons, slug });
        try h.escalate(id, n, .dispute, note, mail);
    }

    /// serve's report of a verify run. What it decides is read from the gate
    /// after verify_finished applies.
    fn verifyFinished(h: *Handler, c: @FieldType(Command, "verify_finished")) Verdict {
        const a = h.state.get(c.agent) orelse return try h.refuseFmt(.no_such_agent, "No agent {s}.", .{c.agent});
        // std.json writes a non-UTF-8 slice as an array of numbers.
        if (c.output_tail.len > h.ctx.limits.max_text_bytes or !std.unicode.utf8ValidateSlice(c.output_tail)) {
            return try h.refuseFmt(.bad_input, "output_tail must be UTF-8, at most {d} bytes.", .{h.ctx.limits.max_text_bytes});
        }
        const g0 = a.gate orelse return null;
        if (a.state != .in_review or !g0.verify_running or g0.round != c.round) return null;
        const id = a.id;
        const archon_id = a.archon.?;
        const granted = g0.granted;
        // A run that wasn't capped writes no output_capped at all, so its line reads as before.
        const ev: event.VerifyFinished = .{ .agent = id, .round = c.round, .exit_code = c.exit_code, .timed_out = c.timed_out, .output_tail = c.output_tail, .output_capped = if (c.output_capped) true else null };
        try h.emit(.{ .verify_finished = ev });
        const g = h.state.get(id).?.gate.?;
        const summary = g.summary orelse "";
        if (ev.passed()) {
            // With review, Horos decides next: the Familiar stays in review and its Archon gets no mail.
            if (g.review) {
                const verify_text = try std.fmt.allocPrint(h.arena, "Command: {s}\nExit code: 0\n\nLast lines of its output:\n{s}", .{ g.verify.?, c.output_tail });
                try h.requestPacket(id, c.round, verify_text);
                return null;
            }
            const text = try std.fmt.allocPrint(h.arena, "Done (verify passed, round {d}): {s}", .{ c.round, summary });
            try h.complete(id, .finish_done, text, try std.fmt.allocPrint(h.arena, "{s}{s}", .{ text, try h.unreadNote(id, archon_id) }));
            return null;
        }
        const why = try what(h.arena, ev, g.verify_timeout_s);
        const tail = try std.fmt.allocPrint(h.arena, "\nCommand: {s}\nLast lines of its output:\n{s}", .{ g.verify.?, c.output_tail });
        if (g.verify_fails >= h.ctx.limits.verify_fails_max or granted) {
            const archon_name = h.state.get(archon_id).?.name;
            const note, const first = if (granted) .{
                try std.fmt.allocPrint(h.arena, "verify failed again after {s}'s fix ({s}); waiting for {s}'s verdict.", .{ archon_name, why, archon_name }),
                try std.fmt.allocPrint(h.arena, "{s} still fails verify after your fix ({s}).", .{ a.name, why }),
            } else .{
                try std.fmt.allocPrint(h.arena, "verify failed {d} times in a row ({s}); waiting for {s}'s verdict.", .{ g.verify_fails, why, archon_name }),
                try std.fmt.allocPrint(h.arena, "{s} still fails verify after {d} runs in a row ({s}).", .{ a.name, g.verify_fails, why }),
            };
            const mail = try std.fmt.allocPrint(h.arena, "{s} Decide with pleroma_verdict (familiar \"{s}\"): pass, fix with notes, or fail.{s}", .{ first, a.name, tail });
            try h.escalate(id, c.round, .verify_limit, note, mail);
            return null;
        }
        try h.step(id, .rework);
        const mail = try std.fmt.allocPrint(h.arena, "verify failed ({s}). Fix it and call pleroma_done again.{s}", .{ why, tail });
        try h.emit(.{ .mail_sent = .{ .from = model.system_sender, .to = id, .text = mail } });
        try h.notifyRework(id);
        return null;
    }

    /// The line a finished review's mail to the Archon ends with: how many of its messages
    /// to the Familiar went unread, or "" when none did.
    fn unreadNote(h: *Handler, id: []const u8, archon_id: []const u8) Error![]const u8 {
        var unread: usize = 0;
        for (try h.state.unread(h.arena, id)) |m| {
            if (std.mem.eql(u8, m.from, archon_id)) unread += 1;
        }
        return switch (unread) {
            0 => "",
            1 => "\n(1 message you sent during the review wasn't read.)",
            else => try std.fmt.allocPrint(h.arena, "\n({d} messages you sent during the review weren't read.)", .{unread}),
        };
    }

    /// Asks for this round's review packet: packet_requested, and the write_packet effect
    /// with the Familiar's folder and base. verify_text is verify.txt's text.
    fn requestPacket(h: *Handler, id: []const u8, round: u32, verify_text: []const u8) Error!void {
        try h.emit(.{ .packet_requested = .{ .agent = id, .round = round } });
        const a = h.state.get(id).?;
        try h.effect(.{ .write_packet = .{ .agent = a.id, .round = round, .cwd = a.cwd, .base = a.gate.?.base.?, .verify = verify_text } });
    }

    /// The packer's report. A stale one (the Familiar moved on, or another round) changes
    /// nothing; a failed one goes to the Archon; a written one joins the queue.
    fn packetWritten(h: *Handler, c: @FieldType(Command, "packet_written")) Verdict {
        const a = h.state.get(c.agent) orelse return try h.refuseFmt(.no_such_agent, "No agent {s}.", .{c.agent});
        const g = a.gate orelse return null;
        if (a.state != .in_review or g.review_step != .packing or g.round != c.round) return null;
        const id = a.id;
        if (c.failed) |why| {
            const slug = a.name;
            const archon_name = h.state.get(a.archon.?).?.name;
            const note = try std.fmt.allocPrint(h.arena, "Pleroma couldn't prepare its review (round {d}): {s}; waiting for {s}'s verdict.", .{ c.round, why, archon_name });
            const mail = try std.fmt.allocPrint(h.arena, "Pleroma couldn't prepare {s}'s review (round {d}): {s}\nReview it yourself: decide with pleroma_verdict (familiar \"{s}\"): pass, fix with notes, or fail.", .{ slug, c.round, why, slug });
            try h.escalate(id, c.round, .packet_failed, note, mail);
            return null;
        }
        try h.emit(.{ .review_queued = .{ .agent = id, .round = c.round, .fingerprint = c.fingerprint, .author_dir = if (c.author_dir) true else null } });
        h.aeon_home = c.aeon_home;
        h.aeon_agent = c.aeon_agent;
        h.aeon_harness = c.aeon_harness;
        h.aeon_engine_set = true;
        h.queue_moved = true;
        return null;
    }

    /// Gives the queue's head to Horos, once at the end of a command, after its revive. A
    /// missing Horos is created by a packet's home; a reviewing one takes nothing; a sleeping
    /// one waits for a wake, and a lost one for a wake or his leaving lost (changeState); one
    /// whose launch is in flight takes it in that launch; any other is relaunched fresh. One
    /// already holding a review (a wake or relaunch earlier in the command gave it) returns
    /// at once, so no command launches him twice. A boot reconcile pass's gone never calls it.
    /// The launch may read the author's folder when the head's packet says so (gate.author_dir).
    fn advanceQueue(h: *Handler) Error!void {
        const queue = try h.state.reviewQueue(h.arena);
        if (queue.len == 0) return;
        const head_id = queue[0].id;
        const kind = model.aeons[0];
        const a = h.state.get(kind.id) orelse {
            const home = h.aeon_home orelse return;
            try h.createAeon(kind, home, h.aeon_agent, h.aeon_harness);
            return h.startHead(head_id);
        };
        if (a.aeon.?.reviewing != null) return;
        switch (a.state) {
            .sleeping, .lost => return,
            .starting => if (a.rex_block == null) return h.startHead(head_id),
            else => {},
        }
        if (h.aeon_engine_set) {
            try h.relaunchAeonWithEngine(kind.id, .review, h.aeon_agent, h.aeon_harness);
        } else {
            try h.relaunchAeon(kind.id, .review);
        }
        try h.startHead(head_id);
    }

    /// Horos takes the queue's head, with its packet's author_dir.
    fn startHead(h: *Handler, head_id: []const u8) Error!void {
        const head = h.state.get(head_id).?;
        try h.startReview(head, 0, head.gate.?.author_dir);
    }

    /// Horos takes this Familiar's review. It never launches: its callers do. author_dir: this
    /// launch may read the author's folder; written as true or left out.
    fn startReview(h: *Handler, familiar: *const Agent, lost: u32, author_dir: bool) Error!void {
        try h.emit(.{ .review_started = .{
            .agent = familiar.id,
            .round = familiar.gate.?.round,
            .aeon = model.aeons[0].id,
            .lost = if (lost == 0) null else lost,
            .author_dir = if (author_dir) true else null,
        } });
    }

    /// The review goes to the Archon: review_escalated, the note in the Archon's Codex, and
    /// the mail from pleroma. The queue may move.
    fn escalate(h: *Handler, id: []const u8, round: u32, reason: model.EscalationReason, note: []const u8, mail: []const u8) Error!void {
        const archon_id = h.state.get(id).?.archon.?;
        try h.emit(.{ .review_escalated = .{ .agent = id, .round = round, .reason = reason } });
        try h.emit(.{ .codex_added = .{ .agent = id, .archon = archon_id, .kind = .note, .text = note } });
        try h.emit(.{ .mail_sent = .{ .from = model.system_sender, .to = archon_id, .text = mail } });
        try h.effect(.{ .notify_mail = .{ .agent = archon_id } });
        h.queue_moved = true;
    }

    /// After a wake relaunched this Aeon: when he is Horos and holds no review, the queue's
    /// head is his, read by the wake's own launch.
    fn wakeReview(h: *Handler, aeon_id: []const u8) Error!void {
        if (!std.mem.eql(u8, aeon_id, model.aeons[0].id)) return;
        if (h.state.get(aeon_id).?.aeon.?.reviewing != null) return;
        const queue = try h.state.reviewQueue(h.arena);
        if (queue.len == 0) return;
        try h.startReview(queue[0], 0, queue[0].gate.?.author_dir);
    }

    /// An Archon's verdict on its Familiar in review, or Horos's on the review he holds.
    /// Named giveVerdict: run has a local verdict.
    fn giveVerdict(h: *Handler, c: @FieldType(Command, "verdict")) Verdict {
        const me = h.callerAgent() orelse return refusal(.forbidden, "Only Archons give verdicts on their Familiars' work.");
        switch (me.role) {
            .archon => {},
            .aeon => return h.aeonVerdict(me, c),
            .familiar => return refusal(.forbidden, "Only Archons give verdicts on their Familiars' work."),
        }
        const name = c.familiar orelse return refusal(.bad_input, "familiar is required: name the Familiar you're deciding on.");
        const target = switch (try routing.resolveFamiliar(h.arena, h.state, h.caller, name)) {
            .agent => |a| a,
            .refused => |r| return r,
        };
        if (target.state != .in_review) return try h.refuseFmt(.bad_state, "{s} isn't in review; it is {s}.", .{ target.name, model.stateWord(target.state) });
        if (c.verdict == .fix and (c.notes == null or std.mem.trim(u8, c.notes.?, &std.ascii.whitespace).len == 0)) {
            return refusal(.bad_input, "A fix verdict needs notes: what to change.");
        }
        if (c.notes) |n| if (try h.checkText("notes", n)) |r| return r;
        const id = target.id;
        const g = target.gate.?;
        const n = g.round;
        const summary = try h.arena.dupe(u8, g.summary orelse "");
        const archon_id = me.id;
        const archon_name = me.name;
        // Read before review_finished, which takes it out of the queue and frees its reviewer.
        if (g.review_step == .queued or g.review_step == .reviewing) h.queue_moved = true;
        if (g.verify_running) try h.effect(.{ .cancel_verify = .{ .agent = id } });
        try h.emit(.{ .review_finished = .{ .agent = id, .round = n, .verdict = c.verdict, .by = archon_id, .notes = c.notes } });
        switch (c.verdict) {
            .pass => {
                const text = if (c.notes) |notes|
                    try std.fmt.allocPrint(h.arena, "Done ({s} passed it, round {d}): {s} · notes: {s}", .{ archon_name, n, summary, notes })
                else
                    try std.fmt.allocPrint(h.arena, "Done ({s} passed it, round {d}): {s}", .{ archon_name, n, summary });
                try h.complete(id, .finish_done, text, null);
            },
            .fix => {
                const notes = c.notes.?;
                try h.emit(.{ .codex_added = .{ .agent = id, .archon = archon_id, .kind = .result, .text = try std.fmt.allocPrint(h.arena, "Fix needed, round {d} ({s}): {s}", .{ n, archon_name, notes }) } });
                try h.step(id, .rework);
                const mail = try std.fmt.allocPrint(h.arena, "Fixes needed (round {d}): {s}\nMake them and call pleroma_done again.", .{ n, notes });
                try h.emit(.{ .mail_sent = .{ .from = archon_id, .to = id, .text = mail } });
                try h.notifyRework(id);
            },
            .fail => {
                const text = try std.fmt.allocPrint(h.arena, "Failed ({s}'s verdict, round {d}): {s}", .{ archon_name, n, c.notes orelse summary });
                try h.complete(id, .finish_failed, text, null);
            },
        }
        return null;
    }

    /// Horos's verdict on the review he holds. pass finishes the Familiar with one mail to its
    /// Archon; fix sends his notes back to the Familiar, or to the Archon once past the fix
    /// limit. Every one moves the queue on.
    fn aeonVerdict(h: *Handler, me: *const Agent, c: @FieldType(Command, "verdict")) Verdict {
        const reviewing = me.aeon.?.reviewing orelse return refusal(.bad_state, "No review is waiting for your verdict. End your turn.");
        if (c.verdict == .fail) return refusal(.bad_input, "Horos gives pass or fix; the Archon decides fail.");
        const target = h.state.get(reviewing).?;
        if (c.familiar) |name| {
            if (!std.mem.eql(u8, name, target.id) and !std.mem.eql(u8, name, target.name)) {
                return try h.refuseFmt(.bad_input, "You're reviewing {s}, not {s}.", .{ target.name, name });
            }
        }
        if (c.verdict == .fix and (c.notes == null or std.mem.trim(u8, c.notes.?, &std.ascii.whitespace).len == 0)) {
            return refusal(.bad_input, "A fix verdict needs notes: what to change.");
        }
        if (c.notes) |n| if (try h.checkText("notes", n)) |r| return r;
        // Copied before the first emit: review_finished and review_escalated free Horos's review.
        const aeon_id = me.id;
        const id = target.id;
        const slug = target.name;
        const g = target.gate.?;
        const n = g.round;
        const summary = try h.arena.dupe(u8, g.summary orelse "");
        const mark: []const u8 = if (sameEngine(target, me)) ", same-model review" else "";
        const archon_id = target.archon.?;
        const archon_name = h.state.get(archon_id).?.name;
        h.queue_moved = true;
        // The tree check: a verdict on files that changed since the packet, or that git couldn't
        // fingerprint now, is set aside for the Archon. A packet with no fingerprint skips it.
        if (g.fingerprint) |want| {
            const same = if (c.fingerprint) |got| std.mem.eql(u8, want, got) else false;
            if (!same) {
                const said = @tagName(c.verdict);
                const cwd = try h.arena.dupe(u8, target.cwd);
                const note = try std.fmt.allocPrint(h.arena, "The files changed during Horos's review (round {d}), or couldn't be checked; his verdict was set aside. Waiting for {s}'s verdict.", .{ n, archon_name });
                const mail = try std.fmt.allocPrint(h.arena, "Files in {s} changed during Horos's review of {s} (round {d}), or couldn't be checked, so his verdict was set aside: review it yourself. Horos said {s}: {s}.\nDecide with pleroma_verdict (familiar \"{s}\"): pass, fix with notes, or fail.", .{ cwd, slug, n, said, c.notes orelse "no notes", slug });
                try h.escalate(id, n, .tree_changed, note, mail);
                try h.aeonEntry(aeon_id, id, n, mark, try std.fmt.allocPrint(h.arena, "{s} set aside, the files changed", .{said}), c.notes);
                return null;
            }
        }
        switch (c.verdict) {
            .pass => {
                try h.emit(.{ .review_finished = .{ .agent = id, .round = n, .verdict = .pass, .by = aeon_id, .notes = c.notes } });
                try h.aeonEntry(aeon_id, id, n, mark, "pass", c.notes);
                const text = try std.fmt.allocPrint(h.arena, "Done (passed Horos's review, round {d}{s}): {s}", .{ n, mark, summary });
                const notes_line = if (c.notes) |notes| try std.fmt.allocPrint(h.arena, "\nHoros's notes: {s}", .{notes}) else "";
                const mail = try std.fmt.allocPrint(h.arena, "{s}{s}{s}", .{ text, notes_line, try h.unreadNote(id, archon_id) });
                try h.complete(id, .finish_done, text, mail);
            },
            .fix => {
                const notes = c.notes.?;
                // The Archon's last fix granted one more round: its failure goes back to the Archon.
                if (g.granted or g.horos_fixes >= h.ctx.limits.horos_fixes_max) {
                    const first = if (g.granted)
                        try std.fmt.allocPrint(h.arena, "{s} still needs fixes after your fix (round {d}).", .{ slug, n })
                    else
                        try std.fmt.allocPrint(h.arena, "{s} still needs fixes after {d} of Horos's fix rounds (round {d}).", .{ slug, g.horos_fixes, n });
                    const note = try std.fmt.allocPrint(h.arena, "Horos asked for fixes again (round {d}); waiting for {s}'s verdict.", .{ n, archon_name });
                    const mail = try std.fmt.allocPrint(h.arena, "{s} Horos's latest notes: {s}\nDecide with pleroma_verdict (familiar \"{s}\"): pass, fix with notes, or fail.", .{ first, notes, slug });
                    try h.escalate(id, n, .fix_limit, note, mail);
                    try h.aeonEntry(aeon_id, id, n, mark, try std.fmt.allocPrint(h.arena, "fix, sent to {s}", .{archon_name}), notes);
                    return null;
                }
                try h.emit(.{ .review_finished = .{ .agent = id, .round = n, .verdict = .fix, .by = aeon_id, .notes = notes } });
                try h.emit(.{ .codex_added = .{ .agent = id, .archon = archon_id, .kind = .result, .text = try std.fmt.allocPrint(h.arena, "Fix needed, round {d} (Horos): {s}", .{ n, notes }) } });
                try h.aeonEntry(aeon_id, id, n, mark, "fix", notes);
                try h.step(id, .rework);
                const mail = try std.fmt.allocPrint(h.arena, "Fixes needed (round {d}, Horos's review): {s}\nMake them and call pleroma_done again.", .{ n, notes });
                try h.emit(.{ .mail_sent = .{ .from = aeon_id, .to = id, .text = mail } });
                try h.notifyRework(id);
            },
            .fail => unreachable,
        }
        return null;
    }

    /// Horos's own Codex line for a verdict: "<familiar id> round <n>[, same-model review]: <said>[ · <notes>]".
    fn aeonEntry(h: *Handler, aeon_id: []const u8, familiar_id: []const u8, round: u32, mark: []const u8, said: []const u8, notes: ?[]const u8) Error!void {
        const text = if (notes) |t|
            try std.fmt.allocPrint(h.arena, "{s} round {d}{s}: {s} · {s}", .{ familiar_id, round, mark, said, t })
        else
            try std.fmt.allocPrint(h.arena, "{s} round {d}{s}: {s}", .{ familiar_id, round, mark, said });
        try h.emit(.{ .codex_added = .{ .agent = aeon_id, .archon = aeon_id, .kind = .result, .text = text } });
    }

    /// A review that ends without a verdict: its verify is cancelled and the
    /// Familiar is told. The notice isn't an instruction, so a resume keeps it.
    fn cancelReview(h: *Handler, id: []const u8, why: model.CancelReason) Error!void {
        const g = h.state.get(id).?.gate.?;
        try h.emit(.{ .review_cancelled = .{ .agent = id, .round = g.round, .why = why } });
        if (g.verify_running) try h.effect(.{ .cancel_verify = .{ .agent = id } });
        try h.emit(.{ .mail_sent = .{ .from = model.system_sender, .to = id, .text = review_cancelled_text } });
        // review_cancelled freed its reviewer: the next review may start.
        h.queue_moved = true;
    }

    fn pause(h: *Handler, c: @FieldType(Command, "pause")) Verdict {
        const target = switch (try routing.resolveFamiliar(h.arena, h.state, h.caller, c.familiar)) {
            .agent => |a| a,
            .refused => |r| return r,
        };
        switch (h.peek(target, .pause)) {
            .refused => return try h.refuseFmt(.bad_state, "{s} is {s}; can't pause it now.", .{ target.name, model.stateWord(target.state) }),
            .same => return null,
            .to => {},
        }
        try h.pauseOne(target.id, h.caller == .user or h.caller == .abraxas);
        return null;
    }

    /// Pauses one Familiar. One stuck at a prompt can't write a checkpoint, so
    /// it goes straight to paused with no request.
    fn pauseOne(h: *Handler, id: []const u8, notify_archon: bool) Error!void {
        // Its Codex already holds its summary: it goes straight to paused.
        const in_review = h.state.get(id).?.state == .in_review;
        if (in_review) try h.cancelReview(id, .paused);
        const stuck = in_review or try h.hasOpenAsk(id, .prompt);
        try h.step(id, .pause);
        if (stuck) {
            try h.step(id, .timeout);
            try h.closeFamiliar(id, 0);
        } else {
            try h.emit(.{ .mail_sent = .{ .from = model.system_sender, .to = id, .text = pause_text, .instruction = true } });
            try h.effect(.{ .notify_mail = .{ .agent = id } });
        }
        if (notify_archon) {
            const a = h.state.get(id).?;
            const archon_id = a.archon.?;
            const actor: []const u8 = if (h.caller == .abraxas) model.abraxas_name else "The user";
            const text = try std.fmt.allocPrint(h.arena, "{s} paused {s}. Re-scope its task, then resume it with pleroma_resume or spawn a new Familiar.", .{ actor, a.name });
            try h.emit(.{ .mail_sent = .{ .from = model.system_sender, .to = archon_id, .text = text } });
            try h.effect(.{ .notify_mail = .{ .agent = archon_id } });
        }
    }

    fn resumeFamiliar(h: *Handler, c: @FieldType(Command, "resume")) Verdict {
        const target = switch (try routing.resolveFamiliar(h.arena, h.state, h.caller, c.familiar)) {
            .agent => |a| a,
            .refused => |r| return r,
        };
        const owner = h.state.get(target.archon.?).?;
        if (owner.state == .retired) return try h.refuseFmt(.bad_state, "{s} is retired; its Familiars can't be resumed.", .{owner.name});
        if (model.isFinal(target.state)) {
            return try h.refuseFmt(.bad_state, "{s} is {s} for good. Spawn a new Familiar to continue its work.", .{ target.name, model.stateWord(target.state) });
        }
        if (h.peek(target, .@"resume") != .to) {
            return try h.refuseFmt(.bad_state, "{s} is {s}; can't resume it now.", .{ target.name, model.stateWord(target.state) });
        }
        if (c.billing == .api) return refusal(.bad_input, "A Familiar can't be moved to the API: spawn a new one with billing \"api\".");
        if (c.api_unavailable) |u| if (try h.checkLine("api_unavailable", u)) |r| return r;
        if (try h.checkSpawnLimits(owner)) |r| return r;
        const id = target.id;
        if (target.billing == .api) {
            if (c.billing == .subscription) {
                const who = switch (h.caller) {
                    .agent => |caller_id| h.state.get(caller_id).?.name,
                    .user => "the user",
                    .abraxas => model.abraxas_name,
                    .system => "Pleroma",
                };
                try h.moveToSubscription(id, .by_hand, try std.fmt.allocPrint(h.arena, "{s} asked for it", .{who}), false);
            } else if (c.api_unavailable) |u| {
                try h.moveToSubscription(id, .no_key, u, false);
            }
        }
        const fresh = c.fresh;
        const mode: LaunchMode = if (fresh) .fresh else .@"resume";
        try h.withdrawInstructions(id);
        try h.effect(.{ .create_session = .{ .archon = owner.id } });
        try h.launch(id, mode, fresh and target.kind == .claude);
        try h.step(id, .@"resume");
        return null;
    }

    fn sleep(h: *Handler, c: @FieldType(Command, "sleep")) Verdict {
        if (h.caller != .user and h.caller != .abraxas) return refusal(.forbidden, "Only the user or Abraxas puts Archons to sleep.");
        if (c.archon) |name| {
            const a = switch (try routing.resolveArchon(h.arena, h.state, name)) {
                .agent => |a| a,
                .refused => |r| return r,
            };
            switch (h.peek(a, .sleep)) {
                .refused => return try h.refuseFmt(.bad_state, "{s} is {s}; can't put it to sleep now.", .{ a.name, model.stateWord(a.state) }),
                .same => return null,
                .to => {},
            }
            try h.sleepOne(a.id);
            return null;
        }
        // The emergency stop: every Archon, then every live Familiar.
        var ids: std.ArrayList([]const u8) = .empty;
        for (h.state.agents()) |a| {
            if (a.role == .archon and (a.state == .working or a.state == .waiting or a.state == .idle or a.state == .asking)) try ids.append(h.arena, a.id);
        }
        for (ids.items) |id| try h.sleepOne(id);
        ids.clearRetainingCapacity();
        for (h.state.agents()) |a| {
            if (a.role == .familiar and (a.state == .starting or a.state == .working or a.state == .waiting or a.state == .blocked or a.state == .in_review)) try ids.append(h.arena, a.id);
        }
        for (ids.items) |id| try h.pauseOne(id, false);
        // Then every Aeon not asleep.
        ids.clearRetainingCapacity();
        for (h.state.agents()) |a| {
            if (a.role == .aeon and h.peek(a, .sleep) == .to) try ids.append(h.arena, a.id);
        }
        for (ids.items) |id| try h.sleepAeon(id, .sleep);
        // An Aeon a serve stop slept is now the user's: the next up leaves him asleep.
        ids.clearRetainingCapacity();
        for (h.state.agents()) |a| {
            if (a.role == .aeon and a.state == .sleeping and a.aeon.?.server_slept) try ids.append(h.arena, a.id);
        }
        for (ids.items) |id| try h.userSleeps(id);
        return null;
    }

    fn sleepOne(h: *Handler, id: []const u8) Error!void {
        try h.closeQuestions(id, .withdrawn);
        try h.step(id, .sleep);
        try h.emit(.{ .mail_sent = .{ .from = model.system_sender, .to = id, .text = sleep_text, .instruction = true } });
        try h.effect(.{ .notify_mail = .{ .agent = id } });
    }

    fn wake(h: *Handler, c: @FieldType(Command, "wake")) Verdict {
        if (h.caller != .user and h.caller != .abraxas) return refusal(.forbidden, "Only the user or Abraxas wakes Archons.");
        const a = switch (try routing.resolveArchon(h.arena, h.state, c.archon)) {
            .agent => |a| a,
            .refused => |r| return r,
        };
        if (h.peek(a, .wake) != .to) return try h.refuseFmt(.bad_state, "{s} is {s}; can't wake it now.", .{ a.name, model.stateWord(a.state) });
        const id = a.id;
        const fresh = c.fresh;
        const mode: LaunchMode = if (fresh) .fresh else .@"resume";
        try h.withdrawInstructions(id);
        try h.effect(.{ .create_session = .{ .archon = id } });
        try h.launch(id, mode, fresh and a.kind == .claude);
        try h.step(id, .wake);
        if ((try h.state.unread(h.arena, id)).len > 0) try h.effect(.{ .notify_mail = .{ .agent = id } });
        return null;
    }

    // ---- Aeons ----------------------------------------------------------

    fn wakeAeon(h: *Handler, c: @FieldType(Command, "wake_aeon")) Verdict {
        if (h.caller != .user and h.caller != .abraxas) return refusal(.forbidden, "Only the user or Abraxas wakes Aeons.");
        const kind = model.aeonByName(c.aeon) orelse return try h.noSuchAeon(c.aeon);
        if (c.cwd) |d| if (try h.checkLine("cwd", d)) |r| return r;
        if (c.agent == .custom) {
            const hs = c.harness orelse return refusal(.bad_input, "harness is required when agent is custom.");
            if (try h.checkHarnessSlug(hs)) |r| return r;
        }
        const a = h.state.get(kind.id) orelse {
            const cwd = c.cwd orelse return try h.refuseFmt(.bad_state, "{s} doesn't exist yet, and no folder was given for him.", .{kind.name});
            try h.createAeon(kind, cwd, c.agent, c.harness);
            try h.wakeReview(kind.id);
            return null;
        };
        if (h.peek(a, .wake) != .to) return try h.refuseFmt(.bad_state, "{s} is {s}; he is already awake.", .{ a.name, model.stateWord(a.state) });
        try h.relaunchAeonWithEngine(kind.id, .wake, c.agent, c.harness);
        try h.wakeReview(kind.id);
        return null;
    }

    /// Named sleepAeonCmd: sleepAeon is the helper it calls.
    fn sleepAeonCmd(h: *Handler, c: @FieldType(Command, "sleep_aeon")) Verdict {
        if (h.caller != .user and h.caller != .abraxas) return refusal(.forbidden, "Only the user or Abraxas puts Aeons to sleep.");
        const kind = model.aeonByName(c.aeon) orelse return try h.noSuchAeon(c.aeon);
        const a = h.state.get(kind.id) orelse return try h.refuseFmt(.no_such_agent, "{s} doesn't exist yet.", .{kind.name});
        switch (h.peek(a, .sleep)) {
            // No Aeon state refuses sleep today; this keeps a future one from passing silently.
            .refused => return try h.refuseFmt(.bad_state, "{s} is {s}; can't put him to sleep now.", .{ a.name, model.stateWord(a.state) }),
            .same => {
                if (a.aeon.?.server_slept) try h.userSleeps(a.id);
                return null;
            },
            .to => {},
        }
        try h.sleepAeon(a.id, .sleep);
        return null;
    }

    /// A sleeping Aeon a serve stop slept becomes the user's: sleeping→sleeping with cause
    /// sleep clears server_slept, so wake_aeons leaves him asleep.
    fn userSleeps(h: *Handler, id: []const u8) Error!void {
        try h.changeState(h.state.get(id).?, .sleeping, .sleep);
    }

    /// serve is stopping. A lost Aeon sleeps too, so pleroma up relaunches him.
    fn stopAeons(h: *Handler) Verdict {
        var ids: std.ArrayList([]const u8) = .empty;
        for (h.state.agents()) |a| {
            if (a.role == .aeon and h.peek(a, .server_stop) == .to) try ids.append(h.arena, a.id);
        }
        for (ids.items) |id| try h.sleepAeon(id, .server_stop);
        return null;
    }

    /// pleroma up: only the Aeons a serve stop put to sleep wake; one the user slept stays asleep.
    /// A lost Aeon wakes too while a review is queued (only Horos takes reviews). An awake Horos
    /// holding none takes the queue's head through run's one advanceQueue, since a reconcile
    /// pass at boot gave him nothing.
    fn wakeStoppedAeons(h: *Handler) Verdict {
        if (h.caller != .user) return refusal(.forbidden, "Only the user wakes Aeons.");
        const queued = (try h.state.reviewQueue(h.arena)).len > 0;
        var ids: std.ArrayList([]const u8) = .empty;
        for (h.state.agents()) |a| {
            if (a.role != .aeon) continue;
            const stopped = a.state == .sleeping and a.aeon.?.server_slept;
            if (stopped or (a.state == .lost and queued)) try ids.append(h.arena, a.id);
        }
        for (ids.items) |id| {
            try h.relaunchAeon(id, .wake);
            try h.wakeReview(id);
        }
        // A Horos woken above already holds the head, so advanceQueue gives nothing twice.
        h.queue_moved = true;
        return null;
    }

    /// A new Aeon: aeon_created in cwd, then his first launch. No create_session
    /// (he has no Archon session) and no genesis (he has no Kamea).
    fn createAeon(h: *Handler, kind: model.AeonKind, cwd: []const u8, agent: AgentKind, harness: ?[]const u8) Error!void {
        try h.emit(.{ .aeon_created = .{
            .id = kind.id,
            .name = kind.name,
            .cwd = cwd,
            .agent = if (agent == .claude) null else agent,
            .harness = if (agent == .claude) null else harness,
        } });
        try h.launch(kind.id, .start, agent == .claude);
    }

    /// A fresh conversation for an Aeon, then input's state change. A tab he
    /// still has open closes by its ids first, since launched clears the binding.
    /// A sleeping Aeon's tab already closed when he slept.
    fn relaunchAeon(h: *Handler, id: []const u8, input: machine.Input) Error!void {
        const a = h.state.get(id).?;
        try h.relaunchAeonWithEngine(id, input, a.kind, a.harness);
    }

    /// Like `relaunchAeon`, optionally switching the Aeon's harness engine when config changed.
    fn relaunchAeonWithEngine(h: *Handler, id: []const u8, input: machine.Input, next_agent: AgentKind, next_harness: ?[]const u8) Error!void {
        const a = h.state.get(id).?;
        if (a.state != .sleeping) if (a.rex_session) |session| if (a.rex_window) |window| {
            try h.effect(.{ .close_tab = .{
                .agent = a.id,
                .wait_idle_ms = 0,
                .session = try h.arena.dupe(u8, session),
                .window = try h.arena.dupe(u8, window),
            } });
        };
        const norm_harness: ?[]const u8 = if (next_agent == .claude) null else next_harness;
        const engine_changed = a.kind != next_agent or !eqlOptStr(a.harness, norm_harness);
        try h.launchFull(id, .fresh, next_agent == .claude, "", if (engine_changed) next_agent else null, if (engine_changed) norm_harness else null);
        try h.step(id, input);
    }

    /// An Aeon sleeps at once: he has no checkpoint, and his tab closes now.
    /// Call only when peek gives .to for input.
    fn sleepAeon(h: *Handler, id: []const u8, input: machine.Input) Error!void {
        // His review goes back first, keeping its place at the head.
        if (h.state.get(id).?.aeon.?.reviewing) |reviewing| {
            const familiar_id = try h.arena.dupe(u8, reviewing);
            const round = h.state.get(familiar_id).?.gate.?.round;
            try h.emit(.{ .review_queued = .{ .agent = familiar_id, .round = round } });
        }
        try h.step(id, input);
        try h.closeAeonTab(id);
    }

    /// The Aeon's tab closes at once, by the ids bound now: the Rex sink's own lookup could run
    /// after a wake cleared them or bound a new tab. With no tab bound there is nothing to close,
    /// and a close by agent could only find a LATER tab (a quick wake's new one). A tab that binds
    /// while he sleeps is closed by its own ids in bindRex.
    fn closeAeonTab(h: *Handler, id: []const u8) Error!void {
        const a = h.state.get(id).?;
        if (a.rex_session) |session| if (a.rex_window) |window| {
            return h.effect(.{ .close_tab = .{
                .agent = a.id,
                .wait_idle_ms = 0,
                .session = try h.arena.dupe(u8, session),
                .window = try h.arena.dupe(u8, window),
            } });
        };
    }

    fn noSuchAeon(h: *Handler, name: []const u8) error{OutOfMemory}!Refusal {
        var names: std.ArrayList(u8) = .empty;
        for (model.aeons) |k| {
            if (names.items.len > 0) try names.appendSlice(h.arena, ", ");
            try names.appendSlice(h.arena, k.name);
        }
        return h.refuseFmt(.no_such_agent, "No Aeon named '{s}'. Aeons: {s}.", .{ name, names.items });
    }

    fn retire(h: *Handler, c: @FieldType(Command, "retire")) Verdict {
        if (h.caller != .user) return refusal(.forbidden, "Only the user retires Archons.");
        const a = switch (try routing.resolveArchon(h.arena, h.state, c.archon)) {
            .agent => |a| a,
            .refused => |r| return r,
        };
        if (c.summary) |s| if (try h.checkText("summary", s)) |r| return r;
        if (h.state.liveFamiliars(a.id) > 0) {
            var slugs: std.ArrayList(u8) = .empty;
            for (h.state.agents()) |f| {
                if (f.role != .familiar or !std.mem.eql(u8, f.archon.?, a.id) or !model.isLiveFamiliar(f.state)) continue;
                if (slugs.items.len > 0) try slugs.appendSlice(h.arena, ", ");
                try slugs.appendSlice(h.arena, f.name);
            }
            return try h.refuseFmt(.conflict, "Pause or finish these first: {s}.", .{slugs.items});
        }
        if (h.peek(a, .retire) != .to) return try h.refuseFmt(.bad_state, "{s} is {s}; can't retire it now.", .{ a.name, model.stateWord(a.state) });
        const id = a.id;
        // Always a result entry: it names the Seal of Completion the retire draws.
        const text = if (c.summary) |s|
            try std.fmt.allocPrint(h.arena, "Retired: {s} · Seal: codex/{s}/seal.svg", .{ s, id })
        else
            try std.fmt.allocPrint(h.arena, "Seal of Completion: codex/{s}/seal.svg", .{id});
        try h.emit(.{ .codex_added = .{ .agent = id, .archon = id, .kind = .result, .text = text } });
        // Its requests end before its asks close: a pending one is withdrawn, and a merge waiting
        // on its conditions is cancelled. A running one finishes, and the poller follows a queued
        // merge to its end; either is cancelled if it would wait or ask again.
        for (try h.state.requestsOf(h.arena, id)) |r| {
            switch (r.status) {
                .pending => try h.emit(.{ .approval_moved = .{ .request = r.seq, .to = .withdrawn } }),
                .waiting => try h.emit(.{ .approval_moved = .{ .request = r.seq, .to = .cancelled, .detail = "its Archon retired" } }),
                else => {},
            }
        }
        for (try h.state.openAsks(h.arena)) |k| {
            if (k.closed == null and std.mem.eql(u8, k.archon, id)) try h.emit(.{ .ask_closed = .{ .ask = k.seq, .how = .withdrawn } });
        }
        try h.step(id, .retire);
        try h.effect(.{ .write_seal = .{ .archon = id, .summary = try h.arena.dupe(u8, c.summary orelse "") } });
        try h.closeSession(id, 0);
        return null;
    }

    fn codexAdd(h: *Handler, c: @FieldType(Command, "codex_add")) Verdict {
        const me = h.callerAgent() orelse return refusal(.forbidden, "Only agents write to the Codex.");
        if (!c.kind.agentWritable()) return refusal(.bad_input, "kind must be note, decision, result, checkpoint or files.");
        if (try h.checkText("text", c.text)) |r| return r;
        const id = me.id;
        // Calling codex_add while holding an untaken review proves the Aeon took his review.
        if (me.role == .aeon) {
            if (me.aeon) |r| if (r.reviewing) |reviewing| if (!r.taken) {
                const familiar_id = try h.arena.dupe(u8, reviewing);
                try h.emit(.{ .review_taken = .{ .agent = familiar_id, .round = r.round } });
            };
        }
        // An Aeon belongs to no Archon: his entries are filed under his own id.
        try h.emit(.{ .codex_added = .{ .agent = id, .archon = me.ownerArchon() orelse id, .kind = c.kind, .text = c.text } });
        if (c.kind == .checkpoint) try h.checkpointReached(id, .checkpoint);
        return null;
    }

    /// After a checkpoint or a timeout: a pausing Familiar becomes paused, a
    /// sleeping_requested Archon sleeping, and their tabs close.
    fn checkpointReached(h: *Handler, id: []const u8, input: machine.Input) Error!void {
        const before = h.state.get(id).?.state;
        if (before != .pausing and before != .sleeping_requested) return;
        try h.step(id, input);
        const a = h.state.get(id).?;
        switch (a.state) {
            .paused => try h.closeFamiliar(id, 0),
            .sleeping => try h.closeArchonTab(id),
            else => {},
        }
    }

    /// What core reads of an Aeon's review before his loss or its escalation: the events after it
    /// free the review.
    const LostReview = struct { familiar: []const u8, round: u32, slug: []const u8, archon_name: []const u8, lost: u32, bound: bool };

    fn lostReview(h: *Handler, reviewing: []const u8, lost: u32, bound: bool) Error!LostReview {
        const target = h.state.get(reviewing).?;
        return .{
            .familiar = try h.arena.dupe(u8, target.id),
            .round = target.gate.?.round,
            .slug = try h.arena.dupe(u8, target.name),
            .archon_name = try h.arena.dupe(u8, h.state.get(target.archon.?).?.name),
            .lost = lost,
            .bound = bound,
        };
    }

    /// A reviewing Aeon is lost. One with no tab (a launch that never got one), or found gone by a
    /// reconcile pass, sends the review back to the head of the queue and stays lost until a wake:
    /// a launch at boot could race up's UI step. A bound one is lost on it for real (horosLost).
    fn reviewerLost(h: *Handler, id: []const u8, r: LostReview, resync: bool) Error!void {
        if (!r.bound or resync) return h.emit(.{ .review_queued = .{ .agent = r.familiar, .round = r.round } });
        try h.horosLost(id, .lost);
    }

    /// Horos lost the review he holds: his process ended (lost, after gone's step), or his launch
    /// never took it (stalled, from the tick). He is relaunched for the same review, with lost + 1
    /// and his launch's author_dir, while under horos_relaunches_max; past it the review goes to
    /// the Archon. A stalled one is still starting with his tab open: it closes and he is lost first.
    fn horosLost(h: *Handler, aeon_id: []const u8, why: enum { lost, stalled }) Error!void {
        const rec = h.state.get(aeon_id).?.aeon.?;
        const r = try h.lostReview(rec.reviewing.?, rec.lost, true);
        if (r.lost < h.ctx.limits.horos_relaunches_max) {
            try h.relaunchAeon(aeon_id, .review);
            return h.startReview(h.state.get(r.familiar).?, r.lost + 1, rec.author_dir);
        }
        const note, const mail = switch (why) {
            .lost => .{
                try std.fmt.allocPrint(h.arena, "Horos stopped twice while reviewing it (round {d}); waiting for {s}'s verdict.", .{ r.round, r.archon_name }),
                try std.fmt.allocPrint(h.arena, "Horos stopped twice while reviewing {s} (round {d}). Review it yourself: decide with pleroma_verdict (familiar \"{s}\"): pass, fix with notes, or fail.", .{ r.slug, r.round, r.slug }),
            },
            .stalled => .{
                try std.fmt.allocPrint(h.arena, "Horos couldn't start his review twice (round {d}); waiting for {s}'s verdict.", .{ r.round, r.archon_name }),
                try std.fmt.allocPrint(h.arena, "Horos couldn't start his review of {s} twice (round {d}). Review it yourself: decide with pleroma_verdict (familiar \"{s}\"): pass, fix with notes, or fail.", .{ r.slug, r.round, r.slug }),
            },
        };
        if (why == .stalled) {
            try h.closeAeonTab(aeon_id);
            try h.step(aeon_id, .exited);
        }
        try h.escalate(r.familiar, r.round, .horos_lost, note, mail);
    }

    fn gone(h: *Handler, c: @FieldType(Command, "gone")) Verdict {
        const a = h.state.get(c.agent) orelse return try h.refuseFmt(.no_such_agent, "No agent {s}.", .{c.agent});
        // A reconcile pass's gone for a block the agent no longer has is stale, and changes nothing:
        // the pass read its snapshot before a relaunch earlier in it (Horos's, for the next review)
        // replaced his tab, whether or not the new one is bound yet.
        if (c.block) |block| {
            const current = a.rex_block orelse return null;
            if (!std.mem.eql(u8, current, block)) return null;
        }
        if (a.switchPending() and relaunchable(a.state)) {
            try h.relaunch(a);
            return null;
        }
        const to = switch (h.peek(a, .exited)) {
            .to => |to| to,
            .same, .refused => return null,
        };
        const id = a.id;
        const question: ?[]const u8 = if (a.role == .archon and to == .lost)
            if (try h.openQuestion(id)) |k| try h.arena.dupe(u8, k.text) else null
        else
            null;
        // An Aeon's review, copied before the step: review_queued and review_escalated free it.
        const review: ?LostReview = blk: {
            const r = a.aeon orelse break :blk null;
            const reviewing = r.reviewing orelse break :blk null;
            break :blk try h.lostReview(reviewing, r.lost, a.rex_block != null);
        };
        if (a.state == .in_review) try h.cancelReview(id, .lost);
        try h.step(id, .exited);
        if (review) |r| if (h.state.get(id).?.state == .lost) try h.reviewerLost(id, r, c.resync);
        const now = h.state.get(id).?;
        switch (now.state) {
            .lost => switch (now.role) {
                .familiar => {
                    const archon_id = now.archon.?;
                    const text = try std.fmt.allocPrint(h.arena, "{s}'s process ended unexpectedly. Resume it with pleroma_resume, or spawn a new Familiar.", .{now.name});
                    try h.emit(.{ .mail_sent = .{ .from = model.system_sender, .to = archon_id, .text = text } });
                    try h.effect(.{ .notify_mail = .{ .agent = archon_id } });
                    try h.closeIfArchonAsleep(archon_id);
                },
                .archon => {
                    const text = if (question) |q|
                        try std.fmt.allocPrint(h.arena, "{s}'s process ended unexpectedly. Wake it to resume its chat. Its open question was: {s}", .{ now.name, q })
                    else
                        try std.fmt.allocPrint(h.arena, "{s}'s process ended unexpectedly. Wake it to resume its chat.", .{now.name});
                    try h.emit(.{ .ask_opened = .{ .archon = id, .agent = id, .kind = .alert, .text = text } });
                },
                // No Archon to tell, and no alert ask: the pane shows him lost.
                .aeon => {},
            },
            .paused => try h.closeFamiliar(id, 0),
            .sleeping => try h.closeArchonTab(id),
            else => {},
        }
        return null;
    }

    fn tick(h: *Handler) Verdict {
        const lim = h.ctx.limits;
        var ids: std.ArrayList([]const u8) = .empty;
        for (h.state.agents()) |a| try ids.append(h.arena, a.id);
        for (ids.items) |id| {
            const a = h.state.get(id).?;
            if ((a.state == .pausing or a.state == .sleeping_requested) and h.ctx.now_ms - a.state_since_ms >= lim.checkpoint_timeout_ms) {
                try h.checkpointReached(id, .timeout);
                continue;
            }
            // A review launch Horos never took (no first prompt) in review_stall_ms: one that may
            // read the folder is retried packet-only, which is no loss; any other is a loss.
            if (a.aeon) |r| if (r.reviewing) |reviewing| if (!r.taken and h.ctx.now_ms - r.started_ms >= lim.review_stall_ms) {
                if (r.author_dir) {
                    const familiar_id = try h.arena.dupe(u8, reviewing);
                    try h.relaunchAeon(id, .review);
                    try h.startReview(h.state.get(familiar_id).?, r.lost, false);
                } else try h.horosLost(id, .stalled);
                continue;
            };
            const running = a.state == .starting or a.state == .working or a.state == .waiting or a.state == .blocked;
            if (a.role == .familiar and running and !a.long_run_reported and h.ctx.now_ms - a.launched_ms >= lim.long_run_ms) {
                const archon_id = a.archon.?;
                const minutes: u64 = @intCast(@max(0, @divTrunc(lim.long_run_ms, 60_000)));
                const text = try std.fmt.allocPrint(h.arena, "{s} has been running for {d}h {d:0>2}m. Let it continue, or pause it with pleroma_pause.", .{ a.name, minutes / 60, minutes % 60 });
                try h.emit(.{ .long_run_reported = .{ .agent = id } });
                try h.emit(.{ .mail_sent = .{ .from = model.system_sender, .to = archon_id, .text = text } });
                try h.effect(.{ .notify_mail = .{ .agent = archon_id } });
            }
        }
        return null;
    }

    fn bindRex(h: *Handler, c: @FieldType(Command, "bind_rex")) Verdict {
        const a = h.state.get(c.agent) orelse return try h.refuseFmt(.no_such_agent, "No agent {s}.", .{c.agent});
        if (try h.checkLine("session_id", c.session_id)) |r| return r;
        if (try h.checkLine("window_id", c.window_id)) |r| return r;
        if (try h.checkLine("block_id", c.block_id)) |r| return r;
        // A tab whose open was in flight when its Aeon slept: tracked, and closed at once by its ids.
        const asleep = a.role == .aeon and a.state == .sleeping;
        // A review given while his launch was in flight: that tab's brief and prompt predate it.
        // A launch and its review in one command share a ts, so they never ride.
        const ride = a.role == .aeon and !asleep and a.aeon.?.reviewing != null and a.launched_ms < a.aeon.?.started_ms;
        try h.emit(.{ .rex_bound = .{ .agent = a.id, .session_id = c.session_id, .window_id = c.window_id, .block_id = c.block_id } });
        // A switch that landed before the tab was bound lost its close_tab (the sink
        // drops a close with no ids): close the new tab now, and its gone relaunches.
        const now = h.state.get(c.agent).?;
        if (now.switchPending() and relaunchable(now.state)) try h.closeTab(now.id, 0);
        if (asleep) try h.closeAeonTab(a.id);
        // The close uses the ids just bound. The same review starts again with the new launch,
        // so its stall clock runs from here and a prompt from the old tab doesn't take it.
        if (ride) {
            const rec = now.aeon.?;
            const familiar_id = try h.arena.dupe(u8, rec.reviewing.?);
            const lost = rec.lost;
            const author_dir = rec.author_dir;
            try h.relaunchAeon(now.id, .review);
            try h.startReview(h.state.get(familiar_id).?, lost, author_dir);
        }
        return null;
    }

    /// An OSC 7501 record from the agent's pane: liveness, and stuck prompts.
    /// P3 sends one only when the pane's state changes.
    fn programStatus(h: *Handler, c: @FieldType(Command, "program_status")) Verdict {
        const a = h.state.get(c.agent) orelse return try h.refuseFmt(.no_such_agent, "No agent {s}.", .{c.agent});
        if (model.isFinal(a.state)) return null;
        const id = a.id;
        // A review Horos took and holds, read before the step frees nothing.
        const held: ?LostReview = blk: {
            const r = a.aeon orelse break :blk null;
            const reviewing = r.reviewing orelse break :blk null;
            if (!r.taken) break :blk null;
            break :blk try h.lostReview(reviewing, r.lost, a.rex_block != null);
        };
        switch (c.status.state) {
            .working => {
                // Custom Aeon harnesses have no Claude UserPromptSubmit hook; Rex reporting the
                // pane working proves the review launch took its prompt.
                if (a.role == .aeon and a.kind == .custom) {
                    if (a.aeon) |r| if (r.reviewing) |reviewing| if (!r.taken) {
                        const familiar_id = try h.arena.dupe(u8, reviewing);
                        try h.emit(.{ .review_taken = .{ .agent = familiar_id, .round = r.round } });
                    };
                }
                try h.step(id, .program_working);
            },
            .idle, .done, .@"error" => {
                const to_idle = switch (h.peek(a, .program_idle)) {
                    .to => |to| to == .idle,
                    .same, .refused => false,
                };
                try h.step(id, .program_idle);
                // Horos ended his turn holding a review he took, with no verdict (his Stop blocks
                // were used up): it goes to the Archon, and the queue moves on. Only on the
                // change to idle; one not yet taken is left to the tick's stall check.
                if (to_idle) if (held) |r| {
                    const note = try std.fmt.allocPrint(h.arena, "Horos ended his turn without a verdict (round {d}); waiting for {s}'s verdict.", .{ r.round, r.archon_name });
                    const mail = try std.fmt.allocPrint(h.arena, "Horos ended his review of {s} without a verdict (round {d}). Review it yourself: decide with pleroma_verdict (familiar \"{s}\"): pass, fix with notes, or fail.", .{ r.slug, r.round, r.slug });
                    try h.escalate(r.familiar, r.round, .horos_lost, note, mail);
                };
            },
            .blocked => {},
        }
        if (c.status.state == .blocked) {
            if (!try h.hasOpenAsk(id, .prompt)) {
                const now = h.state.get(id).?;
                const kind = if (c.status.kind) |k| @tagName(k) else "question";
                const msg = c.status.msg;
                const show_msg = msg.len > 0 and if (model.checkLine(msg, h.ctx.limits.max_line_bytes)) |_| true else |_| false;
                const who = switch (now.role) {
                    .familiar => try std.fmt.allocPrint(h.arena, "{s} ({s})", .{ now.name, h.state.get(now.archon.?).?.name }),
                    .archon, .aeon => now.name,
                };
                const text = if (show_msg)
                    try std.fmt.allocPrint(h.arena, "{s} is stuck at a {s} prompt: {s}", .{ who, kind, msg })
                else
                    try std.fmt.allocPrint(h.arena, "{s} is stuck at a {s} prompt", .{ who, kind });
                // An Aeon's stuck pane is filed under his own id, never an Archon's.
                try h.emit(.{ .ask_opened = .{ .archon = now.ownerArchon() orelse id, .agent = id, .kind = .prompt, .text = text } });
            }
        } else {
            try h.closeAsks(id, .prompt, .resolved);
        }
        return null;
    }

    /// P6: a typed nudge the agent didn't take. One stuck ask, filed under its Archon, unless the
    /// agent is closed or already has one. The usual prompt-ask rules then apply.
    fn nudgeMissed(h: *Handler, c: @FieldType(Command, "nudge_missed")) Verdict {
        const a = h.state.get(c.agent) orelse return try h.refuseFmt(.no_such_agent, "No agent {s}.", .{c.agent});
        // Aeons get no nudges.
        if (a.role == .aeon) return null;
        switch (a.state) {
            // A Familiar in review isn't nudged, and a held Familiar asks the user nothing.
            .paused, .sleeping, .done, .failed, .retired, .lost, .in_review => return null,
            else => {},
        }
        const id = a.id;
        if (try h.hasOpenAsk(id, .prompt)) return null;
        const archon = a.ownerArchon().?;
        const text = if (a.role == .familiar)
            try std.fmt.allocPrint(h.arena, "{s} ({s}) didn't take a typed mail notice. Its tab may be showing a dialog: jump to it and clear it, then dismiss this so the notice is typed again, or pause it.", .{ a.name, h.state.get(archon).?.name })
        else
            try std.fmt.allocPrint(h.arena, "{s} didn't take a typed mail notice. Its tab may be showing a dialog: jump to it and clear it, then dismiss this so the notice is typed again.", .{a.name});
        try h.emit(.{ .ask_opened = .{ .archon = archon, .agent = id, .kind = .prompt, .text = text } });
        return null;
    }

    // ---- billing: carrying out a switch ------------------------------------

    /// The billing module's decision. Only an API Familiar that isn't finished moves;
    /// anything else (already moved, on the subscription, an Archon) is accepted as is.
    fn switchBilling(h: *Handler, c: @FieldType(Command, "switch_billing")) Verdict {
        const a = h.state.get(c.agent) orelse return try h.refuseFmt(.no_such_agent, "No agent {s}.", .{c.agent});
        if (try h.checkText("detail", c.detail)) |r| return r;
        if (a.role != .familiar or a.billing != .api or a.state == .done or a.state == .failed) return null;
        try h.switchNow(a.id, c.reason, c.detail, c.fresh);
        return null;
    }

    /// Records the switch, notes it in the Familiar's Codex and tells its Archon.
    /// The caller has checked that id is a Familiar with billing .api.
    fn moveToSubscription(h: *Handler, id: []const u8, reason: model.SwitchReason, detail: []const u8, fresh: bool) Error!void {
        const a = h.state.get(id).?;
        const archon_id = a.archon.?;
        const slug = a.name;
        try h.emit(.{ .billing_switched = .{ .agent = id, .reason = reason, .detail = detail, .fresh = if (fresh) true else null } });
        try h.emit(.{ .codex_added = .{ .agent = id, .archon = archon_id, .kind = .note, .text = try std.fmt.allocPrint(h.arena, "Moved from the API key to the subscription: {s}.", .{detail}) } });
        try h.emit(.{ .mail_sent = .{ .from = model.system_sender, .to = archon_id, .text = try std.fmt.allocPrint(h.arena, "{s} moved to the subscription: {s}.", .{ slug, detail }) } });
        try h.effect(.{ .notify_mail = .{ .agent = archon_id } });
    }

    /// moveToSubscription, then a running Familiar's tab closes: the gone that
    /// follows relaunches it. One in review, pausing, paused or lost only flips.
    fn switchNow(h: *Handler, id: []const u8, reason: model.SwitchReason, detail: []const u8, fresh: bool) Error!void {
        try h.moveToSubscription(id, reason, detail, fresh);
        if (relaunchable(h.state.get(id).?.state)) try h.closeTab(id, 0);
    }

    /// The gone of a switched Familiar's tab: it starts again on the subscription,
    /// in the same conversation (or from its brief when the switch was fresh).
    fn relaunch(h: *Handler, a: *const Agent) Error!void {
        const id = a.id;
        try h.effect(.{ .create_session = .{ .archon = a.archon.? } });
        if (a.switch_fresh) {
            try h.launchWith(id, .fresh, true, "");
        } else {
            try h.launchWith(id, .@"resume", false, try h.switchPrompt(a));
        }
        try h.step(id, .relaunch);
    }

    /// The relaunched Familiar's first prompt.
    fn switchPrompt(h: *Handler, a: *const Agent) Error![]const u8 {
        var text: std.ArrayList(u8) = .empty;
        try text.print(h.arena, "Pleroma: you were moved from the API key to the subscription ({s}). Your conversation is intact; carry on with your task.", .{a.switch_detail orelse ""});
        if (a.switch_reason == .api_refused) try text.appendSlice(h.arena, " Your last turn failed on an API error, so redo its last step.");
        if ((try h.state.unread(h.arena, a.id)).len > 0) try text.appendSlice(h.arena, " Mail is waiting: call pleroma_inbox.");
        return text.items;
    }

    /// Rework's mail reaches the Familiar, unless it flipped in review: then its
    /// tab closes, and the relaunch prompt points to the mail.
    fn notifyRework(h: *Handler, id: []const u8) Error!void {
        if (h.state.get(id).?.switchPending()) {
            try h.closeTab(id, 0);
        } else {
            try h.effect(.{ .notify_mail = .{ .agent = id } });
        }
    }

    // ---- approvals ---------------------------------------------------------

    /// An Archon's gated GitHub action. A free one runs at once; one that needs the user opens
    /// an approval ask, which leaves the Archon's state alone: it keeps working while the user
    /// decides, and the ask isn't its one open question.
    fn approvalRequest(h: *Handler, c: @FieldType(Command, "approval_request")) Verdict {
        const me = h.callerAgent() orelse return refusal(.forbidden, "Only Archons make GitHub requests.");
        switch (me.role) {
            .archon => {},
            .familiar => return refusal(.forbidden, "Only Archons make GitHub requests. Send your Archon the exact action with pleroma_send."),
            .aeon => return refusal(.forbidden, "Only Archons make GitHub requests."),
        }
        if (c.refused) |why| return refusal(.bad_state, try h.arena.dupe(u8, why));
        const rule = c.rule orelse return refusal(.bad_state, "Approvals is off.");
        if (try h.checkLine("repo", c.repo)) |r| return r;
        if (try h.checkLine("summary", c.summary)) |r| return r;
        if (try h.checkText("display", c.display)) |r| return r;
        if (try h.checkText("action", c.action)) |r| return r;
        if (c.login) |l| if (try h.checkLine("login", l)) |r| return r;
        if (c.head) |hd| if (!isCommitId(hd)) return refusal(.bad_input, "head must be a commit id: 4 to 64 hex characters.");
        if (c.kind == .merge and c.head == null) return refusal(.bad_input, "A merge request needs the PR's head.");
        const cap = h.ctx.limits.open_requests_per_archon;
        var open: usize = 0;
        for (try h.state.requestsOf(h.arena, me.id)) |r| {
            if (model.approvalOpen(r.status)) open += 1;
        }
        if (open >= cap) return try h.refuseFmt(.limit, "You have {d} open requests (limit {d}). Wait for one to finish, or withdraw one with pleroma_withdraw.", .{ open, cap });
        const id = me.id;
        try h.emit(.{ .approval_requested = .{
            .archon = id,
            .requester = id,
            .kind = c.kind,
            .repo = c.repo,
            .summary = c.summary,
            .display = c.display,
            .action = c.action,
            .rule = rule,
            .login = c.login,
            .head = c.head,
            .conditions = c.conditions,
        } });
        // Read from the line itself: a lost caller's revive is emitted before it.
        const seq = h.events.items[h.events.items.len - 1].seq;
        switch (rule) {
            .free => try h.runRequest(seq),
            .approve => try h.approvalAsk(seq, c.summary),
        }
        return null;
    }

    /// The user's answer to a pending request, named by its approval ask or by its seq. An
    /// approved merge waits on its conditions (the user's, else the request's defaults); any
    /// other approved request runs; a denied one ends. The Archon is told each time.
    fn approvalDecide(h: *Handler, c: @FieldType(Command, "approval_decide")) Verdict {
        if (h.caller != .user) return refusal(.forbidden, "Only the user approves or denies requests.");
        const seq = if (c.ask) |ask_seq| blk: {
            const k = h.state.askBySeq(ask_seq) orelse return try h.refuseFmt(.bad_input, "No ask {d}.", .{ask_seq});
            if (k.kind != .approval or k.request == null) return try h.refuseFmt(.bad_input, "Ask {d} isn't an approval ask.", .{ask_seq});
            if (k.closed != null) return try h.refuseFmt(.bad_input, "Ask {d} is already closed.", .{ask_seq});
            if (c.request) |want| if (want != k.request.?) return try h.refuseFmt(.bad_input, "Ask {d} is about request {d}, not {d}.", .{ ask_seq, k.request.?, want });
            break :blk k.request.?;
        } else c.request orelse return refusal(.bad_input, "Name the ask or the request to decide.");
        const r = h.state.requestBySeq(seq) orelse return try h.refuseFmt(.bad_input, "No request {d}.", .{seq});
        if (r.status != .pending) return try h.refuseFmt(.bad_state, "Request {d} is {t}; there is nothing to decide.", .{ seq, r.status });
        // A blank note or reason is none.
        const given_note = if (c.approve) blankNull(c.note) else null;
        const reason = if (c.approve) null else blankNull(c.reason);
        if (given_note) |n| if (try h.checkText("note", n)) |rf| return rf;
        if (reason) |why| if (try h.checkText("reason", why)) |rf| return rf;
        const merge = r.kind == .merge;
        // approval_decided replaces the request's conditions and note, so a bare approval writes
        // them back: the defaults (conditions are a merge's alone), and the note of an earlier
        // approval when the user approves a new head.
        const conditions: []const model.Condition = if (c.approve and merge) c.conditions orelse r.conditions else &.{};
        const note = if (c.approve) given_note orelse r.note else null;
        if (r.ask) |k| try h.emit(.{ .ask_closed = .{ .ask = k, .how = .answered, .answer = if (c.approve) "approved" else "denied" } });
        try h.emit(.{ .approval_decided = .{ .request = seq, .approved = c.approve, .conditions = conditions, .note = note, .reason = reason } });
        var text: std.ArrayList(u8) = .empty;
        if (!c.approve) {
            try h.emit(.{ .approval_moved = .{ .request = seq, .to = .denied, .detail = reason } });
            try text.print(h.arena, "The user denied request {d} ({s}).", .{ seq, r.summary });
            if (reason) |why| try text.print(h.arena, " Their reason: {s}", .{why});
            try text.appendSlice(h.arena, "\nTo change it, send a new request.");
        } else if (merge) {
            try h.emit(.{ .approval_moved = .{ .request = seq, .to = .waiting } });
            try text.print(h.arena, "The user approved request {d} ({s}).", .{ seq, r.summary });
            const at = if (r.head) |hd| try std.fmt.allocPrint(h.arena, " on {s}", .{short(hd)}) else "";
            if (conditions.len == 0) {
                try text.print(h.arena, " Pleroma merges it{s} at its next check.", .{at});
            } else {
                try text.print(h.arena, " Pleroma merges it once these hold{s}: ", .{at});
                for (conditions, 0..) |cond, i| {
                    if (i > 0) try text.appendSlice(h.arena, ", ");
                    try text.appendSlice(h.arena, conditionWord(cond));
                }
                try text.appendSlice(h.arena, ". A new push spends the approval.");
            }
        } else {
            try h.runRequest(seq);
            try text.print(h.arena, "The user approved request {d} ({s}). Pleroma is running it; the result comes by mail.", .{ seq, r.summary });
        }
        if (note) |n| try text.print(h.arena, "\nTheir note: {s}", .{n});
        try h.mailArchon(r.archon, text.items);
        return null;
    }

    /// Its Archon withdraws an open request, or the user revokes it (cancelled, and the Archon is
    /// told). Its open ask closes. A running request can't be stopped. A queued merge only the
    /// user revokes: Pleroma stops following it, and GitHub's queue is theirs to clear.
    fn approvalWithdraw(h: *Handler, c: @FieldType(Command, "approval_withdraw")) Verdict {
        const r = h.state.requestBySeq(c.request) orelse return try h.refuseFmt(.bad_input, "No request {d}.", .{c.request});
        const by_user = switch (h.caller) {
            .user => true,
            .agent => |id| if (std.mem.eql(u8, id, r.archon)) false else return try h.refuseFmt(.forbidden, "Request {d} isn't yours.", .{c.request}),
            .abraxas, .system => return refusal(.forbidden, "Only the request's Archon or the user withdraws it."),
        };
        switch (r.status) {
            .pending, .waiting => {},
            .queued => if (!by_user) return try h.refuseFmt(.bad_state, "{s} is in GitHub's merge queue; remove it there.", .{try h.prLabel(r)}),
            .running => return try h.refuseFmt(.bad_state, "Request {d} is running and can't be withdrawn. Its result comes by mail.", .{c.request}),
            else => return try h.refuseFmt(.bad_state, "Request {d} is {t}: it is no longer open.", .{ c.request, r.status }),
        }
        const was_queued = r.status == .queued;
        if (r.ask) |k| try h.emit(.{ .ask_closed = .{ .ask = k, .how = .withdrawn } });
        if (by_user) {
            const detail = if (was_queued) queued_revoked else "revoked by the user";
            try h.emit(.{ .approval_moved = .{ .request = c.request, .to = .cancelled, .detail = detail } });
            const mail = if (was_queued)
                try std.fmt.allocPrint(h.arena, "The user revoked request {d} ({s}): {s}.", .{ c.request, r.summary, queued_revoked })
            else
                try std.fmt.allocPrint(h.arena, "The user revoked request {d} ({s}).", .{ c.request, r.summary });
            try h.mailArchon(r.archon, mail);
        } else {
            try h.emit(.{ .approval_moved = .{ .request = c.request, .to = .withdrawn } });
        }
        return null;
    }

    /// The approval runner's report of a request's move. Only the lifecycle's moves are
    /// accepted, so a runner that lost a race (the user revoked a waiting merge) is refused and
    /// runs nothing. The Archon is mailed on each outcome; done and failed add a Codex line.
    fn approvalProgress(h: *Handler, c: @FieldType(Command, "approval_progress")) Verdict {
        const r = h.state.requestBySeq(c.request) orelse return try h.refuseFmt(.bad_input, "No request {d}.", .{c.request});
        // A failure's stderr tail may be empty. std.json writes a non-UTF-8 slice as an array of numbers.
        if (c.detail) |d| if (d.len > h.ctx.limits.max_text_bytes or !std.unicode.utf8ValidateSlice(d)) {
            return try h.refuseFmt(.bad_input, "detail must be UTF-8, at most {d} bytes.", .{h.ctx.limits.max_text_bytes});
        };
        if (c.head) |hd| if (!isCommitId(hd)) return refusal(.bad_input, "head must be a commit id: 4 to 64 hex characters.");
        // Only a move to pending brings a new base (the PR's base changed), as it brings a new head.
        if (c.base) |b| {
            if (c.to != .pending) return refusal(.bad_input, "Only a move to pending takes a new base.");
            if (try h.checkLine("base", b)) |r_| return r_;
        }
        const ci_failed = std.mem.eql(u8, c.detail orelse "", "ci_failed");
        if (!approvalMove(r.kind, r.status, c.to, ci_failed)) {
            return try h.refuseFmt(.bad_state, "Request {d} can't move from {t} to {t}.", .{ c.request, r.status, c.to });
        }
        // Only a move to pending brings a new head, and asks the user about it. Any other move
        // may only repeat the approved head, so no move of the runner's changes what was approved.
        if (c.to == .pending and c.head == null) return refusal(.bad_input, "A new head is needed to ask again.");
        if (c.to != .pending) if (c.head) |hd| {
            const same = if (r.head) |approved| std.mem.eql(u8, approved, hd) else false;
            if (!same) return try h.refuseFmt(.bad_state, "Request {d} is for head {s}, not {s}: only a move to pending takes a new head.", .{ c.request, short(r.head orelse "none"), short(hd) });
        };
        const seq = r.seq;
        const archon_id = r.archon;
        const where = try h.prLabel(r);
        const detail = c.detail orelse "";
        // A pending merge ends when its PR merges or closes while the user is asked: its ask closes.
        if (r.status == .pending and (c.to == .done or c.to == .cancelled)) if (r.ask) |k| {
            try h.emit(.{ .ask_closed = .{ .ask = k, .how = .withdrawn } });
        };
        // A merge whose Archon retired doesn't wait or ask again: it ends here, with no ask.
        if ((c.to == .waiting or c.to == .pending) and h.state.get(archon_id).?.state == .retired) {
            try h.emit(.{ .approval_moved = .{ .request = seq, .to = .cancelled, .detail = "its Archon retired" } });
            return null;
        }
        switch (c.to) {
            .waiting => if (r.status == .waiting) {
                // A failed CI run on the approved head: the Archon hears once per head.
                const head = r.head orelse return refusal(.bad_input, "A failed CI run needs the head it failed on.");
                if (r.ci_mailed_head) |mailed| if (std.mem.eql(u8, mailed, head)) return null;
                try h.emit(.{ .approval_moved = .{ .request = seq, .to = .waiting, .detail = "ci_failed", .head = head } });
                try h.mailArchon(archon_id, try std.fmt.allocPrint(h.arena, "CI failed on {s} at {s}; the approval stands until a new push.", .{ where, short(head) }));
            } else {
                // A merge GitHub refused while the PR stays open (detail: GitHub's reason) waits
                // again; so does one recovered at boot (no detail), or taken out of a merge queue.
                const from = r.status;
                try h.emit(.{ .approval_moved = .{ .request = seq, .to = .waiting, .detail = c.detail } });
                const reason = std.mem.trimEnd(u8, detail, " \t\r\n.");
                if (from == .running and reason.len > 0) {
                    try h.mailArchon(archon_id, try std.fmt.allocPrint(h.arena, "GitHub refused the merge of {s}: {s}. The approval stands.", .{ where, reason }));
                } else if (from == .queued) {
                    var text: std.ArrayList(u8) = .empty;
                    try text.print(h.arena, "{s} left the merge queue (request {d}); it waits on its conditions again.", .{ where, seq });
                    if (detail.len > 0) try text.print(h.arena, "\n{s}", .{detail});
                    try h.mailArchon(archon_id, text.items);
                }
            },
            .pending => {
                // A new head spends the approval: the user is asked again about what changed. So
                // does a new base with the same head, the change in the detail.
                const new = c.head.?;
                const old = short(r.head orelse "");
                const same_head = if (r.head) |hd| std.mem.eql(u8, hd, new) else false;
                var ask_text: []const u8 = undefined;
                var mail: []const u8 = undefined;
                if (same_head) {
                    const change = std.mem.trimEnd(u8, if (detail.len > 0) detail else "the pull request changed", " \t\r\n.");
                    ask_text = try std.fmt.allocPrint(h.arena, "{s}: {s}. Approve it again?", .{ where, change });
                    mail = try std.fmt.allocPrint(h.arena, "{s}: {s} since the user approved it, so that approval is spent; the user is asked again (request {d}).", .{ where, change, seq });
                } else {
                    ask_text = try std.fmt.allocPrint(h.arena, "{s}: new commits since you approved ({s}..{s}). Approve the new head?", .{ where, old, short(new) });
                    mail = try std.fmt.allocPrint(h.arena, "{s} has new commits since the user approved it ({s}..{s}), so that approval is spent; the user is asked again (request {d}).", .{ where, old, short(new), seq });
                }
                try h.emit(.{ .approval_moved = .{ .request = seq, .to = .pending, .detail = c.detail, .head = new, .base = c.base } });
                try h.approvalAsk(seq, ask_text);
                try h.mailArchon(archon_id, mail);
            },
            // The poller runs the merge itself once this move is accepted: no run_approval.
            .running => try h.emit(.{ .approval_moved = .{ .request = seq, .to = .running, .detail = c.detail } }),
            .queued => {
                try h.emit(.{ .approval_moved = .{ .request = seq, .to = .queued, .detail = c.detail } });
                try h.mailArchon(archon_id, try std.fmt.allocPrint(h.arena, "{s} is in the merge queue (request {d}). Mail comes when it merges or leaves the queue.", .{ where, seq }));
            },
            .done, .failed => {
                const word: []const u8 = if (c.to == .done) "done" else "failed";
                const summary = r.summary;
                try h.emit(.{ .approval_moved = .{ .request = seq, .to = c.to, .detail = c.detail } });
                const entry = if (detail.len > 0)
                    try std.fmt.allocPrint(h.arena, "Request {d} {s}: {s} · {s}", .{ seq, word, summary, firstLine(detail) })
                else
                    try std.fmt.allocPrint(h.arena, "Request {d} {s}: {s}", .{ seq, word, summary });
                try h.emit(.{ .codex_added = .{ .agent = archon_id, .archon = archon_id, .kind = .result, .text = entry } });
                const mail = if (detail.len > 0)
                    try std.fmt.allocPrint(h.arena, "Request {d} {s}: {s}\n{s}", .{ seq, word, summary, detail })
                else
                    try std.fmt.allocPrint(h.arena, "Request {d} {s}: {s}", .{ seq, word, summary });
                try h.mailArchon(archon_id, mail);
            },
            .cancelled => {
                try h.emit(.{ .approval_moved = .{ .request = seq, .to = .cancelled, .detail = c.detail } });
                const why = if (detail.len > 0) detail else "no reason given";
                try h.mailArchon(archon_id, try std.fmt.allocPrint(h.arena, "Request {d} was cancelled ({s}): {s}", .{ seq, why, r.summary }));
            },
            .unknown => {
                // Serve stopped while it ran (no detail), or its command was stopped (the detail
                // says why): it isn't run again. The user checks what happened.
                const why = std.mem.trimEnd(u8, detail, " \t\r\n.");
                const alert = if (why.len > 0)
                    try std.fmt.allocPrint(h.arena, "Pleroma can't tell whether request {d} ({s}) happened: {s}. Check whether it did.", .{ seq, r.summary, why })
                else
                    try std.fmt.allocPrint(h.arena, "Pleroma stopped while it was running request {d} ({s}). Check whether it happened.", .{ seq, r.summary });
                const mail = if (why.len > 0)
                    try std.fmt.allocPrint(h.arena, "Pleroma can't tell whether request {d} ({s}) happened: {s}. The user is asked to check; it won't be run again.", .{ seq, r.summary, why })
                else
                    try std.fmt.allocPrint(h.arena, "Pleroma stopped while it was running request {d} ({s}), so it may or may not have happened. The user is asked to check; it won't be run again.", .{ seq, r.summary });
                try h.emit(.{ .approval_moved = .{ .request = seq, .to = .unknown, .detail = c.detail } });
                try h.emit(.{ .ask_opened = .{ .archon = archon_id, .agent = archon_id, .kind = .alert, .text = alert, .request = seq } });
                try h.mailArchon(archon_id, mail);
            },
            // approvalMove refuses these.
            .denied, .withdrawn => unreachable,
        }
        return null;
    }

    /// The request goes to running, and the approval runner runs it.
    fn runRequest(h: *Handler, seq: u64) Error!void {
        try h.emit(.{ .approval_moved = .{ .request = seq, .to = .running } });
        try h.effect(.{ .run_approval = .{ .request = seq } });
    }

    /// An approval ask about the request, filed under its Archon, with no state change.
    fn approvalAsk(h: *Handler, seq: u64, text: []const u8) Error!void {
        const archon_id = h.state.requestBySeq(seq).?.archon;
        try h.emit(.{ .ask_opened = .{ .archon = archon_id, .agent = archon_id, .kind = .approval, .text = text, .request = seq } });
    }

    /// "acme/widgets #12" for a request whose action names a pull request, else its repo.
    fn prLabel(h: *Handler, r: *const state_mod.Request) Error![]const u8 {
        const n = prNumber(h.arena, r.action) orelse return r.repo;
        return std.fmt.allocPrint(h.arena, "{s} #{d}", .{ r.repo, n });
    }

    /// Mail from pleroma to an Archon, and the nudge to read it.
    fn mailArchon(h: *Handler, archon_id: []const u8, text: []const u8) Error!void {
        try h.emit(.{ .mail_sent = .{ .from = model.system_sender, .to = archon_id, .text = text } });
        try h.effect(.{ .notify_mail = .{ .agent = archon_id } });
    }

    // ---- closing tabs and sessions ---------------------------------------

    /// A Familiar's tab closes, or its whole session when its Archon sleeps
    /// and no live Familiars are left.
    fn closeFamiliar(h: *Handler, id: []const u8, wait_ms: i64) Error!void {
        const archon_id = h.state.get(id).?.archon.?;
        const owner = h.state.get(archon_id).?;
        if (owner.state == .sleeping and h.state.liveFamiliars(archon_id) == 0) {
            try h.closeSession(archon_id, wait_ms);
        } else {
            try h.closeTab(id, wait_ms);
        }
    }

    /// A sleeping Archon's chat tab closes, or its session when nothing else runs there.
    fn closeArchonTab(h: *Handler, id: []const u8) Error!void {
        if (h.state.liveFamiliars(id) == 0) try h.closeSession(id, 0) else try h.closeTab(id, 0);
    }

    fn closeIfArchonAsleep(h: *Handler, archon_id: []const u8) Error!void {
        const owner = h.state.get(archon_id).?;
        if (owner.state == .sleeping and h.state.liveFamiliars(archon_id) == 0) try h.closeSession(archon_id, 0);
    }

    /// Guarantee 11: no close_tab beside a close_session for the same session.
    /// An Aeon's tab is in no Archon's session, so it never folds into one.
    fn closeTab(h: *Handler, agent_id: []const u8, wait_ms: i64) Error!void {
        if (h.sessionOf(agent_id)) |session| for (h.effects.items) |*e| {
            if (e.* == .close_session and std.mem.eql(u8, e.close_session.archon, session)) {
                e.close_session.wait_idle_ms = @max(e.close_session.wait_idle_ms, wait_ms);
                return;
            }
        };
        try h.effect(.{ .close_tab = .{ .agent = agent_id, .wait_idle_ms = wait_ms } });
    }

    fn closeSession(h: *Handler, archon_id: []const u8, wait_ms: i64) Error!void {
        var wait = wait_ms;
        var i: usize = 0;
        while (i < h.effects.items.len) {
            const e = h.effects.items[i];
            if (h.closesTabIn(e, archon_id)) {
                wait = @max(wait, e.close_tab.wait_idle_ms);
                _ = h.effects.orderedRemove(i);
                continue;
            }
            if (e == .close_session and std.mem.eql(u8, e.close_session.archon, archon_id)) {
                h.effects.items[i].close_session.wait_idle_ms = @max(e.close_session.wait_idle_ms, wait);
                return;
            }
            i += 1;
        }
        try h.effect(.{ .close_session = .{ .archon = archon_id, .wait_idle_ms = wait } });
    }

    /// A close_tab for a tab in this Archon's session. An Aeon's tab is in none.
    fn closesTabIn(h: *Handler, e: Effect, archon_id: []const u8) bool {
        if (e != .close_tab) return false;
        const session = h.sessionOf(e.close_tab.agent) orelse return false;
        return std.mem.eql(u8, session, archon_id);
    }

    /// The Archon whose Rex session holds the agent's tab; null for an Aeon, whose tab isn't in one.
    fn sessionOf(h: *Handler, agent_id: []const u8) ?[]const u8 {
        return h.state.get(agent_id).?.ownerArchon();
    }

    // ---- mail helpers -------------------------------------------------------

    fn hasOpenAsk(h: *Handler, agent_id: []const u8, kind: model.AskKind) Error!bool {
        for (try h.state.openAsks(h.arena)) |k| {
            if (k.kind == kind and std.mem.eql(u8, k.agent, agent_id)) return true;
        }
        return false;
    }

    /// Guarantee 12: unread pause and sleep requests are withdrawn on resume and wake.
    fn withdrawInstructions(h: *Handler, agent_id: []const u8) Error!void {
        for (try h.state.unread(h.arena, agent_id)) |m| {
            if (m.instruction) try h.emit(.{ .mail_withdrawn = .{ .mail = m.seq } });
        }
    }

    // ---- asks and transitions ---------------------------------------------

    /// The Archon's open question, if any (there is at most one).
    fn openQuestion(h: *Handler, archon_id: []const u8) Error!?*const state_mod.Ask {
        for (try h.state.openAsks(h.arena)) |k| {
            if (k.kind == .question and std.mem.eql(u8, k.archon, archon_id)) return k;
        }
        return null;
    }

    fn closeQuestions(h: *Handler, archon_id: []const u8, how: model.AskClose) Error!void {
        for (try h.state.openAsks(h.arena)) |k| {
            // An earlier emit in this loop can close one (a revive closes alerts).
            if (k.closed == null and k.kind == .question and std.mem.eql(u8, k.archon, archon_id)) {
                try h.emit(.{ .ask_closed = .{ .ask = k.seq, .how = how } });
            }
        }
    }

    fn machineCtx(h: *Handler, a: *const Agent) machine.Context {
        return .{ .has_live_familiars = a.role == .archon and h.state.liveFamiliars(a.id) > 0 };
    }

    fn peek(h: *Handler, a: *const Agent, input: machine.Input) machine.Transition {
        return machine.next(a.role, h.stateOf(a), input, h.machineCtx(a));
    }

    /// The state the command's checks see: working for a lost caller that
    /// this command will revive.
    fn stateOf(h: *Handler, a: *const Agent) AgentState {
        if (h.revive) |id| if (a.state == .lost and std.mem.eql(u8, a.id, id)) return .working;
        return a.state;
    }

    /// Guarantee 9: the first event of an accepted command from a lost agent.
    fn reviveIfPending(h: *Handler) Error!void {
        const id = h.revive orelse return;
        h.revive = null;
        const a = h.state.get(id).?;
        if (a.state != .lost) return;
        try h.changeState(a, .working, .alive);
    }

    /// Emits the state change the machine gives for this input, if any. Call
    /// only after the command's checks: a refusal here is ignored.
    fn step(h: *Handler, agent_id: []const u8, input: machine.Input) Error!void {
        try h.reviveIfPending();
        const a = h.state.get(agent_id).?;
        switch (h.peek(a, input)) {
            .to => |to| try h.changeState(a, to, input),
            .same, .refused => {},
        }
    }

    /// Emits one state change with the guarantees that ride on it: leaving
    /// lost closes alerts (7); leaving the live states closes prompt asks,
    /// and a lost Archon's questions are withdrawn (8); a waiting Archon with
    /// no live Familiars left goes idle (10).
    fn changeState(h: *Handler, a: *const Agent, to: AgentState, cause: machine.Cause) Error!void {
        const id = a.id;
        const from = a.state;
        if (from == .lost and a.role == .archon) try h.closeAsks(id, .alert, .resolved);
        // A Horos leaving lost with no review (his went back to the queue) takes the queue's
        // head in this command: run's one advanceQueue launches him, so nothing launches here.
        if (from == .lost and to != .lost and a.role == .aeon and a.aeon.?.reviewing == null) h.queue_moved = true;
        switch (to) {
            // A held Familiar asks the user nothing, so a stale prompt ask closes on entering review.
            .paused, .sleeping, .done, .failed, .retired, .lost, .in_review => {
                if (a.role == .archon and to == .lost) try h.closeQuestions(id, .withdrawn);
                try h.closeAsks(id, .prompt, .resolved);
            },
            else => {},
        }
        try h.emit(.{ .state_changed = .{ .agent = id, .from = from, .to = to, .cause = cause } });
        if (a.role == .familiar and model.isLiveFamiliar(from) and !model.isLiveFamiliar(to)) {
            const owner = h.state.get(a.archon.?).?;
            if (owner.state == .waiting and h.state.liveFamiliars(owner.id) == 0) {
                try h.changeState(owner, .idle, .familiars_changed);
            }
        }
    }

    /// Closes the agent's open asks of one kind (by the asking agent). An ask about a request (the
    /// alert for one serve stopped while it ran) stays: it is about the request, not the agent.
    fn closeAsks(h: *Handler, agent_id: []const u8, kind: model.AskKind, how: model.AskClose) Error!void {
        for (try h.state.openAsks(h.arena)) |k| {
            if (k.closed == null and k.kind == kind and k.request == null and std.mem.eql(u8, k.agent, agent_id)) {
                try h.emit(.{ .ask_closed = .{ .ask = k.seq, .how = how } });
            }
        }
    }

    // ---- checks ---------------------------------------------------------

    /// A Familiar with verify or review needs a folder of its own; nobody else works inside a gated Familiar's.
    /// A gated folder may sit inside the Archon's folder or another Familiar's (the worktree layout).
    fn checkOwnFolder(h: *Handler, archon: *const Agent, slug: []const u8, cwd: []const u8, gated: bool) Verdict {
        if (gated and model.pathWithin(archon.cwd, cwd)) {
            return try h.refuseFmt(.conflict, "{s} is your folder or holds it. A Familiar with verify or review needs a folder of its own: give it a git worktree (git worktree add) as its cwd.", .{cwd});
        }
        if (gated) for (h.state.agents()) |o| {
            if (o.role == .archon and o.state != .retired and !std.mem.eql(u8, o.id, archon.id) and model.pathWithin(o.cwd, cwd)) {
                return try h.refuseFmt(.conflict, "{s} is {s}'s folder or holds it. A Familiar with verify or review needs a folder of its own: give it a git worktree (git worktree add) as its cwd.", .{ cwd, o.name });
            }
        };
        for (h.state.agents()) |f| {
            if (f.role != .familiar or f.state == .done or f.state == .failed) continue;
            if (h.state.get(f.archon.?)) |o| if (o.state == .retired) continue;
            if (gated and model.pathWithin(f.cwd, cwd)) {
                return try h.refuseFmt(.conflict, "{s} holds {s}'s folder ({s}). A Familiar with verify or review needs a folder of its own: give it a git worktree as its cwd.", .{ cwd, f.name, f.cwd });
            }
            if (f.gate != null and model.pathWithin(cwd, f.cwd)) {
                return try h.refuseFmt(.conflict, "{s} is inside {s}'s folder, which it has to itself while it has verify or review. Give {s} another folder.", .{ cwd, f.name, slug });
            }
        }
        return null;
    }

    fn isSlash(ch: u8) bool {
        return ch == '\\' or ch == '/';
    }

    fn checkSpawnLimits(h: *Handler, archon: *const Agent) Verdict {
        const lim = h.ctx.limits;
        if (h.state.liveFamiliars(archon.id) >= lim.familiars_per_archon) {
            return try h.refuseFmt(.limit, "{s} already has {d} live Familiars (limit {d}). Wait for one to finish, or pause one.", .{ archon.name, lim.familiars_per_archon, lim.familiars_per_archon });
        }
        if (h.state.liveFamiliars(null) >= lim.familiars_total) {
            return try h.refuseFmt(.limit, "Pleroma already has {d} live Familiars (limit {d}).", .{ lim.familiars_total, lim.familiars_total });
        }
        return null;
    }

    fn checkText(h: *Handler, field: []const u8, text: []const u8) Verdict {
        model.checkText(text, h.ctx.limits.max_text_bytes) catch |err| return try h.textRefusal(field, err, h.ctx.limits.max_text_bytes);
        return null;
    }

    fn checkHarnessSlug(h: *Handler, slug: []const u8) Verdict {
        model.validateSlug(slug) catch |err| return try h.refuseFmt(.bad_input, "harness: {s}", .{switch (err) {
            error.Empty => "it is empty.",
            error.TooLong => "it is longer than 24 characters.",
            error.BadChar => "use only a-z, 0-9 and -.",
            error.BadEdge => "it can't start or end with -.",
            error.Reserved => "that name is reserved.",
        }});
        if (std.mem.eql(u8, slug, "claude") or std.mem.eql(u8, slug, "custom")) {
            return refusal(.bad_input, "harness: that name is reserved.");
        }
        return null;
    }

    fn checkLine(h: *Handler, field: []const u8, text: []const u8) Verdict {
        model.checkLine(text, h.ctx.limits.max_line_bytes) catch |err| return try h.textRefusal(field, err, h.ctx.limits.max_line_bytes);
        return null;
    }

    fn textRefusal(h: *Handler, field: []const u8, err: model.LineError, max: usize) error{OutOfMemory}!Refusal {
        const why: []const u8 = switch (err) {
            error.EmptyText => "is empty",
            error.TextTooLong => try std.fmt.allocPrint(h.arena, "is longer than {d} bytes", .{max}),
            error.InvalidUtf8 => "isn't valid UTF-8",
            error.ControlChar => "contains a control character",
        };
        return .{ .code = .bad_input, .message = try std.fmt.allocPrint(h.arena, "{s} {s}.", .{ field, why }) };
    }

    fn callerAgent(h: *Handler) ?*const Agent {
        return switch (h.caller) {
            .agent => |id| h.state.get(id),
            else => null,
        };
    }

    fn refuseFmt(h: *Handler, code: Code, comptime fmt: []const u8, args: anytype) error{OutOfMemory}!Refusal {
        return .{ .code = code, .message = try std.fmt.allocPrint(h.arena, fmt, args) };
    }

    // ---- emitting -------------------------------------------------------

    /// Mints a token, emits launched, and adds the launch effect.
    fn launch(h: *Handler, agent_id: []const u8, mode: LaunchMode, new_session: bool) Error!void {
        try h.launchWith(agent_id, mode, new_session, "");
    }

    /// launch, with this launch's first prompt ("" for the recipe's own).
    fn launchWith(h: *Handler, agent_id: []const u8, mode: LaunchMode, new_session: bool, prompt: []const u8) Error!void {
        try h.launchFull(agent_id, mode, new_session, prompt, null, null);
    }

    /// launchWith, with optional engine override fields for Aeon relaunches.
    fn launchFull(h: *Handler, agent_id: []const u8, mode: LaunchMode, new_session: bool, prompt: []const u8, agent_kind: ?AgentKind, harness: ?[]const u8) Error!void {
        const token = identity.mint(h.ctx.random);
        const hash_hex = try h.arena.dupe(u8, &identity.hashToHex(identity.hash(&token)));
        const session: ?[]const u8 = if (new_session) try h.arena.dupe(u8, &identity.uuidV4(h.ctx.random)) else null;
        try h.emit(.{ .launched = .{
            .agent = agent_id,
            .token_hash = hash_hex,
            .session_id = session,
            .mode = mode,
            .agent_kind = agent_kind,
            .harness = harness,
        } });
        try h.effect(.{ .launch = .{ .agent = agent_id, .token = token, .mode = mode, .prompt = try h.arena.dupe(u8, prompt) } });
    }

    /// Builds the next line, applies it at once, and records it. A state
    /// change also gets its set_title.
    fn emit(h: *Handler, ev_in: event.Event) Error!void {
        try h.reviveIfPending();
        const ev = try dupeEvent(h.arena, ev_in);
        const line: event.Line = .{ .v = event.format_version, .seq = h.state.nextSeq(), .ts = h.ctx.now_ms, .ev = ev };
        h.state.apply(line) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => std.debug.panic("core.handle: apply failed after the checks passed: {t}", .{err}),
        };
        try h.events.append(h.arena, line);
        switch (ev) {
            .archon_summoned => |e| try h.touch(e.id),
            .familiar_spawned => |e| try h.touch(e.archon),
            .codex_added => |e| try h.touch(e.archon),
            .aeon_created => |e| try h.touch(e.id),
            .state_changed => |e| {
                const a = h.state.get(e.agent).?;
                try h.touch(a.ownerArchon() orelse a.id);
                try h.effect(.{ .set_title = .{ .agent = a.id, .title = try model.billedTitle(h.arena, a.role, a.name, a.kind, a.billing, a.state) } });
            },
            else => {},
        }
    }

    fn effect(h: *Handler, e: Effect) Error!void {
        try h.effects.append(h.arena, e);
    }

    fn touch(h: *Handler, archon_id: []const u8) Error!void {
        for (h.touched.items) |t| if (std.mem.eql(u8, t, archon_id)) return;
        try h.touched.append(h.arena, archon_id);
    }

    /// One refresh_codex per touched Archon or Aeon, in creation order.
    fn refreshCodex(h: *Handler) Error!void {
        for (h.state.agents()) |a| {
            switch (a.role) {
                .archon, .aeon => {},
                .familiar => continue,
            }
            for (h.touched.items) |t| {
                if (std.mem.eql(u8, t, a.id)) {
                    try h.effect(.{ .refresh_codex = .{ .archon = a.id } });
                    break;
                }
            }
        }
    }
};

fn sameEngine(a: *const Agent, b: *const Agent) bool {
    if (a.kind != b.kind) return false;
    if (a.kind == .claude) return true;
    const ah = a.harness orelse return false;
    const bh = b.harness orelse return false;
    return std.mem.eql(u8, ah, bh);
}

fn eqlOptStr(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null and b == null) return true;
    if (a == null or b == null) return false;
    return std.mem.eql(u8, a.?, b.?);
}

/// The states a switched Familiar's process is relaunched from.
fn relaunchable(s: AgentState) bool {
    return switch (s) {
        .starting, .working, .waiting, .blocked => true,
        else => false,
    };
}

const in_review_text = "You're in review; wait for mail.";
const review_cancelled_text = "Your review was cancelled. Check your work and call pleroma_done again.";

/// How a verify run ended, for the mail and the Codex: "exit 7", "timed out
/// after 600 s", "its output passed the size limit", or "it couldn't start".
fn what(arena: Allocator, e: event.VerifyFinished, timeout_s: u32) ![]const u8 {
    if (e.output_capped orelse false) return "its output passed the size limit";
    if (e.timed_out) return std.fmt.allocPrint(arena, "timed out after {d} s", .{timeout_s});
    if (e.exit_code) |code| return std.fmt.allocPrint(arena, "exit {d}", .{code});
    return "it couldn't start";
}

const pause_text = "Pleroma: you are being paused. Write a checkpoint now with pleroma_codex_add (kind checkpoint): what you did, what's left, and what you'd need to pick it up again. Then end your turn.";
const sleep_text = "Pleroma: you are going to sleep. Write a checkpoint now with pleroma_codex_add (kind checkpoint): the goal, the decisions so far, what each Familiar is doing, and what's next. Then end your turn.";

/// Whether s is 4 to 64 hex characters: a commit id, not an option git would take for a flag.
fn isCommitId(s: []const u8) bool {
    if (s.len < 4 or s.len > 64) return false;
    for (s) |ch| if (!std.ascii.isHex(ch)) return false;
    return true;
}

/// Why a queued merge the user revoked is cancelled.
const queued_revoked = "no longer followed by Pleroma; if it is still in GitHub's merge queue, remove it there";

/// The approval lifecycle's moves the runner may report. Only a merge waits or queues, a
/// waiting merge stays waiting only for a failed CI run, and a pending one ends only when its PR
/// merges or closes.
fn approvalMove(kind: model.ApprovalKind, from: model.ApprovalStatus, to: model.ApprovalStatus, ci_failed: bool) bool {
    return switch (from) {
        .running => switch (to) {
            .done, .failed, .unknown => true,
            .waiting, .queued => kind == .merge,
            else => false,
        },
        .waiting => switch (to) {
            .waiting => ci_failed,
            .running, .pending, .cancelled, .done, .queued => true,
            else => false,
        },
        .queued => switch (to) {
            .done, .waiting, .cancelled => true,
            else => false,
        },
        // The poller follows a merge while the user is asked: its PR may merge or close.
        .pending => switch (to) {
            .done, .cancelled => kind == .merge,
            else => false,
        },
        else => false,
    };
}

/// The pull request an action names in its top-level "pr", or null.
fn prNumber(arena: Allocator, action: []const u8) ?u64 {
    const v = std.json.parseFromSliceLeaky(std.json.Value, arena, action, .{}) catch return null;
    if (v != .object) return null;
    return switch (v.object.get("pr") orelse return null) {
        .integer => |n| if (n > 0) @as(u64, @intCast(n)) else null,
        else => null,
    };
}

/// null for a missing or all-blank text.
fn blankNull(s: ?[]const u8) ?[]const u8 {
    const text = s orelse return null;
    return if (std.mem.trim(u8, text, &std.ascii.whitespace).len == 0) null else text;
}

/// A commit id's first 7 characters, as people read it.
fn short(sha: []const u8) []const u8 {
    return sha[0..@min(sha.len, 7)];
}

fn firstLine(text: []const u8) []const u8 {
    return text[0 .. std.mem.findScalar(u8, text, '\n') orelse text.len];
}

/// How a merge condition reads in mail.
fn conditionWord(c: model.Condition) []const u8 {
    return switch (c) {
        .ci => "CI green",
        .reviewed => "reviewed",
        .mergeable => "mergeable",
    };
}

fn refusal(code: Code, message: []const u8) ?Refusal {
    return .{ .code = code, .message = message };
}

fn refusedResult(code: Code, message: []const u8) Result {
    return .{ .refused = .{ .code = code, .message = message } };
}

/// A cast read on a square: the cells and values of its Attractor and Void,
/// and the name of its magic line ("row 2"), or null.
const CastReading = struct {
    attractor: struct { cell: types.Cell, value: u8 },
    void: struct { cell: types.Cell, value: u8 },
    magic_line: ?[]const u8,
};

fn readCast(arena: Allocator, sq: square.Square, cs: anomaly.Cast) !CastReading {
    const a = cs.attractor.cell;
    const v = cs.void.cell;
    var buf: [16]u8 = undefined;
    return .{
        .attractor = .{ .cell = a, .value = sq.get(a.row, a.col) },
        .void = .{ .cell = v, .value = sq.get(v.row, v.col) },
        .magic_line = if (cs.magic_line) |l| try arena.dupe(u8, l.name(&buf)) else null,
    };
}

/// "Attractor 9 at row 2, col 3 (z 2.31)": cells 1-based, for people.
fn writeAnomaly(arena: Allocator, out: *std.ArrayList(u8), label: []const u8, r: anytype, z: f64) !void {
    try out.print(arena, "{s} {d} at row {d}, col {d} (z {d:.2})", .{ label, r.value, @as(u16, r.cell.row) + 1, @as(u16, r.cell.col) + 1, z });
}

/// What a square value reads: the caller's option for it, else its strategy.
fn readingFor(value: u8, options: []const []const u8) []const u8 {
    if (options.len == 0) return oracle.strategyFor(value);
    return options[oracle.optionFor(value, options.len)];
}

fn poolList(arena: Allocator) ![]const u8 {
    return std.mem.join(arena, ", ", &model.archon_pool);
}

/// Copies every string (and a merge's conditions) in an event into the arena, so the
/// Outcome doesn't point into the caller's command.
fn dupeEvent(arena: Allocator, ev: event.Event) !event.Event {
    switch (ev) {
        inline else => |payload, tag| {
            var copy = payload;
            inline for (@typeInfo(@TypeOf(payload)).@"struct".field_names) |name| {
                const F = @FieldType(@TypeOf(payload), name);
                if (F == []const u8) {
                    @field(copy, name) = try arena.dupe(u8, @field(payload, name));
                } else if (F == ?[]const u8) {
                    if (@field(payload, name)) |s| @field(copy, name) = try arena.dupe(u8, s);
                } else if (F == []const []const u8) {
                    const src = @field(payload, name);
                    const out = try arena.alloc([]const u8, src.len);
                    for (src, out) |s, *o| o.* = try arena.dupe(u8, s);
                    @field(copy, name) = out;
                } else if (F == []const model.Condition) {
                    @field(copy, name) = try arena.dupe(model.Condition, @field(payload, name));
                }
            }
            return @unionInit(event.Event, @tagName(tag), copy);
        },
    }
}
