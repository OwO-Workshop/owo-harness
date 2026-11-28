# Install screens

What the agent shows the human while it runs `INSTALL.md`: the same **sticky checklist** at the top of every message, then the **cards** for the moment. Same shapes every run, so the human always knows where the install stands, and by the end knows exactly what it did.

## Every message

From the first wizard question to the final summary, every time you write to the human:

1. The checklist, updated.
2. The cards for this moment: a step report for each step finished since your last message, then at most one card that asks or tells the human something - a question, the answers, a hand-over, a failure, or the final summary.

Rules for every block:

- Each block is its own fenced `text` code block, so it reads the same rendered or raw and its spacing holds.
- Lines fit in 60 columns. A command, path or output line that won't fit sits on its own line, whole - never broken.
- Every status is a glyph and its word, from States. The glyphs are plain text symbols. An emoji goes only at the start of a block's title line, where nothing lines up after it.
- A card row is two spaces, a label padded to 8, two spaces, then the value. A value that wraps carries on under the value, 12 spaces in.
- Commands, paths, keys and output lines are copied exactly. Everything else is plain and short.
- Anything a template has no row for goes in a `Note` row, on any card.

## States

| Glyph and word | Means |
|---|---|
| `✓ done` | finished, and its check passed |
| `▸ doing` | the step you're on now |
| `· to do` | not started |
| `– skipped` | not run, on purpose - the note says why |
| `! needs you` | waiting on a **(human)** action |
| `✗ failed` | its check failed |

A check's own result is `✓ pass`, `✗ fail`, or `? unverified` for one you couldn't run.

## Checklist

```text
🧭 Install - <d> of <total> done<, <n> need you><, <f> failed>
<glyph> <word>       <step>  <step name>
                <note>
```

- One line per numbered step in `INSTALL.md`, under its own heading's name, every step every time.
- The glyph and word take 12 columns: pad the word to 10, then one space. The step number, two spaces, the name.
- A note goes under a `doing`, `needs you`, `failed` or `skipped` step only, 16 spaces in, at most 44 characters: what's happening, what's needed, or why.
- During step 0 the `doing` note is the question number, `question 4 of 11`.

At step 0, question 4:

```text
🧭 Install - 0 of 9 done
▸ doing      0  Clone, ask, and optionally wipe
                question 4 of 11
· to do      1  Lay down ~/context
· to do      2  Know your harness
· to do      3  Harness wiring
· to do      4  Skill packs
· to do      5  Machine settings
· to do      6  Tools
· to do      7  Make it yours
· to do      8  Each repo
```

## Question

One per wizard question, in the Answers table's order in `README.md` beside this file.

```text
❓ Question <i> of <total>: <KEY>

  <the question, from the table>

  <Default|Saved>  <value>
  Reply     nothing or "ok" keeps it, or type yours
```

- `Saved` when `~/context/machine.env` holds the key, `Default` when it doesn't. `WIPE_OLD_CONTEXT` always shows `Default   no`.
- A key with no default shows `Default   none - this one needs an answer`, and no `Reply` row.
- `DROP_ALIASES` adds a `Note` row listing the alias names.

```text
❓ Question 4 of 11: WORKSPACE_FOLDER

  Where should the workspace folder go? Ticket workspaces
  go in its tickets/, every other chat in its chats/.

  Default   ~/Documents/workspace
  Reply     nothing or "ok" keeps it, or type yours
```

## Answers

Shown once every key has an answer. Nothing is saved until the human says yes. A value that would pass 60 columns goes on its own line under its key, 8 spaces in.

```text
📋 Your answers - nothing saved yet

<i, right-aligned in 4>  <KEY, padded to 25>  <value>

  Saves to  ~/context/machine.env
  Reply     "yes" saves them all, or a number to change one
```

