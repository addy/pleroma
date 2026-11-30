/**
 * bun run live (Task 11): the pane against a fake server, inside a scratch Rex session.
 * It touches only the pleroma-test-ui-* session it creates and kills, and every toggle passes --session.
 * Run zig build in pleroma/ and bun run build in ui/ first.
 */
import { existsSync, mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { startFake } from "./fake-server";
import { sketchState, withAsks } from "./fixtures";

const isWin = process.platform === "win32";
const REX = process.env.PLEROMA_REX || (isWin
  ? join(process.env.LOCALAPPDATA ?? "", "Superlogical", "Rex", "rex.com")
  : (Bun.which("rex") ?? "/Applications/Rex.app/Contents/MacOS/rex"));
const exe = resolve(import.meta.dir, "../../pleroma/zig-out/bin/" + (isWin ? "pleroma.exe" : "pleroma"));
const uiExe = resolve(import.meta.dir, "../dist/" + (isWin ? "pleroma-ui.exe" : "pleroma-ui"));

let failed = 0;
function ok(what: string, pass: boolean, detail = "") {
  console.log((pass ? "PASS " : "FAIL ") + what + (pass || !detail ? "" : " (" + detail + ")"));
  if (!pass) failed++;
}

async function rex(args: string[], stdin?: string): Promise<{ code: number; out: string; err: string }> {
  const p = Bun.spawn([REX, ...args], { stdin: stdin === undefined ? "ignore" : Buffer.from(stdin), stdout: "pipe", stderr: "pipe" });
  const [out, err] = await Promise.all([new Response(p.stdout).text(), new Response(p.stderr).text()]);
  return { code: await p.exited, out, err };
}
async function rexJson(args: string[]): Promise<any> {
  const r = await rex(args);
  if (r.code !== 0) throw new Error("rex " + args.slice(0, 3).join(" ") + ": exit " + r.code + ": " + (r.err || r.out).trim());
  return JSON.parse(r.out);
}
async function waitFor<T>(ms: number, probe: () => Promise<T | null | false | undefined>): Promise<T | null> {
  const end = Date.now() + ms;
  for (;;) {
    const v = await probe();
    if (v) return v;
    if (Date.now() > end) return null;
    await Bun.sleep(250);
  }
}

if (!existsSync(exe) || !existsSync(uiExe)) {
  console.error("Build first: zig build in pleroma/, then bun run build in ui/.");
  process.exit(2);
}

const before: string[] = (await rexJson(["ls", "--json"])).sessions.map((s: any) => s.session_id);
const S: string = (await rexJson(["new", "pleroma-test-ui-" + Math.random().toString(36).slice(2, 8), "--json"])).session_id;
const dir = mkdtempSync(join(tmpdir(), "pleroma-live-"));
const fake = await startFake({ dataDir: dir, state: sketchState() });

const rec = async (b: string) => {
  const r = await rex(["block", "call", "-s", S, "-b", b, "program_status"]);
  if (r.code !== 0) return null;
  const records: any[] = JSON.parse(r.out).records ?? [];
  return records.find((x) => x.app === "pleroma") ?? null;
};
const type = (b: string, text: string) => rex(["block", "call", "-s", S, "-b", b, "write", "-"], JSON.stringify({ data: text }));
const capture = async (b: string) => (await rex(["capture", "-s", S, "-b", b, "--trim"])).out;
/** A shell tab, with the UI typed in: Rex's "-- cmd /k <exe> ..." argv doesn't start the exe on Windows. */
async function openUi(label: string): Promise<{ w: string; b: string }> {
  const shellCmd = isWin ? ["cmd", "/k"] : ["/bin/sh"];
  const t = await rexJson(["window", "new", label, "-s", S, "-c", dir, "--shell", "none", "--focus=false", "--json", "--", ...shellCmd]);
  const b = t.block_ids[0];
  await Bun.sleep(1200);
  await type(b, '"' + exe + '" ui --data "' + dir + '"\r');
  return { w: t.window_id, b };
}

try {
  // The alert, and idle once the ask closes.
  const A = await openUi("ui-a");
  const blocked = await waitFor(10_000, async () => {
    const r = await rec(A.b);
    return r?.state === "blocked" && r.kind === "question" && String(r.msg ?? "").startsWith("1 ask · Sabaoth: ") ? r : null;
  });
  ok("the pane reports blocked/question with the ask", !!blocked, JSON.stringify(await rec(A.b)));
  fake.setState(withAsks(sketchState(), []));
  ok("it reports idle once the ask closes", !!(await waitFor(5_000, async () => (await rec(A.b))?.state === "idle")), JSON.stringify(await rec(A.b)));

  // One alerter between two panes, and a takeover.
  const B = await openUi("ui-b");
  await Bun.sleep(3_000);
  fake.setState({ ...sketchState(), seq: 60 });
  const both = await waitFor(5_000, async () => {
    const a = await rec(A.b);
    const b = await rec(B.b);
    return [a, b].filter((r) => r?.state === "blocked").length === 1 ? { a, b } : null;
  });
  ok("exactly one of two panes alerts", !!both, JSON.stringify({ a: await rec(A.b), b: await rec(B.b) }));
  if (both) {
    const holder = both.a?.state === "blocked" ? A : B;
    const other = holder === A ? B : A;
    await rex(["window", "close", "-s", S, holder.w]);
    ok("the other pane takes over within 5 s", !!(await waitFor(5_000, async () => (await rec(other.b))?.state === "blocked")), JSON.stringify(await rec(other.b)));

    // Quitting restores the console, and leaves no blocked record behind.
    await type(other.b, "q");
    await Bun.sleep(2_000);
    const left = await rec(other.b);
    ok("after q the tab's status isn't blocked", !left || left.state !== "blocked", JSON.stringify(left));
    await type(other.b, "echo pleroma-ok\r");
    ok("a shell works in the tab after the UI quits",
      !!(await waitFor(5_000, async () => (await capture(other.b)).split(/\r?\n/).some((l) => l.trim() === "pleroma-ok"))));
  }

  // The toggle, three times, on this session only.
  const toggleOnce = async () => {
    const p = Bun.spawn([exe, "ui", "toggle", "--session", S], { env: { ...process.env, PLEROMA_DATA: dir }, stdout: "pipe", stderr: "pipe" });
    const [out, err] = await Promise.all([new Response(p.stdout).text(), new Response(p.stderr).text()]);
    return { code: await p.exited, text: (out + err).trim() };
  };
  const pane = async () => {
    const v = await rexJson(["api", "call", "session.view", JSON.stringify({ session_id: S })]);
    const w = (v.windows ?? []).find((x: any) => x.window_id === v.active_window_id);
    const l = (w?.layers ?? []).find((x: any) => x.kind === "floating" && x.blocks?.[0]?.label === "Pleroma");
    return { w, l };
  };
  const t1 = await toggleOnce();
  await Bun.sleep(1_500);
  const p1 = await pane();
  ok("toggle 1 opens a focused Pleroma layer", t1.code === 0 && t1.text.startsWith("Opened the Pleroma pane in") && !!p1.l && p1.w.focused_block_id === p1.l.blocks[0].block_id, JSON.stringify(t1));
  // The layer holds a running UI, not just a window: it alerts, so its status is blocked (the fake still has the ask).
  const toggled = p1.l?.blocks?.[0]?.block_id as string | undefined;
  const alive = toggled
    ? await waitFor(10_000, async () => {
        const r = await rec(toggled);
        return r && r.state === "blocked" ? r : null;
      })
    : null;
  ok("the toggled pane runs the UI and reports blocked", !!alive, toggled ? JSON.stringify(await rec(toggled)) : "no Pleroma layer");
  const t2 = await toggleOnce();
  const p2 = await pane();
  ok("toggle 2 hides it", t2.code === 0 && t2.text === "Hid the Pleroma pane." && p2.l?.state === "minimized", JSON.stringify(t2));
  const t3 = await toggleOnce();
  const p3 = await pane();
  ok("toggle 3 shows it again, focused", t3.code === 0 && t3.text === "Showed the Pleroma pane." && !!p3.l && !p3.l.state && p3.w.focused_block_id === p3.l.blocks[0].block_id, JSON.stringify(t3));

  // Quit the UI inside the layer, then toggle again: a layer whose block no longer runs must not be "shown".
  const lb = p3.l?.blocks?.[0]?.block_id as string | undefined;
  if (lb) {
    await type(lb, "q");
    await Bun.sleep(2_000);
    const t4 = await toggleOnce();
    await Bun.sleep(1_500);
    const p4 = await pane();
    const nb = p4.l?.blocks?.[0]?.block_id as string | undefined;
    const running = nb ? !!(await waitFor(10_000, async () => (await rec(nb)) ?? null)) : false;
    let pass = false;
    if (t4.text.startsWith("Opened the Pleroma pane in")) pass = t4.code === 0 && !!nb && running; // a new live pane
    else if (t4.text.startsWith("Showed")) pass = running && nb === lb; // only fine if the UI is still running there (it quit: FAIL)
    else pass = !nb || nb !== lb; // the old layer is gone
    ok("after the UI quits in the layer, the next toggle opens a new pane or the old layer is gone", pass,
      JSON.stringify({ t4, layer: p4.l ?? null, running }));
  } else ok("after the UI quits in the layer, the next toggle opens a new pane or the old layer is gone", false, "no Pleroma layer to quit");
} catch (e) {
  ok("the live run finished", false, String(e));
} finally {
  await rex(["kill", S]);
  await fake.stop();
  rmSync(dir, { recursive: true, force: true });
  const after: string[] = (await rexJson(["ls", "--json"])).sessions.map((s: any) => s.session_id);
  ok("the scratch session is gone and every earlier session is still there", !after.includes(S) && before.every((id) => after.includes(id)));
}
console.log(failed === 0 ? "live: all checks passed" : "live: " + failed + " check(s) failed");
process.exit(failed === 0 ? 0 : 1);
