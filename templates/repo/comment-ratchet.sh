#!/usr/bin/env bash
# Zero-dependency comment and lint-suppression ratchet (cleanup-comments skill).
# Counts non-docstring comments and lint suppressions across a scope and fails if either exceeds its ceiling.
set -euo pipefail

usage() {
    cat >&2 <<'EOF'
Usage: comment-ratchet.sh [--max-comments N] [--max-suppressions M] <path>...

Enforces per-scope ceilings on non-docstring comments and lint suppressions.
Docstrings (///, //!, /** ... */, Python triple-quoted docstrings) and tool
metadata (shebangs, SPDX-License-Identifier) are excluded.
EOF
    exit 2
}

max_comments=0
max_suppressions=0
targets=()

while [ $# -gt 0 ]; do
    case "$1" in
        --max-comments)
            [ $# -ge 2 ] || usage
            max_comments="$2"
            shift 2
            ;;
        --max-suppressions)
            [ $# -ge 2 ] || usage
            max_suppressions="$2"
            shift 2
            ;;
        -h|--help)
            usage
            ;;
        --)
            shift
            while [ $# -gt 0 ]; do
                targets+=("$1")
                shift
            done
            ;;
        -*)
            echo "comment-ratchet: unknown option: $1" >&2
            usage
            ;;
        *)
            targets+=("$1")
            shift
            ;;
    esac
done

case "$max_comments" in ''|*[!0-9]*) echo "comment-ratchet: --max-comments must be a non-negative integer" >&2; exit 2 ;; esac
case "$max_suppressions" in ''|*[!0-9]*) echo "comment-ratchet: --max-suppressions must be a non-negative integer" >&2; exit 2 ;; esac
[ ${#targets[@]} -gt 0 ] || usage

script_dir="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
exec python3 "$script_dir/comment_ratchet.py" "$max_comments" "$max_suppressions" "${targets[@]}"
