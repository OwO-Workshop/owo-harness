# system-tui

A full-screen terminal dashboard for a macOS dev machine: CPU, memory, memory by process, disks, disk by project, per-process network, live agent sessions and the agent's plan usage.

It holds the Mac awake while it runs. The binary is `monitor`, symlinked as `system-tui`.

This is a spec, not a copy of the code. Build it as one Rust crate with one `src/main.rs`, in `~/<PROJECT_ROOT>/system-tui/` - its own git repo, never inside the pull-only `$OWO_HOME/harness/`. Stack, pinning, lockfile and test rules: `$OWO_HOME/harness/guides/programming.md`.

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

`rust-toolchain.toml`: `[toolchain]` with `channel = "1.99.0"`.

Beyond those three crates, everything goes through the standard library or a shell command. Session logs are parsed by an embedded `python3 -c` script that prints tab-separated rows, so the crate carries no JSON dependency. Network bytes come from `nettop`, project sizes from `du`, the timezone from `date +%z`, and keep-awake from `caffeinate`.

## Machine settings

The values that differ per machine come from `$OWO_HOME/machine.env`, which INSTALL.md writes. Read it once at start-up. The file is bash, so take only lines of the form `NAME="value"` or `NAME='value'`, strip the quotes, and skip every other line. A missing file or key falls back to the default.

| Key | What it holds | Default |
|---|---|---|
| `SESSION_LOGS_GLOB` | Where the agent's session logs live, relative to `$HOME` | empty |
| `AI_PROCESS_KEYWORDS` | Space-separated process names of the agents and AI apps on the machine | empty |
| `PROJECT_ROOT` | Where the code lives, relative to `$HOME` - the install wizard asks | `code` |

## Layout

```
┌ CPU ──────────────┐┌ AGENT SESSIONS ───┐
├ MEMORY ───────────┤│                   │
├ MEMORY BY PROCESS ┤├ NETWORK ──────────┤
│                   ││                   │
├ STORAGE ┬ DISK BY PROJECT ┬ AGENT USAGE┤
└─────────┴─────────────────┴────────────┘
 hint line                    [  ●     ] 14:02:11
```

- Rows: the body fills, the bottom row is 10 tall, and the footer is 1.
- Body: two 50% columns. The left column stacks CPU (core count + 4 tall), MEMORY (5) and MEMORY BY PROCESS (fills, at least 4). The right column splits 50/50 into AGENT SESSIONS over NETWORK.
- Bottom: STORAGE, DISK BY PROJECT and AGENT USAGE, a third each.
- Every panel is a bordered block with its title in caps.

## Loop and keys

- Start-up: read the machine settings, spawn `caffeinate -dimsu -w <own pid>` (it exits with us), then start the three background workers.
- Main loop: refresh sysinfo CPU, memory, processes and disks once a second. Draw every pass, then poll input for 250 ms.
- `q` or `Esc` (key press only) quits. There are no other keys.
- Shared state: one `Arc<Mutex<_>>` per worker. The UI clones it out before drawing.
- Locks: recover a poisoned lock with `PoisonError::into_inner`.

## Panels

Shared look:

- **Load colour:** green under 60%, yellow under 85%, red from 85%.
- **Text bar:** `█` filled, `·` empty.
- **Gauge:** a ratatui `Gauge` in the load colour, label drawn inside.

**CPU** - a gauge for global usage (` 12.3% total`, the percent 5 wide), then one line per core: index (3 wide), a 20-cell bar in the load colour, and the percent.

**MEMORY** - two gauges, `RAM  <used> / <total>` and `SWAP <used> / <total>`.

**MEMORY BY PROCESS** `(of <total RAM>)` - resident memory summed by process name (first 24 chars), biggest first, as many rows as fit. A row is the name (20 wide), a 12-cell bar of `percent × 3` (so a third of RAM fills it), the bytes and the percent.

Summing RSS double counts shared pages - close enough to see who's eating the RAM.

**AGENT SESSIONS** `<n> active (30m)` - a table with columns WHERE (16, magenta), CTX (6), AGE (5) and WORKING ON (fills), sorted by AGE, freshest first. A worker re-reads every 15 s.

