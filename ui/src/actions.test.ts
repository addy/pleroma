import { test, expect } from "bun:test";
import { planFor, keyBarFor } from "./actions";
import { buildView } from "./view";
import { sketchState, crowdedState, aeonState, approvalState, approvedState, mergeRequest, T0 } from "../dev/fixtures";
import type { Selection } from "./components/pane";
import type { StateView } from "./api/types";

const s = sketchState();
const v = buildView(s, T0, null, 0);
const onAsk: Selection = { focus: "asks", ask: 40, row: null };
const onRow = (row: string): Selection => ({ focus: "archons", ask: null, row });

test("answer opens the dialog for a question, refuses otherwise", () => {
  expect(planFor("answer", v, onAsk, s)).toEqual({
    t: "dialog", dialog: { kind: "answer", ask: 40, archonName: "Sabaoth", question: "Which auth provider: Clerk or Auth.js?", choices: ["Clerk", "Auth.js"], text: "" },
  });
  expect(planFor("answer", v, onRow("a:iao"), s)).toEqual({ t: "refuse", message: "Select a question to answer it." });
  const c = crowdedState();
  const cv = buildView(c, T0, null, 0);
  expect(planFor("answer", cv, { focus: "asks", ask: 54, row: null }, c)).toEqual({ t: "refuse", message: "That ask isn't a question. Jump to the tab, pause or dismiss it." });
});

test("jump: an ask by seq, a row by agent, finished refuses", () => {
  expect(planFor("jump", v, onAsk, s)).toEqual({ t: "jump", target: { ask: 40 }, name: "Sabaoth" });
  expect(planFor("jump", v, onRow("a:iao"), s)).toEqual({ t: "jump", target: { agent: "iao" }, name: "Iao" });
  expect(planFor("jump", v, onRow("f:sabaoth/tests"), s)).toEqual({ t: "jump", target: { agent: "sabaoth/tests" }, name: "tests" });
  const c = crowdedState();
  const cv = buildView(c, T0, null, 0);
  expect(planFor("jump", cv, onRow("x:sabaoth"), c)).toEqual({ t: "refuse", message: "Nothing to jump to." });
});

test("pause and resume take a Familiar", () => {
  expect(planFor("pause", v, onRow("f:sabaoth/tests"), s)).toEqual({ t: "send", command: { pause: { familiar: "sabaoth/tests" } }, done: "Pausing tests." });
  expect(planFor("resume", v, onRow("f:sabaoth/tests"), s)).toEqual({ t: "send", command: { resume: { familiar: "sabaoth/tests" } }, done: "Resuming tests." });
  expect(planFor("pause", v, onRow("a:iao"), s)).toEqual({ t: "refuse", message: "Select a Familiar to pause it." });
  expect(planFor("resume", v, onAsk, s)).toEqual({ t: "refuse", message: "Select a paused Familiar to resume it." });
});

test("a stuck ask pauses its Familiar, but not an Archon", () => {
  const stuck: StateView = { ...s, asks: [
    { seq: 70, ts: T0, archon: "iao", archon_name: "Iao", agent: "iao/schema", agent_name: "schema", kind: "prompt", text: "schema (Iao) is stuck at a permission prompt", choices: [] },
    { seq: 71, ts: T0, archon: "sabaoth", archon_name: "Sabaoth", agent: "sabaoth", agent_name: "Sabaoth", kind: "prompt", text: "Sabaoth is stuck at a permission prompt", choices: [] },
  ] };
  const sv = buildView(stuck, T0, null, 0);
  expect(planFor("pause", sv, { focus: "asks", ask: 70, row: null }, stuck)).toEqual({ t: "send", command: { pause: { familiar: "iao/schema" } }, done: "Pausing schema." });
  expect(planFor("pause", sv, { focus: "asks", ask: 71, row: null }, stuck)).toEqual({ t: "refuse", message: "An Archon at a prompt can't be paused. Jump to its tab." });
  expect(planFor("dismiss", sv, { focus: "asks", ask: 70, row: null }, stuck)).toEqual({ t: "send", command: { dismiss: { ask: 70 } }, done: "Dismissed the ask." });
});

test("dismiss refuses a question", () => {
  expect(planFor("dismiss", v, onAsk, s)).toEqual({ t: "refuse", message: "Questions close when you answer them." });
});

