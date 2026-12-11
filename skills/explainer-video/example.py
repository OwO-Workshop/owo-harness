"""Template scene file: copy it next to the topic, rename, replace the scenes. Run:
    uv run -p 3.12 --with imageio-ffmpeg --with pillow --with kokoro-onnx python -B example.py --preview   # contact sheets
    uv run -p 3.12 --with imageio-ffmpeg --with pillow --with kokoro-onnx python -B example.py             # the MP4
"""

import os
import sys
from pathlib import Path

sys.dont_write_bytecode = True  # keep __pycache__ out of the synced skills folder
ENGINE_DIR = Path(os.environ.get("EXPLAINER_ENGINE_DIR", Path(__file__).resolve().parent))
sys.path.insert(0, str(ENGINE_DIR))
from engine import ACCENT, CELL, MAIN, MUTE, bars, bullets, code, eo, grid, header, mix, render, seg, text  # noqa: E402

OUT = str(Path(__file__).resolve().parent / "example.mp4")

# Written form -> what the voice should say. Captions keep the written form.
SPOKEN = [("O(n)", "O of n"), ("arr[i]", "array of i")]


def draw_scan(c):
    header(c, "Example · linear search", "Check every element in turn")
    code(c.d, 110, 260, [
        "def find(arr, x):",
        "    for i in range(len(arr)):",
        "        if arr[i] == x:",
        "            return i",
        "    return -1",
    ], {0: (), 1: (1, 2), 2: (3,)}[c.beat()])
    values = [7, 3, 9, 4, 1, 8]
    found = 3
    # one cell per 0.5 s once beat 1 starts, stopping at the match
    step = min(found, int((c.t - c.bt[1]) / 0.5)) if c.t >= c.bt[1] else -1
    grid(
        c.d,
        1100,
        300,
        1,
        len(values),
        110,
        label=lambda r, i: values[i],
        size=44,
        fill=lambda r, i: MAIN if i == step == found and c.beat() >= 2 else (mix(ACCENT, CELL, 0.6) if i <= step else None),
    )
    text(c.d, (1100, 450), "looking for 4", 32, MUTE, c.at(1))


def draw_cost(c):
    header(c, "Cost", "Time grows with the input")
    bars(
        c.d,
        110,
        300,
        [("n = 1k", 1, MUTE), ("n = 10k", 10, MAIN), ("n = 100k", 100, MAIN)],
        9,
        lambda i: eo(seg(c.t, c.bt[1] + i * 0.4, c.bt[1] + i * 0.4 + 0.8)),
    )


def draw_talk(c):
    header(c, "Takeaways", "What to remember")
    bullets(c, ["Linear search is O(n) and needs no ordering.", "Sorted data allows binary search instead."])


SCENES = [
    (draw_scan, [
        "Linear search finds a value by checking every element in turn.",
        "The loop compares arr[i] with the target, from the first element onwards.",
        "When it matches, it returns the index straight away. If nothing matches, it returns minus one.",
    ]),
    (draw_cost, [
        "So how long does it take?",
        "The cost is O(n): ten times the input means ten times the comparisons, in the worst case.",
    ]),
    (draw_talk, [
        "Two things to remember.",
        "Linear search is O(n), and it works on any list, sorted or not.",
        "If the data is sorted, binary search finds the value in log n steps instead, which is a much longer sentence written here on purpose so that the caption has to page across more than two lines of subtitle text while the voice reads it.",
    ]),
]

if __name__ == "__main__":
    render(SCENES, OUT, SPOKEN)
