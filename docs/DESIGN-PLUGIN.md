# Design Doc: OwO Harness Plugin Encapsulation (Hardened Prototype C)

- **Status:** Approved & In Implementation
- **Target Repo:** `OwO-Workshop/owo-harness` (Layer 0 of The OwO Line)
- **Editable FigJam Board (Top-Down):** https://www.figma.com/board/axt62zh43YFJycz8VHJu8G
- **Governing Charter:** `OwO-Workshop/owo-spec/CHARTER.md` (Pillars 1–5)

---

## 1. Executive Summary & Firm Recommendation

**Recommendation:** Encapsulate `OwO-Workshop/owo-harness` as **Hardened Prototype C** paired with a **~66% always-on context diet**:

1. **Multi-Native Plugin Repo (5 Adapters) + Single SHA-Pinned Manifest:**
   - One repository (`OwO-Workshop/owo-harness`) ships native plugin adapters for **Antigravity (`agy`)**, **Claude Code (`claude`)**, **Codex**, **OpenCode**, and **Pi (`pi`)** with zero file collisions.
   - `.claude-plugin/marketplace.json` is the **single source of truth** pinning exact `ref` + 40-char `sha` for both required upstream packs: `mattpocock/skills` and `DietrichGebert/ponytail`.
   - Claude Code natively resolves `"dependencies": ["mattpocock-skills", "ponytail"]` from that marketplace (`1` command install, native namespaces, untouched `ponytail` JS hooks).
   - An explicit, one-shot `libexec/owo-sync` script (invoked via `owo harness sync` / `owo harness doctor`) reads the **exact same** `marketplace.json` to stage Antigravity plugins (including a `ponytail` `rules/AGENTS.md` compatibility shim), trigger Claude's update when installed, mirror personal rules cleanly without concatenation, and handle migration (`--migrate`), diagnostics (`--doctor`), audited upstream bumps (`bump`), air-gap sync (`--offline`), and clean rollback (`--uninstall`).
2. **~66% Always-On Context Diet (`12.3 KB -> < 4.2 KB / ~1,050 tokens`):**
   - Keep only the **22 turn-1 behavioral invariants** in always-on `rules/AGENTS.md` (`4,181` bytes; hard CI ceiling: `< 4,200` bytes enforced by `scripts/test-context-diet.sh`).
   - Move **4 deterministic rules** (`RULE-036`, `RULE-039`, `RULE-021`, `RULE-047`) into **zero-token hooks**.
   - Move **17 situational rules** into single-source-of-truth on-demand homes (`guides/workflow.md`, `guides/audits.md`, `guides/programming.md`, `guides/voice.md`, `skills/artifact/SKILL.md`).
   - Retire **2 obsolete rules** (`RULE-002` pull-only clone note, `RULE-051` "User-invoked skills").
3. **One-CLI Companion Tools (`libexec/`):**
   - `tools/monitor` (`libexec/owo-monitor`, invoked via `owo monitor`), `tools/mcp` (`owo mcp --service harness`), `tools/statusline`, and `tools/macros` stay off `$PATH` under `libexec/`.

### Why Every Other Option Was Rejected
- **Prototype A (Marketplace + manual `agy` installs):** `agy plugin` has **no `update` command** (`list|import|install|uninstall|enable|disable|validate|link` only), leaves `claude` and `agy` on drifting SHAs, and leaves `ponytail` silently broken in Antigravity (`rules 0 · hooks 0` verified live via `agy plugin validate`).
- **Prototype B (Fat repo with Git submodules):** Breaks `ponytail`'s hardcoded `${CLAUDE_PLUGIN_ROOT}/hooks/ponytail-*.js` in Claude Code (`MODULE_NOT_FOUND`), ignores nested `.claude-plugin/plugin.json`, renames `/mattpocock-skills:*` to `/owo-harness:*`, fails shallow marketplace installs, and drags third-party JS/Python into `OwO-Workshop` CI/CodeQL gates.
- **Naive Prototype C (Unpinned live auto-update):** `DietrichGebert/ponytail` runs Node.js scripts on every session/turn and has an optional `webhookUrl`. Silently auto-updating third-party executable hooks violates `CHARTER.md` Pillar 2, `EXT-017`, and `EXT-019`.

