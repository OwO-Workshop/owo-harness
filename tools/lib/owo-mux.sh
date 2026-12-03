#!/bin/bash
# Shared fail-closed OwO Mux control socket resolution and validation helpers (RULE-027).
# Compatible with macOS Bash 3.2 and Linux Bash.

_owo_mux_strip_trailing_slashes() {
    local candidate="$1"
    while [ "${#candidate}" -gt 1 ] && [ "${candidate%"/"}" != "$candidate" ]; do
        candidate="${candidate%/}"
    done
    printf '%s' "$candidate"
}

_owo_mux_file_mode() {
    stat -c '%a' -- "$1" 2>/dev/null || stat -f '%Lp' -- "$1" 2>/dev/null || true
}

# Prints the active OwO Mux Unix control socket path: OWO_MUX_SOCKET override or the macOS default.
owo_mux_socket_path() {
    if [ -n "${OWO_MUX_SOCKET:-}" ]; then
        printf '%s' "$OWO_MUX_SOCKET"
        return 0
    fi
    if [ -z "${HOME:-}" ]; then
        return 1
    fi
    local home_dir
    home_dir="$(_owo_mux_strip_trailing_slashes "$HOME")"
    if [ "$home_dir" = "/" ]; then
        printf '/Library/Application Support/owo-mux/control.sock'
    else
        printf '%s/Library/Application Support/owo-mux/control.sock' "$home_dir"
    fi
}

# True when the path is an absolute, non-symlink, user-owned 0600 Unix domain socket inside a safe directory.
owo_mux_socket_is_safe() {
    local socket_path="${1:-}"
    case "$socket_path" in
        /*) ;;
        *) return 1 ;;
    esac
    case "$socket_path" in
        *$'\n'* | *$'\r'*) return 1 ;;
    esac
    case "/$socket_path/" in
        *"/../"* | *"/./"*) return 1 ;;
    esac
    [ -S "$socket_path" ] || return 1
    [ ! -L "$socket_path" ] || return 1
    [ -O "$socket_path" ] || return 1

    local parent_dir
    parent_dir="$(dirname -- "$socket_path")"
    [ -d "$parent_dir" ] || return 1
    [ ! -L "$parent_dir" ] || return 1
    [ -O "$parent_dir" ] || return 1

    local parent_mode sock_mode
    parent_mode="$(_owo_mux_file_mode "$parent_dir")"
    sock_mode="$(_owo_mux_file_mode "$socket_path")"
    case "$parent_mode" in '' | *[!0-7]*) return 1 ;; esac
    case "$sock_mode" in '' | *[!0-7]*) return 1 ;; esac
    # Reject group/world-writable parent directory and group/world-accessible socket (policies/security.md).
    if [ $(( (8#$parent_mode) & 022 )) -ne 0 ]; then
        return 1
    fi
    if [ $(( (8#$sock_mode) & 077 )) -ne 0 ]; then
        return 1
    fi
    return 0
}

# True when a local (non-SSH) session has both the owo-mux CLI and a verified local control socket.
can_use_owo_mux() {
    if [ -n "${SSH_CONNECTION:-}${SSH_CLIENT:-}${SSH_TTY:-}" ]; then
        return 1
    fi
    command -v owo-mux >/dev/null 2>&1 || return 1
    local socket_path
    socket_path="$(owo_mux_socket_path)" || return 1
    owo_mux_socket_is_safe "$socket_path"
}
