# Shell aliases for every machine.
# ~/.zshrc sources this file - INSTALL.md adds the line.
# Turn one off, or add your own, in $OWO_HOME/extensions/aliases.zsh - this clone is pull-only.

source "${${(%):-%x}:A:h}/../lib/owo-home.sh"

# The system dashboard (tools/system-tui) - it keeps the machine awake while it's open
alias caffeine='system-tui'

# Start a chat or a ticket from a terminal - the same scripts the macro keys run (tools/macros)
alias new-chat='"$OWO_HOME/harness/tools/macros/new-chat.sh"'
alias new-ticket='"$OWO_HOME/harness/tools/macros/new-ticket.sh"'

# Reopen the newest artifact, or `artifact list` and `artifact <number>` for an older one (tools/artifact)
alias artifact='"$OWO_HOME/harness/tools/artifact/artifact.sh"'
