# Programming guide

The patterns behind the Code and Comments rules in `~/context/harness/rules/AGENTS.md`.

Rule IDs: see Rule IDs in `~/context/harness/rules/AGENTS.md`.

**PROG-096 - Greenfield versus existing code**

This guide is for greenfield projects. In an existing codebase, match its style - its paradigm, naming, layout and error handling - even where this guide says otherwise.

## TDD - test-driven development

**PROG-001 - Red, green, refactor**

Run by `/mattpocock-skills:tdd`.

**PROG-002 - Red for the right reason**

Red means the reason you expect. Watch the new test fail, and check it fails for that reason.

**PROG-003 - Regression test first**

A bug fix starts with a regression test. It fails on `main` and passes with the fix.

**PROG-004 - Settle the design first**

Can't write the test yet? The design isn't settled. Settle it before any code.

## Test tiers

Four tiers, each a step up. A lower tier proves the parts; a higher one proves the whole and finds what the lower ones missed.

**PROG-005 - 1. Unit**

This tier proves one function or type keeps its contract, and runs every save. In memory, with a sim value at every seam. Tests sit in the same file under `#[cfg(test)] mod tests`, table-driven where the cases are data (codec round-trips).

**PROG-006 - 2. Integration**

This tier proves the real build works against the real systems around it, and runs every PR. Run the compiled release artifact - you test what you ship. This tier is also the drift check. Each saved sim case that crosses an adapter has a twin here that sends the same calls to the real system and asserts the same answers. A twin that fails while the sim case passes means the sim adapter has drifted - fix the sim.

**PROG-007 - 3. Sim**

This tier proves the whole system holds up on sim adapters, through faults and recorded or generated data. Saved cases run every PR, long runs before every release. A sim adapter sits at every seam (see Layout), driven through the entry points. One seed drives every random choice and the sim clock; every run prints it, and seed plus commit replays the run exactly. Each run injects faults from the seed, runs a calm phase with faults off, then checks invariants: each event lands once, nothing private leaks, the system is healthy once calm. Scripted scenarios stop at the first divergence and report expected, then actual.

**PROG-008 - 4. Agent fuzzing**

This tier, run by `/agent-fuzzing`, proves the system survives someone trying to break it, and runs before every release. An agent with CLI or program access to everything tries to break it, unscripted. It goes in through the seams: every input a unit reads is named, so the agent can mutate it, and a test fails when a new outbound call isn't registered as a fuzzable input. A panic is a finding; a returned error isn't. Every real failure becomes a saved case in the lowest tier that reproduces it, so nothing gets found twice.

**PROG-009 - CI replays, people explore**

CI runs every saved case and a few fixed seeds. Long generated runs stay local, and the PR states the commit, the seed and the result.

### Agent entry points

**PROG-010 - Ship agent entry points**

Every system has agent entry points: a CLI or API that reads state, triggers actions, injects faults and queries health for every part. Tier 4 needs them, and sims drive the same doors. They sit behind a compile-time switch - a Rust feature, for example - so a prod build can ship without them, as long as leaving them out doesn't change how the program behaves. Like `sim` (PROG-045), the switch is picked at build time, never by a runtime flag.

```bash
orders state --order-id 42 --json
orders fault inject --target database --kind timeout --seconds 30
orders health --json
```

**PROG-011 - Every part is reachable**

A part with no entry point is a part no agent can test.

**PROG-012 - Output is machine-readable**

JSON out; on failure, a typed error and a nonzero exit code. A sim run prints one JSON line: seed, scenario, invariants checked, then `pass` or the first failure and how to replay it.

**PROG-013 - Read-only health**

Health is read-only, from stored state, and runs outside the process it reports on. For a long-running service, the health command answers with one of a fixed set of states - `ok`, `failing`, `stalled`, `misconfigured`, `disabled` - plus the service's lag and error count. It reads what the service wrote to the shared store, never the service's memory or the dependency it reports on, so a hung process or a slow dependency can't hang the check. It holds a read-only credential, behind the same auth as everything else.

**PROG-014 - The contract is versioned**

A test fails when a command or output shape changes without a version bump.

### Every test

**PROG-015 - A fresh fixture per test**

Each test then runs alone, in any order.

**PROG-016 - Test through the public API**

Tests go through the public API. They build requests and read state with the functions callers use, so that API gets tested for free.

