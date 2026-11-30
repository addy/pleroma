import pkg from "../package.json";

const DEFAULT_DATA_DIR = process.platform === "win32" ? "%LOCALAPPDATA%\\pleroma" : "~/.local/share/pleroma";

const USAGE = `Usage: pleroma-ui [--version | --help]

The Pleroma pane: Archons, their asks and what needs you.
Reads PLEROMA_DATA (default: ${DEFAULT_DATA_DIR}) to find the server.
`;

async function main(): Promise<void> {
  const args = process.argv.slice(2);
  if (args.includes("--version")) return void process.stdout.write(`pleroma-ui ${pkg.version}\n`);
  if (args.includes("--help")) return void process.stdout.write(USAGE);
  if (args.length > 0) {
    process.stderr.write(`pleroma-ui: unknown option ${args[0]}\n${USAGE}`);
    process.exit(2);
  }
  await start();
}

async function start(): Promise<void> {
  const [{ createCliRenderer }, { createRoot }, { dataDir }, { ApiClient }, { Store }, { tzOffset }, { Alerter, asksForAlert }, { alertMutex }, { App }] = await Promise.all([
    import("@opentui/core"), import("@opentui/react"), import("./api/discovery"), import("./api/client"), import("./store"),
    import("./format"), import("./alert"), import("./mutex"), import("./app"),
  ]);

  let renderer: Awaited<ReturnType<typeof createCliRenderer>> | null = null;
  let alerter: InstanceType<typeof Alerter> | null = null;
  let store: InstanceType<typeof Store> | null = null;
  let exiting = false;

  /** The one exit: terminal first, synchronously; then the store, for at most 1 s. */
  const exit = (code: number, error?: unknown): void => {
    if (exiting) return;
    exiting = true;
    let problem = error;
    try {
      try { alerter?.stop(); } finally { renderer?.destroy(); }
    } catch (e) {
      problem ??= e;
    }
    if (problem !== undefined) {
      code = 1;
      process.stderr.write(`pleroma-ui: ${problem instanceof Error ? problem.message : String(problem)}\n`);
    }
    const bound = new Promise<void>((r) => setTimeout(r, 1000));
    void Promise.race([store?.stop().catch(() => {}) ?? Promise.resolve(), bound]).finally(() => process.exit(code));
  };

  process.on("SIGINT", () => exit(0));
  process.on("SIGTERM", () => exit(0));
  process.on("uncaughtException", (e) => exit(1, e));
  process.on("unhandledRejection", (e) => exit(1, e ?? new Error("unhandled rejection")));

  try {
    const dir = dataDir(process.env);
    const client = new ApiClient({ dataDir: dir });
    store = new Store({ client });
    renderer = await createCliRenderer({ exitOnCtrlC: false, useMouse: true });
    const r = renderer;
    const a = new Alerter({ mutex: alertMutex(dir), send: (rep) => r.setProgramStatus(rep) });
    alerter = a;
    const s = store;
    s.subscribe(() => a.update(asksForAlert(s.getSnapshot())));
    a.update(asksForAlert(s.getSnapshot()));
    createRoot(r).render(<App store={s} client={client} tzOffsetMin={tzOffset(process.env)} onQuit={() => exit(0)} />);
    s.start();
  } catch (e) {
    exit(1, e);
  }
}

await main();
