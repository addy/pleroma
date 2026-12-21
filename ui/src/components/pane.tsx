/**
 * The Pleroma pane: drawing only, no state and no keys (Task 6 of the P5 plan).
 * Every server string is cleaned and cut to its column by display width, so nothing wraps.
 */
import { TextAttributes } from "@opentui/core";
import { useTerminalDimensions } from "@opentui/react";
import type { ReactNode } from "react";
import type { HarnessInfo } from "../api/types";
import type { Link } from "../store";
import type { AeonRow, AskRow, Detail, KameaAgentKind, KameaView, Row, ViewModel } from "../view";
import { fit, visible, type Engine, type Tone } from "../format";
import { askIcon, codexIcon, engineIcon, linkIcon, mark, stateIcon, type Icon } from "./icons";
import { kameaPalette, noteColor, toneColor, ui } from "./theme";

export type Focus = "asks" | "aeons" | "approved" | "archons";
export interface Selection { focus: Focus; ask: number | null /* AskRow.seq */; row: string | null /* Row.key */; aeon?: string | null /* AeonRow.key */; approved?: string | null /* ApprovedRow.key */ }
export type Note = { tone: "info" | "warn" | "error"; text: string } | null;
export type Dialog =
  | { kind: "answer"; ask: number; archonName: string; question: string; choices: string[]; text: string }
  | { kind: "summon"; field: 0 | 1 | 2 | 3; name: string; goal: string; cwd: string; agent?: string }
  | { kind: "add_harness"; field: 0 | 1; name: string; cmd: string }
  | { kind: "confirm"; title: string; body: string; summary: string | null }
  | { kind: "approve"; ask: number; archonName: string; title: string; body: string; merge: boolean;
      conditions: { ci: boolean; reviewed: boolean; mergeable: boolean }; note: string; scroll: number;
      /** Which of the three conditions space toggles (0-2); 3 is the note, where space types. Absent is the first. */
      focus?: number }
  | { kind: "deny"; ask: number; archonName: string; title: string; reason: string };
export interface HarnessesOverlay {
  kind: "harnesses";
  loading: boolean;
  busy: boolean;
  error: string | null;
  defaultAgent: string;
  defaultFamiliar?: string;
  defaultAeon?: string;
  harnesses: HarnessInfo[];
  selected: number;
}
export type Overlay = { kind: "help" } | { kind: "dialog"; dialog: Dialog } | HarnessesOverlay | null;
export type KameaPanelState =
  | { kind: "loading" }
  | { kind: "error"; message: string }
  | { kind: "ready"; kamea: KameaView };
export interface PaneProps {
  view: ViewModel; link: Link; stale: boolean; selection: Selection; note: Note; busy: string | null; overlay: Overlay;
  kamea?: KameaPanelState | null;
  keyBar: string;                          // from actions.keyBarFor (Task 7)
  onSelect: (next: Selection) => void;     // a mouse click on a row
  onHarnessClick?: (index: number) => void; // a mouse click on a harness row
}

// ---- lines ------------------------------------------------------------------

interface Seg { t: string; fg?: string; bg?: string; bold?: boolean }

const width = (s: string) => Bun.stringWidth(s);
/** Server or typed text on one line: controls become spaces (format.fit), nothing cut. */
const clean = (s: string) => fit(s, Number.MAX_SAFE_INTEGER);
const padTo = (s: string, w: number) => s + " ".repeat(Math.max(0, w - width(s)));

/** Cuts segments to w columns, ending in "…" when cut; pads to w when pad is set. */
function fitSegs(segs: Seg[], w: number, pad = false): Seg[] {
  const total = segs.reduce((n, s) => n + width(s.t), 0);
  if (total <= w) return pad && total < w ? [...segs, { t: " ".repeat(w - total) }] : segs;
  const out: Seg[] = [];
  let left = Math.max(0, w - 1);
  for (const s of segs) {
    if (left <= 0) break;
    const sw = width(s.t);
    if (sw <= left) {
      out.push(s);
      left -= sw;
      continue;
    }
    let cut = "";
    for (const ch of s.t) {
      const cw = width(ch);
      if (cw > left) break;
      cut += ch;
      left -= cw;
    }
    out.push({ ...s, t: cut });
    break;
  }
  out.push({ t: "…", fg: out[out.length - 1]?.fg });
  const used = out.reduce((n, s) => n + width(s.t), 0);
  if (pad && used < w) out.push({ t: " ".repeat(w - used) });
  return out;
}

function Line(p: { segs: Seg[]; width: number; inverse?: boolean; onDown?: () => void }): ReactNode {
  const segs = fitSegs(p.segs, Math.max(0, p.width), p.inverse);
  return (
    <text wrapMode="none" height={1} onMouseDown={p.onDown}>
      {segs.map((s, i) => (
        <span key={i} fg={s.fg ?? ui.text} bg={s.bg} attributes={(s.bold ? TextAttributes.BOLD : 0) | (p.inverse ? TextAttributes.INVERSE : 0)}>
          {s.t}
        </span>
      ))}
    </text>
  );
}

// ---- layout -----------------------------------------------------------------

interface Layout { mode: "side" | "stack" | "solo"; asksInner: number; aeonsH: number; approvedH: number; archonsW: number; archonsH: number; detailW: number; detailH: number }

const APPROVED_MAX = 3;
/** Lines inside the APPROVED box: every row up to three, else three and a "↓ n more"; 0 when nothing waits. */
const approvedInner = (v: ViewModel) => (v.approved.length > APPROVED_MAX ? APPROVED_MAX + 1 : v.approved.length);

/** Call 10: ASKS takes at most 40% of the height; side by side from 100 columns, stacked from 60, no detail below that. */
function layoutFor(W: number, H: number, v: ViewModel): Layout {
  const body = Math.max(0, H - 3); // header, status line, key bar
  const asksInner = Math.min(Math.max(1, v.asks.length), Math.max(1, Math.floor(H * 0.4) - 2));
  const aeonsH = v.aeons.length > 0 ? v.aeons.length + 2 : 0;
  const approvedH = approvedInner(v) > 0 ? approvedInner(v) + 2 : 0;
  const rest = Math.max(3, body - (asksInner + 2) - aeonsH - approvedH - (v.idle.length > 0 ? 1 : 0));
  if (v.detail && W >= 100) {
    const aw = Math.max(36, Math.floor(W * 0.42));
    return { mode: "side", asksInner, aeonsH, approvedH, archonsW: aw, archonsH: rest, detailW: W - aw, detailH: rest };
  }
  if (v.detail && W >= 60) {
    const ah = Math.ceil(rest * 0.55);
    if (rest - ah >= 3) return { mode: "stack", asksInner, aeonsH, approvedH, archonsW: W, archonsH: ah, detailW: W, detailH: rest - ah };
  }
  return { mode: "solo", asksInner, aeonsH, approvedH, archonsW: W, archonsH: rest, detailW: 0, detailH: 0 };
}

