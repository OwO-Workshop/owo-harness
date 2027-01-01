#!/usr/bin/env python3
"""Agent status line: <model>·<effort> │ ctx <used%> <tokens> │ 5h <used%> ⟳<reset> │ 7d <used%> ⟳<reset> │ pace <±%>

Reads one JSON object on stdin, prints one formatted line on stdout, and caches plan-window
usage to `$OWO_HOME/cache/usage.txt` for OwO Monitor (`owo-monitor`). Python stdlib only;
never exits non-zero on malformed input.
"""

import json
import math
import os
import stat
import sys
import tempfile
import time

# Default active context-token path, legacy cumulative fallback, and dict fields summed for current_usage.
DEFAULT_CONTEXT_TOKENS_PATH = "context_window.current_usage"
FALLBACK_CONTEXT_TOKENS_PATH = "context_window.total_input_tokens"
CURRENT_USAGE_TOKEN_KEYS = (
    "input_tokens",
    "cache_creation_input_tokens",
    "cache_read_input_tokens",
)

# Default dotted JSON paths per harness field. Override via OWO_STATUSLINE_FIELDS_JSON.
FIELDS = {
    "model": "model.display_name",
    "effort": "effort.level",
    "context_used_percentage": "context_window.used_percentage",
    "context_tokens": DEFAULT_CONTEXT_TOKENS_PATH,
    "five_hour_used_percentage": "rate_limits.five_hour.used_percentage",
    "five_hour_resets_at": "rate_limits.five_hour.resets_at",
    "seven_day_used_percentage": "rate_limits.seven_day.used_percentage",
    "seven_day_resets_at": "rate_limits.seven_day.resets_at",
}

NO_COLOR = bool(os.environ.get("NO_COLOR"))

# ANSI SGR palette aligned with owo-brand-kit/tokens/tokens.json (green=32, yellow=33, red=31).
_SGR = {
    "dim": "2",
    "bold": "1",
    "green": "32",
    "yellow": "33",
    "red": "31",
    "bold_red": "1;31",
}

# Upper-exclusive percentage ceilings for context and plan-window colour scales.
CTX_THRESHOLDS = [(60, "green"), (80, "yellow"), (90, "red"), (101, "bold_red")]
WINDOW_THRESHOLDS = [(50, "green"), (80, "yellow"), (90, "red"), (101, "bold_red")]

# Length of the 7-day plan quota window in seconds, used for even-burn pace calculation.
SEVEN_DAYS_SECONDS = 7 * 24 * 3600

# Default and legacy harness home directory names under $HOME (4-step $OWO_HOME contract).
DEFAULT_OWO_DIR_NAME = ".owo"
LEGACY_OWO_DIR_NAME = "context"


def paint(text, key):
    """Wrap text in ANSI SGR escapes unless NO_COLOR is set and non-empty."""
    return text if NO_COLOR else "\033[{}m{}\033[0m".format(_SGR[key], text)


def _strip_trailing_slashes(path):
    """Strip trailing slashes while keeping a bare root slash intact."""
    while len(path) > 1 and path.endswith("/"):
        path = path[:-1]
    return path


def resolve_owo_home():
    """Resolve $OWO_HOME using the 4-step harness contract:
    1. Explicit non-empty OWO_HOME
    2. $HOME/.owo if it exists (directory or symlink)
    3. $HOME/context if it exists (legacy fallback)
    4. $HOME/.owo default
    Returns None when both OWO_HOME and HOME are unset/empty.
    """
    explicit = os.environ.get("OWO_HOME")
    if explicit:
        return _strip_trailing_slashes(explicit)
    home = os.environ.get("HOME")
    if not home:
        return None
    home = _strip_trailing_slashes(home)
    default_dir = os.path.join(home, DEFAULT_OWO_DIR_NAME)
    if os.path.lexists(default_dir):
        return default_dir
    legacy_dir = os.path.join(home, LEGACY_OWO_DIR_NAME)
    if os.path.lexists(legacy_dir):
        return legacy_dir
    return default_dir


