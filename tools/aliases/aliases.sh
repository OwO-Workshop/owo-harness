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

# OwO Monitor (tools/monitor) - keeps the machine awake while open
alias caffeine='owo-monitor'
alias monitor='owo-monitor'
# Alias legacy system-tui only once owo-monitor is installed so pre-upgrade installs keep working
if command -v owo-monitor >/dev/null 2>&1; then
    alias system-tui='owo-monitor'
fi

# Start a chat or a ticket from a terminal - the same scripts the macro keys run (tools/macros)
alias new-chat='"$OWO_HOME/harness/tools/macros/new-chat.sh"'
alias new-ticket='"$OWO_HOME/harness/tools/macros/new-ticket.sh"'

# Reopen the newest artifact, or `artifact list` and `artifact <number>` for an older one (tools/artifact)
alias artifact='"$OWO_HOME/harness/tools/artifact/artifact.sh"'
