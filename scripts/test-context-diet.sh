#!/bin/bash
set -euo pipefail
# Verification tests for HARN-06a: Context Diet & On-Demand Rule Homes.
# Run from anywhere: bash scripts/test-context-diet.sh

script_dir="$(cd "$(dirname "$0")" && pwd)"
repo_root="${TEST_CONTEXT_DIET_ROOT:-$(cd "$script_dir/.." && pwd)}"
invariants_only=0
if [ "${1:-}" = "--invariants-only" ]; then
    invariants_only=1
fi

failure_count=0

check() {
    local description="$1"
    shift
    if "$@"; then
        echo "ok    $description"
    else
        echo "FAIL  $description"
        failure_count=$((failure_count + 1))
    fi
}

has_rule_header() {
    local file="$1"
    local rule_id="$2"
    [ -f "$file" ] && grep -qE "^\*\*${rule_id} - " "$file"
}

lacks_rule_header() {
    local file="$1"
    local rule_id="$2"
    [ -f "$file" ] && ! grep -qE "^\*\*${rule_id} - " "$file"
}

rule_section() {
    local file="$1"
    local rule_id="$2"
    [ -f "$file" ] || return 1
    awk -v pat="^\\*\\*${rule_id} - " '
        $0 ~ pat { flag=1; next }
        /^\*\*(RULE|PROG|VOICE|EXT)-|^## / { flag=0 }
        flag
    ' "$file"
}

agents_md="$repo_root/rules/AGENTS.md"
workflow_md="$repo_root/guides/workflow.md"
audits_md="$repo_root/guides/audits.md"
programming_md="$repo_root/guides/programming.md"
voice_md="$repo_root/guides/voice.md"
design_doc="$repo_root/docs/DESIGN-PLUGIN.md"
extensions_md="$repo_root/guides/extensions.md"
suggested_dir="$repo_root/extensions/suggested"
logo_svg="$repo_root/assets/logo.svg"
plugin_json="$repo_root/plugin.json"
install_md="$repo_root/INSTALL.md"
tools_readme="$repo_root/tools/README.md"
macros_readme="$repo_root/tools/macros/README.md"
artifact_readme="$repo_root/tools/artifact/README.md"
artifact_skill="$repo_root/skills/artifact/SKILL.md"
ticket_runbook="$repo_root/skills/ticket-runbook/SKILL.md"
clean_slate_audit="$repo_root/skills/clean-slate-audit/SKILL.md"
agent_fuzzing="$repo_root/skills/agent-fuzzing/SKILL.md"
harness_setup="$repo_root/skills/harness-setup/SKILL.md"

if [ "$invariants_only" -eq 0 ]; then
# 1. Context diet ceiling on rules/AGENTS.md (strictly < 4200 bytes)
check_agents_size() {
    [ -f "$agents_md" ] || return 1
    local byte_count
    byte_count="$(wc -c < "$agents_md" | tr -d '[:space:]')"
    if [ "$byte_count" -lt 4200 ]; then
        return 0
    else
        echo "      rules/AGENTS.md is ${byte_count} bytes (must be < 4200)" >&2
        return 1
    fi
}
check "rules/AGENTS.md is < 4200 bytes" check_agents_size

# 2. All 22 Bucket 1 core rule IDs present as rule headers in rules/AGENTS.md
bucket1_rules=(
    RULE-001 RULE-003 RULE-005 RULE-006 RULE-007
    RULE-009 RULE-011 RULE-012 RULE-024 RULE-025
    RULE-030 RULE-033 RULE-035 RULE-037 RULE-038
    RULE-041 RULE-042 RULE-044 RULE-048 RULE-050
    RULE-052 RULE-053
)
for rule_id in "${bucket1_rules[@]}"; do
    check "rules/AGENTS.md contains core rule $rule_id" has_rule_header "$agents_md" "$rule_id"
done

# 3. No hardcoded $OWO_HOME/harness/ paths in rules/AGENTS.md; uses __PLUGIN_ROOT__/ for packaged guides
check "rules/AGENTS.md has zero \$OWO_HOME/harness/ references" bash -c "! grep -qF '\$OWO_HOME/harness/' \"$agents_md\""
check "rules/AGENTS.md prefixes packaged skills/ paths with __PLUGIN_ROOT__/" bash -c '
    ! grep -oE "[^[:space:]\`()'\''\"]*skills/" "$1" | grep -qvF "__PLUGIN_ROOT__/skills/"
' _ "$agents_md"
for guide in programming.md voice.md workflow.md audits.md; do
    check "rules/AGENTS.md references __PLUGIN_ROOT__/guides/$guide" grep -qF "__PLUGIN_ROOT__/guides/$guide" "$agents_md"
done
check "rules/AGENTS.md keeps \$OWO_HOME/credentials/ pointer in RULE-037" grep -qF '$OWO_HOME/credentials/' "$agents_md"
check "rules/AGENTS.md drops zero-token hook recap (RULE-036/039/021 emitted just-in-time by hooks)" bash -c '
    ! grep -q "RULE-036" "$1" && ! grep -q "RULE-039" "$1" && ! grep -q "RULE-021" "$1"
' _ "$agents_md"
check "rules/AGENTS.md moves machine-local secret-access and repos pull lookup out of always-on prose" bash -c '
    ! grep -qF "\$OWO_HOME/secret-access/" "$1" && ! grep -qF "pull -q --ff-only" "$1"
' _ "$agents_md"
check "rules/AGENTS.md keeps RULE-025 judgment-focused without linter token list" bash -c '
    grep -q "PROG-068" "$1" && ! grep -q "unwrap()" "$1" && ! grep -q "expect()" "$1" && ! grep -q "bare \`except:\`" "$1"
' _ "$agents_md"
check "rules/AGENTS.md defaults substantive output to artifacts and auto-opens without being asked" bash -c '
    grep -q "RULE-045" "$1" && grep -qi "automatically open" "$1" && grep -qi "without being asked" "$1"
' _ "$agents_md"
check "rules/AGENTS.md highlights the 4 test tiers and agent entry points" bash -c '
    grep -q "4 test tiers" "$1" && grep -q "Unit" "$1" && grep -q "Integration" "$1" && grep -q "Sim" "$1" && grep -q "Agent fuzzing" "$1" && grep -q "agent entry points" "$1"
' _ "$agents_md"
check "RULE-030 keeps four tiers and requires control-plane testing only for systems using the pattern" \
    grep -qE 'RULE-030.*4 test tiers.*Tier 5.*PROG-104.*only.*control plane' "$agents_md"
check "PROG-104 applies to a non-OwO control plane and excludes a standalone CLI" bash -c '
    section=$(sed -n "/^\\*\\*PROG-104 /,/^### /p" "$1")
    grep -qF "5. Control Plane" <<< "$section" &&
    grep -qE "Tier 5 applies.*non-OwO" <<< "$section" &&
    grep -qE "standalone CLI.*tiers 1–4" <<< "$section" &&
    ! grep -qF "OwO v2 only" <<< "$section"
