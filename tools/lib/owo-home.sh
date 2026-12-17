#!/bin/bash
# Shared $OWO_HOME path-resolution helper (RULE-027).
# Dual-compatible with macOS Bash 3.2 and Zsh (never uses zsh's $path variable).
# Sourcing this file defines resolve_owo_home, owo_home_rel_to_home, and owo_bin, and exports OWO_HOME.

_owo_strip_trailing_slashes() {
    local candidate="$1"
    while [ "${#candidate}" -gt 1 ] && [ "${candidate%"/"}" != "$candidate" ]; do
        candidate="${candidate%/}"
    done
    printf '%s' "$candidate"
}

# Resolves the harness home directory using the 4-step precedence contract:
# 1. Explicit non-empty $OWO_HOME (with trailing slashes stripped)
# 2. $HOME/.owo if it exists (directory or symlink)
# 3. $HOME/context if it exists (legacy backwards-compatible fallback)
# 4. $HOME/.owo (fresh install default)
resolve_owo_home() {
    if [ -n "${OWO_HOME:-}" ]; then
        _owo_strip_trailing_slashes "$OWO_HOME"
        return 0
    fi
    if [ -z "${HOME:-}" ]; then
        echo "owo-home: HOME is not set and OWO_HOME is unset" >&2
        return 1
    fi
    local home_dir home_prefix
    home_dir="$(_owo_strip_trailing_slashes "$HOME")"
    home_prefix="$home_dir"
    [ "$home_prefix" = "/" ] && home_prefix=""
    if [ -e "$home_prefix/.owo" ] || [ -L "$home_prefix/.owo" ]; then
        printf '%s' "$home_prefix/.owo"
        return 0
    fi
    if [ -e "$home_prefix/context" ] || [ -L "$home_prefix/context" ]; then
        printf '%s' "$home_prefix/context"
        return 0
    fi
    printf '%s' "$home_prefix/.owo"
}

# Prints the given path (or resolved $OWO_HOME) relative to $HOME, e.g. ".owo" or "context".
# Exits non-zero if HOME is unset, the path is outside $HOME, or it contains ".", "..", or empty segments.
owo_home_rel_to_home() {
    if [ -z "${HOME:-}" ]; then
        echo "owo-home: HOME is not set" >&2
        return 1
    fi
    local target_dir
    if [ "$#" -ge 1 ]; then
        target_dir="$1"
    else
        target_dir="$(resolve_owo_home)" || return 1
    fi
    local home_dir relative_path
    home_dir="$(_owo_strip_trailing_slashes "$HOME")"
    target_dir="$(_owo_strip_trailing_slashes "$target_dir")"
    if [ "$home_dir" = "/" ]; then
        case "$target_dir" in
            /*)
                if [ "$target_dir" = "/" ]; then
                    echo "owo-home: $target_dir is not inside HOME ($home_dir)" >&2
                    return 1
                fi
                relative_path="${target_dir#/}"
                ;;
            *)
                echo "owo-home: $target_dir is not inside HOME ($home_dir)" >&2
                return 1
                ;;
        esac
    else
        case "$target_dir" in
            "$home_dir"/*)
                relative_path="${target_dir#"$home_dir"/}"
                ;;
            *)
                echo "owo-home: $target_dir is not inside HOME ($home_dir)" >&2
                return 1
                ;;
        esac
    fi
    case "/$relative_path/" in
        *"//"* | *"/./"* | *"/../"*)
            echo "owo-home: $target_dir contains invalid path segments" >&2
            return 1
            ;;
    esac
    printf '%s' "$relative_path"
}

# Resolves the v2 `owo` CLI binary in non-login and interactive shells:
# 1. Explicit $OWO_BIN override (fails closed if set but empty or non-executable)
# 2. $OWO_HOME/global/releases/current/bin/owo
# 3. $OWO_HOME/global/releases/current/owo
# 4. $HOME/.local/bin/owo
# 5. `owo` on PATH (ignoring shell functions and aliases)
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
        owo_root="$(_owo_strip_trailing_slashes "$OWO_HOME")"
    else
        owo_root="$(resolve_owo_home 2>/dev/null || true)"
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
        local home_dir
        home_dir="$(_owo_strip_trailing_slashes "$HOME")"
        [ "$home_dir" = "/" ] && home_dir=""
        candidate="$home_dir/.local/bin/owo"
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
        [ -n "$dir" ] || continue
        dir="$(_owo_strip_trailing_slashes "$dir")"
        [ "$dir" = "/" ] && dir=""
        candidate="$dir/owo"
        if [ -f "$candidate" ] && [ -x "$candidate" ]; then
            printf '%s' "$candidate"
            return 0
        fi
    done
    return 1
}

if [ "${_OWO_HOME_LIB_ONLY:-0}" != "1" ]; then
    OWO_HOME="$(resolve_owo_home)" || return 1 2>/dev/null || exit 1
    export OWO_HOME
fi