**PROG-017 - Tests return Result**

Tests return `Result<()>` and use `?`.

**PROG-018 - Names say flow and outcome**

For example `test_cancel_order`, `test_cancel_shipped_order_error_still_shipped`.

**PROG-019 - Assert exact error and state**

A failure test asserts the exact error and the unchanged state. `is_err()` passes on the wrong failure too. Keep the harness error typed so the error code survives to the assert:

```rust
let cancel_result = cancel_order(&mut fixture, order_id);
assert_eq!(cancel_result.err(), Some(OrderError::AlreadyShipped));
assert_eq!(stock_on_hand(&fixture, item_id)?, stock_before - quantity_ordered);
```

**PROG-020 - Boundaries on both sides**

Test the boundary on both sides. A refund on the last day of the window passes; one day later fails.

**PROG-021 - Assert every set field**

After an action, assert every field it should have set, plus the totals before and after.

## Stack

**PROG-022 - Supply chain first**

Every package is someone else's code on our machines, and an attack rides in on an ordinary update. So: core technology, with as few packages as possible - see Dependencies below.

**PROG-023 - Rust by default**

Rust for anything that ships as a service, a library or a binary people run. All compiled code is Rust - one toolchain, one dependency tree to audit.

**PROG-095 - Hand-written assembly**

Write assembly by hand when performance needs it - inline in Rust with `core::arch::asm!` or `global_asm!`, or a standalone assembly file for the target. A multi-platform app carries a version for every system it targets. It's `unsafe`, so each block carries its `// SAFETY:` comment (the Keep list in `/cleanup-comments`) and falls under Handle every error (RULE-025). A unit test (PROG-005) holds each version to the same answers as a plain Rust one, and CI runs that test on every target the app ships for.

**PROG-024 - Bash and Python**

Scripts are Bash or Python. Bash glues commands. Python takes over once the logic outgrows bash, standard library only. A script that needs a package becomes a Rust binary (PROG-023).

**PROG-025 - Plain HTML, CSS and JS**

Websites are plain HTML, CSS and JS, with no framework. The server behind them is Rust.

## Dependencies - as few as possible

**PROG-026 - Few packages**

Take as few packages as possible - crates, npm and pip packages alike. A service crate shows the target:

```toml
# Logging, args and errors come with every service. Past those, three crates: an async runtime, TLS and a hash - std and our own code do the rest
[dependencies]
anyhow = { workspace = true }
clap = { workspace = true }
rustls = { workspace = true }
sha2 = { workspace = true }
tokio = { workspace = true }
tracing = { workspace = true }
```

**PROG-027 - Hand-roll small things**

Hand-roll when a few lines do the job. We write our own fixed-point types and zero-copy loaders in place of a decimal crate or `bytemuck`.

**PROG-028 - When hand-rolling is riskier**

Take the crate when hand-rolling is riskier - crypto, TLS, parsing untrusted input - and it's well audited.

**PROG-029 - When in doubt, ask**

A new dependency is a supply-chain call, a system decision worth stopping a ticket for.

**PROG-030 - Exact version pins**

Pin every dependency to an exact version: `"=1.0.100"` in Cargo, `"1.98.4"` in `package.json`, `==2.32.3` for pip. An update is then a reviewed diff. That covers CI tools (`cargo-sort`, `cargo-nextest`, installer scripts) and the toolchain (`rust-toolchain.toml`). Pin the external crates especially - the common habit pins only your own path crates and leaves the rest floating.

**PROG-031 - Versions live at the root**

Versions live once, at the workspace root. Members declare `x = { workspace = true }` and features are set at the root, so one edit bumps a dependency everywhere.

**PROG-032 - Granular features over umbrellas**

`tokio` with `features = ["rt", "net"]`, not `"full"`.

**PROG-033 - Every declared dependency is imported somewhere**

When the last import goes, the `Cargo.toml` line goes too.

**PROG-034 - One manager, one lockfile**

One package manager and one committed lockfile per project.

## Layout - seams

**PROG-035 - Design the seams**

We design the system: its units, the seams between them, an adapter for every outside system, and the invariants the sim checks. An agent writes the code behind them. Any unit can be swapped out without breaking the rest, and **a design is done when every seam has a sim.**

**PROG-036 - One crate, one job**

