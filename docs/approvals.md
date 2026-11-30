# Approvals (Optional Module)

Approvals puts the user between an Archon and GitHub actions that are hard to take back. While it is on, an Archon (or a Familiar, through its Archon) asks Pleroma to merge, push, release, tag, comment, review, make another GitHub write call, or run one of five gh commands (`gh workflow run`, `gh run cancel`, `gh run rerun`, `gh pr close`, `gh pr update-branch`); the user approves or denies in the Pleroma pane or the CLI, and Pleroma runs the approved action itself with `gh` and `git`. Opening a PR and pushing a feature branch stay free.

## Enabling & CLI Commands

The switch is a marker file, so it works with no server running:

```bash
pleroma approvals on        # create <data>/approvals.on
pleroma approvals off       # remove it
pleroma approvals           # list open requests with ask numbers and planned actions
pleroma approve 41 [--conditions ci,reviewed,mergeable|none] [--note T]   # 41 is an ask
pleroma approve --request 7 | pleroma deny --request 7 [--reason T]       # or name the request
pleroma revoke 7            # withdraw an approved merge that is still waiting or queued
pleroma approvals requests on|off   # toggle request tools (off = gate-only mode)
```

## Rules (`<data>/config.json`)

Rules live under the `approvals` key of `<data>/config.json`. Each `repos` key is an `owner/name` pattern (`*` matches any run of characters, case-insensitive); every matching pattern applies, most specific last:

```json
{
  "approvals": {
    "repos": {
      "acme/*": {
        "merge": "approve",
        "push": "approve",
        "release": "approve",
        "comment": "approve",
        "api": "approve",
        "gh": "approve",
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

- **Action kinds (`merge`, `push`, `release`, `comment`, `api`, `gh`):** `"free"` or `"approve"`. Omitted kinds default to `free`, and unmatched repos are all `free`. `release` covers tags; `comment` covers review submissions; `gh` covers the five gh commands an Archon asks for with `pleroma_gh` (the repo, and the arguments after `gh` without `-R`), which Pleroma runs as `gh <args> -R <repo>`. A `pr close` with a comment takes the stricter of `gh` and `comment`; a `pleroma_api` call that comments, reviews, releases or does what the gh commands do takes the stricter of `api` and that kind's rule.
- **`conditions`:** What an approved merge waits for (`ci`, `reviewed`, `mergeable`). Can be overridden per approval.
- **`protected`:** Branch patterns that require approval to push to. `main`, `master`, and the repo's default branch are always protected.
- **`ignore_checks`:** Check names (exact or with `*`) excluded from the `ci` condition.
- **`account`:** The `gh` login Pleroma must act as for that repo, without a leading `@`.
- **`deny_tools`:** Tool names (such as `mcp__github__merge_pull_request`) denied in agents' Claude settings. Names Claude Code cannot read as one whole rule are left out and listed by `pleroma doctor`.
- **`poll_s`:** Polling interval for waiting merges, 15 to 3600 seconds.
- **`allow_ungated_harnesses`:** Custom harnesses cannot be gated, so while approvals is on they cannot be summoned or spawned unless this is `true`.
- **`requests`:** `true` (default) or `false` (gate-only mode). In gate-only mode the gate still blocks agents, request tools are hidden, blocked-command messages instruct the user to perform the action manually, and incoming requests are refused. `pleroma doctor` reports `on (gate only — requests off)`.

## Fail-Closed Behavior & Caveats

- A mistake in the rules never frees an action. Unparseable `config.json` or an invalid `approvals` key forces every action everywhere to require approval and disables `requests` (`pleroma doctor` explains why). An unknown action key (e.g. `"merg"`) sets all five kinds to `approve` for that pattern; a pattern without `/` (e.g. `"acme"`) is read as `"acme/*"`; a leading `@` on `account` is stripped; unknown top-level keys under `approvals` are ignored. All of these surface as warnings in `pleroma doctor`.
- Changes take effect on an agent's next launch (deny rules and hooks are written into each agent's settings at startup). Sleep and wake running agents to pick up changes.
- **Not a security boundary:** an agent that writes a script, calls the GitHub API with `curl`, or uses another credential can bypass it. The gate blocks ordinary paths and makes workarounds obvious in the transcript.
