#!/bin/bash
# Backs up every agent context on this machine to ~/context/backups/<date>.zip, then deletes it,
# so INSTALL.md can lay the harness down on a clean slate. Nothing is deleted until you say y.
set -euo pipefail

backup_directory="$HOME/context/backups"

# Every place an agent keeps context - rules, skills, plugins, history and settings
context_paths=(
  "$HOME/.claude"
  "$HOME/.claude.json"
  "$HOME/.codex"
  "$HOME/.gemini"
  "$HOME/.agents"
  "$HOME/context"
)

# This clone has to survive the wipe, so it can't live inside anything we delete
clone_directory="$(cd "$(dirname "$0")" && pwd)"
for path in "${context_paths[@]}"; do
  case "$clone_directory/" in
    "$path/"*) echo "Run this from a clone outside $path - it's about to be deleted." >&2; exit 1 ;;
  esac
done

existing_paths=()
for path in "${context_paths[@]}"; do
  if [ -e "$path" ]; then existing_paths+=("$path"); fi
done
if [ ${#existing_paths[@]} -eq 0 ]; then
  echo "No agent context found - already a clean slate."
  exit 0
fi

backup_zip="$backup_directory/$(date +%m.%d.%y).zip"
if [ -e "$backup_zip" ]; then backup_zip="$backup_directory/$(date +%m.%d.%y-%H%M%S).zip"; fi

echo "Found:"
du -sh "${existing_paths[@]}"
mkdir -p "$backup_directory"
# Paths go in relative to ~, so `cd ~ && unzip <zip>` puts everything back where it was
(cd "$HOME" && zip -r -q -y "$backup_zip" "${existing_paths[@]#"$HOME"/}" -x 'context/backups/*')
unzip -tq "$backup_zip"
echo "Backed up to $backup_zip"

read -r -p "Delete everything listed above? ~/context/backups stays. [y/N] " answer
if [ "$answer" != "y" ]; then
  echo "Kept everything. The backup stays."
  exit 0
fi

for path in "${existing_paths[@]}"; do
  if [ "$path" = "$HOME/context" ]; then
    find "$path" -mindepth 1 -maxdepth 1 ! -name backups -exec rm -rf {} +
  else
    rm -rf "$path"
  fi
done
echo "Clean slate. Restore any time with: cd ~ && unzip $backup_zip"
