# system-tui

A full-screen terminal dashboard for a macOS dev machine: CPU, memory, memory by process, disks, disk by project, per-process network, live Claude Code sessions and Claude plan usage. It holds the Mac awake while it runs. The binary is `monitor`, symlinked as `system-tui`.

This is a spec, not a copy of the code. Build it as one Rust crate with one `src/main.rs`, under `~/context/programming-guide.md`.

## Crate

```toml
[package]
name = "monitor"
version = "0.1.0"
edition = "2024"

[dependencies]
crossterm = "=0.29.0"
ratatui = "=0.30.2"
sysinfo = "=0.39.6"
```

`rust-toolchain.toml`: `[toolchain]` with `channel = "1.99.0"`. Commit `Cargo.lock`.

Those three crates are the whole tree. Everything else goes through the standard library or a shell command:

- JSON transcripts are parsed by an embedded `python3 -c` script that prints tab-separated rows, so the crate carries no JSON dependency.
- Network bytes come from `nettop`, project sizes from `du`, the timezone from `date +%z`, and keep-awake from `caffeinate`.

## Layout

```
┌ CPU ──────────────┐┌ CLAUDE SESSIONS ──┐
├ MEMORY ───────────┤│                   │
├ MEMORY BY PROCESS ┤├ NETWORK ──────────┤
│                   ││                   │
├ STORAGE ┬ DISK BY PROJECT ┬ CLAUDE ────┤
└─────────┴─────────────────┴────────────┘
 hint line                    [  ●     ] 14:02:11
```

- Rows: the body fills, the bottom row is 10 tall, and the footer is 1.
- Body: two 50% columns. The left column stacks CPU (core count + 4 tall), MEMORY (5) and MEMORY BY PROCESS (fills, at least 4). The right column splits 50/50 into CLAUDE SESSIONS over NETWORK.
- Bottom: STORAGE, DISK BY PROJECT and CLAUDE, a third each.
- Every panel is a bordered block with its title in caps.

## Loop and keys

- Start-up: spawn `caffeinate -dimsu -w <own pid>` (it exits with us), then start the three background workers.
- Main loop: refresh sysinfo CPU, memory, processes and disks once a second. Draw every pass, then poll input for 250 ms.
- `q` or `Esc` (key press only) quits. There are no other keys.
- Shared state is one `Arc<Mutex<_>>` per worker. The UI clones it out before drawing. A poisoned lock is recovered with `PoisonError::into_inner` - there's no `unwrap()` anywhere.

## Panels

Shared look: a load colour is green under 60%, yellow under 85% and red above. A text bar is `█` filled and `·` empty. Gauges are ratatui `Gauge`s in the load colour, with the label drawn inside.

**CPU** - a gauge for global usage (`  12.3% total`), then one line per core: index (3 wide), a 20-cell bar in the load colour, and the percent.

**MEMORY** - two gauges, `RAM  <used> / <total>` and `SWAP <used> / <total>`.

**MEMORY BY PROCESS** `(of <total RAM>)` - resident memory summed by process name (first 24 chars), biggest first, as many rows as fit. A row is the name (20 wide), a 12-cell bar of `percent × 3` (so a third of RAM fills it), the bytes and the percent. Summing RSS double counts shared pages, which is close enough to see who's eating the RAM.

**CLAUDE SESSIONS** `<n> active (30m)` - a table with columns WHERE (16, magenta), CTX (6), AGE (5) and WORKING ON (fills), sorted by AGE, freshest first. A worker re-reads every 15 s:

- Source: every `~/.claude/projects/*/*.jsonl` modified in the last 30 minutes.
- WORKING ON: the first `type: "user"` line within the first 40 lines whose text doesn't start with `<` (that skips slash-command wrappers). `message.content` is either a string or a list of `{text}` parts. Whitespace is collapsed and the text cut to 150 chars.
- CTX: read the last 64 KB and walk back to the newest line with `message.usage`. Take `usage.iterations[-1]` if present, else `usage` itself, and sum `input_tokens + cache_creation_input_tokens + cache_read_input_tokens`. Show it as `149k`.
- WHERE: the last path part of that line's `cwd`. AGE is seconds since the file last changed.
- The python script prints `age\tctx\tcwd\tlabel` per session. Rust drops any row with fewer than 4 fields or a number that doesn't parse.

**NETWORK** `↓<total in>  ↑<total out>` - one row per process moving more than 512 B/s, sorted by total rate. Columns: PROCESS (at least 10), PID (7), CPU% (6), MEM (9), NET IN (11), NET OUT (11), with a bold cyan header.

