# Statusline

One line under the prompt: model, context fill, plan usage, and whether you're burning the week too fast.

    Opus 5.5·xhigh │ ctx 27% 268k │ 5h 32% ⟳3h36m │ 7d 5% ⟳6d8h │ pace +4%

`statusline.py` sits beside this file. It's Python standard library only - no packages to pin - and it never crashes: bad input prints `statusline`, a missing field drops or dims its segment.

## Segments

The harness pipes a JSON object on stdin each refresh. Every segment reads that object and nothing else.

| Segment | Field(s) | Shows |
|---|---|---|
| `Opus 5.5·xhigh` | `model.display_name`, `effort.level` | Model, then reasoning effort (dim). Effort is left off when absent. |
| `ctx 27% 268k` | `context_window.used_percentage`, `context_window.total_input_tokens` | How full the context window is, then its size in tokens. `ctx --` when unknown. |
| `5h 32% ⟳3h36m` | `rate_limits.five_hour.used_percentage`, `.resets_at` (epoch seconds) | Share of the 5-hour plan window used, then time until it resets. |
| `7d 5% ⟳6d8h` | `rate_limits.seven_day.*` | The same for the 7-day window. |
| `pace +4%` | `rate_limits.seven_day.*` | Elapsed share of the 7-day window minus the share used. `+` is room to spend, `-` is burning faster than an even pace. |

`rate_limits` only exists on subscription plans (Claude Pro/Max). Without it the three plan segments collapse to a dim `plan n/a`.

Colours: context goes yellow at 60%, red at 80%, bold red at 90%. The plan windows go yellow at 50%, red at 80%, bold red at 90%. A negative pace goes yellow below -5%, red below -15%. Set `NO_COLOR=1` for plain text.

## Usage cache

Each refresh that carries `rate_limits` also writes one tab-separated row to `~/.claude/statusline/usage.txt`: `epoch, 5h %, 5h reset, 7d %, 7d reset, pace`. The system-tui CLAUDE panel (`~/context/tools/system-tui/`) reads it. The file is written atomically (temp file plus rename), and a failed write is skipped silently.

## Install - Claude Code

1. Copy the script into place:

        mkdir -p ~/.claude/statusline
        cp ~/context/tools/statusline/statusline.py ~/.claude/statusline/statusline.py
        chmod +x ~/.claude/statusline/statusline.py

2. Read `~/.claude/settings.json`. If it already has a `statusLine`, ask the user before replacing it. Otherwise merge this in, keeping every other key, with the absolute path spelled out (`~` isn't expanded everywhere):

    ```json
    "statusLine": {
      "type": "command",
      "command": "/Users/<you>/.claude/statusline/statusline.py",
      "refreshInterval": 10
    }
    ```

    `refreshInterval` is in seconds. It keeps the reset countdowns and the usage cache current while the session sits idle.

Check: pipe a sample through it and get the line back.

    echo '{"model":{"display_name":"Opus"},"context_window":{"used_percentage":27,"total_input_tokens":268000}}' | NO_COLOR=1 ~/.claude/statusline/statusline.py

prints `Opus │ ctx 27% 268k │ plan n/a`. Then open a new session and the line shows under the prompt.

## Other harnesses

The script is tied to Claude Code's JSON shape, not to Claude Code. A harness that runs a command for its status line and pipes JSON in can use it, if you map its fields onto the names in the Segments table - a short wrapper that rewrites the JSON is enough. A harness with no command hook can't run it. Segments whose fields don't exist simply drop out.
