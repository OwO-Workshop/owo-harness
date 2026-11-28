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
| 2 Integration | the real build works against the systems around it | every PR |
| 3 Sim | the whole system holds up through every scripted scenario | nightly, and before every release |
| 4 Agent fuzzing | the system survives someone trying to break it | before every release |

1. **Unit.** One function or type, no I/O, fast enough to run on every save. Unit tests sit in the same file under `#[cfg(test)] mod tests`, table-driven where the cases are data (codec round-trips).
2. **Integration.** The real build against real dependencies or recorded fakes. Run the compiled release artifact, not a shortcut that skips the real path - you test what you ship. Fixtures come first: before code talks to an outside system, record a fixture for it. A fake fails loudly on any request it hasn't recorded, so a new call can't pass as an empty success.
3. **Sim.** Scripted end-to-end scenarios that drive the whole system through its real entry points. A sim is deterministic - an injected clock and seeded data - so any run replays exactly. It stops at the first divergence from the script and reports expected, then actual.
4. **Agent fuzzing.** An agent gets CLI or program access to everything and tries to break it: unscripted and exploratory, a step above sim. It finds what scripts don't think to test. Every real failure it finds becomes a scripted test in the lowest tier that can reproduce it, so nothing gets found twice.

### Agent entry points

**Every system ships agent entry points:** a CLI or API that can drive and inspect every part of it - read state, trigger actions, inject faults and query health. They're what make tier 4 possible, and sims drive the same doors.

```bash
orders state --order-id 42 --json
orders fault inject --target database --kind timeout --seconds 30
orders health --json
```

- **Every part is reachable.** A part with no entry point is a part no agent can test.
- **Output is machine-readable.** JSON out, and on failure a typed error with a nonzero exit code.
- **The contract is stable and checked.** Commands and output shapes are versioned, and a test fails when one changes without a version bump.

### Every test

- **A fresh fixture per test.** Each test builds its own context, with no shared state and no ordering between tests.
- **Tests go through the SDK.** They build requests and read state with the same functions users call, so the SDK gets tested for free.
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
- **Unused helpers get deleted.** `#![allow(dead_code)]` once hid a dollars-to-cents conversion that divided instead of multiplied.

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

- **Hand-roll when we can.** If a few lines of our own code do the job, write them in place of the crate. Take the crate when it's well audited and trusted, and hand-rolling would bring more bugs or security holes than the dependency - crypto, TLS, parsing untrusted input. It's still pinned. When in doubt, ask. We write our own fixed-size integer wrappers and zero-copy loaders in place of `bytemuck`, and the web page reads a binary record by offset in place of a codec library.
- **Pin every dependency to an exact version** - `"=1.0.100"` in Cargo, `"1.98.4"` with no `^` or `~` in `package.json`, `==2.32.3` for pip. An update is then a reviewed diff instead of a surprise in the next build. That covers CI tools too (`cargo-sort`, `cargo-nextest`, any installer script) and the toolchain (`rust-toolchain.toml`). The common Cargo habit - `=0.1.0` on your own path crates, carets on the rest - leaves the external crates floating, and those are the ones that matter.
- **Versions live once, at the workspace root.** Every member crate declares `x = { workspace = true }`, and features are set at the root too, so one edit bumps a dependency everywhere.
- **Granular crates and features over umbrellas.** `tokio` with `features = ["rt", "net"]` in place of `"full"` - you pay compile time only for what you import.
- **Every declared dependency is imported somewhere.** When the last import goes, the line in `Cargo.toml` goes with it.
- **One package manager and one lockfile per project,** committed.

## Layout

- **One file per command, one file per stored type.** `lib.rs` holds the module list, the entrypoint and one dispatch `match` - nothing else. Errors go in `errors.rs`, fixed-size byte types in `bytes.rs`, shared checks in `utils.rs`.
- **One crate per role:** `core/` (the logic), `sdk/` (pure request builders and helpers, no I/O), `cli/`, `integration_tests/`. The SDK is the one door into the core - the CLI, the tests and the web page all build requests through it.
- **Layout constants have one owner.** The SDK reuses `Order::SIZE` from the core crate. Offsets come from the same place - a reader that filters records by owner takes the offset from a named constant (`ORDER_OWNER_OFFSET`), never a bare `3`.
- **Pure core, I/O at the edges.** SDK functions take values and return requests. Network calls live in the CLI, the tests and the web server.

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