- A worker runs `nettop -P -L 1 -x -J bytes_in,bytes_out` every 2 s. Rows look like `Google Chrome H.1804,34156099,1198683,`: the PID follows the last `.` of the first field, and unparseable rows are skipped. A rate is the saturating byte delta between two samples over the elapsed time.
- AI processes show in magenta. A process counts as AI when its lowercase name plus executable path contains any of: `ollama llama claude chatgpt openai anthropic copilot cursor "lm studio" lmstudio mlx whisper stable-diffusion comfyui vllm koboldcpp gemini perplexity codeium tabnine huggingface torch tensorflow onnx diffusion langchain aider gpt4 gpt-4 llm`. The first 6 argv entries join the match only for interpreters (`python node bun deno uv ruby java electron`) - otherwise every shell started from an AI tool's folder would match.

**STORAGE** - one gauge per mount point, skipping repeats and disks with zero size, as many as fit. The label is the mount point (22 chars), then `<used> / <total>`.

**DISK BY PROJECT** `(~/<PROJECT_ROOT>)` - project folders under one root, biggest first. A row is the path relative to the root (20 wide), a blue 12-cell bar relative to the biggest project, and its size. It shows `scanning…` until the first result lands.

- `const PROJECT_ROOT: &str` is relative to `$HOME`. Ask the user where they keep code, and default to `code`.
- A worker walks the root at most 3 levels deep and skips dot-folders. A folder holding `.git`, `context`, `docs` or `CLAUDE.md` is a project, and the walk stops there, so a repo's own `docs/` never splits off. Other folders are walked through.
- Size all projects in one `du -s -k <paths…>` call. Rescan every 30 minutes - a cold scan of a large tree takes minutes.

**CLAUDE** - plan usage read from `~/.claude/statusline/usage.txt`, which the statusline writes (`~/context/tools/statusline/`). The row is `epoch\t5h %\t5h reset\t7d %\t7d reset\tpace`.

- Re-read at most every 10 s and keep the last good row. A row needs all 6 fields, and the numeric ones must parse.
- Two gauges, `5h  32%   ↺3h36m` and `7d  5%   ↺6d8h`, then a blank line and `pace <±n%>  <mood>`. Pace ≥ 5 is `😴 coasting` (green), > -5 is `👌 on pace` (green), > -15 is `🔥 burning fast` (yellow), and anything lower is `🔥🔥 torching it` (red).
- A row older than 5 minutes adds `(stale <n>m)` to the title.
- With no file the panel says `no usage cached — needs a live Claude session`. With an unreadable row it says `usage row unreadable — statusline format changed?`.

**Footer** - on the left, in dark gray: ` q/esc quit · cpu+mem 1s · network 2s (nettop) · du 30m · ☕ awake <dur> `. The awake part only shows when `caffeinate` started. On the right (21 wide, cyan): a ball bouncing across an 8-cell track, one cell per 400 ms frame (`[●       ]` → `[       ●]` → back), then the local `HH:MM:SS`. The UTC offset comes from `date +%z` once at start-up, so a DST change mid-run isn't picked up.

## Formats

- Bytes: 1024 steps through `B K M G T`, one decimal above bytes (`2048` → `2.0K`, `512` → `512B`).
- Rate: `-` under 1 B/s, otherwise bytes plus `/s`.
- Duration: `9s`, `10m`, `1h23m`, `2d2h`.
- Tokens: `999`, `149k`.

## Tests

One `#[cfg(test)] mod tests` in `main.rs`, covering every parser and formatter: `nettop` rows (header and junk skipped), `du` rows relative to the root, `date +%z` (`-0530` → `-19800`, junk → none), the clock wrapping past midnight, the bounce positions and period (14 frames), the project walk on a temp tree (projects found, their insides not), the usage row (6 fields parse, 3 fields or blanks are rejected), session rows, and the duration and token formats.

## Other harnesses

Only the two agent panels know which agent you run. CLAUDE SESSIONS reads Claude Code's session logs (`~/.claude/projects/`) and CLAUDE reads the usage cache the statusline writes. For another harness, point SESSIONS at its session logs and rename the panel, and drop the usage panel if the harness has no plan limits to show. Everything else - CPU, memory, disks, network, keep-awake - is the machine's and stays as is.

## Build and install

Needs macOS, `cargo` and `python3` on PATH. On Linux it builds and runs, but NETWORK stays empty and nothing keeps the machine awake.

    cargo test
    cargo install --path . --locked
    ln -sf ~/.cargo/bin/monitor ~/.cargo/bin/system-tui

Check: `command -v system-tui` resolves, and `system-tui` draws every panel within a few seconds - DISK BY PROJECT can take longer. `q` quits. The CLAUDE panel fills once the statusline is installed and a Claude Code session is open.
