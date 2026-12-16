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

# OwO v2 One-CLI routes over owod.sock (via shared owo_bin lookup) with local harness fallbacks.
_owo_cli="$(owo_bin 2>/dev/null || true)"
if [ -n "$_owo_cli" ]; then
    _owo_cli_q="$(printf '%q' "$_owo_cli")"
    alias caffeine="$_owo_cli_q mux caffeine"
    alias monitor="$_owo_cli_q harness monitor_snapshot"
    alias new-chat="$_owo_cli_q harness new_chat"
    alias new-ticket="$_owo_cli_q harness new_ticket"
    alias artifact="$_owo_cli_q harness artifact"
else
    alias caffeine='owo-monitor'
    alias monitor='owo-monitor'
    alias new-chat='"$OWO_HOME/harness/tools/macros/new-chat.sh"'
    alias new-ticket='"$OWO_HOME/harness/tools/macros/new-ticket.sh"'
    alias artifact='"$OWO_HOME/harness/tools/artifact/artifact.sh"'
fi
unset _owo_cli _owo_cli_q
