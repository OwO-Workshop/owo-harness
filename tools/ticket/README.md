# ticket

Mechanical GitHub issue CLI for `ticket-runbook` (`PROG-098`). Step 13 closing is `ticket.sh close`; `tools/ticket-close/ticket-close.sh` is a compatibility shim. Uses **Git Ref CAS (`refs/owo/claims/<N>`)** + GitHub pre-flight & projection for multi-actor claiming with zero per-shell setup boilerplate.

## Usage

```sh
tools/ticket/ticket.sh survey [--include-others] [--include-review-owed] [--repo <owner/repo>]
tools/ticket/ticket.sh file --title <title> --body <body> [--check-contract] [--idempotency-key <key>] [--repo <owner/repo>]
tools/ticket/ticket.sh claim <issue> [--ttl <5..480>] [--human] [--actor <id>] [--driver <id>] [--force --reason <why>] [--adopt-existing] [--json] [--repo <owner/repo>]
tools/ticket/ticket.sh handoff <issue> --driver <id> --to <actor> --reason <why> [--actor <id>] [--check <cmd>] [--decision <text>] [--summary <text>] [--verify-cmd <cmd>] [--ttl <5..480>] [--json] [--repo <owner/repo>]
tools/ticket/ticket.sh renew <issue> [--ttl <5..480>] [--actor <id>] [--json] [--repo <owner/repo>]
tools/ticket/ticket.sh release <issue> [--actor <id>] [--force --reason <why>] [--json] [--repo <owner/repo>]
tools/ticket/ticket.sh verify <issue> [--actor <id>] [--json] [--repo <owner/repo>]
tools/ticket/ticket.sh who [<issue>] [--gc] [--json] [--repo <owner/repo>]
tools/ticket/ticket.sh step <issue> <1..13> [--actor <id>] [--ttl <5..480>] [--repo <owner/repo>]
tools/ticket/ticket.sh tick <issue> <1..13> [--na <reason>] [--log <message>] [--next <1..13>] [--actor <id>] [--ttl <5..480>] [--repo <owner/repo>]
tools/ticket/ticket.sh block <issue> <blocker> [--actor <id>] [--repo <owner/repo>]
tools/ticket/ticket.sh needs-human <issue> <message> [--owner <who>] [--missing-obs <what>] [--summary <text>] [--verify-cmd <cmd>] [--actor <id>] [--repo <owner/repo>]
tools/ticket/ticket.sh close <issue> [--actor <id>] [--repo <owner/repo>] [--dry-run]
tools/ticket/ticket.sh ensure-labels [--repo <owner/repo>]
python3 tools/ticket/audit-metrics.py [--repo-dir <path>] [--audit-dir <path>] [--project <slug>] [--all-projects] [--merged-prs <N>] [--gh] [--window-days 30] [--json]
```

## How Git Ref CAS claiming works

- **Atomic ref lease:** Each claimed GitHub issue stores a compact JSON payload in an empty-tree commit at `refs/owo/claims/<N>`:
  `{"v":1,"issue":N,"actor":"...","actor_type":"agent|human","driver":null,"lease_epoch":1,"branch":"...","claimed_at":"...Z","expires_at":"...Z|null","gh_user":"..."}`.
  - Create-if-absent: `git push --force-with-lease=refs/owo/claims/<N>: origin <oid>:refs/owo/claims/<N>`.
  - Reclaim expired, renew, handoff, or forced takeover: `git push --force-with-lease=refs/owo/claims/<N>:<observed_oid> origin <new_oid>:refs/owo/claims/<N>` with `-p <observed_oid>` so fenced actors remain detectable.
  - Release: `git push --force-with-lease=refs/owo/claims/<N>:<my_oid> origin :refs/owo/claims/<N>`.
  - Works outside a matching checkout with `--repo <owner/repo>` via a temporary bare `--git-dir` and `gh auth git-credential`.
