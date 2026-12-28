#!/usr/bin/env python3
"""owo-sync helper extracted from libexec/owo-sync (ADR-0001). """

import os
import shutil
import sys

src_dir, dst_dir = sys.argv[1:3]
excluded = {".git", "target", "node_modules", ".DS_Store"}
real_src = os.path.realpath(src_dir)

def is_strictly_inside(base_real, target_real):
    try:
        common = os.path.commonpath([base_real, target_real])
    except ValueError:
        return False
    return common == base_real and target_real != base_real

try:
    for root, dirnames, filenames in os.walk(src_dir, followlinks=False):
        kept_dirs = []
        for d in dirnames:
            if d in excluded:
                continue
            full_d = os.path.join(root, d)
            if os.path.islink(full_d):
                resolved = os.path.realpath(full_d)
                if not is_strictly_inside(real_src, resolved):
                    sys.stderr.write(
                        f"owo-sync: error: refusing symlink escaping plugin source {src_dir}: {full_d} -> {resolved}\n"
                    )
                    sys.exit(1)
            else:
                kept_dirs.append(d)
        dirnames[:] = kept_dirs

        for f in filenames:
            if f in excluded:
                continue
            full_f = os.path.join(root, f)
            if os.path.islink(full_f):
                resolved = os.path.realpath(full_f)
                if not is_strictly_inside(real_src, resolved):
                    sys.stderr.write(
                        f"owo-sync: error: refusing symlink escaping plugin source {src_dir}: {full_f} -> {resolved}\n"
                    )
                    sys.exit(1)

    shutil.copytree(
        src_dir,
        dst_dir,
        symlinks=True,
        ignore=shutil.ignore_patterns(".git", "target", "node_modules", ".DS_Store"),
    )
except (OSError, shutil.Error) as exc:
    sys.stderr.write(f"owo-sync: error: failed to stage {src_dir} -> {dst_dir}: {exc}\n")
    sys.exit(1)
