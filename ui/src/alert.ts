import type { Ask } from "./api/types";
import type { Snapshot } from "./store";
import type { Mutex } from "./mutex";
import { plural } from "./format";

export type Report = { state: "blocked"; kind: "question"; app: "pleroma"; message: string } | { state: "idle"; app: "pleroma" };

const MAX_MESSAGE_BYTES = 120;
const CONTROL = /[\x00-\x1f\x7f-\x9f]/g;
const enc = new TextEncoder();

/** The longest prefix of text whose UTF-8 length is at most max, cut on a code-point boundary. */
export function cutBytes(text: string, max: number): string {
  let used = 0;
  let out = "";
  for (const ch of text) {
    const n = enc.encode(ch).length;
    if (used + n > max) break;
    used += n;
    out += ch;
  }
  return out;
}

export function reportFor(asks: Ask[]): Report {
  if (asks.length === 0) return { state: "idle", app: "pleroma" };
  const oldest = asks.reduce((a, b) => (b.seq < a.seq ? b : a));
  const full = `${plural(asks.length, "ask")} · ${oldest.archon_name}: ${oldest.text}`.replace(CONTROL, " ");
  return { state: "blocked", kind: "question", app: "pleroma", message: cutBytes(full, MAX_MESSAGE_BYTES) };
}

export interface AlerterDeps { mutex: Mutex; send: (r: Report) => boolean /* false: not queued; sent again on the next update */; retryMs?: number /* 2000 */ }

/** Reports the asks to Rex, from one pane only: the one holding the mutex. The others retry for it. */
export class Alerter {
  readonly #mutex: Mutex;
  readonly #send: (r: Report) => boolean;
  readonly #retryMs: number;
  #asks: Ask[] | null = null;
  #sent: string | null = null;
  #sentState: Report["state"] | null = null;
  #timer: ReturnType<typeof setTimeout> | null = null;
  #stopped = false;

  constructor(deps: AlerterDeps) {
    this.#mutex = deps.mutex;
    this.#send = deps.send;
    this.#retryMs = deps.retryMs ?? 2000;
  }

  /** asks while live; null holds the last report; [] reports idle. */
  update(asks: Ask[] | null): void {
    if (this.#stopped) return;
    if (asks !== null) this.#asks = asks;
    this.#sync();
  }

  /** Idle if it holds the mutex and last sent blocked; then release. */
  stop(): void {
    if (this.#stopped) return;
    this.#stopped = true;
    if (this.#timer) clearTimeout(this.#timer);
    this.#timer = null;
    if (!this.#mutex.held) return;
    try {
      if (this.#sentState === "blocked") this.#send({ state: "idle", app: "pleroma" });
    } finally {
      this.#mutex.release();
    }
  }

  #sync(): void {
    if (this.#timer) clearTimeout(this.#timer);
    this.#timer = null;
    let settled = this.#asks === null && this.#mutex.held;
    if (this.#mutex.held || this.#mutex.tryAcquire()) {
      if (this.#asks !== null) {
        const report = reportFor(this.#asks);
        const key = JSON.stringify(report);
        if (key === this.#sent) settled = true;
        else if (this.#send(report)) {
          this.#sent = key;
          this.#sentState = report.state;
          settled = true;
        }
      }
    }
    // Not holding, or a send not queued: look again soon.
    if (!settled && !this.#stopped) {
      this.#timer = setTimeout(() => this.#sync(), this.#retryMs);
      (this.#timer as { unref?: () => void }).unref?.();
    }
  }
}

/** The asks while live; null while connecting, unreachable, unauthorized or bad_reply; [] for not_running and unavailable. */
export function asksForAlert(s: Snapshot): Ask[] | null {
  const link = s.link;
  if (link.kind === "live") return s.state?.asks ?? null;
  if (link.kind === "down" && (link.reason === "not_running" || link.reason === "unavailable")) return [];
  return null;
}