A unit is a crate with one job. A few thousand lines at most, in one folder holding everything only it uses: code, tests, recordings, and a README naming its seams. Adding a unit writes one folder; removing one deletes it.

**PROG-037 - Dependencies point one way**

A unit depends on the shared core crate only - no siblings, no cycles. Units talk across a seam (an API, a table), so pulling one out breaks no build.

**PROG-038 - What a seam is**

A seam is anywhere the code reaches something it doesn't control: the network, storage, time, randomness, another unit. The code reaches it through an argument or a trait.

**PROG-039 - Sim ships with its seam**

The sim lands in the same PR as its seam. Take the smallest seam that works: a value (`now_ms: u64`), then a closure, then a trait. A value's sim is just the value a test passes in.

**PROG-040 - One clock seam**

Time, sleep and randomness come through one clock seam. The sim clock moves only when something sleeps, and its randomness comes from the run's seed.

**PROG-041 - Loops expose tick**

Every loop exposes its body as `tick() -> next_wait`. `run` is only `loop { let wait = worker.tick(); clock.sleep(wait); }`. A sim then owns the loop, and a panic fails the run instead of killing an unwatched thread.

### Adapters

**PROG-042 - Real and sim adapters**

An **adapter** is the seam to one outside system - an RPC node, a database, a third-party API - with exactly two implementations: real and sim.

**PROG-043 - Seam at the transport**

Put the seam at the transport. The real RPC client sends through an `Http` seam, and the sim RPC is a fake node behind it. The real client's paging, retries, signing and rate limits then run in every sim - that's where the bugs live:

```rust
/// The one door to the network - every real client sends through it, in prod and in the sim
pub trait Http: Send + Sync {
    /// Any status is a response - only failing to get one is an `Err`
    fn send(&self, request: &Request) -> Result<Response, HttpError>;
}
```

**PROG-044 - Route by destination**

The sim world routes by destination to its fake servers, and fails on any destination it wasn't given, so a sim can't reach the network.

**PROG-045 - Pick sim at build time**

Real or sim is picked at build time. Sim adapters sit behind one additive `sim` feature, and each struct takes its adapters as constructor arguments. A runtime flag would ship the fakes in the image, where one stray variable turns them on in prod. CI fails if `sim` is in the shipped dependency tree or a sim binary is in the image.

### Sim data

**PROG-046 - Generate by default**

Seeded generators make gaps, duplicates, out-of-order and malformed input, rate limits and slow answers. Record only the shapes a generator can't make.

**PROG-047 - One record-replay type**

Record and replay are one type. Record mode proxies to the real system and writes each exchange. Replay answers from the file and errors on anything unrecorded, so a new call can't pass as an empty success.

**PROG-049 - A guard scrubs every recording**

On write, the guard masks keys, addresses and emails with `******`, and fails over the size cap. On read, it fails the replay if any are left unmasked or the file is over the cap. Only recordings that pass get committed.

## Constants

**PROG-050 - One constants file**

One `constants.rs` per crate or module. Every constant lives there, documented: what it is, then why it's that number.

**PROG-051 - Names, never literals**

Code uses the name, never the literal. `MAX_PAGE_SIZE`, not `500`; `ORDER_OWNER_OFFSET`, not `3`.

**PROG-052 - Derive what you can**

`MAX_LOOKBACK_MS = 89 * DAY_MS`, and a record size sums its field sizes.

**PROG-053 - Each constant has one owner**

Other crates import it.

```rust
/// Prices are stored in millionths of a dollar - fine enough for any quote, and arithmetic stays exact
pub const PRICE_SCALE: u64 = 1_000_000;
```

## Types and state

**PROG-054 - Zero is "unset"**

New memory, files and buffers are all zeros, so a valid zero looks initialized when it isn't. Type tags start at `0x01`, each guarded by a compile-time assert:

```rust
#[repr(u8)]
pub enum RecordKind {
    Order = 0x01,
}
// A record kind can't be 0 - a fresh buffer is all zeros, so it would look initialized
const _: () = assert!(RecordKind::Order as u8 != 0);
```

**PROG-055 - Options, not magic values**

Absence is `None` and failure is `Err` - every reader has to remember a magic `0`, `-1`, `u64::MAX` or `""`, and one won't. Optional config is an `Option` too, defaulting to a named constant.

