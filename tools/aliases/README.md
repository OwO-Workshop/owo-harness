# Aliases

`~/.zshrc` sources `aliases.zsh` on every machine, so one edit to it changes them all. Then it sources `~/context/extensions/aliases.zsh`, so your own aliases, and `unalias` lines for shipped ones, win.

Turning shipped aliases off is step 7 (Make it yours) of `~/context/harness/INSTALL.md`. Adding your own is Add your own in `~/context/harness/guides/extensions.md`.

## Install

    for line in 'source ~/context/harness/tools/aliases/aliases.zsh' '[[ -f ~/context/extensions/aliases.zsh ]] && source ~/context/extensions/aliases.zsh'; do grep -qxF "$line" ~/.zshrc || echo "$line" >> ~/.zshrc; done

Done when `type ghs` in a new shell prints a function.

## Uninstall

Delete both lines the install added to `~/.zshrc`. Done when `type ghs` in a new shell finds nothing.