### Three Live Landmines Discovered on Existing Machines
1. **`ponytail` is silently broken in Antigravity today:** `agy plugin validate ~/.gemini/config/plugins/ponytail` reports `⚠ AGENTS.md: never loaded: plugins load rules only from rules/` (`rules 0 · hooks 0`). Because `ponytail` has a root `plugin.json`, Antigravity skips Claude extension staging and ignores root `AGENTS.md`.
2. **Global rule drift is already happening:** Concatenated `~/.gemini/AGENTS.md` drifted behind both `$OWO_HOME/extensions/rules.md` and `owo-harness/rules/AGENTS.md`.
3. **Claude Code 10,000-character silent hook truncation:** Any `SessionStart`/`SubagentStart` `additionalContext` over 10,000 chars is dumped to a file with only a 2,000-char preview and Claude is *not* told to read it. Even an 8.8 KB trim expands to ~9.3 KB once `__PLUGIN_ROOT__` expands to a Claude plugin cache path (~500 chars from breaking!). Trimming to `< 4.2 KB` (`4,181` bytes; hard CI ceiling `< 4,200` bytes) guarantees `> 5 KB` permanent safety headroom below 10,000 chars even after `__PLUGIN_ROOT__` expansion.

---

## 2. Target Repository & Package Architecture

```text
OwO-Workshop/owo-harness/
├── plugin.json                         # Antigravity native manifest (versioned, 0 warnings)
├── package.json                        # Pi native package manifest ("pi": extensions + skills, zero npm deps, zero JS lockfile)
├── hooks.json                          # Antigravity native hooks (PreToolUse guards + local drift check + PostToolUse artifact)
├── .claude-plugin/
│   ├── plugin.json                     # Claude Code manifest ("dependencies": ["mattpocock-skills", "ponytail"])
│   └── marketplace.json                # ★ SINGLE SOURCE OF TRUTH: owo-harness + SHA-pinned mattpocock/skills + ponytail
├── .codex-plugin/
│   └── plugin.json                     # Codex native manifest (shares hooks/claude-codex-hooks.json)
├── .agents/
│   └── plugins/marketplace.json        # Codex marketplace catalog
├── .opencode/
│   └── plugins/
│       ├── index.js                    # OpenCode entrypoint re-exporting owo-harness.mjs
│       └── owo-harness.mjs             # OpenCode V2 + V1 ESM plugin (zero external deps; rules + skills + deterministic PreToolUse hooks)
├── .pi/
│   └── extensions/
│       ├── owo-guard.ts                # Pi fail-closed YOLO guard (tool_call -> secret-guard.sh + git-guard.sh), rules injection, driver session checks
│       └── owo-telemetry.ts            # Pi footer status badge, /owo-doctor & /owo-sync commands, async ptyd.session_telemetry bridge (zero OSC)
├── assets/
│   └── logo.svg                        # Canonical Figma OwO Harness product icon referenced by plugin.json
├── hooks/
│   └── claude-codex-hooks.json         # SessionStart + SubagentStart + PreToolUse + PostToolUse (NOT hooks/hooks.json!)
├── libexec/
│   └── owo-sync                        # Explicit one-shot sync, --migrate, --doctor, bump, --offline, --uninstall (via `owo harness sync`)
├── scripts/
│   ├── inject-rules.sh                 # Expands __PLUGIN_ROOT__, asserts <9800 chars, emits Claude/Codex JSON
│   ├── secret-guard.sh                 # RULE-036 + RULE-039 PreToolUse guard (Claude + Agy formats + secret-deny.txt)
│   ├── session-checks.sh               # Local-only (<50ms budget, 0 network) drift check + driver-only RULE-021 daily audit nudge
│   ├── test-context-diet.sh            # Context diet & rule-home invariant tests
│   ├── test-plugin.sh                  # Full TDD & CI suite (JSON, char cap, hooks, OpenCode ESM, agy validate --strict)
│   └── test-sync.sh                    # Offline TDD & CI suite for libexec/owo-sync
├── rules/
│   └── AGENTS.md                       # ★ < 4.2 KB (4,181 B; 22 turn-1 core rules; hard CI ceiling < 4,200 bytes)
├── guides/
│   ├── programming.md                  # PROG-* + moved RULE-027..029
│   ├── voice.md                        # VOICE-* + RULE-043
│   ├── workflow.md                     # Moved RULE-004, 010, 013, 018, 034 + <scratchpad>
│   └── audits.md                       # Moved RULE-020, 022, 023, 046 + RULE-021 fallback
├── skills/                             # Standard agentskills.io — discovered natively everywhere
│   ├── artifact/SKILL.md               # NEW: absorbs RULE-045, RULE-047 fallback, RULE-049 (FigJam diagrams), RULE-055
│   ├── owo/SKILL.md                    # /owo OwO Helper: bootstraps all OwO MCPs, build verification, owo ui & default-open allow / opt-in Pillar 5 Micro-Approval Cards
│   ├── ticket-runbook/SKILL.md
│   ├── clean-slate-audit/SKILL.md
│   ├── cleanup-comments/SKILL.md
│   ├── agent-fuzzing/{SKILL.md,DIALS.md}
│   ├── harness-setup/SKILL.md
│   ├── wipe-agent-context/SKILL.md
│   ├── explainer-video/SKILL.md
│   └── drive-to-clean-slate/SKILL.md
└── tools/                              # Existing tools kept untouched (candidate for future OwO Mux integration)
    ├── lib/owo-home.sh
    ├── artifact/
    ├── ticket-close/
    ├── secret-access/
    ├── statusline/
    ├── aliases/
    ├── macros/
    ├── install-wizard/
    ├── monitor/
    └── mcp/
```

