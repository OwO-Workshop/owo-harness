#!/bin/bash
# Driver-only SessionStart local checks (local-only, strictly ZERO network calls).
# Emits {} (0 tokens) when clean; emits concise drift or RULE-021 daily audit nudges when needed.
set -euo pipefail

mode="claude"
if [ "$#" -gt 1 ]; then
    echo "session-checks.sh: usage: session-checks.sh [claude|agy|pi|codex]" >&2
    exit 2
elif [ "$#" -eq 1 ]; then
    case "$1" in
        claude|agy|pi|codex)
            mode="$1"
            ;;
        *)
            echo "session-checks.sh: invalid mode '$1' (expected claude, agy, pi, or codex)" >&2
            exit 2
            ;;
    esac
fi

script_dir="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
default_root="$(CDPATH='' cd -- "$script_dir/.." && pwd)"
plugin_root="${CLAUDE_PLUGIN_ROOT:-${CODEX_PLUGIN_ROOT:-${PLUGIN_ROOT:-$default_root}}}"
while [ "${#plugin_root}" -gt 1 ] && [ "${plugin_root%"/"}" != "$plugin_root" ]; do
    plugin_root="${plugin_root%/}"
done

if [ -f "$default_root/tools/lib/owo-home.sh" ]; then
    # shellcheck disable=SC1091
    . "$default_root/tools/lib/owo-home.sh" || OWO_HOME="${OWO_HOME:-}"
fi

# Read optional stdin JSON payload without blocking an interactive tty.
stdin_payload=""
if [ ! -t 0 ]; then
    stdin_payload="$(cat)" || stdin_payload=""
fi

work_dir="$PWD"
if [ -n "$stdin_payload" ]; then
    parsed_cwd="$(printf '%s' "$stdin_payload" | sed -nE 's/.*"cwd"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/p' | head -n 1)"
    if [ -n "$parsed_cwd" ] && [ -d "$parsed_cwd" ]; then
        work_dir="$parsed_cwd"
    fi
fi

notes=""
append_note() {
    if [ -z "$notes" ]; then
        notes="$1"
    else
        notes="${notes}
$1"
    fi
}

# Strict [A-Za-z0-9._-] sanitizer (max 80 chars, no traversal/control chars) per RULE-038.
sanitize_slug() {
    local raw="$1"
    local cleaned
    cleaned="$(printf '%s' "$raw" | LC_ALL=C tr -cd 'A-Za-z0-9._-' | cut -c1-80)"
    while [ "${cleaned#.}" != "$cleaned" ]; do
        cleaned="${cleaned#.}"
    done
    while [ "${cleaned%.}" != "$cleaned" ]; do
        cleaned="${cleaned%.}"
    done
    case "$cleaned" in
        *..*)
            cleaned="$(printf '%s' "$cleaned" | sed 's/\.\.\.*/-/g')"
            ;;
    esac
    printf '%s' "$cleaned"
}

# Resolve HEAD SHA locally without network calls (reads loose ref directly when possible).
read_local_git_head() {
    local repo_dir="$1"
    local git_entry="$repo_dir/.git"
    if [ -d "$git_entry" ] && [ -f "$git_entry/HEAD" ]; then
        local head_line=""
        IFS= read -r head_line < "$git_entry/HEAD" || true
        case "$head_line" in
            ref:\ *)
                local ref_rel="${head_line#ref: }"
                if [ -f "$git_entry/$ref_rel" ]; then
                    local ref_sha=""
                    IFS= read -r ref_sha < "$git_entry/$ref_rel" || true
                    printf '%s' "$ref_sha"
                    return 0
                fi
                ;;
            [0-9a-fA-F]*)
                printf '%s' "$head_line"
                return 0
                ;;
        esac
    fi
    if [ -e "$git_entry" ]; then
        git -C "$repo_dir" rev-parse HEAD 2>/dev/null || true
    fi
}

