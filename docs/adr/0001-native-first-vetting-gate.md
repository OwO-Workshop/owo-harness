---
status: accepted
---

# Native-First Rule and override vetting gate for owo-harness

`owo-harness` adopts a **Native-First Rule** across its control-panel UI, hook guards, CLI companions, and configuration parsers: canonical `owo-spec/ui-kit` primitives, standard-library parsers (such as Python `tomllib`), and tracked Python modules are the default. Bespoke wrappers, shadow token aliases, inline Python blobs hidden inside shell scripts, and hand-rolled TOML parsers are exceptions of last resort. This ADR establishes a mandatory vetting gate for every future override and hard, non-increasing CI ratchet ceilings so existing debt only ratchets downward.

## Mandatory Override Vetting Checklist

Every Ticket and PR that introduces a local UI wrapper, CSS token alias, inline script blob, or custom parser **must** answer these four questions in its plan or PR description before implementation or merge:

1. **Native capability:** Does `owo-spec/ui-kit`, the host runtime (`OwOUI`), or the language standard library (`tomllib`, etc.) already provide this natively?
2. **Upstream fix:** Can we extend or fix `owo-spec` or the shared library instead of duplicating it locally?
3. **Shadow state / hidden code:** Does this add a second source of truth or embed unchecked code (e.g., inline Python in `.sh`) outside static analysis? *(Default decision: **reject**.)*
4. **Live proof:** What automated test in `scripts/ci.sh` proves the behavior end to end?

## Hard Ratchet Ceilings

`python3 scripts/check-override-ratchet.py` (backed by `scripts/override-ceiling.json`) enforces five non-increasing ceilings in CI. Whenever a change reduces a count, the ceiling must be ratcheted down in the same PR:

- **`tools/monitor/src/main.rs` LOC:** Non-increasing total line ceiling (baseline: `3128`; target: `<= 1300` via module decomposition into `config.rs`, `snapshot.rs`, `ui.rs`).
- **`tools/control-panel/web/theme.js` LOC:** Non-increasing total line ceiling (baseline: `184`; target: `<= 70` by delegating to `window.OwOUI`).
- **`tools/control-panel/web/shared.css` LOC:** Non-increasing total line ceiling (baseline: `118`; target: remove the 30 redundant `:root` aliases and use canonical `--owo-*` tokens directly).
- **Inline Python in hook guard shell scripts (`scripts/secret-guard.sh`, `scripts/git-guard.sh`):** Non-increasing total inline Python LOC ceiling (baseline: `2060`; **target: `0`** by extracting tracked `scripts/lib/*.py` modules covered by `scripts/ci.sh --check-python`).
- **Closed hand-rolled TOML parser allowlist:** Only explicitly allowlisted files (`tools/artifact/artifact.sh`, `tools/mcp/src/security.rs`, `tools/monitor/src/main.rs`) may contain hand-rolled TOML parsers. Adding any new file requires an accepted ADR; retiring one removes it from the allowlist.

## Considered Options

- **Advisory review checklist without CI enforcement:** Low friction to adopt, but manual checklists erode under parallel agent and human iteration and fail to stop gradual LOC and duplication creep.
- **Immediate hard ban without incremental waves:** Would block unrelated fixes while the existing monoliths and inline guards are refactored cleanly across Waves 1–3.

## Consequences

- CI fails closed on any ceiling or allowlist breach and emits ratchet-down hints whenever counts drop so technical debt only moves downward.
- Inline Python in hook guards cannot grow and is driven to zero so `scripts/ci.sh --check-python` covers 100% of guard code.
- New hand-rolled TOML parsers or duplicated UI-kit controllers cannot land silently.