def _parse_fields_override():
    """Parse optional OWO_STATUSLINE_FIELDS_JSON overrides into a dict of valid overrides."""
    raw_override = os.environ.get("OWO_STATUSLINE_FIELDS_JSON")
    if not raw_override:
        return {}
    try:
        parsed = json.loads(raw_override)
    except ValueError:
        return {}
    if not isinstance(parsed, dict):
        return {}
    return {
        key: parsed[key]
        for key in FIELDS
        if key in parsed and (parsed[key] is None or isinstance(parsed[key], str))
    }


def load_fields(overrides=None):
    """Return active field-path mappings, merging optional OWO_STATUSLINE_FIELDS_JSON overrides."""
    mapping = dict(FIELDS)
    mapping.update(_parse_fields_override() if overrides is None else overrides)
    return mapping


def _lookup_path(data, path):
    """Walk a dotted JSON path in `data`; return `(found, value)` distinguishing absent keys from null."""
    if not isinstance(path, str) or not path:
        return False, None
    cursor = data
    for segment in path.split("."):
        if not isinstance(cursor, dict) or segment not in cursor:
            return False, None
        cursor = cursor[segment]
    return True, cursor


def extract_field(data, fields, name):
    """Walk the dotted JSON path configured for `name` in `data`; return None when missing."""
    _, value = _lookup_path(data, fields.get(name))
    return value


def _sum_current_usage(raw):
    """Sum valid non-negative non-bool ints in a `current_usage` dict, or pass through scalars."""
    if not isinstance(raw, dict):
        return raw
    valid = [
        value
        for value in (raw.get(key) for key in CURRENT_USAGE_TOKEN_KEYS)
        if isinstance(value, int) and not isinstance(value, bool) and value >= 0
    ]
    return sum(valid) if valid else None


def extract_context_tokens(data, fields, allow_fallback=True):
    """Resolve context tokens, preferring `current_usage` with fallback only when absent on default path."""
    path = fields.get("context_tokens")
    found, raw = _lookup_path(data, path)
    if found:
        return _sum_current_usage(raw)
    if allow_fallback and path == DEFAULT_CONTEXT_TOKENS_PATH:
        _, fallback = _lookup_path(data, FALLBACK_CONTEXT_TOKENS_PATH)
        return fallback
    return None


def _parse_finite_float(value):
    """Parse a finite numeric value while rejecting booleans, NaN, infinities, and overflows."""
    if value is None or isinstance(value, bool):
        return None
    try:
        number = float(value)
    except (TypeError, ValueError, OverflowError):
        return None
    if not math.isfinite(number):
        return None
    return number


def _parse_int(value):
    """Parse a finite integer value while rejecting booleans, non-finite floats, and overflows."""
    if value is None or isinstance(value, bool):
        return None
    if isinstance(value, float) and not math.isfinite(value):
        return None
    try:
        return int(value)
    except (TypeError, ValueError, OverflowError):
        return None


def pct_num(value):
    """Round a numeric percentage to a whole integer, returning None on invalid input."""
    number = _parse_finite_float(value)
    if number is None:
        return None
    return int(round(number))


def colour_for(pct, table):
    """Pick the first colour whose exclusive upper bound exceeds `pct`."""
    for ceiling, colour in table:
        if pct < ceiling:
            return colour
    return "bold_red"


def fmt_tokens(value):
    """Format a token count as raw (<1k), rounded thousands (`268k`), or one-decimal millions (`1.2M`)."""
    count = _parse_int(value)
    if count is None or count < 0:
        return ""
    try:
        if count >= 1_000_000:
            return "{:.1f}M".format(count / 1_000_000.0)
        if count >= 1_000:
            return "{}k".format(int(round(count / 1_000.0)))
    except OverflowError:
        return ""
    return str(count)