' _ "$programming_md"
check "PROG-104 defines the shared contract and preserves OwO runtime parity" bash -c '
    section=$(sed -n "/^\\*\\*PROG-104 /,/^### /p" "$1")
    for term in "spec/control-parity" "human" "CLI" "agent" "owo mcp" "owod" "results" "published state" "effects" "timed-out" "declared-only" "missing" "blocked" "verified" "discovery" "configuration" "bypass"; do
        grep -qF "$term" <<< "$section" || exit 1
    done
' _ "$programming_md"
check "step 6 gates control-plane projects on runtime evidence" bash -c '
    sed -n "/^### 6\\./,/^### 7\\./p" "$1" | grep -qE "Tier 5.*PROG-104.*only.*control plane.*Small.*ticket and PR.*unverified"
' _ "$ticket_runbook"
check "rules/AGENTS.md requires RULE-052 splitting large/multi-part prompts into subagents to protect driver context" bash -c '
    grep -qi "protect the driver.*context" "$1" &&
    grep -qiE "split.*(large|multi-part)" "$1" &&
    grep -qiE "(large|multi-part).*(prompt|ask).*subagent" "$1" &&
    grep -qi "main chat" "$1"
' _ "$agents_md"
check "rules/AGENTS.md requires RULE-053 planning tickets in parallel waves" bash -c '
    grep -qi "waves" "$1" && grep -qi "parallel" "$1"
' _ "$agents_md"
check "rules/AGENTS.md makes a clean slate (RULE-018) the standing goal" bash -c '
    grep -qiE "always work toward a clean slate.*RULE-018" "$1"
' _ "$agents_md"
check "rules/AGENTS.md drops obsolete guides/extensions.md reference" bash -c '! grep -q "guides/extensions.md" "$1"' _ "$agents_md"
check "rules/AGENTS.md keeps EXT- prefix and repo brief/authority check in RULE-001" bash -c '
    line="$(grep -E "^\*\*RULE-001 - " "$1")" &&
    grep -qF "\`EXT-\`" <<< "$line" &&
    grep -qi "brief" <<< "$line" &&
    grep -qi "authority" <<< "$line"
' _ "$agents_md"
check "rules/AGENTS.md keeps exactly 4 __PLUGIN_ROOT__ guide expansions (no redundant prefixes)" bash -c '
    count="$(grep -oF "__PLUGIN_ROOT__" "$1" | wc -l | tr -d "[:space:]")"
    [ "$count" -eq 4 ]
' _ "$agents_md"
check "rules/AGENTS.md pairs tests with a counterexample in RULE-030" bash -c '
    grep -E "^\*\*RULE-030 - " "$1" | grep -qi "counterexample"
' _ "$agents_md"
check "rules/AGENTS.md requires timed-out write reconciliation in RULE-037" bash -c '
    grep -E "^\*\*RULE-037 - " "$1" | grep -qi "timed-out write"
' _ "$agents_md"
check "rules/AGENTS.md requires plan triple, claim limits, and missing observation in RULE-042" bash -c '
    line="$(grep -E "^\*\*RULE-042 - " "$1")" &&
    grep -qi "starting state" <<< "$line" &&
    grep -qi "action" <<< "$line" &&
    grep -qi "expected effect" <<< "$line" &&
    grep -qi "limit" <<< "$line" &&
    grep -qi "missing" <<< "$line"
' _ "$agents_md"
check "rules/AGENTS.md graduates RULE-055 out of always-on core (sole owner: skills/artifact/SKILL.md)" bash -c '! grep -q "RULE-055" "$1"' _ "$agents_md"

# 4. Moved, hook-enforced, and retired rules are NOT active rule headers in rules/AGENTS.md
non_core_rules=(
    RULE-002 RULE-004 RULE-010 RULE-013 RULE-018
    RULE-020 RULE-021 RULE-022 RULE-023 RULE-027
    RULE-028 RULE-029 RULE-034 RULE-036 RULE-039
    RULE-043 RULE-045 RULE-046 RULE-047 RULE-049
    RULE-051 RULE-054 RULE-055
)
for rule_id in "${non_core_rules[@]}"; do
    check "rules/AGENTS.md does not define active rule header $rule_id" lacks_rule_header "$agents_md" "$rule_id"
done
check "rules/AGENTS.md does not reference retired RULE-002" bash -c "! grep -q 'RULE-002' \"$agents_md\""
check "rules/AGENTS.md does not reference retired RULE-051" bash -c "! grep -q 'RULE-051' \"$agents_md\""

# 5. Bucket 3 moved rule homes
# 5a. guides/workflow.md
for rule_id in RULE-004 RULE-010 RULE-013 RULE-018 RULE-034 RULE-052 RULE-053; do
    check "guides/workflow.md defines $rule_id" has_rule_header "$workflow_md" "$rule_id"
done
check "guides/workflow.md documents RULE-052 driver context protection" bash -c '
    [ -f "$1" ] && grep -qi "protect the driver.*context" "$1"
' _ "$workflow_md"
check "guides/workflow.md documents RULE-053 waves" bash -c '
    [ -f "$1" ] && grep -qi "wave 1" "$1" && grep -qi "depend" "$1"
' _ "$workflow_md"
check "guides/workflow.md makes clean slate the standing goal and points to drive-to-clean-slate" bash -c '
    grep -qi "standing goal" "$1" && grep -q "drive-to-clean-slate" "$1"
' _ "$workflow_md"
check "guides/workflow.md defines <scratchpad>" bash -c '[ -f "$1" ] && grep -qF "<scratchpad>" "$1"' _ "$workflow_md"
check "guides/workflow.md holds relocated \$OWO_HOME machine-local paths and repos pull command" bash -c '
    [ -f "$1" ] &&
    grep -qF "\$OWO_HOME/credentials/" "$1" &&
    grep -qF "\$OWO_HOME/secret-access/" "$1" &&
    grep -qF "tools/secret-access/README.md" "$1" &&
    grep -qF "\$OWO_HOME/repos/" "$1" &&
    grep -qF "pull -q --ff-only" "$1" &&
    grep -qF "\$OWO_HOME/extensions/" "$1"
