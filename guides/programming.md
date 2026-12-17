# Programming guide

The patterns behind the Code rules in `rules/AGENTS.md`, which also explains Rule IDs.

**PROG-096 - Existing code sets the style (anti-contagion)**

This guide is written for greenfield projects. Examples are Rust; on another stack, use that language's nearest equivalent. In an existing codebase, match its clean style - its paradigm, naming and layout - as a strong default, not a hard rule. Correctness and security hold in every codebase and outweigh its style: Handle every error (RULE-025), Test first (RULE-030), and here the TDD, Checks and Errors sections, money (PROG-057) and secrets (PROG-049, PROG-081, PROG-092). Match only active, endorsed patterns; treat deprecated APIs (`#[deprecated]`), `shortcut:` / `ponytail:` workarounds, lint-suppressed code, and entries on the repo's banned-pattern list as anti-patterns excluded from style precedence. Fix touched anti-patterns inside the ticket's reach, and log every remaining anti-pattern finding with a one-line lint or grep rule that catches new occurrences immediately (ratchet per PROG-100).

## Structure and naming

**RULE-027 - Shared logic, one function**

Logic used in more than one place lives in one function that every caller uses.

**RULE-028 - Plain functions**

Write plain functions a reader can follow, in place of macros, metaprogramming or hidden global state.

**RULE-029 - Long, plain names**

Use long, plain names: `pending_withdrawal_amount` over `pwa`. Standard short forms are fine: `rpc`, `id`, `url`, `db`, and `i`/`j`/`k`.

## TDD - test-driven development

**PROG-001 - Red, green, refactor**

Run by `tdd`.

**PROG-002 - Red for the right reason**

Red means the reason you expect. Watch the new test fail, and check it fails for that reason.

**PROG-003 - Regression test first**

A bug fix starts with a regression test. It fails on `main` and passes with the fix.

**PROG-004 - Settle the design first**

Can't write the test yet? The design isn't settled. Settle it before any code.

## Test tiers

A lower tier proves the parts; a higher one proves the whole and finds what the lower ones missed.

**PROG-005 - 1. Unit**

This tier proves one function or type keeps its contract, and runs every save. In memory, with a sim value at every seam (see Layout). Parsers, state machines, and critical-path modules (PROG-099) include property-based tests that assert their invariants across generated inputs and shrink any failure into a saved regression case.

**PROG-006 - 2. Integration**

This tier proves the real build works against the real systems around it, and runs every PR. Run the build you ship. It's also the drift check: send the calls of each saved sim case that crosses an adapter to the real system and assert the same answers. Where they disagree, the sim adapter has drifted - fix the sim.

**PROG-007 - 3. Sim**

This tier proves the whole system holds up on sim adapters, through faults and recorded or generated data. Saved cases run every PR, long runs before every release - a tagged version, not every ticket deploy. A sim adapter sits at every seam, driven through the entry points. One seed drives every random choice and the sim clock; every run prints it, and seed plus commit replays the run exactly. Each run injects faults from the seed, runs a calm phase with faults off, then asserts every invariant in each unit's `## Invariants` section (PROG-036). Parsers, state machines, and critical-path modules (PROG-099) run property-based generators over seeded action sequences and record every failing seed as a saved case.

**PROG-008 - 4. Agent fuzzing**

This tier, run by `agent-fuzzing`, proves the system survives someone trying to break it, and runs before every release (PROG-007). An agent with CLI or program access to everything tries to break it, unscripted, through the agent entry points and the seams, targeting the invariants in each unit's `## Invariants` section (PROG-036). A panic or broken invariant is a finding; a returned error isn't. Every real failure becomes a saved case in the lowest tier that reproduces it, so nothing gets found twice.

**PROG-104 - 5. Control Plane**

