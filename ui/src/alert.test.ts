import { expect, test } from "bun:test";
import type { Ask } from "./api/types";
import type { Snapshot } from "./store";
import type { Mutex } from "./mutex";
import { Alerter, asksForAlert, cutBytes, reportFor, type Report } from "./alert";

const ask = (seq: number, over: Partial<Ask> = {}): Ask => ({ seq, ts: seq, archon: "a" + seq, archon_name: "Sabaoth", agent: "x", agent_name: "X", kind: "question", text: "Which auth provider: Clerk or Auth.js?", choices: [], ...over });
const bytes = (s: string) => new TextEncoder().encode(s).length;

test("reportFor: no asks is idle", () => {
  expect(reportFor([])).toEqual({ state: "idle", app: "pleroma" });
});

test("reportFor: one ask names its Archon and text", () => {
  expect(reportFor([ask(1)])).toEqual({ state: "blocked", kind: "question", app: "pleroma", message: "1 ask · Sabaoth: Which auth provider: Clerk or Auth.js?" });
});

test("reportFor: three asks lead with the oldest", () => {
  const r = reportFor([ask(5, { archon_name: "Newer", text: "new" }), ask(2, { archon_name: "Oldest", text: "first" }), ask(9, { archon_name: "Last", text: "z" })]);
  expect(r).toMatchObject({ state: "blocked", message: "3 asks · Oldest: first" });
});

test("reportFor: a long text gives at most 120 UTF-8 bytes", () => {
  const r = reportFor([ask(1, { text: "w".repeat(2048) })]);
  expect(r.state).toBe("blocked");
  expect(bytes((r as { message: string }).message)).toBeLessThanOrEqual(120);
});

test("reportFor: CJK at the cut never splits a character", () => {
  for (let pad = 0; pad < 4; pad++) {
    const r = reportFor([ask(1, { text: "a".repeat(pad) + "漢".repeat(200) })]) as { message: string };
    expect(bytes(r.message)).toBeLessThanOrEqual(120);
    expect(r.message).not.toContain("\u{FFFD}");
  }
  expect(cutBytes("😀😀😀", 5)).toBe("😀");
  expect(cutBytes("abc", 10)).toBe("abc");
});

test("reportFor: LF, ESC and BEL become spaces", () => {
  const r = reportFor([ask(1, { text: "a\nb\x1bc\x07d" })]) as { message: string };
  expect(r.message).toBe("1 ask · Sabaoth: a b c d");
});

/** One mutex shared by handles, like two processes on one named mutex. */
function pair(): [Mutex, Mutex] {
  let owner: object | null = null;
  const make = (): Mutex => {
    const me = {};
    return {
      get held() { return owner === me; },
      tryAcquire() { if (owner === null) owner = me; return owner === me; },
      release() { if (owner === me) owner = null; },
    };
  };
  return [make(), make()];
}
const recorder = () => { const sent: Report[] = []; return { sent, send: (r: Report) => { sent.push(r); return true; } }; };

test("only the holder sends", () => {
  const [m1, m2] = pair();
  const a = recorder();
  const b = recorder();
  const one = new Alerter({ mutex: m1, send: a.send, retryMs: 1000 });
  const two = new Alerter({ mutex: m2, send: b.send, retryMs: 1000 });
  one.update([ask(1)]);
  two.update([ask(1)]);
  expect(a.sent).toHaveLength(1);
  expect(b.sent).toHaveLength(0);
  one.stop();
  two.stop();
});

test("a report goes out once per change", () => {
  const [m] = pair();
  const r = recorder();
  const al = new Alerter({ mutex: m, send: r.send });
  al.update([ask(1)]);
  al.update([ask(1)]);
  expect(r.sent).toHaveLength(1);
  al.update([ask(1), ask(2)]);
  expect(r.sent).toHaveLength(2);
  al.stop();
});

test("null holds the last report; [] reports idle", () => {
  const [m] = pair();
  const r = recorder();
  const al = new Alerter({ mutex: m, send: r.send });
  al.update([ask(1)]);
  al.update(null);
  expect(r.sent).toHaveLength(1);
  al.update([]);
  expect(r.sent.map((x) => x.state)).toEqual(["blocked", "idle"]);
  al.stop();
});

test("a send that isn't queued is sent again on the next update", () => {
  const [m] = pair();
  const sent: Report[] = [];
  let ok = false;
  const al = new Alerter({ mutex: m, send: (r) => { sent.push(r); return ok; }, retryMs: 1000 });
  al.update([ask(1)]);
  ok = true;
  al.update([ask(1)]);
  al.update([ask(1)]);
  expect(sent).toHaveLength(2);
  al.stop();
});

test("takeover: when the holder stops, the other acquires on retry and sends the current report", async () => {
  const [m1, m2] = pair();
  const a = recorder();
  const b = recorder();
  const one = new Alerter({ mutex: m1, send: a.send, retryMs: 20 });
  const two = new Alerter({ mutex: m2, send: b.send, retryMs: 20 });
  one.update([ask(1)]);
  two.update([ask(1)]);
  expect(b.sent).toHaveLength(0);
  one.stop();
  expect(a.sent.map((x) => x.state)).toEqual(["blocked", "idle"]);
  expect(m1.held).toBe(false);
  for (let i = 0; i < 50 && b.sent.length === 0; i++) await Bun.sleep(20);
  expect(b.sent).toHaveLength(1);
  expect(b.sent[0]).toMatchObject({ state: "blocked" });
  two.stop();
});

test("stop sends no idle when the last report was idle", () => {
  const [m] = pair();
  const r = recorder();
  const al = new Alerter({ mutex: m, send: r.send });
  al.update([]);
  al.stop();
  expect(r.sent).toHaveLength(1);
  expect(m.held).toBe(false);
});

test("asksForAlert for each Link kind", () => {
  const state = { seq: 1, archons: [], asks: [ask(1)] };
  const snap = (link: Snapshot["link"], s: Snapshot["state"] = state): Snapshot => ({ state: s, link, stale: false, kamea: null });
  expect(asksForAlert(snap({ kind: "live" }))).toEqual(state.asks);
  expect(asksForAlert(snap({ kind: "connecting" }, null))).toBeNull();
  for (const reason of ["unreachable", "unauthorized", "bad_reply"] as const) expect(asksForAlert(snap({ kind: "down", reason, message: "m" }))).toBeNull();
  for (const reason of ["not_running", "unavailable"] as const) expect(asksForAlert(snap({ kind: "down", reason, message: "m" }))).toEqual([]);
});