' _ "$workflow_md"
check_workflow_rule_010_stage0() {
    local section stage0
    section="$(rule_section "$workflow_md" "RULE-010")"
    [ -n "$section" ] || return 1
    stage0="$(grep -i "stage-0" <<< "$section")"
    [ -n "$stage0" ] || return 1
    grep -qF "project-brief.md" <<< "$stage0" &&
    grep -qwi "ranked" <<< "$stage0" &&
    grep -qwi "principles" <<< "$stage0" &&
    grep -qwi "measurable" <<< "$stage0" &&
    grep -qwi "goals" <<< "$stage0" &&
    grep -qwi "guardrails" <<< "$stage0" &&
    grep -qiE "conflicts?.*owner decision" <<< "$stage0"
}
check "guides/workflow.md RULE-010 adds Stage-0 project-brief.md ranked principles and goals check" check_workflow_rule_010_stage0
check_workflow_rule_013_one_way_door() {
    local section gate
    section="$(rule_section "$workflow_md" "RULE-013")"
    [ -n "$section" ] || return 1
    gate="$(awk '
        tolower($0) ~ /one-way door gate|^### .*one-way door/ { flag=1 }
        flag {
            if (seen && (/^- \*\*/ || /^### /)) exit
            print
            seen=1
        }
    ' <<< "$section")"
    [ -n "$gate" ] || return 1
    grep -qF "VOICE-025" <<< "$gate" &&
    grep -qi "one-way door" <<< "$gate" &&
    grep -qi "free rein" <<< "$gate" &&
    grep -qwi "irreversible" <<< "$gate" &&
    grep -qwiE "contracts?" <<< "$gate" &&
    grep -qwi "schema" <<< "$gate" &&
    grep -qi "trust boundar" <<< "$gate" &&
    grep -qwi "data-loss" <<< "$gate" &&
    grep -qi "human approval" <<< "$gate" &&
    grep -qwi "audit" <<< "$gate" &&
    grep -qiE "two-way.*autonom.*free rein" <<< "$gate"
}
check "guides/workflow.md RULE-013 adds scoped VOICE-025 One-way door human gate under Free rein" check_workflow_rule_013_one_way_door
check_workflow_rule_034_cwd_safe() {
    local section
    section="$(rule_section "$workflow_md" "RULE-034")"
    [ -n "$section" ] || return 1
    grep -qF "git -C" <<< "$section" &&
    grep -qwi "subshells" <<< "$section" &&
    grep -qiE 'never bare (`cd`|cd) into a worktree' <<< "$section"
}
check "guides/workflow.md RULE-034 requires CWD-safe git -C or subshells and bans bare cd into a worktree" check_workflow_rule_034_cwd_safe

# 5b. guides/audits.md
for rule_id in RULE-020 RULE-022 RULE-023 RULE-046; do
    check "guides/audits.md defines $rule_id" has_rule_header "$audits_md" "$rule_id"
done
check "guides/audits.md notes RULE-021 is enforced by driver-only SessionStart hook" bash -c '
    [ -f "$1" ] && grep -q "RULE-021" "$1" && grep -qi "SessionStart" "$1" && grep -qi "driver" "$1"
' _ "$audits_md"
check "guides/audits.md documents disable-model-invocation fallback for improve-codebase-architecture" bash -c '
    [ -f "$1" ] && grep -q "disable-model-invocation: true" "$1" && grep -q "improve-codebase-architecture" "$1" && grep -q "SKILL.md" "$1"
' _ "$audits_md"

# 5c. guides/programming.md
for rule_id in RULE-027 RULE-028 RULE-029; do
    check "guides/programming.md defines $rule_id" has_rule_header "$programming_md" "$rule_id"
done
check "guides/programming.md defines PROG-105, PROG-106, and PROG-107" bash -c '
    has_rule_header() { [ -f "$1" ] && grep -qE "^\\*\\*${2} - " "$1"; }
    has_rule_header "$1" PROG-105 && has_rule_header "$1" PROG-106 && has_rule_header "$1" PROG-107
' _ "$programming_md"
check "guides/programming.md stays <= 28672 bytes" bash -c '
    [ -f "$1" ] && [ "$(wc -c < "$1" | tr -d "[:space:]")" -le 28672 ]
' _ "$programming_md"
check "guides/programming.md names two-change sketch and reason-to-change ownership" bash -c '
    grep -q "two-change" "$1" && grep -q "reason" "$1"
' _ "$programming_md"
check "guides/programming.md drops duplicate ### Design & Figma MCP section" bash -c '
    ! grep -q "^### Design & Figma MCP$" "$1"
' _ "$programming_md"
check_programming_prog_103() {
    local section
    section="$(rule_section "$programming_md" "PROG-103")"
    [ -n "$section" ] || return 1
    grep -qwi "vacuous" <<< "$section" &&
    grep -qiE "nonzero[[:space:]]+reachability[[:space:]]+witness" <<< "$section" &&
    grep -qiE "planted-fault[^.]*fail" <<< "$section" &&
    grep -qiE "standalone[[:space:]]+model[^.]*implementation" <<< "$section" &&
    grep -qE '(^|[^A-Za-z0-9_])CI([^A-Za-z0-9_]|$)' <<< "$section" &&
    grep -qiE "stateful[- ]PBT" <<< "$section" &&
    grep -qwiE "trace(-replay)?" <<< "$section" &&
    grep -qwi "drift" <<< "$section"
}
check "guides/programming.md PROG-103 requires nonzero reachability witnesses, planted-fault check, and CI drift binding" check_programming_prog_103

# 5d. guides/voice.md
check "guides/voice.md defines RULE-043" has_rule_header "$voice_md" "RULE-043"
check "guides/voice.md cites rules/AGENTS.md (RULE-001)" bash -c '
    grep -q "rules/AGENTS.md.*RULE-001" "$1" && ! grep -q "see Rule IDs in" "$1"
' _ "$voice_md"
check "guides/voice.md cross-references RULE-054 in VOICE-027 Layer 2" bash -c '
    grep -q "Layer 2 (Artifact).*RULE-054" "$1"
' _ "$voice_md"
check "guides/voice.md cross-references RULE-055 in VOICE-027 Layer 2" bash -c '
    grep -q "Layer 2 (Artifact).*RULE-055" "$1"
' _ "$voice_md"
check "guides/voice.md drops at least 1500 bytes from 10496 and stays <= 9216" bash -c '
    [ -f "$1" ] || exit 1
    bytes="$(wc -c < "$1" | tr -d "[:space:]")"
    [ "$bytes" -le 8996 ] && [ "$bytes" -le 9216 ]
' _ "$voice_md"
check "guides/voice.md VOICE-026 requires a disproof condition" bash -c '
    section=$(awk "/^\\*\\*VOICE-026 - /{flag=1; next} /^\\*\\*VOICE-|^## /{flag=0} flag" "$1")
    grep -qiE "disproof|refute" <<< "$section"
' _ "$voice_md"
check "guides/voice.md drops the Kalshi anecdote" bash -c '
    ! grep -q "Kalshi" "$1"
' _ "$voice_md"

# 5e. skills/artifact/SKILL.md
artifact_frontmatter() {
    [ -f "$artifact_skill" ] || return 1
    awk 'NR==1{if($0!="---") exit 1; next} /^---$/{found=1; exit} {print} END{if(!found) exit 1}' "$artifact_skill"
}
check_artifact_frontmatter() {
    local frontmatter
    frontmatter="$(artifact_frontmatter)" || return 1
    printf '%s\n' "$frontmatter" | grep -qE '^name:[[:space:]]*artifact[[:space:]]*$' || return 1
    printf '%s\n' "$frontmatter" | grep -qE '^description:[[:space:]]*.+' || return 1
}
check "skills/artifact/SKILL.md has valid agentskills.io YAML frontmatter" check_artifact_frontmatter
for rule_id in RULE-045 RULE-047 RULE-049 RULE-054 RULE-055; do
    check "skills/artifact/SKILL.md defines $rule_id" has_rule_header "$artifact_skill" "$rule_id"
done
check "skills/artifact/SKILL.md mandates artifact-by-default and auto-open without being asked" bash -c '
    grep -qi "by default" "$1" && grep -qi "without waiting to be asked\|without being asked" "$1"
' _ "$artifact_skill"
check "skills/artifact/SKILL.md requires show, don't tell with pictures, FigJam-like diagrams, and tables over paragraphs" bash -c '
    grep -qi "show, don'\''t tell" "$1" &&
    grep -qi "pictures" "$1" &&
    grep -qi "FigJam" "$1" &&
    grep -qi "tables over paragraphs" "$1"
' _ "$artifact_skill"
check_artifact_figma_description() {
    artifact_frontmatter | grep -qE '^description:.*Figma MCP'
}
check "skills/artifact/SKILL.md surfaces Figma MCP in frontmatter description" check_artifact_figma_description
check_artifact_rule_055() {
    local section token
    section="$(rule_section "$artifact_skill" "RULE-055")"
    [ -n "$section" ] || return 1
    for token in "Figma MCP" "whoami" "use_figma" "generate_diagram" "get_design_context" "offline" "PROG-025"; do
        grep -qF "$token" <<< "$section" || return 1
    done
}
check "skills/artifact/SKILL.md defines RULE-055 with Figma MCP tools, whoami, and offline fallback" check_artifact_rule_055
check_artifact_rule_055_crossrefs() {
    local r49 r54
    r49="$(rule_section "$artifact_skill" "RULE-049")"
    r54="$(rule_section "$artifact_skill" "RULE-054")"
    grep -q "RULE-055" <<< "$r49" && grep -q "RULE-055" <<< "$r54"
}
check "skills/artifact/SKILL.md cross-references RULE-055 from RULE-049 and RULE-054" check_artifact_rule_055_crossrefs

# 6. Obsolete extensions bloat removed; retired IDs & logo verified
check "guides/extensions.md is removed (replaced by marketplace.json + owo-sync)" [ ! -e "$extensions_md" ]
check "extensions/suggested/ is removed" [ ! -e "$suggested_dir" ]
check "docs/DESIGN-PLUGIN.md documents RULE-002 as retired" bash -c '
    grep -q "RULE-002" "$1" && grep -qi "retired" "$1"
' _ "$design_doc"
check "docs/DESIGN-PLUGIN.md documents RULE-051 as retired in favor of disable-model-invocation" bash -c '
    grep -q "RULE-051" "$1" && grep -q "disable-model-invocation: true" "$1"
' _ "$design_doc"
check "assets/logo.svg exists and plugin.json declares it" bash -c '
    [ -f "$1" ] && grep -q "\"logo\": \"assets/logo.svg\"" "$2"
' _ "$logo_svg" "$plugin_json"
check "assets/logo.svg matches canonical .owo-spec Figma product icon" bash -c '
    cmp -s "$1" "$2"
' _ "$logo_svg" "$repo_root/.owo-spec/assets/product-icons/svg/owo-harness.svg"

# 7. Skill cross-references updated to new guide homes
check "skills/ticket-runbook/SKILL.md points RULE-013 and <scratchpad> to guides/workflow.md" bash -c '
    grep -q "guides/workflow.md" "$1" &&
    ! grep -qE "RULE-013 in .*AGENTS\.md" "$1" &&
    ! grep -qE "<scratchpad>: see .*AGENTS\.md" "$1"
' _ "$ticket_runbook"
check "skills/clean-slate-audit/SKILL.md points RULE-018 to guides/workflow.md and audit rules to guides/audits.md" bash -c '
    grep -q "guides/workflow.md" "$1" &&
    grep -q "guides/audits.md" "$1" &&
    ! grep -qE "RULE-018 .*AGENTS\.md" "$1"
' _ "$clean_slate_audit"
check "skills/agent-fuzzing/SKILL.md points audit rules to guides/audits.md" bash -c '
    grep -q "guides/audits.md" "$1" &&
    ! grep -qE "RULE-046 in .*AGENTS\.md" "$1" &&
    ! grep -qE "Audits in .*AGENTS\.md" "$1"
' _ "$agent_fuzzing"
check "skills/harness-setup/SKILL.md drops retired RULE-002 and RULE-051 references" bash -c '
    grep -q "owo harness sync" "$1" && grep -q "owo_harness_sync" "$1" &&
    ! grep -q "RULE-002" "$1" && ! grep -q "RULE-051" "$1"
' _ "$harness_setup"

# 8. Docs and companion READMEs stay aligned with plugin architecture and retired rule IDs
check "INSTALL.md drops retired RULE-051, deleted extensions.md refs, and stale harness claim" bash -c '
    ! grep -q "RULE-051" "$1" &&
    ! grep -q "extensions\.md" "$1" &&
    ! grep -q "only file in the repo that names a harness" "$1"
' _ "$install_md"
check "tools/README.md drops retired RULE-002 reference" bash -c '! grep -q "RULE-002" "$1"' _ "$tools_readme"
check "tools/macros/README.md drops retired RULE-002 and RULE-051 references" bash -c '
    ! grep -q "RULE-002" "$1" && ! grep -q "RULE-051" "$1"
' _ "$macros_readme"
check "tools/artifact/README.md points RULE-045 to skills/artifact/SKILL.md" bash -c '
    grep -q "skills/artifact/SKILL.md" "$1" && ! grep -q "RULE-045 in .*AGENTS\.md" "$1"
' _ "$artifact_readme"
check "docs/DESIGN-PLUGIN.md removes deleted guides/extensions.md from tree and fixes secret-guard.sh args" bash -c '
    ! grep -q "└── extensions.md" "$1" && ! grep -q -- "--format claude" "$1"
' _ "$design_doc"

# 9. Visible skill frontmatter description: byte ceiling (writing-for-agents)
check_skill_descriptions() {
    python3 - "$repo_root" <<'PY'
import glob
import os
import sys

root = sys.argv[1]
MAX_TOTAL_BYTES = 1050
MAX_PER_SKILL_BYTES = 160

skill_files = sorted(glob.glob(os.path.join(root, "skills", "*", "SKILL.md")))
if not skill_files:
    sys.stderr.write("      no skills/*/SKILL.md files found\n")
    sys.exit(1)

total_bytes = 0
visible_count = 0
errors = []

for path in skill_files:
    rel = os.path.relpath(path, root)
    with open(path, "r", encoding="utf-8") as fh:
        lines = fh.readlines()
    if not lines or lines[0].strip() != "---":
        errors.append(f"{rel}: missing YAML frontmatter")
        continue
    fm = []
    closed = False
    for line in lines[1:]:
        if line.strip() == "---":
            closed = True
            break
        fm.append(line.rstrip("\n"))
    if not closed:
        errors.append(f"{rel}: unterminated YAML frontmatter")
        continue
    hidden = any(
        line.startswith("disable-model-invocation:") and line.split(":", 1)[1].strip().lower() == "true"
        for line in fm
    )
    if hidden:
        continue
    visible_count += 1
    desc_lines = [line for line in fm if line.startswith("description:")]
    if len(desc_lines) != 1:
        errors.append(f"{rel}: expected 1 description: line, found {len(desc_lines)}")
        continue
    raw_val = desc_lines[0].split(":", 1)[1].strip()
    if not raw_val or raw_val in ("|", ">", "|-", ">-", "|+", ">+"):
        errors.append(f"{rel}: description: must be a non-empty single-line scalar (got {raw_val!r})")
        continue
    val = raw_val[1:-1] if len(raw_val) >= 2 and raw_val[0] == raw_val[-1] and raw_val[0] in ("'", '"') else raw_val
    if not val.strip():
        errors.append(f"{rel}: empty description:")
        continue
    val_bytes = len(val.encode("utf-8"))
    total_bytes += val_bytes
    if val_bytes > MAX_PER_SKILL_BYTES:
        errors.append(f"{rel}: description is {val_bytes} B (ceiling: {MAX_PER_SKILL_BYTES} B)")

if visible_count == 0:
    errors.append("no visible skills found")
if total_bytes > MAX_TOTAL_BYTES:
    errors.append(f"total visible skill description bytes is {total_bytes} B (ceiling: {MAX_TOTAL_BYTES} B)")

if errors:
    for err in errors:
        sys.stderr.write(f"      {err}\n")
    sys.exit(1)
PY
}
check "visible skills/*/SKILL.md descriptions stay <= 1050 B total and <= 160 B each" check_skill_descriptions

# 10. scripts/inject-rules.sh differentiates SessionStart (driver) vs SubagentStart (leaner)
check_inject_rules_split() {
    python3 - "$repo_root" <<'PY'
import json
import os
import subprocess
import sys
import tempfile

root = sys.argv[1]
script = os.path.join(root, "scripts", "inject-rules.sh")

def run_inject(event_name, plugin_root=root):
    env = dict(os.environ, CLAUDE_PLUGIN_ROOT=plugin_root)
    proc = subprocess.run(
        ["bash", script, event_name],
        capture_output=True,
        text=True,
        env=env,
        check=True,
    )
    data = json.loads(proc.stdout)
    out = data["hookSpecificOutput"]
    assert out["hookEventName"] == event_name, out
    return out["additionalContext"]

session_ctx = run_inject("SessionStart")
subagent_ctx = run_inject("SubagentStart")

assert "__PLUGIN_ROOT__" not in session_ctx, "SessionStart left __PLUGIN_ROOT__ unexpanded"
assert "__PLUGIN_ROOT__" not in subagent_ctx, "SubagentStart left __PLUGIN_ROOT__ unexpanded"

# SessionStart (driver) keeps ## Workflow orchestration
for token in ("## Workflow", "**RULE-003 - ", "**RULE-009 - ", "**RULE-052 - ", "**RULE-053 - "):
    assert token in session_ctx, f"SessionStart missing {token}"

# SubagentStart skips driver-only ## Workflow orchestration
for token in ("## Workflow", "**RULE-003 - ", "**RULE-009 - ", "**RULE-052 - ", "**RULE-053 - "):
    assert token not in subagent_ctx, f"SubagentStart must omit driver-only {token}"

# SubagentStart retains non-driver sections (including Judgment RULE-011/012) and neither hook includes graduated RULE-055 or CLAUDE.md
for token in ("## Paths & On-Demand Guides", "## Judgment", "**RULE-011 - ", "**RULE-012 - ", "## Code", "**RULE-025 - ", "**RULE-030 - ", "## Git", "**RULE-033 - ", "**RULE-035 - ", "## Outside systems", "## Reporting & cleanup"):
    assert token in subagent_ctx, f"SubagentStart missing {token}"
assert "**RULE-055 - " not in session_ctx, "SessionStart must omit graduated RULE-055"
assert "**RULE-055 - " not in subagent_ctx, "SubagentStart must omit graduated RULE-055"
assert "Project brief" not in session_ctx, "SessionStart must not inject repo-local CLAUDE.md"
assert "Project brief" not in subagent_ctx, "SubagentStart must not inject repo-local CLAUDE.md"

saved = len(session_ctx.encode("utf-8")) - len(subagent_ctx.encode("utf-8"))
assert saved >= 800, f"SubagentStart saved only {saved} B (expected >= 800 B)"

# Fixture without ## Workflow passes cleanly through SubagentStart
with tempfile.TemporaryDirectory() as td:
    os.makedirs(os.path.join(td, "rules"))
    with open(os.path.join(td, "rules", "AGENTS.md"), "w", encoding="utf-8") as fh:
        fh.write("# Fixture\nPath: __PLUGIN_ROOT__/guides/voice.md\n")
    fixture_ctx = run_inject("SubagentStart", plugin_root=td)
    assert f"{td}/guides/voice.md" in fixture_ctx, fixture_ctx
PY
}
check "inject-rules.sh omits driver-only ## Workflow on SubagentStart and keeps full payload on SessionStart" check_inject_rules_split

# 11. scripts/inject-rules.sh Codex precedence and fail-closed hardening
check_inject_rules_hardening() {
    python3 - "$repo_root" <<'PY'
import json
import os
import subprocess
import sys
import tempfile

root = sys.argv[1]
script = os.path.join(root, "scripts", "inject-rules.sh")

def run_raw(event_name, extra_env):
    env = {k: v for k, v in os.environ.items() if k not in ("CLAUDE_PLUGIN_ROOT", "CODEX_PLUGIN_ROOT", "PLUGIN_ROOT")}
    env.update(extra_env)
    return subprocess.run(["bash", script, event_name], capture_output=True, text=True, env=env, timeout=2)

with tempfile.TemporaryDirectory() as td:
    codex_root = os.path.join(td, "codex-root")
    other_root = os.path.join(td, "other-root")
    claude_root = os.path.join(td, "claude-root")
    for base, tag in ((codex_root, "CODEX_OK"), (other_root, "OTHER_WRONG"), (claude_root, "CLAUDE_OK")):
        os.makedirs(os.path.join(base, "rules"))
        with open(os.path.join(base, "rules", "AGENTS.md"), "w", encoding="utf-8") as fh:
            fh.write(f"# {tag}\nPath: __PLUGIN_ROOT__/guides/voice.md\n")

    # CODEX_PLUGIN_ROOT beats inherited PLUGIN_ROOT
    res = run_raw("SessionStart", {"CODEX_PLUGIN_ROOT": codex_root, "PLUGIN_ROOT": other_root})
    assert res.returncode == 0, f"CODEX_PLUGIN_ROOT failed: {res.stderr}"
    ctx = json.loads(res.stdout)["hookSpecificOutput"]["additionalContext"]
    assert "CODEX_OK" in ctx and f"{codex_root}/guides/voice.md" in ctx, ctx
    assert "OTHER_WRONG" not in ctx, ctx

    # CLAUDE_PLUGIN_ROOT beats CODEX_PLUGIN_ROOT
    res = run_raw("SessionStart", {"CLAUDE_PLUGIN_ROOT": claude_root, "CODEX_PLUGIN_ROOT": codex_root, "PLUGIN_ROOT": other_root})
    assert res.returncode == 0, f"CLAUDE_PLUGIN_ROOT failed: {res.stderr}"
    ctx = json.loads(res.stdout)["hookSpecificOutput"]["additionalContext"]
    assert "CLAUDE_OK" in ctx and f"{claude_root}/guides/voice.md" in ctx, ctx

    # Symlinked plugin_root (e.g. Homebrew opt or $OWO_HOME/harness symlink) still succeeds
    sym_plugin_root = os.path.join(td, "sym-plugin-root")
    os.symlink(codex_root, sym_plugin_root)
    res = run_raw("SessionStart", {"CLAUDE_PLUGIN_ROOT": sym_plugin_root})
    assert res.returncode == 0, f"symlinked plugin_root must succeed: {res.stderr}"
    ctx = json.loads(res.stdout)["hookSpecificOutput"]["additionalContext"]
    assert "CODEX_OK" in ctx and f"{sym_plugin_root}/guides/voice.md" in ctx, ctx

    # Symlinked rules/AGENTS.md fails closed
    sym_file_root = os.path.join(td, "sym-file-root")
    os.makedirs(os.path.join(sym_file_root, "rules"))
    os.symlink(os.path.join(codex_root, "rules", "AGENTS.md"), os.path.join(sym_file_root, "rules", "AGENTS.md"))
    res = run_raw("SessionStart", {"CLAUDE_PLUGIN_ROOT": sym_file_root})
    assert res.returncode != 0, "symlinked rules/AGENTS.md must fail closed"
    assert res.stdout == "", f"expected empty stdout on symlink refusal, got {res.stdout!r}"
    assert "symlink" in res.stderr.lower(), f"expected symlink diagnostic, got {res.stderr!r}"

    # Symlinked rules/ directory fails closed
    sym_dir_root = os.path.join(td, "sym-dir-root")
    os.makedirs(sym_dir_root)
    os.symlink(os.path.join(codex_root, "rules"), os.path.join(sym_dir_root, "rules"))
    res = run_raw("SessionStart", {"CLAUDE_PLUGIN_ROOT": sym_dir_root})
    assert res.returncode != 0, "symlinked rules/ dir must fail closed"
    assert res.stdout == "", f"expected empty stdout on symlink dir refusal, got {res.stdout!r}"
    assert "symlink" in res.stderr.lower(), f"expected symlink diagnostic, got {res.stderr!r}"

    # Non-regular FIFO rules/AGENTS.md fails closed immediately without hanging
    fifo_root = os.path.join(td, "fifo-root")
    os.makedirs(os.path.join(fifo_root, "rules"))
    os.mkfifo(os.path.join(fifo_root, "rules", "AGENTS.md"))
    res = run_raw("SessionStart", {"CLAUDE_PLUGIN_ROOT": fifo_root})
    assert res.returncode != 0, "FIFO rules/AGENTS.md must fail closed"
    assert res.stdout == "", f"expected empty stdout on FIFO refusal, got {res.stdout!r}"
    assert "non-regular" in res.stderr.lower(), f"expected non-regular diagnostic, got {res.stderr!r}"

    # Empty / whitespace-only rules/AGENTS.md fails closed
    empty_root = os.path.join(td, "empty-root")
    os.makedirs(os.path.join(empty_root, "rules"))
    with open(os.path.join(empty_root, "rules", "AGENTS.md"), "w", encoding="utf-8") as fh:
        fh.write("   \n\n")
    res = run_raw("SessionStart", {"CLAUDE_PLUGIN_ROOT": empty_root})
    assert res.returncode != 0, "empty rules/AGENTS.md must fail closed"
    assert res.stdout == "", f"expected empty stdout on empty rules refusal, got {res.stdout!r}"
    assert "empty" in res.stderr.lower(), f"expected empty diagnostic, got {res.stderr!r}"

    # SubagentStart emptying a workflow-only rules file fails closed
    wf_only_root = os.path.join(td, "wf-only-root")
    os.makedirs(os.path.join(wf_only_root, "rules"))
    with open(os.path.join(wf_only_root, "rules", "AGENTS.md"), "w", encoding="utf-8") as fh:
        fh.write("## Workflow\nDriver only.\n")
    res_sub = run_raw("SubagentStart", {"CLAUDE_PLUGIN_ROOT": wf_only_root})
    assert res_sub.returncode != 0, "empty SubagentStart output must fail closed"
    assert res_sub.stdout == "", f"expected empty stdout, got {res_sub.stdout!r}"
    assert "empty" in res_sub.stderr.lower(), f"expected empty diagnostic, got {res_sub.stderr!r}"

    # Residual __PLUGIN_ROOT__ placeholder in expanded output fails closed
    poison_root = os.path.join(td, "bad__PLUGIN_ROOT__dir")
    os.makedirs(os.path.join(poison_root, "rules"))
    with open(os.path.join(poison_root, "rules", "AGENTS.md"), "w", encoding="utf-8") as fh:
        fh.write("# Rules\nPath: __PLUGIN_ROOT__/guides/voice.md\n")
    res = run_raw("SessionStart", {"CLAUDE_PLUGIN_ROOT": poison_root})
    assert res.returncode != 0, "unexpanded __PLUGIN_ROOT__ must fail closed"
    assert res.stdout == "", f"expected empty stdout on placeholder refusal, got {res.stdout!r}"
    assert "__PLUGIN_ROOT__" in res.stderr, f"expected placeholder diagnostic, got {res.stderr!r}"
PY
}
check "inject-rules.sh enforces CODEX_PLUGIN_ROOT precedence and fails closed on symlinks, empty output, and unexpanded placeholders" check_inject_rules_hardening

# 12. Repo-local CLAUDE.md structure (excluded from shipped hooks)
check "CLAUDE.md defines Project brief, authority boundary, critical-path files, and rule change gate" bash -c '
    f="$1"
    crit="$(grep -E "^- Shared code and critical path:" "$f")" || exit 1
    grep -q "^## Project brief$" "$f" &&
    grep -q "^## Rule & harness change gate$" "$f" &&
    grep -q "EXT-017" "$f" &&
    grep -q "rules/AGENTS.md" <<< "$crit" &&
    grep -q "tools/lib/owo-mux.sh" <<< "$crit" &&
    grep -q "scripts/secret-guard.sh" <<< "$crit" &&
    grep -q "scripts/git-guard.sh" <<< "$crit" &&
    grep -q "scripts/inject-rules.sh" <<< "$crit" &&
    grep -q "\.pi/extensions/owo-guard\.ts" <<< "$crit" &&
    grep -q "\.opencode/plugins/owo-harness\.mjs" <<< "$crit" &&
    grep -q "tools/mcp/src/security\.rs" <<< "$crit"
' _ "$repo_root/CLAUDE.md"
fi

# 13. Wave 3 graduated invariants: link closure, RULE ownership, byte ceilings, templates
check_wave3_invariants() {
    python3 - "$repo_root" "$script_dir" <<'PY'
import glob
import json
import os
import re
import subprocess
import sys
import tempfile

root = os.path.realpath(sys.argv[1])
script_dir = sys.argv[2]
errors = []

def tracked_files():
    try:
        out = subprocess.check_output(["git", "-C", root, "ls-files"], text=True)
        files = set(out.splitlines())
        if files:
            return files
    except (subprocess.CalledProcessError, FileNotFoundError):
        pass
    found = set()
    for dirpath, _, filenames in os.walk(root):
        for name in filenames:
            rel = os.path.relpath(os.path.join(dirpath, name), root)
            found.add(rel.replace(os.sep, "/"))
    return found

tracked = tracked_files()

def exists_tracked(rel):
    rel = rel.replace(os.sep, "/")
    while rel.startswith("./"):
        rel = rel[2:]
    if rel in tracked:
        return True
    prefix = rel.rstrip("/") + "/"
    return any(path.startswith(prefix) for path in tracked)

def scan_markdown():
    files = []
    for pattern in ("rules/**/*.md", "guides/**/*.md", "skills/**/*.md", "README.md", "INSTALL.md"):
        files.extend(glob.glob(os.path.join(root, pattern), recursive=True))
    return sorted(set(files))

link_re = re.compile(r"\[[^\]]*\]\(([^)]+)\)")
plugin_re = re.compile(r"__PLUGIN_ROOT__/([A-Za-z0-9._/-]+)")
skip_link = ("http://", "https://", "mailto:", "#")

for path in scan_markdown():
    rel = os.path.relpath(path, root).replace(os.sep, "/")
    text = open(path, encoding="utf-8").read()
    base = os.path.dirname(rel)
    for match in link_re.finditer(text):
        target = match.group(1).strip()
        if target.startswith(skip_link) or target.startswith("<") or "://" in target:
            continue
        target = target.split("#", 1)[0].split("?", 1)[0]
        if not target or "<" in target or ">" in target:
            continue
        resolved = os.path.normpath(os.path.join(base, target)).replace(os.sep, "/")
        if resolved.startswith("../"):
            errors.append(f"{rel}: link {target!r} escapes the repo")
            continue
        if not exists_tracked(resolved):
            errors.append(f"{rel}: broken relative link {target!r} -> {resolved}")
    for match in plugin_re.finditer(text):
        token = match.group(1).rstrip(".,);:`")
        if "<" in token:
            continue
        if not exists_tracked(token):
            errors.append(f"{rel}: broken __PLUGIN_ROOT__/{token}")

# Reverse orphan closure for sibling skill markdown.
skills_dir = os.path.join(root, "skills")
if os.path.isdir(skills_dir):
    for skill_name in sorted(os.listdir(skills_dir)):
        skill_root = os.path.join(skills_dir, skill_name)
        skill_md = os.path.join(skill_root, "SKILL.md")
        if not os.path.isfile(skill_md):
            continue
        skill_text = open(skill_md, encoding="utf-8").read()
        for dirpath, _, filenames in os.walk(skill_root):
            for name in filenames:
                if not name.endswith(".md") or name == "SKILL.md":
                    continue
                sibling = os.path.relpath(os.path.join(dirpath, name), skill_root).replace(os.sep, "/")
                if sibling not in skill_text and name not in skill_text:
                    errors.append(f"skills/{skill_name}/SKILL.md: sibling {sibling} is unlinked")

# Conservative backtick closure: repo-prefixed paths and sibling skill files.
backtick_re = re.compile(r"`([^`]+)`")
repo_prefixes = ("guides/", "templates/", "skills/", "tools/", "scripts/", "rules/", "libexec/")
guide_files = [
    os.path.join(root, "guides", name)
    for name in ("workflow.md", "audits.md", "voice.md")
]
skill_files = glob.glob(os.path.join(root, "skills", "*", "SKILL.md"))
for path in guide_files + skill_files:
    if not os.path.isfile(path):
        continue
    rel = os.path.relpath(path, root).replace(os.sep, "/")
    base = os.path.dirname(path)
    text = open(path, encoding="utf-8").read()
    for match in backtick_re.finditer(text):
        token = match.group(1).strip()
        if not token or " " in token or token.startswith(("$", "<", "-", "~")):
            continue
        if any(ch in token for ch in "<>|*"):
            continue
        candidate = None
        if token.startswith(repo_prefixes):
            candidate = token.split("#", 1)[0]
        elif "/" not in token and token.endswith((".md", ".sh", ".py")):
            sibling = os.path.join(base, token)
            if os.path.isfile(sibling):
                candidate = os.path.relpath(sibling, root).replace(os.sep, "/")
        if candidate and not exists_tracked(candidate) and not os.path.exists(os.path.join(root, candidate)):
            errors.append(f"{rel}: broken backticked path `{token}`")

# Unique RULE-NNN header ownership.
header_re = re.compile(r"^\*\*RULE-(\d{3}) - ", re.M)
retired = {"002", "051"}
dual = {"052", "053"}
owners = {}
scan_rule_files = [os.path.join(root, "rules", "AGENTS.md")]
scan_rule_files.extend(glob.glob(os.path.join(root, "guides", "*.md")))
scan_rule_files.extend(glob.glob(os.path.join(root, "skills", "*", "SKILL.md")))
known = {
    "001", "003", "004", "005", "006", "007", "009", "010", "011", "012", "013",
    "018", "020", "022", "023", "024", "025", "027", "028", "029", "030", "033",
    "034", "035", "037", "038", "041", "042", "043", "044", "045", "046", "047",
    "048", "049", "050", "052", "053", "054", "055",
}
for path in scan_rule_files:
    if not os.path.isfile(path):
        continue
    rel = os.path.relpath(path, root).replace(os.sep, "/")
    text = open(path, encoding="utf-8").read()
    for match in header_re.finditer(text):
        rid = match.group(1)
        if rid in retired:
            errors.append(f"{rel}: retired RULE-{rid} appears as an active header")
        if rid not in known:
            errors.append(f"{rel}: unknown RULE-{rid} header minted outside the registry")
        owners.setdefault(rid, []).append(rel)

for rid, files in sorted(owners.items()):
    unique_files = sorted(set(files))
    if rid in dual:
        allowed = {"rules/AGENTS.md", "guides/workflow.md"}
        if set(unique_files) - allowed or unique_files.count("rules/AGENTS.md") > 1:
            errors.append(f"RULE-{rid} dual-header ownership drifted: {unique_files}")
        continue
    if len(files) != 1:
        errors.append(f"RULE-{rid} header owned by {files}, expected exactly one")

rule_055 = owners.get("055", [])
if rule_055 != ["skills/artifact/SKILL.md"]:
    errors.append(f"RULE-055 must be owned exclusively by skills/artifact/SKILL.md, got {rule_055}")

def byte_len(rel):
    path = os.path.join(root, rel)
    if not os.path.isfile(path):
        errors.append(f"missing {rel}")
        return None
    return os.path.getsize(path)

ceilings = {
    "guides/programming.md": 28672,
    "guides/workflow.md": 10240,
    "guides/audits.md": 8192,
    "guides/voice.md": 9216,
    "templates/repo/project-brief.md": 1500,
    "templates/repo/spec.md": 1500,
}
for rel, limit in ceilings.items():
    size = byte_len(rel)
    if size is not None and size > limit:
        errors.append(f"{rel} is {size} B (ceiling {limit} B)")

agents = os.path.join(root, "rules", "AGENTS.md")
if os.path.isfile(agents):
    agents_text = open(agents, encoding="utf-8").read()
    first = agents_text.splitlines()[0] if agents_text.splitlines() else ""
    if first != "# Master context":
        errors.append("rules/AGENTS.md line 1 must be '# Master context'")
    for guide in ("programming.md", "voice.md", "workflow.md", "audits.md"):
        token = f"__PLUGIN_ROOT__/guides/{guide}"
        count = agents_text.count(token)
        if count != 1:
            errors.append(f"rules/AGENTS.md must mention {token} exact-once, found {count}")

rules_tmpl = os.path.join(root, "templates", "extensions", "rules.md")
if not os.path.isfile(rules_tmpl):
    errors.append("missing templates/extensions/rules.md")
else:
    raw = open(rules_tmpl, encoding="utf-8").read()
    size = len(raw.encode("utf-8"))
    if size > 64:
        errors.append(f"templates/extensions/rules.md is {size} B (ceiling 64 B)")
    if not raw.startswith("## My rules"):
        errors.append("templates/extensions/rules.md must start with '## My rules'")
    if "# Master context" in raw or re.search(r"RULE-[0-9]{3}", raw):
        errors.append("templates/extensions/rules.md must not copy harness RULE headers")

voice_tmpl = os.path.join(root, "templates", "extensions", "voice.md")
if os.path.isfile(voice_tmpl):
    raw = open(voice_tmpl, encoding="utf-8").read()
    lines = raw.splitlines()
    if len(lines) != 5 or len(raw.encode("utf-8")) != 119:
        errors.append(
            f"templates/extensions/voice.md must stay 5 lines / 119 B, got {len(lines)} lines / {len(raw.encode('utf-8'))} B"
        )

brief = os.path.join(root, "templates", "repo", "project-brief.md")
if os.path.isfile(brief):
    text = open(brief, encoding="utf-8").read()
    if text.count("\n") + (0 if text.endswith("\n") else 1) > 45:
        errors.append("templates/repo/project-brief.md exceeds 45 lines")
    for token in ("Greenfield", "Existing", "Reseed", "Authority", "Fresh-agent"):
        if token not in text:
            errors.append(f"templates/repo/project-brief.md missing {token}")
    if "reseed parity" in text.lower():
        errors.append("templates/repo/project-brief.md still duplicates Reseed parity")
    def md_section(doc, heading):
        m = re.search(rf"^## {re.escape(heading)}\n(.*?)(?=^## |\Z)", doc, re.M | re.S)
        return m.group(1) if m else None
    ranked = md_section(text, "Ranked tradeoff principles")
    if ranked is None or not re.search(r"^1\.\s+", ranked, re.M) or "tie-breaker" not in ranked.lower():
        errors.append("templates/repo/project-brief.md missing ## Ranked tradeoff principles ordered tie-breaker slot")
    goals = md_section(text, "Subsystem goals & guardrails")
    req_cols = {"Subsystem", "Goal", "Metric", "Baseline", "Guardrail", "Check"}
    has_table = False
    if goals is not None:
        glines = [line.strip() for line in goals.splitlines() if line.strip()]
        for i in range(len(glines) - 1):
            if glines[i].startswith("|") and glines[i].endswith("|") and "---" in glines[i + 1]:
                cells = {c.strip() for c in glines[i].strip("|").split("|")}
                if req_cols.issubset(cells):
                    has_table = True
                    break
    if not has_table:
        errors.append("templates/repo/project-brief.md missing ## Subsystem goals & guardrails table with required columns")

voice = os.path.join(root, "guides", "voice.md")
if os.path.isfile(voice):
    text = open(voice, encoding="utf-8").read()
    needed = ["001", "002", "004", "005", "009", "010"] + [f"{n:03d}" for n in range(12, 30)]
    for num in needed:
        if not re.search(rf"^\*\*VOICE-{num} - ", text, re.M):
            errors.append(f"guides/voice.md missing VOICE-{num} header")
    if "Kalshi" in text:
        errors.append("guides/voice.md still contains Kalshi")

install = os.path.join(root, "INSTALL.md")
if os.path.isfile(install):
    text = open(install, encoding="utf-8").read()
    if "templates/repo/project-brief.md" not in text:
        errors.append("INSTALL.md must reference templates/repo/project-brief.md")
    if "cold-start" not in text.lower() and "Behavioral cold-start canary" not in text:
        errors.append("INSTALL.md missing cold-start canary")
    if "none found - clone and link" in text:
        errors.append("INSTALL.md still contains stale 'none found - clone and link'")

cleanup = os.path.join(root, "skills", "cleanup-comments", "SKILL.md")
if os.path.isfile(cleanup):
    text = open(cleanup, encoding="utf-8").read()
    if "templates/repo/comment-ratchet.py" not in text:
        errors.append("skills/cleanup-comments/SKILL.md must name templates/repo/comment-ratchet.py")
    if "shortcut:" not in text:
        errors.append("skills/cleanup-comments/SKILL.md must keep shortcut:")
    if "comment-ratchet.sh" in text:
        errors.append("skills/cleanup-comments/SKILL.md still names stale comment-ratchet.sh")

artifact = os.path.join(root, "skills", "artifact", "SKILL.md")
if os.path.isfile(artifact):
    text = open(artifact, encoding="utf-8").read().lower()
    if "boundary" not in text or "simulator" not in text:
        errors.append("skills/artifact/SKILL.md must document boundary/simulator substitution")
    if "open gap" not in text and "named open" not in text:
        errors.append("skills/artifact/SKILL.md must document named open gaps")

setup = os.path.join(root, "skills", "harness-setup", "SKILL.md")
if os.path.isfile(setup):
    text = open(setup, encoding="utf-8").read()
    if "Former panel actions" in text or "Browser theme, open, stop" in text:
        errors.append("skills/harness-setup/SKILL.md still has stale panel wording")
    if "unresolved" not in text or "read back" not in text.lower():
        errors.append("skills/harness-setup/SKILL.md must cover unresolved-retry hold and read-back")

# Worst-case SessionStart expansion with a 150-char plugin root.
inject = os.path.join(script_dir, "inject-rules.sh")
if os.path.isfile(inject) and os.path.isfile(agents):
    with tempfile.TemporaryDirectory() as td:
        pad = "p" * max(1, 150 - len(td) - 1)
        plugin = os.path.join(td, pad)
        os.makedirs(os.path.join(plugin, "rules"))
        with open(os.path.join(plugin, "rules", "AGENTS.md"), "w", encoding="utf-8") as fh:
            fh.write(open(agents, encoding="utf-8").read())
        env = {k: v for k, v in os.environ.items() if k not in ("CLAUDE_PLUGIN_ROOT", "CODEX_PLUGIN_ROOT", "PLUGIN_ROOT")}
        env["CLAUDE_PLUGIN_ROOT"] = plugin
        proc = subprocess.run(["bash", inject, "SessionStart"], capture_output=True, text=True, env=env)
        if proc.returncode != 0:
            errors.append(f"worst-case SessionStart inject failed: {proc.stderr.strip()}")
        else:
            ctx = json.loads(proc.stdout)["hookSpecificOutput"]["additionalContext"]
            if len(ctx) >= 5500:
                errors.append(f"worst-case SessionStart is {len(ctx)} chars (must stay < 5500)")
        proc_sub = subprocess.run(["bash", inject, "SubagentStart"], capture_output=True, text=True, env=env)
        if proc_sub.returncode == 0:
            sub = json.loads(proc_sub.stdout)["hookSpecificOutput"]["additionalContext"]
            for token in ("**RULE-001 - ", "**RULE-030 - ", "**RULE-037 - ", "**RULE-042 - "):
                if token not in sub:
                    errors.append(f"SubagentStart missing {token.strip()}")

if errors:
    for err in errors:
        sys.stderr.write(f"      {err}\n")
    sys.exit(1)
PY
}
check "Wave 3 link-closure, RULE ownership, guide ceilings, and template invariants hold" check_wave3_invariants

echo ""
if [ "$failure_count" -eq 0 ]; then
    echo "all checks passed"
    exit 0
else
    echo "$failure_count check(s) failed" >&2
    exit 1
fi
