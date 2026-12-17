"""Narrated explainer-video engine: scenes of (draw_fn, [narration beats]) -> 1080p MP4 with voiceover.

A scene file imports this, defines SCENES, and calls render(SCENES, out, spoken=[...]). Run it with
    uv run -p 3.12 --with imageio-ffmpeg --with pillow --with kokoro-onnx python -B <scene_file>.py            # full render
    uv run -p 3.12 --with imageio-ffmpeg --with pillow --with kokoro-onnx python -B <scene_file>.py --preview  # contact sheets only

Env:
    TTS = kokoro (default; local, free, downloads ~350 MB once) | elevenlabs (needs ELEVENLABS_API_KEY) | say (macOS built-in).
    VOICE picks the voice for the chosen backend; SPEED (kokoro, default 1.0); RATE (say, wpm, default 180);
    ELEVEN_MODEL (elevenlabs, default eleven_multilingual_v2).
    OWO_VIDEO_CACHE_DIR / XDG_CACHE_HOME override the cache root (default ~/.cache).
    OWO_VIDEO_TMP_DIR / TMPDIR override the temporary working directory.

Speech is cached in <cache_root>/video-tts so re-renders only synthesize changed lines.
macOS system fonts are assumed (Helvetica Neue, Menlo).

The narration is spoken first, so every beat's real start time is known; draw functions key animation to
beats (c.at(i), c.beat()), never to guessed seconds.
"""

import hashlib
import json
import math
import os
import shutil
import stat
import subprocess
import sys
import tempfile
import textwrap
import urllib.request
import wave

from PIL import Image, ImageChops, ImageDraw, ImageFont, ImageOps, UnidentifiedImageError

W, H, FPS = 1920, 1080, 30
SR = 24000  # narration sample rate; every TTS backend is asked for this
TTS = os.environ.get("TTS", "kokoro")
# George is a stock ElevenLabs voice; af_heart is Kokoro's best-rated voice.
VOICE = os.environ.get(
    "VOICE",
    {"say": "Samantha", "kokoro": "af_heart", "elevenlabs": "JBFqnCBsd6RMkjVDRZzb"}.get(TTS, ""),
)
RATE = os.environ.get("RATE", "180")  # say only
CACHE_ROOT = (
    os.environ.get("OWO_VIDEO_CACHE_DIR")
    or os.environ.get("XDG_CACHE_HOME")
    or os.path.expanduser("~/.cache")
)
KOKORO_DIR = os.path.join(CACHE_ROOT, "kokoro")
CACHE_DIR = os.path.join(CACHE_ROOT, "video-tts")
WORK_TMP = os.environ.get("OWO_VIDEO_TMP_DIR") or os.environ.get("TMPDIR") or None
_kokoro_model = None
LEAD, GAP, TAIL = 0.6, 0.35, 0.9  # seconds of silence: scene start, between beats, scene end

# Dark design-system palette.
BG, INK, MUTE, RULE = (10, 10, 16), (234, 236, 242), (154, 156, 172), (37, 37, 47)
MAIN, ACCENT, ROW = (190, 138, 243), (165, 201, 235), (13, 13, 20)

PROGRESS_BAR_H = 6  # bottom progress-bar height in pixels
# Safe content box (y 230-900) and dark caption scrim band (y 915-1074, above the progress bar) for slide_image().
SLIDE_SAFE_BOX = (110, 230, 1700, 670)
CAPTION_SCRIM_TOP, CAPTION_SCRIM_BOTTOM = 915, H - PROGRESS_BAR_H
# 0.85 opacity keeps MUTE (154,156,172) captions >= 4.8:1 WCAG AA contrast even over pure-white slides.
CAPTION_SCRIM_ALPHA = 0.85
IMAGE_CACHE_MAX = 64  # caps RAM on animated size/radius scenes (>3x a typical 20-slide deck)


def mix(a, b, p):
    """Colour a at strength p over b (p=1 is a, p=0 is b). Use mix(color, BG, alpha) to fade."""
    p = max(0.0, min(1.0, p))
    return tuple(round(a[i] * p + b[i] * (1 - p)) for i in range(3))


CELL = mix(INK, BG, 0.09)


def seg(t, a, b):
    """0 before a, 1 after b, linear between."""
    if b <= a:
        return 1.0 if t >= b else 0.0
    return max(0.0, min(1.0, (t - a) / (b - a)))


def eo(x):
    """Ease-out cubic."""
    return 1 - (1 - x) ** 3


_fonts = {}


def font(kind, size):
    key = (kind, size)
    if key not in _fonts:
        path = "/System/Library/Fonts/Menlo.ttc" if kind == "mono" else "/System/Library/Fonts/HelveticaNeue.ttc"
        _fonts[key] = ImageFont.truetype(path, size, index=0)
    return _fonts[key]


class Ctx:
    """What a draw function gets for one frame: canvas d, time t in the scene, beat start times bt, scene length dur, and backing PIL.Image img."""

    def __init__(self, d, t, bt, dur, img=None):
        self.d, self.t, self.bt, self.dur, self.img = d, t, bt, dur, img

    def at(self, beat, fade=0.45):
        """0 to 1 as beat `beat` begins, then stays 1. Use as an alpha to reveal things on a beat."""
        if not self.bt or beat < 0 or beat >= len(self.bt):
            return 0.0
        return eo(seg(self.t, self.bt[beat], self.bt[beat] + fade))

    def beat(self):
        """Index of the beat being spoken now."""
        if not self.bt:
            return 0
        return max(i for i, b in enumerate(self.bt) if self.t >= b) if self.t >= self.bt[0] else 0


# ---------- drawing helpers (content area: y 230-900; captions own y 930-1020) ----------

def text(d, xy, s, size=40, color=INK, alpha=1.0, kind="sans", anchor="la"):
    d.text(xy, s, font=font(kind, size), fill=mix(color, BG, alpha), anchor=anchor)


def header(c, eyebrow, title):
    text(c.d, (110, 80), eyebrow.upper(), 24, ACCENT, kind="mono")
    text(c.d, (110, 118), title, 66, INK)


def grid(d, x, y, rows, cols, cell, fill=lambda r, c: None, label=lambda r, c: None, alpha=1.0, size=36):
    """rows x cols rounded cells; fill(r, c) -> colour or None, label(r, c) -> text or None."""
    for r in range(rows):
        for col in range(cols):
            x0, y0 = x + col * cell, y + r * cell
            color = fill(r, col) or CELL
            d.rounded_rectangle(
                [x0, y0, x0 + cell - 6, y0 + cell - 6],
                6,
                fill=mix(color, BG, alpha),
                outline=mix(RULE, BG, alpha),
                width=2,
            )
            s = label(r, col)
            if s is not None:
                text(d, (x0 + (cell - 6) / 2, y0 + (cell - 6) / 2), str(s), size, INK, alpha, anchor="mm")


