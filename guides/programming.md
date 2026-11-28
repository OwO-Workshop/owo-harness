# Programming guide

Read this before you write or review code. It adds the patterns behind the Code and Comments rules in `~/context/harness/rules/AGENTS.md`.

## TDD - test-driven development

**All code is written test-first.** Red, green, refactor:

1. **Red.** Write the test for the behavior or bug, and watch it fail for the reason you expect.
2. **Green.** Write the least code that makes it pass.
3. **Refactor.** Clean up while the test stays green.

- **A bug fix starts with a regression test.** It fails on `main` and passes with the fix.

- **No test yet means no design yet.** Settle the design before any code.

- **`/mattpocock-skills:tdd` runs the loop.** Step 3 of `/ticket-runbook` holds every ticket to it.

## Test tiers

Four tiers, each a step up. A lower tier proves the parts; a higher one proves the whole and finds what the lower ones missed.

| Tier | Proves | Runs |
|------|--------|------|
| 1 Unit | one function or type keeps its contract | every save |
| 2 Integration | the real build works against the real systems around it | every PR |
| 3 Sim | the whole system holds up on sim adapters, through faults and recorded or generated data | saved cases every PR, long runs before every release |
| 4 Agent fuzzing | the system survives someone trying to break it | before every release |

1. **Unit.** No I/O. Tests sit in the same file under `#[cfg(test)] mod tests`, table-driven where the cases are data (codec round-trips).

2. **Integration.** Run the compiled release artifact - you test what you ship. This tier is also the drift check: here's where a sim adapter that no longer matches the real system shows.

3. **Sim.** A sim adapter at every seam (see Layout), driven through the entry points.
   - **Deterministic.** One seed drives every random choice and the sim clock. Every run prints it, and seed plus commit replays the run exactly.
   - **Faults, then calm, then invariants.** Each run injects faults from the seed, runs a calm phase with faults off, then checks: each event lands once, nothing private leaks, the system is healthy once calm.
   - **Scripted scenarios stop at the first divergence** and report expected, then actual.

4. **Agent fuzzing.** An agent with CLI or program access to everything tries to break it, unscripted.
   - **It goes in through the seams.** Every input a unit reads is named, so the agent can mutate it.
   - **A panic is a finding; a returned error isn't.**
   - **Every real failure becomes a saved case** in the lowest tier that reproduces it, so nothing gets found twice.

**CI replays, people explore.** CI runs every saved case and a few fixed seeds. Long generated runs stay local, and the PR states the commit, the seed and the result.

### Agent entry points

**Every system ships agent entry points:** a CLI or API that reads state, triggers actions, injects faults and queries health for every part. Tier 4 needs them, and sims drive the same doors.

```bash
orders state --order-id 42 --json
orders fault inject --target database --kind timeout --seconds 30
orders health --json
```

- **Every part is reachable.** A part with no entry point is a part no agent can test.

- **Output is machine-readable.** JSON out; on failure, a typed error and a nonzero exit code. A sim run prints one JSON line: seed, scenario, invariants checked, then `pass` or the first failure and how to replay it.

- **Health answers from memory.** It never calls the dependency it reports on, so a slow dependency can't hang the check.

- **The contract is versioned.** A test fails when a command or output shape changes without a version bump.

### Every test

- **A fresh fixture per test.** No shared state, no ordering between tests.

- **Tests go through the public API.** They build requests and read state with the functions callers use, so that API gets tested for free.

- **Tests return `Result<()>` and use `?`.** Setup, helpers and fixtures follow the same error rules as shipped code.

- **Names say flow and outcome:** `test_cancel_order`, `test_cancel_shipped_order_error_still_shipped`.

- **A failure test asserts the exact error and the unchanged state.** `is_err()` passes on the wrong failure too. Keep the harness error typed so the code survives to the assert:

```rust
let cancel_result = cancel_order(&mut fixture, order_id);
assert_eq!(cancel_result.err(), Some(OrderError::AlreadyShipped));
assert_eq!(stock_on_hand(&fixture, item_id)?, stock_before - quantity_ordered);
```

- **Test the boundary on both sides.** A refund on the last day of the window passes; one day later fails.

- **After an action, assert every field it should have set,** plus the totals before and after.

## Stack

**Supply chain first.** Every package is someone else's code on our machines, and an attack rides in on an ordinary update. So: core technology, as few packages as possible, every version pinned.

- **Rust whenever it can do the job.** All compiled code is Rust - one toolchain, one dependency tree to audit.

