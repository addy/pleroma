import { expect, test } from "bun:test";
import { parseBuildArgs } from "../scripts/build";

async function run(...args: string[]) {
  const p = Bun.spawn([process.execPath, "src/main.tsx", ...args], { cwd: import.meta.dir + "/..", stdout: "pipe", stderr: "pipe", stdin: "ignore" });
  const [out, err, code] = await Promise.all([new Response(p.stdout).text(), new Response(p.stderr).text(), p.exited]);
  return { out, err, code };
}

test("--version prints the name and version", async () => {
  const r = await run("--version");
  expect(r).toEqual({ out: "pleroma-ui 0.1.0\n", err: "", code: 0 });
});

test("--help prints OS-aware usage", async () => {
  const r = await run("--help");
  expect(r.code).toBe(0);
  expect(r.out).toContain("Usage: pleroma-ui");
  expect(r.out).toContain(process.platform === "win32" ? "%LOCALAPPDATA%\\pleroma" : "~/.local/share/pleroma");
  expect(r.err).toBe("");
});

test("an unknown option exits 2 with a message on stderr", async () => {
  const r = await run("--nope");
  expect(r.code).toBe(2);
  expect(r.out).toBe("");
  expect(r.err).toContain("--nope");
});

test("parseBuildArgs picks platform-appropriate defaults and honors flags", () => {
  expect(parseBuildArgs([], "win32")).toEqual({ target: undefined, outfile: "dist/pleroma-ui.exe" });
  expect(parseBuildArgs([], "darwin")).toEqual({ target: undefined, outfile: "dist/pleroma-ui" });
  expect(parseBuildArgs([], "linux")).toEqual({ target: undefined, outfile: "dist/pleroma-ui" });
  expect(parseBuildArgs(["--target", "bun-darwin-arm64"], "win32")).toEqual({ target: "bun-darwin-arm64", outfile: "dist/pleroma-ui" });
  expect(parseBuildArgs(["--target=bun-windows-x64"], "darwin")).toEqual({ target: "bun-windows-x64", outfile: "dist/pleroma-ui.exe" });
  expect(parseBuildArgs(["--outfile", "out/custom", "--target", "bun-linux-x64"], "win32")).toEqual({ target: "bun-linux-x64", outfile: "out/custom" });
  expect(() => parseBuildArgs(["--bogus"], "win32")).toThrow();
});
