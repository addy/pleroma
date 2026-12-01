# Pleroma UI Protocol (Modular Frontends & Headless Ladybird)

Modularity is a core tenet of Pleroma: **`pleroma` (the Zig control plane) has zero hard dependency on any specific UI.** The bundled OpenTUI dashboard in `ui/` is just one optional reference client. You can build and plug in **any** frontend — headless **Ladybird** rendered inside Mac Rex, a native SwiftUI/AppKit app, a browser dashboard, a custom TUI, or run completely headless (`--no-ui`).

---

## 1. Configuring Any UI (One Command or One Config Entry)

### One-Liner CLI

```bash
# Headless Ladybird inside Mac Rex, served directly by pleroma serve:
pleroma ui set "ladybird-rex {ui_url}" --web-dir ~/projects/my-pleroma-ui

# Any native/custom CLI or TUI dashboard:
pleroma ui set "my-pleroma-ui --url {url} --data {data}"

# External desktop app (do not open a blank Rex tab on `pleroma up`):
pleroma ui set "open -a PleromaUI --args {url}" --external

# Custom Mac Rex block flavor (passed to `session.new_layer` on `pleroma ui toggle`):
pleroma ui set "ladybird-rex {ui_url}" --web-dir ~/projects/my-ui --rex-flavor com.superlogical.web

# Completely headless (no UI tab, no Bun needed):
pleroma ui set none

# Inspect or reset back to bundled pleroma-ui (auto):
pleroma ui show
pleroma ui reset
```

### `<data>/config.json` Equivalent

```json
{
  "ui": {
    "command": ["ladybird-rex", "{ui_url}"],
    "web_dir": "/Users/you/projects/my-pleroma-ui",
    "allow_origins": ["http://127.0.0.1:5173"],
    "rex_flavor": "com.superlogical.terminal.shell",
    "rex_options": null,
    "open_in_rex": true
  }
}
```

Shorthands are also supported:
- `"ui": "none"` (or `false`) — headless mode
- `"ui": "my-ui --url {url}"` — 1-liner command string
- `"ui": "auto"` (or omitted) — use bundled `pleroma-ui` if built

### Environment Overrides
Precedence: `CLI flags > PLEROMA_* env vars > <data>/config.json > auto`.
- `PLEROMA_NO_UI=1` (or `pleroma up --no-ui`) — skip opening any UI
- `PLEROMA_UI_CMD="..."` — override UI launch command
- `PLEROMA_UI_DIR="/path/to/dist"` — override static `web_dir` hosted at `/ui/`
- `PLEROMA_UI_EXE="/path/to/binary"` — override bundled `pleroma-ui` executable path

### Command Placeholders & Environment Variables
When `pleroma ui` launches your custom command, it expands placeholders as exact `argv` elements (no shell evaluation) **and** exports environment variables:

| Placeholder | Exported Env Var | Value |
|---|---|---|
| `{data}` | `PLEROMA_DATA` | Absolute Pleroma data directory |
| `{server_json}` | `PLEROMA_SERVER_JSON` | Path to `<data>/server.json` |
| `{url}` | `PLEROMA_URL` | `http://127.0.0.1:<port>` (when `serve` is running) |
| `{port}` | `PLEROMA_PORT` | Live loopback port (when `serve` is running) |
| `{ui_url}` | — | `http://127.0.0.1:<port>/ui/?ticket=<one-time>` when `web_dir` is set, else `{url}` |
| `{pleroma}` | — | Absolute path to the `pleroma` executable |

> **Security:** `admin_token` is never placed in `argv` (so `ps` never exposes it).

---

## 2. Discovery & Authentication

### A. Native / TUI / CLI Frontends (Bearer Token)
Read `<data>/server.json` (permissions `0600` on macOS/Linux):
```json
{ "port": 54321, "admin_token": "<64-hex>", "pid": 12345, "started_ms": 1732800000000 }
```
Send on every request to `http://127.0.0.1:<port>`:
```http
Authorization: Bearer <admin_token>
Host: 127.0.0.1:<port>
```
If you receive `401`, re-read `server.json` once (in case `serve` restarted on a new port/token).

### B. Browser / Headless Ladybird Frontends (Static `web_dir` + One-Time Ticket Cookie)
When `web_dir` (or `PLEROMA_UI_DIR`) is configured, `pleroma serve` hosts your HTML/CSS/JS/SVG/WASM directory at `http://127.0.0.1:<port>/ui/` (jailed against path traversal and symlink escapes, with `X-Content-Type-Options: nosniff`).

Because browser `EventSource` cannot attach custom `Authorization` headers, Pleroma provides a zero-friction, CSRF-safe cookie handshake:
1. `pleroma ui` calls `POST /v1/ui-ticket` (Bearer auth) to mint a **single-use, 30-second-TTL** ticket and passes `{ui_url}` = `http://127.0.0.1:<port>/ui/?ticket=<t>` to Ladybird.
2. `serve` validates and immediately consumes the ticket, responds `302 Location: /ui/` with `Set-Cookie: pleroma_session=<token>; Path=/; HttpOnly; SameSite=Strict` (stripping the ticket from URL/history).
3. Your page inside Ladybird can now call `fetch("/v1/state")`, `POST /v1/command`, and `new EventSource("/v1/events")` directly — no token copying, no disk reads inside the browser, and all cross-site `Origin` requests remain `403 Forbidden`.
4. For local dev servers (e.g. Vite at `http://127.0.0.1:5173`), add the exact origin to `ui.allow_origins` in `config.json` and pass `Authorization: Bearer <admin_token>`.

---

## 3. HTTP + SSE API Reference

