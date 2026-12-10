#!/bin/bash
# Starts a chat for anything that isn't a ticket - research, questions, cleanup.
# It asks what we're talking about, a quick model names a folder under $WORKSPACE_FOLDER/chats,
# and once you press Enter your answer goes in its README.md and the agent starts there, already working on it.
set -euo pipefail

source "$(dirname "$0")/macro-helpers.sh"

usage() {
    cat <<'EOF'
Usage: new-chat.sh [--description <text>] [--name <folder>] [--yes|--non-interactive] [--no-launch] [<description>]
EOF
}

non_interactive=0
no_launch=0
cli_description=""
cli_name=""

while [ "$#" -gt 0 ]; do
    case "$1" in
        -d|--description)
            [ "$#" -ge 2 ] || { echo "new-chat: --description requires a value" >&2; exit 2; }
            cli_description="$2"
            non_interactive=1
            shift 2
            ;;
        --name)
            [ "$#" -ge 2 ] || { echo "new-chat: --name requires a value" >&2; exit 2; }
            cli_name="$2"
            non_interactive=1
            shift 2
            ;;
        -y|--yes|--non-interactive)
            non_interactive=1
            shift
            ;;
        --no-launch)
            no_launch=1
            non_interactive=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        --)
            shift
            if [ "$#" -gt 0 ]; then
                cli_description="$*"
                non_interactive=1
            fi
            break
            ;;
        -*)
            echo "new-chat: unknown option '$1'" >&2
            usage >&2
            exit 2
            ;;
        *)
            if [ -z "$cli_description" ]; then
                cli_description="$1"
            else
                cli_description="$cli_description $1"
            fi
            non_interactive=1
            shift
            ;;
    esac
done

if [ "$non_interactive" -eq 0 ]; then
    reopen_in_terminal_unless_interactive "$0"
fi
load_agent_config
chats_folder="$WORKSPACE_FOLDER/chats"

description="$cli_description"
if [ "$non_interactive" -eq 0 ]; then
    printf 'What are we talking about? '
    read -r description
fi

chat_name=""
if [ -n "$cli_name" ]; then
    chat_name=$(folder_safe_name "$cli_name")
elif [ -n "$description" ]; then
    echo "thinking..."
    chat_name=$(folder_safe_name "$(ask_quick_model "Name a folder for this conversation. Reply with ONLY the name: 1 to 4 words, each starting with a capital letter, joined by hyphens, letters, digits and hyphens only, like Clean-Up-Desktop or Compare-Note-Apps.

Description: $description" | head -n 1)")
fi
[ -n "$chat_name" ] || chat_name=$(date +%Y-%m-%d-%H%M)

chat_name=$(next_free_name "$chats_folder" "$chat_name")
chat_folder="$chats_folder/$chat_name"
if [ "$non_interactive" -eq 0 ]; then
    wait_for_enter_to_start "Make $chat_folder and start the agent there"
fi

mkdir -p "$chat_folder"
printf '# %s\n\n%s\n' "$chat_name" "$description" >"$chat_folder/README.md"

if [ "$no_launch" -eq 1 ]; then
    printf '%s\n' "$chat_folder"
    exit 0
fi

# The agent opens working on what you said, or waits for you if you said nothing - start_agent execs, so only one runs
# Note: bash 3.2 calls an empty "${array[@]}" unbound under set -u - the + form expands an empty AGENT_CHAT_FLAGS to nothing
cd "$chat_folder"
if [ -n "$description" ]; then
    start_agent "$chat_name" ${AGENT_CHAT_FLAGS[@]+"${AGENT_CHAT_FLAGS[@]}"} "$description"
fi
start_agent "$chat_name" ${AGENT_CHAT_FLAGS[@]+"${AGENT_CHAT_FLAGS[@]}"}
