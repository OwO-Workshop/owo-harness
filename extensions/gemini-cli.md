# Gemini CLI

Google's agent CLI. Kind: harness.

- **Source:** npm `@google/gemini-cli` - repo https://github.com/google-gemini/gemini-cli, docs at https://geminicli.com/docs
- **Version:** pinned `0.71.1` (latest on 2026-11-27). Bump it here on purpose.

Google replaced Gemini CLI with Antigravity CLI for unpaid-tier and Google One users on 2026-06-18. Confirm your account still gets Gemini CLI before installing; Antigravity CLI would be its own entry.

## Install

Needs Node.js 20+.

    npm install -g @google/gemini-cli@0.71.1

Stop it updating itself past the pin - merge into `~/.gemini/settings.json`, keeping every other key:

```json
{ "general": { "enableAutoUpdate": false } }
```

Run `gemini` once and sign in.

## Wire

- **Global rules:** Gemini CLI reads `GEMINI.md`, so copy `AGENTS.md` in under that name - a real file, not a link:

      cp ~/context/AGENTS.md ~/.gemini/GEMINI.md

  Run it again after every `git -C ~/context pull`.

- **Skills:** user skills live in `~/.gemini/skills/` or its alias `~/.agents/skills/` - the same folder Codex reads. If Codex is wired, the links are already there. Otherwise run the `~/.agents/skills` loop from `codex.md`. The docs don't say whether symlinked skill folders load: if the Check fails, run `/skills link <absolute path to ~/context/skills>` in a session instead.
- **Statusline:** the footer shows built-in items only (`ui.footer.items` in `settings.json`) and runs no command, so `~/context/tools/statusline/` doesn't apply.

## Check

- `gemini --version` prints `0.71.1`.
- In a session, `/memory show` includes the rules from `~/context/AGENTS.md`.
- `gemini skills list` lists `ticket-runbook` and `cleanup-comments`. Gemini asks you to approve each skill the first time it activates.

## Uninstall

    npm uninstall -g @google/gemini-cli
    rm ~/.gemini/GEMINI.md

Remove the skill links with the `find` line in `codex.md`, unless Codex still uses them. `~/.gemini/` holds sessions, settings and extensions - delete it only for a clean slate.
