# proof

Packages command transcripts, fail-closed negative tests, and attachments into a self-contained, strict-CSP-safe FigJam-styled HTML Proof Artifact (`RULE-049`, `PROG-025`) and opens it via `tools/artifact/artifact.sh` (`RULE-047`). Python 3.9+ stdlib only (works with macOS `/usr/bin/python3`).

## Usage

```sh
tools/proof/proof.py \
  --title "<title>" \
  [--summary "<text-or-file>"] \
  [--run "<label>=<cmd>"]... \
  [--expect-fail "<label>=<cmd>"]... \
  [--expect-match "<label>=<regex>"]... \
  [--allow-zero-tests <label>]... \
  [--claim "<scoped claim>"]... \
  [--disproof "<observation that would refute claim>"]... \
  [--condition "<KEY>=<VALUE>"]... \
  [--substitution "<SIM>=<REAL>"]... \
  [--unverified "<gap + missing observation>"]... \
  [--attach "<label>=<path>"]... \
  [--out <html-path>] \
  [--no-open]
```

## Flags

| Flag | Required | What it does |
|---|---|---|
| `--title <text>` | yes | Artifact title (also used to derive the default subfolder under `$OWO_HOME/artifacts/`) |
| `--summary <text-or-file>` | no | Summary sticky note; if the value is an existing regular file, reads UTF-8 text from it, otherwise uses the literal string |
| `--run "<label>=<cmd>"` | no (repeatable) | Runs `<cmd>` (60s timeout), records command, exit code, duration, git provenance, and escaped stdout/stderr; exit `0` is `PASS`, nonzero or timeout is `FAIL`. At least one `--run` or `--expect-fail` is required. Zero-executed test output fails closed unless `--allow-zero-tests` names the label. |
| `--expect-fail "<label>=<cmd>"` | no (repeatable) | Planted-fault negative control: a real nonzero exit is `PASS`. Exit `0`, timeout, `126`, `127`, or a signal crash is `FAIL`. Use this to prove a boundary still rejects the fault (empty title, missing command, leaked secret). |
| `--expect-fail-status "<label>=<code>"` | no (repeatable) | Requires the matching `--expect-fail` label to exit with `code`. |
| `--expect-match "<label>=<regex>"` | no (repeatable) | Requires the named `--run` or `--expect-fail` output to match `regex` (`re.search` on combined stdout/stderr). |
| `--allow-zero-tests <label>` | no (repeatable) | Permits the named check to pass when its output matches a zero-test marker such as `running 0 tests`, `collected 0 items`, `0 passed, 0 failed`, `Executed 0 tests`, or `[no tests to run]`. |
| `--claim "<text>"` | no (repeatable) | Renders a scoped claim card at the top of the HTML report. |
| `--disproof "<text>"` | no (repeatable) | Renders the observation that would refute the claim. |
| `--condition "<KEY>=<VALUE>"` | no (repeatable) | Records a tested condition card. |
| `--substitution "<SIM>=<REAL>"` | no (repeatable) | Records that `SIM` replaced the real boundary `REAL`. |
| `--unverified "<text>"` | no (repeatable) | Records a remaining gap and the missing observation. |
| `--attach "<label>=<path>"` | no (repeatable) | Embeds a file by extension: `.json` pretty-printed and secret-scrubbed, `.png`/`.jpg`/`.jpeg`/`.webp` as base64 `data:` URI, `.svg` as a sandboxed `<img src="data:image/svg+xml;base64,...">`, other files escaped in `<pre>` |
| `--out <html-path>` | no | Explicit output HTML path (defaults to `$OWO_HOME/artifacts/<safe-name>/index.html`) |
| `--no-open` | no | Writes the HTML file and prints its path without invoking `tools/artifact/artifact.sh` |

## Secret scrubbing & safety

- All captured stdout, stderr, titles, summaries, and text attachments are sanitized with `html.escape(..., quote=True)`.
- JSON attachments and JSON command outputs use camelCase/snake_case/kebab-case token-boundary matching (`is_secret_key`) to redact credential keys (`key`, `token`, `password`, `passwd`, `passphrase`, `authorization`, `secret`, `cookie`, `bearer`, `*_token`/`*Token`, `*_password`/`*Password`, `*_passwd`, `*_passphrase`, `*_secret`/`*Secret`, `*_authorization` / `authorization_header`, credential-modified `*_key`/`*_keys`/`*_tokens` such as `api`, `access`, `secret`, `private`, `signing`, `encryption`, `auth`, `ssh`, `master`, `client`, and qualified forms like `aws_access_key_id`, `private_key_pem`, `password_hash`, `secret_key_base`, `x-apikey`) to `[REDACTED]` (`PROG-081`), while preserving benign telemetry/decision keys (`decision_key`, `key_metric`, `token_budget`, `authorization_model`, `key_risk`, `input_tokens`, `request_key`, `key_value`).
- `scrub_plain_text()` runs on every surviving JSON string value and key as well as non-JSON stdout/stderr and text attachments, redacting PEM private-key blocks, Bearer tokens, API-key assignments, and credential prefixes without corrupting JSON structure.
- SVG attachments that contain `<script>` fail closed. Safe SVGs render through an `<img>` data URI so markup cannot enter the HTML DOM.
- The header records the full 40-character `HEAD` SHA, an amber `DIRTY WORKTREE` badge when `git status --porcelain` is nonempty, and host OS/release/arch plus the Python version.
- Generated HTML contains zero external network fetches, zero `<script>` tags, and passes `tools/artifact/artifact.sh` with `strict_csp = true`.
- Exit code is `0` when at least one check ran, all `--run` and `--expect-fail` checks pass, and `artifact.sh` succeeds; `2` on invalid arguments; and `1` when any check or I/O step fails, including a vacuous `0/0` run or a zero-test filter trap (the HTML artifact is still written so failures can be inspected). Empty runs never render a `PASS` badge.

## Planted-fault negative controls

`--expect-fail` is the negative-control switch. Pair a passing `--run` with a command that must fail:

```sh
tools/proof/proof.py \
  --title "Filter trap control" \
  --claim "A misspelled test filter cannot render PASS" \
  --disproof "proof.py exits 0 on 'running 0 tests'" \
  --run "suite=bash tools/proof/test.sh" \
  --expect-fail "zero-test-trap=python3 tools/proof/proof.py --title trap --run 'miss=printf \"running 0 tests\\n\"' --no-open --out /tmp/trap.html" \
  --unverified "Windows runner not executed"
```

A green `--expect-fail` card means the planted fault was rejected. Exit `126`/`127` still fails the proof, so a missing negative-control command cannot look like a successful rejection.

## Example

```sh
tools/proof/proof.py \
  --title "Ticket 80 Proof" \
  --summary "Verified proof runner CLI, secret scrubbing, and strict_csp acceptance." \
  --claim "proof.py records a real test run and scrubs secrets" \
  --disproof "plain-text tokens appear unredacted in the HTML" \
  --condition "suite=tools/proof/test.sh" \
  --run "unit-tests=bash tools/proof/test.sh" \
  --expect-match "unit-tests=all checks passed" \
  --expect-fail "reject-empty-title=tools/proof/proof.py --title '' --no-open" \
  --attach "sim-summary=reports/sim.json" \
  --attach "ui-shot=reports/screen.png"
```

## Install, check & uninstall

`tools/proof/proof.py` ships executable in this repo with no build step and no third-party dependencies.

- Check: `bash tools/proof/test.sh` ends with `all checks passed` (uses a throwaway `HOME` and fake opener).
- Uninstall: no system files are installed; remove the repo clone or plugin to uninstall.
