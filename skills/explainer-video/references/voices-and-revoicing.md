# Voices, TTS Backends, and Re-Voicing

Read this reference only when changing the default voice/backend or re-voicing an existing scene file.

## Backends (`TTS` env var)

| `TTS` | Default `VOICE` | Extra env vars | Notes |
|---|---|---|---|
| `kokoro` *(default)* | `af_heart` | `SPEED` (float, default `1.0`) | Local, free, downloads ~350 MB model once into `$KOKORO_DIR` (`$OWO_VIDEO_CACHE_DIR/kokoro` or `$XDG_CACHE_HOME/kokoro` or `~/.cache/kokoro`). |
| `elevenlabs` | `JBFqnCBsd6RMkjVDRZzb` (George) | `ELEVENLABS_API_KEY` (required), `ELEVEN_MODEL` (default `eleven_multilingual_v2`) | Cloud API; passes `previous_text` for sentence continuity. |
| `say` | `Samantha` | `RATE` (wpm, default `180`) | macOS built-in TTS, zero downloads, works offline. |

### Examples

```sh
# Kokoro with a different voice and slightly faster pace
TTS=kokoro VOICE=am_michael SPEED=1.08 uv run -p 3.12 --with imageio-ffmpeg --with pillow --with kokoro-onnx python -B <scene_file>.py

# macOS built-in say (offline, no model download)
TTS=say VOICE=Daniel RATE=185 uv run -p 3.12 --with imageio-ffmpeg --with pillow python -B <scene_file>.py

# ElevenLabs (key from secret-access / env, never hardcoded)
TTS=elevenlabs VOICE=JBFqnCBsd6RMkjVDRZzb uv run -p 3.12 --with imageio-ffmpeg --with pillow python -B <scene_file>.py
```

## TTS Cache and Paths

Synthesized 24 kHz 16-bit mono PCM clips are cached in `$CACHE_DIR` (`$OWO_VIDEO_CACHE_DIR/video-tts`, falling back to `$XDG_CACHE_HOME/video-tts`, then `~/.cache/video-tts`):
- For `kokoro`, the cache key is `(TTS, VOICE, SPEED, text)`.
- For `say`, the cache key is `(TTS, VOICE, RATE, text)`.
- For `elevenlabs`, the cache key is `(TTS, VOICE, ELEVEN_MODEL, text, prev)` so sentence-continuity changes re-synthesize cleanly.

Because `--preview` and full renders share this cache, previewing first and then rendering only synthesizes each unique beat once.

## Re-Voicing an Existing Scene Script

1. Locate the existing `<scene_file>.py` and verify it imports `engine.py` (update its `sys.path` if it pointed at a legacy skill path).
2. Run `--preview` with the desired `TTS` / `VOICE` / `SPEED` / `RATE` env vars to verify beat timing and captions still fit inside the safe frame.
3. Run the full render without `--preview` to produce the re-voiced MP4.
4. Spot-check 3 extracted frames and deliver via `artifact open`.
