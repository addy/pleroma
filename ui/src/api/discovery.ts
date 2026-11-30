import { readFile } from "node:fs/promises";
import { join, posix, win32 } from "node:path";
import type { ServerInfo } from "./types";
import { parseServerInfo } from "./validate";

/**
 * Resolves the Pleroma data directory, matching pleroma/src/paths.zig identically:
 * - PLEROMA_DATA when non-empty
 * - On win32: <LOCALAPPDATA>\pleroma
 * - On darwin/linux: <XDG_DATA_HOME>/pleroma if XDG_DATA_HOME is non-empty, else <HOME>/.local/share/pleroma
 */
export function dataDir(
  env: Record<string, string | undefined>,
  platform: NodeJS.Platform = process.platform,
): string {
  if (env.PLEROMA_DATA) return env.PLEROMA_DATA;
  if (platform === "win32") {
    if (env.LOCALAPPDATA) return win32.join(env.LOCALAPPDATA, "pleroma");
    throw new Error("Neither PLEROMA_DATA nor LOCALAPPDATA is set, so there is nowhere to look for the server.");
  }
  if (env.XDG_DATA_HOME) return posix.join(env.XDG_DATA_HOME, "pleroma");
  if (env.HOME) return posix.join(env.HOME, ".local", "share", "pleroma");
  throw new Error("Neither PLEROMA_DATA, XDG_DATA_HOME, nor HOME is set, so there is nowhere to look for the server.");
}

/** null when server.json is missing or doesn't validate. */
export async function readServerInfo(dir: string): Promise<ServerInfo | null> {
  try {
    return parseServerInfo(JSON.parse(await readFile(join(dir, "server.json"), "utf8")));
  } catch {
    return null;
  }
}
