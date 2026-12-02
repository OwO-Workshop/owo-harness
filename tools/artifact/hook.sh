#!/bin/bash
# Opens each artifact an agent creates or updates, run by a harness hook after every call to its artifact tool
# Reads the hook's JSON event on stdin; opens nothing unless the call returned an artifact link from a publish
# It never fails the agent's call: every problem exits 0 and leaves RULE-047's own open to cover it
set -uo pipefail

event="$(cat)" || exit 0
# Reads, lists, deletes, pins and uploads publish nothing new
if printf '%s' "$event" | grep -qE '"action" *: *"(read|list|quickstart|delete|pin|unpin|open)"|"asset" *: *true'; then
    exit 0
fi
# A type's link and a source artifact's link are inputs, never the artifact just published
event="$(printf '%s' "$event" | sed -E 's/"(type_url|from_url)" *: *"[^"]*"//g')"

# shortcut: the first artifact link in the event wins - an edit whose text holds another artifact's link can pick that one
url="$(printf '%s' "$event" | grep -oE 'https://[A-Za-z0-9./_-]+/artifact/[A-Za-z0-9_-]+' | head -n 1)"
[ -n "$url" ] || exit 0

file="$(printf '%s' "$event" | grep -oE '"file_path" *: *"[^"]+"' | head -n 1 | sed -E 's/.*"([^"]+)"$/\1/')"
title=""
if [ -n "$file" ] && [ -f "$file" ]; then
    title="$(grep -oE '<title>[^<]+</title>' "$file" | head -n 1 | sed -E 's#</?title>##g')"
fi
if [ -z "$title" ]; then
    title="$(printf '%s' "$event" | grep -oE '"title" *: *"[^"]+"' | head -n 1 | sed -E 's/.*"([^"]+)"$/\1/')"
fi

"$(dirname "$0")/artifact.sh" open "${title:-Artifact}" "$url" > /dev/null 2>&1 || true
exit 0
