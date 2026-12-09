# Homebrew companions

Packs the five optional companions as prebuilt Apple Silicon (`aarch64-apple-darwin`) tarballs and renders their Homebrew formulas, so users install them from `OwO-Workshop/homebrew-owo` with no Rust toolchain. Binaries install off `$PATH` under `$(brew --prefix)/opt/<formula>/libexec/` and are invoked through the One-CLI (`owo monitor`, `owo ui harness`, `owo mcp --service harness`, `owo harness ...`):

    brew install OwO-Workshop/owo/owo-monitor        # tools/monitor -> libexec/owo-monitor (invoked via `owo monitor`)
    brew install OwO-Workshop/owo/control-panel      # tools/control-panel -> libexec/control-panel, page in $(brew --prefix)/share/control-panel/web (invoked via `owo ui harness`)
    brew install OwO-Workshop/owo/owo-harness-mcp    # tools/mcp -> libexec/owo-harness-mcp (invoked via `owo mcp --service harness`)
    brew install OwO-Workshop/owo/owo-statusline     # tools/statusline/statusline.py -> libexec/owo-statusline
    brew install OwO-Workshop/owo/owo-harness-macros # tools/macros -> libexec/macros/new-ticket.sh and libexec/macros/new-chat.sh

Each formula is standalone (no other `owo-*` formula, no `rust`), `arm64` and macOS only. They are prebuilt-binary formulas, not Homebrew `bottle do` bottles: real bottles must be built and committed by the tap's own CI, while these build next to the source.

## Files

| File | What it is |
|------|------------|
| `package-companions.sh` | `--version X.Y.Z --out DIR [--bin-dir DIR]`: builds `owo-monitor` and `control-panel` (`--release --locked`, `-C target-cpu=apple-m1`) unless `--bin-dir` names ready binaries, then writes `<name>-X.Y.Z-aarch64-apple-darwin.tar.gz`, `SHA256SUMS.txt` and `Formula/<name>.rb` into `DIR` |
| `formula/*.rb.tmpl` | One formula per companion; `{{VERSION}}` and `{{SHA256}}` are filled in per release |
| `test.sh` | Packs fake binaries and checks the tarballs and rendered formulas |
| `.github/workflows/release-companions.yml` | Runs the script on a `companions-v*` tag and publishes the release; a manual run is a dry run that keeps the files as a workflow artifact |

## Release

1. Bump the companion `Cargo.toml` versions (`tools/monitor/Cargo.toml`, `tools/control-panel/Cargo.toml`, `tools/mcp/Cargo.toml`) in sync and push an annotated tag matching that version: `git tag -a companions-vX.Y.Z -m "companions-vX.Y.Z" && git push origin companions-vX.Y.Z`. The `release-companions.yml` workflow signs and notarizes the companion binaries, publishes the tarballs, `SHA256SUMS.txt`, `.sigstore.json` bundles, and `Formula/*.rb` as that GitHub release after CI self-verification, and dispatches `bump-release` to `OwO-Workshop/homebrew-owo` (when `HOMEBREW_TAP_DISPATCH_TOKEN` is configured).
   A failed publish leaves a partial release: delete it and the tag, then push the tag again.
2. For any formula not updated via automated tap dispatch, open a PR in `OwO-Workshop/homebrew-owo` updating `Formula/*.rb` from the release artifacts; tap CI validates the formulas before merge.

## Check

    bash tools/homebrew/test.sh

Ends with `all checks passed`.
