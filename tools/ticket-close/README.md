# ticket-close

Closes a ticket at step 13 of `ticket-runbook`, the one checked way to close it. It refuses while any Rollout step from 1 to 12 is unticked, or ticked with no `step N:` log comment; a step marked `- [-]` (n/a) needs no log. Once every step passes, it harvests unique `ratchet-candidate:` and `step 6: back to step 3` lines into `## Ratchet queue` in `$OWO_HOME/audits/<project>.md`, closes the issue, and removes its `runbook:` labels. It verifies the current worker’s `OWO_TICKET_RUN` before writes and releases its claim after close. Other labels stay. See [ticket ownership](../ticket/README.md) for handoff or recovery.

```
"$OWO_HOME/harness/tools/ticket-close/ticket-close.sh" <issue> [--repo <owner/repo>] [--dry-run]
```

- `--repo` names the repo when you run it outside a clone, as after step 11's teardown.
- `--dry-run` runs the checks and prints what it would close, changing nothing.
- Exit codes: 0 closed (or would close), 1 refused with a line per missing step, 2 bad arguments or a failed `gh` call.

It needs `gh`, signed in with write access to the repo. A local markdown tracker has no issue to close: there, close the ticket file by hand, the way `docs/agents/issue-tracker.md` says.

## Build, install, uninstall

Nothing to build or install: it runs from the harness clone. Uninstall with the clone.

## Check

```
bash "$OWO_HOME/harness/tools/ticket-close/test.sh"
```

Prints `all checks passed`. It runs against a fake `gh`, so it touches no repo.
