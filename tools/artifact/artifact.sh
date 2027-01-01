#!/bin/bash
set -euo pipefail
# Opens an artifact - a URL or an HTML file - on the computer the human is sitting at
# On a remote session it launches nothing, and prints the block with the shortest thing that opens it from the laptop
# Usage is in usage() below, and the README beside this script

_owo_script="${BASH_SOURCE[0]}"
while [ -L "$_owo_script" ]; do
    _owo_dir="$(CDPATH='' cd -P -- "$(dirname -- "$_owo_script")" && pwd)"
    _owo_script="$(readlink "$_owo_script")"
    case "$_owo_script" in /*) ;; *) _owo_script="$_owo_dir/$_owo_script" ;; esac
done
_owo_lib_dir="$(CDPATH='' cd -P -- "$(dirname -- "$_owo_script")/.." && pwd)/lib"
_artifact_lib="$(CDPATH='' cd -P -- "$(dirname -- "$_owo_script")" && pwd)/artifact_lib.py"
_owo_env_home="${OWO_HOME:-}"
_owo_env_opener="${OWO_ARTIFACT_OPENER:-}"
_owo_env_history_dir="${OWO_ARTIFACT_HISTORY_DIR:-}"
_owo_env_dedup="${OWO_ARTIFACT_DEDUP_WINDOW_SECS:-}"
_owo_env_strict_csp="${OWO_ARTIFACT_STRICT_CSP:-}"
source "$_owo_lib_dir/owo-home.sh"
unset _owo_script _owo_dir _owo_lib_dir

_artifact_file_mode() {
    stat -c '%a' -- "$1" 2>/dev/null || stat -f '%Mp%Lp' -- "$1" 2>/dev/null || true
}

_artifact_file_size() {
    stat -c '%s' -- "$1" 2>/dev/null || stat -f '%z' -- "$1" 2>/dev/null || true
}

# True when path is non-empty, <= 512 bytes, has no control chars and no '..' segment.
_artifact_path_is_valid() {
    local candidate="${1:-}"
    [ -n "$candidate" ] || return 1
    [ "${#candidate}" -le 512 ] || return 1
    case "$candidate" in
        *[[:cntrl:]]*) return 1 ;;
    esac
    case "/$candidate/" in
        *"/../"*) return 1 ;;
    esac
    return 0
}

# Expands ${OWO_HOME}, word-bounded $OWO_HOME, leading ~ / ~/, and relative paths against HOME, stripping trailing slashes.
_artifact_expand_path() {
    local raw="$1"
    local expanded="$raw"
    if [ -n "${OWO_HOME:-}" ]; then
        expanded="${expanded//\$\{OWO_HOME\}/$OWO_HOME}"
        if [ "$expanded" = '$OWO_HOME' ]; then
            expanded="$OWO_HOME"
        else
            expanded="${expanded//\$OWO_HOME\//$OWO_HOME/}"
        fi
    fi
    if [ -n "${HOME:-}" ]; then
        local home_prefix="${HOME%/}"
        case "$expanded" in
            '~') expanded="${home_prefix:-/}" ;;
            '~'/*) expanded="${home_prefix}/${expanded#'~'/}" ;;
            /*) ;;
            *) expanded="${home_prefix}/${expanded}" ;;
        esac
    fi
    while [ "${#expanded}" -gt 1 ] && [ "${expanded%"/"}" != "$expanded" ]; do
        expanded="${expanded%/}"
    done
    printf '%s' "$expanded"
}

_artifact_is_valid_opener() {
    case "${1:-}" in
        default | owo-mux | browser) return 0 ;;
        *) return 1 ;;
    esac
}

_artifact_is_valid_dedup() {
    local val="${1:-}"
    case "$val" in
        '' | *[!0-9]*) return 1 ;;
    esac
    val="${val#"${val%%[!0]*}"}"
    [ -n "$val" ] || val=0
    [ "${#val}" -le 3 ] || return 1
    [ "$((10#$val))" -ge 0 ] && [ "$((10#$val))" -le 300 ]
}

_artifact_is_valid_bool() {
    case "${1:-}" in
        true | false) return 0 ;;
        *) return 1 ;;
    esac
}

# Resolves the OwO config directory (OWO_CONFIG_DIR override or ~/.config/owo).
_artifact_resolve_config_dir() {
    if [ -n "${OWO_CONFIG_DIR:-}" ]; then
        printf '%s' "${OWO_CONFIG_DIR%/}"
        return 0
    fi
    [ -n "${HOME:-}" ] || return 1
    printf '%s' "${HOME%/}/.config/owo"
}

# True when <config_dir>/harness.toml is a regular, caller-owned, non-symlink 0600 file <= 64 KiB
# inside a caller-owned, non-symlink directory with neither group- nor world-writable (policies/security.md §2–§3).
_artifact_harness_toml_is_safe() {
    local cfg_dir
    cfg_dir="$(_artifact_resolve_config_dir)" || return 1
    local cfg_file="$cfg_dir/harness.toml"
    [ ! -L "$cfg_dir" ] && [ -d "$cfg_dir" ] && [ -O "$cfg_dir" ] || return 1
    [ ! -L "$cfg_file" ] && [ -f "$cfg_file" ] && [ -O "$cfg_file" ] || return 1
    local dir_mode file_mode file_size
    dir_mode="$(_artifact_file_mode "$cfg_dir")"
    file_mode="$(_artifact_file_mode "$cfg_file")"
    file_size="$(_artifact_file_size "$cfg_file")"
    case "$dir_mode" in '' | *[!0-7]*) return 1 ;; esac
    case "$file_mode" in '' | *[!0-7]*) return 1 ;; esac
    case "$file_size" in '' | *[!0-9]*) return 1 ;; esac
    [ $(( (8#$dir_mode) & 8#22 )) -eq 0 ] || return 1
    [ $(( (8#$file_mode) & 8#77 )) -eq 0 ] || return 1
    [ "$file_size" -le 65536 ] || return 1
    return 0
}

# Locates a Python 3.11+ interpreter with stdlib tomllib even under minimal PATH (/usr/bin:/bin on macOS).
_artifact_find_tomllib_python() {
    local candidate
    for candidate in \
        python3 python3.14 python3.13 python3.12 python3.11 \
        /opt/homebrew/bin/python3 /opt/homebrew/bin/python3.14 /opt/homebrew/bin/python3.13 /opt/homebrew/bin/python3.12 /opt/homebrew/bin/python3.11 \
        /usr/local/bin/python3 /usr/local/bin/python3.14 /usr/local/bin/python3.13 /usr/local/bin/python3.12 /usr/local/bin/python3.11; do
        if command -v "$candidate" >/dev/null 2>&1 && "$candidate" -c 'import tomllib' 2>/dev/null; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done
    return 1
}

# Parses [workspace].owo_home and [artifact] keys from <config_dir>/harness.toml when schema_version = 1.
# Uses Python stdlib tomllib via artifact_lib.py; emits allowlisted KEY=VALUE lines and never evaluates shell code.
# artifact_lib.py enforces O_NOFOLLOW + post-open fstat (dev, ino, uid, 0600 mode, <= 64 KiB) parity with harness-core::fs_guard.
_artifact_read_harness_toml() {
    local cfg_file="$1" py_bin
    py_bin="$(_artifact_find_tomllib_python)" || return 0
    "$py_bin" "$_artifact_lib" parse-harness-toml "$cfg_file"
}

# Parses allowlisted workspace/artifact keys from v2 `owo config get` JSON output.
_artifact_parse_config_json() {
    python3 "$_artifact_lib" parse-config-json "$1"
}

# Loads declarative config with precedence: explicit runtime env > owo config get > harness.toml > defaults.
_artifact_load_config() {
    local toml_owo_home="" toml_opener="" toml_history_dir="" toml_dedup="" toml_strict_csp=""
    local exp_owo_home="" exp_opener="" exp_history_dir="" exp_dedup="" exp_strict_csp=""
    local owo_cli="" cfg_json=""
    local k v

    local cfg_dir=""
    if _artifact_harness_toml_is_safe && cfg_dir="$(_artifact_resolve_config_dir)"; then
        while IFS='=' read -r k v; do
            v="${v%$'\r'}"
            case "$k" in
                OWO_HOME) toml_owo_home="$v" ;;
                OPENER) toml_opener="$v" ;;
                HISTORY_DIR) toml_history_dir="$v" ;;
                DEDUP) toml_dedup="$v" ;;
                STRICT_CSP) toml_strict_csp="$v" ;;
            esac
        done <<EOF
$(_artifact_read_harness_toml "${cfg_dir}/harness.toml" 2>/dev/null || true)
EOF
    fi

    owo_cli="$(owo_bin 2>/dev/null || true)"
    if [ -n "$owo_cli" ]; then
        cfg_json="$("$owo_cli" config get < /dev/null 2>/dev/null || true)"
        if [ -n "$cfg_json" ]; then
            while IFS='=' read -r k v; do
                v="${v%$'\r'}"
                case "$k" in
                    OWO_HOME) exp_owo_home="$v" ;;
                    OWO_ARTIFACT_OPENER) exp_opener="$v" ;;
                    OWO_ARTIFACT_HISTORY_DIR) exp_history_dir="$v" ;;
                    OWO_ARTIFACT_DEDUP_WINDOW_SECS) exp_dedup="$v" ;;
                    OWO_ARTIFACT_STRICT_CSP) exp_strict_csp="$v" ;;
                esac
            done <<EOF
$(_artifact_parse_config_json "$cfg_json" 2>/dev/null || true)
EOF
        fi
    fi

    # Resolve OWO_HOME: explicit env > owo config get > harness.toml > owo-home.sh default.
    if [ -z "$_owo_env_home" ]; then
        if _artifact_path_is_valid "$exp_owo_home"; then
            OWO_HOME="$(_artifact_expand_path "$exp_owo_home")"
            export OWO_HOME
        elif _artifact_path_is_valid "$toml_owo_home"; then
            OWO_HOME="$(_artifact_expand_path "$toml_owo_home")"
            export OWO_HOME
        fi
    fi

    # Resolve [artifact].opener (default|owo-mux|browser). Explicit ARTIFACT_OPENER env overrides in open_target.
    ARTIFACT_CONFIG_OPENER="default"
    if _artifact_is_valid_opener "$_owo_env_opener"; then
        ARTIFACT_CONFIG_OPENER="$_owo_env_opener"
    elif _artifact_is_valid_opener "$exp_opener"; then
        ARTIFACT_CONFIG_OPENER="$exp_opener"
    elif _artifact_is_valid_opener "$toml_opener"; then
        ARTIFACT_CONFIG_OPENER="$toml_opener"
    fi

    # Resolve [artifact].history_dir -> ARTIFACT_FOLDER.
    ARTIFACT_FOLDER="$OWO_HOME/artifacts"
    if _artifact_path_is_valid "$_owo_env_history_dir"; then
        ARTIFACT_FOLDER="$(_artifact_expand_path "$_owo_env_history_dir")"
    elif _artifact_path_is_valid "$exp_history_dir"; then
        ARTIFACT_FOLDER="$(_artifact_expand_path "$exp_history_dir")"
    elif _artifact_path_is_valid "$toml_history_dir"; then
        ARTIFACT_FOLDER="$(_artifact_expand_path "$toml_history_dir")"
    fi
    ARTIFACT_FOLDER="$(_owo_strip_trailing_slashes "$ARTIFACT_FOLDER")"

    # Resolve [artifact].dedup_window_secs (0..=300) -> QUIET_SECONDS.
    QUIET_SECONDS=30
    if _artifact_is_valid_dedup "$_owo_env_dedup"; then
        QUIET_SECONDS="$((10#$_owo_env_dedup))"
    elif _artifact_is_valid_dedup "$exp_dedup"; then
        QUIET_SECONDS="$((10#$exp_dedup))"
    elif _artifact_is_valid_dedup "$toml_dedup"; then
        QUIET_SECONDS="$((10#$toml_dedup))"
    fi

    # Resolve [artifact].strict_csp (true|false).
    ARTIFACT_STRICT_CSP="true"
    if _artifact_is_valid_bool "$_owo_env_strict_csp"; then
        ARTIFACT_STRICT_CSP="$_owo_env_strict_csp"
    elif _artifact_is_valid_bool "$exp_strict_csp"; then
        ARTIFACT_STRICT_CSP="$exp_strict_csp"
    elif _artifact_is_valid_bool "$toml_strict_csp"; then
        ARTIFACT_STRICT_CSP="$toml_strict_csp"
    fi
}

_artifact_load_config
unset _owo_env_home _owo_env_opener _owo_env_history_dir _owo_env_dedup _owo_env_strict_csp

# One line per open or pull: ISO date, title, target - the list of what exists, newest last
ARTIFACT_LOG="$ARTIFACT_FOLDER/log.tsv"
# Always the artifact folder opened last, so a laptop can pull the full bundle with one short command
LATEST_DIR_POINTER="$ARTIFACT_FOLDER/latest"
# Always the HTML entry file opened last, kept alongside latest for legacy single-file pulls
LATEST_POINTER="$ARTIFACT_FOLDER/latest.html"
# The last target opened here and when: a hook and the agent both open each new artifact, and the second open stays quiet
OPENED_STAMP="$ARTIFACT_FOLDER/.last-opened"
# How many artifacts list prints
LIST_LENGTH=10
# Whether a terminal reads our output - tested once here, since inside a $( ) stdout is always a pipe
if [ -t 1 ]; then STDOUT_IS_TERMINAL=yes; else STDOUT_IS_TERMINAL=no; fi

_ARTIFACT_PULL_STAGE=""
_ARTIFACT_SWAP_STAGE=""
_artifact_cleanup() {
    if [ -n "${_ARTIFACT_SWAP_STAGE:-}" ]; then
        chmod -R u+w -- "$_ARTIFACT_SWAP_STAGE" 2>/dev/null || true
        rm -rf -- "$_ARTIFACT_SWAP_STAGE" 2>/dev/null || true
    fi
    if [ -n "${_ARTIFACT_PULL_STAGE:-}" ]; then
        chmod -R u+w -- "$_ARTIFACT_PULL_STAGE" 2>/dev/null || true
        rm -rf -- "$_ARTIFACT_PULL_STAGE" 2>/dev/null || true
    fi
}
trap _artifact_cleanup EXIT

usage() {
    cat >&2 <<'USAGE'
usage: artifact.sh open "<title>" <url-or-html-or-dir> store, log and open a new or updated artifact
       artifact.sh [latest]                            reopen the newest
       artifact.sh list                                number the last few, newest first
       artifact.sh <number>                            reopen that one
       artifact.sh pull <host>                         fetch <host>'s latest artifact and open it here
USAGE
}

# Prints the message and stops - every failure says what failed and what to do
fail() {
    echo "artifact: $1" >&2
    exit 1
}

is_url() {
    case "$1" in
        http://* | https://*) return 0 ;;
        *) return 1 ;;
    esac
}

# Lowercase letters, digits and -, at most 40 - "Audit Report: Q4!" becomes audit-report-q4
# latest is taken by the pointer, and a title with nothing usable in it still needs a name
safe_name() {
    local name
    name="$(printf '%s' "$1" | tr 'A-Z' 'a-z' | tr -cs 'a-z0-9' '-' | cut -c1-40 | sed 's/^-*//; s/-*$//')"
    case "$name" in
        '') name="artifact" ;;
        latest) name="latest-artifact" ;;
    esac
    printf '%s' "$name"
}

