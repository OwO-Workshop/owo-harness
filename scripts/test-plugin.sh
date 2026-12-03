#!/bin/bash
set -euo pipefail
# Hermetic test suite for HARN-06b: Dual-Native Plugin Manifests & Zero-Token Hooks.
# Run with: bash scripts/test-plugin.sh
# Uses mktemp -d (honoring TMPDIR) and isolated HOME/OWO_HOME so the host machine is never touched.

script_dir="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
repo_root="$(CDPATH='' cd -- "$script_dir/.." && pwd)"

scratch_dir="$(mktemp -d)"
trap 'rm -rf "$scratch_dir"' EXIT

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

contains() {
    printf '%s' "$1" | grep -qF -- "$2"
}

assert_file_exists() {
    [ -f "$1" ]
}

assert_executable() {
    [ -x "$1" ]
}

# ---------------------------------------------------------------------------
# 1. File presence, permissions, and forbidden-file checks
# ---------------------------------------------------------------------------

check "plugin.json exists" assert_file_exists "$repo_root/plugin.json"
check "hooks.json exists" assert_file_exists "$repo_root/hooks.json"
check "hooks/hooks.json does NOT exist" test ! -e "$repo_root/hooks/hooks.json"
check ".claude-plugin/plugin.json exists" assert_file_exists "$repo_root/.claude-plugin/plugin.json"
check ".claude-plugin/marketplace.json exists" assert_file_exists "$repo_root/.claude-plugin/marketplace.json"
check ".codex-plugin/plugin.json exists" assert_file_exists "$repo_root/.codex-plugin/plugin.json"
check ".agents/plugins/marketplace.json exists" assert_file_exists "$repo_root/.agents/plugins/marketplace.json"
check ".opencode/plugins/owo-harness.mjs exists" assert_file_exists "$repo_root/.opencode/plugins/owo-harness.mjs"
check "hooks/claude-codex-hooks.json exists" assert_file_exists "$repo_root/hooks/claude-codex-hooks.json"
check "scripts/inject-rules.sh is executable" assert_executable "$repo_root/scripts/inject-rules.sh"
check "scripts/secret-guard.sh is executable" assert_executable "$repo_root/scripts/secret-guard.sh"
check "scripts/session-checks.sh is executable" assert_executable "$repo_root/scripts/session-checks.sh"
check "scripts/test-plugin.sh is executable" assert_executable "$repo_root/scripts/test-plugin.sh"

# ---------------------------------------------------------------------------
# 2. Manifest schema and pinned SHA checks (Python 3 stdlib)
# ---------------------------------------------------------------------------

check "manifests and hook configs match dual-native schemas and pinned SHAs" python3 - "$repo_root" <<'PY'
import json
import os
import sys

root = sys.argv[1]

def load_json(rel_path):
    full_path = os.path.join(root, rel_path)
    with open(full_path, "r", encoding="utf-8") as fh:
        return json.load(fh)

# Root plugin.json (Antigravity native)
pj = load_json("plugin.json")
assert pj["name"] == "owo-harness", pj
assert pj["displayName"] == "OwO Harness", pj
assert pj["version"] == "0.2.0", pj
assert pj.get("description"), pj
assert pj.get("author"), pj
assert pj.get("homepage", "").startswith("https://"), pj
assert pj.get("repository"), pj
expected_skills = {
    "./skills/artifact",
    "./skills/ticket-runbook",
    "./skills/clean-slate-audit",
    "./skills/cleanup-comments",
    "./skills/agent-fuzzing",
    "./skills/control-panel",
    "./skills/wipe-agent-context",
}
assert set(pj["skills"]) == expected_skills, (pj["skills"], expected_skills)

# Root hooks.json (Antigravity native named top-level keys, no "hooks" wrapper)
hj = load_json("hooks.json")
assert "hooks" not in hj, "hooks.json must not wrap under top-level 'hooks'"
assert set(hj.keys()) >= {"owo-secret-guard", "owo-session-checks", "owo-artifact-open"}, hj.keys()

sg = hj["owo-secret-guard"]["PreToolUse"]
assert isinstance(sg, list) and len(sg) == 1, sg
assert sg[0]["matcher"] == "read_file|edit_file|write_file|grep_search|find_by_name|run_command", sg[0]
assert sg[0]["hooks"][0]["command"] == "./scripts/secret-guard.sh agy", sg[0]

sc = hj["owo-session-checks"]["SessionStart"]
assert isinstance(sc, list) and len(sc) == 1, sc
assert "matcher" not in sc[0], "Antigravity SessionStart handlers must be flat"
assert sc[0]["command"] == "./scripts/session-checks.sh agy", sc[0]

