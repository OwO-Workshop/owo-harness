#!/bin/bash
set -euo pipefail
# Unit tests for tools/lib/owo-home.sh - runs under both bash and zsh:
#   bash tools/lib/test-owo-home.sh
#   zsh tools/lib/test-owo-home.sh

script_dir="$(cd "$(dirname "$0")" && pwd)"
lib_path="$script_dir/owo-home.sh"

scratch_folder="$(mktemp -d)"
trap 'rm -rf "$scratch_folder"' EXIT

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

if [ ! -f "$lib_path" ]; then
    echo "FAIL  missing library: $lib_path"
    exit 1
fi

# Run a snippet in a clean subshell with the current shell binary (bash or zsh)
if [ -n "${ZSH_VERSION:-}" ]; then
    shell_bin="${SHELL_BIN:-zsh}"
else
    shell_bin="${SHELL_BIN:-bash}"
fi

run_case() {
    local fake_home="$1"
    local explicit_owo="$2"
    local snippet="$3"
    local env_args=(-i "PATH=$PATH")
    local setup="set -eu;"
    if [ "$fake_home" = "__UNSET__" ]; then
        setup="$setup unset HOME;"
    else
        env_args+=("HOME=$fake_home")
    fi
    if [ "$explicit_owo" != "__UNSET__" ]; then
        env_args+=("OWO_HOME=$explicit_owo")
    fi
    env "${env_args[@]}" "$shell_bin" -c "$setup source \"$lib_path\"; $snippet"
}

# 1. Explicit OWO_HOME wins over both ~/.owo and ~/context, stripping trailing slashes
home_explicit="$scratch_folder/home-explicit"
mkdir -p "$home_explicit/.owo" "$home_explicit/context"
actual="$(run_case "$home_explicit" "$scratch_folder/custom-owo///" 'printf "%s" "$OWO_HOME"')"
check_eq "explicit OWO_HOME wins and strips trailing slashes" "$scratch_folder/custom-owo" "$actual"

actual="$(run_case "$home_explicit" "/" 'printf "%s" "$OWO_HOME"')"
check_eq "explicit root OWO_HOME keeps single slash" "/" "$actual"

actual="$(run_case "__UNSET__" "$scratch_folder/no-home-owo/" 'printf "%s" "$OWO_HOME"')"
check_eq "explicit OWO_HOME works even if HOME is unset" "$scratch_folder/no-home-owo" "$actual"

# 2. OWO_HOME unset, ~/.owo exists -> returns $HOME/.owo even if ~/context also exists
home_both="$scratch_folder/home-both"
mkdir -p "$home_both/.owo" "$home_both/context"
actual="$(run_case "$home_both" "__UNSET__" 'printf "%s" "$OWO_HOME"')"
check_eq "existing ~/.owo wins over ~/context" "$home_both/.owo" "$actual"

# 3. OWO_HOME unset, ~/.owo absent, ~/context exists -> legacy fallback $HOME/context
home_legacy="$scratch_folder/home-legacy"
mkdir -p "$home_legacy/context"
actual="$(run_case "$home_legacy" "__UNSET__" 'printf "%s" "$OWO_HOME"')"
check_eq "legacy ~/context fallback when ~/.owo is absent" "$home_legacy/context" "$actual"

# 4. OWO_HOME unset, neither exists -> fresh install default $HOME/.owo
home_fresh="$scratch_folder/home-fresh"
mkdir -p "$home_fresh"
actual="$(run_case "$home_fresh" "__UNSET__" 'printf "%s" "$OWO_HOME"')"
check_eq "fresh install defaults to ~/.owo" "$home_fresh/.owo" "$actual"

# 5. Empty OWO_HOME is treated as unset
actual="$(run_case "$home_legacy" "" 'printf "%s" "$OWO_HOME"')"
check_eq "empty OWO_HOME falls through to legacy ~/context" "$home_legacy/context" "$actual"

# 6. Trailing slash on HOME and root HOME="/" do not produce double slashes
actual="$(run_case "$home_fresh/" "__UNSET__" 'printf "%s" "$OWO_HOME"')"
check_eq "trailing slash on HOME is normalized" "$home_fresh/.owo" "$actual"

actual="$(run_case "/" "__UNSET__" 'printf "%s" "$OWO_HOME"')"
check_eq "root HOME resolves without double slash" "/.owo" "$actual"