# Check 1: Local checkout drift between $OWO_HOME/harness and installed plugin SHA.
if [ -n "${OWO_HOME:-}" ] && [ -e "$OWO_HOME/harness/.git" ] && [ -f "$plugin_root/.owo-installed-sha" ]; then
    checkout_sha="$(read_local_git_head "$OWO_HOME/harness")"
    installed_sha=""
    IFS= read -r installed_sha < "$plugin_root/.owo-installed-sha" || true
    installed_sha="${installed_sha%%[[:space:]]*}"
    if [ -n "$checkout_sha" ] && [ -n "$installed_sha" ] && [ "$checkout_sha" != "$installed_sha" ]; then
        append_note "OwO Harness local checkout changed — run owo-sync"
    fi
fi

# Check 2: Personal rules drift between $OWO_HOME/extensions/rules.md and harness global rules file.
if [ -n "${OWO_HOME:-}" ] && [ -n "${HOME:-}" ] && [ -f "$OWO_HOME/extensions/rules.md" ]; then
    skip_rules_drift=0
    target_rules=""
    if [ "$mode" = "agy" ]; then
        target_rules="$HOME/.gemini/AGENTS.md"
    elif [ "$mode" = "pi" ]; then
        target_rules="$HOME/.pi/agent/AGENTS.md"
    elif [ "$mode" = "codex" ]; then
        codex_config_dir="${CODEX_HOME:-$HOME/.codex}"
        while [ "${#codex_config_dir}" -gt 1 ] && [ "${codex_config_dir%"/"}" != "$codex_config_dir" ]; do
            codex_config_dir="${codex_config_dir%/}"
        done
        if [ ! -d "$codex_config_dir" ]; then
            skip_rules_drift=1
        else
            target_rules="$codex_config_dir/AGENTS.md"
        fi
    else
        # Skip Claude rules drift check under Codex-only sessions or when Claude config dir does not exist.
        if { [ -n "${CODEX_PLUGIN_ROOT:-}" ] || [ -n "${PLUGIN_DATA:-}" ]; } && [ -z "${CLAUDE_PROJECT_DIR:-}" ]; then
            skip_rules_drift=1
        else
            claude_config_dir="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
            while [ "${#claude_config_dir}" -gt 1 ] && [ "${claude_config_dir%"/"}" != "$claude_config_dir" ]; do
                claude_config_dir="${claude_config_dir%/}"
            done
            if [ ! -d "$claude_config_dir" ]; then
                skip_rules_drift=1
            else
                target_rules="$claude_config_dir/CLAUDE.md"
            fi
        fi
    fi
    if [ "$skip_rules_drift" -eq 0 ] && [ -n "$target_rules" ]; then
        if [ ! -f "$target_rules" ] || ! cmp -s "$OWO_HOME/extensions/rules.md" "$target_rules"; then
            append_note "Personal rules in $OWO_HOME/extensions/rules.md changed — run owo-sync"
        fi
    fi
fi

