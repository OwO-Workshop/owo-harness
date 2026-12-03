#!/bin/bash
set -euo pipefail
# Offline integration test suite for bin/owo-sync (RULE-030 / PROG-006).
# Uses local bare git repos + mock agy/claude stubs on PATH — zero internet access.
# Run: bash scripts/test-sync.sh

script_dir="$(cd "$(dirname "$0")" && pwd)"
repo_root="$(cd "$script_dir/.." && pwd)"
owo_sync_bin="$repo_root/bin/owo-sync"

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
    printf '{\n  "name": "%s",\n  "version": "1.0.0"\n}\n' "$pack_name" > "$work_dir/plugin.json"

    case "$pack_kind" in
        markdown)
            mkdir -p -- "$work_dir/skills/tdd"
            printf '# TDD Skill\n' > "$work_dir/skills/tdd/SKILL.md"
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
    mkdir -p -- "$seed_dir/rules" "$seed_dir/tools/lib" "$seed_dir/skills/ticket-runbook"
    printf '{"name": "owo-harness", "version": "1.0.0"}\n' > "$seed_dir/plugin.json"
    printf '# Master context\n\n**RULE-001 - Scope**\n\nCore rules.\n' > "$seed_dir/rules/AGENTS.md"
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
exit 0
EOF
    chmod +x "$stub_dir/agy"

    cat > "$stub_dir/claude" <<EOF
#!/bin/bash
printf 'claude %s\n' "\$*" >> "$log_file"
if [ "\${MOCK_CLAUDE_MISSING_MKT:-0}" = "1" ] && [ "\$1" = "plugin" ] && [ "\$2" = "marketplace" ] && [ "\$3" = "update" ]; then
    if [ ! -f "$stub_dir/.mkt-added" ]; then
        echo "marketplace not found" >&2
        exit 1
    fi
fi
if [ "\$1" = "plugin" ] && [ "\$2" = "marketplace" ] && [ "\$3" = "add" ]; then
    : > "$stub_dir/.mkt-added"
fi
exit 0
EOF
    chmod +x "$stub_dir/claude"
}

# Build a clean PATH that excludes any real agy/claude while keeping standard tools
clean_system_path() {
    local filter_bin="$1"
    mkdir -p -- "$filter_bin"
    local tool
    for tool in bash sh git python3 mkdir rm mv cp ln chmod cat ls date grep awk sed tr cut head tail mktemp dirname basename pwd uname find diff env touch; do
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
check "bin/owo-sync exists and is executable" [ -x "$owo_sync_bin" ]

if [ ! -x "$owo_sync_bin" ]; then
    echo "FAIL  bin/owo-sync missing or not executable — skipping runtime tests"
    exit 1
fi

check "bin/owo-sync passes bash -n" bash -n "$owo_sync_bin"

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
# Pre-populate legacy concatenated rules to verify sync mirrors personal rules only
printf '# Master context\nOld harness rules\n## My rules\n- Old\n' > "$f2/home/.gemini/AGENTS.md"
printf '# Master context\nOld harness rules\n## My rules\n- Old\n' > "$f2/home/.claude/CLAUDE.md"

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
check "online sync stages mattpocock-skills into ~/.gemini/config/plugins" \
    [ -f "$f2/home/.gemini/config/plugins/mattpocock-skills/skills/tdd/SKILL.md" ]
check "online sync applies ponytail Antigravity shim (AGENTS.md -> rules/AGENTS.md)" \
    [ -f "$f2/home/.gemini/config/plugins/ponytail/rules/AGENTS.md" ]
check_eq "ponytail shim rules/AGENTS.md matches root AGENTS.md" \
    "$(cat "$f2/home/.gemini/config/plugins/ponytail/AGENTS.md")" \
    "$(cat "$f2/home/.gemini/config/plugins/ponytail/rules/AGENTS.md")"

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
# 10. Bump (EXT-017 audit diff, --auto-markdown vs hook/MCP packs, --yes, atomic update)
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

# Run bump --auto-markdown WITHOUT --yes (EOF on stdin declines interactive prompts)
bump_auto_out="$(env -i HOME="$f10/home" PATH="$base_clean_path" \
    OWO_SYNC_UPSTREAM_MAP="$bump_map" \
    "$owo_sync_bin" bump --auto-markdown --repo "$f10/home/.owo/harness" < /dev/null 2>&1)"

check_contains "bump prints EXT-017 hook diff for ponytail" "ponytail v2 hook change" "$bump_auto_out"
check_contains "bump prints plugin.json diff for ponytail" "2.0.0" "$bump_auto_out"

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
check_eq "bump --auto-markdown auto-approves 0-hook/0-MCP markdown pack" \
    "$mp10_new_sha" "$(get_mkt_sha "$mkt10" "mattpocock-skills")"
check_eq "bump --auto-markdown still requires confirmation for hook pack (ponytail)" \
    "$pt10_old_sha" "$(get_mkt_sha "$mkt10" "ponytail")"
check_eq "bump --auto-markdown still requires confirmation for MCP pack" \
    "$mcp10_old_sha" "$(get_mkt_sha "$mkt10" "mcp-pack")"

# Now run bump --auto-markdown --yes to approve remaining packs non-interactively
env -i HOME="$f10/home" PATH="$base_clean_path" \
    OWO_SYNC_UPSTREAM_MAP="$bump_map" \
    "$owo_sync_bin" bump --auto-markdown --yes --repo "$f10/home/.owo/harness" >/dev/null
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

if [ "$failure_count" -ne 0 ]; then
    echo "$failure_count check(s) failed"
    exit 1
fi
echo "all checks passed"
