# Aliases

`~/.zshrc` sources `aliases.zsh` on every machine, so one edit to it changes them all. Then it sources `$OWO_HOME/extensions/aliases.zsh`, so your own aliases, and `unalias` lines for shipped ones, win.

Turn a shipped alias off, or add your own, in `$OWO_HOME/extensions/aliases.zsh` - see Your extensions in `$OWO_HOME/harness/guides/extensions.md`.

## Install

    for line in 'source "${OWO_HOME:-$([[ ! -e "$HOME/.owo" && ! -L "$HOME/.owo" && ( -e "$HOME/context" || -L "$HOME/context" ) ]] && echo "$HOME/context" || echo "$HOME/.owo")}/harness/tools/aliases/aliases.zsh"' '[[ -f "$OWO_HOME/extensions/aliases.zsh" ]] && source "$OWO_HOME/extensions/aliases.zsh"'; do grep -qxF "$line" ~/.zshrc || echo "$line" >> ~/.zshrc; done

Done when `type artifact` in a new shell prints an alias.

## Uninstall

Delete both lines the install added to `~/.zshrc`. Done when `type artifact` in a new shell finds nothing.