# Check 3: RULE-021 daily audit nudge (only when $OWO_HOME/audits already exists and cwd is in a git repo).
if [ -n "${OWO_HOME:-}" ] && [ -d "$OWO_HOME/audits" ]; then
    probe_dir="$work_dir"
    repo_root=""
    while [ -n "$probe_dir" ]; do
        if [ -e "$probe_dir/.git" ]; then
            repo_root="$probe_dir"
            break
        fi
        parent_dir="$(dirname -- "$probe_dir")"
        if [ "$parent_dir" = "$probe_dir" ]; then
            break
        fi
        probe_dir="$parent_dir"
    done

    if [ -n "$repo_root" ]; then
        origin_url=""
        if [ -f "$repo_root/.git/config" ]; then
            origin_url="$(awk '
                /^\[remote "origin"\]/ { in_origin=1; next }
                /^\[/ { in_origin=0 }
                in_origin && /^[[:space:]]*url[[:space:]]*=/ {
                    sub(/^[[:space:]]*url[[:space:]]*=[[:space:]]*/, "", $0)
                    sub(/\r$/, "", $0)
                    print $0
                    exit
                }
            ' "$repo_root/.git/config")"
        else
            origin_url="$(git -C "$repo_root" config --get remote.origin.url 2>/dev/null || true)"
        fi

        gh_log=""
        if [ -n "$origin_url" ]; then
            stripped_url="${origin_url%.git}"
            # Reject any URL with control chars, whitespace, or non-slug characters in owner/repo (RULE-038).
            raw_gh_slug="$(printf '%s' "$stripped_url" | LC_ALL=C sed -nE 's#.*github\.com[:/]([A-Za-z0-9._-]+)/([A-Za-z0-9._-]+)$#\1-\2#p')"
            if [ -n "$raw_gh_slug" ]; then
                case "$raw_gh_slug" in
                    *..*|.*)
                        raw_gh_slug=""
                        ;;
                esac
            fi
            if [ -n "$raw_gh_slug" ]; then
                gh_slug="$(sanitize_slug "$raw_gh_slug")"
                if [ -n "$gh_slug" ]; then
                    gh_log="${gh_slug}.md"
                fi
            fi
        fi

        folder_slug="$(sanitize_slug "$(basename -- "$repo_root")")"
        if [ -z "$folder_slug" ]; then
            folder_slug="repo"
        fi
        folder_log="${folder_slug}.md"

        audit_log="$folder_log"
        if [ -n "$gh_log" ] && [ -f "$OWO_HOME/audits/$gh_log" ]; then
            audit_log="$gh_log"
        elif [ -f "$OWO_HOME/audits/$folder_log" ]; then
            audit_log="$folder_log"
        elif [ -n "$gh_log" ]; then
            audit_log="$gh_log"
        fi

        audit_file="$OWO_HOME/audits/$audit_log"
        today="$(date +%Y-%m-%d)"
        if [ ! -f "$audit_file" ] || ! grep -qF -- "$today" "$audit_file"; then
            next_audit="clean-slate-audit"
            if [ -f "$audit_file" ]; then
                next_audit="$(awk '
                    BEGIN {
                        audits[1] = "clean-slate-audit"
                        audits[2] = "improve-codebase-architecture"
                        audits[3] = "ponytail-audit"
                        audits[4] = "agent-fuzzing"
                    }
                    {
                        if (match($0, /[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]/)) {
                            d = substr($0, RSTART, RLENGTH)
                            for (i = 1; i <= 4; i++) {
                                if (index($0, audits[i]) > 0) {
                                    if (!(audits[i] in last_date) || d > last_date[audits[i]]) {
                                        last_date[audits[i]] = d
                                    }
                                }
                            }
                        }
                    }
                    END {
                        chosen = audits[1]
                        chosen_date = "9999-99-99"
                        for (i = 1; i <= 4; i++) {
                            a = audits[i]
                            if (!(a in last_date)) {
                                print a
                                exit
                            }
                            if (last_date[a] < chosen_date) {
                                chosen_date = last_date[a]
                                chosen = a
                            }
                        }
                        print chosen
                    }
                ' "$audit_file")"
            fi
            project_name="$(sanitize_slug "${audit_log%.md}")"
            if [ -z "$project_name" ]; then
                project_name="repo"
            fi
            append_note "Daily audit due for ${project_name} (RULE-021): run ${next_audit}"
        fi
    fi
fi

# Zero tokens when nothing to report.
if [ -z "$notes" ]; then
    printf '{}\n'
    exit 0
fi

# Pure-bash JSON string escaper (zero subprocesses to keep local hook overhead low).
json_escape() {
    local text="$1"
    text="${text//\\/\\\\}"
    text="${text//\"/\\\"}"
    text="${text//$'\t'/\\t}"
    text="${text//$'\r'/\\r}"
    text="${text//$'\n'/\\n}"
    printf '%s' "$text"
}

escaped_notes="$(json_escape "$notes")"
if [ "$mode" = "agy" ]; then
    printf '{"injectSteps":[{"systemMessage":{"systemMessage":"%s"}}]}\n' "$escaped_notes"
else
    printf '{"hookSpecificOutput":{"hookEventName":"SessionStart","additionalContext":"%s"}}\n' "$escaped_notes"
fi
