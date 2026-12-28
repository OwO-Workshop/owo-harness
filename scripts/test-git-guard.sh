#!/bin/bash
set -euo pipefail
# Hermetic test suite for scripts/git-guard.sh (RULE-033, RULE-035, ticket-close.sh).
# Run with: bash scripts/test-git-guard.sh
# Uses mktemp -d (honoring TMPDIR) and isolated HOME/OWO_HOME/PATH so the host is never touched.

script_dir="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
repo_root="$(CDPATH='' cd -- "$script_dir/.." && pwd)"
guard_script="$repo_root/scripts/git-guard.sh"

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

# ---------------------------------------------------------------------------
# 1. File presence, permissions, and hook manifest wiring
# ---------------------------------------------------------------------------

check "scripts/git-guard.sh exists and is executable" test -x "$guard_script"

check "hooks.json and hooks/claude-codex-hooks.json wire git-guard.sh" python3 - "$repo_root" <<'PY'
import json
import os
import sys

root = sys.argv[1]
with open(os.path.join(root, "hooks.json"), "r", encoding="utf-8") as fh:
    hj = json.load(fh)
pre = hj["owo-secret-guard"]["PreToolUse"]
assert isinstance(pre, list) and len(pre) == 2, pre
assert pre[0]["matcher"] == (
    "read_file|view_file|edit_file|write_file|write_to_file|"
    "replace_file_content|multi_replace_file_content|grep_search|find_by_name|run_command"
), pre[0]
assert all(item.get("command") != "./scripts/git-guard.sh agy" for item in pre[0]["hooks"]), pre[0]
assert pre[1]["matcher"] == "run_command", pre[1]
assert any(item.get("command") == "./scripts/git-guard.sh agy" for item in pre[1]["hooks"]), pre[1]

with open(os.path.join(root, "hooks/claude-codex-hooks.json"), "r", encoding="utf-8") as fh:
    cch = json.load(fh)
pre = cch["hooks"]["PreToolUse"]
assert any(
    entry.get("matcher") == "Bash"
    and any(
        "scripts/git-guard.sh" in h.get("command", "") and "claude" in h.get("command", "")
        for h in entry.get("hooks", [])
    )
    for entry in pre
), pre
PY

# ---------------------------------------------------------------------------
# Fixtures: isolated HOME, OWO_HOME, fake git repos, fake gh CLI
# ---------------------------------------------------------------------------

test_home="$scratch_dir/home"
test_owo="$test_home/.owo"
test_owo_no_handle="$scratch_dir/owo-no-handle"
test_bin="$scratch_dir/bin"
mkdir -p "$test_home" "$test_owo" "$test_owo_no_handle" "$test_bin"

cat > "$test_owo/machine.env" <<'EOF'
# Sample machine settings
BRANCH_HANDLE="jd"
EOF

make_repo() {
    local dir="$1"
    local branch="$2"
    mkdir -p "$dir"
    git init -q -b "$branch" "$dir"
    git -C "$dir" config user.email "test@example.com"
    git -C "$dir" config user.name "Test"
    printf 'hello\n' > "$dir/README.md"
    git -C "$dir" add README.md
    git -C "$dir" commit -q -m "init"
}

repo_main="$scratch_dir/repo-main"
repo_master="$scratch_dir/repo-master"
repo_feat="$scratch_dir/repo-feat"
repo_other="$scratch_dir/repo-other"
make_repo "$repo_main" "main"
make_repo "$repo_master" "master"
make_repo "$repo_feat" "jd/70-feature"
make_repo "$repo_other" "other/feature"
git -C "$repo_feat" tag v1.0.0

# Fake gh CLI for testing gh issue close label lookup and PR autoclose checks
gh_call_log="$scratch_dir/gh-calls.log"
: > "$gh_call_log"
cat > "$test_bin/gh" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "$gh_call_log"
args=("\$@")
# Skip leading -R/--repo so both 'gh issue view' and 'gh -R owner/repo issue view' work.
while [ "\${#args[@]}" -gt 0 ]; do
    case "\${args[0]}" in
        -R|--repo)
            args=("\${args[@]:2}")
            ;;
        --repo=*)
            args=("\${args[@]:1}")
            ;;
        -R*)
            args=("\${args[@]:1}")
            ;;
        *)
            break
            ;;
    esac
