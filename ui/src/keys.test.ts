import { test, expect } from "bun:test";
import { intentFor } from "./keys";

const k = (name: string, o: { ctrl?: boolean; shift?: boolean; meta?: boolean } = {}) => ({ name, ctrl: !!o.ctrl, shift: !!o.shift, meta: !!o.meta });

test("the list keys of call 11", () => {
  const table: Array<[ReturnType<typeof k>, string | null]> = [
    [k("up"), "up"], [k("down"), "down"], [k("tab"), "switch"], [k("return"), "jump"], [k("j"), "jump"],
    [k("a"), "answer"], [k("p"), "pause"], [k("u"), "resume"], [k("d"), "dismiss"], [k("s"), "summon"],
    [k("w"), "wake"], [k("z"), "sleep"], [k("z", { shift: true }), "sleepAll"], [k("r"), "retire"],
    [k("k"), "kamea"], [k("h"), "harnesses"],
    [k("?"), "help"], [k("q"), "quit"], [k("c", { ctrl: true }), "quit"], [k("escape"), "close"], [k("x"), null],
  ];
  for (const [key, want] of table) expect([key.name, key.shift, intentFor(key, "list")]).toEqual([key.name, key.shift, want]);
});

test("keys held with Alt do nothing in the list", () => {
  expect(intentFor(k("q", { meta: true }), "list")).toBeNull();
  expect(intentFor(k("a", { meta: true }), "list")).toBeNull();
  expect(intentFor(k("k", { meta: true }), "list")).toBeNull();
  expect(intentFor(k("h", { meta: true }), "list")).toBeNull();
});

test("in help only Esc, ? and q do anything", () => {
  expect(intentFor(k("escape"), "help")).toBe("close");
  expect(intentFor(k("?"), "help")).toBe("close");
  expect(intentFor(k("q"), "help")).toBe("quit");
  expect(intentFor(k("c", { ctrl: true }), "help")).toBe("quit");
  for (const n of ["a", "h", "k", "s", "z", "return", "up", "tab"]) expect(intentFor(k(n), "help")).toBeNull();
});
