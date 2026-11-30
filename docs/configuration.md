# Pleroma Configuration & Harnesses Guide

Pleroma is designed to work out of the box with zero configuration on both **macOS** and **Windows**. When you want to customize paths, defaults, optional skills, QRNG entropy, or add new coding agent CLIs (like **GitHub Copilot CLI**, **Codex CLI**, **OpenCode**, or **Gemini CLI**), Pleroma resolves settings in strict precedence order:

```
CLI flags  >  PLEROMA_* environment variables  >  <data>/config.json  >  OS auto-discovery
```

Secrets (agent tokens and optional ANU QRNG API keys) are **never** stored in `config.json`.

---

## 1. Zero-Config Defaults

| Resource | macOS / Linux Default | Windows Default |
|---|---|---|
| **Data folder (`<data>`)** | `$XDG_DATA_HOME/pleroma` if set, else `~/.local/share/pleroma` | `%LOCALAPPDATA%\pleroma` |
| **Shared folder** | `<data>/shared` (briefs, Codex, Seals) | `<data>\shared` |
| **Config file** | `<data>/config.json` | `<data>\config.json` |
| **Installed binaries** | `~/.local/bin/{pleroma,pleroma-ui}` | `%USERPROFILE%\.local\bin\{pleroma.exe,pleroma-ui.exe}` |
| **Rex CLI** | `PATH` (`rex`) → `/Applications/Rex.app/Contents/MacOS/rex` | `%LOCALAPPDATA%\Superlogical\Rex\rex.com` |
| **Rex `config.ini`** | `~/Library/Application Support/Superlogical/Rex/config.ini` → `~/.config/rex/config.ini` | `%LOCALAPPDATA%\Superlogical\Rex\config.ini` |
| **Claude Code CLI** | `PATH` (`claude`) → `~/.local/bin/claude`, `/opt/homebrew/bin/claude`, `/usr/local/bin/claude` | `PATH` (`claude.exe`) → `%USERPROFILE%\.local\bin\claude.exe` |
| **Antigravity CLI (`agy`)** | `PATH` (`agy`) → `~/.local/bin/agy`, `/opt/homebrew/bin/agy`, `/usr/local/bin/agy` | `PATH` (`agy.exe`) → `%LOCALAPPDATA%\agy\bin\agy.exe` |

---

## 2. Environment Variables

| Variable | Purpose | Default |
|---|---|---|
| `PLEROMA_DATA` | Override the Pleroma data directory | OS default above |
| `PLEROMA_REX` | Path to the `rex` binary | Auto-discovered |
| `PLEROMA_CLAUDE` | Path to the `claude` binary | Auto-discovered |
| `PLEROMA_AGY` | Path to the `agy` binary | Auto-discovered |
| `PLEROMA_EXE` | Path to `pleroma` (used in generated hooks/MCP configs) | Current executable |
| `PLEROMA_UI_EXE` | Path to bundled `pleroma-ui` executable | Beside `pleroma` |
| `PLEROMA_UI_CMD` | Override UI launch command (e.g. `"ladybird-rex {ui_url}"`) | `<data>/config.json` `"ui"` |
| `PLEROMA_UI_DIR` | Host a static web UI folder at `/ui/` (for headless Ladybird / browser UIs) | Unset (disabled) |
| `PLEROMA_NO_UI` | Set to `1` to skip launching any UI tab on `pleroma up` | Unset |
| `PLEROMA_DEFAULT_AGENT` | Default harness for `pleroma summon` when `--agent` is omitted | `"claude"` (or first configured default) |
| `PLEROMA_ARCHON_SKILL` | Optional Claude Code skill slash-prefix prepended to Claude Archon's initial prompt (e.g. `my-skill`) | `""` (disabled) |
| `PLEROMA_AGY_MODEL_PREFIX` | Model prefix for `agy` level flags (`{prefix}-{level}`) | `"gemini-4-neon"` |
| `PLEROMA_ANU_QRNG_KEY` | Optional ANU Quantum Random Numbers API key | `<data>/anu-qrng.key`, else OS CSPRNG |
| `PLEROMA_NO_QRNG` | Set to `1` to disable network QRNG fetches and always use OS CSPRNG | Unset |
| `PLEROMA_TZ_OFFSET` | Override timezone offset in minutes east of UTC (`-840..840`) | Local machine timezone |

