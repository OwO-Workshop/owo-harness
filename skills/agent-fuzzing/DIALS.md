# Dials

Step 2 of `SKILL.md` draws from these menus by these rules.

## The draw script

Invoke `skills/agent-fuzzing/draw.sh` beside this file (plugin root or `$OWO_HOME/harness/`). Its first call prints the seed; later ones pass it in `SEED`:

```sh
skills/agent-fuzzing/draw.sh  # the run's seed
SEED=<seed> skills/agent-fuzzing/draw.sh pick layout:run solo:4 swarm:3 hunters:4 oracle:0 relay:4
SEED=<seed> skills/agent-fuzzing/draw.sh pick technique:hunter1 "fault plan:4" "old vs new:3"
SEED=<seed> skills/agent-fuzzing/draw.sh coin "faults:hunter2:clock skew or jump"  # on or off
SEED=<seed> skills/agent-fuzzing/draw.sh roll seed:hunter2 4294967296  # hunter 2's seed
```

Each option is one `name:weight` argument, quoted if it has a space. Each choice hangs off the seed plus its key: `<dial>:run` for layout and a solo or relay surface, `<dial>:pairN` for an oracle pair's dials and seed, else `<dial>:hunterN`. A coin adds the option.

## Rules

- **Weights.** An option weighs 4, minus 1 for each of the last three agent-fuzzing log entries that drew it. A surface whose files changed in the last 30 days weighs double. The last run's layout weighs 0.
- **Order.** Options go in the order this file lists them; surfaces in the survey's order. A replay reads the resolved draw from the log.
- **Fit.** Take out an option the survey says the repo can't support before drawing, never after.
- **Pick dials** - layout, surface, technique, persona - draw one option each.
- **Swarm dials** - operations, inputs, faults - flip a coin per option, so each hunter attacks a different subset. The operations that build state (constructors, create, reset, init) stay on. At least one option stays on wherever any fit, and at least two inputs: `pick` any shortfall at equal weight from those left off, keyed `<dial>:hunterN:floor1`, then `floor2`.

## layout - per run

| Option | Hunters | Brief |
|--------|---------|-------|
| solo | 1 | One surface, drawn once. Build a tight loop on it and push it as deep as the budget goes. |
| swarm | one per surface | Surfaces drawn without replacement, re-totalling the weights after each. Each hunter stays on its own surface. |
| hunters | the tier's count | Each draws its own dials, surfaces with replacement, and works blind to the others. |
| oracle | a pair per surface | Surfaces drawn as for swarm; a pair shares one set of dials. The writer states the oracle - invariants or a naive reference model - from docs and types, never the code; then the breaker hunts for inputs that violate it. |
| relay | 2 + `roll relay:run 3`, in turn | One surface, drawn once. Each hunter starts from the last one's most interesting state, handed over as a seed and a command script. |

The count never passes the tier's.

## surface - per hunter

The surfaces from the survey.

## technique - per hunter

| Option | Needs rung | Attack |
|--------|-----------|--------|
| fault plan | sim | Drawn faults over a range of sim seeds, a calm phase, then the invariants. Run one seed twice to check it's deterministic. |
| state abuse | doors | Every transition from every state, illegal ones included: duplicates, replays, out of order, wrong or expired auth, stale-target stop or toggle inversion, idempotency-key payload mismatch, and split-brain writer fencing on reconnect. Expect a typed error and unchanged state. |
| operator recovery | doors | Paired doors: a pre-accept dropped reply and a post-commit dropped reply that kill the acting session. A fresh operator gets runtime-visible state only and reconciles via the pre-send operation ID, with no blind retry and no untargeted stop on a newer session. Assert 0 vs 1 destination effects. |
| contention | doors | Barrier-synchronized dual-caller last-slot race forcing concurrent read-read-commit-commit. Assert CAS winners == 1 and accurate replies to both. |
| old vs new | doors | The last release tag and this commit on the same seeds or inputs. Split must-survive parity from deliberate-diff checks with a pre-locked equivalence predicate, then a return-trip rollback. List the intended changes from `git log` first. |
| leak hunt | doors | A marker in every secret slot, the failure paths driven, all output, logs and recordings scanned for it. Include an offline-to-reconnect and mid-operation-interrupt egress check across main and helper processes. |
| sequences | library | A naive model of the surface; random operation sequences against both, compared step by step. Shrink to the shortest bad sequence. |
| exhaustion | library | Huge and many inputs, deep nesting, giant length prefixes, attacker-chosen keys, under `ulimit`. Assert bounds on memory, queues and time. Add a saturation-interrupt check that keeps urgent stop, cancel, and health responsive under 100% bulk load. |
| spec vs behaviour | library | Every claim in the docs, `--help` and READMEs, tested as written. |
| boundaries | library | 0, 1, `MAX`, `MAX - 1`, `2^k ± 1`, products that overflow while the quotient fits, unsigned underflow, rounding direction, scale mismatch, divide by zero. |
| relations | library | Metamorphic relations: scale, permute, split and merge, round trip, replay to the same state. Each relation a property test. |
| fuzz target | library | A coverage-guided target on a function that takes bytes, with invariant checks inside it, seeded with a few hand-written valid inputs. |
| static panic hunt | source | Indexing, arithmetic, casts and unwraps that can panic on bad input. Each suspect gets the test that would catch it. |

A technique runs at its rung or any higher one (step 1 of `SKILL.md`).

## persona - per hunter

Malicious user · clumsy user · impatient operator (cancel, retry, double-submit, run twice) · time traveller (skewed, jumping or frozen clock - needs a clock seam) · hoarder (huge or many inputs) · localiser (unicode, CRLF, locales, time zones) · upgrader (old data, config and schema versions; split must-survive parity from deliberate-diff checks with a pre-locked equivalence predicate and a return-trip rollback) · flaky network (needs a network seam).

## operations - per hunter, swarm

The surface's operations from the survey.

## inputs - per hunter, swarm

Empty · zero · one · max · boundary ± 1 · huge · malformed · duplicate · unicode · out of order.

## faults - per hunter, swarm

Layered on the technique. With a sim: network drop · delay · duplicate · reorder · store error · clock skew or jump · crash-restart mid-operation · dependency error · bad config. Without one: filesystem error (unreadable, full, a folder where a file goes) · signal or closed pipe · missing or junk env and config.

## seed - per hunter

`roll seed:hunterN 4294967296`. The hunter hands it to every tool that takes a seed.
