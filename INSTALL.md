# Install

This repo is the base harness for every coding agent on a machine: the rules, the guides, the skills and the tools. It lives at `~/context`. Run this file top to bottom; each step ends on a check.

**An agent can run this.** Do each step and run its check before moving on. Hand over to the human wherever a step says **(human)**: the wipe's y/N, slash commands inside a harness, logging in, binding keys, and anything only they know.

## 0. Clone, and optionally start clean

    git clone https://github.com/constdecimals9/const-decimals-harness.git /tmp/context-install

To start from a clean slate, run the wipe from that clone, in a plain terminal with no agent open **(human)**:

    /tmp/context-install/clean-slate.sh

It backs up every agent context on the machine - `~/.claude`, `~/.claude.json`, `~/.codex`, `~/.gemini`, `~/.agents` and `~/context` - to `~/context/backups/<date>.zip`, checks the zip, then asks before deleting anything. `~/context/backups/` survives. Claude Code asks you to log in again afterwards. To restore: `cd ~ && unzip ~/context/backups/<date>.zip`.

Check: `ls ~/context` shows only `backups/`, or nothing if you skipped the wipe.

## 1. Lay down ~/context

    mkdir -p ~/context && cp -R /tmp/context-install/. ~/context/ && rm -rf /tmp/context-install
    cd ~/context && mkdir -p repos credentials/boxes
    cp -n templates/credentials/README.md credentials/README.md
    cp -n templates/credentials/boxes/connection-guide.md credentials/boxes/connection-guide.md

`backups/`, `repos/` and `credentials/` are git-ignored: they're this machine's, never the repo's.

Check: `git -C ~/context status` is clean.

## 2. Harnesses

For each agent you use, follow its file in `extensions/`: `claude-code.md`, `codex.md`, `gemini-cli.md`. Each one copies `AGENTS.md` in under the harness's own file name - `CLAUDE.md` for Claude Code, `GEMINI.md` for Gemini CLI, `AGENTS.md` for Codex - as a real file, never a link or an import. Each also links `~/context/skills/*` into the harness's skills folder.

Check: start a session and ask what it would name a bug-fix branch. It answers `<username>/<feature-or-bug>`.

## 3. Skill packs (human)

Follow `extensions/mattpocock-skills.md` and `extensions/ponytail.md`. These two track upstream on purpose - the one exception to pinning, because we want their fixes as they land. Ponytail's updates are off by default in Claude Code; its entry turns them on.

Check: `/mattpocock-skills:tdd`, `/wayfinder` and `/ponytail:ponytail-review` all exist.

## 4. Tools

- **Aliases:** `grep -qxF 'source ~/context/tools/aliases/aliases.zsh' ~/.zshrc || echo 'source ~/context/tools/aliases/aliases.zsh' >> ~/.zshrc`
- **Statusline:** follow `tools/statusline/README.md`.
- **System dashboard:** build it from `tools/system-tui/README.md` - a Rust spec, so an agent writes the code. `caffeine` opens it and keeps the machine awake while it's up.
- **Macros (human binds the keys):** follow `tools/macros/README.md`.

Check: a new shell has `ghs` and `caffeine`, and the statusline shows in a new session.

## 5. Make it yours

Everything specific to you or this machine is a blank. Go down the list and ask the human for each one.

- **Branch handle:** the `<username>` in AGENTS.md's Git rules. Agents derive it from the GitHub login.
- **Voice:** paste writing samples under Examples in `voice-guide.md` and have an agent redo its Code comments and Prose sections. Skip it to keep the defaults.
- **Credentials:** fill `~/context/credentials/README.md` and `credentials/boxes/connection-guide.md` - every *Fill:* line, with locations only, never the secrets themselves.
- **Access scripts:** the first time an agent needs a key, it writes a scoped script into `tools/access/`.
- **Reference repos:** clone the repos you read often into `~/context/repos/`.
- **Aliases:** shared ones go in `tools/aliases/aliases.zsh`; machine-only ones (box names, local paths) in `~/.zshrc`, below the `source` line.
- **Macros:** the ticket template and folders in `tools/macros/README.md`.

Check: `grep -rn 'Fill:' ~/context/credentials` finds nothing.

## 6. Each repo

Before a repo's first ticket, run `/mattpocock-skills:setup-matt-pocock-skills` in it. It sets up the repo's tracker and labels - step 0 of the Workflow in AGENTS.md.

## Updating

`git -C ~/context pull`, then re-run each harness's copy line from step 2 - the rules files are copies, so they don't update on their own. Skills are symlinks into this repo, so they do.
