# Aliases

`~/.zshrc` (zsh) or `~/.bashrc` (bash) sources `aliases.sh` on every machine, so one edit to it changes them all. Then it sources `$OWO_HOME/extensions/aliases.zsh`, so your own aliases, and `unalias` lines for shipped ones, win.

Existing `~/.zshrc` installs that still source `aliases.zsh` keep working - `aliases.zsh` is a thin backwards-compatible wrapper around `aliases.sh`.

Turn a shipped alias off, or add your own, in `$OWO_HOME/extensions/aliases.zsh` - see Your extensions in `$OWO_HOME/harness/guides/extensions.md`.

## Install

**Zsh (`~/.zshrc`, macOS or Linux):**

    grep -qE 'harness/tools/aliases/aliases\.(sh|zsh)' ~/.zshrc 2>/dev/null || echo 'source "${OWO_HOME:-$([[ ! -e "$HOME/.owo" && ! -L "$HOME/.owo" && ( -e "$HOME/context" || -L "$HOME/context" ) ]] && echo "$HOME/context" || echo "$HOME/.owo")}/harness/tools/aliases/aliases.sh"' >> ~/.zshrc
    grep -qxF '[[ -f "$OWO_HOME/extensions/aliases.zsh" ]] && source "$OWO_HOME/extensions/aliases.zsh"' ~/.zshrc 2>/dev/null || echo '[[ -f "$OWO_HOME/extensions/aliases.zsh" ]] && source "$OWO_HOME/extensions/aliases.zsh"' >> ~/.zshrc

**Bash (`~/.bashrc`, Linux or macOS):**

    grep -qE 'harness/tools/aliases/aliases\.(sh|zsh)' ~/.bashrc 2>/dev/null || echo 'source "${OWO_HOME:-$([[ ! -e "$HOME/.owo" && ! -L "$HOME/.owo" && ( -e "$HOME/context" || -L "$HOME/context" ) ]] && echo "$HOME/context" || echo "$HOME/.owo")}/harness/tools/aliases/aliases.sh"' >> ~/.bashrc
    grep -qxF '[[ -f "$OWO_HOME/extensions/aliases.zsh" ]] && source "$OWO_HOME/extensions/aliases.zsh"' ~/.bashrc 2>/dev/null || echo '[[ -f "$OWO_HOME/extensions/aliases.zsh" ]] && source "$OWO_HOME/extensions/aliases.zsh"' >> ~/.bashrc

On macOS, Bash login shells read `~/.bash_profile` instead of `~/.bashrc`; add `[[ -f ~/.bashrc ]] && source ~/.bashrc` there if needed.

Done when `type artifact` in a new shell prints an alias.

## Uninstall

Delete both lines the install added to `~/.zshrc` or `~/.bashrc`. Done when `type artifact` in a new shell finds nothing.
