import { test, expect } from "bun:test";
import { resolve } from "node:path";
import { aeonState, reviewState } from "../../dev/fixtures";
import { ReplyError, parseStateView, parseFailure, parseServerInfo, parseJumpReply, parseCommandReply, parseKamea, parseHarnessesView } from "./validate";

const fam = (over: Record<string, unknown> = {}) => ({
  id: "f1", name: "Gad", kind: "claude", state: "working", state_since_ms: 5, unread: 0,
  rex_session: null, rex_window: "w1", extra: { deep: true }, ...over,
});
const view = () => ({
  ok: true, seq: 7, future: 1,
  archons: [{
    id: "a1", name: "Sabaoth", goal: null, state: "hibernating", state_since_ms: 10, unread: 2,
    rex_session: null, rex_window: null, extra: 1,
    familiars: [fam(), fam({ id: "f2", rex_session: "s1" })],
    codex: [{ seq: 1, ts: 2, agent: "f1", kind: "note", text: "hi", extra: 0 }],
  }],
  asks: [{ seq: 4, ts: 5, archon: "a1", archon_name: "Sabaoth", agent: "f1", agent_name: "Gad", kind: "question", text: "ok?", choices: ["yes", "no"], extra: 1 }],
});

test("parseStateView accepts the P2 shape", () => {
  const s = parseStateView(view());
  expect(s.seq).toBe(7);
  expect(s.archons[0]!.goal).toBeNull();
  expect(s.archons[0]!.state).toBe("hibernating");
  expect(s.archons[0]!.familiars[1]!.rex_session).toBe("s1");
  expect(s.archons[0]!.codex[0]!.text).toBe("hi");
  expect(s.asks[0]!.choices).toEqual(["yes", "no"]);
});

function pathOf(f: () => unknown): string {
  try { f(); } catch (e) { if (e instanceof ReplyError) return e.path; throw e; }
  throw new Error("did not throw");
}

test("parseStateView names the bad field", () => {
  const v = view();
  (v.archons[0]!.familiars[1] as any).state = 3;
  expect(pathOf(() => parseStateView(v))).toBe("archons[0].familiars[1].state");
  const m: any = view();
  delete m.asks;
  expect(pathOf(() => parseStateView(m))).toBe("asks");
  expect(pathOf(() => parseStateView("x"))).toBe("");
  const c: any = view();
  c.asks[0].choices = ["a", 1];
  expect(pathOf(() => parseStateView(c))).toBe("asks[0].choices[1]");
});

test("an older server's state has no tally and no billing fields", () => {
  const s = parseStateView(view());
  expect(s.api).toBeUndefined();
  expect("api" in s).toBe(false);
  const f = s.archons[0]!.familiars[0]!;
  expect(f.billing).toBeUndefined();
  expect(f.api_cost_usd).toBeUndefined();
  expect("billing" in f).toBe(false);
  expect("api_cost_usd" in f).toBe(false);
});

test("parseStateView reads the API module's fields", () => {
  const v: any = view();
  v.archons[0].familiars[0] = fam({ billing: "api", api_cost_usd: 1.23 });
  v.archons[0].familiars[1] = fam({ id: "f2", billing: "subscription", api_cost_usd: 0 });
  v.api = { month: "2026-11", month_name: "November", spent_usd: 12.4, budget_usd: 100, key: true, extra: 1 };
  const s = parseStateView(v);
  expect(s.api).toEqual({ month: "2026-11", month_name: "November", spent_usd: 12.4, budget_usd: 100, key: true });
  expect(s.archons[0]!.familiars[0]).toMatchObject({ billing: "api", api_cost_usd: 1.23 });
  expect(s.archons[0]!.familiars[1]).toMatchObject({ billing: "subscription", api_cost_usd: 0 });
});

test("a wrong type in the API fields names its path", () => {
  let v: any = view();
  v.archons[0].familiars[0].api_cost_usd = "x";
  expect(pathOf(() => parseStateView(v))).toBe("archons[0].familiars[0].api_cost_usd");
  v = view();
  v.archons[0].familiars[1].billing = 3;
  expect(pathOf(() => parseStateView(v))).toBe("archons[0].familiars[1].billing");
  const tally = { month: "2026-11", month_name: "November", spent_usd: 12.4, budget_usd: 100, key: true };
  v = view();
  v.api = { ...tally, budget_usd: "x" };
  expect(pathOf(() => parseStateView(v))).toBe("api.budget_usd");
  v.api = { ...tally, key: "yes" };
  expect(pathOf(() => parseStateView(v))).toBe("api.key");
  v.api = { ...tally, month: null };
  expect(pathOf(() => parseStateView(v))).toBe("api.month");
  v.api = 5;
  expect(pathOf(() => parseStateView(v))).toBe("api");
});

