# Install screens

What the agent shows the human while it runs `INSTALL.md`: the same **sticky checklist** at the top of every message, then the **cards** for the moment. Same shapes every run, so the human knows where the install stands.

## Every message

Every time you write to the human:

1. The checklist, updated.
2. The cards for this moment: a step report for each step finished since your last message, then at most one other card - the install card, a failure, or the final summary.

Rules for every block:

- Each block is its own fenced `text` code block, so its spacing holds rendered or raw.
- Lines fit in 60 columns. A command or path the human will copy sits on its own line, whole - never broken. Any other value that won't fit wraps.
- Every status is a glyph and its word, from States. An emoji goes only at the start of a block's title line.
- A card row is two spaces, a label padded to 8, two spaces, then the value. A value that wraps carries on under the value, 12 spaces in.
- Commands, paths, keys and output lines are copied exactly.
- Anything a template has no row for goes in a `Note` row, on any card.

## States

| Glyph and word | Means |
|---|---|
| `✓ done` | finished, and its check passed |
| `▸ doing` | the step you're on now |
| `· to do` | not started |
| `– skipped` | not run, on purpose - the note says why |
| `! needs you` | a **(human)** action, listed under Left for you |
| `✗ failed` | its check failed |

A check's own result is `✓ pass`, `✗ fail`, or `? unverified` for one you couldn't run.

## Checklist

```text
🧭 Install - <d> of <total> done<, <n> need you><, <f> failed>
<glyph> <word>       <step>  <step name>
                <note>
```

- One line per numbered step in `INSTALL.md`, under its own heading's name, every step every time.
- Glyph, space, word padded to 10: 12 columns. Then a space, the step number, two spaces, the name.
- A note goes under a `doing`, `needs you`, `failed` or `skipped` step only, 16 spaces in, at most 44 characters: what's happening, what's needed, or why.
- During step 0 the `doing` note says where it stands: `finding settings`, `crawling for old context`, `waiting on your reply`, `backing up`.

At step 0, on the card:

```text
🧭 Install - 0 of 9 done
▸ doing      0  Clone, ask, and optionally wipe
                waiting on your reply
· to do      1  Lay down $OWO_HOME
· to do      2  Know your harness
· to do      3  Harness wiring
· to do      4  Skill packs
· to do      5  Machine settings
· to do      6  Tools
· to do      7  Make it yours
· to do      8  Each repo
```

## Install card

Step 0's one question. Every later step runs without asking, so this card is the only one with a `Reply` row.

```text
🧭 One reply, then I install

Wipe - zipped to $OWO_HOME/backups/, then deleted
  <size, right-aligned in 6>  <path>  <table|crawl>
  Keep      <$OWO_HOME items kept>
  Stays     <your own home> - I'm running out of it
  Sessions  <harness> <id> <idle|busy> - quit or idle it

Settings - saved to $OWO_HOME/machine.env
  <KEY, padded to 25>  <value>  <(saved)|(default)>

  Reply     "wipe" - back up, wipe, then install
            "install" - install over what's here
            "<KEY> <value>" or "keep <path>" - change one
```

- A found value has no mark. `(default)` flags one you couldn't find, so the human can check it. A value that would pass 60 columns goes on its own line under its key, 8 spaces in.
- `WIPE_OLD_CONTEXT` isn't a row - it's the reply. The two keys that follow the reply show `yes on wipe, no on install`.
- No old context found? Leave out the Wipe group, and the reply is `install` or a change.
- After a change, show the card again.

```text
🧭 One reply, then I install

Wipe - zipped to ~/.owo/backups/, then deleted
   1.2G  ~/.agent-one                 table
    84M  ~/.agent-two                 table
    12M  ~/.config/agent-three        crawl
   310M  ~/.owo                       table
  Keep      credentials
  Stays     ~/.agent-one - I'm running out of it
  Sessions  agent-two 7f3a idle - quit or idle it

Settings - saved to ~/.owo/machine.env
  HARNESSES                  agent-one agent-two
  MACROS_HARNESS             agent-one
  WORKSPACE_FOLDER
        /Users/jd/Documents/workspace  (default)
  PROJECT_ROOT               code
  BRANCH_HANDLE              jd
  VOICE_SAMPLES              default  (default)
  REFERENCE_REPOS            none  (default)
  DELETE_SECOND_RULES_FILES  yes on wipe, no on install
  REPLACE_STATUS_LINE        yes on wipe, no on install

  Reply     "wipe" - back up, wipe, then install
            "install" - install over what's here
            "<KEY> <value>" or "keep <path>" - change one
```

## Step report

