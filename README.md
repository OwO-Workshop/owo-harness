# const-decimals-harness

A base harness for any coding agent: the rules every agent follows, the programming and voice guides, the skills and the tools.

```
┌──────────────────────────────────────────────────────────────┐
│  your extensions      skills, hooks, rules, voice            │  ~/context/extensions/
├──────────────────────────────────────────────────────────────┤
│  this harness         rules, guides, skills, tools, packs    │  ~/context/harness/
├──────────────────────────────────────────────────────────────┤
│  your coding harness  the agent that runs the work           │
└──────────────────────────────────────────────────────────────┘
```

Each layer sits on the one below it: this harness is a soft layer over your coding harness, and your own extensions sit on top, outside this repo.

It's cloned to `~/context/harness/`. This machine's own data sits beside it in `~/context/`, outside git - `INSTALL.md` maps the layout.

## What's here

- `INSTALL.md` - set up a machine, optionally after wiping old agent context. The only file that names a harness.
- `rules/AGENTS.md` - the rules every agent loads, and a map of everything else.
- `guides/` - programming, voice, and extensions: the skill packs this harness installs, and your own skills, hooks and rules.
- `skills/` - the skills this harness ships.
- `suggested-extensions/` - apps worth having beside the harness. Suggestions only; nothing installs them.
- `templates/` - blanks a machine fills in: the credentials index, and the extensions folder.
- `tools/` - small tools every machine gets.