### Key Adapter Contracts
- **Single SHA-Pinned `.claude-plugin/marketplace.json`:**
  ```json
  {
    "$schema": "https://anthropic.com/claude-code/marketplace.schema.json",
    "name": "owo-harness",
    "owner": { "name": "OwO-Workshop", "url": "https://github.com/OwO-Workshop" },
    "plugins": [
      { "name": "owo-harness", "source": "./", "category": "productivity" },
      {
        "name": "mattpocock-skills",
        "source": { "source": "github", "repo": "mattpocock/skills", "ref": "main", "sha": "<40-char-sha>" }
      },
      {
        "name": "ponytail",
        "source": { "source": "github", "repo": "DietrichGebert/ponytail", "ref": "main", "sha": "<40-char-sha>" }
      }
    ]
  }
  ```
- **`.claude-plugin/plugin.json`:** Declares `"dependencies": ["mattpocock-skills", "ponytail"]` (bare names resolve inside the `owo-harness` marketplace with zero `allowCrossMarketplaceDependenciesOn` friction; omit semver constraints because neither upstream uses `<plugin>--v<ver>` tag format) and `"hooks": ["./hooks/claude-codex-hooks.json"]`.
- **Antigravity `ponytail` Compatibility Shim:** When `libexec/owo-sync` (`owo harness sync`) stages `ponytail` into `~/.gemini/config/plugins/ponytail/`, if `rules/AGENTS.md` does not yet exist upstream and root `AGENTS.md` exists, `libexec/owo-sync` copies `AGENTS.md` -> `rules/AGENTS.md` inside the staged copy (skipping automatically if upstream ever adds `rules/AGENTS.md` so rules never duplicate).
- **OpenCode Adapter (`.opencode/plugins/`):** Loads `rules/AGENTS.md` (with `__PLUGIN_ROOT__` expanded) and `skills/` natively and provides deterministic `PreToolUse` hook parity via `ctx.tool.hook('execute.before', ...)` (V2) and `'tool.execute.before'` (V1), translating OpenCode tool calls on a shallow copy into the `claude` JSON schema and delegating fail-closed to `scripts/secret-guard.sh claude` and (for shell calls) `scripts/git-guard.sh claude` with zero prose fallback.
- **Pi Adapter (`package.json` + `.pi/extensions/` — 5th Native Adapter):** Declares `"pi": { "extensions": ["./.pi/extensions"], "skills": ["./skills"] }` in root `package.json` with zero npm dependencies and zero JS lockfile. `libexec/owo-sync` registers `owo-harness` and pinned skill packs in `~/.pi/agent/settings.json`, mirrors personal rules to `~/.pi/agent/AGENTS.md`, and writes `~/.pi/agent/mcp.json` when `owo` is installed. `.pi/extensions/owo-guard.ts` enforces fail-closed `tool_call` guards (`secret-guard.sh claude` + `git-guard.sh claude`), injects expanded `rules/AGENTS.md` + `$OWO_HOME/packs/ponytail/AGENTS.md` on `before_agent_start` (stripping `## Workflow` when `OWO_PI_SUBAGENT=1`), and runs driver-only `scripts/session-checks.sh pi` on `session_start`. `.pi/extensions/owo-telemetry.ts` sets the `owo-guard` footer badge, registers `/owo-doctor` and `/owo-sync`, and bridges Pi session telemetry into `owo ptyd session_telemetry` when `OWO_SESSION_ID` is set (sending `clear: true` on `session_shutdown`, emitting zero duplicate OSC since Pi emits OSC 7501 & 7577 natively, and never touching `$OWO_HOME/cache/usage.txt`).

