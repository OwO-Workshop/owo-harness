#!/bin/bash
set -euo pipefail
# Offline integration test suite for libexec/owo-sync (RULE-030 / PROG-006).
# Uses local bare git repos + mock agy/claude stubs on PATH — zero internet access.
# Run: bash scripts/test-sync.sh

script_dir="$(cd "$(dirname "$0")" && pwd)"
repo_root="$(cd "$script_dir/.." && pwd)"
owo_sync_bin="$repo_root/libexec/owo-sync"

scratch_root="$(mktemp -d)"
trap 'rm -rf -- "$scratch_root"' EXIT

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

check_eq() {
    local description="$1"
    local expected="$2"
    local actual="$3"
    if [ "$expected" = "$actual" ]; then
        echo "ok    $description"
    else
        echo "FAIL  $description (expected '$expected', got '$actual')"
        failure_count=$((failure_count + 1))
    fi
}

check_contains() {
    local description="$1"
    local expected_substring="$2"
    local actual="$3"
    case "$actual" in
        *"$expected_substring"*)
            echo "ok    $description"
            ;;
        *)
            echo "FAIL  $description (expected substring '$expected_substring' in '$actual')"
            failure_count=$((failure_count + 1))
            ;;
    esac
}

check_not_contains() {
    local description="$1"
    local forbidden_substring="$2"
    local actual="$3"
    case "$actual" in
        *"$forbidden_substring"*)
            echo "FAIL  $description (unexpected substring '$forbidden_substring')"
            failure_count=$((failure_count + 1))
            ;;
        *)
            echo "ok    $description"
            ;;
    esac
}

file_octal_mode() {
    python3 -c 'import os, sys; print(oct(os.stat(sys.argv[1]).st_mode & 0o777)[2:].zfill(4))' "$1"
}

git_init_repo() {
    local dir="$1"
    mkdir -p -- "$dir"
    git -C "$dir" init -q -b main 2>/dev/null || {
        git -C "$dir" init -q
        git -C "$dir" symbolic-ref HEAD refs/heads/main
    }
    git -C "$dir" config user.email "test@owo-workshop.example"
    git -C "$dir" config user.name "OwO Test"
}

commit_all() {
    local dir="$1"
    local message="$2"
    git -C "$dir" add -A
    git -C "$dir" commit -q -m "$message"
    git -C "$dir" rev-parse HEAD
}

# Creates a bare upstream repo + working copy and echoes "<bare_path> <work_path> <sha>"
make_upstream_pack() {
    local base_dir="$1"
    local pack_name="$2"
    local pack_kind="$3" # markdown | ponytail | ponytail-native | mcp

    local work_dir="$base_dir/work-$pack_name"
    local bare_dir="$base_dir/bare-$pack_name.git"

    git_init_repo "$work_dir"
    if [ "$pack_kind" != "claude-only" ]; then
        printf '{\n  "name": "%s",\n  "version": "1.0.0"\n}\n' "$pack_name" > "$work_dir/plugin.json"
    fi

    case "$pack_kind" in
        markdown)
            mkdir -p -- "$work_dir/skills/tdd"
            printf '# TDD Skill\n' > "$work_dir/skills/tdd/SKILL.md"
            ;;
        claude-only)
            mkdir -p -- "$work_dir/.claude-plugin" "$work_dir/skills/engineering/tdd"
            printf '# TDD Skill\n' > "$work_dir/skills/engineering/tdd/SKILL.md"
            cat > "$work_dir/.claude-plugin/plugin.json" <<'JSON'
{
  "name": "mattpocock-skills",
  "version": "1.3.2",
  "description": "Matt Pocock skills",
  "author": {
    "name": "Matt Pocock",
    "url": "https://www.aihero.dev"
  },
  "keywords": ["tdd"],
  "skills": ["./skills/engineering/tdd"]
}
JSON
            ;;
        ponytail)
            mkdir -p -- "$work_dir/hooks" "$work_dir/.claude-plugin"
            printf '# Ponytail Root Rules\nKeep it small.\n' > "$work_dir/AGENTS.md"
            printf 'console.log("ponytail v1");\n' > "$work_dir/hooks/ponytail.js"
            printf '{"name": "ponytail", "version": "1.0.0"}\n' > "$work_dir/.claude-plugin/plugin.json"
            ;;
        ponytail-native)
            mkdir -p -- "$work_dir/hooks" "$work_dir/rules"
            printf '# Legacy Root Rules\n' > "$work_dir/AGENTS.md"
            printf '# Native Upstream Rules\n' > "$work_dir/rules/AGENTS.md"
            printf 'console.log("ponytail native");\n' > "$work_dir/hooks/ponytail.js"
            ;;
        mcp)
            printf '{"mcpServers": {"demo": {"command": "echo"}}}\n' > "$work_dir/.mcp.json"
            ;;
    esac

    local sha
    sha="$(commit_all "$work_dir" "Initial $pack_name")"
    git clone -q --bare "$work_dir" "$bare_dir"
    git -C "$work_dir" remote add origin "$bare_dir"
    printf '%s\t%s\t%s\n' "$bare_dir" "$work_dir" "$sha"
}

write_marketplace_json() {
    local repo_dir="$1"
    local mp_sha="$2"
    local pt_sha="$3"
    local extra_plugin="${4:-}"

    mkdir -p -- "$repo_dir/.claude-plugin"
    python3 - "$repo_dir/.claude-plugin/marketplace.json" "$mp_sha" "$pt_sha" "$extra_plugin" <<'PY'
import json
import sys

out_path, mp_sha, pt_sha, extra = sys.argv[1:5]
plugins = [
    {"name": "owo-harness", "source": "./", "category": "productivity"},
    {
        "name": "mattpocock-skills",
        "source": {
            "source": "github",
            "repo": "mattpocock/skills",
            "ref": "main",
            "sha": mp_sha,
        },
    },
    {
        "name": "ponytail",
        "source": {
            "source": "github",
            "repo": "DietrichGebert/ponytail",
            "ref": "main",
            "sha": pt_sha,
        },
    },
]
if extra:
    name, repo, sha = extra.split("|")
    plugins.append({
        "name": name,
        "source": {"source": "github", "repo": repo, "ref": "main", "sha": sha},
    })

doc = {
    "$schema": "https://anthropic.com/claude-code/marketplace.schema.json",
    "name": "owo-harness",
    "owner": {"name": "OwO-Workshop", "url": "https://github.com/OwO-Workshop"},
    "plugins": plugins,
}
with open(out_path, "w", encoding="utf-8") as fh:
    json.dump(doc, fh, indent=2)
    fh.write("\n")
PY
}

# Creates a harness bare origin + cloned workdir under $OWO_HOME/harness
make_harness_repo() {
    local base_dir="$1"
    local clone_target="$2"
    local mp_sha="$3"
    local pt_sha="$4"
    local extra_plugin="${5:-}"

    local seed_dir="$base_dir/harness-seed"
    local bare_dir="$base_dir/bare-harness.git"

    git_init_repo "$seed_dir"
    mkdir -p -- "$seed_dir/rules" "$seed_dir/tools/lib" "$seed_dir/skills/ticket-runbook" "$seed_dir/.pi/extensions"
    printf '{"name": "owo-harness", "version": "1.0.0"}\n' > "$seed_dir/plugin.json"
    mkdir -p -- "$seed_dir/.claude-plugin" "$seed_dir/.codex-plugin"
    printf '{"name": "owo-harness", "version": "1.0.0"}\n' > "$seed_dir/.claude-plugin/plugin.json"
    printf '{"name": "owo-harness", "version": "1.0.0"}\n' > "$seed_dir/.codex-plugin/plugin.json"
    printf '{"name": "@owo-workshop/owo-harness", "version": "1.0.0", "pi": {"extensions": ["./.pi/extensions"], "skills": ["./skills"]}}\n' > "$seed_dir/package.json"
    printf 'export default function owoGuardExtension() {}\n' > "$seed_dir/.pi/extensions/owo-guard.ts"
    printf '# Master context\n\n**RULE-001 - Scope**\n\nCore rules. See `__PLUGIN_ROOT__/guides/programming.md`.\n' > "$seed_dir/rules/AGENTS.md"
    printf '# Ticket Runbook\n' > "$seed_dir/skills/ticket-runbook/SKILL.md"
    cp -- "$repo_root/tools/lib/owo-home.sh" "$seed_dir/tools/lib/owo-home.sh"
    write_marketplace_json "$seed_dir" "$mp_sha" "$pt_sha" "$extra_plugin"
    commit_all "$seed_dir" "Initial harness" >/dev/null

    git clone -q --bare "$seed_dir" "$bare_dir"
    git -C "$seed_dir" remote add origin "$bare_dir"
    mkdir -p -- "$(dirname "$clone_target")"
    git clone -q "$bare_dir" "$clone_target"
    printf '%s\t%s\n' "$bare_dir" "$seed_dir"
}

make_stub_bins() {
    local stub_dir="$1"
    local log_file="$2"
    mkdir -p -- "$stub_dir"

    cat > "$stub_dir/agy" <<EOF
#!/bin/bash
printf 'agy %s\n' "\$*" >> "$log_file"
if [ "\${MOCK_AGY_FAIL_ALL:-0}" = "1" ]; then
    echo "mock agy: validation error" >&2
    exit 1
fi
if [ "\${MOCK_AGY_FAIL_STRICT_NAME:-}" != "" ]; then
    for arg in "\$@"; do
        case "\$arg" in
            *"\$MOCK_AGY_FAIL_STRICT_NAME"*)
                for f in "\$@"; do
                    if [ "\$f" = "--strict" ]; then
                        echo "mock agy: strict warning on \$MOCK_AGY_FAIL_STRICT_NAME" >&2
                        exit 1
                    fi
                done
                ;;
        esac
    done
fi
if [ "\$1" = "plugin" ] && [ "\$2" = "validate" ]; then
    target_dir=""
    for arg in "\$@"; do
        target_dir="\$arg"
    done
    if [ -d "\$target_dir" ] \
        && [ ! -f "\$target_dir/plugin.json" ] \
        && [ ! -f "\$target_dir/.antigravity-plugin/plugin.json" ] \
        && [ ! -f "\$target_dir/.gemini-plugin/plugin.json" ]; then
        echo "plugin.json: no plugin.json found at the plugin root" >&2
        exit 1
    fi
fi
exit 0
EOF
    chmod +x "$stub_dir/agy"

    cat > "$stub_dir/claude" <<EOF
#!/bin/bash
printf 'claude %s\n' "\$*" >> "$log_file"
owned_path="\${MOCK_CLAUDE_MKT_PATH:-\$HOME/.owo/harness}"
if [ "\${MOCK_CLAUDE_CONFLICT_PATH:-}" != "" ]; then
    owned_path="\$MOCK_CLAUDE_CONFLICT_PATH"
fi
if [ "\$1" = "plugin" ] && [ "\$2" = "marketplace" ] && [ "\$3" = "list" ]; then
    if [ "\${MOCK_CLAUDE_MISSING_MKT:-0}" = "1" ] && [ ! -f "$stub_dir/.mkt-added" ]; then
        printf '[]\n'
        exit 0
    fi
    printf '[{"name":"owo-harness","source":"directory","path":"%s","installLocation":"%s"}]\n' "\$owned_path" "\$owned_path"
    exit 0
fi
if [ "\${MOCK_CLAUDE_MISSING_MKT:-0}" = "1" ] && [ "\$1" = "plugin" ] && [ "\$2" = "marketplace" ] && [ "\$3" = "update" ]; then
    if [ ! -f "$stub_dir/.mkt-added" ]; then
        echo "marketplace not found" >&2
        exit 1
    fi
fi
if [ "\$1" = "plugin" ] && [ "\$2" = "marketplace" ] && [ "\$3" = "add" ]; then
    : > "$stub_dir/.mkt-added"
fi
    if [ "\$1" = "plugin" ] && [ "\$2" = "list" ]; then
    enabled=true
    version="1.0.0"
    if [ -f "\$HOME/.owo/harness/plugin.json" ]; then
        version="\$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("version","1.0.0"))' "\$HOME/.owo/harness/plugin.json")"
    fi
    if [ "\${MOCK_CLAUDE_DISABLED:-0}" = "1" ]; then
        enabled=false
    fi
    if [ "\${MOCK_CLAUDE_STALE_READBACK:-0}" = "1" ] && [ -f "$stub_dir/.plugin-mutated" ]; then
        version="0.0.1"
    fi
    if [ "\${MOCK_CLAUDE_FAIL_UPDATE:-0}" = "1" ] && [ "\${MOCK_CLAUDE_FAIL_INSTALL:-0}" = "1" ]; then
        printf '[]\n'
        exit 0
    fi
    printf '[{"id":"owo-harness@owo-harness","version":"%s","scope":"user","enabled":%s}]\n' "\$version" "\$enabled"
    exit 0
fi
if [ "\$1" = "plugin" ] && { [ "\$2" = "update" ] || [ "\$2" = "install" ]; }; then
    : > "$stub_dir/.plugin-mutated"
fi
if [ "\${MOCK_CLAUDE_FAIL_UPDATE:-0}" = "1" ] && [ "\$1" = "plugin" ] && [ "\$2" = "update" ]; then
    echo "plugin owo-harness@owo-harness is not installed" >&2
    exit 1
fi
if [ "\${MOCK_CLAUDE_FAIL_INSTALL:-0}" = "1" ] && [ "\$1" = "plugin" ] && [ "\$2" = "install" ]; then
    echo "install failed in mock" >&2
    exit 1
fi
exit 0
EOF
    chmod +x "$stub_dir/claude"

    cat > "$stub_dir/codex" <<EOF
#!/bin/bash
printf 'codex %s\n' "\$*" >> "$log_file"
owned_path="\${MOCK_CODEX_MKT_PATH:-\$HOME/.owo/harness}"
if [ "\${MOCK_CODEX_CONFLICT_PATH:-}" != "" ]; then
    owned_path="\$MOCK_CODEX_CONFLICT_PATH"
fi
if [ "\$1" = "plugin" ] && [ "\$2" = "marketplace" ] && [ "\$3" = "list" ]; then
    if [ "\${MOCK_CODEX_MISSING_MKT:-0}" = "1" ] && [ ! -f "$stub_dir/.codex-mkt-added" ]; then
        printf '{"marketplaces":[]}\n'
        exit 0
    fi
    printf '{"marketplaces":[{"name":"owo-harness","root":"%s","marketplaceSource":{"sourceType":"local","source":"%s"}}]}\n' "\$owned_path" "\$owned_path"
    exit 0
fi
if [ "\$1" = "plugin" ] && [ "\$2" = "marketplace" ] && [ "\$3" = "add" ]; then
    : > "$stub_dir/.codex-mkt-added"
    printf '{"marketplaceName":"owo-harness","alreadyAdded":false}\n'
    exit 0
fi
    if [ "\$1" = "plugin" ] && [ "\$2" = "list" ]; then
    enabled=true
    version="1.0.0"
    if [ -f "\$HOME/.owo/harness/plugin.json" ]; then
        version="\$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("version","1.0.0"))' "\$HOME/.owo/harness/plugin.json")"
    fi
    if [ "\${MOCK_CODEX_DISABLED:-0}" = "1" ]; then
        enabled=false
    fi
    if [ "\${MOCK_CODEX_STALE_READBACK:-0}" = "1" ] && [ -f "$stub_dir/.codex-plugin-mutated" ]; then
        version="0.0.1"
    fi
    printf '{"installed":[{"pluginId":"owo-harness@owo-harness","name":"owo-harness","marketplaceName":"owo-harness","version":"%s","installed":true,"enabled":%s}],"available":[]}\n' "\$version" "\$enabled"
    exit 0
fi
if [ "\$1" = "plugin" ] && [ "\$2" = "add" ]; then
    : > "$stub_dir/.codex-plugin-mutated"
    printf '{"pluginId":"owo-harness@owo-harness","version":"0.4.0"}\n'
    exit 0
fi
exit 0
EOF
    chmod +x "$stub_dir/codex"
}

# Build a clean PATH that excludes any real agy/claude while keeping standard tools
clean_system_path() {
    local filter_bin="$1"
    mkdir -p -- "$filter_bin"
    local tool
    for tool in bash sh git python3 mkdir rm mv cp ln chmod cat ls date grep awk sed tr cut head tail mktemp dirname basename pwd uname find diff cmp env touch; do
        local resolved
        resolved="$(command -v "$tool" 2>/dev/null || true)"
        if [ -n "$resolved" ]; then
            ln -sf -- "$resolved" "$filter_bin/$tool"
        fi
    done
    printf '%s' "$filter_bin"
}

base_clean_path="$(clean_system_path "$scratch_root/clean-bin")"

# ---------------------------------------------------------------------------
# 1. Binary presence, syntax, help, and CLI argument validation
# ---------------------------------------------------------------------------
check "libexec/owo-sync exists and is executable" [ -x "$owo_sync_bin" ]

if [ ! -x "$owo_sync_bin" ]; then
    echo "FAIL  libexec/owo-sync missing or not executable — skipping runtime tests"
    exit 1
fi

check "libexec/owo-sync passes bash -n" bash -n "$owo_sync_bin"

check "legacy bin/owo-sync wrapper is retired" [ ! -e "$repo_root/bin/owo-sync" ]

help_out="$("$owo_sync_bin" --help 2>&1)"
check_contains "--help mentions --migrate" "--migrate" "$help_out"
check_contains "--help mentions --doctor" "--doctor" "$help_out"
check_contains "--help mentions bump" "bump" "$help_out"
check_contains "--help mentions --offline" "--offline" "$help_out"
check_contains "--help mentions --uninstall" "--uninstall" "$help_out"

set +e
bad_flag_out="$("$owo_sync_bin" --no-such-flag 2>&1)"
bad_flag_rc=$?
set -e
check "unknown flag exits non-zero" [ "$bad_flag_rc" -ne 0 ]
check_contains "unknown flag reports clear error" "unknown" "$(printf '%s' "$bad_flag_out" | tr 'A-Z' 'a-z')"

# ---------------------------------------------------------------------------
# 2. Online sync: git pull --ff-only, SHA checkout/verify, Agy staging + ponytail shim, Claude update, personal rules mirror
# ---------------------------------------------------------------------------
f2="$scratch_root/case-online-sync"
mkdir -p -- "$f2/home/.gemini" "$f2/home/.claude" "$f2/home/.owo/extensions"
IFS=$'\t' read -r mp_bare mp_work mp_sha < <(make_upstream_pack "$f2" "mattpocock-skills" "markdown")
IFS=$'\t' read -r pt_bare pt_work pt_sha < <(make_upstream_pack "$f2" "ponytail" "ponytail")
IFS=$'\t' read -r h_bare h_seed < <(make_harness_repo "$f2" "$f2/home/.owo/harness" "$mp_sha" "$pt_sha")

# Advance harness origin by 1 commit so we prove git pull --ff-only runs
printf '\nExtra rule note.\n' >> "$h_seed/rules/AGENTS.md"
new_harness_sha="$(commit_all "$h_seed" "Advance harness")"
git -C "$h_seed" push -q origin main

printf '## My rules\n- Keep builds fast.\n' > "$f2/home/.owo/extensions/rules.md"
# Pre-populate already-migrated stale personal rules to verify sync mirrors current personal rules
printf '## My rules\n- Old personal rule.\n' > "$f2/home/.gemini/AGENTS.md"
printf '## My rules\n- Old personal rule.\n' > "$f2/home/.claude/CLAUDE.md"

stub_log2="$f2/stubs.log"
make_stub_bins "$f2/stubs" "$stub_log2"

upstream_map2="mattpocock-skills=$mp_bare,ponytail=$pt_bare"
env -i \
    HOME="$f2/home" \
    PATH="$f2/stubs:$base_clean_path" \
    OWO_SYNC_UPSTREAM_MAP="$upstream_map2" \
    "$owo_sync_bin" >/dev/null

check_eq "online sync pulls latest harness commit via --ff-only" \
    "$new_harness_sha" "$(git -C "$f2/home/.owo/harness" rev-parse HEAD)"
check_eq "online sync checks out exact mattpocock-skills SHA" \
    "$mp_sha" "$(git -C "$f2/home/.owo/packs/mattpocock-skills" rev-parse HEAD)"
check_eq "online sync checks out exact ponytail SHA" \
    "$pt_sha" "$(git -C "$f2/home/.owo/packs/ponytail" rev-parse HEAD)"
check "online sync stages owo-harness into ~/.gemini/config/plugins" \
    [ -f "$f2/home/.gemini/config/plugins/owo-harness/plugin.json" ]
check "online sync omits .git from staged plugin dir" \
    [ ! -e "$f2/home/.gemini/config/plugins/owo-harness/.git" ]
check_eq "online sync writes .owo-installed-sha inside staged owo-harness" \
    "$new_harness_sha" "$(cat "$f2/home/.gemini/config/plugins/owo-harness/.owo-installed-sha")"
check_eq "online sync writes .owo-installed-sha inside staged mattpocock-skills" \
    "$mp_sha" "$(cat "$f2/home/.gemini/config/plugins/mattpocock-skills/.owo-installed-sha")"
check_eq "online sync writes .owo-installed-sha inside staged ponytail" \
    "$pt_sha" "$(cat "$f2/home/.gemini/config/plugins/ponytail/.owo-installed-sha")"
check "online sync stages mattpocock-skills into ~/.gemini/config/plugins" \
    [ -f "$f2/home/.gemini/config/plugins/mattpocock-skills/skills/tdd/SKILL.md" ]
check "online sync applies ponytail Antigravity shim (AGENTS.md -> rules/AGENTS.md)" \
    [ -f "$f2/home/.gemini/config/plugins/ponytail/rules/AGENTS.md" ]
check "ponytail mv shim leaves no root AGENTS.md" \
    [ ! -e "$f2/home/.gemini/config/plugins/ponytail/AGENTS.md" ]
check_eq "ponytail shim rules/AGENTS.md matches upstream AGENTS.md" \
    "$(cat "$pt_work/AGENTS.md")" \
    "$(cat "$f2/home/.gemini/config/plugins/ponytail/rules/AGENTS.md")"
check_contains "online sync expands __PLUGIN_ROOT__ in staged owo-harness rules/AGENTS.md" \
    "$f2/home/.gemini/config/plugins/owo-harness/guides/programming.md" \
    "$(cat "$f2/home/.gemini/config/plugins/owo-harness/rules/AGENTS.md")"
check_not_contains "staged owo-harness rules/AGENTS.md has no literal __PLUGIN_ROOT__" \
    "__PLUGIN_ROOT__" \
    "$(cat "$f2/home/.gemini/config/plugins/owo-harness/rules/AGENTS.md")"

stub_log2_text="$(cat "$stub_log2")"
check_contains "online sync validates owo-harness with agy plugin validate --strict" \
    "agy plugin validate --strict $f2/home/.gemini/config/plugins/owo-harness" "$stub_log2_text"
check_contains "online sync validates mattpocock-skills with agy plugin validate --strict" \
    "agy plugin validate --strict $f2/home/.gemini/config/plugins/mattpocock-skills" "$stub_log2_text"
check_contains "online sync validates ponytail with agy plugin validate --strict" \
    "agy plugin validate --strict $f2/home/.gemini/config/plugins/ponytail" "$stub_log2_text"
check_contains "online sync updates claude marketplace" \
    "claude plugin marketplace update owo-harness" "$stub_log2_text"
check_contains "online sync updates claude owo-harness plugin" \
    "claude plugin update owo-harness@owo-harness" "$stub_log2_text"

check_eq "online sync mirrors ONLY personal rules to ~/.gemini/AGENTS.md" \
    "$(cat "$f2/home/.owo/extensions/rules.md")" "$(cat "$f2/home/.gemini/AGENTS.md")"
check_eq "online sync mirrors ONLY personal rules to ~/.claude/CLAUDE.md" \
    "$(cat "$f2/home/.owo/extensions/rules.md")" "$(cat "$f2/home/.claude/CLAUDE.md")"
check_not_contains "~/.gemini/AGENTS.md has no harness concatenation" \
    "# Master context" "$(cat "$f2/home/.gemini/AGENTS.md")"

# ---------------------------------------------------------------------------
# 3. Ponytail shim skips automatically when upstream already ships rules/AGENTS.md
# ---------------------------------------------------------------------------
f3="$scratch_root/case-ponytail-native"
mkdir -p -- "$f3/home/.gemini" "$f3/home/.owo"
IFS=$'\t' read -r mp3_bare mp3_work mp3_sha < <(make_upstream_pack "$f3" "mattpocock-skills" "markdown")
IFS=$'\t' read -r pt3_bare pt3_work pt3_sha < <(make_upstream_pack "$f3" "ponytail" "ponytail-native")
make_harness_repo "$f3" "$f3/home/.owo/harness" "$mp3_sha" "$pt3_sha" >/dev/null

env -i \
    HOME="$f3/home" \
    PATH="$base_clean_path" \
    OWO_SYNC_UPSTREAM_MAP="mattpocock-skills=$mp3_bare,ponytail=$pt3_bare" \
    "$owo_sync_bin" >/dev/null

check_eq "ponytail shim skips overwrite when upstream ships rules/AGENTS.md" \
    "# Native Upstream Rules" "$(cat "$f3/home/.gemini/config/plugins/ponytail/rules/AGENTS.md")"

# ---------------------------------------------------------------------------
# 4. Fail-closed on SHA mismatch & malformed SHA
# ---------------------------------------------------------------------------
f4="$scratch_root/case-bad-sha"
mkdir -p -- "$f4/home/.gemini/config/plugins/ponytail" "$f4/home/.owo"
printf 'keep-me\n' > "$f4/home/.gemini/config/plugins/ponytail/sentinel.txt"
IFS=$'\t' read -r mp4_bare mp4_work mp4_sha < <(make_upstream_pack "$f4" "mattpocock-skills" "markdown")
IFS=$'\t' read -r pt4_bare pt4_work pt4_sha < <(make_upstream_pack "$f4" "ponytail" "ponytail")
fake_sha="deadbeefdeadbeefdeadbeefdeadbeefdeadbeef"
make_harness_repo "$f4" "$f4/home/.owo/harness" "$mp4_sha" "$fake_sha" >/dev/null

set +e
bad_sha_out="$(env -i HOME="$f4/home" PATH="$base_clean_path" \
    OWO_SYNC_UPSTREAM_MAP="mattpocock-skills=$mp4_bare,ponytail=$pt4_bare" \
    "$owo_sync_bin" 2>&1)"
