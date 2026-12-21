// The view model: StateView in, plain rows out. Pure: no React, no I/O, no timers.
import type { Aeon, ApiTally, Archon, Ask, Familiar, Kamea, StateView } from "./api/types";
import { age, clock, engineOf, plural, toneOf, type Engine, type Tone } from "./format";

export interface AskRow { seq: number; archonId: string; archonName: string; agentId: string; agentName: string;
  kind: string; tag: "question" | "stuck" | "alert" | "approval"; age: string; text: string; choices: string[]; keys: string;
  /** The engine of the Archon or Aeon the row names; Claude's when neither is in the state. */
  engine: Engine; mark: string; aeon: boolean }
/** An approved merge still waiting: its Archon, what it is, and what it waits on: "waits on: ci, reviewed", "no conditions" or "queued". */
export interface ApprovedRow { key: string; seq: number; archonName: string; what: string; waitsOn: string }
export interface AeonRow { key: string; id: string; name: string; engine: Engine; state: string; tone: Tone; tail: string }
export interface Row { key: string; kind: "archon" | "familiar" | "finished"; archonId: string; agentId: string | null;
  /** null on the finished row. */
  engine: Engine | null;
  /** Custom harness glyph when kind === "custom", else "". */
  mark: string;
  /** Custom harness slug when kind === "custom", else null. */
  harness: string | null;
  /** Where a child row sits under its Archon: "last" for the last child, "mid" for the others, null on Archon rows. */
  branch: "mid" | "last" | null;
  name: string;
  /** A Familiar billed to the API key; false on Archon and finished rows. */
  api: boolean;
  state: string; tone: Tone; age: string; tail: string; unread: number }
export interface DetailFamiliar { name: string; engine: Engine; mark: string; harness: string | null; api: boolean; state: string; tone: Tone; age: string; progress: string }
export interface Detail { archonId: string; name: string; engine: Engine; mark: string; harness: string | null; goal: string | null; familiars: DetailFamiliar[];
  /** How many of its Familiars are done or failed. */
  finished: number; codex: Array<{ time: string; kind: string; text: string }> }
export interface ViewModel { counts: { archons: number; familiars: number; asks: number }; summary: string;
  asks: AskRow[]; aeons: AeonRow[];
  /** Approved merges waiting on their conditions or in the merge queue; empty with approvals off. */
  approved: ApprovedRow[]; idle: string[]; rows: Row[]; detail: Detail | null;
  /** "API Nov $12.40/$100" while the API billing module is on, else null; apiOver: the budget is used up. */
  api: string | null; apiOver: boolean;
  /** "☉ Abraxas" (with unread count) while Abraxas is enabled, else null. */
  abraxas?: string | null }

const LIVE = new Set(["starting", "working", "waiting", "blocked", "pausing", "in_review"]);
const FOLDED = new Set(["done", "failed"]);
const isLive = (f: Familiar): boolean => LIVE.has(f.state);
const onApi = (f: Familiar): boolean => f.billing === "api";

function customMark(kind: string | undefined, glyph: string | null | undefined): string {
  if (kind === "custom") return glyph && glyph.trim() ? glyph.trim() : "◈";
  return "";
}

const MONTHS = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];
/** Dollars at two places; a whole-dollar budget shows bare ("$100"). */
const usd = (n: number): string => "$" + n.toFixed(2);
const budgetUsd = (n: number): string => (Number.isInteger(n) ? "$" + n : usd(n));

function apiText(t: ApiTally): string {
  const m = /^\d{4}-(\d{2})$/.exec(t.month);
  const month = (m ? MONTHS[Number(m[1]) - 1] : undefined) ?? t.month_name.slice(0, 3);
  return `API ${month} ${usd(t.spent_usd)}/${budgetUsd(t.budget_usd)}`;
}

/** What a Familiar in Horos's review is waiting on; a phase this build doesn't know shows nothing. */
const REVIEW_PHASE: Record<string, string> = {
  verifying: "verifying", packing: "queued for Horos", queued: "queued for Horos", reviewing: "Horos reviewing", deciding: "awaiting verdict",
};
const phaseOf = (review: string | null | undefined): string => (review != null && Object.hasOwn(REVIEW_PHASE, review) ? REVIEW_PHASE[review]! : "");

