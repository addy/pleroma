import { afterEach, beforeEach, expect, test } from "bun:test";
import { mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { ApiClient } from "./client";
import { startFake, type FakeServer } from "../../dev/fake-server";
import { sketchState } from "../../dev/fixtures";

let dir = "";
let fake: FakeServer | null = null;
beforeEach(async () => { dir = await mkdtemp(join(tmpdir(), "pleroma-ui-client-")); });
afterEach(async () => { await fake?.stop(); fake = null; await rm(dir, { recursive: true, force: true }); });

const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));

test("state() returns the validated view", async () => {
  fake = await startFake({ dataDir: dir });
  const r = await new ApiClient({ dataDir: dir }).state();
  expect(r.ok).toBe(true);
  if (r.ok) {
    expect(r.value.seq).toBe(42);
    expect(r.value.archons.map((a) => a.id)).toEqual(["sabaoth", "iao", "horaios"]);
  }
});

test("command() sends the P2 body", async () => {
  fake = await startFake({ dataDir: dir });
  const r = await new ApiClient({ dataDir: dir }).command({ answer: { ask: 40, text: "Clerk" } });
  expect(r).toMatchObject({ ok: true, value: { events: [], names: {} } });
  expect(fake.commands.at(-1)).toEqual({ answer: { ask: 40, text: "Clerk" } });
  const req = fake.requests.at(-1)!;
  expect(req.method).toBe("POST");
  expect(req.path).toBe("/v1/command");
  expect(req.headers["authorization"]).toBe("Bearer " + fake.token);
  expect(req.headers["origin"]).toBeUndefined();
});

test("a refusal keeps the server's words", async () => {
  fake = await startFake({ dataDir: dir });
  const message = "That ask is a stuck prompt or an alert. Jump to the tab, pause the Familiar, or dismiss it.";
  fake.onCommand = () => ({ status: 409, body: { ok: false, code: "bad_state", message } });
  const r = await new ApiClient({ dataDir: dir }).command({ dismiss: { ask: 1 } });
  expect(r).toEqual({ ok: false, code: "bad_state", message, status: 409 });
});

test("a 401 re-reads server.json once", async () => {
  fake = await startFake({ dataDir: dir });
  const c = new ApiClient({ dataDir: dir });
  expect((await c.state()).ok).toBe(true);
  await fake.stop();
  fake = await startFake({ dataDir: dir, token: "a-new-token" });
  const r = await c.state();
  expect(r.ok).toBe(true);

  // A wrong token on disk: one retry, then unauthorized.
  const info = JSON.parse(await Bun.file(join(dir, "server.json")).text());
  await writeFile(join(dir, "server.json"), JSON.stringify({ ...info, admin_token: "wrong" }));
  const c2 = new ApiClient({ dataDir: dir });
  const before = fake.requests.length;
  const bad = await c2.state();
  expect(bad).toMatchObject({ ok: false, code: "unauthorized", status: 401 });
  expect(fake.requests.length - before).toBe(2);
});

test("no server.json is not_running; a dead port is unreachable", async () => {
  const c = new ApiClient({ dataDir: dir });
  expect(await c.state()).toMatchObject({ ok: false, code: "not_running" });
  fake = await startFake({ dataDir: dir });
  const info = JSON.parse(await Bun.file(join(dir, "server.json")).text());
  await fake.stop();
  fake = null;
  await writeFile(join(dir, "server.json"), JSON.stringify(info));
  const c2 = new ApiClient({ dataDir: dir });
  expect(await c2.state()).toMatchObject({ ok: false, code: "unreachable" });
});

test("a slow jump waits; a slower one times out", async () => {
  fake = await startFake({ dataDir: dir });
  const c = new ApiClient({ dataDir: dir, jumpTimeoutMs: 300 });
  fake.onJump = async () => { await sleep(100); return { ok: true, jumped: true, session: "s1", message: "Jumped to the tab." }; };
  const ok = await c.jump({ ask: 40 });
  expect(ok).toMatchObject({ ok: true, value: { jumped: true, session: "s1", message: "Jumped to the tab." } });
  expect(fake.jumps.at(-1)).toEqual({ ask: 40 });

  fake.onJump = async () => { await sleep(1000); return { ok: true, jumped: true, session: null, message: "late" }; };
  const t0 = Date.now();
  const slow = await c.jump({ agent: "sabaoth/tests" });
  expect(slow).toMatchObject({ ok: false, code: "timeout" });
  expect(Date.now() - t0).toBeLessThan(600);
});

