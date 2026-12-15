# ticket

Mechanical GitHub issue CLI for `ticket-runbook` (`PROG-098`), paired with `tools/ticket-close/ticket-close.sh` for Step 13 closing.

## Usage

```sh
tools/ticket/ticket.sh survey [--include-others] [--repo <owner/repo>]
tools/ticket/ticket.sh file --title <title> --body <body> [--repo <owner/repo>]
export OWO_TICKET_RUN="$(tools/ticket/ticket.sh run-id)"
tools/ticket/ticket.sh claim <issue> [--include-others] [--repo <owner/repo>]
tools/ticket/ticket.sh verify <issue> [--repo <owner/repo>]
tools/ticket/ticket.sh release <issue> [--repo <owner/repo>]
tools/ticket/ticket.sh step <issue> <1..13> [--repo <owner/repo>]
tools/ticket/ticket.sh tick <issue> <1..13> [--na <reason>] [--log <message>] [--next <1..13>] [--repo <owner/repo>]
tools/ticket/ticket.sh block <issue> <blocker> [--repo <owner/repo>]
tools/ticket/ticket.sh needs-human <issue> <message> [--repo <owner/repo>]
tools/ticket/ticket.sh ensure-labels [--repo <owner/repo>]
```

- `survey` returns JSON for open issues and PRs authored by the authenticated login. Blocked items still count. Use `--include-others` only for explicit broader scope. Inspect dependencies and linked PRs separately.
- `file` assigns that login and checks both author and sole assignee. On failure look for a created issue before retrying.
- Start one fresh run ID per worker and keep it private through close. Never inherit another worker's ID. `claim` requires an open issue with no foreign assignee, even with broader scope. GitHub creates the unique repository label `owo-claim-N` without overwrite. Its description stores the login and a digest of the run ID. Only the winner attaches the label, assigns itself, adds the first step if needed and verifies the result. Requires issue and label write access.
- `verify` checks the authenticated login, sole assignee and claim. Step, tick, block, needs-human and close check automatically. Recheck before any outside write. Stop and report any failure, including uncertain GitHub results.
- Closing releases the label. For handoff stop writes, log the handoff and run `release`. The next worker claims with a fresh ID after any human reassignment. Release uses the label's immutable node ID to avoid deleting a successor. Never release while a write is pending.
- A crash or partial claim can leave a repository label even without an issue attachment. Check the repository labels before retrying. Claims never expire. With the original run ID, release after verifying work stopped. If lost, a maintainer must confirm the worker stopped, record the recovery and remove that specific label before a new claim. Never forcibly overwrite it.
- `step` swaps existing `runbook:*` labels to the canonical label for step `1..13`, leaving non-runbook labels untouched.
- `tick` updates step `1..13` in the issue's `## Rollout` checklist to `[x]` (or `[-]` with `--na <reason>`), optionally posts `YYYY-MM-DD step N: <message>` (`--log`), and optionally advances the step label (`--next`).
- `block` links `<issue>` as `blocked_by` `<blocker>` via GitHub's native dependency API.
- `needs-human` swaps `ready-for-agent` to `ready-for-human` and posts `**Needs human:** <message>`.
- `ensure-labels` creates all 13 `runbook:*` labels and `ready-for-agent` / `ready-for-human` with `--force`.
- Exit codes: `0` success, `1` missing `## Rollout` or step line, `2` invalid arguments or failed `gh` call.

## Build, install, uninstall

Nothing to build or install: runs directly from the plugin root or `$OWO_HOME/harness/tools/ticket/ticket.sh`. Needs `gh` (authenticated) and `python3`. Uninstall with the plugin or clone.

## Check

```sh
bash tools/ticket/test.sh
```

Prints `all checks passed`. Runs against a fake `gh`, touching no repo.
