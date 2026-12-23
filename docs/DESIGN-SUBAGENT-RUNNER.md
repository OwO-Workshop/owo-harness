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
  │                               ──▶ spawn `pi --mode rpc --no-session --thinking <lvl> --extension owo-guard.ts`
  │                                      env: OWO_PI_SUBAGENT=1, OWO_PI_SUBAGENT_DEPTH=1
  │                               ──▶ ticket.sh verify -> optional Mode 2 `ticket.sh handoff`
  │
  ├── Tool: owo_review_fanout     ──▶ Promise.all across 4 isolated `pi --mode rpc --no-session` children
  │                                      01-correctness.md
  │                                      02-spec-standards.md
  │                                      03-smallest-fix.md
  │                                      04-blast-radius.md
  │                                   (atomic write to <scratchpad>/<NN-slug>/reviews/)
  │
  ├── Command: /owo-drive         ──▶ ticket.sh survey -> continuous Promise.race DAG refill loop
  │                                   (serialized Mode 2 handoff chain; zero wave barrier)
  │
  └── Hook: session_shutdown      ──▶ abort + bounded escalation across every active child
```

### Pure Core vs. I/O Seams

- **Pure scheduling & framing core:** `mapTierToThinking`, `normalizeOwnedFile`, `hasFileCollision`, `selectDispatchableTickets`, `parseOwnedFilesFromIssueBody`, `extractRatchetCandidates`, `parseDriveCommandArgs`, and `LfJsonlDecoder`.
- **Transport & process seams (`SubagentRuntime`):** `piBin`, `ticketScriptPath`, `guardExtensionPath`, `currentDepth`, `activeSlots`, and `ActiveProcessRegistry`. Tests inject deterministic fake `pi` and `ticket.sh` executables against real local `git` repositories without requiring a live `pi` binary or network access.

---

## 3. Strict `0x0A` LF JSONL RPC Protocol

Pi's `--mode rpc` communicates over `stdin`/`stdout` using strict newline-delimited JSON terminated by byte `0x0A` (`LF`):

- **Why `node:readline` is forbidden:** `readline` treats Unicode line/paragraph separators (`U+2028` and `U+2029`) as line delimiters even though they are valid unescaped characters inside JSON strings. Splitting on them corrupts JSON frames.
- **`LfJsonlDecoder`:** Scans raw `Buffer` chunks strictly for byte `0x0A`, strips a single optional preceding `0x0D` (`CR`), enforces a `4 MiB` per-frame byte cap, and decodes UTF-8 per complete frame.
- **Lifecycle handling:**
  - Outbound `prompt` and `abort` commands are serialized as single-line UTF-8 JSON + `0x0A`.
  - `extension_ui_request` events from headless workers receive an immediate `{"type":"extension_ui_response","id":...,"cancelled":true}` reply so subagents never deadlock waiting for a TUI.
  - Completion listens for `agent_settled` and supports `agent_end` with a bounded settle grace (`50 ms` default, cancelled if `agent_start` / `turn_start` / `auto_retry_start` / `auto_compaction_start` arrives) so both retry/compaction-aware Pi builds and simple RPC servers settle deterministically.
  - Malformed JSONL lines or failed `prompt` responses fail closed (`RULE-025`).

---

## 4. Security, Isolation & Teardown Invariants

| ID | Invariant | Enforcement |
|---|---|---|
| **INV-1** | **Mandatory `owo-guard.ts` + `OWO_PI_SUBAGENT=1`** | Before spawning any child, `verifyGuardExtension()` asserts `owo-guard.ts` exists as a regular non-symlink file (`lstatSync`). Every child is spawned with explicit `--extension <owo-guard.ts>` and forced `OWO_PI_SUBAGENT=1` (applied after `extraEnv` so callers cannot strip it). `owo-guard.ts` strips driver-only `## Workflow` rules and skips `session-checks.sh` while keeping fail-closed `RULE-036`/`039`/`033`/`035` tool guards active. |
| **INV-2** | **Recursion & Nesting Cap** | `OWO_PI_SUBAGENT_DEPTH` caps nesting at `2` (`driver=0 -> ticket worker=1 -> review worker=2`). `owo_dispatch_ticket` and `/owo-drive` refuse to run when `depth >= 1`; `owo_review_fanout` runs from driver or ticket worker and refuses at `depth >= 2`. |
| **INV-3** | **Exact File-Set Collision Gating (`RULE-053`)** | Paths are normalized repo-relative POSIX paths (rejecting `..` escapes and out-of-repo absolutes). Collisions check exact matches and directory-prefix overlaps case-insensitively (`a === b`, `a` under `b/`, `b` under `a/`). On collision, the lower issue number wins; an empty `owned_files` list acts as an exclusive wildcard (`*`). Slots are reserved synchronously before async I/O so concurrent calls cannot race. |
| **INV-4** | **Git Worktree Isolation (`RULE-034`)** | Every ticket worker gets a dedicated worktree outside the tracked repo root on `<handle>/<NN-slug>`. Failed, aborted, timed-out, or fenced dispatches force-remove the worktree, run `git worktree prune`, and delete the unpushed local branch (zero orphan worktrees). |
| **INV-5** | **Lease Fencing (`ticket.sh`)** | `ticket.sh claim` runs before worktree creation or Pi spawn; exit `3` (`CLAIM_CONFLICT`) or `5` (`CLAIM_FENCED`) aborts immediately with zero side effects (`PROG-064`). After worker completion, `ticket.sh verify` checks the worker was not fenced mid-run; Mode 2 handoff calls `ticket.sh handoff` to increment `lease_epoch` and fence the worker. Failed dispatches release their worker claim via `ticket.sh release`. |
| **INV-6** | **Bounded Abort & Process-Group Teardown** | Every child spawns in its own process group (`detached: true`). On `AbortSignal`, wall-clock timeout, or parent `session_shutdown`, the runner sends `{"type":"abort"}\n`, waits `abortGraceMs` (default `5 s`), escalates to `SIGTERM` on `-pid` (guarded by `pid > 0`), waits `termGraceMs` (default `2 s`), and escalates to `SIGKILL` on `-pid`. Promises resolve only after the child `close` event fires (zero leaked child processes). |
| **INV-7** | **Contained Atomic Review Outputs** | Step-4 reviews write atomically (temp file + `rename`) strictly inside `<scratchpad>/<NN-slug>/reviews/` (verifying path containment and non-symlink directory). |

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

