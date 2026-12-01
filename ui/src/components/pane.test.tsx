import { test, expect } from "bun:test";
import { resolve } from "node:path";
import { act } from "react";
import { RGBA } from "@opentui/core";
import { testRender } from "@opentui/react/test-utils";
import { approveBody, Pane, type PaneProps, type Selection } from "./pane";
import { buildKameaView, buildView, type ViewModel } from "../view";
import { kameaPalette, toneColor, ui } from "./theme";
import { askIcon, codexIcon, engineIcon, linkIcon, mark, stateIcon } from "./icons";
import { parseKamea } from "../api/validate";
import { sketchState, emptyState, crowdedState, longState, phoneState, sleepyState, tightState, aeonState, reviewState, T0 } from "../../dev/fixtures";
import { defaultHarnessesView } from "../../dev/fake-server";
import { phoneView } from "../../dev/phone-view";
import type { Kamea, StateView } from "../api/types";

const STAR = String.fromCodePoint(0xF0AE2); // md-star_four_points: an Aeon

const KEYS = "[enter] jump  [a]nswer  [k]amea  [s]ummon  [?] help";
const CONTRACT_K_PATH = resolve(import.meta.dir, "../../../pleroma/test/fixtures/kamea/contract-k.json");

function props(s: StateView, over: Partial<PaneProps> = {}, selectedArchon: string | null = null): PaneProps {
  return {
    view: buildView(s, T0, selectedArchon, 0),
    link: { kind: "live" },
    stale: false,
    selection: { focus: "asks", ask: s.asks[0]?.seq ?? null, row: null },
    note: null,
    busy: null,
    overlay: null,
    keyBar: KEYS,
    onSelect: () => {},
    ...over,
  };
}

type Setup = Awaited<ReturnType<typeof testRender>>;
async function draw(p: PaneProps, width: number, height: number): Promise<Setup> {
  let t!: Setup;
  await act(async () => {
    t = await testRender(<Pane {...p} />, { width, height });
  });
  await act(async () => {
    await t.renderOnce();
  });
  return t;
}
async function close(t: Setup) {
  await act(async () => {
    t.renderer.destroy();
  });
}
const lines = (f: string) => f.split("\n");
const C = engineIcon("claude").glyph;
const live = linkIcon("live").glyph, down = linkIcon("down").glyph;
/** The cell column of needle in line: icons outside the BMP count 2 in indexOf but take 1 cell. */
const colOf = (line: string, needle: string) => Bun.stringWidth(line.slice(0, line.indexOf(needle)));
const rowOf = (f: string, needle: string) => lines(f).findIndex((l) => l.includes(needle));

test("the sketch at 120x30", async () => {
  const t = await draw(props(sketchState()), 120, 30);
  const f = t.captureCharFrame();
  for (const s of [
    "PLEROMA", "3 archons · 4 familiars · 1 ask", `${live} live`, "ASKS", "Which auth provider: Clerk or Auth.js?",
    `${C} Sabaoth`, `├ ${C} fix-auth`, `└ ${C} tests`, `${stateIcon("asking").glyph} asking`, `${mark.goal.glyph} ship the login redesign`, `${C} SABAOTH`, `${codexIcon("decision")!.glyph} decision`, "12:01", "keep existing session", "[s]ummon",
  ]) expect(f).toContain(s);
  expect(rowOf(f, "ARCHONS")).toBe(rowOf(f, "SABAOTH"));
  expect(f).toMatchSnapshot();
  await close(t);
});

test("80x24 stacks the detail", async () => {
  const t = await draw(props(sketchState()), 80, 24);
  const f = t.captureCharFrame();
  expect(rowOf(f, "SABAOTH")).toBeGreaterThan(rowOf(f, `${C} Horaios`));
  await close(t);
});

test("40x12 drops the detail and keeps the counts", async () => {
  const t = await draw(props(sketchState()), 40, 12);
  const f = t.captureCharFrame();
  expect(f).not.toContain("ship the login redesign");
  expect(f).toContain("3 archons");
  await close(t);
});

test("crowded text never wraps", async () => {
  const t = await draw(props(crowdedState()), 60, 20);
  const f = t.captureCharFrame();
  for (const l of lines(f)) expect(Bun.stringWidth(l)).toBeLessThanOrEqual(60);
  const q = lines(f).find((l) => l.includes("QQQQ"));
  expect(q).toBeDefined();
  expect(q!.trimEnd().replace(/[│ ]+$/, "").endsWith("…")).toBe(true);
  expect(f).toContain("天照 🌞");
  await close(t);
});

test("a resize redraws", async () => {
  const t = await draw(props(sketchState()), 120, 30);
  await act(async () => {
    t.resize(50, 15);
    await t.renderOnce();
  });
  for (const l of lines(t.captureCharFrame())) expect(Bun.stringWidth(l)).toBeLessThanOrEqual(50);
  await close(t);
});

test("long lists scroll", async () => {
  const s = crowdedState();
  let t = await draw(props(s), 80, 24);
  let f = t.captureCharFrame();
  const top = rowOf(f, "ASKS");
  const bottom = lines(f).findIndex((l, i) => i > top && l.startsWith("╰"));
  expect(bottom).toBeGreaterThan(top);
  expect(bottom - top + 1).toBeLessThanOrEqual(Math.floor(24 * 0.4));
  expect(f).toMatch(new RegExp(mark.moreDown.glyph + " \\d+ more", "u"));
  expect(f).toContain("PLEROMA");
  expect(f).toContain("[s]ummon");
  await close(t);

  const last: Selection = { focus: "archons", ask: null, row: "a:amaterasu" };
  t = await draw(props(s, { selection: last }, "amaterasu"), 80, 24);
  f = t.captureCharFrame();
  expect(f).toContain(`${C} 天照 🌞`);
  expect(f).toMatch(new RegExp(mark.moreUp.glyph + " \\d+ more", "u"));
  expect(f).toContain("PLEROMA");
  expect(f).toContain("[s]ummon");
  await close(t);
});

