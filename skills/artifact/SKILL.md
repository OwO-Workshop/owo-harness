---
name: artifact
description: "Artifacts and FigJam-style diagrams: when to create a rich standalone HTML or native artifact, how to open and announce it via artifact.sh (manual fallback when the auto-open hook isn't active), and how to style diagrams like a FigJam board. Use whenever presenting a large report, audit, diagram, or anything needing structured user feedback."
---

# Artifact

When presenting dense findings, audit reports, architecture diagrams, or plans that need structured user feedback, present them as an **artifact** instead of dumping walls of text into chat.

## Rules

**RULE-045 - Artifact**

When there is a lot to give me, or you need my feedback on it, make an **artifact**: a page that presents the information and takes my feedback. Use your harness's native artifact where it has one, and a self-contained HTML file where it doesn't.

**RULE-047 - Artifact link**

A zero-token hook automatically opens artifacts created by native artifact tools where wired. Whenever you create or update a standalone HTML artifact - or whenever the hook isn't active - run the manual fallback to open it in the default browser and print the canonical link block:

```sh
artifact open "<title>" <link-or-path>
```

If the `artifact` alias isn't loaded in your non-interactive shell, invoke `tools/artifact/artifact.sh open "<title>" <link-or-path>` from the installed plugin root (or `"$OWO_HOME/harness/tools/artifact/artifact.sh"` on a manual clone).

Run it even where a hook already opened the artifact - a second open within 30 seconds only prints the block without relaunching the browser. Put the block it prints in your message, apart from the text around it, and repeat it at the end of every later message while the artifact is still the thing to read.

**RULE-049 - Diagrams look like FigJam**

A diagram in an artifact looks like a FigJam board: sticky notes and rounded shapes in soft colours, curved connector arrows, short plain labels, on a light dotted canvas.

## Practical notes

- **Self-contained HTML:** inline CSS and JS with no external CDN fetches, so the file opens cleanly offline and over `artifact pull <host>` (`PROG-025`).
- **Tabs for multi-run reports:** audit artifacts keep one file per project and append each run as a new tab (`RULE-046` in `guides/audits.md`).
- **Local, OwO Mux, and remote sessions:** `tools/artifact/README.md` documents how `artifact.sh` stores files under `$OWO_HOME/artifacts/`, routes local HTML through OwO Mux when active, and prints `artifact pull <host>` over SSH.
