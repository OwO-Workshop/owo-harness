# Programming guide

The patterns behind the Code rules in `rules/AGENTS.md`, which also explains Rule IDs.

**PROG-096 - Existing code sets the style (anti-contagion)**

This guide is written for greenfield projects. Examples are Rust; on another stack, use that language's nearest equivalent. In an existing codebase, match its clean style as a strong default, not a hard rule. Correctness and security outweigh style: Handle every error (RULE-025), Test first (RULE-030), TDD, Checks, Errors, money (PROG-057) and secrets (PROG-049, PROG-081, PROG-092). Match only active patterns; treat `#[deprecated]`, `shortcut:` / `ponytail:` workarounds, lint-suppressed code, and banned-pattern entries as anti-patterns. Fix touched anti-patterns in ticket reach, and log remaining findings with a one-line lint or grep rule (PROG-100).

## Structure and naming

**RULE-027 - Shared logic, one function**

Give each decision one owner. Shared logic lives in one function every caller uses. Find it by co-change and by asking what else would be wrong if the rule changed tomorrow: a condition, a choice list, and a fixture can hide one decision. The owner names valid requests, expected results, failure semantics, and queryable choices. A one-pass edit of one rule in several places is split-ownership debt. Equal values with different owners stay separate (PROG-051).

**RULE-028 - Plain functions**

Write plain functions a reader can follow, in place of macros, metaprogramming or hidden global state.

**RULE-029 - Long, plain names**

Use long, plain names: `pending_withdrawal_amount` over `pwa`. Standard short forms are fine: `rpc`, `id`, `url`, `db`, and `i`/`j`/`k`.

## TDD - test-driven development

**PROG-001 - Red, green, refactor**

Run by `tdd`. Agents finish red, green, and refactor under `RULE-011` without waiting for a human TDD pause, unless a human gate (`RULE-013`, `RULE-037`) applies.

**PROG-002 - Red for the right reason**

Red means the reason you expect. Watch the new test fail, and check it fails for that reason. A missing fixture or unavailable dependency is a false red. A filter that runs zero tests is a failed run, not a pass.

**PROG-003 - Regression test first**

A bug fix starts with a regression test. It fails on `main` and passes with the fix. For a layered bug, restore the start state and compare the interface with a direct service call. Minimize the repro without changing the reason: virtual clock and explicit event order for timing bugs; keep the nearest passing neighbor on both revisions. Retain the replay after prod heals.

**PROG-004 - Settle the design first**

Can't write the test yet? The design isn't settled. Settle it before any code. For async or interruptible work, settle the completion-status oracle and the interruption semantics first.

## Test tiers

A lower tier proves the parts; a higher one proves the whole and finds what the lower ones missed.

**PROG-005 - 1. Unit**

This tier proves one function or type keeps its contract, and runs every save. In memory, with a sim value at every seam (see Layout). Parsers, state machines, and critical-path modules (PROG-099) include property-based tests that assert their invariants across generated inputs and shrink any failure into a saved regression case. Commit-time races belong to PROG-105, not to a pure unit check alone.

**PROG-006 - 2. Integration**

This tier proves the real build works against the real systems around it, and runs every PR. Run the build you ship. It's also the drift check: send the calls of each saved sim case that crosses an adapter to the real system and assert the same answers. Where they disagree, the sim adapter has drifted - fix the sim. Read committed effects back on an independent path. After a wave, check the assembled system: two doubles can agree on an interface neither real component implements. Test local-only guarantees across offline -> reconnect and interrupted online runs.

**PROG-007 - 3. Sim**

This tier proves the whole system holds up on sim adapters, through faults and recorded or generated data. Saved cases run every PR, long runs before every release - a tagged version, not every ticket deploy. A sim adapter sits at every seam, driven through the entry points. One seed drives every random choice and the sim clock; every run prints it, and seed plus commit replays the run exactly. Each run injects faults from the seed, runs a calm phase with faults off, then asserts every invariant in each unit's `## Invariants` section (PROG-036). Parsers, state machines, and critical-path modules (PROG-099) run property-based generators over seeded action sequences and record every failing seed as a saved case. Declare each substitution (`substitutes X for Y -> establishes Z`). Sim-clock time proves order, never real-device latency. Count attempts separately from destination effects. Save the PROG-105 last-slot race.

