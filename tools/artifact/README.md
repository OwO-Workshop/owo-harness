# artifact

Opens an artifact (RULE-045 in `~/context/harness/rules/AGENTS.md`) - a URL or a self-contained HTML file - on the computer you're sitting at. One bash script, standard tools only, macOS and Linux.

    artifact.sh open "<title>" <url-or-html-file>   store, log and open a new or updated artifact
    artifact.sh [latest]                            reopen the newest
    artifact.sh list                                number the last few, newest first
    artifact.sh <number>                            reopen that one
    artifact.sh pull <host>                         fetch <host>'s latest file and open it here

The `artifact` alias runs it, so you type one word.

## What open does

1. An HTML file is copied to `~/context/artifacts/<name>.html`. The name comes from the title: `Audit Report: Q4!` becomes `audit-report-q4`. The same title again overwrites the same file, so an update keeps its path. A URL is left as it is.
2. A line goes on `~/context/artifacts/log.tsv`: ISO date, title, target. `list` and the numbers read from it.
3. `~/context/artifacts/latest.html` points at the file, so a laptop can always fetch the newest one by the same name.
4. It opens the target, or prints the block when it can't. Its output is the block and nothing else, ready for the agent to repeat by RULE-047:

```
📄 Artifact - <title>
   <how to open it>
```

Reopening adds nothing to the log. Every failure prints what failed and what to do on stderr, and exits 1. A bad argument prints the usage too.

## Local and remote

A **remote session** is one with no screen of its own: an SSH session (`SSH_CONNECTION`, `SSH_CLIENT` or `SSH_TTY` set), or a Linux machine with no `DISPLAY` or `WAYLAND_DISPLAY` - which also catches a session-manager shell, a container, and a bare console.

| Session | URL | HTML file |
|---|---|---|
| Local | opens with `open` (macOS) or `xdg-open` (Linux) | opens with `open` or `xdg-open` |
| Remote | launches nothing, prints the URL - a clickable OSC 8 link when a terminal reads the output | launches nothing, prints `artifact pull <host>` |
| Remote, in a remote editor's terminal (`VSCODE_IPC_HOOK_CLI` and `BROWSER` set) | its `BROWSER` helper opens it on the laptop, and the block prints | as Remote |

`artifact pull <host>`, typed on the laptop, fetches the host's `latest.html` over `scp` into the laptop's own `~/context/artifacts/` and opens it. It's the same fixed shape every time, short enough to type from memory. `<host>` is the short hostname, or `ARTIFACT_SSH_HOST` when your ssh config names the box something else - export it in the box's shell profile. A laptop without this harness runs the long form: `scp <host>:context/artifacts/latest.html /tmp/ && open /tmp/latest.html`.

What a script can't do: open anything on your laptop from a remote session on its own. Nothing on the server can reach your screen without a channel you set up - a remote editor's helper is the one that already exists. So on a remote session, one step stays yours: click the URL, or type `artifact pull <host>`.

### Rejected for the remote case

- **`file://` links** - they point at the laptop's disk, where the file isn't.
- **OSC 52 clipboard writes** - they need a terminal on our stdout, and an agent's command output goes to the agent, not the terminal. Writing to `/dev/tty` behind the agent's back isn't reliably reachable from its subprocess, can garble its screen, and terminals and tmux disable clipboard writes by default. Even when it works, you still paste the command.
- **`xdg-open` over X11 forwarding** - it runs a browser on the server and draws it over the network: slow, needs a browser installed on the server, and forwarding is off on most boxes.
- **A daemon or reverse tunnel** that pushes "open this" to the laptop - it would work, but it's a new always-on dependency, and a hole back into your laptop.

OSC 8 is kept: it costs nothing, and makes a long URL clickable where the terminal supports it, even when it wraps.

## Settings

| Variable | Default | What it does |
|---|---|---|
| `ARTIFACT_SSH_HOST` | the short hostname | the host name `artifact pull` prints on a remote session |
| `ARTIFACT_OPENER` | `open` or `xdg-open` | the command a local session opens with - the test's seam |

## Install

The script ships executable in this clone. INSTALL.md step 1 makes `~/context/artifacts/`, and the `artifact` alias comes with `~/context/harness/tools/aliases/aliases.zsh`. Install the harness on every box an agent runs on, and on the laptop, so `artifact pull` works there.

Check: `bash ~/context/harness/tools/artifact/test.sh` ends with `all checks passed`. It runs on a throwaway `HOME` with a fake opener, so nothing opens and the real `~/context` isn't touched.

## Uninstall

The alias goes with the aliases' own Uninstall - there's nothing else to undo. `~/context/artifacts/` is data: delete it only when the human asks.

Check: `type artifact` in a new shell finds nothing.
