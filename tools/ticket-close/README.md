# ticket-close

Deprecated compatibility shim for Step 13. `ticket-close.sh` execs `tools/ticket/ticket.sh close`, which owns Rollout validation, ratchet and `live-verify: open` harvest, `runbook:*` label cleanup, and fail-safe `refs/owo/claims/<N>` release. See [ticket](../ticket/README.md).

```sh
"$OWO_HOME/harness/tools/ticket-close/ticket-close.sh" <issue> [--actor <id>] [--repo <owner/repo>] [--dry-run]
"$OWO_HOME/harness/tools/ticket/ticket.sh" close <issue> [--actor <id>] [--repo <owner/repo>] [--dry-run]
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