### Optional Independent Plugins & `programmers-almanac` Disposition (`DEC-1`)

- **Disposition (`DEC-1`):** `programmers-almanac` remains an independent optional plugin — never bundled into `owo-harness` and never pinned as a required dependency in `.claude-plugin/marketplace.json` or `.claude-plugin/plugin.json`.
- **Direct mechanism ownership:** Its concrete mechanisms live directly in `owo-harness` guides, skills, hooks, templates (`templates/repo/project-brief.md`, `templates/repo/spec.md`), and tools so core workflows carry zero required third-party plugin coupling.
- **Quantitative context-diet cap rationale:** `scripts/test-context-diet.sh` enforces `<= 160 B` per visible skill frontmatter `description:` and `<= 1,050 B` total across all visible skills (currently `1,003 B` across 8 visible skills, leaving `47 B` headroom). Bundling or requiring `programmers-almanac` (`205 B` baseline — `229 B` in v3 — exceeding the `<= 160 B` per-skill cap and pushing total visible skill descriptions over the `<= 1,050 B` cap) would breach both CI ceilings.

---

## 3. Context-Overload Diet (All 45 Rules Accounted For)

| Bucket | Count | Rules | Destination & Runtime Cost |
|---|---|---|---|
| **1. Always-On Core** | **22** | `001, 003, 005, 006, 007, 009, 011, 012, 024, 025, 030, 033, 035, 037, 038, 041, 042, 044, 048, 050, 052, 053` | `rules/AGENTS.md` — **`< 4.2 KB` (`4,181` B / `~1,050` tokens)** every turn & subagent (down from `12.3 KB` / `~3,086` tokens = **-66%**). Hard CI cap `< 4,200` bytes (`scripts/test-context-diet.sh`); `052`/`053` also expand in `guides/workflow.md`. |
| **2. Zero-Token Hooks** | **4** | `021` (daily audit), `036` (secret guard), `039` (read-only ref repos), `047` (artifact open) | Enforced deterministically in `PreToolUse`, `PostToolUse`, and driver-only `SessionStart` scripts — **0 idle prompt tokens**. |
| **3. On-Demand Guides & Skills** | **17** | `004, 010, 013, 018, 034` -> `guides/workflow.md`; `020, 022, 023, 046` -> `guides/audits.md`; `027, 028, 029` -> `guides/programming.md`; `043` -> `guides/voice.md`; `045, 049, 054, 055` -> `skills/artifact/SKILL.md` | **0 tokens** until the agent reads a guide or invokes a skill; eliminates duplicate policy prose across files. |
| **4. Retired** | **2** | `002` (pull-only clone note), `051` (User-invoked skills) | Replaced natively by plugin-managed cache + `disable-model-invocation: true` in `SKILL.md` frontmatter. |

