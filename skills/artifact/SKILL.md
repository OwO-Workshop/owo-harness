---
name: artifact
description: "Artifacts: show plans, reports, reviews, or audits using Figma MCP when available, pictures, FigJam diagrams, and tables; auto-open via artifact.sh."
---

# Artifact

Default to presenting substantive output - plans, design docs, research, reviews, audits, walkthroughs, architecture diagrams, or anything needing structured user feedback (anything beyond a quick 1-2 line chat reply) - as an **artifact**, and **automatically open it in the browser as soon as it is ready without waiting to be asked**. Keep the chat message itself a short pointer (`RULE-041`).

## Rules

**RULE-045 - Artifact**

Put everything substantive (plans, reports, reviews, audits, research, diagrams, multi-item summaries, or anything needing my feedback) in an **artifact** by default: a page that presents the information cleanly and takes my feedback. Use your harness's native artifact where it has one, and a local HTML file or multi-file subfolder bundle (`$OWO_HOME/artifacts/<safe-name>/index.html` plus local relative CSS, JS, images, SVGs, fonts, or data assets) where it doesn't. Hosted link artifacts (such as Claude or Figma URLs) also record a local `$OWO_HOME/artifacts/<safe-name>/index.md` pointer with the title, UTC timestamp, and clickable Markdown link.

**RULE-047 - Artifact link & auto-open**

Always open every created or updated artifact in the browser **automatically as soon as it is ready — never wait for the user to ask**. A zero-token hook opens artifacts from native `Artifact` tool calls where wired. For standalone HTML files, directory bundles containing `index.html`, or hosted URLs (or whenever no hook ran), immediately run:

```sh
artifact open "<title>" <url-or-html-or-dir>
```

If the `artifact` alias isn't loaded in your non-interactive shell, invoke `tools/artifact/artifact.sh open "<title>" <url-or-html-or-dir>` from the installed plugin root (or `"$OWO_HOME/harness/tools/artifact/artifact.sh"` on a manual clone).

Run it even where a hook already opened the artifact - a second open within 30 seconds only prints the block without relaunching the browser. Put the block it prints in your message, apart from the text around it, and repeat it at the end of every later message while the artifact is still the thing to read.

**RULE-049 - Diagrams look like FigJam**

A diagram in an artifact looks like a FigJam board: sticky notes and rounded shapes in soft colours, curved connector arrows, short plain labels, on a light dotted canvas. When Figma MCP is available, create diagrams via Figma MCP first (`RULE-055`).

**RULE-054 - Show, don't tell**

Show, don't tell: use pictures, FigJam-like diagrams (`RULE-049`), Figma MCP visuals when available (`RULE-055`), and tables over paragraphs. Cut walls of prose - turn flows, state machines, layouts, and architectures into diagrams or screenshots, and turn comparisons, specs, or multi-item lists into scannable tables. Keep prose to short captions or 1-2 line callouts.

**RULE-055 - Use Figma MCP for design**

Whenever design is incorporated (UI mockups, layouts, design systems, FigJam or architecture diagrams, visual artifacts, or illustrations) and the Figma MCP server is available, prefer Figma MCP before hand-coding HTML, SVG, or CSS visuals. Check tool availability or run `whoami` to verify the server is connected and authenticated, then use the matching Figma MCP tools (`use_figma`, `generate_figma_design`, `generate_diagram`, `generate_vector_illustration`, `generate_image`, `get_design_context`, `search_design_system`, `download_assets`, `get_screenshot`). When Figma MCP is unavailable, unauthenticated, or offline, fall back cleanly to self-contained HTML/SVG/CSS (`PROG-025`).

## Practical notes

- **Per-artifact subfolder layout (`$OWO_HOME/artifacts/<safe-name>/`):** Every artifact gets its own folder. Local HTML artifacts live at `$OWO_HOME/artifacts/<safe-name>/index.html` and may bundle local relative CSS, JS, images, SVGs, fonts, or data assets inside that folder (pass either a single `.html` file or a folder containing `index.html` to `artifact open`). Symlinks inside bundles are refused fail-closed.
- **Strict-CSP offline self-containment (`PROG-025`):** Inline or bundle all local CSS, JS, images, and fonts inside the artifact subfolder with zero external `http://`, `https://`, or `//` resource fetches across `.html`, `.htm`, and `.css` files (`<a href="https://...">` navigation links are allowed), so the bundle opens cleanly offline and over `artifact pull <host>`.
- **Hosted URL records:** Opening a hosted URL (e.g. a Claude or Figma link) opens `<url>` directly, logs it in `log.tsv`, and writes `$OWO_HOME/artifacts/<safe-name>/index.md` containing the title, UTC timestamp, and clickable `[<title>](<url>)` link.
- **Tabs for multi-run reports:** audit artifacts keep one folder per project and append each run as a new tab (`RULE-046` in `guides/audits.md`).
- **Local, OwO Mux, and remote sessions:** `tools/artifact/README.md` documents how `artifact.sh` stores subfolders under `$OWO_HOME/artifacts/`, maintains `latest` (`<safe-name>`) and `latest.html` (`<safe-name>/index.html`) pointers, routes local HTML through OwO Control / OwO Mux when active, and supports `artifact pull <host>` for both full folder bundles and legacy single-file remotes.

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

