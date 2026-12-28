# Design Doc: Deterministic Pi RPC Subagent & Step-4 Review Runner

- **Status:** Implemented (Wave 5 · `#187`)
- **Extension:** `.pi/extensions/owo-subagent.ts` (zero npm dependencies, Node built-ins only)
- **Target Repo:** `OwO-Workshop/owo-harness`
- **Related Docs:** `docs/DESIGN-PLUGIN.md`, `skills/ticket-runbook/SKILL.md`, `skills/drive-to-clean-slate/SKILL.md`, `tools/ticket/README.md`

---

## 1. Purpose & Problem

`drive-to-clean-slate` and `ticket-runbook` specify deterministic multi-agent coordination rules:

- One agent per isolated `git worktree` (`RULE-034`).
- Exact file-set collision gating with lower issue number precedence and continuous DAG slot refill (`RULE-053`).
- Git Ref CAS lease claiming (`ticket.sh claim`) and Mode 2 merge-train fencing (`ticket.sh handoff`).
- Tiered reasoning effort (`Small` -> `low`, `Standard` -> `medium`, `Research` -> `high`).
- Step-4 4-way parallel diff reviews (`correctness`, `spec-standards`, `smallest-fix`, `blast-radius`) writing raw outputs to `<scratchpad>/<NN-slug>/reviews/`.

On harnesses without a programmable extension host, those rules are enforced by the driver LLM following portable `SKILL.md` prose. On **Pi (`pi`)**, `.pi/extensions/owo-subagent.ts` accelerates the workflow by executing scheduling, collision gating, lease fencing, worktree isolation, RPC streaming, and process teardown in deterministic TypeScript while leaving the portable `SKILL.md` skills untouched.

---

## 2. Architecture

```text
Driver Pi Session (depth = 0)
  ├── Tool: owo_dispatch_ticket   ──▶ file-collision gate (RULE-053)
  │                               ──▶ ticket.sh claim (refs/owo/claims/<N>)
  │                               ──▶ git worktree add (RULE-034)
  │                               ──▶ spawn `pi --mode rpc --no-session --no-extensions --thinking <lvl>
  │                                           --extension owo-guard.ts --extension owo-subagent.ts`
  │                                      env: OWO_PI_SUBAGENT=1, OWO_PI_SUBAGENT_DEPTH=1,
  │                                           OWO_ACTOR_TYPE=agent, OWO_SESSION_ID=<unset>
  │                               ──▶ ticket.sh verify -> optional Mode 2 `ticket.sh handoff`
  │
  ├── Tool: owo_review_fanout     ──▶ Promise.all across 4 isolated `pi --mode rpc --no-session --no-extensions`
  │                                   children (`--extension owo-guard.ts` only, depth = 2)
  │                                      01-correctness.md
  │                                      02-spec-standards.md
  │                                      03-smallest-fix.md
  │                                      04-blast-radius.md
  │                                   (atomic write to <scratchpad>/<NN-slug>/reviews/)
  │
  ├── Command: /owo-drive         ──▶ ticket.sh survey -> continuous Promise.race DAG refill loop
  │                                   (serialized Mode 2 `ticket.sh handoff`; zero wave barrier)
  │
  └── Hook: session_shutdown      ──▶ abort + bounded escalation across every active child
```

### Pure Core vs. I/O Seams (Decomposed Module Boundaries)

Supporting zero-dependency ESM modules live under `scripts/lib/js/` (outside `./.pi/extensions/`, which contains strictly the 3 Pi extension entrypoints `owo-guard.ts`, `owo-telemetry.ts`, and `owo-subagent.ts` so Pi auto-discovery never loads helpers as extensions):