`scripts/test-plugin.sh` (section `4d`) exercises static invariants (zero npm deps, no `node:readline`, no empty `catch`, portable `SKILL.md` check) and live Node behavioral tests using deterministic fake `pi` and `ticket.sh` executables against real local `git` repositories:

1. Tier thinking-effort mapping, owned-file normalization, exact + directory-prefix collision gating, lower-issue precedence, empty-list exclusivity, and `## Owned Files` parsing.
2. Strict `0x0A` LF JSONL chunk decoding with embedded `U+2028` / `U+2029` split across multi-byte boundaries.
3. Forced `OWO_PI_SUBAGENT=1` + verified `--extension owo-guard.ts` propagation, fail-closed rejection of symlinked `owo-guard.ts`, isolated `git worktree`, and Mode 2 `ticket.sh handoff` epoch fencing.
4. Claim conflict (`exit 3`) preventing worktree creation and Pi spawn.
5. Graceful RPC `abort` and bounded timeout escalation (`abort` -> `SIGTERM` -> `SIGKILL` against a child ignoring `SIGTERM`) verifying dead PID (`ESRCH`), removed worktree, pruned git worktree list, and released claim.
6. Continuous DAG slot refill proving a colliding ticket starts immediately after its collider ends while a slower unrelated ticket is still running (zero wave barrier).
7. Parallel 4-way Step-4 review fan-out writing `01-correctness.md` .. `04-blast-radius.md` concurrently and extracting `ratchet-candidate:` lines.
8. Pi Extension API registration (`owo_dispatch_ticket`, `owo_review_fanout`, `/owo-drive`, `session_shutdown`).
