# Extensions

An extension is anything layered on top of this harness: a skill pack it installs, or your own skills, workflows, hooks and rules. Each kind has one home and one shape, so adding one means copying an entry or a folder.

Rule IDs: see Rule IDs in `rules/AGENTS.md`.

## Retired rule IDs

Rule IDs are permanent (`RULE-001`); retired numbers stay reserved and are never reused.

- **`RULE-002`** *(retired — formerly "Harness clone is pull-only")*: native plugin installs live in each harness's managed read-only plugin cache and update via `owo-sync` or the harness's plugin manager rather than a manual `$OWO_HOME/harness/` git clone. Personal edits still belong outside the shipped harness in `$OWO_HOME/extensions/` (`EXT-005`).
- **`RULE-051`** *(retired — formerly "User-invoked skills")*: replaced by standard `agentskills.io` YAML frontmatter `disable-model-invocation: true` on user-invoked skills, enforced directly by the harness rather than by prose in `rules/AGENTS.md`.

## Kinds

**EXT-001 - Base pack**

A **base pack** is a skill pack someone else maintains, installed on every machine. Its entry lives under Skill packs below. INSTALL.md's Skill packs step installs it.

**EXT-002 - Personal extension**

A **personal extension** is your own skill, workflow, hook, rule, voice sample or alias. It lives in `$OWO_HOME/extensions/`, by Your extensions below. A workflow of your own is a skill that names the skills it runs, in order.

**EXT-028 - Suggested extension**

A **suggested extension** is an app worth having beside the harness. `extensions/suggested/README.md` lists them, in this harness, not your `$OWO_HOME/extensions/`. Nothing installs them and no rule needs them.

## Your extensions

**EXT-005 - Outside the shipped harness**

`$OWO_HOME/extensions/` sits outside the shipped harness (plugin cache or `$OWO_HOME/harness/` clone), so updates stay clean and nothing personal lands in this public repo.

**EXT-007 - Seeded at install**

INSTALL.md step 1 seeds it from `templates/extensions/`, and never overwrites a file that's there.

| Path | What it holds | How it loads |
|------|---------------|--------------|
| `README.md` | The index: each skill, workflow and hook, and when to reach for it | the Files table in `rules/AGENTS.md` points every agent at it |
| `rules.md` | Extra global context for every agent | appended to each harness's rules copy, by INSTALL.md's Harness wiring step |
| `skills/<name>/SKILL.md` | Your skills and workflows | linked into each harness's user skills folder by the same step, after the shipped skills - so one with a shipped skill's name wins |
| `hooks/` | Hook scripts | wired by each harness's own hook mechanism, by the same step |
| `voice.md` | Your writing samples or voice rules | read with the voice guide, and wins over its defaults |
| `aliases.zsh` | Your aliases, and `unalias` lines for shipped ones you turn off | sourced after the shipped aliases |

## Add your own

**EXT-009 - Paths and index rows**

Paths are under `$OWO_HOME/extensions/`. A skill, workflow or hook also gets a row in `README.md` saying when to reach for it.

**EXT-010 - Skill or workflow**

Write `skills/<name>/SKILL.md`, then link it by INSTALL.md's Harness wiring step. Done when a fresh session lists it.

**EXT-011 - Hook**

Put the script in `hooks/`, `chmod +x` it, and wire it by each harness's Hooks fact in `$OWO_HOME/harnesses.md`. Its `README.md` row names its event. Done when it fires in a fresh session, or the human knows where it can't be wired.

**EXT-012 - Rule**

Add it to `rules.md` as a direct instruction, then redo the rules copy by Updating in INSTALL.md. Done when Updating's check passes.

**EXT-015 - Vet copied code**

A skill or hook copied from someone else is outside code: vet it by the supply-chain rules first. It has no pack entry, so its row in `$OWO_HOME/extensions/README.md` is its entry: the source URL and the commit you copied it at. A copy of a skill a base pack now ships goes to `$OWO_HOME/backups/`, commit known or not, and you tell the human.

## Supply-chain rules

A base pack, or anything copied in from outside, is someone else's code running with our access. Before adding one:

**EXT-016 - Earn the slot**

An extension earns its slot: it replaces something we'd otherwise write. A nice-to-have stays out.

