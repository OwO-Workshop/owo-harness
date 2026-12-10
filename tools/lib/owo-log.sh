#!/bin/bash
# Standardized OwO structured JSONL logging helper for shell tools (policies/logging.md, ADR-0002).
# Dual-compatible with macOS Bash 3.2 (/bin/bash) and Zsh (never uses zsh's $path variable).
#
# Precedence: OWO_LOG > ~/.config/owo/owo.toml ([logging.services.<svc>] > [logging].level) > info.
# Sink: ${OWO_LOG_DIR:-$HOME/Library/Logs/OwO}/${OWO_LOG_SERVICE:-harness}.jsonl (0700 dir, 0600 file).
#
# Usage:
#   source tools/lib/owo-log.sh
#   owo_log info "harness::sync" "sync.completed" status=ok count=3
#   owo_log_warn "harness::doctor" "check.degraded" reason="missing_tool"

_owo_log_rank() {
    case "$1" in
        trace) printf '0' ;;
        debug) printf '1' ;;
        info)  printf '2' ;;
        warn)  printf '3' ;;
        error) printf '4' ;;
        off)   printf '5' ;;
        *)     return 1 ;;
    esac
}

_owo_log_normalize_level() {
    local lowered
    lowered="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
    case "$lowered" in
        trace|debug|info|warn|error|off) printf '%s' "$lowered" ;;
        *) return 1 ;;
    esac
}

_owo_log_valid_service() {
    [ -n "$1" ] || return 1
    [ "${#1}" -le 32 ] || return 1
    (
        LC_ALL=C
        case "$1" in
            *[!a-z0-9_-]*) exit 1 ;;
            [a-z0-9]*) exit 0 ;;
            *) exit 1 ;;
        esac
    )
}

_owo_log_env_level() {
    local raw="${OWO_LOG:-}"
    local target_svc="$1"
    [ -z "$raw" ] && return 1

    local fallback=""
    local specific=""
    local rest="$raw"
    local entry svc lvl norm
    while :; do
        case "$rest" in
            *,*)
                entry="${rest%%,*}"
                rest="${rest#*,}"
                ;;
            *)
                entry="$rest"
                rest=""
                ;;
        esac
        case "$entry" in
            *=*)
                svc="$(printf '%s' "${entry%%=*}" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
                lvl="${entry#*=}"
                if [ "$svc" = "$target_svc" ]; then
                    if norm="$(_owo_log_normalize_level "$lvl")"; then
                        specific="$norm"
                    fi
                fi
                ;;
            *)
                if norm="$(_owo_log_normalize_level "$entry")"; then
                    fallback="$norm"
                fi
                ;;
        esac
        [ -z "$rest" ] && break
    done

    if [ -n "$specific" ]; then
        printf '%s' "$specific"
        return 0
    fi
    if [ -n "$fallback" ]; then
        printf '%s' "$fallback"
        return 0
    fi
    return 1
}

_owo_log_file_mode() {
    local target="$1"
    if stat -f '%Lp' -- "$target" >/dev/null 2>&1; then
        stat -f '%Lp' -- "$target"
    else
        stat -c '%a' -- "$target"
    fi
}

