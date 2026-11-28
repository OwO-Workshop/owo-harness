# Install wizard

The install wizard is every question `~/context/harness/INSTALL.md` needs from the human, saved to `~/context/machine.env`. At INSTALL.md step 0 the agent asks them in the conversation; every later step reads the answers from the file.

`install-wizard.sh` asks the same questions in a terminal, for a human who'd rather answer there, or an install with no agent session. It writes the same file. Change the Answers table and the script together.

How the agent shows each question, and the rest of the install, to the human: `screens.md`, beside this file.

## Answers

Ask in this order. Paths are relative to the clone, which sits at `/tmp/harness-install` during the install.

| Key | Question | What it holds | Default |
|---|---|---|---|
| `WIPE_OLD_CONTEXT` | Wipe every agent's old context on this machine before the install? It's zipped to `~/context/backups/` first, and you get one last yes before anything's deleted. | `yes` or `no` | `no`, every run - never the saved answer |
| `HARNESSES` | Which agent CLIs do you run on this machine? Give the command that starts each. | Commands, space-separated | none - ask until answered |
| `MACROS_HARNESS` | Which one should the new-ticket and new-chat macros start, and the system dashboard watch? | One of `HARNESSES` | the first in `HARNESSES` |
| `WORKSPACE_FOLDER` | Where should the workspace folder go? Ticket workspaces go in its `tickets/`, every other chat in its `chats/`. | An absolute path: expand `~`, put a relative path under `$HOME`, drop a trailing `/` | `~/Documents/workspace` |
| `PROJECT_ROOT` | Where do you keep your code? The system dashboard sizes the projects in it. | A path relative to `$HOME`, with no leading `~/` or trailing `/` | `code` |
| `BRANCH_HANDLE` | What should every branch an agent makes for you start with? A short form of your GitHub login, like `jd` for `janedoe`. | The handle | none - ask until answered |
| `VOICE_SAMPLES` | Agents write comments, docs and messages in your voice. Point me at samples of your writing - a file, folder or URL - or keep the default voice. | A path or URL, or `default` | `default` |
| `REFERENCE_REPOS` | Which repos should agents keep read-only clones of, for context? New tickets make their working clones from them too. | Clone URLs, space-separated, or `none` | `none` |
| `DROP_ALIASES` | Any of the suggested shell aliases to turn off? | Names from `tools/aliases/aliases.zsh` - list them for the human - space-separated, or `none` | `none` |
| `DELETE_SECOND_RULES_FILES` | Some harnesses load a second global rules file beside the one this install writes, and two rule sets can disagree. Delete any the install finds? | `yes` or `no` | `no` |
| `REPLACE_STATUS_LINE` | Replace a status line a harness already has with the one in `tools/statusline/`? | `yes` or `no` | `no` |

## Saving

Nothing is saved until the human confirms the summary.

1. Create the file if it's missing, readable only by its owner: `mkdir -p ~/context && (umask 077 && touch ~/context/machine.env)`. An existing file keeps its mode.
2. Delete every line that starts with one of the keys above and `=`, and keep every other line.
3. Append one `KEY='value'` line per key, in table order. A `'` inside a value is written `'\''`.

Done when the Check passes.

## Run the script

In a plain terminal, from the clone it ships in:

    bash ~/context/harness/tools/install-wizard/install-wizard.sh

At install the clone is still at `/tmp/harness-install`, so the path starts there. Needs bash 3.2 or newer and runs in place.

Every answer is a whole line that waits for Enter, so dictated text sits there until the human sends it. Nothing is written until the last screen, so Ctrl-C leaves `machine.env` as it was.

## Check

    bash -n ~/context/machine.env && grep -cE '^(WIPE_OLD_CONTEXT|HARNESSES|MACROS_HARNESS|WORKSPACE_FOLDER|PROJECT_ROOT|BRANCH_HANDLE|VOICE_SAMPLES|REFERENCE_REPOS|DROP_ALIASES|DELETE_SECOND_RULES_FILES|REPLACE_STATUS_LINE)=' ~/context/machine.env

Done when it prints `11`.