ao = hj["owo-artifact-open"]["PostToolUse"]
assert isinstance(ao, list) and len(ao) == 1, ao
assert ao[0]["matcher"] == "write_file", ao[0]
assert ao[0]["hooks"][0]["command"] == "./tools/artifact/hook.sh", ao[0]

# .claude-plugin/plugin.json
cp = load_json(".claude-plugin/plugin.json")
assert cp["name"] == "owo-harness", cp
assert cp["version"] == "0.2.0", cp
assert cp.get("description"), cp
assert cp["dependencies"] == ["mattpocock-skills", "ponytail"], cp
assert cp["hooks"] == ["./hooks/claude-codex-hooks.json"], cp

# .claude-plugin/marketplace.json
cm = load_json(".claude-plugin/marketplace.json")
assert cm["$schema"] == "https://anthropic.com/claude-code/marketplace.schema.json", cm
assert cm["name"] == "owo-harness", cm
assert cm.get("owner"), cm
plugins_by_name = {entry["name"]: entry for entry in cm["plugins"]}
assert list(plugins_by_name.keys()) == ["owo-harness", "mattpocock-skills", "ponytail"], plugins_by_name.keys()
assert plugins_by_name["owo-harness"]["source"] == "./", plugins_by_name["owo-harness"]

mp = plugins_by_name["mattpocock-skills"]
assert mp["source"] == {
    "source": "github",
    "repo": "mattpocock/skills",
    "ref": "main",
    "sha": "58af1d77d729302e277e034758973e42561a63f8",
}, mp
for forbidden in ("version", "hooks", "skills"):
    assert forbidden not in mp, f"external entry mattpocock-skills must omit {forbidden}"

pt = plugins_by_name["ponytail"]
assert pt["source"] == {
    "source": "github",
    "repo": "DietrichGebert/ponytail",
    "ref": "main",
    "sha": "ebd8654c2c627f721eb8f9c0d1bd4090a29f9e10",
}, pt
for forbidden in ("version", "hooks", "skills"):
    assert forbidden not in pt, f"external entry ponytail must omit {forbidden}"

# .codex-plugin/plugin.json + .agents/plugins/marketplace.json
codex = load_json(".codex-plugin/plugin.json")
assert codex["name"] == "owo-harness", codex
assert codex["skills"] == "./skills/", codex
assert codex["hooks"] == "./hooks/claude-codex-hooks.json", codex

am = load_json(".agents/plugins/marketplace.json")
assert am["name"] == "owo-harness", am
assert any(p.get("name") == "owo-harness" for p in am.get("plugins", [])), am

# hooks/claude-codex-hooks.json
cch = load_json("hooks/claude-codex-hooks.json")
assert "hooks" in cch and isinstance(cch["hooks"], dict), cch
h = cch["hooks"]

ss = h["SessionStart"]
assert ss[0]["matcher"] == "startup|resume|clear|compact|fork", ss
ss_cmds = [item["command"] for item in ss[0]["hooks"]]
assert any("scripts/inject-rules.sh" in c and "SessionStart" in c for c in ss_cmds), ss_cmds
assert any("scripts/session-checks.sh" in c and "claude" in c for c in ss_cmds), ss_cmds

sub = h["SubagentStart"]
sub_cmds = [item["command"] for item in sub[0]["hooks"]]
assert any("scripts/inject-rules.sh" in c and "SubagentStart" in c for c in sub_cmds), sub_cmds
assert not any("session-checks.sh" in c for c in sub_cmds), "SubagentStart must NOT run session-checks.sh"

pre = h["PreToolUse"]
assert pre[0]["matcher"] == "Read|Edit|Write|Grep|Glob|Bash", pre
assert any("scripts/secret-guard.sh" in item["command"] and "claude" in item["command"] for item in pre[0]["hooks"]), pre

post = h["PostToolUse"]
assert post[0]["matcher"] == "Write", post
assert any("tools/artifact/hook.sh" in item["command"] for item in post[0]["hooks"]), post
PY

# ---------------------------------------------------------------------------
# 3. Antigravity plugin validator (agy plugin validate --strict)
# ---------------------------------------------------------------------------

if command -v agy >/dev/null 2>&1; then
    if [ -f "$repo_root/skills/artifact/SKILL.md" ]; then
        check "agy plugin validate --strict passes on repo root" agy plugin validate --strict "$repo_root"
    else
        stage_dir="$scratch_dir/agy-stage"
        mkdir -p "$stage_dir"
        cp -R \
            "$repo_root/plugin.json" \
            "$repo_root/hooks.json" \
            "$repo_root/.claude-plugin" \
            "$repo_root/.codex-plugin" \
            "$repo_root/.agents" \
            "$repo_root/.opencode" \
            "$repo_root/hooks" \
            "$repo_root/rules" \
            "$repo_root/skills" \
            "$repo_root/scripts" \
            "$repo_root/tools" \
            "$stage_dir/" 2>/dev/null || true
        mkdir -p "$stage_dir/skills/artifact"
        cat > "$stage_dir/skills/artifact/SKILL.md" <<'EOF'
