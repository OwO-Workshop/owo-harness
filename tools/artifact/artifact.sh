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
source "$_owo_lib_dir/owo-home.sh"
source "$_owo_lib_dir/owo-mux.sh"
unset _owo_script _owo_dir _owo_lib_dir

# Every artifact lives here, so each one has a short path that survives scratch cleanup
ARTIFACT_FOLDER="$OWO_HOME/artifacts"
# One line per open or pull: ISO date, title, target - the list of what exists, newest last
ARTIFACT_LOG="$ARTIFACT_FOLDER/log.tsv"
# Always the HTML file opened last, so a laptop can fetch it with one short command
LATEST_POINTER="$ARTIFACT_FOLDER/latest.html"
# The last target opened here and when: a hook and the agent both open each new artifact, and the second open stays quiet
OPENED_STAMP="$ARTIFACT_FOLDER/.last-opened"
QUIET_SECONDS=30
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
                "$home_prefix"/*) printf '~/%s' "${1#"$home_prefix"/}"; return 0 ;;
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
# ARTIFACT_OPENER always takes precedence; unsafe or stale sockets fail closed and fall back.
open_in_owo_mux() {
    local title="$1"
    local target="$2"
    [ -z "${ARTIFACT_OPENER:-}" ] || return 1
    ! is_url "$target" || return 1
    if [ "${TERM_PROGRAM:-}" != "OwOMux" ] && [ -z "${OWO_MUX_SOCKET:-}" ]; then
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
    local local_copy
    local_copy="$ARTIFACT_FOLDER/$(safe_name "$title").html"
    local first_error=""
    if ! first_error="$(scp -q "$host:.owo/artifacts/latest.html" "$local_copy" 2>&1)"; then
        case "$first_error" in
            *"No such file or directory"* | *"not found"* | *"does not exist"*)
                scp -q "$host:context/artifacts/latest.html" "$local_copy" ||
                    fail "could not fetch latest.html from $host - check ssh $host works, and that an HTML artifact was opened there"
                ;;
            *)
                [ -n "$first_error" ] && printf '%s\n' "$first_error" >&2
                fail "could not fetch latest.html from $host - check ssh $host works, and that an HTML artifact was opened there"
                ;;
        esac
    fi
    register_and_open "$title" "$local_copy"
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
