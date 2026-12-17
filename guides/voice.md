# Human Reporting & Voice

How agents present information to the human on every turn (chat, status updates, decisions, error reports, and artifacts), plus how anything written as the user should sound (`RULE-043`).

Rule IDs: see `rules/AGENTS.md` (`RULE-001`).

Which comments and docstrings to write lives in `skills/cleanup-comments/SKILL.md`: the Keep list in step 1, and step 3.

---

## Reporting to the human (every turn)

Internal reasoning and scratchpads can look however you want. Everything you show the human follows these rules. They combine adapted ASD-STE100 (Simplified Technical English), BLUF/Minto Pyramid, ISO 24495-1 plain language, Cognitive Load Theory, NN/g scanning research, Tufte/Few/Gigerenzer data clarity, and anti-AI-slop discipline.

**VOICE-019 - Answer first, then context (BLUF + Inverted Pyramid)**

Put the verdict, outcome, or decision ask in the first 1-2 sentences (<=40 words total). Skip chronological tool narration ("First I read X, then I ran Y..."). For failures or escalations, use SBAR order: what broke, minimum context, root cause, and next step.

**VOICE-020 - Short sentences, one idea each (Adapted ASD-STE100)**

Cap procedural sentences at 20 words and descriptive sentences at 25 words (aim for 15-20). Put one idea in each sentence and 1-3 sentences in each paragraph. Keep small connecting words (`a`, `an`, `the`, `that`, `because`, `so`) - never drop articles to sound terse, and never chop cause-and-effect into robotic caveman fragments.

**VOICE-021 - Break noun clusters and use active verbs**

Cap noun clusters at 3 words ("free cash for new bets", not "base standing-quote headroom dwell"). Use active voice (`Actor + Verb + Object`) and direct verbs. Turn zombie nouns back into verbs ("validate the config", not "perform a validation of the config"). Put conditions first ("If lag exceeds 5s, abort the backfill").

**VOICE-022 - Outcomes before telemetry**

Lead with human or domain impact in dollars, seconds, counts, or user behavior. Put raw telemetry, internal code names, and `file:line` proof right after. Follow one word, one meaning: pick one plain term per concept and reuse it instead of swapping synonyms ("headroom", "cushion", "room"). Expand a specialist acronym only if you use it 3+ times; otherwise write the plain phrase.

**VOICE-023 - Anchor every number and ban weasel words**

Pair every metric with a baseline and delta (`420ms, +62% vs 260ms on main`). Use natural frequencies (`0 out of 168,953 quotes`, `3 of 12 tests`) instead of bare percentages, especially when `N < 100`. Ban vague qualifiers (`significantly`, `much faster`, `mostly`, `many`). Keep prose to 2-3 numbers per sentence; move 3+ items or multi-attribute comparisons into a table (left-align text, right-align numbers, put units in headers).

**VOICE-024 - Structure for scanning**

Cap ungrouped lists and options at 3-4 items (max 5). Use short causal prose (2-4 sentences) to explain *why*; reserve bullets for 3+ parallel items. Front-load the first 2-4 words of every heading and bullet with the differentiating claim or noun. Write headings as standalone takeaways, not generic labels ("Findings"). Bold only structural lead-ins (`**Decision:**`), never mid-sentence prose.

**VOICE-025 - Frame decisions by reversibility and trade-offs**

Tag architectural or risky asks with reversibility (`Two-way door` vs `One-way door`). Present 2-3 real options (including status quo) in a parallel table, name your recommendation, and state the top failure mode plus what would flip the choice. Never hide breaking changes, risks, or unverified gaps inside a collapsed section or artifact.

**VOICE-026 - Separate verified facts from uncertainty**

Back verified claims with exact proof (`command` + output line or `file:line`) to keep human verification cheap (`RULE-042`). State gaps in direct first-person tied to what you did not check ("I did not run a concurrency test on `cache.rs:91`"). Never wrap verified facts in fake hedges, and never label unverified code as "low risk".

**VOICE-027 - Two-layer progressive disclosure**

- **Layer 1 (Chat):** 1-2 sentence verdict + <=3-4 bullets of blockers, risks, or next actions + artifact link. Never re-summarize an artifact's body in chat (`RULE-045`).
- **Layer 2 (Artifact):** Lead with pictures, FigJam-like diagrams (`RULE-049`), takeaway headings, and comparison tables over paragraphs (`RULE-054` and `RULE-055` in `skills/artifact/SKILL.md` - use Figma MCP when available), with an appendix for raw logs or diffs. Label drill-down links with scope counts ("14 endpoints, 3 failed").

**VOICE-028 - Sound like a sharp human, not a chatbot**

