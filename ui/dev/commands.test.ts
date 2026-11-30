import { expect, test } from "bun:test";
import { startLines } from "./commands";

test("a path without spaces prints one unquoted line for both shells", () => {
  expect(startLines("C:\\p\\pleroma.exe", "keys", "C:\\Temp\\d")).toEqual(["  C:\\p\\pleroma.exe keys --data C:\\Temp\\d"]);
});

test("a path with a space prints a PowerShell line and a cmd line", () => {
  const l = startLines("C:\\My Files\\pleroma.exe", "ui", "C:\\Temp\\d");
  expect(l).toHaveLength(2);
  expect(l[0]).toContain('& "C:\\My Files\\pleroma.exe" ui --data "C:\\Temp\\d"');
  expect(l[1]).toContain('"C:\\My Files\\pleroma.exe" ui --data "C:\\Temp\\d"');
  expect(l[1]).not.toContain("& ");
});
