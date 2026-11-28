---
name: wipe-agent-context
description: "Wipe agent context: find every agent's old context on this machine, zip it to ~/context/backups, and delete it once the human says yes. Run by INSTALL.md step 0, or when the human asks to wipe agent context."
disable-model-invocation: true
---

# Wipe agent context

Backs up every bit of old agent context on this machine to one zip, then wipes it, so INSTALL.md can lay the harness down on a bare machine. Nothing is deleted until the zip checks out and the human says yes.

**INSTALL.md** is the one beside this skill's clone, two folders up: `<clone>/INSTALL.md`. Its harness table holds the paths - the **Wipe paths** row, plus the rules-file and skills-folder rows. This skill names no harness; read them from there.

**Your own home** is the Wipe paths cell for the harness you're running in. You live there, so deleting it mid-session can break the session. You back it up with everything else, but the human deletes it, after you've quit (step 4).

## Rules

Hold every path to these before it goes on the list, and again before the wipe. A path that breaks one comes off the list, and you tell the human why.

- **Absolute, under `$HOME`, never `$HOME` itself.** Spell `~` out to the real home folder, strip a trailing `/`, and drop any path with a `.` or `..` part. That's what lets the restore command put everything back where it was.
- **`~/context/backups` survives.** No path sits inside it. The only path that may hold it is `~/context` itself, and that's wiped around it.
- **The smallest folder that's only agent context.** Take `~/.config/<tool>`, never `~/.config`. A folder that also holds the human's other things is never on the list.
- **This clone and your working folder sit outside every path.** If this skill was read from a folder you're about to wipe (say `~/context/harness`), clone fresh to `/tmp/harness-install` with the `git clone` line from INSTALL.md step 0 and start over from that copy. If your working folder is inside one, `cd ~` first.
- **Back up first, ask second, delete third.** The wipe waits for a verified zip and the human's yes.

## 1. Crawl

Ask the human to quit every other agent app and session first, so nothing writes to these folders mid-zip.

Start the list with `~/context` and every path in INSTALL.md's Wipe paths row, for every harness - not just yours. Then look for anything else that's clearly agent context:

- **Rules files and skills folders** in your home's dot-folders. Fill in every file name from the table's rules-file rows:

      find ~/.[!.]* -maxdepth 4 \( -name SKILL.md -o -name '<rules file name>' \) -not -path '*/node_modules/*' 2>/dev/null

- **Folders named after an AI tool:** `ls -d ~/.* ~/.config/*`, against the harness names in the table and the app list in INSTALL.md step 3 (`AI_PROCESS_KEYWORDS`).
- **An old `~/context` layout:** a `~/context/.git`, or a `~/context` with no `harness/`, is an old clone of this repo. It's already on the list - say so, and note whether it holds `credentials/` or `repos/` (step 3 offers them back).

Reduce each hit to its smallest agent-only folder, and hold every path to the Rules. Then show the human the list with sizes, marking which came from the table and which from the crawl:

    du -sh <path>...

Done when the human has seen every path that exists, with its size and where it came from, and you've dropped any they want kept. A path that doesn't exist just leaves the list. If nothing's left, there's nothing to wipe - stop here.

## 2. Back up

These commands run in bash or zsh. Name no variable `path` - in zsh it's tied to `PATH`, and the loop would wipe it.

Set `paths` to the final list (absolute, no trailing `/`) and zip it from `~`, so every entry is stored relative to home. `-y` keeps links as links, and the exclude keeps old backups out of the new one:

    paths=(<path>...)
    backup_zip=~/context/backups/$(date +%Y-%m-%d).zip; [ -e "$backup_zip" ] && backup_zip=~/context/backups/$(date +%Y-%m-%d-%H%M%S).zip
    mkdir -p ~/context/backups && cd ~ && zip -r -q -y "$backup_zip" "${paths[@]#"$HOME"/}" -x 'context/backups/*'; echo "zip exit $?"

Verify it - the zip is whole, and every path is in it:

    unzip -tq "$backup_zip" && for relative_path in "${paths[@]#"$HOME"/}"; do unzip -l "$backup_zip" "$relative_path" "$relative_path/*" > /dev/null || echo "MISSING $relative_path"; done

Done when zip exits 0, `unzip -tq` says `No errors detected`, nothing prints `MISSING`, and you've shown the human the zip's path and the **restore command**:

    cd ~ && tar -xpf <backup_zip>

That's macOS, whose `tar` reads zips. Its `unzip` won't recreate a link with an absolute target, and skill folders are full of those. On Linux it's `cd ~ && unzip <backup_zip>`.

If zip didn't exit 0, show the human its warnings (usually a file it couldn't read) and fix it or get their okay before going on.

## 3. Wipe (human)

Ask the human, in plain words: "Delete everything listed above? `~/context/backups` stays, and your own home waits until you quit me." Anything but a clear yes stops here - the backup stays.

On a yes, hold every path to the Rules once more, then delete every path but your own home. `~/context` goes around its backups:

    for wipe_path in "${paths[@]}"; do
      case "$wipe_path" in
        <your own home's paths, as "$HOME/..." joined with |>) ;;
        "$HOME/context") find "$wipe_path" -mindepth 1 -maxdepth 1 ! -name backups -exec rm -rf {} + ;;
        *) rm -rf "$wipe_path" ;;
      esac
    done

If the old `~/context` held this machine's data, offer it back - the human picks which **(human)**:

    cd ~ && tar -xpf <backup_zip> context/credentials context/repos

On Linux: `cd ~ && unzip <backup_zip> 'context/credentials/*' 'context/repos/*'`.

Done when `ls -d "${paths[@]}"` finds nothing but `~/context` and your own home, and `ls ~/context` shows `backups/` (plus anything restored).

## 4. Your own home (human)

Hand the human one exact command, with your own home's paths spelled out, and say it plainly:

> Everything else is gone. My own home is backed up but still here, because I'm running out of it. Quit me, run this in a plain terminal, then start a fresh session - it'll ask you to log in again - and pick INSTALL.md back up at step 1:
>
>     rm -rf <your own home's paths>
>
> To undo all of it: <the restore command>

Done when the human has the command, the restore line and the zip's path. Your part ends here.