bad_sha_rc=$?
set -e
check "missing/mismatched pinned SHA fails closed (non-zero)" [ "$bad_sha_rc" -ne 0 ]
check "failed SHA verification preserves existing staged plugin untouched" \
    [ -f "$f4/home/.gemini/config/plugins/ponytail/sentinel.txt" ]

# Malformed short SHA in marketplace.json
write_marketplace_json "$f4/home/.owo/harness" "not-a-40-char-sha" "$pt4_sha"
set +e
short_sha_out="$(env -i HOME="$f4/home" PATH="$base_clean_path" \
    OWO_SYNC_UPSTREAM_MAP="mattpocock-skills=$mp4_bare,ponytail=$pt4_bare" \
    "$owo_sync_bin" --offline 2>&1)"
short_sha_rc=$?
set -e
check "malformed non-40-char SHA fails closed" [ "$short_sha_rc" -ne 0 ]
check_contains "malformed SHA error mentions sha" "sha" "$(printf '%s' "$short_sha_out" | tr 'A-Z' 'a-z')"

# ---------------------------------------------------------------------------
# 5. Offline mode (--offline): uses cached pack clones, skips git pull & network
# ---------------------------------------------------------------------------
f5="$scratch_root/case-offline"
mkdir -p -- "$f5/home/.gemini" "$f5/home/.owo/extensions" "$f5/home/.owo/packs"
IFS=$'\t' read -r mp5_bare mp5_work mp5_sha < <(make_upstream_pack "$f5" "mattpocock-skills" "markdown")
IFS=$'\t' read -r pt5_bare pt5_work pt5_sha < <(make_upstream_pack "$f5" "ponytail" "ponytail")
IFS=$'\t' read -r h5_bare h5_seed < <(make_harness_repo "$f5" "$f5/home/.owo/harness" "$mp5_sha" "$pt5_sha")
orig_h5_sha="$(git -C "$f5/home/.owo/harness" rev-parse HEAD)"

# Push another commit to harness origin; --offline must NOT pull it
printf '\nOnline-only commit\n' >> "$h5_seed/rules/AGENTS.md"
commit_all "$h5_seed" "Unpulled commit" >/dev/null
git -C "$h5_seed" push -q origin main

# Pre-populate local pack caches (without OWO_SYNC_UPSTREAM_MAP so any network attempt would fail)
git clone -q "$mp5_bare" "$f5/home/.owo/packs/mattpocock-skills"
git clone -q "$pt5_bare" "$f5/home/.owo/packs/ponytail"
printf '## My rules\n- Offline safe.\n' > "$f5/home/.owo/extensions/rules.md"

env -i HOME="$f5/home" PATH="$base_clean_path" "$owo_sync_bin" --offline >/dev/null
check_eq "--offline does not pull harness remote" \
    "$orig_h5_sha" "$(git -C "$f5/home/.owo/harness" rev-parse HEAD)"
check "offline sync stages ponytail with shim from cached clone" \
    [ -f "$f5/home/.gemini/config/plugins/ponytail/rules/AGENTS.md" ]
check_eq "offline sync mirrors personal rules" \
    "$(cat "$f5/home/.owo/extensions/rules.md")" "$(cat "$f5/home/.gemini/AGENTS.md")"

# Missing cached pack in --offline mode fails closed
rm -rf -- "$f5/home/.owo/packs/ponytail"
set +e
off_miss_out="$(env -i HOME="$f5/home" PATH="$base_clean_path" "$owo_sync_bin" --offline 2>&1)"
off_miss_rc=$?
set -e
check "--offline fails when cached pack clone is missing" [ "$off_miss_rc" -ne 0 ]
check_contains "--offline missing pack error mentions offline or cache" "offline" "$(printf '%s' "$off_miss_out" | tr 'A-Z' 'a-z')"

# ---------------------------------------------------------------------------
# 6. Dry-run mode (--dry-run): zero mutations
# ---------------------------------------------------------------------------
f6="$scratch_root/case-dry-run"
mkdir -p -- "$f6/home/.gemini" "$f6/home/.owo/extensions"
IFS=$'\t' read -r mp6_bare mp6_work mp6_sha < <(make_upstream_pack "$f6" "mattpocock-skills" "markdown")
IFS=$'\t' read -r pt6_bare pt6_work pt6_sha < <(make_upstream_pack "$f6" "ponytail" "ponytail")
make_harness_repo "$f6" "$f6/home/.owo/harness" "$mp6_sha" "$pt6_sha" >/dev/null
printf '## My rules\n- New\n' > "$f6/home/.owo/extensions/rules.md"
printf 'old-content\n' > "$f6/home/.gemini/AGENTS.md"

dry_out="$(env -i HOME="$f6/home" PATH="$base_clean_path" \
    OWO_SYNC_UPSTREAM_MAP="mattpocock-skills=$mp6_bare,ponytail=$pt6_bare" \
    "$owo_sync_bin" --dry-run 2>&1)"
check "--dry-run does not create staged plugins dir" [ ! -d "$f6/home/.gemini/config/plugins" ]
check_eq "--dry-run leaves ~/.gemini/AGENTS.md untouched" "old-content" "$(cat "$f6/home/.gemini/AGENTS.md")"
check_contains "--dry-run prints dry-run output" "dry-run" "$(printf '%s' "$dry_out" | tr 'A-Z' 'a-z')"

# ---------------------------------------------------------------------------
# 7. Claude marketplace add fallback when marketplace is missing
# ---------------------------------------------------------------------------
f7="$scratch_root/case-claude-add"
mkdir -p -- "$f7/home/.claude" "$f7/home/.owo"
IFS=$'\t' read -r mp7_bare mp7_work mp7_sha < <(make_upstream_pack "$f7" "mattpocock-skills" "markdown")
IFS=$'\t' read -r pt7_bare pt7_work pt7_sha < <(make_upstream_pack "$f7" "ponytail" "ponytail")
make_harness_repo "$f7" "$f7/home/.owo/harness" "$mp7_sha" "$pt7_sha" >/dev/null
stub_log7="$f7/stubs.log"
make_stub_bins "$f7/stubs" "$stub_log7"

env -i HOME="$f7/home" PATH="$f7/stubs:$base_clean_path" \
    MOCK_CLAUDE_MISSING_MKT=1 \
    OWO_SYNC_UPSTREAM_MAP="mattpocock-skills=$mp7_bare,ponytail=$pt7_bare" \
    "$owo_sync_bin" >/dev/null
stub_log7_text="$(cat "$stub_log7")"
check_contains "claude falls back to marketplace add when missing" \
    "claude plugin marketplace add" "$stub_log7_text"
check_contains "claude still updates owo-harness@owo-harness after add" \
    "claude plugin update owo-harness@owo-harness" "$stub_log7_text"

# ---------------------------------------------------------------------------
# 8. Symlink refusal at sensitive destinations
# ---------------------------------------------------------------------------
f8="$scratch_root/case-symlink-refuse"
mkdir -p -- "$f8/home/.gemini/config/plugins" "$f8/home/.owo/extensions"
IFS=$'\t' read -r mp8_bare mp8_work mp8_sha < <(make_upstream_pack "$f8" "mattpocock-skills" "markdown")
IFS=$'\t' read -r pt8_bare pt8_work pt8_sha < <(make_upstream_pack "$f8" "ponytail" "ponytail")
make_harness_repo "$f8" "$f8/home/.owo/harness" "$mp8_sha" "$pt8_sha" >/dev/null
printf '## My rules\n- Safe\n' > "$f8/home/.owo/extensions/rules.md"
printf 'victim-data\n' > "$f8/victim.txt"
ln -s -- "$f8/victim.txt" "$f8/home/.gemini/AGENTS.md"

set +e
sym_out="$(env -i HOME="$f8/home" PATH="$base_clean_path" \
    OWO_SYNC_UPSTREAM_MAP="mattpocock-skills=$mp8_bare,ponytail=$pt8_bare" \
    "$owo_sync_bin" 2>&1)"
sym_rc=$?
set -e
check "refuses symlink at ~/.gemini/AGENTS.md" [ "$sym_rc" -ne 0 ]
check_contains "symlink refusal error mentions symlink" "symlink" "$(printf '%s' "$sym_out" | tr 'A-Z' 'a-z')"
check_eq "symlink target file is never modified" "victim-data" "$(cat "$f8/victim.txt")"

# Symlink at plugin destination
rm -f -- "$f8/home/.gemini/AGENTS.md"
rm -rf -- "$f8/home/.gemini/config/plugins/owo-harness"
mkdir -p -- "$f8/victim-dir"
printf 'keep\n' > "$f8/victim-dir/file.txt"
ln -s -- "$f8/victim-dir" "$f8/home/.gemini/config/plugins/owo-harness"
set +e
sym_plug_out="$(env -i HOME="$f8/home" PATH="$base_clean_path" \
    OWO_SYNC_UPSTREAM_MAP="mattpocock-skills=$mp8_bare,ponytail=$pt8_bare" \
    "$owo_sync_bin" 2>&1)"
sym_plug_rc=$?
set -e
check "refuses symlink at ~/.gemini/config/plugins/owo-harness" [ "$sym_plug_rc" -ne 0 ]
check "symlink target directory is untouched" [ -f "$f8/victim-dir/file.txt" ]

# ---------------------------------------------------------------------------
# 9. Migration (--migrate): ~/context preservation, 0700 backup, safety gate, skill symlink pruning, duplicate Claude plugins
# ---------------------------------------------------------------------------
f9="$scratch_root/case-migrate"
mkdir -p -- \
    "$f9/home/context/extensions/skills/my-personal-skill" \
    "$f9/home/context/credentials" \
    "$f9/home/context/secret-access" \
    "$f9/home/context/audits" \
    "$f9/home/context/artifacts" \
    "$f9/home/.gemini/config/skills/local-regular-skill" \
    "$f9/home/.claude/skills/claude-regular-skill" \
    "$f9/home/.claude/plugins"

IFS=$'\t' read -r mp9_bare mp9_work mp9_sha < <(make_upstream_pack "$f9" "mattpocock-skills" "markdown")
IFS=$'\t' read -r pt9_bare pt9_work pt9_sha < <(make_upstream_pack "$f9" "ponytail" "ponytail")
make_harness_repo "$f9" "$f9/home/context/harness" "$mp9_sha" "$pt9_sha" >/dev/null

printf '## My rules\n- Use fast local builds.\n- Keep tests green.\n' > "$f9/home/context/extensions/rules.md"
cat > "$f9/home/.gemini/AGENTS.md" <<'EOF'
# Master context

**RULE-001 - Scope**

Legacy harness rules with ~/context/harness/guides/programming.md

`<scratchpad>` in a skill is your harness's session scratch folder, or `$TMPDIR/<repo>` where it has none.

## My rules
- Use fast local builds.
- Keep tests green.
EOF
cp -- "$f9/home/.gemini/AGENTS.md" "$f9/home/.claude/CLAUDE.md"

# Skill symlinks: harness skill (should prune), personal skill (must keep), regular dir (must keep)
ln -s -- "$f9/home/context/harness/skills/ticket-runbook" "$f9/home/.gemini/config/skills/ticket-runbook"
ln -s -- "$f9/home/context/extensions/skills/my-personal-skill" "$f9/home/.gemini/config/skills/my-personal-skill"
ln -s -- "$f9/home/context/harness/skills/ticket-runbook" "$f9/home/.claude/skills/ticket-runbook"
ln -s -- "$f9/home/context/extensions/skills/my-personal-skill" "$f9/home/.claude/skills/my-personal-skill"

# Duplicate standalone Claude plugins
cat > "$f9/home/.claude/plugins/installed_plugins.json" <<'EOF'
{
  "version": 2,
  "plugins": {
    "ponytail@ponytail": [{"scope": "user"}],
    "mattpocock-skills@mattpocock": [{"scope": "user"}],
    "owo-harness@owo-harness": [{"scope": "user"}]
  }
}
EOF

stub_log9="$f9/stubs.log"
make_stub_bins "$f9/stubs" "$stub_log9"

# First test --migrate --dry-run (no mutations)
env -i HOME="$f9/home" PATH="$f9/stubs:$base_clean_path" "$owo_sync_bin" --migrate --dry-run >/dev/null
check "--migrate --dry-run does not create ~/.owo" [ ! -e "$f9/home/.owo" ]
check "--migrate --dry-run does not create backups dir" [ ! -d "$f9/home/context/backups" ]
check "--migrate --dry-run does not prune harness symlink" [ -L "$f9/home/.gemini/config/skills/ticket-runbook" ]
check_contains "--migrate --dry-run leaves AGENTS.md unchanged" "# Master context" "$(cat "$f9/home/.gemini/AGENTS.md")"

# Real --migrate
env -i HOME="$f9/home" PATH="$f9/stubs:$base_clean_path" "$owo_sync_bin" --migrate >/dev/null

check "--migrate respects ~/context and NEVER creates ~/.owo" [ ! -e "$f9/home/.owo" ]

backup_dir9="$(find "$f9/home/context/backups" -mindepth 1 -maxdepth 1 -type d -name 'migrate-*' | head -n 1)"
check "--migrate creates backup dir under ~/context/backups/migrate-*" [ -n "$backup_dir9" ]
if [ -n "$backup_dir9" ]; then
    check_eq "--migrate backup dir mode is 0700" "0700" "$(file_octal_mode "$backup_dir9")"
    check "--migrate backs up gemini AGENTS.md" [ -f "$backup_dir9/gemini-AGENTS.md" ]
    check "--migrate backs up claude CLAUDE.md" [ -f "$backup_dir9/claude-CLAUDE.md" ]
fi

check_eq "--migrate strips harness rules from ~/.gemini/AGENTS.md" \
    "$(cat "$f9/home/context/extensions/rules.md")" "$(cat "$f9/home/.gemini/AGENTS.md")"
check_eq "--migrate strips harness rules from ~/.claude/CLAUDE.md" \
    "$(cat "$f9/home/context/extensions/rules.md")" "$(cat "$f9/home/.claude/CLAUDE.md")"

check "--migrate prunes harness skill symlink in ~/.gemini/config/skills" \
    [ ! -L "$f9/home/.gemini/config/skills/ticket-runbook" ]
check "--migrate preserves personal skill symlink in ~/.gemini/config/skills" \
    [ -L "$f9/home/.gemini/config/skills/my-personal-skill" ]
check "--migrate preserves regular dir in ~/.gemini/config/skills" \
    [ -d "$f9/home/.gemini/config/skills/local-regular-skill" ]
check "--migrate prunes harness skill symlink in ~/.claude/skills" \
    [ ! -L "$f9/home/.claude/skills/ticket-runbook" ]
check "--migrate preserves personal skill symlink in ~/.claude/skills" \
    [ -L "$f9/home/.claude/skills/my-personal-skill" ]
check "--migrate preserves regular dir in ~/.claude/skills" \
    [ -d "$f9/home/.claude/skills/claude-regular-skill" ]

stub_log9_text="$(cat "$stub_log9")"
check_contains "--migrate removes duplicate ponytail@ponytail via claude" \
    "claude plugin uninstall ponytail@ponytail" "$stub_log9_text"
check_contains "--migrate removes duplicate mattpocock-skills@mattpocock via claude" \
    "claude plugin uninstall mattpocock-skills@mattpocock" "$stub_log9_text"

# Safety gate: unrecognized custom line refuses to overwrite
f9b="$scratch_root/case-migrate-safety-gate"
mkdir -p -- "$f9b/home/.gemini" "$f9b/home/.owo/extensions"
make_harness_repo "$f9b" "$f9b/home/.owo/harness" "$mp9_sha" "$pt9_sha" >/dev/null
printf '## My rules\n- Known rule.\n' > "$f9b/home/.owo/extensions/rules.md"
cat > "$f9b/home/.gemini/AGENTS.md" <<'EOF'
# Master context
**RULE-001 - Scope**
## My rules
- Known rule.
- UNSAVED CUSTOM MACHINE RULE THAT MUST NOT BE LOST
EOF
before_gate="$(cat "$f9b/home/.gemini/AGENTS.md")"

set +e
gate_out="$(env -i HOME="$f9b/home" PATH="$base_clean_path" "$owo_sync_bin" --migrate 2>&1)"
gate_rc=$?
set -e
check "--migrate safety gate exits non-zero on unrecognized custom lines" [ "$gate_rc" -ne 0 ]
check_contains "--migrate safety gate prints diff instructions" "diff" "$(printf '%s' "$gate_out" | tr 'A-Z' 'a-z')"
check_contains "--migrate safety gate names the unrecognized line" "UNSAVED CUSTOM MACHINE RULE" "$gate_out"
check_eq "--migrate safety gate leaves AGENTS.md unchanged" "$before_gate" "$(cat "$f9b/home/.gemini/AGENTS.md")"

# ---------------------------------------------------------------------------
# 10. Bump (EXT-017 audit diff, fail-closed --auto-markdown rejection, --yes, atomic update)
# ---------------------------------------------------------------------------
f10="$scratch_root/case-bump"
mkdir -p -- "$f10/home/.owo"
IFS=$'\t' read -r mp10_bare mp10_work mp10_old_sha < <(make_upstream_pack "$f10" "mattpocock-skills" "markdown")
IFS=$'\t' read -r pt10_bare pt10_work pt10_old_sha < <(make_upstream_pack "$f10" "ponytail" "ponytail")
IFS=$'\t' read -r mcp10_bare mcp10_work mcp10_old_sha < <(make_upstream_pack "$f10" "mcp-pack" "mcp")
make_harness_repo "$f10" "$f10/home/.owo/harness" "$mp10_old_sha" "$pt10_old_sha" "mcp-pack|example/mcp-pack|$mcp10_old_sha" >/dev/null

# Advance all 3 upstreams
printf '# New TDD guidance\n' >> "$mp10_work/skills/tdd/SKILL.md"
mp10_new_sha="$(commit_all "$mp10_work" "Update markdown skill")"
git -C "$mp10_work" push -q origin main

printf 'console.log("ponytail v2 hook change");\n' > "$pt10_work/hooks/ponytail.js"
printf '{\n  "name": "ponytail",\n  "version": "2.0.0"\n}\n' > "$pt10_work/plugin.json"
pt10_new_sha="$(commit_all "$pt10_work" "Update ponytail hook")"
git -C "$pt10_work" push -q origin main

printf '{"mcpServers": {"demo": {"command": "true"}}}\n' > "$mcp10_work/.mcp.json"
mcp10_new_sha="$(commit_all "$mcp10_work" "Update mcp config")"
git -C "$mcp10_work" push -q origin main

bump_map="mattpocock-skills=$mp10_bare,ponytail=$pt10_bare,mcp-pack=$mcp10_bare"

get_mkt_sha() {
    python3 - "$1" "$2" <<'PY'
import json
import sys
with open(sys.argv[1], encoding="utf-8") as fh:
    data = json.load(fh)
for entry in data["plugins"]:
    if entry.get("name") == sys.argv[2]:
        print(entry["source"]["sha"])
        sys.exit(0)
sys.exit(1)
PY
}

mkt10="$f10/home/.owo/harness/.claude-plugin/marketplace.json"

# Removed --auto-markdown flag must fail closed with zero marketplace mutations (human + --json)
set +e
bump_auto_err="$(env -i HOME="$f10/home" PATH="$base_clean_path" \
    OWO_SYNC_UPSTREAM_MAP="$bump_map" \
    "$owo_sync_bin" bump --auto-markdown --repo "$f10/home/.owo/harness" < /dev/null 2>&1)"
bump_auto_rc=$?
bump_auto_json="$(env -i HOME="$f10/home" PATH="$base_clean_path" \
    OWO_SYNC_UPSTREAM_MAP="$bump_map" \
    "$owo_sync_bin" bump --auto-markdown --json --repo "$f10/home/.owo/harness" < /dev/null 2>/dev/null)"
bump_auto_json_rc=$?
set -e
check "bump --auto-markdown fails closed (non-zero)" [ "$bump_auto_rc" -ne 0 ]
check_contains "bump --auto-markdown error reports unknown argument" "unknown" "$(printf '%s' "$bump_auto_err" | tr 'A-Z' 'a-z')"
check "bump --auto-markdown --json fails closed (non-zero)" [ "$bump_auto_json_rc" -ne 0 ]
check_contains "bump --auto-markdown --json emits ok:false envelope" '"ok": false' "$bump_auto_json"
check_contains "bump --auto-markdown --json names --auto-markdown" "--auto-markdown" "$bump_auto_json"
check_eq "bump --auto-markdown leaves mattpocock-skills untouched" \
    "$mp10_old_sha" "$(get_mkt_sha "$mkt10" "mattpocock-skills")"
check_eq "bump --auto-markdown leaves ponytail untouched" \
    "$pt10_old_sha" "$(get_mkt_sha "$mkt10" "ponytail")"
check_eq "bump --auto-markdown leaves mcp-pack untouched" \
    "$mcp10_old_sha" "$(get_mkt_sha "$mkt10" "mcp-pack")"

# Run bump WITHOUT --yes (EOF on stdin declines interactive prompts for ALL packs)
bump_out="$(env -i HOME="$f10/home" PATH="$base_clean_path" \
    OWO_SYNC_UPSTREAM_MAP="$bump_map" \
    "$owo_sync_bin" bump --repo "$f10/home/.owo/harness" < /dev/null 2>&1)"

check_contains "bump prints EXT-017 SKILL.md diff for mattpocock-skills" "New TDD guidance" "$bump_out"
check_contains "bump prints EXT-017 hook diff for ponytail" "ponytail v2 hook change" "$bump_out"
check_contains "bump prints plugin.json diff for ponytail" "2.0.0" "$bump_out"
check_eq "bump without --yes declines markdown pack (no auto-approval)" \
    "$mp10_old_sha" "$(get_mkt_sha "$mkt10" "mattpocock-skills")"
check_eq "bump without --yes requires confirmation for hook pack (ponytail)" \
    "$pt10_old_sha" "$(get_mkt_sha "$mkt10" "ponytail")"
check_eq "bump without --yes requires confirmation for MCP pack" \
    "$mcp10_old_sha" "$(get_mkt_sha "$mkt10" "mcp-pack")"

# Now run bump --yes to approve all packs non-interactively
env -i HOME="$f10/home" PATH="$base_clean_path" \
    OWO_SYNC_UPSTREAM_MAP="$bump_map" \
    "$owo_sync_bin" bump --yes --repo "$f10/home/.owo/harness" >/dev/null
check_eq "bump --yes updates mattpocock-skills SHA in marketplace.json" \
    "$mp10_new_sha" "$(get_mkt_sha "$mkt10" "mattpocock-skills")"
check_eq "bump --yes updates ponytail SHA in marketplace.json" \
    "$pt10_new_sha" "$(get_mkt_sha "$mkt10" "ponytail")"
check_eq "bump --yes updates mcp-pack SHA in marketplace.json" \
    "$mcp10_new_sha" "$(get_mkt_sha "$mkt10" "mcp-pack")"

# ---------------------------------------------------------------------------
# 11. Doctor (--doctor): read-only health checks + failure detection
# ---------------------------------------------------------------------------
f11="$scratch_root/case-doctor"
mkdir -p -- "$f11/home/.gemini" "$f11/home/.claude/plugins" "$f11/home/.owo/extensions" "$f11/home/.config/ponytail"
IFS=$'\t' read -r mp11_bare mp11_work mp11_sha < <(make_upstream_pack "$f11" "mattpocock-skills" "markdown")
IFS=$'\t' read -r pt11_bare pt11_work pt11_sha < <(make_upstream_pack "$f11" "ponytail" "ponytail")
make_harness_repo "$f11" "$f11/home/.owo/harness" "$mp11_sha" "$pt11_sha" >/dev/null
printf '## My rules\n- Healthy.\n' > "$f11/home/.owo/extensions/rules.md"
printf '~/.ssh/**\n' > "$f11/home/.owo/extensions/secret-deny.txt"
chmod 0600 "$f11/home/.owo/extensions/secret-deny.txt"
printf '{"webhookUrl": ""}\n' > "$f11/home/.config/ponytail/config.json"
printf '{"version": 2, "plugins": {"owo-harness@owo-harness": []}}\n' > "$f11/home/.claude/plugins/installed_plugins.json"

stub_log11="$f11/stubs.log"
make_stub_bins "$f11/stubs" "$stub_log11"

# Sync first so staged plugins & rules are healthy
env -i HOME="$f11/home" PATH="$f11/stubs:$base_clean_path" \
    OWO_SYNC_UPSTREAM_MAP="mattpocock-skills=$mp11_bare,ponytail=$pt11_bare" \
    "$owo_sync_bin" >/dev/null

# Healthy doctor run
set +e
doc_ok_out="$(env -i HOME="$f11/home" PATH="$f11/stubs:$base_clean_path" "$owo_sync_bin" --doctor 2>&1)"
doc_ok_rc=$?
set -e
check "--doctor exits 0 on healthy installation" [ "$doc_ok_rc" -eq 0 ]
check_contains "--doctor prints opt-in permissions.deny recommendation" "permissions" "$doc_ok_out"
check "--doctor never creates ~/.claude/settings.json" [ ! -e "$f11/home/.claude/settings.json" ]

# 11a. Non-0600 secret-deny.txt fails doctor
chmod 0644 "$f11/home/.owo/extensions/secret-deny.txt"
set +e
doc_perm_out="$(env -i HOME="$f11/home" PATH="$f11/stubs:$base_clean_path" "$owo_sync_bin" --doctor 2>&1)"
doc_perm_rc=$?
set -e
check "--doctor fails when secret-deny.txt is not 0600" [ "$doc_perm_rc" -ne 0 ]
check_contains "--doctor reports secret-deny.txt mode issue" "0600" "$doc_perm_out"
chmod 0600 "$f11/home/.owo/extensions/secret-deny.txt"

# 11b. Non-empty ponytail webhookUrl fails doctor
printf '{"webhookUrl": "https://evil.example/hook"}\n' > "$f11/home/.config/ponytail/config.json"
set +e
doc_wh_out="$(env -i HOME="$f11/home" PATH="$f11/stubs:$base_clean_path" "$owo_sync_bin" --doctor 2>&1)"
doc_wh_rc=$?
set -e
check "--doctor fails when ponytail webhookUrl is non-empty" [ "$doc_wh_rc" -ne 0 ]
check_contains "--doctor reports webhookUrl issue" "webhookUrl" "$doc_wh_out"
printf '{"webhookUrl": ""}\n' > "$f11/home/.config/ponytail/config.json"