test("a bad reply is bad_reply, not a throw", async () => {
  fake = await startFake({ dataDir: dir });
  fake.failNext(200, { ok: true, archons: 7 });
  const r = await new ApiClient({ dataDir: dir }).state();
  expect(r).toMatchObject({ ok: false, code: "bad_reply" });
});

test("events() yields seqs and ends on a drop", async () => {
  fake = await startFake({ dataDir: dir });
  const c = new ApiClient({ dataDir: dir });
  const got: number[] = [];
  const done = (async () => { for await (const s of c.events(42, new AbortController().signal)) got.push(s); })();
  await sleep(100);
  fake.setState({ ...fake.state(), seq: 43 });
  await sleep(150);
  fake.setState({ ...fake.state(), seq: 44 });
  await sleep(150);
  fake.dropStreams();
  await done;
  expect(got).toEqual([43, 44]);
});

test("events() ends quietly when its signal aborts, and rejects with the Failure when it can't open", async () => {
  fake = await startFake({ dataDir: dir });
  const c = new ApiClient({ dataDir: dir });
  const ac = new AbortController();
  const got: number[] = [];
  const done = (async () => { for await (const s of c.events(null, ac.signal)) got.push(s); })();
  await sleep(100);
  ac.abort();
  await done;
  expect(got).toEqual([42]);

  fake.failNext(503, { ok: false, code: "unavailable", message: "The server is shutting down." });
  let err: unknown;
  try { for await (const _ of c.events(null, new AbortController().signal)) { /* none */ } } catch (e) { err = e; }
  expect(err).toMatchObject({ ok: false, code: "unavailable", status: 503 });
});

test("the stream outlives the request timeout", async () => {
  fake = await startFake({ dataDir: dir, keepaliveMs: 100 });
  const c = new ApiClient({ dataDir: dir, timeoutMs: 200 });
  const ac = new AbortController();
  const got: number[] = [];
  const done = (async () => { for await (const s of c.events(42, ac.signal)) got.push(s); })();
  await sleep(1000);
  fake.setState({ ...fake.state(), seq: 43 });
  await sleep(200);
  ac.abort();
  await done;
  expect(got).toEqual([43]);
});

test("the epoch rises with a new server", async () => {
  fake = await startFake({ dataDir: dir });
  const c = new ApiClient({ dataDir: dir });
  const a = await c.state();
  expect(a.ok && a.epoch).toBeGreaterThan(0);
  const e1 = a.ok ? a.epoch : -1;
  expect((await c.state()).ok && ((await c.state()) as { epoch: number }).epoch).toBe(e1);

  await fake.stop();
  fake = await startFake({ dataDir: dir, state: sketchState() });
  const b = await c.state(); // the old port is dead: the retry finds the new server
  expect(b).toMatchObject({ ok: true, epoch: e1 + 1 });
  expect(c.epoch).toBe(e1 + 1);

  await fake.stop();
  fake = await startFake({ dataDir: dir, token: "t2" });
  expect(await c.reload()).toBe(true);
  expect(await c.reload()).toBe(false);
  expect(c.epoch).toBe(e1 + 2);
});

test("events() leaves no listener on a long-lived signal across reconnects, and prints no warning", async () => {
  fake = await startFake({ dataDir: dir });
  const c = new ApiClient({ dataDir: dir });
  const ac = new AbortController();
  let live = 0;
  const add = ac.signal.addEventListener.bind(ac.signal);
  const remove = ac.signal.removeEventListener.bind(ac.signal);
  (ac.signal as any).addEventListener = (...a: any[]) => { live++; return (add as any)(...a); };
  (ac.signal as any).removeEventListener = (...a: any[]) => { live--; return (remove as any)(...a); };
  const warns: unknown[] = [];
  const origWarn = console.warn;
  const origEmit = process.emitWarning;
  console.warn = (...a: unknown[]) => { warns.push(a); };
  process.emitWarning = ((w: unknown) => { warns.push(w); }) as typeof process.emitWarning;
  try {
    for (let i = 0; i < 20; i++) {
      const got: number[] = [];
      const done = (async () => { for await (const s of c.events(null, ac.signal)) got.push(s); })();
      for (let w = 0; w < 50 && got.length === 0; w++) await sleep(10);
      fake.dropStreams();
      await done;
      expect(got.length).toBeGreaterThan(0);
    }
  } finally {
    console.warn = origWarn;
    process.emitWarning = origEmit;
  }
  expect(live).toBe(0);
  expect(warns).toEqual([]);
});

