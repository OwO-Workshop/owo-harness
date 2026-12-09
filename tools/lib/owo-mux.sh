#!/bin/bash
# Shared fail-closed OwO Mux CLI and control socket helpers (RULE-027).
# Compatible with macOS Bash 3.2, Linux Bash, and Zsh.

# Prints a path's octal mode bits, without following a final symlink; prints nothing when stat fails.
# BSD stat needs %Mp for the setuid/setgid/sticky digit; %Lp alone drops it and breaks the sticky-ancestor check.
_owo_mux_file_mode() {
    stat -c '%a' -- "$1" 2>/dev/null || stat -f '%Mp%Lp' -- "$1" 2>/dev/null || true
}

# Prints a path's owner UID, without following a final symlink; prints nothing when stat fails.
_owo_mux_file_uid() {
    stat -c '%u' -- "$1" 2>/dev/null || stat -f '%u' -- "$1" 2>/dev/null || true
}

# Resolves the owo-mux binary: explicit OWO_MUX_BIN override, PATH lookup, OwO Mux.app bundle, or legacy install paths
# (preferring OwO Mux.app/Contents/MacOS/owo-mux when owo-mux is retired from PATH).
# Returns 1 when none is found, or when OWO_MUX_BIN is set but is not an executable file.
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
    if [ -n "$resolved" ] && [ -f "$resolved" ] && [ -x "$resolved" ]; then
        printf '%s' "$resolved"
        return 0
    fi
    local candidate
    if [ -n "${HOME:-}" ]; then
        candidate="$HOME/Applications/OwO Mux.app/Contents/MacOS/owo-mux"
        if [ -f "$candidate" ] && [ -x "$candidate" ]; then
            printf '%s' "$candidate"
            return 0
        fi
    fi
    candidate="/Applications/OwO Mux.app/Contents/MacOS/owo-mux"
    if [ -f "$candidate" ] && [ -x "$candidate" ]; then
        printf '%s' "$candidate"
        return 0
    fi
    if [ -n "${HOME:-}" ]; then
        for candidate in \
            "$HOME/.local/bin/owo-mux" \
            "$HOME/.cargo/bin/owo-mux"; do
            if [ -f "$candidate" ] && [ -x "$candidate" ]; then
                printf '%s' "$candidate"
                return 0
            fi
        done
    fi
    for candidate in \
        "/opt/homebrew/bin/owo-mux" \
        "/usr/local/bin/owo-mux"; do
        if [ -f "$candidate" ] && [ -x "$candidate" ]; then
            printf '%s' "$candidate"
            return 0
        fi
    done
    return 1
}

# Prints the active OwO Mux Unix control socket path: OWO_MUX_SOCKET override, canonical
# ~/Library/Application Support/owo/mux/control.sock, or 1-release compat owo-mux/control.sock (Wave 4b removal).
# Returns 1 when neither OWO_MUX_SOCKET nor HOME is set.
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
    local prefix=""
    if [ "$home_dir" != "/" ]; then
        prefix="$home_dir"
    fi
    local canonical="$prefix/Library/Application Support/owo/mux/control.sock"
    local legacy="$prefix/Library/Application Support/owo-mux/control.sock"
    if [ -e "$canonical" ] || [ -L "$canonical" ]; then
        printf '%s' "$canonical"
    elif [ -e "$legacy" ] || [ -L "$legacy" ]; then
        printf '%s' "$legacy"
    else
        printf '%s' "$canonical"
    fi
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

# True when the argument is a decimal integer above zero with no leading zero.
_owo_mux_is_positive_int() {
    case "${1:-}" in
        '' | 0* | *[!0123456789]*) return 1 ;;
    esac
    return 0
}

# True when the argument is a session id owo-mux accepts: `<n>` or `session-<n>`, n a positive integer.
_owo_mux_is_valid_session_id() {
    local session_id="${1:-}"
    case "$session_id" in
        session-*) _owo_mux_is_positive_int "${session_id#session-}" ;;
        *) _owo_mux_is_positive_int "$session_id" ;;
    esac
}

