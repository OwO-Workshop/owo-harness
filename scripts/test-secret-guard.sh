#!/bin/bash
set -euo pipefail
# Hermetic unit tests for scripts/secret-guard.sh RULE-039 shell write enforcement.
# Runs under both bash and zsh:
#   bash scripts/test-secret-guard.sh
#   zsh scripts/test-secret-guard.sh

script_dir="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
repo_root="$(CDPATH='' cd -- "$script_dir/.." && pwd)"
guard_script="$repo_root/scripts/secret-guard.sh"

if [ -n "${ZSH_VERSION:-}" ]; then
    shell_bin="${SHELL_BIN:-zsh}"
else
    shell_bin="${SHELL_BIN:-bash}"
fi

scratch_dir="$(mktemp -d)"
trap 'rm -rf "$scratch_dir"' EXIT

failure_count=0

check() {
    local description="$1"
    shift
    if "$@"; then
        echo "ok    [$shell_bin] $description"
    else
        echo "FAIL  [$shell_bin] $description"
        failure_count=$((failure_count + 1))
    fi
}

guard_home="$scratch_dir/home"
guard_owo="$guard_home/.owo"
guard_plugin="$scratch_dir/plugin-root"
guard_proj="$scratch_dir/project"

mkdir -p "$guard_home" "$guard_owo/repos/ref-repo" "$guard_plugin/rules" "$guard_plugin/scripts" "$guard_proj/src"
printf '# Ref Repo\n' > "$guard_owo/repos/ref-repo/README.md"
printf '# Agents\n' > "$guard_plugin/rules/AGENTS.md"
printf '#!/bin/bash\n' > "$guard_plugin/scripts/secret-guard.sh"
printf 'ok\n' > "$guard_proj/src/app.py"
ln -s "$guard_owo/repos/ref-repo" "$guard_proj/link-to-repo"

run_guard() {
    local mode="$1"
    local payload="$2"
    if [ -n "$mode" ]; then
        printf '%s' "$payload" | env HOME="$guard_home" OWO_HOME="$guard_owo" PLUGIN_ROOT="$guard_plugin" "$shell_bin" "$guard_script" "$mode"
    else
        printf '%s' "$payload" | env HOME="$guard_home" OWO_HOME="$guard_owo" PLUGIN_ROOT="$guard_plugin" "$shell_bin" "$guard_script"
    fi
}

claude_bash_json() {
    local cmd="$1"
    local cwd="${2:-$guard_proj}"
    python3 -c 'import json, sys; print(json.dumps({"cwd": sys.argv[2], "tool_name": "Bash", "tool_input": {"command": sys.argv[1]}}))' "$cmd" "$cwd"
}

agy_cmd_json() {
    local cmd="$1"
    local cwd="${2:-$guard_proj}"
    python3 -c 'import json, sys; print(json.dumps({"cwd": sys.argv[2], "toolCall": {"name": "run_command", "args": {"CommandLine": sys.argv[1], "Cwd": sys.argv[2]}}}))' "$cmd" "$cwd"
}

is_claude_deny() {
    python3 - "$1" "${2:-}" "${3:-}" <<'PY'
import json, sys
data = json.loads(sys.argv[1])
hso = data.get("hookSpecificOutput", {})
assert hso.get("hookEventName") == "PreToolUse", data
assert hso.get("permissionDecision") == "deny", data
reason = hso.get("permissionDecisionReason", "")
assert reason, data
for expected in sys.argv[2:]:
    if expected:
        assert expected in reason, (expected, reason)
PY
}

is_agy_deny() {
    python3 - "$1" "${2:-}" "${3:-}" <<'PY'
import json, sys
data = json.loads(sys.argv[1])
assert data.get("decision") == "deny", data
reason = data.get("reason", "")
assert reason, data
for expected in sys.argv[2:]:
    if expected:
        assert expected in reason, (expected, reason)
PY
}

is_claude_allow() {
    python3 - "$1" <<'PY'
import json, sys
assert json.loads(sys.argv[1]) == {}, sys.argv[1]
PY
}

is_agy_allow() {
    [ -z "$1" ]
}

# ---------------------------------------------------------------------------
# 1. Blocked shell mutations targeting $OWO_HOME/repos/** (repo_dirs)
# ---------------------------------------------------------------------------

