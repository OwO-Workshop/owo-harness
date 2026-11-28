#!/bin/bash
# The code every macro shares, written once here so each macro stays short - sourced, never run on its own.
# macOS only, the terminals are driven with AppleScript.

# Which agent the macros run lives in this machine's settings, outside the repo - INSTALL.md writes the file
# A hotkey runs the macros without your shell profile, so a ~/.zshrc export never reaches them
MACHINE_SETTINGS_FILE="$HOME/context/machine.env"

# Sources the machine settings, or stops the macro with what's missing - call it after reopen_in_terminal_unless_interactive so the error shows
load_agent_config() {
    if [ ! -f "$MACHINE_SETTINGS_FILE" ]; then
        echo "macros: no machine settings at $MACHINE_SETTINGS_FILE - write it as ~/context/harness/INSTALL.md says" >&2
        exit 1
    fi
    source "$MACHINE_SETTINGS_FILE"
    if [ -z "${AGENT_COMMAND[*]:-}" ] || [ -z "${QUICK_MODEL_COMMAND[*]:-}" ]; then
        echo "macros: $MACHINE_SETTINGS_FILE needs AGENT_COMMAND and QUICK_MODEL_COMMAND set" >&2
        exit 1
    fi
}

# Starts the interactive agent in the current folder and replaces the macro with it
# Takes the session name, then any arguments for the agent ( flags, a first prompt )
start_agent() {
    local session_name="$1"
    shift
    if [ -n "${AGENT_SESSION_NAME_FLAG:-}" ]; then
        exec "${AGENT_COMMAND[@]}" "$AGENT_SESSION_NAME_FLAG" "$session_name" "$@"
    fi
    exec "${AGENT_COMMAND[@]}" "$@"
}

# Prints a small, fast model's one-shot answer, no tools and no saved session
# Prints nothing when the call fails, so every caller needs a fallback
ask_quick_model() {
    "${QUICK_MODEL_COMMAND[@]}" "$1" </dev/null 2>/dev/null || true
}

# True when the app sits in either Applications folder - an app anywhere else isn't found
has_app() {
    [ -d "/Applications/$1.app" ] || [ -d "$HOME/Applications/$1.app" ]
}

# Opens a new terminal window and runs a command in it, in your own shell with your full PATH
# iTerm2 if you have it, else Ghostty ( 1.3 or newer, the first that speaks AppleScript ), else Terminal
# Takes the command, already quoted for a shell - it goes in as an argument, so quotes in it never break the AppleScript
open_in_terminal() {
    local command_line="$1"
    if has_app iTerm; then
        osascript - "$command_line" >/dev/null <<'APPLESCRIPT'
on run {command_line}
    tell application id "com.googlecode.iterm2"
        tell current session of (create window with default profile) to write text command_line
        activate
    end tell
end run
APPLESCRIPT
    elif has_app Ghostty; then
        osascript - "$command_line" >/dev/null <<'APPLESCRIPT'
on run {command_line}
    tell application id "com.mitchellh.ghostty"
        set surface_configuration to new surface configuration
        set initial input of surface_configuration to command_line & linefeed
        new window with configuration surface_configuration
        activate
    end tell
end run
APPLESCRIPT
    else
        osascript - "$command_line" >/dev/null <<'APPLESCRIPT'
on run {command_line}
    tell application id "com.apple.Terminal"
        do script command_line
        activate
    end tell
end run
APPLESCRIPT
    fi
}

# A hotkey runs a macro with no terminal, so a macro that asks a question reopens itself in a new window and exits
# Takes the macro's own path ( "$0" ), returns at once when we already have a terminal
reopen_in_terminal_unless_interactive() {
    if [ -t 0 ]; then
        return 0
    fi
    local absolute_path
    absolute_path="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
    open_in_terminal "$(printf '%q' "$absolute_path")"
    exit 0
}

# Strips text down to letters, digits, - and _, at most 40 of them - safe as a folder, in sed and in a branch name
folder_safe_name() {
    printf '%s' "$1" | tr -cd 'A-Za-z0-9_-' | cut -c1-40
}

# Prints the name, or the first free <name>-2, <name>-3... in the parent folder - so a macro never writes into an existing folder
next_free_name() {
    local parent_folder="$1"
    local base_name="$2"
    local candidate="$2"
    local suffix=2
    while [ -e "$parent_folder/$candidate" ]; do
        candidate="$base_name-$suffix"
        suffix=$((suffix + 1))
    done
    printf '%s' "$candidate"
}