test("down and stale", async () => {
  const t = await draw(props(sketchState(), { link: { kind: "down", reason: "not_running", message: "Pleroma isn't running." }, stale: true }), 120, 30);
  const f = t.captureCharFrame();
  expect(f).toContain(`${down} Pleroma isn't running.`);
  expect(f).toContain("stale");
  expect(f).toContain(`${C} Sabaoth`);
  await close(t);
});

test("no Archons yet", async () => {
  const t = await draw(props(emptyState()), 120, 30);
  const f = t.captureCharFrame();
  expect(f).toContain("No Archons yet. Press s to summon one.");
  expect(f).toContain("No open asks.");
  await close(t);
});

test("busy and notes", async () => {
  let t = await draw(props(sketchState(), { busy: "Jumping to Sabaoth… 3s" }), 120, 30);
  expect(t.captureCharFrame()).toContain("Jumping to Sabaoth… 3s");
  await close(t);
  t = await draw(props(sketchState(), { note: { tone: "warn", text: "Remote Control is off." } }), 120, 30);
  expect(t.captureCharFrame()).toContain("Remote Control is off.");
  await close(t);
});

test("each overlay draws", async () => {
  let t = await draw(props(sketchState(), { overlay: { kind: "help" } }), 120, 30);
  let f = t.captureCharFrame();
  for (const k of ["Tab", "Enter", "answer", "dismiss", "pause", "resume", "summon", "wake", "sleep everything", "retire", "Kamea", "quit", "Esc"]) expect(f).toContain(k);
  await close(t);

  t = await draw(props(sketchState(), { overlay: { kind: "dialog", dialog: { kind: "answer", ask: 40, archonName: "Sabaoth", question: "Which auth provider: Clerk or Auth.js?", choices: ["Clerk", "Auth.js"], text: "Cle" } } }), 120, 30);
  f = t.captureCharFrame();
  expect(f).toContain("Answer Sabaoth");
  expect(f).toContain("Clerk · Auth.js");
  expect(f).toContain("> Cle");
  await close(t);

  t = await draw(props(sketchState(), { overlay: { kind: "dialog", dialog: { kind: "summon", field: 1, name: "", goal: "fix", cwd: "" } } }), 120, 30);
  f = t.captureCharFrame();
  for (const k of ["name (optional)", "goal", "folder"]) expect(f).toContain(k);
  await close(t);

  t = await draw(props(sketchState(), { overlay: { kind: "dialog", dialog: { kind: "confirm", title: "Sleep everything?", body: "Every Archon sleeps and every Familiar pauses.", summary: null } } }), 120, 30);
  f = t.captureCharFrame();
  expect(f).toContain("Sleep everything?");
  expect(f).toContain("Every Archon sleeps and every Familiar pauses.");
  await close(t);
});

test("a click selects", async () => {
  let got: Selection | null = null;
  const t = await draw(props(sketchState(), { onSelect: (s) => (got = s) }), 120, 30);
  const f = t.captureCharFrame();
  const y = rowOf(f, `${C} tests`);
  const line = lines(f)[y]!;
  const x = colOf(line, `${C} tests`) + 2;
  await act(async () => {
    await t.mockMouse.click(x, y);
    await t.renderOnce();
  });
  expect(got).toMatchObject({ focus: "archons", row: "f:sabaoth/tests" });
  await close(t);
});

const answerOverlay = (question: string, text: string): PaneProps["overlay"] =>
  ({ kind: "dialog", dialog: { kind: "answer", ask: 40, archonName: "Sabaoth", question, choices: [], text } });

test("a long question wraps and keeps its end", async () => {
  const q = ("Before I change the session middleware I need to know many things about the login. ".repeat(4) + "so which provider do we ship: Clerk or Auth.js?").slice(0, 300);
  expect(q.length).toBe(300);
  const t = await draw(props(sketchState(), { overlay: answerOverlay(q, "") }), 120, 30);
  const f = t.captureCharFrame();
  expect(f).toContain(q.slice(-25));
  await close(t);
  // Past four lines the last one ends in an ellipsis.
  const long = "word ".repeat(200);
  const u = await draw(props(sketchState(), { overlay: answerOverlay(long, "") }), 80, 30);
  expect(u.captureCharFrame()).toMatch(/\w…\s*│/);
  await close(u);
});

test("a long typed answer shows its newest characters and the cursor", async () => {
  const text = "a".repeat(150) + "THE-END-1234";
  const t = await draw(props(sketchState(), { overlay: answerOverlay("Which?", text) }), 80, 30);
  const f = t.captureCharFrame();
  expect(f).toContain("…" + "a".repeat(5));
  expect(f).toContain("THE-END-1234█");
  for (const l of lines(f)) expect(Bun.stringWidth(l)).toBeLessThanOrEqual(80);
  await close(t);
});

