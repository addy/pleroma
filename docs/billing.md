# API Billing (Optional Module)

Off by default. When enabled, Claude Familiars can run headless on an Anthropic API key instead of your Claude subscription, capped by a monthly USD budget (`pleroma/src/billing/`).

When the module is off, no billing fields or UI headers appear anywhere.

## Setup

1. Save your Anthropic API key to `<data>/anthropic-api.key` (chmod `600` on macOS). Only `pleroma api-key` reads this file via Claude Code's `apiKeyHelper`; it is never logged or displayed.
2. Enable billing and set a monthly budget (default `$100`, valid range `0` to `1000000`):

```bash
pleroma api-billing on
pleroma api-billing budget 100
pleroma api-billing             # inspect status, key presence, and month-to-date spend
```

Changes write the `api_billing` key in `<data>/config.json` and hot-reload a running `pleroma serve`:

```json
{
  "api_billing": {
    "enabled": true,
    "budget_usd": 100
  }
}
```

Set `PLEROMA_API_BILLING=0` or `PLEROMA_API_BILLING=1` to override `api_billing.enabled` via the environment.

## Running API Familiars

Spawn a Familiar with `--billing api` on the CLI (or `billing: "api"` via MCP). Pleroma launches it headless (`claude -p` under `pleroma headless`) and records spend in `<data>/api-spend.json`.

## Automatic Fallback to Subscription

Pleroma automatically transitions an API Familiar back to your subscription (closing its headless tab and resuming interactively) when any of the following happen:

- The monthly budget is exhausted.
- The Anthropic API refuses the key.
- `<data>/anthropic-api.key` is removed.
- API billing is turned off (`pleroma api-billing off` or `PLEROMA_API_BILLING=0`).
- The Familiar is explicitly resumed with `--subscription`.

API key refusals switch immediately; budget exhaustion and turning the switch off wait for the Familiar's current turn and background work to finish so work is not interrupted mid-turn.
