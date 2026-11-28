# Dials

The menus step 2 of `SKILL.md` draws from, and how to draw them. Each hunter's brief carries only its own lines.

## The draw script

Save it as `<scratchpad>/agent-fuzzing/draw.sh`. Run with no arguments, it prints a new seed. Every later call passes that seed back in `SEED`:

```sh
seed=${SEED:-$(od -An -N4 -tu4 /dev/urandom | tr -d ' ')}
H=$(command -v sha256sum || echo "shasum -a 256")
roll() { h=$(printf '%s' "$seed:$1" | $H | cut -c1-8); echo $(( 0x$h % $2 )); }
pick() {
  total=0; for item in $2; do total=$((total + ${item##*:})); done
  r=$(roll "$1" "$total")
  for item in $2; do w=${item##*:}; if [ "$r" -lt "$w" ]; then echo "${item%%:*}"; return; fi; r=$((r - w)); done
}
coin() { if [ "$(roll "$1" 2)" -eq 1 ]; then echo on; else echo off; fi; }
if [ $# -eq 0 ]; then echo "$seed"; else "$@"; fi
```

```sh
sh draw.sh                                                          # the run's seed
SEED=<seed> sh draw.sh pick layout:run "solo:4 swarm:3 hunters:4 oracle:2 relay:4"
SEED=<seed> sh draw.sh coin faults:hunter2:clock                    # on or off
SEED=<seed> sh draw.sh roll seed:hunter2 4294967296                 # hunter 2's seed, for its tools
```

Each choice hangs off the seed plus its key, `<dial>:<run or hunterN>`, with the option added for a coin. A dial added later leaves every old draw unchanged.

## Rules

- **Weights.** An option weighs 4, minus 1 for each of the last three log entries that drew it. A surface whose files changed in the last 30 days weighs double. The last run's layout weighs 0.
- **Order.** Options go in the order this file lists them; surfaces in the survey's order. The log keeps the resolved draw, so a replay reads it rather than recomputing it.
- **Fit.** Take out an option the survey says the repo can't support before drawing, never after.
- **Pick dials** - layout, surface, technique, persona - draw one option each.
- **Swarm dials** - operations, inputs, faults - flip a coin per option, so each hunter attacks with a different subset rather than everything at once. The operations that build state (constructors, create, reset, init) stay on. At least one option stays on wherever any fit, and at least two inputs.

## layout - per run

| Option | Hunters | Brief |
|--------|---------|-------|
| solo | 1 | One surface, drawn once. Build a tight loop on it, then push it as deep as the budget goes. |
| swarm | one per surface | Surfaces drawn without replacement, re-totalling the weights after each. Each hunter stays on its own surface. |
| hunters | the tier's count | Each draws its own dials, surfaces with replacement, and works blind to the others. |
| oracle | a pair per surface | A pair shares one set of dials, keyed by the pair's number. The writer states the oracle - invariants or a naive reference model - from docs and types, never from the code. Then the breaker hunts for inputs that violate it. |
| relay | 2 to 4, in turn | One surface, drawn once. Each hunter starts from the last one's most interesting state, handed over as a seed and a command script. |

The count never passes the tier's.

## surface - per hunter

The surfaces from the survey.

## technique - per hunter

| Option | Needs rung | Attack |
|--------|-----------|--------|
| fault plan | sim | Drawn faults over a range of sim seeds, a calm phase, then the invariants. Run one seed twice to check it's deterministic. |
| state abuse | doors | Every transition from every state, illegal ones included: duplicates, replays, out of order, wrong or expired auth. Expect a typed error and unchanged state. |
| old vs new | doors | The last release tag and this commit on the same seeds or inputs, outputs diffed. List the intended changes from `git log` first. |
| leak hunt | doors | A marker in every secret slot, the failure paths driven, all output, logs and recordings scanned for it. |
| sequences | library | A naive model of the surface; random operation sequences against both, compared step by step. Shrink to the shortest bad sequence. |
| exhaustion | library | Huge and many inputs, deep nesting, giant length prefixes, attacker-chosen keys, under `ulimit`. Assert bounds on memory, queues and time. |
| spec vs behaviour | library | Every claim in the docs, `--help` and READMEs, tested as written. |
| boundaries | library | 0, 1, `MAX`, `MAX - 1`, `2^k ± 1`, products that overflow while the quotient fits, unsigned underflow, rounding direction, scale mismatch, divide by zero. |
| relations | library | Metamorphic relations: scale, permute, split and merge, round trip, replay to the same state. Each relation a property test. |
| fuzz target | library | A coverage-guided target on a function that takes bytes, with invariant checks inside it, seeded with a few hand-written valid inputs. |
| suite mutation | library | Mutate the code in the worktree - flip a rounding direction, swap `<` for `<=`, drop a check. A mutant the suite misses is an unguarded invariant. |
| static panic hunt | source | Indexing, arithmetic, casts and `unwrap` against Errors in `~/context/harness/guides/programming.md` (PROG-068 to PROG-075). Each suspect gets the test that would catch it. |

A technique runs at its rung and every rung above it on the ladder in step 1 of `SKILL.md`: one that needs `library` also runs at `doors` and `sim`.

## persona - per hunter

Malicious user · clumsy user · impatient operator (cancel, retry, double-submit, run twice) · time traveller (skewed, jumping or frozen clock - needs a clock seam) · hoarder (huge or many inputs) · localiser (unicode, CRLF, locales, time zones) · upgrader (old data, config and schema versions) · flaky network (needs a network seam).

## operations - per hunter, swarm

The surface's operations from the survey: subcommands, endpoints or transitions.

## inputs - per hunter, swarm

Empty · zero · one · max · boundary ± 1 · huge · malformed · duplicate · unicode · out of order.

## faults - per hunter, swarm

Layered on the technique. With a sim: network drop · delay · duplicate · reorder · store error · clock skew or jump · crash-restart mid-tick · dependency error · bad config. Without one: filesystem error (unreadable, full, a folder where a file goes) · signal or closed pipe · missing or junk env and config.

## seed - per hunter

`roll seed:hunterN 4294967296`. The hunter hands it to every tool that takes a seed: the sim, the property tests, the fuzzer.