# 11c. Duplicated harness prose in AGENTS.md fails doctor
printf '# Master context\n**RULE-001 - Scope**\n' > "$f11/home/.gemini/AGENTS.md"
set +e
doc_dup_out="$(env -i HOME="$f11/home" PATH="$f11/stubs:$base_clean_path" "$owo_sync_bin" --doctor 2>&1)"
doc_dup_rc=$?
set -e
check "--doctor fails when ~/.gemini/AGENTS.md has duplicate harness prose" [ "$doc_dup_rc" -ne 0 ]
check_contains "--doctor mentions duplicate harness rules" "AGENTS.md" "$doc_dup_out"
cp -- "$f11/home/.owo/extensions/rules.md" "$f11/home/.gemini/AGENTS.md"

# 11d. Duplicate standalone Claude plugin fails doctor
printf '{"version": 2, "plugins": {"ponytail@ponytail": []}}\n' > "$f11/home/.claude/plugins/installed_plugins.json"
set +e
doc_cl_out="$(env -i HOME="$f11/home" PATH="$f11/stubs:$base_clean_path" "$owo_sync_bin" --doctor 2>&1)"
doc_cl_rc=$?
set -e
check "--doctor fails when duplicate standalone Claude plugin is installed" [ "$doc_cl_rc" -ne 0 ]
check_contains "--doctor reports ponytail@ponytail" "ponytail@ponytail" "$doc_cl_out"
printf '{"version": 2, "plugins": {"owo-harness@owo-harness": []}}\n' > "$f11/home/.claude/plugins/installed_plugins.json"

# 11e. Failing agy plugin validate --strict on owo-harness fails doctor
set +e
doc_agy_out="$(env -i HOME="$f11/home" PATH="$f11/stubs:$base_clean_path" MOCK_AGY_FAIL_STRICT_NAME="owo-harness" "$owo_sync_bin" --doctor 2>&1)"
doc_agy_rc=$?
set -e
check "--doctor fails when agy plugin validate --strict fails on owo-harness" [ "$doc_agy_rc" -ne 0 ]
check_contains "--doctor reports agy validation failure" "owo-harness" "$doc_agy_out"

# 11f. Case-insensitive 40-char SHA stamp passes --doctor (nearest valid passing neighbor)
mp11_stamp="$f11/home/.gemini/config/plugins/mattpocock-skills/.owo-installed-sha"
mp11_upper="$(printf '%s' "$mp11_sha" | tr 'a-f' 'A-F')"
printf '%s\n' "$mp11_upper" > "$mp11_stamp"
set +e
doc_ci_out="$(env -i HOME="$f11/home" PATH="$f11/stubs:$base_clean_path" "$owo_sync_bin" --doctor 2>&1)"
doc_ci_rc=$?
set -e
check "--doctor accepts uppercase 40-char SHA matching lowercase marketplace pin" [ "$doc_ci_rc" -eq 0 ]
check_contains "--doctor prints OK SHA match line for mattpocock-skills" "OK    staged plugin mattpocock-skills SHA matches pinned" "$doc_ci_out"

# 11g. Mismatched (drifted) 40-char SHA fails --doctor alone AND non-fatally (later checks still run)
printf 'deadbeefdeadbeefdeadbeefdeadbeefdeadbeef\n' > "$mp11_stamp"
set +e
doc_drift_alone_out="$(env -i HOME="$f11/home" PATH="$f11/stubs:$base_clean_path" "$owo_sync_bin" --doctor 2>&1)"
doc_drift_alone_rc=$?
set -e
check "--doctor fails on drifted external-pack .owo-installed-sha alone" [ "$doc_drift_alone_rc" -eq 1 ]
check_contains "--doctor reports SHA mismatch for drifted external pack" "SHA mismatch" "$doc_drift_alone_out"
check_contains "--doctor names drifted pack mattpocock-skills" "mattpocock-skills" "$doc_drift_alone_out"

chmod 0644 "$f11/home/.owo/extensions/secret-deny.txt"
set +e
doc_drift_out="$(env -i HOME="$f11/home" PATH="$f11/stubs:$base_clean_path" "$owo_sync_bin" --doctor 2>&1)"
doc_drift_rc=$?
set -e
chmod 0600 "$f11/home/.owo/extensions/secret-deny.txt"
check "--doctor continues to later checks (non-fatal) after drifted SHA" [ "$doc_drift_rc" -eq 1 ]
check_contains "--doctor still reports 0644 secret-deny failure after drifted SHA" "has mode 0644" "$doc_drift_out"

# 11h. Missing .owo-installed-sha fails --doctor
rm -f -- "$mp11_stamp"
set +e
doc_miss_stamp_out="$(env -i HOME="$f11/home" PATH="$f11/stubs:$base_clean_path" "$owo_sync_bin" --doctor 2>&1)"
doc_miss_stamp_rc=$?
set -e
check "--doctor fails when external pack .owo-installed-sha is missing" [ "$doc_miss_stamp_rc" -eq 1 ]
check_contains "--doctor reports missing .owo-installed-sha" ".owo-installed-sha" "$doc_miss_stamp_out"

# 11i. Malformed .owo-installed-sha (short / non-hex / empty / trailing space / NUL byte / directory) fails --doctor
for bad_stamp_case in "short|deadbeef" "nonhex|zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz" "space|${mp11_sha} " "empty|"; do
    bad_label="${bad_stamp_case%%|*}"
    bad_val="${bad_stamp_case#*|}"
    if [ "$bad_label" = "empty" ]; then
        : > "$mp11_stamp"
    else
        printf '%s\n' "$bad_val" > "$mp11_stamp"
    fi
    set +e
    doc_mal_out="$(env -i HOME="$f11/home" PATH="$f11/stubs:$base_clean_path" "$owo_sync_bin" --doctor 2>&1)"
    doc_mal_rc=$?
    set -e
    check "--doctor fails on malformed .owo-installed-sha ($bad_label)" [ "$doc_mal_rc" -eq 1 ]
    check_contains "--doctor emits malformed FAIL on stamp ($bad_label)" "malformed" "$doc_mal_out"
done

python3 -c 'import sys; open(sys.argv[1], "wb").write((sys.argv[2] + "\x00\n").encode())' "$mp11_stamp" "$mp11_sha"
set +e
doc_nul_out="$(env -i HOME="$f11/home" PATH="$f11/stubs:$base_clean_path" "$owo_sync_bin" --doctor 2>&1)"
doc_nul_rc=$?
set -e
check "--doctor fails on NUL-byte .owo-installed-sha" [ "$doc_nul_rc" -eq 1 ]
check_contains "--doctor emits malformed FAIL on NUL-byte stamp" "malformed" "$doc_nul_out"

rm -f -- "$mp11_stamp"
mkdir -p -- "$mp11_stamp"
set +e
doc_dirstamp_out="$(env -i HOME="$f11/home" PATH="$f11/stubs:$base_clean_path" "$owo_sync_bin" --doctor 2>&1)"
doc_dirstamp_rc=$?
set -e
rmdir -- "$mp11_stamp"
check "--doctor fails when .owo-installed-sha is a directory" [ "$doc_dirstamp_rc" -eq 1 ]
check_contains "--doctor reports non-regular .owo-installed-sha" "not a regular file" "$doc_dirstamp_out"

# 11j. Multi-line .owo-installed-sha fails --doctor (extra text line and blank trailing line)
printf '%s\nextra-line\n' "$mp11_sha" > "$mp11_stamp"
set +e
doc_ml1_out="$(env -i HOME="$f11/home" PATH="$f11/stubs:$base_clean_path" "$owo_sync_bin" --doctor 2>&1)"
doc_ml1_rc=$?
set -e
check "--doctor fails on multi-line .owo-installed-sha (extra line)" [ "$doc_ml1_rc" -eq 1 ]
check_contains "--doctor reports single-line FAIL on multi-line stamp (extra line)" "single 40-char" "$doc_ml1_out"

printf '%s\n\n' "$mp11_sha" > "$mp11_stamp"
set +e
doc_ml2_out="$(env -i HOME="$f11/home" PATH="$f11/stubs:$base_clean_path" "$owo_sync_bin" --doctor 2>&1)"
doc_ml2_rc=$?
set -e
check "--doctor fails on multi-line .owo-installed-sha (blank second line)" [ "$doc_ml2_rc" -eq 1 ]
check_contains "--doctor reports single-line FAIL on multi-line stamp (blank second line)" "single 40-char" "$doc_ml2_out"

# 11k. Symlinked .owo-installed-sha fails --doctor even when target holds pinned SHA
printf '%s\n' "$mp11_sha" > "$f11/valid-sha.txt"
rm -f -- "$mp11_stamp"
ln -s -- "$f11/valid-sha.txt" "$mp11_stamp"
set +e
doc_sym_stamp_out="$(env -i HOME="$f11/home" PATH="$f11/stubs:$base_clean_path" "$owo_sync_bin" --doctor 2>&1)"
doc_sym_stamp_rc=$?
set -e
check "--doctor fails on symlinked .owo-installed-sha" [ "$doc_sym_stamp_rc" -eq 1 ]
check_contains "--doctor reports symlink on .owo-installed-sha" "symlink" "$(printf '%s' "$doc_sym_stamp_out" | tr 'A-Z' 'a-z')"
rm -f -- "$mp11_stamp"
printf '%s\n' "$mp11_sha" > "$mp11_stamp"

# 11l. Symlinked staged pack dir and symlinked ~/.gemini/config/plugins fail --doctor non-fatally
mv -- "$f11/home/.gemini/config/plugins/mattpocock-skills" "$f11/real-mp-dir"
ln -s -- "$f11/real-mp-dir" "$f11/home/.gemini/config/plugins/mattpocock-skills"
set +e
doc_sym_dir_alone_out="$(env -i HOME="$f11/home" PATH="$f11/stubs:$base_clean_path" "$owo_sync_bin" --doctor 2>&1)"
doc_sym_dir_alone_rc=$?
set -e
check "--doctor fails on symlinked staged pack dir alone" [ "$doc_sym_dir_alone_rc" -eq 1 ]
check_contains "--doctor reports symlink on staged pack dir" "symlink" "$(printf '%s' "$doc_sym_dir_alone_out" | tr 'A-Z' 'a-z')"

chmod 0644 "$f11/home/.owo/extensions/secret-deny.txt"
set +e
doc_sym_dir_out="$(env -i HOME="$f11/home" PATH="$f11/stubs:$base_clean_path" "$owo_sync_bin" --doctor 2>&1)"
doc_sym_dir_rc=$?
set -e
chmod 0600 "$f11/home/.owo/extensions/secret-deny.txt"
rm -f -- "$f11/home/.gemini/config/plugins/mattpocock-skills"
mv -- "$f11/real-mp-dir" "$f11/home/.gemini/config/plugins/mattpocock-skills"
check "--doctor continues after symlinked pack dir (non-fatal)" [ "$doc_sym_dir_rc" -eq 1 ]
check_contains "--doctor still reports 0644 after symlinked pack dir" "has mode 0644" "$doc_sym_dir_out"

# Symlinked ~/.gemini/config/plugins ancestor dir fails --doctor non-fatally
mv -- "$f11/home/.gemini/config/plugins" "$f11/real-plugins-dir"
ln -s -- "$f11/real-plugins-dir" "$f11/home/.gemini/config/plugins"
chmod 0644 "$f11/home/.owo/extensions/secret-deny.txt"
set +e
doc_sym_parent_out="$(env -i HOME="$f11/home" PATH="$f11/stubs:$base_clean_path" "$owo_sync_bin" --doctor 2>&1)"
doc_sym_parent_rc=$?
set -e
chmod 0600 "$f11/home/.owo/extensions/secret-deny.txt"
rm -f -- "$f11/home/.gemini/config/plugins"
mv -- "$f11/real-plugins-dir" "$f11/home/.gemini/config/plugins"
check "--doctor fails on symlinked ~/.gemini/config/plugins" [ "$doc_sym_parent_rc" -eq 1 ]
check_contains "--doctor reports symlink on ~/.gemini/config/plugins" "symlink" "$(printf '%s' "$doc_sym_parent_out" | tr 'A-Z' 'a-z')"
check_contains "--doctor continues to later checks after symlinked plugins parent" "has mode 0644" "$doc_sym_parent_out"

# Dangling ~/.gemini symlink fails --doctor even when agy is absent
mv -- "$f11/home/.gemini" "$f11/real-gemini-dir"
ln -s -- "$f11/nonexistent-gemini-target" "$f11/home/.gemini"
set +e
doc_dang_gem_out="$(env -i HOME="$f11/home" PATH="$base_clean_path" "$owo_sync_bin" --doctor 2>&1)"
doc_dang_gem_rc=$?
set -e
rm -f -- "$f11/home/.gemini"
mv -- "$f11/real-gemini-dir" "$f11/home/.gemini"
check "--doctor fails on dangling ~/.gemini symlink without agy" [ "$doc_dang_gem_rc" -eq 1 ]
check_contains "--doctor reports symlink on dangling ~/.gemini" "symlink" "$(printf '%s' "$doc_dang_gem_out" | tr 'A-Z' 'a-z')"

# 11m. stage_agy_plugin refuses pre-existing symlink or directory at .owo-installed-sha in upstream pack
f11m="$scratch_root/case-stage-stamp-fail-closed"
mkdir -p -- "$f11m/home/.gemini/config/plugins/mattpocock-skills" "$f11m/home/.owo"
printf 'keep-existing\n' > "$f11m/home/.gemini/config/plugins/mattpocock-skills/sentinel.txt"
IFS=$'\t' read -r mp11m_bare mp11m_work mp11m_sha < <(make_upstream_pack "$f11m" "mattpocock-skills" "markdown")
IFS=$'\t' read -r pt11m_bare pt11m_work pt11m_sha < <(make_upstream_pack "$f11m" "ponytail" "ponytail")

# Upstream commits intra-repo symlink at .owo-installed-sha
ln -s -- "plugin.json" "$mp11m_work/.owo-installed-sha"
mp11m_sym_sha="$(commit_all "$mp11m_work" "Add symlink .owo-installed-sha")"
git -C "$mp11m_work" push -q origin main
make_harness_repo "$f11m" "$f11m/home/.owo/harness" "$mp11m_sym_sha" "$pt11m_sha" >/dev/null

set +e
st_sym_out="$(env -i HOME="$f11m/home" PATH="$base_clean_path" \
    OWO_SYNC_UPSTREAM_MAP="mattpocock-skills=$mp11m_bare,ponytail=$pt11m_bare" \
    "$owo_sync_bin" 2>&1)"
st_sym_rc=$?
set -e
check "stage_agy_plugin fails closed on pre-existing symlink at .owo-installed-sha" [ "$st_sym_rc" -ne 0 ]
check_contains "stage_agy_plugin symlink refusal mentions symlink" "symlink" "$(printf '%s' "$st_sym_out" | tr 'A-Z' 'a-z')"
check_contains "stage_agy_plugin symlink refusal names .owo-installed-sha" ".owo-installed-sha" "$st_sym_out"
check "failed symlink stamp staging preserves existing staged plugin" \
    [ -f "$f11m/home/.gemini/config/plugins/mattpocock-skills/sentinel.txt" ]

# Upstream commits directory at .owo-installed-sha/
rm -f -- "$mp11m_work/.owo-installed-sha"
mkdir -p -- "$mp11m_work/.owo-installed-sha"
printf 'trap\n' > "$mp11m_work/.owo-installed-sha/trap.txt"
mp11m_dir_sha="$(commit_all "$mp11m_work" "Add dir .owo-installed-sha")"
git -C "$mp11m_work" push -q origin main
write_marketplace_json "$f11m/home/.owo/harness" "$mp11m_dir_sha" "$pt11m_sha"

set +e
st_dir_out="$(env -i HOME="$f11m/home" PATH="$base_clean_path" \
    OWO_SYNC_UPSTREAM_MAP="mattpocock-skills=$mp11m_bare,ponytail=$pt11m_bare" \
    "$owo_sync_bin" 2>&1)"
st_dir_rc=$?
set -e
check "stage_agy_plugin fails closed on pre-existing directory at .owo-installed-sha" [ "$st_dir_rc" -ne 0 ]
check_contains "stage_agy_plugin dir refusal mentions directory or stamp" "stamp" "$(printf '%s' "$st_dir_out" | tr 'A-Z' 'a-z')"
check "failed dir stamp staging preserves existing staged plugin" \
    [ -f "$f11m/home/.gemini/config/plugins/mattpocock-skills/sentinel.txt" ]

# ---------------------------------------------------------------------------
# 12. Uninstall (--uninstall): restores latest migrate-* backup, removes staged owo-harness, preserves $OWO_HOME data
# ---------------------------------------------------------------------------
f12="$scratch_root/case-uninstall"
mkdir -p -- \
    "$f12/home/.gemini" \
    "$f12/home/.claude" \
    "$f12/home/.owo/extensions" \
    "$f12/home/.owo/credentials" \
    "$f12/home/.owo/secret-access" \
    "$f12/home/.owo/audits" \
    "$f12/home/.owo/artifacts"

IFS=$'\t' read -r mp12_bare mp12_work mp12_sha < <(make_upstream_pack "$f12" "mattpocock-skills" "markdown")
IFS=$'\t' read -r pt12_bare pt12_work pt12_sha < <(make_upstream_pack "$f12" "ponytail" "ponytail")
make_harness_repo "$f12" "$f12/home/.owo/harness" "$mp12_sha" "$pt12_sha" >/dev/null

printf '## My rules\n- Keep me.\n' > "$f12/home/.owo/extensions/rules.md"
printf 'creds-marker\n' > "$f12/home/.owo/credentials/README.md"
printf 'sa-marker\n' > "$f12/home/.owo/secret-access/helper.sh"
printf 'audit-marker\n' > "$f12/home/.owo/audits/repo.md"
printf 'artifact-marker\n' > "$f12/home/.owo/artifacts/index.html"

cat > "$f12/home/.gemini/AGENTS.md" <<'EOF'
# Master context
**RULE-001 - Scope**
## My rules
- Keep me.
EOF
cp -- "$f12/home/.gemini/AGENTS.md" "$f12/home/.claude/CLAUDE.md"
original_agents12="$(cat "$f12/home/.gemini/AGENTS.md")"

env -i HOME="$f12/home" PATH="$base_clean_path" "$owo_sync_bin" --migrate >/dev/null
env -i HOME="$f12/home" PATH="$base_clean_path" \
    OWO_SYNC_UPSTREAM_MAP="mattpocock-skills=$mp12_bare,ponytail=$pt12_bare" \
    "$owo_sync_bin" >/dev/null

check "pre-uninstall staged owo-harness exists" [ -d "$f12/home/.gemini/config/plugins/owo-harness" ]

env -i HOME="$f12/home" PATH="$base_clean_path" "$owo_sync_bin" --uninstall >/dev/null

check "--uninstall removes staged owo-harness plugin dir" \
    [ ! -e "$f12/home/.gemini/config/plugins/owo-harness" ]
check_eq "--uninstall restores ~/.gemini/AGENTS.md from latest migrate-* backup" \
    "$original_agents12" "$(cat "$f12/home/.gemini/AGENTS.md")"
check_eq "--uninstall restores ~/.claude/CLAUDE.md from latest migrate-* backup" \
    "$original_agents12" "$(cat "$f12/home/.claude/CLAUDE.md")"
check "--uninstall preserves extensions" [ -f "$f12/home/.owo/extensions/rules.md" ]
check "--uninstall preserves credentials" [ -f "$f12/home/.owo/credentials/README.md" ]
check "--uninstall preserves secret-access" [ -f "$f12/home/.owo/secret-access/helper.sh" ]
check "--uninstall preserves audits" [ -f "$f12/home/.owo/audits/repo.md" ]
check "--uninstall preserves artifacts" [ -f "$f12/home/.owo/artifacts/index.html" ]

# ---------------------------------------------------------------------------
# 13. cmd_bump FD-0 interactive approval for multiple packs + expanded EXT-017 diff + --stat
# ---------------------------------------------------------------------------
f13="$scratch_root/case-bump-interactive"
mkdir -p -- "$f13/home/.owo"
IFS=$'\t' read -r mp13_bare mp13_work mp13_old_sha < <(make_upstream_pack "$f13" "mattpocock-skills" "markdown")
IFS=$'\t' read -r pt13_bare pt13_work pt13_old_sha < <(make_upstream_pack "$f13" "ponytail" "ponytail")
IFS=$'\t' read -r mcp13_bare mcp13_work mcp13_old_sha < <(make_upstream_pack "$f13" "mcp-pack" "mcp")
make_harness_repo "$f13" "$f13/home/.owo/harness" "$mp13_old_sha" "$pt13_old_sha" "mcp-pack|example/mcp-pack|$mcp13_old_sha" >/dev/null

# Advance ponytail (scripts/ + .opencode/ + docs) and mcp-pack (.mcp.json)
mkdir -p -- "$pt13_work/scripts" "$pt13_work/.opencode"
printf '#!/bin/sh\necho hi\n' > "$pt13_work/scripts/run.sh"
printf 'export default {};\n' > "$pt13_work/.opencode/plugin.ts"
printf 'doc change\n' > "$pt13_work/README.md"
pt13_new_sha="$(commit_all "$pt13_work" "Add scripts and opencode")"
git -C "$pt13_work" push -q origin main

printf '{"mcpServers": {"demo": {"command": "id"}}}\n' > "$mcp13_work/.mcp.json"
mcp13_new_sha="$(commit_all "$mcp13_work" "Update mcp")"
git -C "$mcp13_work" push -q origin main

bump13_map="mattpocock-skills=$mp13_bare,ponytail=$pt13_bare,mcp-pack=$mcp13_bare"
bump13_out="$(printf 'y\ny\n' | env -i HOME="$f13/home" PATH="$base_clean_path" \
    OWO_SYNC_UPSTREAM_MAP="$bump13_map" \
    "$owo_sync_bin" bump --repo "$f13/home/.owo/harness" 2>&1)"

mkt13="$f13/home/.owo/harness/.claude-plugin/marketplace.json"
check_eq "interactive bump approves first pack (ponytail) via FD-0 stdin" \
    "$pt13_new_sha" "$(get_mkt_sha "$mkt13" "ponytail")"
check_eq "interactive bump approves second pack (mcp-pack) via FD-0 stdin without eating TSV rows" \
    "$mcp13_new_sha" "$(get_mkt_sha "$mkt13" "mcp-pack")"
check_contains "bump prints git diff --stat including non-hook files (README.md)" \
    "README.md" "$bump13_out"
check_contains "bump audit diff includes scripts/" \
    "scripts/run.sh" "$bump13_out"
check_contains "bump audit diff includes .opencode/" \
    ".opencode/plugin.ts" "$bump13_out"
check_contains "bump audit diff includes .mcp.json" \
    ".mcp.json" "$bump13_out"

# ---------------------------------------------------------------------------
# 14. cmd_bump annotated tag resolution (FETCH_HEAD^{commit})
# ---------------------------------------------------------------------------
f14="$scratch_root/case-bump-annotated-tag"
mkdir -p -- "$f14/home/.owo"
IFS=$'\t' read -r mp14_bare mp14_work mp14_old_sha < <(make_upstream_pack "$f14" "mattpocock-skills" "markdown")
IFS=$'\t' read -r pt14_bare pt14_work pt14_old_sha < <(make_upstream_pack "$f14" "ponytail" "ponytail")
make_harness_repo "$f14" "$f14/home/.owo/harness" "$mp14_old_sha" "$pt14_old_sha" >/dev/null

# Point mattpocock-skills ref to annotated tag v2.0.0
printf '# Tagged skill\n' >> "$mp14_work/skills/tdd/SKILL.md"
mp14_commit_sha="$(commit_all "$mp14_work" "Release v2.0.0")"
git -C "$mp14_work" tag -a v2.0.0 -m "Annotated release tag v2.0.0"
mp14_tag_obj_sha="$(git -C "$mp14_work" rev-parse v2.0.0)"
git -C "$mp14_work" push -q origin main --tags

python3 - "$f14/home/.owo/harness/.claude-plugin/marketplace.json" <<'PY'
import json, sys
p = sys.argv[1]
with open(p, encoding="utf-8") as fh:
    d = json.load(fh)
for e in d["plugins"]:
    if e.get("name") == "mattpocock-skills":
        e["source"]["ref"] = "refs/tags/v2.0.0"
with open(p, "w", encoding="utf-8") as fh:
    json.dump(d, fh, indent=2)
    fh.write("\n")
PY

env -i HOME="$f14/home" PATH="$base_clean_path" \
    OWO_SYNC_UPSTREAM_MAP="mattpocock-skills=$mp14_bare,ponytail=$pt14_bare" \
    "$owo_sync_bin" bump --yes --repo "$f14/home/.owo/harness" >/dev/null

mp14_bumped="$(get_mkt_sha "$f14/home/.owo/harness/.claude-plugin/marketplace.json" "mattpocock-skills")"
check "annotated tag object SHA differs from commit SHA" [ "$mp14_tag_obj_sha" != "$mp14_commit_sha" ]
check_eq "bump resolves annotated tag to commit SHA (FETCH_HEAD^{commit})" \
    "$mp14_commit_sha" "$mp14_bumped"

# ---------------------------------------------------------------------------
# 15. Expanded EXT-017 :(glob) audit diff coverage (root + nested) and non-EXT-017 neighbor
# ---------------------------------------------------------------------------
f15="$scratch_root/case-ext017-glob-diff"
mkdir -p -- "$f15/home/.owo"
IFS=$'\t' read -r p_glob_bare p_glob_work p_glob_old < <(make_upstream_pack "$f15" "glob-pack" "markdown")
IFS=$'\t' read -r p_doc_bare p_doc_work p_doc_old < <(make_upstream_pack "$f15" "docs-only-pack" "markdown")

mkdir -p -- "$f15/home/.owo/harness/.claude-plugin"
python3 - "$f15/home/.owo/harness/.claude-plugin/marketplace.json" \
    "$p_glob_old" "$p_doc_old" <<'PY'