/** The slice of items that keeps items[sel] in view within cap lines, counting the "↑/↓ n more" lines. */
export function windowed<T>(items: T[], sel: number, cap: number): { items: T[]; above: number; below: number } {
  const n = items.length;
  if (n <= cap) return { items, above: 0, below: 0 };
  const s = Math.max(0, Math.min(sel, n - 1));
  if (cap < 3) return { items: items.slice(s, s + Math.max(1, cap)), above: 0, below: 0 };
  if (s < cap - 1) return { items: items.slice(0, cap - 1), above: 0, below: n - (cap - 1) };
  if (s >= n - (cap - 1)) return { items: items.slice(n - (cap - 1)), above: n - (cap - 1), below: 0 };
  const k = cap - 2;
  const start = Math.max(1, Math.min(n - k, s - Math.floor(k / 2)));
  return { items: items.slice(start, start + k), above: start, below: n - start - k };
}

const more = (n: number, up: boolean): Seg[] => [{ t: (up ? mark.moreUp : mark.moreDown).glyph + " " + n + " more", fg: ui.dim }];
const stateWord = (s: string) => clean(s.replace(/_/g, " "));
const dimmed = (segs: Seg[], stale: boolean): Seg[] => (stale ? segs.map((s) => ({ ...s, fg: ui.dim, bg: undefined })) : segs);

/** The last characters of text that fit in w columns, led by "…" when cut. */
function tailOf(text: string, w: number): string {
  if (w <= 0) return "";
  if (width(text) <= w) return text;
  const chars = [...text];
  let out = "";
  let used = 1; // the "…"
  for (let i = chars.length - 1; i >= 0; i--) {
    const cw = width(chars[i]!);
    if (used + cw > w) break;
    out = chars[i] + out;
    used += cw;
  }
  return "…" + out;
}

/** Words wrapped to w columns over at most max lines; the last line is cut with "…" when text is left over. */
function wrapText(text: string, w: number, max: number): string[] {
  const lines: string[] = [];
  let cur = "";
  for (const word of text.split(/ +/)) {
    let wd = word;
    while (width(wd) > w) {
      if (cur) { lines.push(cur); cur = ""; }
      let head = "";
      for (const ch of wd) {
        if (width(head + ch) > w) break;
        head += ch;
      }
      if (head === "") head = [...wd][0]!;
      lines.push(head);
      wd = wd.slice(head.length);
    }
    if (!cur) cur = wd;
    else if (width(cur + " " + wd) <= w) cur += " " + wd;
    else { lines.push(cur); cur = wd; }
  }
  if (cur || lines.length === 0) lines.push(cur);
  if (lines.length <= max) return lines;
  const kept = lines.slice(0, max);
  let last = kept[max - 1]!;
  while (last && width(last) + 1 > w) last = [...last].slice(0, -1).join("");
  kept[max - 1] = last + "…";
  return kept;
}

// ---- parts ------------------------------------------------------------------

/** Below 60 columns a flat line as before; from 60 a PLEROMA tab, the counts, and the link as a pill. The link stays whole: the counts are cut first, then the title. */
function headerSegs(v: ViewModel, link: Link, W: number): Seg[] {
  const icon = linkIcon(link.kind);
  const word = link.kind === "down" ? link.message : link.kind;
  // Below 60 the header is as pane-icons drew it: the API tally never fits whole beside uncut counts there.
  if (W < 60) {
    const linkMark: Seg = { t: icon.glyph + " " + word, fg: icon.color };
    const room = Math.max(0, W - width(linkMark.t) - 2);
    const title = fit("PLEROMA", room);
    const sum = fit("  " + v.summary, Math.max(0, room - width(title)));
    const gap = W - width(title) - width(sum) - width(linkMark.t);
    return [{ t: title, fg: ui.accent, bold: true }, { t: sum }, { t: " ".repeat(Math.max(2, gap)) }, linkMark];
  }
  const ink = kameaPalette.obsidian;
  const pill: Seg[] = [
    { t: mark.capLeft, fg: icon.color },
    // A long message is cut inside the pill, so both caps stay and the "…" shows on the link's colour.
    { t: icon.glyph + " " + fit(word, Math.max(1, W - 8)), fg: ink, bg: icon.color, bold: true },
    { t: mark.capRight, fg: icon.color },
  ];
  let room = Math.max(0, W - segsWidth(pill) - 2);
  const title = fit(" PLEROMA ", Math.max(0, room - 1));
  const head: Seg[] = title ? [{ t: title, fg: ink, bg: ui.accent, bold: true }, { t: mark.segEnd, fg: ui.accent, bg: ui.panel }] : [];
  room -= segsWidth(head);
  const full = " " + v.summary + " ";
  const sum = room >= 3 ? fit(full, room - 1) : "";
  const counts: Seg[] = sum ? [{ t: sum, fg: ui.text, bg: ui.panel }, { t: mark.segEnd, fg: ui.panel }] : [];
  if (head.length > 0 && counts.length === 0) head[1] = { t: mark.segEnd, fg: ui.accent };
  // The API tally comes after the counts' segment, as plain text, and only when it fits whole with the counts uncut.
  const tally: Seg | null = v.api !== null ? { t: "  " + clean(v.api), fg: v.apiOver ? toneColor.alarm : ui.dim } : null;
  const api: Seg[] = tally && sum === full && segsWidth(counts) + width(tally.t) <= room ? [tally] : [];
  const abxSeg: Seg | null = v.abraxas ? { t: "  " + clean(v.abraxas), fg: kameaPalette.gold } : null;
  const abx: Seg[] = abxSeg && sum === full && segsWidth(counts) + segsWidth(api) + width(abxSeg.t) <= room ? [abxSeg] : [];
  const gap = W - segsWidth(head) - segsWidth(counts) - segsWidth(api) - segsWidth(abx) - segsWidth(pill);
  return [...head, ...counts, ...api, ...abx, { t: " ".repeat(Math.max(2, gap)) }, ...pill];
}