- **Options over sentinel values.** `Option<u8>` says "never set" outright. A magic `0` or `u64::MAX` has to be remembered by every reader.
- **Fixed-size, explicit layout.** Stored and wire structs have a known size, a known field order and no padding. A codec in another language must match that layout byte for byte.
- **The first byte is the type tag.** Every message struct holds it as its first field, so the SDK and the core agree on the bytes.
- **Cache a derived value only when you can name its cost.** `currency_decimals` costs one byte and saves the frontend a lookup, so it's stored, and the field doc says so.
- **Reserve bytes for growth.** `reserved: [u8; 32]` lets a new field land without a migration.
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
    log::warn!("Order has an invalid owner {} != {}", expected_owner_id, order.owner_id);
    return Err(OrderError::InvalidOwner);
}
```

- **Drill and extract.** Take the guard or the borrow inside a block and return only the value you need. It ends at the closing brace, without a `drop()`:

```rust
let currency_decimals = {
    let settings = settings_lock
        .read()
        .map_err(|error| anyhow!("settings lock poisoned: {error}"))?;
    settings.currency_decimals()
};
```

## Errors

AGENTS.md sets the rule: every error is handled. Here's how.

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
- **Log, then return.** Every `Err` that leaves a handler follows a log line, so the failure shows in the logs. `.inspect_err(|error| log::warn!(...))?` logs and propagates in one expression.
- **End every handler with a success log** - it confirms the handler ran to the end.

## Comments and docstrings

AGENTS.md covers the docstring contract and the comment shape, and `~/context/harness/guides/voice.md` owns tone. This section covers what to document and where.

- **Every struct field gets a `///`:** what it is, then the cost or the reason. `/// How many decimals the currency has - we could just look this up, but it's nice to have around for frontend calculations at the cost of a byte`.
- **The why sits on the guard it explains,** and a security check names its attack: `// Fail initialization if already initialized - this stops re-init attacks`.
- **Map a new idea to a familiar one:** `// Optional owner check - this is like a foreign key in SQL`.
- **`unsafe` is documented twice.** Every `unsafe fn` gets a `/// # Safety` section with the caller's duty. Every `unsafe` block, call sites in the SDK included, gets a `// SAFETY:` line saying why the duty is met.
- **Section banners, one style in every language** - dashes both sides, name in caps: `// ----------------------- CHECKS -----------------------`. They split long handlers into Checks, then each effect (Reserve Stock, Charge Card, Send Receipt).
- **A mirrored layout carries its source.** A JS codec for a Rust struct has the Rust struct pasted above it as a comment, and a test that fails when the two sizes drift.
- **A comment that names a rule is a promise.** "We always use checked arithmetic" sits above checked arithmetic, never above a plain `/`.
- **CLI `///` is the `--help` text** - one plain fragment per argument.
- **Comments in code explain this code.** Language basics ("this is the entrypoint", "add `crate::` to reach the parent") go in a tutorial or README.

## Tooling and CI

- **One CI script, run locally and on GitHub.** Local mode fixes, GitHub mode checks - the same steps, so green locally means green in CI:

```bash
#!/bin/bash
set -euo pipefail
if [ "${1:-}" = "github" ]; then
    cargo sort --workspace --check
    cargo fmt --all --check
else
    cargo sort --workspace
    cargo fmt --all
fi
cargo clippy --all-features --all-targets --tests -- -D warnings
./test.sh
```

- **Every script starts with `#!/bin/bash` and `set -euo pipefail`,** so a failed build stops the run.
- **Every part of the repo runs in CI.** The website's checks go in the same script.

## Rust

- **Destructure a list with a slice pattern** and log the count on a mismatch:

```rust
let [command, order_id, quantity] = arguments.as_slice() else {
    log::warn!("Wrong argument count, need 3, got {}", arguments.len());
    return Err(OrderError::InvalidRequest);
};
```

- **SDK builders bundle prerequisites.** `place_order_requests` returns `[Request; 2]`, an idempotent create-customer plus the order, so a caller can't skip the setup.
- **CLI args parse with clap's `value_parser`** (an `OrderId` arg is parsed once, in one place), and every arg that can come from the environment gets `env = "NAME"` and a line in `.example.env`.
- **When write-it-once and no-macros pull apart,** reach for a generic or a plain function first. If neither fits, keep the plain repeated code - four fixed-size integer wrappers written out in full - and say so in one comment.

## Websites

Plain HTML, CSS and JS, as set in Stack. These habits carry over from the Rust side.

- **Calls that can fail return a result object and never throw.** One helper builds every result, so the catch block exists once, and the caller branches on `result.success`:

```js
async function runAction(label, action) {
  try {
    return { success: true, data: await action() };
  } catch (error) {
    console.error(`Error ${label}:`, error);
    return { success: false, error: error instanceof Error ? error.message : 'Unknown error' };
  }
}
```

- **Private endpoints and keys stay on the server.** The page asks our server for reads and writes, and only public endpoints reach the browser.
- **Values cross the wire as JSON-safe types** - `BigInt` values and IDs travel as strings, rebuilt on the other side by one pair of `toJSON`/`fromJSON` functions.
- **Pure functions at module level, DOM updates at the edges.** Math like cents-to-display-price lives in one function, and the code that touches the page calls it.
- **Byte sizes are derived.** `new Uint8Array(ORDER_RECORD_SIZE)`, where that constant sums the field sizes - never a bare `19`.