test("parseFailure keeps the server's code and message", () => {
  const f = parseFailure({ ok: false, code: "bad_state", message: "Sabaoth is sleeping; can't sleep it now." }, 409);
  expect(f).toEqual({ ok: false, code: "bad_state", message: "Sabaoth is sleeping; can't sleep it now.", status: 409 });
  const h = parseFailure("<html>", 500);
  expect(h.ok).toBe(false);
  expect(h.code).toBe("bad_reply");
  expect(h.status).toBe(500);
});

test("parseServerInfo needs port and admin_token", () => {
  const ok = { port: 4000, pid: 9, admin_token: "t", version: "0.0.0", started_ms: 1, more: 1 };
  expect(parseServerInfo(ok).port).toBe(4000);
  expect(pathOf(() => parseServerInfo({ ...ok, port: "x" }))).toBe("port");
  const { admin_token, ...rest } = ok;
  expect(pathOf(() => parseServerInfo(rest))).toBe("admin_token");
});

test("parseJumpReply and parseCommandReply", () => {
  expect(parseJumpReply({ ok: true, jumped: false, session: null, message: "m" })).toEqual({ jumped: false, session: null, message: "m" });
  expect(pathOf(() => parseJumpReply({ jumped: 1, session: null, message: "m" }))).toBe("jumped");
  const c = parseCommandReply({ ok: true, events: [{ a: 1 }], names: { x: "X" } });
  expect(c.names).toEqual({ x: "X" });
  expect(pathOf(() => parseCommandReply({ events: [], names: { x: 1 } }))).toBe("names.x");
});

const CONTRACT_K_PATH = resolve(import.meta.dir, "../../../pleroma/test/fixtures/kamea/contract-k.json");

test("parseKamea accepts the contract K fixture", async () => {
  const raw = await Bun.file(CONTRACT_K_PATH).json();
  const k = parseKamea(raw);
  expect(k.archon).toBe("ialdabaoth-2");
  expect(k.name).toBe("Ialdabaoth");
  expect(k.planet).toBe("saturn");
  expect(k.order).toBe(3);
  expect(k.magic).toBe(15);
  expect(k.square).toEqual([[8, 3, 4], [1, 5, 9], [6, 7, 2]]);
  expect(k.transform).toEqual({ id: 1, name: "r90" });
  expect(k.genesis?.attractor).toEqual({ row: 1, col: 2, value: 9, z: 2.31 });
  expect(k.genesis?.magic_line).toBeNull();
  expect(k.genesis?.sigil).toHaveLength(9);
  expect(k.cast?.mode).toBe("cast");
  expect(k.cast?.magic_line).toBe("row 2");
  expect(k.cast?.reading).toEqual({
    attractor: "Ship the smallest slice that proves the idea.",
    void: "Stop polishing what nobody reads.",
  });
  expect(k.strokes).toHaveLength(5);
  expect(k.strokes[3]).toMatchObject({ agent_kind: "custom", row: 0, col: 2, value: 4 });
  expect(k.balance).toEqual({ rows: [2, 0, 1], cols: [0, 0, 3], harmony: 0.4, word: "harmonic" });
});

test("parseKamea accepts null transform, genesis, cast and reading", async () => {
  const raw = await Bun.file(CONTRACT_K_PATH).json();
  const preGenesis = { ok: true, kamea: { ...raw.kamea, transform: null, genesis: null, cast: null, strokes: [], balance: { rows: [0, 0, 0], cols: [0, 0, 0], harmony: 0, word: "forming" } } };
  const k = parseKamea(preGenesis);
  expect(k.transform).toBeNull();
  expect(k.genesis).toBeNull();
  expect(k.cast).toBeNull();
  expect(k.strokes).toEqual([]);

  const noReading = { ok: true, kamea: { ...raw.kamea, cast: { ...raw.kamea.cast, reading: null } } };
  expect(parseKamea(noReading).cast?.reading).toBeNull();
});

