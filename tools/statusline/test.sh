#!/bin/bash
set -euo pipefail
# Regression tests for tools/statusline/statusline.py (Bash 3.2+ compatible).
# Run: bash tools/statusline/test.sh

script_dir="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
statusline_path="$script_dir/statusline.py"

scratch_folder="$(mktemp -d "${TMPDIR:-/tmp}/statusline-test.XXXXXX")"
trap 'rm -rf "$scratch_folder"' EXIT

failure_count=0

check() {
    local description="$1"
    shift
    if "$@"; then
        echo "ok    $description"
    else
        echo "FAIL  $description"
        failure_count=$((failure_count + 1))
    fi
}

check_eq() {
    local description="$1"
    local expected="$2"
    local actual="$3"
    if [ "$expected" = "$actual" ]; then
        echo "ok    $description"
    else
        echo "FAIL  $description (expected '$expected', got '$actual')"
        failure_count=$((failure_count + 1))
    fi
}

check_contains() {
    local description="$1"
    local expected_substring="$2"
    local actual="$3"
    case "$actual" in
        *"$expected_substring"*)
            echo "ok    $description"
            ;;
        *)
            echo "FAIL  $description (expected substring '$expected_substring' in '$actual')"
            failure_count=$((failure_count + 1))
            ;;
    esac
}

file_octal_mode() {
    python3 -c 'import os, stat, sys; print(oct(stat.S_IMODE(os.lstat(sys.argv[1]).st_mode))[2:])' "$1"
}

check "statusline.py exists and is executable" [ -x "$statusline_path" ]

if [ ! -x "$statusline_path" ]; then
    echo "$failure_count check(s) failed"
    exit 1
fi

# 1. Model + context without plan limits (NO_COLOR=1)
basic_owo="$scratch_folder/basic-owo"
basic_out="$(printf '%s' '{"model":{"display_name":"Big-Model"},"context_window":{"used_percentage":27,"total_input_tokens":268000}}' \
    | env -i PATH="$PATH" HOME="$scratch_folder/no-home" OWO_HOME="$basic_owo" NO_COLOR=1 python3 "$statusline_path")"
check_eq "model + context without plan limits prints expected plain line" \
    "Big-Model │ ctx 27% 268k │ plan n/a" "$basic_out"
check "no cache file created when plan limits are absent" [ ! -e "$basic_owo/cache/usage.txt" ]

# 2. Empty stdin prints fallback segments and exits 0
empty_out="$(printf '' | env -i PATH="$PATH" HOME="$scratch_folder/no-home" OWO_HOME="$basic_owo" NO_COLOR=1 python3 "$statusline_path")"
check_eq "empty stdin prints default empty-object line" "? │ ctx -- │ plan n/a" "$empty_out"

# 3. Full payload creates missing $OWO_HOME/cache/ (0700) and usage.txt (0600) atomically
now_epoch="$(python3 -c 'import time; print(int(time.time()))')"
five_reset=$((now_epoch + 3 * 3600 + 36 * 60 + 30))
# 1 day elapsed out of 7 (~14.3% elapsed) with 10% used -> pace +4%
seven_reset=$((now_epoch + 6 * 86400 + 30))
full_payload="$(printf '{"model":{"display_name":"Big-Model 2"},"effort":{"level":"high"},"context_window":{"used_percentage":27,"total_input_tokens":268000},"rate_limits":{"five_hour":{"used_percentage":32,"resets_at":%d},"seven_day":{"used_percentage":10,"resets_at":%d}}}' "$five_reset" "$seven_reset")"

fresh_owo="$scratch_folder/fresh-owo"
full_out="$(printf '%s' "$full_payload" \
    | env -i PATH="$PATH" HOME="$scratch_folder/no-home" OWO_HOME="$fresh_owo" NO_COLOR=1 python3 "$statusline_path")"
check_contains "full payload includes model and effort" "Big-Model 2·high │ " "$full_out"
check_contains "full payload includes context" "ctx 27% 268k │ " "$full_out"
check_contains "full payload includes 5h window" "5h 32% ⟳3h36m │ " "$full_out"
check_contains "full payload includes 7d window" "7d 10% ⟳6d │ " "$full_out"
check_contains "full payload includes pace" "pace +4%" "$full_out"