done
if [ "\${args[0]:-}" = "issue" ] && [ "\${args[1]:-}" = "view" ]; then
    issue="\${args[2]:-}"
    case "\$issue" in
        70|https://github.com/owner/repo/issues/70)
            printf 'enhancement\nrunbook:07-pr\n'
            exit 0
            ;;
        99|https://github.com/owner/repo/issues/99)
            printf 'enhancement\nready-for-agent\n'
            exit 0
            ;;
        *)
            echo "gh: issue not found" >&2
            exit 1
            ;;
    esac
fi
exit 0
EOF
chmod +x "$test_bin/gh"

gh_call_count() {
    wc -l < "$gh_call_log" | tr -d ' '
}

reset_gh_calls() {
    : > "$gh_call_log"
}

run_guard() {
    local mode="$1"
    local owo_dir="$2"
    local payload="$3"
    if [ -n "$mode" ]; then
        printf '%s' "$payload" | env PATH="$test_bin:$PATH" HOME="$test_home" OWO_HOME="$owo_dir" bash "$guard_script" "$mode"
    else
        printf '%s' "$payload" | env PATH="$test_bin:$PATH" HOME="$test_home" OWO_HOME="$owo_dir" bash "$guard_script"
    fi
}

claude_bash_json() {
    python3 -c 'import json, sys; print(json.dumps({"cwd": sys.argv[1], "tool_name": "Bash", "tool_input": {"command": sys.argv[2]}}))' "$1" "$2"
}

agy_cmd_json() {
    python3 -c 'import json, sys; print(json.dumps({"cwd": sys.argv[1], "toolCall": {"name": "run_command", "args": {"CommandLine": sys.argv[2]}}}))' "$1" "$2"
}

is_claude_deny() {
    python3 - "$1" "${2:-}" "${3:-}" <<'PY'
import json, sys
data = json.loads(sys.argv[1])
expected1 = sys.argv[2]
expected2 = sys.argv[3]
hso = data.get("hookSpecificOutput", {})
assert hso.get("hookEventName") == "PreToolUse", data
assert hso.get("permissionDecision") == "deny", data
reason = hso.get("permissionDecisionReason", "")
assert reason, data
if expected1:
    assert expected1 in reason, (expected1, reason)
if expected2:
    assert expected2 in reason, (expected2, reason)
PY
}

is_agy_deny() {
    python3 - "$1" "${2:-}" "${3:-}" <<'PY'
import json, sys
data = json.loads(sys.argv[1])
expected1 = sys.argv[2]
expected2 = sys.argv[3]
assert data.get("decision") == "deny", data
reason = data.get("reason", "")
assert reason, data
if expected1:
    assert expected1 in reason, (expected1, reason)
if expected2:
    assert expected2 in reason, (expected2, reason)
PY
}

is_zero_stdout() {
    [ -z "$1" ]
}

# ---------------------------------------------------------------------------
# 2. CLI arg validation & fail-closed checks
# ---------------------------------------------------------------------------

set +e
bash "$guard_script" bogus-mode </dev/null >/dev/null 2>&1
rc=$?
set -e
check "git-guard rejects invalid CLI mode arg" [ "$rc" -ne 0 ]

check "git-guard claude fails closed on malformed JSON" is_claude_deny "$(run_guard claude "$test_owo" '{bad json')" "malformed"
check "git-guard agy fails closed on malformed JSON" is_agy_deny "$(run_guard agy "$test_owo" '{bad json')" "malformed"
check "git-guard claude fails closed on empty stdin" is_claude_deny "$(run_guard claude "$test_owo" '')" "empty"
check "git-guard claude fails closed on JSON array" is_claude_deny "$(run_guard claude "$test_owo" '[]')" "JSON object"
check "git-guard claude fails closed on non-string command" is_claude_deny "$(run_guard claude "$test_owo" '{"tool_name":"Bash","tool_input":{"command":123}}')" "string"

bad_utf8_out="$(printf '\xff\xfe\xfd' | env PATH="$test_bin:$PATH" HOME="$test_home" OWO_HOME="$test_owo" bash "$guard_script" claude)"
check "git-guard fails closed on non-UTF-8 stdin" is_claude_deny "$bad_utf8_out" "UTF-8"

