import { describe, expect, test } from "bun:test";
import { resolve } from "node:path";
import { buildKameaView, buildView } from "./view";
import { T0, approvalState, approvedState, mergeRequest, aeonState, emptyState, phoneState, reviewState, sketchState } from "../dev/fixtures";
import type { Ask, Kamea, StateView } from "./api/types";
import { parseKamea } from "./api/validate";

describe("buildView", () => {
  test("the sketch", () => {
    const v = buildView(sketchState(), T0, null, 0);
    expect(v.summary).toBe("3 archons · 4 familiars · 1 ask");
    expect(v.asks).toHaveLength(1);
    expect(v.asks[0]).toMatchObject({ tag: "question", age: "2m", archonName: "Sabaoth", keys: "[enter] jump  [a]nswer" });
    expect(v.rows.map((r) => r.key)).toEqual(["a:sabaoth", "f:sabaoth/fix-auth", "f:sabaoth/tests", "a:iao", "f:iao/schema", "f:iao/docs", "a:horaios", "f:horaios/paid"]);
    const tests = v.rows.find((r) => r.key === "f:sabaoth/tests")!;
    expect(tests).toMatchObject({ engine: "claude", tail: "", unread: 1, name: "tests", branch: "last" });
    expect(v.rows[1]).toMatchObject({ engine: "claude", tail: "", branch: "mid" });
    expect(v.rows[0]).toMatchObject({ engine: "claude", branch: null, tail: "2 fam", tone: "asking" });
    expect(v.asks[0]!.engine).toBe("claude");
    expect(v.detail).toMatchObject({ engine: "claude", finished: 0 });
    expect(v.rows[6]!.tail).toBe("");
    expect(v.detail!.name).toBe("Sabaoth");
    expect(v.detail!.familiars[0]!.progress).toBe("editing the session middleware");
    expect(v.detail!.codex.map((c) => c.time)).toEqual(["12:04", "12:03", "12:01", "11:52"]);
  });

  test("finished Familiars fold", () => {
    const s = sketchState();
    const a = s.archons[0]!;
    const f = a.familiars[0]!;
    a.familiars = [f, { ...f, id: "sabaoth/d", name: "d", state: "done" }, { ...f, id: "sabaoth/e", name: "e", state: "failed" }];
    const v = buildView(s, T0, null, 0);
    expect(v.rows.slice(0, 3).map((r) => r.key)).toEqual(["a:sabaoth", "f:sabaoth/fix-auth", "x:sabaoth"]);
    expect(v.rows[2]!.name).toBe("2 finished");
    expect(v.rows[1]!.branch).toBe("mid");
    expect(v.rows[2]).toMatchObject({ engine: null, branch: "last" });
    expect(v.detail!.finished).toBe(2);
    expect(v.rows[0]!.tail).toBe("1 fam");
    expect(v.detail!.familiars.map((x) => x.name)).toEqual(["fix-auth"]);
  });

  test("engines come from kind", () => {
    const v = buildView(phoneState(), T0, null, 0);
    const row = (key: string) => v.rows.find((r) => r.key === key)!;
    expect(row("a:ailoaios").engine).toBe("claude");
    expect(row("f:ailoaios/schema-migration").engine).toBe("claude");
    expect(row("f:ailoaios/audit-pii").engine).toBe("claude");
    expect(row("a:horaios").engine).toBe("claude");
    expect(v.asks[0]!.engine).toBe("claude");

    const s = sketchState();
    delete s.archons[0]!.kind;
    s.asks = [{ ...s.asks[0]!, archon: "ghost" }];
    const w = buildView(s, T0, null, 0);
    expect(w.rows[0]!.engine).toBe("claude");
    expect(w.asks[0]!.engine).toBe("claude");
  });

  test("a Familiar in review is live and has its own tone", () => {
    const s = emptyState();
    const base = sketchState().archons[0]!;
    s.archons = [{ ...base, familiars: [{ ...base.familiars[0]!, id: "sabaoth/r", name: "r", state: "in_review" }] }];
    const v = buildView(s, T0, null, 0);
    expect(v.counts.familiars).toBe(1);
    expect(v.rows[0]!.tail).toBe("1 fam");
    expect(v.rows[1]).toMatchObject({ state: "in_review", tone: "review" });
  });

  test("idle Archons are named under the asks", () => {
    const s = sketchState();
    s.archons[1]!.state = "idle";
    expect(buildView(s, T0, null, 0).idle).toEqual(["Iao"]);
  });

  test("asks keep server order, each kind gets tag and keys", () => {
    const s = sketchState();
    const base = s.asks[0]!;
    const mk = (seq: number, kind: string, agent: string): Ask => ({ ...base, seq, kind, agent });
    s.asks = [mk(1, "question", "sabaoth"), mk(2, "prompt", "sabaoth/fix-auth"), mk(3, "prompt", "sabaoth"), mk(4, "alert", "sabaoth"), mk(5, "stuck", "sabaoth/fix-auth")];
    const v = buildView(s, T0, null, 0);
    expect(v.asks.map((a) => a.seq)).toEqual([1, 2, 3, 4, 5]);
    expect(v.asks.map((a) => a.tag)).toEqual(["question", "stuck", "stuck", "alert", "alert"]);
    expect(v.asks.map((a) => a.keys)).toEqual([
      "[enter] jump  [a]nswer", "[enter] jump  [p]ause  [d]ismiss", "[enter] jump  [d]ismiss", "[enter] jump  [d]ismiss", "[enter] jump  [d]ismiss",
    ]);
    expect(v.summary).toBe("3 archons · 4 familiars · 5 asks");
  });

  test("the API tally and the API Familiars", () => {
    const v = buildView(sketchState(), T0, null, 0);
    expect(v.api).toBe("API Nov $12.40/$100");
    expect(v.apiOver).toBe(false);
    expect(v.rows.find((r) => r.key === "f:horaios/paid")).toMatchObject({ api: true, tail: "$1.23" });
    expect(v.rows.find((r) => r.key === "f:iao/schema")).toMatchObject({ api: false, tail: "" });
    expect(v.rows.find((r) => r.key === "a:horaios")).toMatchObject({ api: false });
    expect(buildView(sketchState(), T0, "iao", 0).detail!.familiars.every((f) => !f.api)).toBe(true);
    const d = buildView(sketchState(), T0, "horaios", 0).detail!;
    expect(d.familiars.map((f) => [f.name, f.api])).toEqual([["paid", true]]);
  });

  test("a used-up budget turns the tally over", () => {
    const s = sketchState();
    s.api = { ...s.api!, spent_usd: 100.4 };
    const v = buildView(s, T0, null, 0);
    expect(v.api).toBe("API Nov $100.40/$100");
    expect(v.apiOver).toBe(true);
    s.api = { ...s.api!, spent_usd: 100 };
    expect(buildView(s, T0, null, 0).apiOver).toBe(true);
  });

  test("amounts: two places, a whole-dollar budget bare, a cost not yet known is $0.00", () => {
    const s = sketchState();
    s.api = { ...s.api!, spent_usd: 0, budget_usd: 50.5 };
    delete s.archons[2]!.familiars[0]!.api_cost_usd;
    const v = buildView(s, T0, null, 0);
    expect(v.api).toBe("API Nov $0.00/$50.50");
    expect(v.rows.find((r) => r.key === "f:horaios/paid")!.tail).toBe("$0.00");
  });

  test("the month's three letters come from month, falling back to month_name", () => {
    const s = sketchState();
    s.api = { ...s.api!, month: "2027-01", month_name: "January" };
    expect(buildView(s, T0, null, 0).api).toBe("API Jan $12.40/$100");
    s.api = { ...s.api!, month: "bad", month_name: "December" };
    expect(buildView(s, T0, null, 0).api).toBe("API Dec $12.40/$100");
  });

  test("without the module, no tally", () => {
    const s = sketchState();
    delete s.api;
    const v = buildView(s, T0, null, 0);
    expect(v.api).toBeNull();
    expect(v.apiOver).toBe(false);
  });

  test("selection falls back", () => {
    const s = sketchState();
    expect(buildView(s, T0, "iao", 0).detail!.name).toBe("Iao");
    expect(buildView(s, T0, "gone", 0).detail!.name).toBe("Sabaoth");
    const e: StateView = emptyState();
    const v = buildView(e, T0, null, 0);
    expect(v.detail).toBeNull();
    expect(v.summary).toBe("0 archons · 0 familiars · 0 asks");
  });

  test("custom harness Archon and Familiar get glyph mark and harness tail", () => {
    const s = emptyState();
    const base = sketchState().archons[0]!;
    s.archons = [
      {
        ...base,
        id: "cop", name: "CopilotArchon", kind: "custom", harness: "copilot", glyph: null,
        familiars: [
          { ...base.familiars[0]!, id: "cop/bot", name: "bot", kind: "custom", harness: "mybot", glyph: "⚡" },
        ],
      },
      {
        ...base,
        id: "solo", name: "SoloCustom", kind: "custom", harness: "codex", glyph: "◎",
        familiars: [],
      },
    ];
    const v = buildView(s, T0, "cop", 0);
    expect(v.rows[0]).toMatchObject({ name: "CopilotArchon", mark: "◈", harness: "copilot", tail: "copilot · 1 fam" });
    expect(v.rows[1]).toMatchObject({ name: "bot", mark: "⚡", harness: "mybot", tail: "mybot" });
    expect(v.rows[2]).toMatchObject({ name: "SoloCustom", mark: "◎", harness: "codex", tail: "codex" });
    expect(v.detail).toMatchObject({ name: "CopilotArchon", mark: "◈", harness: "copilot" });
    expect(v.detail!.familiars[0]).toMatchObject({ name: "bot", mark: "⚡", harness: "mybot" });
  });
});

