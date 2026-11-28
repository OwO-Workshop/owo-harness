# Statusline

One line under the prompt: model, context fill, plan usage, and whether you're burning the week too fast.

    <model>·<effort> │ ctx <used%> <tokens> │ 5h <used%> ⟳<reset> │ 7d <used%> ⟳<reset> │ pace <±%>

For example:

    Big-Model 2·high │ ctx 27% 268k │ 5h 32% ⟳3h36m │ 7d 5% ⟳6d8h │ pace +4%

This is a spec, not a copy of the code. Build it as one executable file, `statusline.py`, following `~/context/harness/guides/programming.md`.

- **Standard library only:** Python stdlib, so there's nothing to pin.
- **Install:** step 6 of `~/context/harness/INSTALL.md` says where the file goes and how to wire it, from the status-line facts its Know your harness step found.
- **Requirement:** the harness must run a command for its status line.

## Input

The harness runs the script on every refresh and pipes one JSON object to stdin. The script reads only that object, prints one line and exits.

Eight inputs feed the segments. A `FIELDS` dict at the top of the script maps each name to a dotted path in the JSON - the install fills it from the JSON the harness pipes in, found in INSTALL.md's Know your harness step:

| Name | What it is |
|---|---|
| `model` | The model's display name |
| `effort` | The reasoning effort level |
| `context_used_percentage` | How full the context window is, 0 to 100 |
| `context_tokens` | The context window's size in tokens |
| `five_hour_used_percentage` | Share of the 5-hour plan window used, 0 to 100 |
| `five_hour_resets_at` | When the 5-hour window resets, epoch seconds |
| `seven_day_used_percentage` | Share of the 7-day plan window used, 0 to 100 |
| `seven_day_resets_at` | When the 7-day window resets, epoch seconds |

- **Missing:** an input is missing when its path is unmapped, isn't in the JSON, or holds a value that won't parse.
- **Rounding:** every percentage rounds to a whole number.

## Never crash

- A missing input drops or dims its own segment, as each segment below says. It never blanks the line.
- Empty stdin counts as an empty object, so it prints `? │ ctx -- │ plan n/a`.
- Anything else that goes wrong - JSON that won't parse, a top level that isn't an object, any exception - prints a dim `statusline` and exits 0.

## Segments

Segments are joined by a dim ` │ `.

**Model** - `<model>·<effort>`. The model in bold, `?` when missing. Then `·` and the effort, dim, left off when missing.

**Context** - `ctx <used%> <tokens>`. How full the context window is, coloured by the context scale, then its size in tokens, dim, left off when missing. With no percentage the whole segment is a dim `ctx --`.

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
- Reset countdown: the two largest units, the smaller left off when it's zero - `6d8h`, `6d`, `3h36m`, `3h`, `12m`, `<1m`. A reset already past is `now`.

## Usage cache

Every refresh with any plan-window input present also writes one row to `~/context/cache/usage.txt`. The system dashboard (`~/context/harness/tools/system-tui/`) reads it. The path names no harness, so it's the same file whichever agent runs.

- The row is tab-separated, then a newline: `epoch`, `5h %`, `5h reset`, `7d %`, `7d reset`, `pace`.
- `epoch` is now, in whole seconds.
- The resets are countdown strings (`3h36m`, `now`), in the reset countdown format.
- The percentages and pace are whole numbers.
- A missing value is an empty field.
- Create the folder if it's missing.
- Write a temp file beside the cache, then rename it over the old one, so a reader never sees half a row.
- Skip a failed write silently - the cache is a side channel, and the line still prints.

**Refresh:** the harness reruns the script about every 10 seconds, even while the session sits idle, so the countdowns and the cache stay current. How it's set is a fact from INSTALL.md's Know your harness step.

## Check

With `FIELDS` filled in, pipe a sample holding only a model (`Big-Model`), a context percentage (`27`) and context tokens (`268000`), at the harness's paths, through `NO_COLOR=1 statusline.py`. It prints:

    Big-Model │ ctx 27% 268k │ plan n/a

Then:

1. **Plan windows:** add the four plan-window inputs. Done when the full line prints and `~/context/cache/usage.txt` holds a fresh six-field row.
2. **Bad input:** pipe `not json`. Done when it prints `statusline` and exits 0.
3. **Live:** open a new session. Done when the line shows under the prompt.
