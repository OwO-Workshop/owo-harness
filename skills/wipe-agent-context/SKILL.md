---
name: wipe-agent-context
description: "Wipe agent context: zip old agent folders to $OWO_HOME/backups, delete on human yes (keeps global/). INSTALL.md step 0."
disable-model-invocation: true
---

# Wipe agent context

Backs up all old agent context to one zip, then wipes it so INSTALL.md starts clean. Run from INSTALL.md? Step 2's list goes on step 0's install card, and its reply is step 2's answer.

**INSTALL.md** sits at `<clone>/INSTALL.md`; its **Examples** table (**Wipe folders**, rules-file, skills-folder rows) holds leads to verify. **Your own home** is your active harness's wipe folders (from Know your harness); it stays while this session runs (step 5).

## Rules

Drop any path breaking a rule and tell the human why.

- **Absolute, under `$HOME`, never `$HOME` itself.** Expand `~` to `$HOME`, strip trailing `/`, and drop paths with `.` or `..` segments so restore stays exact.
- **`$OWO_HOME` keep-list (`backups`, `machine.env`, `extensions`, `global`, and `buddy` if present) survives** - backups, settings, personal skills/hooks/rules, and OwO v2 runtime (`owod.sock`, `owo.db`, `releases/current/bin/owo`). Every path sits outside them; wipe `$OWO_HOME` around them. `extensions` still goes in the backup (`backups/*`, `global/*`, and `buddy/*` stay out of the zip). If `$OWO_HOME` is a link, stop and ask.
- **Tool folder only.** Take `~/.config/<tool>`, never `~/.config` or a nested `skills/`; skip folders holding non-agent data.
- **Clone and cwd outside every path.** Running from a wiped folder (e.g. `$OWO_HOME/harness`)? Re-clone to `/tmp/harness-install` (INSTALL.md step 0) and restart. Cwd inside one? `cd ~` first.
- **Ask, back up, then delete.** Delete nothing until the human says yes to the final list and the zip verifies; any zip error stops the wipe.

## 1. Crawl

No questions - just look. First resolve `$OWO_HOME` (`source <clone>/tools/lib/owo-home.sh`).

**Live daemons.** Run `owo daemon status` (via `owo_bin` from `owo-home.sh`; if absent or failing, check `$OWO_HOME/global/run/owod.sock` and `pgrep -l -x owod`) to surface live OwO daemons explicitly before wiping `$OWO_HOME`.