def fmt_reset(epoch_seconds, now=None):
    """Format seconds remaining until `epoch_seconds` as the two largest units, or `now` if past."""
    target = _parse_int(epoch_seconds)
    if target is None:
        return ""
    current = int(time.time()) if now is None else now
    delta = target - current
    if delta <= 0:
        return "now"
    days, rem = divmod(delta, 86400)
    hours, rem = divmod(rem, 3600)
    minutes, _ = divmod(rem, 60)
    if days:
        return "{}d{}h".format(days, hours) if hours else "{}d".format(days)
    if hours:
        return "{}h{}m".format(hours, minutes) if minutes else "{}h".format(hours)
    return "{}m".format(minutes) if minutes else "<1m"


def pace_delta(seven_used_raw, seven_resets_raw, now=None):
    """Compute even-burn pace delta (elapsed % of 7d window minus actual 7d usage %)."""
    used = _parse_finite_float(seven_used_raw)
    resets_at = _parse_int(seven_resets_raw)
    if used is None or resets_at is None:
        return None
    current = int(time.time()) if now is None else now
    remaining = resets_at - current
    elapsed = max(0, min(SEVEN_DAYS_SECONDS, SEVEN_DAYS_SECONDS - remaining))
    return int(round(elapsed / float(SEVEN_DAYS_SECONDS) * 100.0 - used))


def cache_usage(plan_values, now=None):
    """Atomically write one 6-field tab-separated row to `$OWO_HOME/cache/usage.txt`.

    Skips writing when no parsed plan metric is valid so transient malformed payloads never
    clobber the last good cached row. Creates `$OWO_HOME/cache` with mode 0700, refuses
    symlinked cache directories fail-closed, and writes via `mkstemp` (mode 0600) + `os.replace`.
    Swallows I/O failures silently so the status line still prints.
    """
    current = int(time.time()) if now is None else now
    row = [
        current,
        pct_num(plan_values["five_hour_used_percentage"]),
        fmt_reset(plan_values["five_hour_resets_at"], current),
        pct_num(plan_values["seven_day_used_percentage"]),
        fmt_reset(plan_values["seven_day_resets_at"], current),
        pace_delta(
            plan_values["seven_day_used_percentage"],
            plan_values["seven_day_resets_at"],
            current,
        ),
    ]
    if not any(value not in (None, "") for value in row[1:]):
        return
    owo_home = resolve_owo_home()
    if not owo_home:
        return
    cache_dir = os.path.join(owo_home, "cache")
    cache_file = os.path.join(cache_dir, "usage.txt")
    tmp_path = None
    try:
        # Fail closed if cache_dir already exists as a symlink to avoid symlink traversal writes.
        if os.path.islink(cache_dir):
            return
        os.makedirs(cache_dir, mode=0o700, exist_ok=True)
        dir_stat = os.lstat(cache_dir)
        if not stat.S_ISDIR(dir_stat.st_mode):
            return
        if hasattr(os, "geteuid") and dir_stat.st_uid != os.geteuid():
            return
        os.chmod(cache_dir, 0o700)

        line = "\t".join("" if value is None else str(value) for value in row) + "\n"
        fd, tmp_path = tempfile.mkstemp(prefix=".usage.", suffix=".tmp", dir=cache_dir)
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(line)
        os.chmod(tmp_path, 0o600)
        os.replace(tmp_path, cache_file)
        tmp_path = None
    except OSError:
        if tmp_path is not None:
            try:
                os.unlink(tmp_path)
            except OSError:
                pass


def _clean_single_line(raw):
    """Strip non-printable control characters and collapse whitespace to one safe display line."""
    if not isinstance(raw, str):
        return ""
    printable = "".join(ch if ch.isprintable() else " " for ch in raw)
    return " ".join(printable.split())