# 7. Symlink edge cases: ~/.owo symlink and ~/context symlink
home_sym_owo="$scratch_folder/home-sym-owo"
target_owo="$scratch_folder/real-owo"
mkdir -p "$home_sym_owo/context" "$target_owo"
ln -s "$target_owo" "$home_sym_owo/.owo"
actual="$(run_case "$home_sym_owo" "__UNSET__" 'printf "%s" "$OWO_HOME"')"
check_eq "symlinked ~/.owo wins over ~/context" "$home_sym_owo/.owo" "$actual"

home_sym_legacy="$scratch_folder/home-sym-legacy"
target_legacy="$scratch_folder/real-context"
mkdir -p "$home_sym_legacy" "$target_legacy"
ln -s "$target_legacy" "$home_sym_legacy/context"
actual="$(run_case "$home_sym_legacy" "__UNSET__" 'printf "%s" "$OWO_HOME"')"
check_eq "symlinked ~/context triggers legacy fallback" "$home_sym_legacy/context" "$actual"

home_dangling="$scratch_folder/home-dangling"
mkdir -p "$home_dangling/context"
ln -s "$scratch_folder/nonexistent-target" "$home_dangling/.owo"
actual="$(run_case "$home_dangling" "__UNSET__" 'printf "%s" "$OWO_HOME"')"
check_eq "dangling ~/.owo symlink is respected rather than falling back" "$home_dangling/.owo" "$actual"

# 8. Missing HOME with unset OWO_HOME fails cleanly with non-zero exit
set +e
error_output="$(run_case "__UNSET__" "__UNSET__" 'printf "%s" "$OWO_HOME"' 2>&1)"
exit_code=$?
set -e
check "unset HOME and unset OWO_HOME exits non-zero" [ "$exit_code" -ne 0 ]
check "unset HOME error mentions HOME" grep -qF "HOME" <<< "$error_output"

# 9. OWO_HOME is exported to child processes
actual="$(run_case "$home_fresh" "__UNSET__" 'sh -c "printf %s \"\$OWO_HOME\""')"
check_eq "sourcing exports OWO_HOME to child processes" "$home_fresh/.owo" "$actual"

# 10. owo_home_rel_to_home computes relative path under $HOME
actual="$(run_case "$home_fresh" "__UNSET__" 'owo_home_rel_to_home')"
check_eq "owo_home_rel_to_home returns .owo for default" ".owo" "$actual"

actual="$(run_case "$home_legacy" "__UNSET__" 'owo_home_rel_to_home')"
check_eq "owo_home_rel_to_home returns context for legacy" "context" "$actual"

actual="$(run_case "$home_fresh" "$home_fresh/nested/dir/" 'owo_home_rel_to_home')"
check_eq "owo_home_rel_to_home handles nested path under HOME" "nested/dir" "$actual"

actual="$(run_case "$home_fresh" "__UNSET__" "owo_home_rel_to_home \"$home_fresh/custom/sub/\"")"
check_eq "owo_home_rel_to_home accepts explicit path argument" "custom/sub" "$actual"

actual="$(run_case "/" "__UNSET__" 'owo_home_rel_to_home "/.owo"')"
check_eq "owo_home_rel_to_home handles root HOME" ".owo" "$actual"

# 11. owo_home_rel_to_home rejects paths outside $HOME, equal to $HOME, or with traversal/empty segments
set +e
error_output="$(run_case "$home_fresh" "$scratch_folder/outside-home" 'owo_home_rel_to_home' 2>&1)"
exit_code=$?
set -e
check "owo_home_rel_to_home fails for path outside HOME" [ "$exit_code" -ne 0 ]
check "outside HOME error explains why" grep -qF "not inside HOME" <<< "$error_output"

set +e
error_output="$(run_case "$home_fresh" "$home_fresh" 'owo_home_rel_to_home' 2>&1)"
exit_code=$?
set -e
check "owo_home_rel_to_home fails when path equals HOME" [ "$exit_code" -ne 0 ]

set +e
error_output="$(run_case "$home_fresh" "__UNSET__" "owo_home_rel_to_home \"$home_fresh/..\" " 2>&1)"
exit_code=$?
set -e
check "owo_home_rel_to_home rejects .. traversal" [ "$exit_code" -ne 0 ]

set +e
error_output="$(run_case "$home_fresh" "__UNSET__" "owo_home_rel_to_home \"$home_fresh//sub\"" 2>&1)"
exit_code=$?
set -e
check "owo_home_rel_to_home rejects duplicate slashes" [ "$exit_code" -ne 0 ]

