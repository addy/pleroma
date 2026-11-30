/**
 * Cross-platform standalone binary build for pleroma-ui.
 * Defaults to dist/pleroma-ui.exe on Windows and dist/pleroma-ui on macOS/Linux.
 * Supports optional --target <bun-target> and --outfile <path>.
 */
import { resolve } from "node:path";

const USAGE = `Usage: bun run scripts/build.ts [--target <bun-target>] [--outfile <path>]
`;

export function parseBuildArgs(
  argv: string[],
  platform: NodeJS.Platform = process.platform,
): { target?: string; outfile: string; help?: boolean } {
  let target: string | undefined;
  let outfile: string | undefined;

  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i]!;
    if (arg === "--help" || arg === "-h") return { outfile: "", help: true };
    if (arg === "--target") {
      const next = argv[++i];
      if (!next) throw new Error("--target requires a value");
      target = next;
    } else if (arg.startsWith("--target=")) {
      target = arg.slice("--target=".length);
      if (!target) throw new Error("--target requires a value");
    } else if (arg === "--outfile") {
      const next = argv[++i];
      if (!next) throw new Error("--outfile requires a value");
      outfile = next;
    } else if (arg.startsWith("--outfile=")) {
      outfile = arg.slice("--outfile=".length);
      if (!outfile) throw new Error("--outfile requires a value");
    } else {
      throw new Error(`unknown option: ${arg}`);
    }
  }

  const isWinTarget = target ? target.toLowerCase().includes("windows") : platform === "win32";
  return {
    target,
    outfile: outfile ?? (isWinTarget ? "dist/pleroma-ui.exe" : "dist/pleroma-ui"),
  };
}

if (import.meta.main) {
  let parsed: ReturnType<typeof parseBuildArgs>;
  try {
    parsed = parseBuildArgs(process.argv.slice(2));
  } catch (e) {
    process.stderr.write(`build: ${e instanceof Error ? e.message : String(e)}\n${USAGE}`);
    process.exit(2);
  }
  if (parsed.help) {
    process.stdout.write(USAGE);
    process.exit(0);
  }

  const args = ["build", "--compile", "--minify", "src/main.tsx", "--outfile", parsed.outfile];
  if (parsed.target) args.push("--target", parsed.target);

  const proc = Bun.spawnSync([process.execPath, ...args], {
    cwd: resolve(import.meta.dir, ".."),
    stdin: "inherit",
    stdout: "inherit",
    stderr: "inherit",
  });
  process.exit(proc.exitCode ?? 1);
}