test("summon and retire fields show their tails too", async () => {
  const goal = "g".repeat(200) + "GOAL-END";
  let t = await draw(props(sketchState(), { overlay: { kind: "dialog", dialog: { kind: "summon", field: 1, name: "", goal, cwd: "C:\\" + "d".repeat(200) + "DIR-END" } } }), 80, 30);
  let f = t.captureCharFrame();
  expect(f).toContain("GOAL-END█");
  expect(f).toContain("DIR-END");
  await close(t);
  t = await draw(props(sketchState(), { overlay: { kind: "dialog", dialog: { kind: "confirm", title: "Retire Horaios?", body: "It stops.", summary: "s".repeat(200) + "SUM-END" } } }), 80, 30);
  f = t.captureCharFrame();
  expect(f).toContain("SUM-END█");
  await close(t);
});

test("a narrow header keeps the link mark and cuts the counts", async () => {
  let t = await draw(props(sketchState()), 40, 12);
  expect(lines(t.captureCharFrame())[0]).toContain(`${live} live`);
  expect(lines(t.captureCharFrame())[0]).not.toContain(mark.segEnd);
  await close(t);
  t = await draw(props(sketchState(), { link: { kind: "down", reason: "not_running", message: "Pleroma isn't running." } }), 40, 12);
  const h = lines(t.captureCharFrame())[0]!;
  expect(h).toContain(`${down} Pleroma isn't running.`);
  expect(h).toContain("PLEROMA");
  await close(t);
});

test("the wide header is a tab and a pill", async () => {
  const t = await draw(props(sketchState()), 120, 30);
  const h = lines(t.captureCharFrame())[0]!;
  expect(h).toContain(" PLEROMA " + mark.segEnd);
  expect(h).toContain(mark.capLeft + `${live} live` + mark.capRight);
  const title = spanAt(t, colOf(h, "PLEROMA"), 0);
  expect(JSON.stringify(title?.bg)).toBe(JSON.stringify(RGBA.fromHex(ui.accent)));
  expect(JSON.stringify(title?.fg)).toBe(JSON.stringify(RGBA.fromHex(kameaPalette.obsidian)));
  expect(JSON.stringify(spanAt(t, colOf(h, "live"), 0)?.bg)).toBe(JSON.stringify(RGBA.fromHex(toneColor.working)));
  await close(t);
});

test("a long down message keeps the whole pill at 60 columns", async () => {
  const message = "Pleroma sent a reply the pane can't read (reply).";
  const t = await draw(props(sketchState(), { link: { kind: "down", reason: "bad_reply", message } }), 60, 20);
  const h = lines(t.captureCharFrame())[0]!;
  expect(Bun.stringWidth(h)).toBeLessThanOrEqual(60);
  expect(h).toContain(down + " " + message);
  await close(t);
});

test("wide ask rows lead with the logo and the kind icon", async () => {
  let t = await draw(props(sketchState()), 120, 30);
  let f = t.captureCharFrame();
  let line = lines(f)[rowOf(f, "Which auth provider")]!;
  expect(line).toContain(`▌ ${C} Sabaoth`);
  expect(line).toContain(`${askIcon("question").glyph} question`);
  await close(t);
  t = await draw(props(phoneState()), 120, 30);
  f = t.captureCharFrame();
  line = lines(f)[rowOf(f, "approve Bash")]!;
  expect(line).toContain(`${askIcon("stuck").glyph} stuck`);
  expect(line).toContain(`${C} Ailoaios`);
  await close(t);
});

test("narrow ask rows keep today's shape", async () => {
  const t = await draw(props(sketchState()), 48, 30);
  const f = t.captureCharFrame();
  const line = lines(f)[rowOf(f, "▌ Sabaoth")]!;
  expect(line).toBeDefined();
  expect(line).not.toContain(C);
  expect(line).toContain("question");
  expect(line).not.toContain(askIcon("question").glyph);
  await close(t);
});

test("boxes are rounded and titled", async () => {
  for (const [w, h] of [[120, 30], [48, 30]] as const) {
    const t = await draw(props(sketchState()), w, h);
    const f = t.captureCharFrame();
    expect(f).toContain(`╭─ ${mark.asks} ASKS `);
    expect(f).toContain("╭─ ARCHONS ");
    expect(f).not.toContain("┌");
    for (const l of lines(f).filter((l) => l.startsWith("╭"))) {
      expect(Bun.stringWidth(l)).toBe(w);
      expect(l.endsWith("╮")).toBe(true);
    }
    await close(t);
  }
});

test("the detail box counts the finished", async () => {
  const t = await draw(props(phoneState(), {}, "ailoaios"), 120, 30);
  const f = t.captureCharFrame();
  expect(f).toContain(`${C} AILOAIOS`);
  // Once in the Archon list, once in the detail box.
  expect(f.split(`${mark.finished.glyph} 1 finished`).length - 1).toBe(2);
  await close(t);
});

test("codex kinds get their icon and colour", async () => {
  const s = sketchState();
  s.archons[0]!.codex.push({ seq: 37, ts: T0 - 30_000, agent: "sabaoth", kind: "mystery", text: "an unknown kind" });
  const t = await draw(props(s), 120, 30);
  const f = t.captureCharFrame();
  const dy = rowOf(f, "keep existing session");
  const dl = lines(f)[dy]!;
  expect(JSON.stringify(spanAt(t, colOf(dl, "decision"), dy)?.fg)).toBe(JSON.stringify(RGBA.fromHex(kameaPalette.gold)));
  const ml = lines(f)[rowOf(f, "an unknown kind")]!;
  expect(ml).toContain("  mystery");
  expect(colOf(ml, "an unknown kind")).toBe(colOf(dl, "keep existing session"));
  await close(t);
});

