/** What an intent means for the selection (Task 7 of the P5 plan). Pure; the server decides the rest. */
import type { Request, StateView, UserCommand } from "./api/types";
import type { Dialog, Selection } from "./components/pane";
import type { Intent } from "./keys";
import type { AeonRow, ApprovedRow, AskRow, Row, ViewModel } from "./view";

export type Plan =
  | { t: "send"; command: UserCommand; done: string }
  | { t: "jump"; target: { ask: number } | { agent: string }; name: string }
  | { t: "dialog"; dialog: Dialog; command?: UserCommand; done?: string }
  | { t: "refuse"; message: string };

const refuse = (message: string): Plan => ({ t: "refuse", message });

function selectedAsk(v: ViewModel, sel: Selection): AskRow | null {
  return sel.focus === "asks" ? v.asks.find((a) => a.seq === sel.ask) ?? null : null;
}
function selectedApproved(v: ViewModel, sel: Selection): ApprovedRow | null {
  return sel.focus === "approved" ? v.approved.find((a) => a.key === sel.approved) ?? null : null;
}
function selectedRow(v: ViewModel, sel: Selection): Row | null {
  return sel.focus === "archons" ? v.rows.find((r) => r.key === sel.row) ?? null : null;
}
export function selectedAeon(v: ViewModel, sel: Selection): AeonRow | null {
  return sel.focus === "aeons" ? v.aeons.find((e) => e.key === sel.aeon) ?? null : null;
}
/** The Archon a selection points at: the ask's (not an Aeon's), or the row's. */
function selectedArchon(v: ViewModel, sel: Selection): { id: string; name: string } | null {
  const picked = selectedAsk(v, sel);
  const id = picked ? (picked.aeon ? undefined : picked.archonId) : selectedRow(v, sel)?.archonId;
  if (!id) return null;
  const row = v.rows.find((r) => r.kind === "archon" && r.archonId === id);
  const ask = v.asks.find((a) => a.archonId === id);
  return { id, name: row?.name ?? ask?.archonName ?? id };
}
/** The request an approval ask is about. */
function requestOf(s: StateView, ask: AskRow): Request | null {
  const wire = s.asks.find((a) => a.seq === ask.seq);
  return wire?.request === undefined ? null : s.requests?.find((r) => r.seq === wire.request) ?? null;
}
const stuckFromArchon = (a: AskRow) => a.tag === "stuck" && a.agentId === a.archonId;

