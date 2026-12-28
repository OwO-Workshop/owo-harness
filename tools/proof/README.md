# proof

Packages command transcripts, fail-closed negative tests, and attachments into a self-contained, strict-CSP-safe FigJam-styled HTML Proof Artifact (`RULE-049`, `PROG-025`) and opens it via `tools/artifact/artifact.sh` (`RULE-047`). Python 3.9+ stdlib only (works with macOS `/usr/bin/python3`).

## Usage

```sh
tools/proof/proof.py \
  --title "<title>" \
  [--summary "<text-or-file>"] \
  [--run "<label>=<cmd>"]... \
  [--expect-fail "<label>=<cmd>"]... \
  [--attach "<label>=<path>"]... \
  [--out <html-path>] \
  [--no-open]
```

## Flags

| Flag | Required | What it does |
|---|---|---|
| `--title <text>` | yes | Artifact title (also used to derive the default filename under `$OWO_HOME/artifacts/`) |
| `--summary <text-or-file>` | no | Summary sticky note; if the value is an existing regular file, reads UTF-8 text from it, otherwise uses the literal string |
| `--run "<label>=<cmd>"` | no (repeatable) | Runs `<cmd>` (60s timeout), records command, exit code, duration, git SHA, and escaped stdout/stderr; exit `0` is `PASS`, nonzero or timeout is `FAIL`. At least one `--run` or `--expect-fail` is required. |
| `--expect-fail "<label>=<cmd>"` | no (repeatable) | Proves a fail-closed boundary: a real nonzero exit is `PASS`. Exit `0`, timeout, `126`, `127`, or a signal crash is `FAIL`. |
| `--expect-fail-status "<label>=<code>"` | no (repeatable) | Requires the matching `--expect-fail` label to exit with `code`. |
| `--attach "<label>=<path>"` | no (repeatable) | Embeds a file by extension: `.json` pretty-printed and secret-scrubbed, `.png`/`.jpg`/`.jpeg`/`.webp` as base64 `data:` URI, `.svg` inline-embedded, other files escaped in `<pre>` |
| `--out <html-path>` | no | Explicit output HTML path (defaults to `$OWO_HOME/artifacts/<safe-name>.html`) |
| `--no-open` | no | Writes the HTML file and prints its path without invoking `tools/artifact/artifact.sh` |

## Secret scrubbing & safety

- All captured stdout, stderr, titles, summaries, and text attachments are sanitized with `html.escape(..., quote=True)`.
- JSON attachments and JSON command outputs redact values of keys matching `key|token|password|authorization|secret` (case-insensitive) to `[REDACTED]` (`PROG-081`).
- Generated HTML contains zero external network fetches and passes `tools/artifact/artifact.sh` with `strict_csp = true`.
- Exit code is `0` when at least one check ran, all `--run` and `--expect-fail` checks pass, and `artifact.sh` succeeds; `2` on invalid arguments; and `1` when any check or I/O step fails, including a vacuous `0/0` run (the HTML artifact is still written so failures can be inspected). Empty runs never render a `PASS` badge.

## Example

```sh
tools/proof/proof.py \
  --title "Ticket 80 Proof" \
  --summary "Verified proof runner CLI, secret scrubbing, and strict_csp acceptance." \
  --run "unit-tests=bash tools/proof/test.sh" \
  --expect-fail "reject-empty-title=tools/proof/proof.py --title '' --no-open" \
  --attach "sim-summary=reports/sim.json" \
  --attach "ui-shot=reports/screen.png"
```

## Install, check & uninstall

`tools/proof/proof.py` ships executable in this repo with no build step and no third-party dependencies.

- Check: `bash tools/proof/test.sh` ends with `all checks passed` (uses a throwaway `HOME` and fake opener).
- Uninstall: no system files are installed; remove the repo clone or plugin to uninstall.
