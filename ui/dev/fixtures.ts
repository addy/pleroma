import type { Archon, Ask, CodexEntry, Familiar, Request, StateView } from "../src/api/types";

/** Fixed times, so frames and ages are stable. */
export const T0 = Date.UTC(2026, 10, 27, 12, 5, 0);
const MIN = 60_000;

function fam(archon: string, name: string, kind: string, state: string, since: number, unread = 0): Familiar {
  return { id: `${archon}/${name}`, name, kind, state, state_since_ms: since, unread, rex_session: null, rex_window: null };
}
function arch(id: string, name: string, goal: string | null, state: string, since: number, familiars: Familiar[], codex: CodexEntry[] = [], more: Partial<Archon> = {}): Archon {
  return { id, name, goal, state, state_since_ms: since, unread: 0, rex_session: null, rex_window: null, familiars, codex, ...more };
}
const at = (h: number, m: number) => Date.UTC(2026, 10, 27, h, m, 0);

/** The spec's sketch: 3 Archons, 4 live Familiars and 1 paused on the API key, 1 open question, and the API tally. */
export function sketchState(now: number = T0): StateView {
  const d = now - T0;
  return {
    seq: 42,
    archons: [
      arch("sabaoth", "Sabaoth", "ship the login redesign", "asking", now - 2 * MIN, [
        fam("sabaoth", "fix-auth", "claude", "working", now - 14 * MIN),
        fam("sabaoth", "tests", "claude", "waiting", now - 6 * MIN, 1),
      ], [
        { seq: 28, ts: at(11, 52) + d, agent: "sabaoth/fix-auth", kind: "result", text: "schema migrated" },
        { seq: 30, ts: at(12, 1) + d, agent: "sabaoth", kind: "decision", text: "keep existing session" },
        { seq: 35, ts: at(12, 3) + d, agent: "sabaoth/fix-auth", kind: "note", text: "editing the session middleware" },
        { seq: 36, ts: at(12, 4) + d, agent: "sabaoth/tests", kind: "note", text: "needs fix-auth's middleware first" },
      ]),
      arch("iao", "Iao", "move billing to the new schema", "waiting", now - 9 * MIN, [
        fam("iao", "schema", "claude", "working", now - 3 * MIN),
        fam("iao", "docs", "claude", "working", now - 1 * MIN),
      ]),
      // Last, and paused under a sleeping Archon, so the live counts and every row above it stay as they were.
      arch("horaios", "Horaios", "audit the logging", "sleeping", now - 120 * MIN, [
        { ...fam("horaios", "paid", "claude", "paused", now - 120 * MIN), billing: "api", api_cost_usd: 1.23 },
      ]),
    ],
    asks: [
      { seq: 40, ts: now - 2 * MIN, archon: "sabaoth", archon_name: "Sabaoth", agent: "sabaoth", agent_name: "Sabaoth", kind: "question", text: "Which auth provider: Clerk or Auth.js?", choices: ["Clerk", "Auth.js"] },
    ],
    api: { month: "2026-11", month_name: "November", spent_usd: 12.4, budget_usd: 100, key: true },
  };
}

/** sketchState plus one Aeon, Horos (a Verifier), and his stuck-at-a-prompt ask. */
export function aeonState(now: number = T0): StateView {
  const s = sketchState(now);
  return {
    ...s,
    aeons: [{ id: "horos", name: "Horos", job: "Verifier", kind: "claude", state: "working", state_since_ms: now - 4 * MIN, rex_session: null, rex_window: null }],
    asks: [
      ...s.asks,
      { seq: 41, ts: now - 1 * MIN, archon: "horos", archon_name: "Horos", agent: "horos", agent_name: "Horos", kind: "prompt", text: "Horos is stuck at a permission prompt", choices: [] },
    ],
  };
}

