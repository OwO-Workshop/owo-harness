# Install

This lays down `~/context/` from a fresh clone, then wires in each harness. It's the only file in the repo that names a harness - everything else says `~/context/...`.

**An agent can run this.** Go top to bottom, and run each step's check before moving on.

- **(human)** marks a hand-over: the wipe's y/N, slash commands inside a harness, logging in, binding keys, and anything only the human knows.
- **unconfirmed** marks a fact the harness's docs didn't settle. Run the check beside it, then write the answer into this file.

When it's done, the machine looks like this:

```
~/context/
├── harness/        this repo - pull only
├── credentials/    filled from harness/templates/credentials
├── repos/          read-only reference clones
├── backups/        wipe backups
├── secret-access/  scoped secret access scripts written on this machine
├── audits/         one markdown audit log per project, from the daily audit
├── cache/          the statusline's usage cache, usage.txt
└── machine.env     this machine's settings - which agent the macros run, what the dashboard watches
```

Only `harness/` is git. The rest belongs to this machine and stays out of the repo.

## Harnesses at a glance

| | Claude Code | Codex | Antigravity |
|---|---|---|---|
| Home | `~/.claude/` | `~/.codex/` (`$CODEX_HOME` when set) | `~/.gemini/` - the App and IDE use `~/.gemini/config/`, the CLI (`agy`) `~/.gemini/antigravity-cli/` |
| Rules file (a copy) | `~/.claude/CLAUDE.md` | `~/.codex/AGENTS.md` | `~/.gemini/AGENTS.md` |
| Skills folder (links) | `~/.claude/skills/` | `~/.agents/skills/` | `~/.gemini/config/skills/` - links **unconfirmed** |
| A repo's rules file | `CLAUDE.md` | `AGENTS.md` | `AGENTS.md` |
| A repo's skills folder | `.claude/skills/` | `.agents/skills/` - **unconfirmed** | **unconfirmed** |
| Calls a skill as | `/mattpocock-skills:tdd` | `$tdd` - exact name from `/skills` | `/tdd` - **unconfirmed** |
| Strongest model, effort | `opus`; the subagent `effort` setting (`low`/`medium`/`high`) | **unconfirmed** | **unconfirmed** |
| Built-in code review | `/code-review` | **unconfirmed** | **unconfirmed** |
| Status line | runs `statusline.py` | built-in items only | runs `statusline.py` |
| Wipe paths | `~/.claude ~/.claude.json` | `~/.codex ~/.agents` | `~/.gemini` |

The middle rows fill the generic terms in the rules and skills: "the repo's agent rules file", "the repo's skills folder", "the strongest available model", "the harness's built-in code review".

## 0. Clone, and optionally wipe

    git clone https://github.com/constdecimals9/const-decimals-harness.git /tmp/harness-install

Ask the human whether to wipe every agent's old context first **(human)**.

On a yes, read `/tmp/harness-install/skills/wipe-agent-context/SKILL.md` and run it from that clone - skills aren't installed yet. The skill:

- finds the old context, starting from the table's Wipe paths
- zips it to `~/context/backups/<date>.zip`, which survives the wipe
- deletes it only once the human says yes **(human)**
- hands back the restore command

The running agent's own home is in its Wipe paths, so the skill leaves it for last. The human quits the agent, runs the one `rm -rf` it hands over, starts a fresh session (logging in again), and picks this file back up at step 1 **(human)**.

Check: `ls ~/context` shows only `backups/` (plus `credentials/` and `repos/` if the skill restored them), or nothing if the human skipped the wipe.

## 1. Lay down ~/context

    mkdir -p ~/context && mv /tmp/harness-install ~/context/harness
    cd ~/context && mkdir -p credentials/boxes repos backups secret-access audits cache
    cp -n harness/templates/credentials/README.md credentials/README.md
    cp -n harness/templates/credentials/boxes/connection-guide.md credentials/boxes/connection-guide.md

If `~/context/harness` already exists, run `git -C ~/context/harness pull` in place of the `mv`, then `rm -rf /tmp/harness-install`.

Check: `git -C ~/context/harness status` is clean, and `ls ~/context` shows `audits backups cache credentials harness repos secret-access`.

