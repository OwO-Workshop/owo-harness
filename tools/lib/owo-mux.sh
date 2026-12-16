#!/bin/bash
# Shared fail-closed OwO v2 Control (`owod.sock`) socket trust checks and CLI helpers (RULE-027).
# Compatible with macOS Bash 3.2, Linux Bash, and Zsh (never uses zsh's $path variable).

if ! type owo_bin >/dev/null 2>&1; then
    if [ -n "${BASH_VERSION:-}" ]; then
        _owo_mux_src="${BASH_SOURCE[0]}"
    elif [ -n "${ZSH_VERSION:-}" ]; then
        eval '_owo_mux_src="${(%):-%x}"'
    else
        _owo_mux_src="$0"
    fi
    while [ -L "$_owo_mux_src" ]; do
        _owo_mux_dir="$(CDPATH='' cd -P -- "$(dirname -- "$_owo_mux_src")" && pwd)"
        _owo_mux_src="$(readlink -- "$_owo_mux_src")"
        case "$_owo_mux_src" in /*) ;; *) _owo_mux_src="$_owo_mux_dir/$_owo_mux_src" ;; esac
    done
    _owo_mux_dir="$(CDPATH='' cd -P -- "$(dirname -- "$_owo_mux_src")" && pwd)"
    export _OWO_HOME_LIB_ONLY=1
    . "$_owo_mux_dir/owo-home.sh"
    unset _OWO_HOME_LIB_ONLY _owo_mux_src _owo_mux_dir
fi

# Prints a path's octal mode bits, without following a final symlink; prints nothing when stat fails.
# BSD stat needs %Mp for the setuid/setgid/sticky digit; %Lp alone drops it and breaks the sticky-ancestor check.
_owo_mux_file_mode() {
    stat -c '%a' -- "$1" 2>/dev/null || stat -f '%Mp%Lp' -- "$1" 2>/dev/null || true
}

# Prints a path's owner UID, without following a final symlink; prints nothing when stat fails.
_owo_mux_file_uid() {
    stat -c '%u' -- "$1" 2>/dev/null || stat -f '%u' -- "$1" 2>/dev/null || true
}

# Prints the canonical v2 `owod.sock` path: $OWO_CTL_SOCK -> $OWO_RUNTIME_DIR/owod.sock ->
# $OWO_HOME/global/run/owod.sock (default ~/.owo/global/run/owod.sock), with macOS DARWIN_USER_TEMP_DIR
# fallback when the candidate exceeds the 103-byte sun_path limit.
# Returns 1 when none of OWO_CTL_SOCK, OWO_RUNTIME_DIR, OWO_HOME, or HOME is set.
owo_ctl_socket_path() {
    if [ -n "${OWO_CTL_SOCK:-}" ]; then
        printf '%s' "$OWO_CTL_SOCK"
        return 0
    fi
    local candidate=""
    if [ -n "${OWO_RUNTIME_DIR:-}" ]; then
        local rt_dir
        rt_dir="$(_owo_strip_trailing_slashes "$OWO_RUNTIME_DIR")"
        [ "$rt_dir" = "/" ] && rt_dir=""
        candidate="$rt_dir/owod.sock"
    else
        local owo_root=""
        if [ -n "${OWO_HOME:-}" ]; then
            owo_root="$(_owo_strip_trailing_slashes "$OWO_HOME")"
        elif [ -n "${HOME:-}" ]; then
            local home_dir
            home_dir="$(_owo_strip_trailing_slashes "$HOME")"
            [ "$home_dir" = "/" ] && home_dir=""
            owo_root="$home_dir/.owo"
        else
            return 1
        fi
        [ "$owo_root" = "/" ] && owo_root=""
        candidate="$owo_root/global/run/owod.sock"
    fi
    if [ "${#candidate}" -gt 103 ]; then
        local darwin_tmp=""
        darwin_tmp="$(getconf DARWIN_USER_TEMP_DIR 2>/dev/null || true)"
        if [ -n "$darwin_tmp" ]; then
            darwin_tmp="$(_owo_strip_trailing_slashes "$darwin_tmp")"
            [ "$darwin_tmp" = "/" ] && darwin_tmp=""
            candidate="$darwin_tmp/owo/owod.sock"
        fi
    fi
    printf '%s' "$candidate"
}

# Compatibility alias for owo_ctl_socket_path.
owo_mux_socket_path() {
    owo_ctl_socket_path
}

# True when a socket path is absolute, has no trailing slash, control character, `.` or `..` segment.
# Pure string check: touches no file, so it runs before any existence test.
_owo_mux_path_syntax_is_safe() {
    local socket_path="${1:-}"
    case "$socket_path" in
        /*) ;;
        *) return 1 ;;
    esac
    case "$socket_path" in
        */) return 1 ;;
    esac
    case "$socket_path" in
        *[[:cntrl:]]*) return 1 ;;
    esac
    case "/$socket_path/" in
        *"/../"* | *"/./"*) return 1 ;;
    esac
    return 0
}