One per step, when its check is done. Each part of the step's Check line gets its own result, with the command (or what you asked) and the output line that proves it.

```text
✅ Step <n> done: <step name>

  Did       <what changed, and where>
  Check     <✓ pass|✗ fail|? unverified>  <check part>
                    <its output line>
  Next      step <n+1>, <step name>
```

A step that doesn't run is `⏭️ Step <n> skipped: <step name>`, with a `Why` row in place of `Did` and `Check`.

```text
✅ Step 1 done: Lay down $OWO_HOME

  Did       moved the clone to ~/.owo/harness, made the
            folders, copied both templates (cp -n kept 0)
  Check     ✓ pass  git -C ~/.owo/harness status
                    nothing to commit, working tree clean
            ✓ pass  ls ~/.owo
                    artifacts audits backups cache
                    credentials extensions harness
                    machine.env repos secret-access
            ✓ pass  ls ~/.owo/extensions
                    README.md aliases.zsh hooks rules.md
                    skills voice.md
  Next      step 2, Know your harness
```

## Failure

When a check fails or a command errors. End on `Next` when you have something to try, or `Need` when only the human can unblock it - the one time the install stops after step 0.

```text
❌ Step <n> failed: <step name>

  Ran       <the command or check part that failed>
  Output    <the exact failing line>
  Cause     <your read of it, or "unknown">
  Next      <what you'll try now>
  Need      <what you need from the human, and how>
```

```text
❌ Step 5 failed: Machine settings

  Ran       bash -c 'source ~/.owo/machine.env &&
            "${QUICK_MODEL_COMMAND[@]}" "say hi"'
  Output    bash: agent-one-quick: command not found
  Cause     QUICK_MODEL_COMMAND names a command that isn't
            on PATH - step 2's Quick answer fact is wrong
  Next      re-checking Quick answer with --help, then
            fixing machine.env and rerunning the check
```

## Final summary

The last card of the install. Rows reuse the checklist's columns. Every `done` row cites its check: the command or check part, and its output line, cut to fit. Leave out a group with nothing in it. Left for you holds every **(human)** item the install collected, each with its exact command or the doc that says how.

```text
🏁 Install finished - <d> of <total> done, <n> left for you

Done, and the check that proves it
<glyph> <word>       <step>  <what's in place, and where>
                <check>: <output line>

Skipped, and why
– skipped    <step>  <what> - <why>

Left for you
! needs you  <step>  <what to do>
                <exact command, or the doc that says how>

Not checked
? unverified <step>  <what> - <why it couldn't be checked>

Undo
  <how to undo it, and what stays>
```

```text
🏁 Install finished - 8 of 9 done, 5 left for you

Done, and the check that proves it
✓ done       0  wiped to ~/.owo/backups/2026-01-05.zip,
                settings in ~/.owo/machine.env
                Settings Check: 10
✓ done       1  ~/.owo/, with this repo in harness/
                ls ~/.owo: all 10 names
✓ done       2  agent-one's facts in ~/.owo/harnesses.md
                18 of 18 facts have a value and a source
✓ done       3  rules copy at ~/.agent-one/AGENTS.md,
                25 skills linked, 2 hooks wired
                fresh session names a branch jd/fix-login
                canary traces owner before editing
✓ done       4  packs: mattpocock-skills, ponytail
                fresh session has tdd, wayfinder,
                ponytail-review
✓ done       5  machine.env settings, ~/Documents/workspace
                ls "$WORKSPACE_FOLDER": chats tickets
✓ done       6  aliases, system dashboard, macros,
                artifact helper
                new shell: type artifact finds it
✓ done       7  credentials and voice filled in
                credentials tables: each has a row or ?

Skipped, and why
– skipped    6  statusline - agent-one runs no status
                line command

Left for you
! needs you  6  bind the macro keys
                ~/.owo/harness/tools/macros/README.md
! needs you  7  fill the ? cells: db-main host, api-x
                ~/.owo/credentials/README.md
! needs you  8  before each repo's first ticket, invoke
                there (per your harness's Skill call):
                setup-matt-pocock-skills
! needs you  0  resume agent-two session 7f3a - its ID
                and folder are in the open-sessions file
                in ~/.owo/backups/
! needs you  0  optional: delete ~/.agent-one to leave it
                bare - then redo steps 3, 4 and 6's
                status line in a fresh session
                skills/wipe-agent-context/SKILL.md step 5

Not checked
? unverified 6  usage.txt row - needs a session with
                plan limits

Undo
  Ask me to run Uninstall in ~/.owo/harness/INSTALL.md.
  It removes the rules copy, skill links, hooks and tools.
  ~/.owo/ data and the workspace folder stay.
```
