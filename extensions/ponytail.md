# Ponytail

Lazy-senior-dev mode: the smallest solution that works, plus a review that hunts over-engineering. Kind: skill pack.

- **Source:** https://github.com/DietrichGebert/ponytail (MIT)
- **Version:** live. `/ticket-runbook` runs `/ponytail:ponytail-review` on every ticket, and we want its fixes as they land. Claude Code turns auto-update off for third-party marketplaces, so turn it on (Install, below). To freeze it, see "Pin a live entry" in `README.md` - the marketplace is `DietrichGebert/ponytail`, tagged like `v5.3.3`.

## Read first

On Claude Code and Codex it runs Node.js lifecycle hooks (`hooks/*.js`), so `node` must be on the non-interactive shell's PATH. Read `hooks/` before installing. The hooks write a per-task row to `~/.config/ponytail/band/`. Leave the plugin's optional webhook URL empty, so nothing leaves the machine.

## Install

**Claude Code** - two separate prompts:

    /plugin marketplace add DietrichGebert/ponytail
    /plugin install ponytail@ponytail

Then `/plugin` -> **Marketplaces** -> `ponytail` -> turn auto-update on.

**Codex** - from the pack's INSTALL.md; confirm the subcommands with `codex plugin --help`:

    codex plugin marketplace add DietrichGebert/ponytail
    codex plugin add ponytail@ponytail

Then run `codex`, review and trust its two hooks in `/hooks`, and start a new thread.

**Gemini CLI** - it ships a `gemini-extension.json`. No hooks run here:

    gemini extensions install https://github.com/DietrichGebert/ponytail --auto-update

## Wire

- **AGENTS.md:** nothing to add. The hooks (Claude Code, Codex) or the extension's context file (Gemini CLI) load the ruleset every session at level `full`. Set `PONYTAIL_DEFAULT_MODE` (`lite`/`full`/`ultra`/`off`) to change the default.
- **`~/context/skills/`:** `/ticket-runbook` calls `/ponytail:ponytail-review`. The pack itself stays out of `~/context/skills/` - each harness's plugin system owns it.

## Check

- Claude Code: `claude plugin list` shows `ponytail`, and `/ponytail:ponytail-review` exists.
- Codex: `/skills` lists `ponytail-review`.
- Gemini CLI: `/extensions list` shows `ponytail`.

## Uninstall

- Claude Code: `claude plugin uninstall ponytail@ponytail`, then `claude plugin marketplace remove ponytail`.
- Codex: uninstall it from the `/plugins` browser.
- Gemini CLI: `gemini extensions uninstall ponytail`.
- Then `rm -rf ~/.config/ponytail` to drop its config and task rows.
