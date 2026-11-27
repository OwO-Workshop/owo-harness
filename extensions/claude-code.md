# Claude Code

Anthropic's agent CLI. Kind: harness.

- **Source:** npm `@anthropic-ai/claude-code` - docs at https://code.claude.com/docs/en/setup
- **Version:** pinned `2.1.326` (the `stable` tag on 2026-11-27). The npm package ships the same native binary as the `curl | bash` installer, without piping a script into a shell. Bump it here on purpose.

## Install

Needs Node.js 22+. Run without `sudo`:

    npm install -g @anthropic-ai/claude-code@2.1.326

Stop it updating itself past the pin - merge this into `~/.claude/settings.json`, keeping every other key:

```json
{ "env": { "DISABLE_AUTOUPDATER": "1" } }
```

Run `claude` once and log in.

## Wire

- **Global rules:** put `@~/context/AGENTS.md` on the first line of `~/.claude/CLAUDE.md`. Claude Code finds an `AGENTS.md` on its own only in the working directory and its parents, so the user-level file imports this one.
- **Skills:** personal skills live in `~/.claude/skills/<name>/`, and a symlinked folder loads like a real one. Link each bundled skill (delete any old copy of the same name first):

      mkdir -p ~/.claude/skills
      for skill in ~/context/skills/*/; do ln -sfn "${skill%/}" ~/.claude/skills/"$(basename "$skill")"; done

- **Statusline:** follow "Install - Claude Code" in `~/context/tools/statusline/README.md`.

## Check

- `claude --version` prints `2.1.326 (Claude Code)`.
- `claude doctor` shows `Auto-updates` as `disabled (set by env: DISABLE_AUTOUPDATER)`.
- In a session, `/context all` lists `~/context/AGENTS.md` under **Memory files**, and `/skills` lists `ticket-runbook` and `cleanup-comments`.

## Uninstall

    npm uninstall -g @anthropic-ai/claude-code
    find ~/.claude/skills -maxdepth 1 -type l -lname "$HOME/context/skills/*" -delete

Then delete the `@~/context/AGENTS.md` line from `~/.claude/CLAUDE.md`, and the `statusLine` and `DISABLE_AUTOUPDATER` entries from `~/.claude/settings.json`. `~/.claude/` itself holds sessions and settings - delete it only for a clean slate.
