# Aliases

`aliases.zsh` holds the shell aliases and small functions every machine gets. `~/.zshrc` sources it, so one file changes them everywhere.

They're suggestions: keep the ones you like and drop the rest. Keep `caffeine` - the system dashboard needs it.

## Install

    grep -qxF 'source ~/context/harness/tools/aliases/aliases.zsh' ~/.zshrc || echo 'source ~/context/harness/tools/aliases/aliases.zsh' >> ~/.zshrc

Check: open a new shell and run `type ghs`.
