# ticket

Mechanical GitHub issue CLI for `ticket-runbook` (`PROG-098`), paired with `tools/ticket-close/ticket-close.sh` for Step 13 closing.

## Usage

```sh
tools/ticket/ticket.sh claim <issue> [--repo <owner/repo>]
tools/ticket/ticket.sh step <issue> <1..13> [--repo <owner/repo>]
tools/ticket/ticket.sh tick <issue> <1..13> [--na <reason>] [--log <message>] [--next <1..13>] [--repo <owner/repo>]
tools/ticket/ticket.sh block <issue> <blocker> [--repo <owner/repo>]
tools/ticket/ticket.sh needs-human <issue> <message> [--repo <owner/repo>]
tools/ticket/ticket.sh ensure-labels [--repo <owner/repo>]
```

- `claim` assigns `@me` and adds `runbook:01-plan`.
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