Session logs differ by harness, so two values hold the harness's part. The install fills both from the session-log facts found in the Know your harness step of `$OWO_HOME/harness/INSTALL.md`:

- `SESSION_LOGS_GLOB`, from the machine settings. std has no glob, so a second embedded `python3 -c` expands it under `$HOME` with recursive `glob` and prints the paths. Rust keeps the ones modified in the last 30 minutes - each is one session - and passes them to the reader. With none, the table empties and the reader doesn't run.
- `SESSION_READER_PY: &str` - a const, the embedded python script, written at build time. It takes the live session files as arguments and prints `age\tctx\tcwd\tlabel` per session.

The script's fields:

- `label` (WORKING ON): the session's first user prompt. Read only the first 40 lines for it. Join the prompt's text blocks and skip every other block. Collapse whitespace. A prompt that then starts with `<` is wrapper text the harness injected - skip it and take the next user prompt. Cut to 150 chars. None found: empty.
- `ctx` (CTX): the context size at the newest turn - every input token the model saw, cached ones included. Take it from the newest assistant line with usage in the last 64 KB. None there (one huge tool output can fill it): `0`. Shown as `149k`.
- `cwd` (WHERE): the session's working folder. Not every line carries it: take it from that newest assistant line, else from the first line in the first 40 that has one. WHERE shows its last path part.
- `age` (AGE): seconds since the file last changed.

Rust drops any row with fewer than 4 fields or a number that doesn't parse. With either value empty the panel says `no session logs configured`.

**NETWORK** `↓<total in>  ↑<total out>` - one row per process moving more than 512 B/s, sorted by total rate. Columns: PROCESS (at least 10), PID (7), CPU% (6), MEM (9), NET IN (11), NET OUT (11), with a bold cyan header.

- **Sampling:** a worker runs `nettop -P -L 1 -x -J bytes_in,bytes_out` every 2 s.
- **Rows:** they look like `Safari Web Content.1804,34156099,1198683,`. The PID follows the last `.` of the first field. Skip unparseable rows.
- **Rate:** the saturating byte delta between two samples, over the elapsed time.
- **AI processes** show in magenta. A process counts as AI when its lowercase name plus executable path contains any lowercased keyword from `AI_PROCESS_KEYWORDS` in the machine settings or the built-in list of model runtimes and ML libraries: `ollama llama "lm studio" lmstudio mlx whisper stable-diffusion diffusion comfyui vllm koboldcpp huggingface torch tensorflow onnx langchain llm`.
- **Interpreters** (`python node bun deno uv ruby java electron`) also add their first 6 argv entries to the match. Only interpreters do, so a shell started from an AI tool's folder stays unmatched.

**STORAGE** - one gauge per mount point, skipping repeats and disks with zero size, as many as fit. The label is the mount point (22 chars), then `<used> / <total>`.

**DISK BY PROJECT** `(~/<PROJECT_ROOT>)` - project folders under `PROJECT_ROOT` from the machine settings, biggest first. A row is the path relative to the root (20 wide), a blue 12-cell bar relative to the biggest project, and its size. It shows `scanning…` until the first result lands.

- **Walk:** a worker walks the root at most 3 levels deep and skips dot-folders.
- **Project:** a folder holding `.git`, `context`, `docs` or `AGENTS.md`. The walk stops there, so a repo's own `docs/` stays inside it. Other folders are walked through.
- **Sizing:** one `du -s -k <paths…>` call for all projects. Rescan every 30 minutes - a cold scan of a large tree takes minutes.

**AGENT USAGE** - plan usage read from `$OWO_HOME/cache/usage.txt`, which the statusline writes - row format under Usage cache in `$OWO_HOME/harness/tools/statusline/README.md`.