def code_height(lines, size=28):
    if not lines:
        return 0
    return int(size * 1.55) * len(lines) + 44


def code(d, x, y, lines, hl=(), size=28, alpha=1.0):
    """Code box; line indices in hl are highlighted. Height is code_height(lines, size): check it fits above y=900."""
    if not lines:
        return
    lh = int(size * 1.55)
    width = max(d.textlength(line, font=font("mono", size)) for line in lines)
    d.rounded_rectangle(
        [x, y, x + width + 64, y + code_height(lines, size)],
        12,
        fill=mix(ROW, BG, alpha),
        outline=mix(RULE, BG, alpha),
        width=2,
    )
    for i, line in enumerate(lines):
        ly = y + 22 + i * lh
        if i in hl:
            d.rectangle([x + 2, ly - 4, x + width + 62, ly + lh - 6], fill=mix(mix(MAIN, ROW, 0.16), BG, alpha))
        text(d, (x + 32, ly), line, size, MAIN if i in hl else mix(INK, ROW, 0.85), alpha, kind="mono")


def table(d, x, y, cols, rows, colw=150, rowh=54, alpha=1.0, fill=lambda i: None, size=28, dim=lambda i: False):
    """Header names then one rounded cell per value; fill(i) colours row i, dim(i) greys it out."""
    for j, name in enumerate(cols):
        text(d, (x + j * colw + 12, y), name, size, MUTE, alpha, kind="mono")
    for i, row in enumerate(rows):
        ry = y + 46 + i * rowh
        a = alpha * (0.3 if dim(i) else 1.0)
        for j, v in enumerate(row):
            d.rounded_rectangle(
                [x + j * colw, ry, x + (j + 1) * colw - 8, ry + rowh - 8],
                6,
                fill=mix(fill(i) or CELL, BG, a),
                outline=mix(RULE, BG, a),
                width=2,
            )
            text(d, (x + j * colw + 12, ry + 10), "None" if v is None else str(v), size, INK, a, kind="mono")


def bars(d, x, y, rows, scale, alpha_fn):
    """Horizontal bar chart: rows of (label, value, colour); px per unit = scale; alpha_fn(i) animates each bar in."""
    for i, (name, value, color) in enumerate(rows):
        a = alpha_fn(i)
        by = y + i * 92
        text(d, (x, by + 8), name, 34, INK, a, kind="mono")
        width = max(4, value * scale * a)
        d.rounded_rectangle([x + 300, by, x + 300 + width, by + 58], 8, fill=mix(color, BG, a))
        text(d, (x + 300 + width + 24, by + 8), f"{value:g}", 34, INK, a, kind="mono")


def bullets(c, items, x=110, y=270):
    """Bullet i appears on beat i + 1 (beat 0 is the scene's lead-in sentence)."""
    if not items:
        return
    for i, s in enumerate(items):
        a = c.at(i + 1)
        wrapped = textwrap.wrap(s, 62) or [""]
        if a > 0:
            text(c.d, (x, y), "•", 44, MAIN, a)
            for j, line in enumerate(wrapped):
                text(c.d, (x + 60, y + j * 56), line, 44, INK, a)
        y += 56 * len(wrapped) + 40


def box(d, x, y, w, h, title, lines=None, fill=CELL, border=MAIN, title_color=INK, alpha=1.0):
    """Rounded diagram card with a title and optional detail lines."""
    if alpha <= 0:
        return
    d.rounded_rectangle(
        [x, y, x + w, y + h],
        12,
        fill=mix(fill, BG, alpha),
        outline=mix(border, BG, alpha),
        width=2,
    )
    if lines:
        text(d, (x + 22, y + 18), title, 28, title_color, alpha)
        for i, line in enumerate(lines):
            text(d, (x + 22, y + 58 + i * 34), line, 24, MUTE, alpha, kind="mono")
    else:
        text(d, (x + w / 2, y + h / 2), title, 28, title_color, alpha, anchor="mm")


def arrow(d, x1, y1, x2, y2, color=MAIN, width=3, label=None, alpha=1.0):
    """Directed line with a crisp triangular arrowhead and optional midpoint label."""
    if alpha <= 0:
        return
    dx, dy = x2 - x1, y2 - y1
    length = math.hypot(dx, dy)
    if length == 0:
        return
    col = mix(color, BG, alpha)
    ux, uy = dx / length, dy / length
    head = min(16.0, length * 0.4)
    wing = head * 0.55
    shaft_end = (x2 - ux * head * 0.7, y2 - uy * head * 0.7)
    d.line([(x1, y1), shaft_end], fill=col, width=width)
    bx, by = x2 - ux * head, y2 - uy * head
    px, py = -uy * wing, ux * wing
    d.polygon([(x2, y2), (bx + px, by + py), (bx - px, by - py)], fill=col)
    if label:
        mx, my = (x1 + x2) / 2, (y1 + y2) / 2
        ox, oy = (-uy * 22, ux * 22) if abs(dx) >= abs(dy) else (18, 0)
        if oy > 0:
            ox, oy = -ox, -oy
        text(d, (mx + ox, my + oy), label, 24, MUTE, alpha, kind="mono", anchor="mm")


