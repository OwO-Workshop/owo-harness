# Shell aliases and small functions for every machine.
# ~/.zshrc sources this file - INSTALL.md adds the line.
# Suggestions, all optional except caffeine - the system dashboard needs it.

# Switch the gh CLI between GitHub accounts: `ghs <login>`
ghs() { gh auth switch --user "$1"; }

# The system dashboard (tools/system-tui) - it keeps the machine awake while it's open
alias caffeine='system-tui'

# ----------------------- YOUR ALIASES -----------------------
# <what it does>
# alias <name>='<command>'
