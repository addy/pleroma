import { mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import type { HarnessesView, HarnessInfo, StateView } from "../src/api/types";
import { sketchState } from "./fixtures";

export interface FakeServer {
  readonly port: number;
  readonly token: string;
  readonly dataDir: string;
  state(): StateView;
  setState(next: StateView): void;
  harnesses(): HarnessesView;
  setHarnesses(next: HarnessesView): void;
  readonly requests: Array<{ method: string; path: string; headers: Record<string, string> }>;
  readonly commands: unknown[];
  readonly jumps: unknown[];
  readonly harnessRequests: unknown[];
  onCommand: (cmd: unknown) => unknown | Promise<unknown>;
  onJump: (body: unknown) => unknown | Promise<unknown>;
  onKamea: (archon: string) => unknown | Promise<unknown>;
  onHarnesses: () => unknown | Promise<unknown>;
  onMutateHarness: (body: unknown) => unknown | Promise<unknown>;
  stateDelayMs: number;
  failNext(status: number, body: unknown): void;
  dropStreams(): void;
  stop(): Promise<void>;
}

interface Stream { send(text: string): void; push(seq: number): void; close(): void; last: number }

const json = (status: number, body: unknown) =>
  new Response(JSON.stringify(body), { status, headers: { "content-type": "application/json" } });
const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));

export function defaultHarnessesView(): HarnessesView {
  return {
    default_agent: "claude",
    harnesses: [
      {
        name: "claude", builtin: true, preset: false, enabled: true, available: true,
        glyph: "", description: "Claude Code (native hooks & MCP)", command: ["claude"],
      },
      {
        name: "agy", builtin: true, preset: false, enabled: true, available: true,
        glyph: "✦", description: "Antigravity CLI (native hooks & MCP)", command: ["agy"],
      },
      {
        name: "copilot", builtin: false, preset: true, enabled: false, available: true,
        glyph: "◈", description: "GitHub Copilot CLI",
        command: ["copilot", "--allow-all-tools", "--additional-mcp-config", "{mcp_json}", "--add-dir", "{shared}", "-i", "{prompt}"],
      },
      {
        name: "codex", builtin: false, preset: true, enabled: false, available: false,
        glyph: "◎", description: "OpenAI Codex CLI",
        command: ["codex", "-C", "{cwd}", "{prompt}"],
      },
      {
        name: "opencode", builtin: false, preset: true, enabled: false, available: false,
        glyph: "⬡", description: "OpenCode CLI",
        command: ["opencode", "{cwd}", "-p", "{prompt}"],
      },
      {
        name: "gemini", builtin: false, preset: true, enabled: false, available: false,
        glyph: "✧", description: "Gemini CLI",
        command: ["gemini", "-i", "{prompt}"],
      },
    ],
  };
}

/** A handler's value is a status wrapper only when its keys are exactly status (a number) and body. */
function reply(v: unknown): Response {
  if (typeof v === "object" && v !== null && !Array.isArray(v)) {
    const keys = Object.keys(v).sort();
    if (keys.length === 2 && keys[0] === "body" && keys[1] === "status" && typeof (v as { status: unknown }).status === "number") {
      const w = v as { status: number; body: unknown };
      return json(w.status, w.body);
    }
  }
  return json(200, v);
}