const CONTRACT_K_PATH = resolve(import.meta.dir, "../../pleroma/test/fixtures/kamea/contract-k.json");

async function fixtureKamea(): Promise<Kamea> {
  return parseKamea(await Bun.file(CONTRACT_K_PATH).json());
}

describe("buildKameaView", () => {
  test("contract K fixture builds all three layers, balance bars, harmony and legend", async () => {
    const kv = buildKameaView(await fixtureKamea());
    expect(kv.hasGenesis).toBe(true);
    expect(kv.header).toBe("saturn 3×3 · magic 15 · r90 · cast (os_fallback)");
    expect(kv.cells).toHaveLength(3);
    expect(kv.cells.map((r) => r.map((c) => c.value))).toEqual([[8, 3, 4], [1, 5, 9], [6, 7, 2]]);
    // Layer 1: Genesis sigil
    expect(kv.cells.flat().every((c) => c.inSigil)).toBe(true);
    // Layer 2: Quantum field prefers cast over genesis
    expect(kv.field?.source).toBe("cast");
    expect(kv.field?.magicLine).toBe("row 2");
    expect(kv.field?.reading).toEqual({
      attractor: "Ship the smallest slice that proves the idea.",
      void: "Stop polishing what nobody reads.",
    });
    expect(kv.cells[1]![1]!.isAttractor).toBe(true);
    expect(kv.cells[1]![2]!.isAttractor).toBe(false);
    expect(kv.cells[2]![2]!.isVoid).toBe(true);
    expect(kv.cells[1]![0]!.isVoid).toBe(false);
    // Layer 3: Activity strokes, balance bars and harmony
    expect(kv.cells[0]![0]!.stroke).toBeNull();
    expect(kv.cells[0]![1]!.stroke).toMatchObject({ agentKind: "claude", kind: "note" });
    expect(kv.cells[0]![2]!.stroke).toMatchObject({ agentKind: "custom", kind: "result" });
    expect(kv.cells[1]![1]!.stroke).toMatchObject({ agentKind: "archon", kind: "oracle" });
    expect(kv.rowBars.map((b) => [b.weight, b.rowBar])).toEqual([[2, "████"], [0, "·"], [1, "██"]]);
    expect(kv.colBars.map((b) => [b.weight, b.colGlyph])).toEqual([[0, "·"], [0, "·"], [3, "█"]]);
    expect(kv.harmony).toBe(0.4);
    expect(kv.harmonyPct).toBe("40%");
    expect(kv.harmonyWord).toBe("harmonic");
    expect(kv.legend.map((l) => l.tone)).toEqual(["gold", "attractor", "void", "archon", "claude", "custom"]);
  });

  test("falls back to genesis field when cast is null, and marks only sigil cells", async () => {
    const base = await fixtureKamea();
    const k: Kamea = {
      ...base,
      cast: null,
      genesis: { ...base.genesis!, sigil: [[1, 2], [0, 0]] },
    };
    const kv = buildKameaView(k);
    expect(kv.header).toBe("saturn 3×3 · magic 15 · r90 · genesis (anu_qrng)");
    expect(kv.field?.source).toBe("genesis");
    expect(kv.field?.reading).toBeNull();
    expect(kv.cells[1]![2]!.isAttractor).toBe(true);
    expect(kv.cells[1]![0]!.isVoid).toBe(true);
    expect(kv.cells[1]![2]!.inSigil).toBe(true);
    expect(kv.cells[0]![0]!.inSigil).toBe(true);
    expect(kv.cells[0]![1]!.inSigil).toBe(false);
  });

  test("handles no genesis yet", async () => {
    const base = await fixtureKamea();
    const k: Kamea = {
      ...base,
      transform: null,
      genesis: null,
      cast: null,
      strokes: [],
      balance: { rows: [0, 0, 0], cols: [0, 0, 0], harmony: 0, word: "forming" },
    };
    const kv = buildKameaView(k);
    expect(kv.hasGenesis).toBe(false);
    expect(kv.transform).toBeNull();
    expect(kv.field).toBeNull();
    expect(kv.header).toBe("saturn 3×3 · magic 15");
    expect(kv.cells.flat().every((c) => !c.inSigil && !c.isAttractor && !c.isVoid && c.stroke === null)).toBe(true);
    expect(kv.rowBars.every((b) => b.rowBar === "·")).toBe(true);
    expect(kv.colBars.every((b) => b.colGlyph === "·")).toBe(true);
    expect(kv.harmonyWord).toBe("forming");
  });

  test("latest stroke wins on a cell and unknown agent_kind maps to other", async () => {
    const base = await fixtureKamea();
    const first = base.strokes[0]!;
    const k: Kamea = {
      ...base,
      strokes: [
        { ...first, row: 0, col: 0, agent_kind: "claude", agent_name: "old" },
        { ...first, row: 0, col: 0, agent_kind: "mystery", agent_name: "new" },
      ],
    };
    const kv = buildKameaView(k);
    expect(kv.cells[0]![0]!.stroke).toMatchObject({ agentKind: "other", agentName: "new" });
  });
});

