// Wire types for the Pleroma HTTP API (P2 "Reference: the HTTP API").
// Enum-like fields are plain strings, so a word this build doesn't know still shows.

export type AgentKind = "claude" | "custom" | (string & {});

export interface Familiar {
  id: string; name: string; kind: AgentKind;
  harness?: string | null; glyph?: string | null;
  state: string; state_since_ms: number; unread: number; rex_session: string | null; rex_window: string | null;
  billing?: string; api_cost_usd?: number;
  /** Where the Familiar is in Horos's review (verifying, packing, queued, reviewing, deciding); null when none. */
  review?: string | null;
}
export interface CodexEntry { seq: number; ts: number; agent: string; kind: string; text: string }
export interface Archon {
  id: string; name: string; kind?: AgentKind;
  harness?: string | null; glyph?: string | null;
  goal: string | null; state: string; state_since_ms: number; unread: number;
  rex_session: string | null; rex_window: string | null; familiars: Familiar[]; codex: CodexEntry[];
}
export interface Ask { seq: number; ts: number; archon: string; archon_name: string; agent: string; agent_name: string; kind: string; text: string; choices: string[];
  /** The request an approval ask is about. Absent on every other ask. */
  request?: number }
export interface Aeon { id: string; name: string; job: string; kind: string; harness?: string | null; glyph?: string | null; state: string; state_since_ms: number; rex_session: string | null; rex_window: string | null;
  /** The Familiar he is reviewing, the round he is on, and how many wait behind it. Absent from an older server. */
  reviewing?: string | null; round?: number | null; queued?: number }
/** The API billing module's tally; absent while the module is off. */
export interface ApiTally { month: string; month_name: string; spent_usd: number; budget_usd: number; key: boolean }
/** External Abraxas principal summary; absent while Abraxas is disabled. */
export interface AbraxasStatus { enabled: boolean; unread: number }
/** An Archon's gated GitHub action (kind merge, comment, review, push, ...). conditions are a merge's. */
export interface Request {
  seq: number; archon: string; archon_name: string; kind: string; repo: string; summary: string; display: string;
  status: string; head: string | null; conditions: string[]; ask: number | null; detail: string | null; login: string | null;
  /** What the user wrote when approving; null before any approval or when blank. */
  note: string | null;
  /** The pull request or issue number the action names; null when it has none. */
  number: number | null;
}
export interface StateView { seq: number; archons: Archon[]; asks: Ask[]; aeons?: Aeon[]; api?: ApiTally; abraxas?: AbraxasStatus;
  /** Open and recent requests; absent while there are none. */
  requests?: Request[] }
export interface JumpReply { jumped: boolean; session: string | null; message: string }
export interface CommandReply { events: unknown[]; names: Record<string, string> }
export type UserCommand =
  | { summon: { name?: string; goal: string; cwd: string; agent?: string; harness?: string } } | { wake: { archon: string } } | { wake_aeon: { aeon: string } }
  | { sleep: { archon?: string } } | { retire: { archon: string; summary?: string } }
  | { pause: { familiar: string } } | { resume: { familiar: string } }
  | { answer: { ask: number; text: string } } | { dismiss: { ask: number } }
  | { approval_decide: { ask: number; approve: boolean; conditions?: string[]; note?: string; reason?: string } }
  | { approval_withdraw: { request: number } };

export interface HarnessInfo {
  name: string;
  builtin: boolean;
  preset: boolean;
  enabled: boolean;
  available: boolean;
  glyph: string;
  description: string;
  command: string[];
  default_model?: string | null;
  default_effort?: string | null;
}
export interface HarnessesView {
  default_agent: string;
  default_familiar?: string;
  default_aeon?: string;
  harnesses: HarnessInfo[];
}
export type HarnessRequest =
  | { action: "add"; name: string; cmd?: string; resume?: string; model_flag?: string; effort_flag?: string; add_dir_flag?: string; default_model?: string; default_effort?: string; glyph?: string; description?: string }
  | { action: "remove"; name: string }
  | { action: "default"; name: string }
  | { action: "default_familiar"; name: string }
  | { action: "default_aeon"; name: string };

/** Client-side codes: not_running, unreachable, timeout, bad_reply (with the validator's path). The rest come from the server. */
export type Failure = { ok: false; code: string; message: string; status?: number; path?: string };
/** epoch: the server.json epoch the reply came from (call 5). */
export type Result<T> = { ok: true; value: T; epoch: number } | Failure;
export interface ServerInfo { port: number; pid: number; admin_token: string; version: string; started_ms: number }

export interface KameaTransform { id: number; name: string }
export interface KameaPole { row: number; col: number; value: number; z: number }
export interface KameaGenesis {
  seq: number; provenance: string; samples: number;
  attractor: KameaPole; void: KameaPole; power: number; magic_line: string | null; sigil: Array<[number, number]>;
}
export interface KameaReading { attractor: string; void: string }
export interface KameaCast extends KameaGenesis { mode: string; reading: KameaReading | null }
export interface KameaStroke {
  seq: number; ts: number; ordinal: number; kind: string;
  agent: string; agent_name: string; agent_kind: string; row: number; col: number; value: number;
}
export interface KameaBalance { rows: number[]; cols: number[]; harmony: number; word: string }
export interface Kamea {
  archon: string; name: string; planet: string; order: number; magic: number;
  square: number[][]; transform: KameaTransform | null;
  genesis: KameaGenesis | null; cast: KameaCast | null;
  strokes: KameaStroke[]; balance: KameaBalance;
}
