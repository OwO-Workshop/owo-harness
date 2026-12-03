# Backwards-compatible Zsh shim for existing ~/.zshrc installs.
# Portable Bash/Zsh alias definitions live in aliases.sh beside this file.

source "${${(%):-%x}:A:h}/aliases.sh"
