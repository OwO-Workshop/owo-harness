#!/usr/bin/env bash
# Deprecated: invoke templates/repo/comment-ratchet.py (ADR-0001).
exec python3 "$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)/comment-ratchet.py" "$@"