const askName = (a: AskRow) => (a.aeon ? mark.aeon + " " : "") + clean(a.archonName);

/** The engine logo, then the name after its star (mark.aeon). */
function aeonLabel(e: AeonRow): string {
  return engineIcon(e.engine).glyph + " " + mark.aeon + " " + clean(e.name);
}

function aeonSegs(e: AeonRow, nameW: number, stateW: number, stale: boolean): Seg[] {
  const logo = engineIcon(e.engine);
  return dimmed([
    { t: logo.glyph + " ", fg: logo.color },
    { t: padTo(mark.aeon + " " + clean(e.name), nameW - width(logo.glyph + " ")) + "  ", bold: true },
    ...stateSegs(e.state, e.tone, stateW, 2),
    { t: clean(e.tail), fg: ui.dim },
  ], stale);
}

function askSegs(a: AskRow, selected: boolean, w: number, nameW: number, stale: boolean, wide: boolean): Seg[] {
  return dimmed(askSegsLive(a, selected, w, nameW, wide), stale);
}

function logoFor(engine: Engine, customMark: string): Icon {
  return customMark ? { glyph: clean(customMark), color: kameaPalette.amethyst } : engineIcon(engine);
}

/** wide (a pane of 60 columns or more) adds the Archon's logo before its name and the kind's icon before the tag. */
function askSegsLive(a: AskRow, selected: boolean, w: number, nameW: number, wide: boolean): Seg[] {
  const logo = logoFor(a.engine, a.mark);
  const kind = askIcon(a.tag);
  const head: Seg[] = [
    { t: selected ? "▌ " : "  ", fg: ui.accent },
    ...(wide ? [{ t: logo.glyph + " ", fg: logo.color }] : []),
    { t: padTo(askName(a), nameW) + "  ", bold: true },
    { t: a.age.padStart(4) + "  ", fg: ui.dim },
    ...(wide ? [{ t: kind.glyph + " ", fg: kind.color }] : []),
    { t: padTo(a.tag, 8) + "  ", fg: a.tag === "question" || a.tag === "approval" ? toneColor.asking : toneColor.alarm },
  ];
  const used = head.reduce((n, s) => n + width(s.t), 0);
  const text = clean(a.text);
  const room = w - used - width(a.keys) - 3;
  if (w >= 96 && room >= 16) {
    const t = fit(text, room);
    return [...head, { t: padTo(t, room) + "   " }, { t: a.keys, fg: ui.dim }];
  }
  return [...head, { t: text }];
}

const segsWidth = (segs: Seg[]) => segs.reduce((n, s) => n + width(s.t), 0);
/** How wide a line's text is without its trailing padding: what must fit for nothing to be cut. */
const shownWidth = (segs: Seg[]) => width(segs.map((s) => s.t).join("").trimEnd());

/** The engine logo (or custom harness glyph) and the name; a child row starts with its tree connector, and the finished row is all dim. */
function labelSegs(r: Row): Seg[] {
  const branch: Seg = { t: r.branch === "last" ? "└ " : "├ ", fg: ui.border };
  if (r.kind === "finished") return [branch, { t: mark.finished.glyph + " " + clean(r.name), fg: ui.dim }];
  const logo = logoFor(r.engine ?? "claude", r.mark);
  const head: Seg = { t: logo.glyph + " ", fg: logo.color };
  return r.kind === "archon" ? [head, { t: clean(r.name), bold: true }] : [branch, head, { t: clean(r.name) }];
}

/** The state's icon (unless icon is false), then its word padded to w and followed by gap spaces. The word is always there. */
function stateSegs(state: string, tone: Tone, w: number, gap = 2, icon = true): Seg[] {
  const i = stateIcon(state);
  return [
    ...(icon ? [{ t: i.glyph + " ", fg: i.color }] : []),
    { t: padTo(stateWord(state), w) + " ".repeat(gap), fg: toneColor[tone], bold: tone === "asking" },
  ];
}

/** Segments without the spaces at their end, so padding past the edge never cuts a line. */
function trimEndSegs(segs: Seg[]): Seg[] {
  const out = [...segs];
  while (out.length > 0) {
    const last = out[out.length - 1]!;
    const t = last.t.trimEnd();
    if (t) { out[out.length - 1] = { ...last, t }; break; }
    out.pop();
  }
  return out;
}

/** aw: the list's width. An API Familiar's cost shows only when its whole row fits in it, so 0 (the default) leaves it out. */
function rowSegs(r: Row, nameW: number, stateW: number, gap: 1 | 2, stale: boolean, icons = true, aw = 0): Seg[] {
  const label = labelSegs(r);
  if (r.kind === "finished") return dimmed(label, stale);
  let segs: Seg[] = [
    ...label,
    { t: " ".repeat(Math.max(0, nameW - segsWidth(label)) + gap) },
    ...stateSegs(r.state, r.tone, stateW, gap, icons),
    ...(r.api ? [] : [{ t: r.tail, fg: ui.dim }]),
  ];
  if (r.unread > 0) segs.push({ t: "  " + mark.unread.glyph + r.unread, fg: mark.unread.color });
  // The cost comes last, after the envelope, and only when the whole row still fits:
  // otherwise the row is the one the pane draws without the API module, so a narrow list never loses text for it.
  if (r.api && r.tail) {
    const withCost = [...segs, { t: (r.unread > 0 ? "  " : "") + r.tail, fg: ui.dim }];
    if (shownWidth(withCost) <= aw) segs = withCost;
  }
  return dimmed(trimEndSegs(segs), stale);
}

/**
 * How the Archon list spends its columns, the same for every row so the columns line up:
 * two spaces between columns, else one when that lets every row fit; else one space when every state word still shows whole;
 * else no state icons, which is the old layout, so a state word the old pane showed is never cut for its icon.
 */
