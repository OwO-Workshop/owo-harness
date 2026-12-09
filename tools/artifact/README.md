# artifact

Opens an artifact (RULE-045 in `skills/artifact/SKILL.md`) - a URL or a self-contained HTML file - on the human's computer. One bash script, standard tools, macOS and Linux.

    artifact.sh open "<title>" <url-or-html-file>   store, log and open a new or updated artifact
    artifact.sh [latest]                            reopen the newest
    artifact.sh list                                number the last few, newest first
    artifact.sh <number>                            reopen that one
    artifact.sh pull <host>                         fetch <host>'s latest file and open it here

The `artifact` alias runs it.

## What open does

1. An HTML file is copied to `$OWO_HOME/artifacts/<name>.html`. The name comes from the title: `Audit Report: Q4!` becomes `audit-report-q4`. The same title again overwrites the same file, so an update keeps its path. A URL is left as it is.
2. A line goes on `$OWO_HOME/artifacts/log.tsv`: ISO date, title, target. `list` and the numbers read from it.
3. `$OWO_HOME/artifacts/latest.html` points at the file, so a laptop can always fetch the newest one by the same name.
4. It opens the target where it can, and prints the block either way. Its stdout is the block and nothing else, ready for the agent to repeat by RULE-047:

```
📄 Artifact - <title>
   <how to open it>
```

A hook and the agent both open each new artifact, so `open` stays quiet the second time: the same target opened under 30 seconds ago only prints the block. A reopen always launches.

Reopening adds nothing to the log. Every failure prints what failed and what to do on stderr, and exits 1. A bad argument prints the usage too.

## Local and remote

A **remote session** is one with no screen of its own: an SSH session (`SSH_CONNECTION`, `SSH_CLIENT` or `SSH_TTY` set), or a Linux machine with no `DISPLAY` or `WAYLAND_DISPLAY` - which also catches a session-manager shell, a container, and a bare console.

| Session | URL | HTML file |
|---|---|---|
| Local, in OwO Mux (`TERM_PROGRAM=OwOMux` or live `OWO_MUX_SOCKET`, `ARTIFACT_OPENER` unset) | opens with `open` (macOS) or `xdg-open` (Linux) | opens in OwO Mux via `owo mux artifact open --path <file> --title <title>` (`owo-ctl/v1` IPC), falling back to `open` or `xdg-open` if the socket is missing, unsafe, or stale |
| Local | opens with `open` (macOS) or `xdg-open` (Linux) | opens with `open` or `xdg-open` |
| Remote | launches nothing, prints the URL - a clickable OSC 8 link when a terminal reads the output | launches nothing, prints `artifact pull <host>` (never invokes `owo mux` over SSH even if `TERM_PROGRAM=OwOMux` or `OWO_MUX_SOCKET` is set, because OwO Mux opens local laptop filesystem paths and discovers `artifact pull <host>` passively from PTY output) |
| Remote, in a remote editor's terminal (`VSCODE_IPC_HOOK_CLI` and `BROWSER` set) | its `BROWSER` helper opens it on the laptop, and the block prints | as Remote |

`artifact pull <host>`, typed on the laptop, fetches the host's `latest.html` over `scp` into the laptop's own `$OWO_HOME/artifacts/` and opens it (trying `.owo/artifacts/latest.html` first and falling back to legacy `context/artifacts/latest.html`). It's short enough to type from memory. `<host>` is the short hostname, or `ARTIFACT_SSH_HOST` when the laptop's ssh config names the box something else - export it in the box's shell profile. A laptop without this harness runs the long form: `scp <host>:.owo/artifacts/latest.html /tmp/ && open /tmp/latest.html`.

What a script can't do: open anything on the human's laptop from a remote session. Nothing on the server reaches that screen without a channel built for it - a remote editor's helper is the one that already exists. So on a remote session, one step stays the human's: click the URL, or type `artifact pull <host>`.

## The hook

`hook.sh` opens every artifact an agent creates or updates, even when the agent forgets RULE-047. Your harness runs it after each call to its artifact tool (INSTALL.md wires it), with the call as JSON on stdin. It skips reads, lists, deletes, pins and uploads, and ignores a type's or a source's link. It takes the artifact link the call returned and the title from the page's `<title>`, or the call's `title`, then runs `open`. It always exits 0, so it never fails the agent's call.

## Settings

`artifact.sh` reads declarative settings from `owo config export-env` (when `owo` is installed, parsed safely as allowlisted `KEY=VALUE` lines without `eval`) and `~/.config/owo/harness.toml` (`schemas/v1/harness.schema.json`, `schema_version = 1`, failing closed on symlinked or group-/world-writable files). Precedence: explicit runtime env > `owo config export-env` > `harness.toml` > defaults.

- **`[artifact]` keys in `harness.toml`**: `opener` (`default` | `owo-mux` | `browser`), `history_dir` (default `${OWO_HOME}/artifacts`), `dedup_window_secs` (`0..=300`, default `30`), `strict_csp` (`true` | `false`, default `true` — rejects external network resource fetches in local HTML while allowing `<a href>` links).

| Variable | Default | What it does |
|---|---|---|
| `ARTIFACT_SSH_HOST` | the short hostname | the host name `artifact pull` prints on a remote session |
| `ARTIFACT_OPENER` | `open` or `xdg-open` | explicit command a local session opens with - takes precedence over OwO Mux and `[artifact].opener`, and serves as the test's seam |
| `OWO_ARTIFACT_OPENER` | `default` | runtime override for `[artifact].opener` (`default`, `owo-mux`, or `browser`) |
| `OWO_ARTIFACT_HISTORY_DIR` | `$OWO_HOME/artifacts` | runtime override for `[artifact].history_dir` |
| `OWO_ARTIFACT_DEDUP_WINDOW_SECS` | `30` | runtime override for `[artifact].dedup_window_secs` (`0..=300`) |
| `OWO_ARTIFACT_STRICT_CSP` | `true` | runtime override for `[artifact].strict_csp` (`true` or `false`) |
| `OWO_MUX_SOCKET` | `~/Library/Application Support/owo/mux/control.sock` (with `owod.sock` hub preference) | explicit OwO Mux Unix control socket path for local HTML artifacts (validated as a user-only, non-symlink socket with no group/other permissions before dispatching to OwO Mux) |
| `OWO_MUX_BIN` | `owo-mux` on `PATH` (or standard macOS install paths) | explicit `owo-mux` executable path (set empty to disable OwO Mux lookup) |
| `TERM_PROGRAM` | terminal-provided | when set to `OwOMux` in a local session, routes HTML artifacts through OwO Mux's default `control.sock` while still printing the canonical `📄 Artifact - <title>` block |

## Install

The script ships executable in this clone. INSTALL.md step 1 makes `$OWO_HOME/artifacts/`, and the `artifact` alias comes with `$OWO_HOME/harness/tools/aliases/aliases.sh`. Install the harness on every box an agent runs on, and on the laptop, so `artifact pull` works there.

Check: `bash "$OWO_HOME/harness/tools/artifact/test.sh"` ends with `all checks passed`. It runs on a throwaway `HOME` with a fake opener, so nothing opens and the real `$OWO_HOME` isn't touched.

## Uninstall

The alias goes with the aliases' own Uninstall - there's nothing else to undo. `$OWO_HOME/artifacts/` is data: delete it only when the human asks.

Check, once the aliases' Uninstall has run: `type artifact` in a new shell finds nothing.
