import { afterEach, describe, expect, it } from "bun:test";
import { mkdtemp, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { ApiClient } from "./api/client";
import { Store } from "./store";
import { startFake, type FakeServer } from "../dev/fake-server";
import { sketchState } from "../dev/fixtures";

const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));
async function until(cond: () => boolean, ms: number, what: string): Promise<void> {
  const end = performance.now() + ms;
  while (!cond()) {
    if (performance.now() > end) throw new Error(`timed out waiting for ${what}`);
    await sleep(5);
  }
}
const at = (seq: number) => ({ ...sketchState(), seq });

const fakes: FakeServer[] = [];
const stores: Store[] = [];
const dirs: string[] = [];
afterEach(async () => {
  for (const s of stores.splice(0)) await s.stop();
  for (const f of fakes.splice(0)) await f.stop();
  for (const d of dirs.splice(0)) await rm(d, { recursive: true, force: true });
});
async function fake(opts: Parameters<typeof startFake>[0] = {}): Promise<FakeServer> {
  const f = await startFake(opts);
  fakes.push(f);
  return f;
}
function store(dataDir: string): Store {
  const s = new Store({ client: new ApiClient({ dataDir, timeoutMs: 1000 }), minBackoffMs: 20, maxBackoffMs: 160 });
  stores.push(s);
  s.start();
  return s;
}
const live = (s: Store) => s.getSnapshot().link.kind === "live";

function stubClient(calls: { n: number }, onState?: () => void): ApiClient {
  return {
    async state() {
      calls.n++;
      onState?.();
      return { ok: true, epoch: 1, value: at(100 + calls.n) };
    },
    async reload() { return true; },
    async *events(_since: number | null, signal: AbortSignal) {
      await new Promise<void>((r) => signal.addEventListener("abort", () => r(), { once: true }));
    },
  } as unknown as ApiClient;
}

describe("store reload edge", () => {
  it("a reload asked for right as a run ends still happens", async () => {
    for (const depth of [0, 1, 2, 3, 4, 6]) {
      const calls = { n: 0 };
      const s = new Store({ client: stubClient(calls), minBackoffMs: 20, maxBackoffMs: 160 });
      stores.push(s);
      s.start();
      await until(() => calls.n >= 1 && live(s), 500, "first load");
      const before = calls.n;
      let go = false;
      // The listener fires inside the run; ask again a few microtasks later, around the moment the run ends.
      const off = s.subscribe(() => {
        if (go) return;
        go = true;
        let k = depth;
        const tick = (): void => { if (k-- > 0) queueMicrotask(tick); else s.refresh(); };
        queueMicrotask(tick);
      });
      s.refresh();
      await until(() => calls.n >= before + 2, 500, `second reload at depth ${depth}`);
      off();
      await s.stop();
    }
  });

  it("a listener that throws doesn't break the store", async () => {
    const calls = { n: 0 };
    const s = new Store({ client: stubClient(calls), minBackoffMs: 20, maxBackoffMs: 160 });
    stores.push(s);
    s.subscribe(() => { throw new Error("bad listener"); });
    let seen = 0;
    s.subscribe(() => { seen++; });
    s.start();
    await until(() => live(s), 500, "live");
    expect(seen).toBeGreaterThan(0);
    s.refresh();
    await until(() => calls.n >= 2, 500, "second load");
    expect(s.getSnapshot().state?.seq).toBeGreaterThan(100);
  });
});

