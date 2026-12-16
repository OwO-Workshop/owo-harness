#!/bin/bash
# Shared fail-closed OwO v2 Control (`owod.sock`) socket trust checks and CLI helpers (RULE-027).
# Compatible with macOS Bash 3.2, Linux Bash, and Zsh (never uses zsh's $path variable).

# Strips trailing slashes from a path while preserving root "/".
_owo_mux_strip_slashes() {
    local candidate="$1"
    while [ "${#candidate}" -gt 1 ] && [ "${candidate%"/"}" != "$candidate" ]; do
        candidate="${candidate%/}"
    done
    printf '%s' "$candidate"
}

# Prints a path's octal mode bits, without following a final symlink; prints nothing when stat fails.
# BSD stat needs %Mp for the setuid/setgid/sticky digit; %Lp alone drops it and breaks the sticky-ancestor check.
_owo_mux_file_mode() {
    stat -c '%a' -- "$1" 2>/dev/null || stat -f '%Mp%Lp' -- "$1" 2>/dev/null || true
}

# Prints a path's owner UID, without following a final symlink; prints nothing when stat fails.
_owo_mux_file_uid() {
    stat -c '%u' -- "$1" 2>/dev/null || stat -f '%u' -- "$1" 2>/dev/null || true
}

# Resolves the v2 `owo` CLI binary: OWO_BIN -> $OWO_HOME/global/releases/current/{bin/,}owo -> ~/.local/bin/owo -> PATH.
# Returns 1 when none is found, or when OWO_BIN is set but is not an executable file.
owo_bin() {
    if [ "${OWO_BIN+set}" = "set" ]; then
        if [ -n "$OWO_BIN" ] && [ -f "$OWO_BIN" ] && [ -x "$OWO_BIN" ]; then
            printf '%s' "$OWO_BIN"
            return 0
        fi
        return 1
    fi
    local owo_root="" candidate=""
    if [ -n "${OWO_HOME:-}" ]; then
        owo_root="$(_owo_mux_strip_slashes "$OWO_HOME")"
    elif [ -n "${HOME:-}" ]; then
        local home_dir
        home_dir="$(_owo_mux_strip_slashes "$HOME")"
        [ "$home_dir" = "/" ] && home_dir=""
        owo_root="$home_dir/.owo"
    fi
    if [ -n "$owo_root" ]; then
        [ "$owo_root" = "/" ] && owo_root=""
        for candidate in \
            "$owo_root/global/releases/current/bin/owo" \
            "$owo_root/global/releases/current/owo"; do
            if [ -f "$candidate" ] && [ -x "$candidate" ]; then
                printf '%s' "$candidate"
                return 0
            fi
        done
    fi
    if [ -n "${HOME:-}" ]; then
        local home_prefix
        home_prefix="$(_owo_mux_strip_slashes "$HOME")"
        [ "$home_prefix" = "/" ] && home_prefix=""
        candidate="$home_prefix/.local/bin/owo"
        if [ -f "$candidate" ] && [ -x "$candidate" ]; then
            printf '%s' "$candidate"
            return 0
        fi
    fi
    local rest="${PATH:-}" dir=""
    while [ -n "$rest" ]; do
        case "$rest" in
            *:*)
                dir="${rest%%:*}"
                rest="${rest#*:}"
                ;;
            *)
                dir="$rest"
                rest=""
                ;;
        esac
        [ -n "$dir" ] || dir="."
        dir="$(_owo_mux_strip_slashes "$dir")"
        [ "$dir" = "/" ] && dir=""
        candidate="$dir/owo"
        if [ -f "$candidate" ] && [ -x "$candidate" ]; then
            printf '%s' "$candidate"
            return 0
        fi
    done
    return 1
}