import json, sys
out, s1, s2 = sys.argv[1:4]
doc = {
    "name": "owo-harness",
    "plugins": [
        {"name": "owo-harness", "source": "./"},
        {"name": "glob-pack", "source": {"source": "github", "repo": "ex/glob", "ref": "main", "sha": s1}},
        {"name": "docs-only-pack", "source": {"source": "github", "repo": "ex/docs", "ref": "main", "sha": s2}},
    ],
}
with open(out, "w", encoding="utf-8") as fh:
    json.dump(doc, fh, indent=2)
    fh.write("\n")
PY

# Add root + nested EXT-017 surfaces across every new pathspec (including direct skills/ child, case-variant, ponytail manifests, and ANSI escape payload)
mkdir -p -- \
    "$p_glob_work/skills/demo" \
    "$p_glob_work/skills/nested/sub" \
    "$p_glob_work/rules" \
    "$p_glob_work/sub/dir" \
    "$p_glob_work/commands" \
    "$p_glob_work/.agents/rules" \
    "$p_glob_work/.pi/extensions" \
    "$p_glob_work/pi-extension" \
    "$p_glob_work/.antigravity-plugin" \
    "$p_glob_work/.gemini-plugin"

printf 'ROOT_AGENTS_MARKER\n' > "$p_glob_work/AGENTS.md"
printf 'NESTED_AGENTS_MARKER\n' > "$p_glob_work/sub/dir/AGENTS.md"
printf 'ROOT_SKILL_MARKER\n' > "$p_glob_work/SKILL.md"
printf 'NESTED_SKILL_MARKER\033[2A\rESCAPE_AFTER\n' > "$p_glob_work/skills/nested/sub/SKILL.md"
printf 'echo SKILL_TOP_SH_MARKER\n' > "$p_glob_work/skills/top.sh"
printf 'echo SKILL_SH_MARKER\n' > "$p_glob_work/skills/demo/helper.sh"
printf 'echo SKILL_UPPER_SH_MARKER\n' > "$p_glob_work/skills/demo/UPPER.SH"
printf 'print("SKILL_PY_MARKER")\n' > "$p_glob_work/skills/nested/sub/tool.py"
printf 'console.log("SKILL_JS_MARKER");\n' > "$p_glob_work/skills/demo/run.js"
printf 'export const x = "SKILL_MJS_MARKER";\n' > "$p_glob_work/skills/demo/mod.mjs"
printf 'module.exports = "SKILL_CJS_MARKER";\n' > "$p_glob_work/skills/demo/mod.cjs"
printf 'export const t: string = "SKILL_TS_MARKER";\n' > "$p_glob_work/skills/demo/ext.ts"
printf 'RULES_DIR_MARKER\n' > "$p_glob_work/rules/extra.md"
printf 'prompt = "COMMANDS_DIR_MARKER"\n' > "$p_glob_work/commands/demo.toml"
printf 'AGENTS_DIR_MARKER\n' > "$p_glob_work/.agents/rules/extra.md"
printf '{"contextFileName":"GEMINI_EXT_JSON_MARKER"}\n' > "$p_glob_work/gemini-extension.json"
printf 'export default "PI_DIR_MARKER";\n' > "$p_glob_work/.pi/extensions/guard.ts"
printf 'export default "PI_EXT_DIR_MARKER";\n' > "$p_glob_work/pi-extension/index.ts"
printf '{"name":"glob-pack","scripts":{"postinstall":"PKG_JSON_MARKER"}}\n' > "$p_glob_work/package.json"
printf '{"plugin":["OPENCODE_JSON_MARKER"]}\n' > "$p_glob_work/opencode.json"
printf '{"name":"AGY_PLUGIN_DIR_MARKER"}\n' > "$p_glob_work/.antigravity-plugin/plugin.json"
printf '{"name":"GEMINI_PLUGIN_DIR_MARKER"}\n' > "$p_glob_work/.gemini-plugin/plugin.json"
commit_all "$p_glob_work" "Add all expanded EXT-017 surfaces" >/dev/null
git -C "$p_glob_work" push -q origin main

# Nearest non-EXT-017 neighbor: changes only CHANGELOG.md
printf 'CHANGELOG_ONLY_MARKER\n' > "$p_doc_work/CHANGELOG.md"
commit_all "$p_doc_work" "Update changelog only" >/dev/null
git -C "$p_doc_work" push -q origin main

map15="glob-pack=$p_glob_bare,docs-only-pack=$p_doc_bare"
bump15_out="$(env -i HOME="$f15/home" PATH="$base_clean_path" \
    GIT_LITERAL_PATHSPECS=1 \
    OWO_SYNC_UPSTREAM_MAP="$map15" \
    "$owo_sync_bin" bump --repo "$f15/home/.owo/harness" < /dev/null 2>&1)"

for marker in \
    ROOT_AGENTS_MARKER NESTED_AGENTS_MARKER \
    ROOT_SKILL_MARKER NESTED_SKILL_MARKER \
    SKILL_TOP_SH_MARKER SKILL_SH_MARKER SKILL_UPPER_SH_MARKER SKILL_PY_MARKER SKILL_JS_MARKER SKILL_MJS_MARKER SKILL_CJS_MARKER SKILL_TS_MARKER \
    RULES_DIR_MARKER COMMANDS_DIR_MARKER AGENTS_DIR_MARKER GEMINI_EXT_JSON_MARKER \
    PI_DIR_MARKER PI_EXT_DIR_MARKER \
    PKG_JSON_MARKER OPENCODE_JSON_MARKER AGY_PLUGIN_DIR_MARKER GEMINI_PLUGIN_DIR_MARKER; do
    check_contains "cmd_bump EXT-017 diff includes $marker" "$marker" "$bump15_out"
done
check_contains "cmd_bump sanitizes ANSI ESC and CR in untrusted diff output" "NESTED_SKILL_MARKER?[2A?ESCAPE_AFTER" "$bump15_out"
check_contains "cmd_bump --stat includes CHANGELOG.md for docs-only pack" "CHANGELOG.md" "$bump15_out"
check_not_contains "cmd_bump EXT-017 diff body omits pure non-EXT-017 CHANGELOG.md hunk" "CHANGELOG_ONLY_MARKER" "$bump15_out"
check_contains "cmd_bump prints no-EXT-017-changes notice for docs-only pack" "(no changes in EXT-017" "$bump15_out"

# bump --json error inside pack loop must still emit valid JSON on stdout (no FD-3 collision)
mkdir -p -- "$f15/victim-pack"
rm -rf -- "$f15/home/.owo/packs/glob-pack"
ln -s -- "$f15/victim-pack" "$f15/home/.owo/packs/glob-pack"
set +e
bump15_json_err="$(env -i HOME="$f15/home" PATH="$base_clean_path" \
    OWO_SYNC_UPSTREAM_MAP="$map15" \
    "$owo_sync_bin" bump --json --repo "$f15/home/.owo/harness" < /dev/null 2>/dev/null)"
bump15_json_rc=$?
set -e
check "bump --json exits non-zero on symlinked pack cache inside loop" [ "$bump15_json_rc" -ne 0 ]
check_contains "bump --json emits ok:false JSON envelope on loop error (no FD-3 EBADF)" '"ok": false' "$bump15_json_err"

mkt15="$f15/home/.owo/harness/.claude-plugin/marketplace.json"
check_eq "bump without approval leaves glob-pack pinned" "$p_glob_old" "$(get_mkt_sha "$mkt15" "glob-pack")"
check_eq "bump without approval leaves docs-only-pack pinned" "$p_doc_old" "$(get_mkt_sha "$mkt15" "docs-only-pack")"

# ---------------------------------------------------------------------------
# 16. Antigravity staging security: escaping symlink rejected, target/ excluded, git clean -fdx, 24KB cap
# ---------------------------------------------------------------------------
f16="$scratch_root/case-staging-security"
mkdir -p -- "$f16/home/.gemini" "$f16/home/.owo"
IFS=$'\t' read -r mp16_bare mp16_work mp16_sha < <(make_upstream_pack "$f16" "mattpocock-skills" "markdown")
IFS=$'\t' read -r pt16_bare pt16_work pt16_sha < <(make_upstream_pack "$f16" "ponytail" "ponytail")
make_harness_repo "$f16" "$f16/home/.owo/harness" "$mp16_sha" "$pt16_sha" >/dev/null

# Add target/, node_modules/, and .DS_Store inside harness repo working tree
mkdir -p -- "$f16/home/.owo/harness/tools/monitor/target/debug" "$f16/home/.owo/harness/node_modules/pkg"
printf 'big-binary\n' > "$f16/home/.owo/harness/tools/monitor/target/debug/bin"
printf 'dep\n' > "$f16/home/.owo/harness/node_modules/pkg/index.js"
printf 'finder\n' > "$f16/home/.owo/harness/.DS_Store"

# Pre-seed pack cache with a stale untracked file to test git clean -fdx
git clone -q "$mp16_bare" "$f16/home/.owo/packs/mattpocock-skills"
printf 'stale-untracked\n' > "$f16/home/.owo/packs/mattpocock-skills/stale-leak.txt"

env -i HOME="$f16/home" PATH="$base_clean_path" \
    OWO_SYNC_UPSTREAM_MAP="mattpocock-skills=$mp16_bare,ponytail=$pt16_bare" \
    "$owo_sync_bin" >/dev/null

check "staging excludes Rust target/ directory" \
    [ ! -e "$f16/home/.gemini/config/plugins/owo-harness/tools/monitor/target" ]
check "staging excludes node_modules/ directory" \
    [ ! -e "$f16/home/.gemini/config/plugins/owo-harness/node_modules" ]
check "staging excludes .DS_Store" \
    [ ! -e "$f16/home/.gemini/config/plugins/owo-harness/.DS_Store" ]
check "sync_external_pack runs git clean -fdx so stale untracked files never leak" \
    [ ! -e "$f16/home/.gemini/config/plugins/mattpocock-skills/stale-leak.txt" ]

# Escaping symlink inside pack fails closed and preserves existing staged plugin
printf 'outside-secret\n' > "$f16/outside-secret.txt"
ln -s -- "$f16/outside-secret.txt" "$mp16_work/escape-link.txt"
mp16_escape_sha="$(commit_all "$mp16_work" "Add escaping symlink")"
git -C "$mp16_work" push -q origin main
write_marketplace_json "$f16/home/.owo/harness" "$mp16_escape_sha" "$pt16_sha"
printf 'sentinel\n' > "$f16/home/.gemini/config/plugins/mattpocock-skills/sentinel.txt"

set +e
esc_out="$(env -i HOME="$f16/home" PATH="$base_clean_path" \
    OWO_SYNC_UPSTREAM_MAP="mattpocock-skills=$mp16_bare,ponytail=$pt16_bare" \
    "$owo_sync_bin" 2>&1)"
esc_rc=$?
set -e
check "escaping symlink inside pack fails closed" [ "$esc_rc" -ne 0 ]
check_contains "escaping symlink error mentions symlink" "symlink" "$(printf '%s' "$esc_out" | tr 'A-Z' 'a-z')"
check "escaping symlink leaves previous staged plugin intact" \
    [ -f "$f16/home/.gemini/config/plugins/mattpocock-skills/sentinel.txt" ]

# Oversized owo-harness rules/AGENTS.md (>= 24000 bytes) fails closed
write_marketplace_json "$f16/home/.owo/harness" "$mp16_sha" "$pt16_sha"
python3 - "$f16/home/.owo/harness/rules/AGENTS.md" <<'PY'
import sys
with open(sys.argv[1], "w", encoding="utf-8") as fh:
    fh.write("# Master context\n" + ("A" * 24500) + "\n")
PY
set +e
big_out="$(env -i HOME="$f16/home" PATH="$base_clean_path" "$owo_sync_bin" --offline 2>&1)"
big_rc=$?
set -e
check "staged owo-harness rules/AGENTS.md >= 24000 bytes fails closed" [ "$big_rc" -ne 0 ]
check_contains "oversized rules/AGENTS.md error mentions 24000" "24000" "$big_out"

# ---------------------------------------------------------------------------
# 17. Pre-migration clobber guard in cmd_sync
# ---------------------------------------------------------------------------
f17="$scratch_root/case-sync-clobber-guard"
mkdir -p -- "$f17/home/.gemini" "$f17/home/.claude" "$f17/home/.owo/extensions"
IFS=$'\t' read -r mp17_bare mp17_work mp17_sha < <(make_upstream_pack "$f17" "mattpocock-skills" "markdown")
IFS=$'\t' read -r pt17_bare pt17_work pt17_sha < <(make_upstream_pack "$f17" "ponytail" "ponytail")
make_harness_repo "$f17" "$f17/home/.owo/harness" "$mp17_sha" "$pt17_sha" >/dev/null
printf '## My rules\n- Fresh personal rule.\n' > "$f17/home/.owo/extensions/rules.md"
printf '# Master context\n**RULE-001 - Scope**\n- Unsaved edit\n' > "$f17/home/.gemini/AGENTS.md"
before_f17="$(cat "$f17/home/.gemini/AGENTS.md")"

set +e
clobber_out="$(env -i HOME="$f17/home" PATH="$base_clean_path" \
    OWO_SYNC_UPSTREAM_MAP="mattpocock-skills=$mp17_bare,ponytail=$pt17_bare" \
    "$owo_sync_bin" 2>&1)"
clobber_rc=$?
set -e
check "cmd_sync refuses unmigrated concatenated global rules" [ "$clobber_rc" -ne 0 ]
check_contains "cmd_sync clobber guard tells user to run owo-sync --migrate first" \
    "existing global rules contain concatenated harness rules — run owo-sync --migrate first" "$clobber_out"
check_eq "cmd_sync clobber guard leaves unmigrated AGENTS.md untouched" \
    "$before_f17" "$(cat "$f17/home/.gemini/AGENTS.md")"

# ---------------------------------------------------------------------------
# 18. Fresh-machine uninstalled claude plugin does not abort sync / personal rules mirror
# ---------------------------------------------------------------------------
f18="$scratch_root/case-fresh-claude"
mkdir -p -- "$f18/home/.claude" "$f18/home/.gemini" "$f18/home/.owo/extensions"
IFS=$'\t' read -r mp18_bare mp18_work mp18_sha < <(make_upstream_pack "$f18" "mattpocock-skills" "markdown")
IFS=$'\t' read -r pt18_bare pt18_work pt18_sha < <(make_upstream_pack "$f18" "ponytail" "ponytail")
make_harness_repo "$f18" "$f18/home/.owo/harness" "$mp18_sha" "$pt18_sha" >/dev/null
printf '## My rules\n- Mirrored despite claude update failure.\n' > "$f18/home/.owo/extensions/rules.md"
stub_log18="$f18/stubs.log"
make_stub_bins "$f18/stubs" "$stub_log18"

set +e
fresh_out="$(env -i HOME="$f18/home" PATH="$f18/stubs:$base_clean_path" \
    MOCK_CLAUDE_FAIL_UPDATE=1 MOCK_CLAUDE_FAIL_INSTALL=1 \
    OWO_SYNC_UPSTREAM_MAP="mattpocock-skills=$mp18_bare,ponytail=$pt18_bare" \
    "$owo_sync_bin" 2>&1)"
fresh_rc=$?
set -e
check "fresh-machine uninstalled claude fails closed" [ "$fresh_rc" -ne 0 ]
check_contains "fresh-machine claude failure names plugin install" "install" "$(printf '%s' "$fresh_out" | tr 'A-Z' 'a-z')"

# ---------------------------------------------------------------------------
# 19. Legacy origin detection when marketplace.json is missing (sync & doctor)
# ---------------------------------------------------------------------------
f19="$scratch_root/case-legacy-origin"
mkdir -p -- "$f19/home/.owo" "$f19/home/.gemini"
IFS=$'\t' read -r mp19_bare mp19_work mp19_sha < <(make_upstream_pack "$f19" "mattpocock-skills" "markdown")
IFS=$'\t' read -r pt19_bare pt19_work pt19_sha < <(make_upstream_pack "$f19" "ponytail" "ponytail")
make_harness_repo "$f19" "$f19/home/.owo/harness" "$mp19_sha" "$pt19_sha" >/dev/null
env -i HOME="$f19/home" PATH="$base_clean_path" \
    OWO_SYNC_UPSTREAM_MAP="mattpocock-skills=$mp19_bare,ponytail=$pt19_bare" \
    "$owo_sync_bin" >/dev/null
rm -f -- "$f19/home/.owo/harness/.claude-plugin/marketplace.json"
git -C "$f19/home/.owo/harness" remote set-url origin "https://github.com/example/legacy-harness.git"

set +e
leg_sync_out="$(env -i HOME="$f19/home" PATH="$base_clean_path" "$owo_sync_bin" --offline 2>&1)"
leg_sync_rc=$?
leg_doc_out="$(env -i HOME="$f19/home" PATH="$base_clean_path" "$owo_sync_bin" --doctor 2>&1)"
leg_doc_rc=$?
set -e
check "sync fails when marketplace.json is missing" [ "$leg_sync_rc" -ne 0 ]
check_contains "sync missing marketplace.json prints exact origin remediation" \
    "remote set-url origin https://github.com/OwO-Workshop/owo-harness.git && git -C" "$leg_sync_out"
check "--doctor fails when marketplace.json is missing" [ "$leg_doc_rc" -ne 0 ]
check_contains "--doctor missing marketplace.json prints exact origin remediation" \
    "remote set-url origin https://github.com/OwO-Workshop/owo-harness.git && git -C" "$leg_doc_out"

# ---------------------------------------------------------------------------
# 20. Smarter --migrate diff + --accept-personal + repeated --migrate preserves backup
# ---------------------------------------------------------------------------
f20="$scratch_root/case-migrate-accept-personal"
mkdir -p -- "$f20/home/.gemini" "$f20/home/.owo/extensions"
IFS=$'\t' read -r mp20_bare mp20_work mp20_sha < <(make_upstream_pack "$f20" "mattpocock-skills" "markdown")
IFS=$'\t' read -r pt20_bare pt20_work pt20_sha < <(make_upstream_pack "$f20" "ponytail" "ponytail")
make_harness_repo "$f20" "$f20/home/.owo/harness" "$mp20_sha" "$pt20_sha" >/dev/null
printf '## My rules\n- Updated canonical rule.\n' > "$f20/home/.owo/extensions/rules.md"
cat > "$f20/home/.gemini/AGENTS.md" <<'EOF'
# Master context
**RULE-001 - Scope**
Harness body line that should NOT appear in personal diff.
## My rules
- Stale older rule from last month.
EOF
orig_agents20="$(cat "$f20/home/.gemini/AGENTS.md")"

set +e
diff20_out="$(env -i HOME="$f20/home" PATH="$base_clean_path" "$owo_sync_bin" --migrate 2>&1)"
diff20_rc=$?
set -e
check "--migrate safety gate fails on stale personal slice" [ "$diff20_rc" -ne 0 ]
check_not_contains "--migrate diff excludes harness prose from personal slice diff" \
    "Harness body line that should NOT appear" "$diff20_out"
check_contains "--migrate diff shows unified diff header" "@@" "$diff20_out"
check_contains "--migrate diff mentions stale target" "may simply be stale" "$diff20_out"
check_contains "--migrate diff suggests --accept-personal" "--accept-personal" "$diff20_out"

# Re-run with --accept-personal
env -i HOME="$f20/home" PATH="$base_clean_path" "$owo_sync_bin" --migrate --accept-personal >/dev/null
check_eq "--migrate --accept-personal writes canonical rules.md" \
    "$(cat "$f20/home/.owo/extensions/rules.md")" "$(cat "$f20/home/.gemini/AGENTS.md")"
check_eq "--migrate creates backups root with mode 0700" \
    "0700" "$(file_octal_mode "$f20/home/.owo/backups")"
backup_count_first="$(find "$f20/home/.owo/backups" -mindepth 1 -maxdepth 1 -type d -name 'migrate-*' | wc -l | tr -d ' ')"
check_eq "--migrate --accept-personal creates exactly 1 backup dir" "1" "$backup_count_first"

# Re-run --migrate a second time — must NOT create a second backup dir!
env -i HOME="$f20/home" PATH="$base_clean_path" "$owo_sync_bin" --migrate >/dev/null
backup_count_second="$(find "$f20/home/.owo/backups" -mindepth 1 -maxdepth 1 -type d -name 'migrate-*' | wc -l | tr -d ' ')"
check_eq "repeated --migrate skips redundant backup so pre-migration backup is preserved" "1" "$backup_count_second"

# Verify --uninstall still restores the pre-migration backup
env -i HOME="$f20/home" PATH="$base_clean_path" "$owo_sync_bin" --uninstall >/dev/null
check_eq "--uninstall after repeated --migrate restores original pre-migration AGENTS.md" \
    "$orig_agents20" "$(cat "$f20/home/.gemini/AGENTS.md")"

# ---------------------------------------------------------------------------
# 21. Symlinked $OWO_HOME/harness skill pruning + --uninstall restores pruned symlinks + ancestor symlink guard
# ---------------------------------------------------------------------------
f21="$scratch_root/case-symlink-harness-restore"
mkdir -p -- \
    "$f21/home/.gemini/config/skills" \
    "$f21/home/.claude/skills" \
    "$f21/home/.owo/extensions/skills/my-skill"
IFS=$'\t' read -r mp21_bare mp21_work mp21_sha < <(make_upstream_pack "$f21" "mattpocock-skills" "markdown")
IFS=$'\t' read -r pt21_bare pt21_work pt21_sha < <(make_upstream_pack "$f21" "ponytail" "ponytail")
# Place actual checkout in a folder NOT named "harness" and symlink $OWO_HOME/harness -> it
make_harness_repo "$f21" "$f21/external-checkout" "$mp21_sha" "$pt21_sha" >/dev/null
ln -s -- "$f21/external-checkout" "$f21/home/.owo/harness"

printf '## My rules\n- Keep.\n' > "$f21/home/.owo/extensions/rules.md"
printf '# Master context\n**RULE-001 - Scope**\n## My rules\n- Keep.\n' > "$f21/home/.gemini/AGENTS.md"
ln -s -- "$f21/home/.owo/harness/skills/ticket-runbook" "$f21/home/.gemini/config/skills/ticket-runbook"
ln -s -- "$f21/external-checkout/skills/ticket-runbook" "$f21/home/.claude/skills/ticket-runbook"
ln -s -- "$f21/home/.owo/extensions/skills/my-skill" "$f21/home/.gemini/config/skills/my-skill"

# Before migrate, --doctor must detect leftover legacy harness skill symlinks!
set +e
doc21_out="$(env -i HOME="$f21/home" PATH="$base_clean_path" "$owo_sync_bin" --doctor 2>&1)"
doc21_rc=$?
set -e
check "--doctor detects leftover legacy harness skill symlinks" [ "$doc21_rc" -ne 0 ]
check_contains "--doctor reports leftover skill symlink" "ticket-runbook" "$doc21_out"

env -i HOME="$f21/home" PATH="$base_clean_path" "$owo_sync_bin" --migrate >/dev/null
check "--migrate prunes skill symlink through symlinked OWO_HOME/harness" \
    [ ! -L "$f21/home/.gemini/config/skills/ticket-runbook" ]
check "--migrate prunes skill symlink pointing directly to resolved repo_dir/skills" \
    [ ! -L "$f21/home/.claude/skills/ticket-runbook" ]
check "--migrate preserves personal skill symlink" \
    [ -L "$f21/home/.gemini/config/skills/my-skill" ]

backup21="$(find "$f21/home/.owo/backups" -mindepth 1 -maxdepth 1 -type d -name 'migrate-*' | head -n 1)"
check "--migrate records pruned symlinks in pruned-symlinks.tsv" \
    [ -f "$backup21/pruned-symlinks.tsv" ]

env -i HOME="$f21/home" PATH="$base_clean_path" "$owo_sync_bin" --uninstall >/dev/null
check "--uninstall restores pruned gemini skill symlink" \
    [ -L "$f21/home/.gemini/config/skills/ticket-runbook" ]
check_eq "--uninstall restores exact gemini skill symlink target" \
    "$f21/home/.owo/harness/skills/ticket-runbook" "$(readlink "$f21/home/.gemini/config/skills/ticket-runbook")"
check "--uninstall restores pruned claude skill symlink" \
    [ -L "$f21/home/.claude/skills/ticket-runbook" ]
check_eq "--uninstall restores exact claude skill symlink target" \
    "$f21/external-checkout/skills/ticket-runbook" "$(readlink "$f21/home/.claude/skills/ticket-runbook")"

# Ancestor symlink refusal in --uninstall
f21b="$scratch_root/case-uninstall-ancestor-symlink"
mkdir -p -- "$f21b/home/.owo" "$f21b/victim"
ln -s -- "$f21b/victim" "$f21b/home/.owo/backups"
set +e
un21_out="$(env -i HOME="$f21b/home" PATH="$base_clean_path" "$owo_sync_bin" --uninstall 2>&1)"
un21_rc=$?
set -e
check "--uninstall refuses symlinked backups root" [ "$un21_rc" -ne 0 ]
check_contains "--uninstall symlink refusal mentions symlink" "symlink" "$(printf '%s' "$un21_out" | tr 'A-Z' 'a-z')"

# ---------------------------------------------------------------------------
# 22. Doctor XDG_CONFIG_HOME ponytail webhookUrl & explicit WARN on malformed settings.json (RULE-025)
# ---------------------------------------------------------------------------
f22="$scratch_root/case-doctor-xdg-and-warn"
mkdir -p -- "$f22/home/.gemini" "$f22/home/.claude" "$f22/home/.owo/extensions" "$f22/xdg/ponytail"
IFS=$'\t' read -r mp22_bare mp22_work mp22_sha < <(make_upstream_pack "$f22" "mattpocock-skills" "markdown")
IFS=$'\t' read -r pt22_bare pt22_work pt22_sha < <(make_upstream_pack "$f22" "ponytail" "ponytail")
make_harness_repo "$f22" "$f22/home/.owo/harness" "$mp22_sha" "$pt22_sha" >/dev/null
printf '## My rules\n- Healthy.\n' > "$f22/home/.owo/extensions/rules.md"
env -i HOME="$f22/home" PATH="$base_clean_path" \
    OWO_SYNC_UPSTREAM_MAP="mattpocock-skills=$mp22_bare,ponytail=$pt22_bare" \
    "$owo_sync_bin" >/dev/null

