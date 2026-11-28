#!/bin/bash
# Backs up the paths you pass to ~/context/backups/<date>.zip, then deletes them, so INSTALL.md can lay the harness
# down on a clean slate. INSTALL.md lists the paths for each harness. Nothing is deleted until you say y.
# Usage: clean-slate.sh <path>... - absolute paths under your home folder
set -euo pipefail

context_directory="$HOME/context"
backup_directory="$context_directory/backups"

refuse() {
  echo "$1 - nothing was touched." >&2
  exit 1
}

if [ $# -eq 0 ]; then
  refuse "Usage: $0 <path>... - the paths to back up and wipe, from INSTALL.md"
fi

# Every path is absolute and under ~, so `cd ~ && unzip <zip>` puts it back where it was
# Only ~/context may hold the backups - it keeps them, and anything else that holds them would take them down with it
context_paths=()
for argument in "$@"; do
  path="${argument%/}"
  case "$path" in
    */./* | */. | */../* | */..) refuse "$argument has a . or .. in it" ;;
    "$HOME"/*) ;;
    *) refuse "$argument isn't an absolute path under $HOME" ;;
  esac
  case "$path/" in
    "$backup_directory/"*) refuse "$argument is inside $backup_directory" ;;
  esac
  case "$backup_directory/" in
    "$path/"*) [ "$path" = "$context_directory" ] || refuse "$argument holds $backup_directory" ;;
  esac
  context_paths+=("$path")
done

# This clone has to survive the wipe, so it can't live inside anything we delete
clone_directory="$(cd "$(dirname "$0")" && pwd)"
for path in "${context_paths[@]}"; do
  case "$clone_directory/" in
    "$path/"*) refuse "Run this from a clone outside $path - it's about to be deleted" ;;
  esac
done

existing_paths=()
for path in "${context_paths[@]}"; do
  if [ -e "$path" ]; then existing_paths+=("$path"); fi
done
if [ ${#existing_paths[@]} -eq 0 ]; then
  echo "None of those paths exist - already a clean slate."
  exit 0
fi

backup_zip="$backup_directory/$(date +%m.%d.%y).zip"
if [ -e "$backup_zip" ]; then backup_zip="$backup_directory/$(date +%m.%d.%y-%H%M%S).zip"; fi

echo "Found:"
du -sh "${existing_paths[@]}"
mkdir -p "$backup_directory"
(cd "$HOME" && zip -r -q -y "$backup_zip" "${existing_paths[@]#"$HOME"/}" -x 'context/backups/*')
unzip -tq "$backup_zip"
echo "Backed up to $backup_zip"

read -r -p "Delete everything listed above? ~/context/backups stays. [y/N] " answer
if [ "$answer" != "y" ]; then
  echo "Kept everything. The backup stays."
  exit 0
fi

for path in "${existing_paths[@]}"; do
  if [ "$path" = "$context_directory" ]; then
    find "$path" -mindepth 1 -maxdepth 1 ! -name backups -exec rm -rf {} +
  else
    rm -rf "$path"
  fi
done
echo "Clean slate. Restore any time with: cd ~ && unzip $backup_zip"