- **Shared runtime helpers (`scripts/lib/js/runtime-helpers.mjs`):** `CONTROL_OR_BIDI_RE`, `createStderrLogger`, `safeHomedir`, `resolveOwoHome`, `pathExistsOrSymlink`, `isExecutableFile`, `terminateProcessGroup` (`pid > 0`, detached grandchild cleanup, silent `ESRCH` handling), `appendBounded`, and `runBoundedCommand`.
- **Pure scheduling & framing core (`scripts/lib/js/subagent-core.mjs`):** zero-I/O `SubagentError`, validators, `mapTierToThinking`, `normalizeOwnedFile`, `hasFileCollision`, `findActiveCollisions`, `selectDispatchableTickets`, `parseOwnedFilesFromIssueBody`, `parseDriveCommandArgs`, prompt builders, `compactDispatchSummary`, and strict `0x0A` `LfJsonlDecoder`.
- **Pi RPC session adapter (`scripts/lib/js/subagent-rpc.mjs`):** `ActiveProcessRegistry`, `verifyRegularExtensionFile`, `verifyGuardExtensionBundle`, `verifySubagentExtensionBundle`, `resolveCurrentDepth`, and `runPiRpcSession`.
- **Git worktree & writable-root adapter (`scripts/lib/js/subagent-worktree.mjs`):** `canonicalizePath`, `assertSafeWritableRoot`, `assertWorktreeOutsideRepo`, `createTicketWorktree`, `removeTicketWorktree`, `writeFileAtomically`, and `resolveBranchHandle`.
- **Ticket CLI `--json` & GitHub survey adapter (`scripts/lib/js/subagent-tracker.mjs`):** `parseTicketJsonOutput`, `runTicketCli` (invoking `ticket.sh claim|handoff|renew|release|verify --json` and failing closed on malformed or incomplete JSON without prose regex scraping), and `surveyGitHubTickets`.
- **Thin Pi extension entrypoint (`.pi/extensions/owo-subagent.ts`):** re-exports public symbols and wires `createSubagentRuntime`, `dispatchTicket`, `runReviewFanout`, `runDriveLoop`, and depth-gated Pi tool/command registration. Tests inject deterministic fake `pi` and `ticket.sh` executables (plus real `tools/ticket/ticket.sh --json` against a local bare git remote) without requiring a live `pi` binary or network access.

---

## 3. Strict `0x0A` LF JSONL RPC Protocol

Pi's `--mode rpc` communicates over `stdin`/`stdout` using strict newline-delimited JSON terminated by byte `0x0A` (`LF`):

- **Why `node:readline` is forbidden:** `readline` treats Unicode line/paragraph separators (`U+2028` and `U+2029`) as line delimiters even though they are valid unescaped characters inside JSON strings. Splitting on them corrupts JSON frames.
- **`LfJsonlDecoder`:** Scans raw `Buffer` chunks strictly for byte `0x0A`, strips a single optional preceding `0x0D` (`CR`), enforces a `4 MiB` per-frame byte cap (recovering cleanly after discarding an oversized line), and decodes UTF-8 per complete frame. Trailing frames without a final `0x0A` are flushed before finalization.
- **Lifecycle handling:**
  - Outbound `prompt` and `abort` commands are serialized as single-line UTF-8 JSON + `0x0A`.
  - `extension_ui_request` events from headless workers receive an immediate `{"type":"extension_ui_response","id":...,"cancelled":true}` reply so subagents never deadlock waiting for a TUI.
  - Completion listens for `agent_settled` and supports `agent_end` with a bounded settle grace (`50 ms` default, cancelled if `agent_start` / `turn_start` / `auto_retry_start` / `auto_compaction_start` arrives) so both retry/compaction-aware Pi builds and simple RPC servers settle deterministically.
  - Failed `prompt` responses (`RPC_COMMAND_FAILED`) and malformed/oversized JSONL frames (`RPC_PROTOCOL_ERROR`) fail closed with their exact error preserved (`RULE-025`), never masked as user cancellation.

---

## 4. Security, Isolation & Teardown Invariants