# True when the path passes _owo_mux_path_syntax_is_safe and is a non-symlink Unix domain socket the
# caller owns with no group/other bits, inside a caller-owned, non-symlink directory that is not
# group/other-writable, under ancestors that are root-owned symlinks, not writable by others, or sticky.
# Fails closed: any stat it cannot read rejects the path.
owo_mux_socket_is_safe() {
    local socket_path="${1:-}"
    _owo_mux_path_syntax_is_safe "$socket_path" || return 1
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

    # Another user who can rename an ancestor (writable, not sticky) or own its symlink can swap in their own socket.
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

# Runs `owo-mux ctl --socket <path> session <args>` and passes through its output and exit status.
# Returns 0 with no output when inside SSH, owo-mux is not installed, or the socket does not exist.
# Returns 1 with a stderr line, never calling owo-mux, when the socket path or socket is unsafe.
_owo_mux_ctl_session() {
    if [ -n "${SSH_CONNECTION:-}${SSH_CLIENT:-}${SSH_TTY:-}" ]; then
        return 0
    fi
    local mux_bin socket_path
    mux_bin="$(owo_mux_bin)" || return 0
    socket_path="$(owo_mux_socket_path)" || return 0
    if ! _owo_mux_path_syntax_is_safe "$socket_path"; then
        printf '%s\n' "owo-mux: unsafe control socket path" >&2
        return 1
    fi
    if [ ! -e "$socket_path" ] && [ ! -L "$socket_path" ]; then
        return 0
    fi
    if ! owo_mux_socket_is_safe "$socket_path"; then
        printf '%s\n' "owo-mux: refusing unsafe control socket: $socket_path" >&2
        return 1
    fi
    "$mux_bin" ctl --socket "$socket_path" session "$@"
}

# Parses `--id <session_id>` for helper <caller> and runs session <subcmd> --id <session_id>.
# Returns 1 with a stderr line naming <caller>, never calling owo-mux, on any other or invalid argument.
_owo_mux_ctl_session_by_id() {
    local caller="$1"
    local subcmd="$2"
    shift 2
    local session_id=""
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --id)
                [ "$#" -ge 2 ] || { printf '%s\n' "$caller: --id requires a value" >&2; return 1; }
                session_id="$2"
                shift 2
                ;;
            *)
                printf '%s\n' "$caller: unknown argument: $1" >&2
                return 1
                ;;
        esac
    done
    if ! _owo_mux_is_valid_session_id "$session_id"; then
        printf '%s\n' "$caller: --id must be a positive integer or session-<n>" >&2
        return 1
    fi
    _owo_mux_ctl_session "$subcmd" --id "$session_id"
}

# Registers or adopts a Docked External App Session and prints its JSON result (`{ "session_id": <u64> }`).
# Usage: owo_mux_register_app --title <title> [--bundle-id <id>] [--app-name <name>] [--pid <pid>] [--folder <folder>] [--adopt-session <id>]
# Needs one of --bundle-id, --app-name, --pid. Returns 1 before calling owo-mux on a missing, empty or invalid value.
owo_mux_register_app() {
    local app_title="" bundle_id="" app_name="" app_pid="" app_folder="" adopt_session=""
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --title)
                [ "$#" -ge 2 ] && [ -n "$2" ] || { printf '%s\n' "owo_mux_register_app: --title requires a non-empty value" >&2; return 1; }
                app_title="$2"
                shift 2
                ;;
            --bundle-id)
                [ "$#" -ge 2 ] && [ -n "$2" ] || { printf '%s\n' "owo_mux_register_app: --bundle-id requires a non-empty value" >&2; return 1; }
                bundle_id="$2"
                shift 2
                ;;
            --app-name)
                [ "$#" -ge 2 ] && [ -n "$2" ] || { printf '%s\n' "owo_mux_register_app: --app-name requires a non-empty value" >&2; return 1; }
                app_name="$2"
                shift 2
                ;;
            --pid)
                [ "$#" -ge 2 ] && [ -n "$2" ] || { printf '%s\n' "owo_mux_register_app: --pid requires a non-empty value" >&2; return 1; }
                app_pid="$2"
                shift 2
                ;;
            --folder)
                [ "$#" -ge 2 ] && [ -n "$2" ] || { printf '%s\n' "owo_mux_register_app: --folder requires a non-empty value" >&2; return 1; }
                app_folder="$2"
                shift 2
                ;;
            --adopt-session)
                [ "$#" -ge 2 ] && [ -n "$2" ] || { printf '%s\n' "owo_mux_register_app: --adopt-session requires a non-empty value" >&2; return 1; }
                adopt_session="$2"
                shift 2
                ;;
            *)
                printf '%s\n' "owo_mux_register_app: unknown argument: $1" >&2
                return 1
                ;;
        esac
    done
    if [ -z "$app_title" ]; then
        printf '%s\n' "owo_mux_register_app: --title is required and must be non-empty" >&2
        return 1
    fi
    if [ -z "$bundle_id" ] && [ -z "$app_name" ] && [ -z "$app_pid" ]; then
        printf '%s\n' "owo_mux_register_app: at least one of --bundle-id, --app-name, or --pid is required" >&2
        return 1
    fi
    if [ -n "$app_pid" ] && ! _owo_mux_is_positive_int "$app_pid"; then
        printf '%s\n' "owo_mux_register_app: --pid must be a positive integer" >&2
        return 1
    fi
    if [ -n "$adopt_session" ] && ! _owo_mux_is_valid_session_id "$adopt_session"; then
        printf '%s\n' "owo_mux_register_app: --adopt-session must be a positive integer or session-<n>" >&2
        return 1
    fi
    set -- register-app --title "$app_title"
    if [ -n "$bundle_id" ]; then
        set -- "$@" --bundle-id "$bundle_id"
    fi
    if [ -n "$app_name" ]; then
        set -- "$@" --app-name "$app_name"
    fi
    if [ -n "$app_pid" ]; then
        set -- "$@" --pid "$app_pid"
    fi
    if [ -n "$app_folder" ]; then
        set -- "$@" --folder "$app_folder"
    fi
    if [ -n "$adopt_session" ]; then
        set -- "$@" --adopt-session "$adopt_session"
    fi
    _owo_mux_ctl_session "$@"
}

