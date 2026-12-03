# Install wizard

The install's settings, saved to `$OWO_HOME/machine.env`. At INSTALL.md step 0 the agent finds every value itself, shows them all on one card beside the wipe list, and takes one reply. Every later step reads the file.

`install-wizard.sh` finds the same values the same way, in a terminal, for a human who wants them set before the agent starts. Change the Settings table and the script together.

How the agent shows the card, and the rest of the install: `screens.md`, beside this file.

## Settings

In this order. A value already saved in `$OWO_HOME/machine.env` wins over a found one - except `WIPE_OLD_CONTEXT`. A value you can't find takes the default, marked `default` on the card so the human can change it.

| Key | How it's found, with no question | What it holds | Default |
|---|---|---|---|
| `WIPE_OLD_CONTEXT` | The human's reply to the card: `wipe` or `install` | `yes` or `no` | `no` - never the saved answer |
| `HARNESSES` | The harness running the install, plus every other agent CLI on PATH - check each Agent command in INSTALL.md's Examples table with `command -v` | Commands, space-separated | the one running the install |
| `MACROS_HARNESS` | The harness running the install. The macros start it and the system dashboard watches it | One of `HARNESSES` | the first in `HARNESSES` |
| `WORKSPACE_FOLDER` | Kept at its default. Ticket workspaces go in its `tickets/`, every other chat in its `chats/` | An absolute path: expand `~`, put a relative path under `$HOME`, drop a trailing `/` | `~/Documents/workspace` |
| `PROJECT_ROOT` | Of `code src projects dev repos work git Developer`, the folder under `$HOME` holding the most git repos, two levels deep. The system dashboard sizes the projects in it | A path relative to `$HOME`, with no leading `~/` or trailing `/` | `code` |
| `BRANCH_HANDLE` | A short form of the GitHub login (`gh api user --jq .login`), else of git's `user.name` - lowercase letters and digits, like `jd` for `janedoe`. Every branch an agent makes starts with it | The handle | `$USER` |
| `VOICE_SAMPLES` | Voice samples already in `$OWO_HOME/extensions/` - a `voice.md` filled past its template, or a samples file or folder | A path or URL, or `default` | `default` |
| `REFERENCE_REPOS` | The origin URL of each clone in `$OWO_HOME/repos/`. New tickets make their working clones from them | Clone URLs, space-separated, or `none` | `none` |
| `DELETE_SECOND_RULES_FILES` | Follows the reply: `yes` on `wipe`, `no` on `install`. A second global rules file loads a second rule set beside ours | `yes` or `no` | by the reply |
| `REPLACE_STATUS_LINE` | Follows the reply: `yes` on `wipe`, `no` on `install`. Replaces a status line a harness already has with the one in `tools/statusline/` | `yes` or `no` | by the reply |

## Saving

Nothing is saved until the human replies `wipe` or `install`.

1. Resolve `$OWO_HOME` (`source /tmp/harness-install/tools/lib/owo-home.sh`, or from `$OWO_HOME/harness/tools/lib/owo-home.sh` after step 1), then create the file if it's missing, readable only by its owner: `mkdir -p "$OWO_HOME" && (umask 077 && touch "$OWO_HOME/machine.env")`. An existing file keeps its mode.
2. Delete every line that starts with one of the keys above and `=`, and keep every other line.
3. Append one `KEY='value'` line per key, in table order. A `'` inside a value is written `'\''`.

Done when the Check passes.

## Run the script

In a plain terminal, from the clone it ships in:

    bash "$OWO_HOME/harness/tools/install-wizard/install-wizard.sh"

At install the clone is still at `/tmp/harness-install`, so the path starts there. Needs bash 3.2 or newer and runs in place.

It shows the found values and takes the same reply as the agent's card. It doesn't crawl for old context, so it shows no wipe list: on `wipe`, the agent still shows its card with the list, and nothing is deleted until the human says yes to it. With no harness running it, `HARNESSES` comes from PATH alone and `MACROS_HARNESS` is the first of them.

Nothing is written until the last screen, so Ctrl-C leaves `machine.env` as it was.

## Check

    source /tmp/harness-install/tools/lib/owo-home.sh && bash -n "$OWO_HOME/machine.env" && grep -cE '^(WIPE_OLD_CONTEXT|HARNESSES|MACROS_HARNESS|WORKSPACE_FOLDER|PROJECT_ROOT|BRANCH_HANDLE|VOICE_SAMPLES|REFERENCE_REPOS|DELETE_SECOND_RULES_FILES|REPLACE_STATUS_LINE)=' "$OWO_HOME/machine.env"

Done when it prints `10`.