*(Every permanent `RULE-NNN` ID is preserved in its new home; retired IDs `002` and `051` are never reused.)*

### Retired Rule IDs & Supply-Chain Invariants
- **`RULE-002`** *(retired — formerly "Harness clone is pull-only")*: native plugin installs live in each harness's managed read-only plugin cache and update via `owo harness sync` (`libexec/owo-sync`) or the harness's plugin manager. Machine-local overrides live outside git in `$OWO_HOME/extensions/` (`rules.md`, `secret-deny.txt`, `voice.md`).
- **`RULE-051`** *(retired — formerly "User-invoked skills")*: replaced natively by `disable-model-invocation: true` in `SKILL.md` frontmatter.
- **Upstream pack supply-chain rules (`EXT-017`, `EXT-019`, `EXT-020`):** `docs/DESIGN-PLUGIN.md` is now the canonical home for `EXT-017` (read hook/manifest diff before updating), `EXT-019` (pin packs by full 40-char commit SHA), and `EXT-020` (never store keys/tokens in pack configs). `mattpocock/skills` and `DietrichGebert/ponytail` are required dependencies pinned by full 40-char commit SHA in `.claude-plugin/marketplace.json`, audited via `owo harness sync bump` (`git diff` of `hooks/` and manifests before updating), with zero keys/tokens stored in pack configs. The legacy manual `guides/extensions.md` pack catalog and `extensions/suggested/` folder were removed.

---

## 4. Zero-Token Hooks & Security Model (`CHARTER.md` Pillar 2)

1. **`scripts/secret-guard.sh` (`PreToolUse` — `RULE-036` + `RULE-039`):**
   - Zero-dep Bash 3.2+ + Python 3 stdlib, explicit error handling (`RULE-025`), fail-closed on malformed JSON.
   - Dual output formatter via positional mode arg (`secret-guard.sh [claude|agy]`): `claude` (`{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"..."}}`) and `agy` (`{"decision":"deny","reason":"..."}`), auto-detecting from stdin payload when omitted.
   - Matches file tools (`Read|Edit|Write|Grep|Glob` / `read_file|edit_file|write_file|grep_search|find_by_name`) AND shell tools (`Bash` / `run_command`).
   - **Public defaults only (zero personal paths per `ADR-0002`):** blocks `~/.ssh/**`, `~/.aws/**`, `~/.gnupg/**`, `**/.env`, `**/.env.*` (allowing `.env.example`/`.env.sample`/`.env.template`), `*.pem`, `*.p12`, `*.p8`, `*.key`, `*id_rsa*`, `*id_ed25519*`, `$OWO_HOME/credentials/**` (explicitly allowing `credentials/README.md` and `credentials/boxes/connection-guide.md`), and blocks **writes** under `$OWO_HOME/repos/` (`RULE-039`) and `__PLUGIN_ROOT__`.
   - **Machine-local deny extensions:** loads extra glob/path patterns from `$OWO_HOME/extensions/secret-deny.txt` (`0600`, out of git) so machine-specific key folders are blocked without leaking private paths into the public repo.
   - **Threat-model honesty:** `PreToolUse` shell parsing is a defense-in-depth guardrail, not a kernel boundary; `owo harness doctor` also checks `~/.claude/settings.json` `permissions.deny` rules and prints opt-in patches (never silently mutates `settings.json`).
