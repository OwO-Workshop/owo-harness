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

# Expands ${OWO_HOME}, word-bounded $OWO_HOME, and leading ~ / ~/ against HOME, stripping trailing slashes.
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

# True when ~/.config/owo/harness.toml is a regular, caller-owned, non-symlink file <= 64 KiB
# inside a caller-owned, non-symlink directory, with neither group- nor world-writable (policies/security.md §3).
_artifact_harness_toml_is_safe() {
    [ -n "${HOME:-}" ] || return 1
    local cfg_dir="${HOME%/}/.config/owo"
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
    [ $(( (8#$file_mode) & 8#22 )) -eq 0 ] || return 1
    [ "$file_size" -le 65536 ] || return 1
    return 0
}

# Locates a Python 3.11+ interpreter with stdlib tomllib even under minimal PATH (/usr/bin:/bin on macOS).
_artifact_find_tomllib_python() {
    local candidate
    for candidate in python3 /opt/homebrew/bin/python3 /usr/local/bin/python3; do
        if command -v "$candidate" >/dev/null 2>&1 && "$candidate" -c 'import tomllib' 2>/dev/null; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done
    return 1
}

# Parses [workspace].owo_home and [artifact] keys from ~/.config/owo/harness.toml when schema_version = 1.
# Uses Python stdlib tomllib; emits allowlisted KEY=VALUE lines and never evaluates shell code.
_artifact_parse_harness_toml() {
    local cfg_file="$1" py_bin
    py_bin="$(_artifact_find_tomllib_python)" || return 0
    "$py_bin" - "$cfg_file" <<'PY'
import sys
import tomllib

path = sys.argv[1]
try:
    with open(path, "rb") as fh:
        data = tomllib.load(fh)
except (OSError, tomllib.TOMLDecodeError):
    raise SystemExit(0)

sv = data.get("schema_version")
if isinstance(sv, bool) or sv != 1:
    raise SystemExit(0)

ws = data.get("workspace")
if isinstance(ws, dict):
    auto_exec = ws.get("auto_execute_in_zone_b")
    if auto_exec is not None and auto_exec is not False:
        raise SystemExit(0)

def emit(key, val):
    if "\n" in val or "\r" in val or "\0" in val:
        return
    sys.stdout.write(f"{key}={val}\n")

if isinstance(ws, dict) and isinstance(ws.get("owo_home"), str):
    emit("OWO_HOME", ws["owo_home"])

art = data.get("artifact")
if isinstance(art, dict):
    if isinstance(art.get("opener"), str):
        emit("OPENER", art["opener"])
    if isinstance(art.get("history_dir"), str):
        emit("HISTORY_DIR", art["history_dir"])
    dedup = art.get("dedup_window_secs")
    if isinstance(dedup, int) and not isinstance(dedup, bool):
        emit("DEDUP", str(dedup))
    csp = art.get("strict_csp")
    if isinstance(csp, bool):
        emit("STRICT_CSP", "true" if csp else "false")
PY
}

# Parses allowlisted workspace/artifact keys from v2 `owo config get` JSON output.
_artifact_parse_config_json() {
    python3 - "$1" <<'PY'
import json
import sys

try:
    data = json.loads(sys.argv[1])
except (ValueError, TypeError):
    raise SystemExit(0)

if not isinstance(data, dict):
    raise SystemExit(0)

cfg = data.get("config") if isinstance(data.get("config"), dict) else data

def lookup(section, field):
    dotted = f"{section}.{field}"
    if dotted in cfg:
        return cfg[dotted]
    sub = cfg.get(section)
    return sub.get(field) if isinstance(sub, dict) else None

for section, field, env_key, kind in (
    ("workspace", "owo_home", "OWO_HOME", "str"),
    ("artifact", "opener", "OWO_ARTIFACT_OPENER", "str"),
    ("artifact", "history_dir", "OWO_ARTIFACT_HISTORY_DIR", "str"),
    ("artifact", "dedup_window_secs", "OWO_ARTIFACT_DEDUP_WINDOW_SECS", "int"),
    ("artifact", "strict_csp", "OWO_ARTIFACT_STRICT_CSP", "bool"),
):
    val = lookup(section, field)
    if kind == "str" and isinstance(val, str):
        out = val
    elif kind == "int" and isinstance(val, int) and not isinstance(val, bool):
        out = str(val)
    elif kind == "bool" and isinstance(val, bool):
        out = "true" if val else "false"
    else:
        continue
    if "\n" not in out and "\r" not in out and "\0" not in out:
        sys.stdout.write(f"{env_key}={out}\n")
PY
}

# Loads declarative config with precedence: explicit runtime env > owo config get > harness.toml > defaults.
_artifact_load_config() {
    local toml_owo_home="" toml_opener="" toml_history_dir="" toml_dedup="" toml_strict_csp=""
    local exp_owo_home="" exp_opener="" exp_history_dir="" exp_dedup="" exp_strict_csp=""
    local owo_cli="" cfg_json=""
    local k v

    if _artifact_harness_toml_is_safe; then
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
$(_artifact_parse_harness_toml "${HOME%/}/.config/owo/harness.toml" 2>/dev/null || true)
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
# Always the HTML file opened last, so a laptop can fetch it with one short command
LATEST_POINTER="$ARTIFACT_FOLDER/latest.html"
# The last target opened here and when: a hook and the agent both open each new artifact, and the second open stays quiet
OPENED_STAMP="$ARTIFACT_FOLDER/.last-opened"
# How many artifacts list prints
LIST_LENGTH=10
# Whether a terminal reads our output - tested once here, since inside a $( ) stdout is always a pipe
if [ -t 1 ]; then STDOUT_IS_TERMINAL=yes; else STDOUT_IS_TERMINAL=no; fi

usage() {
    cat >&2 <<'USAGE'
usage: artifact.sh open "<title>" <url-or-html-file>   store, log and open a new or updated artifact
       artifact.sh [latest]                            reopen the newest
       artifact.sh list                                number the last few, newest first
       artifact.sh <number>                            reopen that one
       artifact.sh pull <host>                         fetch <host>'s latest file and open it here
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
    python3 - "$owo_cli" "$target_file" <<'PY'
import json
import os
import subprocess
import sys

owo_cli, target = sys.argv[1], sys.argv[2]
abs_path = os.path.abspath(target)
payload = json.dumps({"path": abs_path})

try:
    proc = subprocess.run(
        [owo_cli, "ptyd", "artifact_open", "--json", payload],
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
    )
except OSError:
    sys.exit(2)

if proc.returncode == 0:
    try:
        reply = json.loads(proc.stdout)
    except ValueError:
        sys.stderr.write("Invalid artifact response from OwO Control\n")
        sys.exit(1)
    if isinstance(reply, dict) and reply.get("opened") is True and reply.get("path") == abs_path:
        sys.exit(0)
    sys.stderr.write("OwO Control did not confirm the requested file\n")
    sys.exit(1)

err_lower = (proc.stderr or "").lower()
security_or_timeout = (
    "timeout",
    "timed out",
    "resource temporarily unavailable",
    "would block",
    "wouldblock",
    "eagain",
    "ewouldblock",
    "unexpected eof",
    "unexpected end of file",
    "broken pipe",
    "connection reset",
    "read frame",
    "write frame",
    "peerauth",
    "peer_auth",
    "pty_ancestry_denied",
    "approval_required",
    "secret_rejected",
    "forbidden",
    "symlink",
    "insecure",
    "permission denied",
    "unauthorized",
    "policy",
    "uid mismatch",
    "artifact unavailable",
)
offline_markers = (
    "service_unavailable",
    "unavailable:",
    "connection refused",
    "no such file or directory",
    "start the target service",
    "no registered service",
    "not registered",
    "was not found",
    "is offline",
)
if (
    proc.returncode != 124
    and not any(tok in err_lower for tok in security_or_timeout)
    and any(tok in err_lower for tok in offline_markers)
):
    sys.exit(2)

if proc.stderr:
    sys.stderr.write(proc.stderr)
sys.exit(1)
PY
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

# Opens the target where the human is, or prints the block that tells them how
open_target() {
    local title="$1"
    local target="$2"

    if ! is_url "$target"; then
        if [ ! -f "$target" ]; then
            fail "no such file: $target - it was moved or cleaned up, open it again from its source"
        fi
        ln -sf "$(basename "$target")" "$LATEST_POINTER" || fail "could not point $LATEST_POINTER at $target - check $ARTIFACT_FOLDER is writable"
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

# Rejects local HTML files that initiate external network resource fetches when strict_csp is true.
# Regular <a href="https://..."> navigation links and data-src attributes are allowed.
check_strict_csp() {
    local html_file="$1"
    [ "$ARTIFACT_STRICT_CSP" = "true" ] || return 0
    if grep -iEq \
        '(<[a-z][^>]*[[:space:]]src(set)?[[:space:]]*=[[:space:]]*["'\'']?(https?:)?//|<[a-z][^>]*[[:space:]]srcset[[:space:]]*=[[:space:]]*["'\''][^"'\'']*(https?:)?//|<link[^>]*[[:space:]]href[[:space:]]*=[[:space:]]*["'\'']?(https?:)?//|@import[[:space:]]+(url\()?["'\'']?(https?:)?//|url\([[:space:]]*["'\'']?(https?:)?//)' \
        < <(tr '\r\n' '  ' < "$html_file"); then
        fail "artifact violates strict_csp: external network resource fetch detected in $html_file - inline assets or set artifact.strict_csp = false"
    fi
}

# Stores an HTML file under its safe name, logs the artifact, and opens it
# The same title again overwrites the same file - that's an update, and it keeps the path the human already has
register_and_open() {
    local title
    title="$(printf '%s' "$1" | tr '\t\n' '  ')"
    local target="$2"
    if [ -z "$title" ]; then
        usage
        fail "the title is empty - give the artifact a short title"
    fi
    mkdir -p "$ARTIFACT_FOLDER" || fail "could not make $ARTIFACT_FOLDER - check your home folder is writable"

    if ! is_url "$target"; then
        [ -f "$target" ] || fail "no such file: $target - check the path, or pass a URL"
        case "$target" in
            *.html | *.htm) ;;
            *) fail "not an HTML file or a URL: $target - an artifact is a self-contained .html file or a link" ;;
        esac
        check_strict_csp "$target"
        local stored_path
        stored_path="$ARTIFACT_FOLDER/$(safe_name "$title").html"
        if [ ! "$target" -ef "$stored_path" ]; then
            cp "$target" "$stored_path" || fail "could not copy $target to $stored_path - check the disk and permissions"
        fi
        target="$stored_path"
    fi

    printf '%s\t%s\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$title" "$target" >> "$ARTIFACT_LOG" ||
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
            fail "no artifacts yet - open one with: artifact.sh open \"<title>\" <url-or-html-file>"
        fi
        fail "no artifact number $wanted_number - artifact list shows the numbers"
    fi
    open_target "$(printf '%s' "$entry" | cut -f2)" "$(printf '%s' "$entry" | cut -f3)"
}

list_artifacts() {
    local entries
    entries="$(recent_artifacts | head -n "$LIST_LENGTH")"
    [ -n "$entries" ] || fail "no artifacts yet - open one with: artifact.sh open \"<title>\" <url-or-html-file>"
    printf '%s\n' "$entries" | awk -F'\t' '{ printf "%2d  %s  %s\n", NR, substr($1, 1, 10), $2 }'
}

# Run on the laptop: fetches the host's latest.html over ssh and opens it here, as "<host> latest"
pull_latest() {
    local host="$1"
    local title="$host latest"
    mkdir -p "$ARTIFACT_FOLDER" || fail "could not make $ARTIFACT_FOLDER - check your home folder is writable"
    local stage_base="$ARTIFACT_FOLDER"
    case "$stage_base" in
        -*) stage_base="./$stage_base" ;;
    esac
    _PULL_STAGE_DIR="$(mktemp -d "$stage_base/.pull.XXXXXX")" || fail "could not stage pull in $ARTIFACT_FOLDER - check permissions"
    trap 'if [ -n "${_PULL_STAGE_DIR:-}" ]; then rm -rf -- "$_PULL_STAGE_DIR"; fi' EXIT
    local staged_copy
    staged_copy="$_PULL_STAGE_DIR/$(safe_name "$title").html"
    local first_error=""
    if ! first_error="$(scp -q "$host:.owo/artifacts/latest.html" "$staged_copy" 2>&1)"; then
        case "$first_error" in
            *"No such file or directory"* | *"not found"* | *"does not exist"*)
                scp -q "$host:context/artifacts/latest.html" "$staged_copy" ||
                    fail "could not fetch latest.html from $host - check ssh $host works, and that an HTML artifact was opened there"
                ;;
            *)
                [ -n "$first_error" ] && printf '%s\n' "$first_error" >&2
                fail "could not fetch latest.html from $host - check ssh $host works, and that an HTML artifact was opened there"
                ;;
        esac
    fi
    register_and_open "$title" "$staged_copy"
}

main() {
    local command="${1:-latest}"
    case "$command" in
        open)
            if [ "$#" -ne 3 ]; then
                usage
                fail "open takes a title and a URL or HTML file"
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
