# Tools

Small, common tools every machine gets. Each folder holds one tool and a README: what it does, how to build it, how to install it, and a check. Look here before writing something new, and add a tool once a pattern comes up twice.

| Folder | What it is |
|--------|------------|
| `access/` | The rules for scoped key-access scripts, which live in `~/context/access/` |
| `aliases/` | Shell aliases and small functions, sourced from `~/.zshrc` |
| `clean-slate/` | Backs up and wipes the paths you pass it, so a machine can start clean |
| `macros/` | Key-bound macros: make a ticket, start a chat, close a window |
| `statusline/` | A spec for the agent's status line: model, context, usage limits and pace |
| `system-tui/` | A terminal dashboard for the machine and its agent sessions |

The tools that need this machine's settings - which agent to run, where its session logs are - read them from `~/context/machine.env`, which INSTALL.md writes. Nothing machine-only lives in this repo.

## A good tool

- Does one thing, and its name says what.
- Follows the stack in `~/context/harness/guides/programming.md`: Bash for easy, Python for hard, Rust for anything compiled. Standard library first, every version pinned.
- Ships a README with build, install and a check.