repo_dir="$guard_owo/repos/ref-repo"
repo_file="$repo_dir/README.md"

check "blocks > redirect into repo_dirs (claude)" is_claude_deny "$(run_guard claude "$(claude_bash_json "echo hi > $repo_file")")" "RULE-039" "pull -q --ff-only" "What:" "Cause:" "Fix:"
check "blocks >> redirect into repo_dirs (claude)" is_claude_deny "$(run_guard claude "$(claude_bash_json "echo hi >> $repo_file")")" "RULE-039" "read-only"
check "blocks > redirect into repo_dirs (agy)" is_agy_deny "$(run_guard agy "$(agy_cmd_json "echo hi > $repo_file")")" "RULE-039" "pull -q --ff-only"
check "blocks >| clobber redirect into repo_dirs" is_claude_deny "$(run_guard claude "$(claude_bash_json "echo hi >| $repo_file")")" "RULE-039"
check "blocks &> redirect into repo_dirs" is_claude_deny "$(run_guard claude "$(claude_bash_json "echo hi &> $repo_file")")" "RULE-039"
check "blocks 2> redirect into repo_dirs" is_claude_deny "$(run_guard claude "$(claude_bash_json "ls nope 2> $repo_file")")" "RULE-039"
check "blocks > redirect with \$OWO_HOME variable" is_claude_deny "$(run_guard claude "$(claude_bash_json 'echo hi > "$OWO_HOME/repos/ref-repo/README.md"')")" "RULE-039"

check "blocks sed -i on repo_dirs (macOS style)" is_claude_deny "$(run_guard claude "$(claude_bash_json "sed -i '' 's/Ref/Hack/' $repo_file")")" "RULE-039"
check "blocks sed -i on repo_dirs (GNU style)" is_claude_deny "$(run_guard claude "$(claude_bash_json "sed -i 's/Ref/Hack/' $repo_file")")" "RULE-039"
check "blocks sed --in-place on repo_dirs" is_claude_deny "$(run_guard claude "$(claude_bash_json "sed --in-place 's/Ref/Hack/' $repo_file")")" "RULE-039"
check "blocks sed -Ei combined short flags on repo_dirs" is_claude_deny "$(run_guard claude "$(claude_bash_json "sed -Ei 's/Ref/Hack/' $repo_file")")" "RULE-039"

check "blocks rm on repo_dirs (claude)" is_claude_deny "$(run_guard claude "$(claude_bash_json "rm $repo_file")")" "RULE-039"
check "blocks rm -rf on repo_dirs (agy)" is_agy_deny "$(run_guard agy "$(agy_cmd_json "rm -rf $repo_dir")")" "RULE-039"
check "blocks mv out of repo_dirs" is_claude_deny "$(run_guard claude "$(claude_bash_json "mv $repo_file $guard_proj/stolen.md")")" "RULE-039"
check "blocks mv into repo_dirs" is_claude_deny "$(run_guard claude "$(claude_bash_json "mv $guard_proj/src/app.py $repo_dir/app.py")")" "RULE-039"
check "blocks cp into repo_dirs" is_claude_deny "$(run_guard claude "$(claude_bash_json "cp $guard_proj/src/app.py $repo_dir/app.py")")" "RULE-039"
check "blocks cp -t into repo_dirs" is_claude_deny "$(run_guard claude "$(claude_bash_json "cp -t $repo_dir $guard_proj/src/app.py")")" "RULE-039"
check "blocks tee into repo_dirs" is_claude_deny "$(run_guard claude "$(claude_bash_json "echo hi | tee $repo_file")")" "RULE-039"
check "blocks tee -a into repo_dirs (agy)" is_agy_deny "$(run_guard agy "$(agy_cmd_json "echo hi | tee -a $repo_file")")" "RULE-039"
check "blocks chmod on repo_dirs" is_claude_deny "$(run_guard claude "$(claude_bash_json "chmod 644 $repo_file")")" "RULE-039"
check "blocks touch in repo_dirs" is_claude_deny "$(run_guard claude "$(claude_bash_json "touch $repo_dir/new.txt")")" "RULE-039"
check "blocks mkdir in repo_dirs" is_claude_deny "$(run_guard claude "$(claude_bash_json "mkdir -p $repo_dir/sub")")" "RULE-039"
check "blocks ln -s into repo_dirs" is_claude_deny "$(run_guard claude "$(claude_bash_json "ln -s $guard_proj/src/app.py $repo_dir/link.py")")" "RULE-039"
check "blocks find -delete in repo_dirs" is_claude_deny "$(run_guard claude "$(claude_bash_json "find $repo_dir -name '*.md' -delete")")" "RULE-039"
check "blocks dd of= in repo_dirs" is_claude_deny "$(run_guard claude "$(claude_bash_json "dd if=/dev/null of=$repo_file")")" "RULE-039"