_owo_log_config_level() {
    local target_svc="$1"
    local cfg_dir="${OWO_CONFIG_DIR:-}"
    if [ -z "$cfg_dir" ]; then
        [ -z "${HOME:-}" ] && return 1
        cfg_dir="${HOME%/}/.config/owo"
    fi
    local cfg_file="${cfg_dir%/}/owo.toml"
    [ -f "$cfg_file" ] || return 1
    [ -L "$cfg_file" ] && return 1

    local mode_oct
    mode_oct="$(_owo_log_file_mode "$cfg_file" 2>/dev/null)" || return 1
    # Fail closed if group or other permissions are set (mode & 0o077 != 0)
    if [ "$(( 8#$mode_oct & 8#077 ))" -ne 0 ]; then
        return 1
    fi

    local resolved
    resolved="$(awk -v svc="$target_svc" '
        function trim(s) {
            sub(/^[[:space:]]+/, "", s)
            sub(/[[:space:]]+$/, "", s)
            return s
        }
        function strip_comment(line,    i, ch, in_s, in_d, esc) {
            in_s = 0; in_d = 0; esc = 0
            for (i = 1; i <= length(line); i++) {
                ch = substr(line, i, 1)
                if (esc) { esc = 0; continue }
                if (ch == "\\" && in_d) { esc = 1; continue }
                if (ch == "\x27" && !in_d) { in_s = !in_s; continue }
                if (ch == "\"" && !in_s) { in_d = !in_d; continue }
                if (ch == "#" && !in_s && !in_d) { return trim(substr(line, 1, i - 1)) }
            }
            return trim(line)
        }
        function unquote(v) {
            if ((substr(v, 1, 1) == "\"" && substr(v, length(v), 1) == "\"") ||
                (substr(v, 1, 1) == "\x27" && substr(v, length(v), 1) == "\x27")) {
                return substr(v, 2, length(v) - 2)
            }
            return v
        }
        BEGIN { sec = ""; schema_ok = 0; g_lvl = ""; s_lvl = "" }
        {
            line = strip_comment($0)
            if (line == "") next
            if (substr(line, 1, 1) == "[" && substr(line, length(line), 1) == "]") {
                sec = trim(substr(line, 2, length(line) - 2))
                next
            }
            eq = index(line, "=")
            if (eq == 0) next
            k = trim(substr(line, 1, eq - 1))
            v = trim(substr(line, eq + 1))
            if (sec == "" && k == "schema_version" && v == "1") {
                schema_ok = 1
            } else if (sec == "logging" && k == "level") {
                g_lvl = tolower(unquote(v))
            } else if (sec == "logging.services" && k == svc) {
                s_lvl = tolower(unquote(v))
            }
        }
        END {
            if (!schema_ok) exit 1
            if (s_lvl != "") print s_lvl
            else if (g_lvl != "") print g_lvl
        }
    ' "$cfg_file" 2>/dev/null)" || return 1

    _owo_log_normalize_level "$resolved"
}

# Prints the effective log level for [service] (default: ${OWO_LOG_SERVICE:-harness}).
owo_log_level() {
    local svc="${1:-${OWO_LOG_SERVICE:-harness}}"
    local lvl
    if lvl="$(_owo_log_env_level "$svc")"; then
        printf '%s\n' "$lvl"
        return 0
    fi
    if lvl="$(_owo_log_config_level "$svc")"; then
        printf '%s\n' "$lvl"
        return 0
    fi
    printf 'info\n'
}

_owo_log_is_sensitive_key() {
    local lower
    lower="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
    case "$lower" in
        *token*|*secret*|*password*|*passwd*|*credential*|*authorization*|*api_key*|*apikey*|*access_code*|*clipboard*|*transcript*|*raw_text*|*characters*|*private_key*|*cookie*)
            return 0
            ;;
    esac
    return 1
}

_owo_log_is_sensitive_value() {
    local val="$1"
    local p_pem="-----BE""GIN "
    local p_ghp="gh""p_"
    local p_gho="gh""o_"
    local p_ant="sk-""ant-"
    local p_proj="sk-""proj-"
    case "$val" in
        *"$p_pem"*|*"$p_ghp"*|*"$p_gho"*|*"$p_ant"*|*"$p_proj"*|*xoxb-*|*xoxp-*|*xoxa-*|*xoxr-*|*xoxs-*|*"Bearer "*)
            return 0
            ;;
    esac
    return 1
}

_owo_log_json_escape() {
    printf '%s' "$1" | LC_ALL=C awk '
        BEGIN {
            ORS = ""
            for (i = 0; i < 32; i++) {
                ctrl[sprintf("%c", i)] = sprintf("\\u%04x", i)
            }
            ctrl["\b"] = "\\b"
            ctrl["\f"] = "\\f"
            ctrl["\r"] = "\\r"
            ctrl["\t"] = "\\t"
        }
        NR > 1 { printf "\\n" }
        {
            s = $0
            gsub(/\\/, "\\\\", s)
            gsub(/"/, "\\\"", s)
            n = length(s)
            for (i = 1; i <= n; i++) {
                c = substr(s, i, 1)
                if (c in ctrl) printf "%s", ctrl[c]
                else printf "%s", c
            }
        }
    '
}