oversized_out="$(python3 -c 'import sys; sys.stdout.write("{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"" + "a" * 1050000 + "\"}}")' | env PATH="$test_bin:$PATH" HOME="$test_home" OWO_HOME="$test_owo" bash "$guard_script" claude)"
check "git-guard fails closed on oversized stdin (>1 MiB)" is_claude_deny "$oversized_out" "fail-closed"

check "git-guard auto-detects claude mode" is_claude_deny "$(run_guard "" "$test_owo" "$(claude_bash_json "$repo_main" 'git commit -m wip')")" "RULE-035"
check "git-guard auto-detects agy mode" is_agy_deny "$(run_guard "" "$test_owo" "$(agy_cmd_json "$repo_main" 'git commit -m wip')")" "RULE-035"

# ---------------------------------------------------------------------------
# 3. Zero-token hot path (allowed cases produce exit 0 and zero stdout)
# ---------------------------------------------------------------------------

check "git-guard passes non-shell tool with zero stdout (claude Read)" is_zero_stdout "$(run_guard claude "$test_owo" '{"tool_name":"Read","tool_input":{"file_path":"README.md"}}')"
check "git-guard passes non-shell tool with zero stdout (agy read_file)" is_zero_stdout "$(run_guard agy "$test_owo" '{"toolCall":{"name":"read_file","args":{"Path":"README.md"}}}')"
check "git-guard passes git status with zero stdout (claude)" is_zero_stdout "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_main" 'git status')")"
check "git-guard passes git status with zero stdout (agy)" is_zero_stdout "$(run_guard agy "$test_owo" "$(agy_cmd_json "$repo_main" 'git status')")"
check "git-guard allows feature-branch commit with zero stdout (claude)" is_zero_stdout "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_feat" 'git commit -m "feat: work"')")"
check "git-guard allows feature-branch commit with zero stdout (agy)" is_zero_stdout "$(run_guard agy "$test_owo" "$(agy_cmd_json "$repo_feat" 'git commit -m "feat: work"')")"
check "git-guard allows feature-branch push with zero stdout" is_zero_stdout "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_feat" 'git push -u origin jd/70-feature')")"
check "git-guard allows implicit push on feature branch with zero stdout" is_zero_stdout "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_feat" 'git push')")"
check "git-guard allows force-with-lease push on own feature branch" is_zero_stdout "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_feat" 'git push --force-with-lease origin jd/70-feature')")"
check "git-guard allows pushing an existing tag ref" is_zero_stdout "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_feat" 'git push origin v1.0.0')")"
check "git-guard allows pushing explicit refs/tags/*" is_zero_stdout "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_feat" 'git push origin refs/tags/v2.0.0')")"
check "git-guard allows gh pr merge with zero stdout" is_zero_stdout "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_feat" 'gh pr merge 70 --squash')")"
check "git-guard allows ticket-close.sh invocation with zero stdout" is_zero_stdout "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_feat" 'tools/ticket-close/ticket-close.sh 70')")"
check "git-guard allows bash ticket-close.sh invocation with zero stdout" is_zero_stdout "$(run_guard agy "$test_owo" "$(agy_cmd_json "$repo_feat" 'bash tools/ticket-close/ticket-close.sh 70')")"
check "git-guard allows bare gh issue close on non-runbook issue with zero stdout" is_zero_stdout "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_feat" 'gh issue close 99')")"

# ---------------------------------------------------------------------------
# 4. RULE-035: Block git commit on main / master
# ---------------------------------------------------------------------------

check "git-guard blocks git commit on main (claude)" is_claude_deny "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_main" 'git commit -m "bad"')")" "RULE-035" "jd/"
check "git-guard blocks git commit on main (agy)" is_agy_deny "$(run_guard agy "$test_owo" "$(agy_cmd_json "$repo_main" 'git commit -m "bad"')")" "RULE-035" "jd/"
check "git-guard blocks git commit on master" is_claude_deny "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_master" 'git commit -m "bad"')")" "RULE-035" "master"
check "git-guard blocks git -C <main-repo> commit" is_claude_deny "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_feat" "git -C $repo_main commit -m bad")")" "RULE-035"
check "git-guard blocks chained cd <main-repo> && git commit" is_claude_deny "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_feat" "cd $repo_main && git add . && git commit -m bad")")" "RULE-035"
check "git-guard blocks env-wrapped git commit on main" is_claude_deny "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_main" 'env GIT_AUTHOR_NAME=x git commit -m bad')")" "RULE-035"