test("the Archon intents act on the row's or the ask's Archon", () => {
  expect(planFor("wake", v, onRow("a:horaios"), s)).toEqual({ t: "send", command: { wake: { archon: "horaios" } }, done: "Waking Horaios." });
  expect(planFor("sleep", v, onRow("f:iao/docs"), s)).toEqual({ t: "send", command: { sleep: { archon: "iao" } }, done: "Sleeping Iao." });
  expect(planFor("sleep", v, onAsk, s)).toEqual({ t: "send", command: { sleep: { archon: "sabaoth" } }, done: "Sleeping Sabaoth." });
  expect(planFor("retire", v, onRow("a:horaios"), s)).toEqual({
    t: "dialog", dialog: { kind: "confirm", title: "Retire Horaios?", body: "Its session closes and its name goes back to the pool.", summary: "" }, command: { retire: { archon: "horaios" } }, done: "Retiring Horaios.",
  });
  expect(planFor("sleepAll", v, onAsk, s)).toEqual({
    t: "dialog", dialog: { kind: "confirm", title: "Sleep everything?", body: "Every Archon and Aeon sleeps and every Familiar pauses. A Familiar in review has its review cancelled.", summary: null }, command: { sleep: {} }, done: "Sleeping everything.",
  });
  expect(planFor("wake", v, { focus: "archons", ask: null, row: null }, s)).toEqual({ t: "refuse", message: "Select an Archon first." });
});

test("summon opens the dialog on the name field", () => {
  expect(planFor("summon", v, onAsk, s)).toEqual({ t: "dialog", dialog: { kind: "summon", field: 0, name: "", goal: "", cwd: "", agent: "" } });
});

test("keyBarFor follows its table", () => {
  const tail = "  [k]amea  [h] harnesses  [s]ummon  [?] help";
  const stuck: StateView = { ...s, asks: [
    { seq: 70, ts: T0, archon: "iao", archon_name: "Iao", agent: "iao/schema", agent_name: "schema", kind: "prompt", text: "x", choices: [] },
    { seq: 71, ts: T0, archon: "sabaoth", archon_name: "Sabaoth", agent: "sabaoth", agent_name: "Sabaoth", kind: "prompt", text: "y", choices: [] },
    { seq: 72, ts: T0, archon: "sabaoth", archon_name: "Sabaoth", agent: "sabaoth", agent_name: "Sabaoth", kind: "alert", text: "z", choices: [] },
  ] };
  const sv = buildView(stuck, T0, null, 0);
  expect(keyBarFor(v, onAsk)).toBe("[enter] jump  [a]nswer" + tail);
  expect(keyBarFor(sv, { focus: "asks", ask: 70, row: null })).toBe("[enter] jump  [p]ause  [d]ismiss" + tail);
  expect(keyBarFor(sv, { focus: "asks", ask: 70, row: null }, 65)).toBe("[enter] jump  [p]ause  [d]ismiss  [k]amea  [s]ummon  [?] help");
  expect(keyBarFor(sv, { focus: "asks", ask: 71, row: null })).toBe("[enter] jump  [d]ismiss" + tail);
  expect(keyBarFor(sv, { focus: "asks", ask: 72, row: null })).toBe("[enter] jump  [d]ismiss" + tail);
  expect(keyBarFor(v, onRow("a:horaios"))).toBe("[w]ake  [r]etire" + tail);
  expect(keyBarFor(v, onRow("a:sabaoth"))).toBe("[enter] jump  [z] sleep  [r]etire" + tail);
  expect(keyBarFor(v, onRow("f:sabaoth/tests"))).toBe("[enter] jump  [p]ause" + tail);
  const paused: StateView = { ...s, archons: s.archons.map((a) => ({ ...a, familiars: a.familiars.map((f) => (f.id === "iao/docs" ? { ...f, state: "paused" } : f)) })) };
  expect(keyBarFor(buildView(paused, T0, null, 0), onRow("f:iao/docs"))).toBe("[enter] jump  [u] resume" + tail);
  const c = crowdedState();
  expect(keyBarFor(buildView(c, T0, null, 0), onRow("x:sabaoth"))).toBe("[k]amea  [h] harnesses  [s]ummon  [?] help");
  expect(keyBarFor(v, { focus: "archons", ask: null, row: null })).toBe("[k]amea  [h] harnesses  [s]ummon  [?] help");
});

test("an Aeon row wakes, jumps, and has its own key bar", () => {
  const as = aeonState();
  const av = buildView(as, T0, null, 0);
  const onAeon: Selection = { focus: "aeons", ask: null, row: null, aeon: "e:horos" };
  expect(planFor("wake", av, onAeon, as)).toEqual({ t: "send", command: { wake_aeon: { aeon: "horos" } }, done: "Waking Horos." });
  expect(planFor("jump", av, onAeon, as)).toEqual({ t: "jump", target: { agent: "horos" }, name: "Horos" });
  const tail = "  [k]amea  [h] harnesses  [s]ummon  [?] help";
  expect(keyBarFor(av, onAeon)).toBe("[enter] jump" + tail);
  for (const st of ["sleeping", "lost"]) {
    const sl = buildView({ ...as, aeons: as.aeons!.map((a) => ({ ...a, state: st })) }, T0, null, 0);
    expect(keyBarFor(sl, onAeon)).toBe("[w]ake" + tail);
  }
});

