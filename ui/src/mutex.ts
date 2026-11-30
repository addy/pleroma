import { createHash } from "node:crypto";
import { closeSync, constants as fsConstants, mkdirSync, openSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { dlopen, FFIType, ptr, type Pointer } from "bun:ffi";
import { dataDir as resolveDataDir } from "./api/discovery";

export interface Mutex { tryAcquire(): boolean; release(): void; readonly held: boolean }

const WAIT_OBJECT_0 = 0;
const WAIT_ABANDONED = 0x80;

// POSIX flock(2) operation flags (identical on macOS/BSD and Linux).
const LOCK_EX = 2;
const LOCK_NB = 4;

/** Shared library exposing POSIX flock(2) for the given platform. */
export function posixLibName(platform: NodeJS.Platform = process.platform): string {
  return platform === "darwin" ? "libSystem.B.dylib" : "libc.so.6";
}

/** Fallback in-process mutex used only if FFI cannot load libc/libSystem in a restricted environment. */
function fallbackMutex(): Mutex {
  let held = false;
  return {
    get held() { return held; },
    tryAcquire() { return (held = true); },
    release() { held = false; },
  };
}

let cachedFlock: ((fd: number, op: number) => number) | null | undefined;

function loadFlock(): ((fd: number, op: number) => number) | null {
  if (cachedFlock !== undefined) return cachedFlock;
  try {
    const lib = dlopen(posixLibName(process.platform), {
      flock: { args: [FFIType.i32, FFIType.i32], returns: FFIType.i32 },
    });
    cachedFlock = (fd, op) => lib.symbols.flock(fd, op);
  } catch {
    cachedFlock = null;
  }
  return cachedFlock;
}

/** A POSIX cross-process non-blocking file lock via open(O_CREAT | O_RDWR | O_CLOEXEC, 0o600) + flock(LOCK_EX | LOCK_NB). */
export function flockMutex(lockPath: string): Mutex {
  const flock = loadFlock();
  if (!flock) return fallbackMutex();

  const oCloexec = (fsConstants as Record<string, number>).O_CLOEXEC ?? (process.platform === "darwin" ? 0x01000000 : 0x80000);
  const flags = fsConstants.O_CREAT | fsConstants.O_RDWR | oCloexec;
  let fd: number | null = null;
  let held = false;

  return {
    get held() { return held; },
    tryAcquire() {
      if (held) return true;
      let opened: number;
      try {
        mkdirSync(dirname(lockPath), { recursive: true });
        opened = openSync(lockPath, flags, 0o600);
      } catch {
        return false;
      }
      if (flock(opened, LOCK_EX | LOCK_NB) === 0) {
        fd = opened;
        held = true;
        return true;
      }
      try { closeSync(opened); } catch { /* ignore */ }
      return false;
    },
    release() {
      held = false;
      if (fd !== null) {
        const toClose = fd;
        fd = null;
        try { closeSync(toClose); } catch { /* ignore */ }
      }
    },
  };
}

/** A Windows named mutex through bun:ffi (kernel32 CreateMutexW, WaitForSingleObject(h, 0), ReleaseMutex, CloseHandle).
 *  A Windows mutex belongs to the thread that took it: the JS main thread, which must also release it.
 *  Off Windows, backs onto a real POSIX flock(2) file lock. */
export function namedMutex(name: string, lockPath?: string): Mutex {
  if (process.platform !== "win32") {
    const path = lockPath ?? join(tmpdir(), "pleroma-" + createHash("sha256").update(name).digest("hex").slice(0, 16) + ".lock");
    return flockMutex(path);
  }
  const k = dlopen("kernel32.dll", {
    CreateMutexW: { args: [FFIType.ptr, FFIType.bool, FFIType.ptr], returns: FFIType.ptr },
    WaitForSingleObject: { args: [FFIType.ptr, FFIType.u32], returns: FFIType.u32 },
    ReleaseMutex: { args: [FFIType.ptr], returns: FFIType.bool },
    CloseHandle: { args: [FFIType.ptr], returns: FFIType.bool },
  });
  const wide = Buffer.from(name + "\0", "utf16le");
  let handle: Pointer | null = null;
  let held = false;
  return {
    get held() { return held; },
    tryAcquire() {
      if (held) return true;
      handle ??= k.symbols.CreateMutexW(null, false, ptr(wide)) as Pointer | null;
      if (!handle) return false;
      const r = k.symbols.WaitForSingleObject(handle, 0);
      held = r === WAIT_OBJECT_0 || r === WAIT_ABANDONED;
      return held;
    },
    release() {
      if (held && handle) k.symbols.ReleaseMutex(handle);
      held = false;
      if (handle) k.symbols.CloseHandle(handle);
      handle = null;
    },
  };
}

/** "Local\\pleroma-ui-alert-" + the first 16 hex digits of sha256(lower-cased path.resolve(dataDir)). */
export function alertMutexName(dataDir: string): string {
  const digest = createHash("sha256").update(resolve(dataDir).toLowerCase()).digest("hex");
  return "Local\\pleroma-ui-alert-" + digest.slice(0, 16);
}

/** Path to the POSIX alert lock file inside the Pleroma data directory. */
export function alertLockPath(lockDir: string): string {
  return join(lockDir, "ui-alert.lock");
}

/** Cross-platform alert mutex: CreateMutexW on Windows, flock(<dataDir>/ui-alert.lock) on macOS/Linux. */
export function alertMutex(lockDir?: string): Mutex {
  const dir = lockDir ?? resolveDataDir(process.env);
  if (process.platform === "win32") return namedMutex(alertMutexName(dir));
  return flockMutex(alertLockPath(dir));
}

/** Attempts to acquire the cross-process alert mutex immediately; returns the held Mutex or null. */
export function tryAcquireAlertMutex(lockDir?: string): Mutex | null {
  const m = alertMutex(lockDir);
  return m.tryAcquire() ? m : null;
}
