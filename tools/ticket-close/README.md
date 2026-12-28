# ticket-close

Closes a ticket at step 13 of `ticket-runbook`, the one checked way to close it. It reads all comments via paginated `gh api --paginate --slurp`, refuses while any Rollout step from 1 to 12 is unticked or ticked with no `step N:` log comment (`- [-]` n/a steps need no log), harvests unique `ratchet-candidate:` and `step 6: back to step 3` lines into `## Ratchet queue` in `$OWO_HOME/audits/<project>.md`, verifies the active Git ref claim (`refs/owo/claims/<N>`), closes the issue, removes its `runbook:` labels, and always releases the claim ref (even if label removal partially fails). Other labels stay. Rollout validation and ratchet harvest run through `tools/ticket/rollout.py`. See [ticket ownership](../ticket/README.md) for handoff, renewal, or recovery.

```sh
"$OWO_HOME/harness/tools/ticket-close/ticket-close.sh" <issue> [--actor <id>] [--repo <owner/repo>] [--dry-run]
```

- `--repo` names the repo when you run it outside a clone, as after step 11's teardown.
- `--dry-run` runs the checks and prints what it would close, changing nothing.
- Exit codes: `0` closed (or would close), `1` refused with a line per missing step, `2` bad arguments or local-markdown tracker, `3` unclaimed or foreign claim, `4` failed `gh`/Git transport call or partial label removal, `5` claim lost/fenced.

It needs `gh` (signed in with write access), `git`, and `python3`. A local markdown tracker stays single-actor with zero lockfiles or `gh`/`git` calls: close the ticket file directly per `docs/agents/issue-tracker.md`.

## Build, install, uninstall

Nothing to build or install: it runs from the harness clone. Uninstall with the clone.

## Check

```sh
bash "$OWO_HOME/harness/tools/ticket-close/test.sh"
```

Prints `all checks passed`. It runs against a real local bare Git origin and a fake `gh` stub, touching no remote repo.