# Prints the canonical v2 `owod.sock` path: $OWO_CTL_SOCK -> $OWO_RUNTIME_DIR/owod.sock ->
# $OWO_HOME/global/run/owod.sock (default ~/.owo/global/run/owod.sock).
# Returns 1 when none of OWO_CTL_SOCK, OWO_RUNTIME_DIR, OWO_HOME, or HOME is set.
owo_ctl_socket_path() {
    if [ -n "${OWO_CTL_SOCK:-}" ]; then
        printf '%s' "$OWO_CTL_SOCK"
        return 0
    fi
    if [ -n "${OWO_RUNTIME_DIR:-}" ]; then
        local rt_dir
        rt_dir="$(_owo_mux_strip_slashes "$OWO_RUNTIME_DIR")"
        [ "$rt_dir" = "/" ] && rt_dir=""
        printf '%s' "$rt_dir/owod.sock"
        return 0
    fi
    local owo_root=""
    if [ -n "${OWO_HOME:-}" ]; then
        owo_root="$(_owo_mux_strip_slashes "$OWO_HOME")"
    elif [ -n "${HOME:-}" ]; then
        local home_dir
        home_dir="$(_owo_mux_strip_slashes "$HOME")"
        [ "$home_dir" = "/" ] && home_dir=""
        owo_root="$home_dir/.owo"
    else
        return 1
    fi
    [ "$owo_root" = "/" ] && owo_root=""
    printf '%s' "$owo_root/global/run/owod.sock"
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
        -*) return 1 ;;
        *[!a-z0-9-]*) return 1 ;;
    esac
    return 0
}

# True when the argument is a valid dotted config or state key ([A-Za-z0-9._-], no leading/trailing dot).
_owo_ctl_is_valid_key() {
    local key="${1:-}"
    [ -n "$key" ] && [ "${#key}" -le 128 ] || return 1
    case "$key" in
        .* | *. | *..* | *[!A-Za-z0-9._-]*) return 1 ;;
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
        if ! _owo_ctl_is_valid_key "$2"; then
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
        if ! _owo_ctl_is_valid_key "$1"; then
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
                if ! _owo_ctl_is_valid_key "$key"; then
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

# Runs offline-safe `owo doctor [--fix] [--strict]` health checks.
owo_ctl_doctor() {
    local arg
    for arg in "$@"; do
        case "$arg" in
            --fix | --strict) ;;
            *)
                printf '%s\n' "owo_ctl_doctor: unknown option '$arg' (expected --fix or --strict)" >&2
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
# Usage: owo_ptyd_session_create --cwd <dir> --program <prog> [--title <title>] [--arg <arg>]...
# Returns 0 silently when over SSH, `owo` is absent, or `owod.sock` does not exist; fails closed on bad args or unsafe socket.
owo_ptyd_session_create() {
    local work_dir="" program="" title="Macro Session"
    local args_json="[]"
    while [ "$#" -gt 0 ]; do
        case "$1" in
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
                args_json="$(python3 -c 'import json,sys; arr=json.loads(sys.argv[1]); arr.append(sys.argv[2]); print(json.dumps(arr))' "$args_json" "$2")" || return 1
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
        return 0
    fi
    local cli_bin socket_path
    cli_bin="$(owo_bin)" || return 0
    socket_path="$(owo_ctl_socket_path)" || return 0
    if ! _owo_mux_path_syntax_is_safe "$socket_path"; then
        printf '%s\n' "owo_ptyd_session_create: unsafe control socket path" >&2
        return 1
    fi
    if [ ! -e "$socket_path" ] && [ ! -L "$socket_path" ]; then
        return 0
    fi
    if ! owo_ctl_socket_is_safe "$socket_path"; then
        printf '%s\n' "owo_ptyd_session_create: refusing unsafe control socket: $socket_path" >&2
        return 1
    fi
    local payload
    payload="$(python3 -c 'import json,sys; print(json.dumps({"title":sys.argv[1],"cwd":sys.argv[2],"program":sys.argv[3],"args":json.loads(sys.argv[4])}))' "$title" "$work_dir" "$program" "$args_json")" || return 1
    OWO_CTL_SOCK="$socket_path" "$cli_bin" ptyd session_create --json "$payload"
}