---

## 3. Optional `<data>/config.json`

Create `<data>/config.json` manually, or let `pleroma harness` / `Pleroma · UI` (`[h]`) manage it for you. Every field is optional, and changes hot-reload automatically without restarting `pleroma serve`.

```json
{
  "default_agent": "claude",
  "archon_skill": "",
  "rex": "",
  "claude": "",
  "agy": "",
  "agy_model_prefix": "gemini-4-neon",
  "harnesses": {
    "copilot": "preset:copilot",
    "mybot": "mybot --model {model} -i {prompt}",
    "custom_full": {
      "command": ["my-agent", "--mcp", "{mcp_config}", "-i", "{prompt}"],
      "resume": ["my-agent", "--resume", "-i", "{prompt}"],
      "model_flag": "--model",
      "add_dir_flag": "--add-dir",
      "glyph": "⚡",
      "description": "Custom agent CLI"
    }
  }
}
```

---

## 4. Easy Harness Configuration (Copilot CLI, Codex CLI, OpenCode, or Any CLI)

Pleroma ships with two first-class native harnesses (`claude` and `agy`) and makes adding any other CLI agent effortless.

### A. One-Liner CLI

```bash
# Enable a built-in preset with one word:
pleroma harness add copilot
pleroma harness add codex
pleroma harness add opencode
pleroma harness add gemini

# Add any arbitrary CLI agent in one line:
pleroma harness add mybot --cmd "mybot --model {model} -i {prompt}" --glyph "⚡" --desc "My custom agent"

# List built-ins, enabled harnesses, and available presets:
pleroma harness list
pleroma harness list --json

# Set default Archon harness or remove a custom harness:
pleroma harness default copilot
pleroma harness remove mybot
```

Once added, use your harness anywhere:

```bash
pleroma summon --agent copilot --goal "Fix flaky retry tests" --cwd /path/to/repo
# Inside an Archon (CLI or MCP):
pleroma spawn fix-tests --agent copilot --brief-file ./brief.md
```

### B. One-Click in `Pleroma · UI`

Press **`h`** in `Pleroma · UI` to open the **Harnesses** overlay:
- Navigate with `↑` / `↓` (or click a row).
- Press **`Enter`** on any preset (`copilot`, `codex`, `opencode`, `gemini`) to enable or disable it in one step.
- Press **`a`** to add a custom harness inline (`name` + `command`).
- Press **`d`** to make the selected enabled harness the default for `pleroma summon`.

### C. Built-in Presets

| Name | Binary | Glyph | Default Command |
|---|---|---|---|
| `copilot` | `copilot` | `◈` | `copilot --allow-all-tools --additional-mcp-config {mcp_json} --add-dir {shared} -i {prompt}` |
| `codex` | `codex` | `◎` | `codex -C {cwd} {prompt}` |
| `opencode` | `opencode` | `⬡` | `opencode {cwd} -p {prompt}` |
| `gemini` | `gemini` | `✧` | `gemini -i {prompt}` |

### D. Template Placeholders

Every placeholder is substituted into an exact `argv` element (no shell evaluation, safe with spaces and quotes):

| Placeholder | Value |
|---|---|
| `{prompt}` | Initial or resume prompt (e.g. `Read your brief at <path> and start.`) |
| `{brief}` | Absolute path to the agent's generated brief file |
| `{codex}` | Absolute path to the agent's Codex markdown file |
| `{shared}` | Absolute path to `<data>/shared` |
| `{role_file}` | Absolute path to `archon.md` or `familiar.md` |
| `{mcp_config}` | Absolute path to Pleroma's generated `mcp.json` (`pleroma mcp`) |
| `{mcp_json}` | Inline JSON string for `pleroma` MCP server (used by Copilot CLI `--additional-mcp-config`) |
| `{pleroma}` | Absolute path to the `pleroma` binary |
| `{cwd}` | Agent working directory |
| `{name}` | Archon pool name or Familiar slug |
| `{id}` | Full Pleroma agent ID (e.g. `ailoaios` or `ailoaios/fix-tests`) |
| `{model}` | Model name passed via `--model` (if omitted and `model_flag` is set, appended automatically) |