# True when the argument is a valid v2 service identifier matching ^[a-z0-9][a-z0-9-]{0,31}$.
_owo_ctl_is_valid_service_id() {
    local svc="${1:-}"
    [ -n "$svc" ] && [ "${#svc}" -le 32 ] || return 1
    case "$svc" in
        [0123456789abcdefghijklmnopqrstuvwxyz]*) ;;
        *) return 1 ;;
    esac
    case "$svc" in
        *[!0123456789abcdefghijklmnopqrstuvwxyz-]*) return 1 ;;
    esac
    return 0
}

# True when the argument is a valid dotted config or state key matching ^[a-z0-9][a-z0-9._-]{0,max-1}$.
_owo_ctl_is_valid_key() {
    local key="${1:-}"
    local max_len="${2:-128}"
    [ -n "$key" ] && [ "${#key}" -le "$max_len" ] || return 1
    case "$key" in
        [0123456789abcdefghijklmnopqrstuvwxyz]*) ;;
        *) return 1 ;;
    esac
    case "$key" in
        *. | *..* | *[!0123456789abcdefghijklmnopqrstuvwxyz._-]*) return 1 ;;
    esac
    return 0
}

# True when the path passes _owo_mux_path_syntax_is_safe and is a non-symlink Unix domain socket the
# caller owns with no group/other bits, inside a caller-owned, non-symlink directory that is not
# group/other-writable, under ancestors that are root-owned symlinks, not writable by others, or sticky.
# Fails closed: any stat it cannot read rejects the path.
owo_ctl_socket_is_safe() {
    local socket_path="${1:-}"
    _owo_mux_path_syntax_is_safe "$socket_path" || return 1
    [ ! -L "$socket_path" ] || return 1
    [ -S "$socket_path" ] || return 1
    [ -O "$socket_path" ] || return 1

    local parent_dir
    parent_dir="$(dirname -- "$socket_path")"
    [ ! -L "$parent_dir" ] || return 1
    [ -d "$parent_dir" ] || return 1
    [ -O "$parent_dir" ] || return 1

    local parent_mode sock_mode
    parent_mode="$(_owo_mux_file_mode "$parent_dir")"
    sock_mode="$(_owo_mux_file_mode "$socket_path")"
    case "$parent_mode" in '' | *[!0-7]*) return 1 ;; esac
    case "$sock_mode" in '' | *[!0-7]*) return 1 ;; esac
    if [ $(( (8#$parent_mode) & 8#22 )) -ne 0 ]; then
        return 1
    fi
    if [ $(( (8#$sock_mode) & 8#77 )) -ne 0 ]; then
        return 1
    fi

    local ancestor anc_uid anc_mode
    ancestor="$(dirname -- "$parent_dir")"
    while [ "$ancestor" != "/" ] && [ -n "$ancestor" ]; do
        if [ -L "$ancestor" ]; then
            anc_uid="$(_owo_mux_file_uid "$ancestor")"
            [ "$anc_uid" = "0" ] || return 1
        else
            anc_mode="$(_owo_mux_file_mode "$ancestor")"
            case "$anc_mode" in '' | *[!0-7]*) return 1 ;; esac
            if [ $(( (8#$anc_mode) & 8#22 )) -ne 0 ] && [ $(( (8#$anc_mode) & 8#1000 )) -eq 0 ]; then
                return 1
            fi
        fi
        ancestor="$(dirname -- "$ancestor")"
    done
    return 0
}

# Compatibility alias for owo_ctl_socket_is_safe.
owo_mux_socket_is_safe() {
    owo_ctl_socket_is_safe "$@"
}

# True when a local (non-SSH) session has both the v2 `owo` CLI and a verified local `owod.sock`.
can_use_owo_ctl() {
    if [ -n "${SSH_CONNECTION:-}${SSH_CLIENT:-}${SSH_TTY:-}" ]; then
        return 1
    fi
    owo_bin >/dev/null || return 1
    local socket_path
    socket_path="$(owo_ctl_socket_path)" || return 1
    owo_ctl_socket_is_safe "$socket_path"
}

# Compatibility alias for can_use_owo_ctl.
can_use_owo_mux() {
    can_use_owo_ctl
}

# Runs `owo <args...>` against a verified `owod.sock`, failing closed on missing CLI or unsafe socket.
_owo_ctl_exec() {
    local caller="$1"
    shift
    local cli_bin socket_path
    cli_bin="$(owo_bin)" || {
        printf '%s\n' "$caller: owo CLI not found (expected \$OWO_HOME/global/releases/current/bin/owo, ~/.local/bin/owo, or PATH)" >&2
        return 1
    }
    socket_path="$(owo_ctl_socket_path)" || {
        printf '%s\n' "$caller: cannot resolve owod.sock (set OWO_CTL_SOCK, OWO_HOME, or HOME)" >&2
        return 1
    }
    if ! _owo_mux_path_syntax_is_safe "$socket_path"; then
        printf '%s\n' "$caller: unsafe control socket path" >&2
        return 1
    fi
    if [ -e "$socket_path" ] || [ -L "$socket_path" ]; then
        if ! owo_ctl_socket_is_safe "$socket_path"; then
            printf '%s\n' "$caller: refusing unsafe control socket: $socket_path" >&2
            return 1
        fi
    fi
    OWO_CTL_SOCK="$socket_path" "$cli_bin" "$@"
}

# Discovers live OwO v2 services and AbilityManifests (`owo --discover [service_id]`).
owo_ctl_discover() {
    if [ "$#" -gt 1 ]; then
        printf '%s\n' "owo_ctl_discover: usage: owo_ctl_discover [service_id]" >&2
        return 1
    fi
    if [ "$#" -eq 1 ]; then
        if ! _owo_ctl_is_valid_service_id "$1"; then
            printf '%s\n' "owo_ctl_discover: invalid service_id '$1'" >&2
            return 1
        fi
        _owo_ctl_exec owo_ctl_discover --discover "$1"
    else
        _owo_ctl_exec owo_ctl_discover --discover
    fi
}

# Reads published StateTable entries for a service (`owo --state <service_id> [key]`).
owo_ctl_state() {
    if [ "$#" -lt 1 ] || [ "$#" -gt 2 ]; then
        printf '%s\n' "owo_ctl_state: usage: owo_ctl_state <service_id> [key]" >&2
        return 1
    fi
    if ! _owo_ctl_is_valid_service_id "$1"; then
        printf '%s\n' "owo_ctl_state: invalid service_id '$1'" >&2
        return 1
    fi
    if [ "$#" -eq 2 ]; then
        if ! _owo_ctl_is_valid_key "$2" 64; then
            printf '%s\n' "owo_ctl_state: invalid state key '$2'" >&2
            return 1
        fi
        _owo_ctl_exec owo_ctl_state --state "$1" "$2"
    else
        _owo_ctl_exec owo_ctl_state --state "$1"
    fi
}

# Reads current v2 config or a single key over `owod.sock` (`owo config get [key]`).
owo_ctl_config_get() {
    if [ "$#" -gt 1 ]; then
        printf '%s\n' "owo_ctl_config_get: usage: owo_ctl_config_get [key]" >&2
        return 1
    fi
    if [ "$#" -eq 1 ]; then
        if ! _owo_ctl_is_valid_key "$1" 128; then
            printf '%s\n' "owo_ctl_config_get: invalid config key '$1'" >&2
            return 1
        fi
        _owo_ctl_exec owo_ctl_config_get config get "$1"
    else
        _owo_ctl_exec owo_ctl_config_get config get
    fi
}

# Writes one or more `key=value` config keys atomically over `owod.sock` (`owo config set key=value...`).
owo_ctl_config_set() {
    if [ "$#" -lt 1 ]; then
        printf '%s\n' "owo_ctl_config_set: usage: owo_ctl_config_set key=value [key=value ...]" >&2
        return 1
    fi
    local pair key
    for pair in "$@"; do
        case "$pair" in
            *=*)
                key="${pair%%=*}"
                if ! _owo_ctl_is_valid_key "$key" 128; then
                    printf '%s\n' "owo_ctl_config_set: invalid config key '$key'" >&2
                    return 1
                fi
                ;;
            *)
                printf '%s\n' "owo_ctl_config_set: expected key=value, got '$pair'" >&2
                return 1
                ;;
        esac
    done
    _owo_ctl_exec owo_ctl_config_set config set "$@"
}

# Runs offline-safe `owo doctor [--fix] [--strict] [--json]` health checks.
owo_ctl_doctor() {
    local arg
    for arg in "$@"; do
        case "$arg" in
            --fix | --strict | --json) ;;
            *)
                printf '%s\n' "owo_ctl_doctor: unknown option '$arg' (expected --fix, --strict, or --json)" >&2
                return 1
                ;;
        esac
    done
    local cli_bin
    cli_bin="$(owo_bin)" || {
        printf '%s\n' "owo_ctl_doctor: owo CLI not found" >&2
        return 1
    }
    "$cli_bin" doctor "$@"
}

# Runs offline-safe `owo daemon <install|start|stop|restart|status>`.
owo_ctl_daemon() {
    if [ "$#" -ne 1 ]; then
        printf '%s\n' "owo_ctl_daemon: usage: owo_ctl_daemon <install|start|stop|restart|status>" >&2
        return 1
    fi
    case "$1" in
        install | start | stop | restart | status) ;;
        *)
            printf '%s\n' "owo_ctl_daemon: invalid action '$1' (expected install, start, stop, restart, or status)" >&2
            return 1
            ;;
    esac
    local cli_bin
    cli_bin="$(owo_bin)" || {
        printf '%s\n' "owo_ctl_daemon: owo CLI not found" >&2
        return 1
    }
    "$cli_bin" daemon "$1"
}

# Creates a new PTY session via v2 `owo ptyd session_create --json ...` over a verified local `owod.sock`.
# Usage: owo_ptyd_session_create [--strict] --cwd <dir> --program <prog> [--title <title>] [--arg <arg>]...
# Returns 0 silently when over SSH, `owo` is absent, or `owod.sock` does not exist (1 with --strict); fails closed on bad args or unsafe socket.
owo_ptyd_session_create() {
    local work_dir="" program="" title="Macro Session" strict=0
    local -a extra_args
    extra_args=()
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --strict)
                strict=1
                shift
                ;;
            --cwd)
                [ "$#" -ge 2 ] && [ -n "$2" ] || { printf '%s\n' "owo_ptyd_session_create: --cwd requires a non-empty value" >&2; return 1; }
                work_dir="$2"
                shift 2
                ;;
            --program)
                [ "$#" -ge 2 ] && [ -n "$2" ] || { printf '%s\n' "owo_ptyd_session_create: --program requires a non-empty value" >&2; return 1; }
                program="$2"
                shift 2
                ;;
            --title)
                [ "$#" -ge 2 ] && [ -n "$2" ] || { printf '%s\n' "owo_ptyd_session_create: --title requires a non-empty value" >&2; return 1; }
                title="$2"
                shift 2
                ;;
            --arg)
                [ "$#" -ge 2 ] || { printf '%s\n' "owo_ptyd_session_create: --arg requires a value" >&2; return 1; }
                extra_args+=("$2")
                shift 2
                ;;
            *)
                printf '%s\n' "owo_ptyd_session_create: unknown argument: $1" >&2
                return 1
                ;;
        esac
    done
    if [ -z "$work_dir" ] || [ -z "$program" ]; then
        printf '%s\n' "owo_ptyd_session_create: --cwd and --program are required" >&2
        return 1
    fi
    if [ -n "${SSH_CONNECTION:-}${SSH_CLIENT:-}${SSH_TTY:-}" ]; then
        return "$strict"
    fi
    local cli_bin socket_path
    cli_bin="$(owo_bin)" || return "$strict"
    socket_path="$(owo_ctl_socket_path)" || return "$strict"
    if ! _owo_mux_path_syntax_is_safe "$socket_path"; then
        printf '%s\n' "owo_ptyd_session_create: unsafe control socket path" >&2
        return 1
    fi
    if [ ! -e "$socket_path" ] && [ ! -L "$socket_path" ]; then
        return "$strict"
    fi
    if ! owo_ctl_socket_is_safe "$socket_path"; then
        printf '%s\n' "owo_ptyd_session_create: refusing unsafe control socket: $socket_path" >&2
        return 1
    fi
    local payload
    if [ "${#extra_args[@]}" -gt 0 ]; then
        payload="$(python3 -c 'import json,sys; print(json.dumps({"title":sys.argv[1],"cwd":sys.argv[2],"program":sys.argv[3],"args":sys.argv[4:]}))' "$title" "$work_dir" "$program" "${extra_args[@]}")" || return 1
    else
        payload="$(python3 -c 'import json,sys; print(json.dumps({"title":sys.argv[1],"cwd":sys.argv[2],"program":sys.argv[3],"args":[]}))' "$title" "$work_dir" "$program")" || return 1
    fi
    OWO_CTL_SOCK="$socket_path" "$cli_bin" ptyd session_create --json "$payload"
}
