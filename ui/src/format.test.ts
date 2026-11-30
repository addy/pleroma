import { describe, expect, test } from "bun:test";
import { age, clock, engineOf, fit, plural, toneOf, tzOffset, visible } from "./format";
import { T0 } from "../dev/fixtures";

describe("age", () => {
  test("units", () => {
    expect(age(0)).toBe("0s");
    expect(age(-5)).toBe("0s");
    expect(age(59_999)).toBe("59s");
    expect(age(60_000)).toBe("1m");
    expect(age(14 * 60_000)).toBe("14m");
    expect(age(47 * 3_600_000)).toBe("47h");
    expect(age(49 * 3_600_000)).toBe("2d");
  });
});

describe("clock", () => {
  test("offsets", () => {
    expect(clock(T0, 0)).toBe("12:05");
    expect(clock(T0, -360)).toBe("06:05");
    expect(clock(T0, 90)).toBe("13:35");
  });
});

describe("fit controls", () => {
  test("C1 controls and line separators become spaces", () => {
    expect(fit("a\x85b\x9fc\u{2028}d\u{2029}e\x7ff", 20)).toBe("a b c d e f");
  });
});

describe("fit", () => {
  test("short, cut, wide, controls, long", () => {
    expect(fit("abc", 5)).toBe("abc");
    expect(fit("abcdef", 4)).toBe("abc…");
    const w = fit("日本語テキスト", 7);
    expect(Bun.stringWidth(w)).toBeLessThanOrEqual(7);
    expect(w.endsWith("…")).toBe(true);
    expect(fit("a\nb\tc", 10)).toBe("a b c");
    expect(Bun.stringWidth(fit("x".repeat(2048), 30))).toBeLessThanOrEqual(30);
  });
});

test("plural", () => {
  expect(plural(1, "ask")).toBe("1 ask");
  expect(plural(2, "ask")).toBe("2 asks");
  expect(plural(0, "ask")).toBe("0 asks");
});

test("toneOf", () => {
  const want: Record<string, string> = {
    starting: "waiting", working: "working", waiting: "waiting", asking: "asking", idle: "idle",
    blocked: "alarm", pausing: "resting", paused: "resting", sleeping_requested: "resting", sleeping: "resting",
    done: "finished", failed: "finished", retired: "finished", lost: "alarm", hibernating: "unknown", in_review: "review",
  };
  for (const [s, t] of Object.entries(want)) expect([s, toneOf(s)]).toEqual([s, t]);
});

describe("tzOffset", () => {
  test("env wins", () => expect(tzOffset({ PLEROMA_TZ_OFFSET: "-360" })).toBe(-360));
  test("an out-of-range PLEROMA_TZ_OFFSET is ignored", () => {
    const machine = -new Date().getTimezoneOffset();
    expect(tzOffset({ PLEROMA_TZ_OFFSET: "841" })).toBe(machine);
    expect(tzOffset({ PLEROMA_TZ_OFFSET: "-841" })).toBe(machine);
    expect(tzOffset({ PLEROMA_TZ_OFFSET: "99999" })).toBe(machine);
    expect(tzOffset({ PLEROMA_TZ_OFFSET: "840" })).toBe(840);
    expect(tzOffset({ PLEROMA_TZ_OFFSET: "-840" })).toBe(-840);
  });
  test("falls back to the machine, east positive", () => {
    expect(tzOffset({})).toBe(-new Date().getTimezoneOffset());
    expect(tzOffset({ PLEROMA_TZ_OFFSET: "abc" })).toBe(-new Date().getTimezoneOffset());
  });
});

test("engineOf", () => {
  expect(engineOf("claude")).toBe("claude");
  expect(engineOf(undefined)).toBe("claude");
  expect(engineOf("codex")).toBe("claude");
});

test("visible shows what a plain view would hide", () => {
  expect(visible("a\tb")).toBe("a⇥b");
  expect(visible("line\r")).toBe("line␍");
  expect(visible("z\u{200B}w")).toBe("z\\u{200B}w");
  expect(visible("\u{202E}evil\u{2069}")).toBe("\\u{202E}evil\\u{2069}");
  expect(visible("\u{FEFF}x\u{2060}")).toBe("\\u{FEFF}x\\u{2060}");
  expect(visible("a\x00b\x7f")).toBe("a\\u{0}b\\u{7F}");
  expect(visible("    indented  ")).toBe("    indented  ");
  expect(visible("plain text, ünï, 日本")).toBe("plain text, ünï, 日本");
});
