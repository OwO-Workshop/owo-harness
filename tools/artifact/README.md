# artifact

Opens an artifact (RULE-045 in `skills/artifact/SKILL.md`) - a URL, a self-contained HTML file, or a local HTML directory bundle - on the human's computer. `artifact.sh` calls `artifact_lib.py` for harness.toml, `owo config get` JSON, and OwO Control open.

    artifact.sh open "<title>" <url-or-html-or-dir> store, log and open a new or updated artifact
    artifact.sh [latest]                            reopen the newest
    artifact.sh list                                number the last few, newest first
    artifact.sh <number>                            reopen that one
    artifact.sh pull <host>                         fetch <host>'s latest artifact and open it here

The `artifact` alias runs it.

## What open does

1. Every artifact gets its own subfolder at `$OWO_HOME/artifacts/<safe-name>/`. The slug comes from the title: `Audit Report: Q4!` becomes `audit-report-q4`. Opening the same title again updates that subfolder under an exclusive lock so updates keep the same path:
   - **Single HTML file (`page.html`):** staged, validated with `strict_csp`, and installed at `$OWO_HOME/artifacts/<safe-name>/index.html`.
   - **Directory bundle (`<dir>`):** must contain a regular non-symlink `index.html` with zero symlinks or non-regular files anywhere inside. Every `.html`, `.htm`, `.css`, and `.svg` file in the bundle is checked by `strict_csp` (allowing local relative CSS, JS, images, SVGs, fonts, and data assets while rejecting external `http://`, `https://`, and `//` resource fetches and `<base href="http...">` when `strict_csp = true`). The bundle is staged and rename-swapped into `$OWO_HOME/artifacts/<safe-name>/` (safe even when `<dir>` is already `$OWO_HOME/artifacts/<safe-name>`).
   - **Hosted URL (`http://...` / `https://...`):** atomically writes `$OWO_HOME/artifacts/<safe-name>/index.md` containing `# <title>`, the UTC timestamp, and a clickable `[<title>](<url>)` link while opening `<url>` directly without overwriting `latest` / `latest.html` or wiping an existing sibling `index.html`.
2. A line goes on `$OWO_HOME/artifacts/log.tsv`: ISO date, title, target (`$OWO_HOME/artifacts/<safe-name>/index.html` for local files/bundles, or `<url>` for hosted links). `list` and the numbers read from it (legacy flat `.html` entries already in `log.tsv` still reopen cleanly).
3. For local HTML files and bundles, `$OWO_HOME/artifacts/latest` points at `<safe-name>` and `$OWO_HOME/artifacts/latest.html` points at `<safe-name>/index.html`, so a laptop can pull either the full bundle or the single entry HTML by the same name.
4. It opens the target where it can, and prints the block either way. Its stdout is the block and nothing else, ready for the agent to repeat by RULE-047:

```
📄 Artifact - <title>
   <how to open it>
```

A hook and the agent both open each new artifact, so `open` stays quiet the second time: the same target opened under 30 seconds ago only prints the block. A reopen always launches.

Reopening adds nothing to the log. Every failure prints what failed and what to do on stderr, and exits 1. A bad argument prints the usage too.

## Local and remote

A **remote session** is one with no screen of its own: an SSH session (`SSH_CONNECTION`, `SSH_CLIENT` or `SSH_TTY` set), or a Linux machine with no `DISPLAY` or `WAYLAND_DISPLAY` - which also catches a session-manager shell, a container, and a bare console.

| Session | URL | HTML file or directory bundle |
|---|---|---|
| Local with `owo` (via `owo_bin`) | opens with `open` or `xdg-open` and records `<slug>/index.md` | `owo ptyd artifact_open --json '{"path":"/absolute/artifacts/<slug>/index.html"}'` through OwO Control, falling back to OS browser when `owod`/`ptyd` is offline |
| Local without `owo` or with `opener = "browser"` | system browser and records `<slug>/index.md` | system browser |
| Remote | writes `<slug>/index.md` and prints a clickable URL | prints `artifact pull <host>` without launching a viewer |
| Remote, in a remote editor's terminal (`VSCODE_IPC_HOOK_CLI` and `BROWSER` set) | its `BROWSER` helper opens it on the laptop, writes `<slug>/index.md`, and prints the block | as Remote |

