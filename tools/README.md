# Tools

Small, common tools every machine gets. Each folder holds one tool and its README.

Look here before you write something new. Once a pattern comes up twice, add it as a tool.

| Folder | What it is |
|--------|------------|
| `secret-access/` | The rules for scoped secret access scripts, which live in `~/context/secret-access/` |
| `aliases/` | Suggested shell aliases and small functions, sourced from `~/.zshrc` - all optional except `caffeine` |
| `macros/` | Key-bound macros: make a ticket, start a chat |
| `statusline/` | A spec for the agent's status line: model, context, usage limits and pace |
| `system-tui/` | A terminal dashboard for the machine and its agent sessions |

## Machine settings

Tools read this machine's settings from `~/context/machine.env`, which INSTALL.md writes. That covers which agent to run and where its session logs live.

Keep machine-only values in that file, out of this repo.

## A good tool

- **One job:** it does one thing, and its name says what.

- **House stack:** it follows `~/context/harness/guides/programming.md`. Bash for easy, Python for hard, Rust for anything compiled. Standard library first, every version pinned.

- **A README:** what it does, how to build it, how to install it, and a check.
