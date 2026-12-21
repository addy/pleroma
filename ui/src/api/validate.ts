import type {
  Aeon, ApiTally, Archon, Ask, CodexEntry, CommandReply, Failure, Familiar, HarnessesView, HarnessInfo, JumpReply,
  Kamea, KameaBalance, KameaCast, KameaGenesis, KameaPole, KameaReading, KameaStroke, KameaTransform,
  Request, ServerInfo, StateView,
} from "./types";

/** A reply that doesn't match the contract. path names the field, e.g. "archons[0].familiars[1].state" ("" for the whole body). */
export class ReplyError extends Error {
  constructor(readonly path: string, message: string) {
    super(path ? `${path}: ${message}` : message);
    this.name = "ReplyError";
  }
}

type Obj = Record<string, unknown>;

const at = (path: string, key: string) => (path ? `${path}.${key}` : key);

function obj(x: unknown, path: string): Obj {
  if (typeof x !== "object" || x === null || Array.isArray(x)) throw new ReplyError(path, "expected an object");
  return x as Obj;
}
function str(o: Obj, key: string, path: string): string {
  if (typeof o[key] !== "string") throw new ReplyError(at(path, key), "expected a string");
  return o[key] as string;
}
function num(o: Obj, key: string, path: string): number {
  const v = o[key];
  if (typeof v !== "number" || !Number.isFinite(v)) throw new ReplyError(at(path, key), "expected a number");
  return v;
}
function numOrNull(o: Obj, key: string, path: string): number | null {
  const v = o[key];
  if (v === null) return null;
  if (typeof v !== "number" || !Number.isFinite(v)) throw new ReplyError(at(path, key), "expected a number or null");
  return v;
}
function bool(o: Obj, key: string, path: string): boolean {
  if (typeof o[key] !== "boolean") throw new ReplyError(at(path, key), "expected true or false");
  return o[key] as boolean;
}
function strOrNull(o: Obj, key: string, path: string): string | null {
  const v = o[key];
  if (v === null) return null;
  if (typeof v !== "string") throw new ReplyError(at(path, key), "expected a string or null");
  return v;
}
function arr<T>(o: Obj, key: string, path: string, each: (x: unknown, p: string) => T): T[] {
  const v = o[key];
  const p = at(path, key);
  if (!Array.isArray(v)) throw new ReplyError(p, "expected a list");
  return v.map((x, i) => each(x, `${p}[${i}]`));
}

function familiar(x: unknown, p: string): Familiar {
  const o = obj(x, p);
  const harness = o["harness"] === undefined ? undefined : strOrNull(o, "harness", p);
  const glyph = o["glyph"] === undefined ? undefined : strOrNull(o, "glyph", p);
  return {
    ...(o["review"] === undefined ? {} : { review: strOrNull(o, "review", p) }),
    id: str(o, "id", p), name: str(o, "name", p), kind: str(o, "kind", p),
    ...(harness !== undefined ? { harness } : {}),
    ...(glyph !== undefined ? { glyph } : {}),
    state: str(o, "state", p), state_since_ms: num(o, "state_since_ms", p), unread: num(o, "unread", p),
    rex_session: strOrNull(o, "rex_session", p), rex_window: strOrNull(o, "rex_window", p),
    // The API billing module's fields: absent from an older server or with the module off.
    ...(o["billing"] === undefined ? {} : { billing: str(o, "billing", p) }),
    ...(o["api_cost_usd"] === undefined ? {} : { api_cost_usd: num(o, "api_cost_usd", p) }),
  };
}
function apiTally(x: unknown, p: string): ApiTally {
  const o = obj(x, p);
  return {
    month: str(o, "month", p), month_name: str(o, "month_name", p),
    spent_usd: num(o, "spent_usd", p), budget_usd: num(o, "budget_usd", p), key: bool(o, "key", p),
  };
}
function codexEntry(x: unknown, p: string): CodexEntry {
  const o = obj(x, p);
  return { seq: num(o, "seq", p), ts: num(o, "ts", p), agent: str(o, "agent", p), kind: str(o, "kind", p), text: str(o, "text", p) };
}
function archon(x: unknown, p: string): Archon {
  const o = obj(x, p);
  const kind = o["kind"] === undefined ? "claude" : str(o, "kind", p);
  const harness = o["harness"] === undefined ? undefined : strOrNull(o, "harness", p);
  const glyph = o["glyph"] === undefined ? undefined : strOrNull(o, "glyph", p);
  return {
    id: str(o, "id", p), name: str(o, "name", p), kind,
    ...(harness !== undefined ? { harness } : {}),
    ...(glyph !== undefined ? { glyph } : {}),
    goal: strOrNull(o, "goal", p), state: str(o, "state", p),
    state_since_ms: num(o, "state_since_ms", p), unread: num(o, "unread", p),
    rex_session: strOrNull(o, "rex_session", p), rex_window: strOrNull(o, "rex_window", p),
    familiars: arr(o, "familiars", p, familiar), codex: arr(o, "codex", p, codexEntry),
  };
}
function aeon(x: unknown, p: string): Aeon {
  const o = obj(x, p);
  const harness = o["harness"] === undefined ? undefined : strOrNull(o, "harness", p);
  const glyph = o["glyph"] === undefined ? undefined : strOrNull(o, "glyph", p);
  return {
    ...(o["reviewing"] === undefined ? {} : { reviewing: strOrNull(o, "reviewing", p) }),
    ...(o["round"] === undefined ? {} : { round: numOrNull(o, "round", p) }),
    ...(o["queued"] === undefined ? {} : { queued: num(o, "queued", p) }),
    ...(harness !== undefined ? { harness } : {}),
    ...(glyph !== undefined ? { glyph } : {}),
    id: str(o, "id", p), name: str(o, "name", p), job: str(o, "job", p), kind: str(o, "kind", p), state: str(o, "state", p),
    state_since_ms: num(o, "state_since_ms", p), rex_session: strOrNull(o, "rex_session", p), rex_window: strOrNull(o, "rex_window", p),
  };
}
function request(x: unknown, p: string): Request {
  const o = obj(x, p);
  return {
    seq: num(o, "seq", p), archon: str(o, "archon", p), archon_name: str(o, "archon_name", p), kind: str(o, "kind", p),
    repo: str(o, "repo", p), summary: str(o, "summary", p), display: str(o, "display", p), status: str(o, "status", p),
    head: strOrNull(o, "head", p),
    conditions: arr(o, "conditions", p, (c, cp) => {
      if (typeof c !== "string") throw new ReplyError(cp, "expected a string");
      return c;
    }),
    ask: numOrNull(o, "ask", p), detail: strOrNull(o, "detail", p), login: strOrNull(o, "login", p),
    // Absent from an older server.
    note: o["note"] === undefined ? null : strOrNull(o, "note", p), number: o["number"] === undefined ? null : numOrNull(o, "number", p),
  };
}
function ask(x: unknown, p: string): Ask {
  const o = obj(x, p);
  return {
    // An approval ask names its request; every other ask has none.
    ...(o["request"] === undefined || o["request"] === null ? {} : { request: num(o, "request", p) }),
    seq: num(o, "seq", p), ts: num(o, "ts", p), archon: str(o, "archon", p), archon_name: str(o, "archon_name", p),
    agent: str(o, "agent", p), agent_name: str(o, "agent_name", p), kind: str(o, "kind", p), text: str(o, "text", p),
    choices: arr(o, "choices", p, (c, cp) => {
      if (typeof c !== "string") throw new ReplyError(cp, "expected a string");
      return c;
    }),
  };
}