function aeonTail(e: Aeon): string {
  const queued = e.queued ?? 0;
  const parts = [e.reviewing ? `reviewing ${e.reviewing}${e.round != null ? ` · round ${e.round}` : ""}` : e.job];
  if (queued > 0) parts.push(`${queued} queued`);
  return parts.join(" · ");
}

function askRow(a: Ask, nowMs: number, engine: Engine, mark: string, aeonIds: Set<string>): AskRow {
  const tag: AskRow["tag"] = a.kind === "question" ? "question" : a.kind === "prompt" ? "stuck" : a.kind === "approval" ? "approval" : "alert";
  let keys = "[enter] jump  [d]ismiss";
  if (tag === "approval") keys = "[a]pprove  [d]eny  [enter] jump";
  else if (tag === "question") keys = "[enter] jump  [a]nswer";
  else if (tag === "stuck" && a.agent !== a.archon && !aeonIds.has(a.archon)) keys = "[enter] jump  [p]ause  [d]ismiss";
  return { seq: a.seq, archonId: a.archon, archonName: a.archon_name, agentId: a.agent, agentName: a.agent_name,
    kind: a.kind, tag, age: age(nowMs - a.ts), text: a.text, choices: a.choices, keys, engine, mark, aeon: aeonIds.has(a.archon) };
}

/** "acme/widgets #12 merge" from the request's PR number; the repo alone when it has none. */
function approvedWhat(repo: string, number: number | null): string {
  return number !== null ? `${repo} #${number} merge` : `${repo} merge`;
}

function approvedRows(s: StateView): ApprovedRow[] {
  return (s.requests ?? []).filter((r) => r.kind === "merge" && (r.status === "waiting" || r.status === "queued")).map((r) => ({
    key: `r:${r.seq}`, seq: r.seq, archonName: r.archon_name, what: approvedWhat(r.repo, r.number),
    waitsOn: r.status === "queued" ? "queued" : r.conditions.length > 0 ? "waits on: " + r.conditions.join(", ") : "no conditions",
  }));
}

function rowsFor(a: Archon, nowMs: number): Row[] {
  const live = a.familiars.filter(isLive).length;
  const archonHarness = a.kind === "custom" ? (a.harness || "custom") : null;
  const famText = live > 0 ? `${live} fam` : "";
  const archonTail = [archonHarness ?? "", famText].filter((t) => t !== "").join(" · ");
  const rows: Row[] = [{
    key: `a:${a.id}`, kind: "archon", archonId: a.id, agentId: null, engine: engineOf(a.kind),
    mark: customMark(a.kind, a.glyph), harness: archonHarness, branch: null, name: a.name, api: false,
    state: a.state, tone: toneOf(a.state), age: age(nowMs - a.state_since_ms),
    tail: archonTail, unread: a.unread,
  }];
  for (const f of a.familiars) {
    if (FOLDED.has(f.state)) continue;
    // The engine word went with the logo. A custom Familiar shows its harness, a held Familiar its review phase, and an API Familiar its cost.
    const famHarness = f.kind === "custom" ? (f.harness || "custom") : null;
    const api = onApi(f);
    const tail = [famHarness ?? "", phaseOf(f.review), api ? usd(f.api_cost_usd ?? 0) : ""].filter((t) => t !== "").join(" · ");
    rows.push({
      key: `f:${f.id}`, kind: "familiar", archonId: a.id, agentId: f.id, engine: engineOf(f.kind),
      mark: customMark(f.kind, f.glyph), harness: famHarness, branch: "mid", name: f.name, api,
      state: f.state, tone: toneOf(f.state), age: age(nowMs - f.state_since_ms), tail, unread: f.unread,
    });
  }
  const done = a.familiars.filter((f) => FOLDED.has(f.state)).length;
  if (done > 0) {
    rows.push({
      key: `x:${a.id}`, kind: "finished", archonId: a.id, agentId: null, engine: null,
      mark: "", harness: null, branch: "mid", name: `${done} finished`, api: false,
      state: "", tone: "finished", age: "", tail: "", unread: 0,
    });
  }
  if (rows.length > 1) rows[rows.length - 1]!.branch = "last";
  return rows;
}