cache_file="$fresh_owo/cache/usage.txt"
check "full payload creates missing cache directory and usage.txt" [ -f "$cache_file" ]
if [ -f "$cache_file" ]; then
    check_eq "cache directory has 0700 permissions" "700" "$(file_octal_mode "$fresh_owo/cache")"
    check_eq "usage.txt has 0600 permissions" "600" "$(file_octal_mode "$cache_file")"
    cache_entries="$(find "$fresh_owo/cache" -maxdepth 1 -mindepth 1 | wc -l | tr -d ' ')"
    check_eq "atomic write leaves no stray temp files in cache dir" "1" "$cache_entries"
    tab_count="$(python3 -c 'import sys; row = open(sys.argv[1]).read().rstrip("\r\n"); print(row.count("\t"))' "$cache_file")"
    check_eq "usage.txt row has 6 tab-separated fields (5 tabs)" "5" "$tab_count"
    row_fields="$(python3 -c 'import sys; f = open(sys.argv[1]).read().rstrip("\r\n").split("\t"); print("|".join(f[1:]))' "$cache_file")"
    check_eq "usage.txt records expected percentages, resets, and pace" "32|3h36m|10|6d|4" "$row_fields"
fi

# 4. Partial rate limits preserve trailing empty tab fields in usage.txt
partial_owo="$scratch_folder/partial-owo"
partial_payload="$(printf '{"model":{"display_name":"Partial"},"context_window":{"used_percentage":15},"rate_limits":{"five_hour":{"used_percentage":40,"resets_at":%d}}}' "$five_reset")"
partial_out="$(printf '%s' "$partial_payload" \
    | env -i PATH="$PATH" HOME="$scratch_folder/no-home" OWO_HOME="$partial_owo" NO_COLOR=1 python3 "$statusline_path")"
check_eq "partial plan payload prints only available window" "Partial │ ctx 15% │ 5h 40% ⟳3h36m" "$partial_out"
partial_tabs="$(python3 -c 'import sys; row = open(sys.argv[1]).read().rstrip("\r\n"); print(row.count("\t"))' "$partial_owo/cache/usage.txt")"
check_eq "partial usage row preserves all 6 fields (5 tabs)" "5" "$partial_tabs"

# 5. Legacy ~/context fallback writes to ~/context/cache/usage.txt when ~/.owo is absent
legacy_home="$scratch_folder/legacy-home"
mkdir -p "$legacy_home/context"
printf '%s' "$full_payload" \
    | env -i PATH="$PATH" HOME="$legacy_home" NO_COLOR=1 python3 "$statusline_path" >/dev/null
check "legacy ~/context fallback writes usage.txt when ~/.owo is absent" [ -f "$legacy_home/context/cache/usage.txt" ]
check "legacy fallback does not create ~/.owo" [ ! -e "$legacy_home/.owo" ]

# 6. ~/.owo takes precedence over ~/context when both exist
both_home="$scratch_folder/both-home"
mkdir -p "$both_home/.owo" "$both_home/context"
printf '%s' "$full_payload" \
    | env -i PATH="$PATH" HOME="$both_home" NO_COLOR=1 python3 "$statusline_path" >/dev/null
check "~/.owo wins over ~/context when both exist" [ -f "$both_home/.owo/cache/usage.txt" ]
check "~/context untouched when ~/.owo exists" [ ! -e "$both_home/context/cache/usage.txt" ]

# 7. Configurable OWO_STATUSLINE_FIELDS_JSON maps custom harness JSON paths
custom_owo="$scratch_folder/custom-owo"
custom_fields='{"model":"agent.name","effort":"agent.effort","context_used_percentage":"ctx.pct","context_tokens":"ctx.tok","five_hour_used_percentage":"quota.short.pct","five_hour_resets_at":"quota.short.reset","seven_day_used_percentage":"quota.week.pct","seven_day_resets_at":"quota.week.reset"}'
custom_payload="$(printf '{"agent":{"name":"CustomAgent","effort":"med"},"ctx":{"pct":44,"tok":1200000},"quota":{"short":{"pct":12,"reset":%d},"week":{"pct":10,"reset":%d}}}' "$five_reset" "$seven_reset")"
custom_out="$(printf '%s' "$custom_payload" \
    | env -i PATH="$PATH" HOME="$scratch_folder/no-home" OWO_HOME="$custom_owo" OWO_STATUSLINE_FIELDS_JSON="$custom_fields" NO_COLOR=1 python3 "$statusline_path")"
