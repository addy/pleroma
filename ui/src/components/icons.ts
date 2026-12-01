/**
 * Every Nerd Font glyph the pane draws, by meaning, with its colour (docs/superpowers/specs/2026-11-29-pane-icons-design.md).
 * Each one is one column wide and in Nerd Fonts 3.4.0, the icon font Rex falls back to on every device.
 * Glyphs are written as code points: the private-use characters are invisible in most editors.
 */
import { toneOf, type Engine } from "../format";
import { kameaPalette, toneColor, ui } from "./theme";

export interface Icon { glyph: string; color: string }

const g = (cp: number) => String.fromCodePoint(cp);

const ENGINE: Record<Engine, Icon> = {
  // md-asterisk. Claude's own logo, cod-claude (U+EC82), replaces it once Rex's built-in icon font is
  // Nerd Fonts 3.5 or newer; the swap also changes the 3.4.0 list in icons.test.ts.
  claude: { glyph: g(0xF06C4), color: kameaPalette.ember },
};

const STATE: Record<string, string> = {
  asking: g(0xF1738), // md-chat_question
  starting: g(0xF14DE), // md-rocket_launch
  working: g(0xF0493), // md-cog
  waiting: g(0xF051F), // md-timer_sand
  idle: g(0xF0176), // md-coffee
  in_review: g(0xF0208), // md-eye
  blocked: g(0xF0029), // md-alert_octagon
  lost: g(0xF0029),
  pausing: g(0xF03E5), // md-pause_circle
  paused: g(0xF03E5),
  sleeping_requested: g(0xF04B2), // md-sleep
  sleeping: g(0xF04B2),
  done: g(0xF05E0), // md-check_circle
  failed: g(0xF0159), // md-close_circle
  retired: g(0xF003C), // md-archive
};
const OTHER_STATE = g(0xF02D7); // md-help_circle

const ASK: Record<"question" | "stuck" | "alert" | "approval", Icon> = {
  question: { glyph: g(0xF1738), color: toneColor.asking }, // md-chat_question
  stuck: { glyph: g(0xF0E47), color: toneColor.alarm }, // md-hand_back_right
  alert: { glyph: g(0xF0029), color: toneColor.alarm }, // md-alert_octagon
  approval: { glyph: g(0xF0565), color: toneColor.asking }, // md-shield_check
};

const LINK: Record<"live" | "connecting" | "down", Icon> = {
  live: { glyph: g(0xF0318), color: toneColor.working }, // md-lan_connect
  connecting: { glyph: g(0xF031A), color: toneColor.waiting }, // md-lan_pending
  down: { glyph: g(0xF0319), color: toneColor.alarm }, // md-lan_disconnect
};

const CODEX: Record<string, Icon> = {
  note: { glyph: g(0xF039E), color: ui.dim }, // md-note_text
  decision: { glyph: g(0xF029B), color: kameaPalette.gold }, // md-gavel
  result: { glyph: g(0xF023C), color: toneColor.working }, // md-flag_checkered
  checkpoint: { glyph: g(0xF00C0), color: toneColor.waiting }, // md-bookmark
  files: { glyph: g(0xF0222), color: ui.text }, // md-file_multiple
  genesis: { glyph: g(0xF1741), color: kameaPalette.gold }, // md-star_shooting
  oracle: { glyph: g(0xF0B2F), color: toneColor.review }, // md-crystal_ball
};

export const mark = {
  goal: { glyph: g(0xF08C9), color: kameaPalette.gold }, // md-bullseye_arrow
  finished: { glyph: g(0xF05E0), color: ui.dim }, // md-check_circle
  unread: { glyph: g(0xF01EE), color: toneColor.asking }, // md-email
  moreUp: { glyph: g(0xF0143), color: ui.dim }, // md-chevron_up
  moreDown: { glyph: g(0xF0140), color: ui.dim }, // md-chevron_down
  asks: g(0xF1738), // md-chat_question, in the ASKS box title
  segEnd: g(0xE0B0), // pl-left_hard_divider, ends a header segment
  capLeft: g(0xE0B6), // ple-left_half_circle_thick, opens the link pill
  capRight: g(0xE0B4), // ple-right_half_circle_thick, closes it
  aeon: g(0xF0AE2), // md-star_four_points, before an Aeon's name (its tab title has it too)
} as const satisfies { goal: Icon; finished: Icon; unread: Icon; moreUp: Icon; moreDown: Icon; asks: string; segEnd: string; capLeft: string; capRight: string; aeon: string };

export const engineIcon = (e: Engine): Icon => ENGINE[e];

/** The state's icon in its word's colour; a state this build doesn't know gets md-help_circle. */
export const stateIcon = (state: string): Icon => ({ glyph: STATE[state] ?? OTHER_STATE, color: toneColor[toneOf(state)] });

export const askIcon = (tag: "question" | "stuck" | "alert" | "approval"): Icon => ASK[tag];

export const linkIcon = (kind: "live" | "connecting" | "down"): Icon => LINK[kind];

/** null for a kind this build doesn't know: the pane leaves two spaces. */
export const codexIcon = (kind: string): Icon | null => CODEX[kind] ?? null;

export const ALL_GLYPHS: readonly string[] = [
  ...Object.values(ENGINE).map((i) => i.glyph),
  ...Object.values(STATE),
  OTHER_STATE,
  ...Object.values(ASK).map((i) => i.glyph),
  ...Object.values(LINK).map((i) => i.glyph),
  ...Object.values(CODEX).map((i) => i.glyph),
  mark.goal.glyph, mark.finished.glyph, mark.unread.glyph, mark.moreUp.glyph, mark.moreDown.glyph,
  mark.asks, mark.segEnd, mark.capLeft, mark.capRight, mark.aeon,
];
