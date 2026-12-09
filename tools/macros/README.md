# Macros

One key, one script. Each macro opens the right folder in a new terminal and starts the agent there, already briefed.

Bind them to spare keys and the whole Workflow in `$OWO_HOME/harness/rules/AGENTS.md` starts from a key press. Prefers OwO Mux over `control.sock`, falling back to macOS AppleScript terminals (iTerm2, Ghostty, Terminal).

Each is also a shell command, `new-ticket` and `new-chat`, from `$OWO_HOME/harness/tools/aliases/aliases.sh`. Typed in a terminal, it asks its question right there.

Every answer is a whole line that waits for Enter, so dictated text sits there until you send it. After the last answer a macro says what it's about to make or reopen and waits for Enter again - nothing is made before that, so Ctrl-C there leaves nothing behind. That Enter starts the agent, with its first prompt already sent.

## The macros

| Macro | For | What it does |
|---|---|---|
| `new-ticket.sh` | a ticket | Asks what ticket we're on, then reopens a matching one or makes `$WORKSPACE_FOLDER/tickets/<Name>/` from `Template` with working clones of the repos it needs |
| `new-chat.sh` | anything that isn't a ticket | Asks what we're talking about, makes `$WORKSPACE_FOLDER/chats/<Name>/` and starts the agent there |

Each script's header says the rest. `macro-helpers.sh` holds the code every macro shares. `ticket-template/` seeds `$WORKSPACE_FOLDER/tickets/Template`, which every new ticket copies.

## Install

No Rust toolchain on Apple Silicon? `brew install OwO-Workshop/owo/owo-harness-macros` installs `libexec/macros/new-ticket.sh` and `libexec/macros/new-chat.sh` off `$PATH` (`tools/homebrew/README.md`, invoked via `owo harness new-ticket` / `owo harness new-chat` or the `new-ticket` / `new-chat` aliases); the steps below still apply.

Needs a terminal (OwO Mux, iTerm2, Ghostty 1.3+ or Terminal) and an agent CLI on your PATH.

When launched from a hotkey, `open_in_terminal` tries a live **OwO Mux** session first (`owo mux sessions create --cwd <dir> --program <shell> --arg -lic --arg <command>` via `owo-ctl/v1`), checking standard macOS install paths when the hotkey has a minimal `PATH`, verifying that the control socket (`$OWO_MUX_SOCKET`, `~/Library/Application Support/owo/owod.sock`, or `~/Library/Application Support/owo/mux/control.sock`) is a user-only (no group/other permissions), non-symlink Unix socket inside a safe directory, and skipping it over SSH. If OwO Mux is not running or exits non-zero, it falls back cleanly to iTerm2 -> Ghostty 1.3+ -> Terminal.

Set `OWO_MACROS_TERMINAL` to override terminal selection: `auto` (default, prefers OwO Mux with fallback), `owo-mux` (prefers OwO Mux with fallback), `iterm`, `ghostty`, or `terminal`. Set `OWO_MUX_BIN` to point at a specific `owo-mux` executable (or empty to disable OwO Mux lookup).

1. **Machine settings.** The macros source `$OWO_HOME/machine.env`. The install wizard asks for `WORKSPACE_FOLDER`, and INSTALL.md's Machine settings step writes the rest:

   | Key | What it holds |
   |---|---|
   | `AGENT_COMMAND` | The interactive agent plus the flags every session gets - a bash array, one word per element |
   | `AGENT_SESSION_NAME_FLAG` | The flag that names a session, or empty |
   | `AGENT_CHAT_FLAGS` | Extra flags for `new-chat.sh` (a model, an effort), or `()` |
   | `QUICK_MODEL_COMMAND` | A small fast model, no tools, no saved session - the prompt goes last |
   | `WORKSPACE_FOLDER` | Tickets land in its `tickets/`, chats in its `chats/` |

   Done when `bash -c 'source "$OWO_HOME/machine.env" && "${QUICK_MODEL_COMMAND[@]}" "say hi"'` prints an answer.

2. **Ticket template.**

       source "$OWO_HOME/machine.env" && mkdir -p "$WORKSPACE_FOLDER/tickets" && { [ -d "$WORKSPACE_FOLDER/tickets/Template" ] || cp -R "$OWO_HOME/harness/tools/macros/ticket-template" "$WORKSPACE_FOLDER/tickets/Template"; }

   Rename `$WORKSPACE_FOLDER/tickets/Template/AGENTS.md` to the rules file name of the `MACROS_HARNESS` harness - the one the macros start - from its section in `$OWO_HOME/harnesses.md`.

   Set up the tracker in `$WORKSPACE_FOLDER/tickets/Template` - no hand-over. `setup-matt-pocock-skills` is user-invoked (`disable-model-invocation: true` in its `SKILL.md` frontmatter), so read its `SKILL.md` in the pack's folder and follow it by hand: pick the local markdown tracker and take the recommended answer at every other question. Every ticket copies this tracker setup.

   Done when `ls -A "$WORKSPACE_FOLDER/tickets/Template"` shows that rules file, `.gitignore` and `docs/agents/`.

3. **Bind the keys.** Any hotkey launcher that runs a shell command works - point it at the script's path, e.g. `$OWO_HOME/harness/tools/macros/new-ticket.sh`. With macOS Shortcuts: a Run Shell Script action with that path, Add Keyboard Shortcut in its details, and once, Shortcuts > Settings > Advanced > Allow Running Scripts. When falling back to iTerm2, Ghostty, or Terminal, the first press asks if the launcher may control your terminal - allow it (OwO Mux uses its local `control.sock` directly with no AppleScript prompt). Where a launcher already runs older copies of these scripts, repointing its paths is the whole job.

Done when pressing the `new-chat.sh` key opens a terminal asking "What are we talking about?", and after the answer and an Enter at the confirm line the agent starts in `$WORKSPACE_FOLDER/chats/<Name>/`.

## Uninstall

Remove each key binding, then `source "$OWO_HOME/machine.env" && rm -rf "$WORKSPACE_FOLDER/tickets/Template"`. Your tickets and chats stay. Done when no macro key opens a terminal.

## A new macro

Make it in a working clone of this repo, as a PR - the installed plugin / `$OWO_HOME/harness/` checkout stays pull-only. Copy the pattern of `new-chat.sh`:

1. Put the values a person may change as variables at the top of the header.
2. `source "$(dirname "$0")/macro-helpers.sh"`, then `reopen_in_terminal_unless_interactive "$0"` before the first question.
3. Call `load_agent_config`. It checks every key the macros need, `WORKSPACE_FOLDER` included - the macro writes under that folder.
4. After the last question, `wait_for_enter_to_start "<what it's about to make>"`, and make nothing before it. End on `start_agent <session name> <first prompt>`.
5. `chmod +x` it, add its row to The macros table and its alias to `aliases.sh`, and bind a key as in Install.

Done when its key opens a terminal asking its question and the agent starts in the macro's folder.