**EXT-017 - Read before you run**

Read the installer, the plugin manifest, and every hook or MCP server it starts. Download an installer to a file, read it, and install from that file. Never `curl | sh`, `npx <installer>` or a skill copier like `skills.sh`.

**EXT-018 - One source**

Install or copy from the official repo or registry the entry names.

**EXT-019 - Pin by default**

Write an exact version, tag or commit into the entry. `live` needs a written reason on the Version line. To freeze a live pack, pin it by INSTALL.md's Skill packs step, then commit the pinned ref and the date to its Version line.

**EXT-020 - Keys stay out**

An entry holds no keys or tokens. A key an extension needs goes through a scoped script in `$OWO_HOME/secret-access/`.

## Pack entry shape

**EXT-022 - Pack entry fields**

A skill pack entry has, in this order:

1. **Title and one line** - what it is.
2. **Source** - the one official URL it installs from, and how its releases are tagged.
3. **Version** - `pinned` to an exact version, tag or commit, or `live` (tracks upstream), with the reason.
4. **Called by** - which of our skills and Workflow steps call it, and which of those skills are user-invoked.
5. **Ruleset** - what it loads into every session, if it does.
6. **Read first** - anything it runs or writes on the machine, if it does.

## Add a skill pack

**EXT-023 - Add a skill pack**

In order: vet it by the supply-chain rules above, copy the closest entry below and rewrite every field of EXT-022, add a skill from it to the check in INSTALL.md's Skill packs step - both commits to this repo, as the clone is pull-only - then pull and install it on one machine by that step. Done when that check passes, new skill included.

## Skill packs

**EXT-027 - Skill names**

Names below use canonical `agentskills.io` bare names (e.g. `tdd`, `ponytail-review`). Translate each to your harness's Skill call syntax per `$OWO_HOME/harnesses.md` (recorded by INSTALL.md's Know your harness step).

### Matt Pocock's skills

Engineering skills - grilling, tickets, TDD, code review, PRs, wayfinder maps.

**Source:** https://github.com/mattpocock/skills (MIT). Releases are tagged `vX.Y.Z`.

**Version:** pinned. Pinned via `.claude-plugin/marketplace.json` and bumped deliberately with `owo-sync bump` (per `EXT-019`).

**Called by:**
- The Workflow in `rules/AGENTS.md` and `guides/workflow.md`: `setup-matt-pocock-skills` (step 0, via `INSTALL.md`), `grill-with-docs`, `wayfinder` and `to-tickets`.
- The Audits in `guides/audits.md`: `improve-codebase-architecture`.
- `ticket-runbook`: `code-review` and `pr`, plus `tdd` via PROG-001.

User-invoked: every skill above but `tdd`, `code-review` and `pr` - marked `disable-model-invocation: true` in frontmatter (`RULE-051` retired).

### Ponytail

Lazy-senior-dev mode: the smallest solution that works, plus reviews that hunt over-engineering.

**Source:** https://github.com/DietrichGebert/ponytail (MIT). Releases are tagged `vX.Y.Z`.

**Version:** pinned. Pinned via `.claude-plugin/marketplace.json` and bumped deliberately with `owo-sync bump` (per `EXT-019`).

**Called by:**
- `ticket-runbook` step 4: `ponytail-review`.
- The Audits in `guides/audits.md`: `ponytail-audit`.

**Ruleset:** the pack loads its own ruleset every session at level `full`, so `rules/AGENTS.md` carries none of it. Set `PONYTAIL_DEFAULT_MODE` (`lite`/`full`/`ultra`/`off`) to change the level.

**Read first:**
- Where a harness runs plugin hooks, it runs Node.js lifecycle hooks (`hooks/*.js`). Put `node` on the non-interactive shell's PATH.
- From 5.x it draws a status band, adds a map of the repo's function and class names to each session, and writes a per-task row and a `board.html` to `~/.config/ponytail/band/`. It keeps per-project mode state under `<harness global home>/ponytail-modes/` (per `$OWO_HOME/harnesses.md`) alongside `~/.config/ponytail/`. After an uninstall, remove `~/.config/ponytail` and `<harness global home>/ponytail-modes` for each harness that ran it.
- Leave the plugin's optional webhook URL empty, so everything stays on the machine.