function abraxasStatus(x: unknown, p: string) {
  const o = obj(x, p);
  return { enabled: bool(o, "enabled", p), unread: num(o, "unread", p) };
}

export function parseStateView(x: unknown): StateView {
  const o = obj(x, "");
  return {
    seq: num(o, "seq", ""), archons: arr(o, "archons", "", archon), asks: arr(o, "asks", "", ask),
    aeons: o["aeons"] === undefined ? [] : arr(o, "aeons", "", aeon),
    ...(o["api"] === undefined ? {} : { api: apiTally(o["api"], "api") }),
    ...(o["abraxas"] === undefined ? {} : { abraxas: abraxasStatus(o["abraxas"], "abraxas") }),
    ...(o["requests"] === undefined ? {} : { requests: arr(o, "requests", "", request) }),
  };
}

export function parseJumpReply(x: unknown): JumpReply {
  const o = obj(x, "");
  return { jumped: bool(o, "jumped", ""), session: strOrNull(o, "session", ""), message: str(o, "message", "") };
}

export function parseCommandReply(x: unknown): CommandReply {
  const o = obj(x, "");
  const events = o["events"];
  if (!Array.isArray(events)) throw new ReplyError("events", "expected a list");
  const n = obj(o["names"], "names");
  const names: Record<string, string> = {};
  for (const k of Object.keys(n)) names[k] = str(n, k, "names");
  return { events, names };
}

function harnessInfo(x: unknown, p: string): HarnessInfo {
  const o = obj(x, p);
  const default_model = o["default_model"] === undefined ? undefined : strOrNull(o, "default_model", p);
  const default_effort = o["default_effort"] === undefined ? undefined : strOrNull(o, "default_effort", p);
  return {
    name: str(o, "name", p),
    builtin: bool(o, "builtin", p),
    preset: bool(o, "preset", p),
    enabled: bool(o, "enabled", p),
    available: bool(o, "available", p),
    glyph: str(o, "glyph", p),
    description: str(o, "description", p),
    command: arr(o, "command", p, (c, cp) => {
      if (typeof c !== "string") throw new ReplyError(cp, "expected a string");
      return c;
    }),
    ...(default_model !== undefined ? { default_model } : {}),
    ...(default_effort !== undefined ? { default_effort } : {}),
  };
}

