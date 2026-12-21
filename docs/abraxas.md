# Abraxas — External Orchestration & Remote Control

**Abraxas** is Pleroma's opt-in external principal for remote orchestration and agent-to-agent control. In Pleroma's Gnostic hierarchy, Abraxas stands above the Archons as an intermediary acting on the user's behalf—able to observe everything, direct Archons via two-way mail, and manage lifecycle (`summon`, `wake`, `sleep`, `pause`, `resume`), while preserving strict human sovereignty over approvals, questions, and destructive teardown.

Unlike an Archon or Aeon, **Abraxas is not a managed Rex tab**. Any external system—an Antigravity (`agy`) session, Claude Code, Codex, Proteus, a remote Tailscale host, or a custom automation script—can connect as Abraxas over **stdio MCP**, **Streamable HTTP MCP**, or the HTTP+SSE API.

---

## 1. Identity & Security Model

- **Distinct `Caller.abraxas` principal**:
  - Canonical sender id: `"abraxas"` (display name `"Abraxas"`).
  - Single strict identity with no extra sub-principal sprawl.
- **Opt-in revocable token (`0600`)**:
  - Stored at `<data>/abraxas.token` (64-char random hex).
  - Disabled by default: when `<data>/abraxas.token` is absent, `.abraxas` authentication is completely inactive.
  - Presenting the Abraxas token authenticates strictly as `.abraxas`—it can **never** escalate to `.user` (admin), even when `X-Pleroma-Agent` is omitted.
- **Core-enforced capability matrix** (enforced in `core.zig` and `api.zig`, not merely hidden from MCP):

| Action | `.user` (Human) | `.abraxas` | `.archon` |
|---|---|---|---|
| Read `state`, `codex`, `asks`, `approvals`, `kamea`, `/v1/events` SSE | Yes | **Yes** | Own scope |
| Two-way mail with Archons (`send`, `reply`, `inbox`) | Chat / `answer` | **Yes** (Archons only, optional `wake`) | Familiars, peers, Abraxas |
| `summon`, `wake`, `sleep` Archons & Aeons | Yes | **Yes** | No |
| `pause`, `resume` Familiars | Yes | **Yes** | Own Familiars |
| `answer` / `dismiss` open asks | Yes | **Forbidden** | No |
| `approve` / `deny` / `revoke` GitHub approvals | Yes | **Forbidden** | Withdraw own only |
| `retire` Archons | Yes | **Forbidden** | No |
| `shutdown`, `billing`, `harnesses` write, `approvals` toggle, `abraxas/reload`, `ui-ticket` | Yes | **Forbidden** | No |

---

## 2. Two-Way Mailbox (`Abraxas ↔ Archons`)

- **Archon-only addressing**: Abraxas preserves Pleroma's hub-and-spoke topology—Familiars stay insulated behind their Archon. Addressing a Familiar directly is refused with a hint to message its owning Archon instead; Aeons receive no mail.
- **Abraxas → Archon**:
  - Delivered via Pleroma's event-sourced mail log and quiet-pane + nudge-ack machinery (`📬 1 new message from Abraxas. Call pleroma_inbox.`), so directives never collide with permission prompts or mid-turn typing.
  - **Sleeping Archons**: Mail queues in the Archon's inbox by default. Pass `wake: true` (`--wake`) on `send` to wake the Archon and deliver the message immediately once it comes up.
- **Archon → Abraxas**:
  - Archons can reply to Abraxas with `pleroma_reply` or message `to: "abraxas"` with `pleroma_send`.
  - Replies land in `"abraxas"`'s event-sourced inbox (readable via `POST /v1/inbox` / `pleroma_inbox`) and stream in real time on `GET /v1/events` (SSE).

---

## 3. CLI Setup & Token Management

Admin/user commands (all live-reload `pleroma serve` via `POST /v1/abraxas/reload`, no restart required):

```bash
# Enable Abraxas (mints <data>/abraxas.token if absent and reloads serve)
pleroma abraxas enable

# Check status, HTTP MCP URL, and unread Abraxas mail count
pleroma abraxas status

# Print current token (for remote HTTP MCP clients)
pleroma abraxas token

# Rotate token (immediately revokes the previous token)
pleroma abraxas rotate

# Disable Abraxas (deletes token and immediately revokes access)
pleroma abraxas disable
```

Abraxas mail commands from the CLI (authenticate using `<data>/abraxas.token` or `PLEROMA_ABRAXAS_TOKEN`):

```bash
pleroma abraxas send iao-2 "Rebase fix/windows-harness-cosmo onto main after Wave 1."
pleroma abraxas send iao-2 "Wake up and review PR #4" --wake
pleroma abraxas inbox [--peek]
pleroma abraxas reply 3142 "Approved on my end, go ahead."
```

---

## 4. MCP Server Transports

Abraxas exposes the same 12-tool `pleroma_*` MCP surface over two transports:

### A. Stdio MCP (`pleroma mcp --abraxas`) — Local External Agents
Auto-reads `<data>/server.json` and `<data>/abraxas.token` (overridable via `PLEROMA_URL` and `PLEROMA_ABRAXAS_TOKEN`):

```json
{
  "mcpServers": {
    "pleroma": {
      "command": "pleroma",
      "args": ["mcp", "--abraxas"]
    }
  }
}
```

### B. Streamable HTTP MCP (`POST /v1/mcp`) — Remote / HTTP / Code Mode Clients
Built directly into `pleroma serve` (loopback `127.0.0.1` by default, reachable remotely over Tailscale Serve, SSH tunnel, or Rex tunnel):

```json
{
  "mcpServers": {
    "pleroma": {
      "type": "http",
      "url": "http://127.0.0.1:<port>/v1/mcp",
      "headers": {
        "Authorization": "Bearer <abraxas-token>"
      }
    }
  }
}
```

Supports JSON-RPC 2.0 `initialize`, `notifications/initialized` (`202 Accepted`), `ping`, `tools/list`, and `tools/call`.

### Abraxas MCP Tools (12)

| Category | Tools |
|---|---|
| **Observe** | `pleroma_whoami`, `pleroma_status`, `pleroma_codex_show`, `pleroma_asks`, `pleroma_approvals`, `pleroma_inbox` |
| **Communicate** | `pleroma_send` (`to`, `text`, `wake?`, `reply_to?`), `pleroma_reply` (`mail`, `text`) |
| **Orchestrate** | `pleroma_summon`, `pleroma_wake`, `pleroma_sleep`, `pleroma_pause`, `pleroma_resume` |

Using the `pleroma_*` namespace ensures existing `mcp(pleroma/*)` allow rules work without extra configuration.
