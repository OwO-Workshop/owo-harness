---
status: accepted
---

# Native-First Rule and override vetting gate for owo-harness

`owo-harness` adopts a **Native-First Rule** across its hook guards, CLI companions, configuration parsers, and all executable scripts under `libexec/` and `templates/repo/`: canonical `owo-spec/ui-kit` primitives, standard-library parsers (such as Python `tomllib`), and tracked Python modules are the default. Bespoke wrappers, shadow token aliases, inline Python blobs hidden inside shell scripts, and hand-rolled TOML parsers are exceptions of last resort. This ADR establishes a mandatory vetting gate for every future override and hard, non-increasing CI ratchet ceilings so existing debt only ratchets downward.

## Mandatory Override Vetting Checklist

Every Ticket and PR that introduces a local UI wrapper, CSS token alias, inline script blob (including in `libexec/` or `templates/repo/`), or custom parser **must** answer these four questions in its plan or PR description before implementation or merge:

1. **Native capability:** Does `owo-spec/ui-kit`, the host runtime (`OwOUI`), or the language standard library (`tomllib`, etc.) already provide this natively?
2. **Upstream fix:** Can we extend or fix `owo-spec` or the shared library instead of duplicating it locally?
3. **Shadow state / hidden code:** Does this add a second source of truth or embed unchecked code (e.g., inline Python in `.sh`) outside static analysis? *(Default decision: **reject**.)*
4. **Live proof:** What automated test in `scripts/ci.sh` proves the behavior end to end?

## Hard Ratchet Ceilings

`python3 scripts/check-override-ratchet.py` (backed by `scripts/override-ceiling.json`) enforces three non-increasing ceilings in CI, while the vetting checklist above governs all executable scripts under `libexec/` and `templates/repo/`. Whenever a change reduces a count, the ceiling must be ratcheted down in the same PR:

- **`tools/monitor/src/main.rs` LOC:** Non-increasing total line ceiling (baseline: `3128`; current ceiling: `1127`, below the original `<= 1300` target via module decomposition into `config.rs`, `snapshot.rs`, `ui.rs`).
- **Inline Python in production executable scripts:** Non-increasing total inline Python LOC ceiling across every production executable script, including extensionless `libexec/*` files such as `libexec/owo-sync`. Test scripts (`test*.sh`, `test.sh`) stay out of the scan. Remaining counted debt is pinned in `scripts/override-ceiling.json` (currently `tools/artifact/artifact.sh` and `tools/lib/owo-mux.sh`). Extracted modules live under `libexec/lib/`, `scripts/lib/`, and `templates/repo/` and are covered by `scripts/ci.sh --check-python`. Target remains `0`.
- **Closed hand-rolled TOML parser allowlist:** `hand_rolled_toml_parser_allowlist` is empty. Detection covers `strip_toml_comment`, `strip_inline_comment`, `parse_toml_*`, `parse_harness_toml`, `extract_*toml*`, and `extract_*settings*` in Rust, plus hand-rolled shell parsers that do not import `tomllib`. Native wrappers around the `toml` crate or `tomllib` are the required replacement. Adding any new hand-rolled parser file requires an accepted ADR.

## Considered Options

- **Advisory review checklist without CI enforcement:** Low friction to adopt, but manual checklists erode under parallel agent and human iteration and fail to stop gradual LOC and duplication creep.
- **Immediate hard ban without incremental waves:** Would block unrelated fixes while the existing monoliths and inline guards are refactored cleanly across Waves 1–3.

## Consequences

- CI fails closed on any ceiling or allowlist breach and emits ratchet-down hints whenever counts drop so technical debt only moves downward.
- Inline Python in production executable scripts cannot grow and is driven to zero so `scripts/ci.sh --check-python` covers 100% of extracted modules, and executable scripts under `libexec/` and `templates/repo/` cannot bypass the vetting gate to embed unchecked inline blobs.
- New hand-rolled TOML parsers or duplicated UI-kit controllers cannot land silently.
- `tools/proof/proof.py` fails closed on a vacuous `0/0` run and on `--expect-fail` setup failures (`126`, `127`, signal crashes).
