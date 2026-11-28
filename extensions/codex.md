# Codex

OpenAI's agent CLI. Kind: harness.

- **Source:** npm `@openai/codex` - repo https://github.com/openai/codex, docs at https://developers.openai.com/codex
- **Version:** pinned `0.172.0` (latest on 2026-11-27). npm takes an exact version; the `curl | sh` installer and the Homebrew cask don't. Bump it here on purpose.

## Install

    npm install -g @openai/codex@0.172.0

Stop the startup update check - add to `~/.codex/config.toml`:

```toml
check_for_update_on_startup = false
```

Run `codex` once and sign in.

## Wire

- **Global rules:** Codex reads `AGENTS.md` from its home, `~/.codex` (or `$CODEX_HOME` when set):

      cp ~/context/AGENTS.md ~/.codex/AGENTS.md

  A real copy, not a link - run it again after every `git -C ~/context pull`.

  An `AGENTS.override.md` in the same folder wins over it - keep that file absent.
- **Skills:** Codex reads user skills from `~/.agents/skills/` and follows symlinks there. Gemini CLI reads the same folder, so one link covers both:

      mkdir -p ~/.agents/skills
      for skill in ~/context/skills/*/; do ln -sfn "${skill%/}" ~/.agents/skills/"$(basename "$skill")"; done

- **Statusline:** Codex's footer shows built-in items only and runs no command, so `~/context/tools/statusline/` doesn't apply. Pick items with `/statusline`; it saves them to `tui.status_line` in `config.toml`.

## Check

- `codex --version` prints `0.172.0`.
- `codex --ask-for-approval never "Summarize the current instructions."` cites the rules from `~/context/AGENTS.md`.
- In a session, `/skills` lists `ticket-runbook` and `cleanup-comments`. Mention one with `$`.

## Uninstall

    npm uninstall -g @openai/codex
    rm ~/.codex/AGENTS.md
    find ~/.agents/skills -maxdepth 1 -type l -lname "$HOME/context/skills/*" -delete

Skip the `find` if Gemini CLI still uses those links. `~/.codex/` holds sessions and config - delete it only for a clean slate.