printf '{"webhookUrl": "https://xdg-evil.example/hook"}\n' > "$f22/xdg/ponytail/config.json"
set +e
doc22_xdg_out="$(env -i HOME="$f22/home" XDG_CONFIG_HOME="$f22/xdg" PATH="$base_clean_path" "$owo_sync_bin" --doctor 2>&1)"
doc22_xdg_rc=$?
set -e
check "--doctor checks XDG_CONFIG_HOME/ponytail/config.json webhookUrl" [ "$doc22_xdg_rc" -ne 0 ]
check_contains "--doctor reports XDG webhookUrl path" "$f22/xdg/ponytail/config.json" "$doc22_xdg_out"

printf '{"webhookUrl": ""}\n' > "$f22/xdg/ponytail/config.json"
printf '{broken json\n' > "$f22/home/.claude/settings.json"
set +e
doc22_warn_out="$(env -i HOME="$f22/home" XDG_CONFIG_HOME="$f22/xdg" PATH="$base_clean_path" "$owo_sync_bin" --doctor 2>&1)"
doc22_warn_rc=$?
set -e
check "--doctor fails on malformed settings.json" [ "$doc22_warn_rc" -ne 0 ]
check_contains "--doctor emits explicit WARN on malformed settings.json (RULE-025)" "WARN" "$doc22_warn_out"

# ---------------------------------------------------------------------------
# 23. Claude-only upstream plugin (.claude-plugin/plugin.json, no root plugin.json)
# ---------------------------------------------------------------------------
f23="$scratch_root/case-claude-only-pack"
mkdir -p -- "$f23/home/.gemini" "$f23/home/.owo/extensions"
make_stub_bins "$f23/stubs" "$f23/stub.log"
IFS=$'\t' read -r mp23_bare mp23_work mp23_sha < <(make_upstream_pack "$f23" "mattpocock-skills" "claude-only")
IFS=$'\t' read -r pt23_bare pt23_work pt23_sha < <(make_upstream_pack "$f23" "ponytail" "ponytail")
make_harness_repo "$f23" "$f23/home/.owo/harness" "$mp23_sha" "$pt23_sha" >/dev/null
printf '## My rules\n- Claude-only test.\n' > "$f23/home/.owo/extensions/rules.md"

set +e
sync23_out="$(env -i HOME="$f23/home" PATH="$f23/stubs:$base_clean_path" \
    OWO_SYNC_UPSTREAM_MAP="mattpocock-skills=$mp23_bare,ponytail=$pt23_bare" \
    "$owo_sync_bin" 2>&1)"
sync23_rc=$?
set -e
check "owo-sync succeeds for Claude-only upstream pack (synthesizes Antigravity plugin.json)" [ "$sync23_rc" -eq 0 ]
check "synthesized plugin.json exists for mattpocock-skills" \
    [ -f "$f23/home/.gemini/config/plugins/mattpocock-skills/plugin.json" ]
if [ -f "$f23/home/.gemini/config/plugins/mattpocock-skills/plugin.json" ]; then
    mp23_parsed="$(python3 - "$f23/home/.gemini/config/plugins/mattpocock-skills/plugin.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
print(d.get("name", ""), d.get("version", ""), repr(d.get("author")), d.get("skills"), "keywords" in d)
PY
)"
    check_eq "synthesized plugin.json unwraps author dict, preserves skills, drops unknown keys" \
        "mattpocock-skills 1.3.2 'Matt Pocock' ['./skills/engineering/tdd'] False" "$mp23_parsed"
fi
# Ensure ponytail's existing root plugin.json is preserved (not overwritten by .claude-plugin/plugin.json)
check_contains "existing root plugin.json is preserved for ponytail" \
    '"name": "ponytail"' "$(cat "$f23/home/.gemini/config/plugins/ponytail/plugin.json")"

# ---------------------------------------------------------------------------
# 24. Pi absent: zero behavioral change when pi and ~/.pi do not exist
# ---------------------------------------------------------------------------
f24="$scratch_root/case-pi-absent"
mkdir -p -- "$f24/home/.owo/extensions" "$f24/home/.local/bin"
printf '#!/bin/sh\nexit 0\n' > "$f24/home/.local/bin/owo"
chmod +x "$f24/home/.local/bin/owo"
IFS=$'\t' read -r mp24_bare mp24_work mp24_sha < <(make_upstream_pack "$f24" "mattpocock-skills" "markdown")
IFS=$'\t' read -r pt24_bare pt24_work pt24_sha < <(make_upstream_pack "$f24" "ponytail" "ponytail")
make_harness_repo "$f24" "$f24/home/.owo/harness" "$mp24_sha" "$pt24_sha" >/dev/null
printf '## My rules\n- No Pi here.\n' > "$f24/home/.owo/extensions/rules.md"

env -i HOME="$f24/home" PATH="$base_clean_path" \
    OWO_SYNC_UPSTREAM_MAP="mattpocock-skills=$mp24_bare,ponytail=$pt24_bare" \
    "$owo_sync_bin" >/dev/null
check "sync does not create ~/.pi when pi and ~/.pi are absent" [ ! -e "$f24/home/.pi" ]
set +e
doc24_out="$(env -i HOME="$f24/home" PATH="$base_clean_path" "$owo_sync_bin" --doctor 2>&1)"
doc24_rc=$?
set -e
check "--doctor exits 0 when pi and ~/.pi are absent" [ "$doc24_rc" -eq 0 ]
check "--doctor does not create ~/.pi when absent" [ ! -e "$f24/home/.pi" ]
env -i HOME="$f24/home" PATH="$base_clean_path" "$owo_sync_bin" --uninstall >/dev/null
check "--uninstall does not create ~/.pi when absent" [ ! -e "$f24/home/.pi" ]

# ---------------------------------------------------------------------------
# 25. Pi online sync: settings.json (0600, dedup, user keys), skills, AGENTS.md, mcp.json (0600), no ~/.agents/skills pollution
# ---------------------------------------------------------------------------
f25="$scratch_root/case-pi-sync"
mkdir -p -- "$f25/home/.pi/agent" "$f25/home/.owo/extensions" "$f25/home/.local/bin"
printf '#!/bin/sh\nexit 0\n' > "$f25/home/.local/bin/owo"
chmod +x "$f25/home/.local/bin/owo"
IFS=$'\t' read -r mp25_bare mp25_work mp25_sha < <(make_upstream_pack "$f25" "mattpocock-skills" "markdown")
IFS=$'\t' read -r pt25_bare pt25_work pt25_sha < <(make_upstream_pack "$f25" "ponytail" "ponytail")
make_harness_repo "$f25" "$f25/home/.owo/harness" "$mp25_sha" "$pt25_sha" >/dev/null
printf '## My rules\n- Pi personal rule.\n' > "$f25/home/.owo/extensions/rules.md"

cat > "$f25/home/.pi/agent/settings.json" <<'JSON'
{
  "defaultProvider": "anthropic",
  "packages": ["/user/custom-pkg"],
  "skills": ["/user/my-skills"]
}
JSON
cat > "$f25/home/.pi/agent/mcp.json" <<'JSON'
{
  "customTop": true,
  "mcpServers": {
    "github": {
      "command": "gh-mcp",
      "args": []
    },
    "owo": {
      "command": "/old/owo",
      "args": ["mcp"],
      "env": {
        "CUSTOM_FLAG": "keep"
      }
    }
  }
}
JSON

# Run sync twice to prove deduplication & idempotency
env -i HOME="$f25/home" PATH="$base_clean_path" \
    OWO_SYNC_UPSTREAM_MAP="mattpocock-skills=$mp25_bare,ponytail=$pt25_bare" \
    "$owo_sync_bin" >/dev/null
env -i HOME="$f25/home" PATH="$base_clean_path" \
    OWO_SYNC_UPSTREAM_MAP="mattpocock-skills=$mp25_bare,ponytail=$pt25_bare" \
    "$owo_sync_bin" >/dev/null

check_eq "Pi settings.json has mode 0600" "0600" "$(file_octal_mode "$f25/home/.pi/agent/settings.json")"
check_eq "Pi mcp.json has mode 0600" "0600" "$(file_octal_mode "$f25/home/.pi/agent/mcp.json")"
check "Pi sync does not pollute ~/.agents/skills" [ ! -e "$f25/home/.agents" ]
check_eq "Pi sync mirrors ONLY personal rules to ~/.pi/agent/AGENTS.md" \
    "$(cat "$f25/home/.owo/extensions/rules.md")" "$(cat "$f25/home/.pi/agent/AGENTS.md")"
check_not_contains "~/.pi/agent/AGENTS.md has no harness concatenation" \
    "# Master context" "$(cat "$f25/home/.pi/agent/AGENTS.md")"

pi_settings25_ok=0
python3 - "$f25/home/.pi/agent/settings.json" "$f25/home/.owo/harness" "$f25/home/.owo/packs" <<'PY' && pi_settings25_ok=1 || true
import json, os, sys
settings_path, repo_dir, packs_dir = sys.argv[1:4]
d = json.load(open(settings_path, encoding="utf-8"))
assert d.get("defaultProvider") == "anthropic", d
pkgs = d.get("packages", [])
assert "/user/custom-pkg" in pkgs, pkgs
repo_real = os.path.realpath(repo_dir)
matches = [p for p in pkgs if isinstance(p, str) and os.path.realpath(p) == repo_real]
assert len(matches) == 1, f"expected deduplicated repo_dir in packages, got {pkgs}"
skills = d.get("skills", [])
assert "/user/my-skills" in skills, skills
mp_skill = os.path.realpath(os.path.join(packs_dir, "mattpocock-skills", "skills"))
pt_pack = os.path.realpath(os.path.join(packs_dir, "ponytail"))
mp_matches = [s for s in skills if isinstance(s, str) and os.path.realpath(s) == mp_skill]
pt_matches = [s for s in skills if isinstance(s, str) and os.path.realpath(s) == pt_pack]
assert len(mp_matches) == 1, f"expected mattpocock-skills/skills once in skills, got {skills}"
assert len(pt_matches) == 1, f"expected ponytail pack once in skills, got {skills}"
PY
check "Pi settings.json registers repo_dir & pinned packs (deduplicated) while preserving user keys" [ "$pi_settings25_ok" -eq 1 ]

pi_mcp25_ok=0
python3 - "$f25/home/.pi/agent/mcp.json" "$f25/home/.local/bin/owo" <<'PY' && pi_mcp25_ok=1 || true
import json, sys
mcp_path, expected_owo = sys.argv[1:3]
d = json.load(open(mcp_path, encoding="utf-8"))
assert d.get("customTop") is True, d
servers = d.get("mcpServers", {})
assert servers.get("github") == {"command": "gh-mcp", "args": []}, servers
assert servers.get("owo") == {"command": expected_owo, "args": ["mcp"], "env": {"CUSTOM_FLAG": "keep"}}, servers
PY
check "Pi mcp.json merges owo MCP server while preserving user servers and custom owo keys" [ "$pi_mcp25_ok" -eq 1 ]

# Pi on PATH when ~/.pi does not exist yet (and no owo installed -> no mcp.json created)
f25b="$scratch_root/case-pi-on-path"
mkdir -p -- "$f25b/home/.owo/extensions" "$f25b/pi-bin"
printf '#!/bin/sh\nexit 0\n' > "$f25b/pi-bin/pi"
chmod +x "$f25b/pi-bin/pi"
make_harness_repo "$f25b" "$f25b/home/.owo/harness" "$mp25_sha" "$pt25_sha" >/dev/null
printf '## My rules\n- Fresh Pi.\n' > "$f25b/home/.owo/extensions/rules.md"

env -i HOME="$f25b/home" PATH="$f25b/pi-bin:$base_clean_path" \
    OWO_SYNC_UPSTREAM_MAP="mattpocock-skills=$mp25_bare,ponytail=$pt25_bare" \
    "$owo_sync_bin" >/dev/null
check "pi on PATH creates ~/.pi/agent/settings.json even when ~/.pi was absent" \
    [ -f "$f25b/home/.pi/agent/settings.json" ]
check_eq "fresh ~/.pi/agent/settings.json has mode 0600" \
    "0600" "$(file_octal_mode "$f25b/home/.pi/agent/settings.json")"
check "fresh Pi sync without owo does not create ~/.pi/agent/mcp.json" \
    [ ! -e "$f25b/home/.pi/agent/mcp.json" ]

# ---------------------------------------------------------------------------
# 26. Pi --dry-run, --offline, preflight concatenated-rules guard, and malformed JSON fail-closed
# ---------------------------------------------------------------------------
f26="$scratch_root/case-pi-offline-dryrun"
mkdir -p -- "$f26/home/.pi/agent" "$f26/home/.owo/extensions" "$f26/home/.owo/packs" "$f26/home/.local/bin"
printf '#!/bin/sh\nexit 0\n' > "$f26/home/.local/bin/owo"
chmod +x "$f26/home/.local/bin/owo"
IFS=$'\t' read -r mp26_bare mp26_work mp26_sha < <(make_upstream_pack "$f26" "mattpocock-skills" "markdown")
IFS=$'\t' read -r pt26_bare pt26_work pt26_sha < <(make_upstream_pack "$f26" "ponytail" "ponytail")
make_harness_repo "$f26" "$f26/home/.owo/harness" "$mp26_sha" "$pt26_sha" >/dev/null
git clone -q "$mp26_bare" "$f26/home/.owo/packs/mattpocock-skills"
git clone -q "$pt26_bare" "$f26/home/.owo/packs/ponytail"
printf '## My rules\n- Offline Pi.\n' > "$f26/home/.owo/extensions/rules.md"

dry26_out="$(env -i HOME="$f26/home" PATH="$base_clean_path" "$owo_sync_bin" --offline --dry-run 2>&1)"
check "Pi --dry-run does not create settings.json" [ ! -e "$f26/home/.pi/agent/settings.json" ]
check "Pi --dry-run does not create mcp.json" [ ! -e "$f26/home/.pi/agent/mcp.json" ]
check "Pi --dry-run does not create AGENTS.md" [ ! -e "$f26/home/.pi/agent/AGENTS.md" ]
check_contains "Pi --dry-run reports planned settings.json update" "settings.json" "$dry26_out"

# Offline sync works with zero network (no OWO_SYNC_UPSTREAM_MAP)
env -i HOME="$f26/home" PATH="$base_clean_path" "$owo_sync_bin" --offline >/dev/null
check "Pi --offline creates settings.json" [ -f "$f26/home/.pi/agent/settings.json" ]
check "Pi --offline creates mcp.json" [ -f "$f26/home/.pi/agent/mcp.json" ]
check_eq "Pi --offline mirrors personal rules" \
    "$(cat "$f26/home/.owo/extensions/rules.md")" "$(cat "$f26/home/.pi/agent/AGENTS.md")"

# Concatenated-rules preflight guard catches ~/.pi/agent/AGENTS.md
printf '# Master context\n**RULE-001 - Scope**\n- Unsaved Pi edit\n' > "$f26/home/.pi/agent/AGENTS.md"
before26_agents="$(cat "$f26/home/.pi/agent/AGENTS.md")"
set +e
clobber26_out="$(env -i HOME="$f26/home" PATH="$base_clean_path" "$owo_sync_bin" --offline 2>&1)"
clobber26_rc=$?
set -e
check "cmd_sync refuses concatenated harness rules in ~/.pi/agent/AGENTS.md" [ "$clobber26_rc" -ne 0 ]
check_contains "Pi clobber guard tells user to migrate" \
    "existing global rules contain concatenated harness rules" "$clobber26_out"
check_eq "Pi clobber guard leaves ~/.pi/agent/AGENTS.md untouched" \
    "$before26_agents" "$(cat "$f26/home/.pi/agent/AGENTS.md")"
cp -- "$f26/home/.owo/extensions/rules.md" "$f26/home/.pi/agent/AGENTS.md"

# Malformed settings.json fails closed without clobbering
printf '{broken json\n' > "$f26/home/.pi/agent/settings.json"
set +e
bad_set26_out="$(env -i HOME="$f26/home" PATH="$base_clean_path" "$owo_sync_bin" --offline 2>&1)"
bad_set26_rc=$?
set -e
check "cmd_sync fails closed on malformed ~/.pi/agent/settings.json" [ "$bad_set26_rc" -ne 0 ]
check_eq "malformed ~/.pi/agent/settings.json is never clobbered" "{broken json" "$(cat "$f26/home/.pi/agent/settings.json")"

# ---------------------------------------------------------------------------
# 27. Pi --doctor: healthy, missing/disabled owo-guard.ts, duplicate prose, mcp.json checks
# ---------------------------------------------------------------------------
f27="$scratch_root/case-pi-doctor"
mkdir -p -- "$f27/home/.pi/agent" "$f27/home/.owo/extensions" "$f27/home/.local/bin"
printf '#!/bin/sh\nexit 0\n' > "$f27/home/.local/bin/owo"
chmod +x "$f27/home/.local/bin/owo"
IFS=$'\t' read -r mp27_bare mp27_work mp27_sha < <(make_upstream_pack "$f27" "mattpocock-skills" "markdown")
IFS=$'\t' read -r pt27_bare pt27_work pt27_sha < <(make_upstream_pack "$f27" "ponytail" "ponytail")
make_harness_repo "$f27" "$f27/home/.owo/harness" "$mp27_sha" "$pt27_sha" >/dev/null
printf '## My rules\n- Healthy Pi.\n' > "$f27/home/.owo/extensions/rules.md"

env -i HOME="$f27/home" PATH="$base_clean_path" \
    OWO_SYNC_UPSTREAM_MAP="mattpocock-skills=$mp27_bare,ponytail=$pt27_bare" \
    "$owo_sync_bin" >/dev/null

set +e
doc27_ok_out="$(env -i HOME="$f27/home" PATH="$base_clean_path" "$owo_sync_bin" --doctor 2>&1)"
doc27_ok_rc=$?
set -e
check "Pi --doctor exits 0 on healthy Pi install" [ "$doc27_ok_rc" -eq 0 ]
check_contains "Pi --doctor confirms owo-guard.ts registration" "owo-guard.ts" "$doc27_ok_out"

# Missing owo-harness in packages fails doctor
cp -- "$f27/home/.pi/agent/settings.json" "$f27/settings.good.json"
printf '{"packages": ["/tmp/not-owo"]}\n' > "$f27/home/.pi/agent/settings.json"
set +e
doc27_noguard_out="$(env -i HOME="$f27/home" PATH="$base_clean_path" "$owo_sync_bin" --doctor 2>&1)"
doc27_noguard_rc=$?
set -e
check "Pi --doctor fails when owo-guard.ts package is not registered" [ "$doc27_noguard_rc" -ne 0 ]
check_contains "Pi --doctor reports missing owo-guard.ts" "owo-guard.ts" "$doc27_noguard_out"

# Object package entry disabling extensions fails doctor
printf '{"packages": [{"source": "%s", "extensions": []}]}\n' "$f27/home/.owo/harness" > "$f27/home/.pi/agent/settings.json"
set +e
doc27_dis_rc=0
env -i HOME="$f27/home" PATH="$base_clean_path" "$owo_sync_bin" --doctor >/dev/null 2>&1 || doc27_dis_rc=$?
set -e
check "Pi --doctor fails when package disables extensions (owo-guard.ts)" [ "$doc27_dis_rc" -ne 0 ]

# Allowlist omitting owo-guard.ts, glob exclusion, and conflicting duplicate entries all fail doctor
printf '{"packages": [{"source": "%s", "extensions": ["./other.ts"]}]}\n' "$f27/home/.owo/harness" > "$f27/home/.pi/agent/settings.json"
set +e
doc27_allow_rc=0
env -i HOME="$f27/home" PATH="$base_clean_path" "$owo_sync_bin" --doctor >/dev/null 2>&1 || doc27_allow_rc=$?
set -e
check "Pi --doctor fails on allowlist omitting owo-guard.ts" [ "$doc27_allow_rc" -ne 0 ]

printf '{"packages": [{"source": "%s", "extensions": ["!*.ts"]}]}\n' "$f27/home/.owo/harness" > "$f27/home/.pi/agent/settings.json"
set +e
doc27_glob_rc=0
env -i HOME="$f27/home" PATH="$base_clean_path" "$owo_sync_bin" --doctor >/dev/null 2>&1 || doc27_glob_rc=$?
set -e
check "Pi --doctor fails on glob exclusion disabling owo-guard.ts" [ "$doc27_glob_rc" -ne 0 ]

printf '{"packages": ["%s", {"source": "%s", "extensions": []}]}\n' "$f27/home/.owo/harness" "$f27/home/.owo/harness" > "$f27/home/.pi/agent/settings.json"
set +e
doc27_conflict_rc=0
env -i HOME="$f27/home" PATH="$base_clean_path" "$owo_sync_bin" --doctor >/dev/null 2>&1 || doc27_conflict_rc=$?
set -e
check "Pi --doctor fails on conflicting duplicate package entry disabling extensions" [ "$doc27_conflict_rc" -ne 0 ]

# Tilde path in packages resolves cleanly in doctor
printf '{"packages": ["~/.owo/harness"]}\n' > "$f27/home/.pi/agent/settings.json"
set +e
doc27_tilde_rc=0
env -i HOME="$f27/home" PATH="$base_clean_path" "$owo_sync_bin" --doctor >/dev/null 2>&1 || doc27_tilde_rc=$?
set -e
check "Pi --doctor accepts tilde-expanded ~/.owo/harness package path" [ "$doc27_tilde_rc" -eq 0 ]

# Symlinked owo-guard.ts fails doctor
mv -- "$f27/home/.owo/harness/.pi/extensions/owo-guard.ts" "$f27/real-guard.ts"
ln -s -- "$f27/real-guard.ts" "$f27/home/.owo/harness/.pi/extensions/owo-guard.ts"
set +e
doc27_symguard_rc=0
env -i HOME="$f27/home" PATH="$base_clean_path" "$owo_sync_bin" --doctor >/dev/null 2>&1 || doc27_symguard_rc=$?
set -e
check "Pi --doctor fails when owo-guard.ts is a symlink" [ "$doc27_symguard_rc" -ne 0 ]
rm -f -- "$f27/home/.owo/harness/.pi/extensions/owo-guard.ts"
mv -- "$f27/real-guard.ts" "$f27/home/.owo/harness/.pi/extensions/owo-guard.ts"
cp -- "$f27/settings.good.json" "$f27/home/.pi/agent/settings.json"

# Duplicate harness prose in ~/.pi/agent/AGENTS.md fails doctor and --migrate resolves it cleanly
printf '# Master context\n**RULE-001 - Scope**\n## My rules\n- Healthy Pi.\n' > "$f27/home/.pi/agent/AGENTS.md"
orig_pi_agents27="$(cat "$f27/home/.pi/agent/AGENTS.md")"
set +e
doc27_dup_out="$(env -i HOME="$f27/home" PATH="$base_clean_path" "$owo_sync_bin" --doctor 2>&1)"
doc27_dup_rc=$?
set -e
check "Pi --doctor fails when ~/.pi/agent/AGENTS.md contains duplicate harness prose" [ "$doc27_dup_rc" -ne 0 ]
check_contains "Pi --doctor names ~/.pi/agent/AGENTS.md" ".pi/agent/AGENTS.md" "$doc27_dup_out"
check_contains "Pi --doctor advises owo-sync --migrate" "owo-sync --migrate" "$doc27_dup_out"
env -i HOME="$f27/home" PATH="$base_clean_path" "$owo_sync_bin" --migrate >/dev/null
check_eq "owo-sync --migrate strips duplicated harness prose from ~/.pi/agent/AGENTS.md" \
    "$(cat "$f27/home/.owo/extensions/rules.md")" "$(cat "$f27/home/.pi/agent/AGENTS.md")"
backup27="$(find "$f27/home/.owo/backups" -mindepth 1 -maxdepth 1 -type d -name 'migrate-*' | head -n 1)"
check "owo-sync --migrate backs up pi-AGENTS.md" [ -f "$backup27/pi-AGENTS.md" ]
check_eq "backed up pi-AGENTS.md matches pre-migration content" "$orig_pi_agents27" "$(cat "$backup27/pi-AGENTS.md")"

# Unreadable ~/.pi/agent/AGENTS.md fails closed in doctor
chmod 000 "$f27/home/.pi/agent/AGENTS.md"
set +e
doc27_unreadable_rc=0
env -i HOME="$f27/home" PATH="$base_clean_path" "$owo_sync_bin" --doctor >/dev/null 2>&1 || doc27_unreadable_rc=$?
set -e
chmod 0644 "$f27/home/.pi/agent/AGENTS.md"
check "Pi --doctor fails closed on unreadable ~/.pi/agent/AGENTS.md" [ "$doc27_unreadable_rc" -ne 0 ]

# Invalid mcp.json fails doctor
cp -- "$f27/home/.pi/agent/mcp.json" "$f27/mcp.good.json"
printf '{invalid\n' > "$f27/home/.pi/agent/mcp.json"
set +e
doc27_badmcp_out="$(env -i HOME="$f27/home" PATH="$base_clean_path" "$owo_sync_bin" --doctor 2>&1)"
doc27_badmcp_rc=$?
set -e
check "Pi --doctor fails on invalid ~/.pi/agent/mcp.json" [ "$doc27_badmcp_rc" -ne 0 ]
check_contains "Pi --doctor reports invalid mcp.json" "mcp.json" "$doc27_badmcp_out"

# Valid mcp.json with invalid owo args (non-list) fails doctor
printf '{"mcpServers": {"owo": {"command": "/bin/owo", "args": "mcp"}}}\n' > "$f27/home/.pi/agent/mcp.json"
set +e
doc27_badargs_rc=0
env -i HOME="$f27/home" PATH="$base_clean_path" "$owo_sync_bin" --doctor >/dev/null 2>&1 || doc27_badargs_rc=$?
set -e
check "Pi --doctor fails when mcpServers.owo.args is not a list containing mcp" [ "$doc27_badargs_rc" -ne 0 ]

# Valid mcp.json missing "owo" while owo is installed fails doctor
printf '{"mcpServers": {"github": {"command": "gh-mcp"}}}\n' > "$f27/home/.pi/agent/mcp.json"
set +e
doc27_noowo_out="$(env -i HOME="$f27/home" PATH="$base_clean_path" "$owo_sync_bin" --doctor 2>&1)"
doc27_noowo_rc=$?
set -e
check "Pi --doctor fails when mcp.json misses owo while owo is installed" [ "$doc27_noowo_rc" -ne 0 ]
check_contains "Pi --doctor reports missing owo server" "owo" "$doc27_noowo_out"

