# Aliases

`~/.zshrc` sources `aliases.zsh` on every machine, so one edit to it changes them all.

Which aliases to keep, and where your own go, is in INSTALL.md's "Make it yours".

## Install

    grep -qxF 'source ~/context/harness/tools/aliases/aliases.zsh' ~/.zshrc || echo 'source ~/context/harness/tools/aliases/aliases.zsh' >> ~/.zshrc

Done when `type ghs` in a new shell prints a function.

## Uninstall

Delete the `source ~/context/harness/tools/aliases/aliases.zsh` line from `~/.zshrc`. Done when `type ghs` in a new shell finds nothing.
