# Tools

Small, common tools every machine gets. Each folder holds one tool and a README: what it does, how to build it, how to install it, and a check. Look here before writing something new, and add a tool once a pattern comes up twice.

| Folder | What it is |
|--------|------------|
| `access/` | Scoped key-access scripts - the worked example below |
| `aliases/` | Shell aliases and small functions, sourced from `~/.zshrc` |
| `macros/` | Key-bound macros: make a ticket, start a chat, close a window |
| `statusline/` | A spec for the agent's status line: model, context, usage limits and pace |
| `system-tui/` | A terminal dashboard for the machine and its agent sessions |

## A good tool

- Does one thing, and its name says what.
- Follows the stack in `~/context/programming-guide.md`: Bash for easy, Python for hard, Rust for anything compiled. Standard library first, every version pinned.
- Ships a README with build, install and a check.

## Example: scoped key access

Agents never see a key. `access/` holds one script per access pattern instead:

- It loads its key from AWS or a file, makes only the calls its name says, and never prints or logs the key.
- Its name is the system and the access: `<system>-<read|write>-<what>`.
- Its first comment says what it reaches and what it can't do.
