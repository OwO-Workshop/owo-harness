#!/usr/bin/env python3
"""owo-sync helper extracted from libexec/owo-sync (ADR-0001). """

import os
import shutil
import subprocess
import sys

args = sys.argv[1:]
allow_dirty = False
if args and args[0] == "--allow-dirty":
    allow_dirty = True
    args = args[1:]
if len(args) != 2:
    sys.stderr.write("owo-sync: error: stage_agy_plugin_copy.py [--allow-dirty] <src> <dst>\n")
    sys.exit(2)
src_dir, dst_dir = args
excluded = {".git", "target", "node_modules", ".DS_Store", "__pycache__"}
real_src = os.path.realpath(src_dir)


def is_strictly_inside(base_real, target_real):
    try:
        common = os.path.commonpath([base_real, target_real])
    except ValueError:
        return False
    return common == base_real and target_real != base_real


def skip_name(name):
    return name in excluded or name.endswith(".pyc")


def refuse_escape(full_path):
    if not os.path.islink(full_path):
        return
    resolved = os.path.realpath(full_path)
    if not is_strictly_inside(real_src, resolved):
        sys.stderr.write(
            f"owo-sync: error: refusing symlink escaping plugin source {src_dir}: {full_path} -> {resolved}\n"
        )
        sys.exit(1)


def git_tracked_files(root):
    git_marker = os.path.join(root, ".git")
    if not os.path.exists(git_marker):
        return None
    try:
        proc = subprocess.run(
            ["git", "-C", root, "ls-files", "-z"],
            check=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
    except (OSError, subprocess.CalledProcessError) as exc:
        sys.stderr.write(f"owo-sync: error: failed to list tracked files in {root}: {exc}\n")
        sys.exit(1)
    files = []
    for raw in proc.stdout.split(b"\x00"):
        if not raw:
            continue
        files.append(raw.decode("utf-8", errors="surrogateescape"))
    return files


def copy_tracked(root, dest, tracked):
    os.makedirs(dest, exist_ok=True)
    for rel in tracked:
        parts = [part for part in rel.split("/") if part]
        if any(skip_name(part) for part in parts):
            continue
        src_path = os.path.join(root, rel)
        dst_path = os.path.join(dest, rel)
        refuse_escape(src_path)
        parent = os.path.dirname(dst_path)
        if parent:
            os.makedirs(parent, exist_ok=True)
        if os.path.islink(src_path) or os.path.isfile(src_path):
            shutil.copy2(src_path, dst_path, follow_symlinks=False)


try:
    for root, dirnames, filenames in os.walk(src_dir, followlinks=False):
        kept_dirs = []
        for dirname in dirnames:
            if skip_name(dirname):
                continue
            full_d = os.path.join(root, dirname)
            refuse_escape(full_d)
            if not os.path.islink(full_d):
                kept_dirs.append(dirname)
        dirnames[:] = kept_dirs
        for filename in filenames:
            if skip_name(filename):
                continue
            refuse_escape(os.path.join(root, filename))

    tracked = None if allow_dirty else git_tracked_files(src_dir)
    if tracked is not None:
        copy_tracked(src_dir, dst_dir, tracked)
    else:
        shutil.copytree(
            src_dir,
            dst_dir,
            symlinks=True,
            ignore=shutil.ignore_patterns(
                ".git", "target", "node_modules", ".DS_Store", "__pycache__", "*.pyc"
            ),
        )
except (OSError, shutil.Error) as exc:
    sys.stderr.write(f"owo-sync: error: failed to stage {src_dir} -> {dst_dir}: {exc}\n")
    sys.exit(1)