# Swaps $HOME for ~, so the line in the block stays short
short_path() {
    if [ -n "${HOME:-}" ]; then
        local home_prefix="${HOME%/}"
        if [ -n "$home_prefix" ]; then
            case "$1" in
                "$home_prefix"/*) printf '%s/%s' '~' "${1#"$home_prefix"/}"; return 0 ;;
            esac
        fi
    fi
    printf '%s' "$1"
}

# A remote session has no screen of its own to open things on - over SSH, or a Linux box with no display at all
# The second catches what sets no SSH variable: a session manager shell, a container, a console with no desktop
is_remote_session() {
    if [ -n "${SSH_CONNECTION:-}${SSH_CLIENT:-}${SSH_TTY:-}" ]; then
        return 0
    fi
    if [ "$(uname -s)" = "Darwin" ]; then
        return 1
    fi
    [ -z "${DISPLAY:-}${WAYLAND_DISPLAY:-}" ]
}

default_opener() {
    if [ "$(uname -s)" = "Darwin" ]; then
        printf 'open'
    else
        printf 'xdg-open'
    fi
}

# The name this host goes by in the laptop's ssh config - ARTIFACT_SSH_HOST when the short hostname isn't it
ssh_host_name() {
    if [ -n "${ARTIFACT_SSH_HOST:-}" ]; then
        printf '%s' "$ARTIFACT_SSH_HOST"
    else
        uname -n | cut -d. -f1
    fi
}

print_block() {
    printf '📄 Artifact - %s\n   %s\n' "$1" "$2"
}

# The URL as an OSC 8 hyperlink when a terminal reads this, so it's clickable even when it wraps
# An agent reads our output, not a terminal, and gets the plain URL to put in its reply
url_line() {
    if [ "$STDOUT_IS_TERMINAL" = yes ]; then
        printf '\033]8;;%s\033\\%s\033]8;;\033\\' "$1" "$1"
    else
        printf '%s' "$1"
    fi
}

# Writes the quiet-repeat timestamp atomically inside ARTIFACT_FOLDER.
write_opened_stamp() {
    local stamp_time="$1"
    local stamp_target="$2"
    local stamp_dir="$ARTIFACT_FOLDER"
    case "$stamp_dir" in
        -*) stamp_dir="./$stamp_dir" ;;
    esac
    local tmp_stamp
    tmp_stamp="$(mktemp "$stamp_dir/.last-opened.XXXXXX" 2>/dev/null)" || return 0
    if printf '%s %s\n' "$stamp_time" "$stamp_target" > "$tmp_stamp" 2>/dev/null; then
        mv -f -- "$tmp_stamp" "$OPENED_STAMP" 2>/dev/null || rm -f -- "$tmp_stamp" 2>/dev/null || true
    else
        rm -f -- "$tmp_stamp" 2>/dev/null || true
    fi
}

# Control owns local HTML in any terminal, including legacy opener=owo-mux.
# Returns 0 when confirmed, 2 when owod/ptyd is offline (safe to fall back to OS browser),
# and 1 on uncertain timeout, invalid reply, or security/peer-auth error (fail closed).
open_in_control() {
    local owo_cli="$1"
    local target_file="$2"
    python3 "$_artifact_lib" open-in-control "$owo_cli" "$target_file"
}

open_in_browser() {
    local title="$1"
    local target="$2"
    local block_line="$3"
    local opener="${ARTIFACT_OPENER:-$(default_opener)}"
    if ! command -v "$opener" > /dev/null 2>&1; then
        print_block "$title" "$block_line"
        fail "no $opener on this machine - install it, or open the line above by hand"
    fi
    if ! "$opener" "$target" < /dev/null > /dev/null 2>&1; then
        print_block "$title" "$block_line"
        fail "$opener could not open $target - open the line above by hand"
    fi
}

# Updates latest -> <slug> and latest.html -> <slug>/index.html for subfolder artifacts,
# or latest.html -> <basename> when reopening a legacy flat HTML entry.
_artifact_update_latest_pointers() {
    local target="$1"
    local folder_prefix="${ARTIFACT_FOLDER%/}"
    local rel="" slug=""
    if [ -n "$folder_prefix" ]; then
        case "$target" in
            "$folder_prefix"/*) rel="${target#"$folder_prefix"/}" ;;
        esac
    fi
    case "$rel" in
        */index.html)
            slug="${rel%/index.html}"
            case "$slug" in
                */* | '' | '.' | '..')
                    ln -sfn "$(basename "$target")" "$LATEST_POINTER" ||
                        fail "could not point $LATEST_POINTER at $target - check $ARTIFACT_FOLDER is writable"
                    ;;
                *)
                    if [ -e "$LATEST_DIR_POINTER" ] && [ ! -L "$LATEST_DIR_POINTER" ]; then
                        fail "cannot update $LATEST_DIR_POINTER: non-symlink path exists"
                    fi
                    ln -sfn "$slug" "$LATEST_DIR_POINTER" ||
                        fail "could not point $LATEST_DIR_POINTER at $slug - check $ARTIFACT_FOLDER is writable"
                    ln -sfn "$slug/index.html" "$LATEST_POINTER" ||
                        fail "could not point $LATEST_POINTER at $slug/index.html - check $ARTIFACT_FOLDER is writable"
                    ;;
            esac
            ;;
        *)
            if [ -L "$LATEST_DIR_POINTER" ]; then
                rm -f -- "$LATEST_DIR_POINTER" 2>/dev/null || true
            fi
            ln -sfn "$(basename "$target")" "$LATEST_POINTER" ||
                fail "could not point $LATEST_POINTER at $target - check $ARTIFACT_FOLDER is writable"
            ;;
    esac
}

# Opens the target where the human is, or prints the block that tells them how
open_target() {
    local title="$1"
    local target="$2"

    if ! is_url "$target"; then
        if [ ! -f "$target" ]; then
            fail "no such file: $target - it was moved or cleaned up, open it again from its source"
        fi
        _artifact_update_latest_pointers "$target"
    fi

    if is_remote_session; then
        # A remote editor's terminal sets BROWSER to a helper that opens the URL on the laptop - the one real way back
        if is_url "$target" && [ -n "${VSCODE_IPC_HOOK_CLI:-}" ] && [ -n "${BROWSER:-}" ]; then
            "$BROWSER" "$target" < /dev/null > /dev/null 2>&1 || true
        fi
        if is_url "$target"; then
            print_block "$title" "$(url_line "$target")"
        else
            print_block "$title" "artifact pull $(ssh_host_name)"
        fi
        return 0
    fi

    local block_line="$target"
    if ! is_url "$target"; then
        block_line="$(default_opener) $(short_path "$target")"
    fi

    # On open, the same target opened under QUIET_SECONDS ago only prints the block - a reopen always launches
    local now last_time="" last_target=""
    now="$(date +%s)"
    if [ "${3:-}" = quiet-repeat ] && [ -f "$OPENED_STAMP" ]; then
        read -r last_time last_target < "$OPENED_STAMP" || true
        case "$last_time" in '' | *[!0-9]*) last_time=0 ;; esac
        if [ "$last_target" = "unconfirmed:$target" ] && [ $((now - last_time)) -lt "$QUIET_SECONDS" ] &&
            [ -z "${ARTIFACT_OPENER:-}" ] && [ "$ARTIFACT_CONFIG_OPENER" != browser ]; then
            print_block "$title" "$block_line"
            fail "Previous open unconfirmed. Use artifact latest to explicitly retry."
        fi
        if [ "$last_target" = "$target" ] && [ $((now - last_time)) -lt "$QUIET_SECONDS" ]; then
            print_block "$title" "$block_line"
            return 0
        fi
    fi

    local owo_cli="" ctl_rc=0
    if [ -z "${ARTIFACT_OPENER:-}" ] && [ "$ARTIFACT_CONFIG_OPENER" != browser ] && ! is_url "$target"; then
        owo_cli="$(owo_bin 2>/dev/null || true)"
    fi
    if [ -n "$owo_cli" ]; then
        set +e
        open_in_control "$owo_cli" "$target"
        ctl_rc=$?
        set -e
        if [ "$ctl_rc" -eq 2 ]; then
            open_in_browser "$title" "$target" "$block_line"
        elif [ "$ctl_rc" -ne 0 ]; then
            # Record uncertainty separately so the next hook cannot report success or retry.
            write_opened_stamp "$(date +%s)" "unconfirmed:$target"
            print_block "$title" "$block_line"
            fail "OwO Control could not confirm the open. If no viewer appeared, run the line above."
        fi
    else
        open_in_browser "$title" "$target" "$block_line"
    fi
    write_opened_stamp "$now" "$target"
    print_block "$title" "$block_line"
}

# Rejects local HTML/CSS files that initiate external network resource fetches when strict_csp is true.
# Regular <a href="https://..."> navigation links, data-src attributes, and local relative assets are allowed.
check_strict_csp() {
    local asset_file="$1"
    [ "$ARTIFACT_STRICT_CSP" = "true" ] || return 0
    if grep -iEq \
        '(<[a-z][^>]*[[:space:]]src(set)?[[:space:]]*=[[:space:]]*["'\'']?(https?:)?//|<[a-z][^>]*[[:space:]]srcset[[:space:]]*=[[:space:]]*["'\''][^"'\'']*(https?:)?//|<link[^>]*[[:space:]]href[[:space:]]*=[[:space:]]*["'\'']?(https?:)?//|@import[[:space:]]+(url\([[:space:]]*)?["'\'']?(https?:)?//|url\([[:space:]]*["'\'']?(https?:)?//)' \
        < <(tr '\r\n' '  ' < "$asset_file"); then
        fail "artifact violates strict_csp: external network resource fetch detected in $asset_file - inline or bundle local assets, or set artifact.strict_csp = false"
    fi
}

# Validates a local directory bundle: non-symlink root, regular non-symlink index.html,
# zero symlinks or non-regular files anywhere inside, and optional strict_csp across all .html/.htm/.css files.
validate_bundle_dir() {
    local dir="$1"
    local check_csp="${2:-yes}"
    if [ -L "$dir" ] || [ ! -d "$dir" ]; then
        fail "invalid artifact directory: $dir - symlinks are not allowed for artifact bundles"
    fi
    if [ ! -r "$dir" ] || [ ! -x "$dir" ]; then
        fail "artifact directory is not readable: $dir"
    fi
    if [ -L "$dir/index.html" ] || [ ! -f "$dir/index.html" ]; then
        fail "artifact directory missing regular index.html: $dir"
    fi
    local find_dir="$dir"
    case "$find_dir" in
        -*) find_dir="./$find_dir" ;;
    esac
    local entry lower_entry
    while IFS= read -r -d '' entry; do
        if [ -L "$entry" ]; then
            fail "artifact bundle contains symlink (refused fail-closed): $entry"
        fi
        if [ -d "$entry" ]; then
            if [ ! -r "$entry" ] || [ ! -x "$entry" ]; then
                fail "artifact bundle contains unreadable directory: $entry"
            fi
            continue
        fi
        if [ ! -f "$entry" ]; then
            fail "artifact bundle contains non-regular file (refused fail-closed): $entry"
        fi
        if [ ! -r "$entry" ]; then
            fail "artifact bundle contains unreadable file: $entry"
        fi
        if [ "$check_csp" = "yes" ]; then
            lower_entry="$(printf '%s' "$entry" | tr 'A-Z' 'a-z')"
            case "$lower_entry" in
                *.html | *.htm | *.css)
                    check_strict_csp "$entry"
                    ;;
            esac
        fi
    done < <(find "$find_dir" -print0)
}

# Atomically swaps a validated staged directory into dest_dir on the same filesystem.
_artifact_install_staged_dir() {
    local staged_bundle="$1"
    local dest_dir="$2"
    local stage_root="$3"
    if [ -L "$dest_dir" ]; then
        fail "refusing to overwrite symlinked artifact destination: $dest_dir"
    fi
    if [ -e "$dest_dir" ] && [ ! -d "$dest_dir" ]; then
        fail "refusing to overwrite non-directory artifact destination: $dest_dir"
    fi
    if [ -d "$dest_dir" ]; then
        mv -- "$dest_dir" "$stage_root/prev" || fail "could not replace $dest_dir - check permissions"
        if ! mv -- "$staged_bundle" "$dest_dir"; then
            mv -- "$stage_root/prev" "$dest_dir" 2>/dev/null || true
            fail "could not install artifact at $dest_dir - check permissions"
        fi
    else
        mv -- "$staged_bundle" "$dest_dir" || fail "could not install artifact at $dest_dir - check permissions"
    fi
    chmod -R u+w -- "$stage_root" 2>/dev/null || true
    rm -rf -- "$stage_root" 2>/dev/null || true
    _ARTIFACT_SWAP_STAGE=""
}

# Stores an HTML file, directory bundle, or hosted-URL index.md under $ARTIFACT_FOLDER/<safe-name>/, logs, and opens it.
# The same title again updates the same subfolder in place, keeping the path stable.
register_and_open() {
    local title
    title="$(printf '%s' "$1" | tr '\r\t\n' '   ')"
    local target="$2"
    if [ -z "$title" ]; then
        usage
        fail "the title is empty - give the artifact a short title"
    fi
    mkdir -p "$ARTIFACT_FOLDER" || fail "could not make $ARTIFACT_FOLDER - check your home folder is writable"

    local slug dest_dir stage_base stage_root staged_bundle timestamp
    slug="$(safe_name "$title")"
    dest_dir="$ARTIFACT_FOLDER/$slug"
    if [ -L "$dest_dir" ]; then
        fail "refusing to write through symlinked artifact folder: $dest_dir"
    fi
    if [ -e "$dest_dir" ] && [ ! -d "$dest_dir" ]; then
        fail "artifact destination exists and is not a directory: $dest_dir"
    fi
    stage_base="$ARTIFACT_FOLDER"
    case "$stage_base" in
        -*) stage_base="./$stage_base" ;;
    esac
    timestamp="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

    if is_url "$target"; then
        stage_root="$(mktemp -d "$stage_base/.stage.XXXXXX")" ||
            fail "could not stage artifact in $ARTIFACT_FOLDER - check permissions"
        _ARTIFACT_SWAP_STAGE="$stage_root"
        staged_bundle="$stage_root/bundle"
        mkdir "$staged_bundle" || fail "could not create staged folder in $ARTIFACT_FOLDER"
        printf '# %s\n\nOpened: %s\n\n[%s](%s)\n' "$title" "$timestamp" "$title" "$target" > "$staged_bundle/index.md" ||
            fail "could not write index.md for $title - check disk and permissions"
        _artifact_install_staged_dir "$staged_bundle" "$dest_dir" "$stage_root"
    else
        local clean_target
        clean_target="$(_owo_strip_trailing_slashes "$target")"
        if [ -L "$clean_target" ] && [ -d "$clean_target" ]; then
            fail "invalid artifact directory: $clean_target - symlinks are not allowed for artifact bundles"
        fi
        if [ -d "$clean_target" ]; then
            if [ -d "$dest_dir" ] && [ "$clean_target" -ef "$dest_dir" ]; then
                validate_bundle_dir "$clean_target" yes
            else
                validate_bundle_dir "$clean_target" no
                local abs_src abs_folder
                abs_src="$(CDPATH='' cd -P -- "$clean_target" && pwd)"
                abs_folder="$(CDPATH='' cd -P -- "$ARTIFACT_FOLDER" && pwd)"
                case "$abs_folder/" in
                    "$abs_src/"*)
                        fail "cannot bundle $clean_target because it contains artifact storage $ARTIFACT_FOLDER"
                        ;;
                esac
                stage_root="$(mktemp -d "$stage_base/.stage.XXXXXX")" ||
                    fail "could not stage artifact in $ARTIFACT_FOLDER - check permissions"
                _ARTIFACT_SWAP_STAGE="$stage_root"
                staged_bundle="$stage_root/bundle"
                cp -RP -- "$clean_target" "$staged_bundle" ||
                    fail "could not copy bundle $clean_target - check the disk and permissions"
                validate_bundle_dir "$staged_bundle" yes
                _artifact_install_staged_dir "$staged_bundle" "$dest_dir" "$stage_root"
            fi
            target="$dest_dir/index.html"
        else
            [ -f "$target" ] || fail "no such file: $target - check the path, or pass a URL or directory"
            case "$(printf '%s' "$target" | tr 'A-Z' 'a-z')" in
                *.html | *.htm) ;;
                *) fail "not an HTML file, directory, or URL: $target - an artifact is an .html file, a folder with index.html, or a link" ;;
            esac
            check_strict_csp "$target"
            local stored_path="$dest_dir/index.html"
            if [ -e "$stored_path" ] && [ ! -L "$stored_path" ] && [ "$target" -ef "$stored_path" ]; then
                :
            else
                stage_root="$(mktemp -d "$stage_base/.stage.XXXXXX")" ||
                    fail "could not stage artifact in $ARTIFACT_FOLDER - check permissions"
                _ARTIFACT_SWAP_STAGE="$stage_root"
                staged_bundle="$stage_root/bundle"
                mkdir "$staged_bundle" || fail "could not create staged folder in $ARTIFACT_FOLDER"
                cp -- "$target" "$staged_bundle/index.html" ||
                    fail "could not copy $target to $stored_path - check the disk and permissions"
                _artifact_install_staged_dir "$staged_bundle" "$dest_dir" "$stage_root"
            fi
            target="$stored_path"
        fi
    fi

    printf '%s\t%s\t%s\n' "$timestamp" "$title" "$target" >> "$ARTIFACT_LOG" ||
        fail "could not write $ARTIFACT_LOG - check $ARTIFACT_FOLDER is writable"
    open_target "$title" "$target" quiet-repeat
}

# The log, newest first, each target once - an artifact updated three times is still one artifact
recent_artifacts() {
    [ -f "$ARTIFACT_LOG" ] || return 0
    awk '{ lines[NR] = $0 } END { for (i = NR; i > 0; i--) print lines[i] }' "$ARTIFACT_LOG" |
        awk -F'\t' '!seen[$3]++'
}

# Reopens the nth newest artifact, 1 being the newest - it adds nothing to the log
reopen_number() {
    local wanted_number="$1"
    local entry
    entry="$(recent_artifacts | sed -n "${wanted_number}p")"
    if [ -z "$entry" ]; then
        if [ -z "$(recent_artifacts)" ]; then
            fail "no artifacts yet - open one with: artifact.sh open \"<title>\" <url-or-html-or-dir>"
        fi
        fail "no artifact number $wanted_number - artifact list shows the numbers"
    fi
    open_target "$(printf '%s' "$entry" | cut -f2)" "$(printf '%s' "$entry" | cut -f3)"
}

list_artifacts() {
    local entries
    entries="$(recent_artifacts | head -n "$LIST_LENGTH")"
    [ -n "$entries" ] || fail "no artifacts yet - open one with: artifact.sh open \"<title>\" <url-or-html-or-dir>"
    printf '%s\n' "$entries" | awk -F'\t' '{ printf "%2d  %s  %s\n", NR, substr($1, 1, 10), $2 }'
}

_artifact_scp_is_not_found() {
    case "${1:-}" in
        *"No such file or directory"* | *"not found"* | *"does not exist"* | *"Not a directory"* | *"not a directory"*)
            return 0
            ;;
        *)
            return 1
            ;;
    esac
}

# Run on the laptop: fetches the host's latest folder bundle (or legacy latest.html) over ssh and opens it here
pull_latest() {
    local host="$1"
    local title="$host latest"
    mkdir -p "$ARTIFACT_FOLDER" || fail "could not make $ARTIFACT_FOLDER - check your home folder is writable"
    local stage_base="$ARTIFACT_FOLDER"
    case "$stage_base" in
        -*) stage_base="./$stage_base" ;;
    esac
    _ARTIFACT_PULL_STAGE="$(mktemp -d "$stage_base/.pull.XXXXXX")" ||
        fail "could not stage pull in $ARTIFACT_FOLDER - check permissions"
    local staged_bundle="$_ARTIFACT_PULL_STAGE/bundle"
    local staged_copy
    staged_copy="$_ARTIFACT_PULL_STAGE/$(safe_name "$title").html"
    mkdir "$staged_bundle" || fail "could not create pull stage folder in $ARTIFACT_FOLDER - check permissions"

    local first_error="" second_error=""
    if first_error="$(scp -rq "$host:.owo/artifacts/latest/." "$staged_bundle" 2>&1)"; then
        register_and_open "$title" "$staged_bundle"
        return 0
    fi
    if ! _artifact_scp_is_not_found "$first_error"; then
        [ -n "$first_error" ] && printf '%s\n' "$first_error" >&2
        fail "could not fetch latest artifact from $host - check ssh $host works, and that an HTML artifact was opened there"
    fi

    if second_error="$(scp -q "$host:.owo/artifacts/latest.html" "$staged_copy" 2>&1)"; then
        register_and_open "$title" "$staged_copy"
        return 0
    fi
    if ! _artifact_scp_is_not_found "$second_error"; then
        [ -n "$second_error" ] && printf '%s\n' "$second_error" >&2
        fail "could not fetch latest artifact from $host - check ssh $host works, and that an HTML artifact was opened there"
    fi

    if ! scp -q "$host:context/artifacts/latest.html" "$staged_copy"; then
        fail "could not fetch latest artifact from $host - check ssh $host works, and that an HTML artifact was opened there"
    fi
    register_and_open "$title" "$staged_copy"
}

main() {
    local command="${1:-latest}"
    case "$command" in
        open)
            if [ "$#" -ne 3 ]; then
                usage
                fail "open takes a title and a URL, HTML file, or directory"
            fi
            register_and_open "$2" "$3"
            ;;
        latest)
            [ "$#" -le 1 ] || { usage; fail "latest takes no arguments"; }
            reopen_number 1
            ;;
        list)
            [ "$#" -eq 1 ] || { usage; fail "list takes no arguments"; }
            list_artifacts
            ;;
        pull)
            if [ "$#" -ne 2 ] || [ -z "$2" ]; then
                usage
                fail "pull takes the host, as your ssh config names it"
            fi
            pull_latest "$2"
            ;;
        *[!0-9]* | 0)
            usage
            fail "unknown command: $command"
            ;;
        *)
            [ "$#" -eq 1 ] || { usage; fail "a number takes no other arguments"; }
            reopen_number "$command"
            ;;
    esac
}

main "$@"
