# OwO Monitor

A full-screen terminal dashboard (`libexec/owo-monitor`, plus `owo harness monitor_snapshot` over `owod.sock`) for Apple Silicon macOS dev machines and live coding-agent sessions, part of **The OwO Line**: CPU (with native `IOReport` P/E-cluster + GPU/ANE residency and watts), memory (with Mach `host_statistics64` compressed memory), memory by process, disks, disk by project, native per-process network (`NetworkStatistics.framework`), active agent sessions (pure-Rust JSONL reader), and cached plan usage.

It holds the Mac awake while it runs via an unprivileged IOKit `IOPMAssertionCreateWithDescription(PreventUserIdleSystemSleep)` assertion, skipping the assertion when running locally inside OwO Mux (`TERM_PROGRAM="OwO-Mux"`) with `owo mux status` reporting active caffeine (configurable via `monitor.skip_keep_awake_in_mux` in `~/.config/owo/harness.toml`, default `true`). Background telemetry and disk-scan threads run on `QOS_CLASS_UTILITY` so macOS schedules them on Apple Silicon Efficiency cores. Built natively in Rust (`aarch64-apple-darwin` on Apple M-series Macs) with exact pinned dependencies and a committed `Cargo.lock`; also compiles and passes `cargo test` on Linux (where macOS-only kernel telemetry and IOKit keep-awake gracefully no-op).

## Configuration (`~/.config/owo/harness.toml` & `machine.env`)

OwO Monitor reads declarative settings from `~/.config/owo/harness.toml` (`schemas/v1/harness.schema.json`, `schema_version = 1`, failing closed on symlinked, non-`0600`, foreign-owned, or oversized files) and machine-specific settings from `$OWO_HOME/machine.env`:

- **`[workspace]`**: `owo_home` (overridden by `$OWO_HOME` env, before `~/.owo` -> `~/context` fallback), `projects_dir` (overridden by `OWO_PROJECTS_DIR`, overrides `machine.env` `PROJECT_ROOT`).
- **`[monitor]`**: `refresh_interval_ms` (`250..=10000`, default `1000`), `disk_scan_interval_mins` (`5..=240`, default `30`), `session_scan_interval_secs` (`5..=300`, default `15`), `keep_awake` (default `true`), `skip_keep_awake_in_mux` (default `true`), `no_color` (default `false`), `usage_tsv_path` (default `${OWO_HOME}/cache/usage.txt`), `project_markers` (up to 16 entries, default `[".git", "AGENTS.md", "context", "docs"]`).

From `$OWO_HOME/machine.env`, only quoted `KEY="value"` and `KEY='value'` lines are parsed; comments and bash arrays are skipped, and missing files or keys fall back to defaults.

| Key | What it holds | Default |
|---|---|---|
| `SESSION_LOGS_GLOB` | Glob for agent JSONL session logs (relative to `$HOME` or absolute) | empty (disables session scan) |
| `AI_PROCESS_KEYWORDS` | Space-separated process keywords merged with built-in ML runtimes | empty |
| `PROJECT_ROOT` | Projects directory scanned by `DISK BY PROJECT` (relative to `$HOME` or absolute) | `code` |

Environment overrides:

- `OWO_PROJECTS_DIR`: overrides `PROJECT_ROOT` from `$OWO_HOME/machine.env` (absolute, `~/...`, or relative to `$HOME`).
- `NO_COLOR`: any non-empty value disables ANSI colour output.

## Layout & panels

```text
┌ CPU ──────────────┐┌ AGENT SESSIONS ───┐
├ MEMORY ───────────┤│                   │
├ MEMORY BY PROCESS ┤├ NETWORK ──────────┤
│                   ││                   │
├ STORAGE ┬ DISK BY PROJECT ┬ AGENT USAGE┤
└─────────┴─────────────────┴────────────┘
 hint line                    [  ●     ] 14:02:11
```

- **CPU** - global utilization gauge, Apple Silicon `IOReport` P/E-cluster + GPU/ANE residency and watts summary, and per-core 20-cell bars.
- **MEMORY** - `RAM` and `SWAP` utilization gauges, plus Mach `host_statistics64` compressed memory in the header on macOS.
- **MEMORY BY PROCESS** - summed resident memory per process name, largest first.
- **AGENT SESSIONS** - active transcripts modified in the last 30 minutes (`WHERE`, `CTX`, `AGE`, `WORKING ON`), parsed via a pure-Rust bounded streaming JSONL reader with symlink refusal. Displays `no session logs configured` when `SESSION_LOGS_GLOB` is unset.
- **NETWORK** - per-process rates over 512 B/s sampled natively via macOS `NetworkStatistics.framework` (zero `nettop` subprocesses), with AI/ML processes highlighted in magenta.
- **STORAGE** - one gauge per distinct non-zero mount point.
- **DISK BY PROJECT** `(<resolved root>)` - walks up to 3 levels deep (skipping dot-folders and symlinks), stops at the first project marker (`.git`, `AGENTS.md`, `context`, or `docs`), and sizes projects via `du -s -k -- <paths...>` every 30 minutes.
- **AGENT USAGE** - reads `$OWO_HOME/cache/usage.txt` (written by `tools/statusline/statusline.py`, or `[monitor].usage_tsv_path` in `harness.toml`) every 10 seconds with fail-closed symlink and permission checks, keeping the last valid row and rendering `--` for missing optional fields. When `owod` is running, `owo-harness-mcp` publishes this telemetry alongside active sessions and attention counts to `owod`'s brokered `StateTable` (`state.publish`); `$OWO_HOME/cache/usage.txt` remains the Pillar 1 offline fallback.
- **Keys** - `q` or `Esc` quits cleanly.

