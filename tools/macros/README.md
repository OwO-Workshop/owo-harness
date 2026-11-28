# Macros

One key, one script: each macro opens the right folder in a new terminal and starts the agent in it, already briefed. Bind them to spare keys - a macro pad's, or any key combo - and the whole Workflow in `~/context/harness/rules/AGENTS.md` starts from a key press. macOS only: the terminals are driven with AppleScript.

## The macros

| Macro | For | What it does | What it sends the agent |
|---|---|---|---|
| `new-ticket.sh` | make a ticket | Asks "What ticket are we working on?" An existing ticket's name, or "open the ticket about X", reopens that ticket. Anything else makes `~/tickets/<Name>/` from `~/tickets/Template`, puts your words in `plan.md`, pulls `~/context/repos/`, and clones the repos the ticket needs into its `context/` | A quick-model call that picks the ticket's name and repos, then the session's first prompt: read `plan.md`, sum up the ticket in 5 to 10 lines, ask what we're doing |
| `new-chat.sh` | start a chat | Asks "What are we talking about?", names a folder `~/playground/<Name>/` from it and saves your words in its `README.md`. For research and questions - anything that isn't a ticket | A quick-model call for the name, then your words as the first prompt |
| `close-window.sh` | close a window | Double tap: the first press arms it, the second within 500 ms clicks the focused window's red dot | Nothing |

- `lib.sh` holds what the macros share: loading the machine settings, the two agent calls, opening a terminal (iTerm2, else Ghostty 1.3+, else Terminal), and safe folder names.
- `ticket-template/` is the seed for `~/tickets/Template`, which every new ticket copies.

A ticket's session is the driver from the Workflow: plan there with `/mattpocock-skills:grill-with-docs` or `/wayfinder`, file tickets with `/mattpocock-skills:to-tickets`, and hand each to a subagent running `/ticket-runbook`.

The folders sit as variables at the top of each script. Change them there. Which agent runs lives in `~/context/machine.env` (Install, step 1).

## Install

Needs macOS, a terminal (iTerm2, Ghostty 1.3+ or the built-in Terminal) and an agent CLI on your shell's PATH. Nothing else gets installed.

1. **Machine settings.** A hotkey runs a macro without your shell profile, so the agent commands live in a file the macros source: `~/context/machine.env`, outside the repo. INSTALL.md writes it, with these four keys from the harness's section:

   | Key | What it holds |
   |---|---|
   | `AGENT_COMMAND` | The interactive agent, plus flags every session gets - a bash array, one word per element |
   | `AGENT_SESSION_NAME_FLAG` | The flag that names a session, or empty if the CLI has none |
   | `AGENT_CHAT_FLAGS` | Extra flags for `new-chat.sh` (a model, an effort), or `()` |
   | `QUICK_MODEL_COMMAND` | A small fast model, no tools, no saved session - the prompt goes last |

   A macro with no file, or with either command empty, stops with an error saying so.

   Check: `bash -c 'source ~/context/machine.env && "${QUICK_MODEL_COMMAND[@]}" "say hi"'` prints an answer.

2. **Ticket template.**

       mkdir -p ~/tickets && cp -R ~/context/harness/tools/macros/ticket-template ~/tickets/Template

   If your harness reads its rules from a file other than `AGENTS.md`, rename `~/tickets/Template/AGENTS.md` to that name. Its section in INSTALL.md says which.

   Start the agent in `~/tickets/Template` and run `/mattpocock-skills:setup-matt-pocock-skills`, picking the local markdown tracker. Every ticket copies its tracker setup from here.

   Check: `ls ~/tickets/Template` shows your agent's rules file and `docs/agents/`.

3. **Bind the keys.** Any hotkey launcher that runs a shell command works. With macOS's own Shortcuts app, for each macro:
   1. New shortcut, add a Run Shell Script action, and make its body the script's path: `~/context/harness/tools/macros/new-ticket.sh`.
   2. Open the shortcut's details and Add Keyboard Shortcut.
   3. Once, in Shortcuts > Settings > Advanced, turn on Allow Running Scripts.

   Macro pad: map its keys to keys nothing else uses, like F16 / F17 / F18, then bind those.

4. **Permissions.** The first press of `new-ticket.sh` or `new-chat.sh` asks if your hotkey app may control your terminal: Allow. `close-window.sh` also needs that app under System Settings > Privacy & Security > Accessibility.

Check: press the `new-chat.sh` key. A new terminal window asks "What are we talking about?", and the agent starts in `~/playground/<Name>/`.

Running a macro straight from a terminal works too - it sees the terminal and asks its question right there.

## A new macro

Copy the pattern of `new-chat.sh`:

- `#!/bin/bash`, `set -euo pipefail`, and the values a person may change as variables at the top.
- `source "$(dirname "$0")/lib.sh"`, then `reopen_in_terminal_unless_interactive "$0"` before the first question - a hotkey runs the script with no terminal and a bare PATH, and this reruns it in a new terminal window, in the person's own shell.
- Then `load_agent_config`, so missing machine settings error in that window where you can read them.
- End on `start_agent <session name> <first prompt>`.
- `chmod +x` it, and bind a key as in Install.
