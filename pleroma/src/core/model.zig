//! The vocabulary shared by every core module: roles, agent states, limits,
//! naming rules (pool names, slugs, ids), tab titles and text validation.
//! Pure: no I/O, no clock.

const std = @import("std");

const Allocator = std.mem.Allocator;

pub const Role = enum { archon, familiar, aeon };
pub const AgentKind = enum { claude, custom };
pub const Effort = enum { low, medium, high, xhigh, max };
pub const AgentState = enum {
    starting,
    working,
    waiting,
    asking,
    idle,
    blocked,
    in_review,
    pausing,
    paused,
    sleeping_requested,
    sleeping,
    done,
    failed,
    retired,
    lost,
};
pub const CodexKind = enum {
    note,
    decision,
    result,
    checkpoint,
    files,
    /// Written by summon when an Archon's Kamea is cast. Not for codex_add.
    genesis,
    /// Written by the oracle command. Not for codex_add.
    oracle,

    /// The kinds an agent may write with codex_add: everything but genesis and oracle.
    pub fn agentWritable(k: CodexKind) bool {
        return switch (k) {
            .genesis, .oracle => false,
            else => true,
        };
    }
};
pub const OracleMode = enum { cast, lot, seed };
pub const AskKind = enum { question, prompt, alert, approval };
/// Approvals (spec 2026-11-30): what a request does, whether its repo's rule needs the user,
/// a merge's conditions, and where a request stands.
pub const ApprovalKind = enum { merge, comment, review, push, release, tag, api, gh };
pub const ApprovalRule = enum { free, approve };
pub const Condition = enum { ci, reviewed, mergeable };
pub const ApprovalStatus = enum { pending, waiting, queued, running, done, failed, denied, withdrawn, cancelled, unknown };
/// A request still in play: waiting for the user, its conditions, a merge queue, or its run.
pub fn approvalOpen(s: ApprovalStatus) bool {
    return switch (s) {
        .pending, .waiting, .queued, .running => true,
        else => false,
    };
}
pub const AskClose = enum { answered, cleared, resolved, dismissed, withdrawn };
pub const LaunchMode = enum { start, @"resume", fresh };
/// Who pays for a Familiar's turns: the interactive subscription, or the API key.
pub const Billing = enum { subscription, api };
/// Why a Familiar was moved from the API key to the subscription.
pub const SwitchReason = enum { budget, api_refused, no_key, by_hand, module_off };
/// An Archon's ruling on a gated Familiar's submission.
pub const Verdict = enum { pass, fix, fail };
/// Why a submission went to the Archon: verify failed too often, Horos asked for fixes past
/// his limit, Horos was lost too often on the review, its packet couldn't be written, the
/// Familiar disputed Horos's fix notes and changed nothing (dispute), or the files changed
/// during Horos's review, or couldn't be checked, so his verdict was set aside (tree_changed).
pub const EscalationReason = enum { verify_limit, fix_limit, horos_lost, packet_failed, dispute, tree_changed };
/// Why a running verify was dropped without a result.
pub const CancelReason = enum { paused, lost };
pub const ProgramState = enum { idle, working, done, blocked, @"error" };
pub const ProgramKind = enum { permission, question, auth };
pub const ProgramStatus = struct { state: ProgramState, kind: ?ProgramKind = null, msg: []const u8 = "" };

pub const Limits = struct {
    familiars_per_archon: u32 = 4,
    familiars_total: u32 = 12,
    long_run_ms: i64 = 2 * 60 * 60 * 1000,
    checkpoint_timeout_ms: i64 = 120_000,
    done_idle_wait_ms: i64 = 30_000,
    max_text_bytes: usize = 65_536,
    max_line_bytes: usize = 4096,
    max_choices: u32 = 6,
    verify_fails_max: u32 = 3,
    verify_timeout_default_s: u32 = 600,
    verify_timeout_max_s: u32 = 3600,
    /// Horos's fix verdicts on one Familiar; the next one goes to the Archon.
    horos_fixes_max: u32 = 2,
    /// Times Horos is relaunched on one review after he is lost.
    horos_relaunches_max: u32 = 1,
    /// How long Horos has to take a review he was given (his first prompt) before the tick
    /// retries the launch.
    review_stall_ms: i64 = 90_000,
    /// Requests an Archon may have open at once: pending, waiting, queued or running.
    open_requests_per_archon: u32 = 20,
};

fn trimSep(s: []const u8) []const u8 {
    var end = s.len;
    while (end > 1 and (s[end - 1] == '/' or s[end - 1] == '\\')) end -= 1;
    return s[0..end];
}

