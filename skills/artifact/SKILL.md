---
name: artifact
description: "Artifacts: show plans, reports, reviews, or audits using Figma MCP when available, pictures, FigJam diagrams, and tables; auto-open via artifact.sh."
---

# Artifact

Default to presenting substantive output - plans, design docs, research, reviews, audits, walkthroughs, architecture diagrams, or anything needing structured user feedback (anything beyond a quick 1-2 line chat reply) - as an **artifact**, and **automatically open it in the browser as soon as it is ready without waiting to be asked**. Keep the chat message itself a short pointer (`RULE-041`).

## Rules

**RULE-045 - Artifact**

Put everything substantive (plans, reports, reviews, audits, research, diagrams, multi-item summaries, or anything needing my feedback) in an **artifact** by default: a page that presents the information cleanly and takes my feedback. Use your harness's native artifact where it has one, and a self-contained HTML file where it doesn't.

**RULE-047 - Artifact link & auto-open**

Always open every created or updated artifact in the browser **automatically as soon as it is ready — never wait for the user to ask**. A zero-token hook opens artifacts from native `Artifact` tool calls where wired. For standalone HTML artifacts (or whenever no hook ran), immediately run:

```sh
artifact open "<title>" <link-or-path>
```

If the `artifact` alias isn't loaded in your non-interactive shell, invoke `tools/artifact/artifact.sh open "<title>" <link-or-path>` from the installed plugin root (or `"$OWO_HOME/harness/tools/artifact/artifact.sh"` on a manual clone).

Run it even where a hook already opened the artifact - a second open within 30 seconds only prints the block without relaunching the browser. Put the block it prints in your message, apart from the text around it, and repeat it at the end of every later message while the artifact is still the thing to read.

**RULE-049 - Diagrams look like FigJam**

A diagram in an artifact looks like a FigJam board: sticky notes and rounded shapes in soft colours, curved connector arrows, short plain labels, on a light dotted canvas. When Figma MCP is available, create diagrams via Figma MCP first (`RULE-055`).

**RULE-054 - Show, don't tell**

Show, don't tell: use pictures, FigJam-like diagrams (`RULE-049`), Figma MCP visuals when available (`RULE-055`), and tables over paragraphs. Cut walls of prose - turn flows, state machines, layouts, and architectures into diagrams or screenshots, and turn comparisons, specs, or multi-item lists into scannable tables. Keep prose to short captions or 1-2 line callouts.

**RULE-055 - Use Figma MCP for design**

Whenever design is incorporated (UI mockups, layouts, design systems, FigJam or architecture diagrams, visual artifacts, or illustrations) and the Figma MCP server is available, prefer Figma MCP before hand-coding HTML, SVG, or CSS visuals. Check tool availability or run `whoami` to verify the server is connected and authenticated, then use the matching Figma MCP tools (`use_figma`, `generate_figma_design`, `generate_diagram`, `generate_vector_illustration`, `generate_image`, `get_design_context`, `search_design_system`, `download_assets`, `get_screenshot`). When Figma MCP is unavailable, unauthenticated, or offline, fall back cleanly to self-contained HTML/SVG/CSS (`PROG-025`).

## Practical notes

- **Self-contained HTML:** inline CSS and JS with no external CDN fetches, so the file opens cleanly offline and over `artifact pull <host>` (`PROG-025`). Strict-CSP offline self-containment: no remote scripts, styles, fonts, or images.
- **Tabs for multi-run reports:** audit artifacts keep one file per project and append each run as a new tab (`RULE-046` in `guides/audits.md`).
- **Local, OwO Mux, and remote sessions:** `tools/artifact/README.md` documents how `artifact.sh` stores files under `$OWO_HOME/artifacts/`, routes local HTML through OwO Mux when active, and prints `artifact pull <host>` over SSH.

## Evidence-grade artifacts

A claim goes only as far as the observation. Ticket Proof Artifacts run `tools/proof/proof.py` (see `tools/proof/README.md`).

1. **Claim + disproof.** State the claim and the observation that would refute it.
2. **Provenance + conditions.** Record revision, starting state, settings, caller permissions, input, and interrupt point.
3. **Boundary / simulator substitution.** Tag `Caller` requested / `Service` accepted-applied / `Destination` arrived-persisted. Disclose `Substitutes X for Y -> establishes Z`: a request-recorder counts attempts, not destination effects; `PROG-007` simulated-clock timestamps establish event order only, not wall-clock or hardware latency; offline checks leave deferred reconnect transfers untested.
4. **Zero-test guard.** Persist a single-condition negative control (`--expect-fail`). Record `N > 0` executed tests and the clean-revision SHA. A 0-test filter run supplies zero evidence.
5. **Named open gaps.** Table `(Unverified item | Missing observation needed to prove it | Owner)`. Separate proposed (unrun) checks from observed checks. Restricted inputs need a sanitized replayable fixture and reset procedure, or a narrowed public claim.
6. **Evidence-type scope.** Isolated component passes on separate revisions never prove an integrated end-to-end session.

| Evidence | What it establishes | What still needs checking |
|---|---|---|
| Controlled replay | The decision for a particular state and event sequence. | Whether the same sequence occurs in use, and how often. |
| Interface comparison | Whether equivalent callers produced the same effect under the tested conditions. | Whether each caller requested what the person intended. |
| Measured session | What a person experienced on one version, device, and workload. | Whether that result holds for other people, devices, and workloads. |

