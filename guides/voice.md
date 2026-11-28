# Voice

How anything written as the operator should sound: code comments, docs, PR bodies, tickets, Slack and email.

Rule IDs: see Rule IDs in `~/context/harness/rules/AGENTS.md`.

Which comments and docstrings to write lives in `~/context/harness/skills/cleanup-comments/SKILL.md`: the Keep list in step 1, and step 3.

The defaults below come from https://constdecimalserrno.dev/ and its author's code.

**VOICE-001 - Your samples win**

`~/context/extensions/voice.md`, when it holds samples, wins over them.

## Code comments

- `// If we did not specify how many tokens to lock, we lock all of them`
- `// Obviously we can't transfer out more than we have. This would fail in the transfer step, but I like to be explicit with my checks and output a decent error message`
- `// You have to have a 0 token balance before you can close`
- `/// This function does all of the checks needed for a vault.`

What they do:

**VOICE-002 - Answer first**

Answer first, with what the thing is or does: "This function does all of the checks...", "If we did not specify..., we lock all of them".

**VOICE-003 - Then the why**

Then the why, briefly, joined with a spaced hyphen.

**VOICE-004 - Name the trade-off**

Name a trade-off plainly, cost and all.

**VOICE-005 - Plain words**

Plain words: "we", "you", "Obviously", "Note:".

**VOICE-006 - Gloss a term once**

Give a term one short gloss, or compare it to something familiar.

**VOICE-007 - One idea per sentence**

One idea per sentence, usually one or two lines.

**VOICE-008 - Owned opinions**

Owned opinions: "I like to be explicit with my checks". "We" stands for the code's own choices.

**VOICE-009 - Present tense only**

Present tense only. A comment says what's true now; history lives in commits, ADRs and ledgers.

## Prose

**VOICE-010 - Direct**

Direct: "You don't have an edge." "There is always a price to everything you do."

**VOICE-011 - Answer, then mechanics**

Answer first, then the mechanics through incentives and costs, in plain words.

**VOICE-012 - Casual but exact**

Casual but exact: contractions, and spaced hyphens (" - ") for asides.

**VOICE-013 - Professional**

Professional: clean language, normal case, correct spelling - leave the blog's profanity, all-caps and typos behind.

## Rewriting a comment, or any line

**VOICE-014 - 1. Does this make sense?**

Does this make sense? Read it cold. Done when you know whether it answers directly and is still true of the code under it.

**VOICE-015 - 2. Drop the irrelevant**

Drop what isn't relevant: history, ticket narratives, restatements of the next line, hedges and filler. Done when every line left bears on the code or the reader.

**VOICE-016 - 3. Rewrite it**

Rewrite it: what, then why, in short plain sentences. Define a domain term once, where it's used. Done when it reads what-then-why, one idea per sentence.

**VOICE-017 - 4. Read it once more**

Read the whole piece once more. Done when every line adds something and nothing is said twice.

**VOICE-018 - Lines that disagree**

A line you can't parse, or one that disagrees with the code: make it true to the code, and flag it.
