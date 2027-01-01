# Project Brief

- **Project:** `<repo / system>`
- **Decision owner:** `<owner>`
- **Harness edition:** `<version or SHA>`
- **Users & callers:** `<users, CLI/API/agents>`
- **Guarantees:** `<caller invariants>`

## Authority
- **Agent may:** `<autonomous work, tests, PRs>`
- **Only `<owner>` may:** `<deploys, prod writes, API breaks>`
- **Ask `<owner>`:** `<tradeoffs, one-way doors>`

## Ranked tradeoff principles
1. `<top priority>` > `<lower priority>` (`<tie-breaker>`)
2. `<next priority>` > `<lower priority>` (`<tie-breaker>`)

## Subsystem goals & guardrails
| Subsystem | Goal | Metric | Baseline | Guardrail | Check |
| --- | --- | --- | --- | --- | --- |
| `<unit>` | `<target>` | `<metric>` | `<now>` | `<floor/cap>` | `<cmd>` |

## Isolated oracle
- **Run:** `<baseline cmd>` | **Read:** `<output/table/url>` | **Wrong:** `<failure signal>`

## Entry mode (pick one)
- **Greenfield:** `<user>` + `<vertical outcome>` + `<kept practices>`
- **Existing:** `<requester -> owner>` + `<check>` + `<no-op / observability gap>`
- **Reseed:** `<legacy oracle>` + `<old vs new diffs & quirk rulings>` + `<single live writer>` + `<rollback trigger>`

## Starting context
- **First open decision:** `<decision>` -> `<resolver>`
- **Fresh-agent pointers:** `<entry files, tests, cmds>`
- **Readiness gate:** A fresh agent states the first outcome, guarantees, ranked principles, and authority cold.
