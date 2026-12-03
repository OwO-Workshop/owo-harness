#!/bin/bash
# Shared fail-closed OwO Mux CLI and control socket helpers (RULE-027).
# Compatible with macOS Bash 3.2, Linux Bash, and Zsh.

_owo_mux_file_mode() {
    stat -c '%a' -- "$1" 2>/dev/null || stat -f '%Lp' -- "$1" 2>/dev/null || true
}

_owo_mux_file_uid() {
    stat -c '%u' -- "$1" 2>/dev/null || stat -f '%u' -- "$1" 2>/dev/null || true
}

# Resolves the owo-mux binary: explicit OWO_MUX_BIN override, PATH lookup, or standard macOS install locations
# (so macOS hotkey launchers running with minimal /usr/bin:/bin PATH still find owo-mux).
owo_mux_bin() {
    if [ "${OWO_MUX_BIN+set}" = "set" ]; then
        if [ -n "$OWO_MUX_BIN" ] && [ -f "$OWO_MUX_BIN" ] && [ -x "$OWO_MUX_BIN" ]; then
            printf '%s' "$OWO_MUX_BIN"
            return 0
        fi
        return 1
    fi
    local resolved
    resolved="$(command -v owo-mux 2>/dev/null || true)"
    if [ -n "$resolved" ]; then
        printf '%s' "$resolved"
        return 0
    fi
    local candidate
    if [ -n "${HOME:-}" ]; then
        for candidate in \
            "$HOME/.local/bin/owo-mux" \
            "$HOME/.cargo/bin/owo-mux" \
            "$HOME/Applications/OwO Mux.app/Contents/MacOS/owo-mux"; do
            if [ -f "$candidate" ] && [ -x "$candidate" ]; then
                printf '%s' "$candidate"
                return 0
            fi
        done
    fi
    for candidate in \
        "/opt/homebrew/bin/owo-mux" \
        "/usr/local/bin/owo-mux" \
        "/Applications/OwO Mux.app/Contents/MacOS/owo-mux"; do
        if [ -f "$candidate" ] && [ -x "$candidate" ]; then
            printf '%s' "$candidate"
            return 0
        fi
    done
    return 1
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
    local home_dir="$HOME"
    while [ "${#home_dir}" -gt 1 ] && [ "${home_dir%"/"}" != "$home_dir" ]; do
        home_dir="${home_dir%/}"
    done
    if [ "$home_dir" = "/" ]; then
        printf '/Library/Application Support/owo-mux/control.sock'
    else
        printf '%s/Library/Application Support/owo-mux/control.sock' "$home_dir"
    fi
}

# True when the path is an absolute, non-symlink, user-only (no group/other bits) Unix domain socket
# inside a safe, non-symlink directory with no non-root symlink or unsticky writable ancestors.
owo_mux_socket_is_safe() {
    local socket_path="${1:-}"
    case "$socket_path" in
        /*) ;;
        *) return 1 ;;
    esac
    case "$socket_path" in
        *[[:cntrl:]]*) return 1 ;;
    esac
    case "/$socket_path/" in
        *"/../"* | *"/./"*) return 1 ;;
    esac
    # Check non-symlink before stat-following tests (-S, -O).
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
    # Use explicit base-8 literals (8#...) so permission masks stay octal in both Bash and Zsh.
    if [ $(( (8#$parent_mode) & 8#22 )) -ne 0 ]; then
        return 1
    fi
    if [ $(( (8#$sock_mode) & 8#77 )) -ne 0 ]; then
        return 1
    fi

    # Walk ancestor directories above parent_dir; reject non-root symlinks and unsticky writable dirs.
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

# True when a local (non-SSH) session has both the owo-mux CLI and a verified local control socket.
can_use_owo_mux() {
    if [ -n "${SSH_CONNECTION:-}${SSH_CLIENT:-}${SSH_TTY:-}" ]; then
        return 1
    fi
    owo_mux_bin >/dev/null || return 1
    local socket_path
    socket_path="$(owo_mux_socket_path)" || return 1
    owo_mux_socket_is_safe "$socket_path"
}
