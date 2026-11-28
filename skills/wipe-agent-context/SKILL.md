---
name: wipe-agent-context
description: "Wipe agent context: find every agent's old context on this machine, zip it to ~/context/backups, and delete it once the human says yes. INSTALL.md step 0 runs it."
disable-model-invocation: true
---

# Wipe agent context

Backs up all old agent context on this machine to one zip, then wipes it, so INSTALL.md can lay the harness down on a bare machine.

**INSTALL.md** sits two folders up from this skill: `<clone>/INSTALL.md`. Its Know your harness step lists the facts a harness has, and its **Examples** table holds what earlier installs found - the **Wipe folders** row, plus the rules-file and skills-folder rows. Treat every cell as a lead to verify, not the answer.

**Your own home** is the set of wipe folders for the harness you're running in. Work them out by the Know your harness step. You're running out of it, so the human deletes it after you've quit (step 4).

## Rules

Every path on the list holds to these. A path that breaks one comes off the list, and you tell the human why.

- **Absolute, under `$HOME`, never `$HOME` itself.** Spell `~` out to the real home folder, strip a trailing `/`, and drop any path with a `.` or `..` part. That's what lets the restore command put everything back where it was.

- **`~/context/backups`, `~/context/machine.env` and `~/context/extensions` survive** - the backups, the install wizard's answers that the rest of INSTALL.md reads, and the human's own skills, hooks and rules. Every path sits outside them. The one exception is `~/context` itself, which is wiped around them. `extensions` still goes in the backup.

- **The smallest folder that's only agent context.** Take `~/.config/<tool>`, never `~/.config`. A folder that also holds the human's other things stays off the list.

- **This clone and your working folder sit outside every path.** Read this skill from a folder you're about to wipe (say `~/context/harness`)? Clone fresh to `/tmp/harness-install` with the `git clone` line from INSTALL.md step 0, and start over from that copy. Working folder inside one? `cd ~` first.

- **Back up first, ask second, delete third.** The wipe waits for a verified zip and the human's yes.

## 1. Crawl

Ask the human to quit every other agent app and session first, so nothing writes to these folders mid-zip.

Start the list with `~/context`, your own home, every path in the Examples table's Wipe folders row, and the wipe folders an earlier install wrote to `~/context/harnesses.md` - for every harness, not just yours. Then look for anything else that's clearly agent context:

- **Rules files and skills folders** in your home's dot-folders. Fill in every rules file name you know - yours, and the ones in the Examples table and `~/context/harnesses.md`:

      find ~/.[!.]* -maxdepth 4 \( -name SKILL.md -o -name '<rules file name>' \) -not -path '*/node_modules/*' 2>/dev/null

- **Folders named after an AI tool:** `ls -d ~/.* ~/.config/*`. Match against the harness names in the Examples table and the app list in INSTALL.md's Machine settings step (`AI_PROCESS_KEYWORDS`).

- **An old `~/context` layout:** a `~/context/.git`, or a `~/context` with no `harness/`, is an old clone of this repo. It's already on the list - say so, and note whether it holds `credentials/` or `repos/` (step 3 offers them back).

Reduce each hit to its smallest agent-only folder, and hold every path to the Rules. Then show the human the list with sizes, marking which came from the table and which from the crawl:

    du -sh <path>...

A path that doesn't exist leaves the list. If nothing's left, there's nothing to wipe - stop here.

Done when the human has seen every path that exists, with its size and where it came from, and you've dropped any they want kept.

## 2. Back up

These commands run in bash or zsh. Name loop variables like the ones below (`relative_path`, `wipe_path`), never `path` - in zsh `path` is tied to `PATH`, and the loop would wipe it.

Set `paths` to the final list (absolute, no trailing `/`) and zip it from `~`, so every entry is stored relative to home. `-y` keeps links as links, and the exclude keeps old backups out of the new one:

    paths=(<path>...)
    backup_zip=~/context/backups/$(date +%Y-%m-%d).zip; [ -e "$backup_zip" ] && backup_zip=~/context/backups/$(date +%Y-%m-%d-%H%M%S).zip
    mkdir -p ~/context/backups && cd ~ && zip -r -q -y "$backup_zip" "${paths[@]#"$HOME"/}" -x 'context/backups/*'; echo "zip exit $?"

Verify the zip is whole and holds every path:

    unzip -tq "$backup_zip" && for relative_path in "${paths[@]#"$HOME"/}"; do unzip -l "$backup_zip" "$relative_path" "$relative_path/*" > /dev/null || echo "MISSING $relative_path"; done

If zip didn't exit 0, show the human its warnings (usually a file it couldn't read). Fix it, or get their okay, before going on.

The **restore command** on macOS uses `tar`, which reads zips. macOS `unzip` won't recreate a link with an absolute target, and skill folders are full of those:

    cd ~ && tar -xpf <backup_zip>

On Linux it's `cd ~ && unzip <backup_zip>`.

Done when zip exits 0, `unzip -tq` says `No errors detected`, nothing prints `MISSING`, and you've shown the human the zip's path and the restore command.

## 3. Wipe (human)

Ask the human, in plain words: "Delete everything listed above? `~/context/backups`, `~/context/machine.env` and `~/context/extensions` stay, and your own home waits until you quit me."

Go on only on a clear yes. Anything else stops here, and the backup stays.

On a yes, hold every path to the Rules once more, then delete every path but your own home. `~/context` goes around its backups, `machine.env` and `extensions`:

    for wipe_path in "${paths[@]}"; do
      case "$wipe_path" in
        <your own home's paths, as "$HOME/..." joined with |>) ;;
        "$HOME/context") find "$wipe_path" -mindepth 1 -maxdepth 1 ! -name backups ! -name machine.env ! -name extensions -exec rm -rf {} + ;;
        *) rm -rf "$wipe_path" ;;
      esac
    done

If the old `~/context` held this machine's data, offer it back - the human picks which **(human)**:

    cd ~ && tar -xpf <backup_zip> context/credentials context/repos

On Linux: `cd ~ && unzip <backup_zip> 'context/credentials/*' 'context/repos/*'`.

Done when `ls -d "${paths[@]}"` finds nothing but `~/context` and your own home, and `ls ~/context` shows `backups/` and `machine.env`, plus `extensions/` if it was there and anything restored.

## 4. Your own home (human)

Hand the human one exact command, with your own home's paths spelled out, in these words:

> Everything else is gone. My own home is backed up but still here, because I'm running out of it. Quit me, run this in a plain terminal, then start a fresh session - it'll ask you to log in again - and pick INSTALL.md back up at step 1:
>
>     rm -rf <your own home's paths>
>
> To undo all of it: <the restore command>

Done when the human has the command, the restore line and the zip's path. Your part ends here.