- **Bash for easy things, Python for hard things.** Bash glues commands. Python takes over once the logic outgrows bash, standard library first.

- **Websites are plain HTML, CSS and JS,** with no framework. The server behind them is Rust.

## Dependencies - AFCAP

**As Few Crates As Possible** - crates, npm and pip packages alike. A service crate shows the target:

```toml
# Three crates: an async runtime, TLS and a hash - std and our own code do the rest
[dependencies]
rustls = { workspace = true }
sha2 = { workspace = true }
tokio = { workspace = true }
```

- **Hand-roll when a few lines do the job.** We write our own fixed-point types and zero-copy loaders in place of a decimal crate or `bytemuck`.

- **Take the crate when hand-rolling is riskier** - crypto, TLS, parsing untrusted input - and it's well audited. When in doubt, ask.

- **Pin every dependency to an exact version:** `"=1.0.100"` in Cargo, `"1.98.4"` in `package.json`, `==2.32.3` for pip. An update is then a reviewed diff.
  - That covers CI tools (`cargo-sort`, `cargo-nextest`, installer scripts) and the toolchain (`rust-toolchain.toml`).
  - Pin the external crates especially - the common habit pins only your own path crates and leaves the rest floating.

- **Versions live once, at the workspace root.** Members declare `x = { workspace = true }` and features are set at the root, so one edit bumps a dependency everywhere.

- **Granular features over umbrellas.** `tokio` with `features = ["rt", "net"]`, not `"full"`.

- **Every declared dependency is imported somewhere.** When the last import goes, the `Cargo.toml` line goes too.

- **One package manager and one committed lockfile per project.**

## Layout - seams

We design the system: its units, the seams between them, an adapter for every outside system, and the invariants the sim checks. An agent writes the code behind them. Any unit can be swapped out without breaking the rest, and **a design is done when every seam has a sim.**

- **A unit is a crate with one job.** A few thousand lines at most, in one folder holding everything only it uses: code, tests, recordings, and a README naming its seams. Adding a unit writes one folder; removing one deletes it.

- **Dependencies point one way.** A unit depends on the shared core crate only - no siblings, no cycles. Units talk across a seam (an API, a table), so pulling one out breaks no build.

- **A seam is anywhere the code reaches something it doesn't control:** the network, storage, time, randomness, another unit. The code reaches it through an argument or a trait.

- **Every seam has a sim, landed in the same PR.** Take the smallest seam that works: a value (`now_ms: u64`), then a closure, then a trait. A value's sim is just the value a test passes in.

- **Time, sleep and randomness come through one clock seam.** The sim clock moves only when something sleeps, and its randomness comes from the run's seed.

- **Every loop exposes its body as `tick() -> next_wait`.** `run` is only `loop { let wait = worker.tick(); clock.sleep(wait); }`. A sim then owns the loop, and a panic fails the run instead of killing an unwatched thread.

### Adapters

An **adapter** is the seam to one outside system - an RPC node, a database, a third-party API - with exactly two implementations: real and sim.

- **Put the seam at the transport.** The real RPC client sends through an `Http` seam, and the sim RPC is a fake node behind it. The real client's paging, retries, signing and rate limits then run in every sim - that's where the bugs live:

```rust
/// The one door to the network - every real client sends through it, in prod and in the sim
pub trait Http: Send + Sync {
    /// Any status is a response - only failing to get one is an `Err`
    fn send(&self, request: &Request) -> Result<Response, HttpError>;
}
```

- **The sim world routes by destination** to its fake servers, and fails on any destination it wasn't given, so a sim can't reach the network.

- **Real or sim is picked at build time.** Sim adapters sit behind one additive `sim` feature, and each struct takes its adapters as constructor arguments.
  - A runtime flag would ship the fakes in the image, where one stray variable turns them on in prod.
  - CI fails if `sim` is in the shipped dependency tree or a sim binary is in the image.

### Sim data

- **Generate by default.** Seeded generators make gaps, duplicates, out-of-order and malformed input, rate limits and slow answers. Record only the shapes a generator can't make.

- **Record and replay are one type.** Record mode proxies to the real system and writes each exchange. Replay answers from the file and errors on anything unrecorded, so a new call can't pass as an empty success.

- **Recordings are write-once.** Open with `create_new`; a refresh is a new file. Record only finalized data.

- **A guard scrubs every recording** on write and on read: no keys, no real addresses or emails, and a size cap. Only scrubbed recordings get committed.

**The seams are where tiers 3 and 4 get in.** Sim swaps an adapter at each one; agent fuzzing feeds hostile input through each one. A test fails when a new outbound call isn't registered as a fuzzable input.