# ---------------------------------------------------------------------------
# 5. RULE-035: Block direct push / force-push to main / master
# ---------------------------------------------------------------------------

check "git-guard blocks implicit git push on main" is_claude_deny "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_main" 'git push')")" "RULE-035" "gh pr create"
check "git-guard blocks git push origin on master" is_claude_deny "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_master" 'git push origin')")" "RULE-035" "gh pr create"
check "git-guard blocks git push origin main from feature branch" is_claude_deny "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_feat" 'git push origin main')")" "RULE-035" "gh pr create"
check "git-guard blocks git push origin master" is_claude_deny "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_feat" 'git push origin master')")" "RULE-035"
check "git-guard blocks git push --force origin main" is_claude_deny "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_feat" 'git push --force origin main')")" "RULE-035"
check "git-guard blocks git push -f origin main (agy)" is_agy_deny "$(run_guard agy "$test_owo" "$(agy_cmd_json "$repo_feat" 'git push -f origin main')")" "RULE-035"
check "git-guard blocks git push origin +main" is_claude_deny "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_feat" 'git push origin +main')")" "RULE-035"
check "git-guard blocks git push origin HEAD:main" is_claude_deny "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_feat" 'git push origin HEAD:main')")" "RULE-035"
check "git-guard blocks git push origin jd/70-feature:refs/heads/main" is_claude_deny "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_feat" 'git push origin jd/70-feature:refs/heads/main')")" "RULE-035"
check "git-guard blocks git push origin :main (delete main)" is_claude_deny "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_feat" 'git push origin :main')")" "RULE-035"
check "git-guard blocks git push --delete origin main" is_claude_deny "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_feat" 'git push --delete origin main')")" "RULE-035"
check "git-guard blocks git push --mirror origin" is_claude_deny "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_feat" 'git push --mirror origin')")" "RULE-035"
check "git-guard blocks git push --all origin" is_claude_deny "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_feat" 'git push --all origin')")" "RULE-035"

# ---------------------------------------------------------------------------
# 6. RULE-033: Block creating or pushing branches outside <handle>/<slug>
# ---------------------------------------------------------------------------

check "git-guard blocks git checkout -b outside handle" is_claude_deny "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_main" 'git checkout -b fix-bug')")" "RULE-033" "jd/"
check "git-guard blocks git checkout -B outside handle" is_claude_deny "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_main" 'git checkout -B other/fix')")" "RULE-033" "jd/"
check "git-guard blocks git checkout -bfix-bug (attached flag)" is_claude_deny "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_main" 'git checkout -bfix-bug')")" "RULE-033" "jd/"
check "git-guard blocks git checkout --orphan outside handle" is_claude_deny "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_main" 'git checkout --orphan clean')")" "RULE-033"
check "git-guard blocks git switch -c outside handle (agy)" is_agy_deny "$(run_guard agy "$test_owo" "$(agy_cmd_json "$repo_main" 'git switch -c feat/foo')")" "RULE-033" "jd/"
check "git-guard blocks git switch --create=bad" is_claude_deny "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_main" 'git switch --create=bad')")" "RULE-033"
check "git-guard blocks git branch <bad-name>" is_claude_deny "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_main" 'git branch bad-name')")" "RULE-033"
check "git-guard blocks git branch -m <bad-name>" is_claude_deny "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_feat" 'git branch -m bad-name')")" "RULE-033"
check "git-guard blocks git worktree add -b <bad-name>" is_claude_deny "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_main" 'git worktree add -b bad-wt ../wt origin/main')")" "RULE-033"
check "git-guard blocks git push origin other/feature" is_claude_deny "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_feat" 'git push origin other/feature')")" "RULE-033" "jd/"
check "git-guard blocks implicit git push while on other/feature" is_claude_deny "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_other" 'git push')")" "RULE-033" "jd/"
check "git-guard blocks branch with empty slug jd/" is_claude_deny "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_main" 'git switch -c jd/')")" "RULE-033"

