import { test, expect } from "bun:test";
import { readSse, type SseFrame } from "./sse";

const enc = new TextEncoder();
function stream(bytes: Uint8Array, n: number): ReadableStream<Uint8Array> {
  let i = 0;
  return new ReadableStream({
    pull(c) {
      if (i >= bytes.length) return c.close();
      c.enqueue(bytes.slice(i, i + n));
      i += n;
    },
  });
}
async function all(s: ReadableStream<Uint8Array>): Promise<SseFrame[]> {
  const out: SseFrame[] = [];
  for await (const f of readSse(s)) out.push(f);
  return out;
}

test("frames split at every byte boundary", async () => {
  const bytes = enc.encode('event: changed\ndata: {"seq":3}\n\n: keepalive\n\nevent: changed\r\ndata: a\r\ndata: b\r\n\r\n');
  for (const n of [1, 2, 3, 7]) {
    expect(await all(stream(bytes, n))).toEqual([
      { event: "changed", data: '{"seq":3}' },
      { event: "changed", data: "a\nb" },
    ]);
  }
});

test("multi-byte characters split across chunks survive", async () => {
  const txt = "h" + String.fromCodePoint(233) + "llo " + String.fromCodePoint(0x1f600);
  expect(await all(stream(enc.encode("data: " + txt + "\n\n"), 1))).toEqual([{ event: "", data: txt }]);
});

test("a stream that ends mid-frame yields nothing for it", async () => {
  expect(await all(stream(enc.encode("event: changed\ndata: 1\n\nevent: changed\ndata: 2\n"), 4))).toEqual([{ event: "changed", data: "1" }]);
  expect(await all(stream(enc.encode("data: x"), 3))).toEqual([]);
});

test("a CR-only stream parses like LF", async () => {
  const bytes = enc.encode("event: changed\rdata: 1\r\rdata: a\r\ndata: b\r\n\r\n");
  for (const n of [1, 2, 3, 100]) {
    expect(await all(stream(bytes, n))).toEqual([
      { event: "changed", data: "1" },
      { event: "", data: "a\nb" },
    ]);
  }
});

test("a CRLF split across chunks is one line end", async () => {
  const body = new ReadableStream<Uint8Array>({
    start(c) {
      c.enqueue(enc.encode("data: 1\r"));
      c.enqueue(enc.encode("\n\r"));
      c.enqueue(enc.encode("\ndata: 2\r\n\r\n"));
      c.close();
    },
  });
  expect(await all(body)).toEqual([{ event: "", data: "1" }, { event: "", data: "2" }]);
});

test("an event-only frame is ignored", async () => {
  expect(await all(stream(enc.encode("event: ping\n\nevent: changed\ndata: 1\n\n"), 5))).toEqual([{ event: "changed", data: "1" }]);
});

test("an over-long line fails the stream", async () => {
  let cancelled = false;
  const big = enc.encode("x".repeat(64 * 1024));
  let sent = 0;
  const body = new ReadableStream<Uint8Array>({
    pull(c) { if (sent++ < 40) c.enqueue(big); else c.close(); },
    cancel() { cancelled = true; },
  });
  await expect(all(body)).rejects.toThrow(/too long/);
  expect(cancelled).toBe(true);
});

test("breaking out early cancels the underlying stream", async () => {
  let cancelled = false;
  let i = 0;
  const body = new ReadableStream<Uint8Array>({
    pull(c) { c.enqueue(enc.encode("data: " + i++ + "\n\n")); },
    cancel() { cancelled = true; },
  });
  for await (const f of readSse(body)) {
    expect(f.data).toBe("0");
    break;
  }
  expect(cancelled).toBe(true);
});
