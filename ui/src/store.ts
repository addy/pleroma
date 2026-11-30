import type { ApiClient } from "./api/client";
import type { Failure, Kamea, Result, StateView } from "./api/types";

export type DownReason = "not_running" | "unreachable" | "unauthorized" | "unavailable" | "bad_reply";
export type Link =
  | { kind: "connecting" } | { kind: "live" }
  | { kind: "down"; reason: DownReason; message: string };
export interface KameaState { archon: string; data: Kamea | null; loading: boolean; error: string | null }
export interface Snapshot { state: StateView | null; link: Link; stale: boolean; kamea: KameaState | null }
export interface StoreOptions { client: ApiClient; minBackoffMs?: number; maxBackoffMs?: number; notRunningPollMs?: number }

const UNREACHABLE = "Pleroma's server isn't answering.";

function toDown(f: Failure): Link {
  switch (f.code) {
    case "not_running": return { kind: "down", reason: "not_running", message: "Pleroma isn't running." };
    case "unauthorized": return { kind: "down", reason: "unauthorized", message: "Pleroma refused the token in server.json." };
    case "unavailable": return { kind: "down", reason: "unavailable", message: "Pleroma stopped: it can't write its event log." };
    case "bad_reply": return { kind: "down", reason: "bad_reply", message: `Pleroma sent a reply the pane can't read (${f.path ?? "reply"}).` };
    default: return { kind: "down", reason: "unreachable", message: UNREACHABLE };
  }
}

const sameLink = (a: Link, b: Link): boolean =>
  a.kind === b.kind && (a.kind !== "down" || (b.kind === "down" && a.reason === b.reason && a.message === b.message));

/** The pane's one source of truth: the last good state, and how the link to the server is doing. */
export class Store {
  readonly #client: ApiClient;
  readonly #min: number;
  readonly #max: number;
  readonly #notRunningPoll: number;
  readonly #listeners = new Set<() => void>();
  readonly #quit = new AbortController();
  #snap: Snapshot = { state: null, link: { kind: "connecting" }, stale: false, kamea: null };
  #lastEpoch = 0;
  #running: Promise<boolean> | null = null;
  #again = false;
  #kameaArchon: string | null = null;
  #kameaGen = 0;
  #kameaRunning: Promise<void> | null = null;
  #kameaAgain = false;
  #stream: AbortController | null = null;
  #loop: Promise<void> | null = null;
  #stopped = false;

  constructor(opts: StoreOptions) {
    this.#client = opts.client;
    this.#min = opts.minBackoffMs ?? 250;
    this.#max = opts.maxBackoffMs ?? 5000;
    this.#notRunningPoll = opts.notRunningPollMs ?? 1000;
  }