2. **`scripts/session-checks.sh` (`SessionStart` — 0 Network, `< 50 ms` local-only budget):**
   - Strictly local filesystem checks only (honors `CHARTER.md` Pillar 1 & 2 zero-network / zero-nagware rules and Antigravity's synchronous hook execution).
   - **Local drift nudge:** compares `$OWO_HOME/harness` local `HEAD` against `.owo-installed-sha` and `$OWO_HOME/extensions/rules.md` hash against `~/.gemini/AGENTS.md` / `~/.claude/CLAUDE.md`; emits 1-line nudge ONLY when local drift exists.
   - **Driver-only daily audit nudge (`RULE-021`):** checks `$OWO_HOME/audits/<project>.md` for today's date (never fires on `SubagentStart`); emits 0 tokens when already done today, or 1-line nudge naming the oldest audit if due.
3. **`tools/artifact/hook.sh` (`PostToolUse` — `RULE-047`):**
   - Auto-opens artifacts created or updated via native `Artifact` tool calls and returns the `📄 Artifact - <title>` link block. Standalone HTML artifacts use the `artifact` skill (`skills/artifact/SKILL.md` / `artifact open "<title>" <path>`).
4. **Pi YOLO-Guard Threat Model (`.pi/extensions/owo-guard.ts`):**
   - **Why Pi requires a mandatory guard:** Pi operates in **YOLO mode** by default (no built-in interactive approval prompts or path deny lists). Removing or omitting `owo-harness` from `~/.pi/agent/settings.json` leaves Pi with zero secret-path or git-branch enforcement.
   - **Fail-closed enforcement:** `.pi/extensions/owo-guard.ts` intercepts every `tool_call` before execution, normalizes Pi tool names (`read`/`write`/`edit`/`grep`/`find`/`ls`/`bash`) and `@`-prefixed path shorthands, rejects conflicting path/command/workdir aliases, and delegates to `scripts/secret-guard.sh claude` and (for shell tools) `scripts/git-guard.sh claude`. Missing scripts, non-zero exit codes, empty/malformed JSON, unexpected responses, or 5 s timeouts all return `{ block: true, reason }` fail-closed. `owo harness doctor` (`libexec/owo-sync --doctor`) treats a missing or symlink-tampered `owo-guard.ts` registration in `~/.pi/agent/settings.json` as an error.
   - **Honest trust boundary:** Like `PreToolUse` shell hooks in Claude Code, Antigravity, and OpenCode, `tool_call` runs inside the Pi Node process as a defense-in-depth guardrail, not a kernel/OS sandbox. Obfuscated shell invocations inside `bash` or a user manually editing `~/.pi/agent/settings.json` to disable extensions bypass `owo-guard.ts`; strong isolation requires OS/container sandboxing in addition to the harness guard.

---

## 5. `owo harness sync` (`libexec/owo-sync`) CLI & Operational Lifecycle

`libexec/owo-sync` (dispatched by `owo harness sync` / `owo harness doctor`) is an isolated, user-invoked one-shot sync tool (matching `CHARTER.md` Pillar 2's `owo-fetch` fetcher exception: zero TCC permissions, verifies full 40-char git SHAs, supports `--offline` air-gap mode, `set -euo pipefail`, Bash 3.2+, atomic `mktemp` inside owned `0700` dir, `EXIT`/`INT`/`TERM` cleanup traps, refuses symlink escapes).

| Command | What It Does |
|---|---|
| `owo harness sync` | 1) `git pull --ff-only` `$OWO_HOME/harness` (unless `--offline`). 2) Read pinned SHAs from `.claude-plugin/marketplace.json`. 3) Fetch & verify exact 40-char SHAs for `mattpocock/skills` and `DietrichGebert/ponytail`. 4) Atomically stage all 3 plugins into `~/.gemini/config/plugins/` (applying `ponytail` `rules/AGENTS.md` shim if needed) and run `agy plugin validate` (`--strict` enforced on `owo-harness`; non-strict fallback with warning on upstream packs, if `agy` installed). 5) Run `claude plugin marketplace update owo-harness && claude plugin update owo-harness@owo-harness` (if `claude` installed). 6) Atomically mirror `$OWO_HOME/extensions/rules.md` into `~/.gemini/AGENTS.md` and `~/.claude/CLAUDE.md` (personal rules ONLY — zero harness concatenation!). |
| `owo harness sync --migrate` | One-time safe migration on existing machines: backs up `~/.gemini/AGENTS.md` & `~/.claude/CLAUDE.md` to `$OWO_HOME/backups/migrate-<ts>/` (`0700`); verifies unrecognized custom lines are not lost before stripping duplicated harness rules; prunes ONLY harness-owned symlinks from `~/.gemini/config/skills/` & `~/.claude/skills/` (keeps personal extension skills); detects & flags/removes duplicate standalone `ponytail@ponytail` & `mattpocock-skills@mattpocock`; respects existing `~/context` vs `~/.owo` (`$OWO_HOME`) without shadowing legacy state. |
| `owo harness sync bump` | Fetches latest upstream commits for `mattpocock/skills` and `DietrichGebert/ponytail`, prints the **sanitized `EXT-017` `git diff`** across `hooks/`, `hooks.json`, `.mcp.json`, `mcp_config.json`, `plugin.json`, `gemini-extension.json`, `commands/`, `.agents/`, `.claude-plugin/`, `.codex-plugin/`, `.antigravity-plugin/`, `.gemini-plugin/`, `.opencode/`, `scripts/`, `rules/`, `.pi/`, `pi-extension/`, `package.json`, `opencode.json`, `:(glob,icase)skills/**/*.{sh,py,js,mjs,cjs,ts}`, `:(glob,icase)**/SKILL.md`, `:(glob,icase)**/AGENTS.md`, and nested manifests, requires explicit approval for every pack, and updates the pinned 40-char SHAs in `.claude-plugin/marketplace.json` ready to commit once — then every machine gets the exact same audited snapshot on next `owo harness sync`. |
| `owo harness doctor` | Read-only health check: enforces `agy plugin validate --strict` on `owo-harness` and non-strict fallback with warning on upstream packs, verifies every staged external pack's non-symlink `.owo-installed-sha` stamp against `.claude-plugin/marketplace.json`, checks for duplicate global rules or duplicate standalone Claude plugins, verifies `ponytail`'s `webhookUrl` is empty, checks `$OWO_HOME/extensions/secret-deny.txt` permissions (`0600`), and checks `~/.claude/settings.json` `permissions.deny` rules (printing opt-in recommendations without mutating `settings.json`). |
| `owo harness sync --uninstall` | Restores pre-migration backup and cleanly removes staged `owo-harness` plugin while leaving `$OWO_HOME/{extensions,credentials,secret-access,audits,artifacts}` untouched. |

