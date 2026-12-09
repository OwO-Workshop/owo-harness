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
source "$_owo_lib_dir/owo-mux.sh"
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

# Parses [workspace].owo_home and [artifact] keys from ~/.config/owo/harness.toml when schema_version = 1.
# Emits allowlisted KEY=VALUE lines; never evaluated as shell code.
_artifact_parse_harness_toml() {
    local cfg_file="$1"
    awk '
    function trim(s) {
        sub(/^[ \t\r\n]+/, "", s)
        sub(/[ \t\r\n]+$/, "", s)
        return s
    }
    function strip_comment(s,    i, c, in_d, in_s, esc) {
        in_d = 0; in_s = 0; esc = 0
        for (i = 1; i <= length(s); i++) {
            c = substr(s, i, 1)
            if (in_d) {
                if (esc) { esc = 0 }
                else if (c == "\\") { esc = 1 }
                else if (c == "\"") { in_d = 0 }
            } else if (in_s) {
                if (c == "\x27") { in_s = 0 }
            } else {
                if (c == "\"") { in_d = 1 }
                else if (c == "\x27") { in_s = 1 }
                else if (c == "#") { return trim(substr(s, 1, i - 1)) }
            }
        }
        return trim(s)
    }
    function unquote(s,    inner, i, c, nxt, out) {
        s = trim(s)
        if (length(s) >= 2 && substr(s, 1, 1) == "\x27" && substr(s, length(s), 1) == "\x27") {
            inner = substr(s, 2, length(s) - 2)
            if (index(inner, "\x27") > 0) return ""
            return "\x01" inner
        }
        if (length(s) >= 2 && substr(s, 1, 1) == "\"" && substr(s, length(s), 1) == "\"") {
            inner = substr(s, 2, length(s) - 2)
            out = ""
            for (i = 1; i <= length(inner); i++) {
                c = substr(inner, i, 1)
                if (c == "\\") {
                    if (i == length(inner)) return ""
                    i++
                    nxt = substr(inner, i, 1)
                    if (nxt == "\"" || nxt == "\\") out = out nxt
                    else if (nxt == "t") out = out "\t"
                    else return ""
                } else if (c == "\"") {
                    return ""
                } else {
                    out = out c
                }
            }
            return "\x01" out
        }
        return ""
    }
    BEGIN { section = ""; schema_ver = ""; schema_bad = 0 }
    {
        line = strip_comment($0)
        if (line == "") next
        if (substr(line, 1, 2) == "[[" && substr(line, length(line) - 1, 2) == "]]") {
            section = "[["
            next
        }
        if (substr(line, 1, 1) == "[" && substr(line, length(line), 1) == "]") {
            section = trim(substr(line, 2, length(line) - 2))
            next
        }
        eq = index(line, "=")
        if (eq == 0) next
        key = trim(substr(line, 1, eq - 1))
        val = trim(substr(line, eq + 1))
        sec = section
        field = key
        if (sec == "") {
            dot = index(key, ".")
            if (dot > 0) {
                sec = trim(substr(key, 1, dot - 1))
                field = trim(substr(key, dot + 1))
            }
        }
        if (sec == "" && field == "schema_version") {
            if (val == "1") schema_ver = "1"
            else schema_bad = 1
        } else if (sec == "workspace" && field == "owo_home") {
            q = unquote(val)
            if (q != "") vals["OWO_HOME"] = substr(q, 2)
        } else if (sec == "workspace" && field == "auto_execute_in_zone_b") {
            if (val != "false") schema_bad = 1
        } else if (sec == "artifact" && field == "opener") {
            q = unquote(val)
            if (q != "") vals["OPENER"] = substr(q, 2)
        } else if (sec == "artifact" && field == "history_dir") {
            q = unquote(val)
            if (q != "") vals["HISTORY_DIR"] = substr(q, 2)
        } else if (sec == "artifact" && field == "dedup_window_secs") {
            vals["DEDUP"] = val
        } else if (sec == "artifact" && field == "strict_csp") {
            vals["STRICT_CSP"] = val
        }
    }
    END {
        if (schema_ver != "1" || schema_bad == 1) exit 0
        for (k in vals) {
            printf "%s=%s\n", k, vals[k]
        }
    }
    ' "$cfg_file"
}

# Loads declarative config with precedence: explicit runtime env > owo config export-env > harness.toml > defaults.
_artifact_load_config() {
    local toml_owo_home="" toml_opener="" toml_history_dir="" toml_dedup="" toml_strict_csp=""
    local exp_owo_home="" exp_opener="" exp_history_dir="" exp_dedup="" exp_strict_csp=""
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

    if command -v owo > /dev/null 2>&1; then
        local export_out=""
        export_out="$(owo config export-env 2>/dev/null || true)"
        if [ -n "$export_out" ]; then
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
$export_out
EOF
        fi
    fi

    # Resolve OWO_HOME: explicit env > owo config export-env > harness.toml > owo-home.sh default.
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

# Opens a local HTML artifact inside OwO Mux's docked Artifact panel when active.
# ARTIFACT_OPENER env always takes precedence; artifact.opener = "browser" skips Mux;
# artifact.opener = "owo-mux" probes Mux even outside TERM_PROGRAM=OwOMux; unsafe/stale sockets fail closed.
open_in_owo_mux() {
    local title="$1"
    local target="$2"
    [ -z "${ARTIFACT_OPENER:-}" ] || return 1
    [ "$ARTIFACT_CONFIG_OPENER" != "browser" ] || return 1
    ! is_url "$target" || return 1
    if [ "$ARTIFACT_CONFIG_OPENER" != "owo-mux" ] && [ "${TERM_PROGRAM:-}" != "OwOMux" ] && [ -z "${OWO_MUX_SOCKET:-}" ]; then
        return 1
    fi
    can_use_owo_mux || return 1
    local mux_bin socket_path target_dir target_path="$target"
    mux_bin="$(owo_mux_bin)" || return 1
    socket_path="$(owo_mux_socket_path)" || return 1
    case "$target_path" in
        /*) ;;
        *)
            target_dir="$(CDPATH='' cd -P -- "$(dirname -- "$target_path")" 2>/dev/null && pwd)" || return 1
            target_path="$target_dir/$(basename -- "$target_path")"
            ;;
    esac
    set -- ctl --socket "$socket_path" artifact open --path "$target_path"
    if [ -n "$(printf '%s' "$title" | tr -d '[:space:]')" ]; then
        set -- "$@" --title "$title"
    fi
    "$mux_bin" "$@" < /dev/null > /dev/null 2>&1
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
        if [ "$last_target" = "$target" ] && [ $((now - last_time)) -lt "$QUIET_SECONDS" ]; then
            print_block "$title" "$block_line"
            return 0
        fi
    fi

    if ! open_in_owo_mux "$title" "$target"; then
        local opener="${ARTIFACT_OPENER:-$(default_opener)}"
        if ! command -v "$opener" > /dev/null 2>&1; then
            print_block "$title" "$block_line"
            fail "no $opener on this machine - install it, or open the line above by hand"
        fi
        if ! "$opener" "$target" < /dev/null > /dev/null 2>&1; then
            print_block "$title" "$block_line"
            fail "$opener could not open $target - open the line above by hand"
        fi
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
