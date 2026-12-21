# Agent Harnesses

Claude Code (`claude`) is built in with native hooks and MCP wiring. You can register Antigravity CLI (`agy`), Proteus CLI (`proteus`), GitHub Copilot CLI (`copilot`), OpenAI Codex CLI (`codex`), OpenCode (`opencode`), or any custom CLI harness via the CLI, `Pleroma · UI`, or `<data>/config.json`.

## CLI

```bash
# Enable built-in presets (with optional default model / effort):
pleroma harness add agy --model gemini-4-neon-high
pleroma harness add proteus --model gemini-helium --effort high
pleroma harness add copilot
pleroma harness add codex
pleroma harness add opencode

# Register any custom CLI:
pleroma harness add mybot --cmd "mybot --model {model} -i {prompt}" --glyph "⚡" --desc "My custom agent"

# Inspect, set default Archon / Familiar / Aeon harness, or remove:
pleroma harness list [--json]
pleroma harness default agy
pleroma harness default proteus --familiar
pleroma harness default agy --aeon
pleroma harness remove mybot
```

Use a configured harness when summoning or spawning:

```bash
pleroma summon --agent agy --goal "Fix flaky retry tests" --cwd /path/to/repo
pleroma spawn fix-tests --agent proteus --brief ./brief.md
# Or omit --agent on spawn to use default_familiar:
pleroma spawn fix-tests --brief ./brief.md
```

## `Pleroma · UI`

Press `h` inside `Pleroma · UI` to open the Harnesses overlay (changes apply immediately without restarting `pleroma serve`):

- `↑` / `↓` (or click) to select a row
- `Enter` on a preset (`agy`, `proteus`, `copilot`, `codex`, `opencode`) to enable or disable it
- `a` to add a custom harness inline (`name` + `command`)
- `d` to set the default Archon harness (`default_agent`)
- `f` to set the default Familiar harness (`default_familiar`)
- `v` to set the default Aeon/Verifier harness (`default_aeon`, e.g. Horos)

## `config.json`

```json
{
  "default_agent": "agy",
  "default_familiar": "proteus",
  "default_aeon": "agy",
  "harnesses": {
    "agy": {
      "preset": "agy",
      "default_model": "gemini-4-neon-high"
    },
    "proteus": {
      "preset": "proteus",
      "default_model": "gemini-helium",
      "default_effort": "high"
    },
    "copilot": "preset:copilot",
    "mybot": "mybot --model {model} -i {prompt}",
    "custom_full": {
      "command": ["my-agent", "--mcp", "{mcp_config}", "-i", "{prompt}"],
      "resume": ["my-agent", "--resume", "-i", "{prompt}"],
      "model_flag": "--model",
      "effort_flag": "--effort",
      "add_dir_flag": "--add-dir",
      "default_model": "fast-model",
      "default_effort": "high",
      "glyph": "⚡",
      "description": "Custom agent CLI"
    }
  }
}
```

## Built-in Presets

| Name | Binary | Glyph | Default Command |
|---|---|---|---|
| `agy` | `agy` | `✦` | `agy --no-server --mode auto --settings {agy_agent_settings} --add-dir {shared} -i {prompt}` |
| `proteus` | `proteus` | `❖` | `proteus --yolo --mcp-config {proteus_mcp_config} --append-system-prompt-file {role_file} --session-id {session_id} -i {prompt}` |
| `copilot` | `copilot` | `◈` | `copilot --allow-all-tools --additional-mcp-config {mcp_json} --add-dir {shared} -i {prompt}` |
| `codex` | `codex` | `◎` | `codex -C {cwd} {prompt}` |
| `opencode` | `opencode` | `⬡` | `opencode {cwd} -p {prompt}` |

### One-time Agy MCP setup

Because `agy` loads MCP servers from `~/.gemini/config/mcp_config.json` rather than a CLI flag, register Pleroma once:

```bash
agy mcp add pleroma pleroma mcp
```

`pleroma mcp` registers zero tools and opens no sockets when `PLEROMA_AGENT` is unset, so non-Pleroma `agy` sessions are unaffected. Inside Pleroma, the `agy` preset runs with `--no-server` so each tab's embedded language server inherits `PLEROMA_AGENT`, `PLEROMA_TOKEN`, `PLEROMA_ROLE`, and `PLEROMA_DATA`. Run `pleroma doctor` to verify registration.

## Template Placeholders

Placeholders expand as exact `argv` elements with no shell evaluation (safe with spaces and quotes):

| Placeholder | Value |
|---|---|
| `{prompt}` | Initial or resume prompt (e.g. `Read your brief at <path> and start.`) |
| `{brief}` | Absolute path to the agent's generated brief file |
| `{codex}` | Absolute path to the agent's Codex Markdown file |
| `{shared}` | Absolute path to `<data>/shared` |
| `{role_file}` | Absolute path to `archon.md` or `familiar.md` |
| `{mcp_config}` | Absolute path to Pleroma's generated `mcp.json` (`pleroma mcp`) |
| `{proteus_mcp_config}` | Absolute path to Pleroma's Proteus `mcp.json` (`"expose": "direct"`) |
| `{agy_agent_settings}` | Absolute path to Pleroma's Agy Archon/Familiar settings (`adapters/agy/agent-settings.json`, auto-allows `mcp(pleroma/*)`) |
| `{agy_aeon_settings}` | Absolute path to Pleroma's read-only Agy Aeon settings (`adapters/agy/aeon-settings.json`) |
| `{author_dir}` | Reviewed Familiar's working folder for an Aeon review (omitted with its flag when absent) |
| `{mcp_json}` | Inline JSON string for the `pleroma` MCP server |
| `{pleroma}` | Absolute path to the `pleroma` binary |
| `{cwd}` | Agent working directory |
| `{name}` | Archon pool name or Familiar slug |
| `{id}` | Full Pleroma agent ID (e.g. `ailoaios` or `ailoaios/fix-tests`) |
| `{model}` | Model name passed via `--model` or harness `default_model` (appended automatically if omitted and `model_flag` is set) |
| `{effort}` | Reasoning effort passed via `--effort` or harness `default_effort` (appended automatically if omitted and `effort_flag` is set) |
| `{session_id}` | Stable session ID (`pleroma-<id>`) on start/resume; omitted cleanly on `--fresh` |

### How custom harnesses integrate

1. Every tab launches through `pleroma exec`, which injects `PLEROMA_AGENT`, `PLEROMA_TOKEN`, `PLEROMA_ROLE`, and `PLEROMA_DATA`.
2. Harnesses that consume `{mcp_json}`, `{mcp_config}`, `{proteus_mcp_config}`, or global MCP config (`agy`) receive all Pleroma MCP tools (`pleroma_inbox`, `pleroma_send`, `pleroma_codex_add`, `pleroma_ask`, `pleroma_spawn`, `pleroma_done`, etc.).
3. Harnesses that don't consume `{role_file}` receive the rendered Archon or Familiar role guide (including configured harness defaults) inline in their brief and can call the `pleroma` CLI directly.

> **Approvals:** Pleroma gives custom harnesses no Claude Code settings or hooks, so [approvals](approvals.md) can't gate them. While approvals is on, Pleroma refuses to summon, spawn, wake or resume an agent on a custom harness unless `approvals.allow_ungated_harnesses` is `true` in `config.json`.