export function parseHarnessesView(x: unknown): HarnessesView {
  const o = obj(x, "");
  return {
    default_agent: str(o, "default_agent", ""),
    ...(o["default_familiar"] === undefined ? {} : { default_familiar: str(o, "default_familiar", "") }),
    ...(o["default_aeon"] === undefined ? {} : { default_aeon: str(o, "default_aeon", "") }),
    harnesses: arr(o, "harnesses", "", harnessInfo),
  };
}

export function parseFailure(x: unknown, status: number): Failure {
  if (typeof x === "object" && x !== null && !Array.isArray(x)) {
    const o = x as Obj;
    if (o["ok"] === false && typeof o["code"] === "string" && typeof o["message"] === "string") {
      return { ok: false, code: o["code"], message: o["message"], status };
    }
  }
  return { ok: false, code: "bad_reply", message: `The server sent something unexpected (status ${status}).`, status };
}

export function parseServerInfo(x: unknown): ServerInfo {
  const o = obj(x, "");
  return {
    port: num(o, "port", ""), pid: num(o, "pid", ""), admin_token: str(o, "admin_token", ""),
    version: str(o, "version", ""), started_ms: num(o, "started_ms", ""),
  };
}

function finiteNum(x: unknown, p: string): number {
  if (typeof x !== "number" || !Number.isFinite(x)) throw new ReplyError(p, "expected a number");
  return x;
}

function kameaPole(x: unknown, p: string): KameaPole {
  const o = obj(x, p);
  return { row: num(o, "row", p), col: num(o, "col", p), value: num(o, "value", p), z: num(o, "z", p) };
}

function kameaSigilPair(x: unknown, p: string): [number, number] {
  if (!Array.isArray(x) || x.length !== 2) throw new ReplyError(p, "expected a [row, col] pair");
  return [finiteNum(x[0], `${p}[0]`), finiteNum(x[1], `${p}[1]`)];
}

function kameaTransform(x: unknown, p: string): KameaTransform | null {
  if (x === null) return null;
  const o = obj(x, p);
  return { id: num(o, "id", p), name: str(o, "name", p) };
}

function kameaGenesis(x: unknown, p: string): KameaGenesis {
  const o = obj(x, p);
  return {
    seq: num(o, "seq", p), provenance: str(o, "provenance", p), samples: num(o, "samples", p),
    attractor: kameaPole(o["attractor"], at(p, "attractor")), void: kameaPole(o["void"], at(p, "void")),
    power: num(o, "power", p), magic_line: strOrNull(o, "magic_line", p),
    sigil: arr(o, "sigil", p, kameaSigilPair),
  };
}

function kameaReading(x: unknown, p: string): KameaReading | null {
  if (x === null) return null;
  const o = obj(x, p);
  return { attractor: str(o, "attractor", p), void: str(o, "void", p) };
}

function kameaCast(x: unknown, p: string): KameaCast | null {
  if (x === null) return null;
  const o = obj(x, p);
  return {
    ...kameaGenesis(o, p),
    mode: str(o, "mode", p),
    reading: kameaReading(o["reading"], at(p, "reading")),
  };
}

function kameaStroke(x: unknown, p: string): KameaStroke {
  const o = obj(x, p);
  return {
    seq: num(o, "seq", p), ts: num(o, "ts", p), ordinal: num(o, "ordinal", p), kind: str(o, "kind", p),
    agent: str(o, "agent", p), agent_name: str(o, "agent_name", p), agent_kind: str(o, "agent_kind", p),
    row: num(o, "row", p), col: num(o, "col", p), value: num(o, "value", p),
  };
}

function kameaBalance(x: unknown, p: string): KameaBalance {
  const o = obj(x, p);
  return {
    rows: arr(o, "rows", p, finiteNum),
    cols: arr(o, "cols", p, finiteNum),
    harmony: num(o, "harmony", p),
    word: str(o, "word", p),
  };
}

export function parseKamea(x: unknown): Kamea {
  const root = obj(x, "");
  const p = "kamea";
  const o = obj(root["kamea"], p);
  const archon = str(o, "archon", p);
  const name = str(o, "name", p);
  const planet = str(o, "planet", p);
  const order = num(o, "order", p);
  if (!Number.isInteger(order) || order < 1) throw new ReplyError(at(p, "order"), "expected a positive integer");
  const magic = num(o, "magic", p);
  const squareRaw = o["square"];
  if (!Array.isArray(squareRaw) || squareRaw.length !== order) throw new ReplyError(at(p, "square"), `expected ${order} rows`);
  const square = squareRaw.map((row, r) => {
    const rp = `${at(p, "square")}[${r}]`;
    if (!Array.isArray(row) || row.length !== order) throw new ReplyError(rp, `expected a list of ${order} numbers`);
    return row.map((v, c) => finiteNum(v, `${rp}[${c}]`));
  });
  const g = o["genesis"];
  return {
    archon, name, planet, order, magic, square,
    transform: kameaTransform(o["transform"], at(p, "transform")),
    genesis: g === null ? null : kameaGenesis(g, at(p, "genesis")),
    cast: kameaCast(o["cast"], at(p, "cast")),
    strokes: arr(o, "strokes", p, kameaStroke),
    balance: kameaBalance(o["balance"], at(p, "balance")),
  };
}