**How custom harnesses talk to Pleroma:**
1. Every tab is launched via `pleroma exec`, which injects `PLEROMA_AGENT`, `PLEROMA_TOKEN`, `PLEROMA_ROLE`, and `PLEROMA_DATA` into the child environment.
2. Harnesses that accept MCP configs (`{mcp_json}` or `{mcp_config}`, such as Copilot CLI) automatically receive all Pleroma MCP tools (`pleroma_inbox`, `pleroma_send`, `pleroma_codex_add`, `pleroma_ask`, `pleroma_spawn`, `pleroma_done`, etc.).
3. Harnesses without hooks automatically receive the full Archon or Familiar role guide inline inside their brief — and can also invoke any Pleroma operation via the `pleroma` CLI directly.

---

## 5. Modular UI Configuration (Headless Ladybird, Custom UIs & Headless Mode)

Pleroma Core works with zero UI (Zig-only, no Bun required) or delegates `pleroma ui`, `pleroma up`, and `pleroma ui toggle` to any UI frontend:

```bash
# Headless Ladybird inside Mac Rex with static web assets served by pleroma serve:
pleroma ui set "ladybird-rex {ui_url}" --web-dir ~/projects/my-pleroma-ui

# Custom TUI or native launcher:
pleroma ui set "my-ui --url {url} --data {data}"

# Headless mode (no UI tab on `pleroma up`):
pleroma ui set none

# Inspect or reset back to bundled OpenTUI (auto):
pleroma ui show
pleroma ui reset
```

In `<data>/config.json`, `"ui"` accepts `"auto"`, `"none"`, a 1-liner command string, or a full object (`command`, `web_dir`, `allow_origins`, `rex_flavor`, `rex_options`, `open_in_rex`). Full protocol, auth flow, and Ladybird starter template: **[docs/ui-protocol.md](ui-protocol.md)**.

---

## 6. Mac Rex Setup & Optional Toggle Keybinding

1. Install **Rex** on macOS (e.g. `/Applications/Rex.app` or on `PATH` as `rex`).
2. Enable **Remote control** in Rex settings (`remote_control = true` under `[client]` in `~/Library/Application Support/Superlogical/Rex/config.ini` or `~/.config/rex/config.ini`) so clicking/pressing `j` in `Pleroma · UI` jumps directly to an agent's session and tab.
3. Verify with `pleroma doctor`.
4. **Optional toggle keybinding:** On Windows, `pleroma up` starts `pleroma keys` for a global `Ctrl+Shift+J` toggle. On macOS, Pleroma skips the background keyboard hook daemon so you never have to grant Accessibility / Input Monitoring permissions. You can open the pane via the `Pleroma · UI` tab, run `pleroma ui toggle`, or bind a key directly in Rex's `init.lua`:

```lua
-- Example Mac Rex init.lua binding to toggle the Pleroma pane in the active session
rex.keymap.set("cmd+shift+j", function(ctx)
  rex.exec({ "pleroma", "ui", "toggle", "--session", ctx.session_id })
end)
```

---

## 7. Optional ANU Quantum Entropy

Without any API key, Pleroma draws all randomness from the OS CSPRNG (`os_fallback`) and works identically. To enable ANU QRNG bytes for Quantum Kamea genesis casts and oracle readings:

1. Obtain an API key from the ANU Quantum Random Numbers API.
2. Save it to `<data>/anu-qrng.key` (chmod `600` on macOS) **or** export `PLEROMA_ANU_QRNG_KEY`.
3. Confirm with `pleroma doctor` (prints `present (file)` or `present (env)`, never the key itself).
