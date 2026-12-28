#!/usr/bin/env python3
"""owo-sync helper extracted from libexec/owo-sync (ADR-0001). """

import sys

try:
    with open(sys.argv[1], "r", encoding="utf-8") as f1:
        t1 = f1.read().strip()
    with open(sys.argv[2], "r", encoding="utf-8") as f2:
        t2 = f2.read().strip()
except OSError as exc:
    sys.stderr.write(f"owo-sync: error: failed comparing rules files: {exc}\n")
    sys.exit(2)

sys.exit(1 if t1 == t2 else 0)