function rowLayout(rows: Row[], nameW: number, stateW: number, aw: number): { gap: 1 | 2; icons: boolean } {
  const widthOf = (r: Row, gap: 1 | 2) => shownWidth(rowSegs(r, nameW, stateW, gap, false));
  for (const gap of [2, 1] as const) if (rows.every((r) => widthOf(r, gap) <= aw)) return { gap, icons: true };
  const stateWhole = (r: Row) => {
    if (r.kind === "finished") return true;
    const end = Math.max(nameW, segsWidth(labelSegs(r))) + 1 + 2 + width(stateWord(r.state));
    return widthOf(r, 1) <= aw ? true : end <= aw - 1; // a cut line ends in "…", which takes the last column
  };
  return rows.every(stateWhole) ? { gap: 1, icons: true } : { gap: 2, icons: false };
}

function detailLines(d: Detail, stale: boolean): Seg[][] {
  return detailLinesLive(d).map((segs) => dimmed(segs, stale));
}

function detailLinesLive(d: Detail): Seg[][] {
  const out: Seg[][] = [[{ t: mark.goal.glyph + " ", fg: mark.goal.color }, { t: d.goal ? clean(d.goal) : "—" }]];
  const label = (f: Detail["familiars"][number]) => clean(f.name) + (f.api ? " $" : "");
  const nameW = Math.min(20, Math.max(0, ...d.familiars.map((f) => width(logoFor(f.engine, f.mark).glyph + " " + label(f)))));
  const stateW = Math.min(18, Math.max(0, ...d.familiars.map((f) => width(stateWord(f.state)))));
  for (const f of d.familiars) {
    const logo = logoFor(f.engine, f.mark);
    out.push([
      { t: logo.glyph + " ", fg: logo.color },
      { t: padTo(label(f), Math.max(0, nameW - width(logo.glyph + " "))) + "  " },
      ...stateSegs(f.state, f.tone, stateW),
      { t: f.age.padStart(4) + "  ", fg: ui.dim },
      { t: clean(f.progress), fg: ui.dim },
    ]);
  }
  if (d.finished > 0) out.push([{ t: mark.finished.glyph + " " + d.finished + " finished", fg: mark.finished.color }]);
  if (d.codex.length > 0) {
    out.push([{ t: "codex", fg: ui.dim }]);
    for (const c of d.codex) {
      // A kind this build doesn't know keeps its word and its column, with two spaces where the icon goes.
      const icon = codexIcon(c.kind);
      out.push([
        { t: " " + c.time + "  ", fg: ui.dim },
        { t: (icon?.glyph ?? " ") + " ", fg: icon?.color },
        { t: padTo(clean(c.kind), 10) + " ", fg: icon?.color ?? ui.accent },
        { t: clean(c.text) },
      ]);
    }
  }
  return out;
}

function strokeColor(kind: KameaAgentKind): string {
  switch (kind) {
    case "claude": return kameaPalette.ember;
    case "custom": return kameaPalette.amethyst;
    case "archon": return kameaPalette.gold;
    default: return kameaPalette.parchment;
  }
}

function harmonyColor(word: string): string {
  switch (word) {
    case "harmonic": return toneColor.working;
    case "drifting": return toneColor.asking;
    case "thrashing": return toneColor.alarm;
    default: return ui.dim;
  }
}

const fmtZ = (z: number) => (z > 0 ? "+" : "") + z.toFixed(2);