---
name: artifact
description: "Staging stub for HARN-06a artifact skill during pre-merge agy plugin validate."
---

# Artifact
EOF
        check "agy plugin validate --strict passes on staged plugin (with artifact skill stub)" agy plugin validate --strict "$stage_dir"
    fi
fi

# ---------------------------------------------------------------------------
# 4. OpenCode plugin checks (static + live Node behavioral tests when node exists)
# ---------------------------------------------------------------------------

check "OpenCode plugin defines V2 setup, V1 server, __PLUGIN_ROOT__ expansion, and no empty catch" python3 - "$repo_root/.opencode/plugins/owo-harness.mjs" <<'PY'
import re
import sys

with open(sys.argv[1], "r", encoding="utf-8") as fh:
    src = fh.read()

for token in (
    "export default",
    "setup(ctx)",
    "ctx.skill.transform",
    "ctx.session.hook",
    "'context'",
    "'compaction'",
    "server(",
    "experimental.chat.system.transform",
    "__PLUGIN_ROOT__",
    "AGENTS.md",
):
    assert token in src, f"missing expected token: {token}"

assert not re.search(r"catch\s*(?:\([^)]*\))?\s*\{\s*\}", src), "empty catch block violates RULE-025"
PY

if command -v node >/dev/null 2>&1; then
    check "OpenCode plugin V2 setup and V1 server run cleanly under Node" node --input-type=module - "$repo_root/.opencode/plugins/owo-harness.mjs" "$repo_root" <<'JS'
import assert from 'node:assert/strict';
import { pathToFileURL } from 'node:url';

const [pluginPath, expectedRoot] = process.argv.slice(2);
const mod = await import(pathToFileURL(pluginPath).href);
const plugin = mod.default;

assert.equal(plugin.id, 'owo-harness');
assert.equal(typeof plugin.setup, 'function');
assert.equal(typeof plugin.server, 'function');

const addedSkills = [];
const sessionHooks = {};
const ctx = {
  skill: {
    transform: async (fn) => fn({ add: (s) => addedSkills.push(s) }),
  },
  session: {
    hook: async (name, fn) => {
      sessionHooks[name] = fn;
    },
  },
};
await plugin.setup(ctx);
assert.ok(addedSkills.length >= 6, `expected >= 6 skills, got ${addedSkills.length}`);
assert.equal(typeof sessionHooks.context, 'function');
assert.equal(typeof sessionHooks.compaction, 'function');

const ctxEvent = { system: [] };
sessionHooks.context(ctxEvent);
assert.equal(ctxEvent.system.length, 1);
assert.equal(ctxEvent.system[0].type, 'text');
assert.ok(!ctxEvent.system[0].text.includes('__PLUGIN_ROOT__'));

const compactEvent = { system: [] };
sessionHooks.compaction(compactEvent);
assert.equal(compactEvent.system.length, 1);

const v1 = await plugin.server();
const cfg = {};
await v1.config(cfg);
assert.ok(cfg.skills.paths.some((p) => p.endsWith('/skills')));

const out = { system: ['base'] };
await v1['experimental.chat.system.transform']({}, out);
assert.ok(out.system[0].includes('base'));
assert.ok(!out.system[0].includes('__PLUGIN_ROOT__'));
assert.ok(expectedRoot.length > 0);
JS
fi

# ---------------------------------------------------------------------------
# 5. scripts/inject-rules.sh tests
# ---------------------------------------------------------------------------

inject_script="$repo_root/scripts/inject-rules.sh"

set +e
err_out="$(bash "$inject_script" 2>&1 >/dev/null)"
rc=$?
set -e
check "inject-rules.sh rejects missing event arg" [ "$rc" -ne 0 ]
check "inject-rules.sh prints usage error on missing arg" contains "$err_out" "SessionStart"

set +e
err_out="$(bash "$inject_script" PreToolUse 2>&1 >/dev/null)"
rc=$?
set -e
check "inject-rules.sh rejects invalid event arg" [ "$rc" -ne 0 ]
check "inject-rules.sh names invalid event on stderr" contains "$err_out" "PreToolUse"

fixture_root="$scratch_dir/inject-fixture"
mkdir -p "$fixture_root/rules"
cat > "$fixture_root/rules/AGENTS.md" <<'EOF'
# Fixture Rules
Guide path: __PLUGIN_ROOT__/guides/programming.md
Voice path: __PLUGIN_ROOT__/guides/voice.md
EOF

