# Programming guide

This builds on `~/context/harness/rules/AGENTS.md` - its Code and Comments rules hold here, and this guide adds the patterns behind them. Read it before you write or review code.

## TDD - test-driven development

**All code is written test-first. No exceptions.** Red, green, refactor:

1. **Red.** Write the test for the behavior you're about to add, or the bug you're about to fix, and watch it fail - for the reason you expect.
2. **Green.** Write the least code that makes it pass.
3. **Refactor.** Clean up with the test staying green.

- A bug fix starts with a regression test that fails on `main` and passes with the fix.
- Can't write the test first? The design isn't clear yet - settle it before any code.
- `/mattpocock-skills:tdd` runs the loop, and step 3 of `/ticket-runbook` holds every ticket to it.

## Test tiers

Four tiers, each a step up. A lower tier proves the parts; a higher one proves the whole, and finds what the tiers below it missed.

| Tier | Proves | Runs |
|------|--------|------|
| 1 Unit | one function or type keeps its contract | every save |
| 2 Integration | the real build works against the real systems around it | every PR |
| 3 Sim | the whole system holds up on sim adapters, through faults and recorded or generated data | saved cases every PR, long runs before every release |
| 4 Agent fuzzing | the system survives someone trying to break it | before every release |

1. **Unit.** One function or type, no I/O, fast enough to run on every save. Unit tests sit in the same file under `#[cfg(test)] mod tests`, table-driven where the cases are data (codec round-trips).
2. **Integration.** The real build against the real systems around it. Run the compiled release artifact, not a shortcut that skips the real path - you test what you ship. This tier is also the drift check: a sim adapter is only as good as its match to the real system, and here's where a mismatch shows.
3. **Sim.** The whole system with a sim adapter at every seam (see Layout), driven through its entry points. A run is deterministic: one seed drives every random choice and the sim clock, every run prints it, and seed plus commit replays the run exactly. Each run injects faults from the seed, then runs a calm phase with faults off, then checks the invariants: each event lands once, nothing private leaks, the system is healthy once calm. A scripted scenario stops at the first divergence and reports expected, then actual.
4. **Agent fuzzing.** An agent gets CLI or program access to everything and tries to break it: unscripted and exploratory, a step above sim. It goes in through the seams - every input a unit reads is named, so the agent can mutate it. A panic is a finding, and a returned error isn't. Every real failure becomes a saved case in the lowest tier that can reproduce it, so nothing gets found twice.

- **CI replays, people explore.** CI runs every saved case and a few fixed seeds. Long generated runs stay local, and the PR states the commit, the seed and the result.

### Agent entry points

**Every system ships agent entry points:** a CLI or API that can drive and inspect every part of it - read state, trigger actions, inject faults and query health. They're what make tier 4 possible, and sims drive the same doors.

```bash
orders state --order-id 42 --json
orders fault inject --target database --kind timeout --seconds 30
orders health --json
```

- **Every part is reachable.** A part with no entry point is a part no agent can test.
- **Output is machine-readable.** JSON out, and on failure a typed error with a nonzero exit code. A sim run prints one JSON line: seed, scenario, invariants checked, then `pass` or the first failure and how to replay it.
- **Health answers from memory.** It never calls the dependency it reports on, so a slow dependency can't hang the check.
- **The contract is stable and checked.** Commands and output shapes are versioned, and a test fails when one changes without a version bump.

### Every test

- **A fresh fixture per test.** Each test builds its own context, with no shared state and no ordering between tests.
- **Tests go through the public API.** They build requests and read state with the same functions callers use, so that API gets tested for free.
- **Tests return `Result<()>` and use `?`.** Setup, helpers and fixtures follow the same no-`unwrap()` rule as shipped code.
- **Names say flow and outcome:** `test_cancel_order`, `test_cancel_shipped_order_error_still_shipped`.
- **A failure test asserts the exact error and the unchanged state.** `is_err()` alone passes on any failure, including the wrong one. Keep the harness error typed so the code survives to the assert:

