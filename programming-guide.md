# Programming guide

This builds on `~/context/AGENTS.md` - its Code and Comments rules hold here, and this guide adds the patterns behind them. Read it before you write or review code. The examples come from a small Solana token-vault program: the on-chain program, an SDK, a CLI, integration tests and a web page.

## TDD - test-driven development

**All code is written test-first. No exceptions.** Red, green, refactor:

1. **Red.** Write the test for the behavior you're about to add, or the bug you're about to fix, and watch it fail - for the reason you expect.
2. **Green.** Write the least code that makes it pass.
3. **Refactor.** Clean up with the test staying green.

- A bug fix starts with a regression test that fails on `main` and passes with the fix.
- Can't write the test first? The design isn't clear yet - settle it before any code.
- `/mattpocock-skills:tdd` runs the loop, and step 3 of `/ticket-runbook` holds every ticket to it.

## Stack

**Supply chain first.** Every package we pull in is someone else's code running on our machines and our users' - and a supply-chain attack rides in on an ordinary update. We keep it at bay with core technology, as few packages as possible, and every version pinned. The stack below and the dependency rules after it all follow from that.

- **Rust whenever it can do the job.** Any compiled code is Rust - one toolchain and one dependency tree to audit.
- **Bash for easy things, Python for hard things.** Bash glues commands together. Python takes a script once the logic outgrows bash, standard library first.
- **Websites are plain HTML, CSS and JS** - the browser's own platform, with no framework. The server behind them is Rust.

## Dependencies - AFCAP

**As Few Crates As Possible (AFCAP)** - crates, npm and pip packages alike. The on-chain crate shows the target:

```toml
# The program needs five crates, all pinocchio - no Anchor, no borsh, no solana-program
[dependencies]
pinocchio = { workspace = true }
pinocchio-log = { workspace = true }
pinocchio-pubkey = { workspace = true }
pinocchio-system = { workspace = true }
pinocchio-token = { workspace = true }
```

- **Hand-roll when we can.** If a few lines of our own code do the job, write them in place of the crate. Take the crate when it's well audited and trusted, and hand-rolling would bring more bugs or security holes than the dependency - crypto, TLS, parsing untrusted input. It's still pinned. When in doubt, ask. Our Solana programs write their own `PodU16`..`PodU128`, `PodBool`, `PodOption<T>` and zero-copy loaders in place of `bytemuck`/`spl-pod`. The web page reads account bytes by offset in place of borsh.
- **Pin every dependency to an exact version** - `"=1.0.100"` in Cargo, `"1.98.4"` with no `^` or `~` in `package.json`, `==2.32.3` for pip. An update is then a reviewed diff instead of a surprise in the next build. That covers CI tools too (`cargo-sort`, `cargo-nextest`, the Solana installer) and the toolchain (`rust-toolchain.toml`). The common Cargo habit - `=0.1.0` on your own path crates, carets on the rest - leaves the external crates floating, and those are the ones that matter.
- **Versions live once, at the workspace root.** Every member crate declares `x = { workspace = true }`, and features are set at the root too, so one edit bumps a dependency everywhere.
- **Granular crates over umbrellas.** `solana-pubkey`, `solana-signer` and `spl-token-interface` in place of `solana-sdk` and `spl-token` - you pay compile time only for what you import.
- **Every declared dependency is imported somewhere.** When the last import goes, the line in `Cargo.toml` goes with it.
- **One package manager and one lockfile per project,** committed.

## Layout

- **One file per instruction, one file per account type.** `lib.rs` holds the module list, the entrypoint and one dispatch `match` - nothing else. Errors go in `errors.rs`, byte types in `pod.rs`, shared checks in `utils.rs`.
- **One crate per role:** `program/` (on-chain), `sdk/` (pure instruction builders and PDA helpers, no I/O), `cli/`, `integration_tests/`. The SDK is the one door into the program - the CLI, the tests and the web page all build instructions through it.
- **Layout constants have one owner.** The SDK reuses `Vault::SEED` from the program crate. Offsets and sizes come from the same place - a `getProgramAccounts` filter reads its offset from a named constant (`VAULT_ADMIN_OFFSET`), never a bare `3`.
- **Pure core, I/O at the edges.** SDK functions take keys and return instructions. RPC calls live in the CLI, the tests and the web server.

## Types and state

- **Zero is "unset."** New memory is all zeros, so a valid value that's also zero looks initialized when it isn't. Discriminators start at `0x01`, and a compile-time assert guards each one:

```rust
#[repr(u8)]
pub enum VaultProgramDiscriminator {
    Vault = 0x01,
}
// A discriminator can't be 0 - new account data is all zeros, so it would look initialized
const _: () = assert!(VaultProgramDiscriminator::Vault as u8 != 0);
```