| ID | Invariant | Enforcement |
|---|---|---|
| **INV-1** | **Mandatory `owo-guard.ts`, `--no-extensions`, & Clean Subagent Env** | Before spawning any child, `verifyGuardExtensionBundle()` asserts `owo-guard.ts` and its shared `scripts/lib/js/{guard-bridge,runtime-helpers}.mjs` modules exist as regular non-symlink files (`lstatSync`). Depth-0/1 sessions also run `verifySubagentExtensionBundle()` so `owo-subagent.ts` and `scripts/lib/js/{runtime-helpers,subagent-core,subagent-rpc,subagent-worktree,subagent-tracker}.mjs` cannot be swapped for symlinks. Every child is spawned with `--no-extensions --extension <owo-guard.ts>` (preventing duplicate `owo-guard.ts` loading and blocking untrusted worktree extensions), forced `OWO_PI_SUBAGENT=1`, forced `OWO_ACTOR_TYPE=agent`, and `OWO_SESSION_ID` deleted so subagents never collide with the driver's OwO session or claim human leases. `owo-guard.ts` strips driver-only `## Workflow` rules and skips `session-checks.sh` while keeping fail-closed `RULE-036`/`039`/`033`/`035` tool guards active. |
| **INV-2** | **Recursion & Depth-Gated Registration** | `OWO_PI_SUBAGENT_DEPTH` caps nesting at `2` (`driver=0 -> ticket worker=1 -> review worker=2`). `owoSubagentExtension` registers `owo_dispatch_ticket` and `/owo-drive` only at `depth === 0`, registers `owo_review_fanout` only at `depth < 2`, and depth-2 review workers load only `owo-guard.ts`. |
| **INV-3** | **Exact File-Set Collision Gating (`RULE-053`)** | Paths are normalized repo-relative POSIX paths (rejecting `..` escapes and out-of-repo absolutes). Collisions check exact matches and directory-prefix overlaps case-insensitively (`a === b`, `a` under `b/`, `b` under `a/`). On collision, the lower issue number wins; duplicate candidate issue IDs are deduplicated; an empty `owned_files` list acts as an exclusive wildcard (`*`). Slots are reserved synchronously before async I/O and shared between `dispatchTicket` and `runDriveLoop`. |
| **INV-4** | **Git Worktree Isolation & Writable-Path Guard (`RULE-034`, `RULE-036`, `RULE-039`)** | Every ticket worker gets a dedicated worktree outside the tracked repo root on `<handle>/<NN-slug>`. `worktreesRoot` and `scratchpadRoot` are canonicalized through existing ancestors and rejected if inside `pluginRoot`, `$OWO_HOME/repos`, `$OWO_HOME/credentials`, `~/.ssh`, `~/.aws`, `~/.gnupg`, `HOME`, or `/`. Failed, aborted, timed-out, or fenced dispatches (including failed Mode 2 handoffs in both `dispatchTicket` and `/owo-drive`) force-remove the worktree, run `git worktree prune`, and delete the unpushed local branch (zero orphan worktrees). |
| **INV-5** | **Lease Fencing (`ticket.sh --json`)** | All inputs and paths are validated before `ticket.sh claim --json` (`PROG-064`). Exit `3` (`CLAIM_CONFLICT`), `5` (`CLAIM_FENCED`), transport/CLI error, or malformed/incomplete `--json` payload (`CLAIM_ERROR` -> `status: 'failed'`) aborts immediately with zero worktree/Pi side effects. After worker completion, `ticket.sh verify --json` checks the worker was not fenced mid-run; Mode 2 handoff calls `ticket.sh handoff --json` to increment `lease_epoch` and fence the worker. Failed dispatches release their worker claim via `ticket.sh release --json` (skipped if already fenced). `/owo-drive` respects `ticket.sh survey` `blocked: true`, `ready-for-human`, active vs. expired claims, open `blocked_by` dependencies, skips already-attempted issues on refill, and stops on failed reads (`RULE-018`). |
| **INV-6** | **Bounded Abort & Process-Group Teardown** | Every child spawns in its own process group (`detached: true`). On `AbortSignal`, wall-clock timeout, or parent `session_shutdown`, the runner sends `{"type":"abort"}\n`, waits `abortGraceMs` (default `5 s`), escalates to `SIGTERM` on `-pid` (guarded by `pid > 0`), waits `termGraceMs` (default `2 s`), and escalates to `SIGKILL` on `-pid` (reaping detached grandchildren even if the direct child exited). Promises resolve only after the child `close` event fires (zero leaked child processes). |
| **INV-7** | **Contained Atomic Review Outputs** | Step-4 reviews validate realpath containment before and after `mkdirSync`, write atomically (temp file + `rename`, unlinking `.tmp-*` on failure) strictly inside `<scratchpad>/<NN-slug>/reviews/`, and isolate per-lane errors so one failure never orphans sibling reviewers. |

### Honest Trust Boundary

Like `.pi/extensions/owo-guard.ts`, `.pi/extensions/owo-subagent.ts` operates at the Pi Node process layer: it enforces deterministic scheduling, lease fencing, guard loading, and process-group teardown, while OS/container sandboxing remains the hard kernel boundary against adversarial shell execution.

---

## 5. Tier Thinking-Effort Mapping

| Ticket Tier | Pi `--thinking` Flag |
|---|---|
| `Small` | `low` |
| `Standard` | `medium` |
| `Operational` | `medium` |
| `Research` | `high` |

Unknown tier values fail closed with `SubagentError('INVALID_INPUT')`.

---

## 6. Non-Pi Compatibility

