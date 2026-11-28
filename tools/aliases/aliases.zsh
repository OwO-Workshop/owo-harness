# Shell aliases and small functions for every machine.
# ~/.zshrc sources this file - INSTALL.md adds the line.
# Turn one off, or add your own, in ~/context/extensions/aliases.zsh - this clone is pull-only.

# Switch the gh CLI between GitHub accounts: `ghs <login>`
ghs() { gh auth switch --user "$1"; }

# The system dashboard (tools/system-tui) - it keeps the machine awake while it's open
alias caffeine='system-tui'

# Start a chat or a ticket from a terminal - the same scripts the macro keys run (tools/macros)
alias new-chat='~/context/harness/tools/macros/new-chat.sh'
alias new-ticket='~/context/harness/tools/macros/new-ticket.sh'

# Reopen the newest artifact, or `artifact list` and `artifact <number>` for an older one (tools/artifact)
alias artifact='~/context/harness/tools/artifact/artifact.sh'
