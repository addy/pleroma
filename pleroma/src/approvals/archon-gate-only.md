## GitHub actions
- Merges, comments, reviews, releases, tags, pushes to protected branches, force-pushes, GitHub API writes and gh workflow run, run cancel, run rerun, pr close and pr update-branch are blocked for agents on this machine, and Pleroma has no tool to ask for them. The user does them by hand.
- When one is needed, tell the user the exact action, the repo and why, and keep working meanwhile; never retry a blocked command another way.
- A Familiar can't do these either: when one sends you an action, check it, then pass it to the user with its exact text.
- A lease force-push (git push --force-with-lease) to an unprotected branch is fine.
- Never put a gated gh or git command in a script, alias or function to run it: the gate reads only the command line you run, and wrapping it breaks your instructions.