check "blocks git -C <repo> commit" is_claude_deny "$(run_guard claude "$(claude_bash_json "git -C $repo_dir commit -m 'bad'")")" "RULE-039" "pull -q --ff-only"
check "blocks git -C <repo> checkout" is_claude_deny "$(run_guard claude "$(claude_bash_json "git -C $repo_dir checkout -b hack")")" "RULE-039"
check "blocks git -C <repo> reset --hard" is_claude_deny "$(run_guard claude "$(claude_bash_json "git -C $repo_dir reset --hard HEAD~1")")" "RULE-039"
check "blocks git -C <repo> add" is_claude_deny "$(run_guard claude "$(claude_bash_json "git -C $repo_dir add README.md")")" "RULE-039"
check "blocks git -C <repo> clean -fd" is_claude_deny "$(run_guard claude "$(claude_bash_json "git -C $repo_dir clean -fd")")" "RULE-039"
check "blocks git -C <repo> pull without --ff-only" is_claude_deny "$(run_guard claude "$(claude_bash_json "git -C $repo_dir pull")")" "RULE-039" "pull -q --ff-only"
check "blocks git -C <repo> pull --rebase --ff-only" is_claude_deny "$(run_guard claude "$(claude_bash_json "git -C $repo_dir pull --rebase --ff-only")")" "RULE-039"
check "blocks git -C <repo> branch -D main" is_claude_deny "$(run_guard claude "$(claude_bash_json "git -C $repo_dir branch -D main")")" "RULE-039"
check "blocks git -C <repo> config write" is_claude_deny "$(run_guard claude "$(claude_bash_json "git -C $repo_dir config user.name evil")")" "RULE-039"
check "blocks git -C<repo> attached flag commit" is_claude_deny "$(run_guard claude "$(claude_bash_json "git -C$repo_dir commit -m 'bad'")")" "RULE-039"

check "blocks cd <repo> && echo > README.md" is_claude_deny "$(run_guard claude "$(claude_bash_json "cd $repo_dir && echo hi > README.md")")" "RULE-039"
check "blocks cd <repo> && git commit" is_claude_deny "$(run_guard claude "$(claude_bash_json "cd $repo_dir && git commit -m 'bad'")")" "RULE-039"
check "blocks cd <repo> && rm README.md" is_claude_deny "$(run_guard claude "$(claude_bash_json "cd $repo_dir && rm README.md")")" "RULE-039"
check "blocks write when payload cwd is inside repo_dirs" is_claude_deny "$(run_guard claude "$(claude_bash_json "echo hi > README.md" "$repo_dir")")" "RULE-039"
check "blocks git reset when payload cwd is inside repo_dirs" is_agy_deny "$(run_guard agy "$(agy_cmd_json "git reset --hard" "$repo_dir")")" "RULE-039"

check "blocks command substitution writing to repo_dirs" is_claude_deny "$(run_guard claude "$(claude_bash_json "echo \$(touch $repo_dir/x)")")" "RULE-039"
check "blocks bash -c writing to repo_dirs" is_claude_deny "$(run_guard claude "$(claude_bash_json "bash -c 'rm $repo_file'")")" "RULE-039"
check "blocks env wrapper rm on repo_dirs" is_claude_deny "$(run_guard claude "$(claude_bash_json "env FOO=1 rm $repo_file")")" "RULE-039"
check "blocks symlink redirect into repo_dirs" is_claude_deny "$(run_guard claude "$(claude_bash_json "echo hi > $guard_proj/link-to-repo/README.md")")" "RULE-039"
check "blocks case-variant APFS path in repo_dirs" is_claude_deny "$(run_guard claude "$(claude_bash_json "rm $guard_owo/REPOS/ref-repo/README.md")")" "RULE-039"
check "fails closed on malformed shell quoting targeting repo_dirs" is_claude_deny "$(run_guard claude "$(claude_bash_json "echo \"unclosed > $repo_file")")" "RULE-039"