def seg_model(data, fields):
    """Render `<model>·<effort>` with `?` when model is absent."""
    model = _clean_single_line(extract_field(data, fields, "model")) or "?"
    effort = _clean_single_line(extract_field(data, fields, "effort"))
    label = paint(model, "bold")
    return label + paint("·" + effort, "dim") if effort else label


def seg_context(data, fields, allow_fallback=True):
    """Render `ctx <used%> <tokens>`, or dim `ctx --` when context percentage is missing."""
    pct = pct_num(extract_field(data, fields, "context_used_percentage"))
    if pct is None:
        return paint("ctx --", "dim")
    body = paint("ctx {}%".format(pct), colour_for(pct, CTX_THRESHOLDS))
    tokens = fmt_tokens(extract_context_tokens(data, fields, allow_fallback=allow_fallback))
    return body + " " + paint(tokens, "dim") if tokens else body


def seg_window(used_raw, resets_raw, label, now):
    """Render one plan-quota window (`5h` or `7d`), or None when its percentage is missing."""
    pct = pct_num(used_raw)
    if pct is None:
        return None
    body = paint("{} {}%".format(label, pct), colour_for(pct, WINDOW_THRESHOLDS))
    reset = fmt_reset(resets_raw, now)
    if reset and reset != "now":
        body += " " + paint("⟳" + reset, "dim")
    return body


def seg_pace(seven_used_raw, seven_resets_raw, now):
    """Render `pace <±%>` coloured green (> -5), yellow (-5..-14), or red (<= -15)."""
    delta = pace_delta(seven_used_raw, seven_resets_raw, now)
    if delta is None:
        return None
    if delta > 0:
        text = "+{}%".format(delta)
    elif delta < 0:
        text = "{}%".format(delta)
    else:
        text = "±0%"
    if delta > -5:
        colour = "green"
    elif delta > -15:
        colour = "yellow"
    else:
        colour = "red"
    return paint("pace " + text, colour)


def seg_plan(plan_values, now):
    """Render 5h, 7d, and pace segments, collapsing to dim `plan n/a` when none are present."""
    parts = [
        segment
        for segment in (
            seg_window(
                plan_values["five_hour_used_percentage"],
                plan_values["five_hour_resets_at"],
                "5h",
                now,
            ),
            seg_window(
                plan_values["seven_day_used_percentage"],
                plan_values["seven_day_resets_at"],
                "7d",
                now,
            ),
            seg_pace(
                plan_values["seven_day_used_percentage"],
                plan_values["seven_day_resets_at"],
                now,
            ),
        )
        if segment
    ]
    return parts or [paint("plan n/a", "dim")]


def main():
    """Read one JSON payload from stdin, print the status line, and cache plan usage if present."""
    try:
        raw = sys.stdin.read()
        data = json.loads(raw) if raw.strip() else {}
        if not isinstance(data, dict):
            raise ValueError("payload is not an object")
        overrides = _parse_fields_override()
        fields = load_fields(overrides)
        allow_context_fallback = "context_tokens" not in overrides
        now = int(time.time())
        plan_values = {
            "five_hour_used_percentage": extract_field(data, fields, "five_hour_used_percentage"),
            "five_hour_resets_at": extract_field(data, fields, "five_hour_resets_at"),
            "seven_day_used_percentage": extract_field(data, fields, "seven_day_used_percentage"),
            "seven_day_resets_at": extract_field(data, fields, "seven_day_resets_at"),
        }
        plan = seg_plan(plan_values, now)
        if any(value is not None for value in plan_values.values()):
            cache_usage(plan_values, now)
        sys.stdout.write(
            paint(" │ ", "dim").join(
                [seg_model(data, fields), seg_context(data, fields, allow_fallback=allow_context_fallback)]
                + plan
            )
        )
    except Exception:
        # Never crash the harness prompt on malformed stdin or unexpected runtime failures.
        sys.stdout.write(paint("statusline", "dim"))
    sys.stdout.write("\n")
    sys.stdout.flush()


if __name__ == "__main__":
    main()
