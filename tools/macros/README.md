# Macros

One key, one script. Each macro opens the right folder in a new terminal and starts the agent there, already briefed.

Bind them to spare keys - a macro pad's, or any key combo - and the whole Workflow in `~/context/harness/rules/AGENTS.md` starts from a key press.

macOS only - the terminals are driven with AppleScript.

Run from a terminal, a macro asks its question right there.

## The macros

| Macro | For | What it does |
|---|---|---|
| `new-ticket.sh` | a ticket | Asks what ticket we're on, then reopens a matching one or makes `$TICKETS_FOLDER/<Name>/` from `Template` with working clones of the repos it needs |
| `new-chat.sh` | anything that isn't a ticket | Asks what we're talking about, makes `$PLAYGROUND_FOLDER/<Name>/` and starts the agent there |

Each script's header says the rest.

- **`macro-helpers.sh`** holds the code every macro shares.

- **`ticket-template/`** seeds `$TICKETS_FOLDER/Template`, which every new ticket copies.

## Install

Needs a terminal (iTerm2, Ghostty 1.3+ or Terminal) and an agent CLI on your PATH.

1. **Machine settings.** The macros source `~/context/machine.env`. INSTALL.md's Machine settings step writes it with these keys, from the facts its Know your harness step found:

   | Key | What it holds |
   |---|---|
   | `AGENT_COMMAND` | The interactive agent plus the flags every session gets - a bash array, one word per element |
   | `AGENT_SESSION_NAME_FLAG` | The flag that names a session, or empty |
   | `AGENT_CHAT_FLAGS` | Extra flags for `new-chat.sh` (a model, an effort), or `()` |
   | `QUICK_MODEL_COMMAND` | A small fast model, no tools, no saved session - the prompt goes last |
   | `TICKETS_FOLDER` | Where tickets land |
   | `PLAYGROUND_FOLDER` | Where chats land |

   Done when `bash -c 'source ~/context/machine.env && "${QUICK_MODEL_COMMAND[@]}" "say hi"'` prints an answer.

2. **Ticket template.**

       source ~/context/machine.env && mkdir -p "$TICKETS_FOLDER" && cp -R ~/context/harness/tools/macros/ticket-template "$TICKETS_FOLDER/Template"

   Rename `$TICKETS_FOLDER/Template/AGENTS.md` to the name your harness reads as a repo's rules file - a fact from INSTALL.md's Know your harness step, kept in `~/context/harnesses.md`.

   Start the agent in `$TICKETS_FOLDER/Template` and run `/mattpocock-skills:setup-matt-pocock-skills`, picking the local markdown tracker. Every ticket copies this tracker setup.

   Done when `ls "$TICKETS_FOLDER/Template"` shows your rules file and `docs/agents/`.

3. **Bind the keys.** Any hotkey launcher that runs a shell command works. With macOS Shortcuts, per macro:
   1. New shortcut, add a Run Shell Script action, body is the script's path, e.g. `~/context/harness/tools/macros/new-ticket.sh`.
   2. In the shortcut's details, Add Keyboard Shortcut.
   3. Once: Shortcuts > Settings > Advanced > Allow Running Scripts.

   Macro pad: map its keys to unused keys like F16 / F17 / F18, then bind those.

4. **Permissions.** The first press asks if your hotkey app may control your terminal - Allow.

Done when pressing the `new-chat.sh` key opens a terminal asking "What are we talking about?" and the agent starts in `$PLAYGROUND_FOLDER/<Name>/`.

## Uninstall

Remove each key binding - the shortcut, and any macro pad mapping - then `source ~/context/machine.env && rm -rf "$TICKETS_FOLDER/Template"`. Your tickets and chats stay. Done when no macro key opens a terminal.

## A new macro

Copy the pattern of `new-chat.sh`:

- **Header:** the values a person may change, as variables at the top.

- **Terminal:** `source "$(dirname "$0")/macro-helpers.sh"`, then `reopen_in_terminal_unless_interactive "$0"` before the first question.

- **Settings:** `load_agent_config`. Each folder the macro writes to is a `machine.env` key, checked with `: "${NAME:?set NAME in ~/context/machine.env}"`.

- **Start:** end on `start_agent <session name> <first prompt>`.

- **Bind:** `chmod +x` it, add its row to The macros table and bind a key as in Install.

Done when its key opens a terminal asking its question and the agent starts in the macro's folder.
