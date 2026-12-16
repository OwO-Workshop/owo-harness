#!/usr/bin/env bash
set -euo pipefail

# Clean removal contract for OwO Harness (Tier-1 default, Tier-2 --purge-data).

DRY_RUN=0
PURGE_DATA=0
ASSUME_YES=0

TCC_BUNDLE_ID="dev.constdecimalserrno.owo-harness"
LAUNCH_AGENT_LABELS="dev.owo.harness dev.constdecimalserrno.owo-harness dev.constdecimalserrno.owo-control-panel dev.constdecimalserrno.owo-monitor"
COMPANION_BINS="owo-monitor owo-statusline control-panel owo-harness-mcp owo-harness-init owo-sync"
DARWIN_TMP_PREFIXES="owo-harness owo-monitor owo-statusline owo-control-panel"

usage() {
  cat <<'EOF'
Usage: scripts/uninstall.sh [OPTIONS]

Cleanly removes OwO Harness (staged plugin/harness, standalone companion
binaries, LaunchAgents, and runtime sockets/caches) following The OwO Line
clean removal contract.

Options:
  --purge-data   Tier-2 crypto-shred: delete macOS Keychain keys FIRST, then
                 remove OwO Harness config (~/.config/owo/harness.toml),
                 runtime state, $OWO_HOME workspace, and reset TCC.
  --dry-run      Print every action and path without modifying the system.
  --yes, -y      Non-interactive confirmation (required when stdin is not a TTY).
  -h, --help     Show this help message and exit.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --dry-run)
      DRY_RUN=1
      ;;
    --purge-data)
      PURGE_DATA=1
      ;;
    --yes|-y)
      ASSUME_YES=1
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      printf 'ERROR: unknown option: %s\n' "$1" >&2
      usage >&2
      exit 2
      ;;
  esac
  shift
done

strip_trailing_slashes() {
  local p="$1"
  while [ "${#p}" -gt 1 ] && [ "${p%/}" != "$p" ]; do
    p="${p%/}"
  done
  printf '%s' "$p"
}

has_invalid_segments() {
  local p="$1"
  case "$p" in
    *[[:cntrl:]]*|*"//"*|*"/./"*|*"/."|*"/.."|*"/../"*)
      return 0
      ;;
  esac
  return 1
}

if [ -z "${HOME:-}" ]; then
  printf 'ERROR: HOME environment variable is not set\n' >&2
  exit 1