export function planFor(intent: Intent, view: ViewModel, sel: Selection, s: StateView): Plan {
  const ask = selectedAsk(view, sel);
  const row = selectedRow(view, sel);
  const aeon = selectedAeon(view, sel);
  switch (intent) {
    case "answer": {
      if (!ask) return refuse("Select a question to answer it.");
      if (ask.tag === "approval") {
        const req = requestOf(s, ask);
        const again = req?.status === "pending" && !!req.detail;
        const display = req?.display ?? ask.text;
        const has = (c: string) => req?.conditions.includes(c) ?? false;
        return { t: "dialog", dialog: {
          kind: "approve", ask: ask.seq, archonName: ask.archonName, title: again ? "Approve again" : "Approve",
          body: again ? "New since you approved:\n" + req!.detail + "\n\n" + display : display,
          // A re-approval starts from what the user wrote the first time.
          merge: req?.kind === "merge", conditions: { ci: has("ci"), reviewed: has("reviewed"), mergeable: has("mergeable") }, note: again ? req!.note ?? "" : "", scroll: 0,
        } };
      }
      if (ask.tag !== "question") return refuse("That ask isn't a question. Jump to the tab, pause or dismiss it.");
      const wire = s.asks.find((a) => a.seq === ask.seq);
      return { t: "dialog", dialog: { kind: "answer", ask: ask.seq, archonName: ask.archonName, question: wire?.text ?? ask.text, choices: ask.choices, text: "" } };
    }
    case "jump": {
      if (ask) return { t: "jump", target: { ask: ask.seq }, name: ask.agentName };
      if (aeon) return { t: "jump", target: { agent: aeon.id }, name: aeon.name };
      if (!row || row.kind === "finished") return refuse("Nothing to jump to.");
      return { t: "jump", target: { agent: row.agentId ?? row.archonId }, name: row.name };
    }
    case "pause": {
      if (ask && ask.tag === "stuck") {
        if (ask.aeon) return refuse("An Aeon at a prompt can't be paused. Jump to its tab.");
        if (stuckFromArchon(ask)) return refuse("An Archon at a prompt can't be paused. Jump to its tab.");
        return { t: "send", command: { pause: { familiar: ask.agentId } }, done: "Pausing " + ask.agentName + "." };
      }
      if (row?.kind === "familiar" && row.agentId) return { t: "send", command: { pause: { familiar: row.agentId } }, done: "Pausing " + row.name + "." };
      return refuse("Select a Familiar to pause it.");
    }
    case "resume": {
      if (row?.kind === "familiar" && row.agentId) return { t: "send", command: { resume: { familiar: row.agentId } }, done: "Resuming " + row.name + "." };
      return refuse("Select a paused Familiar to resume it.");
    }
    case "dismiss": {
      if (!ask) return refuse("Select a stuck ask or an alert to dismiss it.");
      if (ask.tag === "approval") {
        return { t: "dialog", dialog: { kind: "deny", ask: ask.seq, archonName: ask.archonName, title: requestOf(s, ask)?.summary || ask.text, reason: "" } };
      }
      if (ask.tag === "question") return refuse("Questions close when you answer them.");
      return { t: "send", command: { dismiss: { ask: ask.seq } }, done: "Dismissed the ask." };
    }
    case "summon":
      return { t: "dialog", dialog: { kind: "summon", field: 0, name: "", goal: "", cwd: "", agent: "" } };
    case "sleepAll":
      return { t: "dialog", dialog: { kind: "confirm", title: "Sleep everything?", body: "Every Archon and Aeon sleeps and every Familiar pauses. A Familiar in review has its review cancelled.", summary: null }, command: { sleep: {} }, done: "Sleeping everything." };
    case "wake":
    case "sleep":
    case "retire": {
      const approved = intent === "retire" ? selectedApproved(view, sel) : null;
      if (approved) {
        return {
          t: "dialog", dialog: { kind: "confirm", title: "Revoke request " + approved.seq + "?", body: approved.archonName + "'s approval of " + approved.what + " is withdrawn; nothing is merged.", summary: null },
          command: { approval_withdraw: { request: approved.seq } }, done: "Revoked request " + approved.seq + ".",
        };
      }
      if (intent === "wake" && aeon) return { t: "send", command: { wake_aeon: { aeon: aeon.id } }, done: "Waking " + aeon.name + "." };
      const a = selectedArchon(view, sel);
      if (!a) return refuse("Select an Archon first.");
      if (intent === "wake") return { t: "send", command: { wake: { archon: a.id } }, done: "Waking " + a.name + "." };
      if (intent === "sleep") return { t: "send", command: { sleep: { archon: a.id } }, done: "Sleeping " + a.name + "." };
      return {
        t: "dialog", dialog: { kind: "confirm", title: "Retire " + a.name + "?", body: "Its session closes and its name goes back to the pool.", summary: "" },
        command: { retire: { archon: a.id } }, done: "Retiring " + a.name + ".",
      };
    }
    default:
      return refuse("That key does nothing here.");
  }
}

/** Call 10's key bar for the selection, ending in "[k]amea  [h] harnesses  [s]ummon  [?] help" when room allows. */
export function keyBarFor(view: ViewModel, sel: Selection, maxWidth?: number): string {
  const alwaysFull = "[k]amea  [h] harnesses  [s]ummon  [?] help";
  const alwaysCompact = "[k]amea  [s]ummon  [?] help";
  const ask = selectedAsk(view, sel);
  const row = selectedRow(view, sel);
  const aeon = selectedAeon(view, sel);
  const approved = selectedApproved(view, sel);
  let keys = "";
  if (approved) {
    keys = "[r]evoke";
  } else if (aeon) {
    keys = aeon.state === "sleeping" || aeon.state === "lost" ? "[w]ake" : "[enter] jump";
  } else if (ask) {
    keys = ask.keys;
  } else if (row?.kind === "archon") {
    keys = row.state === "sleeping" || row.state === "lost" ? "[w]ake  [r]etire" : "[enter] jump  [z] sleep  [r]etire";
  } else if (row?.kind === "familiar") {
    keys = row.state === "paused" || row.state === "lost" ? "[enter] jump  [u] resume" : "[enter] jump  [p]ause";
  }
  const full = keys ? keys + "  " + alwaysFull : alwaysFull;
  if (maxWidth !== undefined && full.length > maxWidth) {
    return keys ? keys + "  " + alwaysCompact : alwaysCompact;
  }
  return full;
}
