/**
 * What a pane frame shows in full, for the phone-width tests (docs/superpowers/plans/2026-11-29-pane-icons.md, Task 2).
 * Shared with the recorder that reads the pane as it was before the icons, so both sides measure the same way.
 * It reads only Row.key, kind, name, state, tail and unread, and AskRow.seq, tag and text, which both versions have.
 */
import { fit } from "../src/format";
import type { ViewModel } from "../src/view";

const cleanText = (s: string) => fit(s, Number.MAX_SAFE_INTEGER);
const UNREAD = new RegExp("(?:✉|" + String.fromCodePoint(0xF01EE) + ")(\\d+)", "u");

/** The inside of the box whose top border holds title, one string per line, top to bottom. A box drawn beside another stops at its own right border. */
export function boxLines(f: string, title: string): string[] {
  const ls = f.split("\n");
  const out: string[] = [];
  for (let i = ls.findIndex((l) => l.includes(title)) + 1; i > 0 && i < ls.length; i++) {
    const l = ls[i]!;
    if (l.startsWith("└") || l.startsWith("╰")) break;
    const inner = l.slice(2);
    const end = inner.indexOf("│");
    out.push(end >= 0 ? inner.slice(0, Math.max(0, end - 1)) : inner);
  }
  return out;
}

/** Per Row.key the tokens found whole on its line (name, state word, an Archon's tail, the unread count), and per AskRow.seq whether its tag shows and how many leading characters of its text do. */
export function phoneView(f: string, v: Pick<ViewModel, "rows" | "asks">): { rows: Record<string, string[]>; asks: Record<number, { tag: boolean; chars: number }> } {
  const rows: Record<string, string[]> = {};
  const rowLines = boxLines(f, "ARCHONS");
  v.rows.forEach((r, i) => {
    const line = rowLines[i] ?? "";
    const tokens = [cleanText(r.name)];
    if (r.kind !== "finished") tokens.push(r.state.replace(/_/g, " "));
    if (r.kind === "archon" && r.tail) tokens.push(r.tail);
    const found = tokens.filter((t) => line.includes(t));
    if (r.unread > 0 && line.match(UNREAD)?.[1] === String(r.unread)) found.push(String(r.unread));
    rows[r.key] = found;
  });
  const asks: Record<number, { tag: boolean; chars: number }> = {};
  const askLines = boxLines(f, "ASKS");
  v.asks.forEach((a, i) => {
    const line = askLines[i] ?? "";
    const text = [...cleanText(a.text)];
    let chars = 0;
    while (chars < text.length && line.includes(text.slice(0, chars + 1).join(""))) chars++;
    asks[a.seq] = { tag: line.includes(a.tag), chars };
  });
  return { rows, asks };
}
