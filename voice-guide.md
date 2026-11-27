# Voice

How anything written as the operator, or for the operator to read, should sound: code comments, docs, PR bodies, tickets, Slack and email. What comments and docstrings cover, and where they go, is in `~/context/programming-guide.md`.

## Set your voice

1. Paste examples of your own writing under **Examples** at the bottom - blog posts, PR descriptions, code comments, messages. A few pages is plenty.
2. Ask an agent to rewrite the **Code comments** and **Prose** sections from them: what the writing does, with verbatim quotes.
3. Run step 2 again whenever you add examples.

Until then, the defaults below hold. They're distilled from https://constdecimalserrno.dev/ and its author's code.

## Code comments (default)

- `/// The owner and admin of the vault - the signer that locks and empties their vault`
- `/// The slot at which the vault was created and the lockup starts`
- `/// How many decimals the token has - we could just load this from the mint, but it's nice to have around for frontend calculations at the cost of a byte`
- `// We need to re-derive the PDA here to make sure it matches - else you could pass in an account that does not match`
- `// If we did not specify how many tokens to lock, we lock all of them`
- `// Obviously we can't transfer out more than we have. This would fail in the transfer step, but I like to be explicit with my checks and output a decent error message`
- `// You have to have a 0 token balance before you can close`
- `/// This function does all of the checks needed for a vault. Checks are probably the biggest part of on-chain programming.`
- `// Optional admin check - this is like the `has_one` check in anchor`
- `// ----------------------- CHECKS -----------------------`, a plain section banner

What they do:
- **The answer comes in the first words:** what the thing is, or what it does. "The slot at which...", "If we did not specify..., we lock all of them".
- **Then the why, briefly,** joined with a spaced hyphen: "- else you could pass in an account that does not match". A trade-off is named plainly: "at the cost of a byte".
- **The words are plain:** "we", "you", "Obviously", "Note:". A term gets one short gloss, or a comparison to something familiar ("like the `has_one` check in anchor").
- **They're short,** one idea per sentence, and usually one or two lines.
- **Opinions are owned:** "I like to be explicit with my checks". "We" stands for the code's own choices.
- **There's no history.** A comment says what's true now. History belongs in commits, ADRs and ledgers.

## Prose (default)

- **It's direct:** "You don't have an edge." "There is always a price to everything you do."
- **It leads with the answer,** then explains the mechanics through incentives and costs, in plain words.
- **It's casual but exact,** with contractions and spaced hyphens (" - ") for asides.
- **Don't copy** the blog's profanity, all-caps or spelling slips. Written work stays professional and correctly spelled.

## Rewriting a comment, or any line

1. **Does this make sense?** Read it cold. Does it give a direct answer? Is it still true of the code under it?
2. **Drop what isn't relevant.** That covers history, ticket narratives, restatements of the next line, hedges and filler.
3. **Rewrite it:** what, then why, in short plain sentences. Define a domain term once, where it's used.
4. **Read the whole file once more.** Each line adds something, and nothing is said twice.

If you can't tell what a line means, or it disagrees with the code, don't guess. Make it true to the code, and flag it.

## Examples

Paste your writing below this line. With nothing here, the defaults above come from https://constdecimalserrno.dev/.