def pill(d, x, y, label, fill=MAIN, color=BG, alpha=1.0):
    """Compact rounded badge pill; returns (x + width, y + height)."""
    tw = d.textlength(label, font=font("mono", 24))
    pw, ph = tw + 32, 42
    if alpha > 0:
        d.rounded_rectangle([x, y, x + pw, y + ph], ph // 2, fill=mix(fill, BG, alpha))
        text(d, (x + pw / 2, y + ph / 2), label, 24, color, alpha, kind="mono", anchor="mm")
    return x + pw, y + ph


_image_cache = {}
_image_sig = {}
_VALID_FITS = ("contain", "cover")


def _require_number(value, name):
    """Validate that value is a finite int/float (excluding bool) and return it as float."""
    if isinstance(value, bool) or not isinstance(value, (int, float)) or not math.isfinite(value):
        raise ValueError(f"{name} must be a finite number, got {value!r}")
    return float(value)


def _parse_border(border):
    """Validate optional border color as None or an (R, G, B) tuple of ints in 0..255."""
    if border is None:
        return None
    if not isinstance(border, (tuple, list)) or len(border) != 3:
        raise ValueError(f"border must be an (R, G, B) tuple or None, got {border!r}")
    channels = []
    for ch in border:
        if isinstance(ch, bool) or not isinstance(ch, int) or ch < 0 or ch > 255:
            raise ValueError(f"border RGB channels must be ints in 0..255, got {border!r}")
        channels.append(ch)
    return tuple(channels)


def _rounded_mask(width, height, corner_radius, inset=0):
    """Build a 2x-supersampled BOX-downscaled rounded-rectangle mask (shared by clip and border)."""
    inset_hi = inset * 2
    x1, y1 = width * 2 - 1 - inset_hi, height * 2 - 1 - inset_hi
    if x1 < inset_hi or y1 < inset_hi:
        return Image.new("L", (width, height), 0)
    mask_hi = Image.new("L", (width * 2, height * 2), 0)
    ImageDraw.Draw(mask_hi).rounded_rectangle(
        [inset_hi, inset_hi, x1, y1],
        max(0, corner_radius * 2 - inset_hi),
        fill=255,
    )
    return mask_hi.resize((width, height), Image.Resampling.BOX)


def _load_fitted_image(raw_path, w_px, h_px, fit, radius_px):
    """Load, LANCZOS-fit, round, and cache an image (RGB when opaque, RGBA when transparent)."""
    resolved = os.path.realpath(os.path.expanduser(raw_path))
    try:
        st = os.stat(resolved)
    except FileNotFoundError as err:
        raise FileNotFoundError(f"image file not found: {raw_path}") from err
    if not stat.S_ISREG(st.st_mode):
        raise ValueError(f"image path is not a file: {raw_path}")

    key = (resolved, w_px, h_px, fit, radius_px)
    sig = (st.st_mtime_ns, st.st_size, st.st_ino)
    cached = _image_cache.get(key)
    if cached is not None and _image_sig.get(key) == sig:
        return cached

    try:
        with Image.open(resolved) as raw:
            if raw.mode.startswith("I;16"):
                raw = raw.point(lambda v: v * (1.0 / 256.0), "L")
            src = raw.convert("RGBA")
    except (FileNotFoundError, PermissionError):
        raise
    except (UnidentifiedImageError, OSError, Image.DecompressionBombError, ValueError, SyntaxError, EOFError) as err:
        raise ValueError(f"failed to decode image {raw_path!r}: {err}") from err

    if fit == "contain":
        sw, sh = src.size
        scale = min(w_px / sw, h_px / sh)
        nw = min(w_px, max(1, round(sw * scale)))
        nh = min(h_px, max(1, round(sh * scale)))
        fitted = src.resize((nw, nh), Image.Resampling.LANCZOS)
    else:
        fitted = ImageOps.fit(src, (w_px, h_px), method=Image.Resampling.LANCZOS)

    pw, ph = fitted.size
    corner_radius = min(radius_px, pw // 2, ph // 2)
    if corner_radius > 0:
        mask = _rounded_mask(pw, ph, corner_radius)
        fitted.putalpha(ImageChops.multiply(fitted.getchannel("A"), mask))
    elif fitted.getchannel("A").getextrema() == (255, 255):
        # Store opaque assets as RGB so steady-state frames use direct paste without alpha blending.
        fitted = fitted.convert("RGB")

    if key not in _image_cache and len(_image_cache) >= IMAGE_CACHE_MAX:
        oldest = next(iter(_image_cache))
        _image_cache.pop(oldest, None)
        _image_sig.pop(oldest, None)
    _image_cache[key] = fitted
    _image_sig[key] = sig
    return fitted


def _paste_fitted(dst, layer, px, py, clamped_alpha):
    """Paste a fitted RGB or RGBA image onto an RGB canvas with optional global alpha fade."""
    if layer.mode == "RGB":
        if clamped_alpha >= 1.0:
            dst.paste(layer, (px, py))
        else:
            fade_mask = Image.new("L", layer.size, round(255 * clamped_alpha))
            dst.paste(layer, (px, py), fade_mask)
    elif clamped_alpha >= 1.0:
        dst.paste(layer, (px, py), layer)
    else:
        fade_mask = layer.getchannel("A").point(lambda v: round(v * clamped_alpha))
        dst.paste(layer, (px, py), fade_mask)


def image(c, path, x, y, w, h, alpha=1.0, fit="contain", radius=0, border=None):
    """Composite a cached image into box (x, y, w, h) on RGB canvas c.img with alpha fade, rounding, and border.

    No-ops when alpha <= 0 or the target rect falls outside c.img; clamps alpha > 1.0 to 1.0.
    Raises ValueError on invalid arguments/non-RGB c.img/corrupt images and FileNotFoundError/PermissionError on disk errors.
    """
    if not isinstance(getattr(c, "img", None), Image.Image):
        raise ValueError("image() requires a Ctx with a backing PIL.Image (pass img=img to Ctx)")
    if c.img.mode != "RGB":
        raise ValueError(f"image() requires an RGB backing PIL.Image, got mode {c.img.mode!r}")
    raw_path = os.fspath(path) if isinstance(path, (str, os.PathLike)) else None
    if not isinstance(raw_path, str) or not raw_path:
        raise ValueError(f"path must be a non-empty string or PathLike, got {path!r}")
    x_px = round(_require_number(x, "x"))
    y_px = round(_require_number(y, "y"))
    w_val = _require_number(w, "w")
    h_val = _require_number(h, "h")
    w_px, h_px = round(w_val), round(h_val)
    if w_val <= 0 or h_val <= 0 or w_px <= 0 or h_px <= 0:
        raise ValueError(f"w and h must be positive, got ({w!r}, {h!r})")
    alpha_val = _require_number(alpha, "alpha")
    if fit not in _VALID_FITS:
        raise ValueError(f"unsupported fit={fit!r}: expected one of {_VALID_FITS}")
    radius_val = _require_number(radius, "radius")
    if radius_val < 0:
        raise ValueError(f"radius must be >= 0, got {radius!r}")
    radius_px = round(radius_val)
    border_rgb = _parse_border(border)

    if alpha_val <= 0:
        return
    clamped_alpha = min(1.0, alpha_val)

    fitted = _load_fitted_image(raw_path, w_px, h_px, fit, radius_px)
    pw, ph = fitted.size
    px = x_px + (w_px - pw) // 2
    py = y_px + (h_px - ph) // 2
    cw, ch = c.img.size
    if px >= cw or py >= ch or px + pw <= 0 or py + ph <= 0:
        return

    corner_radius = min(radius_px, pw // 2, ph // 2)
    if border_rgb is not None and corner_radius > 0:
        outer_mask = _rounded_mask(pw, ph, corner_radius)
        inner_mask = _rounded_mask(pw, ph, corner_radius, inset=2)
        border_fill = Image.new("RGBA", (pw, ph), (*border_rgb, 255))
        layer = Image.composite(fitted.convert("RGBA"), border_fill, inner_mask)
        layer.putalpha(ImageChops.multiply(layer.getchannel("A"), outer_mask))
        _paste_fitted(c.img, layer, px, py, clamped_alpha)
    else:
        _paste_fitted(c.img, fitted, px, py, clamped_alpha)
        if border_rgb is not None:
            ImageDraw.Draw(c.img, "RGBA").rectangle(
                [px, py, px + pw - 1, py + ph - 1],
                outline=(*border_rgb, round(255 * clamped_alpha)),
                width=2,
            )


def slide_image(c, path, alpha=1.0, fit="contain", full_bleed=False, caption_scrim=True):
    """Composite a slide image into SLIDE_SAFE_BOX or full canvas (0, 0, W, H) with an optional dark caption scrim.

    When full_bleed=True and caption_scrim=True, blends a dark scrim across y 915..1074 linearly with alpha.
    Raises ValueError on non-bool flags or invalid image() arguments, and FileNotFoundError/PermissionError on disk errors.
    """
    if not isinstance(full_bleed, bool):
        raise ValueError(f"full_bleed must be a bool, got {full_bleed!r}")
    if not isinstance(caption_scrim, bool):
        raise ValueError(f"caption_scrim must be a bool, got {caption_scrim!r}")
    if not full_bleed:
        x, y, w, h = SLIDE_SAFE_BOX
        image(c, path, x, y, w, h, alpha=alpha, fit=fit)
        return

    alpha_val = _require_number(alpha, "alpha")
    clamped_alpha = min(1.0, alpha_val)
    if caption_scrim and 0 < clamped_alpha < 1.0:
        if not isinstance(getattr(c, "img", None), Image.Image) or c.img.mode != "RGB":
            image(c, path, 0, 0, W, H, alpha=alpha_val, fit=fit)
            return
        scrim_box = (0, CAPTION_SCRIM_TOP, W, CAPTION_SCRIM_BOTTOM)
        prev_band = c.img.crop(scrim_box)
        image(c, path, 0, 0, W, H, alpha=alpha_val, fit=fit)
        band_full = prev_band.copy()
        image(Ctx(None, 0.0, (), 0.0, img=band_full), path, 0, -CAPTION_SCRIM_TOP, W, H, alpha=1.0, fit=fit)
        scrim_h = CAPTION_SCRIM_BOTTOM - CAPTION_SCRIM_TOP
        ImageDraw.Draw(band_full, "RGBA").rectangle(
            [0, 0, W - 1, scrim_h - 1],
            fill=(*BG, round(255 * CAPTION_SCRIM_ALPHA)),
        )
        c.img.paste(Image.blend(prev_band, band_full, clamped_alpha), (0, CAPTION_SCRIM_TOP))
    else:
        image(c, path, 0, 0, W, H, alpha=alpha_val, fit=fit)
        if caption_scrim and clamped_alpha > 0:
            ImageDraw.Draw(c.img, "RGBA").rectangle(
                [0, CAPTION_SCRIM_TOP, W - 1, CAPTION_SCRIM_BOTTOM - 1],
                fill=(*BG, round(255 * CAPTION_SCRIM_ALPHA)),
            )


# ---------- audio, captions, render ----------

def _work_tmp():
    if WORK_TMP:
        os.makedirs(WORK_TMP, exist_ok=True)
    return WORK_TMP


def _ffmpeg_exe():
    exe = shutil.which("ffmpeg")
    if exe:
        return exe
    import imageio_ffmpeg

    return imageio_ffmpeg.get_ffmpeg_exe()


def _kokoro():
    global _kokoro_model
    if _kokoro_model is None:
        from kokoro_onnx import Kokoro

        files = []
        for name in ("kokoro-v1.0.onnx", "voices-v1.0.bin"):
            path = os.path.join(KOKORO_DIR, name)
            if not os.path.exists(path):
                print(f"downloading {name} to {KOKORO_DIR} (once, ~350 MB total)", file=sys.stderr)
                os.makedirs(KOKORO_DIR, exist_ok=True)
                urllib.request.urlretrieve(
                    f"https://github.com/thewh1teagle/kokoro-onnx/releases/download/model-files-v1.0/{name}",
                    path + ".part",
                )
                os.replace(path + ".part", path)
            files.append(path)
        _kokoro_model = Kokoro(*files)
    return _kokoro_model


def _cache_key(s, prev):
    if TTS == "elevenlabs":
        key = (TTS, VOICE, os.environ.get("ELEVEN_MODEL", "eleven_multilingual_v2"), s, prev)
    elif TTS == "kokoro":
        key = (TTS, VOICE, os.environ.get("SPEED", "1.0"), s)
    elif TTS == "say":
        key = (TTS, VOICE, RATE, s)
    else:
        key = (TTS, VOICE, s)
    return hashlib.sha256(repr(key).encode("utf-8")).hexdigest()


def synth(s, prev):
    """16-bit mono PCM at SR for sentence s; prev is the sentence before it (ElevenLabs uses it for continuity)."""
    if TTS == "say":
        with tempfile.NamedTemporaryFile(suffix=".wav", dir=_work_tmp()) as f:
            subprocess.run(
                ["say", "-v", VOICE, "-r", RATE, "--file-format=WAVE", f"--data-format=LEI16@{SR}", "-o", f.name, s],
                check=True,
            )
            with wave.open(f.name) as w:
                return w.readframes(w.getnframes())
    if TTS == "kokoro":
        import numpy as np

        samples, sr = _kokoro().create(s, voice=VOICE, speed=float(os.environ.get("SPEED", "1.0")), lang="en-us")
        assert sr == SR, sr
        return (np.clip(samples, -1, 1) * 32767).astype("<i2").tobytes()
    if TTS == "elevenlabs":
        body = {
            "text": s,
            "model_id": os.environ.get("ELEVEN_MODEL", "eleven_multilingual_v2"),
            "previous_text": prev,
        }
        req = urllib.request.Request(
            f"https://api.elevenlabs.io/v1/text-to-speech/{VOICE}?output_format=pcm_{SR}",
            json.dumps(body).encode("utf-8"),
            {"xi-api-key": os.environ["ELEVENLABS_API_KEY"], "Content-Type": "application/json"},
        )
        with urllib.request.urlopen(req, timeout=120) as r:
            return r.read()
    sys.exit(f"unknown TTS={TTS!r}: use kokoro, elevenlabs or say")


def speak(s, prev=""):
    """Cached synth: identical lines are never synthesized (or billed) twice, so preview + render cost one pass."""
    path = os.path.join(CACHE_DIR, _cache_key(s, prev) + ".pcm")
    if not os.path.exists(path):
        os.makedirs(CACHE_DIR, exist_ok=True)
        with open(path + ".part", "wb") as f:
            f.write(synth(s, prev))
        os.replace(path + ".part", path)
    with open(path, "rb") as f:
        pcm = f.read()
    return pcm, len(pcm) / 2 / SR


def spoken_form(s, spoken):
    for written, said in spoken:
        s = s.replace(written, said)
    return s


def build_audio(tmp, scenes, spoken, write_wav=True):
    """Speak every beat; return the narration wav path (or None in preview) and per-scene (starts, ends, duration)."""
    pcm, timeline, prev = bytearray(), [], ""
    silence = lambda s: b"\x00\x00" * int(SR * s)
    for si, (_, beats) in enumerate(scenes):
        starts, ends, t = [], [], LEAD
        if write_wav:
            pcm += silence(LEAD)
        for bi, beat in enumerate(beats):
            said = spoken_form(beat, spoken)
            frames, secs = speak(said, prev)
            prev = said
            starts.append(t)
            ends.append(t + secs)
            if write_wav:
                pcm += frames
            gap = GAP if bi < len(beats) - 1 else TAIL
            if write_wav:
                pcm += silence(gap)
            t += secs + gap
        timeline.append((starts, ends, t))
        print(f"scene {si + 1}: {t:.1f}s", file=sys.stderr)
    if not write_wav:
        return None, timeline
    path = os.path.join(tmp, "narration.wav")
    with wave.open(path, "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(SR)
        w.writeframes(bytes(pcm))
    return path, timeline


def caption_page(s, progress):
    """The two-line page of caption s to show when `progress` (0-1) of the beat has been spoken, weighted by characters."""
    lines = textwrap.wrap(s, 96)
    pages = [lines[i:i + 2] for i in range(0, len(lines), 2)] or [[]]
    sizes = [sum(len(line) for line in p) for p in pages]
    k, acc = 0, sizes[0]
    while k < len(pages) - 1 and progress * sum(sizes) > acc:
        k += 1
        acc += sizes[k]
    return pages[k]


def caption(d, s, progress):
    lines = caption_page(s, progress)
    for i, line in enumerate(lines):
        d.text((W / 2, 975 + i * 40 - (len(lines) - 1) * 20), line, font=font("sans", 32), fill=MUTE, anchor="mm")


def frame(draw, beats, starts, ends, dur, t, si, n_scenes, elapsed, total):
    img = Image.new("RGB", (W, H), BG)
    d = ImageDraw.Draw(img)
    c = Ctx(d, t, starts, dur, img=img)
    draw(c)
    if beats and starts:
        b = c.beat()
        caption(d, beats[b], seg(t, starts[b], ends[b]))
    safe_total = max(total, 1e-6)
    d.rectangle([0, H - PROGRESS_BAR_H, W * min(1.0, (elapsed + t) / safe_total), H], fill=MAIN)
    text(d, (W - 110, 80), f"{si + 1} / {n_scenes}", 24, MUTE, kind="mono", anchor="ra")
    return img


def render(scenes, out, spoken=()):
    """scenes: [(draw_fn, [beat, ...]), ...]; spoken: [(written, said), ...] replacements for the voice only.
    With --preview on the command line, writes contact sheets to <out stem>_preview/ instead of the MP4."""
    preview = "--preview" in sys.argv
    with tempfile.TemporaryDirectory(dir=_work_tmp()) as tmp:
        wav, timeline = build_audio(tmp, scenes, spoken, write_wav=not preview)
        total = sum(dur for _, _, dur in timeline)
        if preview:
            sheet_dir = os.path.splitext(out)[0] + "_preview"
            os.makedirs(sheet_dir, exist_ok=True)
            elapsed = 0.0
            for si, ((draw, beats), (starts, ends, dur)) in enumerate(zip(scenes, timeline)):
                # One shot per beat, taken just before the next beat starts: everything that beat reveals is on screen.
                shots = [
                    frame(
                        draw,
                        beats,
                        starts,
                        ends,
                        dur,
                        (starts[i + 1] if i + 1 < len(starts) else dur) - 0.05,
                        si,
                        len(scenes),
                        elapsed,
                        total,
                    )
                    for i in range(len(beats))
                ]
                cols, tw, th = 2, W // 2, H // 2
                rows = max(1, math.ceil(len(shots) / cols))
                sheet = Image.new("RGB", (cols * tw, rows * th), RULE)
                for i, shot in enumerate(shots):
                    sheet.paste(shot.resize((tw - 4, th - 4)), ((i % cols) * tw + 2, (i // cols) * th + 2))
                sheet.save(os.path.join(sheet_dir, f"scene-{si + 1:02d}.png"))
                elapsed += dur
            print(f"wrote {sheet_dir}/scene-*.png ({total:.0f}s of narration)", file=sys.stderr)
            return

        cmd = [
            _ffmpeg_exe(),
            "-y",
            "-loglevel",
            "error",
            "-f",
            "rawvideo",
            "-pix_fmt",
            "rgb24",
            "-s",
            f"{W}x{H}",
            "-r",
            str(FPS),
            "-i",
            "-",
            "-i",
            wav,
            "-c:v",
            "libx264",
            "-preset",
            "veryfast",
            "-crf",
            "20",
            "-pix_fmt",
            "yuv420p",
            "-c:a",
            "aac",
            "-b:a",
            "128k",
            "-shortest",
            out,
        ]
        proc = subprocess.Popen(cmd, stdin=subprocess.PIPE, stderr=subprocess.PIPE)
        elapsed = 0.0
        frames_written = 0
        try:
            for si, ((draw, beats), (starts, ends, dur)) in enumerate(zip(scenes, timeline)):
                target_frames = round((elapsed + dur) * FPS)
                n_frames = max(1, target_frames - frames_written)
                for f in range(n_frames):
                    t = min(dur, f / FPS)
                    proc.stdin.write(
                        frame(draw, beats, starts, ends, dur, t, si, len(scenes), elapsed, total).tobytes()
                    )
                frames_written += n_frames
                elapsed += dur
        except BrokenPipeError:
            pass
        finally:
            if proc.stdin:
                try:
                    proc.stdin.close()
                except OSError:
                    pass
        stderr = proc.stderr.read().decode("utf-8", errors="replace").strip() if proc.stderr else ""
        if proc.stderr:
            proc.stderr.close()
        if proc.wait():
            detail = f": {stderr}" if stderr else ""
            sys.exit(f"ffmpeg failed with exit code {proc.returncode}{detail}")
        print(f"wrote {out} ({total:.0f}s)", file=sys.stderr)


if __name__ == "__main__":
    # Self-checks for paging, timing math, cache keys, empty-input guards, and diagram helpers.
    long_text = " ".join(f"word{i}" for i in range(80))
    first, last = caption_page(long_text, 0.0), caption_page(long_text, 1.0)
    assert first[0].startswith("word0") and last[-1].endswith("word79") and first != last, (first, last)
    assert caption_page("short", 0.5) == ["short"]

    # seg() guard when b <= a
    assert seg(0.5, 1.0, 1.0) == 0.0
    assert seg(1.0, 1.0, 1.0) == 1.0
    assert seg(1.5, 2.0, 1.0) == 1.0
    assert seg(0.5, 2.0, 1.0) == 0.0

    # Cache key excludes prev on kokoro, includes prev + ELEVEN_MODEL on elevenlabs
    saved_tts, saved_model = TTS, os.environ.get("ELEVEN_MODEL")
    try:
        TTS = "kokoro"
        assert _cache_key("hello", "prev A") == _cache_key("hello", "prev B")
        TTS = "elevenlabs"
        assert _cache_key("hello", "prev A") != _cache_key("hello", "prev B")
        os.environ["ELEVEN_MODEL"] = "model_a"
        k_a = _cache_key("hello", "prev A")
        os.environ["ELEVEN_MODEL"] = "model_b"
        k_b = _cache_key("hello", "prev A")
        assert k_a != k_b
    finally:
        TTS = saved_tts
        if saved_model is None:
            os.environ.pop("ELEVEN_MODEL", None)
        else:
            os.environ["ELEVEN_MODEL"] = saved_model

    # Empty-input guards and diagram helper smoke check
    img = Image.new("RGB", (W, H), BG)
    draw_ctx = ImageDraw.Draw(img)
    empty_ctx = Ctx(draw_ctx, 0.0, [], 1.0)
    assert empty_ctx.beat() == 0
    assert empty_ctx.at(0) == 0.0
    assert code_height([]) == 0
    code(draw_ctx, 110, 260, [])
    bullets(empty_ctx, [])
    box(draw_ctx, 110, 260, 320, 140, "Node A", lines=["line 1", "line 2"])
    arrow(draw_ctx, 430, 330, 620, 330, label="calls")
    pill(draw_ctx, 110, 440, "READY")

    # Image & slide compositing self-checks (synthetic PNGs in temp dir)
    def _expect_error(exc_type, fn, canvas_ref=None):
        before_px = canvas_ref.tobytes() if canvas_ref is not None else None
        before_cache = dict(_image_cache)
        try:
            fn()
        except exc_type:
            if before_px is not None:
                assert canvas_ref.tobytes() == before_px, "canvas mutated on error"
            assert _image_cache == before_cache, "cache mutated on error"
            return
        raise AssertionError(f"expected {exc_type.__name__}")

    from pathlib import Path

    with tempfile.TemporaryDirectory(dir=_work_tmp()) as tmp_assets:
        wide_path = os.path.join(tmp_assets, "wide.png")
        Image.new("RGB", (200, 100), (0, 200, 0)).save(wide_path)

        cover_src = Image.new("RGB", (200, 100), (220, 0, 0))
        ImageDraw.Draw(cover_src).rectangle([50, 0, 149, 99], fill=(0, 0, 220))
        cover_path = os.path.join(tmp_assets, "cover.png")
        cover_src.save(cover_path)

        strip_path = os.path.join(tmp_assets, "strip.png")
        Image.new("RGB", (4000, 1), (10, 180, 90)).save(strip_path)

        rgba_src = Image.new("RGBA", (100, 100), (0, 0, 255, 0))
        ImageDraw.Draw(rgba_src).rectangle([0, 0, 49, 99], fill=(255, 0, 0, 255))
        ImageDraw.Draw(rgba_src).rectangle([50, 0, 74, 99], fill=(200, 100, 50, 128))
        rgba_path = os.path.join(tmp_assets, "rgba.png")
        rgba_src.save(rgba_path)

        red_path = os.path.join(tmp_assets, "red.png")
        Image.new("RGB", (100, 100), (255, 0, 0)).save(red_path)

        white_slide_path = os.path.join(tmp_assets, "slide.png")
        Image.new("RGB", (W, H), (240, 240, 240)).save(white_slide_path)

        gray16_path = os.path.join(tmp_assets, "gray16.png")
        Image.new("I;16", (20, 20), 32768).save(gray16_path)

        bad_file_path = os.path.join(tmp_assets, "corrupt.png")
        with open(bad_file_path, "wb") as fh:
            fh.write(b"not a png")

        # 1. Ctx img propagation, contain, cover (including extreme 4000x1 aspect ratio), PathLike, 16-bit gray
        _image_cache.clear()
        _image_sig.clear()
        canvas = Image.new("RGB", (W, H), BG)
        ctx = Ctx(ImageDraw.Draw(canvas), 0.0, [0.0], 1.0, img=canvas)
        assert ctx.img is canvas

        image(ctx, Path(wide_path), 100, 250, 200, 200, fit="contain")
        assert canvas.getpixel((200, 350)) == (0, 200, 0), canvas.getpixel((200, 350))
        assert canvas.getpixel((200, 260)) == BG, canvas.getpixel((200, 260))
        assert canvas.getpixel((200, 440)) == BG, canvas.getpixel((200, 440))

        image(ctx, cover_path, 400, 250, 100, 100, fit="cover")
        for px_xy in ((402, 300), (450, 300), (497, 300)):
            assert canvas.getpixel(px_xy) == (0, 0, 220), (px_xy, canvas.getpixel(px_xy))

        image(ctx, strip_path, 520, 250, 100, 100, fit="cover")
        assert canvas.getpixel((570, 300)) == (10, 180, 90), canvas.getpixel((570, 300))

        image(ctx, gray16_path, 640, 250, 20, 20)
        assert canvas.getpixel((650, 260)) == (128, 128, 128), canvas.getpixel((650, 260))

        # 2. RGBA alpha fade (transparent stays BG, opaque & semi-transparent scale by alpha) + alpha > 1 clamping
        alpha_canvas = Image.new("RGB", (W, H), BG)
        alpha_ctx = Ctx(ImageDraw.Draw(alpha_canvas), 0.0, [0.0], 1.0, img=alpha_canvas)
        image(alpha_ctx, rgba_path, 100, 250, 100, 100, alpha=0.5, fit="contain")
        assert alpha_canvas.getpixel((190, 300)) == BG, alpha_canvas.getpixel((190, 300))
        expected_opaque = mix((255, 0, 0), BG, 0.5)
        got_opaque = alpha_canvas.getpixel((120, 300))
        assert all(abs(g - e) <= 2 for g, e in zip(got_opaque, expected_opaque)), (got_opaque, expected_opaque)
        expected_semi = mix((200, 100, 50), BG, (128 / 255.0) * 0.5)
        got_semi = alpha_canvas.getpixel((160, 300))
        assert all(abs(g - e) <= 2 for g, e in zip(got_semi, expected_semi)), (got_semi, expected_semi)
        image(alpha_ctx, red_path, 260, 250, 40, 40, alpha=1.5)
        assert alpha_canvas.getpixel((280, 270)) == (255, 0, 0)

        # 3. alpha <= 0 no-op (zero pixel writes, zero cache fill) + off-canvas int32 overflow guard
        _image_cache.clear()
        _image_sig.clear()
        noop_canvas = Image.new("RGB", (W, H), BG)
        noop_ctx = Ctx(ImageDraw.Draw(noop_canvas), 0.0, [0.0], 1.0, img=noop_canvas)
        before_bytes = noop_canvas.tobytes()
        image(noop_ctx, red_path, 100, 250, 100, 100, alpha=0.0, border=MAIN)
        image(noop_ctx, red_path, 100, 250, 100, 100, alpha=-0.5, border=MAIN)
        slide_image(noop_ctx, white_slide_path, alpha=0.0, full_bleed=True, caption_scrim=True)
        assert noop_canvas.tobytes() == before_bytes
        assert len(_image_cache) == 0, _image_cache
        image(noop_ctx, red_path, 1e10, 0, 50, 50)
        image(noop_ctx, red_path, -200, 0, 50, 50)
        assert noop_canvas.tobytes() == before_bytes

        # 4. Rounded corners, optional border fade over light canvas, and zero corner bleed with radius + border
        round_canvas = Image.new("RGB", (W, H), BG)
        round_ctx = Ctx(ImageDraw.Draw(round_canvas), 0.0, [0.0], 1.0, img=round_canvas)
        image(round_ctx, red_path, 100, 250, 100, 100, radius=24)
        assert round_canvas.getpixel((100, 250)) == BG, round_canvas.getpixel((100, 250))
        assert round_canvas.getpixel((199, 349)) == BG, round_canvas.getpixel((199, 349))
        assert round_canvas.getpixel((150, 300)) == (255, 0, 0), round_canvas.getpixel((150, 300))

        image(round_ctx, red_path, 250, 250, 100, 100, radius=0, border=MAIN)
        assert round_canvas.getpixel((250, 300)) == MAIN, round_canvas.getpixel((250, 300))
        assert round_canvas.getpixel((300, 300)) == (255, 0, 0), round_canvas.getpixel((300, 300))

        # Rounded border over BG must have zero red bleed on or outside the border arc (r > 22.5).
        rb_canvas = Image.new("RGB", (W, H), BG)
        rb_ctx = Ctx(ImageDraw.Draw(rb_canvas), 0.0, [0.0], 1.0, img=rb_canvas)
        image(rb_ctx, red_path, 100, 250, 100, 100, radius=24, border=MAIN)
        assert rb_canvas.getpixel((100, 250)) == BG
        assert rb_canvas.getpixel((150, 300)) == (255, 0, 0)
        for dy in range(24):
            for dx in range(24):
                if math.hypot(23.5 - dx, 23.5 - dy) > 22.5:
                    r, g, b = rb_canvas.getpixel((100 + dx, 250 + dy))
                    assert not (r > b + 40 and r > g + 40), ((dx, dy), (r, g, b))

        # Border fade over light background must blend transparently, never pop dark toward BG.
        light_canvas = Image.new("RGB", (W, H), (240, 240, 240))
        light_ctx = Ctx(None, 0.0, [0.0], 1.0, img=light_canvas)
        image(light_ctx, red_path, 50, 50, 100, 100, alpha=0.1, radius=0, border=MAIN)
        faded_edge = light_canvas.getpixel((50, 100))
        assert all(ch > 200 for ch in faded_edge), faded_edge

        # 5. slide_image safe-frame default, full_bleed + monotonic scrim fade, & frame() integration
        safe_canvas = Image.new("RGB", (W, H), BG)
        safe_ctx = Ctx(ImageDraw.Draw(safe_canvas), 0.0, [0.0], 1.0, img=safe_canvas)
        slide_image(safe_ctx, white_slide_path)
        assert safe_canvas.getpixel((W // 2, 565)) == (240, 240, 240)
        assert safe_canvas.getpixel((110, 120)) == BG
        assert safe_canvas.getpixel((50, 565)) == BG
        assert safe_canvas.getpixel((W // 2, 975)) == BG

        bleed_canvas = Image.new("RGB", (W, H), BG)
        bleed_ctx = Ctx(ImageDraw.Draw(bleed_canvas), 0.0, [0.0], 1.0, img=bleed_canvas)
        slide_image(bleed_ctx, white_slide_path, full_bleed=True, caption_scrim=True)
        assert bleed_canvas.getpixel((50, 50)) == (240, 240, 240)
        scrim_full = bleed_canvas.getpixel((W // 2, 975))
        assert all(ch < 70 for ch in scrim_full), scrim_full
        assert bleed_canvas.getpixel((W // 2, 1076)) == (240, 240, 240)

        fade_bleed = Image.new("RGB", (W, H), BG)
        fade_ctx = Ctx(ImageDraw.Draw(fade_bleed), 0.0, [0.0], 1.0, img=fade_bleed)
        slide_image(fade_ctx, white_slide_path, alpha=0.5, full_bleed=True, caption_scrim=True)
        scrim_mid = fade_bleed.getpixel((W // 2, 975))
        assert all(m <= f for m, f in zip(scrim_mid, scrim_full)), (scrim_mid, scrim_full)

        noscrim_canvas = Image.new("RGB", (W, H), BG)
        noscrim_ctx = Ctx(ImageDraw.Draw(noscrim_canvas), 0.0, [0.0], 1.0, img=noscrim_canvas)
        slide_image(noscrim_ctx, white_slide_path, full_bleed=True, caption_scrim=False)
        assert noscrim_canvas.getpixel((W // 2, 975)) == (240, 240, 240)

        rendered = frame(
            lambda c: slide_image(c, white_slide_path, full_bleed=True, caption_scrim=True),
            ["Slide caption"],
            [0.0],
            [1.0],
            1.0,
            0.5,
            0,
            1,
            0.0,
            1.0,
        )
        assert rendered.getpixel((50, 50)) == (240, 240, 240)
        assert rendered.getpixel((10, H - 3)) == MAIN

        # 6. Cache hit, RGB opaque fast-path caching, and disk-edit/delete invalidation
        _image_cache.clear()
        _image_sig.clear()
        cache_canvas = Image.new("RGB", (W, H), BG)
        cache_ctx = Ctx(ImageDraw.Draw(cache_canvas), 0.0, [0.0], 1.0, img=cache_canvas)
        image(cache_ctx, red_path, 100, 250, 120, 120, fit="contain", radius=0)
        rgb_key = (os.path.realpath(red_path), 120, 120, "contain", 0)
        assert len(_image_cache) == 1 and _image_cache[rgb_key].mode == "RGB"
        cached_obj = _image_cache[rgb_key]
        alt_path = os.path.join(tmp_assets, ".", "red.png")
        image(cache_ctx, alt_path, 300, 250, 120, 120, fit="contain", radius=0)
        assert len(_image_cache) == 1 and _image_cache[rgb_key] is cached_obj
        image(cache_ctx, red_path, 300, 250, 120, 120, fit="cover", radius=8)
        assert len(_image_cache) == 2

        mutable_path = os.path.join(tmp_assets, "mutable.png")
        Image.new("RGB", (40, 40), (200, 0, 0)).save(mutable_path)
        image(cache_ctx, mutable_path, 500, 250, 40, 40)
        assert cache_canvas.getpixel((520, 270)) == (200, 0, 0)
        replacement_path = os.path.join(tmp_assets, "mutable.next.png")
        Image.new("RGB", (40, 40), (0, 0, 200)).save(replacement_path)
        os.replace(replacement_path, mutable_path)
        image(cache_ctx, mutable_path, 500, 250, 40, 40)
        assert cache_canvas.getpixel((520, 270)) == (0, 0, 200)
        os.remove(mutable_path)
        _expect_error(FileNotFoundError, lambda: image(cache_ctx, mutable_path, 500, 250, 40, 40), cache_canvas)

        # 7. Fresh-fixture missing file, non-RGB canvas, and invalid arguments fail closed with unchanged state
        _image_cache.clear()
        _image_sig.clear()
        err_canvas = Image.new("RGB", (W, H), BG)
        err_ctx = Ctx(ImageDraw.Draw(err_canvas), 0.0, [0.0], 1.0, img=err_canvas)
        rgba_ctx = Ctx(None, 0.0, [], 1.0, img=Image.new("RGBA", (20, 20), (0, 0, 0, 255)))
        gray_ctx = Ctx(None, 0.0, [], 1.0, img=Image.new("L", (20, 20), 0))

        _expect_error(FileNotFoundError, lambda: image(err_ctx, os.path.join(tmp_assets, "missing.png"), 0, 0, 50, 50), err_canvas)
        _expect_error(ValueError, lambda: image(err_ctx, tmp_assets, 0, 0, 50, 50), err_canvas)
        _expect_error(ValueError, lambda: image(err_ctx, bad_file_path, 0, 0, 50, 50), err_canvas)
        _expect_error(ValueError, lambda: image(empty_ctx, red_path, 0, 0, 50, 50), err_canvas)
        _expect_error(ValueError, lambda: image(empty_ctx, red_path, 0, 0, 50, 50, alpha=0.0), err_canvas)
        _expect_error(ValueError, lambda: image(rgba_ctx, red_path, 0, 0, 10, 10))
        _expect_error(ValueError, lambda: image(gray_ctx, red_path, 0, 0, 10, 10))
        _expect_error(ValueError, lambda: image(err_ctx, "", 0, 0, 50, 50), err_canvas)
        _expect_error(ValueError, lambda: image(err_ctx, None, 0, 0, 50, 50), err_canvas)
        _expect_error(ValueError, lambda: image(err_ctx, red_path, 0, 0, 0, 50), err_canvas)
        _expect_error(ValueError, lambda: image(err_ctx, red_path, 0, 0, 0.4, 50), err_canvas)
        _expect_error(ValueError, lambda: image(err_ctx, red_path, 0, 0, 50, -1), err_canvas)
        _expect_error(ValueError, lambda: image(err_ctx, red_path, 0, 0, True, 50), err_canvas)
        _expect_error(ValueError, lambda: image(err_ctx, red_path, 0, 0, 50, 50, fit="stretch"), err_canvas)
        _expect_error(ValueError, lambda: image(err_ctx, red_path, 0, 0, 50, 50, radius=-4), err_canvas)
        _expect_error(ValueError, lambda: image(err_ctx, red_path, 0, 0, 50, 50, alpha=float("nan")), err_canvas)
        _expect_error(ValueError, lambda: image(err_ctx, red_path, 0, 0, 50, 50, alpha=float("inf")), err_canvas)
        _expect_error(ValueError, lambda: image(err_ctx, red_path, 0, 0, 50, 50, border="red"), err_canvas)
        _expect_error(ValueError, lambda: image(err_ctx, red_path, 0, 0, 50, 50, border=(1, 2)), err_canvas)
        _expect_error(ValueError, lambda: image(err_ctx, red_path, 0, 0, 50, 50, border=(300, 0, 0)), err_canvas)
        _expect_error(ValueError, lambda: image(err_ctx, red_path, 0, 0, 50, 50, border=(-1, 0, 0)), err_canvas)
        _expect_error(ValueError, lambda: image(err_ctx, red_path, 0, 0, 50, 50, border=(True, 0, 0)), err_canvas)
        _expect_error(ValueError, lambda: slide_image(err_ctx, red_path, full_bleed="false"), err_canvas)
        _expect_error(ValueError, lambda: slide_image(err_ctx, red_path, caption_scrim="no"), err_canvas)
        _image_cache.clear()
        _image_sig.clear()
    print("ok")