# Allowed branch operations with BRANCH_HANDLE=jd
check "git-guard allows git checkout -b jd/70-fix" is_zero_stdout "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_main" 'git checkout -b jd/70-fix')")"
check "git-guard allows git switch -c jd/70-fix" is_zero_stdout "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_main" 'git switch -c jd/70-fix')")"
check "git-guard allows git branch jd/70-fix" is_zero_stdout "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_main" 'git branch jd/70-fix')")"
check "git-guard allows git worktree add -b jd/70-fix" is_zero_stdout "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_main" 'git worktree add -b jd/70-fix ../wt origin/main')")"
check "git-guard allows read-only git branch -a" is_zero_stdout "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_main" 'git branch -a')")"
check "git-guard allows git branch --show-current" is_zero_stdout "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_main" 'git branch --show-current')")"
check "git-guard allows git branch -D stale-branch" is_zero_stdout "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_main" 'git branch -D stale-branch')")"
check "git-guard allows git checkout main (read-only switch)" is_zero_stdout "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_feat" 'git checkout main')")"

# When BRANCH_HANDLE is unset in machine.env, non-main branches are allowed (main/master still blocked)
check "git-guard allows arbitrary feature branch when BRANCH_HANDLE is unset" is_zero_stdout "$(run_guard claude "$test_owo_no_handle" "$(claude_bash_json "$repo_main" 'git checkout -b feat/anything')")"
check "git-guard allows pushing arbitrary feature branch when BRANCH_HANDLE is unset" is_zero_stdout "$(run_guard claude "$test_owo_no_handle" "$(claude_bash_json "$repo_other" 'git push origin other/feature')")"
check "git-guard still blocks commit on main when BRANCH_HANDLE is unset" is_claude_deny "$(run_guard claude "$test_owo_no_handle" "$(claude_bash_json "$repo_main" 'git commit -m bad')")" "RULE-035" "<handle>/<slug>"

# Security: machine.env is parsed safely without shell execution
test_owo_inject="$scratch_dir/owo-inject"
mkdir -p "$test_owo_inject"
cat > "$test_owo_inject/machine.env" <<EOF
BRANCH_HANDLE="jd"
EVIL=\$(touch "$scratch_dir/pwned")
EOF
check "git-guard does not execute shell syntax in machine.env" is_zero_stdout "$(run_guard claude "$test_owo_inject" "$(claude_bash_json "$repo_feat" 'git status')")"
check "git-guard left no shell-injection side effect from machine.env" test ! -e "$scratch_dir/pwned"

# ---------------------------------------------------------------------------
# 7. Ticket-close guard: Block bare gh issue close on runbook:* issues
# ---------------------------------------------------------------------------

check "git-guard blocks bare gh issue close 70 with runbook:* label (claude)" is_claude_deny "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_feat" 'gh issue close 70')")" "ticket-close.sh 70"
check "git-guard blocks bare gh issue close 70 with runbook:* label (agy)" is_agy_deny "$(run_guard agy "$test_owo" "$(agy_cmd_json "$repo_feat" 'gh issue close 70')")" "ticket-close.sh 70"
check "git-guard blocks gh issue close #70" is_claude_deny "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_feat" 'gh issue close #70')")" "ticket-close.sh 70"
check "git-guard blocks gh issue close 70 --repo owner/repo" is_claude_deny "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_feat" 'gh issue close 70 --repo owner/repo')")" "ticket-close.sh 70 --repo owner/repo"
check "git-guard blocks gh issue close URL for runbook issue" is_claude_deny "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_feat" 'gh issue close https://github.com/owner/repo/issues/70')")" "ticket-close.sh 70"
check "git-guard blocks chained gh issue close 70 -c done" is_claude_deny "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_feat" 'echo ok && gh issue close 70 -c done')")" "ticket-close.sh 70"
check "git-guard fails closed when gh issue view fails on gh issue close" is_claude_deny "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_feat" 'gh issue close 404')")" "ticket-close.sh 404"

# ---------------------------------------------------------------------------
# 8. Step-4 review regression tests (bypasses & false positives)
# ---------------------------------------------------------------------------

