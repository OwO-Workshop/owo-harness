# Project Brief

- **Project:** `<repo / system>`
- **Decision owner:** `<name / handle>`
- **Harness edition:** `<owo-harness version or SHA>`
- **Users & callers:** `<users, CLI/API/agent callers>`
- **Guarantees people count on:** `<caller invariants>`

## Authority
- **Agent may:** `<autonomous changes, tests, PRs>`
- **Only `<owner>` may:** `<deploys, prod writes, API breaks>`
- **Ask `<owner>` when unclear:** `<tradeoffs, scope edges>`

## Isolated oracle
- **Run:** `<isolated baseline command>`
- **Read at:** `<output, file, table, or endpoint>`
- **Wrong result:** `<concrete failure signal>`

## Entry mode (pick one; fill its check)
- **Greenfield:** `<user>` + `<vertical outcome>` + `<kept practices rationale>`
- **Existing:** `<traced requester -> owner>` + `<current check>` + `<valid no-op / missing-observability-first note>`
- **Reseed:** `<legacy oracle>` + `<quirk keep-vs-change ruling>` + `<single live writer>` + `<return-to-old-route trigger>`
- **Reseed parity (if replacing):** compare `<old vs new>`; allowed differences: `<list>`; single live writer: `<owner>`; rollback trigger: `<condition>`

## Starting context
- **First open decision:** `<decision>` -> `<named resolver>`
- **Fresh-agent starting pointers:** `<entry files, tests, commands>`
- **Readiness gate:** A fresh agent states the first outcome, what must survive, and its authority without this conversation.
