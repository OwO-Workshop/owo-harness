---
name: cleanup-comments
description: "Comment cleanup: sort and act on every code comment in a scope, then bring every docstring in it up to date. Use when a ticket runbook reaches its comment cleanup step, or the user asks to clean up or ban code comments."
---

# Cleanup comments

**The scope** is the path or code the arguments name.

With no arguments, it's every file the current ticket's diff touched: `git diff --name-only <base>...<ticket branch>`.

With no ticket either, ask the user for a scope.

## 1. Sort and act on every comment

Step 3 owns docstrings. Put every other comment in the scope in one category, and take its action:

- **Tautology**: repeats what the code already shows. Delete it.
- **Stale**: describes code or behaviour that has since changed. Delete it.
- **Excuse**: lets a hack slide, so the hack spreads. Delete it and file an issue to fix the hack.
- **Decision record**: records an important, non-obvious decision. Move it into an ADR.
- **Keep**: a comment on the Keep list below. Leave it, made true to the code.

**The Keep list:**

- **Why on a guard**: the reason sits on the check it explains, and a security check names its attack - `// Fail initialization if already initialized - this stops re-init attacks`.
- **`// SAFETY:`** on every `unsafe` block, saying why the caller's duty is met.
- **Section banner**, one style in every language: `// ----------------------- CHECKS -----------------------`. Banners split a long handler into Checks, then each effect.
- **Mirrored source**: a codec in another language has the struct it mirrors pasted above it.
- **Named rule**: a comment naming a rule ("we always use checked arithmetic") above the code that keeps it.
- **Float reason**: where a float is declared, why it's a float - `// f64 - a fill ratio for the dashboard, never summed or compared`.
- **Clamp on purpose**: a `saturating_*` call, where clamping is the behaviour wanted.
- **Repetition on purpose**: plain repeated code kept because no generic or plain function fits, said once.
- **`ponytail:` marker**: a deliberate shortcut naming its ceiling and upgrade path - `/ponytail:ponytail-debt` harvests these.

This list stands alone, so the skill runs in any repo. In the harness, `~/context/harness/guides/programming.md` holds the patterns behind it.

Done when every comment in the scope has a category and its action taken.

## 2. Ratchet

- **Lint rule**: add one that bans comments in the scope and lets docstrings through.
- **Ceiling**: the count of comments left now - the keeps. It only goes down.
- **Copy**: if the repo's skills folder has no `cleanup-comments/SKILL.md`, copy this file there unchanged, so anyone can rerun it.
- **Estimate**: report how many lines step 1 shed, and how many the keeps still hold.

On a repeat run, widen the existing rule to cover the scope and lower the ceiling to the new count.

Done when the rule passes at the new ceiling, lets docstrings through, and the estimate is reported.

## 3. Docstrings

Walk the scope item by item: every struct, field, trait, constant, function and method. Every run does this pass.

**Who needs one:** every struct, trait and function, methods included, public or private, plus every struct field and every constant.

**What it states:** the item's **contract**.

- What it does or holds.
- What it takes.
- What it returns.
- What it changes beyond its return value.
- When it fails, and with what error.
- Any invariant it keeps.

Read the body first. Write one summary line, then a line for each part of the contract the name and signature leave out.

A struct field's docstring says what it is, then its cost or reason - `/// How many decimals the currency has - we could look this up, but it's handy for frontend calculations at the cost of a byte`. A constant's says what it is, then why it's that number. An `unsafe fn` adds a `# Safety` section: the caller's duty.

Rewrite every docstring that has drifted from the code or only restates the name.

Done when every item that needs a docstring has one, and each states its item's contract as the code stands.