describe("store", () => {
  it("goes live with the first state", async () => {
    const f = await fake();
    const s = store(f.dataDir);
    expect(s.getSnapshot().link.kind).toBe("connecting");
    await until(() => live(s), 1000, "live");
    expect(s.getSnapshot().state?.seq).toBe(42);
    expect(s.getSnapshot().stale).toBe(false);
  });

  it("changed reloads", async () => {
    const f = await fake();
    const s = store(f.dataDir);
    await until(() => live(s), 1000, "live");
    f.setState(at(43));
    await until(() => s.getSnapshot().state?.seq === 43, 500, "seq 43");
  });

  it("returns the same snapshot until something changes", async () => {
    const f = await fake();
    const s = store(f.dataDir);
    await until(() => live(s), 1000, "live");
    const a = s.getSnapshot();
    s.refresh();
    await sleep(100);
    expect(s.getSnapshot()).toBe(a);
  });

  it("a burst never overlaps reloads", async () => {
    const f = await fake();
    const s = store(f.dataDir);
    await until(() => live(s), 1000, "live");
    const times: number[] = [];
    const push = f.requests.push.bind(f.requests);
    f.requests.push = (...r) => { if (r[0]!.path === "/v1/state") times.push(performance.now()); return push(...r); };
    f.stateDelayMs = 50;
    for (let i = 1; i <= 20; i++) f.setState(at(42 + i));
    await until(() => s.getSnapshot().state?.seq === 62, 1500, "seq 62");
    await sleep(150);
    expect(times.length).toBeGreaterThanOrEqual(1);
    expect(times.length).toBeLessThanOrEqual(2);
    for (let i = 1; i < times.length; i++) expect(times[i]! - times[i - 1]!).toBeGreaterThanOrEqual(40);
    expect(s.getSnapshot().state?.seq).toBe(62);
  });

  it("a lower seq from the same server is dropped", async () => {
    const f = await fake();
    const s = store(f.dataDir);
    await until(() => live(s), 1000, "live");
    const before = f.requests.filter((r) => r.path === "/v1/state").length;
    f.setState(at(41));
    s.refresh();
    await until(() => f.requests.filter((r) => r.path === "/v1/state").length > before, 500, "the reload");
    await sleep(100);
    expect(s.getSnapshot().state?.seq).toBe(42);
    expect(live(s)).toBe(true);
  });

  it("a new server may start lower", async () => {
    const dir = await mkdtemp(join(tmpdir(), "pleroma-store-"));
    dirs.push(dir);
    const f = await fake({ dataDir: dir });
    const s = store(dir);
    await until(() => live(s), 1000, "live");
    await f.stop();
    fakes.splice(fakes.indexOf(f), 1);
    await fake({ dataDir: dir, state: at(5) });
    await until(() => s.getSnapshot().state?.seq === 5, 3000, "seq 5");
    expect(live(s)).toBe(true);
  });

  it("a restarted server is found again", async () => {
    const dir = await mkdtemp(join(tmpdir(), "pleroma-store-"));
    dirs.push(dir);
    const f = await fake({ dataDir: dir });
    const s = store(dir);
    await until(() => live(s), 1000, "live");
    await f.stop();
    fakes.splice(fakes.indexOf(f), 1);
    await until(() => s.getSnapshot().link.kind === "down", 1000, "down");
    expect(s.getSnapshot().state?.seq).toBe(42);
    expect(s.getSnapshot().stale).toBe(true);
    const g = await fake({ dataDir: dir, token: "b".repeat(32), state: at(50) });
    await until(() => live(s), 2000, "live again");
    expect(s.getSnapshot().state?.seq).toBe(50);
    expect(s.getSnapshot().stale).toBe(false);
    const rejected = g.requests.filter((r) => r.headers.authorization !== `Bearer ${g.token}`).length;
    expect(rejected).toBeLessThanOrEqual(1);
  });

  it("no server.json is not_running, polled", async () => {
    const dir = await mkdtemp(join(tmpdir(), "pleroma-store-"));
    dirs.push(dir);
    const s = store(dir);
    await until(() => s.getSnapshot().link.kind === "down", 1000, "down");
    expect(s.getSnapshot().link).toEqual({ kind: "down", reason: "not_running", message: "Pleroma isn't running." });
    expect(s.getSnapshot().state).toBeNull();
    expect(s.getSnapshot().stale).toBe(false);
    await fake({ dataDir: dir });
    await until(() => live(s), 1500, "live");
  });

  it("a 503 is unavailable", async () => {
    const f = await fake();
    f.failNext(503, { ok: false, code: "unavailable", message: "no log" });
    const s = store(f.dataDir);
    await until(() => s.getSnapshot().link.kind === "down", 1000, "down");
    expect(s.getSnapshot().link).toEqual({ kind: "down", reason: "unavailable", message: "Pleroma stopped: it can't write its event log." });
    await until(() => live(s), 1000, "recovery");
  });

  it("a wrong token is unauthorized", async () => {
    const dir = await mkdtemp(join(tmpdir(), "pleroma-store-"));
    dirs.push(dir);
    // A server whose server.json carries a token the server doesn't accept.
    const g = await fake({ dataDir: dir, token: "c".repeat(32) });
    const info = JSON.parse(await Bun.file(join(dir, "server.json")).text());
    await Bun.write(join(dir, "server.json"), JSON.stringify({ ...info, admin_token: "wrong" }));
    const t = store(dir);
    await until(() => t.getSnapshot().link.kind === "down", 1500, "down");
    expect(t.getSnapshot().link).toEqual({ kind: "down", reason: "unauthorized", message: "Pleroma refused the token in server.json." });
    expect(g.requests.length).toBeGreaterThan(0);
  });

  it("stop ends everything", async () => {
    const f = await fake();
    const s = store(f.dataDir);
    await until(() => live(s), 1000, "live");
    let calls = 0;
    s.subscribe(() => { calls++; });
    await s.stop();
    const n = f.requests.length;
    f.setState(at(70));
    f.dropStreams();
    s.refresh();
    await sleep(300);
    expect(f.requests.length).toBe(n);
    expect(calls).toBe(0);
  });
});