_owo_log_ensure_sink() {
    local log_dir="$1"
    local log_file="$2"

    if [ -L "$log_dir" ]; then
        echo "owo-log: refusing symlink log directory: $log_dir" >&2
        return 1
    fi
    if [ ! -e "$log_dir" ]; then
        (umask 077 && mkdir -p -- "$log_dir") || return 1
        chmod -- 700 "$log_dir" || return 1
    elif [ ! -d "$log_dir" ]; then
        echo "owo-log: log path is not a directory: $log_dir" >&2
        return 1
    else
        if [ ! -O "$log_dir" ]; then
            echo "owo-log: log directory not owned by current user: $log_dir" >&2
            return 1
        fi
        local dir_mode
        dir_mode="$(_owo_log_file_mode "$log_dir" 2>/dev/null)" || return 1
        if [ "$(( 8#$dir_mode & 8#022 ))" -ne 0 ]; then
            echo "owo-log: refusing group/world-writable log directory ($dir_mode): $log_dir" >&2
            return 1
        fi
    fi

    if [ -L "$log_file" ]; then
        echo "owo-log: refusing symlink log file: $log_file" >&2
        return 1
    fi
    if [ -e "$log_file" ]; then
        if [ ! -f "$log_file" ]; then
            echo "owo-log: log target is not a regular file: $log_file" >&2
            return 1
        fi
        if [ ! -O "$log_file" ]; then
            echo "owo-log: log file not owned by current user: $log_file" >&2
            return 1
        fi
        local file_mode
        file_mode="$(_owo_log_file_mode "$log_file" 2>/dev/null)" || return 1
        if [ "$(( 8#$file_mode & 8#077 ))" -ne 0 ]; then
            echo "owo-log: refusing group/world-accessible log file ($file_mode): $log_file" >&2
            return 1
        fi
    fi
    return 0
}

# Emit a canonical single-line JSONL record:
#   owo_log <level> <target> <event> [key=value ...]
owo_log() {
    if [ "$#" -lt 3 ]; then
        echo "owo-log: usage: owo_log <level> <target> <event> [key=value ...]" >&2
        return 2
    fi
    local raw_level="$1"
    local target="$2"
    local event="$3"
    shift 3

    local rec_level
    rec_level="$(_owo_log_normalize_level "$raw_level")" || return 2
    [ "$rec_level" = "off" ] && return 0

    local svc="${OWO_LOG_SERVICE:-harness}"
    if ! _owo_log_valid_service "$svc"; then
        echo "owo-log: invalid service ID: $svc" >&2
        return 1
    fi

    local eff_level eff_rank rec_rank
    eff_level="$(owo_log_level "$svc")"
    eff_rank="$(_owo_log_rank "$eff_level")" || eff_rank=2
    rec_rank="$(_owo_log_rank "$rec_level")" || return 2
    if [ "$eff_rank" -ge 5 ] || [ "$rec_rank" -lt "$eff_rank" ]; then
        return 0
    fi

    local log_dir="${OWO_LOG_DIR:-}"
    if [ -z "$log_dir" ]; then
        if [ -z "${HOME:-}" ]; then
            echo "owo-log: HOME is unset and OWO_LOG_DIR is unset" >&2
            return 1
        fi
        log_dir="${HOME%/}/Library/Logs/OwO"
    fi
    local log_file="${log_dir%/}/${svc}.jsonl"
    _owo_log_ensure_sink "$log_dir" "$log_file" || return 1

    local ts
    ts="$(date -u '+%Y-%m-%dT%H:%M:%S.000Z')"

    local fields_json=""
    local pair fk fv esc_k esc_v
    for pair in "$@"; do
        case "$pair" in
            *=*)
                fk="${pair%%=*}"
                fv="${pair#*=}"
                ;;
            *)
                continue
                ;;
        esac
        [ -z "$fk" ] && continue
        if _owo_log_is_sensitive_key "$fk" || _owo_log_is_sensitive_value "$fv"; then
            fv="[REDACTED]"
        fi
        esc_k="$(_owo_log_json_escape "$fk")"
        esc_v="$(_owo_log_json_escape "$fv")"
        if [ -n "$fields_json" ]; then
            fields_json="${fields_json},\"${esc_k}\":\"${esc_v}\""
        else
            fields_json="\"${esc_k}\":\"${esc_v}\""
        fi
    done

    local esc_target esc_event line
    esc_target="$(_owo_log_json_escape "$target")"
    esc_event="$(_owo_log_json_escape "$event")"
    line="{\"ts\":\"${ts}\",\"level\":\"${rec_level}\",\"service\":\"${svc}\",\"target\":\"${esc_target}\",\"event\":\"${esc_event}\",\"fields\":{${fields_json}}}"

    (
        umask 077
        printf '%s\n' "$line" >> "$log_file"
        chmod -- 600 "$log_file"
    )
}

owo_log_trace() { owo_log trace "$@"; }
owo_log_debug() { owo_log debug "$@"; }
owo_log_info()  { owo_log info  "$@"; }
owo_log_warn()  { owo_log warn  "$@"; }
owo_log_error() { owo_log error "$@"; }