**PROG-008 - 4. Agent fuzzing**

This tier, run by `agent-fuzzing`, proves the system survives someone trying to break it, and runs before every release (PROG-007). An agent with CLI or program access to everything tries to break it, unscripted, through the agent entry points and the seams, targeting the invariants in each unit's `## Invariants` section (PROG-036). A panic or broken invariant is a finding; a returned error isn't. Every real failure becomes a saved case in the lowest tier that reproduces it, so nothing gets found twice. As operator, drop the reply after a commit and give the agent only prod-visible state: an independent checker requires lookup by operation ID over a blind retry (PROG-107).

**PROG-104 - 5. Control Plane**

Keep tiers 1–4 for every system. Add Tier 5 only if the system uses the [control-plane pattern](https://owoworkshop.dev/control-design): operational requests go through one shared control interface to the owning services. A missing route is a parity gap.

- Tier 5 applies to a non-OwO system whose dashboard, CLI and agents use a shared control plane to operate services.
- A standalone CLI that processes a file locally without a control plane uses tiers 1–4.

For every new or changed product, feature or action, inventory each human entry point, including shortcuts and settings. Map each intent to its owner. Views render published state and send actions through that same interface.

Replay each gesture or other product entry point, CLI command and agent call from equivalent isolated fixtures. Compare results and errors, published state and effects at the owner. Count one effect per successful mutation, none for reads or rejected calls, and no duplicate mutation on timed-out calls or retries. Check late effects after a deadline. Prove the comparison fails on a divergent observation.

Verify discovery against the current service catalog and compare saved configuration with the revision the owner applied. If the control plane is unavailable, clients report the outage, mark cached state stale, and stop new calls without a bypass.

For OwO v2, follow the [OwO Spec in Core](https://github.com/OwO-Workshop/owo-core/tree/main/spec/control-parity). Exercise the human entry point, the `owo` CLI and `owo mcp` against the same owning service through `owod`.

Mark a runtime case **verified** only for the tested revision and conditions. Source or manifest evidence stays **declared-only**. Record absent routes and bypasses as **missing**, unavailable tests as **blocked** with the prerequisite, and a **non-action** with the reason no product intent exists.

Use explicit target-state commands, not toggles. Verify identity and state on arrival; if already there, return `already_in_target_state`. Persist `idempotency_key` before send, bound to `(caller, target, operation, inputs)`: outcome read by ID shows effect==1; altered inputs fail closed; a fresh key succeeds; policy before replay; idempotency before single-use approvals. Bind approvals to `(inputs, target, revision)` and disclose cancelable vs persistent effects. Auth every request, including outcome reads. Reject unsupported `required_features`. Report `saved` vs `applied` vs `unknown`. Keep bulk transfer off the control plane.

### Agent entry points

**PROG-010 - Ship agent entry points**

Every system has agent entry points: a CLI or API that reads state, triggers actions, injects faults and reports health for every part. A door that must not ship in prod is left out at build time, like sim adapters (PROG-045). A part with no entry point is a part no agent can test. Prefer read-only views before mutating controls. Admit a control only when an agent can identify the target, establish authority, execute, and verify the effect via that interface alone.

**PROG-012 - Output is machine-readable**

Entry points and sim runs put out JSON; on failure, a typed error and a nonzero exit code. The error payload carries `code`, `summary` (<=120 chars), `cause`, `remediation_hint`, and `retryable`, plus recovery anchors `existing_operation_id`, `current_revision`, and `retry_after_ms` when they apply. Bound list responses with `truncated` and a cursor.

**PROG-107 - Cross-boundary recovery and unresolved hold**

Persist a unique operation ID before any external call (PROG-104). After a timeout, query the destination by that pre-send key before retrying. If a single effect or non-execution is unproven, hold the retry, mark the operation `unresolved`, pause dependent work, and emit `(request_key, last_confirmed_observation)`. On upgrade, stop new work, drain in-flight ops, and reject unsupported required fields. After disconnect and reconnect, a single-writer fence rejects the former owner. Rehearse restore-replay in isolation with external delivery disabled.

**PROG-013 - Read-only health**

Health is read-only. The check runs outside the process and reads stored state, never live memory or the dependency it reports on. It answers `ok`, `disabled`, or a named failure state.

**PROG-098 - A loop agent routes in code**

When an agent runs a multi-step job unattended, code picks each step. One `next` entry point (PROG-010) reads the contract - goal, done checks, caps, approvers - and the state file, writes nothing, and prints one action as JSON (PROG-012): a step's command, `wait`, `done`, or `stop` with a reason. Only step commands write state, and each re-checks that it's due before its first write (PROG-064). The session runs only the step `next` names. A human gate passes on a tracker record tied to an approver: a comment author or label-event actor. Caps on steps, wall time, identical actions, and retries end the run with `stop`.

### Every test

**PROG-015 - A fresh fixture per test**

Each test then runs alone, in any order.

**PROG-016 - Test through the public API**

Build requests and read state with the functions callers use, so the public API gets tested for free.

**PROG-019 - Assert exact error and state**

A failure test asserts the exact error and the unchanged state. `is_err()` passes on the wrong failure too. A success test asserts every field the action should have set. Keep the harness error typed so the error variant survives to the assert:

```rust
let cancel_result = cancel_order(&mut fixture, order_id);
assert_eq!(cancel_result.err(), Some(OrderError::AlreadyShipped));
assert_eq!(stock_on_hand(&fixture, item_id)?, stock_before_cancel);
```

Calibrate the checker with a planted fault, such as a hidden duplicate effect and unchanged UI, and keep that counterexample. Attribute `caller` requested, `service` accepted, or `destination` persisted. Pair pre-accept and post-commit silent-failure tests. Review oracle edits independently of the implementation.

**PROG-020 - Boundaries on both sides**

Test the boundary on both sides, including the nearest contrasting pair (authorized vs denied caller). A refund on the last day of the window passes; one day later fails.

## Stack

**PROG-023 - Rust by default**

Rust for anything that ships as a service, a library or a binary people run. All compiled code is Rust - one toolchain, one dependency tree to audit. A second language is allowed only for a platform-required native UI or SDK.

**PROG-095 - Hand-written assembly**

Write assembly only when measured end-to-end latency needs it, and only for shipped architectures that need it: `core::arch::asm!`, `global_asm!`, or a target assembly file. Gate with `#[cfg(target_arch = "...")]` and `#[cfg(target_feature = "...")]` or a Cargo feature. Every other build falls back to plain Rust. A unit test (PROG-005) runs both on the same inputs, including empty, short, unaligned, and full buffers, and asserts they agree. CI runs that test on every assembly target. Each `unsafe` block carries `// SAFETY:` and RULE-025. Compare platform and compiler routines with the same inputs, data movement, and tolerances. Retire assembly if a later compiler closes the gap.

**PROG-024 - Bash and Python**

Scripts are Bash or Python. Bash glues commands. Python takes over once the logic outgrows bash, standard library only. A greenfield CLI people run stays a Python script while it's stdlib-only, and becomes Rust (PROG-023) once it needs a package or ships to other people.

**PROG-025 - Plain HTML, CSS and JS**

Websites are plain HTML, CSS and JS, with no framework. By default there is no server - the page opens as a file in the browser. Add a server only when the site needs one, and write it in Rust.

## Dependencies - as few as possible

**PROG-026 - Few packages**

Every package is someone else's code on our machines, and an attack rides in on an ordinary update. So take as few as possible, in any language. A service should need a handful - std and our own code do the rest. Agent write cost is cheap; weigh explain, test, operate, upgrade, and remove.

**PROG-027 - Hand-roll small things**

Hand-roll when a few lines do the job. The team that removes a dependency takes on maintaining the replacement.

**PROG-028 - When hand-rolling is riskier**

Take the package when hand-rolling is riskier - authentication, crypto, TLS, parsing untrusted input - and it's well audited.

**PROG-029 - When in doubt, ask**

A new dependency is a supply-chain call worth stopping a ticket for. Inspect source, maintainers, install scripts, permissions, and transitive deps. Record why, upgrade owner, and replacement interface. Keep third-party types out of caller signatures. Keep workarounds dependency-local and expiring.

**PROG-030 - Exact version pins**

Pin every dependency to an exact version: `"=1.0.100"` in Cargo, `"1.98.4"` in `package.json`, `==2.32.3` for pip. An update is then a reviewed diff. Pin CI tools and the toolchain too. Pin CI actions to 40-char immutable SHAs. Make upgrades routine, and keep a running-build record that can name every build that consumed a compromised release.

**PROG-034 - One manager, one lockfile**

One package manager and one committed lockfile per project.

## Layout - seams

**PROG-038 - What a seam is**

A seam is anywhere the code reaches something it doesn't control: the network, storage, time, randomness, hardware devices, another unit. The code reaches it through an argument or a trait.

**PROG-035 - Design the seams**

We design the system: its units, the seams between them, an adapter for every outside system, and the invariants the sim checks. An agent writes the code behind them. Any unit can be swapped out without breaking the rest, and **a design is done when every seam has a sim.** Before a refactor, sketch a two-change: rule changes with callers fixed, then a new caller uses the existing rule. Scattered edits mean a leaky boundary. Stay in-process unless independent deploy, fault isolation, separate privilege, or multi-client scaling requires a split; name disconnect and in-flight recovery.

**PROG-036 - One unit, one job**

A unit - a crate, package or module - has one job. A few thousand lines at most, in one folder holding everything only it uses: code, tests and a README naming its seams and its `## Invariants` section. `## Invariants` in the unit README is the single source of truth that PROG-007 sims and `agent-fuzzing` (PROG-008) assert; every invariant states a checkable predicate and points to the test or sim check that enforces it. Adding a unit writes one folder; removing one deletes it. Stop dividing when callers would repeat the same multi-step sequence; expose one owning operation instead.

**PROG-106 - Seed, refactor, replace, or reseed**

Seed greenfield work as one vertical path a person can use. Refactor when the contract fits. Replace when another implementation is easier to maintain. Reseed when the design blocks the next change or hides inspect/operate. Rehearse in isolation: shared fixture on old and new, plus a check per intended difference. Live comparison: only one version writes real effects. Disposable return-trip: write A v1, upgrade, read A and write B v2, rollback, read and update A and B on v1. Backup restore is not proof. A write the old version cannot represent needs human authorization and in-place repair. Prune a workaround only after isolated with-vs-without replay. Before deleting a dormant control, scan jobs, older clients, and runbooks.

`templates/repo/`: `check-unit-graph.py`, `eslint-boundaries.mjs`, `critical_path_isolation_test.rs`, `clippy.toml`, `check-pins-and-lockfiles.py`, `comment-ratchet.sh`.

**PROG-037 - Dependencies point one way**

A unit depends on the shared core only - no siblings, no cycles. Units talk across a seam (an API, a table), so pulling one out breaks no build. Enforce this in CI with the unit-graph starters above; they go red on any sibling-unit import or cycle (ratchet per PROG-100).

**PROG-101 - Name directories by boundary**

Make each unit's seam readable from its file path by naming directories as *boundary folders* (`PROG-036`).
- **Greenfield:** Name each *boundary folder* by purity (`core/` pure vs `adapters/` I/O, `RULE-024`), trust zone (`zone-a/` vs `zone-b/`), or runtime (`main/` vs `renderer/`), and enforce cross-folder boundaries in CI (`PROG-037`) with the starters above.
- **Existing repos:** Preserve established directory trees (`RULE-048`/`PROG-096`), enforce boundaries over existing folder pairs in CI, and rename or split into a *boundary folder* only in a dedicated refactor ticket when boundary leaks recur (`PROG-100`).

`PROG-099` is the strictest specialization of a *boundary folder*.

**PROG-099 - The critical path is one module in its crate**

The critical path is code that must never break: anything that moves money, handles sensitive data (keys, credentials, personal data), grants access, mutates stored data, or enforces a hard limit - the checks and the math that decide what happens before an effect leaves the system. Each crate or package that has one keeps it as one module inside that crate, of pure functions behind one entry point with signature `(state, request, clock) -> (proposed_state, actions)`. It stays in the crate whose job it serves - never pull it out into a crate or package of its own. The rest of the crate does the I/O, reads the clock and logs (RULE-024). A test in the crate holds the module there: it fails when the module imports anything outside a short allowlist, or calls I/O, the clock or logging. Isolation without that test erodes. Commit-time races still need PROG-105. In existing code, the move to one module is its own ticket; until then, log it as a finding (PROG-096).

**PROG-102 - Confine raw footgun APIs to one confined wrapper**

Raw APIs whose safe use depends on caller discipline (system clocks, raw HTTP/DB clients, unchecked arithmetic `PROG-072`, panicking unwraps `RULE-025`, raw SQL/shell builders, low-level concurrency primitives) live behind one wrapper that encodes the safe default. Product code calls only that wrapper. CI fails with `"Use <wrapper> instead (<why>)."` using the starters above, or a scoped CI grep on other stacks. Only that module holds `// PROG-102: sole confined wrapper`. Recurring bypasses escalate under `PROG-100`. A new dependency still stops for `PROG-029`. Existing repos follow `PROG-096`.

**PROG-103 - Opt-in formal check on critical paths**

Use a formal check only on a `PROG-099` module that lists `## Invariants` (`PROG-036`). Other modules stop at Tier 1/3 PBT and sims. Triggers: money or overflow bounds (`PROG-057`, `PROG-072`); hard-limit or auth gates (`PROG-064`, `PROG-099`); concurrent retry or idempotency schedules. Rust defaults: `#[cfg(kani)]` bounded checks, or pinned dev-only `stateright`. Keep harnesses out of shipped builds (`PROG-045`); pin tools (`PROG-030`); run them off the unit-test path. Record a Proof Artifact (`RULE-042`) with the command, pinned tool and bound, and pass output mapped to each invariant.

**PROG-039 - Sim ships with its seam**

The sim lands in the same PR as its seam. Take the smallest seam that works: a value (`now_ms: u64`), then a closure, then a trait. A value's sim is just the value a test passes in.

### Adapters

**PROG-042 - Real and sim adapters**

An **adapter** is the seam to one outside system - an RPC node, a database, a third-party API - with exactly two implementations: real and sim.

**PROG-043 - Seam at the transport**

Put the seam at the transport, and fake the server behind it, not the client. The real client then runs in every sim, with its paging, retries, signing and rate limits - that's where the bugs live. The sim fails on any destination it wasn't given, so it can't reach the network.

**PROG-045 - Pick sim at build time**

Real or sim is picked at build time, never by a runtime flag - a flag would ship the fakes, where one stray variable turns them on in prod. Each unit takes its adapters as constructor arguments. CI fails if sim code is in the shipped build.

**PROG-049 - A guard scrubs every recording**

Scrub any recording of a real system before it's committed: keys, tokens and personal data masked. A check fails the run if any are left. `[REDACTED]` operator audit logs (`PROG-081`) differ from format-preserving pseudonymized Tier 3 fixtures that keep schema validity and input digests.

## Constants, types and state

**PROG-051 - Names, never literals**

Code uses a named constant, never the literal: `MAX_PAGE_SIZE`, not `500`. Each constant is defined once, with a docstring saying what it is and why it's that number. Equal limits with distinct change owners stay separate constants (RULE-027).

**PROG-055 - Options, not magic values**

Absence is `None` and failure is `Err` - every reader has to remember a magic `0`, `-1`, `u64::MAX` or `""`, and one won't. Optional config is an `Option` too, defaulting to a named constant.

**PROG-057 - Money is never a float**

Money, and anything compared for equality, is an integer in its smallest unit - cents, not dollars - with the scale a named constant. Floats are for statistics and display.

## Checks

**PROG-064 - Checks before effects**

Every check in a handler or command passes before its first write, send or delete, so a failed check leaves nothing half-done.

**PROG-105 - Commit-time concurrency**

PROG-064 checks can still race: two callers can each see the last slot and together exceed the limit. The committing service enforces the invariant in one transaction, or accepts the write only at the examined revision; otherwise it re-evaluates. In isolation, start two authorized callers together for the last slot, including both-read-before-either-commit. Exactly one gets the slot, and both callers receive an accurate reply.

**PROG-065 - Re-derive caller input**

Re-derive everything the caller hands you. Recompute an ID, owner, price or total from what you trust, and compare.

## Errors

How to meet Handle every error (RULE-025):

**PROG-068 - Asserts guard invariants**

An invariant is a state only a bug in our own code can reach. It gets an assert - at compile time where the language allows. A runtime assert stays on in release builds unless it sits on a hot path. Outside input gets an error.

**PROG-069 - Typed domain errors**

An error a caller branches on is a variant of a small enum, so callers and tests match the variant, never the message text. Everything else uses the language's built-in errors. Where the error leaves the process as a number, give each variant an explicit number, so codes stay stable when variants move. JSON errors leaving the process follow PROG-012.

**PROG-072 - Checked arithmetic returns an error**

With fixed-width integers, use `checked_add(quantity).ok_or(OrderError::ArithmeticOverflow)?`. Use `saturating_*` only where clamping is the behavior you want, with a comment saying so.

**PROG-074 - "Not found" isn't "failed"**

"Not found" and "failed" are different results. A missing cart is an empty cart; a database timeout is an error.

**PROG-075 - Config is checked first**

A program checks all configuration first: every required value present, parsed, and valid, before any connection or work. A bad or missing value stops it with the key and the fault. A required value has no fallback: `DATABASE_URL || LOCAL_DATABASE_URL` writes to the wrong database.

## Logging and observability

Every program logs the same way, so one query reads them all.

**PROG-076 - One shared logging setup**

Each system has one shared logging setup, and every binary calls it first. It writes one JSON object per line. A service logs to stdout. A CLI or sim run logs to stderr, so stdout holds only its result (PROG-012). Propagate `operation_id` and canonical events `accepted`, `started`, and `completed`, with component version and error category.

**PROG-077 - Every long-running service heartbeats**

The service heartbeats from the shared logging setup, and a no-data alert outside the service fires when the heartbeat stops - a dead process can't report its own death. A heartbeat says alive, not delivering, so lag and error count get watched too. Measure request-to-usable latency, count failed and unfinished ops, and pair alerts with confirmation-source liveness.

**PROG-081 - The logger itself redacts secrets**

The shared setup installs the redaction, so no call site can skip it. A field whose name is on the secret list (`key`, `token`, `password`, `authorization`) logs as `[redacted]`. Redact private user content and PII the same way. Bound telemetry retention and cost. A test logs each name and fails if the value shows. Verify secret rotation and revocation on both sides: the replacement works, and the retired credential has lost access.

## Comments and docstrings

Which comments stay, and what every docstring states, live in `skills/cleanup-comments/SKILL.md` - the Keep list in step 1, and step 3. It's copied into other repos, so it holds them in full. `guides/voice.md` owns comment shape and tone.

## Tooling and CI

**PROG-084 - One CI script**

One CI script, run locally and in CI. It runs the formatter, the linter with warnings as errors, and the tests, over every part of the repo. Local mode fixes, CI mode checks. Green locally means green in CI.
It also runs the unit-graph dependency check (PROG-037) so sibling-unit imports and cycles fail CI.

**PROG-100 - Ratchet corrections into code**

When an agent mistake recurs, ratchet the fix into code in strict order, stopping at the highest rung that eliminates the failure class:

1. **Type or boundary:** make the invalid state unrepresentable through an API signature, type, or directory/module boundary. Example: `Proposed` and `Approved` are different types, so a proposal cannot enter an operation that requires approval.
2. **Deterministic check:** add a lint, hook, or static test that fails CI with a positive remediation message naming the safe abstraction to use instead.
3. **Behavioral test:** add a regression test (PROG-003) or property-based test (PROG-005, PROG-007) that fails on the mistake and passes on the fix.
4. **Prose:** document the rule only for irreducible judgment that code, lints, and tests cannot express, and state a checkable criterion.

A ratchet lands only when the chosen rung catches the mistake automatically on a clean run (or, for rung 4, names why rungs 1-3 cannot catch it). Verify a new check by planting the fault it claims to catch.

## Websites

**PROG-092 - Secrets stay server-side**

Private endpoints and keys stay on the server. The page asks our server for reads and writes; only public endpoints reach the browser.

### UI feature map

Every UI repo maintains `docs/feature-map.md`: one table mapping each surface or route to its owning unit, entry file, state/data seam, and verification check. Update it in the same PR when a surface is added, moved, or removed.