function detailFor(a: Archon, nowMs: number, tz: number): Detail {
  const newestFirst = [...a.codex].reverse();
  return {
    archonId: a.id, name: a.name, engine: engineOf(a.kind),
    mark: customMark(a.kind, a.glyph), harness: a.kind === "custom" ? (a.harness || "custom") : null,
    goal: a.goal,
    finished: a.familiars.filter((f) => FOLDED.has(f.state)).length,
    familiars: a.familiars.filter((f) => !FOLDED.has(f.state)).map((f) => ({
      name: f.name, engine: engineOf(f.kind), mark: customMark(f.kind, f.glyph),
      harness: f.kind === "custom" ? (f.harness || "custom") : null,
      api: onApi(f), state: f.state, tone: toneOf(f.state), age: age(nowMs - f.state_since_ms),
      progress: newestFirst.find((c) => c.agent === f.id)?.text ?? "",
    })),
    codex: newestFirst.map((c) => ({ time: clock(c.ts, tz), kind: c.kind, text: c.text })),
  };
}

export function buildView(s: StateView, nowMs: number, selectedArchon: string | null, tzOffsetMin: number): ViewModel {
  const counts = {
    archons: s.archons.length,
    familiars: s.archons.reduce((n, a) => n + a.familiars.filter(isLive).length, 0),
    asks: s.asks.length,
  };
  const aeons = s.aeons ?? [];
  const aeonIds = new Set(aeons.map((e) => e.id));
  const chosen = s.archons.find((a) => a.id === selectedArchon) ?? s.archons[0] ?? null;
  return {
    counts,
    summary: `${plural(counts.archons, "archon")} · ${plural(counts.familiars, "familiar")} · ${plural(counts.asks, "ask")}`,
    asks: s.asks.map((a) => {
      const owner = s.archons.find((x) => x.id === a.archon);
      const aeon = aeons.find((e) => e.id === a.archon);
      return askRow(a, nowMs, engineOf((owner ?? aeon)?.kind), customMark(owner?.kind, owner?.glyph), aeonIds);
    }),
    aeons: aeons.map((e) => ({ key: `e:${e.id}`, id: e.id, name: e.name, engine: engineOf(e.kind), state: e.state, tone: toneOf(e.state), tail: aeonTail(e) })),
    approved: approvedRows(s),
    idle: s.archons.filter((a) => a.state === "idle").map((a) => a.name),
    rows: s.archons.flatMap((a) => rowsFor(a, nowMs)),
    detail: chosen ? detailFor(chosen, nowMs, tzOffsetMin) : null,
    api: s.api ? apiText(s.api) : null,
    apiOver: s.api ? s.api.spent_usd >= s.api.budget_usd : false,
    ...(s.abraxas?.enabled ? { abraxas: s.abraxas.unread > 0 ? `☉ Abraxas (${s.abraxas.unread})` : "☉ Abraxas" } : {}),
  };
}

// ---- Kamea view model -------------------------------------------------------

export type KameaAgentKind = "archon" | "claude" | "custom" | "other";
export type HarmonyWord = "forming" | "harmonic" | "drifting" | "thrashing" | (string & {});

export interface KameaCellView {
  row: number;
  col: number;
  value: number;
  inSigil: boolean;
  isAttractor: boolean;
  isVoid: boolean;
  stroke: { agentKind: KameaAgentKind; kind: string; agentName: string } | null;
}

export interface KameaFieldView {
  source: "cast" | "genesis";
  provenance: string;
  samples: number;
  attractor: { row: number; col: number; value: number; z: number };
  void: { row: number; col: number; value: number; z: number };
  power: number;
  magicLine: string | null;
  reading: { attractor: string; void: string } | null;
}

export interface KameaBalanceBar {
  index: number;
  weight: number;
  ratio: number;
  rowBar: string;
  colGlyph: string;
}

export interface KameaLegendItem {
  symbol: string;
  label: string;
  tone: "gold" | "attractor" | "void" | "archon" | "claude" | "custom";
}

export interface KameaView {
  archon: string;
  name: string;
  planet: string;
  order: number;
  magic: number;
  transform: string | null;
  header: string;
  hasGenesis: boolean;
  cells: KameaCellView[][];
  field: KameaFieldView | null;
  rowBars: KameaBalanceBar[];
  colBars: KameaBalanceBar[];
  harmony: number;
  harmonyPct: string;
  harmonyWord: HarmonyWord;
  legend: KameaLegendItem[];
}

