# TICKET_NAME

Read `plan.md` first.

Each ticket folder is a local git repo with no remote, made when the ticket was. It holds the ticket's plan, notes and tracker.

`docs/agents/` and `.scratch/` are the local markdown tracker: its setup, then the ticket's specs and issues. The tracker skills make `.scratch/` the first time they file a spec or issue.

`context/` holds working clones of the repos this ticket changes - the shipped code. It's gitignored, so the clones stay out of this repo.
