#!/bin/bash
# Starts a chat for anything that isn't a ticket - research, questions, cleanup.
# It asks what we're talking about, a quick model names a folder under $PLAYGROUND_FOLDER,
# your answer goes in its README.md, and the agent starts there, already working on it.
set -euo pipefail

source "$(dirname "$0")/macro-helpers.sh"
reopen_in_terminal_unless_interactive "$0"
load_agent_config
# Every chat folder lives here
: "${PLAYGROUND_FOLDER:?set PLAYGROUND_FOLDER in ~/context/machine.env}"

printf 'What are we talking about? '
read -r description

chat_name=""
if [ -n "$description" ]; then
    echo "thinking..."
    chat_name=$(folder_safe_name "$(ask_quick_model "Name a folder for this conversation. Reply with ONLY the name: 1 to 4 words, each starting with a capital letter, joined by hyphens, letters, digits and hyphens only, like Clean-Up-Desktop or Compare-Note-Apps.

Description: $description" | head -n 1)")
fi
[ -n "$chat_name" ] || chat_name=$(date +%Y-%m-%d-%H%M)

mkdir -p "$PLAYGROUND_FOLDER"
chat_name=$(next_free_name "$PLAYGROUND_FOLDER" "$chat_name")
chat_folder="$PLAYGROUND_FOLDER/$chat_name"
mkdir -p "$chat_folder"
printf '# %s\n\n%s\n' "$chat_name" "$description" >"$chat_folder/README.md"

# The agent opens working on what you said, or waits for you if you said nothing - start_agent execs, so only one runs
# Note: bash 3.2 calls an empty "${array[@]}" unbound under set -u - the + form expands an empty AGENT_CHAT_FLAGS to nothing
cd "$chat_folder"
if [ -n "$description" ]; then
    start_agent "$chat_name" ${AGENT_CHAT_FLAGS[@]+"${AGENT_CHAT_FLAGS[@]}"} "$description"
fi
start_agent "$chat_name" ${AGENT_CHAT_FLAGS[@]+"${AGENT_CHAT_FLAGS[@]}"}