# Updates a session's 4-state sidebar status (`running`, `needs_attention`, `error`, `stopped`) and optional subtitle.
# Usage: owo_mux_set_status --id <session_id> --status <running|needs_attention|error|stopped> [--subtitle <text>]
# Returns 1 before calling owo-mux on an invalid id or status, even when OwO Mux is absent.
owo_mux_set_status() {
    local session_id="" app_status="" app_subtitle="" has_subtitle=0
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --id)
                [ "$#" -ge 2 ] || { printf '%s\n' "owo_mux_set_status: --id requires a value" >&2; return 1; }
                session_id="$2"
                shift 2
                ;;
            --status)
                [ "$#" -ge 2 ] || { printf '%s\n' "owo_mux_set_status: --status requires a value" >&2; return 1; }
                app_status="$2"
                shift 2
                ;;
            --subtitle)
                [ "$#" -ge 2 ] || { printf '%s\n' "owo_mux_set_status: --subtitle requires a value" >&2; return 1; }
                app_subtitle="$2"
                has_subtitle=1
                shift 2
                ;;
            *)
                printf '%s\n' "owo_mux_set_status: unknown argument: $1" >&2
                return 1
                ;;
        esac
    done
    if ! _owo_mux_is_valid_session_id "$session_id"; then
        printf '%s\n' "owo_mux_set_status: --id must be a positive integer or session-<n>" >&2
        return 1
    fi
    case "$app_status" in
        running | needs_attention | error | stopped) ;;
        *)
            printf '%s\n' "owo_mux_set_status: invalid --status '$app_status' (expected running, needs_attention, error, or stopped)" >&2
            return 1
            ;;
    esac
    set -- set-status --id "$session_id" --status "$app_status"
    if [ "$has_subtitle" -eq 1 ]; then
        set -- "$@" --subtitle "$app_subtitle"
    fi
    _owo_mux_ctl_session "$@"
}

# Prints the current Center-Stage rect JSON payload for an External App Session.
# Usage: owo_mux_stage_rect --id <session_id>
owo_mux_stage_rect() {
    _owo_mux_ctl_session_by_id owo_mux_stage_rect stage-rect "$@"
}

# Releases a docked External App Session (restoring an adopted PTY tab or closing a standalone app session).
# Usage: owo_mux_release_app --id <session_id>
owo_mux_release_app() {
    _owo_mux_ctl_session_by_id owo_mux_release_app release-app "$@"
}

# Resolves the owo CLI binary: explicit OWO_BIN override, PATH lookup, or standard macOS install locations.
# Returns 1 when none is found, or when OWO_BIN is set but is not an executable file.
owo_bin() {
    if [ "${OWO_BIN+set}" = "set" ]; then
        if [ -n "$OWO_BIN" ] && [ -f "$OWO_BIN" ] && [ -x "$OWO_BIN" ]; then
            printf '%s' "$OWO_BIN"
            return 0
        fi
        return 1
    fi
    local resolved
    resolved="$(command -v owo 2>/dev/null || true)"
    if [ -n "$resolved" ] && [ -f "$resolved" ] && [ -x "$resolved" ]; then
        printf '%s' "$resolved"
        return 0
    fi
    local candidate
    if [ -n "${HOME:-}" ]; then
        for candidate in \
            "$HOME/.local/bin/owo" \
            "$HOME/.cargo/bin/owo"; do
            if [ -f "$candidate" ] && [ -x "$candidate" ]; then
                printf '%s' "$candidate"
                return 0
            fi
        done
    fi
    for candidate in \
        "/opt/homebrew/bin/owo" \
        "/usr/local/bin/owo"; do
        if [ -f "$candidate" ] && [ -x "$candidate" ]; then
            printf '%s' "$candidate"
            return 0
        fi
    done
    return 1
}

