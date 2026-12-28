#!/usr/bin/env python3
"""owo-sync helper extracted from libexec/owo-sync (ADR-0001). """

import os
import sys

root = sys.argv[1]
try:
    dirs = [
        d for d in os.listdir(root)
        if d.startswith("migrate-") and os.path.isdir(os.path.join(root, d)) and not os.path.islink(os.path.join(root, d))
    ]
except OSError as exc:
    sys.stderr.write(f"owo-sync: error: failed to list backups directory {root}: {exc}\n")
    sys.exit(1)
dirs.sort()
if dirs:
    sys.stdout.write(os.path.join(root, dirs[-1]))
