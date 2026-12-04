# Voice

How anything written as me should sound: code comments, docs, PR bodies, tickets, Slack and email.

Rule IDs: see `rules/AGENTS.md` (`RULE-001`).

Which comments and docstrings to write lives in `skills/cleanup-comments/SKILL.md`: the Keep list in step 1, and step 3.

**RULE-043 - Written as me**

Anything written as me: my voice, per this guide (overridden by `$OWO_HOME/extensions/voice.md` when present), formatted for the medium.

These defaults establish a direct, plain-English baseline until you override them in `$OWO_HOME/extensions/voice.md`.

**VOICE-001 - Your samples win**

`$OWO_HOME/extensions/voice.md`, once filled in, wins over the defaults.

## Code comments

- `// If we did not specify how many tokens to lock, we lock all of them`
- `// Obviously we can't transfer out more than we have. This would fail in the transfer step, but I like to be explicit with my checks and output a decent error message`
- `// You have to have a 0 token balance before you can close`
- `/// This function does all of the checks needed for a vault.`

What they do:

**VOICE-002 - Answer first, then the why**

Answer first, with what the thing is or does: "This function does all of the checks...", "If we did not specify..., we lock all of them". Then the why, briefly: after a spaced hyphen, or as its own sentence.

**VOICE-004 - Name the trade-off**

Name a trade-off plainly, cost and all.

**VOICE-005 - Plain words**

Plain words: "we", "you", "Obviously", "Note:". "We" stands for the code's own choices; "I" owns an opinion - "I like to be explicit with my checks".

**VOICE-009 - No history**

A comment says what's true now; history lives in commits, ADRs and the ticket's log.

## Prose

**VOICE-010 - Direct**

Direct: answer first, then how it works, in plain words. "You don't have an edge." "There is always a price to everything you do."

**VOICE-012 - Casual but exact**

Casual but exact: contractions, and spaced hyphens (" - ") for asides.

**VOICE-013 - Professional**

Professional: clean language, normal case, and accurate spelling - no swearing, all-caps shouting, or sloppy typos.

## Rewriting a comment, or any line

**VOICE-014 - 1. Does this make sense?**

Does this make sense? Read it cold. Done when you know whether it answers directly and is still true of the code under it.

**VOICE-015 - 2. Drop the irrelevant**

Drop what isn't relevant: history, ticket narratives, restatements of the next line, hedges and filler. Done when every line left bears on the code or the reader.

**VOICE-016 - 3. Rewrite it**

Rewrite it: what, then why, in short plain sentences - a comment usually runs one or two lines. Define a domain term once, where it's used. Done when it reads what-then-why, one idea per line.

**VOICE-017 - 4. Read it once more**

Read the whole piece once more. Done when every line adds something and nothing is said twice.

**VOICE-018 - Lines that disagree**

A line you can't parse, or one that disagrees with the code: make it true to the code, and name it in your report - the code may be the one that's wrong.