function kameaLines(kv: KameaView, innerW: number, innerH: number, stale: boolean): Seg[][] {
  const digits = String(kv.order * kv.order).length;
  const cellW = digits + 3;
  const gridW = kv.order * cellW;
  const showRowBars = kv.hasGenesis && innerW >= gridW + 10 && innerH >= kv.order + 2;

  const squareRows: Seg[][] = kv.cells.map((row, r) => {
    const segs: Seg[] = [];
    for (const cell of row) {
      const num = String(cell.value).padStart(digits, " ");
      const baseFg = cell.inSigil ? kameaPalette.gold : kameaPalette.parchment;
      if (cell.isAttractor) {
        segs.push({ t: `‹${num}›`, fg: kameaPalette.obsidian, bg: kameaPalette.gold, bold: true });
        segs.push(cell.stroke ? { t: "•", fg: strokeColor(cell.stroke.agentKind) } : { t: " " });
      } else if (cell.isVoid) {
        segs.push({ t: "(", fg: ui.dim }, { t: num, fg: baseFg }, { t: ")", fg: ui.dim });
        segs.push(cell.stroke ? { t: "•", fg: strokeColor(cell.stroke.agentKind) } : { t: " " });
      } else {
        segs.push({ t: ` ${num}`, fg: baseFg });
        segs.push(cell.stroke ? { t: "•", fg: strokeColor(cell.stroke.agentKind) } : { t: " " });
        segs.push({ t: " " });
      }
    }
    if (showRowBars) {
      const bar = kv.rowBars[r]!;
      segs.push(
        { t: " │ ", fg: ui.border },
        { t: padTo(bar.rowBar, 4), fg: bar.weight > 0 ? kameaPalette.gold : ui.dim },
        { t: " " + String(bar.weight), fg: ui.dim },
      );
    }
    return segs;
  });

  if (!kv.hasGenesis) {
    if (innerH <= kv.order && squareRows[0]) {
      const inline = squareRows.map((row, i) => (i === 0 ? [...row, { t: "  no genesis yet", fg: ui.dim }] : row));
      return inline.map((s) => dimmed(s, stale));
    }
    const out: Seg[][] = [];
    if (innerH >= kv.order + 2) out.push([{ t: clean(kv.header), fg: ui.dim }]);
    out.push(...squareRows, [{ t: "no genesis yet", fg: ui.dim }]);
    return out.map((s) => dimmed(s, stale));
  }

  const n = kv.order;
  if (innerH <= n && squareRows[0]) {
    const inline = squareRows.map((row, i) => (
      i === 0 ? [...row, { t: "  " + clean(kv.harmonyWord), fg: harmonyColor(kv.harmonyWord), bold: true }] : row
    ));
    return inline.map((s) => dimmed(s, stale));
  }
  if (innerH <= n + 1 || innerW < 28) {
    return [...squareRows, [{ t: clean(kv.harmonyWord), fg: harmonyColor(kv.harmonyWord), bold: true }]].map((s) => dimmed(s, stale));
  }

  const headerLine: Seg[] = [{ t: clean(kv.header), fg: kameaPalette.parchment }];
  const colBarLine: Seg[] = [
    ...kv.colBars.map((bar): Seg => ({
      t: " " + padTo(bar.colGlyph, digits) + "  ",
      fg: bar.weight > 0 ? kameaPalette.gold : ui.dim,
    })),
    { t: " cols", fg: ui.dim },
  ];
  const harmonyLine: Seg[] = [
    { t: "harmony: ", fg: ui.dim },
    { t: clean(kv.harmonyWord), fg: harmonyColor(kv.harmonyWord), bold: true },
    { t: ` (${kv.harmonyPct})`, fg: ui.dim },
    ...(kv.field?.magicLine ? [{ t: " · magic line: ", fg: ui.dim }, { t: clean(kv.field.magicLine), fg: kameaPalette.gold }] : []),
  ];
  const fieldLine: Seg[] | null = kv.field
    ? [
        { t: "attractor ", fg: ui.dim },
        { t: String(kv.field.attractor.value), fg: kameaPalette.gold, bold: true },
        { t: ` (z ${fmtZ(kv.field.attractor.z)})`, fg: ui.dim },
        { t: "  void ", fg: ui.dim },
        { t: String(kv.field.void.value), fg: kameaPalette.parchment },
        { t: ` (z ${fmtZ(kv.field.void.z)})`, fg: ui.dim },
      ]
    : null;
  const readingLines: Seg[][] = kv.field?.reading
    ? [
        [{ t: `‹${kv.field.attractor.value}› `, fg: kameaPalette.gold, bold: true }, { t: clean(kv.field.reading.attractor), fg: kameaPalette.parchment }],
        [{ t: `(${kv.field.void.value}) `, fg: ui.dim }, { t: clean(kv.field.reading.void), fg: ui.dim }],
      ]
    : [];
  const legendLine: Seg[] = [
    { t: "sigil", fg: kameaPalette.gold },
    { t: " · ", fg: ui.dim },
    { t: "‹a›", fg: kameaPalette.obsidian, bg: kameaPalette.gold, bold: true },
    { t: " attractor · ", fg: ui.dim },
    { t: "(v)", fg: ui.dim },
    { t: " void · ", fg: ui.dim },
    { t: "•", fg: kameaPalette.gold },
    { t: " archon ", fg: ui.dim },
    { t: "•", fg: kameaPalette.ember },
    { t: " claude ", fg: ui.dim },
    { t: "•", fg: kameaPalette.amethyst },
    { t: " custom", fg: ui.dim },
  ];

  const out: Seg[][] = [];
  if (innerH < n + 6) {
    if (innerH >= n + 3) out.push(headerLine);
    out.push(...squareRows);
    if (innerH >= n + 4) out.push(colBarLine);
    out.push(harmonyLine);
    if (innerH >= n + 5 && readingLines[0]) out.push(readingLines[0]);
    return out.map((s) => dimmed(s, stale));
  }

  out.push(headerLine);
  if (innerH >= n + 10) out.push([]);
  out.push(...squareRows, colBarLine);
  if (innerH >= n + 11) out.push([]);
  out.push(harmonyLine);
  if (fieldLine) out.push(fieldLine);
  out.push(...readingLines);
  if (innerH >= n + 12) out.push([]);
  out.push(legendLine);
  return out.map((s) => dimmed(s, stale));
}

const HELP: Array<[string, string]> = [
  ["↑ ↓", "move in a list"],
  ["Tab", "switch between ASKS, AEONS and ARCHONS"],
  ["Enter, j", "jump to the agent's tab"],
  ["a", "answer a question"],
  ["d", "dismiss a stuck ask or an alert"],
  ["a, d", "on an approval ask: approve (Enter sends) or deny"],
  ["r", "on an APPROVED merge: revoke it"],
  ["p", "pause a Familiar"],
  ["u", "resume a paused Familiar"],
  ["s", "summon an Archon"],
  ["w", "wake an Archon or an Aeon"],
  ["z", "sleep an Archon"],
  ["Z", "sleep everything"],
  ["r", "retire an Archon"],
  ["k", "toggle the Kamea view"],
  ["h", "manage harnesses (Copilot, Codex, …)"],
  ["?", "this help"],
  ["q, Ctrl+C", "quit"],
  ["Esc", "close a dialog, Kamea, or this help"],
];

interface OverlayLine { segs: Seg[]; inverse?: boolean; onDown?: () => void }
const plain = (segs: Seg[]): OverlayLine => ({ segs });

type ApproveDialog = Extract<Dialog, { kind: "approve" }>;
const CONDITIONS = [["ci", "CI green"], ["reviewed", "reviewed"], ["mergeable", "mergeable"]] as const;

/** The approve dialog's body exactly as it will be sent: indentation kept, tabs, CRs and hidden characters made visible, a long line cut at the box (never reflowed); its lines are scrolled, never cut off. */
export function approveBody(d: ApproveDialog, inner: number): string[] {
  const w = Math.max(10, Math.min(inner, 64));
  return d.body.split("\n").flatMap((l) => {
    const text = visible(l);
    const out: string[] = [];
    let cur = "";
    for (const ch of text) {
      if (cur !== "" && width(cur + ch) > w) { out.push(cur); cur = ""; }
      cur += ch;
    }
    out.push(cur);
    return out;
  });
}

/** How the body's window sits in a terminal of W by H: its line count, how many show at once, and the farthest it scrolls. */
export function approveMetrics(d: ApproveDialog, W: number, H: number): { total: number; shown: number; max: number } {
  const total = approveBody(d, Math.max(1, W - 6)).length;
  const fixed = (d.merge ? 4 : 0) + 1 + (d.merge ? 2 : 1); // the conditions, the note, the hints
  const cap = Math.max(1, Math.min(10, Math.max(1, H - 4) - fixed));
  const shown = total <= cap ? total : Math.max(1, cap - 1); // one line is left for "↓ n more"
  return { total, shown, max: Math.max(0, total - shown) };
}

