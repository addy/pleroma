# Pleroma Architecture

Pleroma is a single-user, hub-and-spoke multi-agent orchestration platform built around the **Rex** terminal emulator. It pairs a zero-dependency **Zig** control plane (`pleroma`) with a terminal dashboard built in **Bun + OpenTUI/React** (`pleroma-ui`).

![Pleroma Architecture](press-kit/03-architecture-poster.jpg)

---

## 1. System Topology

```
                        ┌───────────────────────────────┐
                        │        Pleroma · UI           │
                        │  OpenTUI / React (pleroma-ui) │
                        └───────────────┬───────────────┘
                                        │ HTTP + SSE (127.0.0.1)
                                        ▼
┌─────────────────┐     ┌───────────────────────────────┐     ┌─────────────────────┐
│  Rex Terminal   │◄───►│      pleroma serve (Zig)      │◄───►│   Event Log & FS    │
│ sessions & tabs │ CLI │  Hub · Core · API · Launcher  │     │  events.jsonl       │
│ events · OSC    │     │  Preflight · Verify · Kamea   │     │  shared/{briefs,    │
└────────┬────────┘     └───────────────┬───────────────┘     │          codex}     │
         │                              │ HTTP + MCP stdio    └─────────────────────┘
         ▼                              ▼
┌───────────────────────────────────────────────────────┐
│               Agent Tabs (via pleroma exec)           │
│  Archon (1 Rex session)                               │
│    ├── Familiar (Claude Code · native hooks + MCP)    │
│    └── Familiar ◈ (Copilot / Codex / custom CLI)      │
└───────────────────────────────────────────────────────┘
```

### Core Design Principles

1. **Single source of truth (Event-Sourced Hub):** Every state change passes through `Hub` → pure `core.decide` → appended to `<data>/events.jsonl` → applied in-memory to `State`. Restarting `pleroma serve` replays the log and reconciles against live Rex sessions.
2. **Hub-enforced routing:** Familiars can only message their own Archon; Archons can message their Familiars and peer Archons; **only Archons can ask the user** via `pleroma_ask`; **only the user can retire an Archon**.
3. **Zero secrets in tabs or logs:** `pleroma exec` reads an agent's per-launch file (`<data>/launch/<id>.json`), deletes it on read, injects `PLEROMA_AGENT` / `PLEROMA_TOKEN` / `PLEROMA_ROLE` / `PLEROMA_DATA` into the child process environment, and reports process exit back to `serve`.
4. **Cross-platform process safety:**
   - **Windows:** Win32 Job Objects (`KILL_ON_JOB_CLOSE`), `CreateProcessW` detached processes, Win32 named mutex/events for `pleroma keys`.
   - **macOS / POSIX:** `posix_spawn` with `POSIX_SPAWN_CLOEXEC_DEFAULT`, `SETSID` / `SETPGROUP`, process-group teardown (`kill(-pgid, SIGKILL)`), `SIGINT`/`SIGTERM` signal handlers, Darwin `libproc` PID verification, `O_APPEND` logging, `0600` token file permissions, and POSIX `flock` for UI alert deduplication.

---

## 2. Hierarchy & Lifecycle

### <img src="icons/archon.svg" height="16" alt=""> Archons
- One Archon owns one goal and lives in its own Rex session (`Archon <Name>`). Its tab title starts with the crown icon; a Familiar's with the owl, an Aeon's with the four-point star (see [icons](icons/README.md)).
- Pool names draw from the seven Ophite Archons (`Ialdabaoth`, `Iao`, `Sabaoth`, `Adonaios`, `Astaphaios`, `Ailoaios`, `Horaios`). Summoning with no `--name` draws a free name by lot via the Quantum Kamea.
- States: `working`, `waiting`, `asking`, `idle`, `sleeping_requested`, `sleeping`, `retired`, `lost`.
- Lifecycle commands: `summon`, `sleep`, `wake`, `retire` (user-only; waits for sleep checkpoint before retiring and drawing the Seal of Completion).

### <img src="icons/familiar.svg" height="16" alt=""> Familiars
- Task-scoped workers spawned by an Archon (`pleroma_spawn`), each running in a dedicated tab inside its Archon's Rex session.
- States: `starting`, `working`, `waiting`, `blocked`, `in_review`, `pausing`, `paused`, `done`, `failed`, `lost`.
- Limits (default): up to 4 live Familiars per Archon, 12 total.

### Verify Gates (Aeons A1)
- An Archon can spawn a Familiar with `--verify "<command>"` (and optional `--verify-timeout-s`).
- When the Familiar calls `pleroma_done`, it enters `in_review` and `serve` runs the verify command in a dedicated isolated worker (`cmd.exe` on Windows, `/bin/sh -c` on macOS/POSIX) with process-group cleanup and a 64 MiB output cap.
- Passing checks complete the Familiar or hand it to the Archon for verdict (`pleroma_verdict pass|fix|fail`); repeated failures escalate to the Archon after 3 failed rounds.