## Constants

- **One `constants.rs` per crate or module.** Every constant lives there, documented: what it is, then why it's that number.

- **Code uses the name, never the literal.** `MAX_PAGE_SIZE`, not `500`; `ORDER_OWNER_OFFSET`, not `3`.

- **Derive what you can.** `MAX_LOOKBACK_MS = 89 * DAY_MS`, and a record size sums its field sizes.

- **Each constant has one owner.** Other crates import it.

```rust
/// Prices are stored in millionths of a dollar - fine enough for any quote, and arithmetic stays exact
pub const PRICE_SCALE: u64 = 1_000_000;
```

## Types and state

- **Zero is "unset."** New memory, files and buffers are all zeros, so a valid zero looks initialized when it isn't. Type tags start at `0x01`, each guarded by a compile-time assert:

```rust
#[repr(u8)]
pub enum RecordKind {
    Order = 0x01,
}
// A record kind can't be 0 - a fresh buffer is all zeros, so it would look initialized
const _: () = assert!(RecordKind::Order as u8 != 0);
```

- **Options, not magic values.** Absence is `None` and failure is `Err` - every reader has to remember a magic `0`, `-1`, `u64::MAX` or `""`, and one won't. Optional config is an `Option` too, defaulting to a named constant.

- **Unsigned by default.** Counts, sizes, ids and amounts are unsigned. Use signed only for a value that really goes negative, like a balance change.

- **Fixed-point for anything fractional.** An unsigned integer in the smallest unit, its scale named in the constants file, wrapped in our own type so arithmetic is exact and checked:

```rust
/// A price in millionths of a dollar - see `PRICE_SCALE`
pub struct Price(u64);

impl Price {
    pub fn times(self, quantity: u64) -> Result<Price, OrderError> {
        self.0.checked_mul(quantity).map(Price).ok_or(OrderError::ArithmeticOverflow)
    }
}
```

- **A float states its reason where it's declared** - a statistic, a display ratio, a math library's input: `// f64 - a fill ratio for the dashboard, never summed or compared`. Money, quantities and anything compared for equality stay fixed-point.

- **Fixed-size, explicit layout.** Stored and wire structs have a known size, a known field order and no padding. A codec in another language matches that layout byte for byte.

- **The first byte is the type tag.** Every message struct holds it as its first field.

- **Private fields, typed getters.** Getters turn storage types into native ones (a little-endian `[u8; 8]` to `u64`). Pure data carriers, like request payloads, keep public fields.

- **Conversions are `TryFrom`.** Byte to enum, stored bytes to `Option` - every fallible conversion returns a real error type.

## Checks

- **One `check()` per stored type.** Every rule for the type lives there, with optional cross-checks as `Option`s. It hands back what it loaded, so the caller loads once:

```rust
pub fn check(
    record_bytes: &[u8],
    expect_open: bool,
    check_owner: Option<&UserId>,
    check_warehouse: Option<&WarehouseId>,
) -> Result<&Order, OrderError>
```

- **Checks before effects.** A `// ----------------------- CHECKS -----------------------` banner opens the checks, and the first write, send or delete comes after the last one.

- **Re-derive everything the caller hands you.** Recompute an ID, owner, price or total from what you trust, and compare.

- **Check explicitly, even when a later step would fail anyway.** `quantity > stock_on_hand` would fail at the database constraint, but your check gives a readable error.

- **Log both sides of a failed check,** expected first, actual second, then return:

```rust
if order.owner_id != expected_owner_id {
    tracing::warn!(expected = %expected_owner_id, actual = %order.owner_id, "order_invalid_owner");
    return Err(OrderError::InvalidOwner);
}
```

## Errors

How to meet AGENTS.md's "every error is handled":

- **Asserts guard invariants** - states only a bug in our own code can reach. Outside input gets an error.
  - Compile-time asserts, like the one in Types, cost nothing.
  - For runtime asserts, `assert!` stays in release and `debug_assert!` drops out of a hot path. Each project picks, and its README says which.

- **Domain errors get a small enum with explicit codes.** Everything else uses the platform's built-in errors. Explicit numbers keep codes stable when variants move - clients and tests match on them:

```rust
#[repr(u32)]
pub enum OrderError {
    InvalidRequest = 0,
    InvalidRequestData = 1,
    AlreadyShipped = 2,
}
```