test("kamea() fetches and parses contract K with URL-encoded id", async () => {
  fake = await startFake({ dataDir: dir });
  const fixture = await Bun.file(resolve(import.meta.dir, "../../../pleroma/test/fixtures/kamea/contract-k.json")).json();
  let seenId = "";
  fake.onKamea = (id) => { seenId = id; return fixture; };
  const r = await new ApiClient({ dataDir: dir }).kamea("ialdabaoth 2/a");
  expect(r.ok).toBe(true);
  expect(seenId).toBe("ialdabaoth 2/a");
  const req = fake.requests.at(-1)!;
  expect(req.method).toBe("GET");
  expect(req.path).toBe("/v1/kamea/ialdabaoth%202%2Fa");
  if (r.ok) {
    expect(r.value.archon).toBe("ialdabaoth-2");
    expect(r.value.balance.word).toBe("harmonic");
  }

  fake.onKamea = () => ({ ok: true, kamea: { archon: "bad" } });
  const bad = await new ApiClient({ dataDir: dir }).kamea("ialdabaoth-2");
  expect(bad).toMatchObject({ ok: false, code: "bad_reply", path: "kamea.name" });

  fake.onKamea = () => ({ status: 404, body: { ok: false, code: "not_found", message: "No such Archon." } });
  const miss = await new ApiClient({ dataDir: dir }).kamea("missing");
  expect(miss).toEqual({ ok: false, code: "not_found", message: "No such Archon.", status: 404 });
});

test("harnesses() and mutateHarness() follow the /v1/harnesses contract", async () => {
  fake = await startFake({ dataDir: dir });
  const c = new ApiClient({ dataDir: dir });

  const initial = await c.harnesses();
  expect(initial.ok).toBe(true);
  if (initial.ok) {
    expect(initial.value.default_agent).toBe("claude");
    expect(initial.value.harnesses.map((h) => h.name)).toContain("copilot");
    expect(initial.value.harnesses.find((h) => h.name === "copilot")?.enabled).toBe(false);
  }

  // 1-click preset add
  const added = await c.mutateHarness({ action: "add", name: "copilot" });
  expect(added.ok).toBe(true);
  expect(fake.harnessRequests.at(-1)).toEqual({ action: "add", name: "copilot" });
  if (added.ok) expect(added.value.harnesses.find((h) => h.name === "copilot")?.enabled).toBe(true);

  // Set default
  const def = await c.mutateHarness({ action: "default", name: "copilot" });
  expect(def.ok).toBe(true);
  if (def.ok) expect(def.value.default_agent).toBe("copilot");

  // Add custom harness
  const custom = await c.mutateHarness({ action: "add", name: "mybot", cmd: "mybot -i {prompt}" });
  expect(custom.ok).toBe(true);
  if (custom.ok) {
    const bot = custom.value.harnesses.find((h) => h.name === "mybot");
    expect(bot).toMatchObject({ builtin: false, preset: false, enabled: true, command: ["mybot", "-i", "{prompt}"] });
  }

  // Remove custom & preset
  const removed = await c.mutateHarness({ action: "remove", name: "copilot" });
  expect(removed.ok).toBe(true);
  if (removed.ok) {
    expect(removed.value.harnesses.find((h) => h.name === "copilot")?.enabled).toBe(false);
    expect(removed.value.default_agent).toBe("claude");
  }

  // Refusal on removing builtin
  const bad = await c.mutateHarness({ action: "remove", name: "claude" });
  expect(bad).toMatchObject({ ok: false, code: "bad_input", status: 400 });
});