check "git-guard blocks git push 2>&1 origin main (redirection)" is_claude_deny "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_feat" 'git push 2>&1 origin main')")" "RULE-035"
check "git-guard blocks git push --repo origin main" is_claude_deny "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_feat" 'git push --repo origin main')")" "RULE-035"
check "git-guard blocks git push --repo=origin main" is_claude_deny "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_feat" 'git push --repo=origin main')")" "RULE-035"
check "git-guard blocks git push --branches origin" is_claude_deny "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_feat" 'git push --branches origin')")" "RULE-035"
check "git-guard blocks git push origin @ on main" is_claude_deny "$(run_guard claude "$test_owo_no_handle" "$(claude_bash_json "$repo_main" 'git push origin @')")" "RULE-035"
check "git-guard blocks command after blank line" is_claude_deny "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_main" $'echo hi\n\ngit commit -m bad')")" "RULE-035"
check "git-guard blocks command after adjacent punctuation );" is_claude_deny "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_main" '$(git status); git commit -m bad')")" "RULE-035"
check "git-guard blocks shell control-flow then git commit" is_claude_deny "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_main" 'if true; then git commit -m bad; fi')")" "RULE-035"
check "git-guard blocks GIT_DIR override on main repo" is_claude_deny "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_feat" "GIT_DIR=$repo_main/.git git commit -m bad")")" "RULE-035"
check "git-guard blocks env -C main-repo git commit" is_claude_deny "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_feat" "env -C $repo_main git commit -m bad")")" "RULE-035"
check "git-guard blocks env -S git commit on main" is_claude_deny "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_main" 'env -S "git commit -m bad"')")" "RULE-035"
check "git-guard does not leak subshell cd into outer git commit on main" is_claude_deny "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_main" "(cd $repo_feat && git status); git commit -m bad")")" "RULE-035"
check "git-guard handles cd -P <main-repo> && git commit" is_claude_deny "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_feat" "cd -P $repo_main && git commit -m bad")")" "RULE-035"
check "git-guard blocks chained git checkout main && git commit" is_claude_deny "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_feat" 'git checkout main && git commit -m bad')")" "RULE-035"
check "git-guard allows chained git switch -c jd/70-fix && git commit from main" is_zero_stdout "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_main" 'git switch -c jd/70-fix && git add . && git commit -m fix')")"
check "git-guard allows git push origin --tags on main" is_zero_stdout "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_main" 'git push origin --tags')")"
check "git-guard allows git push origin --delete v1.0.0 (existing tag)" is_zero_stdout "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_feat" 'git push origin --delete v1.0.0')")"
check "git-guard allows git branch --format pattern" is_zero_stdout "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_main" 'git branch --format "%(refname:short)" "main*"')")"
check "git-guard allows git branch -dr origin/other" is_zero_stdout "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_main" 'git branch -dr origin/other')")"
check "git-guard blocks git worktree add ../bad-branch (implicit branch)" is_claude_deny "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_main" 'git worktree add ../bad-branch')")" "RULE-033"
check "git-guard blocks bundled short flag git checkout -qb bad" is_claude_deny "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_main" 'git checkout -qb bad')")" "RULE-033"
check "git-guard blocks git checkout --orphan=bad" is_claude_deny "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_main" 'git checkout --orphan=bad')")" "RULE-033"
check "git-guard allows heredoc containing git push origin main" is_zero_stdout "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_feat" $'cat <<\x27EOF\x27\ngit push origin main\nEOF')")"
check "git-guard allows shell comment line with git push origin main" is_zero_stdout "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_feat" $'# note; git push origin main\ngit status')")"
check "git-guard blocks gh issue close -Rowner/repo 70 (attached -R)" is_claude_deny "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_feat" 'gh issue close -Rowner/repo 70')")" "ticket-close.sh 70 --repo owner/repo"
check "git-guard blocks GH_REPO=owner/repo gh issue close 70" is_claude_deny "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_feat" 'GH_REPO=owner/repo gh issue close 70')")" "ticket-close.sh 70 --repo owner/repo"

# Inline comment after quoted BRANCH_HANDLE
test_owo_comment="$scratch_dir/owo-comment"
mkdir -p "$test_owo_comment"
cat > "$test_owo_comment/machine.env" <<'EOF'
BRANCH_HANDLE="jd" # inline comment
EOF
check "git-guard parses quoted BRANCH_HANDLE with inline comment" is_zero_stdout "$(run_guard claude "$test_owo_comment" "$(claude_bash_json "$repo_main" 'git switch -c jd/70-ok')")"
check "git-guard enforces quoted BRANCH_HANDLE with inline comment" is_claude_deny "$(run_guard claude "$test_owo_comment" "$(claude_bash_json "$repo_main" 'git switch -c bad-branch')")" "RULE-033"

# ---------------------------------------------------------------------------
# 9. PR autoclose guard: Closes/Fixes/Resolves #N on runbook:* issues
# ---------------------------------------------------------------------------

