# Pleroma Configuration

Pleroma works out of the box with zero configuration on macOS and Windows. Settings resolve in strict precedence order:

```
CLI flags  >  PLEROMA_* environment variables  >  <data>/config.json  >  OS auto-discovery
```

Secrets (agent tokens, Anthropic API keys, and optional ANU QRNG API keys) are never stored in `config.json`.

## Zero-Config Defaults

| Resource | macOS / Linux Default | Windows Default |
|---|---|---|
| **Data folder (`<data>`)** | `$XDG_DATA_HOME/pleroma` if set, else `~/.local/share/pleroma` | `%LOCALAPPDATA%\pleroma` |
| **Shared folder** | `<data>/shared` (briefs, Codex, Seals) | `<data>\shared` |
| **Config file** | `<data>/config.json` | `<data>\config.json` |
| **Installed binaries** | `~/.local/bin/{pleroma,pleroma-ui}` | `%USERPROFILE%\.local\bin\{pleroma.exe,pleroma-ui.exe}` |
| **Rex CLI** | `PATH` (`rex`) → `/Applications/Rex.app/Contents/MacOS/rex` | `%LOCALAPPDATA%\Superlogical\Rex\rex.com` |
| **Rex `config.ini`** | `~/Library/Application Support/Superlogical/Rex/config.ini` → `~/.config/rex/config.ini` | `%LOCALAPPDATA%\Superlogical\Rex\config.ini` |
| **Claude Code CLI** | `PATH` (`claude`) → `~/.local/bin/claude`, `/opt/homebrew/bin/claude`, `/usr/local/bin/claude` | `PATH` (`claude.exe`) → `%USERPROFILE%\.local\bin\claude.exe` |
| **Git** (reviews, approvals) | `PATH` (`git`) → `/opt/homebrew/bin/git`, `/usr/local/bin/git`, `/usr/bin/git` | `PATH` (`git.exe`) → `%ProgramFiles%\Git\cmd\git.exe` |
| **GitHub CLI** (approvals) | `PATH` (`gh`) → `/opt/homebrew/bin/gh`, `/usr/local/bin/gh`, `/usr/bin/gh` | `PATH` (`gh.exe`) → `%ProgramFiles%\GitHub CLI\gh.exe` |

## Environment Variables

| Variable | Purpose | Default |
|---|---|---|
| `PLEROMA_DATA` | Override the Pleroma data directory | OS default above |
| `PLEROMA_REX` | Path to the `rex` binary | Auto-discovered |
| `PLEROMA_CLAUDE` | Path to the `claude` binary | Auto-discovered |
| `PLEROMA_GIT` | Path to `git` (used by reviews and [approvals](approvals.md)) | Auto-discovered |
| `PLEROMA_GH` | Path to `gh` (used by [approvals](approvals.md)) | Auto-discovered |
| `PLEROMA_EXE` | Path to `pleroma` (used in generated hooks/MCP configs) | Current executable |
| `PLEROMA_UI_EXE` | Path to bundled `pleroma-ui` executable | Beside `pleroma` |
| `PLEROMA_UI_CMD` | Override UI launch command (e.g. `"ladybird-rex {ui_url}"`) | `<data>/config.json` `"ui"` |
| `PLEROMA_UI_DIR` | Host a static web UI folder at `/ui/` (for headless Ladybird / browser UIs) | Unset (disabled) |
| `PLEROMA_NO_UI` | Set to `1` to skip launching any UI tab on `pleroma up` | Unset |
| `PLEROMA_DEFAULT_AGENT` | Default harness for `pleroma summon` when `--agent` is omitted | `"claude"` (or `default_agent` in `config.json`) |
| `PLEROMA_DEFAULT_FAMILIAR` | Default harness for `pleroma spawn` / `pleroma_spawn` when `agent` is omitted | `"claude"` (or `default_familiar` in `config.json`) |
| `PLEROMA_DEFAULT_AEON` | Default harness for Aeons (e.g. Horos, the Verifier) | `"claude"` (or `default_aeon` in `config.json`) |
| `PLEROMA_ARCHON_SKILL` | Optional Claude Code skill slash-prefix prepended to Claude Archon's initial prompt (e.g. `my-skill`) | `""` (disabled) |
| `PLEROMA_API_BILLING` | Set to `0` or `1` to override `api_billing.enabled` ([billing.md](billing.md)) | `<data>/config.json` |
| `PLEROMA_ANU_QRNG_KEY` | Optional ANU Quantum Random Numbers API key ([quantum-kamea.md](quantum-kamea.md)) | `<data>/anu-qrng.key`, else OS CSPRNG |
| `PLEROMA_NO_QRNG` | Set to `1` to disable network QRNG fetches and always use OS CSPRNG | Unset |
| `PLEROMA_TZ_OFFSET` | Override timezone offset in minutes east of UTC (`-840..840`) | Local machine timezone |