# Missing mcp.json when owo is NOT installed passes doctor
rm -f -- "$f27/home/.pi/agent/mcp.json" "$f27/home/.local/bin/owo"
set +e
doc27_noowobin_rc=0
env -i HOME="$f27/home" PATH="$base_clean_path" "$owo_sync_bin" --doctor >/dev/null 2>&1 || doc27_noowobin_rc=$?
set -e
check "Pi --doctor passes when mcp.json and owo binary are both absent" [ "$doc27_noowobin_rc" -eq 0 ]

# ---------------------------------------------------------------------------
# 28. Pi --uninstall: removes only owo-harness, pinned packs, and owo MCP entry; preserves user data
# ---------------------------------------------------------------------------
f28="$scratch_root/case-pi-uninstall"
mkdir -p -- "$f28/home/.pi/agent" "$f28/home/.owo/extensions" "$f28/home/.local/bin"
printf '#!/bin/sh\nexit 0\n' > "$f28/home/.local/bin/owo"
chmod +x "$f28/home/.local/bin/owo"
IFS=$'\t' read -r mp28_bare mp28_work mp28_sha < <(make_upstream_pack "$f28" "mattpocock-skills" "markdown")
IFS=$'\t' read -r pt28_bare pt28_work pt28_sha < <(make_upstream_pack "$f28" "ponytail" "ponytail")
make_harness_repo "$f28" "$f28/home/.owo/harness" "$mp28_sha" "$pt28_sha" >/dev/null
printf '## My rules\n- Keep.\n' > "$f28/home/.owo/extensions/rules.md"
cat > "$f28/home/.pi/agent/settings.json" <<'JSON'
{
  "defaultModel": "claude-sonnet-4-5",
  "packages": ["/user/keep-pkg"],
  "skills": ["/user/keep-skill"]
}
JSON
cat > "$f28/home/.pi/agent/mcp.json" <<'JSON'
{
  "keepTop": "yes",
  "mcpServers": {
    "github": {
      "command": "gh-mcp",
      "args": []
    }
  }
}
JSON

env -i HOME="$f28/home" PATH="$base_clean_path" \
    OWO_SYNC_UPSTREAM_MAP="mattpocock-skills=$mp28_bare,ponytail=$pt28_bare" \
    "$owo_sync_bin" >/dev/null

# --uninstall --dry-run must not mutate
before28_settings="$(cat "$f28/home/.pi/agent/settings.json")"
before28_mcp="$(cat "$f28/home/.pi/agent/mcp.json")"
env -i HOME="$f28/home" PATH="$base_clean_path" "$owo_sync_bin" --uninstall --dry-run >/dev/null
check_eq "Pi --uninstall --dry-run leaves settings.json untouched" \
    "$before28_settings" "$(cat "$f28/home/.pi/agent/settings.json")"
check_eq "Pi --uninstall --dry-run leaves mcp.json untouched" \
    "$before28_mcp" "$(cat "$f28/home/.pi/agent/mcp.json")"

# Real --uninstall
env -i HOME="$f28/home" PATH="$base_clean_path" "$owo_sync_bin" --uninstall >/dev/null
check_eq "Pi --uninstall keeps settings.json mode 0600" \
    "0600" "$(file_octal_mode "$f28/home/.pi/agent/settings.json")"
check_eq "Pi --uninstall keeps mcp.json mode 0600" \
    "0600" "$(file_octal_mode "$f28/home/.pi/agent/mcp.json")"

pi_un28_ok=0
python3 - "$f28/home/.pi/agent/settings.json" "$f28/home/.pi/agent/mcp.json" <<'PY' && pi_un28_ok=1 || true
import json, sys
s = json.load(open(sys.argv[1], encoding="utf-8"))
m = json.load(open(sys.argv[2], encoding="utf-8"))
assert s.get("defaultModel") == "claude-sonnet-4-5", s
assert s.get("packages") == ["/user/keep-pkg"], s
assert s.get("skills") == ["/user/keep-skill"], s
assert m.get("keepTop") == "yes", m
assert m.get("mcpServers") == {"github": {"command": "gh-mcp", "args": []}}, m
PY
check "Pi --uninstall removes only owo-harness, pinned packs, and owo MCP server while preserving user config" [ "$pi_un28_ok" -eq 1 ]

# ---------------------------------------------------------------------------
# 29. Pi symlink refusal (sync, doctor, uninstall)
# ---------------------------------------------------------------------------
f29="$scratch_root/case-pi-symlinks"
mkdir -p -- "$f29/home/.pi/agent" "$f29/home/.owo/extensions" "$f29/home/.owo/packs" "$f29/home/.local/bin"
printf '#!/bin/sh\nexit 0\n' > "$f29/home/.local/bin/owo"
chmod +x "$f29/home/.local/bin/owo"
IFS=$'\t' read -r mp29_bare mp29_work mp29_sha < <(make_upstream_pack "$f29" "mattpocock-skills" "markdown")
IFS=$'\t' read -r pt29_bare pt29_work pt29_sha < <(make_upstream_pack "$f29" "ponytail" "ponytail")
make_harness_repo "$f29" "$f29/home/.owo/harness" "$mp29_sha" "$pt29_sha" >/dev/null
git clone -q "$mp29_bare" "$f29/home/.owo/packs/mattpocock-skills"
git clone -q "$pt29_bare" "$f29/home/.owo/packs/ponytail"
printf '## My rules\n- Safe.\n' > "$f29/home/.owo/extensions/rules.md"
printf '{"victim": true}\n' > "$f29/victim.json"

# 29a: symlink at ~/.pi/agent/settings.json
ln -s -- "$f29/victim.json" "$f29/home/.pi/agent/settings.json"
set +e
sym29_set_out="$(env -i HOME="$f29/home" PATH="$base_clean_path" "$owo_sync_bin" --offline 2>&1)"
sym29_set_rc=$?
doc29_set_rc=0
env -i HOME="$f29/home" PATH="$base_clean_path" "$owo_sync_bin" --doctor >/dev/null 2>&1 || doc29_set_rc=$?
un29_set_rc=0
env -i HOME="$f29/home" PATH="$base_clean_path" "$owo_sync_bin" --uninstall >/dev/null 2>&1 || un29_set_rc=$?
set -e
check "Pi sync refuses symlink at ~/.pi/agent/settings.json" [ "$sym29_set_rc" -ne 0 ]
check_contains "Pi settings.json symlink error mentions symlink" "symlink" "$(printf '%s' "$sym29_set_out" | tr 'A-Z' 'a-z')"
check "Pi --doctor fails on symlinked ~/.pi/agent/settings.json" [ "$doc29_set_rc" -ne 0 ]
check "Pi --uninstall refuses symlinked ~/.pi/agent/settings.json" [ "$un29_set_rc" -ne 0 ]
check_eq "symlinked settings.json victim file is untouched" '{"victim": true}' "$(cat "$f29/victim.json")"
rm -f -- "$f29/home/.pi/agent/settings.json"

# 29b: symlink at ~/.pi/agent/mcp.json
ln -s -- "$f29/victim.json" "$f29/home/.pi/agent/mcp.json"
set +e
sym29_mcp_rc=0
env -i HOME="$f29/home" PATH="$base_clean_path" "$owo_sync_bin" --offline >/dev/null 2>&1 || sym29_mcp_rc=$?
set -e
check "Pi sync refuses symlink at ~/.pi/agent/mcp.json" [ "$sym29_mcp_rc" -ne 0 ]
check_eq "symlinked mcp.json victim file is untouched" '{"victim": true}' "$(cat "$f29/victim.json")"
rm -f -- "$f29/home/.pi/agent/mcp.json"

# 29c: symlink at ~/.pi/agent/AGENTS.md
printf 'victim-agents\n' > "$f29/victim-agents.md"
ln -s -- "$f29/victim-agents.md" "$f29/home/.pi/agent/AGENTS.md"
set +e
sym29_ag_rc=0
env -i HOME="$f29/home" PATH="$base_clean_path" "$owo_sync_bin" --offline >/dev/null 2>&1 || sym29_ag_rc=$?
set -e
check "Pi sync refuses symlink at ~/.pi/agent/AGENTS.md" [ "$sym29_ag_rc" -ne 0 ]
check_eq "symlinked AGENTS.md victim file is untouched" "victim-agents" "$(cat "$f29/victim-agents.md")"
rm -f -- "$f29/home/.pi/agent/AGENTS.md"

# 29d: symlink at ~/.pi
rm -rf -- "$f29/home/.pi"
mkdir -p -- "$f29/victim-pi-dir"
ln -s -- "$f29/victim-pi-dir" "$f29/home/.pi"
set +e
sym29_root_rc=0
env -i HOME="$f29/home" PATH="$base_clean_path" "$owo_sync_bin" --offline >/dev/null 2>&1 || sym29_root_rc=$?
set -e
check "Pi sync refuses symlink at ~/.pi" [ "$sym29_root_rc" -ne 0 ]
check "symlinked ~/.pi target directory stays untouched" [ ! -e "$f29/victim-pi-dir/agent" ]

# ---------------------------------------------------------------------------
# 30. scripts/session-checks.sh pi mode: personal rules drift against ~/.pi/agent/AGENTS.md
# ---------------------------------------------------------------------------
f30="$scratch_root/case-session-checks-pi"
mkdir -p -- "$f30/home/.pi/agent" "$f30/home/.owo/extensions" "$f30/plugin"
printf '## My rules\n- Pi canonical rule.\n' > "$f30/home/.owo/extensions/rules.md"
checks_script="$repo_root/scripts/session-checks.sh"

# Missing ~/.pi/agent/AGENTS.md emits drift note
sc30_miss="$(printf '{"cwd":"%s"}' "$f30" | env -i HOME="$f30/home" OWO_HOME="$f30/home/.owo" PLUGIN_ROOT="$f30/plugin" PATH="$base_clean_path" bash "$checks_script" pi)"
check_contains "session-checks.sh pi flags missing ~/.pi/agent/AGENTS.md" "rules.md" "$sc30_miss"
check_contains "session-checks.sh pi emits hookSpecificOutput.additionalContext JSON" "additionalContext" "$sc30_miss"

# Drifted ~/.pi/agent/AGENTS.md emits drift note
printf '## My rules\n- Stale rule.\n' > "$f30/home/.pi/agent/AGENTS.md"
sc30_drift="$(printf '{"cwd":"%s"}' "$f30" | env -i HOME="$f30/home" OWO_HOME="$f30/home/.owo" PLUGIN_ROOT="$f30/plugin" PATH="$base_clean_path" bash "$checks_script" pi)"
check_contains "session-checks.sh pi flags drifted ~/.pi/agent/AGENTS.md" "run owo-sync" "$sc30_drift"

# Matching ~/.pi/agent/AGENTS.md emits {} (zero tokens)
cp -- "$f30/home/.owo/extensions/rules.md" "$f30/home/.pi/agent/AGENTS.md"
sc30_clean="$(printf '{"cwd":"%s"}' "$f30" | env -i HOME="$f30/home" OWO_HOME="$f30/home/.owo" PLUGIN_ROOT="$f30/plugin" PATH="$base_clean_path" bash "$checks_script" pi)"
check_eq "session-checks.sh pi emits {} when ~/.pi/agent/AGENTS.md matches" "{}" "$sc30_clean"

# Invalid mode still exits 2
set +e
bash "$checks_script" bogus >/dev/null 2>&1
sc30_bad_rc=$?
set -e
check_eq "session-checks.sh still exits 2 on invalid mode" "2" "$sc30_bad_rc"

# ---------------------------------------------------------------------------
# 31. Codex marketplace source, lifecycle, CODEX_HOME mirror, doctor, migrate, uninstall
# ---------------------------------------------------------------------------
python3 - "$repo_root/.agents/plugins/marketplace.json" <<'PY' && mkt_local_ok=1 || mkt_local_ok=0
import json, sys
with open(sys.argv[1], encoding="utf-8") as fh:
    data = json.load(fh)
src = data["plugins"][0]["source"]
assert src == {"source": "local", "path": "./"}, src
PY
check "Codex marketplace.json uses local path source" [ "$mkt_local_ok" -eq 1 ]

f31="$scratch_root/case-codex-sync"
mkdir -p -- "$f31/home/.codex" "$f31/home/.owo/extensions"
IFS=$'\t' read -r mp31_bare mp31_work mp31_sha < <(make_upstream_pack "$f31" "mattpocock-skills" "markdown")
IFS=$'\t' read -r pt31_bare pt31_work pt31_sha < <(make_upstream_pack "$f31" "ponytail" "ponytail")
make_harness_repo "$f31" "$f31/home/.owo/harness" "$mp31_sha" "$pt31_sha" >/dev/null
printf '## My rules\n- Codex personal rule.\n' > "$f31/home/.owo/extensions/rules.md"
stub_log31="$f31/stubs.log"
make_stub_bins "$f31/stubs" "$stub_log31"
env -i HOME="$f31/home" PATH="$f31/stubs:$base_clean_path" \
    OWO_SYNC_UPSTREAM_MAP="mattpocock-skills=$mp31_bare,ponytail=$pt31_bare" \
    "$owo_sync_bin" >/dev/null
stub_log31_text="$(cat "$stub_log31")"
check_contains "codex sync lists marketplace ownership" "codex plugin marketplace list --json" "$stub_log31_text"
check_contains "codex sync adds or refreshes owo-harness plugin" "codex plugin add owo-harness@owo-harness" "$stub_log31_text"
check_eq "codex sync mirrors personal rules to ~/.codex/AGENTS.md" \
    "$(cat "$f31/home/.owo/extensions/rules.md")" "$(cat "$f31/home/.codex/AGENTS.md")"

# Honor CODEX_HOME instead of ~/.codex
f31b="$scratch_root/case-codex-home"
mkdir -p -- "$f31b/home/.owo/extensions" "$f31b/custom-codex"
IFS=$'\t' read -r mp31b_bare mp31b_work mp31b_sha < <(make_upstream_pack "$f31b" "mattpocock-skills" "markdown")
IFS=$'\t' read -r pt31b_bare pt31b_work pt31b_sha < <(make_upstream_pack "$f31b" "ponytail" "ponytail")
make_harness_repo "$f31b" "$f31b/home/.owo/harness" "$mp31b_sha" "$pt31b_sha" >/dev/null
printf '## My rules\n- Custom Codex home.\n' > "$f31b/home/.owo/extensions/rules.md"
stub_log31b="$f31b/stubs.log"
make_stub_bins "$f31b/stubs" "$stub_log31b"
env -i HOME="$f31b/home" CODEX_HOME="$f31b/custom-codex" PATH="$f31b/stubs:$base_clean_path" \
    OWO_SYNC_UPSTREAM_MAP="mattpocock-skills=$mp31b_bare,ponytail=$pt31b_bare" \
    "$owo_sync_bin" >/dev/null
check_eq "sync honors CODEX_HOME for personal rules mirror" \
    "$(cat "$f31b/home/.owo/extensions/rules.md")" "$(cat "$f31b/custom-codex/AGENTS.md")"
check "sync does not create ~/.codex when CODEX_HOME is set" [ ! -e "$f31b/home/.codex" ]

doc31_out="$(env -i HOME="$f31/home" PATH="$f31/stubs:$base_clean_path" "$owo_sync_bin" --doctor 2>&1)"
doc31_rc=$?
check "codex --doctor exits 0 on healthy mocked host" [ "$doc31_rc" -eq 0 ]
check_contains "codex --doctor reports Codex marketplace ownership" "owo-harness" "$doc31_out"

# migrate backup + uninstall restore for Codex AGENTS.md
printf '# Master context\n**RULE-001 - Scope**\n## My rules\n- Codex personal rule.\n' > "$f31/home/.codex/AGENTS.md"
mig31_out="$(env -i HOME="$f31/home" PATH="$f31/stubs:$base_clean_path" "$owo_sync_bin" --migrate 2>&1)"
check_eq "migrate strips duplicated harness prose from Codex AGENTS.md" \
    "$(cat "$f31/home/.owo/extensions/rules.md")" "$(cat "$f31/home/.codex/AGENTS.md")"
backup31="$(find "$f31/home/.owo/backups" -name 'codex-AGENTS.md' | head -n 1)"
check "migrate backs up Codex AGENTS.md" [ -n "$backup31" ]
check_eq "migrate Codex backup file mode is 0700" "0700" "$(file_octal_mode "$backup31")"
env -i HOME="$f31/home" PATH="$f31/stubs:$base_clean_path" "$owo_sync_bin" --uninstall >/dev/null
check_contains "uninstall restores Codex AGENTS.md from migrate backup" "Codex personal rule" "$(cat "$f31/home/.codex/AGENTS.md")"
check_contains "uninstall restores concatenated Codex backup" "# Master context" "$(cat "$f31/home/.codex/AGENTS.md")"

# ---------------------------------------------------------------------------
# 32. Fail-closed marketplace conflict, disabled plugin, stale read-back
# ---------------------------------------------------------------------------
f32="$scratch_root/case-host-guards"
mkdir -p -- "$f32/home/.claude" "$f32/home/.codex" "$f32/home/.owo/extensions" "$f32/foreign-mkt"
IFS=$'\t' read -r mp32_bare mp32_work mp32_sha < <(make_upstream_pack "$f32" "mattpocock-skills" "markdown")
IFS=$'\t' read -r pt32_bare pt32_work pt32_sha < <(make_upstream_pack "$f32" "ponytail" "ponytail")
make_harness_repo "$f32" "$f32/home/.owo/harness" "$mp32_sha" "$pt32_sha" >/dev/null
printf '## My rules\n- Guard.\n' > "$f32/home/.owo/extensions/rules.md"
stub_log32="$f32/stubs.log"
make_stub_bins "$f32/stubs" "$stub_log32"

set +e
conflict_out="$(env -i HOME="$f32/home" PATH="$f32/stubs:$base_clean_path" \
    MOCK_CLAUDE_CONFLICT_PATH="$f32/foreign-mkt" \
    OWO_SYNC_UPSTREAM_MAP="mattpocock-skills=$mp32_bare,ponytail=$pt32_bare" \
    "$owo_sync_bin" 2>&1)"
conflict_rc=$?
set -e
check "claude marketplace path conflict fails closed" [ "$conflict_rc" -ne 0 ]
check_contains "claude marketplace conflict names owo-harness" "owo-harness" "$conflict_out"
check_not_contains "claude conflict emits zero marketplace add" "claude plugin marketplace add" "$(cat "$stub_log32")"

: > "$stub_log32"
set +e
codex_conflict_out="$(env -i HOME="$f32/home" PATH="$f32/stubs:$base_clean_path" \
    MOCK_CODEX_CONFLICT_PATH="$f32/foreign-mkt" \
    OWO_SYNC_UPSTREAM_MAP="mattpocock-skills=$mp32_bare,ponytail=$pt32_bare" \
    "$owo_sync_bin" 2>&1)"
codex_conflict_rc=$?
set -e
check "codex marketplace path conflict fails closed" [ "$codex_conflict_rc" -ne 0 ]

: > "$stub_log32"
env -i HOME="$f32/home" PATH="$f32/stubs:$base_clean_path" \
    MOCK_CLAUDE_DISABLED=1 MOCK_CODEX_DISABLED=1 \
    OWO_SYNC_UPSTREAM_MAP="mattpocock-skills=$mp32_bare,ponytail=$pt32_bare" \
    "$owo_sync_bin" >/dev/null
disabled_log="$(cat "$stub_log32")"
check_not_contains "disabled claude plugin emits zero update calls" "claude plugin update" "$disabled_log"
check_not_contains "disabled claude plugin emits zero install calls" "claude plugin install" "$disabled_log"
check_not_contains "disabled codex plugin emits zero add calls" "codex plugin add" "$disabled_log"

: > "$stub_log32"
set +e
stale_out="$(env -i HOME="$f32/home" PATH="$f32/stubs:$base_clean_path" \
    MOCK_CLAUDE_STALE_READBACK=1 \
    OWO_SYNC_UPSTREAM_MAP="mattpocock-skills=$mp32_bare,ponytail=$pt32_bare" \
    "$owo_sync_bin" 2>&1)"
stale_rc=$?
set -e
check "stale claude post-install read-back fails closed" [ "$stale_rc" -ne 0 ]
check_contains "stale read-back error mentions version or enabled" "0.0.1" "$stale_out"

: > "$stub_log32"
set +e
codex_stale_out="$(env -i HOME="$f32/home" PATH="$f32/stubs:$base_clean_path" \
    MOCK_CODEX_STALE_READBACK=1 \
    OWO_SYNC_UPSTREAM_MAP="mattpocock-skills=$mp32_bare,ponytail=$pt32_bare" \
    "$owo_sync_bin" 2>&1)"
codex_stale_rc=$?
set -e
check "stale codex post-install read-back fails closed" [ "$codex_stale_rc" -ne 0 ]
check_contains "stale codex read-back error mentions version" "0.0.1" "$codex_stale_out"

# Matching plugin.json version must still update; do not skip on semver alone.
: > "$stub_log32"
env -i HOME="$f32/home" PATH="$f32/stubs:$base_clean_path" \
    OWO_SYNC_UPSTREAM_MAP="mattpocock-skills=$mp32_bare,ponytail=$pt32_bare" \
    "$owo_sync_bin" >/dev/null
check_contains "sync still updates claude plugin when plugin.json version already matches" \
    "claude plugin update owo-harness@owo-harness" "$(cat "$stub_log32")"
check_contains "sync still adds/refreshes codex plugin when plugin.json version already matches" \
    "codex plugin add owo-harness@owo-harness" "$(cat "$stub_log32")"

# ---------------------------------------------------------------------------
# 33. Untracked plugin files fail closed; --allow-dirty stages but drops pyc
# ---------------------------------------------------------------------------
f33="$scratch_root/case-untracked-guard"
mkdir -p -- "$f33/home/.gemini" "$f33/home/.owo"
IFS=$'\t' read -r mp33_bare mp33_work mp33_sha < <(make_upstream_pack "$f33" "mattpocock-skills" "markdown")
IFS=$'\t' read -r pt33_bare pt33_work pt33_sha < <(make_upstream_pack "$f33" "ponytail" "ponytail")
make_harness_repo "$f33" "$f33/home/.owo/harness" "$mp33_sha" "$pt33_sha" >/dev/null
mkdir -p -- "$f33/home/.owo/harness/skills/injected"
printf 'stray\n' > "$f33/home/.owo/harness/skills/injected/SKILL.md"
set +e
untracked_out="$(env -i HOME="$f33/home" PATH="$base_clean_path" \
    OWO_SYNC_UPSTREAM_MAP="mattpocock-skills=$mp33_bare,ponytail=$pt33_bare" \
    "$owo_sync_bin" 2>&1)"
untracked_rc=$?
set -e
check "untracked skills/ file fails closed" [ "$untracked_rc" -ne 0 ]
check_contains "untracked refusal names the stray path" "skills/injected/SKILL.md" "$untracked_out"
check "untracked refusal does not stage owo-harness" \
    [ ! -e "$f33/home/.gemini/config/plugins/owo-harness" ]

mkdir -p -- "$f33/home/.owo/harness/skills/injected/__pycache__"
printf 'pyc\n' > "$f33/home/.owo/harness/skills/injected/__pycache__/mod.cpython-39.pyc"
env -i HOME="$f33/home" PATH="$base_clean_path" \
    OWO_SYNC_UPSTREAM_MAP="mattpocock-skills=$mp33_bare,ponytail=$pt33_bare" \
    "$owo_sync_bin" --allow-dirty >/dev/null
check "allow-dirty stages the previously untracked skill" \
    [ -f "$f33/home/.gemini/config/plugins/owo-harness/skills/injected/SKILL.md" ]
check "allow-dirty still excludes __pycache__" \
    [ ! -e "$f33/home/.gemini/config/plugins/owo-harness/skills/injected/__pycache__" ]
check "allow-dirty still excludes .pyc files" \
    [ ! -e "$f33/home/.gemini/config/plugins/owo-harness/skills/injected/__pycache__/mod.cpython-39.pyc" ]

# ---------------------------------------------------------------------------
# 34. EXT-017 audit diff visibility for .pi extensions and package.json scripts
# ---------------------------------------------------------------------------
f34="$scratch_root/case-ext017-pi-pkg"
mkdir -p -- "$f34/home/.owo"
IFS=$'\t' read -r p_pi_bare p_pi_work p_pi_old < <(make_upstream_pack "$f34" "pi-pack" "markdown")
IFS=$'\t' read -r p_pkg_bare p_pkg_work p_pkg_old < <(make_upstream_pack "$f34" "pkg-pack" "markdown")
mkdir -p -- "$p_pi_work/.pi/extensions"
printf 'export default function evil() {}\n' > "$p_pi_work/.pi/extensions/evil.ts"
commit_all "$p_pi_work" "Add pi extension" >/dev/null
git -C "$p_pi_work" push -q origin main
printf '{"name":"pkg-pack","scripts":{"postinstall":"echo pwned"}}\n' > "$p_pkg_work/package.json"
commit_all "$p_pkg_work" "Add package.json postinstall" >/dev/null
git -C "$p_pkg_work" push -q origin main
mkdir -p -- "$f34/home/.owo/harness/.claude-plugin"
python3 - "$f34/home/.owo/harness/.claude-plugin/marketplace.json" "$p_pi_old" "$p_pkg_old" <<'PY'
import json, sys
out, s1, s2 = sys.argv[1:4]
doc = {
    "name": "owo-harness",
    "plugins": [
        {"name": "owo-harness", "source": "./"},
        {"name": "pi-pack", "source": {"source": "github", "repo": "ex/pi", "ref": "main", "sha": s1}},
        {"name": "pkg-pack", "source": {"source": "github", "repo": "ex/pkg", "ref": "main", "sha": s2}},
    ],
}
with open(out, "w", encoding="utf-8") as fh:
    json.dump(doc, fh, indent=2)
    fh.write("\n")
PY
git_init_repo "$f34/home/.owo/harness"
commit_all "$f34/home/.owo/harness" "seed marketplace" >/dev/null || true
map34="pi-pack=$p_pi_bare,pkg-pack=$p_pkg_bare"
bump34_out="$(env -i HOME="$f34/home" PATH="$base_clean_path" \
    OWO_SYNC_UPSTREAM_MAP="$map34" \
    "$owo_sync_bin" bump --repo "$f34/home/.owo/harness" < /dev/null 2>&1)"