body_runbook="$scratch_dir/body-runbook.md"
body_refs="$scratch_dir/body-refs.md"
body_fenced="$scratch_dir/body-fenced.md"
body_ok="$scratch_dir/body-ok.md"
printf 'Closes #70\n' > "$body_runbook"
printf 'Refs #70\n' > "$body_refs"
printf '```\nCloses #70\n```\nRefs #70\n' > "$body_fenced"
printf 'Fixes #99\n' > "$body_ok"
mkdir -p "$test_home/.ssh"
printf 'Closes #70\n' > "$test_home/.ssh/id_rsa"

reset_gh_calls
check "git-guard blocks gh pr create --body Closes #70 on runbook issue" is_claude_deny "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_feat" 'gh pr create --body "Closes #70"')")" "What:" "Refs #70"
check "git-guard blocks gh pr create -b Fixes #70 (agy)" is_agy_deny "$(run_guard agy "$test_owo" "$(agy_cmd_json "$repo_feat" 'gh pr create -b "Fixes #70"')")" "Cause:" "Refs #70"
check "git-guard blocks gh pr edit --body Resolves #70" is_claude_deny "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_feat" 'gh pr edit 12 --body "Resolves #70"')")" "Refs #70"
check "git-guard blocks gh pr create --body-file with Closes #70" is_claude_deny "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_feat" "gh pr create --body-file $body_runbook")")" "Refs #70"
check "git-guard blocks gh pr create -F body file with Closes #70" is_claude_deny "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_feat" "gh pr create -F $body_runbook")")" "Refs #70"
check "git-guard deny message uses What/Cause/Fix" is_claude_deny "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_main" 'git commit -m bad')")" "What:" "Cause:" 
check "git-guard deny message includes Fix:" is_claude_deny "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_main" 'git commit -m bad')")" "Fix:"

reset_gh_calls
check "git-guard allows gh pr create --body Refs #70 with zero stdout" is_zero_stdout "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_feat" 'gh pr create --body "Refs #70"')")"
check "git-guard makes 0 gh calls for Refs #70" [ "$(gh_call_count)" = "0" ]

reset_gh_calls
check "git-guard allows fenced Closes #70 with zero stdout" is_zero_stdout "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_feat" "gh pr create --body-file $body_fenced")")"
check "git-guard makes 0 gh calls for fenced autoclose keywords" [ "$(gh_call_count)" = "0" ]

reset_gh_calls
check "git-guard allows gh pr create --body-file Refs #70" is_zero_stdout "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_feat" "gh pr create --body-file $body_refs")")"
check "git-guard makes 0 gh calls for body-file Refs #70" [ "$(gh_call_count)" = "0" ]

check "git-guard allows non-runbook Fixes #99" is_zero_stdout "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_feat" 'gh pr create --body "Fixes #99"')")"
check "git-guard allows non-runbook body-file Fixes #99" is_zero_stdout "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_feat" "gh pr create --body-file $body_ok")")"
check "git-guard fails closed when gh issue view fails on PR autoclose" is_claude_deny "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_feat" 'gh pr create --body "Closes #404"')")" "fail-closed" "Refs #404"
check "git-guard blocks gh pr create --repo owner/repo --body Closes #70" is_claude_deny "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_feat" 'gh pr create --repo owner/repo --body "Closes #70"')")" "Refs #70" "--repo owner/repo"
check "git-guard blocks GH_REPO=owner/repo gh pr create --body Closes #70" is_claude_deny "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_feat" 'GH_REPO=owner/repo gh pr create --body "Closes #70"')")" "Refs #70" "--repo owner/repo"
check "git-guard blocks gh --hostname github.com pr create --body Closes #70" is_claude_deny "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_feat" 'gh --hostname github.com pr create --body "Closes #70"')")" "Refs #70"
check "git-guard fails closed on secret --body-file without reading it" is_claude_deny "$(run_guard claude "$test_owo" "$(claude_bash_json "$repo_feat" "gh pr create --body-file $test_home/.ssh/id_rsa")")" "fail-closed"
check "git-guard left no __pycache__ beside git_guard.py" test ! -d "$repo_root/scripts/lib/__pycache__"

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------

if [ "$failure_count" -ne 0 ]; then
    echo "FAILED: $failure_count check(s) failed." >&2
    exit 1
fi
echo "ALL CHECKS PASSED."
