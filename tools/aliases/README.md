# Aliases

`aliases.zsh` holds the shell aliases and small functions every machine gets. `~/.zshrc` sources it, so one file changes them everywhere.

## Install

    grep -qxF 'source ~/context/harness/tools/aliases/aliases.zsh' ~/.zshrc || echo 'source ~/context/harness/tools/aliases/aliases.zsh' >> ~/.zshrc

Check: open a new shell and run `type ghs`.

## Add one

- One line, with a comment above it saying what it does.
- An alias wraps a command that already exists. Anything with logic becomes a function here, or a script in its own `tools/` folder once it outgrows a few lines.
- Machine-specific aliases (box names, local paths) stay in `~/.zshrc`, below the `source` line.