test("a real bad-reply message keeps both pill caps from 60 to 76 columns", async () => {
  const message = "Pleroma sent a reply the pane can't read (archons[0].familiars[1].state).";
  for (let w = 60; w <= 76; w++) {
    const t = await draw(props(sketchState(), { link: { kind: "down", reason: "bad_reply", message } }), w, 20);
    const h = lines(t.captureCharFrame())[0]!;
    expect(Bun.stringWidth(h)).toBeLessThanOrEqual(w);
    expect(h).toContain(mark.capLeft + down + " Pleroma sent");
    expect(h.trimEnd().endsWith(mark.capRight)).toBe(true);
    await close(t);
  }
});

test("the API tally in the header and the cost at 120 columns", async () => {
  const t = await draw(props(sketchState()), 120, 30);
  const f = t.captureCharFrame();
  const h = lines(f)[0]!;
  expect(h).toContain(" 3 archons · 4 familiars · 1 ask " + mark.segEnd + "  API Nov $12.40/$100");
  expect(h).toContain(mark.capLeft + `${live} live` + mark.capRight);
  expect(Bun.stringWidth(h)).toBeLessThanOrEqual(120);
  const y = rowOf(f, `└ ${C} paid `);
  expect(y).toBeGreaterThan(-1);
  // The list row has no " $" by the name: the cost comes last.
  expect(lines(f)[y]).not.toContain("paid $");
  expect(lines(f)[y]).toMatch(new RegExp(`paused +\\$1\\.23 `));
  expect(f).not.toContain("docs $");
  expect(JSON.stringify(spanAt(t, colOf(h, "API Nov"), 0)?.fg)).toBe(JSON.stringify(RGBA.fromHex(ui.dim)));
  expect(JSON.stringify(spanAt(t, colOf(h, "API Nov"), 0)?.bg)).not.toBe(JSON.stringify(RGBA.fromHex(ui.panel)));
  await close(t);
});

test("a used-up budget shows the tally in the alarm colour", async () => {
  const s = sketchState();
  s.api = { ...s.api!, spent_usd: 100.4 };
  const t = await draw(props(s), 120, 30);
  const h = lines(t.captureCharFrame())[0]!;
  expect(h).toContain("API Nov $100.40/$100");
  expect(JSON.stringify(spanAt(t, colOf(h, "API Nov"), 0)?.fg)).toBe(JSON.stringify(RGBA.fromHex(toneColor.alarm)));
  await close(t);
});

test("the header drops the tally before it cuts the counts, either side of 60 columns", async () => {
  for (const w of [59, 60, 74]) {
    const t = await draw(props(sketchState()), w, 20);
    const h = lines(t.captureCharFrame())[0]!;
    expect(h).toContain("3 archons · 4 familiars · 1 ask");
    expect(h).toContain(`${live} live`);
    expect(h).not.toContain("API");
    await close(t);
  }
});

test("below 60 columns the header never shows the tally, even with short counts", async () => {
  const s = sketchState();
  s.archons = s.archons.slice(0, 1);
  s.archons[0]!.familiars = [];
  s.asks = [];
  const t = await draw(props(s), 59, 20);
  const h = lines(t.captureCharFrame())[0]!;
  expect(h).toContain("PLEROMA  1 archon · 0 familiars · 0 asks");
  expect(h).not.toContain("API");
  await close(t);
});

test("a server month name with a control character stays on one line", async () => {
  const s = sketchState();
  s.api = { ...s.api!, month: "bad", month_name: String.fromCharCode(7) + "ecember" };
  const t = await draw(props(s), 120, 30);
  const h = lines(t.captureCharFrame())[0]!;
  expect(h).toContain("API  ec $12.40/$100");
  await close(t);
});

test("the detail marks an API Familiar with $ after its name", async () => {
  const t = await draw(props(sketchState(), {}, "horaios"), 120, 30);
  const f = t.captureCharFrame();
  const rows = lines(f).filter((l) => l.includes(`${C} paid $`));
  expect(rows.length).toBe(1); // its detail line; the list row ends with the cost instead
  expect(rows[0]!.split("││")[1]).toContain(`${C} paid $`);
  await close(t);
});

/** state with the API module on and every live Familiar billed, the widest names included. */
function allBilled(s: StateView): StateView {
  s.api = { month: "2026-11", month_name: "November", spent_usd: 12.4, budget_usd: 100, key: true };
  for (const a of s.archons) a.familiars = a.familiars.map((f) => ({ ...f, billing: "api", api_cost_usd: 12.34 }));
  return s;
}

test("an API Familiar's cost shows after its envelope only when the whole row fits", async () => {
  const s = allBilled(phoneState());
  let t = await draw(props(s), 120, 30);
  let f = t.captureCharFrame();
  // At 120 the list is about 48 wide: audit-pii's row has no room for its cost after the envelope, so the row is as without the module.
  const listPart = lines(f)[rowOf(f, "audit-pii")]!.split("││")[0]!;
  expect(listPart).toContain(mark.unread.glyph + "1");
  expect(listPart).not.toContain("$");
  await close(t);
  t = await draw(props(s), 80, 30);
  f = t.captureCharFrame();
  expect(lines(f)[rowOf(f, "audit-pii")]).toMatch(new RegExp(mark.unread.glyph + "1  \\$12\\.34 "));
  expect(lines(f)[rowOf(f, "schema-migration")]).toContain("$12.34");
  await close(t);
});

