![Pleroma](docs/press-kit/01-hero-banner.jpg)

# Pleroma

**Pleroma is a hub-and-spoke agent-orchestration platform for the Rex terminal that keeps human attention calm while fleets of coding agents ship work.**

Built around a **modular, standalone Zig control plane** (`pleroma`) with an optional **OpenTUI** reference dashboard (`ui/`), Pleroma runs on **macOS** and **Windows** and lets you plug in **any coding agent harness** (Claude Code, Antigravity `agy`, GitHub Copilot CLI, Codex CLI, OpenCode, or custom CLIs) and **any UI frontend** (the bundled OpenTUI, **headless Ladybird inside Mac Rex**, a native/web app, or completely headless).

![Pleroma Architecture](docs/press-kit/03-architecture-poster.jpg)

---

## Core Concepts

- **`◆` Archon** — Long-lived goal orchestrator (one Rex session each; named from the seven Ophite Archons: Ialdabaoth, Iao, Sabaoth, Adonaios, Astaphaios, Ailoaios, Horaios). Owns a goal, delegates tasks to Familiars, and escalates only real decisions to you. Only the human retires an Archon.
- **`◇` Familiar** — Task-scoped worker bound to one Archon (one Rex tab each). Runs on Claude Code, Gemini (`agy`, marked `✦`), GitHub Copilot CLI (`◈`), OpenAI Codex CLI (`◎`), OpenCode (`⬡`), or any configured CLI harness. Supports optional **Verify Gates** (`--verify`) that run automated checks before work is accepted.
- **Aeon Horos (Review Gate)** — Dedicated verifier Aeon that reviews completed Familiar work packets and workspace diffs (`--review`), returning `pass` or `fix` verdicts before handoff.
- **Codex** — Append-only markdown ledger of notes, decisions, results, checkpoints, and file lists shared per Archon.
- **Ask Queue** — Every agent question, blocked prompt, or alert lands in one prioritized queue in `Pleroma · UI`. Answer directly from the pane or jump straight to the agent's Rex tab.
- **Quantum Kamea** — Optional Agrippa planetary square per Archon with genesis casts, an Engineering Oblique Strategies oracle (`pleroma_oracle`), and a generated SVG/ASCII Seal of Completion on retirement.

---

## Prerequisites