/** aeonState with Horos mid-review: Sabaoth's fix-auth is with him, tests is being verified, and one more is queued. */
export function reviewState(now: number = T0): StateView {
  const s = aeonState(now);
  return {
    ...s,
    archons: s.archons.map((a) => a.id !== "sabaoth" ? a : {
      ...a,
      familiars: a.familiars.map((f) => f.name === "fix-auth" ? { ...f, state: "in_review", review: "reviewing" }
        : f.name === "tests" ? { ...f, state: "in_review", review: "verifying" } : f),
    }),
    aeons: s.aeons!.map((e) => ({ ...e, reviewing: "sabaoth/fix-auth", round: 2, queued: 1 })),
  };
}

/** seq 0, no Archons, no asks. */
export function emptyState(): StateView {
  return { seq: 0, archons: [], asks: [] };
}

/** 7 Archons, 12 Familiars (3 done, 1 failed), 9 asks of all 3 kinds, one 2 KB ask text, CJK and emoji, a 300-byte goal. */
export function crowdedState(now: number = T0): StateView {
  const names = ["Sabaoth", "Iao", "Horaios", "Adonai", "Eloai", "Astaphaios", "天照 🌞"];
  const ids = ["sabaoth", "iao", "horaios", "adonai", "eloai", "astaphaios", "amaterasu"];
  const plan: Array<Array<[string, string]>> = [
    [["working", "claude"], ["done", "claude"]],
    [["working", "claude"], ["waiting", "claude"], ["done", "claude"]],
    [["failed", "claude"], ["working", "claude"]],
    [["working", "claude"], ["done", "claude"]],
    [["waiting", "claude"], ["working", "claude"]],
    [["working", "claude"]],
    [],
  ];
  const states = ["asking", "waiting", "working", "asking", "waiting", "idle", "sleeping"];
  const goals: Array<string | null> = [
    "ship the login redesign", "move billing to the new schema", "audit the logging", "x".repeat(300),
    "tidy the docs", null, "認証を直す 🚀",
  ];
  const archons = ids.map((id, i) =>
    arch(id, names[i]!, goals[i]!, states[i]!, now - (i + 1) * MIN, plan[i]!.map(([st, kind], j) =>
      fam(id, `job${j + 1}`, kind, st, now - (j + 2) * MIN, j === 0 ? 1 : 0))),
  );
  const mk = (seq: number, i: number, kind: string, text: string, choices: string[] = []): Ask => ({
    seq, ts: now - (10 - i) * MIN, archon: ids[i]!, archon_name: names[i]!, agent: ids[i]!, agent_name: names[i]!, kind, text, choices,
  });
  const asks: Ask[] = [
    mk(50, 0, "question", "Which auth provider: Clerk or Auth.js?", ["Clerk", "Auth.js"]),
    mk(51, 1, "question", "Drop the old billing table?", ["Yes", "No", "Ask me later"]),
    mk(52, 6, "question", "Keep going? 🤔 続けますか？"),
    mk(53, 3, "question", "Q".repeat(2048)),
    mk(54, 4, "prompt", "approve Write: C:\\work\\app\\src\\session.ts"),
    mk(55, 5, "prompt", "Trust this folder?"),
    mk(56, 0, "prompt", "approve Bash: mkdir approval-dir"),
    mk(57, 2, "alert", "Horaios was lost. Its open question: which log level?"),
    mk(58, 3, "alert", "Adonai stopped answering."),
  ];
  return { seq: 60, archons, asks };
}

/** The spec's phone worst case: an Archon with a long-named Familiar, and the longest state word. */
export function phoneState(now: number = T0): StateView {
  return {
    seq: 70,
    archons: [
      arch("ailoaios", "Ailoaios", "audit the PII handling", "working", now - 4 * MIN, [
        fam("ailoaios", "audit-pii", "claude", "paused", now - 7 * MIN, 1),
        fam("ailoaios", "schema-migration", "claude", "in_review", now - 5 * MIN),
        fam("ailoaios", "lint", "claude", "done", now - 30 * MIN),
      ], [], { kind: "claude", unread: 2 }),
      arch("horaios", "Horaios", "audit the logging", "sleeping_requested", now - 1 * MIN, [], [], { kind: "claude", unread: 1 }),
    ],
    asks: [
      { seq: 70, ts: now - 3 * MIN, archon: "ailoaios", archon_name: "Ailoaios", agent: "ailoaios/audit-pii", agent_name: "audit-pii", kind: "prompt",
        text: "approve Bash: bun test --coverage --reporter=junit --outfile=reports/audit-pii.xml", choices: [] },
    ],
  };
}

