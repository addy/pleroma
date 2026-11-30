# Pleroma Configuration & Harnesses Guide

Pleroma is designed to work out of the box with zero configuration on both **macOS** and **Windows**. When you want to customize paths, defaults, optional skills, QRNG entropy, or add new coding agent CLIs (like **GitHub Copilot CLI**, **Codex CLI**, or **OpenCode**), Pleroma resolves settings in strict precedence order:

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

---

## 2. Environment Variables

| Variable | Purpose | Default |
|---|---|---|
| `PLEROMA_DATA` | Override the Pleroma data directory | OS default above |
| `PLEROMA_REX` | Path to the `rex` binary | Auto-discovered |
| `PLEROMA_CLAUDE` | Path to the `claude` binary | Auto-discovered |
| `PLEROMA_EXE` | Path to `pleroma` (used in generated hooks/MCP configs) | Current executable |
| `PLEROMA_UI_EXE` | Path to bundled `pleroma-ui` executable | Beside `pleroma` |
| `PLEROMA_UI_CMD` | Override UI launch command (e.g. `"ladybird-rex {ui_url}"`) | `<data>/config.json` `"ui"` |
| `PLEROMA_UI_DIR` | Host a static web UI folder at `/ui/` (for headless Ladybird / browser UIs) | Unset (disabled) |
| `PLEROMA_NO_UI` | Set to `1` to skip launching any UI tab on `pleroma up` | Unset |
| `PLEROMA_DEFAULT_AGENT` | Default harness for `pleroma summon` when `--agent` is omitted | `"claude"` (or first configured default) |
| `PLEROMA_ARCHON_SKILL` | Optional Claude Code skill slash-prefix prepended to Claude Archon's initial prompt (e.g. `my-skill`) | `""` (disabled) |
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

### Per-role environment (`agent_env`)

`agent_env` sets environment variables for every launch, resume and wake of agents of one role (`archon`, `familiar`, `aeon`), Claude and custom harnesses alike. Use it when a tool's hook that should skip reviewer sessions looks for a variable:

```json
{ "agent_env": { "aeon": { "REVIEW_SESSION": "1" }, "familiar": {}, "archon": {} } }
```

Values must be strings. Names must match `[A-Za-z_][A-Za-z0-9_]*` and must not start with `PLEROMA_` (any case); anything else is ignored with a log line, and a launch never fails over it. With the key missing or a role's map empty, the launch command is unchanged. It is read at each launch, so edits apply to the next one.

The values are passed on the agent's command line, so they show in the machine's process list and in Rex's session record. Don't put a secret in `agent_env`.

### Approvals (`approvals`)

Approvals puts the user between an Archon and the GitHub actions that are hard to take back. While it is on, an Archon (or a Familiar, through its Archon) asks Pleroma to merge, push, release, tag, comment, review or make another GitHub write call; the user approves or denies in the Pleroma pane or the CLI, and Pleroma runs the approved action itself with `gh` and `git`. Opening a PR and pushing a feature branch stay free.

The switch is a marker file, so it works with no server running:

```bash
pleroma approvals on        # create <data>/approvals.on
pleroma approvals off       # remove it
pleroma approvals           # the open requests, each with its ask number and what it will do
pleroma approve 41 [--conditions ci,reviewed,mergeable|none] [--note T]   # 41 is an ask
pleroma approve --request 7 | pleroma deny --request 7 [--reason T]       # or name the request
pleroma revoke 7            # withdraw an approved merge that is still waiting or queued
```

The rules live under the `approvals` key of `<data>/config.json`. Each `repos` key is an `owner/name` pattern (`*` matches any run of characters, any case); every matching pattern applies, the most specific last:

