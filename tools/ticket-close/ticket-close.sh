#!/usr/bin/env bash
# Deprecated shim: forwards to tools/ticket/ticket.sh close.
set -euo pipefail
script_dir="$(cd "$(dirname "$0")" && pwd)"
exec bash "$script_dir/../ticket/ticket.sh" close "$@"