test("with every Familiar on the API the list loses nothing the module-off list shows, at every width", async () => {
  const misses: string[] = [];
  const widths = [...Array.from({ length: 20 }, (_, i) => 40 + i), 60, 64, 70, 80, 99, 100, 110, 120];
  for (const [name, mk] of Object.entries(SWEEP_FIXTURES)) {
    for (const w of widths) {
      const offState = mk();
      delete offState.api;
      for (const a of offState.archons) a.familiars = a.familiars.filter((x) => x.billing === undefined);
      const onState = allBilled(structuredClone(offState));
      const pOff = props(offState), pOn = props(onState);
      let t = await draw(pOff, w, 60);
      const was = phoneView(t.captureCharFrame(), pOff.view);
      await close(t);
      t = await draw(pOn, w, 60);
      const f = t.captureCharFrame();
      await close(t);
      if (lines(f).some((l) => Bun.stringWidth(l) > w)) misses.push(`${name}@${w}: a line is wider than the pane`);
      const now = phoneView(f, pOn.view);
      for (const [rk, tokens] of Object.entries(was.rows)) {
        for (const tok of tokens) if (!now.rows[rk]?.includes(tok)) misses.push(`${name}@${w} ${rk}: lost "${tok}"`);
      }
      for (const [seq, a] of Object.entries(was.asks)) {
        const n = now.asks[+seq];
        if (a.tag && !n?.tag) misses.push(`${name}@${w} ask ${seq}: lost its tag`);
        if ((n?.chars ?? 0) < a.chars) misses.push(`${name}@${w} ask ${seq}: ${n?.chars ?? 0} of ${a.chars} characters`);
      }
    }
  }
  expect(misses).toEqual([]);
});

/** The sketch as pane-icons drew it: no tally and no API Familiar. */
function moduleOff(): StateView {
  const s = sketchState();
  delete s.api;
  for (const a of s.archons) a.familiars = a.familiars.filter((x) => x.billing === undefined);
  return s;
}

test("without the module the header has no tally and no row has $", async () => {
  const t = await draw(props(moduleOff()), 120, 30);
  const f = t.captureCharFrame();
  expect(f).not.toContain("API");
  expect(f).not.toContain("$");
  await close(t);
});

test("without the module the pane draws as pane-icons drew it", async () => {
  for (const [w, h] of [[120, 30], [80, 24], [48, 30]] as const) {
    const t = await draw(props(moduleOff()), w, h);
    expect(t.captureCharFrame()).toMatchSnapshot();
    await close(t);
  }
});

test("stale dims the asks and the detail", async () => {
  const fgOf = async (stale: boolean, needle: string) => {
    const t = await draw(props(sketchState(), { stale }), 120, 30);
    const f = t.captureCharFrame();
    const y = rowOf(f, needle);
    const x = colOf(lines(f)[y]!, needle);
    const line = t.captureSpans().lines[y]!;
    let pos = 0;
    let fg = "";
    for (const s of line.spans) {
      if (x >= pos && x < pos + s.width) fg = JSON.stringify(s.fg);
      pos += s.width;
    }
    await close(t);
    return fg;
  };
  for (const needle of ["Which auth provider", "keep existing session"]) {
    expect(await fgOf(true, needle)).not.toBe(await fgOf(false, needle));
  }
});

test("clicks are ignored while an overlay is open", async () => {
  let got: Selection | null = null;
  const t = await draw(props(sketchState(), { onSelect: (s) => (got = s), overlay: { kind: "help" } }), 120, 30);
  const f = t.captureCharFrame();
  const y = rowOf(f, `${C} Iao`);
  expect(y).toBeGreaterThan(-1);
  const line = lines(f)[y]!;
  await act(async () => {
    await t.mockMouse.click(colOf(line, `${C} Iao`) + 2, y);
    await t.renderOnce();
  });
  expect(got).toBeNull();
  await close(t);
});

function spanAt(t: Setup, x: number, y: number) {
  const line = t.captureSpans().lines[y]!;
  let pos = 0;
  for (const s of line.spans) {
    if (x >= pos && x < pos + s.width) return s;
    pos += s.width;
  }
  return null;
}

test("kamea view at 120x30 from contract K fixture", async () => {
  const k = parseKamea(await Bun.file(CONTRACT_K_PATH).json());
  const kv = buildKameaView(k);
  const t = await draw(props(sketchState(), { kamea: { kind: "ready", kamea: kv } }), 120, 30);
  const f = t.captureCharFrame();
  for (const s of [
    "SABAOTH · KAMEA", `${C} SABAOTH · KAMEA`, "saturn 3×3 · magic 15 · r90 · cast (os_fallback)",
    "‹5›", "(2)", "████", "cols", "harmonic", "magic line: row 2",
    "Ship the smallest slice that proves the idea.", "Stop polishing what nobody reads.",
    "sigil", "attractor", "void", "archon", "claude", "custom",
  ]) expect(f).toContain(s);
  expect(f).not.toContain("keep existing session");

  // Verify brand palette tokens on rendered spans.
  const r0 = rowOf(f, "3•");
  const l0 = lines(f)[r0]!;
  expect(JSON.stringify(spanAt(t, colOf(l0, "8"), r0)?.fg)).toBe(JSON.stringify(RGBA.fromHex(kameaPalette.gold)));
  expect(JSON.stringify(spanAt(t, colOf(l0, "3•") + 1, r0)?.fg)).toBe(JSON.stringify(RGBA.fromHex(kameaPalette.ember)));
  expect(JSON.stringify(spanAt(t, colOf(l0, "4•") + 1, r0)?.fg)).toBe(JSON.stringify(RGBA.fromHex(kameaPalette.amethyst)));

  const r1 = rowOf(f, "‹5›");
  const l1 = lines(f)[r1]!;
  const att = spanAt(t, colOf(l1, "‹5›") + 1, r1);
  expect(JSON.stringify(att?.fg)).toBe(JSON.stringify(RGBA.fromHex(kameaPalette.obsidian)));
  expect(JSON.stringify(att?.bg)).toBe(JSON.stringify(RGBA.fromHex(kameaPalette.gold)));
  expect(JSON.stringify(spanAt(t, colOf(l1, "1•") + 1, r1)?.fg)).toBe(JSON.stringify(RGBA.fromHex(kameaPalette.gold)));

  expect(f).toMatchSnapshot();
  await close(t);
});