All endpoints listen strictly on `127.0.0.1:<port>` and return JSON (`{ "ok": true, ... }` or `{ "ok": false, "code": "...", "message": "..." }`), except `/v1/events` (SSE) and `/ui/*` (static assets).

| Method & Path | Auth | Purpose |
|---|---|---|
| `GET /v1/health` | none | `{ ok, version, pid }` |
| `GET /v1/state` | user | Full bounded snapshot: `{ ok, seq, archons[], aeons[], asks[], requests[], api }` (`requests`, the open approval requests, and `api`, the API billing month, are left out when there are none or billing is off) (each Archon/Familiar includes `id`, `name`, `kind`, `harness`, `glyph`, `state`, `state_since_ms`, `unread`, `rex_session`, `rex_window`, `codex[]`) |
| `GET /v1/events?since=<seq>` | user | SSE stream emitting `event: changed` + `data: {"seq":N}` on every state change, plus `: keepalive` comments every 10s |
| `GET /v1/asks` | user | Open Ask Queue items (`seq`, `ts`, `archon`, `archon_name`, `agent`, `agent_name`, `kind`, `text`, `choices`); `kind` is `question`, `prompt`, `alert` or `approval`, and an approval ask carries its `request` number |
| `GET /v1/approvals` | user | [Approval](approvals.md) requests: every open one and the newest 50 closed, oldest first (`seq`, `archon`, `archon_name`, `kind`, `repo`, `summary`, `display`, `status`, `head`, `conditions`, `ask`, `detail`, `login`, `note`, `number`) |
| `GET /v1/codex?archon=<id>&last=20` | user | Rendered Markdown tail of an Archon's Codex |
| `GET /v1/kamea/<archon_id>` | user | Quantum Kamea Contract K JSON (square, transform, genesis sigil, latest cast, replay strokes, row/col harmony balance) |
| `GET /v1/harnesses` | user | Built-in (`claude`), preset (`copilot`, `codex`, `opencode`), and custom harnesses with `enabled` & `available` status |
| `GET /v1/billing` | user | [API billing](billing.md) status: `enabled`, `source`, `key` (whether a key is set), `month`, `month_name`, `spent_usd`, `budget_usd` |
| `POST /v1/billing/reload` | user | Re-reads `config.json` (which may switch API Familiars), then returns the billing status |
| `POST /v1/harnesses` | user | `{ action: "add"|"remove"|"default", name, cmd?, model_flag?, glyph?, description? }` |
| `POST /v1/command` | user | `{ command: { summon | answer | dismiss | pause | resume | sleep | wake | retire | approval_decide | approval_withdraw | ... } }` (see [Approval commands](#approval-commands)) |
| `POST /v1/jump` | user | `{ ask: <seq> }` or `{ agent: "<id>" }` — asks Rex to focus the agent's session & tab |
| `POST /v1/ui-ticket` | user | Mints a 30s single-use browser bootstrap ticket `{ ok, ticket, url }` (requires `web_dir`) |
| `POST /v1/ui-session` | user | Exchanges `Authorization: Bearer` for an `HttpOnly; SameSite=Strict` session cookie (requires `web_dir`) |
| `POST /v1/shutdown` | user | Cleanly stops `pleroma serve` |

### Approval commands

A UI approves or denies an approval ask with `approval_decide`, naming the ask (or the request, as `request`):

```json
{ "command": { "approval_decide": { "ask": 41, "approve": true, "conditions": ["ci", "reviewed"], "note": "after the release" } } }
{ "command": { "approval_decide": { "ask": 41, "approve": false, "reason": "wrong branch" } } }
```

`conditions` (`ci`, `reviewed`, `mergeable`; an empty list for none) applies to merges and replaces the repo rule's; leave it out to keep them. `note` and `reason` are optional. `{ "command": { "approval_withdraw": { "request": 7 } } }` withdraws an approved merge that is still waiting or queued. Before the user approves, show them the request's `display` (from `requests` in `/v1/state`, or `GET /v1/approvals`): it is exactly what will run, while the ask's `text` may only describe it. Both can hold any characters an agent wrote, so render it as text, never as HTML or terminal escapes.

---

## 4. Minimal Headless Ladybird Starter (`index.html`)

Drop this file into `~/my-pleroma-ui/index.html`, run `pleroma ui set "ladybird-rex {ui_url}" --web-dir ~/my-pleroma-ui`, and start `pleroma up`:

```html
<!doctype html>
<meta charset="utf-8" />
<title>Pleroma</title>
<style>
  body { background: #0B0D12; color: #EAE4D3; font: 14px/1.5 ui-monospace, monospace; margin: 16px; }
  h1 { color: #D4A853; font-size: 16px; letter-spacing: 0.12em; }
  .card { border: 1px solid #2A2F3A; border-radius: 6px; padding: 10px 12px; margin: 8px 0; }
  .state { color: #58B8F0; }
</style>
<h1>PLEROMA</h1>
<div id="root">Connecting…</div>
<script type="module">
  const root = document.getElementById("root");
  async function refresh() {
    const { ok, archons, asks } = await (await fetch("/v1/state")).json();
    if (!ok) return;
    root.innerHTML =
      `<div class="card"><b>ASKS (${asks.length})</b><br>` +
      (asks.map((a) => `${a.archon_name}: ${a.text}`).join("<br>") || "None") +
      `</div>` +
      archons.map((a) =>
        `<div class="card"><b>◆ ${a.name}</b> <span class="state">${a.state}</span> — ${a.goal ?? ""}` +
        a.familiars.map((f) => `<div>&nbsp;&nbsp;◇ ${f.name} (${f.harness ?? f.kind}) · ${f.state}</div>`).join("") +
        `</div>`
      ).join("");
  }
  await refresh();
  const es = new EventSource("/v1/events");
  es.addEventListener("changed", refresh);
</script>
```
