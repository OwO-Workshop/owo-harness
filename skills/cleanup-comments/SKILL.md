---
name: cleanup-comments
description: "Comment cleanup: sort and act on every code comment in a scope, then bring every docstring in it up to date. Use when a ticket runbook reaches its comment cleanup step, or the user asks to clean up or ban code comments."
---

# Cleanup comments

**The scope** is the path or code the arguments name. With no arguments, it's every file the current ticket's diff touched: `git diff --name-only <base>...<ticket branch>`. With no ticket either, ask the user for a scope.

## 1. Sort and act on every comment

Step 3 owns docstrings. Put every other comment in the scope in one category, and take its action:

- **Tautology**: repeats what the code already shows. Delete it.
- **Stale**: describes code or behaviour that has since changed. Delete it.
- **Excuse**: lets a hack slide, so the hack spreads. Delete it and file an issue to fix the hack.
- **Decision record**: records an important, non-obvious decision. Move it into an ADR.
- **Keep**: a comment on the Keep list below. Leave it, made true to the code.

**The Keep list:**

- **Why**: a reason the code can't show, on the line it explains - why a check exists (a security check names its attack), or why something that looks wrong is on purpose.
- **`// SAFETY:`** on every `unsafe` block, saying why the caller's duty is met.
- **Named rule**: a comment naming a rule ("we always use checked arithmetic") above the code that keeps it.
- **Clamp on purpose**: a saturating, wrapping or truncating operation where that loss is the behaviour wanted - `// saturating_sub - a negative balance shows as zero`.
- **Repetition on purpose**: plain repeated code kept because no generic or plain function fits, said once.
- **`ponytail:` marker**: a deliberate shortcut naming its ceiling and upgrade path - `/ponytail:ponytail-debt` harvests these.

This list stands alone, so the skill runs in any repo. In the harness, `~/context/harness/guides/programming.md` holds the patterns behind it.

Done when every comment in the scope has a category and its action taken.

## 2. Ratchet

- **Lint rule**: add one that bans comments in the scope and lets docstrings through.
- **Ceiling**: the count of comments left now - the keeps. It only goes down.
- **Copy**: if the repo's skills folder has no `cleanup-comments/SKILL.md`, copy this file there unchanged, so anyone can rerun it.

On a repeat run, widen the existing rule to cover the scope and lower the ceiling to the new count.

Done when the rule passes at the new ceiling and lets docstrings through.

## 3. Docstrings

Every run walks the scope item by item. Every struct, trait and function needs a docstring, methods included, public or private, plus every struct field and every constant.

A docstring states the item's **contract**:

- What it does or holds.
- What it takes.
- What it returns.
- What it changes beyond its return value.
- When it fails, and with what error.
- Any invariant it keeps.

Read the body first. Write one summary line, then a line for each part of the contract the name and signature leave out.

A struct field's docstring says what it is, then why it's there - and if it copies something it could look up, what that copy costs. A constant's says what it is, then why it's that number.

Rewrite every docstring that has drifted from the code or only restates the name.

Done when every item that needs a docstring has one, and each states its item's contract as the code stands.
