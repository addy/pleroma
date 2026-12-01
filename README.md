![Pleroma](docs/press-kit/01-hero-banner.jpg)

# Pleroma

Hub-and-spoke coding agent orchestration for the [Rex terminal](https://superlogical.com/) on macOS and Windows.

Pleroma pairs a standalone Zig control plane (`pleroma`) with an optional OpenTUI dashboard (`pleroma-ui`) so multiple coding agents can work in parallel while only real decisions reach you.

## How it works

```mermaid
flowchart TB
    you(["You"])
    ui["Pleroma · UI<br/>Ask Queue"]
    serve["pleroma serve<br/>hub · event log · Codex"]
    rex["Rex terminal"]
    gh["GitHub<br/>optional approvals"]
    subgraph session ["One Rex session per goal"]
        archon["Archon<br/>plans the goal"]
        famA["Familiar<br/>one tab per task"]
        famB["Familiar"]
    end
    horos["Aeon Horos<br/>optional reviewer"]

    you <-->|"answers, approvals"| ui
    ui <-->|"HTTP + SSE"| serve
    serve <-->|"tabs, titles, input"| rex
    serve <-->|"MCP: asks, mail, Codex"| session
    archon -->|spawns| famA
    archon -->|spawns| famB
    famA -->|finished work| horos
    horos -->|pass| archon
    horos -->|"fix notes"| famA
    serve -.->|"runs what you approve"| gh
```

- <img src="docs/icons/archon.svg" height="16" alt=""> **Archon** — Long-lived goal orchestrator running in its own Rex session. Breaks down a goal, spawns Familiars, and escalates decisions to you. Only you can retire an Archon.
- <img src="docs/icons/familiar.svg" height="16" alt=""> **Familiar** — Task-scoped worker bound to one Archon in its own Rex tab. Supports automated **Verify Gates** (`--verify`) before work is accepted.
- <img src="docs/icons/aeon.svg" height="16" alt=""> **Aeon (Horos)** — Optional reviewer (`--review`) that inspects a finished Familiar's work packet and workspace diff, returning `pass` to the Archon, or `fix` notes to the same Familiar.
- **Codex** — Append-only Markdown ledger of notes, decisions, results, checkpoints, and changed files shared per Archon.
- **Ask Queue** — Every agent question, blocked prompt, approval, or alert lands in one prioritized queue in `Pleroma · UI`. Answer inline or jump straight to the agent's Rex tab.

Rex tab titles mark each role with these icons, drawn from the Nerd Font Rex includes. `pleroma status` uses the crown and the star, and `Pleroma · UI` marks Aeons with the star.

## Requirements

- **[Rex terminal](https://superlogical.com/)** (macOS or Windows) with **Remote control** enabled in settings for tab jumping.
- **At least one agent CLI** — Claude Code (`claude`) works out of the box; Copilot CLI, Codex CLI, OpenCode, or custom CLIs can be added in one command.
- **Build tools** — [Zig 0.17.1](https://ziglang.org/download/) for `pleroma`, plus [Bun 1.4+](https://bun.sh/) if you want the bundled OpenTUI dashboard.
- **[GitHub CLI](https://cli.github.com/) (`gh`), logged in** — only for the optional Approvals module.

## Install

### macOS

```bash
git clone https://github.com/addy/pleroma.git && cd pleroma
./scripts/install.sh
```

### Windows (PowerShell)

```powershell
git clone https://github.com/addy/pleroma.git; Set-Location pleroma
.\scripts\install.ps1
```

Pass `--core-only` (macOS) or `-CoreOnly` (Windows) for a Zig-only install with no Bun dependency. The installer builds `pleroma` (and `pleroma-ui` when Bun is available), installs to `~/.local/bin` or `%USERPROFILE%\.local\bin`, and runs `pleroma doctor`.

<details>
<summary>Manual build and install</summary>

```bash
# 1. Build the OpenTUI dashboard (optional)
cd ui && bun install --frozen-lockfile && bun run build

# 2. Build the Zig control plane
cd ../pleroma && zig build -Doptimize=ReleaseSafe

# 3. Install binaries to ~/.local/bin (or pass --to DIR)
./zig-out/bin/pleroma install

# 4. Verify setup
pleroma doctor
```

</details>

## Quickstart

1. **Verify your environment:**
   ```bash
   pleroma doctor
   ```
2. **Start Pleroma:**
   ```bash
   pleroma up
   ```
   Starts `pleroma serve` in the background and opens `Pleroma · UI` in the `Pleroma` Rex session (plus `pleroma keys` on Windows for `Ctrl+Shift+J`).
3. **Trust your repo once** (Claude Code only): open `claude` once in your target repo and accept folder trust.
4. **Summon an Archon:**
   ```bash
   pleroma summon --goal "Audit error handling and add missing tests" --cwd /path/to/repo
   ```
   Pass `--agent <harness>` to use a configured harness other than your default.
5. **Monitor and respond** in `Pleroma · UI` (press `?` for shortcuts: `j` jump to tab, `a` answer an ask or approve an approval, `d` deny an approval, `s` summon, `h` harnesses, `r` retire) or via `pleroma status` / `pleroma asks`.
6. **Stop background services** when finished (leaves active Archon sessions open):
   ```bash
   pleroma down
   ```

> To explore `Pleroma · UI` without running live agents, run `bun run demo` inside `ui/`.

## Agent Harnesses

Claude Code (`claude`) is built in with native hooks and MCP wiring. Built-in presets (`copilot`, `codex`, `opencode`) or arbitrary CLI agents take one command:

```bash
pleroma harness add copilot
pleroma harness add mybot --cmd "mybot --model {model} -i {prompt}" --glyph "⚡"
pleroma harness default copilot
```

Harnesses can also be toggled from `Pleroma · UI` (`h`) or configured in `<data>/config.json`. See [docs/harnesses.md](docs/harnesses.md) for presets and template placeholders.

## Optional Modules

Each optional subsystem is self-contained and documented separately:

| Module | Summary | Docs |
|---|---|---|
| **Custom & Headless UIs** | Swap out OpenTUI for a custom TUI, native app, static web UI (including headless Ladybird in Mac Rex), or headless mode (`--no-ui`) over the localhost HTTP+SSE API. | [docs/ui-protocol.md](docs/ui-protocol.md) |
| **GitHub Approvals** | Opt-in gate (`pleroma approvals on`) that holds merges, pushes to protected branches, force-pushes, tags and releases, comments and reviews, other GitHub write calls, and five risky `gh` commands until you approve them. Pleroma then runs exactly what you approved, or, in gate-only mode, leaves it to you. | [docs/approvals.md](docs/approvals.md) |
| **API Billing** | Opt-in module (`pleroma api-billing on`) to run Claude Familiars headless on an Anthropic API key under a monthly USD budget with automatic fallback to subscription. | [docs/billing.md](docs/billing.md) |
| **Quantum Kamea** | Per-Archon Agrippa planetary magic square, Engineering Oblique Strategies oracle (`pleroma_oracle`), SVG/ASCII completion seals, and optional ANU QRNG entropy. | [docs/quantum-kamea.md](docs/quantum-kamea.md) |

## Configuration

Pleroma works with zero configuration. Settings resolve in order: `CLI flags > PLEROMA_* env vars > <data>/config.json > OS auto-discovery`.

| Setting | macOS Default | Windows Default | Override |
|---|---|---|---|
| Data folder | `~/.local/share/pleroma` (or `$XDG_DATA_HOME/pleroma`) | `%LOCALAPPDATA%\pleroma` | `PLEROMA_DATA` / `--data` |
| Install dir | `~/.local/bin` | `%USERPROFILE%\.local\bin` | `--to DIR` / `PLEROMA_INSTALL_DIR` |
| Rex CLI | `PATH` → `/Applications/Rex.app/Contents/MacOS/rex` | `%LOCALAPPDATA%\Superlogical\Rex\rex.com` | `PLEROMA_REX` / `config.json` |
| Agent CLIs | `PATH` → standard install paths | `PATH` → standard install paths | `PLEROMA_CLAUDE` / `config.json` |

See [docs/configuration.md](docs/configuration.md) for environment variables, per-role `agent_env`, and Mac Rex `init.lua` keybindings.

## Troubleshooting

- **Run `pleroma doctor` first** — checks binaries, Rex Remote Control status, folder trust, harnesses, running services, and, while approvals is on, its rules and `gh`.
- **Logs** live in `<data>`: `serve.err`, `pleroma.log`, and (on Windows) `keys.log`.
- **macOS `pleroma` not found:** ensure `~/.local/bin` is on your `PATH` (`export PATH="$HOME/.local/bin:$PATH"` in `~/.zshrc`).
- **macOS toggle shortcut:** `pleroma keys` is Windows-only; on macOS use the `Pleroma · UI` tab, run `pleroma ui toggle`, or bind a key in Rex's `init.lua` ([docs/configuration.md](docs/configuration.md#mac-rex-setup-and-toggle-keybinding)).

## Documentation & License

- [Architecture](docs/architecture.md)
- [Configuration](docs/configuration.md)
- [Agent Harnesses](docs/harnesses.md)
- [UI Protocol](docs/ui-protocol.md)
- [Approvals](docs/approvals.md)
- [API Billing](docs/billing.md)
- [Quantum Kamea](docs/quantum-kamea.md)
- [Brand & Press Kit](docs/press-kit/README.md)
- [Security](SECURITY.md)
- License: [MIT](LICENSE)
