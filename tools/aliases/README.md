# Aliases

`aliases.zsh` holds the shell aliases and small functions every machine gets. `~/.zshrc` sources it, so one edit changes them everywhere.

`caffeine` opens the system dashboard, so it stays. Which others to keep, and where your own go, is in INSTALL.md's "Make it yours".

## Install

    grep -qxF 'source ~/context/harness/tools/aliases/aliases.zsh' ~/.zshrc || echo 'source ~/context/harness/tools/aliases/aliases.zsh' >> ~/.zshrc

Done when `type ghs` in a new shell prints a function.