Palette aligns with the OwO design tokens (`cyan` headers & clock, `magenta` active AI / session folder, `green` <60% / on pace, `yellow` <85% / burning fast, `red` >=85% / torching it, `blue` project bars).

## Build and install

No Rust toolchain on Apple Silicon? `brew install OwO-Workshop/owo/owo-monitor` installs `libexec/owo-monitor` off `$PATH` (`tools/homebrew/README.md`) for invocation via the `monitor` alias from `tools/aliases/aliases.sh` (or `owo harness monitor_snapshot` over `owod.sock`); `brew uninstall owo-monitor` removes it.

Building from source requires Rust (`cargo`, pinned in `rust-toolchain.toml`):

```bash
cargo test --manifest-path "$OWO_HOME/harness/tools/monitor/Cargo.toml" --locked
cargo clippy --manifest-path "$OWO_HOME/harness/tools/monitor/Cargo.toml" --all-targets -- -D warnings
cargo build --manifest-path "$OWO_HOME/harness/tools/monitor/Cargo.toml" --release --locked
```

## Check

Done when `libexec/owo-monitor` launches cleanly and the interactive PTY smoke check prints `missing: [] exit: 0` (every panel title drawn within 4 seconds and `q` exits cleanly):

```bash
python3 - <<'EOF'
import fcntl, os, pty, re, select, struct, termios, time
pid, fd = pty.fork()
if pid == 0:
    os.execvp('owo-monitor', ['owo-monitor'])
fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack('HHHH', 50, 160, 0, 0))
out, start, sent = b'', time.time(), False
while time.time() - start < 20:
    if not sent and time.time() - start > 4:
        os.write(fd, b'q')
        sent = True
    if select.select([fd], [], [], 0.2)[0]:
        try:
            chunk = os.read(fd, 65536)
        except OSError:
            break
        if not chunk:
            break
        out += chunk
else:
    os.kill(pid, 9)
status = os.waitpid(pid, 0)[1]
text = re.sub(r'\x1b\[[0-9;?]*[A-Za-z]|\s', '', out.decode(errors='replace'))
titles = ['CPU', 'MEMORY BY PROCESS', 'AGENT SESSIONS', 'NETWORK', 'STORAGE', 'DISK BY PROJECT', 'AGENT USAGE']
print('missing:', [t for t in titles if t.replace(' ', '') not in text], 'exit:', os.waitstatus_to_exitcode(status))
EOF
```

`AGENT SESSIONS` populates when `SESSION_LOGS_GLOB` is set and a session is active. `AGENT USAGE` populates once `tools/statusline/statusline.py` is wired.

## Monitoring-agent contract

A monitoring agent answers four questions from `--snapshot` without treating missing telemetry as healthy:

1. **Question:** is usage, session, or disk telemetry currently confirmed?
2. **Deadline rule:** usage is stale after `sources.usage.stale_after_secs` (`USAGE_STALE_SECS`); disk scan times out after 2 s.
3. **Confirmation source:** `agent_usage`, `active_sessions`, and `disk_by_project` plus `config_revision`.
4. **Source liveness:** `sources.usage.status` (`ok`/`stale`/`missing`/`unreadable`), `sources.sessions.status` (`ok`/`unconfigured`), `sources.disk_by_project.status` (`ok`/`timed_out`/`unavailable`). Unconfigured sessions are not zero live sessions. A timed-out disk scan is not an empty project list. Stale usage keeps `last_confirmed_epoch`.

`AGENT SESSIONS` token counts are raw telemetry, not behavioral context-drift checks.

## Uninstall

```bash
brew uninstall owo-monitor
```

If migrating from an older standalone `cargo install` or legacy `system-tui` setup, also remove legacy binaries (`cargo uninstall owo-monitor`, `cargo uninstall monitor`, `rm -f ~/.cargo/bin/system-tui`).

Done when `libexec/owo-monitor` is removed from Homebrew and `cargo`.
