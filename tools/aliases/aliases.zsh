# Shell aliases and small functions for every machine.
# ~/.zshrc sources this file - INSTALL.md adds the line, and README.md here says how to add more.

# Switch the gh CLI between GitHub accounts: `ghs <login>`
ghs() { gh auth switch --user "$1"; }

# The system dashboard - it keeps the machine awake while it's open (tools/system-tui)
alias caffeine='system-tui'
