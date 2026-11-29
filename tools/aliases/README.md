# Aliases

`~/.zshrc` sources `aliases.zsh` on every machine, so one edit to it changes them all. Then it sources `~/context/extensions/aliases.zsh`, so your own aliases, and `unalias` lines for shipped ones, win.

Turn a shipped alias off, or add your own, in `~/context/extensions/aliases.zsh` - see Your extensions in `~/context/harness/guides/extensions.md`.

## Install

    for line in 'source ~/context/harness/tools/aliases/aliases.zsh' '[[ -f ~/context/extensions/aliases.zsh ]] && source ~/context/extensions/aliases.zsh'; do grep -qxF "$line" ~/.zshrc || echo "$line" >> ~/.zshrc; done

Done when `type artifact` in a new shell prints an alias.

## Uninstall

Delete both lines the install added to `~/.zshrc`. Done when `type artifact` in a new shell finds nothing.
