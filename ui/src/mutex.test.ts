import { expect, test } from "bun:test";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { alertLockPath, alertMutexName, flockMutex, namedMutex, posixLibName, tryAcquireAlertMutex } from "./mutex";

const win = process.platform === "win32";
const unique = () => "Local\\pleroma-ui-test-" + crypto.randomUUID();

test.skipIf(!win)("a second tryAcquire on a held mutex is true without nesting: one release frees it", () => {
  const name = unique();
  const a = namedMutex(name);
  const b = namedMutex(name);
  try {
    expect(a.tryAcquire()).toBe(true);
    expect(a.held).toBe(true);
    expect(a.tryAcquire()).toBe(true);
    a.release();
    expect(a.held).toBe(false);
    expect(b.tryAcquire()).toBe(true);
  } finally {
    a.release();
    b.release();
  }
});

test.skipIf(!win)("a mutex held by another process fails, and succeeds once that process exits", async () => {
  const name = unique();
  const code = `import { namedMutex } from "./src/mutex";
const m = namedMutex(${JSON.stringify(name)});
console.log(m.tryAcquire() ? "held" : "failed");
await new Promise(() => setInterval(() => {}, 1000));`;
  const child = Bun.spawn([process.execPath, "-e", code], { cwd: import.meta.dir + "/..", stdout: "pipe", stderr: "pipe", stdin: "ignore" });
  const mine = namedMutex(name);
  try {
    const reader = child.stdout.getReader();
    let said = "";
    while (!said.includes("\n")) {
      const { value, done } = await reader.read();
      if (done) break;
      said += new TextDecoder().decode(value);
    }
    expect(said.trim()).toBe("held");
    expect(mine.tryAcquire()).toBe(false);
    expect(mine.held).toBe(false);
    child.kill();
    await child.exited;
    let got = false;
    for (let i = 0; i < 50 && !got; i++) {
      got = mine.tryAcquire();
      if (!got) await Bun.sleep(40);
    }
    expect(got).toBe(true);
  } finally {
    child.kill();
    await child.exited;
    mine.release();
  }
});

test.skipIf(win)("POSIX flockMutex acquires, prevents contention across processes, and releases on exit", async () => {
  const dir = mkdtempSync(join(tmpdir(), "pleroma-flock-test-"));
  const lockPath = alertLockPath(dir);
  const a = flockMutex(lockPath);
  const b = flockMutex(lockPath);
  try {
    expect(a.tryAcquire()).toBe(true);
    expect(a.held).toBe(true);
    expect(a.tryAcquire()).toBe(true);
    expect(b.tryAcquire()).toBe(false);
    a.release();
    expect(a.held).toBe(false);
    expect(b.tryAcquire()).toBe(true);
    b.release();

    const code = `import { flockMutex } from "./src/mutex";
const m = flockMutex(${JSON.stringify(lockPath)});
console.log(m.tryAcquire() ? "held" : "failed");
await new Promise(() => setInterval(() => {}, 1000));`;
    const child = Bun.spawn([process.execPath, "-e", code], { cwd: import.meta.dir + "/..", stdout: "pipe", stderr: "pipe", stdin: "ignore" });
    try {
      const reader = child.stdout.getReader();
      let said = "";
      while (!said.includes("\n")) {
        const { value, done } = await reader.read();
        if (done) break;
        said += new TextDecoder().decode(value);
      }
      expect(said.trim()).toBe("held");
      expect(a.tryAcquire()).toBe(false);
      child.kill();
      await child.exited;
      let got = false;
      for (let i = 0; i < 50 && !got; i++) {
        got = a.tryAcquire();
        if (!got) await Bun.sleep(40);
      }
      expect(got).toBe(true);
    } finally {
      child.kill();
      await child.exited;
    }
  } finally {
    a.release();
    b.release();
    rmSync(dir, { recursive: true, force: true });
  }
});

test("alertMutexName ignores case and a trailing slash, differs per folder, and has the fixed shape", () => {
  const a = alertMutexName("C:\\X\\Data");
  expect(a).toMatch(/^Local\\pleroma-ui-alert-[0-9a-f]{16}$/);
  if (win) expect(alertMutexName("c:\\x\\data\\")).toBe(a);
  expect(alertMutexName("C:\\X\\Other")).not.toBe(a);
});

test("POSIX helpers select platform libraries and lock path cleanly", () => {
  expect(posixLibName("darwin")).toBe("libSystem.B.dylib");
  expect(posixLibName("linux")).toBe("libc.so.6");
  expect(alertLockPath("/tmp/pleroma")).toBe(join("/tmp/pleroma", "ui-alert.lock"));
});

test("tryAcquireAlertMutex acquires and releases cleanly for an explicit lockDir", () => {
  const dir = mkdtempSync(join(tmpdir(), "pleroma-alert-mutex-"));
  const m = tryAcquireAlertMutex(dir);
  try {
    expect(m).not.toBeNull();
    expect(m?.held).toBe(true);
  } finally {
    m?.release();
    rmSync(dir, { recursive: true, force: true });
  }
});