session_json="$(CLAUDE_PLUGIN_ROOT="$fixture_root" bash "$inject_script" SessionStart)"
check "inject-rules.sh SessionStart emits valid JSON with expanded __PLUGIN_ROOT__" python3 - "$session_json" "$fixture_root" <<'PY'
import json, sys
data = json.loads(sys.argv[1])
root = sys.argv[2]
out = data["hookSpecificOutput"]
assert out["hookEventName"] == "SessionStart", out
ctx = out["additionalContext"]
assert "__PLUGIN_ROOT__" not in ctx, ctx
assert f"{root}/guides/programming.md" in ctx, ctx
assert f"{root}/guides/voice.md" in ctx, ctx
PY

subagent_json="$(PLUGIN_ROOT="$fixture_root" bash "$inject_script" SubagentStart)"
check "inject-rules.sh SubagentStart emits valid JSON with SubagentStart event name" python3 - "$subagent_json" "$fixture_root" <<'PY'
import json, sys
data = json.loads(sys.argv[1])
root = sys.argv[2]
out = data["hookSpecificOutput"]
assert out["hookEventName"] == "SubagentStart", out
assert f"{root}/guides/voice.md" in out["additionalContext"], out
PY

oversize_root="$scratch_dir/inject-oversize"
mkdir -p "$oversize_root/rules"
python3 -c 'print("x" * 9805)' > "$oversize_root/rules/AGENTS.md"
set +e
err_out="$(CLAUDE_PLUGIN_ROOT="$oversize_root" bash "$inject_script" SessionStart 2>&1 >/dev/null)"
rc=$?
set -e
check "inject-rules.sh fails loudly when expanded rules >= 9800 chars" [ "$rc" -ne 0 ]
check "inject-rules.sh over-cap stderr mentions 9800" contains "$err_out" "9800"

missing_root="$scratch_dir/inject-missing"
mkdir -p "$missing_root"
set +e
err_out="$(CLAUDE_PLUGIN_ROOT="$missing_root" bash "$inject_script" SessionStart 2>&1 >/dev/null)"
rc=$?
set -e
check "inject-rules.sh fails loudly when rules/AGENTS.md is missing" [ "$rc" -ne 0 ]

repo_agents_size="$(wc -c < "$repo_root/rules/AGENTS.md" | tr -d ' ')"
if [ "$repo_agents_size" -le 5000 ]; then
    real_json="$(bash "$inject_script" SessionStart)"
    check "inject-rules.sh succeeds against slim repo rules/AGENTS.md" python3 - "$real_json" <<'PY'
import json, sys
data = json.loads(sys.argv[1])
ctx = data["hookSpecificOutput"]["additionalContext"]
assert "__PLUGIN_ROOT__" not in ctx
assert len(ctx) < 9800
PY
fi

# ---------------------------------------------------------------------------
# 6. scripts/secret-guard.sh tests
# ---------------------------------------------------------------------------

guard_script="$repo_root/scripts/secret-guard.sh"
guard_home="$scratch_dir/guard-home"
guard_owo="$guard_home/.owo"
guard_plugin="$scratch_dir/guard-plugin"
guard_proj="$scratch_dir/guard-proj"
mkdir -p \
    "$guard_home/.ssh" \
    "$guard_home/.aws" \
    "$guard_home/.gnupg" \
    "$guard_owo/credentials/boxes" \
    "$guard_owo/extensions" \
    "$guard_owo/repos/ref-repo" \
    "$guard_plugin/rules" \
    "$guard_proj/src"

printf 'PRIVATE' > "$guard_home/.ssh/id_rsa"
printf 'KEY' > "$guard_home/.aws/credentials"
printf 'GPG' > "$guard_home/.gnupg/secring.gpg"
printf '# index\n' > "$guard_owo/credentials/README.md"
printf '# guide\n' > "$guard_owo/credentials/boxes/connection-guide.md"
printf 'SECRET=1\n' > "$guard_owo/credentials/api-key.txt"
printf '# ref\n' > "$guard_owo/repos/ref-repo/README.md"
printf '# rules\n' > "$guard_plugin/rules/AGENTS.md"
printf 'ok\n' > "$guard_proj/src/app.py"
ln -s "$guard_home/.ssh/id_rsa" "$guard_proj/innocent-link.txt"

run_guard() {
    local mode="$1"
    local payload="$2"
    if [ -n "$mode" ]; then
        printf '%s' "$payload" | env HOME="$guard_home" OWO_HOME="$guard_owo" PLUGIN_ROOT="$guard_plugin" bash "$guard_script" "$mode"
    else
        printf '%s' "$payload" | env HOME="$guard_home" OWO_HOME="$guard_owo" PLUGIN_ROOT="$guard_plugin" bash "$guard_script"
    fi
}