```json
{
  "approvals": {
    "repos": {
      "acme/*": {
        "merge": "approve", "push": "approve", "release": "approve", "comment": "approve", "api": "approve",
        "conditions": ["ci", "reviewed"],
        "protected": ["main", "release/*"],
        "ignore_checks": ["preview-*"],
        "account": "work-login"
      },
      "acme/sandbox": { "comment": "free" }
    },
    "deny_tools": ["mcp__github__merge_pull_request"],
    "poll_s": 60,
    "allow_ungated_harnesses": false,
    "requests": true
  }
}
```

- Each action kind (`merge`, `push`, `release`, `comment`, `api`) is `"free"` or `"approve"`. A kind a rule leaves out is `free`, and a repo no pattern matches is all `free`. `release` covers tags; `comment` covers review submissions.
- `conditions`: what an approved merge waits for, from `ci`, `reviewed` and `mergeable`. The user can change them when approving.
- `protected`: branch patterns that need approval to push to. `main` and `master` are always protected, and so is the repo's default branch.
- `ignore_checks`: check names (exact, or with `*`) that the `ci` condition leaves out.
- `account`: the `gh` login Pleroma must act as for that repo, without a leading `@`.
- `deny_tools`: tool names (such as `mcp__github__merge_pull_request`) that agents' Claude settings deny. A name Claude Code can't read as one whole rule is left out; `pleroma doctor` lists it.
- `poll_s`: how often a waiting merge is checked, 15 to 3600 seconds.
- `allow_ungated_harnesses`: a custom harness can't be gated, so while approvals is on it can't be summoned or spawned unless this is `true`.
- `requests`: `true` (the default) or `false`. `false` is gate-only mode: the gate still blocks agents, but the request tools aren't listed, the blocked-command messages say the user does the action by hand, the Archon and Familiar role text says the same, and a request that still arrives is refused. `pleroma doctor` shows `on (gate only — requests off)`. Set it with `pleroma approvals requests on|off`, which keeps every other key. Any fail-closed config (one that can't be parsed, or a bad value anywhere, including `requests` itself) has requests off too, so a typo never re-enables them; a gated agent whose approvals marker is gone gets the same by-hand messages.

A mistake in the rules never frees an action. A `config.json` that can't be parsed, or an `approvals` key that isn't valid, makes every action need approval everywhere (`pleroma doctor` says why). A key a rule doesn't know (`"merg"` for `"merge"`) makes all five kinds `approve` for that pattern; a pattern with no `/` (`"acme"`) is read as `"acme/*"`; an `account` with a leading `@` has it stripped; an unknown key directly under `approvals` is ignored. Each of these is a warning in `pleroma doctor`.

Changes reach agents at their next launch: the deny rules and the hook are written into each agent's settings when it starts, so an agent already running keeps the rules it started with. Restart (sleep and wake) an agent to pick up a change.

Approvals is not a security boundary. An agent that writes a script, calls the GitHub API with `curl`, or uses another credential can get past it. The gate stops the ordinary paths and makes going around it obvious in the transcript.

---

## 4. Easy Harness Configuration (Copilot CLI, Codex CLI, OpenCode, or Any CLI)

Pleroma ships with Claude Code (`claude`) built in natively and makes adding any other CLI agent effortless.

### A. One-Liner CLI

```bash
# Enable a built-in preset with one word:
pleroma harness add copilot
pleroma harness add codex
pleroma harness add opencode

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
- Press **`Enter`** on any preset (`copilot`, `codex`, `opencode`) to enable or disable it in one step.
- Press **`a`** to add a custom harness inline (`name` + `command`).
- Press **`d`** to make the selected enabled harness the default for `pleroma summon`.

### C. Built-in Presets

| Name | Binary | Glyph | Default Command |
|---|---|---|---|
| `copilot` | `copilot` | `◈` | `copilot --allow-all-tools --additional-mcp-config {mcp_json} --add-dir {shared} -i {prompt}` |
| `codex` | `codex` | `◎` | `codex -C {cwd} {prompt}` |
| `opencode` | `opencode` | `⬡` | `opencode {cwd} -p {prompt}` |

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