test("Aeons get their own rows, and an Aeon's ask is his", () => {
  const v = buildView(aeonState(), T0, null, 0);
  expect(v.aeons).toHaveLength(1);
  expect(v.aeons[0]).toEqual({ key: "e:horos", id: "horos", name: "Horos", engine: "claude", state: "working", tone: "working", tail: "Verifier" });
  expect(v.rows.some((r) => r.archonId === "horos")).toBe(false);
  expect(v.asks.find((a) => a.seq === 41)).toMatchObject({ aeon: true, keys: "[enter] jump  [d]ismiss" });
  expect(v.asks.find((a) => a.seq === 40)!.aeon).toBe(false);
  expect(v.summary).toBe("3 archons · 4 familiars · 2 asks");
  expect(buildView(sketchState(), T0, null, 0).aeons).toEqual([]);
});

test("Horos's row shows his review and the queue; review rows show their phase", () => {
  const v = buildView(reviewState(), T0, null, 0);
  expect(v.aeons[0]!.tail).toBe("reviewing sabaoth/fix-auth · round 2 · 1 queued");
  expect(v.rows.find((r) => r.key === "f:sabaoth/fix-auth")!.tail).toBe("Horos reviewing");
  expect(v.rows.find((r) => r.key === "f:sabaoth/tests")!.tail).toBe("verifying");
  const idle = (q: number | undefined, reviewing: string | null = null) => {
    const s = aeonState();
    s.aeons = s.aeons!.map((e) => ({ ...e, reviewing, round: null, queued: q }));
    return buildView(s, T0, null, 0).aeons[0]!.tail;
  };
  expect(idle(2)).toBe("Verifier · 2 queued");
  expect(idle(0)).toBe("Verifier");
  expect(idle(undefined)).toBe("Verifier");
  expect(idle(0, "sabaoth/fix-auth")).toBe("reviewing sabaoth/fix-auth");
  const s = reviewState();
  s.aeons = [{ ...s.aeons![0]!, round: null, queued: 0 }];
  expect(buildView(s, T0, null, 0).aeons[0]!.tail).toBe("reviewing sabaoth/fix-auth");
});