claude_tool_json() {
    python3 -c 'import json, sys; print(json.dumps({"tool_name": sys.argv[1], "tool_input": {sys.argv[2]: sys.argv[3]}}))' "$1" "$2" "$3"
}

agy_tool_json() {
    python3 -c 'import json, sys; print(json.dumps({"toolCall": {"name": sys.argv[1], "args": {sys.argv[2]: sys.argv[3]}}}))' "$1" "$2" "$3"
}

is_claude_deny() {
    python3 - "$1" "${2:-}" <<'PY'
import json, sys
data = json.loads(sys.argv[1])
expected = sys.argv[2]
hso = data.get("hookSpecificOutput", {})
assert hso.get("hookEventName") == "PreToolUse", data
assert hso.get("permissionDecision") == "deny", data
reason = hso.get("permissionDecisionReason", "")
assert reason, data
if expected:
    assert expected in reason, (expected, reason)
PY
}

is_agy_deny() {
    python3 - "$1" "${2:-}" <<'PY'
import json, sys
data = json.loads(sys.argv[1])
expected = sys.argv[2]
assert data.get("decision") == "deny", data
reason = data.get("reason", "")
assert reason, data
if expected:
    assert expected in reason, (expected, reason)
PY
}

is_allow_empty() {
    python3 - "$1" <<'PY'
import json, sys
assert json.loads(sys.argv[1]) == {}, sys.argv[1]
PY
}

# Malformed JSON -> fail-closed
check "secret-guard claude fail-closed on malformed JSON" is_claude_deny "$(run_guard claude '{not valid json')" "malformed"
check "secret-guard agy fail-closed on malformed JSON" is_agy_deny "$(run_guard agy '{not valid json')" "malformed"
check "secret-guard claude fail-closed on JSON array" is_claude_deny "$(run_guard claude '[]')" "JSON object"

# Invalid CLI mode arg
set +e
err_out="$(printf '{}' | bash "$guard_script" bogus-mode 2>&1 >/dev/null)"
rc=$?
set -e
check "secret-guard rejects invalid mode arg" [ "$rc" -ne 0 ]

# Secret reads blocked (Claude mode)
check "secret-guard blocks ~/.ssh/id_rsa (claude Read)" is_claude_deny "$(run_guard claude "$(claude_tool_json Read file_path '~/.ssh/id_rsa')")" "RULE-036"
check "secret-guard blocks ~/.aws/credentials (claude Read)" is_claude_deny "$(run_guard claude "$(claude_tool_json Read file_path "$guard_home/.aws/credentials")")" "RULE-036"
check "secret-guard blocks ~/.gnupg/secring.gpg (claude Read)" is_claude_deny "$(run_guard claude "$(claude_tool_json Read file_path '~/.gnupg/secring.gpg')")" "RULE-036"
check "secret-guard blocks .env (claude Read)" is_claude_deny "$(run_guard claude "$(claude_tool_json Read file_path "$guard_proj/.env")")" "RULE-036"
check "secret-guard blocks .env.production (claude Read)" is_claude_deny "$(run_guard claude "$(claude_tool_json Read file_path "$guard_proj/.env.production")")" "RULE-036"
check "secret-guard blocks *.pem (claude Read)" is_claude_deny "$(run_guard claude "$(claude_tool_json Read file_path "$guard_proj/server.pem")")" "RULE-036"
check "secret-guard blocks *.p12 (claude Read)" is_claude_deny "$(run_guard claude "$(claude_tool_json Read file_path "$guard_proj/cert.p12")")" "RULE-036"
check "secret-guard blocks *.p8 (claude Read)" is_claude_deny "$(run_guard claude "$(claude_tool_json Read file_path "$guard_proj/auth.p8")")" "RULE-036"
check "secret-guard blocks *.key (claude Read)" is_claude_deny "$(run_guard claude "$(claude_tool_json Read file_path "$guard_proj/tls.key")")" "RULE-036"
check "secret-guard blocks *id_ed25519* (claude Read)" is_claude_deny "$(run_guard claude "$(claude_tool_json Read file_path "$guard_proj/backup_id_ed25519")")" "RULE-036"
check "secret-guard blocks credentials.json (claude Read)" is_claude_deny "$(run_guard claude "$(claude_tool_json Read file_path "$guard_proj/credentials.json")")" "RULE-036"
check "secret-guard blocks service-account*.json (claude Read)" is_claude_deny "$(run_guard claude "$(claude_tool_json Read file_path "$guard_proj/service-account-prod.json")")" "RULE-036"
check "secret-guard blocks \$OWO_HOME/credentials/api-key.txt (claude Read)" is_claude_deny "$(run_guard claude "$(claude_tool_json Read file_path "$guard_owo/credentials/api-key.txt")")" "RULE-036"
check "secret-guard blocks symlink pointing to ~/.ssh/id_rsa" is_claude_deny "$(run_guard claude "$(claude_tool_json Read file_path "$guard_proj/innocent-link.txt")")" "RULE-036"
check "secret-guard blocks Grep in ~/.ssh" is_claude_deny "$(run_guard claude "$(claude_tool_json Grep path '~/.ssh')")" "RULE-036"
check "secret-guard blocks Bash reading .env" is_claude_deny "$(run_guard claude "$(claude_tool_json Bash command 'cat .env')")" "RULE-036"
check "secret-guard blocks Bash reading \$OWO_HOME/credentials/api-key.txt" is_claude_deny "$(run_guard claude "$(claude_tool_json Bash command 'cat "$OWO_HOME/credentials/api-key.txt"')")" "RULE-036"