- **Zero impact on non-Pi harnesses:** Antigravity (`agy`), Claude Code (`claude`), Codex, OpenCode, Goose, Cursor, and Aider never load `.pi/extensions/`.
- **Portable skills remain self-contained:** `skills/drive-to-clean-slate/SKILL.md` and `skills/ticket-runbook/SKILL.md` remain unchanged and contain zero hard dependencies on `owo_dispatch_ticket`, `owo_review_fanout`, or `/owo-drive`.
- **Shared state contracts:** Both Pi's deterministic runner and non-Pi LLM drivers use the exact same `tools/ticket/ticket.sh` Git Ref CAS leases (`refs/owo/claims/<N>`), `git worktree` branch conventions (`<handle>/<NN-slug>`), and `<scratchpad>/<NN-slug>/reviews/` review directory layout — so Pi and non-Pi agents can interoperate safely on the same repository.

---

## 7. Verification

`scripts/test-plugin.sh` runs strict 3-file `./.pi/extensions/` and 2-file `./.opencode/plugins/` checks (section `1`), static invariants (section `4`: zero npm deps, comment-stripped repo-local ESM import boundary + negative self-tests rejecting bare/whitespace-free/dynamic/`createRequire` imports, strict zero-I/O `subagent-core.mjs` purity check, no `node:readline`, no empty `catch`, no tautological `|| true`/`&& false`, zero dead named exports across `owo-subagent.ts` and `scripts/lib/js/*.mjs`, portable `SKILL.md` check), and standalone `node --test` suites under `scripts/lib/js/*.test.mjs` (`runtime-helpers.test.mjs`, `subagent-core.test.mjs`, `guard-bridge.test.mjs`, `owo-telemetry.test.mjs`, `owo-subagent.test.mjs`):

1. Tier thinking-effort mapping, owned-file normalization, exact + directory-prefix collision gating, lower-issue precedence, duplicate candidate dedup, empty-list exclusivity, and `## Owned Files` parsing.
2. Strict `0x0A` LF JSONL chunk decoding with embedded `U+2028` / `U+2029` split across multi-byte boundaries, oversized frame cap + recovery, malformed/non-object JSON rejection, and trailing unterminated frame flush.
3. Forced `OWO_PI_SUBAGENT=1`, `OWO_ACTOR_TYPE=agent`, stripped `OWO_SESSION_ID`, `--no-extensions` + verified `--extension owo-guard.ts` (+ `--extension owo-subagent.ts` at depth 1 only), fail-closed rejection of symlinked `owo-guard.ts`, symlinked `guard-bridge.mjs`, and symlinked `subagent-core.mjs`, `RULE-036`/`039` rejection of unsafe `worktreesRoot`/`scratchpadRoot`, isolated `git worktree`, and Mode 2 `ticket.sh handoff` epoch fencing.
4. Claim conflict (`exit 3` -> `claim_conflict`), transport error (`exit 4` -> `failed`), malformed `--json` claim/handoff/verify rejection (zero worktree or Pi side effects), mid-run `verify` fencing (`exit 5` -> `fenced`, worktree removed, foreign claim preserved without `release`), and failed Mode 2 `handoff` (in both `dispatchTicket` and `/owo-drive`) cleaning up worktree/branch/claim per `INV-4`.
5. `prompt` returning `{ success: false }` preserving `RPC_COMMAND_FAILED` and original error (not masked as `aborted`).
6. Graceful RPC `abort` (verifying `abort` command delivery and dead PID `ESRCH`) and bounded timeout escalation (`abort` -> `SIGTERM` verified via `sigterm_ignored` -> `SIGKILL`) verifying dead PID (`ESRCH`), removed worktree, pruned git worktree list, and released claim.
7. Continuous DAG slot refill proving a colliding ticket starts immediately after its collider ends while a slower unrelated ticket is still running (zero wave barrier), `runtime.activeSlots` integration, `onHandoff` error isolation without leaking siblings, and `AbortSignal` draining active workers.
8. `surveyGitHubTickets` against real `ownership.py` survey schema (`blocked: true`, `ready-for-human`, active vs. expired claim, open `blocked_by`, `skipIssues` deduplication, and fail-closed on failing `gh`).
9. Parallel 4-way Step-4 review fan-out writing `01-correctness.md` .. `04-blast-radius.md` concurrently with clean markdown headers, headless `extension_ui_response` cancellation, symlink containment check, depth-2 `--extension owo-guard.ts`-only argv/env invariants, and `ratchet-candidate:` extraction.
10. Depth-gated Pi Extension API registration (`depth 0/1/2` tools and commands), `owo_dispatch_ticket.execute` (compact summary omitting raw `rpc.messages`), `owo_review_fanout.execute`, `/owo-drive` validation and failed-handoff cleanup, `INV-2` recursion caps, and `session_shutdown` reaping an active child.
