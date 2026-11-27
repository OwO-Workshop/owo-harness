# Matt Pocock's skills

Engineering skills - grilling, tickets, TDD, code review, PRs, wayfinder maps. Kind: skill pack.

- **Source:** https://github.com/mattpocock/skills (MIT)
- **Version:** live. The Workflow in `AGENTS.md` and `/ticket-runbook` are built on these skills, and we want their fixes as they land. In Claude Code it comes through `claude-plugins-official`, which auto-updates by default but points at a commit Anthropic bumps, so it trails the repo by a little. To freeze it, see "Pin a live entry" in `README.md` - the pack's own marketplace is `mattpocock/skills` (marketplace name `mattpocock`), tagged like `v1.3.2`.

## Install

**Claude Code** - two separate prompts:

    /plugin marketplace add anthropics/claude-plugins-official
    /plugin install mattpocock-skills@claude-plugins-official

`wayfinder` can land in the repo before the marketplace picks it up. If neither `/mattpocock-skills:wayfinder` nor `/wayfinder` exists, copy the repo's `skills/engineering/wayfinder/` folder to `~/.claude/skills/wayfinder/`. Delete that copy once the plugin ships it, so it doesn't load twice.

**Codex** - from the pack's README; confirm the subcommands with `codex plugin --help`:

    codex plugin marketplace add mattpocock/skills
    codex plugin add mattpocock-skills@mattpocock

Each skill carries an `agents/openai.yaml` that Codex reads for its display name and invocation policy - nothing to set.

**Gemini CLI** - no plugin, so it stays live only by re-running both lines:

    gemini skills install https://github.com/mattpocock/skills.git --path skills/engineering
    gemini skills install https://github.com/mattpocock/skills.git --path skills/productivity

## Wire

- **AGENTS.md:** the Workflow runs `/mattpocock-skills:setup-matt-pocock-skills` (once per repo), `/mattpocock-skills:grill-with-docs`, `/wayfinder` and `/mattpocock-skills:to-tickets`.
- **`~/context/skills/`:** `/ticket-runbook` calls `/mattpocock-skills:tdd`, `/mattpocock-skills:code-review` and `/mattpocock-skills:pr`. The pack itself stays out of `~/context/skills/` - each harness's plugin or skill system owns it.
- **Names:** the `mattpocock-skills:` prefix is Claude Code's. In Codex, mention a skill with `$` and take its exact name from `/skills`. Gemini CLI picks skills by name and asks before activating one.

## Check

- Claude Code: `claude plugin list` shows `mattpocock-skills`, and `/mattpocock-skills:tdd` and `/mattpocock-skills:wayfinder` (or `/wayfinder`) exist.
- Codex: `/skills` lists `tdd` and `wayfinder`.
- Gemini CLI: `gemini skills list` lists `tdd` and `wayfinder`.

## Uninstall

- Claude Code: `claude plugin uninstall mattpocock-skills@claude-plugins-official`, and `rm -rf ~/.claude/skills/wayfinder` if you copied it.
- Codex: uninstall it from the `/plugins` browser.
- Gemini CLI: find the uninstall command with `gemini skills --help`.
