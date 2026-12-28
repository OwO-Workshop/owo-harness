#!/usr/bin/env bash
# Find install settings in a terminal and save them to $OWO_HOME/machine.env.

set -euo pipefail

if [[ -t 1 ]] && command -v tput >/dev/null 2>&1 && [[ "$(tput colors 2>/dev/null || echo 0)" -ge 8 ]]; then
  BOLD=$(tput bold); DIM=$(tput dim); RESET=$(tput sgr0)
  BLUE=$(tput setaf 4); GREEN=$(tput setaf 2); YELLOW=$(tput setaf 3)
else
  BOLD=""; DIM=""; RESET=""; BLUE=""; GREEN=""; YELLOW=""
fi

ENV_FILE="${ENV_FILE:-.env}"
WRITTEN_ENV=()
CUSTOM_LINES=()

_clear() {
  [[ -t 1 ]] || return 0
  if command -v tput >/dev/null 2>&1 && tput clear 2>/dev/null; then return 0; fi
  printf '\033[2J\033[3J\033[H'
}
say()  { printf '  %s\n' "$1"; }
note() { printf '  %s%s%s\n' "$DIM" "$1" "$RESET"; }
warn() { printf '  %s⚠ %s%s\n' "$YELLOW" "$1" "$RESET"; }