## 2. Harnesses

Ask the human which harnesses they use **(human)**. For each one, run its section below top to bottom: install, rules and skills, skill packs, statusline.

Every section copies the rules and links the skills with the same two commands. Set `rules_file` and `skills_folder` from the table above, and delete any old skill of the same name first:

    cp ~/context/harness/rules/AGENTS.md "$rules_file"
    mkdir -p "$skills_folder" && for skill in ~/context/harness/skills/*/; do ln -sfn "${skill%/}" "$skills_folder/$(basename "$skill")"; done

The rules file is a real copy, so re-run the `cp` after every pull (see Updating).

Check, for each harness: start a session and ask what it would name a bug-fix branch. It answers `<username>/<feature-or-bug>`.

## 3. Machine settings

Ask the human which harness the macros start and the dashboard watches - one per machine **(human)**. Write `~/context/machine.env` from the block in that harness's section, then add:

- **`PROJECT_ROOT="code"`:** where the human keeps code, relative to `~`. Ask; default `code`.
- **`TICKETS_FOLDER="$HOME/tickets"` and `PLAYGROUND_FOLDER="$HOME/playground"`:** where the macros make tickets and chats. Ask; defaults as shown.
- **`AI_PROCESS_KEYWORDS`:** append the process names of any other AI apps on the machine, from `chatgpt copilot cursor perplexity codeium tabnine aider`.

The file is bash: the macros source it, and the dashboard reads its `NAME="value"` lines. Each key is explained in `~/context/harness/tools/macros/README.md` and `~/context/harness/tools/system-tui/README.md`.

Check: `bash -n ~/context/machine.env` passes, and `bash -c 'source ~/context/machine.env && "${QUICK_MODEL_COMMAND[@]}" "say hi"'` prints an answer.

## 4. Tools

- **Aliases:** `grep -qxF 'source ~/context/harness/tools/aliases/aliases.zsh' ~/.zshrc || echo 'source ~/context/harness/tools/aliases/aliases.zsh' >> ~/.zshrc`
- **Statusline:** for each harness whose section has a Statusline step, build `statusline.py` from `~/context/harness/tools/statusline/README.md` with that section's `FIELDS` map, then wire it as the section says.
- **System dashboard:** an agent writes it from the Rust spec in `~/context/harness/tools/system-tui/README.md`. `SESSION_READER_PY` comes from the Dashboard step of the harness picked in step 3; leave it empty if that section has none. `caffeine` opens it and keeps the machine awake while it's up.
- **Macros (human binds the keys):** follow `~/context/harness/tools/macros/README.md`. Its ticket template rename uses "A repo's rules file" from the table above.

Check: a new shell has `ghs` and `caffeine`, the statusline shows in a new session, and `~/context/cache/usage.txt` holds a row once a session with plan limits has run.

## 5. Make it yours

Every file a person makes their own holds a spot ready to fill: a heading, an empty table, or a commented line with `<placeholders>`. Walk this list with the human, one item at a time **(human)**. A skipped item keeps its default.

- **Branch handle:** the `<username>` in the Git rules of `rules/AGENTS.md`. Agents derive it from the GitHub login - confirm it with the human.
- **Voice:** add samples under **Your voice** in `~/context/harness/guides/voice.md`, or keep the default voice.
- **Credentials:** fill the empty tables and sections in `~/context/credentials/README.md` and `~/context/credentials/boxes/connection-guide.md` - one row per box, account, database, RPC, API key and fund-moving key.
  - **Where:** a location - an AWS secret name or a file path. The key, password or token stays there.
  - **Real access:** what the credential can actually do, found by trying a read.
  - **Tunnels:** note a database reachable only through a tunnel, and name the box.
  - **Commands:** run each one read-only before it goes in the connection guide.
- **Secret access scripts:** the first time an agent needs a key, it writes a scoped script into `~/context/secret-access/`, by `~/context/harness/tools/secret-access/README.md`.
- **Reference repos:** clone the repos you read often into `~/context/repos/`.
- **Aliases:** the ones in `aliases.zsh` are suggestions - keep `caffeine`, which the system dashboard needs, and drop any others.
  - Shared ones go under `YOUR ALIASES` in `~/context/harness/tools/aliases/aliases.zsh`.
  - Machine-only ones (box names, local paths) go in `~/.zshrc`, below the `source` line.
  - Each is one line, with a comment above saying what it does.
  - An alias wraps a command that already exists. Logic goes in a function, or a script in its own `tools/` folder once it outgrows a few lines.
- **Macro folders:** `TICKETS_FOLDER` and `PLAYGROUND_FOLDER` in `~/context/machine.env`, set in step 3.
- **Ticket template:** anything every ticket should start with goes in `Template/` inside the tickets folder - its rules file and `.gitignore`.

Check: `grep -rn '<[a-z][a-z /-]*>' ~/context/credentials` finds nothing.

## 6. Each repo

Before a repo's first ticket, run `/mattpocock-skills:setup-matt-pocock-skills` in it, spelled as the harness calls a skill (see the table). It sets up the repo's tracker and labels - step 0 of the Workflow in `rules/AGENTS.md`.

Check: the repo has `docs/agents/`.

## Updating

    git -C ~/context/harness pull

Then, for each harness on the machine:

- **Rules:** re-copy them - `cp ~/context/harness/rules/AGENTS.md <its rules file>`.
- **Skills:** links update on their own. A section that fell back to copies re-copies them.
- **Skill packs:** live packs update through the harness's plugin system, or the `git pull` lines in its section.

Check: `diff ~/context/harness/rules/AGENTS.md <each rules file>` prints nothing.

---

## Claude Code

- **Source:** npm `@anthropic-ai/claude-code` - docs at https://code.claude.com/docs/en/setup
- **Version:** pinned `2.1.326` (the `stable` tag on 2026-11-27). npm ships the same native binary as the `curl | bash` installer, without piping a script into a shell. Bump it here on purpose.

### Install

Needs Node.js 22+. Run without `sudo`:

    npm install -g @anthropic-ai/claude-code@2.1.326

Hold it at the pin - merge this into `~/.claude/settings.json`, keeping every other key:

```json
{ "env": { "DISABLE_AUTOUPDATER": "1" } }
```

Run `claude` once and log in **(human)**.

Check: `claude --version` prints `2.1.326 (Claude Code)`, and `claude doctor` shows `Auto-updates` as `disabled (set by env: DISABLE_AUTOUPDATER)`.

### Rules and skills

Set `rules_file=~/.claude/CLAUDE.md` and `skills_folder=~/.claude/skills`, then run step 2's two commands. Use the copy, even though Claude Code takes `@path` imports.

Check: in a session, `/context all` lists `~/.claude/CLAUDE.md` under **Memory files**, and `/skills` lists `ticket-runbook` and `cleanup-comments`.

### Skill packs (human)

Slash commands in a session, each line its own prompt:

    /plugin marketplace add anthropics/claude-plugins-official
    /plugin install mattpocock-skills@claude-plugins-official
    /plugin marketplace add DietrichGebert/ponytail
    /plugin install ponytail@ponytail

Then `/plugin` -> **Marketplaces** -> `ponytail` -> turn auto-update on. Claude Code turns it off for third-party marketplaces.

`claude-plugins-official` already auto-updates, but it points at a commit Anthropic bumps, so Matt Pocock's skills trail their repo a little. If neither `/mattpocock-skills:wayfinder` nor `/wayfinder` exists yet, copy the repo's `skills/engineering/wayfinder/` folder to `~/.claude/skills/wayfinder/`. Delete that copy once the plugin ships it, so it loads once.

Check: `claude plugin list` shows `mattpocock-skills` and `ponytail`, and `/mattpocock-skills:tdd`, `/mattpocock-skills:wayfinder` (or `/wayfinder`) and `/ponytail:ponytail-review` exist.

- **Pin:** add the pack's own marketplace at the ref, then install from it.
  - `/plugin marketplace add <owner>/<repo>#<tag>`. Matt Pocock's own marketplace is `mattpocock/skills` (marketplace name `mattpocock`).
  - The docs promise branches and tags. For a commit, try `#<commit-sha>` and confirm it in `/plugin` -> **Marketplaces**; if it's rejected, use the nearest tag.
  - Uninstall the copy from the other marketplace first, so the skills load once.
- **Uninstall:** `claude plugin uninstall mattpocock-skills@claude-plugins-official` (and `rm -rf ~/.claude/skills/wayfinder` if you copied it), then `claude plugin uninstall ponytail@ponytail` and `claude plugin marketplace remove ponytail`.

### Statusline

Build the file at `~/.claude/statusline/statusline.py` and `chmod +x` it. Its `FIELDS` map:

| Name | Path |
|---|---|
| `model` | `model.display_name` |
| `effort` | `effort.level` |
| `context_used_percentage` | `context_window.used_percentage` |
| `context_tokens` | `context_window.total_input_tokens` |
| `five_hour_used_percentage` | `rate_limits.five_hour.used_percentage` |
| `five_hour_resets_at` | `rate_limits.five_hour.resets_at` |
| `seven_day_used_percentage` | `rate_limits.seven_day.used_percentage` |
| `seven_day_resets_at` | `rate_limits.seven_day.resets_at` |

`rate_limits` exists only on subscription plans (Pro, Max). Without it the line shows `plan n/a`.

Wire it: read `~/.claude/settings.json`. If it already has a `statusLine`, ask the human before replacing it **(human)**. Otherwise merge this in, keeping every other key. Spell out the absolute path - `~` isn't expanded everywhere. `refreshInterval` is in seconds.

```json
"statusLine": { "type": "command", "command": "/Users/<you>/.claude/statusline/statusline.py", "refreshInterval": 10 }
```

Delete any old usage cache at `~/.claude/statusline/usage.txt` or `~/.local/state/statusline/usage.txt`.

Check: `echo '{"model":{"display_name":"Opus"},"context_window":{"used_percentage":27,"total_input_tokens":268000}}' | NO_COLOR=1 ~/.claude/statusline/statusline.py` prints `Opus │ ctx 27% 268k │ plan n/a`.

### machine.env

```bash
AGENT_COMMAND=(claude)
AGENT_SESSION_NAME_FLAG="-n"
AGENT_CHAT_FLAGS=(--model opus --effort medium)
QUICK_MODEL_COMMAND=(claude -p --model haiku --tools "" --no-session-persistence)
SESSION_LOGS_GLOB=".claude/projects/*/*.jsonl"
AI_PROCESS_KEYWORDS="claude anthropic"
```

### Dashboard

`SESSION_READER_PY` reads JSONL, one object per line:

- **label:** within the first 40 lines, the first `type: "user"` line whose text doesn't start with `<` - that skips slash-command wrappers. `message.content` is a string or a list of `{text}` parts.
- **ctx:** read the last 64 KB and walk back to the newest line with `message.usage`. Take `usage.iterations[-1]` if it's there, else `usage`, and sum `input_tokens + cache_creation_input_tokens + cache_read_input_tokens`.
- **cwd:** that same line's `cwd` field.

### Uninstall

    npm uninstall -g @anthropic-ai/claude-code
    find ~/.claude/skills -maxdepth 1 -type l -lname "$HOME/context/harness/skills/*" -delete
    rm ~/.claude/CLAUDE.md

Then run the skill packs' uninstall lines, and delete the `statusLine` and `DISABLE_AUTOUPDATER` entries from `~/.claude/settings.json`. `~/.claude/` holds sessions and settings - delete it only when wiping the machine.

---

## Codex

- **Source:** npm `@openai/codex` - repo https://github.com/openai/codex, docs at https://developers.openai.com/codex
- **Version:** pinned `0.172.0` (latest on 2026-11-27). npm takes an exact version; the `curl | sh` installer and the Homebrew cask don't. Bump it here on purpose.

### Install

    npm install -g @openai/codex@0.172.0

Turn off the startup update check - add to `~/.codex/config.toml`:

```toml
check_for_update_on_startup = false
```

Run `codex` once and sign in **(human)**.

Check: `codex --version` prints `0.172.0`.

### Rules and skills

Set `rules_file=~/.codex/AGENTS.md` (under `$CODEX_HOME` when that's set) and `skills_folder=~/.agents/skills`, then run step 2's two commands.

- Codex has no imports, and caps the rules at 32 KiB.
- An `AGENTS.override.md` in the same folder wins over the copy - keep that file absent.

Check: `wc -c < ~/.codex/AGENTS.md` is under 32768, `ls ~/.codex/AGENTS.override.md` finds nothing, `codex --ask-for-approval never "Summarize the current instructions."` cites the rules, and `/skills` in a session lists `ticket-runbook` and `cleanup-comments`.

### Skill packs

From each pack's own install docs. The subcommands are **unconfirmed** - run `codex plugin --help` first:

    codex plugin marketplace add mattpocock/skills
    codex plugin add mattpocock-skills@mattpocock
    codex plugin marketplace add DietrichGebert/ponytail
    codex plugin add ponytail@ponytail

Then run `codex`, review and trust Ponytail's two hooks in `/hooks`, and start a new thread **(human)**. Matt Pocock's skills each carry an `agents/openai.yaml` that Codex reads for display name and invocation policy - nothing to set.

Check: `/skills` lists `tdd`, `wayfinder` and `ponytail-review`.

- **Pin:** `codex plugin marketplace add <owner>/<repo> --ref <ref>`. Confirm a tag or commit works with `codex plugin marketplace add --help`.
- **Uninstall:** each pack from the `/plugins` browser **(human)**.

### Statusline

Codex's footer shows built-in items only and runs no command, so `statusline.py` doesn't apply. The dashboard's AGENT USAGE stays empty unless another harness writes the cache.

Pick items with `/statusline`; it saves them to `tui.status_line` in `config.toml`. **Unconfirmed** - from secondary sources only.

Check: `/statusline` opens the picker.

### machine.env

```bash
AGENT_COMMAND=(codex)
AGENT_SESSION_NAME_FLAG=""
AGENT_CHAT_FLAGS=()
QUICK_MODEL_COMMAND=(codex exec)
SESSION_LOGS_GLOB=""
AI_PROCESS_KEYWORDS="codex openai chatgpt gpt-4 gpt4"
```

**Unconfirmed:**

- **Session-name flag:** read `codex --help` and fill it in.
- **Quick model flags:** the flags that make `codex exec` a small model with no tools and no saved session - read `codex exec --help` and fill them in.
- **Session logs:** `SESSION_LOGS_GLOB` stays empty until someone writes a reader for Codex's session logs (likely under `~/.codex/sessions/` - check with `ls`). Until then the dashboard shows `no session logs configured`.

### Uninstall

    npm uninstall -g @openai/codex
    rm ~/.codex/AGENTS.md
    find ~/.agents/skills -maxdepth 1 -type l -lname "$HOME/context/harness/skills/*" -delete

Then run the skill packs' uninstall lines. `~/.codex/` holds sessions and config - delete it only when wiping the machine.

---

## Antigravity

Antigravity replaces Gemini CLI.

- **Source:** docs at https://antigravity.google/docs (`rules`, `skills`, `cli/statusline`, `cli/gcli-migration`). The package or download is **unconfirmed**.
- **Version:** pinned - **unconfirmed** until the install below writes it here.

### Install

1. Find the official package or download in the docs.
2. Read the installer under the supply-chain rules in `~/context/harness/guides/extensions.md`.
3. Install an exact version, then write the source and version above.
4. Turn off auto-update, if the CLI has a setting for it.
5. Sign in once **(human)**.

Check: `agy --version` prints the version written above.

### Rules and skills

Set `rules_file=~/.gemini/AGENTS.md` and `skills_folder=~/.gemini/config/skills` (every surface reads it), then run step 2's two commands.

Antigravity reads `AGENTS.md` or `GEMINI.md` from `~/.gemini/`. A `~/.gemini/GEMINI.md` left over from Gemini CLI loads a second rule set - show it to the human and delete it **(human)**.

Whether linked skill folders load is **unconfirmed**. Check: in an `agy` session, `/ticket-runbook` and `/cleanup-comments` exist - the CLI turns skills into slash commands.

If they're missing, swap the links for copies, and re-copy after every pull:

    find ~/.gemini/config/skills -maxdepth 1 -type l -lname "$HOME/context/harness/skills/*" -delete
    cp -R ~/context/harness/skills/. ~/.gemini/config/skills/

Write the result here: links load, or copies.

### Skill packs

No plugin path is confirmed, so each pack is a clone in `~/.gemini/packs/`, its skills linked like ours. Read each repo before linking it:

    mkdir -p ~/.gemini/packs
    git clone https://github.com/mattpocock/skills.git ~/.gemini/packs/mattpocock-skills
    git clone https://github.com/DietrichGebert/ponytail.git ~/.gemini/packs/ponytail
    find ~/.gemini/packs/mattpocock-skills/skills/engineering ~/.gemini/packs/mattpocock-skills/skills/productivity ~/.gemini/packs/ponytail \
      -name SKILL.md -not -path '*/.git/*' | while read -r skill_file; do
      skill="$(dirname "$skill_file")"; ln -sfn "$skill" ~/.gemini/config/skills/"$(basename "$skill")"
    done

If the skills check above fell back to copies, copy these too.

Ponytail also ships a `gemini-extension.json` that loads its always-on ruleset in Gemini CLI. Whether Antigravity loads it is **unconfirmed** - look for an extensions command in `agy --help`.

Check: `/tdd`, `/wayfinder` and `/ponytail-review` exist in an `agy` session.

- **Live:** `git -C ~/.gemini/packs/<pack> pull` on every update.
- **Pin:** `git -C ~/.gemini/packs/<pack> checkout <tag-or-commit>`, and skip the pull.
- **Uninstall:** `find ~/.gemini/config/skills -maxdepth 1 -type l -lname "$HOME/.gemini/packs/*" -delete && rm -rf ~/.gemini/packs`.

### Statusline

The CLI runs a command for its status line: `statusLine` in `~/.gemini/antigravity-cli/settings.json`, with a JSON object on stdin. Build the file at `~/.gemini/antigravity-cli/statusline.py` and `chmod +x` it.

The JSON has its own shape: plan usage sits under `quota`, and effort at `model.effort`. **Unconfirmed:** every other `FIELDS` path, the `statusLine` entry's exact shape, and whether it reruns on a timer.

1. Read `cli/statusline` in the docs.
2. Ask the human before replacing an existing `statusLine` **(human)**.
3. Capture a real sample: point `statusLine` at `/bin/sh -c 'cat > ~/context/cache/statusline-sample.json'`, then open a session.
4. Fill `FIELDS` from the sample, and write the map here.
5. Point `statusLine` at the script's absolute path.

Check: `NO_COLOR=1 ~/.gemini/antigravity-cli/statusline.py < ~/context/cache/statusline-sample.json` prints the model and `ctx`, then `rm ~/context/cache/statusline-sample.json`.

### machine.env

```bash
AGENT_COMMAND=(agy)
AGENT_SESSION_NAME_FLAG=""
AGENT_CHAT_FLAGS=()
QUICK_MODEL_COMMAND=()
SESSION_LOGS_GLOB=""
AI_PROCESS_KEYWORDS="antigravity agy gemini"
```

**Unconfirmed:**

- **Session-name flag:** read `agy --help` and fill it in.
- **Quick model command:** a one-shot command for a small model with no tools, from `agy --help`. The macros stop with an error until `QUICK_MODEL_COMMAND` is set.
- **Session logs:** `SESSION_LOGS_GLOB` stays empty until someone writes a reader for Antigravity's session logs.

### Uninstall

Undo the install the way it went in (**unconfirmed** until the source above is written), then:

    rm ~/.gemini/AGENTS.md
    find ~/.gemini/config/skills -maxdepth 1 -type l -lname "$HOME/context/harness/skills/*" -delete

If the skills fell back to copies, remove them by name: one `rm -rf ~/.gemini/config/skills/<name>` per folder in `~/context/harness/skills/`.

Then run the skill packs' uninstall line, and delete the `statusLine` entry from `~/.gemini/antigravity-cli/settings.json`. `~/.gemini/` holds sessions and settings - delete it only when wiping the machine.