- Re-read at most every 10 s and keep the last good row. A row needs at least 6 fields and an `epoch` that parses. Trim only the line ending - a trailing tab is a blank field. A blank or unparseable field (`abc`) reads as missing: its gauge shows `5h  --`, and pace shows `pace --`.
- Two gauges, `5h  32%   ↺3h36m` and `7d  5%   ↺6d8h`, then a blank line and `pace <±n%>  <mood>`. A missing reset drops its part: `5h  32%`.
- Mood by pace: ≥ 5 `😴 coasting` (green), > -5 `👌 on pace` (green), > -15 `🔥 burning fast` (yellow), lower `🔥🔥 torching it` (red).
- A row older than 5 minutes adds `(stale <n>m)` to the title.
- No file: the panel says `no usage cached - needs the statusline in a live session`.
- Unreadable row and no good row yet: it says `usage row unreadable - statusline format changed?`.

**Footer**

- **Left**, dark gray: ` q/esc quit · cpu+mem 1s · network 2s (nettop) · du 30m · ☕ awake <dur> `. The awake part shows only when `caffeinate` started.
- **Right**, 21 wide, cyan: a ball bouncing across an 8-cell track, one cell per 400 ms frame (`[●       ]` → `[       ●]` → back), then the local `HH:MM:SS`.
- **Clock:** the UTC offset comes from `date +%z` once at start-up, so a DST change mid-run shows after a restart.

## Formats

- Bytes: 1024 steps through `B K M G T`, one decimal above bytes (`2048` → `2.0K`, `512` → `512B`).
- Rate: `-` under 1 B/s, otherwise bytes plus `/s`.
- Duration: `9s`, `10m`, `1h23m`, `2d2h`.
- Tokens: `999`, `149k`.

## Tests

Unit tests cover every parser and formatter:

- `nettop` rows: header and junk skipped.
- `du` rows: paths relative to the root.
- `date +%z`: `-0530` → `-19800`, junk → none.
- The clock wrapping past midnight.
- The bounce: positions and period (14 frames).
- The project walk on a temp tree: projects found, their insides not.
- The usage row: 6 fields parse; blank and unparseable fields read as missing; 3 fields or a bad `epoch` are rejected.
- The machine settings: double- and single-quoted lines read, arrays and comments skipped, missing keys default.
- Session rows: short rows and unparseable numbers dropped.
- The duration and token formats.

## Build and install

Needs macOS, `cargo` and `python3` on PATH.

On Linux it builds and runs, but NETWORK stays empty and the machine can sleep.

    cargo test
    cargo install --path . --locked
    ln -sf ~/.cargo/bin/monitor ~/.cargo/bin/system-tui

Done when:

- `command -v system-tui` resolves.
- The pty check below prints `missing: [] exit: 0` - every panel title drawn within 4 s, and `q` quits cleanly.

Drawing needs a terminal, so the check runs the dashboard in a pseudo-terminal at 160x50, sends `q` after 4 s, and keeps reading until it exits. Cells are only written when they change, so it strips escape codes and whitespace before looking for each title:

    python3 - <<'EOF'
    import os, pty, re, time, select, fcntl, termios, struct
    pid, fd = pty.fork()
    if pid == 0: os.execvp('system-tui', ['system-tui'])
    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack('HHHH', 50, 160, 0, 0))
    out, start, sent = b'', time.time(), False
    while time.time() - start < 20:
        if not sent and time.time() - start > 4: os.write(fd, b'q'); sent = True
        if select.select([fd], [], [], 0.2)[0]:
            try: chunk = os.read(fd, 65536)
            except OSError: break
            if not chunk: break
            out += chunk
    else: os.kill(pid, 9)
    status = os.waitpid(pid, 0)[1]
    text = re.sub(r'\x1b\[[0-9;?]*[A-Za-z]|\s', '', out.decode(errors='replace'))
    titles = ['CPU', 'MEMORY BY PROCESS', 'AGENT SESSIONS', 'NETWORK', 'STORAGE', 'DISK BY PROJECT', 'AGENT USAGE']
    print('missing:', [t for t in titles if t.replace(' ', '') not in text], 'exit:', os.waitstatus_to_exitcode(status))
    EOF

AGENT SESSIONS fills once a session is open. AGENT USAGE fills once the statusline is installed too.

## Uninstall

    cargo uninstall monitor && rm -f ~/.cargo/bin/system-tui
    source "$OWO_HOME/machine.env" && rm -rf "$HOME/${PROJECT_ROOT:-code}/system-tui"

Done when `command -v system-tui` finds nothing and the crate folder is gone.