**PROG-056 - Unsigned by default**

Counts, sizes, ids and amounts are unsigned. Use signed only for a value that really goes negative, like a balance change.

**PROG-057 - Fixed-point for anything fractional**

An unsigned integer in the smallest unit, its scale named in the constants file, wrapped in our own type so arithmetic is exact and checked:

```rust
/// A price in millionths of a dollar - see `PRICE_SCALE`
pub struct Price(u64);

impl Price {
    pub fn times(self, quantity: u64) -> Result<Price, OrderError> {
        self.0.checked_mul(quantity).map(Price).ok_or(OrderError::ArithmeticOverflow)
    }
}
```

**PROG-058 - Floats state their reason**

A float states its reason where it's declared - a statistic, a display ratio, a math library's input: `// f64 - a fill ratio for the dashboard, never summed or compared`. Money, quantities and anything compared for equality stay fixed-point.

**PROG-059 - Fixed-size, explicit layout**

Stored and wire structs have a known size, a known field order and no padding. A codec in another language matches that layout byte for byte, with a test that fails when the sizes drift.

**PROG-061 - Private fields, typed getters**

Getters turn storage types into native ones (a little-endian `[u8; 8]` to `u64`). Pure data carriers, like request payloads, keep public fields.

**PROG-062 - Conversions are `TryFrom`**

Byte to enum, stored bytes to `Option` - every fallible conversion returns a real error type.

## Checks

**PROG-063 - One `check()` per stored type**

Every rule for the type lives there, with optional cross-checks as `Option`s. It hands back what it loaded, so the caller loads once:

```rust
pub fn check<'record>(
    record_bytes: &'record [u8],
    expect_open: bool,
    check_owner: Option<&UserId>,
    check_warehouse: Option<&WarehouseId>,
) -> Result<&'record Order, OrderError>
```

**PROG-064 - Checks before effects**

The checks open under their section banner (see Comments and docstrings), and the first write, send or delete comes after the last one.

**PROG-065 - Re-derive caller input**

Re-derive everything the caller hands you. Recompute an ID, owner, price or total from what you trust, and compare.

**PROG-066 - Check explicitly**

Check explicitly, even when a later step would fail anyway. `quantity > stock_on_hand` would fail at the database constraint, but your check gives a readable error.

**PROG-067 - Log both sides**

Log both sides of a failed check, expected first, actual second, then return:

```rust
if order.owner_id != expected_owner_id {
    tracing::warn!(expected = %expected_owner_id, actual = %order.owner_id, "order_invalid_owner");
    return Err(OrderError::InvalidOwner);
}
```

## Errors

How to meet AGENTS.md's "Handle every error":

**PROG-068 - Asserts guard invariants**

An invariant is a state only a bug in our own code can reach. Outside input gets an error. Compile-time asserts, like the one in Types, cost nothing. For runtime asserts, `assert!` stays in release and `debug_assert!` drops out of a hot path. Each project picks, and its README says which.

**PROG-069 - Domain error enums**

Domain errors get a small enum with explicit codes. Everything else uses the platform's built-in errors. Explicit numbers keep codes stable when variants move - clients and tests match on them:

```rust
#[repr(u32)]
pub enum OrderError {
    InvalidRequest = 0,
    InvalidRequestData = 1,
    AlreadyShipped = 2,
}
```

**PROG-070 - Index outside input safely**

Index outside input with `.first()` / `.get()`. `request_bytes.first().ok_or(OrderError::InvalidRequestData)?` returns an error where `request_bytes[0]` panics.

**PROG-071 - Compare whole slices**

Compare nested bytes as whole slices (`magic == EXPECTED_MAGIC`).

**PROG-072 - Checked arithmetic returns an error**

Use `checked_add(..).ok_or(OrderError::ArithmeticOverflow)?`. Use `saturating_*` only where clamping is the behavior you want, with a comment saying so.

**PROG-073 - Keep the cause**

`map_err(|error| anyhow!("failed to parse order record: {error}"))` - name the error and include it.

**PROG-074 - "Not found" isn't "failed"**

"Not found" and "failed" are different results. A missing cart is an empty cart; a database timeout is an error.

**PROG-075 - Required config fails at startup**

A missing env var stops the app with a clear message. A fallback like `DATABASE_URL || LOCAL_DATABASE_URL` writes to the wrong database.

