#!/bin/sh
# Seeded draw helper for skills/agent-fuzzing (POSIX / Bash 3.2).
# No args: print the seed. Later calls: SEED=<seed> draw.sh pick|coin|roll ...
set -eu

die() {
    printf 'draw.sh: %s\n' "$1" >&2
    exit 2
}

is_uint() {
    case "$1" in
        0) return 0 ;;
        [1-9]*)
            case "$1" in
                *[!0-9]*) return 1 ;;
                *) return 0 ;;
            esac
            ;;
        *) return 1 ;;
    esac
}

hash8() {
    if command -v sha256sum >/dev/null 2>&1; then
        printf '%s' "$1" | sha256sum | cut -c1-8
    else
        printf '%s' "$1" | shasum -a 256 | cut -c1-8
    fi
}

seed=${SEED:-$(od -An -N4 -tu4 /dev/urandom | tr -d ' ')}
is_uint "$seed" || die "SEED must be a non-negative integer"

roll() {
    [ "$#" -eq 2 ] || die "roll needs a key and a positive modulus"
    is_uint "$2" || die "roll modulus must be a positive integer"
    [ "$2" -gt 0 ] || die "roll modulus must be a positive integer"
    h=$(hash8 "$seed:$1")
    echo $((0x$h % $2))
}

pick() {
    [ "$#" -ge 2 ] || die "pick needs a key and at least one name:weight item"
    key=$1
    shift
    total=0
    for item in "$@"; do
        case "$item" in
            *:*) ;;
            *) die "malformed item '$item' (expected name:weight)" ;;
        esac
        name=${item%:*}
        weight=${item##*:}
        [ -n "$name" ] || die "malformed item '$item' (empty name)"
        is_uint "$weight" || die "malformed item '$item' (weight must be a non-negative integer)"
        total=$((total + weight))
    done
    [ "$total" -gt 0 ] || die "pick total weight must be > 0"
    r=$(roll "$key" "$total")
    for item in "$@"; do
        weight=${item##*:}
        if [ "$r" -lt "$weight" ]; then
            printf '%s\n' "${item%:*}"
            return 0
        fi
        r=$((r - weight))
    done
    die "pick failed to select an item"
}

coin() {
    [ "$#" -eq 1 ] || die "coin needs one key"
    if [ "$(roll "$1" 2)" -eq 1 ]; then
        echo on
    else
        echo off
    fi
}

if [ "$#" -eq 0 ]; then
    printf '%s\n' "$seed"
    exit 0
fi

cmd=$1
shift
case "$cmd" in
    pick) pick "$@" ;;
    coin) coin "$@" ;;
    roll) roll "$@" ;;
    *) die "unknown subcommand '$cmd' (expected pick, coin, or roll)" ;;
esac