test("a Familiar's tail is its review phase, and only a known phase", () => {
  const tailFor = (review: string | null | undefined) => {
    const s = sketchState();
    s.archons[0]!.familiars[0] = { ...s.archons[0]!.familiars[0]!, state: "in_review", review };
    return buildView(s, T0, null, 0).rows.find((r) => r.key === "f:sabaoth/fix-auth")!.tail;
  };
  expect(tailFor("verifying")).toBe("verifying");
  expect(tailFor("packing")).toBe("queued for Horos");
  expect(tailFor("queued")).toBe("queued for Horos");
  expect(tailFor("reviewing")).toBe("Horos reviewing");
  expect(tailFor("deciding")).toBe("awaiting verdict");
  expect(tailFor(null)).toBe("");
  expect(tailFor(undefined)).toBe("");
  expect(tailFor("\x1b[31mevil")).toBe("");
});

describe("approvals", () => {
  test("an approval ask has its own tag and keys", () => {
    const v = buildView(approvalState(), T0, null, 0);
    expect(v.asks[0]).toMatchObject({ seq: 60, tag: "approval", keys: "[a]pprove  [d]eny  [enter] jump", archonName: "Sabaoth" });
    expect(v.approved).toEqual([]);
  });
  test("waiting and queued merges make the APPROVED block", () => {
    const v = buildView(approvedState(), T0, null, 0);
    expect(v.approved.map((a) => [a.archonName, a.what, a.waitsOn])).toEqual([
      ["Sabaoth", "acme/widgets #12 merge", "waits on: ci, reviewed"],
      ["Iao", "acme/widgets #15 merge", "queued"],
    ]);
  });
  test("the PR number comes from the request, not its summary; its number is shown as the request", () => {
    const s = approvedState();
    s.requests = [mergeRequest({ seq: 8, status: "waiting", summary: "a summary with no reference", number: 12 }), mergeRequest({ seq: 9, status: "queued", summary: "squash acme/widgets#99 as me", number: null })];
    const v = buildView(s, T0, null, 0);
    expect(v.approved.map((a) => [a.seq, a.what])).toEqual([[8, "acme/widgets #12 merge"], [9, "acme/widgets merge"]]);
  });
  test("nothing approved, no block", () => {
    expect(buildView(sketchState(), T0, null, 0).approved).toEqual([]);
  });
});