fn same(a: u8, b: u8) bool {
    const x = if (a == '/') '\\' else std.ascii.toLower(a);
    const y = if (b == '/') '\\' else std.ascii.toLower(b);
    return x == y;
}

/// Case-insensitive, '/' and '\' the same, a trailing separator ignored.
pub fn samePath(a: []const u8, b: []const u8) bool {
    const x = trimSep(a);
    const y = trimSep(b);
    if (x.len != y.len) return false;
    for (x, y) |p, q| if (!same(p, q)) return false;
    return true;
}

/// path is root, or lies under it.
pub fn pathWithin(path: []const u8, root: []const u8) bool {
    const p = trimSep(path);
    const r = trimSep(root);
    if (p.len < r.len) return false;
    for (p[0..r.len], r) |u, v| if (!same(u, v)) return false;
    if (p.len == r.len) return true;
    if (r.len == 1 and (r[0] == '/' or r[0] == '\\')) return true;
    return p[r.len] == '/' or p[r.len] == '\\';
}

pub const archon_pool = [_][]const u8{ "Ialdabaoth", "Iao", "Sabaoth", "Adonaios", "Astaphaios", "Ailoaios", "Horaios" };
pub const system_sender = "pleroma";
pub const abraxas_sender = "abraxas";
pub const abraxas_name = "Abraxas";

/// A standing agent that belongs to no Archon: its id (also its slug-safe key), its
/// display name and its job.
pub const AeonKind = struct { id: []const u8, name: []const u8, job: []const u8 };
/// Every Aeon. A3 or later adds one as one more entry plus a role file.
pub const aeons = [_]AeonKind{.{ .id = "horos", .name = "Horos", .job = "Verifier" }};

/// The Aeon with exactly this id.
pub fn aeonById(id: []const u8) ?AeonKind {
    for (aeons) |k| {
        if (std.mem.eql(u8, k.id, id)) return k;
    }
    return null;
}

/// The Aeon with this name or id, ignoring ASCII case.
pub fn aeonByName(name: []const u8) ?AeonKind {
    for (aeons) |k| {
        if (std.ascii.eqlIgnoreCase(k.name, name) or std.ascii.eqlIgnoreCase(k.id, name)) return k;
    }
    return null;
}

const max_slug_len = 24;

pub fn validFor(s: AgentState, r: Role) bool {
    return switch (r) {
        .archon => switch (s) {
            .working, .waiting, .asking, .idle, .sleeping_requested, .sleeping, .retired, .lost => true,
            else => false,
        },
        .familiar => switch (s) {
            .starting, .working, .waiting, .blocked, .in_review, .pausing, .paused, .done, .failed, .lost => true,
            else => false,
        },
        .aeon => switch (s) {
            .starting, .working, .idle, .sleeping, .lost => true,
            else => false,
        },
    };
}

pub fn isLiveFamiliar(s: AgentState) bool {
    return switch (s) {
        .starting, .working, .waiting, .blocked, .in_review, .pausing => true,
        else => false,
    };
}

pub fn isLiveArchon(s: AgentState) bool {
    return switch (s) {
        .working, .waiting, .asking, .idle, .sleeping_requested => true,
        else => false,
    };
}

/// No Aeon state is final, so his token keeps working while he is asleep.
pub fn isLiveAeon(s: AgentState) bool {
    return switch (s) {
        .starting, .working, .idle => true,
        else => false,
    };
}

pub fn expectsExit(s: AgentState) bool {
    return switch (s) {
        .pausing, .paused, .sleeping_requested, .sleeping, .done, .failed, .retired => true,
        else => false,
    };
}

pub fn isFinal(s: AgentState) bool {
    return switch (s) {
        .done, .failed, .retired => true,
        else => false,
    };
}

/// The pool's own spelling of name, matched case-insensitively.
pub fn poolName(name: []const u8) ?[]const u8 {
    for (archon_pool) |p| {
        if (std.ascii.eqlIgnoreCase(p, name)) return p;
    }
    return null;
}

pub const SlugError = error{ Empty, TooLong, BadChar, BadEdge, Reserved };

/// A slug is 1 to 24 bytes of a-z, 0-9 and '-', not starting or ending with
/// '-', and not a name that is reserved here or by Windows devices.
pub fn validateSlug(slug: []const u8) SlugError!void {
    if (slug.len == 0) return error.Empty;
    if (slug.len > max_slug_len) return error.TooLong;
    for (slug) |c| {
        switch (c) {
            'a'...'z', '0'...'9', '-' => {},
            else => return error.BadChar,
        }
    }
    if (slug[0] == '-' or slug[slug.len - 1] == '-') return error.BadEdge;
    if (isReserved(slug)) return error.Reserved;
}