Use contractions (`we're`, `doesn't`) and spaced hyphens (` - `) for asides, not em-dashes. Cut sycophantic openers ("Great question!", "You're totally right"), throat-clearing ("Let's dive in"), AI clichés (`delve`, `leverage`, `underscore`, `tapestry`, `robust`, `landscape`), and faux-profundity ("It's not just X; it's Y"). Never paste raw internal research notes as human-facing copy.

**VOICE-029 - Five-second pre-flight check**

Before sending any human-facing message, check all five binary gates:

1. Does sentence 1 give the answer, status, or decision ask?
2. Is every sentence <=20-25 words, with 1 idea, <=3 stacked nouns, and small words (`a`, `the`, `that`) intact?
3. Are numbers anchored to baselines (`k/N` counts, outcomes first, zero weasel words)?
4. Are verified proofs separated from unverified gaps, with risks visible on Layer 1?
5. Does a cold read sound like a direct engineer (zero AI clichés, zero sycophancy, spaced hyphens)?

---

## Before & After examples

### Telemetry soup -> plain outcomes

- **Bad (61 words in 1 sentence):** PR #1042 — Bad idea (5/5 reject): Deletes three fail-closed solvency checks (BALANCE_SOURCE_DOWN, negative cash/cohort room) and multiplies base standing-quote dwell by 2.4x (94-99% ungated keep rate), pinning base headroom <$200 for 61-72% of hours and starving 13-41% of fresh-RFQ EV just to save ~5-8 tok/s (~6%) when we're at 138 tok/s p99 / 0 write 429s and extended quotes have 0 fills in 168,953 keeps.
- **Good (13 words avg):** We shouldn't merge PR #1042. It removes three cash-limit safety guards and keeps quotes open up to 15 seconds instead of 5. That more than doubles tied-up cash, pushes free cash under $200 most of the day, and blocks new $100-$550 bets where we actually make money. Out of 168,953 quotes kept past 5 seconds, 0 have filled - and we haven't hit Kalshi's write rate limit once in 5 days.

### Tool-log narration -> BLUF + verification anchor

- **Bad:** I inspected `auth.ts` and checked the JWT middleware, then ran `vitest` and noticed multi-tab refreshes raced on 401s, so I added a mutex and re-ran the suite and it seems to be working much better now.
- **Good:** Fixed the 401 token-refresh race by serializing refreshes with a single-flight lock in `src/auth.ts:44-68`. Verified: `pnpm test auth` passes (12 of 12 tests, 0.8s). Unverified: I did not run a multi-tab browser test against staging.

### Vague ask -> reversibility-tagged decision

- **Bad:** We could use Redis or SQLite for sessions. Redis is scalable while SQLite is simpler. What do you think we should do?
- **Good:** **Recommend Option B (SQLite WAL)** behind `SessionStore` - **Two-way door** (swappable via trait in <1 hour). It saves $180/mo and drops an ops dependency while handling our current ~40 writes/s. **Top risk:** write contention above 500 writes/s; flip to Redis if p99 write latency exceeds 15ms. Reply `Approve B` or `Use Redis`.

---

## Writing as me (`RULE-043`)

**RULE-043 - Written as me**

Anything written as me (code comments, docs, PR bodies, tickets, Slack, and email): my voice, per this guide (overridden by `$OWO_HOME/extensions/voice.md` when present), formatted for the medium.

These defaults establish a direct, plain-English baseline until you override them in `$OWO_HOME/extensions/voice.md`.

**VOICE-001 - Your samples win**

`$OWO_HOME/extensions/voice.md`, once filled in, wins over the defaults.

### Code comments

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

A comment says what's true now; history lives in commits, ADRs, and the ticket's log.

### Prose

**VOICE-010 - Direct**

Direct: answer first, then how it works, in plain words. "You don't have an edge." "There is always a price to everything you do."

**VOICE-012 - Casual but exact**

Casual but exact: contractions, and spaced hyphens (" - ") for asides.

**VOICE-013 - Professional**

Professional: clean language, normal case, and accurate spelling - no swearing, all-caps shouting, or sloppy typos.

### Rewriting a comment, or any line

**VOICE-014 - 1. Does this make sense?**

Does this make sense? Read it cold. Done when you know whether it answers directly and is still true of the code under it.

**VOICE-015 - 2. Drop the irrelevant**

Drop what isn't relevant: history, ticket narratives, restatements of the next line, hedges, and filler. Done when every line left bears on the code or the reader.

**VOICE-016 - 3. Rewrite it**

Rewrite it: what, then why, in short plain sentences - a comment usually runs one or two lines. Define a domain term once, where it's used. Done when it reads what-then-why, one idea per line.

**VOICE-017 - 4. Read it once more**

Read the whole piece once more. Done when every line adds something and nothing is said twice.

**VOICE-018 - Lines that disagree**

A line you can't parse, or one that disagrees with the code: make it true to the code, and name it in your report - the code may be the one that's wrong.
