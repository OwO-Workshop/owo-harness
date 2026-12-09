# Tools

Small, common tools every machine gets. Each folder holds one tool and its README.

Look here before you write something new. Once a pattern comes up twice, add it as a tool - in a working clone of this repo, as a PR (the installed plugin / `$OWO_HOME/harness/` checkout stays pull-only; see `docs/DESIGN-PLUGIN.md`).

| Folder | What it is |
|--------|------------|
| `lib/` | Shared shell helpers sourced by the other tools: `owo-home.sh` for `$OWO_HOME` resolution and `owo-mux.sh` for fail-closed OwO Mux `control.sock` validation, headless `owo ui` launching (`owo_ui_open`), and External App Session helpers (`owo_mux_register_app`, `owo_mux_set_status`, `owo_mux_stage_rect`, `owo_mux_release_app`) |
| `install-wizard/` | The install's settings, found on the machine and saved to `$OWO_HOME/machine.env`, and a script that finds them in a terminal |
| `secret-access/` | The rules for scoped secret access scripts, which live in `$OWO_HOME/secret-access/` |
| `aliases/` | Suggested shell aliases and small functions, sourced from `~/.zshrc` or `~/.bashrc` |
| `macros/` | Key-bound macros: make a ticket, start a chat |
| `statusline/` | The agent's status line script (`statusline.py`) and tests: model, context, usage limits and pace |
| `monitor/` | OwO Monitor (`libexec/owo-monitor`, invoked via `owo monitor`): a terminal dashboard for the machine and its agent sessions (with `--snapshot` JSON telemetry output) |
| `mcp/` | OwO Harness MCP (`owo-harness-mcp`, routed via `owo mcp --service harness`): Pillar 5 `0600` `AF_UNIX` Service RPC v1 endpoint and `owo-ctl/v1` (`owod.sock`) client exposing `owo_harness_*` tools and OwO Monitor telemetry |
| `artifact/` | Opens an artifact, link or HTML file, on the human's machine, and keeps the list to reopen them |
| `proof/` | Packages command transcripts, fail-closed checks, and attachments into a strict-CSP-safe FigJam-styled HTML Proof Artifact and opens it via `artifact/` |
| `control-panel/` | A page in the browser (or OwO Mux webview session, `libexec/control-panel`, opened via `owo ui harness`) that shows this machine's agent setup and takes instructions for the agent; the `control-panel` skill drives it (see `skills/owo-ui/SKILL.md` for OwO Line `owo ui <surface>[/<path>]` local WebViews & Pillar 5 Micro-Approval Cards) |
| `homebrew/` | Packs `owo-monitor`, `control-panel`, `owo-statusline` and `owo-harness-macros` as prebuilt Apple Silicon tarballs (binaries under `libexec/`, off `$PATH`) with Homebrew formulas for `OwO-Workshop/homebrew-owo`, so they install with no Rust toolchain |
| `ticket/` | Mechanical `ticket-runbook` GitHub CLI (`claim`, `step`, `tick`, `block`, `needs-human`, `ensure-labels`) |
| `ticket-close/` | Closes a runbook ticket at step 13 once steps 1 to 12 are ticked and logged, and removes its step labels |

## Machine settings

Tools read this machine's settings from `$OWO_HOME/machine.env`. INSTALL.md step 0 writes the settings it found, and INSTALL.md's Machine settings step writes the harness facts. The settings cover which agent the macros run, the workspace folder they write to, and what the dashboard watches. `install-wizard/`, `macros/` and `monitor/` explain each key.

Keep machine-only values in that file, out of this repo.

## A good tool

A good tool does one job, and its name says what. It follows the stack and dependency rules in `$OWO_HOME/harness/guides/programming.md`. Its README covers what it does, how to build it, how to install and uninstall it, and a check.