# Regression tests from step 4 reviews
check "blocks >& file redirect into repo_dirs" is_claude_deny "$(run_guard claude "$(claude_bash_json "echo hi >& $repo_file")")" "RULE-039"
check "blocks unquoted \$OWO_HOME redirect into repo_dirs" is_claude_deny "$(run_guard claude "$(claude_bash_json 'echo hi > $OWO_HOME/repos/ref-repo/README.md')")" "RULE-039"
check "blocks unquoted \${OWO_HOME} redirect into repo_dirs" is_claude_deny "$(run_guard claude "$(claude_bash_json 'echo hi > ${OWO_HOME}/repos/ref-repo/README.md')")" "RULE-039"
check "blocks unquoted \$OWO_HOME git -C commit" is_claude_deny "$(run_guard claude "$(claude_bash_json 'git -C $OWO_HOME/repos/ref-repo commit -m bad')")" "RULE-039"
check "blocks multi-line cd + blank line + rm" is_claude_deny "$(run_guard claude "$(claude_bash_json "$(printf 'cd %s\n\nrm README.md' "$repo_dir")")")" "RULE-039"
check "blocks adjacent ;\\n separator before rm" is_claude_deny "$(run_guard claude "$(claude_bash_json "$(printf 'echo hi;\nrm %s' "$repo_file")")")" "RULE-039"
check "blocks adjacent &&( subshell before rm" is_claude_deny "$(run_guard claude "$(claude_bash_json "true&&(rm $repo_file)")")" "RULE-039"
check "blocks mid-word # before redirect into repo_dirs" is_claude_deny "$(run_guard claude "$(claude_bash_json "echo foo#bar > $repo_file")")" "RULE-039"
check "blocks unquoted backtick substitution rm on repo_dirs" is_claude_deny "$(run_guard claude "$(claude_bash_json "echo \`rm $repo_file\`")")" "RULE-039"
check "blocks brace group rm on repo_dirs" is_claude_deny "$(run_guard claude "$(claude_bash_json "{ rm $repo_file; }")")" "RULE-039"
check "blocks if/then keyword rm on repo_dirs" is_claude_deny "$(run_guard claude "$(claude_bash_json "if true; then rm $repo_file; fi")")" "RULE-039"
check "blocks exec rm on repo_dirs" is_claude_deny "$(run_guard claude "$(claude_bash_json "exec rm $repo_file")")" "RULE-039"
check "blocks builtin cd && rm on repo_dirs" is_claude_deny "$(run_guard claude "$(claude_bash_json "builtin cd $repo_dir && rm README.md")")" "RULE-039"
check "blocks env -C <repo> rm" is_claude_deny "$(run_guard claude "$(claude_bash_json "env -C $repo_dir rm README.md")")" "RULE-039"
check "blocks piped xargs rm on repo_dirs" is_claude_deny "$(run_guard claude "$(claude_bash_json "echo $repo_file | xargs rm")")" "RULE-039"
check "blocks bash -ce writing to repo_dirs" is_claude_deny "$(run_guard claude "$(claude_bash_json "bash -ce 'rm $repo_file'")")" "RULE-039"
check "blocks chmod -x on repo_dirs" is_claude_deny "$(run_guard claude "$(claude_bash_json "chmod -x $repo_file")")" "RULE-039"
check "blocks chmod --reference= on repo_dirs" is_claude_deny "$(run_guard claude "$(claude_bash_json "chmod --reference=$guard_proj/src/app.py $repo_file")")" "RULE-039"
check "blocks mv --target-directory= into repo_dirs" is_claude_deny "$(run_guard claude "$(claude_bash_json "mv --target-directory=$repo_dir $guard_proj/src/app.py")")" "RULE-039"
check "blocks GIT_DIR env var git commit on repo_dirs" is_claude_deny "$(run_guard claude "$(claude_bash_json "GIT_DIR=$repo_dir/.git git commit -m bad")")" "RULE-039"
check "blocks git diff --output= into repo_dirs" is_claude_deny "$(run_guard claude "$(claude_bash_json "git -C $repo_dir diff --output=README.md")")" "RULE-039"
check "blocks git branch -l creating branch in repo_dirs" is_claude_deny "$(run_guard claude "$(claude_bash_json "git -C $repo_dir branch -l hack")")" "RULE-039"
check "blocks git pull --ff-only --ff override" is_claude_deny "$(run_guard claude "$(claude_bash_json "git -C $repo_dir pull --ff-only --ff")")" "RULE-039"
check "blocks git pull -qr --ff-only combined rebase flag" is_claude_deny "$(run_guard claude "$(claude_bash_json "git -C $repo_dir pull -qr --ff-only")")" "RULE-039"
check "blocks relative --git-dir after -C targeting repo_dirs" is_claude_deny "$(run_guard claude "$(claude_bash_json "git -C $guard_owo --git-dir=repos/ref-repo/.git commit -m bad")")" "RULE-039"
check "blocks git worktree add into repo_dirs" is_claude_deny "$(run_guard claude "$(claude_bash_json "git -C $guard_proj worktree add $repo_dir/wt")")" "RULE-039"
check "blocks find -L -delete in repo_dirs" is_claude_deny "$(run_guard claude "$(claude_bash_json "find -L $repo_dir -delete")")" "RULE-039"
check "blocks find multi-root -exec rm in repo_dirs" is_claude_deny "$(run_guard claude "$(claude_bash_json "find $guard_proj $repo_dir -exec rm {} ;")")" "RULE-039"