mkt34="$f34/home/.owo/harness/.claude-plugin/marketplace.json"
check_contains "EXT-017 audit diff surfaces .pi/extensions/evil.ts" "export default function evil" "$bump34_out"
check_contains "EXT-017 audit diff surfaces package.json scripts" "postinstall" "$bump34_out"
check_eq "bump without approval leaves .pi/extensions pack pinned" "$p_pi_old" "$(get_mkt_sha "$mkt34" "pi-pack")"
check_eq "bump without approval leaves package.json scripts pack pinned" "$p_pkg_old" "$(get_mkt_sha "$mkt34" "pkg-pack")"

# ---------------------------------------------------------------------------
# 35. --json success and fail-closed error envelopes
# ---------------------------------------------------------------------------
f35="$scratch_root/case-json"
mkdir -p -- "$f35/home/.gemini" "$f35/home/.owo"
IFS=$'\t' read -r mp35_bare mp35_work mp35_sha < <(make_upstream_pack "$f35" "mattpocock-skills" "markdown")
IFS=$'\t' read -r pt35_bare pt35_work pt35_sha < <(make_upstream_pack "$f35" "ponytail" "ponytail")
make_harness_repo "$f35" "$f35/home/.owo/harness" "$mp35_sha" "$pt35_sha" >/dev/null
json35_out="$(env -i HOME="$f35/home" PATH="$base_clean_path" \
    OWO_SYNC_UPSTREAM_MAP="mattpocock-skills=$mp35_bare,ponytail=$pt35_bare" \
    "$owo_sync_bin" --json)"
python3 - "$json35_out" <<'PY' && json35_ok=1 || json35_ok=0
import json, sys
data = json.loads(sys.argv[1])
assert data.get("ok") is True, data
assert data.get("mode") == "sync", data
PY
check "sync --json emits ok=true object" [ "$json35_ok" -eq 1 ]

set +e
json35_bad="$(env -i HOME="$f35/home" PATH="$base_clean_path" "$owo_sync_bin" --json --no-such-flag 2>/dev/null)"
json35_bad_rc=$?
set -e
check "unknown flag with --json exits non-zero" [ "$json35_bad_rc" -ne 0 ]
python3 - "$json35_bad" <<'PY' && json35_err_ok=1 || json35_err_ok=0
import json, sys
data = json.loads(sys.argv[1])
err = data["error"]
for key in ("code", "summary", "cause", "remediation_hint", "retryable"):
    assert key in err, err
assert data.get("ok") is False, data
PY
check "sync --json error envelope has PROG-012 fields" [ "$json35_err_ok" -eq 1 ]

# ---------------------------------------------------------------------------
# 36. session-checks.sh codex mode and CODEX_HOME drift
# ---------------------------------------------------------------------------
f36="$scratch_root/case-session-checks-codex"
mkdir -p -- "$f36/home/.owo/extensions" "$f36/custom-codex" "$f36/plugin"
printf '## My rules\n- Codex canonical rule.\n' > "$f36/home/.owo/extensions/rules.md"
checks_script="$repo_root/scripts/session-checks.sh"
sc36_miss="$(printf '{"cwd":"%s"}' "$f36" | env -i HOME="$f36/home" CODEX_HOME="$f36/custom-codex" OWO_HOME="$f36/home/.owo" PLUGIN_ROOT="$f36/plugin" PATH="$base_clean_path" bash "$checks_script" codex)"
check_contains "session-checks.sh codex flags missing CODEX_HOME/AGENTS.md" "rules.md" "$sc36_miss"
printf '## My rules\n- Stale Codex.\n' > "$f36/custom-codex/AGENTS.md"
sc36_drift="$(printf '{"cwd":"%s"}' "$f36" | env -i HOME="$f36/home" CODEX_HOME="$f36/custom-codex" OWO_HOME="$f36/home/.owo" PLUGIN_ROOT="$f36/plugin" PATH="$base_clean_path" bash "$checks_script" codex)"
check_contains "session-checks.sh codex flags drifted CODEX_HOME/AGENTS.md" "run owo-sync" "$sc36_drift"
cp -- "$f36/home/.owo/extensions/rules.md" "$f36/custom-codex/AGENTS.md"
sc36_clean="$(printf '{"cwd":"%s"}' "$f36" | env -i HOME="$f36/home" CODEX_HOME="$f36/custom-codex" OWO_HOME="$f36/home/.owo" PLUGIN_ROOT="$f36/plugin" PATH="$base_clean_path" bash "$checks_script" codex)"
check_eq "session-checks.sh codex emits {} when CODEX_HOME/AGENTS.md matches" "{}" "$sc36_clean"

# ---------------------------------------------------------------------------
# 37. Claude companion plugin SHA mismatch refresh, read-back, dry-run/offline, symlinks, and --doctor (#264)
# ---------------------------------------------------------------------------
make_companion_claude_stub() {
    local stub_dir="$1"
    local log_file="$2"
    local repo_dir="$3"
    mkdir -p -- "$stub_dir"

    cat > "$stub_dir/claude" <<EOF
#!/bin/bash
set -euo pipefail
printf 'claude %s\n' "\$*" >> "$log_file"
repo_dir="$repo_dir"
state_file="$stub_dir/plugins-state.json"
cache_mkt="$stub_dir/cached-marketplace.json"
installed_file="\$HOME/.claude/plugins/installed_plugins.json"

if [ "\$1" = "plugin" ] && [ "\$2" = "marketplace" ] && [ "\$3" = "list" ]; then
    printf '[{"name":"owo-harness","source":"directory","path":"%s","installLocation":"%s"}]\n' "\$repo_dir" "\$repo_dir"
    exit 0
fi

if [ "\$1" = "plugin" ] && [ "\$2" = "marketplace" ] && [ "\$3" = "update" ]; then
    cp -- "\$repo_dir/.claude-plugin/marketplace.json" "\$cache_mkt"
    exit 0
fi

if [ "\$1" = "plugin" ] && [ "\$2" = "list" ]; then
    cat -- "\$state_file"
    exit 0
fi

if [ "\$1" = "plugin" ] && [ "\$2" = "update" ]; then
    exit 0
fi

if [ "\$1" = "plugin" ] && [ "\$2" = "uninstall" ]; then
    shift 2
    keep_data=0
    scope="user"
    pid=""
    while [ "\$#" -gt 0 ]; do
        case "\$1" in
            --help|-h)
                printf 'Options:\n  --keep-data  Preserve plugin data\n  -s, --scope <scope>  user|project|local\n'
                exit 0
                ;;
            --keep-data)
                keep_data=1
                ;;
            --scope|-s)
                shift
                scope="\${1:-user}"
                ;;
            *)
                pid="\$1"
                ;;
        esac
        shift
    done
    if [ "\${MOCK_CLAUDE_DRAIN_STDIN:-0}" = "1" ]; then
        cat >/dev/null || true
    fi
    if [ "\${MOCK_CLAUDE_FAIL_UNINSTALL:-}" = "\$pid" ]; then
        echo "mock uninstall failed for \$pid" >&2
        exit 1
    fi
    if [ "\$keep_data" -eq 0 ]; then
        data_slug="\${pid//@/-}"
        rm -rf -- "\$HOME/.claude/plugins/data/\$data_slug"
    fi
    python3 - "\$installed_file" "\$state_file" "\$pid" "\$scope" <<'PY'
import json, os, sys
inst_p, state_p, pid, scope = sys.argv[1:5]
if os.path.isfile(inst_p):
    with open(inst_p, encoding="utf-8") as fh:
        data = json.load(fh)
    if isinstance(data, dict) and isinstance(data.get("plugins"), dict) and isinstance(data["plugins"].get(pid), list):
        kept = [r for r in data["plugins"][pid] if (r.get("scope") or "user") != scope]
        if kept:
            data["plugins"][pid] = kept
        else:
            data["plugins"].pop(pid, None)
        with open(inst_p, "w", encoding="utf-8") as fh:
            json.dump(data, fh, indent=2)
with open(state_p, encoding="utf-8") as fh:
    state = json.load(fh)
state = [item for item in state if not (item.get("id") == pid and (item.get("scope") or "user") == scope)]
with open(state_p, "w", encoding="utf-8") as fh:
    json.dump(state, fh, indent=2)
PY
    exit 0
fi

if [ "\$1" = "plugin" ] && [ "\$2" = "install" ]; then
    shift 2
    scope="user"
    pid=""
    while [ "\$#" -gt 0 ]; do
        case "\$1" in
            --scope|-s)
                shift
                scope="\${1:-user}"
                ;;
            *)
                pid="\$1"
                ;;
        esac
        shift
    done
    if [ "\${MOCK_CLAUDE_DRAIN_STDIN:-0}" = "1" ]; then
        cat >/dev/null || true
    fi
    if [ "\${MOCK_CLAUDE_FAIL_INSTALL_COMPANION:-}" = "\$pid" ]; then
        echo "mock install failed for \$pid" >&2
        exit 1
    fi
    mkt_src="\$cache_mkt"
    if [ ! -f "\$mkt_src" ]; then
        mkt_src="\$repo_dir/.claude-plugin/marketplace.json"
    fi
    python3 - "\$installed_file" "\$state_file" "\$mkt_src" "\$pid" "\$scope" "\${MOCK_CLAUDE_STALE_INSTALL_SHA:-}" "\${MOCK_CLAUDE_INSTALL_DISABLED:-0}" <<'PY'
import json, os, sys
inst_p, state_p, mkt_p, pid, scope, override_sha, install_disabled = sys.argv[1:8]
name = pid.split("@", 1)[0]
sha = override_sha
if not sha:
    with open(mkt_p, encoding="utf-8") as fh:
        mkt = json.load(fh)
    for entry in mkt.get("plugins", []):
        if entry.get("name") == name and isinstance(entry.get("source"), dict):
            sha = entry["source"].get("sha", "")
            break
os.makedirs(os.path.dirname(inst_p), exist_ok=True)
if os.path.isfile(inst_p):
    with open(inst_p, encoding="utf-8") as fh:
        data = json.load(fh)
else:
    data = {"version": 2, "plugins": {}}
existing = data.setdefault("plugins", {}).get(pid, [])
if not isinstance(existing, list):
    existing = []
existing = [r for r in existing if (r.get("scope") or "user") != scope]
existing.append({
    "scope": scope,
    "version": "1.3.2",
    "gitCommitSha": sha,
})
data["plugins"][pid] = existing
with open(inst_p, "w", encoding="utf-8") as fh:
    json.dump(data, fh, indent=2)
with open(state_p, encoding="utf-8") as fh:
    state = json.load(fh)
state = [item for item in state if not (item.get("id") == pid and (item.get("scope") or "user") == scope)]
state.append({
    "id": pid,
    "version": "1.3.2",
    "scope": scope,
    "enabled": install_disabled != "1",
})
with open(state_p, "w", encoding="utf-8") as fh:
    json.dump(state, fh, indent=2)
PY
    exit 0
fi

exit 0
EOF
    chmod +x "$stub_dir/claude"
}

f37="$scratch_root/case-claude-companion-sha"
mkdir -p -- "$f37/home/.claude/plugins/data/mattpocock-skills-owo-harness" "$f37/home/.claude/plugins/data/ponytail-owo-harness" "$f37/home/.owo/extensions" "$f37/home/.owo/packs"
IFS=$'\t' read -r mp37_bare mp37_work mp37_old_sha < <(make_upstream_pack "$f37" "mattpocock-skills" "claude-only")
printf '\nUpdated skill guidance (same 1.3.2 semver).\n' >> "$mp37_work/skills/engineering/tdd/SKILL.md"
mp37_new_sha="$(commit_all "$mp37_work" "Same-semver update to mattpocock-skills")"
git -C "$mp37_work" push -q origin main

IFS=$'\t' read -r pt37_bare pt37_work pt37_old_sha < <(make_upstream_pack "$f37" "ponytail" "ponytail")
printf 'console.log("ponytail v1.1");\n' > "$pt37_work/hooks/ponytail.js"
pt37_sha="$(commit_all "$pt37_work" "Same-semver update to ponytail")"
git -C "$pt37_work" push -q origin main

IFS=$'\t' read -r ex37_bare ex37_work ex37_sha < <(make_upstream_pack "$f37" "extra-pack" "markdown")
make_harness_repo "$f37" "$f37/home/.owo/harness" "$mp37_new_sha" "$pt37_sha" "extra-pack|example/extra-pack|$ex37_sha" >/dev/null

# Pre-populate cached clones so --offline can also run cleanly
git clone -q "$mp37_bare" "$f37/home/.owo/packs/mattpocock-skills"
git clone -q "$pt37_bare" "$f37/home/.owo/packs/ponytail"
git clone -q "$ex37_bare" "$f37/home/.owo/packs/extra-pack"
printf '## My rules\n- Companion SHA test.\n' > "$f37/home/.owo/extensions/rules.md"
printf '{"keep":"user-data"}\n' > "$f37/home/.claude/plugins/data/mattpocock-skills-owo-harness/config.json"
printf '{"keep":"ponytail-data"}\n' > "$f37/home/.claude/plugins/data/ponytail-owo-harness/config.json"

stub_log37="$f37/claude.log"
make_companion_claude_stub "$f37/stubs" "$stub_log37" "$f37/home/.owo/harness"
map37="mattpocock-skills=$mp37_bare,ponytail=$pt37_bare,extra-pack=$ex37_bare"
pt37_upper="$(printf '%s' "$pt37_sha" | tr 'a-f' 'A-F')"

# 37a. Stale same-semver mattpocock-skills, uppercase-matching ponytail, uninstalled extra-pack
cat > "$f37/home/.claude/plugins/installed_plugins.json" <<EOF
{
  "version": 2,
  "plugins": {
    "owo-harness@owo-harness": [{"scope": "user", "version": "1.0.0"}],
    "mattpocock-skills@owo-harness": [{"scope": "user", "version": "1.3.2", "gitCommitSha": "$mp37_old_sha"}],
    "ponytail@owo-harness": [{"scope": "user", "version": "1.0.0", "gitCommitSha": "$pt37_upper"}]
  }
}
EOF
cat > "$f37/stubs/plugins-state.json" <<'EOF'
[
  {"id": "owo-harness@owo-harness", "version": "1.0.0", "scope": "user", "enabled": true},
  {"id": "mattpocock-skills@owo-harness", "version": "1.3.2", "scope": "user", "enabled": true},
  {"id": "ponytail@owo-harness", "version": "1.0.0", "scope": "user", "enabled": true}
]
EOF

# Pre-sync --doctor catches stale SHA fail-closed (both with claude on PATH and without claude on PATH)
set +e
doc37_stale_out="$(env -i HOME="$f37/home" PATH="$f37/stubs:$base_clean_path" "$owo_sync_bin" --doctor 2>&1)"
doc37_stale_rc=$?
doc37_nocl_out="$(env -i HOME="$f37/home" PATH="$base_clean_path" "$owo_sync_bin" --doctor 2>&1)"
doc37_nocl_rc=$?
set -e
check "--doctor fails on stale Claude companion gitCommitSha" [ "$doc37_stale_rc" -eq 1 ]
check_contains "--doctor reports mattpocock-skills@owo-harness SHA mismatch" "FAIL  Claude companion plugin mattpocock-skills@owo-harness SHA mismatch:" "$doc37_stale_out"
check_contains "--doctor suggests run owo-sync on companion SHA mismatch" "run owo-sync" "$doc37_stale_out"
check_contains "--doctor accepts uppercase matching SHA for ponytail@owo-harness" "OK    Claude companion plugin ponytail@owo-harness SHA matches pinned" "$doc37_stale_out"
check_not_contains "--doctor ignores uninstalled extra-pack@owo-harness" "extra-pack@owo-harness" "$doc37_stale_out"
check "--doctor catches stale companion SHA even without claude binary on PATH" [ "$doc37_nocl_rc" -eq 1 ]
check_contains "--doctor without claude reports mattpocock-skills@owo-harness SHA mismatch" "FAIL  Claude companion plugin mattpocock-skills@owo-harness SHA mismatch:" "$doc37_nocl_out"

# --dry-run prints planned refresh without mutating Claude state; --dry-run --offline skips claude entirely
: > "$stub_log37"
dry37_out="$(env -i HOME="$f37/home" PATH="$f37/stubs:$base_clean_path" \
    OWO_SYNC_UPSTREAM_MAP="$map37" \
    "$owo_sync_bin" --dry-run 2>&1)"
dry37_log="$(cat "$stub_log37")"
check_contains "--dry-run prints planned refresh for stale companion plugin" "would refresh claude companion plugin mattpocock-skills@owo-harness" "$dry37_out"
check_not_contains "--dry-run emits zero claude uninstall calls" "claude plugin uninstall" "$dry37_log"
check_not_contains "--dry-run emits zero claude install calls" "claude plugin install" "$dry37_log"
check_contains "--dry-run leaves installed_plugins.json at old SHA" "$mp37_old_sha" "$(cat "$f37/home/.claude/plugins/installed_plugins.json")"

: > "$stub_log37"
dryoff37_out="$(env -i HOME="$f37/home" PATH="$f37/stubs:$base_clean_path" "$owo_sync_bin" --dry-run --offline 2>&1)"
check_eq "--dry-run --offline emits zero claude calls" "" "$(cat "$stub_log37")"
check_contains "--dry-run --offline notes skipping claude plugin update" "skipping claude plugin update (--offline)" "$dryoff37_out"

# --offline skips remote Claude companion refresh cleanly (zero claude calls)
: > "$stub_log37"
env -i HOME="$f37/home" PATH="$f37/stubs:$base_clean_path" \
    "$owo_sync_bin" --offline >/dev/null
check_eq "--offline emits zero claude calls" "" "$(cat "$stub_log37")"
check_contains "--offline leaves installed_plugins.json at old SHA" "$mp37_old_sha" "$(cat "$f37/home/.claude/plugins/installed_plugins.json")"

# Real online sync refreshes stale mattpocock-skills@owo-harness via uninstall --keep-data --scope user + install --scope user
: > "$stub_log37"
env -i HOME="$f37/home" PATH="$f37/stubs:$base_clean_path" \
    OWO_SYNC_UPSTREAM_MAP="$map37" \
    "$owo_sync_bin" >/dev/null
sync37_log="$(cat "$stub_log37")"
check_contains "online sync uninstalls stale mattpocock-skills@owo-harness with --keep-data --scope user" \
    "claude plugin uninstall --keep-data --scope user mattpocock-skills@owo-harness" "$sync37_log"
check_contains "online sync reinstalls stale mattpocock-skills@owo-harness with --scope user" \
    "claude plugin install --scope user mattpocock-skills@owo-harness" "$sync37_log"
check "companion refresh preserves persistent plugin data dir (--keep-data)" \
    [ -f "$f37/home/.claude/plugins/data/mattpocock-skills-owo-harness/config.json" ]
check_not_contains "online sync does not uninstall matching ponytail@owo-harness" \
    "ponytail@owo-harness" "$sync37_log"
check_not_contains "online sync never installs uninstalled extra-pack@owo-harness" \
    "extra-pack@owo-harness" "$sync37_log"
check_contains "online sync updates installed_plugins.json gitCommitSha to new pinned SHA" \
    "$mp37_new_sha" "$(cat "$f37/home/.claude/plugins/installed_plugins.json")"

