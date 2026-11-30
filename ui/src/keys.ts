/** Keys to intents (call 11 of the P5 plan). Pure. */
export type Intent = "up" | "down" | "switch" | "jump" | "answer" | "pause" | "resume" | "dismiss" | "summon"
  | "wake" | "sleep" | "sleepAll" | "retire" | "kamea" | "harnesses" | "help" | "quit" | "close";

const LIST: Record<string, Intent> = {
  up: "up", down: "down", tab: "switch", return: "jump", enter: "jump", j: "jump",
  a: "answer", p: "pause", u: "resume", d: "dismiss", s: "summon", w: "wake", z: "sleep", r: "retire",
  k: "kamea", h: "harnesses", "?": "help", q: "quit", escape: "close",
};

export function intentFor(key: { name: string; ctrl: boolean; shift: boolean; meta?: boolean }, mode: "list" | "help"): Intent | null {
  if (key.ctrl) return key.name === "c" ? "quit" : null;
  if (mode === "help") {
    if (key.name === "escape" || key.name === "?") return "close";
    return key.name === "q" ? "quit" : null;
  }
  if (key.meta) return null;
  if (key.name === "z" && key.shift) return "sleepAll";
  return LIST[key.name] ?? null;
}
