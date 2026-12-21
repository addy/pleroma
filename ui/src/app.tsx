/** The App: the store, the selection, dialogs, keys and jumps around the Pane (Task 7 of the P5 plan). */
import { useCallback, useEffect, useMemo, useRef, useState, useSyncExternalStore, type ReactNode } from "react";
import { decodePasteBytes } from "@opentui/core";
import { usePaste, useKeyboard, useTerminalDimensions } from "@opentui/react";
import type { ApiClient } from "./api/client";
import type { HarnessRequest, StateView, UserCommand } from "./api/types";
import type { Store } from "./store";
import { buildKameaView, buildView, type ViewModel } from "./view";
import { intentFor } from "./keys";
import { fit } from "./format";
import { keyBarFor, planFor, type Plan } from "./actions";
import { approveMetrics, Pane, type Dialog, type Focus, type HarnessesOverlay, type KameaPanelState, type Note, type Overlay, type Selection } from "./components/pane";

export interface AppProps { store: Store; client: ApiClient; now?: () => number; tzOffsetMin: number; onQuit: () => void; tickMs?: number /* 5000 */ }

const EMPTY: StateView = { seq: 0, archons: [], asks: [] };
const NOTE_MS = 6000;
const CONTROL = /[\x00-\x1f\x7f]/;
const PASTE_CONTROL = /[\x00-\x1f\x7f-\x9f\u{2028}\u{2029}]/gu;
const clamp = (n: number, lo: number, hi: number) => Math.max(lo, Math.min(hi, n));
/** A dialog about one open ask: the ask closing under it closes the dialog. */
const isAskDialog = (d: Dialog): d is Extract<Dialog, { kind: "answer" | "approve" | "deny" }> => d.kind === "answer" || d.kind === "approve" || d.kind === "deny";
interface KeyLike { name: string; ctrl: boolean; shift: boolean; meta: boolean; sequence: string }

/** The Archon the detail box follows: the selected ask's (unless it's an Aeon's), or the selected row's. */
function archonOf(sel: Selection, s: StateView): string | null {
  if (sel.focus === "asks") {
    const a = s.asks.find((x) => x.seq === sel.ask);
    if (!a) return null;
    if (!s.aeons?.some((e) => e.id === a.archon)) return a.archon;
  }
  if (!sel.row) return null;
  const id = sel.row.slice(2);
  return sel.row.startsWith("f:") ? id.split("/")[0]! : id;
}

/** A selection that still points at something in the view (call 11's focus rules). */
function repair(cur: Selection, v: ViewModel, last: { ask: number; row: number }): Selection {
  let { focus, ask, row } = cur;
  let aeon = cur.aeon ?? null;
  let approved = cur.approved ?? null;
  if (approved !== null && !v.approved.some((a) => a.key === approved)) approved = null;
  if (approved === null && v.approved.length) approved = v.approved[0]!.key;
  if (focus === "approved" && v.approved.length === 0) focus = "archons";
  if (ask !== null && !v.asks.some((a) => a.seq === ask)) ask = v.asks.length ? v.asks[clamp(last.ask, 0, v.asks.length - 1)]!.seq : null;
  if (ask === null && v.asks.length) ask = v.asks[0]!.seq;
  if (row !== null && !v.rows.some((r) => r.key === row)) row = v.rows.length ? v.rows[clamp(last.row, 0, v.rows.length - 1)]!.key : null;
  if (row === null && v.rows.length) row = v.rows[0]!.key;
  if (aeon !== null && !v.aeons.some((e) => e.key === aeon)) aeon = null;
  if (aeon === null && v.aeons.length) aeon = v.aeons[0]!.key;
  if (focus === "asks" && v.asks.length === 0) focus = "archons";
  if (focus === "aeons" && v.aeons.length === 0) focus = "archons";
  return focus === cur.focus && ask === cur.ask && row === cur.row && aeon === (cur.aeon ?? null) && approved === (cur.approved ?? null) ? cur : { focus, ask, row, aeon, approved };
}

