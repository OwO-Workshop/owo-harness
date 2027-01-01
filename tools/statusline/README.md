# Statusline

One line under the prompt: model, context fill, plan usage, and whether you're burning the week too fast.

    <model>·<effort> │ ctx <used%> <tokens> │ 5h <used%> ⟳<reset> │ 7d <used%> ⟳<reset> │ pace <±%>

For example:

    Big-Model 2·high │ ctx 27% 268k │ 5h 32% ⟳3h36m │ 7d 5% ⟳6d8h │ pace +4%

Ships as one executable Python stdlib-only script, `statusline.py`, alongside automated regression tests in `test.sh`. Run `bash "$OWO_HOME/harness/tools/statusline/test.sh"` to verify it. The harness must run a command for its status line.

No Rust toolchain on Apple Silicon? `brew install OwO-Workshop/owo/owo-statusline` installs `libexec/owo-statusline` off `$PATH` (`tools/homebrew/README.md`).

Step 6 of `$OWO_HOME/harness/INSTALL.md` says how to wire `$OWO_HOME/harness/tools/statusline/statusline.py`.

## Input

The harness reruns the script about every 10 seconds, even while the session sits idle, so the countdowns and the cache stay current. Each run reads only the one JSON object on stdin, prints one line and exits.

Eight inputs feed the segments. A `FIELDS` dict at the top of `statusline.py` maps each name to a dotted path in that JSON (defaulting to Claude Code's payload keys, and overridable via `OWO_STATUSLINE_FIELDS_JSON` for any other harness):

| Name | What it is |
|---|---|
| `model` | The model's display name |
| `effort` | The reasoning effort level |
| `context_used_percentage` | How full the context window is, 0 to 100 |
| `context_tokens` | Active tokens in the context window (defaults to `context_window.current_usage`, falling back to `context_window.total_input_tokens` only when `current_usage` is absent) |
| `five_hour_used_percentage` | Share of the 5-hour plan window used, 0 to 100 |
| `five_hour_resets_at` | When the 5-hour window resets, epoch seconds |
| `seven_day_used_percentage` | Share of the 7-day plan window used, 0 to 100 |
| `seven_day_resets_at` | When the 7-day window resets, epoch seconds |

An input is missing when its path is unmapped, isn't in the JSON, or holds a value that won't parse. Every percentage rounds to a whole number.

## Never crash

A missing input drops or dims only its own segment, as each segment below says, and the rest of the line still prints. Empty stdin counts as an empty object, so it prints `? │ ctx -- │ plan n/a`.

Anything else that goes wrong - JSON that won't parse, a top level that isn't an object, any exception - prints a dim `statusline` and exits 0.

## Segments

Segments are joined by a dim ` │ `.

**Model** - `<model>·<effort>`. The model in bold, `?` when missing. Then `·` and the effort, dim, left off when missing.

**Context** - `ctx <used%> <tokens>`. How full the context window is, coloured by the context scale, then the active tokens in it, dim, left off when missing. With no percentage the whole segment is a dim `ctx --`. By default, `context_tokens` reads `context_window.current_usage` (summing valid non-negative integer `input_tokens`, `cache_creation_input_tokens`, and `cache_read_input_tokens` when it is an object, or accepting a scalar integer; an explicit `current_usage: null` after `/compact` omits the token count cleanly), falling back to `context_window.total_input_tokens` only when `current_usage` is absent. Custom `OWO_STATUSLINE_FIELDS_JSON` overrides are respected without fallback.

**Plan windows** - `5h <used%> ⟳<reset>` and `7d <used%> ⟳<reset>`. The share of each window used, coloured by the window scale, then a dim `⟳` and the time until it resets. The reset is left off when it's missing or already past. A window with no percentage drops out.

**Pace** - `pace <±%>`. Whether the 7-day window is being spent faster than an even burn:

    elapsed = clamp(7 days - (seven_day_resets_at - now), 0, 7 days)
    pace    = round(elapsed / 7 days × 100 - seven_day_used_percentage)

`+` is room to spend, `-` is burning faster than an even pace, and zero shows as `±0%`. It drops out when either 7-day input is missing.

**Plan n/a** - when both windows and pace drop out (no plan limits from the harness or the account), the three collapse to one dim `plan n/a`.

## Colours

ANSI SGR codes: green, yellow, red and bold red for the scales, bold and dim for the labels above. Any non-empty `NO_COLOR` prints plain text.

| Scale | Green | Yellow | Red | Bold red |
|---|---|---|---|---|
| Context % | under 60 | 60 to 79 | 80 to 89 | 90 and up |
| Plan window % | under 50 | 50 to 79 | 80 to 89 | 90 and up |
| Pace | above -5 | -5 to -14 | -15 and below | - |

## Formats

- Tokens: under 1,000 as is (`999`), then whole thousands, rounded (`268k`), then millions to one decimal (`1.2M`).
- Reset countdown: the two largest units, floored, the smaller left off when it's zero - `6d8h`, `6d`, `3h36m`, `3h`, `12m`, `<1m`. A reset already past is `now`, used only in the usage cache.

## Usage cache (Pillar 1 offline fallback)

Every run with any plan-window input present also writes one row to `$OWO_HOME/cache/usage.txt`. When `owod` is running, `owo-harness-mcp` ingests this cache and publishes live plan-usage metrics to `owod`'s brokered `StateTable` (`state.publish`) for `OwO Mux`, `OwO Terminal`, and `owo ui`. `$OWO_HOME/cache/usage.txt` serves as the Pillar 1 offline fallback read directly by OwO Monitor (`$OWO_HOME/harness/tools/monitor/`) when `owod.sock` is absent or stopped. The path names no harness, so every agent shares it.

The row is tab-separated, then a newline: `epoch`, `5h %`, `5h reset`, `7d %`, `7d reset`, `pace`. `epoch` is now, in whole seconds. The resets are in the reset countdown format. The percentages and pace are whole numbers. A missing value is an empty field.

The script creates `$OWO_HOME/cache/` with mode `0700` if missing (refusing symlinked cache directories fail-closed), writes atomically via `mkstemp` (`0600`) in the cache directory, and renames it over `usage.txt` so a reader never sees half a row. Failed cache writes are skipped silently so the status line still prints.

## Check

Run the automated test suite:

    bash "$OWO_HOME/harness/tools/statusline/test.sh"

Done when it ends with `all checks passed`, and opening a new session shows the line under the prompt and populates `$OWO_HOME/cache/usage.txt` once plan limits are present.

## Uninstall

Remove the status line setting that points at `$OWO_HOME/harness/tools/statusline/statusline.py`, then delete `$OWO_HOME/cache/usage.txt`. Done when a new session shows no status line.