# True when the argument is a valid owo ui deep-link subpath: '/'-separated non-empty segments of
# [A-Za-z0-9_-], no segment starting with '-', at most 128 bytes.
_owo_ui_is_valid_subpath() {
    local subpath="${1:-}"
    if [ -z "$subpath" ] || [ "${#subpath}" -gt 128 ]; then
        return 1
    fi
    case "$subpath" in
        /* | */ | *//* | *[!0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_/-]*) return 1 ;;
    esac
    case "/$subpath" in
        */-*) return 1 ;;
    esac
    return 0
}

# Opens a headless owo ui surface (as an OwO Mux webview session when Mux is live, else a hardened loopback browser tab).
# Usage: owo_ui_open <surface>[/<path>] [--detach] [--json] [--browser] [--no-open] [--idle-timeout-secs <n>]
# Fails closed (returns 1 with stderr) on invalid surface, subpath, flags, or missing owo binary.
owo_ui_open() {
    local target="" opt_detach=0 opt_json=0 opt_browser=0 opt_no_open=0 idle_timeout=""
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --detach)
                opt_detach=1
                shift
                ;;
            --json)
                opt_json=1
                shift
                ;;
            --browser)
                opt_browser=1
                shift
                ;;
            --no-open)
                opt_no_open=1
                shift
                ;;
            --idle-timeout-secs)
                [ "$#" -ge 2 ] || { printf '%s\n' "owo_ui_open: --idle-timeout-secs requires a positive integer" >&2; return 1; }
                if ! _owo_mux_is_positive_int "$2"; then
                    printf '%s\n' "owo_ui_open: --idle-timeout-secs must be a positive integer" >&2
                    return 1
                fi
                idle_timeout="$2"
                shift 2
                ;;
            -*)
                printf '%s\n' "owo_ui_open: unknown option" >&2
                return 1
                ;;
            "")
                printf '%s\n' "owo_ui_open: <surface>[/<path>] must not be empty" >&2
                return 1
                ;;
            *)
                if [ -n "$target" ]; then
                    printf '%s\n' "owo_ui_open: unexpected extra argument" >&2
                    return 1
                fi
                target="$1"
                shift
                ;;
        esac
    done
    if [ -z "$target" ]; then
        printf '%s\n' "owo_ui_open: <surface>[/<path>] is required" >&2
        return 1
    fi
    local surface subpath has_subpath=0
    case "$target" in
        */*)
            surface="${target%%/*}"
            subpath="${target#*/}"
            has_subpath=1
            ;;
        *)
            surface="$target"
            subpath=""
            ;;
    esac
    case "$surface" in
        config | mux | speak | hardware | macros | maker | harness | install | approve | print) ;;
        *)
            printf '%s\n' "owo_ui_open: unknown ui surface (expected config, mux, speak, hardware, macros, maker, harness, install, approve, or print)" >&2
            return 1
            ;;
    esac
    if [ "$has_subpath" -eq 1 ] && ! _owo_ui_is_valid_subpath "$subpath"; then
        printf '%s\n' "owo_ui_open: invalid ui subpath (expected '/'-separated segments of [A-Za-z0-9_-], max 128 bytes)" >&2
        return 1
    fi
    local cli_bin
    cli_bin="$(owo_bin)" || { printf '%s\n' "owo_ui_open: owo CLI not found (install OwO-Workshop/owo-control)" >&2; return 1; }
    set -- ui "$target"
    if [ "$opt_browser" -eq 1 ]; then
        set -- "$@" --browser
    fi
    if [ "$opt_detach" -eq 1 ]; then
        set -- "$@" --detach
    fi
    if [ "$opt_no_open" -eq 1 ]; then
        set -- "$@" --no-open
    fi
    if [ "$opt_json" -eq 1 ]; then
        set -- "$@" --json
    fi
    if [ -n "$idle_timeout" ]; then
        set -- "$@" --idle-timeout-secs "$idle_timeout"
    fi
    "$cli_bin" "$@"
}
