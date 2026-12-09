#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
UNINSTALL_SCRIPT="${ROOT_DIR}/scripts/uninstall.sh"

is_safe_temp_base() {
  local d="$1"
  [ -n "$d" ] && [ -d "$d" ] || return 1
  case "$d" in
    /tmp|/tmp/*|/private/tmp|/private/tmp/*) return 1 ;;
  esac
  return 0
}

TEST_BASE=""
for candidate in "${RUNNER_TEMP:-}" "${TMPDIR:-}" "$(getconf DARWIN_USER_TEMP_DIR 2>/dev/null || true)"; do
  if is_safe_temp_base "$candidate"; then
    TEST_BASE="$candidate"
    break
  fi
done
if [ -z "$TEST_BASE" ]; then
  echo "ERROR: Could not resolve non-/tmp temp base directory (RUNNER_TEMP/TMPDIR/DARWIN_USER_TEMP_DIR)" >&2
  exit 1
fi

WORK_DIR="$(mktemp -d "${TEST_BASE%/}/owo-harness-uninstall-test.XXXXXX")"
chmod 0700 "$WORK_DIR"
cleanup() {
  rm -rf -- "$WORK_DIR"
}
trap cleanup EXIT INT TERM

fail() {
  echo "FAIL: $1" >&2
  exit 1
}

assert_exists() {
  if [ ! -e "$1" ] && [ ! -L "$1" ]; then
    fail "expected path to exist: $1"
  fi
}

assert_absent() {
  if [ -e "$1" ] || [ -L "$1" ]; then
    fail "expected path to be absent: $1"
  fi
}

setup_mock_bin() {
  local mock_bin="$1"
  local call_log="$2"
  local sentinel_file="$3"
  local sec_fail_code="${4:-0}"

  mkdir -p -- "$mock_bin"
  : > "$call_log"

  local cmd
  for cmd in launchctl pkill tccutil; do
    cat > "${mock_bin}/${cmd}" <<EOF
#!/usr/bin/env bash
set -euo pipefail
printf '${cmd} %s\n' "\$*" >> "${call_log}"
exit 0
EOF
    chmod 0755 "${mock_bin}/${cmd}"
  done

  cat > "${mock_bin}/security" <<EOF
#!/usr/bin/env bash
set -euo pipefail
if [ "${sec_fail_code}" -ne 0 ]; then
  exit "${sec_fail_code}"
fi
if [ -n "${sentinel_file}" ] && [ ! -f "${sentinel_file}" ]; then
  printf 'ERROR: sentinel already deleted before security call\n' >&2
  exit 99
fi
printf 'security %s\n' "\$*" >> "${call_log}"
STATE_FILE="${mock_bin}/.sec-seen-\$(printf '%s' "\$*" | tr -c 'A-Za-z0-9' '_')"
if [ -f "\$STATE_FILE" ]; then
  exit 44
fi
: > "\$STATE_FILE"
exit 0
EOF
  chmod 0755 "${mock_bin}/security"
}

populate_fake_home() {
  local fake_home="$1"
  local fake_darwin_tmp="$2"
  local with_sibling="$3"

  mkdir -p -- \
    "${fake_home}/.local/bin" \
    "${fake_home}/.cargo/bin" \
    "${fake_home}/.gemini/config/plugins/owo-harness/skills" \
    "${fake_home}/.owo/harness/rules" \
    "${fake_home}/.owo/extensions" \
    "${fake_home}/.owo/cache" \
    "${fake_home}/Library/LaunchAgents" \
    "${fake_home}/Library/Application Support/owo/harness" \
    "${fake_home}/Library/Caches/owo-harness" \
    "${fake_home}/.config/owo" \
    "${fake_darwin_tmp}/owo-harness-stage"

  printf '#!/bin/sh\nexit 0\n' > "${fake_home}/.local/bin/owo-monitor"
  printf '#!/bin/sh\nexit 0\n' > "${fake_home}/.local/bin/owo-statusline"
  printf '#!/bin/sh\nexit 0\n' > "${fake_home}/.local/bin/owo-harness-init"
  printf '#!/bin/sh\nexit 0\n' > "${fake_home}/.local/bin/owo-sync"
  printf '#!/bin/sh\nexit 0\n' > "${fake_home}/.local/bin/owo-harness-mcp"
  printf '#!/bin/sh\nexit 0\n' > "${fake_home}/.cargo/bin/control-panel"
  chmod 0755 \
    "${fake_home}/.local/bin/owo-monitor" \
    "${fake_home}/.local/bin/owo-statusline" \
    "${fake_home}/.local/bin/owo-harness-init" \
    "${fake_home}/.local/bin/owo-sync" \
    "${fake_home}/.local/bin/owo-harness-mcp" \
    "${fake_home}/.cargo/bin/control-panel"

  printf '# staged plugin\n' > "${fake_home}/.gemini/config/plugins/owo-harness/skills/demo.md"
  printf '# staged harness\n' > "${fake_home}/.owo/harness/rules/AGENTS.md"
  printf '# personal rules\n' > "${fake_home}/.owo/extensions/rules.md"
  printf 'usage=42\n' > "${fake_home}/.owo/cache/usage.txt"

  printf '<plist/>\n' > "${fake_home}/Library/LaunchAgents/dev.constdecimalserrno.owo-harness.plist"
  printf '<plist/>\n' > "${fake_home}/Library/LaunchAgents/dev.constdecimalserrno.owo-control-panel.plist"
  printf '<plist/>\n' > "${fake_home}/Library/LaunchAgents/dev.constdecimalserrno.owo-monitor.plist"

  : > "${fake_home}/Library/Application Support/owo/harness/control.sock"
  printf 'state\n' > "${fake_home}/Library/Application Support/owo/harness/state.dat"
  printf 'cache\n' > "${fake_home}/Library/Caches/owo-harness/index.tmp"
  : > "${fake_darwin_tmp}/owo-harness-stage/tmp.sock"
  : > "${fake_darwin_tmp}/owo-monitor-run.sock"

  printf 'schema_version = 1\n' > "${fake_home}/.config/owo/harness.toml"

  if [ "$with_sibling" = "1" ]; then
    mkdir -p -- \
      "${fake_home}/Library/Application Support/owo/speak" \
      "${fake_home}/.gemini/config/plugins/other-plugin" \
      "${fake_darwin_tmp}/owo-ssh"
    printf 'encrypted\n' > "${fake_home}/Library/Application Support/owo/speak/vault.owoe"
    printf 'enabled = true\n' > "${fake_home}/.config/owo/speak.toml"
    printf 'keep\n' > "${fake_home}/.gemini/config/plugins/other-plugin/README.md"
    : > "${fake_darwin_tmp}/owo-ssh/mux-control.sock"
  fi
}

echo "==> Test 1: Bash 3.2 syntax and static security checks"
if [ ! -x "$UNINSTALL_SCRIPT" ]; then
  fail "scripts/uninstall.sh must exist and be executable"
fi
/bin/bash -n "$UNINSTALL_SCRIPT"
head -n 5 "$UNINSTALL_SCRIPT" | grep -q 'set -euo pipefail' || fail "missing set -euo pipefail"
if grep -nE '(^|[[:space:];|&])eval([[:space:]]|$)' "$UNINSTALL_SCRIPT"; then
  fail "uninstall.sh must not use eval"
fi

echo "==> Test 2: --help and unknown option handling"
HELP_OUT="$(/bin/bash "$UNINSTALL_SCRIPT" --help)"
printf '%s\n' "$HELP_OUT" | grep -q -- '--purge-data' || fail "--help missing --purge-data"
printf '%s\n' "$HELP_OUT" | grep -q -- '--dry-run' || fail "--help missing --dry-run"
printf '%s\n' "$HELP_OUT" | grep -q -- '--yes' || fail "--help missing --yes"

if /bin/bash "$UNINSTALL_SCRIPT" --bogus-flag >/dev/null 2>&1; then
  fail "unknown option should exit non-zero"
fi

echo "==> Test 3: Non-interactive mode without --yes or --dry-run refuses"
T3_HOME="${WORK_DIR}/t3-home"
T3_TMP="${WORK_DIR}/t3-tmp"
populate_fake_home "$T3_HOME" "$T3_TMP" 0
if HOME="$T3_HOME" OWO_HOME="" DARWIN_USER_TEMP_DIR="$T3_TMP" \
   /bin/bash "$UNINSTALL_SCRIPT" </dev/null >/dev/null 2>&1; then
  fail "non-interactive run without --yes must refuse"
fi
assert_exists "${T3_HOME}/.local/bin/owo-monitor"

echo "==> Test 4: Tier-1 and Tier-2 --dry-run modify nothing"
T4_HOME="${WORK_DIR}/t4-home"
T4_TMP="${WORK_DIR}/t4-tmp"
populate_fake_home "$T4_HOME" "$T4_TMP" 1

DRY_T1="$(HOME="$T4_HOME" OWO_HOME="" DARWIN_USER_TEMP_DIR="$T4_TMP" /bin/bash "$UNINSTALL_SCRIPT" --dry-run)"
printf '%s\n' "$DRY_T1" | grep -q '\[dry-run\]' || fail "Tier-1 dry-run missing [dry-run] output"
printf '%s\n' "$DRY_T1" | grep -q 'owo-monitor' || fail "Tier-1 dry-run missing owo-monitor"
printf '%s\n' "$DRY_T1" | grep -q 'owo-harness' || fail "Tier-1 dry-run missing owo-harness"

DRY_T2="$(HOME="$T4_HOME" OWO_HOME="" DARWIN_USER_TEMP_DIR="$T4_TMP" /bin/bash "$UNINSTALL_SCRIPT" --purge-data --dry-run)"
printf '%s\n' "$DRY_T2" | grep -q 'security delete-generic-password' || fail "Tier-2 dry-run missing Keychain crypto-shred"
printf '%s\n' "$DRY_T2" | grep -q 'harness.toml' || fail "Tier-2 dry-run missing harness.toml"
printf '%s\n' "$DRY_T2" | grep -q 'tccutil reset All dev.constdecimalserrno.owo-harness' || fail "Tier-2 dry-run missing tccutil reset"

assert_exists "${T4_HOME}/.local/bin/owo-monitor"
assert_exists "${T4_HOME}/.gemini/config/plugins/owo-harness/skills/demo.md"
assert_exists "${T4_HOME}/.owo/harness/rules/AGENTS.md"
assert_exists "${T4_HOME}/.owo/extensions/rules.md"
assert_exists "${T4_HOME}/.config/owo/harness.toml"
assert_exists "${T4_HOME}/Library/Application Support/owo/harness/state.dat"

echo "==> Test 5: Tier-1 (--yes) removes staged/binaries/runtime while preserving user config, OWO_HOME user data, and siblings"
T5_HOME="${WORK_DIR}/t5-home"
T5_TMP="${WORK_DIR}/t5-tmp"
T5_BIN="${WORK_DIR}/t5-bin"
T5_LOG="${WORK_DIR}/t5-calls.log"
populate_fake_home "$T5_HOME" "$T5_TMP" 1
setup_mock_bin "$T5_BIN" "$T5_LOG" ""

HOME="$T5_HOME" OWO_HOME="" DARWIN_USER_TEMP_DIR="$T5_TMP" PATH="${T5_BIN}:${PATH}" \
  /bin/bash "$UNINSTALL_SCRIPT" --yes >/dev/null

grep -q 'launchctl bootout' "$T5_LOG" || fail "Tier-1 did not call launchctl bootout"
grep -q 'pkill .*control-panel' "$T5_LOG" || fail "Tier-1 did not stop control-panel"
grep -q 'pkill .*owo-monitor' "$T5_LOG" || fail "Tier-1 did not stop owo-monitor"
grep -q 'pkill .*owo-harness-mcp' "$T5_LOG" || fail "Tier-1 did not stop owo-harness-mcp"
if grep -q 'security ' "$T5_LOG"; then
  fail "Tier-1 must not touch Keychain"
fi
if grep -q 'tccutil ' "$T5_LOG"; then
  fail "Tier-1 must not reset TCC"
fi

assert_absent "${T5_HOME}/.local/bin/owo-monitor"
assert_absent "${T5_HOME}/.local/bin/owo-statusline"
assert_absent "${T5_HOME}/.local/bin/owo-harness-init"
assert_absent "${T5_HOME}/.local/bin/owo-sync"
assert_absent "${T5_HOME}/.local/bin/owo-harness-mcp"
assert_absent "${T5_HOME}/.cargo/bin/control-panel"
assert_absent "${T5_HOME}/.gemini/config/plugins/owo-harness"
assert_absent "${T5_HOME}/.owo/harness"
assert_absent "${T5_HOME}/.owo/cache"
assert_absent "${T5_HOME}/Library/LaunchAgents/dev.constdecimalserrno.owo-harness.plist"
assert_absent "${T5_HOME}/Library/LaunchAgents/dev.constdecimalserrno.owo-control-panel.plist"
assert_absent "${T5_HOME}/Library/LaunchAgents/dev.constdecimalserrno.owo-monitor.plist"
assert_absent "${T5_HOME}/Library/Application Support/owo/harness/control.sock"
assert_absent "${T5_HOME}/Library/Caches/owo-harness"
assert_absent "${T5_TMP}/owo-harness-stage"
assert_absent "${T5_TMP}/owo-monitor-run.sock"

assert_exists "${T5_HOME}/.owo/extensions/rules.md"
assert_exists "${T5_HOME}/.config/owo/harness.toml"
assert_exists "${T5_HOME}/Library/Application Support/owo/harness/state.dat"
assert_exists "${T5_HOME}/.config/owo/speak.toml"
assert_exists "${T5_HOME}/Library/Application Support/owo/speak/vault.owoe"
assert_exists "${T5_HOME}/.gemini/config/plugins/other-plugin/README.md"
assert_exists "${T5_TMP}/owo-ssh/mux-control.sock"

echo "==> Test 6: Tier-2 (--purge-data --yes) crypto-shreds Keychain FIRST, purges OWO_HOME/config/state, preserves siblings"
T6_HOME="${WORK_DIR}/t6-home"
T6_TMP="${WORK_DIR}/t6-tmp"
T6_BIN="${WORK_DIR}/t6-bin"
T6_LOG="${WORK_DIR}/t6-calls.log"
populate_fake_home "$T6_HOME" "$T6_TMP" 1
setup_mock_bin "$T6_BIN" "$T6_LOG" "${T6_HOME}/Library/Application Support/owo/harness/state.dat"

HOME="$T6_HOME" OWO_HOME="" DARWIN_USER_TEMP_DIR="$T6_TMP" PATH="${T6_BIN}:${PATH}" \
  /bin/bash "$UNINSTALL_SCRIPT" --purge-data --yes >/dev/null

grep -q 'security delete-generic-password -s dev.constdecimalserrno.owo-harness' "$T6_LOG" || fail "Tier-2 did not delete dev.constdecimalserrno.owo-harness Keychain item"
grep -q 'security delete-generic-password -s owo-harness' "$T6_LOG" || fail "Tier-2 did not delete owo-harness Keychain item"
head -n 1 "$T6_LOG" | grep -q '^security delete-generic-password' || fail "Tier-2 must call security BEFORE launchctl/pkill/tccutil"
grep -q 'tccutil reset All dev.constdecimalserrno.owo-harness' "$T6_LOG" || fail "Tier-2 did not run tccutil reset"

assert_absent "${T6_HOME}/Library/Application Support/owo/harness"
assert_absent "${T6_HOME}/.config/owo/harness.toml"
assert_absent "${T6_HOME}/.owo"

assert_exists "${T6_HOME}/.config/owo/speak.toml"
assert_exists "${T6_HOME}/Library/Application Support/owo/speak/vault.owoe"
assert_exists "${T6_HOME}/.gemini/config/plugins/other-plugin/README.md"
assert_exists "${T6_TMP}/owo-ssh/mux-control.sock"

echo "==> Test 7: Tier-2 prunes empty OwO parent directories"
T7_HOME="${WORK_DIR}/t7-home"
T7_TMP="${WORK_DIR}/t7-tmp"
T7_BIN="${WORK_DIR}/t7-bin"
T7_LOG="${WORK_DIR}/t7-calls.log"
populate_fake_home "$T7_HOME" "$T7_TMP" 0
setup_mock_bin "$T7_BIN" "$T7_LOG" "${T7_HOME}/Library/Application Support/owo/harness/state.dat"

HOME="$T7_HOME" OWO_HOME="" DARWIN_USER_TEMP_DIR="$T7_TMP" PATH="${T7_BIN}:${PATH}" \
  /bin/bash "$UNINSTALL_SCRIPT" --purge-data --yes >/dev/null

assert_absent "${T7_HOME}/.config/owo"
assert_absent "${T7_HOME}/Library/Application Support/owo"
assert_absent "${T7_HOME}/.owo"

echo "==> Test 8: Symlink targets and unsafe OWO_HOME are refused in preflight before any mutation"
T8_HOME="${WORK_DIR}/t8-home"
T8_TMP="${WORK_DIR}/t8-tmp"
T8_BIN="${WORK_DIR}/t8-bin"
T8_LOG="${WORK_DIR}/t8-calls.log"
T8_DECOY="${WORK_DIR}/t8-decoy.txt"
printf 'keep me\n' > "$T8_DECOY"
populate_fake_home "$T8_HOME" "$T8_TMP" 0
setup_mock_bin "$T8_BIN" "$T8_LOG" ""

rm -f -- "${T8_HOME}/Library/LaunchAgents/dev.constdecimalserrno.owo-harness.plist"
ln -s -- "$T8_DECOY" "${T8_HOME}/Library/LaunchAgents/dev.constdecimalserrno.owo-harness.plist"

if HOME="$T8_HOME" OWO_HOME="" DARWIN_USER_TEMP_DIR="$T8_TMP" PATH="${T8_BIN}:${PATH}" \
   /bin/bash "$UNINSTALL_SCRIPT" --yes >/dev/null 2>&1; then
  fail "symlink LaunchAgent plist should fail closed"
fi
assert_exists "$T8_DECOY"
assert_exists "${T8_HOME}/.local/bin/owo-monitor"

T8B_HOME="${WORK_DIR}/t8b-home"
T8B_TMP="${WORK_DIR}/t8b-tmp"
T8B_LOG="${WORK_DIR}/t8b-calls.log"
T8B_BIN="${WORK_DIR}/t8b-bin"
populate_fake_home "$T8B_HOME" "$T8B_TMP" 0
setup_mock_bin "$T8B_BIN" "$T8B_LOG" ""
rm -f -- "${T8B_HOME}/.config/owo/harness.toml"
ln -s -- "$T8_DECOY" "${T8B_HOME}/.config/owo/harness.toml"

if HOME="$T8B_HOME" OWO_HOME="" DARWIN_USER_TEMP_DIR="$T8B_TMP" PATH="${T8B_BIN}:${PATH}" \
   /bin/bash "$UNINSTALL_SCRIPT" --purge-data --yes >/dev/null 2>&1; then
  fail "symlink harness.toml should fail closed"
fi
assert_exists "$T8_DECOY"
assert_exists "${T8B_HOME}/Library/Application Support/owo/harness/state.dat"
if [ -s "$T8B_LOG" ]; then
  fail "preflight symlink refusal must abort before Keychain/launchctl mutations"
fi

T8C_HOME="${WORK_DIR}/t8c-home"
T8C_TMP="${WORK_DIR}/t8c-tmp"
T8C_LOG="${WORK_DIR}/t8c-calls.log"
T8C_BIN="${WORK_DIR}/t8c-bin"
populate_fake_home "$T8C_HOME" "$T8C_TMP" 0
setup_mock_bin "$T8C_BIN" "$T8C_LOG" ""

if HOME="$T8C_HOME" OWO_HOME="${T8C_HOME}/../escape" DARWIN_USER_TEMP_DIR="$T8C_TMP" PATH="${T8C_BIN}:${PATH}" \
   /bin/bash "$UNINSTALL_SCRIPT" --purge-data --yes >/dev/null 2>&1; then
  fail "OWO_HOME with .. traversal should fail closed"
fi
if HOME="$T8C_HOME" OWO_HOME="$T8C_HOME" DARWIN_USER_TEMP_DIR="$T8C_TMP" PATH="${T8C_BIN}:${PATH}" \
   /bin/bash "$UNINSTALL_SCRIPT" --purge-data --yes >/dev/null 2>&1; then
  fail "OWO_HOME equal to HOME should fail closed"
fi
if HOME="$T8C_HOME" OWO_HOME="//${T8C_HOME#/}" DARWIN_USER_TEMP_DIR="$T8C_TMP" PATH="${T8C_BIN}:${PATH}" \
   /bin/bash "$UNINSTALL_SCRIPT" --purge-data --yes >/dev/null 2>&1; then
  fail "OWO_HOME with leading // should fail closed"
fi
if HOME="$T8C_HOME" OWO_HOME="/./${T8C_HOME#/}" DARWIN_USER_TEMP_DIR="$T8C_TMP" PATH="${T8C_BIN}:${PATH}" \
   /bin/bash "$UNINSTALL_SCRIPT" --purge-data --yes >/dev/null 2>&1; then
  fail "OWO_HOME with /./ segment should fail closed"
fi
if HOME="$T8C_HOME" OWO_HOME="${T8C_HOME}/." DARWIN_USER_TEMP_DIR="$T8C_TMP" PATH="${T8C_BIN}:${PATH}" \
   /bin/bash "$UNINSTALL_SCRIPT" --purge-data --yes >/dev/null 2>&1; then
  fail "OWO_HOME with trailing /. should fail closed"
fi
if HOME="$T8C_HOME" OWO_HOME="/Users" DARWIN_USER_TEMP_DIR="$T8C_TMP" PATH="${T8C_BIN}:${PATH}" \
   /bin/bash "$UNINSTALL_SCRIPT" --purge-data --yes >/dev/null 2>&1; then
  fail "OWO_HOME set to top-level /Users should fail closed"
fi
assert_exists "${T8C_HOME}/.owo/extensions/rules.md"

T8D_HOME="${WORK_DIR}/t8d-home"
T8D_TMP="${WORK_DIR}/t8d-tmp"
T8D_LOG="${WORK_DIR}/t8d-calls.log"
T8D_BIN="${WORK_DIR}/t8d-bin"
populate_fake_home "$T8D_HOME" "$T8D_TMP" 0
setup_mock_bin "$T8D_BIN" "$T8D_LOG" ""
rm -rf -- "${T8D_HOME}/.config"
ln -s -- "$T8_DECOY" "${T8D_HOME}/.config"
if HOME="$T8D_HOME" OWO_HOME="" DARWIN_USER_TEMP_DIR="$T8D_TMP" PATH="${T8D_BIN}:${PATH}" \
   /bin/bash "$UNINSTALL_SCRIPT" --purge-data --yes >/dev/null 2>&1; then
  fail "symlinked parent ~/.config should fail closed in preflight"
fi
if [ -s "$T8D_LOG" ]; then
  fail "symlinked parent preflight must abort before Keychain mutations"
fi

T8E_HOME="${WORK_DIR}/t8e-home"
T8E_TMP="${WORK_DIR}/t8e-tmp"
T8E_LOG="${WORK_DIR}/t8e-calls.log"
T8E_BIN="${WORK_DIR}/t8e-bin"
populate_fake_home "$T8E_HOME" "$T8E_TMP" 0
setup_mock_bin "$T8E_BIN" "$T8E_LOG" ""
rm -f -- "${T8E_HOME}/.config/owo/harness.toml"
mkdir -p -- "${T8E_HOME}/.config/owo/harness.toml"
if HOME="$T8E_HOME" OWO_HOME="" DARWIN_USER_TEMP_DIR="$T8E_TMP" PATH="${T8E_BIN}:${PATH}" \
   /bin/bash "$UNINSTALL_SCRIPT" --purge-data --yes >/dev/null 2>&1; then
  fail "type mismatch (harness.toml as dir) should fail closed in preflight"
fi
if [ -s "$T8E_LOG" ]; then
  fail "type mismatch preflight must abort before Keychain mutations"
fi

echo "==> Test 9: Keychain error during Tier-2 fails closed before deleting disk data"
T9_HOME="${WORK_DIR}/t9-home"
T9_TMP="${WORK_DIR}/t9-tmp"
T9_BIN="${WORK_DIR}/t9-bin"
T9_LOG="${WORK_DIR}/t9-calls.log"
populate_fake_home "$T9_HOME" "$T9_TMP" 0
setup_mock_bin "$T9_BIN" "$T9_LOG" "" 36

if HOME="$T9_HOME" OWO_HOME="" DARWIN_USER_TEMP_DIR="$T9_TMP" PATH="${T9_BIN}:${PATH}" \
   /bin/bash "$UNINSTALL_SCRIPT" --purge-data --yes >/dev/null 2>&1; then
  fail "Keychain exit 36 should fail closed during Tier-2 purge"
fi
assert_exists "${T9_HOME}/Library/Application Support/owo/harness/state.dat"
assert_exists "${T9_HOME}/.config/owo/harness.toml"
assert_exists "${T9_HOME}/.owo/extensions/rules.md"

echo "==> Test 10: Legacy ~/context fallback and spaces in HOME"
T10_HOME="${WORK_DIR}/t10 home with spaces"
T10_TMP="${WORK_DIR}/t10 tmp"
T10_BIN="${WORK_DIR}/t10-bin"
T10_LOG="${WORK_DIR}/t10-calls.log"
mkdir -p -- "${T10_HOME}/context/harness" "${T10_HOME}/context/extensions" "${T10_TMP}"
printf '# legacy\n' > "${T10_HOME}/context/harness/AGENTS.md"
printf '# personal\n' > "${T10_HOME}/context/extensions/rules.md"
setup_mock_bin "$T10_BIN" "$T10_LOG" ""

HOME="$T10_HOME" OWO_HOME="" DARWIN_USER_TEMP_DIR="$T10_TMP" PATH="${T10_BIN}:${PATH}" \
  /bin/bash "$UNINSTALL_SCRIPT" --yes >/dev/null
assert_absent "${T10_HOME}/context/harness"
assert_exists "${T10_HOME}/context/extensions/rules.md"

HOME="$T10_HOME" OWO_HOME="" DARWIN_USER_TEMP_DIR="$T10_TMP" PATH="${T10_BIN}:${PATH}" \
  /bin/bash "$UNINSTALL_SCRIPT" --purge-data --yes >/dev/null
assert_absent "${T10_HOME}/context"

echo "==> All owo-harness uninstall.sh tests passed"
