# shellcheck shell=bash
# Shell aliases for every machine (Bash 3.2+ and Zsh compatible).
# ~/.zshrc or ~/.bashrc sources this file - INSTALL.md adds the line.
# Turn one off, or add your own, in $OWO_HOME/extensions/aliases.zsh - this clone is pull-only.

if [ -n "${BASH_VERSION:-}" ]; then
    _owo_script="${BASH_SOURCE[0]}"
elif [ -n "${ZSH_VERSION:-}" ]; then
    # eval keeps Zsh parameter expansion syntax hidden from bash -n
    eval '_owo_script="${(%):-%x}"'
else
    _owo_script="$0"
fi
while [ -L "$_owo_script" ]; do
    _owo_dir="$(CDPATH='' cd -P -- "$(dirname -- "$_owo_script")" >/dev/null && pwd)" || {
        unset _owo_script _owo_dir
        return 1 2>/dev/null || exit 1
    }
    _owo_script="$(readlink -- "$_owo_script")" || {
        unset _owo_script _owo_dir
        return 1 2>/dev/null || exit 1
    }
    case "$_owo_script" in /*) ;; *) _owo_script="$_owo_dir/$_owo_script" ;; esac
done
_owo_tools_dir="$(CDPATH='' cd -P -- "$(dirname -- "$_owo_script")/.." >/dev/null && pwd)" || {
    unset _owo_script _owo_dir _owo_tools_dir
    return 1 2>/dev/null || exit 1
}
. "$_owo_tools_dir/lib/owo-home.sh" || {
    unset _owo_script _owo_dir _owo_tools_dir
    return 1 2>/dev/null || exit 1
}
unset _owo_script _owo_dir _owo_tools_dir

# Invokes the v2 `owo` CLI resolved dynamically via shared owo_bin().
_owo_run() {
    local cli_bin
    cli_bin="$(owo_bin)" || {
        printf '%s\n' "owo: CLI not found" >&2
        return 1
    }
    "$cli_bin" "$@"
}

# Sets OwO Mux caffeine via v2 `owo mux caffeine`, defaulting to `--mode Always` when invoked bare.
_owo_caffeine() {
    if [ "$#" -eq 0 ]; then
        _owo_run mux caffeine --mode Always
    else
        _owo_run mux caffeine "$@"
    fi
}

# Runs the interactive OwO Monitor binary when installed, falling back to `owo harness monitor_snapshot`.
_owo_monitor() {
    local candidate=""
    if [ -n "${OWO_MONITOR_BIN:-}" ] && [ -f "$OWO_MONITOR_BIN" ] && [ -x "$OWO_MONITOR_BIN" ]; then
        "$OWO_MONITOR_BIN" "$@"
        return $?
    fi
    for candidate in \
        "/opt/homebrew/opt/owo-monitor/libexec/owo-monitor" \
        "/usr/local/opt/owo-monitor/libexec/owo-monitor" \
        "${OWO_HOME:-}/harness/tools/monitor/target/release/owo-monitor"; do
        if [ -f "$candidate" ] && [ -x "$candidate" ]; then
            "$candidate" "$@"
            return $?
        fi
    done
    if command -v owo-monitor >/dev/null 2>&1; then
        owo-monitor "$@"
        return $?
    fi
    _owo_run harness monitor_snapshot "$@"
}

# OwO v2 One-CLI routes over owod.sock (via shared owo_bin lookup) with local harness fallbacks.
if owo_bin >/dev/null 2>&1; then
    alias caffeine='_owo_caffeine'
    alias monitor='_owo_monitor'
    alias new-chat='_owo_run harness new_chat'
    alias new-ticket='_owo_run harness new_ticket'
    alias artifact='_owo_run harness artifact'
else
    alias caffeine='_owo_monitor'
    alias monitor='_owo_monitor'
    alias new-chat='"$OWO_HOME/harness/tools/macros/new-chat.sh"'
    alias new-ticket='"$OWO_HOME/harness/tools/macros/new-ticket.sh"'
    alias artifact='"$OWO_HOME/harness/tools/artifact/artifact.sh"'
fi
