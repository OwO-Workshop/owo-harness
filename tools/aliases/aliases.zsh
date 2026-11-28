# Shell aliases and small functions for every machine.
# ~/.zshrc sources this file - INSTALL.md adds the line.
# Which to keep, and where your own go: ~/context/harness/INSTALL.md, "7. Make it yours".

# Switch the gh CLI between GitHub accounts: `ghs <login>`
ghs() { gh auth switch --user "$1"; }

# The system dashboard (tools/system-tui) - it keeps the machine awake while it's open
alias caffeine='system-tui'

# Start a chat or a ticket from a terminal - the same scripts the macro keys run (tools/macros)
alias new-chat='~/context/harness/tools/macros/new-chat.sh'
alias new-ticket='~/context/harness/tools/macros/new-ticket.sh'

# ----------------------- YOUR ALIASES -----------------------
# <what it does>
# alias <name>='<command>'
