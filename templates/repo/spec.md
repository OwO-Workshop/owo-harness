# Spec: `<short title>`

- **Outcome:** `<one-sentence observable result>`
- **Source in brief / Decision owner:** `<project-brief.md section>` / `<owner>`
- **Supersedes:** `<prior spec, ADR, or none>`
- **Single rule owner (`RULE-027`) & caller guarantees:** `<module/fn>` — `<guarantees callers keep>`
- **Scoped inspect / change bounds:** inspect `<paths>`; change only `<paths>`

## Behavior & contrastive pair
- **Starting state -> Action -> Expected effect:** `<state>` -> `<action>` -> `<observable effect>`
- **Contrasting nearby case + effect:** `<nearest case that must behave differently>` -> `<distinct effect>`
- **Fool-a-reviewer counterexample:** `<case a lazy test accepts that a developer would reject>`
- **Distinguishing observation:** `<exact output/state proving the real rule vs the lazy pass>`

## Failure, timeout & interruption
- **Lost-reply / timeout reconciliation:** inspect `<source of truth>`; retry only with `<idempotency key / proof of non-execution>`; else stop `unresolved` with `<op ID, target, last observation>`
- **Interruptibility:** stops `<in-flight work>`; survives `<durable state>`; observe via `<command / state read>`

## Boundaries & open questions
- **Out of scope:** `<explicit exclusions>`
- **Inline open questions:** `<question>` -> `<resolver>` (invariant work proceeds)

## Fresh-agent rejection gate
- Before cutting tickets, ask a fresh agent for one result this spec rejects and why.
