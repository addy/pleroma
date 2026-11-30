import { test, expect } from "bun:test";
import { demoScenario } from "./scenario";

const START = Date.UTC(2026, 10, 27, 12, 0, 0);

test("the ask appears at +5 s and an answer closes it", () => {
  const sc = demoScenario(START);
  const seq0 = sc.state().seq;
  expect(sc.state().asks.length).toBe(0);
  expect(sc.tick(START + 4_999)).toBe(false);
  expect(sc.tick(START + 5_000)).toBe(true);
  const s1 = sc.state();
  expect(s1.seq).toBeGreaterThan(seq0);
  expect(s1.asks.length).toBe(1);
  expect(s1.asks[0]).toMatchObject({ kind: "question", archon: "sabaoth", text: "Which auth provider: Clerk or Auth.js?" });
  expect(s1.archons.find((a) => a.id === "sabaoth")!.state).toBe("asking");

  const seq1 = s1.seq;
  expect(sc.command({ answer: { ask: s1.asks[0]!.seq, text: "Clerk" } })).toEqual({ ok: true, events: [], names: {} });
  const s2 = sc.state();
  expect(s2.seq).toBeGreaterThan(seq1);
  expect(s2.asks.length).toBe(0);
  expect(s2.archons.find((a) => a.id === "sabaoth")!.state).toBe("working");
});

test("a stuck prompt at +20 s, and the obvious commands", () => {
  const sc = demoScenario(START);
  sc.tick(START + 5_000);
  sc.tick(START + 20_000);
  const s = sc.state();
  expect(s.asks.map((a) => a.kind)).toEqual(["question", "prompt"]);
  expect(s.asks[1]).toMatchObject({ archon: "iao", agent: "iao/schema", text: "schema (Iao) is stuck at a permission prompt" });

  let seq = sc.state().seq;
  const step = (cmd: unknown) => {
    expect(sc.command(cmd)).toEqual({ ok: true, events: [], names: {} });
    expect(sc.state().seq).toBeGreaterThan(seq);
    seq = sc.state().seq;
  };
  step({ dismiss: { ask: s.asks[1]!.seq } });
  step({ pause: { familiar: "iao/docs" } });
  expect(sc.state().archons.find((a) => a.id === "iao")!.familiars.find((f) => f.id === "iao/docs")!.state).toBe("paused");
  step({ resume: { familiar: "iao/docs" } });
  step({ sleep: { archon: "iao" } });
  expect(sc.state().archons.find((a) => a.id === "iao")!.state).toBe("sleeping");
  step({ wake: { archon: "iao" } });
  expect(sc.state().archons.find((a) => a.id === "iao")!.state).toBe("working");
  step({ retire: { archon: "horaios" } });
  expect(sc.state().archons.some((a) => a.id === "horaios")).toBe(false);
  step({ summon: { goal: "fix the build", cwd: "C:\\work" } });
  const added = sc.state().archons.at(-1)!;
  expect(added).toMatchObject({ name: "Ialdabaoth", goal: "fix the build", state: "working" });
  step({ sleep: {} });
  expect(sc.state().archons.every((a) => a.state === "sleeping")).toBe(true);
});

test("an unknown agent is refused like the server would", () => {
  const sc = demoScenario(START);
  expect(sc.command({ wake: { archon: "nobody" } })).toEqual({ status: 404, body: { ok: false, code: "no_such_agent", message: "No Archon named nobody." } });
});

test("Familiars change state every 15 s", () => {
  const sc = demoScenario(START);
  const before = JSON.stringify(sc.state().archons.map((a) => a.familiars.map((f) => f.state)));
  expect(sc.tick(START + 15_000)).toBe(true);
  expect(JSON.stringify(sc.state().archons.map((a) => a.familiars.map((f) => f.state)))).not.toBe(before);
});