```rust
let cancel_result = cancel_order(&mut fixture, order_id);
assert_eq!(cancel_result.err(), Some(OrderError::AlreadyShipped));
assert_eq!(stock_on_hand(&fixture, item_id)?, stock_before - quantity_ordered);
```

- **Test the boundary on both sides.** A refund on the last day of the window passes, and one day later fails.
- **After an action, assert every field it should have set,** plus the totals before and after.

## Stack

**Supply chain first.** Every package we pull in is someone else's code running on our machines and our users' - and a supply-chain attack rides in on an ordinary update. We keep it at bay with core technology, as few packages as possible, and every version pinned. The stack below and the dependency rules after it all follow from that.

- **Rust whenever it can do the job.** Any compiled code is Rust - one toolchain and one dependency tree to audit.
- **Bash for easy things, Python for hard things.** Bash glues commands together. Python takes a script once the logic outgrows bash, standard library first.
- **Websites are plain HTML, CSS and JS** - the browser's own platform, with no framework. The server behind them is Rust.

## Dependencies - AFCAP

**As Few Crates As Possible (AFCAP)** - crates, npm and pip packages alike. A service crate shows the target:

```toml
# Three crates: an async runtime, TLS and a hash - std and our own code do the rest
[dependencies]
rustls = { workspace = true }
sha2 = { workspace = true }
tokio = { workspace = true }
```

- **Hand-roll when we can.** If a few lines of our own code do the job, write them in place of the crate. Take the crate when it's well audited and trusted, and hand-rolling would bring more bugs or security holes than the dependency - crypto, TLS, parsing untrusted input. It's still pinned. When in doubt, ask. We write our own fixed-point types and zero-copy loaders in place of a decimal crate or `bytemuck`.
- **Pin every dependency to an exact version** - `"=1.0.100"` in Cargo, `"1.98.4"` with no `^` or `~` in `package.json`, `==2.32.3` for pip. An update is then a reviewed diff instead of a surprise in the next build. That covers CI tools too (`cargo-sort`, `cargo-nextest`, any installer script) and the toolchain (`rust-toolchain.toml`). The common Cargo habit - `=0.1.0` on your own path crates, carets on the rest - leaves the external crates floating, and those are the ones that matter.
- **Versions live once, at the workspace root.** Every member crate declares `x = { workspace = true }`, and features are set at the root too, so one edit bumps a dependency everywhere.
- **Granular crates and features over umbrellas.** `tokio` with `features = ["rt", "net"]` in place of `"full"` - you pay compile time only for what you import.
- **Every declared dependency is imported somewhere.** When the last import goes, the line in `Cargo.toml` goes with it.
- **One package manager and one lockfile per project,** committed.

## Layout - seams

We design the whole system: its units, the seams between them, an adapter for every outside system, and the invariants the sim checks. An agent writes the code behind them. Any unit can be ripped out and replaced without breaking the rest, and a design is done when every seam has a sim.

- **A unit is a crate with one job** - a few thousand lines at most, in one folder that holds everything only it uses: code, tests, recordings and a README naming its seams. Adding a unit writes one folder, and removing one deletes it.
- **Dependencies point one way.** A unit depends on the shared core crate and nothing else - never on a sibling, never in a cycle. Units talk across a seam (an API, a table), so pulling one out breaks no build.
- **A seam is anywhere the code reaches something it doesn't control:** the network, storage, time, randomness, another unit. The code reaches through an argument or a trait, never straight to the thing.
- **Every seam has a sim,** and they land in the same PR. Take the smallest seam that works: a value (`now_ms: u64`), then a closure, then a trait. A value's sim is just the value a test passes in.
- **Time, sleep and randomness come through one clock seam.** The sim clock moves only when something sleeps, and its randomness comes from the run's seed.
- **Every loop exposes its body as `tick() -> next_wait`.** `run` is only `loop { let wait = worker.tick(); clock.sleep(wait); }`, so a sim owns the loop and a panic fails the run instead of killing a thread nobody watches.