test("kamea view with no genesis yet shows base square and dim line", async () => {
  const base = parseKamea(await Bun.file(CONTRACT_K_PATH).json());
  const k: Kamea = {
    ...base, transform: null, genesis: null, cast: null, strokes: [],
    balance: { rows: [0, 0, 0], cols: [0, 0, 0], harmony: 0, word: "forming" },
  };
  const t = await draw(props(sketchState(), { kamea: { kind: "ready", kamea: buildKameaView(k) } }), 120, 30);
  const f = t.captureCharFrame();
  expect(f).toContain("no genesis yet");
  expect(f).toContain("8");
  expect(f).toContain("5");
  expect(f).not.toContain("harmony:");
  const ry = rowOf(f, "no genesis yet");
  const rl = lines(f)[ry]!;
  expect(JSON.stringify(spanAt(t, colOf(rl, "no genesis yet"), ry)?.fg)).toBe(JSON.stringify(RGBA.fromHex(ui.dim)));
  const r0 = rowOf(f, " 8 ");
  const l0 = lines(f)[r0]!;
  expect(JSON.stringify(spanAt(t, colOf(l0, "8"), r0)?.fg)).toBe(JSON.stringify(RGBA.fromHex(kameaPalette.parchment)));
  await close(t);
});

test("kamea view degrades to square and harmony word when space is short", async () => {
  const kv = buildKameaView(parseKamea(await Bun.file(CONTRACT_K_PATH).json()));
  for (const [w, h] of [[80, 24], [60, 16]] as const) {
    const t = await draw(props(sketchState(), { kamea: { kind: "ready", kamea: kv } }), w, h);
    const f = t.captureCharFrame();
    for (const l of lines(f)) expect(Bun.stringWidth(l)).toBeLessThanOrEqual(w);
    expect(f).toContain("‹5›");
    expect(f).toContain("harmonic");
    await close(t);
  }
});

test("kamea view loading and error states", async () => {
  let t = await draw(props(sketchState(), { kamea: { kind: "loading" } }), 120, 30);
  expect(t.captureCharFrame()).toContain("loading kamea…");
  await close(t);
  t = await draw(props(sketchState(), { kamea: { kind: "error", message: "No such Archon." } }), 120, 30);
  expect(t.captureCharFrame()).toContain("No such Archon.");
  await close(t);
});

test("custom harness Archon and Familiar render their glyph and harness name", async () => {
  const s = sketchState();
  s.archons[0] = {
    ...s.archons[0]!,
    kind: "custom",
    harness: "copilot",
    glyph: "◈",
    familiars: [
      { ...s.archons[0]!.familiars[0]!, kind: "custom", harness: "mybot", glyph: "⚡" },
    ],
  };
  const t = await draw(props(s), 120, 30);
  const f = t.captureCharFrame();
  expect(f).toContain("◈ Sabaoth");
  expect(f).toContain("◈ SABAOTH");
  expect(f).toContain("copilot · 1 fam");
  expect(f).toContain("└ ⚡ fix-auth");
  expect(f).toContain("mybot");
  const ay = rowOf(f, "◈ Sabaoth");
  expect(JSON.stringify(spanAt(t, colOf(lines(f)[ay]!, "◈"), ay)?.fg)).toBe(JSON.stringify(RGBA.fromHex(kameaPalette.amethyst)));
  await close(t);
});

test("harnesses overlay renders rows, statuses, default tag, and handles row clicks", async () => {
  const hv = defaultHarnessesView();
  let clicked = -1;
  const t = await draw(
    props(sketchState(), {
      overlay: {
        kind: "harnesses",
        loading: false,
        busy: false,
        error: null,
        defaultAgent: hv.default_agent,
        harnesses: hv.harnesses,
        selected: 1,
      },
      onHarnessClick: (i) => { clicked = i; },
    }),
    120,
    30,
  );
  const f = t.captureCharFrame();
  for (const s of ["HARNESSES", "claude", "[built-in]", "● ready", "(default)", "▶ copilot ◈", "[+ add]", "codex", "○ not found"]) {
    expect(f).toContain(s);
  }
  const y = rowOf(f, "▶ copilot ◈");
  expect(y).toBeGreaterThan(-1);
  const line = lines(f)[y]!;
  const x = Bun.stringWidth(line.slice(0, line.indexOf("▶ copilot ◈"))) + 2;
  await act(async () => {
    await t.mockMouse.click(x, y);
    await t.renderOnce();
  });
  expect(clicked).toBe(1);
  await close(t);
});