/** inner is the widest a line can be; typed text shows its tail so the cursor and the newest characters stay in view. */
function overlayContent(
  o: NonNullable<Overlay>,
  inner: number,
  maxLines: number,
  onHarnessClick?: (index: number) => void,
): { title: string; lines: OverlayLine[] } {
  const typed = (prefixW: number, text: string, cursor: boolean) => tailOf(clean(text), inner - prefixW - (cursor ? 1 : 0));
  if (o.kind === "help") {
    return { title: "KEYS", lines: HELP.map(([k, what]) => plain([{ t: padTo(k, 11), fg: ui.accent }, { t: what }])) };
  }
  if (o.kind === "harnesses") {
    if (o.loading && o.harnesses.length === 0) {
      return { title: "HARNESSES", lines: [plain([{ t: "loading harnesses…", fg: ui.dim }]), plain([]), plain([{ t: "Esc closes", fg: ui.dim }])] };
    }
    if (o.error && o.harnesses.length === 0) {
      return { title: "HARNESSES", lines: [plain([{ t: clean(o.error), fg: noteColor.error }]), plain([]), plain([{ t: "Esc closes", fg: ui.dim }])] };
    }
    const labelOf = (h: HarnessInfo) => clean(h.name) + (h.glyph ? " " + clean(h.glyph) : "");
    const nameW = Math.min(18, Math.max(8, ...o.harnesses.map((h) => width(labelOf(h)))));
    const listCap = Math.max(1, maxLines - 4);
    const win = windowed(o.harnesses, o.selected, listCap);
    const lines: OverlayLine[] = [];
    if (win.above > 0) lines.push(plain(more(win.above, true)));
    win.items.forEach((h, i) => {
      const idx = win.above + i;
      const isSel = idx === o.selected;
      const statusText = h.builtin ? "[built-in]" : h.enabled ? "[enabled]" : "[+ add]";
      const statusFg = h.builtin ? ui.dim : h.enabled ? toneColor.working : ui.accent;
      const availText = h.available ? "● ready" : "○ not found";
      const availFg = h.available ? toneColor.working : ui.dim;
      const isDefault = h.name === o.defaultAgent;
      const isFamDefault = o.defaultFamiliar !== undefined && h.name === o.defaultFamiliar;
      const isAeonDefault = o.defaultAeon !== undefined && h.name === o.defaultAeon;
      const roles: string[] = [];
      if (isDefault) roles.push("archon");
      if (isFamDefault) roles.push("familiar");
      if (isAeonDefault) roles.push("aeon");
      const defaultBadge = roles.length === 0
        ? ""
        : (roles.length === 3 || (roles.length === 1 && isDefault && o.defaultFamiliar === undefined && o.defaultAeon === undefined))
          ? "  (default)"
          : "  (" + roles.join(", ") + ")";
      const segs: Seg[] = [
        { t: isSel ? "▶ " : "  ", fg: ui.accent },
        { t: padTo(labelOf(h), nameW) + "  ", bold: isSel || h.enabled },
        { t: padTo(statusText, 10) + "  ", fg: statusFg },
        { t: padTo(availText, 11), fg: availFg },
        ...(defaultBadge ? [{ t: defaultBadge, fg: kameaPalette.gold, bold: true }] : []),
      ];
      lines.push({ segs, inverse: isSel, onDown: onHarnessClick ? () => onHarnessClick(idx) : undefined });
    });
    if (win.below > 0) lines.push(plain(more(win.below, false)));
    const cur = o.harnesses[o.selected];
    lines.push(plain([]));
    if (o.busy) lines.push(plain([{ t: "updating…", fg: toneColor.waiting }]));
    else if (o.error) lines.push(plain([{ t: clean(o.error), fg: noteColor.error }]));
    else if (cur?.description) lines.push(plain([{ t: "  " + clean(cur.description), fg: ui.dim }]));
    lines.push(plain([{ t: "Enter add/remove · d archon · f familiar · v aeon · x remove · a custom · Esc close", fg: ui.dim }]));
    return { title: "HARNESSES", lines };
  }
  const d = o.dialog;
  const cursor: Seg = { t: "█", fg: ui.accent };
  if (d.kind === "approve") {
    const w = Math.max(10, Math.min(inner, 64));
    const { total, shown, max } = approveMetrics(d, inner + 6, maxLines + 4);
    const at = Math.max(0, Math.min(d.scroll, max));
    const body = approveBody(d, inner).slice(at, at + shown);
    const lines: OverlayLine[] = body.map((t) => plain([{ t }]));
    const above = at, below = total - at - shown;
    if (above > 0 || below > 0) {
      const text = [above > 0 ? "↑ " + above + " more" : "", below > 0 ? "↓ " + below + " more" : ""].filter((t) => t).join("  ");
      const col = Math.min(w, Math.max(width(text), ...body.map(width)));
      lines.push(plain([{ t: " ".repeat(Math.max(0, col - width(text))) + text, fg: ui.dim }]));
    }
    const focus = d.focus ?? 0;
    if (d.merge) {
      lines.push(plain([{ t: "Merge when:", fg: ui.dim }]));
      CONDITIONS.forEach(([key, word], i) => lines.push(plain([{ t: focus === i ? "▶ " : "  ", fg: ui.accent }, { t: "[" + (d.conditions[key] ? "x" : " ") + "] " + word }])));
    }
    const mark = d.merge ? (focus === 3 ? "▶ " : "  ") : "";
    lines.push(plain([{ t: mark, fg: ui.accent }, { t: "Note: ", fg: ui.dim }, { t: typed(width(mark) + 6, d.note, true) }, cursor]));
    if (d.merge) lines.push(plain([{ t: "Enter approves · Esc cancels", fg: ui.dim }]), plain([{ t: "Tab · Space toggles · ↑↓ scroll", fg: ui.dim }]));
    else lines.push(plain([{ t: "Enter approves · ↑↓ scroll · Esc", fg: ui.dim }]));
    return { title: clean(d.title) + " · " + clean(d.archonName), lines };
  }
  if (d.kind === "deny") {
    const lines: OverlayLine[] = wrapText(clean(d.title), Math.max(10, Math.min(inner, 64)), 3).map((t) => plain([{ t }]));
    const label = "Reason (optional): ";
    lines.push(plain([]), plain([{ t: label, fg: ui.dim }, { t: typed(width(label), d.reason, true) }, cursor]), plain([]), plain([{ t: "Enter denies · Esc cancels", fg: ui.dim }]));
    return { title: "Deny · " + clean(d.archonName), lines };
  }
  if (d.kind === "answer") {
    const lines: OverlayLine[] = wrapText(clean(d.question), inner, 4).map((t) => plain([{ t }]));
    if (d.choices.length > 0) lines.push(plain([{ t: "choices: ", fg: ui.dim }, { t: d.choices.map(clean).join(" · ") }]));
    lines.push(plain([]), plain([{ t: "> ", fg: ui.accent }, { t: typed(2, d.text, true) }, cursor]), plain([]), plain([{ t: "Enter sends · Esc cancels", fg: ui.dim }]));
    return { title: "Answer " + clean(d.archonName), lines };
  }
  if (d.kind === "summon") {
    const field = (i: 0 | 1 | 2 | 3, label: string, value: string): OverlayLine => plain([
      { t: d.field === i ? "▶ " : "  ", fg: ui.accent },
      { t: label + ": ", fg: ui.dim },
      { t: typed(2 + width(label + ": "), value, d.field === i) },
      ...(d.field === i ? [cursor] : []),
    ]);
    return {
      title: "Summon an Archon",
      lines: [
        field(0, "name (optional)", d.name),
        field(1, "goal", d.goal),
        field(2, "folder", d.cwd),
        field(3, "agent (optional)", d.agent ?? ""),
        plain([]),
        plain([{ t: "Tab next field · Enter summons · Esc cancels", fg: ui.dim }]),
      ],
    };
  }
  if (d.kind === "add_harness") {
    const field = (i: 0 | 1, label: string, value: string): OverlayLine => plain([
      { t: d.field === i ? "▶ " : "  ", fg: ui.accent },
      { t: label + ": ", fg: ui.dim },
      { t: typed(2 + width(label + ": "), value, d.field === i) },
      ...(d.field === i ? [cursor] : []),
    ]);
    return {
      title: "Add Custom Harness",
      lines: [
        field(0, "name", d.name),
        field(1, "command", d.cmd),
        plain([]),
        plain([{ t: "e.g. mybot -i {prompt}", fg: ui.dim }]),
        plain([{ t: "Tab next field · Enter adds · Esc back", fg: ui.dim }]),
      ],
    };
  }
  const lines: OverlayLine[] = [plain([{ t: clean(d.body) }])];
  if (d.summary !== null) lines.push(plain([]), plain([{ t: "summary (optional): ", fg: ui.dim }, { t: typed(width("summary (optional): "), d.summary, true) }, cursor]));
  lines.push(plain([]), plain([{ t: d.summary !== null ? "Enter confirms · Esc cancels" : "y or Enter confirms · n or Esc cancels", fg: ui.dim }]));
  return { title: clean(d.title), lines };
}