### Adapters

An **adapter** is the seam to one outside system - an RPC node, a database, a third-party API - with exactly two implementations: the real one and a sim.

- **Put the seam at the transport.** The real RPC client sends through an `Http` seam, and the sim RPC is a fake node behind it. The real client - paging, retries, signing, rate limits - then runs in every sim, and that's where the bugs live:

```rust
/// The one door to the network - every real client sends through it, in prod and in the sim
pub trait Http: Send + Sync {
    /// Any status is a response - only failing to get one is an `Err`
    fn send(&self, request: &Request) -> Result<Response, HttpError>;
}
```

- **The sim world routes by destination** to its fake servers, and fails on any destination it wasn't given, so a sim can't reach the network.
- **Real or sim is picked at build time.** Sim adapters sit behind one additive `sim` feature, and each struct takes its adapters as constructor arguments. A runtime flag that picks the fakes would ship them in the image, where one stray variable turns them on in prod. CI fails if `sim` is in the shipped dependency tree or a sim binary is in the image.

### Sim data

- **Generate by default.** Seeded generators make the gaps, duplicates, out-of-order and malformed input, rate limits and slow answers. Record only the shapes a generator can't make.
- **Record and replay are one type.** Record mode proxies to the real system and writes each exchange. Replay answers from the file and errors on anything it hasn't recorded, so a new call can't pass as an empty success.
- **Recordings are write-once.** Open with `create_new` and never edit - a refresh is a new file. Record only finalized data, so it can't change under you.
- **A guard scrubs every recording** on write and on read: no keys, no real addresses or emails, and a size cap. Only scrubbed recordings get committed - raw real data stays on the machine that recorded it.

The seams are where the top two tiers get in: the sim tier swaps an adapter at each one, and agent fuzzing feeds hostile input through each one. A test fails when a new outbound call isn't registered as a fuzzable input.

## Constants

- **One `constants.rs` per crate or module.** Every constant lives there, named and documented: what it is, then why it's that number.
- **Code uses the name, never the literal.** `MAX_PAGE_SIZE`, not `500`. A reader that filters records by owner takes `ORDER_OWNER_OFFSET`, never a bare `3`.
- **Derive what you can.** `MAX_LOOKBACK_MS = 89 * DAY_MS`, and a record size sums its field sizes.
- **Each constant has one owner.** Another crate imports it, never copies it.

```rust
/// Prices are stored in millionths of a dollar - fine enough for any quote, and arithmetic stays exact
pub const PRICE_SCALE: u64 = 1_000_000;
```

## Types and state

- **Zero is "unset."** New memory, a new file and a fresh buffer are all zeros, so a valid value that's also zero looks initialized when it isn't. Type tags start at `0x01`, and a compile-time assert guards each one:

```rust
#[repr(u8)]
pub enum RecordKind {
    Order = 0x01,
}
// A record kind can't be 0 - a fresh buffer is all zeros, so it would look initialized
const _: () = assert!(RecordKind::Order as u8 != 0);
```

- **Options, never magic values.** Absence is `None` and failure is `Err`. A magic `0`, `-1`, `u64::MAX` or empty string has to be remembered by every reader, and one reader won't. Optional config is an `Option` too, and its default is a named constant.
- **Unsigned by default.** Counts, sizes, ids and amounts are unsigned. A signed integer is only for a value that can really go negative, like a balance change.
- **Fixed-point, not floats, for anything fractional.** An unsigned integer in the smallest unit, its scale named in the constants file, wrapped in our own type so arithmetic is exact and checked:

```rust
/// A price in millionths of a dollar - see `PRICE_SCALE`
pub struct Price(u64);

impl Price {
    pub fn times(self, quantity: u64) -> Result<Price, OrderError> {
        self.0.checked_mul(quantity).map(Price).ok_or(OrderError::ArithmeticOverflow)
    }
}
```

