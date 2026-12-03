# OwO Harness

A base harness for any coding agent, part of **The OwO Line**: the rules every agent follows, the programming and voice guides, the skills and the tools.

```mermaid
%%{init: {"flowchart": {"curve": "basis"}}}%%
flowchart TB
    extensions("<b>your extensions</b><br/>skills, hooks, rules, voice<br/>$OWO_HOME/extensions/")
    harness("<b>this harness</b><br/>rules, guides, skills, tools, packs<br/>$OWO_HOME/harness/")
    coding("<b>your coding harness</b><br/>the agent that runs the work")
    extensions -- "sits on" --> harness
    harness -- "sits on" --> coding
    classDef yellowSticky fill:#FFF1A8,stroke:#E0C200,stroke-width:1px,color:#1F1F1F
    classDef blueSticky fill:#CFE8FF,stroke:#6AA8E0,stroke-width:1px,color:#1F1F1F
    classDef greenSticky fill:#D4F5D0,stroke:#7CC47A,stroke-width:1px,color:#1F1F1F
    class extensions yellowSticky
    class harness blueSticky
    class coding greenSticky
```

Each layer sits on the one below it: this harness is a soft layer over your coding harness, and your own extensions sit on top.

It's cloned to `$OWO_HOME/harness/` (`$OWO_HOME` defaults to `~/.owo`, and automatically falls back to `~/context` on existing installs when unset and `~/.owo` is absent). This machine's own data sits beside it in `$OWO_HOME/`, outside this repo - `INSTALL.md` maps the layout.

## Install

Tell your agent:

    Install the harness from https://github.com/OwO-Workshop/owo-harness

It clones the repo and follows `INSTALL.md`. It asks you one thing: back up and wipe your old agent context first, or install over it.

## What's here

- `INSTALL.md` - what your agent runs to set up a machine. The only file that names a harness.
- `rules/AGENTS.md` - the rules every agent loads, and a map of everything else.
- `guides/` - programming, voice, and extensions: the skill packs this harness installs, and your own skills, hooks and rules.
- `skills/` - the skills this harness ships.
- `extensions/suggested/` - apps worth having beside the harness. Suggestions only; nothing installs them. Not `$OWO_HOME/extensions/`, the machine's own.
- `templates/` - blanks a machine fills in: the credentials index, and the extensions folder.
- `tools/` - small tools every machine gets.

## License and governance

Licensed under the [MIT License](LICENSE). See [CONTRIBUTING.md](CONTRIBUTING.md) for how to contribute (No CLA, Inbound = Outbound), [SECURITY.md](SECURITY.md) for reporting vulnerabilities, and [TRADEMARK.md](TRADEMARK.md) for naming and brand guidelines.