function OverlayBox(p: { overlay: NonNullable<Overlay>; W: number; H: number; onHarnessClick?: (index: number) => void }): ReactNode {
  const maxInnerH = Math.max(1, p.H - 4);
  const { title, lines } = overlayContent(p.overlay, Math.max(1, p.W - 6), maxInnerH, p.onHarnessClick);
  const widest = Math.max(width(title) + 4, ...lines.map((l) => l.segs.reduce((n, s) => n + width(s.t), 0)));
  const bw = Math.max(10, Math.min(p.W - 2, Math.max(44, widest + 4)));
  const bh = Math.max(3, Math.min(p.H - 2, lines.length + 2));
  return (
    <box position="absolute" left={Math.floor((p.W - bw) / 2)} top={Math.floor((p.H - bh) / 2)} width={bw} height={bh} zIndex={10}
      border borderStyle="rounded" borderColor={ui.focusBorder} title={title} backgroundColor={ui.panel} paddingLeft={1} paddingRight={1} flexDirection="column">
      {lines.slice(0, bh - 2).map((line, i) => <Line key={i} segs={line.segs} width={bw - 4} inverse={line.inverse} onDown={line.onDown} />)}
    </box>
  );
}

// ---- the pane -----------------------------------------------------------------

export function Pane(p: PaneProps): ReactNode {
  const { width: W, height: H } = useTerminalDimensions();
  const v = p.view;
  const L = layoutFor(W, H, v);
  const sel = p.selection;

  // ASKS
  const askIdx = Math.max(0, v.asks.findIndex((a) => a.seq === sel.ask));
  const askWin = windowed(v.asks, askIdx, L.asksInner);
  const askNameW = Math.min(14, Math.max(0, ...v.asks.map((a) => width(askName(a)))));
  const askLines: ReactNode[] = [];
  if (v.asks.length === 0) askLines.push(<Line key="none" segs={[{ t: "No open asks.", fg: ui.dim }]} width={W - 4} />);
  if (askWin.above > 0) askLines.push(<Line key="up" segs={more(askWin.above, true)} width={W - 4} />);
  for (const a of askWin.items) {
    const selected = a.seq === sel.ask;
    askLines.push(
      <Line key={"k" + a.seq} segs={askSegs(a, selected, W - 4, askNameW, p.stale, W >= 60)} width={W - 4} inverse={selected && sel.focus === "asks"}
        onDown={p.overlay ? undefined : () => p.onSelect({ focus: "asks", ask: a.seq, row: sel.row, aeon: sel.aeon })} />,
    );
  }
  if (askWin.below > 0) askLines.push(<Line key="down" segs={more(askWin.below, false)} width={W - 4} />);

  // AEONS
  const aeonNameW = Math.min(22, Math.max(0, ...v.aeons.map((e) => width(aeonLabel(e)))));
  const aeonStateW = Math.min(18, Math.max(0, ...v.aeons.map((e) => width(stateWord(e.state)))));
  const aeonLines: ReactNode[] = v.aeons.map((e) => (
    <Line key={e.key} segs={aeonSegs(e, aeonNameW, aeonStateW, p.stale)} width={W - 4} inverse={e.key === sel.aeon && sel.focus === "aeons"}
      onDown={p.overlay ? undefined : () => p.onSelect({ focus: "aeons", ask: sel.ask, row: sel.row, aeon: e.key })} />
  ));

  // APPROVED: drawn only while a merge waits; a row can be selected and revoked
  const approvedLines: ReactNode[] = [];
  if (v.approved.length > 0) {
    const apIdx = Math.max(0, v.approved.findIndex((a) => a.key === sel.approved));
    const win = windowed(v.approved, apIdx, approvedInner(v));
    const shownRows = win.items;
    const nameW = Math.min(14, Math.max(0, ...shownRows.map((a) => width(clean(a.archonName)))));
    if (win.above > 0) approvedLines.push(<Line key="up" segs={more(win.above, true)} width={W - 4} />);
    for (const a of shownRows) {
      const tail = "  request " + a.seq;
      const fits = nameW + 2 + width(clean(a.what)) + 2 + width(clean(a.waitsOn)) + width(tail) <= W - 4;
      // Too narrow for the repo: the PR number and what it waits on matter more.
      const what = fits ? clean(a.what) : clean(a.what).replace(/^\S+ (?=#)/, "");
      approvedLines.push(<Line key={a.key} segs={dimmed([{ t: padTo(clean(a.archonName), nameW) + "  ", bold: true }, { t: what + "  " }, { t: clean(a.waitsOn), fg: a.waitsOn === "queued" ? ui.dim : toneColor.waiting }, { t: tail, fg: ui.dim }], p.stale)} width={W - 4}
        inverse={a.key === sel.approved && sel.focus === "approved"}
        onDown={p.overlay ? undefined : () => p.onSelect({ focus: "approved", ask: sel.ask, row: sel.row, aeon: sel.aeon, approved: a.key })} />);
    }
    if (win.below > 0) approvedLines.push(<Line key="more" segs={more(win.below, false)} width={W - 4} />);
  }

  // ARCHONS
  const rowIdx = Math.max(0, v.rows.findIndex((r) => r.key === sel.row));
  const rowWin = windowed(v.rows, rowIdx, Math.max(1, L.archonsH - 2));
  const nameW = Math.min(22, Math.max(0, ...v.rows.filter((r) => r.kind !== "finished").map((r) => segsWidth(labelSegs(r)))));
  const stateW = Math.min(18, Math.max(0, ...v.rows.map((r) => width(stateWord(r.state)))));
  const aw = L.archonsW - 4;
  const { gap, icons } = rowLayout(v.rows, nameW, stateW, aw);
  const rowLines: ReactNode[] = [];
  if (v.rows.length === 0) rowLines.push(<Line key="none" segs={[{ t: "No Archons yet. Press s to summon one.", fg: ui.dim }]} width={aw} />);
  if (rowWin.above > 0) rowLines.push(<Line key="up" segs={more(rowWin.above, true)} width={aw} />);
  for (const r of rowWin.items) {
    rowLines.push(
      <Line key={r.key} segs={rowSegs(r, nameW, stateW, gap, p.stale, icons, aw)} width={aw} inverse={r.key === sel.row && sel.focus === "archons"}
        onDown={p.overlay ? undefined : () => p.onSelect({ focus: "archons", ask: sel.ask, row: r.key, aeon: sel.aeon })} />,
    );
  }
  if (rowWin.below > 0) rowLines.push(<Line key="down" segs={more(rowWin.below, false)} width={aw} />);

  // the footer
  const status: Seg[] = [];
  if (p.busy) status.push({ t: p.busy, fg: toneColor.waiting });
  if (p.note) status.push({ t: (p.busy ? "  ·  " : "") + clean(p.note.text), fg: noteColor[p.note.tone] });
  if (!p.busy && !p.note && p.stale) status.push({ t: "stale: this is the last state Pleroma sent.", fg: ui.dim });

  const d = v.detail;
  const detailTitle = d ? ` ${logoFor(d.engine, d.mark).glyph} ${clean(d.name).toUpperCase()}${p.kamea ? " · KAMEA" : ""} ` : "";
  const detailBody: Seg[][] = d
    ? p.kamea
      ? p.kamea.kind === "loading"
        ? [[{ t: "loading kamea…", fg: ui.dim }]]
        : p.kamea.kind === "error"
          ? [[{ t: clean(p.kamea.message), fg: noteColor.error }]]
          : kameaLines(p.kamea.kamea, Math.max(0, L.detailW - 4), Math.max(0, L.detailH - 2), p.stale)
      : detailLines(d, p.stale)
    : [];
  return (
    <box width={W} height={H} flexDirection="column">
      <Line segs={headerSegs(v, p.link, W)} width={W} />
      <box border borderStyle="rounded" borderColor={sel.focus === "asks" ? ui.focusBorder : ui.border} title={` ${mark.asks} ASKS `} width={W} height={L.asksInner + 2}
        flexDirection="column" paddingLeft={1} paddingRight={1}>
        {askLines}
      </box>
      {v.aeons.length > 0 ? (
        <box border borderStyle="single" borderColor={sel.focus === "aeons" ? ui.focusBorder : ui.border} title="AEONS" width={W} height={L.aeonsH}
          flexDirection="column" paddingLeft={1} paddingRight={1}>
          {aeonLines}
        </box>
      ) : null}
      {approvedLines.length > 0 ? (
        <box border borderStyle="single" borderColor={sel.focus === "approved" ? ui.focusBorder : ui.border} title="APPROVED" width={W} height={L.approvedH}
          flexDirection="column" paddingLeft={1} paddingRight={1}>
          {approvedLines}
        </box>
      ) : null}
      {v.idle.length > 0 ? <Line segs={[{ t: " idle: ", fg: ui.dim }, { t: v.idle.map(clean).join(" · ") }]} width={W} /> : null}
      <box flexDirection={L.mode === "side" ? "row" : "column"} width={W} height={L.archonsH + (L.mode === "stack" ? L.detailH : 0)}>
        <box border borderStyle="rounded" borderColor={sel.focus === "archons" ? ui.focusBorder : ui.border} title=" ARCHONS " width={L.archonsW} height={L.archonsH}
          flexDirection="column" paddingLeft={1} paddingRight={1}>
          {rowLines}
        </box>
        {L.mode !== "solo" && d ? (
          <box border borderStyle="rounded" borderColor={ui.border} title={detailTitle} width={L.detailW} height={L.detailH}
            flexDirection="column" paddingLeft={1} paddingRight={1}>
            {detailBody.slice(0, Math.max(0, L.detailH - 2)).map((segs, i) => <Line key={i} segs={segs} width={L.detailW - 4} />)}
          </box>
        ) : null}
      </box>
      <Line segs={status} width={W} />
      <Line segs={[{ t: p.keyBar, fg: ui.dim }]} width={W} />
      {p.overlay ? <OverlayBox overlay={p.overlay} W={W} H={H} onHarnessClick={p.onHarnessClick} /> : null}
    </box>
  );
}
