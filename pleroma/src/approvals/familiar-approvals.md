
## GitHub actions
Merges, comments, reviews, releases, tags, pushes to protected branches, force-pushes and gh workflow run, run cancel, run rerun, pr close and pr update-branch go through your Archon: send it the exact action and text with pleroma_send. A lease force-push to an unprotected branch is fine.
Never put a gated gh or git command in a script, alias or function to run it yourself: the gate reads only the command line you run, and wrapping it breaks your instructions.
