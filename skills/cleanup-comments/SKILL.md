---
name: cleanup-comments
description: "Comment cleanup: sort every code comment in a scope into tautology, excuse, stale or decision record, act on each (delete it, file an issue for it, or move it into an ADR), then bring every docstring in the scope up to date. Use when a ticket runbook reaches its comment cleanup step, or the user asks to clean up or ban code comments."
---

# Cleanup comments

**The scope** is the path or section of code the arguments name. With no arguments, it's every file the current ticket's diff touched (`git diff --name-only <base>...<ticket branch>`). With no ticket either, ask the user for one.

## 1. Sort and act on every comment

Docstrings are not comments here; step 3 owns them. Put every other comment in the scope in one category, and take its action:

- **Tautology**: repeats what the code already shows. Delete it.
- **Stale**: describes code or behaviour that has since changed. Delete it.
- **Excuse**: lets a hacky implementation slide, so the hack spreads through the code. Delete it and file an issue to fix the hack.
- **Decision record**: records an important, non-obvious decision. Move it into an ADR.

Done when every comment in the scope has a category and its action taken.

## 2. Ratchet

- Add a lint rule that bans comments in the scope and lets docstrings through.
- Ratchet it: assume this PR leaves some comments, so the ceiling is the count left now, and it only goes down.
- If the repo's skills folder has no `cleanup-comments/SKILL.md`, copy this file there unchanged, so anyone can rerun it.
- Estimate how many lines deleting every remaining comment would shed, and report it.

On a repeat run the rule exists: widen it to cover the scope, lower the ceiling to the new count, and make sure it lets docstrings through.

Done when the rule passes at the new ceiling and the estimate is reported.

## 3. Docstrings

Last, walk the scope again, item by item: every module, type, trait, function and method.

Every public item needs a docstring, and so does any private item a reader would have to open to learn what it does. A docstring states the item's **contract**: what it does or holds, what it returns, when it fails, what it changes beyond its return value, and any invariant it keeps. Keep it brief: one summary line, then a line for each part of the contract the name and signature leave out. Read the body before writing, so the contract is what the code does now. Use the repo's docstring form (`///` and `//!` in Rust, `"""` in Python, `/** */` in TypeScript).

Rewrite every docstring that has drifted from the code or only restates the name. Every run does this pass, so the docstrings track the code.

Done when every item that needs a docstring has one, and every docstring in the scope states its item's contract as the code stands.