test("add_harness dialog and summon agent field render cleanly", async () => {
  let t = await draw(
    props(sketchState(), { overlay: { kind: "dialog", dialog: { kind: "add_harness", field: 1, name: "mybot", cmd: "mybot -i {prompt}" } } }),
    120,
    30,
  );
  let f = t.captureCharFrame();
  expect(f).toContain("Add Custom Harness");
  expect(f).toContain("name: mybot");
  expect(f).toContain("command: mybot -i {prompt}█");
  await close(t);

  t = await draw(
    props(sketchState(), { overlay: { kind: "dialog", dialog: { kind: "summon", field: 3, name: "", goal: "ship", cwd: "/repo", agent: "copilot" } } }),
    120,
    30,
  );
  f = t.captureCharFrame();
  expect(f).toContain("agent (optional): copilot█");
  await close(t);
});

const STATES = ["asking", "starting", "working", "waiting", "idle", "in_review", "blocked", "lost", "pausing", "paused",
  "sleeping_requested", "sleeping", "done", "failed", "retired", "hibernating"];

test("every state shows its icon beside its word", async () => {
  for (const st of STATES) {
    const s = sketchState();
    s.archons[2]!.state = st;
    const t = await draw(props(s), 120, 30);
    expect(t.captureCharFrame()).toContain(`${stateIcon(st).glyph} ${st.replace(/_/g, " ")}`);
    await close(t);
  }
});

test("a tight Archon row closes its gaps rather than lose text", async () => {
  let t = await draw(props(tightState()), 48, 20);
  let f = t.captureCharFrame();
  let line = lines(f)[rowOf(f, `${C} Sabaoth`)]!;
  expect(line).toContain("2 fam");
  expect(line).toContain(mark.unread.glyph + "3");
  expect(line).not.toContain("…");
  await close(t);
  t = await draw(props(sketchState()), 48, 20);
  f = t.captureCharFrame();
  line = lines(f)[rowOf(f, `${C} Sabaoth`)]!;
  expect(colOf(line, "2 fam")).toBe(28);
  await close(t);
});

// ---- phone width ------------------------------------------------------------

/** Recorded from the pane as it was before the icons (Task 2 of the pane icons plan). Never edit it to make a later change pass. */
const PHONE_BASELINE: Record<string, ReturnType<typeof phoneView>> = {
  sketch: {"rows":{"a:sabaoth":["Sabaoth","asking","2 fam"],"f:sabaoth/fix-auth":["fix-auth","working"],"f:sabaoth/tests":["tests","waiting","1"],"a:iao":["Iao","waiting","2 fam"],"f:iao/schema":["schema","working"],"f:iao/docs":["docs","working"],"a:horaios":["Horaios","sleeping"]},"asks":{"40":{"tag":true,"chars":16}}},
  crowded: {"rows":{"a:sabaoth":["Sabaoth","asking","1 fam"],"f:sabaoth/job1":["job1","working","1"],"x:sabaoth":["1 finished"],"a:iao":["Iao","waiting","2 fam"],"f:iao/job1":["job1","working","1"],"f:iao/job2":["job2","waiting"],"x:iao":["1 finished"],"a:horaios":["Horaios","working","1 fam"],"f:horaios/job2":["job2","working"],"x:horaios":["1 finished"],"a:adonai":["Adonai","asking","1 fam"],"f:adonai/job1":["job1","working","1"],"x:adonai":["1 finished"],"a:eloai":["Eloai","waiting","2 fam"],"f:eloai/job1":["job1","waiting","1"],"f:eloai/job2":["job2","working"],"a:astaphaios":["Astaphaios","idle","1 fam"],"f:astaphaios/job1":["job1","working","1"],"a:amaterasu":["天照 🌞","sleeping"]},"asks":{"50":{"tag":true,"chars":13},"51":{"tag":true,"chars":13},"52":{"tag":true,"chars":12},"53":{"tag":true,"chars":13},"54":{"tag":true,"chars":13},"55":{"tag":true,"chars":13},"56":{"tag":true,"chars":13},"57":{"tag":true,"chars":13},"58":{"tag":true,"chars":13}}},
  phone: {"rows":{"a:ailoaios":["Ailoaios","working"],"f:ailoaios/audit-pii":["audit-pii","paused"],"f:ailoaios/schema-migration":["schema-migration","in review"],"x:ailoaios":["1 finished"],"a:horaios":["Horaios","sleeping requested"]},"asks":{"70":{"tag":true,"chars":15}}},
  tight: {"rows":{"a:sabaoth":["Sabaoth","working","2 fam","3"],"f:sabaoth/session-middleware":["session-middleware","in review"],"f:sabaoth/tests":["tests","waiting"]},"asks":{}},
};

/** What the pane showed in full before the icons, at widths 40–59, 100 and 110, recorded from 484eb4b with dev/phone-view.ts. Never re-record it from a later pane. */
const SWEEP_PATH = resolve(import.meta.dir, "../../dev/phone-sweep.json");
const SWEEP_FIXTURES: Record<string, () => StateView> = {
  sketch: () => sketchState(), crowded: () => crowdedState(), phone: () => phoneState(), tight: () => tightState(), sleepy: () => sleepyState(), long: () => longState(),
};