/** The tight case: today, at 48 columns, Sabaoth's row fills all 44 inner columns. */
export function tightState(now: number = T0): StateView {
  return {
    seq: 71,
    archons: [
      arch("sabaoth", "Sabaoth", "ship the login redesign", "working", now - 2 * MIN, [
        fam("sabaoth", "session-middleware", "claude", "in_review", now - 8 * MIN),
        fam("sabaoth", "tests", "claude", "waiting", now - 6 * MIN, 1),
      ], [], { kind: "claude", unread: 3 }),
    ],
    asks: [],
  };
}

/** A state word that used to fill its row to the edge: the review's repro, at 48 columns. */
export function sleepyState(now: number = T0): StateView {
  return {
    seq: 72,
    archons: [
      arch("horaios", "Horaios", "audit the logging", "sleeping_requested", now - 1 * MIN, [
        fam("horaios", "session-middleware", "claude", "paused", now - 9 * MIN),
      ], [], { kind: "claude" }),
    ],
    asks: [],
  };
}

/** Names past the list's 22-column cap: a 21-character Archon in the longest state, with unread, and a 19-character Familiar. */
export function longState(now: number = T0): StateView {
  return {
    seq: 73,
    archons: [
      arch("saklas", "Saklas-the-Blind-Ones", "rename the billing tables", "sleeping_requested", now - 1 * MIN, [
        fam("saklas", "billing-schema-move", "claude", "working", now - 4 * MIN),
      ], [], { kind: "claude", unread: 2 }),
    ],
    asks: [],
  };
}

const MERGE_DISPLAY = [
  "squash acme/widgets#12 (3f2a9c1) as @work-login",
  "PR state: open, head 3f2a9c1",
  "Checks: 5 total, 2 pending, 0 failed",
  "Review: none, 0 approvals, 0 requesting changes",
  "Mergeable: yes (clean)",
  "",
  "Retry uploads on 502 (+84 -12)",
].join("\n");

export function mergeRequest(over: Partial<Request> = {}): Request {
  return {
    seq: 7, archon: "sabaoth", archon_name: "Sabaoth", kind: "merge", repo: "acme/widgets", summary: "squash acme/widgets#12 (3f2a9c1) as @work-login",
    display: MERGE_DISPLAY, status: "pending", head: "3f2a9c1", conditions: ["ci", "reviewed", "mergeable"], ask: 60, detail: null, login: "work-login", note: null, number: 12, ...over,
  };
}

/** sketchState with an approval ask (60), its only ask, for a pending merge request (7). */
export function approvalState(now: number = T0): StateView {
  const s = sketchState(now);
  return {
    ...s, seq: s.seq + 1,
    asks: [{ seq: 60, ts: now - MIN, archon: "sabaoth", archon_name: "Sabaoth", agent: "sabaoth", agent_name: "Sabaoth", kind: "approval", text: "squash acme/widgets#12 (3f2a9c1) as @work-login", choices: [], request: 7 }],
    requests: [mergeRequest()],
  };
}

/** sketchState plus an approved merge waiting on CI and review, and another in the merge queue. */
export function approvedState(now: number = T0): StateView {
  const s = sketchState(now);
  return {
    ...s, seq: s.seq + 1,
    requests: [
      mergeRequest({ seq: 8, status: "waiting", conditions: ["ci", "reviewed"], ask: null }),
      mergeRequest({ seq: 9, status: "queued", summary: "squash acme/widgets#15 (aa11bb2) as @work-login", archon: "iao", archon_name: "Iao", ask: null, number: 15 }),
    ],
  };
}

/** A copy with seq + 1. */
export function withAsks(s: StateView, asks: Ask[]): StateView {
  return { ...s, seq: s.seq + 1, asks };
}