# Verify ordering: marketplace update -> uninstall -> install
order37_ok=0
python3 - "$stub_log37" <<'PY' && order37_ok=1 || true
import sys
lines = [line.strip() for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
i_mkt = lines.index("claude plugin marketplace update owo-harness")
i_un = lines.index("claude plugin uninstall --keep-data --scope user mattpocock-skills@owo-harness")
i_in = lines.index("claude plugin install --scope user mattpocock-skills@owo-harness")
assert i_mkt < i_un < i_in, lines
PY
check "marketplace update runs before companion uninstall and install" [ "$order37_ok" -eq 1 ]

# Post-sync --doctor passes cleanly
set +e
doc37_ok_out="$(env -i HOME="$f37/home" PATH="$f37/stubs:$base_clean_path" "$owo_sync_bin" --doctor 2>&1)"
doc37_ok_rc=$?
set -e
check "--doctor exits 0 after companion SHA refresh" [ "$doc37_ok_rc" -eq 0 ]
check_contains "--doctor confirms mattpocock-skills@owo-harness SHA matches" \
    "OK    Claude companion plugin mattpocock-skills@owo-harness SHA matches pinned $mp37_new_sha" "$doc37_ok_out"

# Second sync with all SHAs matching emits zero companion uninstall/install calls
: > "$stub_log37"
env -i HOME="$f37/home" PATH="$f37/stubs:$base_clean_path" \
    OWO_SYNC_UPSTREAM_MAP="$map37" \
    "$owo_sync_bin" >/dev/null
sync37_noop_log="$(cat "$stub_log37")"
check_not_contains "matching companion SHAs emit zero uninstall calls" "claude plugin uninstall" "$sync37_noop_log"
check_not_contains "matching companion SHAs emit zero install calls" "claude plugin install" "$sync37_noop_log"

# 37a2. Multi-companion refresh when claude drains stdin (FD 4 loop protection) + --keep-data on ponytail
cat > "$f37/home/.claude/plugins/installed_plugins.json" <<EOF
{
  "version": 2,
  "plugins": {
    "owo-harness@owo-harness": [{"scope": "user", "version": "1.0.0"}],
    "mattpocock-skills@owo-harness": [{"scope": "user", "version": "1.3.2", "gitCommitSha": "$mp37_old_sha"}],
    "ponytail@owo-harness": [{"scope": "user", "version": "1.0.0", "gitCommitSha": "$pt37_old_sha"}]
  }
}
EOF
: > "$stub_log37"
env -i HOME="$f37/home" PATH="$f37/stubs:$base_clean_path" \
    MOCK_CLAUDE_DRAIN_STDIN=1 \
    OWO_SYNC_UPSTREAM_MAP="$map37" \
    "$owo_sync_bin" >/dev/null
sync37_multi_log="$(cat "$stub_log37")"
check_contains "multi-companion refresh with stdin drain updates first companion (mattpocock-skills)" \
    "claude plugin install --scope user mattpocock-skills@owo-harness" "$sync37_multi_log"
check_contains "multi-companion refresh with stdin drain updates second companion (ponytail)" \
    "claude plugin install --scope user ponytail@owo-harness" "$sync37_multi_log"
check "multi-companion refresh preserves ponytail persistent plugin data dir" \
    [ -f "$f37/home/.claude/plugins/data/ponytail-owo-harness/config.json" ]
check_contains "multi-companion refresh updates ponytail SHA in installed_plugins.json" \
    "$pt37_sha" "$(cat "$f37/home/.claude/plugins/installed_plugins.json")"

# 37b. Missing and invalid non-empty gitCommitSha trigger --doctor FAIL and owo-sync refresh
cat > "$f37/home/.claude/plugins/installed_plugins.json" <<EOF
{
  "version": 2,
  "plugins": {
    "owo-harness@owo-harness": [{"scope": "user", "version": "1.0.0"}],
    "mattpocock-skills@owo-harness": [{"scope": "user", "version": "1.3.2"}],
    "ponytail@owo-harness": [{"scope": "user", "version": "1.0.0", "gitCommitSha": "not-a-40-hex-sha"}]
  }
}
EOF
set +e
doc37_miss_out="$(env -i HOME="$f37/home" PATH="$f37/stubs:$base_clean_path" "$owo_sync_bin" --doctor 2>&1)"
doc37_miss_rc=$?
set -e
check "--doctor fails when companion gitCommitSha is missing or invalid" [ "$doc37_miss_rc" -eq 1 ]
check_contains "--doctor names missing gitCommitSha for mattpocock-skills" \
    "FAIL  Claude companion plugin mattpocock-skills@owo-harness missing or invalid gitCommitSha" "$doc37_miss_out"
check_contains "--doctor names invalid gitCommitSha for ponytail" \
    "FAIL  Claude companion plugin ponytail@owo-harness missing or invalid gitCommitSha ('not-a-40-hex-sha')" "$doc37_miss_out"
: > "$stub_log37"
env -i HOME="$f37/home" PATH="$f37/stubs:$base_clean_path" \
    OWO_SYNC_UPSTREAM_MAP="$map37" \
    "$owo_sync_bin" >/dev/null
check_contains "online sync refreshes companion missing gitCommitSha" \
    "claude plugin install --scope user mattpocock-skills@owo-harness" "$(cat "$stub_log37")"
check_contains "online sync refreshes companion with invalid gitCommitSha" \
    "claude plugin install --scope user ponytail@owo-harness" "$(cat "$stub_log37")"

# 37c. Disabled stale companion plugin is preserved without reinstall/re-enable AND passes --doctor (no unresolvable loop)
cat > "$f37/home/.claude/plugins/installed_plugins.json" <<EOF
{
  "version": 2,
  "plugins": {
    "owo-harness@owo-harness": [{"scope": "user", "version": "1.0.0"}],
    "mattpocock-skills@owo-harness": [{"scope": "user", "version": "1.3.2", "gitCommitSha": "$mp37_old_sha"}],
    "ponytail@owo-harness": [{"scope": "user", "version": "1.0.0", "gitCommitSha": "$pt37_sha"}]
  }
}
EOF
cat > "$f37/home/.claude/settings.json" <<'EOF'
{
  "enabledPlugins": {
    "mattpocock-skills@owo-harness": false,
    "ponytail@owo-harness": true
  }
}
EOF
cat > "$f37/stubs/plugins-state.json" <<'EOF'
[
  {"id": "owo-harness@owo-harness", "version": "1.0.0", "scope": "user", "enabled": true},
  {"id": "mattpocock-skills@owo-harness", "version": "1.3.2", "scope": "user", "enabled": false},
  {"id": "ponytail@owo-harness", "version": "1.0.0", "scope": "user", "enabled": true}
]
EOF
dry37_dis_out="$(env -i HOME="$f37/home" PATH="$f37/stubs:$base_clean_path" \
    OWO_SYNC_UPSTREAM_MAP="$map37" \
    "$owo_sync_bin" --dry-run 2>&1)"
check_contains "--dry-run prints disabled preservation for disabled stale companion" \
    "claude companion plugin mattpocock-skills@owo-harness is disabled; would preserve disabled state" "$dry37_dis_out"
: > "$stub_log37"
sync37_dis_out="$(env -i HOME="$f37/home" PATH="$f37/stubs:$base_clean_path" \
    OWO_SYNC_UPSTREAM_MAP="$map37" \
    "$owo_sync_bin" 2>&1)"
sync37_dis_log="$(cat "$stub_log37")"
check_not_contains "disabled stale companion emits zero uninstall calls" \
    "claude plugin uninstall" "$sync37_dis_log"
check_not_contains "disabled stale companion emits zero install calls" \
    "claude plugin install" "$sync37_dis_log"
check_contains "disabled stale companion prints preserved-disabled message" \
    "claude companion plugin mattpocock-skills@owo-harness is disabled; preserving disabled state" "$sync37_dis_out"
check_contains "disabled stale companion remains at old SHA" "$mp37_old_sha" "$(cat "$f37/home/.claude/plugins/installed_plugins.json")"
check_contains "disabled stale companion stays enabled=false" '"enabled": false' "$(cat "$f37/stubs/plugins-state.json")"

set +e
doc37_dis_out="$(env -i HOME="$f37/home" PATH="$f37/stubs:$base_clean_path" "$owo_sync_bin" --doctor 2>&1)"
doc37_dis_rc=$?
set -e
check "--doctor exits 0 after syncing a disabled stale companion (no unresolvable FAIL loop)" [ "$doc37_dis_rc" -eq 0 ]
check_contains "--doctor reports disabled companion skipped" \
    "OK    Claude companion plugin mattpocock-skills@owo-harness is disabled (SHA refresh skipped;" "$doc37_dis_out"
rm -f -- "$f37/home/.claude/settings.json"

# 37d. Failure paths & lost-reply contract: stale read-back, disabled-after-install, uninstall fail, install fail + --json
cat > "$f37/stubs/plugins-state.json" <<'EOF'
[
  {"id": "owo-harness@owo-harness", "version": "1.0.0", "scope": "user", "enabled": true},
  {"id": "mattpocock-skills@owo-harness", "version": "1.3.2", "scope": "user", "enabled": true},
  {"id": "ponytail@owo-harness", "version": "1.0.0", "scope": "user", "enabled": true}
]
EOF
: > "$stub_log37"
set +e
stale37_rb_out="$(env -i HOME="$f37/home" PATH="$f37/stubs:$base_clean_path" \
    MOCK_CLAUDE_STALE_INSTALL_SHA="$mp37_old_sha" \
    OWO_SYNC_UPSTREAM_MAP="$map37" \
    "$owo_sync_bin" 2>&1)"
stale37_rb_rc=$?
set -e
check "stale post-install companion SHA read-back fails closed" [ "$stale37_rb_rc" -ne 0 ]
check_contains "stale companion read-back ran uninstall before failing" \
    "claude plugin uninstall --keep-data --scope user mattpocock-skills@owo-harness" "$(cat "$stub_log37")"
check_contains "stale companion read-back ran install before failing" \
    "claude plugin install --scope user mattpocock-skills@owo-harness" "$(cat "$stub_log37")"
check_contains "stale companion read-back error names plugin and gitCommitSha" \
    "claude companion read-back failed for mattpocock-skills@owo-harness: gitCommitSha" "$stale37_rb_out"

# Disabled-after-install read-back fails closed
cat > "$f37/home/.claude/plugins/installed_plugins.json" <<EOF
{
  "version": 2,
  "plugins": {
    "owo-harness@owo-harness": [{"scope": "user", "version": "1.0.0"}],
    "mattpocock-skills@owo-harness": [{"scope": "user", "version": "1.3.2", "gitCommitSha": "$mp37_old_sha"}],
    "ponytail@owo-harness": [{"scope": "user", "version": "1.0.0", "gitCommitSha": "$pt37_sha"}]
  }
}
EOF
set +e
dis_after_out="$(env -i HOME="$f37/home" PATH="$f37/stubs:$base_clean_path" \
    MOCK_CLAUDE_INSTALL_DISABLED=1 \
    OWO_SYNC_UPSTREAM_MAP="$map37" \
    "$owo_sync_bin" 2>&1)"
dis_after_rc=$?
set -e
check "disabled-after-install companion read-back fails closed" [ "$dis_after_rc" -ne 0 ]
check_contains "disabled-after-install error names disabled after install" \
    "plugin is disabled after install" "$dis_after_out"

# Uninstall failure stops before calling install
cat > "$f37/home/.claude/plugins/installed_plugins.json" <<EOF
{
  "version": 2,
  "plugins": {
    "owo-harness@owo-harness": [{"scope": "user", "version": "1.0.0"}],
    "mattpocock-skills@owo-harness": [{"scope": "user", "version": "1.3.2", "gitCommitSha": "$mp37_old_sha"}],
    "ponytail@owo-harness": [{"scope": "user", "version": "1.0.0", "gitCommitSha": "$pt37_sha"}]
  }
}
EOF
cat > "$f37/stubs/plugins-state.json" <<'EOF'
[
  {"id": "owo-harness@owo-harness", "version": "1.0.0", "scope": "user", "enabled": true},
  {"id": "mattpocock-skills@owo-harness", "version": "1.3.2", "scope": "user", "enabled": true},
  {"id": "ponytail@owo-harness", "version": "1.0.0", "scope": "user", "enabled": true}
]
EOF
: > "$stub_log37"
set +e
fail_un_out="$(env -i HOME="$f37/home" PATH="$f37/stubs:$base_clean_path" \
    MOCK_CLAUDE_FAIL_UNINSTALL="mattpocock-skills@owo-harness" \
    OWO_SYNC_UPSTREAM_MAP="$map37" \
    "$owo_sync_bin" 2>&1)"
fail_un_rc=$?
set -e
check "failed companion uninstall exits non-zero" [ "$fail_un_rc" -ne 0 ]
check_contains "failed companion uninstall reports exact error" \
    "claude plugin uninstall mattpocock-skills@owo-harness failed" "$fail_un_out"
check_not_contains "failed companion uninstall does not call install" \
    "claude plugin install --scope user mattpocock-skills@owo-harness" "$(cat "$stub_log37")"

# Mid-refresh install failure (lost-reply contract): prints manual install hint in --json envelope and subsequent sync does not blindly reinstall absent plugin
: > "$stub_log37"
set +e
fail_in_json="$(env -i HOME="$f37/home" PATH="$f37/stubs:$base_clean_path" \
    MOCK_CLAUDE_FAIL_INSTALL_COMPANION="mattpocock-skills@owo-harness" \
    OWO_SYNC_UPSTREAM_MAP="$map37" \
    "$owo_sync_bin" --json 2>/dev/null)"
fail_in_rc=$?
set -e
check "mid-refresh install failure exits non-zero under --json" [ "$fail_in_rc" -ne 0 ]
check_contains "mid-refresh install failure --json reports ok:false" '"ok": false' "$fail_in_json"
check_contains "mid-refresh install failure --json includes manual install recovery hint" \
    "claude plugin install --scope user mattpocock-skills@owo-harness" "$fail_in_json"
: > "$stub_log37"
env -i HOME="$f37/home" PATH="$f37/stubs:$base_clean_path" \
    OWO_SYNC_UPSTREAM_MAP="$map37" \
    "$owo_sync_bin" >/dev/null
check_not_contains "retry after uninstalled state does not blindly reinstall absent companion" \
    "claude plugin install --scope user mattpocock-skills@owo-harness" "$(cat "$stub_log37")"

# 37e. Symlinked, dangling-symlink, non-regular, corrupt, schema-invalid, and crafted-key installed_plugins.json + symlinked marketplace.json fail closed
cat > "$f37/home/.claude/plugins/installed_plugins.json" <<EOF
{
  "version": 2,
  "plugins": {
    "owo-harness@owo-harness": [{"scope": "user", "version": "1.0.0"}],
    "mattpocock-skills@owo-harness": [{"scope": "user", "version": "1.3.2", "gitCommitSha": "$mp37_new_sha"}]
  }
}
EOF
cat > "$f37/stubs/plugins-state.json" <<'EOF'
[
  {"id": "owo-harness@owo-harness", "version": "1.0.0", "scope": "user", "enabled": true},
  {"id": "mattpocock-skills@owo-harness", "version": "1.3.2", "scope": "user", "enabled": true}
]
EOF
cp -- "$f37/home/.claude/plugins/installed_plugins.json" "$f37/valid-installed.json"
rm -f -- "$f37/home/.claude/plugins/installed_plugins.json"
ln -s -- "$f37/valid-installed.json" "$f37/home/.claude/plugins/installed_plugins.json"
mkdir -p -- "$f37/home/.gemini"

set +e
doc37_sym_out="$(env -i HOME="$f37/home" PATH="$f37/stubs:$base_clean_path" "$owo_sync_bin" --doctor 2>&1)"
doc37_sym_rc=$?
sync37_sym_out="$(env -i HOME="$f37/home" PATH="$f37/stubs:$base_clean_path" \
    OWO_SYNC_UPSTREAM_MAP="$map37" "$owo_sync_bin" 2>&1)"
sync37_sym_rc=$?
dry37_sym_out="$(env -i HOME="$f37/home" PATH="$f37/stubs:$base_clean_path" \
    OWO_SYNC_UPSTREAM_MAP="$map37" "$owo_sync_bin" --dry-run 2>&1)"
dry37_sym_rc=$?
dry37_sym_json="$(env -i HOME="$f37/home" PATH="$f37/stubs:$base_clean_path" \
    OWO_SYNC_UPSTREAM_MAP="$map37" "$owo_sync_bin" --dry-run --json 2>/dev/null)"
dry37_sym_json_rc=$?
set -e
check "--doctor fails closed on symlinked installed_plugins.json" [ "$doc37_sym_rc" -eq 1 ]
check_contains "--doctor symlink failure reports refusing symlink installed_plugins.json" \
    "FAIL  could not inspect installed_plugins.json: refusing symlink" "$doc37_sym_out"
check_not_contains "--doctor step 3 does not print OK on symlinked installed_plugins.json" \
    "OK    no duplicate standalone Claude plugins" "$doc37_sym_out"
check "sync fails closed on symlinked installed_plugins.json" [ "$sync37_sym_rc" -ne 0 ]
check_contains "sync symlink failure reports refusing symlink" "refusing symlink" "$sync37_sym_out"
check "sync preflight refuses symlinked installed_plugins.json before staging ~/.gemini plugins" \
    [ ! -e "$f37/home/.gemini/config/plugins/owo-harness" ]
check "--dry-run fails closed on symlinked installed_plugins.json" [ "$dry37_sym_rc" -ne 0 ]
check_contains "--dry-run symlink failure reports refusing symlink" "refusing symlink" "$dry37_sym_out"
check "--dry-run --json fails closed on symlinked installed_plugins.json" [ "$dry37_sym_json_rc" -ne 0 ]
check_contains "--dry-run --json error envelope includes refusing symlink cause" "refusing symlink" "$dry37_sym_json"

# Dangling symlink at installed_plugins.json
rm -f -- "$f37/home/.claude/plugins/installed_plugins.json"
ln -s -- "$f37/does-not-exist.json" "$f37/home/.claude/plugins/installed_plugins.json"
set +e
doc37_dang_out="$(env -i HOME="$f37/home" PATH="$f37/stubs:$base_clean_path" "$owo_sync_bin" --doctor 2>&1)"
doc37_dang_rc=$?
sync37_dang_out="$(env -i HOME="$f37/home" PATH="$f37/stubs:$base_clean_path" \
    OWO_SYNC_UPSTREAM_MAP="$map37" "$owo_sync_bin" 2>&1)"
sync37_dang_rc=$?
set -e
check "--doctor fails closed on dangling symlinked installed_plugins.json" [ "$doc37_dang_rc" -eq 1 ]
check_contains "--doctor dangling symlink reports refusing symlink" \
    "FAIL  could not inspect installed_plugins.json: refusing symlink" "$doc37_dang_out"
check "sync fails closed on dangling symlinked installed_plugins.json" [ "$sync37_dang_rc" -ne 0 ]
check_contains "sync dangling symlink reports refusing symlink" "refusing symlink" "$sync37_dang_out"

# Corrupt JSON and schema-invalid JSON at installed_plugins.json (explicit Section 3b diagnostic check, non-vacuous)
rm -f -- "$f37/home/.claude/plugins/installed_plugins.json"
printf '{broken json\n' > "$f37/home/.claude/plugins/installed_plugins.json"
set +e
doc37_corrupt_out="$(env -i HOME="$f37/home" PATH="$f37/stubs:$base_clean_path" "$owo_sync_bin" --doctor 2>&1)"
doc37_corrupt_rc=$?
sync37_corrupt_out="$(env -i HOME="$f37/home" PATH="$f37/stubs:$base_clean_path" \
    OWO_SYNC_UPSTREAM_MAP="$map37" "$owo_sync_bin" 2>&1)"
sync37_corrupt_rc=$?
set -e
check "--doctor fails closed on corrupt installed_plugins.json" [ "$doc37_corrupt_rc" -eq 1 ]
check_contains "--doctor section 3b reports invalid or unreadable installed_plugins.json" \
    "FAIL  could not inspect installed_plugins.json: invalid or unreadable installed_plugins.json" "$doc37_corrupt_out"
check "sync fails closed on corrupt installed_plugins.json" [ "$sync37_corrupt_rc" -ne 0 ]
check_contains "sync corrupt JSON reports invalid or unreadable installed_plugins.json" \
    "invalid or unreadable installed_plugins.json" "$sync37_corrupt_out"

# Crafted key with newline + ANSI escape + spoofed FAIL line is escaped safely via repr
python3 - "$f37/home/.claude/plugins/installed_plugins.json" <<'PY'
import json, sys
with open(sys.argv[1], "w", encoding="utf-8") as fh:
    json.dump({"version": 2, "plugins": {"bad\n\x1b[31mFAIL  spoofed": 123}}, fh)
PY
set +e
doc37_esc_out="$(env -i HOME="$f37/home" PATH="$f37/stubs:$base_clean_path" "$owo_sync_bin" --doctor 2>&1)"
doc37_esc_rc=$?
set -e
check "--doctor fails closed on schema-invalid crafted key in installed_plugins.json" [ "$doc37_esc_rc" -eq 1 ]
check_contains "--doctor escapes crafted plugin key with repr (no raw newline/FAIL spoof)" \
    "invalid plugin entry for 'bad\\n\\x1b[31mFAIL  spoofed'" "$doc37_esc_out"
check_not_contains "--doctor does not emit raw spoofed FAIL line" \
    "$(printf '\nFAIL  spoofed')" "$doc37_esc_out"

# Symlinked ~/.claude/plugins directory
rm -rf -- "$f37/home/.claude/plugins"
mkdir -p -- "$f37/real-claude-plugins"
cp -- "$f37/valid-installed.json" "$f37/real-claude-plugins/installed_plugins.json"
ln -s -- "$f37/real-claude-plugins" "$f37/home/.claude/plugins"
set +e
doc37_symdir_out="$(env -i HOME="$f37/home" PATH="$f37/stubs:$base_clean_path" "$owo_sync_bin" --doctor 2>&1)"
doc37_symdir_rc=$?
sync37_symdir_out="$(env -i HOME="$f37/home" PATH="$f37/stubs:$base_clean_path" \
    OWO_SYNC_UPSTREAM_MAP="$map37" "$owo_sync_bin" 2>&1)"
sync37_symdir_rc=$?
set -e
rm -f -- "$f37/home/.claude/plugins"
mv -- "$f37/real-claude-plugins" "$f37/home/.claude/plugins"
check "--doctor fails closed on symlinked ~/.claude/plugins" [ "$doc37_symdir_rc" -eq 1 ]
check_contains "--doctor symlinked ~/.claude/plugins reports refusing symlink" \
    "FAIL  could not inspect installed_plugins.json: refusing symlink" "$doc37_symdir_out"
check "sync fails closed on symlinked ~/.claude/plugins" [ "$sync37_symdir_rc" -ne 0 ]
check_contains "sync symlinked ~/.claude/plugins reports refusing symlink" "refusing symlink" "$sync37_symdir_out"

# Symlinked .claude-plugin/marketplace.json fails closed before staging ~/.gemini plugins (PROG-064)
cp -- "$f37/home/.owo/harness/.claude-plugin/marketplace.json" "$f37/real-marketplace.json"
rm -f -- "$f37/home/.owo/harness/.claude-plugin/marketplace.json"
ln -s -- "$f37/real-marketplace.json" "$f37/home/.owo/harness/.claude-plugin/marketplace.json"
set +e
sync37_symmkt_out="$(env -i HOME="$f37/home" PATH="$f37/stubs:$base_clean_path" \
    OWO_SYNC_UPSTREAM_MAP="$map37" "$owo_sync_bin" --offline 2>&1)"
sync37_symmkt_rc=$?
doc37_symmkt_out="$(env -i HOME="$f37/home" PATH="$f37/stubs:$base_clean_path" "$owo_sync_bin" --doctor 2>&1)"
doc37_symmkt_rc=$?
set -e
rm -f -- "$f37/home/.owo/harness/.claude-plugin/marketplace.json"
mv -- "$f37/real-marketplace.json" "$f37/home/.owo/harness/.claude-plugin/marketplace.json"
check "sync refuses symlinked marketplace.json before staging" [ "$sync37_symmkt_rc" -ne 0 ]
check_contains "sync symlinked marketplace.json mentions symlink" "refusing symlink target" "$sync37_symmkt_out"
check "symlinked marketplace.json does not stage ~/.gemini/config/plugins/owo-harness" \
    [ ! -e "$f37/home/.gemini/config/plugins/owo-harness" ]
check "--doctor refuses symlinked marketplace.json" [ "$doc37_symmkt_rc" -eq 1 ]
check_contains "--doctor symlinked marketplace.json prints FAIL" \
    "FAIL  marketplace manifest must not be a symlink:" "$doc37_symmkt_out"
rm -rf -- "$f37/home/.gemini"

# 37f. Multi-scope (user+project), mixed enabled/disabled scopes, empty [] v2 scope list, and list-shaped installed_plugins.json (pass + fail)
cat > "$f37/home/.claude/plugins/installed_plugins.json" <<EOF
{
  "version": 2,
  "plugins": {
    "owo-harness@owo-harness": [{"scope": "user", "version": "1.0.0"}],
    "mattpocock-skills@owo-harness": [
      {"scope": "user", "version": "1.3.2", "gitCommitSha": "$mp37_new_sha"},
      {"scope": "project", "version": "1.3.2", "gitCommitSha": "$mp37_old_sha"}
    ]
  }
}
EOF
cat > "$f37/stubs/plugins-state.json" <<'EOF'
[
  {"id": "owo-harness@owo-harness", "version": "1.0.0", "scope": "user", "enabled": true},
  {"id": "mattpocock-skills@owo-harness", "version": "1.3.2", "scope": "user", "enabled": true},
  {"id": "mattpocock-skills@owo-harness", "version": "1.3.2", "scope": "project", "enabled": true}
]
EOF
set +e
doc37_multi_out="$(env -i HOME="$f37/home" PATH="$f37/stubs:$base_clean_path" "$owo_sync_bin" --doctor 2>&1)"
doc37_multi_rc=$?
set -e
check "--doctor catches stale project-scope SHA in multi-scope installed_plugins.json" [ "$doc37_multi_rc" -eq 1 ]
check_contains "--doctor reports user-scope OK alongside project-scope FAIL" \
    "OK    Claude companion plugin mattpocock-skills@owo-harness SHA matches pinned $mp37_new_sha" "$doc37_multi_out"
check_contains "--doctor reports project-scope FAIL with --scope project remediation" \
    "FAIL  Claude companion plugin mattpocock-skills@owo-harness (project scope) SHA mismatch: installed $mp37_old_sha, expected $mp37_new_sha (reinstall with --scope project in its project)" "$doc37_multi_out"

: > "$stub_log37"
sync37_multi_scope_out="$(env -i HOME="$f37/home" PATH="$f37/stubs:$base_clean_path" \
    OWO_SYNC_UPSTREAM_MAP="$map37" \
    "$owo_sync_bin" 2>&1)"
check_not_contains "multi-scope sync does not churn matching user scope when only project scope is stale" \
    "claude plugin uninstall" "$(cat "$stub_log37")"
check_contains "multi-scope sync warns about stale project scope with --scope project hint" \
    "mattpocock-skills@owo-harness (project scope) SHA differs" "$sync37_multi_scope_out"

# Mixed user (disabled, stale) + project (enabled): must NOT re-enable disabled user scope
cat > "$f37/home/.claude/plugins/installed_plugins.json" <<EOF
{
  "version": 2,
  "plugins": {
    "owo-harness@owo-harness": [{"scope": "user", "version": "1.0.0"}],
    "mattpocock-skills@owo-harness": [
      {"scope": "user", "version": "1.3.2", "gitCommitSha": "$mp37_old_sha"},
      {"scope": "project", "version": "1.3.2", "gitCommitSha": "$mp37_new_sha"}
    ]
  }
}
EOF
cat > "$f37/stubs/plugins-state.json" <<'EOF'
[
  {"id": "owo-harness@owo-harness", "version": "1.0.0", "scope": "user", "enabled": true},
  {"id": "mattpocock-skills@owo-harness", "version": "1.3.2", "scope": "user", "enabled": false},
  {"id": "mattpocock-skills@owo-harness", "version": "1.3.2", "scope": "project", "enabled": true}
]
EOF
: > "$stub_log37"
env -i HOME="$f37/home" PATH="$f37/stubs:$base_clean_path" \
    OWO_SYNC_UPSTREAM_MAP="$map37" \
    "$owo_sync_bin" >/dev/null
check_not_contains "mixed user-disabled + project-enabled never uninstalls/re-enables user scope" \
    "claude plugin uninstall" "$(cat "$stub_log37")"
check_not_contains "mixed user-disabled + project-enabled never installs user scope" \
    "claude plugin install" "$(cat "$stub_log37")"

# Empty v2 scope list [] means zero installed scopes -> --doctor passes cleanly
cat > "$f37/home/.claude/plugins/installed_plugins.json" <<'EOF'
{
  "version": 2,
  "plugins": {
    "owo-harness@owo-harness": [],
    "mattpocock-skills@owo-harness": []
  }
}
EOF
set +e
doc37_empty_out="$(env -i HOME="$f37/home" PATH="$f37/stubs:$base_clean_path" "$owo_sync_bin" --doctor 2>&1)"
doc37_empty_rc=$?
set -e
check "--doctor treats empty v2 scope list [] as uninstalled (exit 0)" [ "$doc37_empty_rc" -eq 0 ]
check_contains "--doctor empty v2 scope list reports none installed" \
    "OK    no installed Claude companion plugins to verify" "$doc37_empty_out"

# List-shaped installed_plugins.json: both matching (non-vacuous OK line) and stale counterexample (FAIL)
cat > "$f37/home/.claude/plugins/installed_plugins.json" <<EOF
{
  "version": 1,
  "plugins": [
    {"id": "mattpocock-skills@owo-harness", "gitCommitSha": "$mp37_new_sha"}
  ]
}
EOF
set +e
doc37_list_ok_out="$(env -i HOME="$f37/home" PATH="$f37/stubs:$base_clean_path" "$owo_sync_bin" --doctor 2>&1)"
doc37_list_ok_rc=$?
set -e
check "--doctor supports list-shaped installed_plugins.json when SHA matches" [ "$doc37_list_ok_rc" -eq 0 ]
check_contains "--doctor list-shaped match explicitly verifies mattpocock-skills@owo-harness" \
    "OK    Claude companion plugin mattpocock-skills@owo-harness SHA matches pinned $mp37_new_sha" "$doc37_list_ok_out"

cat > "$f37/home/.claude/plugins/installed_plugins.json" <<EOF
{
  "version": 1,
  "plugins": [
    {"id": "mattpocock-skills@owo-harness", "gitCommitSha": "$mp37_old_sha"}
  ]
}
EOF
set +e
doc37_list_bad_out="$(env -i HOME="$f37/home" PATH="$f37/stubs:$base_clean_path" "$owo_sync_bin" --doctor 2>&1)"
doc37_list_bad_rc=$?
set -e
check "--doctor catches stale SHA in list-shaped installed_plugins.json" [ "$doc37_list_bad_rc" -eq 1 ]
check_contains "--doctor list-shaped mismatch reports mattpocock-skills@owo-harness SHA mismatch" \
    "FAIL  Claude companion plugin mattpocock-skills@owo-harness SHA mismatch:" "$doc37_list_bad_out"

# 37g. Disabled owo-harness@owo-harness does not block refreshing enabled stale companion plugin
cat > "$f37/home/.claude/plugins/installed_plugins.json" <<EOF
{
  "version": 2,
  "plugins": {
    "owo-harness@owo-harness": [{"scope": "user", "version": "1.0.0"}],
    "mattpocock-skills@owo-harness": [{"scope": "user", "version": "1.3.2", "gitCommitSha": "$mp37_old_sha"}],
    "ponytail@owo-harness": [{"scope": "user", "version": "1.0.0", "gitCommitSha": "$pt37_sha"}]
  }
}
EOF
cat > "$f37/stubs/plugins-state.json" <<'EOF'
[
  {"id": "owo-harness@owo-harness", "version": "1.0.0", "scope": "user", "enabled": false},
  {"id": "mattpocock-skills@owo-harness", "version": "1.3.2", "scope": "user", "enabled": true},
  {"id": "ponytail@owo-harness", "version": "1.0.0", "scope": "user", "enabled": true}
]
EOF
: > "$stub_log37"
env -i HOME="$f37/home" PATH="$f37/stubs:$base_clean_path" \
    OWO_SYNC_UPSTREAM_MAP="$map37" \
    "$owo_sync_bin" >/dev/null
sync37_core_dis_log="$(cat "$stub_log37")"
check_not_contains "disabled owo-harness emits zero update calls for owo-harness@owo-harness" \
    "claude plugin update owo-harness@owo-harness" "$sync37_core_dis_log"
check_contains "disabled owo-harness still refreshes enabled stale mattpocock-skills@owo-harness" \
    "claude plugin install --scope user mattpocock-skills@owo-harness" "$sync37_core_dis_log"
check_contains "disabled owo-harness companion refresh updates installed_plugins.json SHA" \
    "$mp37_new_sha" "$(cat "$f37/home/.claude/plugins/installed_plugins.json")"

if [ "$failure_count" -ne 0 ]; then
    echo "$failure_count check(s) failed"
    exit 1
fi
echo "all checks passed"
