# Homebrew companions

Packs the four optional companions as prebuilt Apple Silicon (`aarch64-apple-darwin`) tarballs and renders their Homebrew formulas, so users install them from `OwO-Workshop/homebrew-owo` with no Rust toolchain. Binaries install off `$PATH` under `$(brew --prefix)/opt/<formula>/libexec/` and are invoked through the One-CLI (`owo monitor`, `owo ui harness`, `owo harness ...`):

    brew install OwO-Workshop/owo/owo-monitor        # tools/monitor -> libexec/owo-monitor (invoked via `owo monitor`)
    brew install OwO-Workshop/owo/control-panel      # tools/control-panel -> libexec/control-panel, page in $(brew --prefix)/share/control-panel/web (invoked via `owo ui harness`)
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

1. Push an annotated tag above the tap's current version (its source-built `owo-monitor` is 0.1.0, so start at 0.2.0): `git tag -a companions-v0.2.0 -m "companions-v0.2.0" && git push origin companions-v0.2.0`. The workflow publishes the tarballs, `SHA256SUMS.txt`, `.sigstore.json` bundles, and `Formula/*.rb` as that release after CI self-verification.
   A failed publish leaves a partial release: delete it and the tag, then push the tag again.
2. Copy the release's `*.rb` files into the tap's `Formula/` in a PR there, and update the tap README's product table (`owo-monitor` no longer carries `statusline.py`); its CI runs `brew style`, `brew audit` and `scripts/audit-tap.sh`.

## Check

    bash tools/homebrew/test.sh

Ends with `all checks passed`.
