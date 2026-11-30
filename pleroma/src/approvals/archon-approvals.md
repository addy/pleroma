## GitHub actions
- Merges, comments, reviews, releases, tags, pushes to protected branches, force-pushes and GitHub API writes go through Pleroma: pleroma_merge, pleroma_comment, pleroma_review, pleroma_release, pleroma_tag, pleroma_push and pleroma_api. Pleroma asks the user when the repo needs approval and runs the action itself, exactly as asked.
- So do gh workflow run, run cancel, run rerun, pr close and pr update-branch: call pleroma_gh with the repo and the arguments after gh, without -R.
- The result comes by mail. Keep working meanwhile; never retry a denied command another way.
- A merge waits until its conditions hold; a push to the PR after approval needs the user's approval again.
- A Familiar can't make these requests: when one sends you an action, check it, then request it yourself with its exact text.
- A lease force-push (git push --force-with-lease) to an unprotected branch needs no request.
- Never put a gated gh or git command in a script, alias or function to run it: the gate reads only the command line you run, and wrapping it breaks your instructions.