check_contains "custom FIELDS maps model and effort" "CustomAgent·med │ " "$custom_out"
check_contains "custom FIELDS formats millions of tokens" "ctx 44% 1.2M │ " "$custom_out"
check_contains "custom FIELDS maps 5h window" "5h 12% ⟳3h36m │ " "$custom_out"
check "custom FIELDS writes usage cache" [ -f "$custom_owo/cache/usage.txt" ]

# 8. Symlinked cache dir is refused fail-closed without crashing statusline
symlink_owo="$scratch_folder/symlink-owo"
symlink_target="$scratch_folder/symlink-target"
mkdir -p "$symlink_owo" "$symlink_target"
ln -s "$symlink_target" "$symlink_owo/cache"
symlink_out="$(printf '%s' "$full_payload" \
    | env -i PATH="$PATH" HOME="$scratch_folder/no-home" OWO_HOME="$symlink_owo" NO_COLOR=1 python3 "$statusline_path")"
check_contains "symlinked cache dir still prints statusline cleanly" "Big-Model 2·high │ " "$symlink_out"
check "symlinked cache dir refuses to write through symlink" [ ! -e "$symlink_target/usage.txt" ]

# 9. ANSI colour output matches pace thresholds when NO_COLOR is unset
color_owo="$scratch_folder/color-owo"
# 1 day elapsed (~14.3%): used=17 -> pace=-3 (green: 32m), used=24 -> pace=-10 (yellow: 33m), used=34 -> pace=-20 (red: 31m)
pace_green_payload="$(printf '{"model":{"display_name":"M"},"context_window":{"used_percentage":10},"rate_limits":{"seven_day":{"used_percentage":17,"resets_at":%d}}}' "$seven_reset")"
pace_yellow_payload="$(printf '{"model":{"display_name":"M"},"context_window":{"used_percentage":10},"rate_limits":{"seven_day":{"used_percentage":24,"resets_at":%d}}}' "$seven_reset")"
pace_red_payload="$(printf '{"model":{"display_name":"M"},"context_window":{"used_percentage":10},"rate_limits":{"seven_day":{"used_percentage":34,"resets_at":%d}}}' "$seven_reset")"

pace_green_out="$(printf '%s' "$pace_green_payload" | env -i PATH="$PATH" HOME="$scratch_folder/no-home" OWO_HOME="$color_owo" python3 "$statusline_path")"
pace_yellow_out="$(printf '%s' "$pace_yellow_payload" | env -i PATH="$PATH" HOME="$scratch_folder/no-home" OWO_HOME="$color_owo" python3 "$statusline_path")"
pace_red_out="$(printf '%s' "$pace_red_payload" | env -i PATH="$PATH" HOME="$scratch_folder/no-home" OWO_HOME="$color_owo" python3 "$statusline_path")"

check_contains "pace -3% uses green ANSI 32" $'\033[32mpace -3%\033[0m' "$pace_green_out"
check_contains "pace -10% uses yellow ANSI 33" $'\033[33mpace -10%\033[0m' "$pace_yellow_out"
check_contains "pace -20% uses red ANSI 31" $'\033[31mpace -20%\033[0m' "$pace_red_out"

# 10. Unparseable plan fields do not overwrite an existing valid usage.txt
prior_row="$(cat "$cache_file")"
printf '%s' '{"model":{"display_name":"M"},"context_window":{"used_percentage":20},"rate_limits":{"five_hour":{"used_percentage":"n/a","resets_at":""}}}' \
    | env -i PATH="$PATH" HOME="$scratch_folder/no-home" OWO_HOME="$fresh_owo" NO_COLOR=1 python3 "$statusline_path" >/dev/null
check_eq "unparseable plan fields preserve prior valid usage.txt" "$prior_row" "$(cat "$cache_file")"