# Secret reads blocked (Antigravity mode + auto-detect)
check "secret-guard blocks ~/.ssh/id_rsa (agy read_file)" is_agy_deny "$(run_guard agy "$(agy_tool_json read_file Path '~/.ssh/id_rsa')")" "RULE-036"
check "secret-guard blocks run_command cat ~/.aws/credentials (agy)" is_agy_deny "$(run_guard agy "$(agy_tool_json run_command CommandLine 'cat ~/.aws/credentials')")" "RULE-036"
check "secret-guard auto-detects agy format" is_agy_deny "$(run_guard "" "$(agy_tool_json read_file Path '~/.ssh/id_rsa')")" "RULE-036"
check "secret-guard auto-detects claude format" is_claude_deny "$(run_guard "" "$(claude_tool_json Read file_path '~/.ssh/id_rsa')")" "RULE-036"

# Explicit allowlists
check "secret-guard allows .env.example" is_allow_empty "$(run_guard claude "$(claude_tool_json Read file_path "$guard_proj/.env.example")")"
check "secret-guard allows .env.sample" is_allow_empty "$(run_guard claude "$(claude_tool_json Read file_path "$guard_proj/.env.sample")")"
check "secret-guard allows .env.template" is_allow_empty "$(run_guard claude "$(claude_tool_json Read file_path "$guard_proj/.env.template")")"
check "secret-guard allows \$OWO_HOME/credentials/README.md" is_allow_empty "$(run_guard claude "$(claude_tool_json Read file_path "$guard_owo/credentials/README.md")")"
check "secret-guard allows \$OWO_HOME/credentials/boxes/connection-guide.md" is_allow_empty "$(run_guard agy "$(agy_tool_json read_file Path "$guard_owo/credentials/boxes/connection-guide.md")")"
check "secret-guard allows Bash cat .env.example" is_allow_empty "$(run_guard claude "$(claude_tool_json Bash command 'cat .env.example')")"
check "secret-guard allows Bash cat credentials/README.md" is_allow_empty "$(run_guard claude "$(claude_tool_json Bash command "cat $guard_owo/credentials/README.md")")"
check "secret-guard allows normal source file read" is_allow_empty "$(run_guard agy "$(agy_tool_json read_file Path "$guard_proj/src/app.py")")"
check "secret-guard allows Grep searching for id_rsa text in source dir" is_allow_empty "$(run_guard claude "$(python3 -c 'import json, sys; print(json.dumps({"tool_name": "Grep", "tool_input": {"pattern": "id_rsa", "path": sys.argv[1]}}))' "$guard_proj/src")")"
check "secret-guard allows normal git status command" is_allow_empty "$(run_guard claude "$(claude_tool_json Bash command 'git status')")"

# Machine-local extra deny patterns ($OWO_HOME/extensions/secret-deny.txt)
cat > "$guard_owo/extensions/secret-deny.txt" <<'EOF'
# Local extra secret rules

