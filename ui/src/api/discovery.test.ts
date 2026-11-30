import { test, expect } from "bun:test";
import { mkdtemp, writeFile, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { dataDir, readServerInfo } from "./discovery";

test("dataDir on win32 prefers PLEROMA_DATA, then LOCALAPPDATA", () => {
  expect(dataDir({ PLEROMA_DATA: "C:\\x", LOCALAPPDATA: "C:\\l" }, "win32")).toBe("C:\\x");
  expect(dataDir({ PLEROMA_DATA: "", LOCALAPPDATA: "C:\\l" }, "win32")).toBe("C:\\l\\pleroma");
  expect(() => dataDir({}, "win32")).toThrow();
  expect(() => dataDir({ PLEROMA_DATA: "", LOCALAPPDATA: "" }, "win32")).toThrow();
});

test("dataDir on darwin follows PLEROMA_DATA > XDG_DATA_HOME > HOME/.local/share/pleroma", () => {
  expect(dataDir({ PLEROMA_DATA: "/custom/data", XDG_DATA_HOME: "/xdg", HOME: "/Users/me" }, "darwin")).toBe("/custom/data");
  expect(dataDir({ PLEROMA_DATA: "", XDG_DATA_HOME: "/Users/me/.xdg", HOME: "/Users/me" }, "darwin")).toBe("/Users/me/.xdg/pleroma");
  expect(dataDir({ PLEROMA_DATA: "", XDG_DATA_HOME: "", HOME: "/Users/me" }, "darwin")).toBe("/Users/me/.local/share/pleroma");
  expect(dataDir({ HOME: "/Users/me" }, "darwin")).toBe("/Users/me/.local/share/pleroma");
  expect(() => dataDir({}, "darwin")).toThrow();
  expect(() => dataDir({ LOCALAPPDATA: "C:\\l" }, "darwin")).toThrow();
});

test("dataDir on linux follows PLEROMA_DATA > XDG_DATA_HOME > HOME/.local/share/pleroma", () => {
  expect(dataDir({ PLEROMA_DATA: "/srv/pleroma", HOME: "/home/dev" }, "linux")).toBe("/srv/pleroma");
  expect(dataDir({ XDG_DATA_HOME: "/home/dev/data", HOME: "/home/dev" }, "linux")).toBe("/home/dev/data/pleroma");
  expect(dataDir({ HOME: "/home/dev" }, "linux")).toBe("/home/dev/.local/share/pleroma");
  expect(() => dataDir({ PLEROMA_DATA: "", XDG_DATA_HOME: "", HOME: "" }, "linux")).toThrow();
});

test("readServerInfo reads, misses and rejects", async () => {
  const dir = await mkdtemp(join(tmpdir(), "pleroma-ui-test-"));
  try {
    expect(await readServerInfo(dir)).toBeNull();
    await writeFile(join(dir, "server.json"), JSON.stringify({ port: 4000, pid: 1, admin_token: "t", version: "0.1.0", started_ms: 2 }));
    expect((await readServerInfo(dir))?.port).toBe(4000);
    await writeFile(join(dir, "server.json"), '{"port":"x"}');
    expect(await readServerInfo(dir)).toBeNull();
    await writeFile(join(dir, "server.json"), "not json");
    expect(await readServerInfo(dir)).toBeNull();
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
});
