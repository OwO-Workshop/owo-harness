# Install wizard

`install-wizard.sh` asks the human every question `~/context/harness/INSTALL.md` needs, one at a time, and saves the answers to `~/context/machine.env`. INSTALL.md step 0 hands it over; every later step reads the answers from the file.

Each question shows its default, or the saved answer on a re-run - Enter keeps it. Every answer is a whole line that waits for Enter, so dictated text sits there until the human sends it. Nothing is written until the last screen, so Ctrl-C leaves `machine.env` as it was.

## Run

In a plain terminal, from the clone it ships in:

    bash ~/context/harness/tools/install-wizard/install-wizard.sh

At install the clone is still at `/tmp/harness-install`, so the path starts there. Needs bash 3.2 or newer. Nothing to install or uninstall - it runs in place.

## Answers

| Key | What it holds | Default |
|---|---|---|
| `WIPE_OLD_CONTEXT` | `yes` to wipe every agent's old context before the install | `no`, every run |
| `HARNESSES` | The command that starts each harness on this machine, space-separated | none - asked until answered |
| `MACROS_HARNESS` | The one of those the macros start and the system dashboard watches | the first in `HARNESSES` |
| `WORKSPACE_FOLDER` | The workspace folder, as an absolute path: ticket workspaces in its `tickets/`, every other chat in its `chats/` | `~/Documents/workspace` |
| `PROJECT_ROOT` | Where the code lives, relative to `$HOME` | `code` |
| `BRANCH_HANDLE` | The short form of the GitHub login every branch starts with | none - asked until answered |
| `VOICE_SAMPLES` | A file, folder or URL of the human's writing, or `default` for the default voice | `default` |
| `REFERENCE_REPOS` | Clone URLs for `~/context/repos/`, space-separated, or `none` | `none` |
| `DROP_ALIASES` | Names in `~/context/harness/tools/aliases/aliases.zsh` to delete, or `none` | `none` |
| `DELETE_SECOND_RULES_FILES` | `yes` to delete any second global rules file a harness loads | `no` |
| `REPLACE_STATUS_LINE` | `yes` to replace a status line a harness already has | `no` |

Lines are `KEY='value'`. Re-running rewrites only these keys and keeps every other line.

## Check

    bash -n ~/context/machine.env && grep -cE '^(WIPE_OLD_CONTEXT|HARNESSES|MACROS_HARNESS|WORKSPACE_FOLDER|PROJECT_ROOT|BRANCH_HANDLE|VOICE_SAMPLES|REFERENCE_REPOS|DROP_ALIASES|DELETE_SECOND_RULES_FILES|REPLACE_STATUS_LINE)=' ~/context/machine.env

Done when it prints `11`.