**Open sessions.** Write every open agent session (yours included) to `$OWO_HOME/backups/open-sessions-$(date +%Y-%m-%d).md` as a conversation-free handoff Markdown table (`Idle/Busy` from the harness's own status where available - background shells mislead; `Log path` relative to `$HOME` via Session logs):

    | Harness | Session ID | Workdir | Branch & HEAD SHA (clean/dirty) | Active ticket | Idle/Busy | Log path | Decision record (with assumptions flagged) | Repeatable verification check | Next missing observation |

Put active branch/worktree in `Branch & HEAD SHA`, ticket/claim ref (if any) in `Active ticket`, last completed step in `Decision record`, one self-contained check in `Repeatable verification check`, and concrete next action in `Next missing observation` so a fresh session resumes without chat logs.

**Paths.** Seed with `$OWO_HOME`, your own home, the Examples table's Wipe folders row, and wipe folders in `$OWO_HOME/harnesses.md` (all harnesses). Then crawl:

- **Rules/skills in dot-folders** (fill every known rules file name):

      find ~/.[!.]* -maxdepth 4 \( -name SKILL.md -o -name '<rules file name>' \) -not -path '*/node_modules/*' 2>/dev/null

- **AI-tool folders:** `ls -d ~/.* ~/.config/*`, matching Examples harness names and `AI_PROCESS_KEYWORDS`.
- **`$OWO_HOME` items:** every top-level item in `$OWO_HOME` (`ls -A "$OWO_HOME"`) except the default keep-list (`backups`, `machine.env`, `extensions`, `global`, and `buddy` if present). Each is deleted unless kept; keep `credentials` unless told otherwise (may reference unique keys).

Reduce hits to each tool's folder, apply Rules, drop missing paths (stop if none remain), and size them: `du -sh <path>...`

Done when live daemons are checked, the open-sessions table is written, and every existing path has size and source (table or crawl).

## 2. Ask

Show the human every path (size and source), `$OWO_HOME` items and which are kept, any live OwO daemons from step 1, your own home (stays), and every other open session (`idle` or `busy`). Ask once: "Back up and delete everything listed? `$OWO_HOME/backups`, `$OWO_HOME/machine.env`, `$OWO_HOME/extensions`, `$OWO_HOME/global` (and `$OWO_HOME/buddy` if present) stay. Quit or idle the other sessions first."

To keep a listed path or `$OWO_HOME` item, remove it from the delete. To keep a skill from a wiped folder, copy it into surviving `$OWO_HOME/extensions/skills/`: `mkdir -p "$OWO_HOME/extensions/skills" && cp -RL "<skill folder>" "$OWO_HOME/extensions/skills/"` (`-L` dereferences links). Re-show the list after any change. Anything but a clear yes ends untouched.

Done on a clear yes to the list as last shown.

## 3. Back up

Nothing may write mid-zip: re-check each other open session's status (quit or idle goes on; wait if busy).

- Commands work in bash and zsh; keep loop variable names (in zsh, looping over `path` wipes `PATH`).
- If your shell drops vars between commands, re-source `<clone>/tools/lib/owo-home.sh` and re-set `paths`/`backup_zip` in steps 3–4 (empty `paths` hides misses; unset `OWO_HOME` bypasses the keep branch, so step 4 guards it).

Set `paths` to the final list (kept `$OWO_HOME` items included) and zip from `~` (`-y` preserves links; `-x` skips `backups/*`, `global/*`, and `buddy/*`):

    source <clone>/tools/lib/owo-home.sh
    paths=(<path>...)
    backup_zip="$OWO_HOME/backups/$(date +%Y-%m-%d).zip"; [ -e "$backup_zip" ] && backup_zip="$OWO_HOME/backups/$(date +%Y-%m-%d-%H%M%S).zip"
    mkdir -p "$OWO_HOME/backups" && cd ~ && zip -r -q -y "$backup_zip" "${paths[@]#"$HOME"/}" -x "$(owo_home_rel_to_home)/backups/*" "$(owo_home_rel_to_home)/global/*" "$(owo_home_rel_to_home)/buddy/*"; echo "zip exit $?"

Verify the zip is whole and holds every path:

    unzip -tq "$backup_zip" && for relative_path in "${paths[@]#"$HOME"/}"; do unzip -l "$backup_zip" "$relative_path" "$relative_path/*" > /dev/null || echo "MISSING $relative_path"; done

Any failure (nonzero zip, `unzip -tq` errors, any `MISSING` line) stops the skill: show output, delete nothing, keep the zip.

**Restore command:** macOS uses `cd ~ && tar -xpf "<backup_zip>"` (macOS `unzip` drops absolute-target symlinks); Linux uses `cd ~ && unzip "<backup_zip>"`.

Done when zip exits 0, `unzip -tq` says `No errors detected`, and nothing prints `MISSING`.

## 4. Wipe

Re-check every path against Rules, run the daemon pre-flight (`owo daemon status`, or socket/process check) so live daemons stay visible, then delete every path except your own home and kept `$OWO_HOME` items:

    source <clone>/tools/lib/owo-home.sh
    [ -n "${OWO_HOME:-}" ] || { echo "wipe-agent-context: OWO_HOME is unset" >&2; exit 1; }
    owo_cli="$(owo_bin 2>/dev/null || true)"; { [ -n "$owo_cli" ] && "$owo_cli" daemon status; } || { ls -la "$OWO_HOME/global/run/owod.sock" 2>/dev/null || true; pgrep -l -x owod || true; }
    for wipe_path in "${paths[@]}"; do
      case "$wipe_path" in
        <your own home's paths, as "$HOME/..." joined with |>) ;;
        "$OWO_HOME") find "$wipe_path" -mindepth 1 -maxdepth 1 ! -name backups ! -name machine.env ! -name extensions ! -name global ! -name buddy <! -name kept-item, for each kept item> -exec rm -rf {} + ;;
        *) rm -rf "$wipe_path" ;;
      esac
    done

Done when `ls -d "${paths[@]}"` finds only `$OWO_HOME` and your own home, and `ls "$OWO_HOME"` shows `backups/`, `machine.env`, and (if present) `extensions/`, `global/`, `buddy/`, and kept items.

## 5. Your own home

Your own home stays while this session runs. INSTALL.md step 3 replaces global rules and shipped skills; tell the human what else stays (other old skills, plugins, settings, session logs).

For a bare home, offer this optional hand-over **(human)** (on install, under Left for you). If the open-sessions file lists logs in your own home, zip them first and delete only on success:

> Optional - only if you want my own home bare. Quit me and run this in a plain terminal:
>
>     cd ~ && zip -q "<sessions zip>" "<log path relative to $HOME>"... && rm -rf "<your own home's path>"...
>
> It deletes the new wiring too, so in a fresh session - it'll ask you to log in again - tell it: run steps 3 and 4 and step 6's status line of `$OWO_HOME/harness/INSTALL.md`, then run `owo harness doctor` and step 3's fresh-session check / behavioral canary. Bring the open sessions' logs back with `cd ~ && unzip -n "<sessions zip>"`; their IDs, folders, and handoff state are in `<open-sessions file>`.
>
> To undo all of it: <the restore command>

`<sessions zip>` is `$OWO_HOME/backups/open-sessions-<date>.zip`. With no open-session logs in your own home, run `rm -rf` alone. Quote every expanded path.

Done when the human knows what stays and has the optional command, restore line, and zip path. On an install, continue at INSTALL.md step 1.