test("parseKamea rejects broken shapes with exact field paths", async () => {
  const fresh = async () => structuredClone(await Bun.file(CONTRACT_K_PATH).json());

  expect(pathOf(() => parseKamea("bad"))).toBe("");
  expect(pathOf(() => parseKamea({ ok: true }))).toBe("kamea");

  let r: any = await fresh();
  r.kamea.order = 0;
  expect(pathOf(() => parseKamea(r))).toBe("kamea.order");

  r = await fresh();
  r.kamea.square = [[1, 2], [3, 4]];
  expect(pathOf(() => parseKamea(r))).toBe("kamea.square");

  r = await fresh();
  r.kamea.square[1] = [1, 5];
  expect(pathOf(() => parseKamea(r))).toBe("kamea.square[1]");

  r = await fresh();
  r.kamea.square[0][2] = "four";
  expect(pathOf(() => parseKamea(r))).toBe("kamea.square[0][2]");

  r = await fresh();
  r.kamea.transform = { id: "one", name: "r90" };
  expect(pathOf(() => parseKamea(r))).toBe("kamea.transform.id");

  r = await fresh();
  r.kamea.genesis.attractor.z = "high";
  expect(pathOf(() => parseKamea(r))).toBe("kamea.genesis.attractor.z");

  r = await fresh();
  r.kamea.genesis.sigil = [[1]];
  expect(pathOf(() => parseKamea(r))).toBe("kamea.genesis.sigil[0]");

  r = await fresh();
  r.kamea.cast.reading = { attractor: "ok", void: 9 };
  expect(pathOf(() => parseKamea(r))).toBe("kamea.cast.reading.void");

  r = await fresh();
  delete r.kamea.cast.mode;
  expect(pathOf(() => parseKamea(r))).toBe("kamea.cast.mode");

  r = await fresh();
  r.kamea.strokes[2].ordinal = null;
  expect(pathOf(() => parseKamea(r))).toBe("kamea.strokes[2].ordinal");

  r = await fresh();
  r.kamea.balance.rows = [1, "x", 0];
  expect(pathOf(() => parseKamea(r))).toBe("kamea.balance.rows[1]");

  r = await fresh();
  delete r.kamea.balance.word;
  expect(pathOf(() => parseKamea(r))).toBe("kamea.balance.word");
});

test("parseStateView accepts optional harness and glyph on Archon and Familiar", () => {
  const v = view();
  Object.assign(v.archons[0]!, { kind: "custom", harness: "copilot", glyph: "◈" });
  Object.assign(v.archons[0]!.familiars[0]!, { kind: "custom", harness: "mybot", glyph: "⚡" });
  Object.assign(v.archons[0]!.familiars[1]!, { harness: null, glyph: null });
  const parsed = parseStateView(v);
  expect(parsed.archons[0]!.harness).toBe("copilot");
  expect(parsed.archons[0]!.glyph).toBe("◈");
  expect(parsed.archons[0]!.familiars[0]!.harness).toBe("mybot");
  expect(parsed.archons[0]!.familiars[0]!.glyph).toBe("⚡");
  expect(parsed.archons[0]!.familiars[1]!.harness).toBeNull();
  expect(parsed.archons[0]!.familiars[1]!.glyph).toBeNull();

  const badArchon = view();
  (badArchon.archons[0] as any).glyph = 42;
  expect(pathOf(() => parseStateView(badArchon))).toBe("archons[0].glyph");

  const badFam = view();
  (badFam.archons[0]!.familiars[0] as any).harness = false;
  expect(pathOf(() => parseStateView(badFam))).toBe("archons[0].familiars[0].harness");
});

test("parseHarnessesView accepts contract shape and names bad fields", () => {
  const valid = {
    ok: true,
    default_agent: "claude",
    harnesses: [
      {
        name: "claude", builtin: true, preset: false, enabled: true, available: true,
        glyph: "", description: "Claude Code (native hooks & MCP)", command: ["claude"],
      },
      {
        name: "copilot", builtin: false, preset: true, enabled: false, available: true,
        glyph: "◈", description: "GitHub Copilot CLI", command: ["copilot", "-i", "{prompt}"],
      },
    ],
  };
  const h = parseHarnessesView(valid);
  expect(h.default_agent).toBe("claude");
  expect(h.harnesses).toHaveLength(2);
  expect(h.harnesses[1]!.command).toEqual(["copilot", "-i", "{prompt}"]);

  expect(pathOf(() => parseHarnessesView("bad"))).toBe("");
  expect(pathOf(() => parseHarnessesView({ ...valid, default_agent: 7 }))).toBe("default_agent");
  expect(pathOf(() => parseHarnessesView({ ...valid, harnesses: "nope" }))).toBe("harnesses");
  const badAvail = structuredClone(valid);
  (badAvail.harnesses[0] as any).available = "yes";
  expect(pathOf(() => parseHarnessesView(badAvail))).toBe("harnesses[0].available");
  const badCmd = structuredClone(valid);
  (badCmd.harnesses[1] as any).command = ["copilot", 123];
  expect(pathOf(() => parseHarnessesView(badCmd))).toBe("harnesses[1].command[1]");
});