- **Index outside input with `.first()` / `.get()`.** `request_bytes.first().ok_or(OrderError::InvalidRequestData)?` returns an error where `request_bytes[0]` panics. Compare nested bytes as whole slices (`magic == EXPECTED_MAGIC`).

- **Checked arithmetic returns an error:** `checked_add(..).ok_or(OrderError::ArithmeticOverflow)?`. Use `saturating_*` only where clamping is the behavior you want, with a comment saying so.

- **Keep the cause.** `map_err(|error| anyhow!("failed to parse order record: {error}"))` - name the error and include it.

- **"Not found" and "failed" are different results.** A missing cart is an empty cart; a database timeout is an error.

- **Required config fails at startup.** A missing env var stops the app with a clear message. A fallback like `DATABASE_URL || LOCAL_DATABASE_URL` writes to the wrong database.

## Logging

Every service logs the same way, so one query reads them all.

- **One shared `init` per system,** called first by every binary: one JSON object per line on stdout, the level filter from one env var, `info` by default.

- **Each level has one job:**

| Level | For |
|-------|-----|
| error | an operation failed and someone has to act - lost work, a panic |
| warn | something went wrong and the system recovered - logged once, not per retry |
| info | what an operator reading prod should see - start, stop, config loaded, each cycle's summary |
| debug | the verbose detail behind info, off in prod - each retry, each request |
| trace | step-by-step internals, for chasing one bug locally - each message parsed |

- **The message is a fixed snake_case event name,** with values in fields: `order_cancel_failed`. One search then finds every instance.

- **Field names are shared.** The setup stamps `service` and `release` on every line. Then `error`, `duration_ms`, and ids named for their type (`order_id`). An error logs as `error = %error`.

- **The logger itself redacts secrets.**

- **Log, then return.** Every `Err` leaving a handler follows a log line. `.inspect_err(|error| tracing::warn!(error = %error, "order_cancel_failed"))?` does both in one expression.

- **Every handler ends with a success log,** confirming it ran to the end.

## Comments and docstrings

AGENTS.md owns the docstring rule; `~/context/harness/guides/voice.md` owns comment shape and tone. This is what to document, and where.

- **Every struct field gets a `///`:** what it is, then the cost or reason. `/// How many decimals the currency has - we could just look this up, but it's nice to have around for frontend calculations at the cost of a byte`.

- **The why sits on the guard it explains.** A security check names its attack: `// Fail initialization if already initialized - this stops re-init attacks`.

- **`unsafe` is documented twice.** Every `unsafe fn` gets a `/// # Safety` section with the caller's duty. Every `unsafe` block gets a `// SAFETY:` line saying why the duty is met.

- **Section banners, one style in every language:** `// ----------------------- CHECKS -----------------------`. They split long handlers into Checks, then each effect (Reserve Stock, Charge Card, Send Receipt).

- **A mirrored layout carries its source.** A JS codec for a Rust struct has the struct pasted above it, plus a test that fails when the sizes drift.

- **A comment that names a rule sits above code that keeps it.** "We always use checked arithmetic" goes above checked arithmetic.

## Tooling and CI

- **One CI script, run locally and on GitHub.** Local mode fixes (`cargo sort`, `cargo fmt`), GitHub mode checks (`--check`), and both run clippy with `-D warnings` and the tests. Green locally means green in CI.

- **Every script starts with `#!/bin/bash` and `set -euo pipefail`.**

- **Every part of the repo runs in CI,** the website's checks included.

## Rust

- **Destructure a list with a slice pattern,** logging the count on a mismatch:

```rust
let [command, order_id, quantity] = arguments.as_slice() else {
    tracing::warn!(expected = 3, actual = arguments.len(), "wrong_argument_count");
    return Err(OrderError::InvalidRequest);
};
```

- **CLI args parse with clap's `value_parser`,** once, in one place. Every arg that can come from the environment gets `env = "NAME"` and a line in `.example.env`.

- **When write-it-once and no-macros pull apart,** reach for a generic or a plain function. If neither fits, keep the plain repeated code - four fixed-size integer wrappers written out in full - and say so in one comment.

## Websites

- **Calls that can fail return a result object.** One helper builds every result, so the catch block exists once, and the caller branches on `result.success`.

- **Private endpoints and keys stay on the server.** The page asks our server for reads and writes; only public endpoints reach the browser.

- **Values cross the wire as JSON-safe types.** `BigInt` values and IDs travel as strings, rebuilt by one pair of `toJSON`/`fromJSON` functions.

- **Pure functions at module level, DOM updates at the edges.** Math like cents-to-display-price lives in one function that the page code calls.
