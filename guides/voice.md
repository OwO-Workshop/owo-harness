# Voice

How anything written as the operator, or for the operator to read, should sound: code comments, docs, PR bodies, tickets, Slack and email.

What comments and docstrings cover, and where they go, lives in `~/context/harness/guides/programming.md`.

The defaults below come from https://constdecimalserrno.dev/ and its author's code. Anything under **Your voice** wins over them.

## Code comments

- `// If we did not specify how many tokens to lock, we lock all of them`
- `// Obviously we can't transfer out more than we have. This would fail in the transfer step, but I like to be explicit with my checks and output a decent error message`
- `// You have to have a 0 token balance before you can close`
- `/// This function does all of the checks needed for a vault.`
- `// ----------------------- CHECKS -----------------------`, a plain section banner

What they do:

- **Answer first:** what the thing is, or what it does. "This function does all of the checks...", "If we did not specify..., we lock all of them".
- **Then the why, briefly,** joined with a spaced hyphen. Name a trade-off plainly, cost and all.
- **Plain words:** "we", "you", "Obviously", "Note:". Give a term one short gloss, or compare it to something familiar.
- **Short:** one idea per sentence, usually one or two lines.
- **Owned opinions:** "I like to be explicit with my checks". "We" stands for the code's own choices.
- **Present tense only:** a comment says what's true now. History lives in commits, ADRs and ledgers.

## Prose

- **Direct:** "You don't have an edge." "There is always a price to everything you do."
- **Answer first,** then the mechanics through incentives and costs, in plain words.
- **Casual but exact:** contractions, and spaced hyphens (" - ") for asides.
- **Professional:** clean language, normal case, correct spelling - leave the blog's profanity, all-caps and typos behind.

## Rewriting a comment, or any line

1. **Does this make sense?** Read it cold. Done when you know whether it answers directly and is still true of the code under it.
2. **Drop what isn't relevant:** history, ticket narratives, restatements of the next line, hedges and filler. Done when every line left bears on the code or the reader.
3. **Rewrite it:** what, then why, in short plain sentences. Define a domain term once, where it's used. Done when it reads what-then-why, one idea per sentence.
4. **Read the whole piece once more.** Done when every line adds something and nothing is said twice.

A line you can't parse, or one that disagrees with the code: make it true to the code, and flag it.

## Your voice

<your writing samples or voice rules>
