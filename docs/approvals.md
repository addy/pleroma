# Approvals (Optional Module)

Approvals puts the user between an Archon and GitHub actions that are hard to take back. While it is on, an Archon (or a Familiar, through its Archon) asks Pleroma to merge, push, release, tag, comment, review, make another GitHub write call, or run one of five gh commands (`gh workflow run`, `gh run cancel`, `gh run rerun`, `gh pr close`, `gh pr update-branch`); the user approves or denies in the Pleroma pane or the CLI, and Pleroma runs the approved action itself with `gh` and `git`. Opening a PR and pushing a feature branch stay free.

## Requirements

- `gh`, installed and logged in, and `git`, on the machine that runs `pleroma serve`. Pleroma finds them on `PATH` or in their usual install folders; set `PLEROMA_GH` or `PLEROMA_GIT` to use others. While approvals is on, `pleroma doctor` checks that `gh` runs.
- Claude Code agents. Pleroma gives custom harnesses no hooks or settings, so it can't gate them: while approvals is on, it won't summon, spawn, wake or resume an agent on a custom harness unless `allow_ungated_harnesses` is `true`.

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

## How Agents Ask

While approvals and requests are on, Archons get these tools. Familiars don't: a Familiar sends its Archon the exact action with `pleroma_send`.

| Tool | What Pleroma runs |
|---|---|
| `pleroma_merge` | A merge of a pull request (`merge`, `squash` or `rebase`), once its conditions hold |
| `pleroma_comment` | A comment on a pull request or issue, or a reply to a review comment |
| `pleroma_review` | A review: `comment`, `approve` or `request_changes` |
| `pleroma_push` | A push of a local branch's commit; a force-with-lease when the Archon names the commit the remote branch must be at |
| `pleroma_tag` | A push of a tag |
| `pleroma_release` | A new GitHub release |
| `pleroma_api` | Another GitHub write call: labels, reviewers, resolving a review thread, editing or deleting a release |
| `pleroma_gh` | One of the five gh commands, as `gh <args> -R <repo>` |
| `pleroma_requests`, `pleroma_withdraw` | List the Archon's requests; withdraw one still pending or waiting |

When the repo's rule for the action is `free`, Pleroma runs it straight away. Otherwise it opens an approval ask that shows exactly what will run: the text as written, the commit, the merge method, the command line. In `Pleroma · UI`, press `a` on the ask to approve (Enter sends) or `d` to deny; from a shell, use `pleroma approve` or `pleroma deny`. The Archon gets the outcome by mail.

- **A merge approval covers one head commit.** Pleroma checks the conditions every `poll_s` seconds and merges with `--match-head-commit`, so only the commit you approved can merge. A push to the pull request after you approve sends the request back to you; a CI rerun on the same commit doesn't. To withdraw an approved merge that is still waiting, press `r` on it in the pane's APPROVED box, or run `pleroma revoke`.
- **Pushes and tags go out from Pleroma's own mirror** (`<data>/approvals/mirror`), at the commit Pleroma read when the Archon asked, so later changes in the agent's folder don't change what is pushed.
- **A `--force-with-lease` push to a branch that isn't protected stays free:** agents run it themselves.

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
- **`account`:** The `gh` login Pleroma must act as for that repo, without a leading `@`. Pleroma uses that login's own token, so it must be logged in to `gh` (`gh auth status` lists it), though it needn't be the active account. Without `account`, Pleroma acts as `gh`'s active account.
- **`deny_tools`:** Tool names (such as `mcp__github__merge_pull_request`) denied in agents' Claude settings. Names Claude Code cannot read as one whole rule are left out and listed by `pleroma doctor`.
- **`poll_s`:** Polling interval for waiting merges, 15 to 3600 seconds.
- **`allow_ungated_harnesses`:** Custom harnesses cannot be gated, so while approvals is on they cannot be summoned or spawned unless this is `true`.
- **`requests`:** `true` (default) or `false` (gate-only mode). In gate-only mode the gate still blocks agents, request tools are hidden, blocked-command messages instruct the user to perform the action manually, and incoming requests are refused. `pleroma doctor` reports `on (gate only — requests off)`.

## Fail-Closed Behavior & Caveats

- A mistake in the rules never frees an action. Unparseable `config.json` or an invalid `approvals` key forces every action everywhere to require approval and disables `requests` (`pleroma doctor` explains why). An unknown action key (e.g. `"merg"`) makes every kind need approval for that pattern; a pattern without `/` (e.g. `"acme"`) is read as `"acme/*"`; a leading `@` on `account` is stripped; unknown top-level keys under `approvals` are ignored. All of these surface as warnings in `pleroma doctor`.
- Changes take effect on an agent's next launch (deny rules and hooks are written into each agent's settings at startup). Sleep and wake running agents to pick up changes.
- **Not a security boundary:** an agent that writes a script, calls the GitHub API with `curl`, or uses another credential can bypass it. The gate blocks ordinary paths and makes workarounds obvious in the transcript.
- **How the gate works:** while approvals is on, each agent's Claude Code settings deny the gated `gh` commands, and a `PreToolUse` hook reads every Bash command. The hook decides without the server and blocks any command it can't read. A blocked command's message tells the agent which tool to use instead (in gate-only mode, to ask you to do it).
- **Known gaps:** agents can edit files under `<data>/approvals/`, including the mirror's git config, which could redirect a push Pleroma makes for them (this matters only with requests on). `pleroma approvals` prints agents' text unescaped, so approve from the pane. GraphQL comment and review mutations, and REST ref and contents writes, take only the `api` rule. `gh repo` writes other than `sync` are free. A program or redirect run earlier on the same command line can still change where a push goes. Git for Windows' `PROGRAMDATA` config isn't watched.

## Testing Against GitHub

- `zig build live-approvals` (in `pleroma/`) runs the request flow end to end against a real repo: a comment posted as approved, a merge after CI at the approved head, re-approval after a new push, and a push from the mirror. `PLEROMA_LIVE_APPROVALS_REPO` must name the repo as `owner/name`; the repo must be private, have "scratch" in its name, and have a workflow that checks pull requests. It writes only to that repo, as your `gh` and `git` logins, and closes its PRs and deletes its branches at the end.
- `sh scripts/approvals-live-check.sh` checks that Claude Code loads the settings Pleroma generates and that the gate blocks what it should, with real `claude -p` sessions (17 probes, roughly $0.10 each) against a local bare remote and a fake `gh`.