test("an Aeon's ask is not an Archon's", () => {
  const as = aeonState();
  const av = buildView(as, T0, null, 0);
  const onHoros: Selection = { focus: "asks", ask: 41, row: null };
  for (const i of ["wake", "sleep", "retire"] as const) expect(planFor(i, av, onHoros, as)).toEqual({ t: "refuse", message: "Select an Archon first." });
  expect(planFor("pause", av, onHoros, as)).toEqual({ t: "refuse", message: "An Aeon at a prompt can't be paused. Jump to its tab." });
  expect(planFor("jump", av, onHoros, as)).toEqual({ t: "jump", target: { ask: 41 }, name: "Horos" });
  expect(keyBarFor(av, onHoros)).toBe("[enter] jump  [d]ismiss  [k]amea  [h] harnesses  [s]ummon  [?] help");
});

test("answer on an approval ask opens approve with the request's defaults; dismiss opens deny", () => {
  const a = approvalState();
  const av = buildView(a, T0, null, 0);
  const sel: Selection = { focus: "asks", ask: 60, row: null };
  const plan = planFor("answer", av, sel, a);
  expect(plan).toEqual({
    t: "dialog", dialog: {
      kind: "approve", ask: 60, archonName: "Sabaoth", title: "Approve", body: mergeRequest().display, merge: true,
      conditions: { ci: true, reviewed: true, mergeable: true }, note: "", scroll: 0,
    },
  });
  expect(planFor("dismiss", av, sel, a)).toEqual({
    t: "dialog", dialog: { kind: "deny", ask: 60, archonName: "Sabaoth", title: "squash acme/widgets#12 (3f2a9c1) as @work-login", reason: "" },
  });
  expect(keyBarFor(av, sel)).toContain("[a]pprove  [d]eny  [enter] jump");
});

test("a re-approval's detail leads the body, and the defaults follow the request", () => {
  const a = approvalState();
  a.requests = [mergeRequest({ detail: "2 new commits", conditions: ["ci"] })];
  const plan = planFor("answer", buildView(a, T0, null, 0), { focus: "asks", ask: 60, row: null }, a);
  expect(plan.t).toBe("dialog");
  const d = (plan as { dialog: { title: string; body: string; conditions: unknown } }).dialog;
  expect(d.title).toBe("Approve again");
  expect(d.body).toBe("New since you approved:\n2 new commits\n\n" + mergeRequest().display);
  expect(d.conditions).toEqual({ ci: true, reviewed: false, mergeable: false });
});

test("a re-approval opens with the note the user gave before; a first approval with none", () => {
  const first = approvalState();
  first.requests = [mergeRequest({ note: "ship it" })];
  const fv = buildView(first, T0, null, 0);
  const plan = planFor("answer", fv, { focus: "asks", ask: 60, row: null }, first);
  expect(plan.t === "dialog" && plan.dialog.kind === "approve" && plan.dialog.note).toBe("");
  const again = approvalState();
  again.requests = [mergeRequest({ note: "ship it", detail: "2 new commits since 3f2a9c1" })];
  const av = buildView(again, T0, null, 0);
  const plan2 = planFor("answer", av, { focus: "asks", ask: 60, row: null }, again);
  expect(plan2.t === "dialog" && plan2.dialog.kind === "approve" && plan2.dialog.note).toBe("ship it");
});

test("retire on an APPROVED row revokes that request, after a confirm", () => {
  const a = approvedState();
  const av = buildView(a, T0, null, 0);
  const on: Selection = { focus: "approved", ask: null, row: null, approved: "r:8" };
  expect(planFor("retire", av, on, a)).toEqual({
    t: "dialog", dialog: { kind: "confirm", title: "Revoke request 8?", body: "Sabaoth's approval of acme/widgets #12 merge is withdrawn; nothing is merged.", summary: null },
    command: { approval_withdraw: { request: 8 } }, done: "Revoked request 8.",
  });
  expect(keyBarFor(av, on)).toContain("[r]evoke");
  // Nothing else on that row.
  expect(planFor("wake", av, on, a)).toEqual({ t: "refuse", message: "Select an Archon first." });
});