## `<data>/config.json`

Create `<data>/config.json` manually, or let `pleroma harness` / `pleroma ui` / `pleroma api-billing` manage it. Every field is optional, and changes hot-reload without restarting `pleroma serve`.

```json
{
  "default_agent": "claude",
  "default_familiar": "claude",
  "default_aeon": "claude",
  "archon_skill": "",
  "rex": "",
  "claude": ""
}
```

### Per-role environment (`agent_env`)

`agent_env` sets environment variables for every launch, resume, and wake of agents of one role (`archon`, `familiar`, `aeon`), Claude and custom harnesses alike. Use it when a tool's hook that should skip reviewer sessions looks for a variable:

```json
{ "agent_env": { "aeon": { "REVIEW_SESSION": "1" }, "familiar": {}, "archon": {} } }
```

Values must be strings. Names must match `[A-Za-z_][A-Za-z0-9_]*` and must not start with `PLEROMA_` (any case); anything else is ignored with a log line, and a launch never fails over it. With the key missing or a role's map empty, the launch command is unchanged. It is read at each launch, so edits apply to the next one.

The values are passed on the agent's command line, so they show in the machine's process list and in Rex's session record. Don't put a secret in `agent_env`.

### Module-specific keys

- **`harnesses`** — built-in presets and custom CLI templates: [docs/harnesses.md](harnesses.md)
- **`ui`** — custom TUI, native app, headless Ladybird, or headless mode: [docs/ui-protocol.md](ui-protocol.md)
- **`approvals`** — GitHub action approval rules: [docs/approvals.md](approvals.md)
- **`api_billing`** — monthly USD budget and API billing toggle: [docs/billing.md](billing.md)
- **ANU QRNG entropy** (`<data>/anu-qrng.key`) — optional quantum entropy pool: [docs/quantum-kamea.md](quantum-kamea.md)

## Mac Rex Setup and Toggle Keybinding

1. Install **Rex** on macOS (e.g. `/Applications/Rex.app` or on `PATH` as `rex`).
2. Enable **Remote control** in Rex settings (`remote_control = true` under `[client]` in `~/Library/Application Support/Superlogical/Rex/config.ini` or `~/.config/rex/config.ini`) so clicking or pressing `j` in `Pleroma · UI` jumps directly to an agent's session and tab.
3. Verify with `pleroma doctor`.
4. **Optional toggle keybinding:** On Windows, `pleroma up` starts `pleroma keys` for a global `Ctrl+Shift+J` toggle. On macOS, Pleroma skips the background keyboard hook daemon so you never have to grant Accessibility or Input Monitoring permissions. Open the pane via the `Pleroma · UI` tab, run `pleroma ui toggle`, or bind a key in Rex's `init.lua`:

```lua
-- Example Mac Rex init.lua binding to toggle the Pleroma pane in the active session
rex.keymap.set("cmd+shift+j", function(ctx)
  rex.exec({ "pleroma", "ui", "toggle", "--session", ctx.session_id })
end)
```