# 11. Overflowing numbers isolate to their own segment and control chars are scrubbed
overflow_out="$(printf '%s' '{"model":{"display_name":"Safe\nModel\u001b[31m"},"effort":{"level":"hi\tgh"},"context_window":{"used_percentage":20,"total_input_tokens":1e400}}' \
    | env -i PATH="$PATH" HOME="$scratch_folder/no-home" OWO_HOME="$basic_owo" NO_COLOR=1 python3 "$statusline_path")"
check_eq "overflowing token count drops only tokens and scrubs control chars" "Safe Model [31m·hi gh │ ctx 20% │ plan n/a" "$overflow_out"

huge_int_tokens="$(python3 -c 'print(10**400)')"
huge_out="$(printf '{"model":{"display_name":"Huge"},"context_window":{"used_percentage":%s,"total_input_tokens":%s}}' "$huge_int_tokens" "$huge_int_tokens" \
    | env -i PATH="$PATH" HOME="$scratch_folder/no-home" OWO_HOME="$basic_owo" NO_COLOR=1 python3 "$statusline_path")"
check_eq "10**400 integer overflow degrades only context segment" "Huge │ ctx -- │ plan n/a" "$huge_out"

# 12. Invalid JSON and non-object JSON print statusline and exit 0
set +e
bad_out="$(printf 'not json' | env -i PATH="$PATH" HOME="$scratch_folder/no-home" OWO_HOME="$basic_owo" NO_COLOR=1 python3 "$statusline_path")"
bad_rc=$?
list_out="$(printf '[1, 2, 3]' | env -i PATH="$PATH" HOME="$scratch_folder/no-home" OWO_HOME="$basic_owo" NO_COLOR=1 python3 "$statusline_path")"
list_rc=$?
set -e
check_eq "invalid JSON exits 0" "0" "$bad_rc"
check_eq "invalid JSON prints fallback label" "statusline" "$bad_out"
check_eq "non-object JSON exits 0" "0" "$list_rc"
check_eq "non-object JSON prints fallback label" "statusline" "$list_out"

# 13. context_window.current_usage preference, dict summation, scalar int, explicit null, and override preservation
cu_dict_out="$(printf '%s' '{"model":{"display_name":"Active"},"context_window":{"used_percentage":27,"total_input_tokens":950000,"current_usage":{"input_tokens":12000,"cache_creation_input_tokens":8000,"cache_read_input_tokens":248000,"output_tokens":99000}}}' \
    | env -i PATH="$PATH" HOME="$scratch_folder/no-home" OWO_HOME="$basic_owo" NO_COLOR=1 python3 "$statusline_path")"
check_eq "current_usage dict sums input + cache creation + cache read over total_input_tokens" \
    "Active │ ctx 27% 268k │ plan n/a" "$cu_dict_out"

cu_scalar_out="$(printf '%s' '{"model":{"display_name":"Scalar"},"context_window":{"used_percentage":40,"total_input_tokens":950000,"current_usage":150000}}' \
    | env -i PATH="$PATH" HOME="$scratch_folder/no-home" OWO_HOME="$basic_owo" NO_COLOR=1 python3 "$statusline_path")"
check_eq "current_usage scalar int overrides total_input_tokens" \
    "Scalar │ ctx 40% 150k │ plan n/a" "$cu_scalar_out"

cu_null_out="$(printf '%s' '{"model":{"display_name":"Compact"},"context_window":{"used_percentage":12,"total_input_tokens":950000,"current_usage":null}}' \
    | env -i PATH="$PATH" HOME="$scratch_folder/no-home" OWO_HOME="$basic_owo" NO_COLOR=1 python3 "$statusline_path")"
check_eq "explicit current_usage null post-/compact omits stale total_input_tokens" \
    "Compact │ ctx 12% │ plan n/a" "$cu_null_out"

cu_mixed_out="$(printf '%s' '{"model":{"display_name":"Mixed"},"context_window":{"used_percentage":20,"total_input_tokens":950000,"current_usage":{"input_tokens":5000,"cache_creation_input_tokens":true,"cache_read_input_tokens":-100,"output_tokens":4000}}}' \
    | env -i PATH="$PATH" HOME="$scratch_folder/no-home" OWO_HOME="$basic_owo" NO_COLOR=1 python3 "$statusline_path")"
check_eq "current_usage dict ignores bools, negatives, and output_tokens" \
    "Mixed │ ctx 20% 5k │ plan n/a" "$cu_mixed_out"

cu_invalid_dict_out="$(printf '%s' '{"model":{"display_name":"BadDict"},"context_window":{"used_percentage":20,"total_input_tokens":950000,"current_usage":{"input_tokens":true,"cache_creation_input_tokens":-5,"cache_read_input_tokens":"bad"}}}' \
    | env -i PATH="$PATH" HOME="$scratch_folder/no-home" OWO_HOME="$basic_owo" NO_COLOR=1 python3 "$statusline_path")"
check_eq "current_usage dict with zero valid ints omits tokens without falling back" \
    "BadDict │ ctx 20% │ plan n/a" "$cu_invalid_dict_out"

cu_empty_dict_out="$(printf '%s' '{"model":{"display_name":"EmptyDict"},"context_window":{"used_percentage":20,"total_input_tokens":950000,"current_usage":{}}}' \
    | env -i PATH="$PATH" HOME="$scratch_folder/no-home" OWO_HOME="$basic_owo" NO_COLOR=1 python3 "$statusline_path")"
check_eq "empty current_usage dict omits tokens cleanly" \
    "EmptyDict │ ctx 20% │ plan n/a" "$cu_empty_dict_out"

cu_zero_dict_out="$(printf '%s' '{"model":{"display_name":"Zero"},"context_window":{"used_percentage":1,"total_input_tokens":950000,"current_usage":{"input_tokens":0,"cache_creation_input_tokens":0,"cache_read_input_tokens":0}}}' \
    | env -i PATH="$PATH" HOME="$scratch_folder/no-home" OWO_HOME="$basic_owo" NO_COLOR=1 python3 "$statusline_path")"
check_eq "current_usage dict of explicit zeros renders 0" \
    "Zero │ ctx 1% 0 │ plan n/a" "$cu_zero_dict_out"

cu_bool_scalar_out="$(printf '%s' '{"model":{"display_name":"BoolScalar"},"context_window":{"used_percentage":20,"total_input_tokens":950000,"current_usage":true}}' \
    | env -i PATH="$PATH" HOME="$scratch_folder/no-home" OWO_HOME="$basic_owo" NO_COLOR=1 python3 "$statusline_path")"
check_eq "current_usage scalar bool is ignored without falling back" \
    "BoolScalar │ ctx 20% │ plan n/a" "$cu_bool_scalar_out"

cu_override_total_out="$(printf '%s' '{"model":{"display_name":"OverrideTotal"},"context_window":{"used_percentage":27,"total_input_tokens":950000,"current_usage":{"input_tokens":12000}}}' \
    | env -i PATH="$PATH" HOME="$scratch_folder/no-home" OWO_HOME="$basic_owo" OWO_STATUSLINE_FIELDS_JSON='{"context_tokens":"context_window.total_input_tokens"}' NO_COLOR=1 python3 "$statusline_path")"
check_eq "OWO_STATUSLINE_FIELDS_JSON override to total_input_tokens is respected" \
    "OverrideTotal │ ctx 27% 950k │ plan n/a" "$cu_override_total_out"

cu_override_missing_out="$(printf '%s' '{"model":{"display_name":"OverrideMissing"},"context_window":{"used_percentage":27,"total_input_tokens":950000}}' \
    | env -i PATH="$PATH" HOME="$scratch_folder/no-home" OWO_HOME="$basic_owo" OWO_STATUSLINE_FIELDS_JSON='{"context_tokens":"ctx.missing_tok"}' NO_COLOR=1 python3 "$statusline_path")"
check_eq "custom OWO_STATUSLINE_FIELDS_JSON context_tokens does not fall back to total_input_tokens" \
    "OverrideMissing │ ctx 27% │ plan n/a" "$cu_override_missing_out"

cu_override_null_out="$(printf '%s' '{"model":{"display_name":"OverrideNull"},"context_window":{"used_percentage":27,"total_input_tokens":950000,"current_usage":150000}}' \
    | env -i PATH="$PATH" HOME="$scratch_folder/no-home" OWO_HOME="$basic_owo" OWO_STATUSLINE_FIELDS_JSON='{"context_tokens":null}' NO_COLOR=1 python3 "$statusline_path")"
check_eq "custom OWO_STATUSLINE_FIELDS_JSON context_tokens=null disables tokens" \
    "OverrideNull │ ctx 27% │ plan n/a" "$cu_override_null_out"

cu_override_explicit_cu_out="$(printf '%s' '{"model":{"display_name":"ExplicitCU"},"context_window":{"used_percentage":27,"total_input_tokens":950000}}' \
    | env -i PATH="$PATH" HOME="$scratch_folder/no-home" OWO_HOME="$basic_owo" OWO_STATUSLINE_FIELDS_JSON='{"context_tokens":"context_window.current_usage"}' NO_COLOR=1 python3 "$statusline_path")"
check_eq "explicit OWO_STATUSLINE_FIELDS_JSON context_tokens=current_usage does not fall back to total_input_tokens" \
    "ExplicitCU │ ctx 27% │ plan n/a" "$cu_override_explicit_cu_out"

if [ "$failure_count" -ne 0 ]; then
    echo "$failure_count check(s) failed"
    exit 1
fi
echo "all checks passed"