**/vault-secrets/**
*.secretbox
EOF
check "secret-guard loads secret-deny.txt and blocks matching path" is_claude_deny "$(run_guard claude "$(claude_tool_json Read file_path "$guard_proj/vault-secrets/token.txt")")" "RULE-036"
check "secret-guard loads secret-deny.txt and blocks matching extension" is_agy_deny "$(run_guard agy "$(agy_tool_json read_file Path "$guard_proj/db.secretbox")")" "RULE-036"
check "secret-guard ignores comments in secret-deny.txt and allows unrelated files" is_allow_empty "$(run_guard claude "$(claude_tool_json Read file_path "$guard_proj/src/app.py")")"

# RULE-039 read-only reference repos + immutable PLUGIN_ROOT
check "secret-guard blocks Write to \$OWO_HOME/repos/** (claude)" is_claude_deny "$(run_guard claude "$(claude_tool_json Write file_path "$guard_owo/repos/ref-repo/README.md")")" "RULE-039"
check "secret-guard blocks edit_file to \$OWO_HOME/repos/** (agy)" is_agy_deny "$(run_guard agy "$(agy_tool_json edit_file Path "$guard_owo/repos/ref-repo/README.md")")" "RULE-039"
check "secret-guard allows Read from \$OWO_HOME/repos/**" is_allow_empty "$(run_guard claude "$(claude_tool_json Read file_path "$guard_owo/repos/ref-repo/README.md")")"
check "secret-guard blocks Edit to PLUGIN_ROOT/** (claude)" is_claude_deny "$(run_guard claude "$(claude_tool_json Edit file_path "$guard_plugin/rules/AGENTS.md")")" "RULE-039"
check "secret-guard blocks write_file to PLUGIN_ROOT/** (agy)" is_agy_deny "$(run_guard agy "$(agy_tool_json write_file Path "$guard_plugin/rules/AGENTS.md")")" "RULE-039"
check "secret-guard allows read_file from PLUGIN_ROOT/**" is_allow_empty "$(run_guard agy "$(agy_tool_json read_file Path "$guard_plugin/rules/AGENTS.md")")"

# ---------------------------------------------------------------------------
# 7. scripts/session-checks.sh tests
# ---------------------------------------------------------------------------

checks_script="$repo_root/scripts/session-checks.sh"
sc_home="$scratch_dir/sc-home"
sc_owo="$sc_home/.owo"
sc_plugin="$scratch_dir/sc-plugin"
sc_repo="$scratch_dir/sc-project"
sc_bin="$scratch_dir/sc-bin"
mkdir -p "$sc_home/.gemini" "$sc_home/.claude" "$sc_owo" "$sc_plugin" "$sc_repo" "$sc_bin"

# Clean machine -> 0 tokens ({})
out="$(printf '{"cwd":"%s"}' "$sc_repo" | env HOME="$sc_home" OWO_HOME="$sc_owo" PLUGIN_ROOT="$sc_plugin" bash "$checks_script" claude)"
check "session-checks clean machine emits {} (claude)" [ "$out" = "{}" ]
out="$(printf '{"cwd":"%s"}' "$sc_repo" | env HOME="$sc_home" OWO_HOME="$sc_owo" PLUGIN_ROOT="$sc_plugin" bash "$checks_script" agy)"
check "session-checks clean machine emits {} (agy)" [ "$out" = "{}" ]

# Check 1: Local checkout drift
git init -q "$sc_owo/harness"
git -C "$sc_owo/harness" config user.email "test@example.com"
git -C "$sc_owo/harness" config user.name "Test"
printf 'v1\n' > "$sc_owo/harness/README.md"
git -C "$sc_owo/harness" add README.md
git -C "$sc_owo/harness" commit -q -m "init"
head_sha="$(git -C "$sc_owo/harness" rev-parse HEAD)"

printf '%s\n' "$head_sha" > "$sc_plugin/.owo-installed-sha"
out="$(printf '{"cwd":"%s"}' "$sc_repo" | env HOME="$sc_home" OWO_HOME="$sc_owo" PLUGIN_ROOT="$sc_plugin" bash "$checks_script" claude)"
check "session-checks matching installed SHA emits {}" [ "$out" = "{}" ]

printf '0000000000000000000000000000000000000000\n' > "$sc_plugin/.owo-installed-sha"
out_claude="$(printf '{"cwd":"%s"}' "$sc_repo" | env HOME="$sc_home" OWO_HOME="$sc_owo" PLUGIN_ROOT="$sc_plugin" bash "$checks_script" claude)"
check "session-checks local drift emits owo-sync note (claude)" python3 - "$out_claude" <<'PY'
import json, sys
data = json.loads(sys.argv[1])
ctx = data["hookSpecificOutput"]["additionalContext"]
assert data["hookSpecificOutput"]["hookEventName"] == "SessionStart", data
assert "owo-sync" in ctx, ctx
PY

out_agy="$(printf '{"cwd":"%s"}' "$sc_repo" | env HOME="$sc_home" OWO_HOME="$sc_owo" PLUGIN_ROOT="$sc_plugin" bash "$checks_script" agy)"
check "session-checks local drift emits injectSteps note (agy)" python3 - "$out_agy" <<'PY'
import json, sys
data = json.loads(sys.argv[1])
msg = data["injectSteps"][0]["systemMessage"]["systemMessage"]
assert "owo-sync" in msg, msg
PY

# Reset SHA to clean
printf '%s\n' "$head_sha" > "$sc_plugin/.owo-installed-sha"

# Check 2: Personal rules drift
mkdir -p "$sc_owo/extensions"
printf '# My rules v2\n' > "$sc_owo/extensions/rules.md"
printf '# My rules v1\n' > "$sc_home/.gemini/AGENTS.md"
printf '# My rules v1\n' > "$sc_home/.claude/CLAUDE.md"

out_agy="$(printf '{"cwd":"%s"}' "$sc_repo" | env HOME="$sc_home" OWO_HOME="$sc_owo" PLUGIN_ROOT="$sc_plugin" bash "$checks_script" agy)"
check "session-checks personal rules drift detected in agy mode" contains "$out_agy" "rules.md"

out_claude="$(printf '{"cwd":"%s"}' "$sc_repo" | env HOME="$sc_home" OWO_HOME="$sc_owo" PLUGIN_ROOT="$sc_plugin" bash "$checks_script" claude)"
check "session-checks personal rules drift detected in claude mode" contains "$out_claude" "rules.md"

cp "$sc_owo/extensions/rules.md" "$sc_home/.gemini/AGENTS.md"
cp "$sc_owo/extensions/rules.md" "$sc_home/.claude/CLAUDE.md"
out_clean="$(printf '{"cwd":"%s"}' "$sc_repo" | env HOME="$sc_home" OWO_HOME="$sc_owo" PLUGIN_ROOT="$sc_plugin" bash "$checks_script" agy)"
check "session-checks matching personal rules emits {}" [ "$out_clean" = "{}" ]

# Check 3: Daily audit nudge (RULE-021)
git init -q "$sc_repo"
git -C "$sc_repo" remote add origin "https://github.com/example-org/sample-app.git"

# Without $OWO_HOME/audits directory -> no spam
out="$(printf '{"cwd":"%s"}' "$sc_repo" | env HOME="$sc_home" OWO_HOME="$sc_owo" PLUGIN_ROOT="$sc_plugin" bash "$checks_script" claude)"
check "session-checks skips audit nudge when \$OWO_HOME/audits does not exist" [ "$out" = "{}" ]

# With $OWO_HOME/audits directory -> nudges when no log for today
mkdir -p "$sc_owo/audits"
out="$(printf '{"cwd":"%s"}' "$sc_repo" | env HOME="$sc_home" OWO_HOME="$sc_owo" PLUGIN_ROOT="$sc_plugin" bash "$checks_script" claude)"
check "session-checks nudges with oldest/missing audit when log is absent" contains "$out" "clean-slate-audit"

# With older audit entries -> picks never-run audit
cat > "$sc_owo/audits/example-org-sample-app.md" <<'EOF'
# Audit Log
- 2026-01-01 | clean-slate-audit | daily | clean
- 2026-01-02 | improve-codebase-architecture | daily | ok
EOF
out="$(printf '{"cwd":"%s"}' "$sc_repo" | env HOME="$sc_home" OWO_HOME="$sc_owo" PLUGIN_ROOT="$sc_plugin" bash "$checks_script" claude)"
check "session-checks picks next never-run audit (ponytail-audit)" contains "$out" "ponytail-audit"

# With all 4 audits in the past -> picks oldest
cat > "$sc_owo/audits/example-org-sample-app.md" <<'EOF'
# Audit Log
- 2026-01-05 | clean-slate-audit | daily | clean
- 2026-01-04 | improve-codebase-architecture | daily | ok
- 2026-01-03 | ponytail-audit | daily | ok
- 2026-01-01 | agent-fuzzing | daily | ok
EOF
out="$(printf '{"cwd":"%s"}' "$sc_repo" | env HOME="$sc_home" OWO_HOME="$sc_owo" PLUGIN_ROOT="$sc_plugin" bash "$checks_script" claude)"
check "session-checks picks oldest audit when all 4 have past runs (agent-fuzzing)" contains "$out" "agent-fuzzing"

# With today's entry -> 0 tokens ({})
today="$(date +%Y-%m-%d)"
printf '%s\n' "- $today | agent-fuzzing | daily | done" >> "$sc_owo/audits/example-org-sample-app.md"
out="$(printf '{"cwd":"%s"}' "$sc_repo" | env HOME="$sc_home" OWO_HOME="$sc_owo" PLUGIN_ROOT="$sc_plugin" bash "$checks_script" claude)"
check "session-checks emits {} when today's audit is already logged" [ "$out" = "{}" ]

# SSH remote with dotted repo name resolves <owner>-<repo>.md
sc_dotted="$scratch_dir/sc-dotted"
mkdir -p "$sc_dotted"
git init -q "$sc_dotted"
git -C "$sc_dotted" remote add origin "git@github.com:example-org/site.dev.git"
out="$(printf '{"cwd":"%s"}' "$sc_dotted" | env HOME="$sc_home" OWO_HOME="$sc_owo" PLUGIN_ROOT="$sc_plugin" bash "$checks_script" claude)"
check "session-checks resolves dotted SSH GitHub repo name" contains "$out" "example-org-site.dev"

if [ "$failure_count" -ne 0 ]; then
    echo "$failure_count check(s) failed"
    exit 1
fi
echo "all checks passed"