# 12. Sourcing in zsh must not clobber PATH (guards against zsh $path special var)
actual="$(run_case "$home_fresh" "__UNSET__" 'printf "%s" "$PATH"')"
check_eq "sourcing preserves PATH intact" "$PATH" "$actual"

# 13. Shared owo_bin() lookup: OWO_BIN -> $OWO_HOME/global/releases/current/{bin/,}owo -> ~/.local/bin/owo -> PATH
bin_home="$scratch_folder/owo-bin-home"
bin_owo_home="$bin_home/.owo"
bin_rel_dir="$bin_owo_home/global/releases/current"
bin_path_dir="$scratch_folder/owo-bin-path"
mkdir -p "$bin_rel_dir/bin" "$bin_home/.local/bin" "$bin_path_dir"

for candidate in \
    "$bin_rel_dir/bin/owo" \
    "$bin_rel_dir/owo" \
    "$bin_home/.local/bin/owo" \
    "$bin_path_dir/owo"; do
    printf '#!/bin/sh\nexit 0\n' > "$candidate"
    chmod +x "$candidate"
done

actual="$(env -i HOME="$bin_home" OWO_BIN="$bin_path_dir/owo" PATH="/usr/bin:/bin" "$shell_bin" -c "set -eu; source \"$lib_path\"; owo_bin")"
check_eq "owo_bin honors explicit OWO_BIN override" "$bin_path_dir/owo" "$actual"

set +e
env -i HOME="$bin_home" OWO_BIN="" PATH="$bin_path_dir:/usr/bin:/bin" "$shell_bin" -c "set -eu; source \"$lib_path\"; owo_bin" >/dev/null 2>&1
rc=$?
set -e
check "owo_bin fails closed when OWO_BIN is explicitly empty" [ "$rc" -ne 0 ]

actual="$(env -i HOME="$bin_home" PATH="$bin_path_dir:/usr/bin:/bin" "$shell_bin" -c "set -eu; source \"$lib_path\"; owo_bin")"
check_eq "owo_bin prefers \$OWO_HOME/global/releases/current/bin/owo" "$bin_rel_dir/bin/owo" "$actual"

rm -f "$bin_rel_dir/bin/owo"
actual="$(env -i HOME="$bin_home" PATH="$bin_path_dir:/usr/bin:/bin" "$shell_bin" -c "set -eu; source \"$lib_path\"; owo_bin")"
check_eq "owo_bin falls back to \$OWO_HOME/global/releases/current/owo" "$bin_rel_dir/owo" "$actual"

rm -f "$bin_rel_dir/owo"
actual="$(env -i HOME="$bin_home" PATH="/usr/bin:/bin" "$shell_bin" -c "set -eu; source \"$lib_path\"; owo_bin")"
check_eq "owo_bin finds ~/.local/bin/owo under minimal PATH" "$bin_home/.local/bin/owo" "$actual"

rm -f "$bin_home/.local/bin/owo"
actual="$(env -i HOME="$bin_home" PATH="$bin_path_dir:/usr/bin:/bin" "$shell_bin" -c "set -eu; source \"$lib_path\"; owo() { echo fake; }; owo_bin")"
check_eq "owo_bin resolves PATH and ignores shell function named owo" "$bin_path_dir/owo" "$actual"

set +e
actual="$(env -i HOME="$bin_home" PATH="/usr/bin:/bin" "$shell_bin" -c "set -eu; source \"$lib_path\"; owo_bin" 2>/dev/null)"
rc=$?
set -e
check "owo_bin exits non-zero when no owo binary exists" [ "$rc" -ne 0 ]

cwd_trap="$scratch_folder/cwd-trap"
mkdir -p "$cwd_trap"
printf '#!/bin/sh\nexit 0\n' > "$cwd_trap/owo"
chmod +x "$cwd_trap/owo"
set +e
actual="$(cd "$cwd_trap" && env -i HOME="$bin_home" PATH=":/usr/bin:/bin" "$shell_bin" -c "set -eu; source \"$lib_path\"; owo_bin" 2>/dev/null)"
rc=$?
set -e
check "owo_bin ignores ./owo in CWD on empty PATH segment" [ "$rc" -ne 0 ]

if [ "$failure_count" -ne 0 ]; then
    echo "$failure_count check(s) failed"
    exit 1
fi
echo "all checks passed"
