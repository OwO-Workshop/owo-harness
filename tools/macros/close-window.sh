#!/bin/bash
# Closes the focused window, like clicking its red dot - never quits the app, that's cmd-q.
# Double tap it: the first press only arms it, so a stray press never closes anything.
# A window that asks first ( say a terminal with an agent running ) waits for your Return.
set -euo pipefail

# How fast the second tap has to follow the first, in milliseconds - raise it if double taps get missed
DOUBLE_TAP_MILLISECONDS=500

tap_stamp_file="${TMPDIR:-/tmp}/macro-close-window-tap"
now_milliseconds=$(/usr/bin/perl -MTime::HiRes=time -e 'printf "%d", time * 1000')
last_tap_milliseconds=$(cat "$tap_stamp_file" 2>/dev/null || echo 0)
if [ $((now_milliseconds - last_tap_milliseconds)) -gt "$DOUBLE_TAP_MILLISECONDS" ]; then
    echo "$now_milliseconds" >"$tap_stamp_file"
    exit 0
fi
rm -f "$tap_stamp_file"

osascript >/dev/null <<'APPLESCRIPT'
tell application "System Events" to tell (first process whose frontmost is true)
    click (first button of front window whose subrole is "AXCloseButton")
end tell
APPLESCRIPT
