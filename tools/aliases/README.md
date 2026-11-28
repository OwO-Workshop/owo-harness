# Aliases

`aliases.zsh` holds the shell aliases and small functions every machine gets. `~/.zshrc` sources it, so one file changes them everywhere.

## Install

    grep -qxF 'source ~/context/harness/tools/aliases/aliases.zsh' ~/.zshrc || echo 'source ~/context/harness/tools/aliases/aliases.zsh' >> ~/.zshrc

Check: open a new shell and run `type ghs`.