const CONTRACT_K_PATH = resolve(import.meta.dir, "../../pleroma/test/fixtures/kamea/contract-k.json");

describe("store kamea", () => {
  it("is off by default and never fetches until opened", async () => {
    const f = await fake();
    const s = store(f.dataDir);
    await until(() => live(s), 1000, "live");
    expect(s.getSnapshot().kamea).toBeNull();
    f.setState(at(43));
    await until(() => s.getSnapshot().state?.seq === 43, 500, "seq 43");
    await sleep(50);
    expect(f.requests.filter((r) => r.path.startsWith("/v1/kamea/"))).toHaveLength(0);
  });

  it("fetches on open, refetches on changed, switches archons, and clears on close", async () => {
    const fixture = await Bun.file(CONTRACT_K_PATH).json();
    const f = await fake();
    let version = 1;
    f.onKamea = (id) => ({
      ok: true,
      kamea: { ...fixture.kamea, archon: id, name: id === "iao" ? "Iao" : "Ialdabaoth", balance: { ...fixture.kamea.balance, word: version === 1 ? "forming" : "harmonic" } },
    });
    const s = store(f.dataDir);
    await until(() => live(s), 1000, "live");

    s.setKameaArchon("ialdabaoth-2");
    expect(s.getSnapshot().kamea).toMatchObject({ archon: "ialdabaoth-2", loading: true, data: null });
    await until(() => s.getSnapshot().kamea?.data?.balance.word === "forming", 1000, "first kamea");
    expect(s.getSnapshot().kamea?.loading).toBe(false);

    version = 2;
    f.setState(at(43));
    await until(() => s.getSnapshot().kamea?.data?.balance.word === "harmonic", 1000, "refetched kamea on changed");

    s.setKameaArchon("iao");
    await until(() => s.getSnapshot().kamea?.data?.archon === "iao", 1000, "switched to iao");
    expect(s.getSnapshot().kamea?.data?.name).toBe("Iao");

    const countBeforeClose = f.requests.filter((r) => r.path.startsWith("/v1/kamea/")).length;
    s.setKameaArchon(null);
    expect(s.getSnapshot().kamea).toBeNull();
    f.setState(at(44));
    await until(() => s.getSnapshot().state?.seq === 44, 500, "seq 44");
    await sleep(50);
    expect(f.requests.filter((r) => r.path.startsWith("/v1/kamea/")).length).toBe(countBeforeClose);
  });

  it("discards a slow reply for the previous archon when selection moves", async () => {
    const fixture = await Bun.file(CONTRACT_K_PATH).json();
    const f = await fake();
    f.onKamea = async (id) => {
      if (id === "slow") await sleep(120);
      return { ok: true, kamea: { ...fixture.kamea, archon: id, name: id } };
    };
    const s = store(f.dataDir);
    await until(() => live(s), 1000, "live");

    s.setKameaArchon("slow");
    await sleep(20);
    s.setKameaArchon("fast");
    await until(() => s.getSnapshot().kamea?.data?.archon === "fast", 1000, "fast kamea");
    await sleep(150);
    expect(s.getSnapshot().kamea?.archon).toBe("fast");
    expect(s.getSnapshot().kamea?.data?.archon).toBe("fast");
  });

  it("records kamea error without dropping the live link", async () => {
    const f = await fake();
    f.onKamea = () => ({ status: 404, body: { ok: false, code: "not_found", message: "No such Archon." } });
    const s = store(f.dataDir);
    await until(() => live(s), 1000, "live");

    s.setKameaArchon("missing");
    await until(() => s.getSnapshot().kamea?.error === "No such Archon.", 1000, "kamea error");
    expect(live(s)).toBe(true);
    expect(s.getSnapshot().kamea?.loading).toBe(false);
  });
});