export function App(p: AppProps): ReactNode {
  const now = p.now ?? Date.now;
  const snap = useSyncExternalStore(
    useCallback((l: () => void) => p.store.subscribe(l), [p.store]),
    () => p.store.getSnapshot(),
  );
  const state = snap.state ?? EMPTY;
  const [nowMs, setNowMs] = useState(now);
  const [sel, setSel] = useState<Selection>({ focus: "archons", ask: null, row: null });
  const [overlay, setOverlay] = useState<Overlay>(null);
  const [kameaOpen, setKameaOpen] = useState(false);
  const [note, setNoteState] = useState<Note>(null);
  const [jumping, setJumping] = useState<{ name: string; since: number } | null>(null);
  const [, setBeat] = useState(0);
  const dims = useTerminalDimensions();

  const view = useMemo(() => buildView(state, nowMs, archonOf(sel, state), p.tzOffsetMin), [state, nowMs, sel, p.tzOffsetMin]);

  // The latest values, for the key handler and async callbacks.
  const ref = useRef({ dims, view, sel, state, overlay, kameaOpen, jumping: false, pending: null as { command?: UserCommand; done?: string } | null, sending: false, dialogToken: 0, harnessToken: 0 });
  ref.current.view = view;
  ref.current.dims = dims;
  ref.current.sel = sel;
  ref.current.state = state;
  ref.current.overlay = overlay;
  ref.current.kameaOpen = kameaOpen;
  const last = useRef({ ask: 0, row: 0 });
  const started = useRef(false);
  const prevAsks = useRef(0);
  const noteTimer = useRef<ReturnType<typeof setTimeout> | null>(null);

  /** Selection and overlay change through these, so keys that arrive before the next render see the latest value. */
  const setSelR = useCallback((f: (cur: Selection) => Selection) => {
    const next = f(ref.current.sel);
    if (next === ref.current.sel) return;
    ref.current.sel = next;
    setSel(next);
  }, []);
  const setOverlayR = useCallback((o: Overlay) => {
    // A new dialog, or none, is a new token: a reply that arrives later can tell whether its dialog is still the one on screen.
    if (o === null || ref.current.overlay?.kind !== "dialog") ref.current.dialogToken++;
    ref.current.overlay = o;
    setOverlay(o);
  }, []);
  const setKameaOpenR = useCallback((open: boolean) => {
    ref.current.kameaOpen = open;
    setKameaOpen(open);
  }, []);

  const setNote = useCallback((n: Note) => {
    setNoteState(n);
    if (noteTimer.current) clearTimeout(noteTimer.current);
    noteTimer.current = n ? setTimeout(() => setNoteState(null), NOTE_MS) : null;
  }, []);
  useEffect(() => () => {
    if (noteTimer.current) clearTimeout(noteTimer.current);
  }, []);

  // Ages move without server events; the jump counter ticks while a jump runs.
  useEffect(() => {
    const t = setInterval(() => setNowMs(now()), p.tickMs ?? 5000);
    return () => clearInterval(t);
  }, [p.tickMs, now]);
  useEffect(() => {
    if (!jumping) return;
    const t = setInterval(() => setBeat((b) => b + 1), 250);
    return () => clearInterval(t);
  }, [jumping]);

  // Each new state: the first selection, a new ask takes the selection, rows that went away, a closed ask under its dialog.
  useEffect(() => {
    if (!snap.state) return;
    const v = ref.current.view;
    const o = ref.current.overlay;
    const first = !started.current;
    started.current = true;
    // Decided here, not in an updater: React may run an updater after prevAsks has moved on.
    const fresh = !first && prevAsks.current === 0 && v.asks.length > 0 && !o;
    prevAsks.current = v.asks.length;
    setSelR((cur) => {
      if (first) {
        const aeon = v.aeons[0]?.key ?? null;
        return v.asks.length ? { focus: "asks", ask: v.asks[0]!.seq, row: v.rows[0]?.key ?? null, aeon } : { focus: "archons", ask: null, row: v.rows[0]?.key ?? null, aeon };
      }
      return repair(fresh ? { ...cur, focus: "asks", ask: v.asks[0]!.seq } : cur, v, last.current);
    });
    if (o?.kind === "dialog" && isAskDialog(o.dialog)) {
      const seq = o.dialog.ask;
      if (!snap.state.asks.some((a) => a.seq === seq)) {
        setOverlayR(null);
        setNote({ tone: "warn", text: "That ask was closed." });
      }
    }
  }, [snap.state, setNote, setSelR, setOverlayR]);

  // Where the selection sits, for the nearest-row rule.
  useEffect(() => {
    const ai = view.asks.findIndex((a) => a.seq === sel.ask);
    const ri = view.rows.findIndex((r) => r.key === sel.row);
    if (ai >= 0) last.current.ask = ai;
    if (ri >= 0) last.current.row = ri;
  }, [view, sel]);

  // Keep the Store's Kamea archon in sync while the Kamea view is open.
  const detailArchon = view.detail?.archonId ?? null;
  useEffect(() => {
    if (!kameaOpen) {
      p.store.setKameaArchon(null);
      return;
    }
    if (!detailArchon) {
      setKameaOpenR(false);
      p.store.setKameaArchon(null);
      return;
    }
    p.store.setKameaArchon(detailArchon);
  }, [kameaOpen, detailArchon, p.store, setKameaOpenR]);

  /** Sends a command and says how it went in the note. Resolves with whether the server took it. */
  const send = useCallback(async (command: UserCommand, done: string): Promise<boolean> => {
    const r = await p.client.command(command);
    if (r.ok) {
      setNote({ tone: "info", text: done });
      p.store.refresh();
      return true;
    }
    setNote({ tone: "error", text: r.message });
    return false;
  }, [p.client, p.store, setNote]);

  const jump = useCallback((target: { ask: number } | { agent: string }, name: string) => {
    if (ref.current.jumping) return setNote({ tone: "warn", text: "Already jumping." });
    ref.current.jumping = true;
    setJumping({ name, since: Date.now() });
    void p.client.jump(target).then((r) => {
      ref.current.jumping = false;
      setJumping(null);
      if (r.ok) setNote({ tone: r.value.jumped ? "info" : "warn", text: r.value.message });
      else setNote({ tone: "error", text: r.message });
    });
  }, [p.client, setNote]);

  const apply = useCallback((plan: Plan) => {
    switch (plan.t) {
      case "refuse": return setNote({ tone: "warn", text: plan.message });
      case "send": return void send(plan.command, plan.done).catch(() => undefined);
      case "jump": return jump(plan.target, plan.name);
      case "dialog":
        ref.current.pending = { command: plan.command, done: plan.done };
        return setOverlayR({ kind: "dialog", dialog: plan.dialog });
    }
  }, [send, jump, setNote, setOverlayR]);

  const closeDialog = () => {
    ref.current.pending = null;
    setOverlayR(null);
  };

  const openHarnesses = useCallback(() => {
    const token = ++ref.current.harnessToken;
    setOverlayR({ kind: "harnesses", loading: true, busy: false, error: null, defaultAgent: "", harnesses: [], selected: 0 });
    void p.client.harnesses().then((r) => {
      if (ref.current.harnessToken !== token) return;
      const cur = ref.current.overlay;
      if (cur?.kind !== "harnesses") return;
      if (r.ok) {
        setOverlayR({
          kind: "harnesses", loading: false, busy: false, error: null,
          defaultAgent: r.value.default_agent, defaultFamiliar: r.value.default_familiar, defaultAeon: r.value.default_aeon, harnesses: r.value.harnesses,
          selected: clamp(cur.selected, 0, Math.max(0, r.value.harnesses.length - 1)),
        });
      } else {
        setOverlayR({ ...cur, loading: false, busy: false, error: r.message });
      }
    });
  }, [p.client, setOverlayR]);

  const mutateHarness = useCallback((req: HarnessRequest, doneMsg: string) => {
    const cur = ref.current.overlay;
    if (cur?.kind !== "harnesses" || cur.busy) return;
    setOverlayR({ ...cur, busy: true, error: null });
    const token = ++ref.current.harnessToken;
    void p.client.mutateHarness(req).then((r) => {
      if (ref.current.harnessToken !== token) return;
      const now = ref.current.overlay;
      if (now?.kind !== "harnesses") return;
      if (r.ok) {
        setNote({ tone: "info", text: doneMsg });
        const idx = r.value.harnesses.findIndex((h) => h.name === req.name);
        setOverlayR({
          kind: "harnesses", loading: false, busy: false, error: null,
          defaultAgent: r.value.default_agent, defaultFamiliar: r.value.default_familiar, defaultAeon: r.value.default_aeon, harnesses: r.value.harnesses,
          selected: idx >= 0 ? idx : clamp(now.selected, 0, Math.max(0, r.value.harnesses.length - 1)),
        });
      } else {
        setNote({ tone: "error", text: r.message });
        setOverlayR({ ...now, busy: false, error: r.message });
      }
    });
  }, [p.client, setNote, setOverlayR]);

  const onHarnessClick = useCallback((index: number) => {
    const cur = ref.current.overlay;
    if (cur?.kind !== "harnesses" || cur.loading || cur.busy) return;
    const h = cur.harnesses[index];
    if (!h) return;
    if (cur.selected !== index) {
      setOverlayR({ ...cur, selected: index });
      if (!h.enabled) mutateHarness({ action: "add", name: h.name }, "Added harness " + h.name + ".");
      return;
    }
    if (!h.enabled) mutateHarness({ action: "add", name: h.name }, "Added harness " + h.name + ".");
    else if (!h.builtin) mutateHarness({ action: "remove", name: h.name }, "Removed harness " + h.name + ".");
  }, [mutateHarness, setOverlayR]);

  /** The dialog stays open, with its text, until the reply: a failed send keeps what was typed. */
  const sendFromDialog = (d: Dialog, command: UserCommand, done: string) => {
    if (ref.current.sending) return;
    ref.current.sending = true;
    const token = ref.current.dialogToken;
    void send(command, done).then((ok) => ok, () => false).then((ok) => {
      ref.current.sending = false;
      if (ref.current.dialogToken !== token) return; // closed or replaced meanwhile
      // A refused answer whose ask is gone closes too (the closed-ask rule).
      const gone = isAskDialog(d) && !ref.current.state.asks.some((a) => a.seq === d.ask);
      if (ok || gone) return closeDialog();
      if (isAskDialog(d)) p.store.refresh(); // the refusal may mean the ask closed: the new state closes the dialog
    });
  };

  const submit = (d: Dialog) => {
    if (ref.current.sending) return;
    if (d.kind === "answer") {
      if (!d.text.trim()) return setNote({ tone: "warn", text: "Type an answer first." });
      return sendFromDialog(d, { answer: { ask: d.ask, text: d.text } }, "Answered " + d.archonName + ".");
    }
    if (d.kind === "approve") {
      const note = d.note.trim();
      const conditions = (["ci", "reviewed", "mergeable"] as const).filter((c) => d.conditions[c]);
      return sendFromDialog(d, { approval_decide: { ask: d.ask, approve: true, ...(d.merge ? { conditions } : {}), ...(note ? { note } : {}) } }, "Approved " + d.archonName + ".");
    }
    if (d.kind === "deny") {
      const reason = d.reason.trim();
      return sendFromDialog(d, { approval_decide: { ask: d.ask, approve: false, ...(reason ? { reason } : {}) } }, "Denied " + d.archonName + ".");
    }
    if (d.kind === "summon") {
      if (!d.goal.trim()) return setNote({ tone: "warn", text: "Give the Archon a goal." });
      if (!d.cwd.trim()) return setNote({ tone: "warn", text: "Give the Archon a folder." });
      const name = d.name.trim();
      const agent = (d.agent ?? "").trim();
      const command: UserCommand = {
        summon: {
          ...(name ? { name } : {}),
          goal: d.goal.trim(),
          cwd: d.cwd.trim(),
          ...(agent ? { agent } : {}),
        },
      };
      return sendFromDialog(d, command, "Summoning " + (name || "an Archon") + ".");
    }
    if (d.kind === "add_harness") {
      const name = d.name.trim();
      const cmd = d.cmd.trim();
      if (!name) return setNote({ tone: "warn", text: "Give the harness a name." });
      if (!cmd) return setNote({ tone: "warn", text: "Give the harness a command." });
      ref.current.sending = true;
      const token = ref.current.dialogToken;
      void p.client.mutateHarness({ action: "add", name, cmd }).then((r) => {
        ref.current.sending = false;
        if (ref.current.dialogToken !== token) return;
        if (r.ok) {
          setNote({ tone: "info", text: "Added harness " + name + "." });
          const idx = r.value.harnesses.findIndex((h) => h.name === name);
          setOverlayR({
            kind: "harnesses", loading: false, busy: false, error: null,
            defaultAgent: r.value.default_agent, defaultFamiliar: r.value.default_familiar, defaultAeon: r.value.default_aeon, harnesses: r.value.harnesses,
            selected: idx >= 0 ? idx : 0,
          });
        } else {
          setNote({ tone: "error", text: r.message });
        }
      }, () => { ref.current.sending = false; });
      return;
    }
    const pending = ref.current.pending;
    closeDialog();
    if (!pending?.command) return;
    let command = pending.command;
    const summary = d.summary?.trim();
    if ("retire" in command && summary) command = { retire: { ...command.retire, summary } };
    void send(command, pending.done ?? "Done.").catch(() => undefined);
  };

  const edit = (d: Dialog, f: (s: string) => string): Dialog => {
    if (d.kind === "answer") return { ...d, text: f(d.text) };
    if (d.kind === "approve") return { ...d, note: f(d.note) };
    if (d.kind === "deny") return { ...d, reason: f(d.reason) };
    if (d.kind === "summon") {
      if (d.field === 0) return { ...d, name: f(d.name) };
      if (d.field === 1) return { ...d, goal: f(d.goal) };
      if (d.field === 2) return { ...d, cwd: f(d.cwd) };
      return { ...d, agent: f(d.agent ?? "") };
    }
    if (d.kind === "add_harness") {
      if (d.field === 0) return { ...d, name: f(d.name) };
      return { ...d, cmd: f(d.cmd) };
    }
    return d.summary === null ? d : { ...d, summary: f(d.summary) };
  };

  const dialogKey = (key: KeyLike, d: Dialog) => {
    if (key.name === "escape") {
      if (d.kind === "add_harness") return openHarnesses();
      return closeDialog();
    }
    if (ref.current.sending) return; // waiting for the reply
    if (d.kind === "confirm" && d.summary === null) {
      if (key.name === "y" || key.name === "return") return submit(d);
      if (key.name === "n") return closeDialog();
      return;
    }
    if (key.name === "return") return submit(d);
    if (d.kind === "approve") {
      const at = d.focus ?? 0;
      if (key.name === "up" || key.name === "down") {
        const { max } = approveMetrics(d, ref.current.dims.width, ref.current.dims.height);
        const scroll = clamp(Math.min(d.scroll, max) + (key.name === "down" ? 1 : -1), 0, max);
        return scroll === d.scroll ? undefined : setOverlayR({ kind: "dialog", dialog: { ...d, scroll } });
      }
      if (key.name === "tab" && d.merge) return setOverlayR({ kind: "dialog", dialog: { ...d, focus: (at + (key.shift ? 3 : 1)) % 4 } });
      // Space toggles the focused condition; on the note it is a space like any other.
      if (key.name === "space" && d.merge && at < 3) {
        const c = (["ci", "reviewed", "mergeable"] as const)[at]!;
        return setOverlayR({ kind: "dialog", dialog: { ...d, conditions: { ...d.conditions, [c]: !d.conditions[c] } } });
      }
    }
    if (key.name === "tab") {
      if (d.kind === "summon") {
        const field = ((d.field + (key.shift ? 3 : 1)) % 4) as 0 | 1 | 2 | 3;
        return setOverlayR({ kind: "dialog", dialog: { ...d, field } });
      }
      if (d.kind === "add_harness") {
        const field = (d.field === 0 ? 1 : 0) as 0 | 1;
        return setOverlayR({ kind: "dialog", dialog: { ...d, field } });
      }
      return;
    }
    if (key.name === "backspace") return setOverlayR({ kind: "dialog", dialog: edit(d, (s) => [...s].slice(0, -1).join("")) });
    if (key.ctrl || key.meta) return;
    const ch = key.sequence;
    if (ch && !CONTROL.test(ch)) {
      const next = edit(d, (s) => s + ch);
      // Typing is the note: a merge's focus follows it there, so the spaces of a sentence type instead of toggling.
      setOverlayR({ kind: "dialog", dialog: next.kind === "approve" && next.merge ? { ...next, focus: 3 } : next });
    }
  };

  const harnessesKey = (key: KeyLike, o: HarnessesOverlay) => {
    if (key.meta) return;
    if (key.name === "escape" || key.name === "h") return setOverlayR(null);
    if (key.name === "q") return p.onQuit();
    if (o.loading || o.busy) return;
    if (key.name === "up") {
      if (o.harnesses.length === 0) return;
      return setOverlayR({ ...o, selected: clamp(o.selected - 1, 0, o.harnesses.length - 1) });
    }
    if (key.name === "down") {
      if (o.harnesses.length === 0) return;
      return setOverlayR({ ...o, selected: clamp(o.selected + 1, 0, o.harnesses.length - 1) });
    }
    if (key.name === "a") {
      return setOverlayR({ kind: "dialog", dialog: { kind: "add_harness", field: 0, name: "", cmd: "" } });
    }
    const h = o.harnesses[o.selected];
    if (!h) return;
    if (key.name === "return" || key.name === "enter") {
      if (!h.enabled) return mutateHarness({ action: "add", name: h.name }, "Added harness " + h.name + ".");
      if (!h.builtin) return mutateHarness({ action: "remove", name: h.name }, "Removed harness " + h.name + ".");
      return setNote({ tone: "warn", text: h.name + " is built-in and cannot be removed." });
    }
    if (key.name === "x") {
      if (h.builtin) return setNote({ tone: "warn", text: h.name + " is built-in and cannot be removed." });
      if (!h.enabled) return setNote({ tone: "warn", text: h.name + " isn't enabled." });
      return mutateHarness({ action: "remove", name: h.name }, "Removed harness " + h.name + ".");
    }
    if (key.name === "d") {
      if (!h.enabled) return setNote({ tone: "warn", text: "Add " + h.name + " first before making it default." });
      return mutateHarness({ action: "default", name: h.name }, "Default agent set to " + h.name + ".");
    }
    if (key.name === "f") {
      if (!h.enabled) return setNote({ tone: "warn", text: "Add " + h.name + " first before making it default familiar." });
      return mutateHarness({ action: "default_familiar", name: h.name }, "Default familiar set to " + h.name + ".");
    }
    if (key.name === "v") {
      if (!h.enabled) return setNote({ tone: "warn", text: "Add " + h.name + " first before making it default aeon." });
      return mutateHarness({ action: "default_aeon", name: h.name }, "Default aeon set to " + h.name + ".");
    }
  };

  const move = (by: 1 | -1) => setSelR((cur) => {
    const v = ref.current.view;
    if (cur.focus === "asks") {
      const i = v.asks.findIndex((a) => a.seq === cur.ask);
      const a = v.asks[clamp(i < 0 ? 0 : i + by, 0, v.asks.length - 1)];
      return a ? { ...cur, ask: a.seq } : cur;
    }
    if (cur.focus === "approved") {
      const i = v.approved.findIndex((a) => a.key === cur.approved);
      const a = v.approved[clamp(i < 0 ? 0 : i + by, 0, v.approved.length - 1)];
      return a ? { ...cur, approved: a.key } : cur;
    }
    if (cur.focus === "aeons") {
      const i = v.aeons.findIndex((e) => e.key === cur.aeon);
      const e = v.aeons[clamp(i < 0 ? 0 : i + by, 0, v.aeons.length - 1)];
      return e ? { ...cur, aeon: e.key } : cur;
    }
    const i = v.rows.findIndex((r) => r.key === cur.row);
    const r = v.rows[clamp(i < 0 ? 0 : i + by, 0, v.rows.length - 1)];
    return r ? { ...cur, row: r.key } : cur;
  });

  const switchFocus = () => setSelR((cur) => {
    const v = ref.current.view;
    const order: Focus[] = [...(v.asks.length ? ["asks" as const] : []), ...(v.aeons.length ? ["aeons" as const] : []), ...(v.approved.length ? ["approved" as const] : []), "archons"];
    const at = order.indexOf(cur.focus);
    const next = order[(at + 1) % order.length]!;
    if (next === cur.focus) return cur;
    if (next === "asks") return { ...cur, focus: "asks", ask: cur.ask ?? v.asks[0]!.seq };
    if (next === "aeons") return { ...cur, focus: "aeons", aeon: cur.aeon ?? v.aeons[0]!.key };
    if (next === "approved") return { ...cur, focus: "approved", approved: cur.approved ?? v.approved[0]!.key };
    return { ...cur, focus: "archons", row: cur.row ?? v.rows[0]?.key ?? null };
  });

  // A terminal sends a paste as one paste event, not as keys: it goes to the active field of an open dialog.
  usePaste((event) => {
    const o = ref.current.overlay;
    if (o?.kind !== "dialog" || ref.current.sending) return;
    const text = decodePasteBytes(event.bytes).replace(/[\r\n]+$/, "").replace(/\r\n/g, " ").replace(PASTE_CONTROL, " ");
    if (!text) return;
    const next = edit(o.dialog, (s) => s + text);
    if (next !== o.dialog) setOverlayR({ kind: "dialog", dialog: next });
  });

  useKeyboard((key) => {
    if (key.ctrl && key.name === "c") return p.onQuit();
    const o = ref.current.overlay;
    if (o?.kind === "dialog") return dialogKey(key, o.dialog);
    if (o?.kind === "harnesses") return harnessesKey(key, o);
    const intent = intentFor(key, o?.kind === "help" ? "help" : "list");
    switch (intent) {
      case null: return;
      case "quit": return p.onQuit();
      case "close":
        if (ref.current.overlay !== null) return setOverlayR(null);
        if (ref.current.kameaOpen) {
          setKameaOpenR(false);
          p.store.setKameaArchon(null);
        }
        return;
      case "kamea":
        if (ref.current.kameaOpen) {
          setKameaOpenR(false);
          p.store.setKameaArchon(null);
          return;
        }
        if (!ref.current.view.detail) return setNote({ tone: "warn", text: "Select an Archon first." });
        setKameaOpenR(true);
        p.store.setKameaArchon(ref.current.view.detail.archonId);
        return;
      case "harnesses": return openHarnesses();
      case "help": return setOverlayR({ kind: "help" });
      case "up": return move(-1);
      case "down": return move(1);
      case "switch": return switchFocus();
      default: return apply(planFor(intent, ref.current.view, ref.current.sel, ref.current.state));
    }
  });

  const kameaPanel: KameaPanelState | null = useMemo(() => {
    if (!kameaOpen || !snap.kamea) return null;
    if (snap.kamea.data) return { kind: "ready", kamea: buildKameaView(snap.kamea.data) };
    if (snap.kamea.error) return { kind: "error", message: snap.kamea.error };
    return { kind: "loading" };
  }, [kameaOpen, snap.kamea]);

  const busy = jumping ? "Jumping to " + fit(jumping.name, Number.MAX_SAFE_INTEGER) + "… " + Math.floor((Date.now() - jumping.since) / 1000) + "s" : null;
  return (
    <Pane view={view} link={snap.link} stale={snap.stale} selection={sel} note={note} busy={busy} overlay={overlay} kamea={kameaPanel}
      keyBar={keyBarFor(view, sel)} onSelect={(next) => setSelR(() => next)} onHarnessClick={onHarnessClick} />
  );
}
