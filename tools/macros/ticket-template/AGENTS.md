# TICKET_NAME

Start with `plan.md`. Read it first.

- **This folder** is a local git repo with no remote. It holds the ticket's plan, notes and tracker. Shipped code lives in `context/`.

- **`context/`** holds this ticket's working clones of the repos it changes. It's gitignored, so the clones stay out of this repo.

- **Git in the clones** follows the Git rules in `~/context/harness/rules/AGENTS.md`.

- **Reference repos and credentials** live in `~/context/`, read-only.
