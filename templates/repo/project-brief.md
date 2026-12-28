# Project Brief

- **Project:** <repo / system name>
- **Decision owner:** <name / handle>
- **Harness edition:** <owo-harness version or pinned SHA>
- **Users & callers:** <human users, CLI/API/agent callers>
- **Guarantees people count on:** <invariants callers rely on>

## Authority
- **Agent may:** <autonomous changes, tests, PRs>
- **Only <owner> may:** <deploys, prod writes, policy/API breaks>
- **Ask <owner> when unclear:** <ambiguous tradeoffs, scope edges>

## Isolated oracle
- **Run:** `<command that proves baseline in isolation>`
- **Read at:** <output, file, table, or endpoint showing effect>
- **Wrong result:** <concrete failure that falsifies the check>

## Entry mode (pick one; fill its check)
- **Greenfield:** <target user> + <first vertical outcome> + <kept practices rationale>
- **Existing:** <traced requester -> rule owner> + <current check> + <valid no-op / missing-observability-first note>
- **Reseed:** <legacy oracle> + <quirk keep-vs-change ruling> + <single live writer> + <return-to-old-route / rollback trigger>
- **Reseed parity (if replacing):** compare `<old vs new>`; allowed differences: `<list>`; single live writer: `<owner>`; rollback trigger: `<condition>`

## Starting context
- **First open decision:** <decision> -> <named resolver>
- **Fresh-agent starting pointers:** <entry files, tests, run commands>
- **Readiness gate:** A fresh agent states the first outcome, what must survive, and its authority without this conversation.
