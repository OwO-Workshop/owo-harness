#!/bin/bash
# Make a ticket: asks what we're working on, then, once you press Enter, opens the agent in that ticket's workspace, already briefed.
# An answer that names an existing ticket reopens it. Anything else gets a new workspace from Template/,
# the request in plan.md, and working clones of the repos it needs from ~/context/repos.
set -euo pipefail

# The reference clones - the repos a ticket can pick from
REFERENCE_REPOS_FOLDER="$HOME/context/repos"

source "$(dirname "$0")/macro-helpers.sh"
reopen_in_terminal_unless_interactive "$0"
load_agent_config
# Where the ticket workspaces live, Template/ included
tickets_folder="$WORKSPACE_FOLDER/tickets"

# Reopens an old ticket, with the agent briefed on where we left off
open_ticket() {
    local ticket_name="$1"
    wait_for_enter_to_start "Reopen $tickets_folder/$ticket_name and start the agent there"
    cd "$tickets_folder/$ticket_name"
    start_agent "$ticket_name" "We're back on this ticket. Read plan.md and look at what's here: .scratch/, docs/, git log, and the repos in context/ with their branches. In 5 to 10 lines total: what the ticket is, where we left off, then ask me what we want to do. Read only until I answer."
}

lowercase() {
    printf '%s' "$1" | tr '[:upper:]' '[:lower:]'
}

request=""
while [ -z "$request" ]; do
    printf 'What ticket are we working on? '
    read -r request
done

# Lists every existing ticket with the start of its plan. A request that matches a ticket's name, any case, opens it
existing_tickets=""
for ticket_folder in "$tickets_folder"/*/; do
    [ -d "$ticket_folder" ] || continue
    ticket_name=$(basename "$ticket_folder")
    [ "$ticket_name" = Template ] && continue
    if [ "$(lowercase "$ticket_name")" = "$(lowercase "$request")" ]; then
        open_ticket "$ticket_name"
    fi
    plan_start=$({ cat "$ticket_folder/plan.md" "$ticket_folder/README.md" 2>/dev/null || true; } | { grep -v '^#' || true; } | tr -s '\n\t ' '   ' | cut -c1-300)
    existing_tickets="$existing_tickets- $ticket_name: $plan_start
"
done

# Lists each reference repo with its top two folder levels, so the model can tell which repo holds what
repo_menu=""
for repo_folder in "$REFERENCE_REPOS_FOLDER"/*/; do
    [ -d "$repo_folder" ] || continue
    repo_folders=$({ git -C "$repo_folder" ls-tree -rd --name-only HEAD 2>/dev/null || true; } | awk -F/ 'NF<=2 && !/(^|\/)\./' | tr '\n' ' ')
    repo_menu="$repo_menu$(basename "$repo_folder"): $repo_folders
"
done

# One quick model call: line 1 is OPEN <old ticket> or a new name, line 2 is the repos a new ticket needs
echo "thinking..."
answer=$(ask_quick_model "Route a work ticket request. Reply with EXACTLY two lines, nothing else.
If the request asks to open, resume or go back to an EXISTING ticket ( like \"open the ticket about X\", \"open ticket 123\", \"open this ticket\" ) and one of the existing tickets below matches it, line 1 is OPEN followed by that ticket's exact folder name, and line 2 is none.
Otherwise it's a NEW ticket, even when an existing one looks similar:
Line 1: a folder name for the ticket from the request ( what the work is, never filler like Open-Ticket ): 1 to 4 words, each starting with a capital letter, joined by hyphens, letters, digits and hyphens only, like Fix-Login-Timeout or Speed-Up-Search.
Line 2: the repos the ticket needs to change code in, by REPO NAME only ( the word before the colon, never a folder path ), space-separated, or none. Each repo is listed as name: its folders.
$repo_menu
Existing tickets ( folder: the start of its plan ):
$existing_tickets
Request: $request")

first_line=$(printf '%s\n' "$answer" | sed -n 1p)
case "$first_line" in
"OPEN "*)
    old_ticket=$(folder_safe_name "${first_line#OPEN }")
    if [ -n "$old_ticket" ] && [ "$old_ticket" != Template ] && [ -d "$tickets_folder/$old_ticket" ]; then
        open_ticket "$old_ticket"
    fi
    # No such ticket after all, so it's a new one
    first_line=""
    ;;
esac

# A request that's already a safe name is used as is, else the model's name, else the request stripped down
case "$request" in
*[!A-Za-z0-9_-]*) ticket_name=$(folder_safe_name "$first_line") ;;
*) ticket_name="$request" ;;
esac
[ -n "$ticket_name" ] || ticket_name=$(folder_safe_name "$request")
[ -n "$ticket_name" ] || ticket_name=Ticket
ticket_name=$(next_free_name "$tickets_folder" "$ticket_name")
ticket_folder="$tickets_folder/$ticket_name"

# Keeps only repos that really are in the reference folder - the model's line is stripped first, so no glob character survives
needed_repos=""
for repo_name in $(printf '%s\n' "$answer" | sed -n 2p | tr ',:' '  ' | tr -cd 'A-Za-z0-9_/ -'); do
    repo_name="${repo_name%%/*}"
    if [ -n "$repo_name" ] && [ -d "$REFERENCE_REPOS_FOLDER/$repo_name" ]; then
        needed_repos="$needed_repos $repo_name"
    fi
done
wait_for_enter_to_start "Make $ticket_folder with repos:${needed_repos:- none} and start the agent there"

mkdir -p "$tickets_folder"
if [ -d "$tickets_folder/Template" ]; then
    cp -R "$tickets_folder/Template" "$ticket_folder"
else
    mkdir -p "$ticket_folder"
fi
# Fills TICKET_NAME in every top-level markdown file - the rules file's own name differs per harness
for markdown_file in "$ticket_folder"/*.md; do
    if [ -f "$markdown_file" ]; then
        sed -i '' "s/TICKET_NAME/$ticket_name/g" "$markdown_file"
    fi
done
printf '# Plan\n\n%s\n' "$request" >"$ticket_folder/plan.md"
git -C "$ticket_folder" init -q

# Pulls every reference clone so it stays current - the working clones below come from each repo's origin, not from these
for repo_folder in "$REFERENCE_REPOS_FOLDER"/*/; do
    [ -d "$repo_folder" ] || continue
    git -C "$repo_folder" pull -q --ff-only || echo "couldn't update $(basename "$repo_folder"), using it as is"
done
for repo_name in $needed_repos; do
    git clone "$(git -C "$REFERENCE_REPOS_FOLDER/$repo_name" remote get-url origin)" "$ticket_folder/context/$repo_name"
done

cd "$ticket_folder"
start_agent "$ticket_name" "Read plan.md and list context/. In 5 to 10 lines total: a short summary of the ticket and the repos in context/, what you think we're going to do, then ask me what we want to do. Read only until I answer."
