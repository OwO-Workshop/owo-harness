# Macros

One key, one script. Each macro opens the right folder in a new terminal and starts the agent there, already briefed.

Bind them to spare keys - a macro pad's, or any key combo - and the whole Workflow in `~/context/harness/rules/AGENTS.md` starts from a key press.

macOS only - the terminals are driven with AppleScript.

## The macros

| Macro | For | What it does | What it sends the agent |
|---|---|---|---|
| `new-ticket.sh` | a ticket | Asks "What ticket are we working on?" An existing ticket's name, or "open the ticket about X", reopens it. Anything else makes `$TICKETS_FOLDER/<Name>/` from `Template`, saves your words in `plan.md`, pulls `~/context/repos/` and clones the repos the ticket needs into its `context/` | A quick-model call picks the name and repos. The first prompt: read `plan.md`, sum up the ticket in 5 to 10 lines, ask what we're doing |
| `new-chat.sh` | anything that isn't a ticket | Asks "What are we talking about?", makes `$PLAYGROUND_FOLDER/<Name>/` and saves your words in its `README.md` | A quick-model call picks the name. Your words are the first prompt |

- **`macro-helpers.sh`** holds the shared code: loading machine settings, the two agent calls, opening a terminal (iTerm2, else Ghostty 1.3+, else Terminal) and safe folder names.

- **`ticket-template/`** seeds `$TICKETS_FOLDER/Template`, which every new ticket copies.

A ticket's session is the Workflow's driver: plan with `/mattpocock-skills:grill-with-docs` or `/wayfinder`, file tickets with `/mattpocock-skills:to-tickets`, and hand each to a subagent running `/ticket-runbook`.

## Install

Needs macOS, a terminal (iTerm2, Ghostty 1.3+ or Terminal) and an agent CLI on your PATH.

1. **Machine settings.** A hotkey runs a macro without your shell profile, so the macros source `~/context/machine.env` instead. INSTALL.md's Machine settings step writes it with these keys, from the facts its Know your harness step found:

   | Key | What it holds |
   |---|---|
   | `AGENT_COMMAND` | The interactive agent plus the flags every session gets - a bash array, one word per element |
   | `AGENT_SESSION_NAME_FLAG` | The flag that names a session, or empty |
   | `AGENT_CHAT_FLAGS` | Extra flags for `new-chat.sh` (a model, an effort), or `()` |
   | `QUICK_MODEL_COMMAND` | A small fast model, no tools, no saved session - the prompt goes last |
   | `TICKETS_FOLDER` | Where tickets land - default `$HOME/tickets` |
   | `PLAYGROUND_FOLDER` | Where chats land - default `$HOME/playground` |

   A missing file, empty command or unset folder stops the macro with an error naming it.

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

Run from a terminal, a macro asks its question right there.

## A new macro

Copy the pattern of `new-chat.sh`:

- **Header:** `#!/bin/bash`, `set -euo pipefail`, and the values a person may change as variables at the top.

- **Terminal:** `source "$(dirname "$0")/macro-helpers.sh"`, then `reopen_in_terminal_unless_interactive "$0"` before the first question. A hotkey runs with no terminal and a bare PATH - this reruns the script in a new window, in the person's own shell.

- **Settings:** `load_agent_config`, so missing settings error in that window. Each folder the macro writes to is a `machine.env` key, checked with `: "${NAME:?set NAME in ~/context/machine.env}"`.

- **Start:** end on `start_agent <session name> <first prompt>`.

- **Bind:** `chmod +x` it and bind a key as in Install.