1. **[Rex terminal](https://superlogical.com/)** (macOS or Windows; turn on **Remote control** in Rex settings for instant tab jumping).
2. **At least one agent CLI:**
   - **Claude Code** (`claude`), and/or
   - **Antigravity CLI** (`agy`), and/or
   - **Any other coding CLI** (e.g. **GitHub Copilot CLI** `copilot`, **OpenAI Codex CLI** `codex`, **OpenCode** `opencode`, **Gemini CLI** `gemini`) — addable in one command or one click!
3. **To build from source:** [Zig 0.17.1](https://ziglang.org/download/) for Pleroma core (plus [Bun 1.4+](https://bun.sh/) *only* if you want the optional bundled OpenTUI dashboard).

---

## Quick Install (3 Steps)

### macOS

```bash
git clone https://github.com/addy/pleroma.git && cd pleroma
./scripts/install.sh              # builds core + optional OpenTUI if Bun is present
./scripts/install.sh --core-only  # Zig-only core install (zero Bun dependency)
pleroma up
```

### Windows (PowerShell)

```powershell
git clone https://github.com/addy/pleroma.git; Set-Location pleroma
.\scripts\install.ps1             # builds core + optional OpenTUI if Bun is present
.\scripts\install.ps1 -CoreOnly   # Zig-only core install (zero Bun dependency)
pleroma up
```

The install script builds `pleroma` (`ReleaseSafe`) — and optionally `pleroma-ui` when Bun is present — installs to `~/.local/bin` (macOS) or `%USERPROFILE%\.local\bin` (Windows), installs the `agy` plugin if `agy` is detected, and runs `pleroma doctor`.

<details>
<summary>Manual build & install steps</summary>

```bash
# 1. Build the OpenTUI dashboard
cd ui && bun install --frozen-lockfile && bun run build

# 2. Build the Zig control plane
cd ../pleroma && zig build -Doptimize=ReleaseSafe

# 3. Install pleroma and pleroma-ui to ~/.local/bin (or --to DIR)
./zig-out/bin/pleroma install

# 4. (Optional, if using agy) Install the Pleroma agy plugin
pleroma agy-plugin --install

# 5. Verify your setup
pleroma doctor
```

</details>

---

## Add Any Agent Harness in One Line (or One Click)

Claude Code (`claude`) and Antigravity (`agy`) are built in with native hooks and MCP wiring. Adding **GitHub Copilot CLI**, **Codex CLI**, **OpenCode**, **Gemini CLI**, or **any custom CLI** takes one command, one config line, or one click in the UI:

### Option 1 — One-Liner CLI

```bash
# Built-in presets (wires MCP, shared dir, model flag, and glyph automatically):
pleroma harness add copilot
pleroma harness add codex
pleroma harness add opencode
pleroma harness add gemini

# Or register ANY custom CLI in one line:
pleroma harness add mybot --cmd "mybot --model {model} -i {prompt}" --glyph "⚡"

# Inspect or set your default Archon harness:
pleroma harness list
pleroma harness default copilot
```

### Option 2 — One Click in `Pleroma · UI`

Press **`h`** inside `Pleroma · UI` to open the **Harnesses** manager:
- See built-in, enabled, and preset harnesses (`copilot`, `codex`, `opencode`, `gemini`) with live `PATH` detection (`● ready` / `○ not found`).
- Press **`Enter`** (or click a preset row) to add/enable it immediately — **no server restart needed**.
- Press **`a`** to add any custom CLI harness inline, or **`d`** to set the default harness.

### Option 3 — One Entry in `config.json`

Add one line to `<data>/config.json` (`~/.local/share/pleroma/config.json` on macOS, `%LOCALAPPDATA%\pleroma\config.json` on Windows):

```json
{
  "harnesses": {
    "copilot": "preset:copilot",
    "mybot": "mybot -i {prompt}"
  }
}
```

See [docs/configuration.md](docs/configuration.md) for full harness template placeholders (`{prompt}`, `{brief}`, `{codex}`, `{shared}`, `{mcp_config}`, `{mcp_json}`, `{role_file}`, `{cwd}`, `{model}`, etc.).

---

## Bring Your Own UI (Modular Core, Headless Ladybird & Custom Frontends)

Pleroma Core (`pleroma`) is decoupled from the bundled OpenTUI (`ui/`). All frontends talk to `pleroma serve` over a documented localhost HTTP+SSE API ([docs/ui-protocol.md](docs/ui-protocol.md)), so you can swap or disable the UI in one command:

```bash
# Render a styled HTML/CSS/SVG UI via headless Ladybird inside Mac Rex:
pleroma ui set "ladybird-rex {ui_url}" --web-dir ~/projects/my-pleroma-ui

# Point at any native macOS app, custom TUI, or script:
pleroma ui set "my-pleroma-ui --url {url} --data {data}"

# Run completely headless (CLI/MCP only, no UI tab):
pleroma ui set none          # or one-shot: pleroma up --no-ui

# Inspect or switch back to the bundled OpenTUI reference UI:
pleroma ui show
pleroma ui reset
```

When `--web-dir` is set, `pleroma serve` hosts your static HTML/CSS/JS/SVG assets at `/ui/` and uses a single-use 30-second bootstrap ticket (`{ui_url}`) exchanged for an `HttpOnly; SameSite=Strict` session cookie so `fetch()` and `EventSource("/v1/events")` work natively in Ladybird without exposing tokens or weakening cross-site CSRF protection. See **[docs/ui-protocol.md](docs/ui-protocol.md)** for the full protocol and starter HTML template.

---

## Optional API Billing Module (Off by Default)

A Claude Familiar can optionally run on an Anthropic API key instead of your subscription, within a monthly USD budget (`pleroma/src/billing/`):

1. Place your key in `<data>/anthropic-api.key`. Only `pleroma api-key` ever reads it via Claude Code's `apiKeyHelper` — it is never logged or displayed.
2. Enable and configure budget: `pleroma api-billing on` and `pleroma api-billing budget <usd>` (defaults to `$100`/month; override with `PLEROMA_API_BILLING=0|1`).
3. Spawn with `--billing api` (or `billing: "api"` via MCP) to run the Familiar headless (`claude -p` under `pleroma headless`) while tracking spend in `api-spend.json`.
4. Pleroma automatically transitions an API Familiar back to subscription (closing its tab and resuming interactively) if the monthly budget is exhausted, the API refuses the key, the key is removed, the switch is turned off, or someone resumes with `--subscription`.

With the module off, no billing fields or UI headers appear anywhere.

---

## Quickstart (60 Seconds)

1. **Check readiness:** `pleroma doctor`
2. **Start Pleroma:** `pleroma up` — opens the `Pleroma · UI` tab in the `Pleroma` Rex session and starts `serve` in the background (plus `pleroma keys` on Windows for `Ctrl+Shift+J`).
3. **Trust your repo once** (if using Claude Code or `agy`, open the tool once in your project folder and accept folder trust).
4. **Summon an Archon:**
   ```bash
   pleroma summon --goal "Audit error handling and add missing tests" --cwd /path/to/repo
   # Or specify any harness:
   pleroma summon --agent agy --goal "Port CLI flags to macOS" --cwd /path/to/repo
   pleroma summon --agent copilot --goal "Triage open issues" --cwd /path/to/repo
   ```
5. **Monitor & answer:** Use `Pleroma · UI` (or `pleroma status` / `pleroma asks`). Press `?` in the UI for all shortcuts (`j` jump to tab, `a` answer ask, `s` summon, `h` harnesses, `k` Kamea view, `r` retire).
6. **Shut down when done:** `pleroma down` stops background services without closing active Archon sessions.

> **Try the UI without agents:** Run `bun run demo` inside `ui/` to explore the dashboard (including the `[h]` Harnesses manager and `[k]` Kamea view) against an in-memory fake server.

---

## Configuration & Data Locations

Pleroma works with zero configuration out of the box. Override anything via `CLI flags > PLEROMA_* env vars > <data>/config.json > OS auto-discovery`.

| Setting | macOS Default | Windows Default | Override |
|---|---|---|---|
| Data folder | `~/.local/share/pleroma` (or `$XDG_DATA_HOME/pleroma`) | `%LOCALAPPDATA%\pleroma` | `PLEROMA_DATA` / `--data` |
| Install dir | `~/.local/bin` | `%USERPROFILE%\.local\bin` | `--to DIR` / `PLEROMA_INSTALL_DIR` |
| Rex CLI | `PATH` → `/Applications/Rex.app/Contents/MacOS/rex` | `%LOCALAPPDATA%\Superlogical\Rex\rex.com` | `PLEROMA_REX` / `config.json` |
| Agent CLIs | `PATH` → standard install paths | `PATH` → standard install paths | `PLEROMA_CLAUDE`, `PLEROMA_AGY`, `config.json` |
| Archon startup skill | *(off)* | *(off)* | `PLEROMA_ARCHON_SKILL` / `config.json` |
| ANU QRNG entropy | *(optional; automatic OS CSPRNG fallback)* | *(optional; automatic OS CSPRNG fallback)* | `PLEROMA_ANU_QRNG_KEY` / `<data>/anu-qrng.key` |

Full reference (including Mac Rex `init.lua` toggle keybinding): **[docs/configuration.md](docs/configuration.md)**.

---

## Quantum Kamea

Each Archon receives a planetary magic square (Agrippa's Kamea, from Saturn 3×3 to Moon 9×9):
- **Genesis:** At summon, entropy picks one of 8 symmetries and casts 1024 bytes onto the square; the highest-hit cell is the **Attractor** and the lowest is the **Void**. A `pleroma summon` with no `--name` draws a free name by lot.
- **Oracle:** Agents call `pleroma_oracle` (or `pleroma oracle cast|lot|seed`) for Engineering Oblique Strategies, fair tie-breaking (`lot`), or balanced property-test seeds (`seed`).
- **Visualization:** Run `pleroma kamea <archon> [--replay]` or press `k` in `Pleroma · UI`.
- **Seal of Completion:** Retiring an Archon writes `codex/<archon>/seal.svg` and `seal.txt` in the shared folder.
- **Entropy:** Uses ANU QRNG when `PLEROMA_ANU_QRNG_KEY` or `<data>/anu-qrng.key` is provided; otherwise falls back automatically to the OS CSPRNG (`os_fallback`) with zero errors.

See **[docs/quantum-kamea.md](docs/quantum-kamea.md)**, **[docs/architecture.md](docs/architecture.md)**, and **[docs/press-kit/README.md](docs/press-kit/README.md)** (brand plates & press kit) for deep dives.

---

## Troubleshooting

- **Run `pleroma doctor` first** — reports missing binaries, Rex Remote Control status, folder trust, plugin status, configured harnesses, and running services.
- **Logs** live in your data folder: `serve.err`, `pleroma.log`, and (on Windows) `keys.log`.
- **macOS `pleroma` not found:** Ensure `~/.local/bin` is on your `PATH` (`export PATH="$HOME/.local/bin:$PATH"` in `~/.zshrc`).
- **macOS toggle shortcut:** `pleroma keys` is Windows-only; on macOS use the `Pleroma · UI` tab, run `pleroma ui toggle`, or bind a key in Mac Rex's `init.lua` (snippet in [docs/configuration.md](docs/configuration.md)).

---

## License

[MIT](LICENSE)