- **A float states its reason where it's declared** - a statistic, a ratio for display, a math library's input: `// f64 - a fill ratio for the dashboard, never summed or compared`. Money, quantities and anything compared for equality never use one.
- **Fixed-size, explicit layout.** Stored and wire structs have a known size, a known field order and no padding. A codec in another language must match that layout byte for byte.
- **The first byte is the type tag.** Every message struct holds it as its first field, so every reader agrees on the bytes.
- **Private fields, typed getters.** Getters turn storage types into native ones (a little-endian `[u8; 8]` to `u64`). Pure data carriers, like request payloads, keep public fields.
- **Conversions are `TryFrom`.** Byte to enum, stored bytes to `Option` - every fallible conversion takes the same shape and returns a real error type.

## Checks

- **One `check()` per stored type.** Every rule for that type lives in one function, and optional cross-checks come in as `Option`s - fewer places to forget a check:

```rust
pub fn check(
    record_bytes: &[u8],
    expect_open: bool,
    check_owner: Option<&UserId>,
    check_warehouse: Option<&WarehouseId>,
) -> Result<&Order, OrderError>
```

  `check()` hands back what it loaded, so the caller never loads the record a second time.
- **Checks before effects.** Every handler runs all of its checks, then its effects. A `// ----------------------- CHECKS -----------------------` banner opens the checks, and the first write, send or delete comes after the last check.
- **Re-derive everything the caller hands you.** An ID, an owner, a price, a total - recompute it from what you trust and compare. You can't trust the request.
- **Check explicitly, even when a later step would fail anyway.** `quantity > stock_on_hand` would fail at the database constraint, but the explicit check gives a readable error.
- **Log both sides of every failed check,** expected first, actual second, then return:

```rust
if order.owner_id != expected_owner_id {
    tracing::warn!(expected = %expected_owner_id, actual = %order.owner_id, "order_invalid_owner");
    return Err(OrderError::InvalidOwner);
}
```

## Errors

AGENTS.md sets the rule: every error is handled. Here's how - every error is caught, then managed or logged, so nothing ends in undefined behaviour.

- **Asserts guard invariants** - states only a bug in our own code can reach. Outside input gets an error, never an assert. Compile-time asserts, like the one in Types, cost nothing. Whether a runtime assert stays in release builds is each project's choice: `assert!` keeps it, `debug_assert!` drops it from a hot path. The project's README says which.
- **Domain errors get a small enum with explicit codes.** Everything else uses the platform's built-in errors. Explicit numbers keep codes stable when variants are reordered - clients and tests match on them:

```rust
#[repr(u32)]
pub enum OrderError {
    InvalidRequest = 0,
    InvalidRequestData = 1,
    AlreadyShipped = 2,
}
```

- **Index with `.first()` / `.get()`, never `[i]`, on outside input.** `request_bytes[0]` panics on an empty buffer - `request_bytes.first().ok_or(OrderError::InvalidRequestData)?` returns an error instead. The same goes for nested bytes: compare whole slices (`magic == EXPECTED_MAGIC`), never byte by byte with an index.
- **Checked arithmetic returns an error.** `checked_add(..).ok_or(OrderError::ArithmeticOverflow)?`. Use `saturating_*` only where clamping is the behavior you want, and say so in a comment.
- **Keep the cause.** `map_err(|error| anyhow!("failed to parse order record: {error}"))` - a `|_e|` closure throws away the one detail that explains the failure.
- **"Not found" and "failed" are different results.** A missing cart is an empty cart. A database timeout is an error. One `catch` can't stand for both.
- **Required config fails at startup.** A missing env var stops the app with a clear message. A silent fallback (`DATABASE_URL || LOCAL_DATABASE_URL`) writes to the wrong database.

## Logging

Every service logs the same way, so one query reads them all.

- **One logging setup per system.** One shared `init` that every binary calls first: one JSON object per line on stdout, the level filter from one env var, `info` by default.
- **Each level has one job:**

