/** The lines the demo prints for starting pleroma in a Rex tab. */
export function startLines(exe: string, sub: "keys" | "ui", dir: string): string[] {
  const args = sub + " --data ";
  // Unquoted, one line works in PowerShell and in cmd. A space needs quotes, and the two shells differ then.
  if (!/\s/.test(exe) && !/\s/.test(dir)) return ["  " + exe + " " + args + dir];
  return [
    "  PowerShell:  & \"" + exe + "\" " + args + "\"" + dir + "\"",
    "  cmd:         \"" + exe + "\" " + args + "\"" + dir + "\"",
  ];
}