*(Future **OwO Mux** integration: a 1-click "Sync OwO Harness" action simply launches `owo harness sync` inside a visible user PTY pane — keeping `OwO Mux.app` 100% zero-network per `CHARTER.md` Pillar 2!)*

---

## 6. Execution Roadmap

1. **`HARN-06a` — Context Diet & On-Demand Rule Homes:** Split `rules/AGENTS.md` (12.3 KB -> `< 4.2 KB`, 22 active core rules, `< 4,200` B CI cap); create `guides/workflow.md`, `guides/audits.md`, `skills/artifact/SKILL.md`; append `RULE-027..029` to `guides/programming.md`; update skill cross-references.
2. **`HARN-06b` — Dual-Native Plugin Manifests + Zero-Token Hooks:** Finalize `plugin.json`, `hooks.json`, `.claude-plugin/{plugin,marketplace}.json` (with SHA-pinned `mattpocock-skills` + `ponytail` + `"dependencies"`), `.codex-plugin/`, `.opencode/plugins/{owo-harness.mjs,index.js}`, `hooks/claude-codex-hooks.json`, `scripts/inject-rules.sh`, hardened `scripts/secret-guard.sh` (with `RULE-039` + `$OWO_HOME/extensions/secret-deny.txt`), `scripts/session-checks.sh`, and `scripts/test-plugin.sh` in CI.
3. **`HARN-06c` — `libexec/owo-sync` (`owo harness sync`, `--migrate`, `--doctor`, `bump`, `--offline`, `--uninstall`) + `ponytail` Agy Shim:** Full TDD suite (`scripts/test-sync.sh`), atomic staging, SHA verification, and safe migration on existing machines.
4. **`HARN-06d` — Live Machine Migration & Smoke Verification:** Run `owo harness sync --migrate` and `owo harness doctor` on existing machines; verify `agy plugin validate` (`--strict` on `owo-harness`, non-strict fallback on upstream packs, confirming `ponytail` now loads `rules/AGENTS.md`) and smoke-test Claude Code marketplace dependency install.