```text
📋 Your answers - nothing saved yet

   1  WIPE_OLD_CONTEXT           no
   2  HARNESSES                  agent-one agent-two
   3  MACROS_HARNESS             agent-one
   4  WORKSPACE_FOLDER
        /Users/jd/Documents/workspace
   5  PROJECT_ROOT               code
   6  BRANCH_HANDLE              jd
   7  VOICE_SAMPLES              default
   8  REFERENCE_REPOS            none
   9  DROP_ALIASES               none
  10  DELETE_SECOND_RULES_FILES  no
  11  REPLACE_STATUS_LINE        no

  Saves to  ~/context/machine.env
  Reply     "yes" saves them all, or a number to change one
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
✅ Step 1 done: Lay down ~/context

  Did       moved the clone to ~/context/harness, made the
            folders, copied both templates (cp -n kept 0)
  Check     ✓ pass  git -C ~/context/harness status
                    nothing to commit, working tree clean
            ✓ pass  ls ~/context
                    artifacts audits backups cache
                    credentials extensions harness
                    machine.env repos secret-access
            ✓ pass  ls ~/context/extensions
                    README.md aliases.zsh hooks rules.md
                    skills voice.md
  Next      step 2, Know your harness
```

## Hand-over

For every **(human)** action. The step shows `! needs you` in the checklist until the human replies.

```text
✋ Your turn: step <n>, <step name>

  Why       <why only you can do it>
  Do        1. <action>
            2. <action>
               <exact command or click, on its own line>
  Then      reply "done" - I'll run <the check>
```

```text
✋ Your turn: step 0, Clone, ask, and optionally wipe

  Why       you asked to answer the wizard in a terminal
  Do        1. Open a terminal outside this session.
            2. Run:
               bash /tmp/harness-install/tools/install-wizard/install-wizard.sh
  Then      reply "done" - I'll run the wizard's Check
```

## Failure

When a check fails or a command errors. End on `Next` when you have something to try, or `Need` when only the human can unblock it.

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

  Ran       bash -c 'source ~/context/machine.env &&
            "${QUICK_MODEL_COMMAND[@]}" "say hi"'
  Output    bash: agent-one-quick: command not found
  Cause     QUICK_MODEL_COMMAND names a command that isn't
            on PATH - step 2's Quick answer fact is wrong
  Next      re-checking Quick answer with --help, then
            fixing machine.env and rerunning the check
```

## Final summary

The last card of the install. Rows reuse the checklist's columns. Every `done` row cites its check: the command or check part, and its output line, cut to fit. Leave out a group with nothing in it.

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
🏁 Install finished - 8 of 9 done, 2 left for you

Done, and the check that proves it
✓ done       0  your 11 answers in ~/context/machine.env
                wizard's Check: 11
✓ done       1  ~/context/, with this repo in harness/
                ls ~/context: all 10 names
✓ done       2  agent-one's facts in ~/context/harnesses.md
                18 of 18 facts have a value and a source
✓ done       3  rules copy at ~/.agent-one/AGENTS.md,
                25 skills linked, 2 hooks wired
                diff against the rules: prints nothing
✓ done       4  packs: mattpocock-skills, ponytail
                fresh session has tdd, wayfinder,
                ponytail-review
✓ done       5  machine.env settings, ~/Documents/workspace
                ls "$WORKSPACE_FOLDER": chats tickets
✓ done       6  aliases, system dashboard, macros,
                artifact helper
                new shell: type ghs finds it
✓ done       7  credentials and voice filled in
                grep for <placeholders>: nothing

Skipped, and why
– skipped    6  statusline - agent-one runs no status
                line command

Left for you
! needs you  6  bind the macro keys
                ~/context/harness/tools/macros/README.md
! needs you  8  before each repo's first ticket, ask me
                to run setup-matt-pocock-skills in it

Not checked
? unverified 6  usage.txt row - needs a session with
                plan limits

Undo
  Ask me to run Uninstall in ~/context/harness/INSTALL.md.
  It removes the rules copy, skill links, hooks and tools.
  ~/context/ data and the workspace folder stay.
```
