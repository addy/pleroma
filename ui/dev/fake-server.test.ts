import { afterEach, expect, test } from "bun:test";
import { connect } from "node:net";
import { startFake, type FakeServer } from "./fake-server";
import { sketchState } from "./fixtures";
import { readSse } from "../src/api/sse";

let fake: FakeServer | null = null;
afterEach(async () => { await fake?.stop(); fake = null; });

test("the fake makes the real checks", async () => {
  fake = await startFake();
  const base = `http://127.0.0.1:${fake.port}`;
  const noToken = await fetch(base + "/v1/state");
  expect(noToken.status).toBe(401);
  expect((await noToken.json()).code).toBe("unauthorized");

  const origin = await fetch(base + "/v1/state", { headers: { authorization: "Bearer " + fake.token, origin: "http://x" } });
  expect(origin.status).toBe(403);
  expect(await origin.json()).toEqual({ ok: false, code: "forbidden", message: "Requests from browsers aren't accepted." });

  const raw = await new Promise<string>((resolve, reject) => {
    const s = connect(fake!.port, "127.0.0.1", () => s.write(`GET /v1/health HTTP/1.1\r\nHost: evil:1\r\nConnection: close\r\n\r\n`));
    let buf = "";
    s.on("data", (c) => (buf += c));
    s.on("end", () => resolve(buf));
    s.on("error", reject);
  });
  expect(raw.startsWith("HTTP/1.1 403")).toBe(true);

  const health = await fetch(base + "/v1/health");
  expect(health.status).toBe(200);
  expect((await health.json()).ok).toBe(true);
  const ok = await fetch(base + "/v1/state", { headers: { authorization: "Bearer " + fake.token } });
  expect((await ok.json()).seq).toBe(42);
});

async function open(f: FakeServer, since: number | null) {
  const res = await fetch(`http://127.0.0.1:${f.port}/v1/events` + (since === null ? "" : `?since=${since}`), { headers: { authorization: "Bearer " + f.token } });
  expect(res.status).toBe(200);
  return res;
}

test("setState reaches an open stream", async () => {
  fake = await startFake({ state: sketchState() });
  const res = await open(fake, 42);
  const it = readSse(res.body!)[Symbol.asyncIterator]();
  const next = it.next();
  fake.setState({ ...fake.state(), seq: 43 });
  const first = await next;
  expect(first.value).toEqual({ event: "changed", data: '{"seq":43}' });
  await it.return?.(undefined);
});

test("a stream opened with no since gets one frame at once", async () => {
  fake = await startFake({ state: sketchState() });
  const res = await open(fake, null);
  const it = readSse(res.body!)[Symbol.asyncIterator]();
  expect((await it.next()).value).toEqual({ event: "changed", data: '{"seq":42}' });
  await it.return?.(undefined);
});
