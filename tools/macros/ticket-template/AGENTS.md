# TICKET_NAME

`plan.md` is where this ticket starts. Read it first.

- This folder is a local git repo with no remote - it holds the ticket's plan, notes and tracker, never shipped code.
- `context/` holds this ticket's own working clones of the repos it changes. It's gitignored, so the clones never land in this repo. Branches, commits and pushes in them follow the Git rules in `~/context/harness/rules/AGENTS.md`.
- Reference repos and credentials live in `~/context/`, read-only.