| Level | For |
|-------|-----|
| error | an operation failed and someone has to act - lost work, a panic |
| warn | something went wrong and the system recovered - logged once, not per retry |
| info | what an operator reading prod should see - start, stop, config loaded, each cycle's summary |
| debug | the verbose detail behind info, off in prod - each retry, each request |
| trace | step-by-step internals, for chasing one bug locally - each message parsed |

- **The message is a fixed snake_case event name,** and values go in fields: `order_cancel_failed`, never a string built from values, so one search finds every instance.
- **Field names are shared.** The setup stamps `service` and `release` on every line. After that it's `error`, `duration_ms`, and ids named for their type (`order_id`). An error logs as `error = %error`, its display text.
- **Secrets are redacted in the logger itself,** not further down the pipeline.
- **Log, then return.** Every `Err` that leaves a handler follows a log line. `.inspect_err(|error| tracing::warn!(error = %error, "order_cancel_failed"))?` logs and propagates in one expression.
- **End every handler with a success log** - it confirms the handler ran to the end.

## Comments and docstrings

AGENTS.md covers the docstring contract and the comment shape, and `~/context/harness/guides/voice.md` owns tone. This section covers what to document and where.

- **Every struct field gets a `///`:** what it is, then the cost or the reason. `/// How many decimals the currency has - we could just look this up, but it's nice to have around for frontend calculations at the cost of a byte`.
- **The why sits on the guard it explains,** and a security check names its attack: `// Fail initialization if already initialized - this stops re-init attacks`.
- **`unsafe` is documented twice.** Every `unsafe fn` gets a `/// # Safety` section with the caller's duty. Every `unsafe` block, at every call site, gets a `// SAFETY:` line saying why the duty is met.
- **Section banners, one style in every language** - dashes both sides, name in caps: `// ----------------------- CHECKS -----------------------`. They split long handlers into Checks, then each effect (Reserve Stock, Charge Card, Send Receipt).
- **A mirrored layout carries its source.** A JS codec for a Rust struct has the Rust struct pasted above it as a comment, and a test that fails when the two sizes drift.
- **A comment that names a rule is a promise.** "We always use checked arithmetic" sits above checked arithmetic, never above a plain `/`.

## Tooling and CI

- **One CI script, run locally and on GitHub.** Local mode fixes (`cargo sort`, `cargo fmt`), GitHub mode checks (`--check`), and both run clippy with `-D warnings` and the tests - the same steps, so green locally means green in CI.
- **Every script starts with `#!/bin/bash` and `set -euo pipefail`,** so a failed build stops the run.
- **Every part of the repo runs in CI.** The website's checks go in the same script.

## Rust

- **Destructure a list with a slice pattern** and log the count on a mismatch:

```rust
let [command, order_id, quantity] = arguments.as_slice() else {
    tracing::warn!(expected = 3, actual = arguments.len(), "wrong_argument_count");
    return Err(OrderError::InvalidRequest);
};
```

- **CLI args parse with clap's `value_parser`** (an `OrderId` arg is parsed once, in one place), and every arg that can come from the environment gets `env = "NAME"` and a line in `.example.env`.
- **When write-it-once and no-macros pull apart,** reach for a generic or a plain function first. If neither fits, keep the plain repeated code - four fixed-size integer wrappers written out in full - and say so in one comment.

## Websites

Plain HTML, CSS and JS, as set in Stack. These habits carry over from the Rust side.

- **Calls that can fail return a result object and never throw.** One helper builds every result, so the catch block exists once, and the caller branches on `result.success`.
- **Private endpoints and keys stay on the server.** The page asks our server for reads and writes, and only public endpoints reach the browser.
- **Values cross the wire as JSON-safe types** - `BigInt` values and IDs travel as strings, rebuilt on the other side by one pair of `toJSON`/`fromJSON` functions.
- **Pure functions at module level, DOM updates at the edges.** Math like cents-to-display-price lives in one function, and the code that touches the page calls it.
