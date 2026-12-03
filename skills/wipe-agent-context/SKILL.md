---
name: wipe-agent-context
description: "Wipe agent context: find every agent's old context on this machine, zip it to $OWO_HOME/backups, and delete it once the human says yes. INSTALL.md step 0 runs it."
disable-model-invocation: true
---

# Wipe agent context

Backs up all old agent context on this machine to one zip, then wipes it, so INSTALL.md can lay the harness down on a bare machine. Run from INSTALL.md? Step 2's list goes on step 0's install card, and the human's reply there is step 2's answer.

**INSTALL.md** sits two folders up from this skill: `<clone>/INSTALL.md`. Its **Examples** table holds what earlier installs found - the **Wipe folders** row, plus the rules-file and skills-folder rows. Every cell is a lead to verify.

**Your own home** is the set of wipe folders for the harness you're running in. Work them out by the Know your harness step. You're running out of it, so it stays, and you carry on in this session (step 5).

## Rules

A path that breaks one of these comes off the list, and you tell the human why.

- **Absolute, under `$HOME`, never `$HOME` itself.** Spell `~` out as `$HOME`'s exact value, strip a trailing `/`, and drop any path with a `.` or `..` part, so the restore puts everything back.

- **`$OWO_HOME/backups`, `$OWO_HOME/machine.env` and `$OWO_HOME/extensions` survive** - the backups, the settings later steps read, and the human's own skills, hooks and rules. Every path sits outside them; only `$OWO_HOME` itself is wiped around them. `extensions` still goes in the backup. If `$OWO_HOME` is a link, stop and ask the human.

- **The tool's own folder, nothing wider.** Take `~/.config/<tool>` - never `~/.config`, and never just a `skills/` inside it. A folder that also holds the human's other things stays off the list.

- **This clone and your working folder sit outside every path.** Read this skill from a folder you're about to wipe (say `$OWO_HOME/harness`)? Clone fresh with INSTALL.md step 0's `git clone` line and start over from `/tmp/harness-install`. Working folder inside one? `cd ~` first.

- **Ask, back up, then delete.** Nothing is deleted until the human has said yes to the list they saw and the zip is verified. A zip that fails stops the wipe: tell the human, and delete nothing.

## 1. Crawl

No questions here - just look. First resolve `$OWO_HOME` (`source <clone>/tools/lib/owo-home.sh`).