const COL_BLOCKS = ["▂", "▃", "▄", "▅", "▆", "▇", "█"];
const ROW_BAR_W = 4;

function kameaAgentKind(kind: string): KameaAgentKind {
  if (kind === "archon" || kind === "claude" || kind === "custom") return kind;
  return "other";
}

function buildBars(weights: number[], count: number): KameaBalanceBar[] {
  const vals = Array.from({ length: count }, (_, i) => weights[i] ?? 0);
  const max = Math.max(0, ...vals);
  return vals.map((weight, index) => {
    const ratio = max > 0 ? Math.max(0, Math.min(1, weight / max)) : 0;
    const rowBar = weight > 0 && max > 0 ? "█".repeat(Math.max(1, Math.round(ratio * ROW_BAR_W))) : "·";
    const colGlyph = weight > 0 && max > 0 ? COL_BLOCKS[Math.min(COL_BLOCKS.length - 1, Math.round(ratio * (COL_BLOCKS.length - 1)))]! : "·";
    return { index, weight, ratio, rowBar, colGlyph };
  });
}

const KAMEA_LEGEND: KameaLegendItem[] = [
  { symbol: "sigil", label: "genesis", tone: "gold" },
  { symbol: "‹a›", label: "attractor", tone: "attractor" },
  { symbol: "(v)", label: "void", tone: "void" },
  { symbol: "•", label: "archon", tone: "archon" },
  { symbol: "•", label: "claude", tone: "claude" },
  { symbol: "•", label: "custom", tone: "custom" },
];

export function buildKameaView(k: Kamea): KameaView {
  const sigilSet = new Set<string>();
  if (k.genesis) {
    for (const [r, c] of k.genesis.sigil) sigilSet.add(`${r},${c}`);
  }
  const field: KameaFieldView | null = k.cast
    ? {
        source: "cast",
        provenance: k.cast.provenance,
        samples: k.cast.samples,
        attractor: k.cast.attractor,
        void: k.cast.void,
        power: k.cast.power,
        magicLine: k.cast.magic_line,
        reading: k.cast.reading,
      }
    : k.genesis
      ? {
          source: "genesis",
          provenance: k.genesis.provenance,
          samples: k.genesis.samples,
          attractor: k.genesis.attractor,
          void: k.genesis.void,
          power: k.genesis.power,
          magicLine: k.genesis.magic_line,
          reading: null,
        }
      : null;

  const strokeMap = new Map<string, { agentKind: KameaAgentKind; kind: string; agentName: string }>();
  for (const s of k.strokes) {
    strokeMap.set(`${s.row},${s.col}`, { agentKind: kameaAgentKind(s.agent_kind), kind: s.kind, agentName: s.agent_name });
  }

  const cells: KameaCellView[][] = k.square.map((rowVals, r) =>
    rowVals.map((value, c) => {
      const key = `${r},${c}`;
      return {
        row: r,
        col: c,
        value,
        inSigil: sigilSet.has(key),
        isAttractor: field !== null && field.attractor.row === r && field.attractor.col === c,
        isVoid: field !== null && field.void.row === r && field.void.col === c,
        stroke: strokeMap.get(key) ?? null,
      };
    }),
  );

  const parts = [`${k.planet} ${k.order}×${k.order}`, `magic ${k.magic}`];
  if (k.transform) parts.push(k.transform.name);
  if (field) parts.push(`${field.source} (${field.provenance})`);

  return {
    archon: k.archon,
    name: k.name,
    planet: k.planet,
    order: k.order,
    magic: k.magic,
    transform: k.transform?.name ?? null,
    header: parts.join(" · "),
    hasGenesis: k.genesis !== null,
    cells,
    field,
    rowBars: buildBars(k.balance.rows, k.order),
    colBars: buildBars(k.balance.cols, k.order),
    harmony: k.balance.harmony,
    harmonyPct: `${Math.round(k.balance.harmony * 100)}%`,
    harmonyWord: k.balance.word,
    legend: KAMEA_LEGEND,
  };
}