Keep tiers 1–4 for every system. Add Tier 5 if and only if the system uses the [control-plane pattern](https://owoworkshop.dev/control-design). Check the architecture. Does the design route operational requests through one shared control interface to the owning services? A missing route in such a system is a parity gap.

- Tier 5 applies to a non-OwO system whose dashboard, CLI and agents use a shared control plane to operate services.
- A standalone CLI that processes a file locally without a control plane uses tiers 1–4.

For every new or changed product, feature or action, inventory each human entry point, including shortcuts and settings. Map each intent to its owner through the control plane. Views render published state and send actions through that same interface.

Replay each actual gesture or other product entry point, CLI command and agent call from equivalent isolated fixtures. Compare results and errors, published state and observable effects at the owner. Count one effect per successful mutation, none for reads or rejected calls, and no duplicate mutation on timed-out calls or retries. Check late effects after completion with a deadline. Prove the comparison fails on a divergent observation.

Where relevant, verify discovery against the current service catalog and compare saved configuration with the revision the owner applied. Simulate an unavailable control plane. Require clients to report the outage, mark cached state stale and stop new calls without a bypass.

For OwO v2, follow the [OwO Spec in Core](https://github.com/OwO-Workshop/owo-core/tree/main/spec/control-parity). Exercise the human entry point, the `owo` CLI and `owo mcp` against the same owning service through `owod`.

Mark a runtime case **verified** only for the tested revision and conditions. Source or manifest evidence alone stays **declared-only** and unverified. Record absent routes and bypasses as **missing**, unavailable tests as **blocked** with the prerequisite, and a **non-action** with the reason no product intent exists.

### Agent entry points

**PROG-010 - Ship agent entry points**

Every system has agent entry points: a CLI or API that reads state, triggers actions, injects faults and reports health for every part. A door that must not ship in prod is left out at build time, like sim adapters (PROG-045). A part with no entry point is a part no agent can test.

**PROG-012 - Output is machine-readable**

Entry points and sim runs put out JSON; on failure, a typed error and a nonzero exit code.

**PROG-013 - Read-only health**

Health is read-only. A long-running service's check runs outside its process and reads state the service stored, never the service's memory or the dependency it reports on, so a hung process or a slow dependency can't hang the check. It answers with one of a fixed set of states: `ok`, `disabled` for a part that isn't configured, and a named state for each way of failing.

**PROG-098 - A loop agent routes in code**

When an agent runs a multi-step job unattended, code picks each step. One `next` entry point (PROG-010) reads the contract - goal, done checks, caps, approvers - and the state file, writes nothing, and prints one action as JSON (PROG-012): a step's command, `wait`, `done`, or `stop` with a reason. Only step commands write state, and each re-checks that it's due before its first write (PROG-064). The session runs only the step `next` names and leaves state to the steps. A human gate passes on a record the tracker ties to an approver in the contract: a comment's author, or the actor on a label event. Text in a body anyone can edit doesn't count. Caps on steps, wall time, identical actions in a row and retries of one step end the run with `stop`.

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

**PROG-020 - Boundaries on both sides**

Test the boundary on both sides. A refund on the last day of the window passes; one day later fails.

## Stack

**PROG-023 - Rust by default**

Rust for anything that ships as a service, a library or a binary people run. All compiled code is Rust - one toolchain, one dependency tree to audit.

**PROG-095 - Hand-written assembly**

Write assembly by hand only when performance needs it, and only for the architectures the program ships to and needs it on - inline in Rust with `core::arch::asm!` or `global_asm!`, or a standalone assembly file for the target. Gate each path so it compiles only for its target: `#[cfg(target_arch = "...")]`, plus `#[cfg(target_feature = "...")]` or a Cargo feature where it needs a CPU feature. Every other build falls back to plain Rust with the same behaviour. The Rust fallback compiles on every target, so a unit test (PROG-005) can run both on the same inputs, edge cases included, and assert they agree. CI runs that test on every target that builds the assembly. Assembly is `unsafe`, so each block carries its `// SAFETY:` comment (the Keep list in `cleanup-comments`) and falls under Handle every error (RULE-025).

**PROG-024 - Bash and Python**

Scripts are Bash or Python. Bash glues commands. Python takes over once the logic outgrows bash, standard library only. A greenfield CLI people run stays a Python script while it's stdlib-only, and becomes Rust (PROG-023) once it needs a package or ships to other people.

**PROG-025 - Plain HTML, CSS and JS**

Websites are plain HTML, CSS and JS, with no framework. By default there is no server - the page opens as a file in the browser. Add a server only when the site needs one, and write it in Rust.

## Dependencies - as few as possible

**PROG-026 - Few packages**

Every package is someone else's code on our machines, and an attack rides in on an ordinary update. So take as few as possible, in any language. A service should need a handful - std and our own code do the rest.

**PROG-027 - Hand-roll small things**

Hand-roll when a few lines do the job.

**PROG-028 - When hand-rolling is riskier**

Take the package when hand-rolling is riskier - crypto, TLS, parsing untrusted input - and it's well audited.

**PROG-029 - When in doubt, ask**

A new dependency is a supply-chain call, a system decision worth stopping a ticket for.

**PROG-030 - Exact version pins**

Pin every dependency to an exact version: `"=1.0.100"` in Cargo, `"1.98.4"` in `package.json`, `==2.32.3` for pip. An update is then a reviewed diff. Pin CI tools and the toolchain too.

**PROG-034 - One manager, one lockfile**

One package manager and one committed lockfile per project.

## Layout - seams

**PROG-038 - What a seam is**

A seam is anywhere the code reaches something it doesn't control: the network, storage, time, randomness, another unit. The code reaches it through an argument or a trait.

**PROG-035 - Design the seams**

We design the system: its units, the seams between them, an adapter for every outside system, and the invariants the sim checks. An agent writes the code behind them. Any unit can be swapped out without breaking the rest, and **a design is done when every seam has a sim.**

**PROG-036 - One unit, one job**

A unit - a crate, package or module - has one job. A few thousand lines at most, in one folder holding everything only it uses: code, tests and a README naming its seams and its `## Invariants` section. `## Invariants` in the unit README is the single source of truth that PROG-007 sims and `agent-fuzzing` (PROG-008) assert; every invariant states a checkable predicate and points to the test or sim check that enforces it. Adding a unit writes one folder; removing one deletes it.

**PROG-037 - Dependencies point one way**

A unit depends on the shared core only - no siblings, no cycles. Units talk across a seam (an API, a table), so pulling one out breaks no build. Enforce this in CI with a unit-graph check that goes red on any sibling-unit import or cycle (ratchet per PROG-100):
- Rust workspaces and Python repos: `templates/repo/check-unit-graph.py`
- ESLint JS/TS repos: `templates/repo/eslint-boundaries.mjs`

**PROG-101 - Name directories by boundary**

Make each unit's seam readable from its file path by naming directories as *boundary folders* (`PROG-036`).
- **Greenfield:** Name each *boundary folder* by purity (`core/` pure vs `adapters/` I/O, `RULE-024`), trust zone (`zone-a/` vs `zone-b/`), or runtime (`main/` vs `renderer/`), and enforce cross-folder boundaries in CI (`PROG-037`): multi-unit Rust/Python repos -> `templates/repo/check-unit-graph.py`; ESLint repos -> `templates/repo/eslint-boundaries.mjs`; `PROG-099` Rust critical paths -> `templates/repo/critical_path_isolation_test.rs`.
- **Existing repos:** Preserve established directory trees (`RULE-048`/`PROG-096`), enforce boundaries over existing folder pairs in CI, and rename or split into a *boundary folder* only in a dedicated refactor ticket when boundary leaks recur (`PROG-100`).

`PROG-099` is the strictest specialization of a *boundary folder*.

**PROG-099 - The critical path is one module in its crate**

The critical path is code that must never break: anything that moves money, handles sensitive data (keys, credentials, personal data), or enforces a hard limit - the checks and the math that decide what happens before an effect leaves the system. Each crate or package that has one keeps it as one module inside that crate, of pure functions behind one entry point. It stays in the crate whose job it serves - never pull it out into a crate or package of its own. The rest of the crate does the I/O, reads the clock and logs (RULE-024). A test in the crate holds the module there: it fails when the module imports anything outside a short allowlist, or calls I/O, the clock or logging. Isolation without that test erodes. In existing code, the move to one module is its own ticket; until then, log it as a finding (PROG-096).

**PROG-102 - Confine raw footgun APIs to one confined wrapper**

Raw APIs whose safe use depends on caller discipline (system clocks, raw HTTP/DB clients, unchecked arithmetic `PROG-072`, panicking unwraps `RULE-025`, raw SQL/shell builders, low-level concurrency primitives) live behind one *confined wrapper* that encodes the safe default.
- **Greenfield:** Product code calls only the *confined wrapper*; enforce in CI with a positive replacement message (`"Use <wrapper> instead (<why>)."`) via branch-triggered starters: Rust -> `templates/repo/clippy.toml`; JS/TS -> `templates/repo/eslint-boundaries.mjs`; other stacks -> scoped CI grep.
- **Sole allow:** Only the *confined wrapper* module holds the single scoped lint allow (`// PROG-102: sole confined wrapper`), pairing with the suppression ratchet; recurring bypasses escalate under `PROG-100`.
- **Existing repos (`RULE-048`/`PROG-096`):** Introduce the *confined wrapper* incrementally on touched call sites or in a dedicated ratchet ticket (`PROG-100`) instead of forcing an immediate repo-wide rewrite.

Confinement holds when the *confined wrapper* exists, all product callers use it, and CI goes **red** on any raw call naming the *confined wrapper* to use instead.

**PROG-103 - Opt-in formal check on critical paths**

Opt-in formal verification applies only when a module already satisfies `PROG-099` (pure critical-path module) and lists its `## Invariants` in its unit README (`PROG-036`). All other modules stop at Tier 1/3 PBT (`PROG-005`, `PROG-007`) and `PROG-007` sims.

Add a formal check when a `PROG-099` module hits one of three stack-agnostic triggers (`RULE-001`):

1. **Money / fixed-width arithmetic bounds (`PROG-057`, `PROG-072`):** conservation, rounding, or overflow bounds where a single extreme input breaks an invariant -> *bounded model checker* (Rust default: `#[cfg(kani)]`).
2. **Hard-limit / security-boundary invariants (`PROG-064`, `PROG-099`):** authorization gates or cap enforcement that must hold over all reachable inputs -> *bounded model checker* (Rust default: `#[cfg(kani)]`).
3. **Multi-step / concurrent state-machine protocols:** retry, idempotency, or interleaving schedules vulnerable to adversarial ordering -> *state-space model checker* (Rust default: pinned dev-only `stateright` per `PROG-026`/`PROG-029`/`PROG-030`).

Compile formal harnesses only under `--cfg kani` (or dev-only test targets) so shipped builds exclude them (`PROG-045`); on Rust 1.80+ crates, declare `[lints.rust] unexpected_cfgs = { level = "warn", check-cfg = ['cfg(kani)'] }` in `Cargo.toml`. Gate formal tools as dev-only dependencies with exact version pins (`PROG-026`, `PROG-029`, `PROG-030`), and run them in a dedicated CI/release job so `PROG-005` unit tests stay *tight*.

```rust
#[cfg(kani)]
#[kani::proof]
fn debit_never_overdraws() {
    let (balance, amount): (u64, u64) = (kani::any(), kani::any());
    if let Ok(next) = checked_debit(balance, amount) { assert!(next <= balance && next.checked_add(amount) == Some(balance)); }
}
```

Every formal check records a **Proof Artifact** (`RULE-042`) containing: (1) the exact command run, (2) the pinned tool version plus unwind or state-space bound (`PROG-030`), and (3) verbatim pass output mapped 1:1 to each predicate in `## Invariants` (`PROG-036`).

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

Scrub any recording of a real system before it's committed: keys, tokens and personal data masked. A check fails the run if any are left.

## Constants, types and state

**PROG-051 - Names, never literals**

Code uses a named constant, never the literal: `MAX_PAGE_SIZE`, not `500`. Each constant is defined once, with a docstring saying what it is and why it's that number.

**PROG-055 - Options, not magic values**

Absence is `None` and failure is `Err` - every reader has to remember a magic `0`, `-1`, `u64::MAX` or `""`, and one won't. Optional config is an `Option` too, defaulting to a named constant.

**PROG-057 - Money is never a float**

Money, and anything compared for equality, is an integer in its smallest unit - cents, not dollars - with the scale a named constant. Floats are for statistics and display.

## Checks

**PROG-064 - Checks before effects**

Every check in a handler or command passes before its first write, send or delete, so a failed check leaves nothing half-done.

**PROG-065 - Re-derive caller input**

Re-derive everything the caller hands you. Recompute an ID, owner, price or total from what you trust, and compare.

## Errors

How to meet Handle every error (RULE-025):

**PROG-068 - Asserts guard invariants**

An invariant is a state only a bug in our own code can reach. It gets an assert - at compile time where the language allows. A runtime assert stays on in release builds unless it sits on a hot path. Outside input gets an error.

**PROG-069 - Typed domain errors**

An error a caller branches on is a variant of a small enum, so callers and tests match the variant, never the message text. Everything else uses the language's built-in errors. Where the error leaves the process as a number, give each variant an explicit number, so codes stay stable when variants move.

**PROG-072 - Checked arithmetic returns an error**

With fixed-width integers, use `checked_add(quantity).ok_or(OrderError::ArithmeticOverflow)?`. Use `saturating_*` only where clamping is the behavior you want, with a comment saying so.

**PROG-074 - "Not found" isn't "failed"**

"Not found" and "failed" are different results. A missing cart is an empty cart; a database timeout is an error.

**PROG-075 - Config is checked first**

A program checks all its configuration as the first thing it runs - every required value present, every value parsed and valid - before it opens a connection or does any work. A bad or missing value stops it there, with a message naming the key and what's wrong. A required value has no fallback: `DATABASE_URL || LOCAL_DATABASE_URL` writes to the wrong database.

## Logging

Every program logs the same way, so one query reads them all.

**PROG-076 - One shared logging setup**

Each system has one shared logging setup, and every binary calls it first. It writes one JSON object per line. A service logs to stdout. A CLI or sim run logs to stderr, so stdout holds only its result (PROG-012).

**PROG-077 - Every long-running service heartbeats**

The service heartbeats from the shared logging setup, and a no-data alert outside the service fires when the heartbeat stops - a dead process can't report its own death. A heartbeat says alive, not delivering, so lag and error count get watched too.

**PROG-081 - The logger itself redacts secrets**

The shared setup installs the redaction, so no call site can skip it. A field whose name is on the secret list (`key`, `token`, `password`, `authorization`) logs as `[redacted]`. A test logs each name and fails if the value shows.

## Comments and docstrings

Which comments stay, and what every docstring states, live in `skills/cleanup-comments/SKILL.md` - the Keep list in step 1, and step 3. It's copied into other repos, so it holds them in full. `guides/voice.md` owns comment shape and tone.

## Tooling and CI

**PROG-084 - One CI script**

One CI script, run locally and in CI. It runs the formatter, the linter with warnings as errors, and the tests, over every part of the repo. Local mode fixes, CI mode checks. Green locally means green in CI.
It also runs the unit-graph dependency check (PROG-037) so sibling-unit imports and cycles fail CI.

**PROG-100 - Ratchet corrections into code**

When an agent mistake recurs, ratchet the fix into code in strict order, stopping at the highest rung that eliminates the failure class:

1. **Type or boundary:** make the invalid state unrepresentable through an API signature, type, or directory/module boundary.
2. **Deterministic check:** add a lint, hook, or static test that fails CI with a positive remediation message naming the safe abstraction to use instead.
3. **Behavioral test:** add a regression test (PROG-003) or property-based test (PROG-005, PROG-007) that fails on the mistake and passes on the fix.
4. **Prose:** document the rule only for irreducible judgment that code, lints, and tests cannot express, and state a checkable criterion.

A ratchet lands only when the chosen rung catches the mistake automatically on a clean run (or, for rung 4, names why rungs 1-3 cannot catch it).

## Websites

**PROG-092 - Secrets stay server-side**

Private endpoints and keys stay on the server. The page asks our server for reads and writes; only public endpoints reach the browser.

### UI feature map

Every UI repo maintains `docs/feature-map.md` as its canonical **feature map**: one table mapping each user-facing surface or route to its owning unit, entry file, primary state/data seam, and verification test or visual check. Update it in the same PR whenever a surface is added, moved, or removed, so agents locate UI ownership and coverage in one lookup.

### Design & Figma MCP

When building or updating UI mockups, layouts, components, or visual assets and the Figma MCP server is available, use Figma MCP first per `RULE-055` (`skills/artifact/SKILL.md`) - pull design context, tokens, and assets (`get_design_context`, `search_design_system`, `download_assets`, `get_screenshot`) or draft layouts in Figma (`use_figma`, `generate_figma_design`) before hand-coding HTML/SVG/CSS. Fall back cleanly to plain self-contained HTML, CSS, and JS (`PROG-025`) when Figma MCP is unavailable or offline.