---

## 3. Agent Harness Adapters

Pleroma supports two tiers of harnesses under one unified lifecycle:

1. **Claude Code (`claude`):** Native lifecycle hooks (`PreToolUse`, `PostToolUse`, `UserPromptSubmit`, `Stop`), `--settings` / `--mcp-config`, `--append-system-prompt-file`, `--session-id` / `--resume`, and folder-trust preflight against `~/.claude.json`. While [approvals](approvals.md) is on, each role's settings deny the gated `gh` commands and the `PreToolUse` hook reads every Bash command, blocking gated GitHub actions even with `pleroma serve` down.
2. **Extensible Custom Harnesses (`copilot`, `codex`, `opencode`, or user-defined):** Declarative presets or one-liner templates stored in `<data>/config.json` (manageable via `pleroma harness` or `[h]` in `Pleroma · UI`). Pleroma automatically expands `{mcp_json}` / `{mcp_config}` / `{shared}` / `{prompt}` safely as exact `argv` elements, injects `PLEROMA_*` env vars via `pleroma exec`, and embeds role instructions into the brief for harnesses without native hooks.

---

## 4. Control Plane Surface

- **HTTP API (`pleroma/src/server/api.zig`):** Loopback-only (`127.0.0.1`), enforcing `Host` and rejecting cross-site browser `Origin` headers:
  - `/v1/health`, `/v1/whoami`, `/v1/command`, `/v1/inbox`, `/v1/asks`, `/v1/approvals`, `/v1/codex`, `/v1/state`, `/v1/events` (SSE), `/v1/exited`, `/v1/hook`, `/v1/jump`, `/v1/kamea/:archon`, `/v1/harnesses` (`GET`/`POST`), `/v1/billing` (plus `/v1/billing/reload` and `/v1/billing/report`), `/v1/abraxas/reload`, `/v1/mcp` (Streamable HTTP MCP for [Abraxas](abraxas.md)), `/v1/ui-ticket`, `/v1/ui-session`, `/v1/shutdown`, plus opt-in static `/ui/*` hosting when `ui.web_dir` / `PLEROMA_UI_DIR` is configured.
- **MCP Server (`pleroma mcp`):** Stdio JSON-RPC MCP server exposing role-filtered tools (`pleroma_whoami`, `pleroma_send`, `pleroma_reply`, `pleroma_inbox`, `pleroma_state`, `pleroma_codex_add`, `pleroma_codex_show`, `pleroma_oracle`, plus Archon-only `pleroma_ask`, `pleroma_spawn`, `pleroma_pause`, `pleroma_resume`, `pleroma_verdict`, and Familiar-only `pleroma_done`, `pleroma_fail`; while [approvals](approvals.md) is on with requests, Archons also get `pleroma_merge`, `pleroma_comment`, `pleroma_review`, `pleroma_push`, `pleroma_tag`, `pleroma_release`, `pleroma_api`, `pleroma_gh`, `pleroma_requests`, and `pleroma_withdraw`). Passing `--abraxas` exposes the external [Abraxas](abraxas.md) orchestration toolset over stdio.
- **Rex Integration (`pleroma/src/rex/`):** Drives Rex via its CLI (`window new`, `window rename`, `window focus`, `block call`, `events --json --all`, OSC 7501 tab badges/sounds) with automatic reconciliation on server restart.
- **Pluggable UIs (`docs/ui-protocol.md`):** Pleroma Core (`pleroma`) has zero compile-time or runtime coupling to any specific frontend. The bundled OpenTUI dashboard (`ui/`) is an optional reference client; users can plug in headless Ladybird inside Mac Rex (`pleroma ui set "ladybird-rex {ui_url}" --web-dir ...`), any native/web/TUI client, or run headless (`pleroma ui set none` / `--no-ui`).

---

## 5. Repository Layout

```
pleroma/
├── pleroma/              # Zig control plane (server, core, rex, agents, kamea, client, proc)
│   ├── build.zig         # Builds pleroma, the test suite, the check-macos cross-compile check, and the live-* scripts
│   └── src/
├── ui/                   # Bun + React OpenTUI dashboard (pleroma-ui)
│   ├── scripts/build.ts  # Cross-platform binary build
│   ├── src/
│   └── dev/              # Fake server & demo harness (bun run demo)
├── scripts/              # One-command install.sh (macOS) & install.ps1 (Windows); approvals-live-check.sh
├── docs/                 # Architecture, configuration, harnesses, optional modules, press kit
└── .github/workflows/    # macOS + Windows CI matrix
```