fn isReserved(slug: []const u8) bool {
    const words = [_][]const u8{ "archon", "user", "pleroma", "system", "abraxas", "index", "con", "prn", "aux", "nul" };
    for (words) |w| {
        if (std.mem.eql(u8, slug, w)) return true;
    }
    for (archon_pool) |p| {
        if (std.ascii.eqlIgnoreCase(slug, p)) return true;
    }
    for (aeons) |k| {
        if (std.ascii.eqlIgnoreCase(slug, k.name)) return true;
    }
    if (slug.len == 4 and slug[3] >= '1' and slug[3] <= '9') {
        if (std.mem.startsWith(u8, slug, "com") or std.mem.startsWith(u8, slug, "lpt")) return true;
    }
    return false;
}

/// The lowercase pool name for generation 1, else "<name>-<generation>".
pub fn archonId(arena: Allocator, pool_name: []const u8, generation: u32) ![]u8 {
    const lower = try std.ascii.allocLowerString(arena, pool_name);
    if (generation <= 1) return lower;
    return std.fmt.allocPrint(arena, "{s}-{d}", .{ lower, generation });
}

pub fn familiarId(arena: Allocator, archon_id: []const u8, slug: []const u8) ![]u8 {
    return std.fmt.allocPrint(arena, "{s}/{s}", .{ archon_id, slug });
}

pub fn stateWord(s: AgentState) []const u8 {
    return switch (s) {
        .sleeping_requested => "sleeping requested",
        .in_review => "in review",
        else => @tagName(s),
    };
}

/// The role icons in tab titles (Nerd Fonts 3.4.0, which Rex falls back to): md-crown,
/// md-owl and md-star_four_points. Written as escapes: editors don't show private-use
/// characters.
pub const archon_icon = "\u{F01A5}";
pub const familiar_icon = "\u{F03D2}";
pub const aeon_icon = "\u{F0AE2}";

/// The tab title: a role icon, the name, an optional agent mark, then the state.
pub fn title(arena: Allocator, role: Role, display: []const u8, kind: AgentKind, s: AgentState) ![]u8 {
    return billedTitleWithGlyph(arena, role, display, kind, null, .subscription, s);
}

/// Like `title`, allowing a custom harness glyph override (defaults to `"◈"` when `.custom`).
pub fn titleWithGlyph(arena: Allocator, role: Role, display: []const u8, kind: AgentKind, glyph_override: ?[]const u8, s: AgentState) ![]u8 {
    return billedTitleWithGlyph(arena, role, display, kind, glyph_override, .subscription, s);
}

/// title, with " $" after the name for an agent on the API key.
pub fn billedTitle(arena: Allocator, role: Role, display: []const u8, kind: AgentKind, billing: Billing, s: AgentState) ![]u8 {
    return billedTitleWithGlyph(arena, role, display, kind, null, billing, s);
}

/// Like `billedTitle`, allowing a custom harness glyph override (defaults to `"◈"` when `.custom`).
pub fn billedTitleWithGlyph(arena: Allocator, role: Role, display: []const u8, kind: AgentKind, glyph_override: ?[]const u8, billing: Billing, s: AgentState) ![]u8 {
    const glyph = switch (role) {
        .archon => archon_icon,
        .familiar => familiar_icon,
        .aeon => aeon_icon,
    };
    const mark_sep, const mark = switch (kind) {
        .claude => .{ "", "" },
        .custom => blk: {
            const g = if (glyph_override) |ov| (if (ov.len > 0) ov else "◈") else "◈";
            break :blk .{ " ", g };
        },
    };
    const paid = switch (billing) {
        .subscription => "",
        .api => " $",
    };
    return std.fmt.allocPrint(arena, "{s} {s}{s}{s}{s} · {s}", .{ glyph, display, mark_sep, mark, paid, stateWord(s) });
}

pub const TextError = error{ EmptyText, TextTooLong, InvalidUtf8 };

pub fn checkText(text: []const u8, max: usize) TextError!void {
    if (std.mem.trim(u8, text, " \t\r\n").len == 0) return error.EmptyText;
    if (text.len > max) return error.TextTooLong;
    if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
}

pub const LineError = TextError || error{ControlChar};

pub fn checkLine(text: []const u8, max: usize) LineError!void {
    try checkText(text, max);
    for (text) |c| {
        if (c < 0x20 or c == 0x7f) return error.ControlChar;
    }
}