test("narrow lists keep everything the old pane showed in full, at every width", async () => {
  const sweep: Record<string, ReturnType<typeof phoneView>> = await Bun.file(SWEEP_PATH).json();
  const misses: string[] = [];
  for (const [key, was] of Object.entries(sweep)) {
    const [name, ws] = key.split("@");
    const w = Number(ws);
    const p = props(SWEEP_FIXTURES[name!]!());
    const t = await draw(p, w, 60);
    const f = t.captureCharFrame();
    if (lines(f).some((l) => Bun.stringWidth(l) > w)) misses.push(`${key}: a line is wider than the pane`);
    const now = phoneView(f, p.view);
    for (const [rk, tokens] of Object.entries(was.rows)) {
      for (const tok of tokens) if (!now.rows[rk]?.includes(tok)) misses.push(`${key} ${rk}: lost "${tok}"`);
    }
    for (const [seq, a] of Object.entries(was.asks)) {
      // From 60 columns the spec adds the logo and kind icon to ask rows, which may cost the text a few characters.
      if (w >= 60) continue;
      const n = now.asks[+seq];
      if (a.tag && !n?.tag) misses.push(`${key} ask ${seq}: lost its tag`);
      if ((n?.chars ?? 0) < a.chars) misses.push(`${key} ask ${seq}: ${n?.chars ?? 0} of ${a.chars} characters`);
    }
    await close(t);
  }
  expect(misses).toEqual([]);
});

test("phone width keeps everything today shows in full", async () => {
  for (const [name, s] of [["sketch", sketchState()], ["crowded", crowdedState()], ["phone", phoneState()], ["tight", tightState()]] as const) {
    const p = props(s);
    const t = await draw(p, 48, 60);
    const f = t.captureCharFrame();
    for (const l of lines(f)) expect(Bun.stringWidth(l)).toBeLessThanOrEqual(48);
    const now = phoneView(f, p.view);
    const was = PHONE_BASELINE[name];
    if (!was) { console.log(name, JSON.stringify(now)); throw new Error("record PHONE_BASELINE." + name); }
    for (const [key, tokens] of Object.entries(was.rows)) for (const tok of tokens) expect(now.rows[key]).toContain(tok);
    for (const [seq, a] of Object.entries(was.asks)) {
      if (a.tag) expect(now.asks[+seq]!.tag).toBe(true);
      expect(now.asks[+seq]!.chars).toBeGreaterThanOrEqual(a.chars);
    }
    await close(t);
  }
});

test("the AEONS block sits between ASKS and ARCHONS", async () => {
  const t = await draw(props(aeonState()), 120, 30);
  const f = t.captureCharFrame();
  for (const s of ["AEONS", STAR + " Horos", "working", "Verifier"]) expect(f).toContain(s);
  expect(rowOf(f, "ASKS")).toBeLessThan(rowOf(f, "AEONS"));
  expect(rowOf(f, "AEONS")).toBeLessThan(rowOf(f, "ARCHONS"));
  expect(lines(f).filter((l) => l.includes(STAR + " Horos")).length).toBe(2); // the ask row and the AEONS row
  await close(t);
  const plain = await draw(props(sketchState()), 120, 30);
  expect(plain.captureCharFrame()).not.toContain("AEONS");
  await close(plain);
});

test("Horos's review line shows inside the AEONS box, with his logo and state icon", async () => {
  const t = await draw(props(reviewState()), 120, 30);
  const f = t.captureCharFrame();
  const top = rowOf(f, "AEONS"), end = rowOf(f, "ARCHONS");
  const row = lines(f).findIndex((l, i) => i > top && i < end && l.includes(STAR + " Horos"));
  expect(row).toBeGreaterThan(top);
  const l = lines(f)[row]!;
  expect(l).toContain("reviewing sabaoth/fix-auth · round 2 · 1 queued");
  expect(l).toContain(`${C} ${STAR} Horos`);
  expect(l).toContain(`${stateIcon("working").glyph} working`);
  await close(t);
});

test("each review phase shows whole on its Familiar's row at 120x30", async () => {
  for (const [review, word] of [["verifying", "verifying"], ["packing", "queued for Horos"], ["queued", "queued for Horos"], ["reviewing", "Horos reviewing"], ["deciding", "awaiting verdict"]] as const) {
    const s = reviewState();
    const fams = s.archons[0]!.familiars;
    const ix = fams.findIndex((x) => x.name === "tests");
    expect(ix).toBeGreaterThan(-1);
    expect(fams[ix]!.unread).toBeGreaterThan(0); // the row with an unread mark is the tighter one
    for (const i of [0, ix]) fams[i] = { ...fams[i]!, review };
    const t = await draw(props(s), 120, 30);
    const f = t.captureCharFrame();
    for (const name of [fams[0]!.name, "tests"]) {
      const l = lines(f).find((x) => x.includes(name) && x.includes(word));
      expect(l, `${review} on ${name}`).toBeDefined();
    }
    await close(t);
  }
});

test("the approve dialog shows the body exactly: indentation, tabs, CRs and hidden characters", () => {
  const d = { kind: "approve" as const, ask: 1, archonName: "A", title: "T", body: "  indented\n\tTabbed\r\nz\u{200B}w \u{202E}rtl", merge: false, conditions: { ci: false, reviewed: false, mergeable: false }, note: "", scroll: 0 };
  expect(approveBody(d, 40)).toEqual(["  indented", "⇥Tabbed␍", "z\\u{200B}w \\u{202E}rtl"]);
  // A long line is cut at the width, never reflowed over its indentation.
  const long = { ...d, body: "    " + "x".repeat(30) };
  expect(approveBody(long, 20).map((l) => l.length)).toEqual([20, 14]);
  expect(approveBody(long, 20)[0]!.startsWith("    x")).toBe(true);
});
