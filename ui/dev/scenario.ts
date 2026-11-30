/** A small model behind the fake server, for the demo (Task 11). It is a demo, not core. */
import type { Archon, StateView } from "../src/api/types";
import { sketchState } from "./fixtures";

export interface Scenario { state(): StateView; command(cmd: unknown): unknown; tick(nowMs: number): boolean }

const POOL = ["Ialdabaoth", "Iao", "Sabaoth", "Adonaios", "Astaphaios", "Ailoaios", "Horaios"];
const OK = { ok: true, events: [], names: {} };
const CYCLE_MS = 15_000;
const CYCLE = ["working", "waiting"];

export function demoScenario(startMs: number): Scenario {
  const s = sketchState(startMs);
  s.asks = [];
  let asked = false;
  let stuck = false;
  let lastCycle = startMs;
  let nextAsk = 100;
  const bump = () => { s.seq += 1; };
  const archon = (id: string) => s.archons.find((a) => a.id === id);
  const familiar = (id: string) => s.archons.flatMap((a) => a.familiars).find((f) => f.id === id);
  const set = (x: { state: string; state_since_ms: number } | undefined, state: string) => {
    if (!x) return;
    x.state = state;
    x.state_since_ms = Date.now();
  };
  const refuse = (message: string) => ({ status: 404, body: { ok: false, code: "no_such_agent", message } });

  function tick(now: number): boolean {
    let changed = false;
    if (!asked && now - startMs >= 5_000) {
      asked = true;
      s.asks.push({ seq: nextAsk++, ts: now, archon: "sabaoth", archon_name: "Sabaoth", agent: "sabaoth", agent_name: "Sabaoth",
        kind: "question", text: "Which auth provider: Clerk or Auth.js?", choices: ["Clerk", "Auth.js"] });
      const a = archon("sabaoth");
      if (a) { a.state = "asking"; a.state_since_ms = now; }
      changed = true;
    }
    if (!stuck && now - startMs >= 20_000) {
      stuck = true;
      s.asks.push({ seq: nextAsk++, ts: now, archon: "iao", archon_name: "Iao", agent: "iao/schema", agent_name: "schema",
        kind: "prompt", text: "schema (Iao) is stuck at a permission prompt", choices: [] });
      const f = familiar("iao/schema");
      if (f) { f.state = "blocked"; f.state_since_ms = now; }
      changed = true;
    }
    if (now - lastCycle >= CYCLE_MS) {
      lastCycle = now;
      for (const f of s.archons.flatMap((a) => a.familiars)) {
        const i = CYCLE.indexOf(f.state);
        if (i < 0) continue;
        f.state = CYCLE[(i + 1) % CYCLE.length]!;
        f.state_since_ms = now;
        changed = true;
      }
    }
    if (changed) bump();
    return changed;
  }

  function command(cmd: unknown): unknown {
    const c = (cmd ?? {}) as Record<string, Record<string, unknown>>;
    const [verb, body] = Object.entries(c)[0] ?? ["", {}];
    const b = body ?? {};
    switch (verb) {
      case "answer":
      case "dismiss": {
        const k = s.asks.find((a) => a.seq === b.ask);
        if (!k) return { status: 400, body: { ok: false, code: "bad_input", message: "No ask " + String(b.ask) + "." } };
        s.asks = s.asks.filter((a) => a !== k);
        if (verb === "answer" && k.kind === "question") set(archon(k.archon), "working");
        break;
      }
      case "sleep": {
        if (b.archon === undefined) {
          for (const a of s.archons) set(a, "sleeping");
          for (const f of s.archons.flatMap((a) => a.familiars)) if (f.state !== "done" && f.state !== "failed") set(f, "paused");
          s.asks = [];
          break;
        }
        const a = archon(String(b.archon));
        if (!a) return refuse("No Archon named " + String(b.archon) + ".");
        set(a, "sleeping");
        s.asks = s.asks.filter((k) => k.archon !== a.id);
        break;
      }
      case "wake": {
        const a = archon(String(b.archon));
        if (!a) return refuse("No Archon named " + String(b.archon) + ".");
        set(a, "working");
        break;
      }
      case "pause":
      case "resume": {
        const f = familiar(String(b.familiar));
        if (!f) return refuse("No Familiar named " + String(b.familiar) + ".");
        set(f, verb === "pause" ? "paused" : "working");
        s.asks = s.asks.filter((k) => !(verb === "pause" && k.agent === f.id));
        break;
      }
      case "summon": {
        const used = new Set(s.archons.map((a) => a.name));
        const name = typeof b.name === "string" && b.name ? b.name : POOL.find((p) => !used.has(p));
        if (!name) return { status: 429, body: { ok: false, code: "limit", message: "All seven Archon names are in use. Retire an Archon first." } };
        const agent = typeof b.agent === "string" ? b.agent.trim() : "";
        const isBuiltin = !agent || agent === "claude" || agent === "agy";
        const kind = isBuiltin ? (agent || "claude") : "custom";
        const presetGlyphs: Record<string, string> = { copilot: "◈", codex: "◎", opencode: "⬡", gemini: "✧" };
        const added: Archon = {
          id: name.toLowerCase(), name, kind,
          ...(kind === "custom" ? { harness: agent, glyph: presetGlyphs[agent] ?? "◈" } : {}),
          goal: String(b.goal ?? ""), state: "working", state_since_ms: Date.now(), unread: 0,
          rex_session: null, rex_window: null, familiars: [], codex: [],
        };
        s.archons.push(added);
        break;
      }
      case "retire": {
        const a = archon(String(b.archon));
        if (!a) return refuse("No Archon named " + String(b.archon) + ".");
        s.archons = s.archons.filter((x) => x !== a);
        s.asks = s.asks.filter((k) => k.archon !== a.id);
        break;
      }
      default:
        return OK;
    }
    bump();
    return OK;
  }

  return { state: () => s, command, tick };
}