`artifact pull <host>`, typed on the laptop, validates `<host>` and fetches the host's newest folder bundle via `scp -rq -- <host>:.owo/artifacts/latest/.` (falling back to `.owo/artifacts/latest` without `/.` on legacy OpenSSH `< 9.0`) into a staging folder, validating `index.html`, local non-symlink staged entries, and `strict_csp` across all `.html`/`.htm`/`.css`/`.svg` files before swapping into `$OWO_HOME/artifacts/<host>-latest/` and opening it. Symlink refusal inside bundles is enforced on the host by `artifact open` (standard `scp -r` dereferences remote symlinks during transfer). When the remote host only has legacy single-file pointers or `~/context`, `pull` falls back cleanly across `.owo/artifacts/latest.html`, `context/artifacts/latest/.`, and `context/artifacts/latest.html`. It's short enough to type from memory. `<host>` is the short hostname, or `ARTIFACT_SSH_HOST` when the laptop's ssh config names the box something else - export it in the box's shell profile. A laptop without this harness runs the long form (OpenSSH 9+): `scp -rq <host>:.owo/artifacts/latest/. /tmp/latest-artifact/ && open /tmp/latest-artifact/index.html`.

What a script can't do: open anything on the human's laptop from a remote session. Nothing on the server reaches that screen without a channel built for it - a remote editor's helper is the one that already exists. So on a remote session, one step stays the human's: click the URL, or type `artifact pull <host>`.

## The hook

`hook.sh` opens every artifact an agent creates or updates, even when the agent forgets RULE-047. Your harness runs it after each call to its artifact tool (INSTALL.md wires it), with the call as JSON on stdin. It skips reads, lists, deletes, pins and uploads, and ignores a type's or a source's link. It takes the artifact link the call returned and the title from the page's `<title>`, or the call's `title`, then runs `open`. It always exits 0, so it never fails the agent's call.

## Settings

`artifact.sh` locates `owo` via `owo_bin()` (`$OWO_HOME/global/releases/current/bin/owo`, `$OWO_HOME/global/releases/current/owo`, `~/.local/bin/owo`, `PATH`) and reads declarative settings from `owo config get` (when `owod` is live, parsed safely as JSON without `eval`) and `~/.config/owo/harness.toml` (`schemas/v1/harness.schema.json`, `schema_version = 1`, failing closed on symlinked or group-/world-writable files). Precedence: explicit runtime env > `owo config get` > `harness.toml` > defaults.

- **`[artifact]` keys in `harness.toml`**: `opener` (`default` | `owo-mux` | `browser`), `history_dir` (default `${OWO_HOME}/artifacts`), `dedup_window_secs` (`0..=300`, default `30`), `strict_csp` (`true` | `false`, default `true` — rejects external network resource fetches across local HTML and bundled `.css` files while allowing relative local assets and `<a href>` links).

| Variable | Default | What it does |
|---|---|---|
| `ARTIFACT_SSH_HOST` | the short hostname | the host name `artifact pull` prints on a remote session |
| `ARTIFACT_OPENER` | `open` or `xdg-open` | explicit command a local session opens with - takes precedence over OwO Mux and `[artifact].opener`, and serves as the test's seam |
| `OWO_ARTIFACT_OPENER` | `default` | runtime override for `[artifact].opener` (`default`, `owo-mux`, or `browser`) |
| `OWO_ARTIFACT_HISTORY_DIR` | `$OWO_HOME/artifacts` | runtime override for `[artifact].history_dir` |
| `OWO_ARTIFACT_DEDUP_WINDOW_SECS` | `30` | runtime override for `[artifact].dedup_window_secs` (`0..=300`) |
| `OWO_ARTIFACT_STRICT_CSP` | `true` | runtime override for `[artifact].strict_csp` (`true` or `false`) |

Local HTML uses the same owner as `owo_ptyd_artifact_open` in MCP. The legacy `owo-mux` setting now uses Control in any terminal. When `owod` or `ptyd` is offline/unavailable, the helper falls back cleanly to the OS browser (`open` / `xdg-open`).

After an uncertain timeout, invalid reply, or security error, check for a viewer before retrying. The helper prints a recovery command and returns an error without launching a duplicate viewer. A repeated hook within the deduplication window reports the unconfirmed result without another dispatch. Run `artifact latest` to explicitly reopen.

## Install

The script ships executable in this clone. INSTALL.md step 1 makes `$OWO_HOME/artifacts/`, and the `artifact` alias comes with `$OWO_HOME/harness/tools/aliases/aliases.sh`. Install the harness on every box an agent runs on, and on the laptop, so `artifact pull` works there.

Check: `bash "$OWO_HOME/harness/tools/artifact/test.sh"` ends with `all checks passed`. It runs on a throwaway `HOME` with a fake opener, so nothing opens and the real `$OWO_HOME` isn't touched.

## Uninstall

The alias goes with the aliases' own Uninstall - there's nothing else to undo. `$OWO_HOME/artifacts/` is data: delete it only when the human asks.

Check, once the aliases' Uninstall has run: `type artifact` in a new shell finds nothing.