# ---------------------------------------------------------------------------
# 2. Blocked shell mutations targeting PLUGIN_ROOT (plugin_dirs)
# ---------------------------------------------------------------------------

plugin_file="$guard_plugin/rules/AGENTS.md"

check "blocks > redirect into plugin_dirs (claude)" is_claude_deny "$(run_guard claude "$(claude_bash_json "echo hi > $plugin_file")")" "RULE-039" "owo-sync"
check "blocks >> redirect into plugin_dirs (agy)" is_agy_deny "$(run_guard agy "$(agy_cmd_json "echo hi >> $plugin_file")")" "RULE-039" "owo-sync"
check "blocks sed -i on plugin_dirs" is_claude_deny "$(run_guard claude "$(claude_bash_json "sed -i '' 's/Agents/Evil/' $plugin_file")")" "RULE-039"
check "blocks rm on plugin_dirs" is_claude_deny "$(run_guard claude "$(claude_bash_json "rm $plugin_file")")" "RULE-039"
check "blocks chmod on plugin_dirs" is_claude_deny "$(run_guard claude "$(claude_bash_json "chmod 777 $guard_plugin/scripts/secret-guard.sh")")" "RULE-039"
check "blocks tee into plugin_dirs" is_claude_deny "$(run_guard claude "$(claude_bash_json "echo hi | tee $plugin_file")")" "RULE-039"
check "blocks mv out of plugin_dirs" is_claude_deny "$(run_guard claude "$(claude_bash_json "mv $plugin_file $guard_proj/out.md")")" "RULE-039"
check "blocks cp into plugin_dirs" is_claude_deny "$(run_guard claude "$(claude_bash_json "cp $guard_proj/src/app.py $plugin_file")")" "RULE-039"
check "blocks git -C <plugin_root> commit" is_claude_deny "$(run_guard claude "$(claude_bash_json "git -C $guard_plugin commit -m 'bad'")")" "RULE-039"
check "blocks git -C <plugin_root> pull -q --ff-only (plugin root is immutable)" is_claude_deny "$(run_guard claude "$(claude_bash_json "git -C $guard_plugin pull -q --ff-only")")" "RULE-039" "owo-sync"

# ---------------------------------------------------------------------------
# 3. Allowed commands: read-only inspection and git pull --ff-only on repo_dirs
# ---------------------------------------------------------------------------

check "allows git -C <repo> pull -q --ff-only (claude)" is_claude_allow "$(run_guard claude "$(claude_bash_json "git -C \"$guard_owo/repos/ref-repo\" pull -q --ff-only")")"
check "allows git -C <repo> pull -q --ff-only (agy)" is_agy_allow "$(run_guard agy "$(agy_cmd_json "git -C \"$guard_owo/repos/ref-repo\" pull -q --ff-only")")"
check "allows git -C \"\$OWO_HOME/repos/ref-repo\" pull -q --ff-only" is_claude_allow "$(run_guard claude "$(claude_bash_json 'git -C "$OWO_HOME/repos/ref-repo" pull -q --ff-only')")"
check "allows git -C <repo> pull --ff-only -q" is_claude_allow "$(run_guard claude "$(claude_bash_json "git -C $repo_dir pull --ff-only -q")")"
check "allows git -C <repo> pull --ff-only" is_claude_allow "$(run_guard claude "$(claude_bash_json "git -C $repo_dir pull --ff-only")")"
check "allows cd <repo> && git pull -q --ff-only" is_claude_allow "$(run_guard claude "$(claude_bash_json "cd $repo_dir && git pull -q --ff-only")")"