- **Options over sentinel values.** `PodOption<u8>` says "never set" outright. A magic `0` or `u64::MAX` has to be remembered by every reader.
- **Fixed-size, explicit layout.** Stored and wire structs have a known size, a known field order and no padding. A codec in another language must match that layout byte for byte.
- **Cache a derived value only when you can name its cost.** `mint_decimals` costs one byte and saves the frontend a fetch, so it's stored, and the field doc says so.
- **Reserve bytes for growth.** `reserved: [u8; 32]` lets a new field land without a migration.
- **Private fields, typed getters.** Getters turn storage types into native ones (`PodU64` to `u64`). Pure data carriers, like instruction data, keep public fields.
- **Conversions are `TryFrom`.** Byte to enum, Pod to `Option` - every fallible conversion takes the same shape and returns a real error type.

## Checks

- **One `check()` per account type.** Every rule for that account lives in one function, and optional `has_one`-style checks come in as `Option`s - fewer places to forget a check:

```rust
pub fn check(
    program_id: &Pubkey,
    account_info: &AccountInfo,
    expect_writable: bool,
    check_admin: Option<&AccountInfo>,
    check_mint: Option<&AccountInfo>,
    check_token: Option<&AccountInfo>,
) -> Result<&Vault, ProgramError>
```

  `check()` hands back what it loaded, so the caller never loads the account a second time.
- **Checks before effects.** Every handler runs all of its checks, then its effects. A `// ----------------------- CHECKS -----------------------` banner opens the checks, and the first transfer, write or close comes after the last check.
- **Re-derive everything the caller hands you.** A PDA, an owner, a mint - recompute it and compare. You can't trust the account list.
- **Check explicitly, even when a later step would fail anyway.** `tokens_to_lock > all_tokens` would fail in the transfer, but the explicit check gives a readable error.
- **Log both sides of every failed check,** expected first, actual second, then return:

```rust
if vault.key().ne(&expected_vault_key) {
    log!("Vault account has an invalid key {} != {}", &expected_vault_key, vault.key());
    return Err(ProgramError::InvalidAccountData);
}
```

- **Drill and extract.** Load an account inside a block and return only the value you need. The borrow ends at the closing brace, without a `drop()`:

```rust
let mint_decimals = {
    let mint = Mint::from_account_info(mint)?;
    mint.decimals()
};
```

## Errors

AGENTS.md sets the rule: every error is handled. Here's how.

- **Domain errors get a small enum with explicit codes.** Everything else uses the platform's built-in errors. Explicit numbers keep codes stable when variants are reordered - clients and tests match on them:

```rust
#[repr(u32)]
pub enum VaultError {
    InvalidInstruction = 0,
    InvalidInstructionData = 1,
    VaultLocked = 2,
}
```

- **Index with `.first()` / `.get()`, never `[i]`, on outside input.** `instruction_data[0]` panics on an empty buffer - `instruction_data.first().ok_or(VaultError::InvalidInstructionData)?` returns an error instead. The same goes for nested seed bytes: compare whole slices (`seed == expected_seed`), never byte by byte with an index.
- **Checked arithmetic returns an error.** `checked_add(..).ok_or(ProgramError::ArithmeticOverflow)?`. Use `saturating_*` only where clamping is the behavior you want, and say so in a comment.
- **Keep the cause.** `map_err(|error| anyhow!("failed to unpack token account: {error}"))` - a `|_e|` closure throws away the one detail that explains the failure.
- **"Not found" and "failed" are different results.** A missing token account is a zero balance. An RPC timeout is an error. One `catch` can't stand for both.
- **Required config fails at startup.** A missing env var stops the app with a clear message. A silent fallback (`RPC_URL || DEVNET_URL`) runs the wrong network.
- **Log, then return.** Every on-chain `Err` follows a `log!`, so the failure shows in the transaction logs. `.inspect_err(|error| log!(...))?` logs and propagates in one expression.

## Comments and docstrings

AGENTS.md covers the docstring contract and the comment shape, and `~/context/voice-guide.md` owns tone. This section covers what to document and where.

- **Every struct field gets a `///`:** what it is, then the cost or the reason. `/// How many decimals the token has - we could just load this from the mint, but it's nice to have around for frontend calculations at the cost of a byte`.
- **The why sits on the guard it explains,** and a security check names its attack: `// Fail initialization if already initialized - this stops re-init attacks`.
- **Map a new idea to a familiar one:** `// Optional admin check - this is like the has_one check in anchor`.
- **`unsafe` is documented twice.** Every `unsafe fn` gets a `/// # Safety` section with the caller's duty. Every `unsafe` block, call sites in the SDK included, gets a `// SAFETY:` line saying why the duty is met.
- **Section banners, one style in every language** - dashes both sides, name in caps: `// ----------------------- CHECKS -----------------------`. They split long handlers into Checks, then each effect (Create Vault, Transfer Tokens, Close Vault).
- **Account order above every account list,** so a reader can line the client up with the program: `// [vault, admin, mint, admin_token, vault_token, token_program, system_program]`.
- **A mirrored layout carries its source.** A JS codec for a Rust struct has the Rust struct pasted above it as a comment, and a test that fails when the two sizes drift.
- **A comment that names a rule is a promise.** "We always use checked arithmetic" sits above checked arithmetic, never above a plain `/`.
- **CLI `///` is the `--help` text** - one plain fragment per argument.
- **Comments in code explain this code.** Language basics ("this is the entrypoint", "add `crate::` to reach the parent") go in a tutorial or README.

