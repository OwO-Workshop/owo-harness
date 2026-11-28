# Voice

How anything written as the operator should sound: code comments, docs, PR bodies, tickets, Slack and email.

Rule IDs: see Rule IDs in `~/context/harness/rules/AGENTS.md`.

Which comments and docstrings to write lives in `~/context/harness/skills/cleanup-comments/SKILL.md`: the Keep list in step 1, and step 3.

The defaults below come from https://constdecimalserrno.dev/ and its author's code.

**VOICE-01.** `~/context/extensions/voice.md`, when it holds samples, wins over them.

## Code comments

- `// If we did not specify how many tokens to lock, we lock all of them`
- `// Obviously we can't transfer out more than we have. This would fail in the transfer step, but I like to be explicit with my checks and output a decent error message`
- `// You have to have a 0 token balance before you can close`
- `/// This function does all of the checks needed for a vault.`

What they do:

- **VOICE-02.** Answer first, with what the thing is or does: "This function does all of the checks...", "If we did not specify..., we lock all of them".
- **VOICE-03.** Then the why, briefly, joined with a spaced hyphen.
- **VOICE-04.** Name a trade-off plainly, cost and all.
- **VOICE-05.** Plain words: "we", "you", "Obviously", "Note:".
- **VOICE-06.** Give a term one short gloss, or compare it to something familiar.
- **VOICE-07.** One idea per sentence, usually one or two lines.
- **VOICE-08.** Owned opinions: "I like to be explicit with my checks". "We" stands for the code's own choices.
- **VOICE-09.** Present tense only. A comment says what's true now; history lives in commits, ADRs and ledgers.

## Prose

- **VOICE-10.** Direct: "You don't have an edge." "There is always a price to everything you do."
- **VOICE-11.** Answer first, then the mechanics through incentives and costs, in plain words.
- **VOICE-12.** Casual but exact: contractions, and spaced hyphens (" - ") for asides.
- **VOICE-13.** Professional: clean language, normal case, correct spelling - leave the blog's profanity, all-caps and typos behind.

## Rewriting a comment, or any line

1. **VOICE-14.** Does this make sense? Read it cold. Done when you know whether it answers directly and is still true of the code under it.
2. **VOICE-15.** Drop what isn't relevant: history, ticket narratives, restatements of the next line, hedges and filler. Done when every line left bears on the code or the reader.
3. **VOICE-16.** Rewrite it: what, then why, in short plain sentences. Define a domain term once, where it's used. Done when it reads what-then-why, one idea per sentence.
4. **VOICE-17.** Read the whole piece once more. Done when every line adds something and nothing is said twice.

**VOICE-18.** A line you can't parse, or one that disagrees with the code: make it true to the code, and flag it.
