// Pure formatting helpers for the view. No I/O, no timers.

/** "0s" for ms <= 0; then "<n>s" under 60 s, "<n>m" under 60 m, "<n>h" under 48 h, else "<n>d". Floors. */
export function age(ms: number): string {
  if (!(ms > 0)) return "0s";
  const s = Math.floor(ms / 1000);
  if (s < 60) return `${s}s`;
  const m = Math.floor(s / 60);
  if (m < 60) return `${m}m`;
  const h = Math.floor(m / 60);
  if (h < 48) return `${h}h`;
  return `${Math.floor(h / 24)}d`;
}

/** "HH:MM" at the given offset in minutes (east positive). */
export function clock(tsMs: number, offsetMin: number): string {
  const d = new Date(tsMs + offsetMin * 60_000);
  return `${String(d.getUTCHours()).padStart(2, "0")}:${String(d.getUTCMinutes()).padStart(2, "0")}`;
}

/** PLEROMA_TZ_OFFSET (minutes) when it parses as an integer within -840..840, else the machine's offset now. */
export function tzOffset(env: Record<string, string | undefined>): number {
  const raw = env.PLEROMA_TZ_OFFSET?.trim();
  if (raw !== undefined && /^[+-]?\d+$/.test(raw)) {
    const n = Number.parseInt(raw, 10);
    if (n >= -840 && n <= 840) return n;
  }
  return -new Date().getTimezoneOffset();
}

/** One line: CR, LF, TAB, other C0 and C1 controls and U+2028/2029 become spaces; cut to width by Bun.stringWidth, ending in "…" when cut. */
export function fit(text: string, width: number): string {
  const one = text.replace(/[\x00-\x1f\x7f-\x9f\u{2028}\u{2029}]/gu, " ");
  if (width <= 0) return "";
  if (Bun.stringWidth(one) <= width) return one;
  let out = "";
  for (const ch of one) {
    if (Bun.stringWidth(out + ch) > width - 1) break;
    out += ch;
  }
  return out + "…";
}

/**
 * One line shown exactly: TAB becomes ⇥, CR ␍, and every other control, zero-width, bidi or invisible-format
 * character its code point as \u{XX}; spaces and indentation stay. For text the user is asked to approve.
 */
export function visible(text: string): string {
  return text.replace(/[\x00-\x1f\x7f-\x9f\u{AD}\u{61C}\u{180E}\u{200B}-\u{200F}\u{2028}-\u{202E}\u{2060}-\u{206F}\u{FEFF}]/gu, (ch) => {
    if (ch === "\t") return "⇥";
    if (ch === "\r") return "␍";
    return "\\u{" + ch.codePointAt(0)!.toString(16).toUpperCase() + "}";
  });
}

export function plural(n: number, word: string): string {
  return `${n} ${word}${n === 1 ? "" : "s"}`;
}

/** The built-in engine an agent runs on. Custom harnesses render their own glyph via customMark. */
export type Engine = "claude";

export function engineOf(_kind: string | undefined): Engine {
  return "claude";
}

export type Tone = "asking" | "working" | "waiting" | "idle" | "alarm" | "resting" | "finished" | "review" | "unknown";

export function toneOf(state: string): Tone {
  switch (state) {
    case "asking": return "asking";
    case "working": return "working";
    case "waiting": case "starting": return "waiting";
    case "idle": return "idle";
    case "in_review": return "review";
    case "blocked": case "lost": return "alarm";
    case "pausing": case "paused": case "sleeping_requested": case "sleeping": return "resting";
    case "done": case "failed": case "retired": return "finished";
    default: return "unknown";
  }
}
