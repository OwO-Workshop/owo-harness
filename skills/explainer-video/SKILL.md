---
name: explainer-video
description: "Explainer video: narrate and render a 1080p MP4 from Figma slides or Pillow scenes, or re-voice one. Use when asked for an explainer video."
---

# Explainer video

Render a local 1080p MP4 from a Python scene file using `engine.py` beside this file (`example.py` is the starter template). macOS system fonts (`Helvetica Neue`, `Menlo`) are used. Default voice is Kokoro `af_heart`; read [`references/voices-and-revoicing.md`](references/voices-and-revoicing.md) only when changing voice/backend or re-voicing an existing scene file.

Put scratch and intermediate files (contact sheets, check frames, project-less outputs) in `<scratchpad>/explainer-video/<slug>/` (and set `OWO_VIDEO_TMP_DIR` to `<scratchpad>/explainer-video` or rely on `$TMPDIR`). TTS cache defaults to `$OWO_VIDEO_CACHE_DIR` / `$XDG_CACHE_HOME` / `~/.cache`. Keep the skill directory read-only.

Canonical run command (`RULE-050`):

```sh
uv run -p 3.12 --with imageio-ffmpeg --with pillow --with kokoro-onnx python -B <scene_file>.py [--preview]
```

## 1. Ground and outline

Read the actual code, spec, or source being explained so every claim is **grounded**. For any performance or timing claim, run the benchmark on this machine and quote the recorded numbers.

Outline 6-10 scenes as one-line headlines: what it is, the core mechanism (one scene per idea), a worked example, edge cases, measured results if applicable, and takeaways. Move straight to Step 2 when the scope is clear; ask only to resolve genuine ambiguity.

Done when every factual or numeric claim traces to a read file or recorded benchmark command, and the 6-10 scene outline is set.

## 2. Script beats and spoken map

Copy `example.py` next to the target material (`<project>/video/<slug>_video.py` -> `<slug>_walkthrough.mp4`), or into `<scratchpad>/explainer-video/<slug>/` when no project home exists. Point `sys.path` to the directory containing `engine.py`.

Write narration first as `(draw_fn, [beats])`: 3-5 **beat** entries per scene, 1-3 short declarative sentences per **beat** (~800 words total for ~5 min at 180 wpm). Write for the ear and speak out what appears on screen.

Add a **spoken map** (`SPOKEN`) for every symbol, acronym, subscript, or single-letter identifier TTS mangles (captions keep the written form), e.g. `("i", "eye")`, `("SIMD", "sim-dee")`, `("m x n", "m by n")`, `("arr[i]", "array of i")`, `("_right", "underscore right")`.

Done when every scene has 3-5 beats written for the ear and every code token, acronym, or single-letter identifier in narration has a `SPOKEN` entry.

## 3. Build draw functions

Inspect `example.py` and `engine.py` for drawing helpers (`header`, `code`, `grid`, `table`, `bars`, `bullets`, `box`, `arrow`, `pill`, `image`, `slide_image`) and palette tokens. Key every transition and reveal to **beat** cues (`c.at(i)`, `c.beat()`, `c.bt[i]`), opening each scene with `header` (unless using a `full_bleed=True` slide) and adding one visual element per **beat**.

**Figma-backed slides and visual assets (`RULE-055`):**
- When Figma MCP is available, design slides, architecture diagrams, illustrations, or visual assets in Figma (`create_new_file`, `use_figma`, `generate_figma_design`, `generate_diagram`, `generate_vector_illustration`, `generate_image`) instead of hand-placing complex graphics with Pillow primitives.
- Export 1080p PNGs via `download_assets` or `get_screenshot` into `<scratchpad>/explainer-video/<slug>/assets/` (or `<project>/video/assets/` for project-scoped videos).
- Composite exported PNGs with `slide_image(c, path, alpha=c.at(i), fit="contain", full_bleed=False, caption_scrim=True)` for full slides (`full_bleed=False` fits inside the safe frame `(110, 230, 1700, 670)`; `full_bleed=True` fills `(0, 0, 1920, 1080)` with a dark caption scrim across `y 915-1074`) or `image(c, path, x, y, w, h, alpha=c.at(i), fit="contain"|"cover", radius=0, border=None)` for inset diagrams and beat-synced layers. Both helpers cache LANCZOS-resized assets across frames.
- Fall back gracefully to Pillow primitives (`header`, `code`, `grid`, `table`, `bars`, `bullets`, `box`, `arrow`, `pill`) when Figma MCP is unavailable/offline, or for step-by-step animated code and data-structure builds.

Respect the layout and glyph invariants:
- **Safe frame (`y 230-900`):** keep standard scene elements and overlays inside the **safe frame** (`full_bleed=True` slides intentionally fill `(0, 0, 1920, 1080)` with a caption scrim); `header` owns `y 80-190`, captions own `y 930-1020`, progress bar owns the bottom 6 px, scene counter owns top right.
- **Two-column default:** code on the left (`x=110`, lines under ~60 chars), diagram on the right (`x=1100-1400`).
- **Code sizing:** compute `code_height(lines, size)` before placing anything below a code box. Use font sizes 24 px or larger (titles 66, body 40-44, labels 28-34, code 24-30; split code longer than 14 lines across scenes).
- **Glyphs:** Helvetica Neue lacks `→`; use `•` for bullets, `->` in mono, or draw arrows with `arrow()` / `d.line` + `d.polygon`.
- **Dynamic counters:** reserve a fixed slot clear of all other elements across every **beat**.

Done when every scene has a beat-synced `draw_fn` whose elements stay inside the safe frame (or use `slide_image(..., full_bleed=True)` with `caption_scrim=True`).

## 4. Preview and inspect contact sheets

Run the canonical command with `--preview` to generate one **contact sheet** per scene in `<out>_preview/`. Read every **contact sheet** image and fix any overlap, clipping, or missing-glyph box, re-running `--preview` until clean.

Done when every `scene-NN.png` contact sheet has been visually inspected and shows zero overlaps, clipping, or glyph boxes.

## 5. Render and verify frames

Run the canonical command without `--preview` to render the MP4. Extract 3 frames across the video (early, mid, late) into `<scratchpad>/explainer-video/<slug>/frames/` using `ffmpeg` and inspect them visually to confirm the encoded video matches the **contact sheet** images.

Done when the MP4 exists, the render command exits 0, and 3 extracted frames have been inspected with no visual defects.

## 6. Deliver and report

Present the finished video via the `artifact` workflow (`RULE-045`, `RULE-047`): run `artifact open "<title>" <mp4-path>` so it opens automatically locally and prints the pull command when remote. Delete temporary check frames and `_preview/` **contact sheet** directories unless the user asked to keep them (`RULE-044`).

Report concisely (`RULE-041`, `RULE-042`):
- Outcome in 1-2 plain sentences, plus the `artifact open` output.
- MP4 path, duration, scene headline list, and exact regenerate command.
- Evidence: contact sheets checked and extracted frame timestamps inspected.
- Unverified line: state plainly that frames were visually checked and audio playback is unverified, so the user should play it through once.

Done when the artifact is auto-opened, scratch files are cleaned, and the report includes path, duration, scene list, regenerate command, visual evidence, and the audio-unverified note.
