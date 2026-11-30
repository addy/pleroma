import { readServerInfo } from "./discovery";
import { readSse } from "./sse";
import type { CommandReply, Failure, HarnessesView, HarnessRequest, JumpReply, Kamea, Result, ServerInfo, StateView, UserCommand } from "./types";
import { parseCommandReply, parseFailure, parseHarnessesView, parseJumpReply, parseKamea, parseStateView, ReplyError } from "./validate";

export interface ClientOptions { dataDir: string; timeoutMs?: number; jumpTimeoutMs?: number }

const fail = (code: string, message: string): Failure => ({ ok: false, code, message });
const NOT_RUNNING = fail("not_running", "Pleroma isn't running. Start it with: pleroma serve");

export class ApiClient {
  #info: ServerInfo | null = null;
  #epoch = 0;
  readonly #dir: string;
  readonly #timeoutMs: number;
  readonly #jumpTimeoutMs: number;

  constructor(opts: ClientOptions) {
    this.#dir = opts.dataDir;
    this.#timeoutMs = opts.timeoutMs ?? 5000;
    this.#jumpTimeoutMs = opts.jumpTimeoutMs ?? 25000;
  }

  get epoch(): number { return this.#epoch; }
  info(): ServerInfo | null { return this.#info; }

  /** Re-reads server.json. Returns whether it names a new server (port, token, pid or started_ms), which also raises epoch. */
  async reload(): Promise<boolean> {
    const next = await readServerInfo(this.#dir);
    const old = this.#info;
    this.#info = next;
    if (next === null) return false;
    const changed = old === null || old.port !== next.port || old.admin_token !== next.admin_token || old.pid !== next.pid || old.started_ms !== next.started_ms;
    if (changed) this.#epoch++;
    return changed;
  }

  state(): Promise<Result<StateView>> {
    return this.#call("GET", "/v1/state", undefined, this.#timeoutMs, parseStateView);
  }
  command(cmd: UserCommand): Promise<Result<CommandReply>> {
    return this.#call("POST", "/v1/command", { command: cmd }, this.#timeoutMs, parseCommandReply);
  }
  jump(target: { ask: number } | { agent: string }): Promise<Result<JumpReply>> {
    return this.#call("POST", "/v1/jump", target, this.#jumpTimeoutMs, parseJumpReply);
  }
  kamea(id: string): Promise<Result<Kamea>> {
    return this.#call("GET", `/v1/kamea/${encodeURIComponent(id)}`, undefined, this.#timeoutMs, parseKamea);
  }
  harnesses(): Promise<Result<HarnessesView>> {
    return this.#call("GET", "/v1/harnesses", undefined, this.#timeoutMs, parseHarnessesView);
  }
  mutateHarness(req: HarnessRequest): Promise<Result<HarnessesView>> {
    return this.#call("POST", "/v1/harnesses", req, this.#timeoutMs, parseHarnessesView);
  }

  /** The "changed" seqs from /v1/events. timeoutMs covers opening only. Ends when the stream drops or a read fails; rejects with the Failure when it can't open. */
  async *events(since: number | null, signal: AbortSignal): AsyncGenerator<number> {
    const path = since === null ? "/v1/events" : `/v1/events?since=${since}`;
    const hold: { cleanup?: () => void } = {};
    const opened = (await this.#withRetry((info) => this.#fetch(info, "GET", path, undefined, this.#timeoutMs, signal, false, hold))) as Response | Failure;
    if (opened instanceof Response) {
      try {
        for await (const f of readSse(opened.body!)) {
          if (f.event !== "changed") continue;
          let seq: unknown;
          try { seq = (JSON.parse(f.data) as { seq?: unknown }).seq; } catch { continue; }
          if (typeof seq === "number" && Number.isFinite(seq)) yield seq;
        }
      } catch {
        // A failed read ends the stream; the caller reconnects.
      } finally {
        // Closes this request's connection and drops its listener on the caller's signal, however the stream ended.
        hold.cleanup?.();
      }
    } else if (!signal.aborted) {
      throw opened;
    }
  }

  async #call<T>(method: string, path: string, body: unknown, timeoutMs: number, parse: (x: unknown) => T): Promise<Result<T>> {
    const r = await this.#withRetry((info) => this.#fetch(info, method, path, body, timeoutMs, undefined, true));
    if ("code" in r) return r as Failure;
    const { status, json } = r as { status: number; json: unknown };
    const okBody = typeof json === "object" && json !== null && (json as { ok?: unknown }).ok === true;
    if (!okBody) return { ...parseFailure(json, status), code: "bad_reply" };
    try {
      return { ok: true, value: parse(json), epoch: this.#epoch };
    } catch (e) {
      if (e instanceof ReplyError) return { ok: false, code: "bad_reply", message: `The server's reply was wrong: ${e.message}`, status, path: e.path };
      throw e;
    }
  }

  /** Runs fn; after a 401, or an unreachable server that server.json now names differently, re-reads server.json and tries once more. */
  async #withRetry<R extends object>(fn: (info: ServerInfo) => Promise<R | Failure>): Promise<R | Failure> {
    if (this.#info === null) {
      await this.reload();
      if (this.#info === null) return NOT_RUNNING;
    }
    const first = await fn(this.#info);
    const f = first as Partial<Failure> & { status?: number };
    const unauthorized = f.ok === false && f.code === "unauthorized" && f.status === 401;
    const unreachable = f.ok === false && f.code === "unreachable";
    if (!unauthorized && !unreachable) return first;
    const changed = await this.reload();
    if (this.#info === null) return NOT_RUNNING;
    if (unreachable && !changed) return first;
    return fn(this.#info);
  }

  /** One request. With readBody it returns {status, json} for a 2xx (any other status becomes a Failure), with the timer covering the body; without, the Response once its headers are in (a non-2xx becomes a Failure). */
  async #fetch(info: ServerInfo, method: string, path: string, body: unknown, timeoutMs: number, signal: AbortSignal | undefined, readBody: boolean, hold?: { cleanup?: () => void }): Promise<Response | { status: number; json: unknown } | Failure> {
    const ctl = new AbortController();
    let timedOut = false;
    const timer = setTimeout(() => { timedOut = true; ctl.abort(); }, timeoutMs);
    const onAbort = () => ctl.abort();
    if (signal) {
      if (signal.aborted) ctl.abort();
      else signal.addEventListener("abort", onAbort, { once: true });
    }
    // For a stream the controller must outlive this call, so the caller's signal keeps working through it.
    let keepSignal = false;
    try {
      const res = await fetch(`http://127.0.0.1:${info.port}${path}`, {
        method,
        headers: { authorization: `Bearer ${info.admin_token}`, ...(body === undefined ? {} : { "content-type": "application/json" }) },
        body: body === undefined ? undefined : JSON.stringify(body),
        signal: ctl.signal,
      });
      if (!readBody) {
        clearTimeout(timer);
        if (!res.ok) {
          let j: unknown = null;
          try { j = await res.json(); } catch { /* not JSON */ }
          return parseFailure(j, res.status);
        }
        keepSignal = true;
        if (hold) hold.cleanup = () => { ctl.abort(); signal?.removeEventListener("abort", onAbort); };
        return res;
      }
      const text = await res.text();
      let json: unknown = null;
      try { json = JSON.parse(text); } catch { /* left null: bad_reply */ }
      if (!res.ok) return parseFailure(json, res.status);
      return { status: res.status, json };
    } catch (e) {
      if (timedOut || (e instanceof Error && e.name === "TimeoutError")) return fail("timeout", "The server took too long to answer.");
      if (ctl.signal.aborted) return fail("timeout", "The request was cancelled.");
      return fail("unreachable", "Can't reach the Pleroma server. Is it running?");
    } finally {
      clearTimeout(timer);
      if (signal && !keepSignal) signal.removeEventListener("abort", onAbort);
    }
  }
}
