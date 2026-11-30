/**
 * bun run demo: a fake Pleroma server on the demo scenario, in a temp data folder, for a look in Rex.
 * Nothing here touches the real data folder or Rex itself.
 */
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { startFake } from "./fake-server";
import { demoScenario } from "./scenario";
import { startLines } from "./commands";

const isWin = process.platform === "win32";
const dir = mkdtempSync(join(tmpdir(), "pleroma-demo-"));
const exe = resolve(import.meta.dir, "../../pleroma/zig-out/bin/" + (isWin ? "pleroma.exe" : "pleroma"));
const sc = demoScenario(Date.now());
const fake = await startFake({ dataDir: dir, state: structuredClone(sc.state()) });
fake.onCommand = (cmd) => {
  const reply = sc.command(cmd);
  fake.setState(structuredClone(sc.state()));
  return reply;
};
const timer = setInterval(() => {
  if (sc.tick(Date.now())) fake.setState(structuredClone(sc.state()));
}, 500);

console.log([
  "Pleroma demo: a fake server with three Archons. An ask arrives in 5 s, a stuck prompt in 20 s.",
  "",
  ...(isWin
    ? [
        "In another Rex tab (PowerShell or cmd), run one of these:",
        ...startLines(exe, "keys", dir),
        "      then press Ctrl+Shift+J in any Rex tab, and again to hide the pane",
        ...startLines(exe, "ui", dir),
        "      a pane in that tab",
        "",
        "Only one pleroma keys runs at a time, so stop any other first. Ctrl+C here ends the demo.",
      ]
    : [
        "In another Rex tab, run:",
        `  "${exe}" ui --data "${dir}"`,
        "      a pane in that tab (press h for Harnesses, s to Summon)",
        "",
        "Ctrl+C here ends the demo.",
      ]),
].join("\n"));

let ending = false;
async function end() {
  if (ending) return;
  ending = true;
  clearInterval(timer);
  await fake.stop();
  rmSync(dir, { recursive: true, force: true });
  process.exit(0);
}
process.on("SIGINT", end);
process.on("SIGTERM", end);
