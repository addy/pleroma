import { expect, test } from "bun:test";
import { ALL_GLYPHS, askIcon, codexIcon, engineIcon, linkIcon, mark, stateIcon } from "./icons";
import { kameaPalette, toneColor, ui } from "./theme";
import { toneOf } from "../format";

const cp = (g: string) => g.codePointAt(0)!;
// Verified present in Rex's built-in Symbols Nerd Font 3.4.0 on 2026-11-29 (the spec's table).
// A glyph outside this list (e.g. cod-claude, U+EC82, 3.5+) is a deliberate change to this test.
const NERD_3_4_0 = new Set([0xF06C4, 0xF1738, 0xF14DE, 0xF0493, 0xF051F, 0xF0176, 0xF0208, 0xF0029,
  0xF03E5, 0xF04B2, 0xF05E0, 0xF0159, 0xF003C, 0xF02D7, 0xF0E47, 0xF0318, 0xF031A, 0xF0319, 0xF08C9, 0xF039E,
  0xF029B, 0xF023C, 0xF00C0, 0xF0222, 0xF1741, 0xF0B2F, 0xF0143, 0xF0140, 0xF01EE, 0xE0B0, 0xE0B6, 0xE0B4, 0xF0565, 0xF0AE2]);

test("every glyph is one column and in Nerd Fonts 3.4.0", () => {
  expect(ALL_GLYPHS.length).toBeGreaterThan(0);
  for (const g of ALL_GLYPHS) {
    expect(Bun.stringWidth(g)).toBe(1);
    expect(NERD_3_4_0.has(cp(g))).toBe(true);
  }
});

test("states", () => {
  const want: Record<string, number> = { asking: 0xF1738, starting: 0xF14DE, working: 0xF0493, waiting: 0xF051F,
    idle: 0xF0176, in_review: 0xF0208, blocked: 0xF0029, lost: 0xF0029, pausing: 0xF03E5, paused: 0xF03E5,
    sleeping_requested: 0xF04B2, sleeping: 0xF04B2, done: 0xF05E0, failed: 0xF0159, retired: 0xF003C, hibernating: 0xF02D7 };
  for (const [s, c] of Object.entries(want)) {
    expect(cp(stateIcon(s).glyph)).toBe(c);
    expect(stateIcon(s).color).toBe(toneColor[toneOf(s)]);
  }
});

test("engines", () => {
  expect(engineIcon("claude")).toEqual({ glyph: String.fromCodePoint(0xF06C4), color: kameaPalette.ember });
});

test("ask tags", () => {
  expect(askIcon("question")).toEqual({ glyph: String.fromCodePoint(0xF1738), color: toneColor.asking });
  expect(askIcon("stuck")).toEqual({ glyph: String.fromCodePoint(0xF0E47), color: toneColor.alarm });
  expect(askIcon("alert")).toEqual({ glyph: String.fromCodePoint(0xF0029), color: toneColor.alarm });
});

test("an approval ask has its own glyph, not the done check", () => {
  expect(askIcon("approval")).toEqual({ glyph: String.fromCodePoint(0xF0565), color: toneColor.asking });
  expect(askIcon("approval").glyph).not.toBe(stateIcon("done").glyph);
  expect(askIcon("approval").glyph).not.toBe(mark.finished.glyph);
});

test("link", () => {
  expect(linkIcon("live")).toEqual({ glyph: String.fromCodePoint(0xF0318), color: toneColor.working });
  expect(linkIcon("connecting")).toEqual({ glyph: String.fromCodePoint(0xF031A), color: toneColor.waiting });
  expect(linkIcon("down")).toEqual({ glyph: String.fromCodePoint(0xF0319), color: toneColor.alarm });
});

test("codex kinds", () => {
  const want: Array<[string, number, string]> = [
    ["note", 0xF039E, ui.dim], ["decision", 0xF029B, kameaPalette.gold], ["result", 0xF023C, toneColor.working],
    ["checkpoint", 0xF00C0, toneColor.waiting], ["files", 0xF0222, ui.text], ["genesis", 0xF1741, kameaPalette.gold],
    ["oracle", 0xF0B2F, toneColor.review],
  ];
  for (const [kind, c, color] of want) expect(codexIcon(kind)).toEqual({ glyph: String.fromCodePoint(c), color });
  expect(codexIcon("mystery")).toBeNull();
});

test("marks", () => {
  expect(mark.goal).toEqual({ glyph: String.fromCodePoint(0xF08C9), color: kameaPalette.gold });
  expect(mark.finished).toEqual({ glyph: String.fromCodePoint(0xF05E0), color: ui.dim });
  expect(mark.unread).toEqual({ glyph: String.fromCodePoint(0xF01EE), color: toneColor.asking });
  expect(mark.moreUp).toEqual({ glyph: String.fromCodePoint(0xF0143), color: ui.dim });
  expect(mark.moreDown).toEqual({ glyph: String.fromCodePoint(0xF0140), color: ui.dim });
  expect(cp(mark.asks)).toBe(0xF1738);
  expect(cp(mark.aeon)).toBe(0xF0AE2); // md-star_four_points, before an Aeon's name
  expect(cp(mark.segEnd)).toBe(0xE0B0);
  expect(cp(mark.capLeft)).toBe(0xE0B6);
  expect(cp(mark.capRight)).toBe(0xE0B4);
});