  start(): void {
    if (this.#loop || this.#stopped) return;
    this.#loop = this.#run();
  }

  async stop(): Promise<void> {
    this.#stopped = true;
    this.#quit.abort();
    this.#stream?.abort();
    this.#listeners.clear();
    await this.#loop;
    await this.#running;
    await this.#kameaRunning;
  }

  subscribe(listener: () => void): () => void {
    this.#listeners.add(listener);
    return () => { this.#listeners.delete(listener); };
  }

  getSnapshot(): Snapshot { return this.#snap; }

  /** Sets which Archon's Kamea view is open (or null to close it). Off by default. */
  setKameaArchon(id: string | null): void {
    if (this.#stopped) return;
    if (id === this.#kameaArchon) return;
    this.#kameaArchon = id;
    this.#kameaGen++;
    this.#kameaAgain = false;
    if (id === null) {
      this.#set(this.#snap.state, this.#snap.link, null);
      return;
    }
    this.#set(this.#snap.state, this.#snap.link, { archon: id, data: null, loading: true, error: null });
    this.#kickKamea();
  }

  /** One reload now (after a command). A failure drops the stream, so the loop reconnects. */
  refresh(): void {
    if (this.#stopped || !this.#loop) return;
    this.#kick();
    this.#kickKamea();
  }

  #kick(): void {
    void this.#reload().then((ok) => { if (!ok) this.#stream?.abort(); });
  }

  #kickKamea(): void {
    if (this.#stopped || this.#kameaArchon === null) return;
    if (this.#kameaRunning) {
      this.#kameaAgain = true;
      return;
    }
    const run = (async () => {
      for (;;) {
        this.#kameaAgain = false;
        const id = this.#kameaArchon;
        const gen = this.#kameaGen;
        if (id === null || this.#stopped) { this.#kameaRunning = null; return; }
        let res: Result<Kamea>;
        try {
          res = await this.#client.kamea(id);
        } catch (e) {
          this.#kameaRunning = null;
          throw e;
        }
        if (this.#stopped) { this.#kameaRunning = null; return; }
        if (gen === this.#kameaGen && this.#kameaArchon === id) {
          if (res.ok) {
            this.#set(this.#snap.state, this.#snap.link, { archon: id, data: res.value, loading: false, error: null });
          } else {
            const prev = this.#snap.kamea?.archon === id ? this.#snap.kamea.data : null;
            this.#set(this.#snap.state, this.#snap.link, { archon: id, data: prev, loading: false, error: res.message });
          }
        }
        if (this.#stopped || this.#kameaArchon === null) { this.#kameaRunning = null; return; }
        if (gen !== this.#kameaGen || this.#kameaAgain) continue;
        this.#kameaRunning = null;
        return;
      }
    })();
    this.#kameaRunning = run;
  }

  #set(state: StateView | null, link: Link, kamea: KameaState | null = this.#snap.kamea): void {
    if (this.#stopped) return;
    const cur = this.#snap;
    if (state === cur.state && sameLink(link, cur.link) && kamea === cur.kamea) return;
    this.#snap = { state, link, stale: state !== null && link.kind !== "live", kamea };
    for (const l of [...this.#listeners]) {
      try { l(); } catch { /* one bad listener must not break the store; the pane owns the terminal */ }
    }
  }

  /** Reloads never overlap: one asked for during a run follows it, and any number of asks make one. Resolves with whether the last one worked. */
  #reload(): Promise<boolean> {
    if (this.#running) {
      this.#again = true;
      return this.#running;
    }
    const run = (async () => {
      for (;;) {
        this.#again = false;
        let ok: boolean;
        try { ok = await this.#fetchState(); } catch (e) { this.#running = null; throw e; }
        // Cleared in the same tick as the last check, so a reload can't join a run that is over.
        if (!ok || !this.#again || this.#stopped) { this.#running = null; return ok; }
      }
    })();
    this.#running = run;
    return run;
  }

  async #fetchState(): Promise<boolean> {
    const r = await this.#client.state();
    if (this.#stopped) return false;
    if (!r.ok) {
      this.#set(this.#snap.state, toDown(r));
      return false;
    }
    // A higher epoch is a new server, which may start at a lower seq than the last one.
    const fresh = r.epoch > this.#lastEpoch;
    if (fresh) this.#lastEpoch = r.epoch;
    const cur = this.#snap.state;
    // A reply at or below the current seq from the same server adds nothing: the same snapshot stays.
    const old = cur !== null && !fresh && r.value.seq <= cur.seq;
    this.#set(old ? cur : r.value, { kind: "live" });
    return true;
  }

  async #run(): Promise<void> {
    let delay = this.#min;
    while (!this.#stopped) {
      if (await this.#reload()) {
        delay = this.#min;
        this.#kickKamea();
        await this.#follow();
      }
      if (this.#stopped) break;
      const link = this.#snap.link;
      const wait = link.kind === "down" && link.reason === "not_running" ? this.#notRunningPoll : delay;
      delay = Math.min(delay * 2, this.#max);
      await this.#sleep(wait);
      if (this.#stopped) break;
      try { await this.#client.reload(); } catch { /* the next load reports it */ }
    }
  }

  /** Follows the event stream until it ends, one way or another. */
  async #follow(): Promise<void> {
    const ctl = new AbortController();
    this.#stream = ctl;
    if (this.#stopped) ctl.abort();
    try {
      for await (const seq of this.#client.events(this.#snap.state?.seq ?? null, ctl.signal)) {
        const cur = this.#snap.state;
        if (cur !== null && seq <= cur.seq) continue; // already have it
        this.#kick();
        this.#kickKamea();
      }
    } catch (e) {
      if (!this.#stopped) this.#set(this.#snap.state, toDown(e as Failure));
    } finally {
      ctl.abort();
      if (this.#stream === ctl) this.#stream = null;
    }
    if (!this.#stopped && this.#snap.link.kind === "live") this.#set(this.#snap.state, toDown({ ok: false, code: "unreachable", message: UNREACHABLE }));
  }

  #sleep(ms: number): Promise<void> {
    return new Promise((resolve) => {
      const signal = this.#quit.signal;
      if (signal.aborted) return resolve();
      const done = () => { clearTimeout(t); signal.removeEventListener("abort", done); resolve(); };
      const t = setTimeout(done, ms);
      signal.addEventListener("abort", done, { once: true });
    });
  }
}