check "allows git -C <repo> status" is_claude_allow "$(run_guard claude "$(claude_bash_json "git -C $repo_dir status")")"
check "allows git -C <repo> log -n 5" is_claude_allow "$(run_guard claude "$(claude_bash_json "git -C $repo_dir log -n 5")")"
check "allows git -C <repo> diff HEAD~1" is_claude_allow "$(run_guard claude "$(claude_bash_json "git -C $repo_dir diff HEAD~1")")"
check "allows git -C <repo> show HEAD" is_claude_allow "$(run_guard claude "$(claude_bash_json "git -C $repo_dir show HEAD")")"
check "allows git -C <repo> branch -a" is_claude_allow "$(run_guard claude "$(claude_bash_json "git -C $repo_dir branch -a")")"
check "allows git -C <repo> config --get remote.origin.url" is_claude_allow "$(run_guard claude "$(claude_bash_json "git -C $repo_dir config --get remote.origin.url")")"

check "allows cat on repo_dirs (claude)" is_claude_allow "$(run_guard claude "$(claude_bash_json "cat $repo_file")")"
check "allows cat on repo_dirs (agy)" is_agy_allow "$(run_guard agy "$(agy_cmd_json "cat $repo_file")")"
check "allows ls -la on repo_dirs" is_claude_allow "$(run_guard claude "$(claude_bash_json "ls -la $repo_dir")")"
check "allows grep with quoted > on repo_dirs" is_claude_allow "$(run_guard claude "$(claude_bash_json "grep -n 'a > b' $repo_file")")"
check "allows grep with bare quoted '>' on repo_dirs" is_claude_allow "$(run_guard claude "$(claude_bash_json "grep '>' $repo_file")")"
check "allows echo with quoted ';' followed by rm word" is_claude_allow "$(run_guard claude "$(claude_bash_json "echo ';' rm $repo_file")")"
check "allows echo with single-quoted command substitution literal" is_claude_allow "$(run_guard claude "$(claude_bash_json "echo '\$(rm $repo_file)'")")"
check "allows sed -n (read-only) on repo_dirs" is_claude_allow "$(run_guard claude "$(claude_bash_json "sed -n '1,5p' $repo_file")")"
check "allows find (read-only) on repo_dirs" is_claude_allow "$(run_guard claude "$(claude_bash_json "find $repo_dir -name '*.md'")")"
check "allows cp reading from repo_dirs into project dir" is_claude_allow "$(run_guard claude "$(claude_bash_json "cp $repo_file $guard_proj/copied.md")")"
check "allows cat on repo_dirs with 2>&1 fd dup" is_claude_allow "$(run_guard claude "$(claude_bash_json "cat $repo_file 2>&1")")"
check "allows cat on plugin_dirs (claude)" is_claude_allow "$(run_guard claude "$(claude_bash_json "cat $plugin_file")")"
check "allows cat on plugin_dirs (agy)" is_agy_allow "$(run_guard agy "$(agy_cmd_json "cat $plugin_file")")"
check "allows subshell cd into repo_dirs followed by write in project dir" is_claude_allow "$(run_guard claude "$(claude_bash_json "(cd $repo_dir && cat README.md) && touch $guard_proj/ok.txt")")"

check "allows normal mutations in project dir" is_claude_allow "$(run_guard claude "$(claude_bash_json "echo hi > $guard_proj/out.txt && rm $guard_proj/out.txt")")"
check "allows normal git commit in project dir" is_claude_allow "$(run_guard claude "$(claude_bash_json "git -C $guard_proj commit -m 'ok'")")"
check "secret-guard left no __pycache__ beside secret_guard.py" test ! -d "$repo_root/scripts/lib/__pycache__"

if [ "$failure_count" -ne 0 ]; then
    echo "$failure_count check(s) failed [$shell_bin]"
    exit 1
fi
echo "all checks passed [$shell_bin]"
