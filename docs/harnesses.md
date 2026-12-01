# Agent Harnesses

Claude Code (`claude`) is built in with native hooks and MCP wiring. You can register GitHub Copilot CLI, OpenAI Codex CLI, OpenCode, or any custom CLI harness via the CLI, `Pleroma · UI`, or `<data>/config.json`.

## CLI

```bash
# Enable a built-in preset:
pleroma harness add copilot
pleroma harness add codex
pleroma harness add opencode

# Register any custom CLI:
pleroma harness add mybot --cmd "mybot --model {model} -i {prompt}" --glyph "⚡" --desc "My custom agent"

# Inspect, set default, or remove:
pleroma harness list [--json]
pleroma harness default copilot
pleroma harness remove mybot
```

Use a configured harness when summoning or spawning:

```bash
pleroma summon --agent copilot --goal "Fix flaky retry tests" --cwd /path/to/repo
pleroma spawn fix-tests --agent copilot --brief-file ./brief.md
```

## `Pleroma · UI`

Press `h` inside `Pleroma · UI` to open the Harnesses overlay (changes apply immediately without restarting `pleroma serve`):

- `↑` / `↓` (or click) to select a row
- `Enter` on a preset (`copilot`, `codex`, `opencode`) to enable or disable it
- `a` to add a custom harness inline (`name` + `command`)
- `d` to set the default harness for `pleroma summon`

## `config.json`

```json
{
  "default_agent": "claude",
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

## Built-in Presets

| Name | Binary | Glyph | Default Command |
|---|---|---|---|
| `copilot` | `copilot` | `◈` | `copilot --allow-all-tools --additional-mcp-config {mcp_json} --add-dir {shared} -i {prompt}` |
| `codex` | `codex` | `◎` | `codex -C {cwd} {prompt}` |
| `opencode` | `opencode` | `⬡` | `opencode {cwd} -p {prompt}` |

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
| `{mcp_json}` | Inline JSON string for the `pleroma` MCP server |
| `{pleroma}` | Absolute path to the `pleroma` binary |
| `{cwd}` | Agent working directory |
| `{name}` | Archon pool name or Familiar slug |
| `{id}` | Full Pleroma agent ID (e.g. `ailoaios` or `ailoaios/fix-tests`) |
| `{model}` | Model name passed via `--model` (appended automatically if omitted and `model_flag` is set) |

### How custom harnesses integrate

1. Every tab launches through `pleroma exec`, which injects `PLEROMA_AGENT`, `PLEROMA_TOKEN`, `PLEROMA_ROLE`, and `PLEROMA_DATA`.
2. Harnesses that consume `{mcp_json}` or `{mcp_config}` receive all Pleroma MCP tools (`pleroma_inbox`, `pleroma_send`, `pleroma_codex_add`, `pleroma_ask`, `pleroma_spawn`, `pleroma_done`, etc.).
3. Harnesses without native hooks receive the Archon or Familiar role guide inline in their brief and can call the `pleroma` CLI directly.

> **Approvals:** Pleroma gives custom harnesses no Claude Code settings or hooks, so [approvals](approvals.md) can't gate them. While approvals is on, Pleroma refuses to summon, spawn, wake or resume an agent on a custom harness unless `approvals.allow_ungated_harnesses` is `true` in `config.json`.