pause() {
  printf '  %s%s%s ' "$DIM" "${1:-Press Enter to continue}" "$RESET"
  read -r _ || true
}
# _existing KEY: current value of KEY in ENV_FILE, if any, with write_env's single
# quotes or a plain dotenv double-quoted value undone.
_existing() {
  [[ -f "$ENV_FILE" ]] || return 1
  local line value sq="'\\''" q="'"; line=$(grep -E "^${1}=" "$ENV_FILE" | tail -n1) || return 1
  value="${line#*=}"
  if [[ "$value" == \'*\' ]]; then value="${value:1:${#value}-2}"; value="${value//"$sq"/$q}"
  elif [[ "$value" == \"*\" ]]; then
    value="${value:1:${#value}-2}"
    [[ "$value" == *[\\\$\"]* ]] && return 1
  fi
  printf '%s' "$value"
}
refuse_symlink() {
  [[ -L "$1" ]] || return 0
  warn "refusing symlink $1"
  exit 1
}
snapshot_custom_lines() {
  CUSTOM_LINES=()
  [[ -f "$ENV_FILE" && ! -L "$ENV_FILE" ]] || return 0
  local line key skip
  while IFS= read -r line || [[ -n "$line" ]]; do
    skip=0
    for key in "${ANSWER_KEYS[@]}"; do
      [[ "$line" == "$key="* ]] && skip=1 && break
    done
    (( skip )) || CUSTOM_LINES+=("$line")
  done < "$ENV_FILE"
}
# write_env KEY VALUE upserts KEY='VALUE' into ENV_FILE. Refuses a symlink
# $OWO_HOME or $ENV_FILE, writes a 0600 temp file beside ENV_FILE, then mv.
write_env() {
  local key="$1" value="$2" tmp sq="'\\''" dir
  refuse_symlink "$OWO_HOME"
  refuse_symlink "$ENV_FILE"
  dir="$(dirname "$ENV_FILE")"
  [[ -e "$ENV_FILE" ]] || (umask 077 && : > "$ENV_FILE")
  tmp="$(umask 077 && mktemp "$dir/.machine.env.XXXXXX")"
  grep -vE "^${key}=" "$ENV_FILE" > "$tmp" || true
  printf "%s='%s'\n" "$key" "${value//\'/$sq}" >> "$tmp"
  if ! chmod 0600 "$tmp" || ! mv "$tmp" "$ENV_FILE"; then
    rm -f "$tmp"
    exit 1
  fi
  printf -v "$key" '%s' "$value"
  WRITTEN_ENV+=("$key")
  printf '  %s✓ wrote%s %s → %s\n' "$GREEN" "$RESET" "$key" "$ENV_FILE"
}
verify_saved() {
  local key line
  bash -n "$ENV_FILE"
  for key in "${ANSWER_KEYS[@]}"; do grep -qE "^${key}=" "$ENV_FILE"; done
  if (( ${#CUSTOM_LINES[@]} )); then
    for line in "${CUSTOM_LINES[@]}"; do grep -Fxq -- "$line" "$ENV_FILE"; done
  fi
}
finish() {
  local repo_root harness_sha
  _clear
  printf '\n%s%s  ✓ Setup complete%s\n' "$BOLD" "$GREEN" "$RESET"
  (( ${#WRITTEN_ENV[@]} )) && note "wrote ${#WRITTEN_ENV[@]} value(s) to $ENV_FILE: ${WRITTEN_ENV[*]}"
  note "saved $ENV_FILE"
  repo_root="${INSTALL_FILE%/INSTALL.md}"
  harness_sha="$(git -C "$repo_root" rev-parse HEAD 2>/dev/null || printf 'unknown')"
  note "harness $harness_sha"
  printf '\n'
  say "Fresh-session behavioral canary:"
  say "I want a keyboard shortcut for an existing button — trace owner, design principle, and independent check before editing"
  printf '\n'
}
# Every setting this wizard saves, in order - the Settings table in tools/install-wizard/README.md says how each is found, so change both together
ANSWER_KEYS=(WIPE_OLD_CONTEXT HARNESSES MACROS_HARNESS WORKSPACE_FOLDER PROJECT_ROOT BRANCH_HANDLE
  VOICE_SAMPLES REFERENCE_REPOS DELETE_SECOND_RULES_FILES REPLACE_STATUS_LINE)
_owo_script="${BASH_SOURCE[0]}"
while [ -L "$_owo_script" ]; do
    _owo_dir="$(cd -P "$(dirname "$_owo_script")" && pwd)"
    _owo_script="$(readlink "$_owo_script")"
    case "$_owo_script" in /*) ;; *) _owo_script="$_owo_dir/$_owo_script" ;; esac
done
INSTALL_FILE="$(cd -P "$(dirname "$_owo_script")/../.." && pwd)/INSTALL.md"
source "$(cd -P "$(dirname "$_owo_script")/.." && pwd)/lib/owo-home.sh"
unset _owo_script _owo_dir

# set_found KEY VALUE MARK sets KEY and its card mark - found, saved or default. A saved value wins, except WIPE_OLD_CONTEXT.
set_found() {
  local saved=""
  [[ "$1" == WIPE_OLD_CONTEXT ]] || saved=$(_existing "$1" || true)
  if [[ -n "$saved" ]]; then printf -v "$1" '%s' "$saved"; printf -v "MARK_$1" saved
  else printf -v "$1" '%s' "$2"; printf -v "MARK_$1" '%s' "$3"; fi
}

# found_or_default KEY VALUE DEFAULT is set_found, marking an empty VALUE as the default
found_or_default() {
  if [[ -n "$2" ]]; then set_found "$1" "$2" found; else set_found "$1" "$3" default; fi
}

# agent_commands_on_path: the first word of each Agent command in INSTALL.md's Examples table that's on PATH
agent_commands_on_path() {
  local command_name found=""
  for command_name in $(grep -E '^\| Agent command \|' "$INSTALL_FILE" 2>/dev/null | grep -oE '`[^` ]+' | tr -d '`'); do
    command -v "$command_name" >/dev/null 2>&1 && found+="$command_name "
  done
  printf '%s' "${found% }"
}

# busiest_project_root: of the usual code folder names, the one under $HOME holding the most git repos
busiest_project_root() {
  local folder count best="" best_count=0
  for folder in code src projects dev repos work git Developer; do
    [[ -d "$HOME/$folder" ]] || continue
    count=$(find "$HOME/$folder" -mindepth 2 -maxdepth 3 -name .git 2>/dev/null | wc -l | tr -d ' ')
    if (( count > best_count )); then best="$folder"; best_count=$count; fi
  done
  printf '%s' "$best"
}

# branch_handle_from_login: the GitHub login, else git's user.name, as up to 8 lowercase letters and digits
branch_handle_from_login() {
  local login
  login=$(gh api user --jq .login 2>/dev/null || git config user.name 2>/dev/null || true)
  printf '%s' "$login" | tr 'A-Z' 'a-z' | tr -cd 'a-z0-9' | cut -c1-8
}

# voice_samples_in_extensions: $OWO_HOME/extensions/voice.md when it's filled past its template
voice_samples_in_extensions() {
  local voice_file="$OWO_HOME/extensions/voice.md" template="${INSTALL_FILE%/INSTALL.md}/templates/extensions/voice.md"
  [[ -f "$voice_file" ]] && ! cmp -s "$voice_file" "$template" && printf '%s' "$voice_file"
  return 0
}

# reference_repo_urls: the origin URL of each clone in $OWO_HOME/repos/
reference_repo_urls() {
  local clone urls=""
  for clone in "$OWO_HOME"/repos/*/; do
    [[ -d "$clone.git" ]] && urls+="$(git -C "$clone" remote get-url origin 2>/dev/null) "
  done
  printf '%s' "${urls% }"
}

# normalize_paths puts WORKSPACE_FOLDER and PROJECT_ROOT in the shapes the Settings table holds
normalize_paths() {
  if [[ "$WORKSPACE_FOLDER" == '~' || "$WORKSPACE_FOLDER" == '~'/* ]]; then WORKSPACE_FOLDER="$HOME${WORKSPACE_FOLDER:1}"; fi
  [[ "$WORKSPACE_FOLDER" == /* ]] || WORKSPACE_FOLDER="$HOME/$WORKSPACE_FOLDER"
  WORKSPACE_FOLDER="${WORKSPACE_FOLDER%/}"
  PROJECT_ROOT="${PROJECT_ROOT#\~/}"
  PROJECT_ROOT="${PROJECT_ROOT#"$HOME"/}"
  PROJECT_ROOT="${PROJECT_ROOT%/}"
}

# show_card prints every setting, marked saved, default or changed - the Settings half of the install card in tools/install-wizard/screens.md
show_card() {
  local key mark
  _clear
  printf '\n%s%s  Install settings - nothing saved yet%s\n\n' "$BOLD" "$BLUE" "$RESET"
  for key in "${ANSWER_KEYS[@]}"; do
    [[ "$key" == WIPE_OLD_CONTEXT ]] && continue
    mark="MARK_$key"; mark="${!mark}"
    [[ "$mark" == found ]] && mark="" || mark="($mark)"
    printf '  %-25s  %s  %s%s%s\n' "$key" "${!key}" "$DIM" "$mark" "$RESET"
  done
  printf '\n'
  say "Reply  wipe           the agent backs up and wipes, then installs"
  say "       install        install over what's here, nothing deleted"
  say "       <KEY> <value>  change one setting"
  note "Saves to $ENV_FILE. Ctrl-C quits and saves nothing."
}

run_wizard() {

ENV_FILE="$OWO_HOME/machine.env"
refuse_symlink "$OWO_HOME"
refuse_symlink "$ENV_FILE"

set_found WIPE_OLD_CONTEXT no default
found_or_default HARNESSES "$(agent_commands_on_path)" ""
found_or_default MACROS_HARNESS "${HARNESSES%% *}" ""
# shellcheck disable=SC2088 # Literal ~/ default expanded later by normalize_paths
set_found WORKSPACE_FOLDER "~/Documents/workspace" default
found_or_default PROJECT_ROOT "$(busiest_project_root)" code
found_or_default BRANCH_HANDLE "$(branch_handle_from_login)" "${USER:-$(id -un)}"
found_or_default VOICE_SAMPLES "$(voice_samples_in_extensions)" default
found_or_default REFERENCE_REPOS "$(reference_repo_urls)" none
set_found DELETE_SECOND_RULES_FILES "yes on wipe, no on install" default
set_found REPLACE_STATUS_LINE "yes on wipe, no on install" default

while :; do
  show_card
  read -e -r -p "  Reply: " reply || exit 1
  case "$reply" in
    wipe|install)
      if [[ -z "$HARNESSES" || " $HARNESSES " != *" $MACROS_HARNESS "* ]]; then
        warn "set HARNESSES, and MACROS_HARNESS to one of them, first"; pause; continue
      fi
      # shellcheck disable=SC2034 # Read indirectly via ${!key} over ANSWER_KEYS
      if [[ "$reply" == wipe ]]; then WIPE_OLD_CONTEXT=yes; follower=yes; else WIPE_OLD_CONTEXT=no; follower=no; fi
      # shellcheck disable=SC2034
      [[ "$MARK_DELETE_SECOND_RULES_FILES" == saved ]] || DELETE_SECOND_RULES_FILES=$follower
      # shellcheck disable=SC2034
      [[ "$MARK_REPLACE_STATUS_LINE" == saved ]] || REPLACE_STATUS_LINE=$follower
      break ;;
    *' '*)
      key="${reply%% *}"
      if [[ "$key" != WIPE_OLD_CONTEXT && " ${ANSWER_KEYS[*]} " == *" $key "* ]]; then
        printf -v "$key" '%s' "${reply#* }"; printf -v "MARK_$key" changed
      else warn "no setting called $key"; pause; fi ;;
    *) warn "reply wipe, install, or <KEY> <value>"; pause ;;
  esac
done

normalize_paths
refuse_symlink "$OWO_HOME"
refuse_symlink "$ENV_FILE"
mkdir -p "$(dirname "$ENV_FILE")"
snapshot_custom_lines
for key in "${ANSWER_KEYS[@]}"; do write_env "$key" "${!key}"; done
verify_saved

finish
say "Tell the agent to carry on with INSTALL.md step 0 - its card shows these as saved."
printf '\n'
}

run_wizard "$@"; exit
