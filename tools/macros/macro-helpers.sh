#!/bin/bash
# The code every macro shares - each macro sources it, it's never run on its own
# Prefers OwO Mux over control.sock, with macOS AppleScript terminal fallbacks

_owo_script="${BASH_SOURCE[0]}"
while [ -L "$_owo_script" ]; do
    _owo_dir="$(CDPATH='' cd -P -- "$(dirname -- "$_owo_script")" && pwd)"
    _owo_script="$(readlink "$_owo_script")"
    case "$_owo_script" in /*) ;; *) _owo_script="$_owo_dir/$_owo_script" ;; esac
done
_owo_lib_dir="$(CDPATH='' cd -P -- "$(dirname -- "$_owo_script")/.." && pwd)/lib"
source "$_owo_lib_dir/owo-home.sh"
source "$_owo_lib_dir/owo-mux.sh"
unset _owo_script _owo_dir _owo_lib_dir

# Which agent the macros run lives in this machine's settings, outside the repo - INSTALL.md writes the file
# A hotkey runs a macro without your shell profile, so a ~/.zshrc export never reaches it
MACHINE_SETTINGS_FILE="$OWO_HOME/machine.env"

# Sources the machine settings, or stops the macro with what's missing
# Call it after reopen_in_terminal_unless_interactive, so the error lands in a window you can see
load_agent_config() {
    if [ ! -f "$MACHINE_SETTINGS_FILE" ]; then
        echo "macros: no machine settings at $MACHINE_SETTINGS_FILE - write it as $OWO_HOME/harness/INSTALL.md says" >&2
        exit 1
    fi
    # shellcheck source=/dev/null
    source "$MACHINE_SETTINGS_FILE"
    if [ -z "${AGENT_COMMAND[*]:-}" ] || [ -z "${QUICK_MODEL_COMMAND[*]:-}" ] || [ -z "${WORKSPACE_FOLDER:-}" ]; then
        echo "macros: $MACHINE_SETTINGS_FILE needs AGENT_COMMAND, QUICK_MODEL_COMMAND and WORKSPACE_FOLDER set" >&2
        exit 1
    fi
}

# Says what the macro is about to do and waits for Enter - call it after the last question, before anything is made
# It reads a whole line, so dictated text sits there until you press Enter, and Ctrl-C here leaves nothing behind
wait_for_enter_to_start() {
    printf '%s - Enter to start, Ctrl-C to cancel ' "$1"
    read -r _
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

# True when the app sits in /Applications or ~/Applications
has_app() {
    [ -d "/Applications/$1.app" ] || [ -d "$HOME/Applications/$1.app" ]
}

# Launches a shell command in a new OwO Mux session over control.sock when live.
open_in_owo_mux() {
    local command_line="$1"
    can_use_owo_mux || return 1
    local mux_bin socket_path work_dir login_shell
    mux_bin="$(owo_mux_bin)" || return 1
    socket_path="$(owo_mux_socket_path)" || return 1
    work_dir="${PWD:-${HOME:-/}}"
    login_shell="${SHELL:-}"
    if [ -n "$login_shell" ] && [ -x "$login_shell" ]; then
        case "$(basename -- "$login_shell")" in
            zsh | bash | ksh | sh | dash) ;;
            *) login_shell="" ;;
        esac
    else
        login_shell=""
    fi
    if [ -z "$login_shell" ]; then
        if [ -x /bin/zsh ]; then
            login_shell="/bin/zsh"
        else
            login_shell="/bin/bash"
        fi
    fi
    "$mux_bin" ctl --socket "$socket_path" sessions create \
        --cwd "$work_dir" \
        --program "$login_shell" \
        --arg "-lic" \
        --arg "$command_line" </dev/null >/dev/null 2>&1
}

open_in_iterm() {
    local command_line="$1"
    osascript - "$command_line" >/dev/null <<'APPLESCRIPT'
on run {command_line}
    tell application id "com.googlecode.iterm2"
        tell current session of (create window with default profile) to write text command_line
        activate
    end tell
end run
APPLESCRIPT
}

open_in_ghostty() {
    local command_line="$1"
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
}

open_in_apple_terminal() {
    local command_line="$1"
    osascript - "$command_line" >/dev/null <<'APPLESCRIPT'
on run {command_line}
    tell application id "com.apple.Terminal"
        do script command_line
        activate
    end tell
end run
APPLESCRIPT
}

# Opens a new terminal session and runs a command in your own shell with your full PATH.
# Prefers a live OwO Mux session over control.sock, then falls back to iTerm2 -> Ghostty 1.3+ -> Terminal.
# OWO_MACROS_TERMINAL overrides selection: auto (default), owo-mux, iterm, ghostty, or terminal.
open_in_terminal() {
    local command_line="$1"
    local terminal_pref="${OWO_MACROS_TERMINAL:-auto}"
    case "$terminal_pref" in
        auto | owo-mux)
            if open_in_owo_mux "$command_line"; then
                return 0
            fi
            if has_app iTerm; then
                open_in_iterm "$command_line"
            elif has_app Ghostty; then
                open_in_ghostty "$command_line"
            else
                open_in_apple_terminal "$command_line"
            fi
            ;;
        iterm | iterm2)
            open_in_iterm "$command_line"
            ;;
        ghostty)
            open_in_ghostty "$command_line"
            ;;
        terminal)
            open_in_apple_terminal "$command_line"
            ;;
        *)
            echo "macros: unknown OWO_MACROS_TERMINAL '$terminal_pref' (expected auto, owo-mux, iterm, ghostty, or terminal)" >&2
            return 1
            ;;
    esac
}

# Reopens the macro in a new terminal window and exits - a hotkey runs it with no terminal to ask questions in
# Takes the macro's own path ( "$0" ), and returns at once when we already have a terminal
reopen_in_terminal_unless_interactive() {
    if [ -t 0 ]; then
        return 0
    fi
    local absolute_path
    absolute_path="$(CDPATH='' cd -- "$(dirname -- "$1")" && pwd)/$(basename -- "$1")"
    open_in_terminal "$(printf '%q' "$absolute_path")"
    exit 0
}

# Strips text down to letters, digits, - and _, at most 40 of them - safe as a folder, in sed and in a branch name
folder_safe_name() {
    printf '%s' "$1" | tr -cd 'A-Za-z0-9_-' | cut -c1-40
}

# Prints the name, or the first free <name>-2, <name>-3... in the parent folder - so each macro starts in a fresh folder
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

# Replaces every literal occurrence of $1 with $2 in file $3 via an atomic temp file beside $3.
# Works identically on BSD/macOS and GNU/Linux sed without backup sidecars, and preserves file permissions.
# Returns non-zero with a message on stderr if arguments are invalid, search is empty, inputs contain newlines, $3 is missing, or replacement fails.
replace_in_file() {
    if [ "$#" -ne 3 ]; then
        echo "replace_in_file: expected 3 arguments (<search> <replacement> <file>)" >&2
        return 1
    fi
    local search="$1"
    local replacement="$2"
    local target_file="$3"
    if [ -z "$search" ]; then
        echo "replace_in_file: search string must not be empty" >&2
        return 1
    fi
    case "$search$replacement" in
        *$'\n'*)
            echo "replace_in_file: search and replacement must be single-line" >&2
            return 1
            ;;
    esac
    if [ ! -f "$target_file" ]; then
        echo "replace_in_file: file not found: $target_file" >&2
        return 1
    fi
    local escaped_search escaped_replacement target_dir tmp_file file_mode=""
    escaped_search="$(printf '%s\n' "$search" | sed -e 's/\\/\\\\/g' -e 's/\[/\\[/g' -e 's/\]/\\]/g' -e 's/[.*^$]/\\&/g' -e 's/\//\\\//g')" || return 1
    escaped_replacement="$(printf '%s\n' "$replacement" | sed -e 's/\\/\\\\/g' -e 's/&/\\&/g' -e 's/\//\\\//g')" || return 1
    target_dir="$(dirname -- "$target_file")" || return 1
    case "$target_dir" in
        -*) target_dir="./$target_dir" ;;
    esac
    tmp_file="$(mktemp "$target_dir/.replace_in_file.XXXXXX")" || return 1
    if ! sed -e "s/$escaped_search/$escaped_replacement/g" -- "$target_file" > "$tmp_file"; then
        rm -f -- "$tmp_file"
        return 1
    fi
    if chmod --reference="$target_file" "$tmp_file" 2>/dev/null; then
        :
    else
        file_mode="$(stat -L -c '%a' -- "$target_file" 2>/dev/null || stat -L -f '%Lp' -- "$target_file" 2>/dev/null || true)"
        case "$file_mode" in
            ''|*[!0-7]*)
                echo "replace_in_file: failed to read permissions for $target_file" >&2
                rm -f -- "$tmp_file"
                return 1
                ;;
        esac
        if ! chmod -- "$file_mode" "$tmp_file"; then
            rm -f -- "$tmp_file"
            return 1
        fi
    fi
    if ! mv -f -- "$tmp_file" "$target_file"; then
        rm -f -- "$tmp_file"
        return 1
    fi
}
