import { test, expect } from "bun:test";
import { resolve } from "node:path";
import { act } from "react";
import { testRender } from "@opentui/react/test-utils";
import { App } from "./app";
import { Store } from "./store";
import { ApiClient } from "./api/client";
import { startFake, type FakeServer } from "../dev/fake-server";
import { sketchState, emptyState, withAsks, aeonState, approvalState, approvedState, mergeRequest, T0 } from "../dev/fixtures";
import { RGBA } from "@opentui/core";
import { noteColor } from "./components/theme";
import { askIcon, engineIcon, linkIcon } from "./components/icons";

const C = engineIcon("claude").glyph, LIVE = `${linkIcon("live").glyph} live`;
import type { StateView } from "./api/types";

const STAR = String.fromCodePoint(0xF0AE2); // md-star_four_points: an Aeon

type Setup = Awaited<ReturnType<typeof testRender>>;
interface Rig { fake: FakeServer; store: Store; t: Setup; quits: number; now: { ms: number } }

async function rig(state: StateView = sketchState(), opts: { tickMs?: number; width?: number; height?: number } = {}): Promise<Rig> {
  const fake = await startFake({ state });
  const client = new ApiClient({ dataDir: fake.dataDir });
  const store = new Store({ client, minBackoffMs: 20, maxBackoffMs: 160 });
  const r = { fake, store, quits: 0, now: { ms: T0 } } as Rig;
  await act(async () => {
    r.t = await testRender(
      <App store={store} client={client} now={() => r.now.ms} tzOffsetMin={0} onQuit={() => r.quits++} tickMs={opts.tickMs} />,
      { width: opts.width ?? 120, height: opts.height ?? 30 },
    );
  });
  // From here on, frames come from real network replies: React's act bookkeeping doesn't apply.
  (globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = false;
  store.start();
  await frameWith(r, (f) => f.includes(LIVE) && f.includes(`${C} Sabaoth`) || f.includes(LIVE) && state.archons.length === 0);
  return r;
}
async function done(r: Rig) {
  await r.store.stop();
  r.t.renderer.destroy();
  await r.fake.stop();
}
async function frameWith(r: Rig, ok: (f: string) => boolean, ms = 4000): Promise<string> {
  const end = Date.now() + ms;
  let f = "";
  while (Date.now() < end) {
    await r.t.renderOnce();
    f = r.t.captureCharFrame();
    if (ok(f)) return f;
    await Bun.sleep(15);
  }
  throw new Error("frame never matched; last frame:\n" + f);
}
const has = (s: string) => (f: string) => f.includes(s);
const lacks = (s: string) => (f: string) => !f.includes(s);
async function until(ok: () => boolean, ms = 4000) {
  const end = Date.now() + ms;
  while (!ok()) {
    if (Date.now() > end) throw new Error("condition never held");
    await Bun.sleep(15);
  }
}
async function esc(r: Rig) {
  r.t.mockInput.pressEscape();
  await Bun.sleep(60);
  await r.t.renderOnce();
}
const tail = "[k]amea  [h] harnesses  [s]ummon  [?] help";

test("answering", async () => {
  const r = await rig();
  r.t.mockInput.pressKey("a");
  await frameWith(r, has("Answer Sabaoth"));
  await r.t.mockInput.typeText("Clerk");
  r.t.mockInput.pressEnter();
  await until(() => r.fake.commands.length === 1);
  expect(r.fake.commands[0]).toEqual({ answer: { ask: 40, text: "Clerk" } });
  const f = await frameWith(r, has("Answered Sabaoth."));
  expect(f).not.toContain("Answer Sabaoth");
  await done(r);
});

test("an empty answer isn't sent", async () => {
  const r = await rig();
  r.t.mockInput.pressKey("a");
  await frameWith(r, has("Answer Sabaoth"));
  r.t.mockInput.pressEnter();
  const f = await frameWith(r, has("Type an answer first."));
  expect(f).toContain("Answer Sabaoth");
  expect(r.fake.commands.length).toBe(0);
  await done(r);
});

test("the ask closes under the dialog", async () => {
  const r = await rig();
  r.t.mockInput.pressKey("a");
  await frameWith(r, has("Answer Sabaoth"));
  r.fake.setState(withAsks(sketchState(), []));
  const f = await frameWith(r, has("That ask was closed."));
  expect(f).not.toContain("Answer Sabaoth");
  expect(r.fake.commands.length).toBe(0);
  await done(r);
});

test("a refusal shows the server's words", async () => {
  const r = await rig();
  r.fake.onCommand = () => ({ status: 409, body: { ok: false, code: "bad_input", message: "Ask 40 is already closed." } });
  r.t.mockInput.pressKey("a");
  await frameWith(r, has("Answer Sabaoth"));
  await r.t.mockInput.typeText("Clerk");
  r.t.mockInput.pressEnter();
  const f = await frameWith(r, has("Ask 40 is already closed."));
  // The dialog stays open with what was typed.
  expect(f).toContain("Answer Sabaoth");
  expect(f).toContain("> Clerk");
  // The note is drawn in the error colour.
  const spans = r.t.captureSpans();
  const y = f.split("\n").findIndex((l) => l.includes("Ask 40 is already closed."));
  const x = f.split("\n")[y]!.indexOf("Ask 40");
  let pos = 0;
  let fg: unknown = null;
  for (const s of spans.lines[y]!.spans) {
    if (x >= pos && x < pos + s.width) fg = s.fg;
    pos += s.width;
  }
  expect(JSON.stringify(fg)).toBe(JSON.stringify(RGBA.fromHex(noteColor.error)));
  await done(r);
});

test("a refused answer whose ask is gone closes the dialog", async () => {
  const r = await rig();
  r.fake.onCommand = () => {
    r.fake.setState(withAsks(sketchState(), []));
    return { status: 409, body: { ok: false, code: "bad_input", message: "Ask 40 is already closed." } };
  };
  r.t.mockInput.pressKey("a");
  await frameWith(r, has("Answer Sabaoth"));
  await r.t.mockInput.typeText("Clerk");
  r.t.mockInput.pressEnter();
  await frameWith(r, lacks("Answer Sabaoth"));
  await done(r);
});

test("a failed summon keeps what was typed", async () => {
  const r = await rig();
  r.fake.onCommand = () => ({ status: 409, body: { ok: false, code: "bad_input", message: "That folder doesn't exist." } });
  r.t.mockInput.pressKey("s");
  await frameWith(r, has("Summon an Archon"));
  r.t.mockInput.pressTab();
  await r.t.mockInput.typeText("fix the build");
  r.t.mockInput.pressTab();
  await r.t.mockInput.typeText("C:\\nope");
  r.t.mockInput.pressEnter();
  const f = await frameWith(r, has("That folder doesn't exist."));
  expect(f).toContain("Summon an Archon");
  expect(f).toContain("fix the build");
  expect(f).toContain("C:\\nope");
  await done(r);
});

test("a paste goes into the active field, controls as spaces", async () => {
  const r = await rig();
  r.t.mockInput.pressKey("s");
  await frameWith(r, has("Summon an Archon"));
  r.t.mockInput.pressTab();
  await r.t.mockInput.pasteBracketedText("fix the\r\nbuild\tnow\n");
  await frameWith(r, has("fix the build now█"));
  r.t.mockInput.pressEnter();
  await frameWith(r, has("Give the Archon a folder."));
  await esc(r);
  r.t.mockInput.pressKey("a");
  await frameWith(r, has("Answer Sabaoth"));
  await r.t.mockInput.pasteBracketedText("Clerk");
  await frameWith(r, has("> Clerk█"));
  await esc(r);
  // With no dialog open a paste does nothing.
  await r.t.mockInput.pasteBracketedText("zzz");
  await Bun.sleep(60);
  await r.t.renderOnce();
  expect(r.t.captureCharFrame()).not.toContain("zzz");
  expect(r.fake.commands.length).toBe(0);
  await done(r);
});

test("Tab does nothing when there are no asks", async () => {
  const r = await rig(withAsks(sketchState(), []));
  const bar = (f: string) => f.trimEnd().split("\n").at(-1)!;
  const before = bar(await frameWith(r, has("[z] sleep")));
  r.t.mockInput.pressTab();
  await Bun.sleep(80);
  await r.t.renderOnce();
  expect(bar(r.t.captureCharFrame())).toBe(before);
  await done(r);
});

test("jumping shows progress", async () => {
  const r = await rig();
  r.fake.onJump = async () => {
    await Bun.sleep(1500);
    return { ok: true, jumped: false, session: "session:x", message: "Remote Control is off: focused the tab in Archon Sabaoth." };
  };
  r.t.mockInput.pressEnter();
  await frameWith(r, has("Jumping to Sabaoth…"));
  r.t.mockInput.pressEnter();
  await frameWith(r, has("Already jumping."));
  await frameWith(r, has("Remote Control is off: focused the tab in Archon Sabaoth."), 5000);
  expect(r.fake.jumps.length).toBe(1);
  expect(r.fake.jumps[0]).toEqual({ ask: 40 });
  await done(r);
});

test("sleep everything confirms", async () => {
  const r = await rig();
  r.t.mockInput.pressKey("Z");
  await frameWith(r, has("Sleep everything?"));
  r.t.mockInput.pressKey("n");
  await frameWith(r, lacks("Sleep everything?"));
  expect(r.fake.commands.length).toBe(0);
  r.t.mockInput.pressKey("Z");
  await frameWith(r, has("Sleep everything?"));
  r.t.mockInput.pressKey("y");
  await until(() => r.fake.commands.length === 1);
  expect(r.fake.commands[0]).toEqual({ sleep: {} });
  await done(r);
});

async function selectHoraios(r: Rig) {
  r.t.mockInput.pressTab();
  for (let i = 0; i < 6; i++) r.t.mockInput.pressArrow("down");
  await frameWith(r, has("[w]ake  [r]etire"));
}

test("retire confirms, with an optional summary", async () => {
  const r = await rig();
  await selectHoraios(r);
  r.t.mockInput.pressKey("r");
  await frameWith(r, has("Retire Horaios?"));
  await r.t.mockInput.typeText("done");
  r.t.mockInput.pressEnter();
  await until(() => r.fake.commands.length === 1);
  expect(r.fake.commands[0]).toEqual({ retire: { archon: "horaios", summary: "done" } });
  await frameWith(r, lacks("Retire Horaios?"));
  r.t.mockInput.pressKey("r");
  await frameWith(r, has("Retire Horaios?"));
  r.t.mockInput.pressEnter();
  await until(() => r.fake.commands.length === 2);
  expect(r.fake.commands[1]).toEqual({ retire: { archon: "horaios" } });
  await done(r);
});

test("summoning", async () => {
  const r = await rig();
  r.t.mockInput.pressKey("s");
  await frameWith(r, has("Summon an Archon"));
  r.t.mockInput.pressEnter();
  let f = await frameWith(r, has("Give the Archon a goal."));
  expect(f).toContain("Summon an Archon");
  r.t.mockInput.pressTab();
  await r.t.mockInput.typeText("fix the build");
  r.t.mockInput.pressEnter();
  f = await frameWith(r, has("Give the Archon a folder."));
  r.t.mockInput.pressTab();
  await r.t.mockInput.typeText("C:\\work");
  r.t.mockInput.pressEnter();
  await until(() => r.fake.commands.length === 1);
  expect(r.fake.commands[0]).toEqual({ summon: { goal: "fix the build", cwd: "C:\\work" } });
  await done(r);
});

test("a command reloads at once", async () => {
  const r = await rig();
  await selectHoraios(r);
  const before = r.fake.requests.filter((q) => q.path.startsWith("/v1/state")).length;
  r.t.mockInput.pressKey("w");
  await until(() => r.fake.commands.length === 1);
  const sent = Date.now();
  await until(() => r.fake.requests.filter((q) => q.path.startsWith("/v1/state")).length > before, 1000);
  expect(Date.now() - sent).toBeLessThan(200);
  expect(r.fake.commands[0]).toEqual({ wake: { archon: "horaios" } });
  await done(r);
});

test("moving and switching", async () => {
  const r = await rig();
  r.t.mockInput.pressTab();
  r.t.mockInput.pressArrow("down");
  r.t.mockInput.pressArrow("down");
  await frameWith(r, has("[enter] jump  [p]ause  " + tail));
  r.fake.setState({ ...sketchState(), seq: 43 });
  await Bun.sleep(150);
  await frameWith(r, has("[enter] jump  [p]ause  " + tail));
  const gone = sketchState();
  gone.seq = 44;
  gone.archons[0]!.familiars = gone.archons[0]!.familiars.filter((f) => f.name !== "tests");
  r.fake.setState(gone);
  await frameWith(r, has("[enter] jump  [z] sleep  [r]etire  " + tail));
  await done(r);
});

test("q quits, and Ctrl+C quits from a dialog", async () => {
  let r = await rig();
  r.t.mockInput.pressKey("q");
  await until(() => r.quits === 1);
  await done(r);
  r = await rig();
  r.t.mockInput.pressKey("a");
  await frameWith(r, has("Answer Sabaoth"));
  r.t.mockInput.pressCtrlC();
  await until(() => r.quits === 1);
  await done(r);
});

test("ages move without events", async () => {
  const r = await rig(sketchState(), { tickMs: 50 });
  await frameWith(r, has(" 2m  " + askIcon("question").glyph + " question"));
  r.now.ms += 60_000;
  await frameWith(r, has(" 3m  " + askIcon("question").glyph + " question"));
  await done(r);
});

test("a new ask takes the selection, but not while the help is open", async () => {
  let r = await rig(withAsks(sketchState(), []));
  for (let i = 0; i < 3; i++) r.t.mockInput.pressArrow("down");
  await frameWith(r, has("[enter] jump  [z] sleep  [r]etire  " + tail));
  r.fake.setState({ ...sketchState(), seq: 50 });
  await frameWith(r, has("[enter] jump  [a]nswer  " + tail));
  await done(r);

  r = await rig(withAsks(sketchState(), []));
  r.t.mockInput.pressKey("?");
  await frameWith(r, has("KEYS"));
  r.fake.setState({ ...sketchState(), seq: 50 });
  await frameWith(r, has("1 ask"));
  await esc(r);
  const f = await frameWith(r, lacks("KEYS"));
  const bar = f.trimEnd().split("\n").at(-1)!;
  expect(bar.startsWith("[enter] jump  [a]nswer")).toBe(false);
  expect(bar).toContain("[enter] jump  [z] sleep  [r]etire");
  await done(r);
});

test("a click selects a row", async () => {
  const r = await rig();
  const f = await frameWith(r, has(`${C} Iao`));
  const lines = f.split("\n");
  const y = lines.findIndex((l) => l.includes(`${C} Iao`));
  const x = Bun.stringWidth(lines[y]!.slice(0, lines[y]!.indexOf(`${C} Iao`))) + 2;
  await r.t.mockMouse.click(x, y);
  await frameWith(r, (fr) => fr.includes("[enter] jump  [z] sleep  [r]etire  " + tail) && fr.includes("IAO"));
  await done(r);
});

test("no Archons yet", async () => {
  const r = await rig(emptyState());
  await frameWith(r, has("No Archons yet. Press s to summon one."));
  await done(r);
});

const CONTRACT_K_PATH = resolve(import.meta.dir, "../../pleroma/test/fixtures/kamea/contract-k.json");

test("k toggles the Kamea view, refetches on changed and selection move, and Esc closes it", async () => {
  const fixture = await Bun.file(CONTRACT_K_PATH).json();
  const r = await rig();
  let word = "harmonic";
  r.fake.onKamea = (id) => {
    if (id === "iao") {
      return {
        ok: true,
        kamea: {
          ...fixture.kamea, archon: "iao", name: "Iao", planet: "jupiter",
          transform: null, genesis: null, cast: null, strokes: [],
          balance: { rows: [0, 0, 0], cols: [0, 0, 0], harmony: 0, word: "forming" },
        },
      };
    }
    return {
      ok: true,
      kamea: { ...fixture.kamea, archon: id, name: "Sabaoth", balance: { ...fixture.kamea.balance, word } },
    };
  };

  // Off by default: codex visible, no kamea requests.
  expect(r.t.captureCharFrame()).toContain("keep existing session");
  expect(r.fake.requests.filter((q) => q.path.startsWith("/v1/kamea/"))).toHaveLength(0);

  // Press k: opens Kamea view for selected Archon (Sabaoth).
  r.t.mockInput.pressKey("k");
  let f = await frameWith(r, has("SABAOTH · KAMEA"));
  await frameWith(r, has("Ship the smallest slice that proves the idea."));
  expect(r.t.captureCharFrame()).not.toContain("keep existing session");

  // Changed event while open refetches Kamea.
  word = "drifting";
  r.fake.setState({ ...sketchState(), seq: 43 });
  await frameWith(r, has("drifting"));

  // Moving selection to Iao fetches Iao's Kamea.
  r.t.mockInput.pressTab();
  for (let i = 0; i < 3; i++) r.t.mockInput.pressArrow("down");
  await frameWith(r, (fr) => fr.includes("IAO · KAMEA") && fr.includes("no genesis yet"));

  // Esc closes help first, then a second Esc closes Kamea.
  r.t.mockInput.pressKey("?");
  await frameWith(r, has("KEYS"));
  await esc(r);
  f = await frameWith(r, lacks("KEYS"));
  expect(f).toContain("IAO · KAMEA");
  await esc(r);
  await frameWith(r, lacks("IAO · KAMEA"));

  // k opens and k again toggles off.
  r.t.mockInput.pressKey("k");
  await frameWith(r, has("IAO · KAMEA"));
  r.t.mockInput.pressKey("k");
  await frameWith(r, lacks("IAO · KAMEA"));
  await done(r);
});

test("k refuses cleanly when there are no Archons", async () => {
  const r = await rig(emptyState());
  r.t.mockInput.pressKey("k");
  await frameWith(r, has("Select an Archon first."));
  expect(r.fake.requests.filter((q) => q.path.startsWith("/v1/kamea/"))).toHaveLength(0);
  await done(r);
});

test("h opens harnesses overlay: 1-click add preset, set default, remove, add custom, Esc closes", async () => {
  const r = await rig();

  // Open HARNESSES overlay with h
  r.t.mockInput.pressKey("h");
  let f = await frameWith(r, (fr) => fr.includes("HARNESSES") && fr.includes("copilot ◈") && fr.includes("[+ add]"));
  expect(f).toContain("claude");
  expect(f).toContain("(default)");

  // Move down once to copilot (index 1) and press Enter -> 1-click add
  r.t.mockInput.pressArrow("down");
  await frameWith(r, has("▶ copilot ◈"));
  r.t.mockInput.pressEnter();
  await until(() => r.fake.harnessRequests.length === 1);
  expect(r.fake.harnessRequests[0]).toEqual({ action: "add", name: "copilot" });
  await frameWith(r, (fr) => fr.includes("▶ copilot ◈") && fr.includes("[enabled]") && fr.includes("Added harness copilot."));

  // Press d -> set copilot as default
  r.t.mockInput.pressKey("d");
  await until(() => r.fake.harnessRequests.length === 2);
  expect(r.fake.harnessRequests[1]).toEqual({ action: "default", name: "copilot" });
  await frameWith(r, (fr) => fr.includes("Default agent set to copilot.") && fr.split("\n").some((l) => l.includes("copilot ◈") && l.includes("(default)")));

  // Press x -> remove copilot (reverts to [+ add] and default resets to claude)
  r.t.mockInput.pressKey("x");
  await until(() => r.fake.harnessRequests.length === 3);
  expect(r.fake.harnessRequests[2]).toEqual({ action: "remove", name: "copilot" });
  await frameWith(r, (fr) => fr.includes("Removed harness copilot.") && fr.split("\n").some((l) => l.includes("copilot ◈") && l.includes("[+ add]")));

  // Press a -> Add Custom Harness dialog
  r.t.mockInput.pressKey("a");
  await frameWith(r, has("Add Custom Harness"));
  await r.t.mockInput.typeText("mybot");
  r.t.mockInput.pressTab();
  await r.t.mockInput.typeText("mybot -i {prompt}");
  r.t.mockInput.pressEnter();
  await until(() => r.fake.harnessRequests.length === 4);
  expect(r.fake.harnessRequests[3]).toEqual({ action: "add", name: "mybot", cmd: "mybot -i {prompt}" });
  await frameWith(r, (fr) => fr.includes("HARNESSES") && fr.includes("mybot ◈") && fr.includes("[enabled]"));

  // Esc closes HARNESSES overlay
  await esc(r);
  await frameWith(r, lacks("HARNESSES"));
  await done(r);
});

test("clicking an unselected preset row in HARNESSES 1-click adds it", async () => {
  const r = await rig();
  r.t.mockInput.pressKey("h");
  const f = await frameWith(r, (fr) => fr.includes("HARNESSES") && fr.includes("copilot ◈"));
  const lines = f.split("\n");
  const y = lines.findIndex((l) => l.includes("copilot ◈"));
  expect(y).toBeGreaterThan(-1);
  const x = Bun.stringWidth(lines[y]!.slice(0, lines[y]!.indexOf("copilot ◈"))) + 2;
  await r.t.mockMouse.click(x, y);
  await until(() => r.fake.harnessRequests.length === 1);
  expect(r.fake.harnessRequests[0]).toEqual({ action: "add", name: "copilot" });
  await frameWith(r, (fr) => fr.includes("▶ copilot ◈") && fr.includes("[enabled]"));
  await done(r);
});

test("summoning with optional agent field sends agent in command payload", async () => {
  const r = await rig();
  r.t.mockInput.pressKey("s");
  await frameWith(r, has("Summon an Archon"));
  r.t.mockInput.pressTab(); // goal
  await r.t.mockInput.typeText("ship copilot");
  r.t.mockInput.pressTab(); // folder
  await r.t.mockInput.typeText("/repo");
  r.t.mockInput.pressTab(); // agent
  await r.t.mockInput.typeText("copilot");
  r.t.mockInput.pressEnter();
  await until(() => r.fake.commands.length === 1);
  expect(r.fake.commands[0]).toEqual({ summon: { goal: "ship copilot", cwd: "/repo", agent: "copilot" } });
  await done(r);
});

test("Tab walks asks, aeons, archons", async () => {
  const r = await rig(aeonState());
  const tab = async (keys: string) => {
    r.t.mockInput.pressTab();
    await frameWith(r, has(keys));
  };
  await frameWith(r, has("[enter] jump  [a]nswer"));
  await tab("[enter] jump  " + tail); // Horos: jump
  await tab("[enter] jump  [z] sleep"); // an Archon row
  await tab("[enter] jump  [a]nswer"); // back to the asks
  await done(r);
});

test("Tab cycles aeons and archons when there are no asks", async () => {
  const r = await rig(withAsks(aeonState(), []));
  r.t.mockInput.pressTab();
  await frameWith(r, has("[enter] jump  " + tail));
  r.t.mockInput.pressTab();
  await frameWith(r, has("[enter] jump  [z] sleep"));
  r.t.mockInput.pressTab();
  await frameWith(r, has("[enter] jump  " + tail));
  await done(r);
});

test("w wakes an Aeon", async () => {
  const s = aeonState();
  s.aeons = s.aeons!.map((a) => ({ ...a, state: "sleeping" }));
  const r = await rig(s);
  r.t.mockInput.pressTab();
  await frameWith(r, has("[w]ake  " + tail));
  r.t.mockInput.pressKey("w");
  await until(() => r.fake.commands.length === 1);
  expect(r.fake.commands[0]).toEqual({ wake_aeon: { aeon: "horos" } });
  await frameWith(r, has("Waking Horos."));
  await done(r);
});

test("selecting an Aeon's ask keeps the detail box on an Archon", async () => {
  const r = await rig(aeonState());
  r.t.mockInput.pressArrow("down"); // ask 41
  const f = await frameWith(r, has("[enter] jump  [d]ismiss"));
  expect(f).toContain("SABAOTH");
  expect(f).not.toContain("HOROS");
  await done(r);
});

test("a click selects an Aeon", async () => {
  const r = await rig(aeonState());
  const f = await frameWith(r, has("AEONS"));
  const lines = f.split("\n");
  const top = lines.findIndex((l) => l.includes("AEONS"));
  const end = lines.findIndex((l) => l.includes("ARCHONS"));
  const y = lines.findIndex((l, i) => i > top && i < end && l.includes(STAR + " Horos"));
  expect(y).toBeGreaterThan(top);
  const x = Bun.stringWidth(lines[y]!.slice(0, lines[y]!.indexOf(STAR + " Horos"))) + 2;
  await r.t.mockMouse.click(x, y);
  await frameWith(r, has("[enter] jump  " + tail));
  await done(r);
});

// ---- approvals ----------------------------------------------------------------

test("an approval ask shows its tag and keys", async () => {
  const r = await rig(approvalState());
  const f = await frameWith(r, has("approval"));
  expect(f).toContain("[a]pprove  [d]eny  [enter] jump");
  await done(r);
});

test("a opens approve with the request's conditions; enter sends it", async () => {
  const r = await rig(approvalState());
  await frameWith(r, has("approval"));
  r.t.mockInput.pressKey("a");
  const f = await frameWith(r, has("Approve · Sabaoth"));
  expect(f).toContain("[x] CI green");
  expect(f).toContain("[x] reviewed");
  expect(f).toContain("[x] mergeable");
  r.t.mockInput.pressEnter();
  await until(() => r.fake.commands.length === 1);
  expect(r.fake.commands[0]).toEqual({ approval_decide: { ask: 60, approve: true, conditions: ["ci", "reviewed", "mergeable"] } });
  await frameWith(r, has("Approved Sabaoth."));
  await done(r);
});

test("space toggles the focused condition, tab moves, typing is the note", async () => {
  const r = await rig(approvalState());
  await frameWith(r, has("approval"));
  r.t.mockInput.pressKey("a");
  await frameWith(r, has("Approve · Sabaoth"));
  r.t.mockInput.pressKey(" ");
  await frameWith(r, has("[ ] CI green"));
  r.t.mockInput.pressTab();
  r.t.mockInput.pressKey(" ");
  await frameWith(r, has("[ ] reviewed"));
  await r.t.mockInput.typeText("ship it");
  const f = await frameWith(r, has("Note: ship it"));
  expect(f).toContain("[x] mergeable");
  r.t.mockInput.pressEnter();
  await until(() => r.fake.commands.length === 1);
  expect(r.fake.commands[0]).toEqual({ approval_decide: { ask: 60, approve: true, conditions: ["mergeable"], note: "ship it" } });
  await done(r);
});

test("d opens deny; enter sends the reason, blank leaves it out", async () => {
  const r = await rig(approvalState());
  await frameWith(r, has("approval"));
  r.t.mockInput.pressKey("d");
  await frameWith(r, has("Deny · Sabaoth"));
  await r.t.mockInput.typeText("wrong branch");
  r.t.mockInput.pressEnter();
  await until(() => r.fake.commands.length === 1);
  expect(r.fake.commands[0]).toEqual({ approval_decide: { ask: 60, approve: false, reason: "wrong branch" } });
  await frameWith(r, has("Denied Sabaoth."));
  r.fake.commands.length = 0;
  r.t.mockInput.pressKey("d");
  await frameWith(r, has("Deny · Sabaoth"));
  r.t.mockInput.pressEnter();
  await until(() => r.fake.commands.length === 1);
  expect(r.fake.commands[0]).toEqual({ approval_decide: { ask: 60, approve: false } });
  await done(r);
});

test("a non-merge request has no conditions to send or show", async () => {
  const s = approvalState();
  s.requests = [mergeRequest({ kind: "comment", conditions: [], summary: "comment on acme/widgets#12", display: "comment on acme/widgets#12\n\nGood catch." })];
  const r = await rig(s);
  await frameWith(r, has("approval"));
  r.t.mockInput.pressKey("a");
  const f = await frameWith(r, has("Approve · Sabaoth"));
  expect(f).not.toContain("CI green");
  await r.t.mockInput.typeText("ok go");
  r.t.mockInput.pressEnter();
  await until(() => r.fake.commands.length === 1);
  expect(r.fake.commands[0]).toEqual({ approval_decide: { ask: 60, approve: true, note: "ok go" } });
  await done(r);
});

test("the approve dialog at 40 columns shows the body's first lines and what is below", async () => {
  const r = await rig(approvalState(), { width: 40, height: 18 });
  await frameWith(r, has("approval"));
  r.t.mockInput.pressKey("a");
  const f = await frameWith(r, has("Approve · Sabaoth"));
  const rows = f.split("\n");
  expect(rows.every((l) => Bun.stringWidth(l) <= 40)).toBe(true);
  expect(f).toContain("squash acme/widgets#12");
  expect(f).toMatch(/↓ \d+ more/);
  expect(f).toContain("Merge when:");
  expect(f).toContain("Enter approves");
  r.t.mockInput.pressArrow("down");
  r.t.mockInput.pressArrow("down");
  const g = await frameWith(r, (x) => x.includes("↑ 2 more"));
  expect(g).not.toContain("squash acme/widgets#12");
  await done(r);
});

test("a re-approval shows what is new above the request", async () => {
  const s = approvalState();
  s.requests = [mergeRequest({ detail: "2 new commits since 3f2a9c1\n9be01d4 Fix flaky upload test" })];
  const r = await rig(s);
  await frameWith(r, has("approval"));
  r.t.mockInput.pressKey("a");
  const f = await frameWith(r, has("Approve again · Sabaoth"));
  expect(f).toContain("New since you approved:");
  expect(f).toContain("9be01d4 Fix flaky upload test");
  await done(r);
});

test("the APPROVED block lists merges waiting, and is absent without one", async () => {
  const r = await rig(approvedState());
  const f = await frameWith(r, has("APPROVED"));
  expect(f).toMatch(/Sabaoth +acme\/widgets #12 merge +waits on: ci, reviewed/);
  expect(f).toMatch(/Iao +acme\/widgets #15 merge +queued/);
  await done(r);
  const r2 = await rig(sketchState());
  expect(await frameWith(r2, has("Sabaoth"))).not.toContain("APPROVED");
  await done(r2);
});

test("the ask under an approve dialog closing closes the dialog", async () => {
  const r = await rig(approvalState());
  await frameWith(r, has("approval"));
  r.t.mockInput.pressKey("a");
  await frameWith(r, has("Approve · Sabaoth"));
  r.fake.setState({ ...sketchState(), seq: 90, asks: [] });
  const f = await frameWith(r, has("That ask was closed."));
  expect(f).not.toContain("Approve · Sabaoth");
  await done(r);
});

test("the deny dialog at 40 columns", async () => {
  const r = await rig(approvalState(), { width: 40, height: 18 });
  await frameWith(r, has("approval"));
  r.t.mockInput.pressKey("d");
  const f = await frameWith(r, has("Deny · Sabaoth"));
  expect(f.split("\n").every((l) => Bun.stringWidth(l) <= 40)).toBe(true);
  expect(f).toContain("squash acme/widgets#12");
  expect(f).toContain("Reason (optional):");
  expect(f).toContain("Enter denies");
  await done(r);
});

test("the APPROVED block fits a short terminal", async () => {
  const s = approvedState();
  s.requests = [s.requests![0]!];
  const r = await rig(s, { width: 40, height: 20 });
  const f = await frameWith(r, has("APPROVED"));
  const rows = f.replace(/\n$/, "").split("\n");
  expect(rows).toHaveLength(20);
  expect(rows.every((l) => Bun.stringWidth(l) <= 40)).toBe(true);
  expect(f).toContain("waits on: ci");
  expect(f).toContain("[k]amea"); // the key bar still shows below it
  expect(f).toContain("ARCHONS");
  await done(r);
});

test("an APPROVED row shows its request number and can be revoked", async () => {
  const r = await rig(approvedState());
  const f = await frameWith(r, has("APPROVED"));
  expect(f).toMatch(/Sabaoth +acme\/widgets #12 merge +waits on: ci, reviewed +request 8/);
  expect(f).toMatch(/Iao +acme\/widgets #15 merge +queued +request 9/);
  // Tab through ARCHONS to APPROVED, then revoke the first row.
  for (let i = 0; i < 4 && !(await (async () => { await r.t.renderOnce(); return r.t.captureCharFrame().includes("[r]evoke"); })()); i++) {
    r.t.mockInput.pressTab();
    await Bun.sleep(30);
  }
  const g = await frameWith(r, has("[r]evoke"));
  expect(g).toContain("[r]evoke");
  r.t.mockInput.pressKey("r");
  await frameWith(r, has("Revoke request 8?"));
  r.t.mockInput.pressEnter();
  await frameWith(r, (x) => x.includes("Revoked request 8."));
  expect(r.fake.commands[0]).toEqual({ approval_withdraw: { request: 8 } });
  await done(r);
});
