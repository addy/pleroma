// The UI client against the real server: one pleroma serve with Rex off,
// its own data folder, an Archon that asks through pleroma exec, the answer,
// and live /v1/harnesses add/remove round-trip. Runs on both macOS/POSIX and Windows.
import { test, expect } from "bun:test";
import { existsSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { ApiClient } from "../src/api/client";

const exeName = process.platform === "win32" ? "pleroma.exe" : "pleroma";
const exe = process.env.PLEROMA_EXE || resolve(import.meta.dir, "../../pleroma/zig-out/bin/" + exeName);

async function waitFor<T>(what: string, ms: number, probe: () => Promise<T | null | false | undefined> | T | null | false | undefined): Promise<T> {
  const end = Date.now() + ms;
  for (;;) {
    const v = await probe();
    if (v) return v;
    if (Date.now() > end) throw new Error("timed out waiting for " + what);
    await Bun.sleep(50);
  }
}

test("the UI client reads the real server and manages harnesses", async () => {
  if (!existsSync(exe)) throw new Error("build pleroma first: zig build in pleroma/");
  const root = mkdtempSync(join(tmpdir(), "pleroma-contract-"));
  const data = join(root, "data");
  const env: Record<string, string | undefined> = {
    ...process.env,
    PLEROMA_DATA: data,
    PLEROMA_NO_REX: "1",
    PLEROMA_NO_QRNG: "1",
    PLEROMA_REX: join(root, "no-rex", process.platform === "win32" ? "rex.com" : "rex"),
  };
  for (const k of ["PLEROMA_AGENT", "PLEROMA_TOKEN", "PLEROMA_ROLE"]) delete env[k];
  const procs: Bun.Subprocess[] = [];
  const stop = new AbortController();
  let reading: Promise<void> = Promise.resolve();
  try {
    // 1. The server, on a port of its own.
    procs.push(Bun.spawn([exe, "serve", "--port", "0"], { env, stdout: "ignore", stderr: "ignore" }));
    await waitFor("server.json", 10_000, () => existsSync(join(data, "server.json")));
    const client = new ApiClient({ dataDir: data });

    // 2. The user summons; follow the stream from here, so a frame later proves a live change.
    const summoned = await client.command({ summon: { name: "Sabaoth", goal: "g", cwd: root } });
    expect(summoned.ok).toBe(true);
    const before = await client.state();
    if (!before.ok) throw new Error(before.message);
    const seq0 = before.value.seq;
    const seen: number[] = [];
    reading = (async () => {
      for await (const seq of client.events(seq0, stop.signal)) seen.push(seq);
    })().catch(() => {});

    // 3. The Archon asks, under exec.
    await waitFor("the launch file", 10_000, () => existsSync(join(data, "launch", "sabaoth.json")));
    if (process.platform === "win32") {
      const script = join(root, "ask.cmd");
      writeFileSync(script, '@echo off\r\n"%PLEROMA_EXE%" ask "Clerk or Auth.js?" --choice Clerk --choice Auth.js || exit /b 11\r\n"%SystemRoot%\\System32\\PING.EXE" -n 60 127.0.0.1 >nul\r\n');
      procs.push(Bun.spawn([exe, "exec", "sabaoth", "--", "cmd", "/c", script], { env: { ...env, PLEROMA_EXE: exe }, stdout: "ignore", stderr: "ignore" }));
    } else {
      const script = join(root, "ask.sh");
      writeFileSync(script, '#!/bin/sh\n"$PLEROMA_EXE" ask "Clerk or Auth.js?" --choice Clerk --choice Auth.js || exit 11\nsleep 60\n');
      procs.push(Bun.spawn([exe, "exec", "sabaoth", "--", "/bin/sh", script], { env: { ...env, PLEROMA_EXE: exe }, stdout: "ignore", stderr: "ignore" }));
    }

    // 4. A live changed frame, then the ask in the state.
    await waitFor("a live changed frame", 10_000, () => seen.some((s) => s > seq0));
    const asking = await waitFor("the ask", 10_000, async () => {
      const r = await client.state();
      return r.ok && r.value.asks.length === 1 && r.value.asks[0]!.kind === "question" ? r.value : null;
    });
    expect(asking.archons[0]!.state).toBe("asking");
    const ask = asking.asks[0]!;
    expect(ask.kind).toBe("question");
    expect(ask.text).toBe("Clerk or Auth.js?");
    expect(ask.choices).toEqual(["Clerk", "Auth.js"]);
    expect(ask.archon_name).toBe("Sabaoth");

    // 5. With Rex off, the jumper says so.
    const jumped = await client.jump({ ask: ask.seq });
    expect(jumped).toMatchObject({ ok: true, value: { jumped: false, session: null, message: "Rex isn't connected yet." } });

    // 6. The answer closes the ask.
    const answered = await client.command({ answer: { ask: ask.seq, text: "Clerk" } });
    expect(answered.ok).toBe(true);
    const after = await client.state();
    expect(after.ok && after.value.asks.length).toBe(0);

    // 7. A refusal keeps the server's code, status and words.
    const woke = await client.command({ wake: { archon: "sabaoth" } });
    expect(woke.ok).toBe(false);
    if (!woke.ok) {
      expect(woke.code).toBe("bad_state");
      expect(woke.status).toBe(409);
      expect(woke.message.length).toBeGreaterThan(0);
    }

    // 8. Live /v1/harnesses contract: list, 1-click add copilot preset, remove copilot.
    const h0 = await client.harnesses();
    expect(h0.ok).toBe(true);
    if (h0.ok) {
      expect(h0.value.harnesses.some((h) => h.name === "claude" && h.builtin)).toBe(true);
      expect(h0.value.harnesses.some((h) => h.name === "copilot" && h.preset && !h.enabled)).toBe(true);
    }
    const hAdd = await client.mutateHarness({ action: "add", name: "copilot" });
    expect(hAdd.ok).toBe(true);
    if (hAdd.ok) {
      expect(hAdd.value.harnesses.some((h) => h.name === "copilot" && h.enabled)).toBe(true);
    }
    const hRem = await client.mutateHarness({ action: "remove", name: "copilot" });
    expect(hRem.ok).toBe(true);
    if (hRem.ok) {
      expect(hRem.value.harnesses.some((h) => h.name === "copilot" && !h.enabled)).toBe(true);
    }
  } finally {
    // 9. Kill the agent and the server, wait for both, then clean up.
    stop.abort();
    for (const p of procs.reverse()) p.kill();
    await Promise.all(procs.map((p) => p.exited));
    await reading;
    rmSync(root, { recursive: true, force: true });
  }
}, 60_000);