## Tests

- **Integration tests run the real build artifact.** Solana tests load the compiled `.so` (`prefer_bpf(true)`), not a native processor - you test what you ship.
- **A fresh fixture per test.** Each test builds its own context, with no shared state and no ordering between tests.
- **Tests go through the SDK.** They build instructions and read accounts with the same functions users call, so the SDK gets tested for free.
- **Tests return `Result<()>` and use `?`.** Setup, helpers and fixtures follow the same no-`unwrap()` rule as shipped code.
- **Names say flow and outcome:** `test_lock_vault`, `test_lock_and_empty_vault_error_still_locked`.
- **A failure test asserts the exact error and the unchanged state.** `is_err()` alone passes on any failure, including the wrong one. Keep the harness error typed so the code survives to the assert (`custom_error_code` is a fixture helper):

```rust
let empty_vault_result = empty_vault(&mut fixture, &mint).await;
assert_eq!(custom_error_code(&empty_vault_result), Some(VaultError::VaultLocked as u32));
assert_eq!(get_token_balance(&mut fixture, &admin_ata).await?, tokens_to_mint - tokens_to_lock);
```

- **Test the boundary on both sides.** Unlock at `slots_to_lock` passes, and at `slots_to_lock - 1` fails.
- **After an action, assert every field it should have set,** plus balances before and after.
- **Unit tests sit in the same file** under `#[cfg(test)] mod tests`, table-driven where the cases are data (Pod round-trips).
- **Unused helpers get deleted.** `#![allow(dead_code)]` once hid a SOL-to-lamports conversion that divided instead of multiplied.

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

## Rust and Solana

- **pinocchio, no Anchor.** Accounts are `#[repr(C, packed)]` with every field 1-byte aligned (`PodU64`, `PodOption`), cast straight onto account bytes. If a field can't be 1-byte aligned, redesign the account.
- **No heap on-chain** - `no_allocator!()`.
- **The first instruction byte is the discriminator,** and each instruction-data struct holds it as its first field, so the SDK and the program agree on the bytes.
- **Destructure accounts with a slice pattern** and log the count on a mismatch:

```rust
let [vault, admin, mint, admin_token, vault_token, token_program, system_program] = accounts else {
    log!("Not enough keys, need 7, got {}", accounts.len());
    return Err(ProgramError::NotEnoughAccountKeys);
};
```

- **Store the canonical bump, derive it once.** Init runs `find_program_address` one time and stores the bump, so a client can't pick a non-canonical bump and open a second account for the same seeds. Every later instruction re-derives with `create_program_address` from the stored bump - `find_program_address` on every call costs compute units.
- **Signer seeds come from a plain function** that both instructions call, never a `macro_rules!`.
- **Close a PDA by moving its lamports directly and zeroing its data** - zeroed data blocks a same-transaction re-init from reading old state.
- **End every instruction with a success log** - explorers show it, and it confirms the handler ran to the end.
- **SDK builders bundle prerequisites.** `lock_vault_ix` returns `[Instruction; 2]`, an idempotent ATA create plus the program instruction, so a caller can't skip the setup.
- **CLI args parse with clap's `value_parser`** (a `Pubkey` arg is parsed once, in one place), and every arg that can come from the environment gets `env = "NAME"` and a line in `.example.env`.
- **When write-it-once and no-macros pull apart,** reach for a generic or a plain function first. If neither fits, keep the plain repeated code - four Pod integer types written out in full - and say so in one comment.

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

- **Private endpoints stay on the server.** The page asks our server for reads and submits, and only a public RPC reaches the browser. The browser signs, and the server sends and confirms.
- **Values cross the wire as JSON-safe types** - `BigInt` values and public keys travel as strings, rebuilt on the other side by one pair of `toJSON`/`fromJSON` functions.
- **Pure functions at module level, DOM updates at the edges.** Math like slot-to-time lives in one function, and the code that touches the page calls it.
- **Byte sizes are derived.** `new Uint8Array(LOCK_VAULT_IX_DATA_SIZE)`, where that constant sums the field sizes - never a bare `19`.