**PROG-097 - Config check runs first**

A program with configuration checks all of it as the first thing it runs - every value present, parsed and valid - before it opens a connection or does any work. A misconfiguration stops it there, with a message naming the key and what's wrong.

## Logging

Every service logs the same way, so one query reads them all.

**PROG-076 - One shared `init` per system**

Every binary calls it first: one JSON object per line, the level filter from one env var, `info` by default. A service logs to stdout. A CLI or sim run logs to stderr, so stdout holds only its result (PROG-012).

**PROG-077 - Every long-running service heartbeats**

It heartbeats from that shared code, and a no-data alert outside the service fires when the heartbeat stops - a dead process can't report its own death. A heartbeat says alive, not delivering, so lag and error count get watched too.

**PROG-078 - Each level has one job**

| Level | For |
|-------|-----|
| error | an operation failed and someone has to act - lost work, a panic |
| warn | something went wrong and the system recovered - logged once, not per retry |
| info | what an operator reading prod should see - start, stop, config loaded, each cycle's summary |
| debug | the verbose detail behind info, off in prod - each retry, each request |
| trace | step-by-step internals, for chasing one bug locally - each message parsed |

**PROG-079 - Event names as messages**

The message is a fixed snake_case event name, with values in fields: `order_cancel_failed`. One search then finds every instance.

**PROG-080 - Field names are shared**

The setup stamps `service` and `release` on every line. Then `error`, `duration_ms`, and ids named for their type (`order_id`). An error logs as `error = %error`.

**PROG-081 - The logger itself redacts secrets**

The shared `init` installs the redaction, so no call site can skip it. A field whose name is on the secret list (`key`, `token`, `password`, `authorization`) logs as `[redacted]`. A test logs each name and fails if the value shows.

**PROG-082 - Log, then return**

Every `Err` leaving a handler follows a log line. `.inspect_err(|error| tracing::warn!(error = %error, "order_cancel_failed"))?` does both in one expression.

**PROG-083 - End with a success log**

Every handler ends with a success log, confirming it ran to the end.

## Comments and docstrings

Which comments stay, and what every docstring states, live in `~/context/harness/skills/cleanup-comments/SKILL.md` - the Keep list in step 1, and step 3. It's copied into other repos, so it holds them in full. `~/context/harness/guides/voice.md` owns comment shape and tone.

## Tooling and CI

**PROG-084 - One CI script**

One CI script, run locally and on GitHub. Local mode fixes (`cargo sort`, `cargo fmt`), GitHub mode checks (`--check`), and both run clippy with `-D warnings` and the tests. Green locally means green in CI.

**PROG-085 - Strict bash header**

Every script starts with `#!/bin/bash` and `set -euo pipefail`.

**PROG-086 - Everything runs in CI**

Every part of the repo runs in CI, the website's checks included.

## Rust

**PROG-087 - Slice-pattern destructuring**

Destructure a list with a slice pattern, logging the count on a mismatch:

```rust
let [command, order_id, quantity] = arguments.as_slice() else {
    tracing::warn!(expected = 3, actual = arguments.len(), "wrong_argument_count");
    return Err(OrderError::InvalidRequest);
};
```

**PROG-088 - Parse args with clap**

CLI args parse with clap's `value_parser`, once, in one place.

**PROG-089 - Args from the environment**

Every arg that can come from the environment gets `env = "NAME"` and a line in `.example.env`.

**PROG-090 - Write-once versus no-macros**

When write-it-once and no-macros pull apart, reach for a generic or a plain function. If neither fits, keep the plain repeated code - four fixed-size integer wrappers written out in full - and say so in one comment.

## Websites

**PROG-091 - Result objects**

Calls that can fail return a result object. One helper builds every result, so the catch block exists once, and the caller branches on `result.success`.

**PROG-092 - Secrets stay server-side**

Private endpoints and keys stay on the server. The page asks our server for reads and writes; only public endpoints reach the browser.

**PROG-093 - JSON-safe wire values**

Values cross the wire as JSON-safe types. `BigInt` values and IDs travel as strings, rebuilt by one pair of `toJSON`/`fromJSON` functions.

**PROG-094 - Pure core, DOM edges**

Pure functions at module level, DOM updates at the edges. Math like cents-to-display-price lives in one function that the page code calls.