fi
case "$HOME" in
  /*) ;;
  *)
    printf 'ERROR: HOME must be an absolute path: %s\n' "$HOME" >&2
    exit 1
    ;;
esac
if has_invalid_segments "$HOME"; then
  printf 'ERROR: refusing HOME with unsafe segments or control characters\n' >&2
  exit 1
fi
HOME_DIR="$(strip_trailing_slashes "$HOME")"
if [ "$HOME_DIR" = "/" ]; then
  printf 'ERROR: refusing to operate with HOME=/\n' >&2
  exit 1
fi

is_safe_path() {
  local p="$1"
  if [ -z "$p" ]; then
    return 1
  fi
  case "$p" in
    /*) ;;
    *) return 1 ;;
  esac
  if has_invalid_segments "$p"; then
    return 1
  fi
  local norm
  norm="$(strip_trailing_slashes "$p")"
  case "$norm" in
    "/"|"$HOME_DIR"|/Users|/home|/System|/Library|/Applications|/etc|/usr|/var|/bin|/sbin|/opt|/private|/tmp|/tmp/*|/private/tmp|/private/tmp/*)
      return 1
      ;;
  esac
  return 0
}

validate_safe_path() {
  local p="$1"
  if ! is_safe_path "$p"; then
    printf 'ERROR: refusing unsafe path: %s\n' "$p" >&2
    exit 1
  fi
}

refuse_if_symlink() {
  local p="$1"
  if [ -L "$p" ]; then
    printf 'ERROR: refusing symlink target: %s\n' "$p" >&2
    exit 1
  fi
}

preflight_expect_file() {
  local p="$1"
  validate_safe_path "$p"
  refuse_if_symlink "$p"
  if [ -d "$p" ]; then
    printf 'ERROR: expected file/socket but found directory: %s\n' "$p" >&2
    exit 1
  fi
}

preflight_expect_dir() {
  local d="$1"
  validate_safe_path "$d"
  refuse_if_symlink "$d"
  if [ -e "$d" ] && [ ! -d "$d" ]; then
    printf 'ERROR: expected directory but found non-directory: %s\n' "$d" >&2
    exit 1
  fi
}

resolve_owo_home_dir() {
  if [ -n "${OWO_HOME:-}" ]; then
    if has_invalid_segments "$OWO_HOME"; then
      printf 'ERROR: refusing unsafe OWO_HOME: %s\n' "$OWO_HOME" >&2
      exit 1
    fi
    strip_trailing_slashes "$OWO_HOME"
    return 0
  fi
  if [ -e "${HOME_DIR}/.owo" ] || [ -L "${HOME_DIR}/.owo" ]; then
    printf '%s' "${HOME_DIR}/.owo"
    return 0
  fi
  if [ -e "${HOME_DIR}/context" ] || [ -L "${HOME_DIR}/context" ]; then
    printf '%s' "${HOME_DIR}/context"
    return 0
  fi
  printf '%s' "${HOME_DIR}/.owo"
}

OWO_HOME_DIR="$(resolve_owo_home_dir)"
validate_safe_path "$OWO_HOME_DIR"

APP_SUPPORT_OWO="${HOME_DIR}/Library/Application Support/owo"
CONFIG_OWO="${HOME_DIR}/.config/owo"
LAUNCH_AGENTS_DIR="${HOME_DIR}/Library/LaunchAgents"
CACHES_HARNESS="${HOME_DIR}/Library/Caches/owo-harness"

resolve_darwin_tmp_dir() {
  local raw="${DARWIN_USER_TEMP_DIR:-}"
  if [ -z "$raw" ]; then
    raw="$(getconf DARWIN_USER_TEMP_DIR 2>/dev/null || true)"
  fi
  if ! is_safe_path "$raw"; then
    return 0
  fi
  local norm
  norm="$(strip_trailing_slashes "$raw")"
  if [ -d "$norm" ] && [ ! -L "$norm" ]; then
    printf '%s' "$norm"
  fi
}

safe_rm_file() {
  local p="$1"
  preflight_expect_file "$p"
  if [ ! -e "$p" ]; then
    return 0
  fi
  if [ "$DRY_RUN" -eq 1 ]; then
    printf '[dry-run] rm -f -- %s\n' "$p"
  else
    rm -f -- "$p"
    printf 'Removed: %s\n' "$p"
  fi
}

safe_rm_dir() {
  local d="$1"
  preflight_expect_dir "$d"
  if [ ! -e "$d" ]; then
    return 0
  fi
  if [ "$DRY_RUN" -eq 1 ]; then
    printf '[dry-run] rm -rf -- %s\n' "$d"
  else
    rm -rf -- "$d"
    printf 'Removed directory: %s\n' "$d"
  fi
}

safe_rmdir_if_empty() {
  local d="$1"
  preflight_expect_dir "$d"
  if [ ! -d "$d" ]; then
    return 0
  fi
  if [ "$DRY_RUN" -eq 1 ]; then
    printf '[dry-run] rmdir -- %s (if empty)\n' "$d"
  else
    if rmdir -- "$d" 2>/dev/null; then
      printf 'Removed empty directory: %s\n' "$d"
    fi
  fi
}

preflight_validate() {
  local label
  local dir
  local bin_name
  local prefix

  refuse_if_symlink "${HOME_DIR}/Library"
  refuse_if_symlink "$LAUNCH_AGENTS_DIR"
  for label in $LAUNCH_AGENT_LABELS; do
    preflight_expect_file "${LAUNCH_AGENTS_DIR}/${label}.plist"
  done

  refuse_if_symlink "${HOME_DIR}/.gemini"
  refuse_if_symlink "${HOME_DIR}/.gemini/config"
  refuse_if_symlink "${HOME_DIR}/.gemini/config/plugins"
  preflight_expect_dir "${HOME_DIR}/.gemini/config/plugins/owo-harness"

  preflight_expect_dir "$OWO_HOME_DIR"
  preflight_expect_dir "${OWO_HOME_DIR}/harness"
  preflight_expect_dir "${OWO_HOME_DIR}/cache"

  refuse_if_symlink "${HOME_DIR}/Library/Application Support"
  refuse_if_symlink "$APP_SUPPORT_OWO"
  preflight_expect_dir "${APP_SUPPORT_OWO}/harness"
  preflight_expect_file "${APP_SUPPORT_OWO}/harness/control.sock"
  refuse_if_symlink "${HOME_DIR}/Library/Caches"
  preflight_expect_dir "$CACHES_HARNESS"

  refuse_if_symlink "${HOME_DIR}/.local"
  refuse_if_symlink "${HOME_DIR}/.cargo"
  for dir in "${HOME_DIR}/.local/bin" "${HOME_DIR}/.cargo/bin"; do
    refuse_if_symlink "$dir"
    for bin_name in $COMPANION_BINS; do
      preflight_expect_file "${dir}/${bin_name}"
    done
  done

  local darwin_tmp
  darwin_tmp="$(resolve_darwin_tmp_dir)"
  if [ -n "$darwin_tmp" ]; then
    local entry
    for prefix in $DARWIN_TMP_PREFIXES; do
      for entry in "${darwin_tmp}/${prefix}"*; do
        if [ ! -e "$entry" ] && [ ! -L "$entry" ]; then
          continue
        fi
        refuse_if_symlink "$entry"
      done
    done
  fi

  if [ "$PURGE_DATA" -eq 1 ]; then
    refuse_if_symlink "${HOME_DIR}/.config"
    refuse_if_symlink "$CONFIG_OWO"
    preflight_expect_file "${CONFIG_OWO}/harness.toml"
  fi
}

confirm_or_abort() {
  if [ "$DRY_RUN" -eq 1 ] || [ "$ASSUME_YES" -eq 1 ]; then
    return 0
  fi
  if [ ! -t 0 ]; then
    printf 'ERROR: non-interactive shell requires --yes (or --dry-run)\n' >&2
    exit 1
  fi
  if [ "$PURGE_DATA" -eq 1 ]; then
    printf 'Tier-2 uninstall (--purge-data) will crypto-shred Keychain keys and delete OwO Harness config, state, and %s.\n' "$OWO_HOME_DIR"
  else
    printf 'Tier-1 uninstall will stop companions and remove staged harness/plugin, standalone binaries, LaunchAgents, and runtime caches (keeping config & user data).\n'
  fi
  printf 'Proceed? [y/N] '
  local reply=""
  if ! IFS= read -r reply; then
    printf 'Aborted.\n' >&2
    exit 1
  fi
  case "$reply" in
    y|Y|yes|YES)
      return 0
      ;;
    *)
      printf 'Aborted.\n' >&2
      exit 1
      ;;
  esac
}

crypto_shred_keychain() {
  if [ "$DRY_RUN" -eq 0 ] && ! command -v security >/dev/null 2>&1; then
    printf 'ERROR: macOS security CLI not found; refusing Tier-2 purge without Keychain crypto-shred\n' >&2
    exit 1
  fi

  local svc
  for svc in "dev.constdecimalserrno.owo-harness" "owo-harness"; do
    if [ "$DRY_RUN" -eq 1 ]; then
      printf '[dry-run] security delete-generic-password -s %s\n' "$svc"
      continue
    fi
    local attempts=0
    local drained=0
    while [ "$attempts" -lt 64 ]; do
      local rc=0
      local sec_err=""
      sec_err="$(security delete-generic-password -s "$svc" 2>&1 >/dev/null)" || rc=$?
      if [ "$rc" -eq 0 ]; then
        printf 'Deleted Keychain item for service: %s\n' "$svc"
        attempts=$((attempts + 1))
      elif [ "$rc" -eq 44 ]; then
        drained=1
        break
      else
        printf 'ERROR: Keychain crypto-shred failed for service %s (security exit %s): %s\n' "$svc" "$rc" "$sec_err" >&2
        exit 1
      fi
    done
    if [ "$drained" -eq 0 ]; then
      printf 'ERROR: Keychain crypto-shred hit iteration cap for service %s; aborting before deleting disk data\n' "$svc" >&2
      exit 1
    fi
  done
}

stop_services_and_launch_agents() {
  local uid_num
  uid_num="$(id -u)"
  local label
  for label in $LAUNCH_AGENT_LABELS; do
    local plist_path="${LAUNCH_AGENTS_DIR}/${label}.plist"
    if [ "$DRY_RUN" -eq 1 ]; then
      printf '[dry-run] launchctl bootout gui/%s/%s\n' "$uid_num" "$label"
    else
      if command -v launchctl >/dev/null 2>&1; then
        launchctl bootout "gui/${uid_num}/${label}" >/dev/null 2>&1 || true
      fi
    fi
    safe_rm_file "$plist_path"
  done

  local proc_name
  for proc_name in control-panel owo-monitor owo-harness-mcp; do
    if [ "$DRY_RUN" -eq 1 ]; then
      printf '[dry-run] pkill -u %s -x %s\n' "$uid_num" "$proc_name"
    else
      if command -v pkill >/dev/null 2>&1; then
        pkill -u "$uid_num" -x "$proc_name" >/dev/null 2>&1 || true
      fi
    fi
  done
}

remove_staged_and_binaries() {
  safe_rm_dir "${HOME_DIR}/.gemini/config/plugins/owo-harness"
  safe_rm_dir "${OWO_HOME_DIR}/harness"

  local dir
  local bin_name
  for dir in "${HOME_DIR}/.local/bin" "${HOME_DIR}/.cargo/bin"; do
    for bin_name in $COMPANION_BINS; do
      safe_rm_file "${dir}/${bin_name}"
    done
  done

  for bin_name in $COMPANION_BINS; do
    if [ -e "/opt/homebrew/bin/${bin_name}" ] || [ -L "/opt/homebrew/bin/${bin_name}" ]; then
      printf 'Note: Homebrew-managed binaries detected under /opt/homebrew/bin; run `brew uninstall owo-harness` (and companion formulas if installed).\n'
      break
    fi
  done
}

remove_runtime_sockets_and_caches() {
  safe_rm_file "${APP_SUPPORT_OWO}/harness/control.sock"
  safe_rm_dir "$CACHES_HARNESS"
  safe_rm_dir "${OWO_HOME_DIR}/cache"

  local darwin_tmp
  darwin_tmp="$(resolve_darwin_tmp_dir)"
  if [ -n "$darwin_tmp" ]; then
    # Scope strictly to owo-harness entries so sibling products (e.g. owo-ssh) are untouched.
    local prefix
    local entry
    for prefix in $DARWIN_TMP_PREFIXES; do
      for entry in "${darwin_tmp}/${prefix}"*; do
        if [ ! -e "$entry" ] && [ ! -L "$entry" ]; then
          continue
        fi
        if [ -d "$entry" ] && [ ! -L "$entry" ]; then
          safe_rm_dir "$entry"
        else
          safe_rm_file "$entry"
        fi
      done
    done
  fi
}

purge_harness_data_and_config() {
  safe_rm_dir "${APP_SUPPORT_OWO}/harness"
  safe_rm_file "${CONFIG_OWO}/harness.toml"
  safe_rm_dir "$OWO_HOME_DIR"

  safe_rmdir_if_empty "$CONFIG_OWO"
  safe_rmdir_if_empty "$APP_SUPPORT_OWO"
}

reset_tcc() {
  if [ "$DRY_RUN" -eq 1 ]; then
    printf '[dry-run] tccutil reset All %s\n' "$TCC_BUNDLE_ID"
  else
    if command -v tccutil >/dev/null 2>&1; then
      tccutil reset All "$TCC_BUNDLE_ID" >/dev/null 2>&1 || true
    fi
  fi
}

preflight_validate
confirm_or_abort

if [ "$PURGE_DATA" -eq 1 ]; then
  # Tier-2 crypto-shred order: delete Keychain keys FIRST before touching any data on disk.
  crypto_shred_keychain
fi

stop_services_and_launch_agents
remove_staged_and_binaries
remove_runtime_sockets_and_caches

if [ "$PURGE_DATA" -eq 1 ]; then
  purge_harness_data_and_config
  reset_tcc
fi

if [ "$DRY_RUN" -eq 1 ]; then
  printf 'Dry run complete. No files or system state were modified.\n'
else
  printf 'OwO Harness uninstall complete.\n'
fi
