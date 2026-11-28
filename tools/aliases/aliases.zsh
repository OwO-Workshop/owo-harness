# Shell aliases and small functions for every machine.
# ~/.zshrc sources this file - INSTALL.md adds the line.
# Which to keep, and where your own go: ~/context/harness/INSTALL.md, "7. Make it yours".

# Switch the gh CLI between GitHub accounts: `ghs <login>`
ghs() { gh auth switch --user "$1"; }

# The system dashboard (tools/system-tui) - it keeps the machine awake while it's open
alias caffeine='system-tui'

# ----------------------- YOUR ALIASES -----------------------
# <what it does>
# alias <name>='<command>'
