---
name: cleanup-comments
description: "Comment cleanup: prune comments and lint suppressions, ratchet ceilings, refresh docstrings. Use at runbook step 12 or on ask."
---

# Cleanup comments

**The scope** is the path or code the arguments name. With no arguments, it is every file the current ticket's PR touched: `gh pr diff <pr> --name-only`, merged or not. With no ticket, ask the user for a scope.

## 1. Sort and act on every comment and suppression

Step 3 owns docstrings. **Exempt headers** — shebangs (`#!`) and license headers — stay uncounted and unlinted.

**Comments:** classify every remaining non-docstring comment into one category and take its action:

- **Tautology**: repeats what the code shows. Delete it.
- **Stale**: outside the Keep list and describes code that has changed. Delete it.
- **Excuse**: lets a hack slide, so it spreads. Delete it and report the hack as a finding, in the ticket's log if any. An issue opens only on my go-ahead.
- **Decision record**: an important, non-obvious decision — move it into an ADR (`domain-modeling`), or move a true, non-obvious reason that sits on no check into the item's docstring.
- **Keep**: matches the Keep list below. Make it true to the code.

**The Keep list:**

- **Why**: a reason the code cannot show, on the line it explains — why a check exists (a security check names its attack), or why something that looks wrong is on purpose.
- **`// SAFETY:`** on every `unsafe` block: why the caller's duty is met.
- **Named rule**: names a rule ("we always use checked arithmetic") above the code that keeps it.
- **Clamp on purpose**: a saturating, wrapping, or truncating operation where that loss is the wanted behaviour — `// saturating_sub - a negative balance shows as zero`.
- **Repetition on purpose**: repeated code kept because no generic or plain function fits, stated once.
- **`shortcut:` marker** (legacy `ponytail:`): a deliberate workaround naming its concrete limit and upgrade path — `(shortcut|ponytail): <limit>, <when to upgrade>` (`guides/programming.md`, `templates/repo/comment-ratchet.py`). Before deleting one, recover the failure that justified it. If the protection now lives elsewhere, retire the workaround after isolated ablation and keep the regression check; preserve the why in the marker, docstring, or ADR.

**Lint suppressions:** audit every lint suppression in the scope (`#[allow(...)]`, `eslint-disable`, `noqa`, `shellcheck disable`, `type: ignore`, and equivalent tool directives):

- **Fix and remove**: resolve the underlying lint issue in code and delete the suppression.
- **Justified suppression**: keep only when the lint is a genuine false positive or intentional constraint, paired with a one-line `Why` rationale on the suppression (counted once, under the suppression ceiling in Step 2).

Done when every non-exempt comment is sorted and acted on, and every lint suppression is either removed with its root cause fixed or paired with a one-line `Why` rationale.

## 2. Ratchet

- **Comment ratchet**: enforce a lint rule that fails when non-docstring, non-exempt comments in the covered files exceed the **comment ceiling** (the recounted Keep total). On a repeat run, widen the rule to cover this scope and recount. Between runs, only a new Keep raises the ceiling, by one, in the commit that adds it.
- **Suppression ratchet**: enforce a dedicated lint rule that fails when lint suppressions in the covered files exceed the **suppression ceiling** (the recounted total of surviving justified suppressions). On a repeat run, widen the rule to cover this scope and recount. Between runs, only a newly justified suppression raises the ceiling, by one, in the commit that adds it; removing a suppression lowers it.
- **Shortcut ratchet**: when the repo has `templates/repo/comment-ratchet.py` (or a copy), run `python3 templates/repo/comment-ratchet.py --check-shortcuts --max-shortcuts <n>` on the scope. Surviving well-formed `shortcut:` / `ponytail:` markers must sit at or under the recounted ceiling; malformed or unbounded markers fail.

Done when the comment, suppression, and shortcut ratchet rules cover the scope and pass at their recounted ceilings.

## 3. Docstrings

In the scope, every public struct, enum, trait, and function carries a docstring, along with every public field, variant, and constant. Skip a private item whose name states its complete contract. Do not rewrite a Keep `//` comment into `///` merely to raise a docstring count. Where the language lacks docstring syntax, the comment block directly above the item serves as its docstring. Skip a function whose name states its complete contract.

A docstring states the item's **contract**: what it does or holds, its inputs and outputs, side effects beyond its return value, failure modes and errors, and every invariant it maintains.

Read the body first. Write a summary line, then one line per contract detail the name and signature leave out.

A field's docstring states what it is, why it exists, and — when it copies data it could look up — what that copy costs. A constant's docstring states what it is and why it has that value.

Rewrite every docstring that drifts from the code or restates the name.

Done when every in-scope public item's docstring states its contract as the code stands.