test("parseStateView reads aeons, and an older server's reply has none", () => {
  const wire = JSON.parse(JSON.stringify(aeonState()));
  const s = parseStateView(wire);
  expect(s.aeons).toEqual(aeonState().aeons);
  expect(s.asks.find((a) => a.seq === 41)).toMatchObject({ archon: "horos", agent: "horos", kind: "prompt" });
  expect(parseStateView(view()).aeons).toEqual([]);
});

test("a bad aeon names its path", () => {
  const wire = JSON.parse(JSON.stringify(aeonState()));
  wire.aeons[0].state = 3;
  try {
    parseStateView(wire);
    throw new Error("did not throw");
  } catch (e) {
    expect(e).toBeInstanceOf(ReplyError);
    expect((e as ReplyError).path).toBe("aeons[0].state");
  }
});

test("reviewState round-trips, and aeonState (no review fields) still parses", () => {
  const rs = reviewState();
  const s = parseStateView(JSON.parse(JSON.stringify(rs)));
  expect(s.aeons).toEqual(rs.aeons);
  expect(s.archons[0]!.familiars.map((f) => f.review)).toEqual(["reviewing", "verifying"]);
  const plain = parseStateView(JSON.parse(JSON.stringify(aeonState())));
  expect(plain.aeons![0]!.reviewing).toBeUndefined();
  expect(plain.archons[0]!.familiars[0]!.review).toBeUndefined();
});

test("an idle Horos (null reviewing and round) and a Familiar with review null parse", () => {
  const wire = JSON.parse(JSON.stringify(aeonState()));
  Object.assign(wire.aeons[0], { reviewing: null, round: null, queued: 0 });
  wire.archons[0].familiars[0].review = null;
  const s = parseStateView(wire);
  expect(s.aeons![0]).toMatchObject({ reviewing: null, round: null, queued: 0 });
  expect(s.archons[0]!.familiars[0]!.review).toBeNull();
});

test("a bad review field names its path", () => {
  const path = (mutate: (w: any) => void) => {
    const wire = JSON.parse(JSON.stringify(reviewState()));
    mutate(wire);
    try { parseStateView(wire); } catch (e) { return (e as ReplyError).path; }
    return "no throw";
  };
  expect(path((w) => { w.aeons[0].queued = "x"; })).toBe("aeons[0].queued");
  expect(path((w) => { w.aeons[0].round = "x"; })).toBe("aeons[0].round");
  expect(path((w) => { w.aeons[0].reviewing = 3; })).toBe("aeons[0].reviewing");
  expect(path((w) => { w.archons[0].familiars[0].review = 3; })).toBe("archons[0].familiars[0].review");
});

test("requests and an ask's request parse; absent they stay absent", () => {
  const base = { seq: 1, archons: [], asks: [] };
  expect("requests" in parseStateView(base)).toBe(false);
  const ask = { seq: 5, ts: 1, archon: "a", archon_name: "A", agent: "a", agent_name: "A", kind: "approval", text: "t", choices: [] };
  const req = { seq: 7, archon: "a", archon_name: "A", kind: "merge", repo: "acme/widgets", summary: "s", display: "d", status: "pending", head: null, conditions: ["ci"], ask: 5, detail: null, login: null, note: "ship it", number: 12 };
  const s = parseStateView({ ...base, asks: [{ ...ask, request: 7 }, ask], requests: [req] });
  expect(s.asks[0]!.request).toBe(7);
  expect("request" in s.asks[1]!).toBe(false);
  expect(s.requests).toEqual([req]);
  // An older server sends neither note nor number.
  const { note: _n, number: _u, ...old } = req;
  expect(parseStateView({ ...base, asks: [], requests: [old] }).requests).toEqual([{ ...old, note: null, number: null }]);
  expect(() => parseStateView({ ...base, requests: [{ ...req, conditions: [1] }] })).toThrow();
});
