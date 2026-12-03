#!/bin/bash
# Shared $OWO_HOME path-resolution helper (RULE-027).
# Dual-compatible with macOS Bash 3.2 and Zsh (never uses zsh's $path variable).
# Sourcing this file defines resolve_owo_home and owo_home_rel_to_home, and exports OWO_HOME.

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
    local home_dir
    home_dir="$(_owo_strip_trailing_slashes "$HOME")"
    if [ -e "$home_dir/.owo" ] || [ -L "$home_dir/.owo" ]; then
        printf '%s' "$home_dir/.owo"
        return 0
    fi
    if [ -e "$home_dir/context" ] || [ -L "$home_dir/context" ]; then
        printf '%s' "$home_dir/context"
        return 0
    fi
    printf '%s' "$home_dir/.owo"
}

# Prints the given path (or resolved $OWO_HOME) relative to $HOME, e.g. ".owo" or "context".
# Exits non-zero if HOME is unset or the path is not strictly inside $HOME.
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
    local home_dir
    home_dir="$(_owo_strip_trailing_slashes "$HOME")"
    target_dir="$(_owo_strip_trailing_slashes "$target_dir")"
    case "$target_dir" in
        "$home_dir"/*)
            printf '%s' "${target_dir#"$home_dir"/}"
            return 0
            ;;
        *)
            echo "owo-home: $target_dir is not inside HOME ($home_dir)" >&2
            return 1
            ;;
    esac
}

OWO_HOME="$(resolve_owo_home)" || return 1 2>/dev/null || exit 1
export OWO_HOME