/** A stand-in for the real server: P2's Host, Origin and Bearer checks, and its SSE frames. */
export async function startFake(opts: { dataDir?: string; token?: string; state?: StateView; harnesses?: HarnessesView; keepaliveMs?: number } = {}): Promise<FakeServer> {
  const ownDir = opts.dataDir === undefined;
  const dataDir = opts.dataDir ?? (await mkdtemp(join(tmpdir(), "pleroma-fake-")));
  const token = opts.token ?? crypto.randomUUID().replaceAll("-", "");
  const keepaliveMs = opts.keepaliveMs ?? 10_000;
  const enc = new TextEncoder();
  let current: StateView = opts.state ?? sketchState();
  let currentHarnesses: HarnessesView = opts.harnesses ? structuredClone(opts.harnesses) : defaultHarnessesView();
  let failure: { status: number; body: unknown } | null = null;
  const streams = new Set<Stream>();

  function mutateDefault(body: unknown): unknown {
    const b = (body ?? {}) as Record<string, unknown>;
    const action = typeof b.action === "string" ? b.action : "";
    const name = typeof b.name === "string" ? b.name.trim() : "";
    if (!name) return { status: 400, body: { ok: false, code: "bad_input", message: "Harness name is required." } };
    const existing = currentHarnesses.harnesses.find((h) => h.name === name);
    if (action === "add") {
      const cmd = typeof b.cmd === "string" ? b.cmd.trim() : "";
      if (existing?.builtin) return { status: 400, body: { ok: false, code: "bad_input", message: `${name} is a built-in harness.` } };
      if (existing && existing.preset && !cmd) {
        existing.enabled = true;
        return { ok: true, ...structuredClone(currentHarnesses) };
      }
      if (!cmd) return { status: 400, body: { ok: false, code: "bad_input", message: `Unknown preset "${name}": provide a command.` } };
      const argv = cmd.split(/\s+/).filter(Boolean);
      const glyph = typeof b.glyph === "string" && b.glyph.trim() ? b.glyph.trim() : "◈";
      const description = typeof b.description === "string" && b.description.trim() ? b.description.trim() : "Custom harness";
      if (existing) {
        existing.enabled = true;
        existing.command = argv;
        existing.glyph = glyph;
        existing.description = description;
      } else {
        const added: HarnessInfo = {
          name, builtin: false, preset: false, enabled: true, available: true,
          glyph, description, command: argv,
        };
        currentHarnesses.harnesses.push(added);
      }
      return { ok: true, ...structuredClone(currentHarnesses) };
    }
    if (action === "remove") {
      if (!existing) return { status: 404, body: { ok: false, code: "not_found", message: `No harness named "${name}".` } };
      if (existing.builtin) return { status: 400, body: { ok: false, code: "bad_input", message: `${name} is built-in and cannot be removed.` } };
      if (existing.preset) existing.enabled = false;
      else currentHarnesses.harnesses = currentHarnesses.harnesses.filter((h) => h.name !== name);
      if (currentHarnesses.default_agent === name) currentHarnesses.default_agent = "claude";
      return { ok: true, ...structuredClone(currentHarnesses) };
    }
    if (action === "default") {
      if (!existing || !existing.enabled) {
        return { status: 400, body: { ok: false, code: "bad_input", message: `Enable "${name}" before making it the default.` } };
      }
      currentHarnesses.default_agent = name;
      return { ok: true, ...structuredClone(currentHarnesses) };
    }
    return { status: 400, body: { ok: false, code: "bad_input", message: `Unknown harness action "${action}".` } };
  }

  const fake: FakeServer = {
    port: 0, token, dataDir,
    state: () => current,
    setState(next) {
      current = next;
      for (const s of streams) if (s.last !== next.seq) s.push(next.seq);
    },
    harnesses: () => currentHarnesses,
    setHarnesses(next) { currentHarnesses = structuredClone(next); },
    requests: [], commands: [], jumps: [], harnessRequests: [],
    onCommand: () => ({ ok: true, events: [], names: {} }),
    onJump: () => ({ ok: true, jumped: true, session: "session:fake", message: "Jumped to the tab." }),
    onKamea: () => ({ status: 404, body: { ok: false, code: "not_found", message: "No such Archon." } }),
    onHarnesses: () => ({ ok: true, ...structuredClone(currentHarnesses) }),
    onMutateHarness: (body) => mutateDefault(body),
    stateDelayMs: 0,
    failNext(status, body) { failure = { status, body }; },
    dropStreams() { for (const s of [...streams]) s.close(); },
    async stop() {
      fake.dropStreams();
      server.stop(true);
      try {
        const info = JSON.parse(await readFile(join(dataDir, "server.json"), "utf8"));
        if (info.port === server.port) await rm(join(dataDir, "server.json"), { force: true });
      } catch { /* already gone */ }
      if (ownDir) await rm(dataDir, { recursive: true, force: true });
    },
  };

  function events(since: number | null): Response {
    let stream: Stream;
    let timer: ReturnType<typeof setInterval> | undefined;
    const body = new ReadableStream<Uint8Array>({
      start(c) {
        let closed = false;
        stream = {
          last: since ?? -1,
          send(text) { if (!closed) try { c.enqueue(enc.encode(text)); } catch { closed = true; } },
          push(seq) { stream.last = seq; stream.send(`event: changed\ndata: {"seq":${seq}}\n\n`); },
          close() {
            if (closed) return;
            closed = true;
            clearInterval(timer);
            streams.delete(stream);
            try { c.close(); } catch { /* already closed */ }
          },
        };
        streams.add(stream);
        stream.send(": connected\n\n"); // gets the headers out before the first frame
        timer = setInterval(() => stream.send(": keepalive\n\n"), keepaliveMs);
        if (since === null || current.seq > since) stream.push(current.seq);
      },
      cancel() { clearInterval(timer); streams.delete(stream); },
    });
    return new Response(body, { headers: { "content-type": "text/event-stream", "cache-control": "no-cache" } });
  }

  const server = Bun.serve({
    port: 0,
    hostname: "127.0.0.1",
    idleTimeout: 0,
    async fetch(req) {
      const url = new URL(req.url);
      const headers: Record<string, string> = {};
      req.headers.forEach((v, k) => (headers[k] = v));
      fake.requests.push({ method: req.method, path: url.pathname + url.search, headers });

      const host = (req.headers.get("host") ?? "").toLowerCase();
      if ((host !== `127.0.0.1:${server.port}` && host !== `localhost:${server.port}`) || req.headers.has("origin")) {
        return json(403, { ok: false, code: "forbidden", message: "Requests from browsers aren't accepted." });
      }
      if (url.pathname === "/v1/health") return json(200, { ok: true, version: "0.1.0", pid: process.pid });
      if (req.headers.get("authorization") !== `Bearer ${token}`) {
        return json(401, { ok: false, code: "unauthorized", message: "Missing or wrong token." });
      }
      if (failure) {
        const f = failure;
        failure = null;
        return json(f.status, f.body);
      }
      const route = `${req.method} ${url.pathname}`;
      if (route === "GET /v1/state") {
        if (fake.stateDelayMs > 0) await sleep(fake.stateDelayMs);
        return json(200, { ok: true, ...current });
      }
      if (route === "GET /v1/events") {
        const since = url.searchParams.get("since");
        return events(since === null ? null : Number(since));
      }
      if (req.method === "GET" && url.pathname.startsWith("/v1/kamea/")) {
        const id = decodeURIComponent(url.pathname.slice("/v1/kamea/".length));
        return reply(await fake.onKamea(id));
      }
      if (route === "GET /v1/harnesses") {
        return reply(await fake.onHarnesses());
      }
      if (route === "POST /v1/harnesses") {
        let body: unknown;
        try { body = await req.json(); } catch { return json(400, { ok: false, code: "bad_input", message: "The body isn't JSON." }); }
        fake.harnessRequests.push(body);
        return reply(await fake.onMutateHarness(body));
      }
      if (route === "POST /v1/command" || route === "POST /v1/jump") {
        let body: unknown;
        try { body = await req.json(); } catch { return json(400, { ok: false, code: "bad_input", message: "The body isn't JSON." }); }
        if (route === "POST /v1/jump") {
          fake.jumps.push(body);
          return reply(await fake.onJump(body));
        }
        const cmd = (body as { command?: unknown } | null)?.command;
        fake.commands.push(cmd);
        return reply(await fake.onCommand(cmd));
      }
      return json(404, { ok: false, code: "not_found", message: "No such route." });
    },
  });
  (fake as { port: number }).port = server.port!;

  await writeFile(join(dataDir, "server.json"), JSON.stringify({ port: server.port, pid: process.pid, admin_token: token, version: "0.1.0", started_ms: Date.now() }));
  return fake;
}
