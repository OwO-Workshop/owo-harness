# Shell aliases and small functions for every machine.
# ~/.zshrc sources this file - INSTALL.md adds the line.
# These are suggestions: keep the ones you like, drop the rest. Keep caffeine - the system dashboard needs it.

# Switch the gh CLI between GitHub accounts: `ghs <login>`
ghs() { gh auth switch --user "$1"; }

# The system dashboard - it keeps the machine awake while it's open (tools/system-tui)
alias caffeine='system-tui'

# ----------------------- YOUR ALIASES -----------------------
# <what it does>
# alias <name>='<command>'