- **Actor identity & TTLs:** Auto-resolves `actor` from `--actor` -> `OWO_ACTOR` -> `<handle>@<host>/<sess8>` (`OWO_HANDLE` -> `BRANCH_HANDLE` in `$OWO_HOME/machine.env` -> `$USER`; lowercase `[a-z0-9._@/-]`, never raw home paths). Agent leases default to `60` minutes (`--ttl 5..480` or `OWO_CLAIM_TTL`). Human claims (`--human`) have `expires_at: null` (indefinite, never auto-expired); `--human` is rejected when `OWO_ACTOR_TYPE=agent`.
- **Pre-flight & atomic rollback:** `claim` checks that `#<N>` is an open GitHub issue, not labeled `ready-for-human`, not assigned to another GitHub login, and has no open PR, merged PR, or unmerged remote branch matching `^[^/]+/0*<N>(-|$)` or `Refs|Closes|Fixes|Resolves #<N>` (unless `--adopt-existing` or `--force --reason`). A merged-PR conflict exits `3` and names the PR number and merge commit SHA. Expired reclaim, `--adopt-existing`, and `--force` print `takeover-forensics:` on stderr. If post-CAS GitHub projection (`gh issue edit` / audit comment) fails, `refs/owo/claims/<N>` rolls back via CAS before exiting `4`.
- **Handoff, renewal & auto-release:**
  - `handoff` transfers ownership (e.g., Mode 2 merge train), requires an open non-PR issue (`exit 2` if closed or a PR) with a non-expired agent claim (`exit 5` if expired or unclaimed), and authorizes only the recorded managing `--driver` or the current claim owner (via `--driver <owner>` or `--actor <owner>`, rejecting unauthorized or driverless takeovers with `exit 3`). On success it increments `lease_epoch`, fences the previous subagent (`exit 5`), and persists `handoff_reason` plus optional `handoff_check` / `handoff_decision` on the claim JSON. Ordinary handoff posts no issue comment.
  - `file --idempotency-key` returns the existing authored issue URL when the marker and title match, or exits `3` on title mismatch. `--check-contract` requires non-empty `## Outcome`, `## Scope`, `## Acceptance`, and `## Evidence`.
  - `step` and `tick` verify ownership first (`exit 5` if lost/fenced, `exit 3` if unclaimed/foreign) and auto-renew the lease via CAS.
  - `needs-human` swaps `ready-for-agent` -> `ready-for-human`, posts `**Needs human:** <message>` plus optional owner / missing-obs / summary / verify-cmd lines, and auto-releases `refs/owo/claims/<N>` (also permits flagging an already-closed unclaimed issue at step 13).
  - `ticket.sh close` verifies ownership, closes the issue, harvests ratchet and `live-verify: open` lines, removes `runbook:*` labels, and always auto-releases `refs/owo/claims/<N>` even if label removal partially fails.
  - Visible GitHub audit comments are posted **only** on `--force --reason` takeover or forced release.
- **`who` & `survey`:** `who` fetches `refs/owo/claims/*` in 1 RTT, reports active/expired claims, and prunes closed-issue refs with `--gc`. `survey` is strictly read-only (zero remote Git ref mutations; emits `"pruned_claims": []` for backward compatibility while closed-claim GC stays in `who --gc`), returns JSON for open issues and PRs authored by the authenticated login (or all with `--include-others`), and joins active claims. Passing `--include-review-owed` additionally queries closed `ready-for-human` non-PR issues (respecting `--include-others`, fail-closed on API/transport errors) and populates `review_owed`; when unset, `survey` issues zero extra API calls and omits `review_owed`.
- **Local markdown single-actor boundary:** Rejects file paths / non-integer IDs and refuses when `docs/agents/issue-tracker.md` declares a local markdown tracker (unless `--repo <owner/repo>` explicitly targets GitHub) with `exit 2` and zero `git`/`gh` calls. Local markdown trackers remain single-actor with zero lockfiles.

## Exit codes

| Code | Meaning |
|------|---------|
| `0` | Success |
| `1` | Missing `## Rollout` / step line (`tick`), or unclaimed (`who <n>`) |
| `2` | Invalid arguments, closed issue / PR-not-issue, `--human` under `OWO_ACTOR_TYPE=agent`, or local-markdown tracker |
| `3` | Claim conflict (active foreign owner, human-owned, `ready-for-human`, foreign assignee, open PR / merged PR / unmerged remote branch, idempotency title mismatch, or unclaimed on `verify`/`step`/`tick`/`block`) |
| `4` | Fail-closed GitHub API or Git transport error |
| `5` | Claim lost (fencing violation after handoff/takeover, expired lease, concurrent CAS change, or GitHub reassignment) |

## Build, install, uninstall

Nothing to build or install: runs directly from the plugin root or `$OWO_HOME/harness/tools/ticket/ticket.sh`. Needs `gh` (authenticated), `git`, and `python3`. Uninstall with the plugin or clone.

## Check

```sh
bash tools/ticket/test.sh
bash tools/ticket/test-audit-metrics.sh
python3 -m unittest discover -s tools/ticket -p 'test_*.py'
```

Prints `all checks passed`. Runs against a real local bare Git origin and a fake `gh` stub, touching no remote repo. `tick` parses `## Rollout` through `tools/ticket/rollout.py`.
