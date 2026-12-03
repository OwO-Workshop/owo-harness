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
    _owo_dir="$(cd -P "$(dirname "$_owo_script")" && pwd)"
    _owo_script="$(readlink "$_owo_script")"
    case "$_owo_script" in /*) ;; *) _owo_script="$_owo_dir/$_owo_script" ;; esac
done
. "$(cd -P "$(dirname "$_owo_script")/.." && pwd)/lib/owo-home.sh"
unset _owo_script _owo_dir

# The system dashboard (tools/system-tui) - it keeps the machine awake while it's open
alias caffeine='system-tui'

# Start a chat or a ticket from a terminal - the same scripts the macro keys run (tools/macros)
alias new-chat='"$OWO_HOME/harness/tools/macros/new-chat.sh"'
alias new-ticket='"$OWO_HOME/harness/tools/macros/new-ticket.sh"'

# Reopen the newest artifact, or `artifact list` and `artifact <number>` for an older one (tools/artifact)
alias artifact='"$OWO_HOME/harness/tools/artifact/artifact.sh"'
