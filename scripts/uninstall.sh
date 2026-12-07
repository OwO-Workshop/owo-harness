#!/usr/bin/env bash
set -euo pipefail

# Clean removal contract for OwO Harness (Tier-1 default, Tier-2 --purge-data).

DRY_RUN=0
PURGE_DATA=0
ASSUME_YES=0

TCC_BUNDLE_ID="dev.constdecimalserrno.owo-harness"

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

HOME_DIR="$(strip_trailing_slashes "$HOME")"
if [ "$HOME_DIR" = "/" ]; then
  printf 'ERROR: refusing to operate with HOME=/\n' >&2
  exit 1
fi
case "/${HOME_DIR}/" in
  */../*)
    printf 'ERROR: refusing HOME with .. traversal: %s\n' "$HOME_DIR" >&2
    exit 1
    ;;
esac
case "$HOME_DIR" in
  *$'\n'*|*$'\r'*)
    printf 'ERROR: refusing HOME containing control characters\n' >&2
    exit 1
    ;;
esac

validate_safe_path() {
  local p="$1"
  if [ -z "$p" ]; then
    printf 'ERROR: refusing empty path\n' >&2
    exit 1
  fi
  case "$p" in
    /*) ;;
    *)
      printf 'ERROR: refusing non-absolute path: %s\n' "$p" >&2
      exit 1
      ;;
  esac
  local norm
  norm="$(strip_trailing_slashes "$p")"
  if [ "$norm" = "/" ] || [ "$norm" = "$HOME_DIR" ]; then
    printf 'ERROR: refusing protected root path: %s\n' "$p" >&2
    exit 1
  fi
  case "$norm" in
    /tmp|/tmp/*|/private/tmp|/private/tmp/*)
      printf 'ERROR: refusing /tmp path: %s\n' "$p" >&2
      exit 1
      ;;
  esac
  case "/${norm}/" in
    */../*)
      printf 'ERROR: refusing path with .. traversal: %s\n' "$p" >&2
      exit 1
      ;;
  esac
  case "$norm" in
    *$'\n'*|*$'\r'*)
      printf 'ERROR: refusing path containing control characters\n' >&2
      exit 1
      ;;
  esac
}

refuse_if_symlink() {
  local p="$1"
  if [ -L "$p" ]; then
    printf 'ERROR: refusing symlink target: %s\n' "$p" >&2
    exit 1
  fi
}

resolve_owo_home_dir() {
  if [ -n "${OWO_HOME:-}" ]; then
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

resolve_darwin_tmp_dir() {
  local raw="${DARWIN_USER_TEMP_DIR:-}"
  if [ -z "$raw" ]; then
    raw="$(getconf DARWIN_USER_TEMP_DIR 2>/dev/null || true)"
  fi
  if [ -z "$raw" ]; then
    return 0
  fi
  case "$raw" in
    /*) ;;
    *) return 0 ;;
  esac
  local norm
  norm="$(strip_trailing_slashes "$raw")"
  if [ "$norm" = "/" ] || [ "$norm" = "$HOME_DIR" ]; then
    return 0
  fi
  case "$norm" in
    /tmp|/tmp/*|/private/tmp|/private/tmp/*|*$'\n'*|*$'\r'*)
      return 0
      ;;
  esac
  case "/${norm}/" in
    */../*)
      return 0
      ;;
  esac
  if [ -d "$norm" ] && [ ! -L "$norm" ]; then
    printf '%s' "$norm"
  fi
}

safe_rm_file() {
  local p="$1"
  validate_safe_path "$p"
  refuse_if_symlink "$p"
  if [ ! -e "$p" ]; then
    return 0
  fi
  if [ -d "$p" ]; then
    printf 'ERROR: expected file/socket but found directory: %s\n' "$p" >&2
    exit 1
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
  validate_safe_path "$d"
  refuse_if_symlink "$d"
  if [ ! -e "$d" ]; then
    return 0
  fi
  if [ ! -d "$d" ]; then
    printf 'ERROR: expected directory but found non-directory: %s\n' "$d" >&2
    exit 1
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
  validate_safe_path "$d"
  refuse_if_symlink "$d"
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
  local launch_agents_dir="${HOME_DIR}/Library/LaunchAgents"
  local app_support_owo="${HOME_DIR}/Library/Application Support/owo"
  local config_owo="${HOME_DIR}/.config/owo"
  local logs_owo="${HOME_DIR}/Library/Logs/owo"
  local caches_harness="${HOME_DIR}/Library/Caches/owo-harness"
  local label
  local dir
  local bin_name

  refuse_if_symlink "$launch_agents_dir"
  for label in \
    "dev.constdecimalserrno.owo-harness" \
    "dev.constdecimalserrno.owo-control-panel" \
    "dev.constdecimalserrno.owo-monitor"; do
    refuse_if_symlink "${launch_agents_dir}/${label}.plist"
  done

  refuse_if_symlink "${HOME_DIR}/.gemini"
  refuse_if_symlink "${HOME_DIR}/.gemini/config"
  refuse_if_symlink "${HOME_DIR}/.gemini/config/plugins"
  refuse_if_symlink "${HOME_DIR}/.gemini/config/plugins/owo-harness"

  refuse_if_symlink "$OWO_HOME_DIR"
  refuse_if_symlink "${OWO_HOME_DIR}/harness"
  refuse_if_symlink "${OWO_HOME_DIR}/cache"

  refuse_if_symlink "$app_support_owo"
  refuse_if_symlink "${app_support_owo}/harness"
  refuse_if_symlink "${app_support_owo}/harness/control.sock"
  refuse_if_symlink "$logs_owo"
  refuse_if_symlink "$caches_harness"

  for dir in "${HOME_DIR}/.local/bin" "${HOME_DIR}/.cargo/bin"; do
    refuse_if_symlink "$dir"
    for bin_name in owo-monitor owo-statusline control-panel owo-harness-init owo-sync; do
      refuse_if_symlink "${dir}/${bin_name}"
    done
  done

  local darwin_tmp
  darwin_tmp="$(resolve_darwin_tmp_dir)"
  if [ -n "$darwin_tmp" ]; then
    local entry
    for entry in \
      "${darwin_tmp}"/owo-harness* \
      "${darwin_tmp}"/owo-monitor* \
      "${darwin_tmp}"/owo-statusline* \
      "${darwin_tmp}"/control-panel*; do
      if [ ! -e "$entry" ] && [ ! -L "$entry" ]; then
        continue
      fi
      refuse_if_symlink "$entry"
    done
  fi

  if [ "$PURGE_DATA" -eq 1 ]; then
    refuse_if_symlink "$config_owo"
    refuse_if_symlink "${config_owo}/harness.toml"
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
      security delete-generic-password -s "$svc" >/dev/null 2>&1 || rc=$?
      if [ "$rc" -eq 0 ]; then
        printf 'Deleted Keychain item for service: %s\n' "$svc"
        attempts=$((attempts + 1))
      elif [ "$rc" -eq 44 ]; then
        drained=1
        break
      else
        printf 'ERROR: Keychain crypto-shred failed for service %s (security exit %s); aborting before deleting disk data\n' "$svc" "$rc" >&2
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
  for label in \
    "dev.constdecimalserrno.owo-harness" \
    "dev.constdecimalserrno.owo-control-panel" \
    "dev.constdecimalserrno.owo-monitor"; do
    local plist_path="${HOME_DIR}/Library/LaunchAgents/${label}.plist"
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
  for proc_name in control-panel owo-monitor; do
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
    for bin_name in owo-monitor owo-statusline control-panel owo-harness-init owo-sync; do
      safe_rm_file "${dir}/${bin_name}"
    done
  done

  for bin_name in owo-harness-init owo-monitor owo-statusline control-panel; do
    if [ -e "/opt/homebrew/bin/${bin_name}" ] || [ -L "/opt/homebrew/bin/${bin_name}" ]; then
      printf 'Note: Homebrew-managed binaries detected under /opt/homebrew/bin; run `brew uninstall owo-harness` (and companion formulas if installed).\n'
      break
    fi
  done
}

remove_runtime_sockets_and_caches() {
  local app_support_owo="${HOME_DIR}/Library/Application Support/owo"

  safe_rm_file "${app_support_owo}/harness/control.sock"
  safe_rm_dir "${HOME_DIR}/Library/Caches/owo-harness"
  safe_rm_dir "${OWO_HOME_DIR}/cache"

  local darwin_tmp
  darwin_tmp="$(resolve_darwin_tmp_dir)"
  if [ -n "$darwin_tmp" ]; then
    # Scope strictly to owo-harness entries so sibling products (e.g. owo-ssh) are untouched.
    local entry
    for entry in \
      "${darwin_tmp}"/owo-harness* \
      "${darwin_tmp}"/owo-monitor* \
      "${darwin_tmp}"/owo-statusline* \
      "${darwin_tmp}"/control-panel*; do
      if [ ! -e "$entry" ] && [ ! -L "$entry" ]; then
        continue
      fi
      if [ -d "$entry" ] && [ ! -L "$entry" ]; then
        safe_rm_dir "$entry"
      else
        safe_rm_file "$entry"
      fi
    done
  fi
}

purge_harness_data_and_config() {
  local app_support_owo="${HOME_DIR}/Library/Application Support/owo"
  local config_owo="${HOME_DIR}/.config/owo"
  local logs_owo="${HOME_DIR}/Library/Logs/owo"

  safe_rm_dir "${app_support_owo}/harness"
  safe_rm_file "${config_owo}/harness.toml"
  safe_rm_dir "$OWO_HOME_DIR"

  safe_rmdir_if_empty "$config_owo"
  safe_rmdir_if_empty "$logs_owo"
  safe_rmdir_if_empty "$app_support_owo"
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

confirm_or_abort
preflight_validate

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