**Open sessions.** List every open agent session on this machine, yours included. For each, write its harness, session ID, working folder, log path (relative to `$HOME`, by that harness's Session logs fact) and whether it's idle or busy, to `$OWO_HOME/backups/open-sessions-$(date +%Y-%m-%d).md`, so each can be resumed after the wipe. Read idle from the harness's own session status where it has one - a session done with its turn can still show background shells left over from days ago, so a process list misleads.

**Paths.** Start the list with `$OWO_HOME`, your own home, every path in the Examples table's Wipe folders row, and the wipe folders an earlier install wrote to `$OWO_HOME/harnesses.md` - for every harness, not just yours. Then look for anything else that's clearly agent context:

- **Rules files and skills folders** in your home's dot-folders. Fill in every rules file name you know - yours, and those in the Examples table and `$OWO_HOME/harnesses.md`:

      find ~/.[!.]* -maxdepth 4 \( -name SKILL.md -o -name '<rules file name>' \) -not -path '*/node_modules/*' 2>/dev/null

- **Folders named after an AI tool:** `ls -d ~/.* ~/.config/*`. Match against the harness names in the Examples table and the app list in INSTALL.md's Machine settings step (`AI_PROCESS_KEYWORDS`).

- **`$OWO_HOME` items:** every top-level item in `$OWO_HOME` (`ls -A "$OWO_HOME"`) but the three that survive. Each is deleted unless the human keeps it. `credentials` is kept unless the human says otherwise - it may point at key files that live nowhere else.

Reduce each hit to its tool's folder, and hold every path to the Rules. Drop paths that don't exist; if none are left, stop. Size each:

    du -sh <path>...

Done when the open-sessions file is written, and every path that exists has its size and its source - the table or the crawl.

## 2. Ask

Show the human the list: every path with its size and source, the `$OWO_HOME` items and which are kept, your own home (it stays), and every other open session, marked idle or busy. Ask once: "Back up and delete everything listed? `$OWO_HOME/backups`, `$OWO_HOME/machine.env` and `$OWO_HOME/extensions` stay. Quit or idle the other sessions first."

The human may keep a path or an `$OWO_HOME` item instead: it comes off the delete. To keep a skill from a folder on the list, copy it into `$OWO_HOME/extensions/skills/`, which survives: `mkdir -p "$OWO_HOME/extensions/skills" && cp -RL "<skill folder>" "$OWO_HOME/extensions/skills/"` (`-L` copies a linked folder's contents, not a link the wipe would break). Show the list again after a change.

Anything but a clear yes ends the skill with nothing touched.

Done on a clear yes to the list as last shown.

## 3. Back up

Nothing may write mid-zip. Check each other open session again by its harness's status: quit or idle goes on. Still busy? Tell the human which, wait, and check again.

These commands run in bash or zsh. Keep the loop variable names - in zsh, a loop over `path` wipes `PATH`. If your shell drops variables between commands, start each block in steps 3 and 4 by sourcing `<clone>/tools/lib/owo-home.sh` and setting `paths` and `backup_zip` to the same values - an empty `paths` deletes nothing yet passes step 4's check, and an unset `OWO_HOME` in step 4 would bypass the keep branch.

Set `paths` to the final list, kept `$OWO_HOME` items included, and zip it from `~`, so entries sit relative to home. `-y` keeps links as links; the exclude uses `$(owo_home_rel_to_home)/backups/*` (equivalent to `${OWO_HOME#"$HOME"/}/backups/*`, with `$HOME` trailing slashes normalized) to keep old backups out:

    source <clone>/tools/lib/owo-home.sh
    paths=(<path>...)
    backup_zip="$OWO_HOME/backups/$(date +%Y-%m-%d).zip"; [ -e "$backup_zip" ] && backup_zip="$OWO_HOME/backups/$(date +%Y-%m-%d-%H%M%S).zip"
    mkdir -p "$OWO_HOME/backups" && cd ~ && zip -r -q -y "$backup_zip" "${paths[@]#"$HOME"/}" -x "$(owo_home_rel_to_home)/backups/*"; echo "zip exit $?"

Verify the zip is whole and holds every path:

    unzip -tq "$backup_zip" && for relative_path in "${paths[@]#"$HOME"/}"; do unzip -l "$backup_zip" "$relative_path" "$relative_path/*" > /dev/null || echo "MISSING $relative_path"; done

Any failure here - zip not exiting 0, `unzip -tq` reporting errors, a `MISSING` line - stops the skill: show the human the output, delete nothing, and keep the zip.

The **restore command** on macOS uses `tar`: macOS `unzip` won't recreate a link with an absolute target, and skill folders are full of those:

    cd ~ && tar -xpf "<backup_zip>"

On Linux it's `cd ~ && unzip "<backup_zip>"`.

Done when zip exits 0, `unzip -tq` says `No errors detected`, and nothing prints `MISSING`.

## 4. Wipe

Hold every path to the Rules once more, then delete every path but your own home, keeping the kept `$OWO_HOME` items:

    source <clone>/tools/lib/owo-home.sh
    [ -n "${OWO_HOME:-}" ] || { echo "wipe-agent-context: OWO_HOME is unset" >&2; exit 1; }
    for wipe_path in "${paths[@]}"; do
      case "$wipe_path" in
        <your own home's paths, as "$HOME/..." joined with |>) ;;
        "$OWO_HOME") find "$wipe_path" -mindepth 1 -maxdepth 1 ! -name backups ! -name machine.env ! -name extensions <! -name kept-item, for each kept item> -exec rm -rf {} + ;;
        *) rm -rf "$wipe_path" ;;
      esac
    done

Done when `ls -d "${paths[@]}"` finds nothing but `$OWO_HOME` and your own home, and `ls "$OWO_HOME"` shows `backups/` and `machine.env`, plus `extensions/` if it was there and the kept items.

## 5. Your own home

You carry on in this session, so your own home stays. Step 3 of INSTALL.md replaces what matters in it: the global rules file, and any skill with a shipped skill's name. Tell the human what else stays there: your harness's other old skills, plugins, settings and session logs.

For a human who wants it bare, offer the full delete as an optional last hand-over **(human)** - on an install, under Left for you in the final summary. Logs written since the zip would die with it, so when the open-sessions file names logs in your own home, the command zips them first, and deletes only if that worked:

> Optional - only if you want my own home bare. Quit me and run this in a plain terminal:
>
>     cd ~ && zip -q "<sessions zip>" "<log path relative to $HOME>"... && rm -rf "<your own home's path>"...
>
> It deletes the new wiring too, so in a fresh session - it'll ask you to log in again - tell it: run steps 3 and 4 and step 6's status line of `$OWO_HOME/harness/INSTALL.md`. Bring the open sessions' logs back with `cd ~ && unzip -n "<sessions zip>"`; their IDs and folders are in `<open-sessions file>`.
>
> To undo all of it: <the restore command>

`<sessions zip>` is `$OWO_HOME/backups/open-sessions-<date>.zip`. With no open-session logs in your own home, the command is the `rm -rf` alone. Spell every path out and quote it.

Done when the human knows what stays in your own home, and has the optional command, the restore line and the zip's path. On an install, go on at INSTALL.md step 1.
