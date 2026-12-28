#!/usr/bin/env python3
"""owo-sync helper extracted from libexec/owo-sync (ADR-0001). """

import json
import subprocess
import sys

pack_dir, commit_sha = sys.argv[1:3]

try:
    proc = subprocess.run(
        ["git", "-C", pack_dir, "ls-tree", "-r", "-z", commit_sha],
        check=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
except (OSError, subprocess.CalledProcessError) as exc:
    sys.stderr.write(f"owo-sync: error: failed to inspect tree {commit_sha} in {pack_dir}: {exc}\n")
    sys.exit(2)

forbidden_exts = (".sh", ".js", ".mjs", ".cjs", ".ts", ".py", ".rb", ".pl", ".exe")
manifest_paths = {
    "plugin.json",
    ".claude-plugin/plugin.json",
    ".codex-plugin/plugin.json",
    ".antigravity-plugin/plugin.json",
    ".gemini-plugin/plugin.json",
    "package.json",
}
manifest_forbidden_keys = ("hooks", "mcpServers", "lspServers", "dependencies", "scripts")

unsafe = False
manifests_to_check = []

for record in proc.stdout.split(b"\x00"):
    if not record:
        continue
    if b"\t" not in record:
        sys.stderr.write(f"owo-sync: error: malformed git ls-tree record in {pack_dir}@{commit_sha}\n")
        sys.exit(2)
    meta_bytes, path_bytes = record.split(b"\t", 1)
    try:
        meta_parts = meta_bytes.decode("ascii").split()
        mode, obj_type, obj_sha = meta_parts[0], meta_parts[1], meta_parts[2]
    except (UnicodeDecodeError, IndexError) as exc:
        sys.stderr.write(f"owo-sync: error: malformed git ls-tree metadata in {pack_dir}@{commit_sha}: {exc}\n")
        sys.exit(2)

    raw_path = path_bytes.decode("utf-8", errors="surrogateescape")
    norm = raw_path.lower()
    while norm.startswith("./"):
        norm = norm[2:]
    while norm.startswith("/"):
        norm = norm[1:]
    parts = [p for p in norm.split("/") if p]
    if not parts:
        continue
    base = parts[-1]

    # Reject any executable file mode (e.g. 100755).
    try:
        mode_int = int(mode, 8)
    except ValueError:
        unsafe = True
        continue
    if mode == "100755" or (mode.startswith("100") and (mode_int & 0o111) != 0):
        unsafe = True

    # Reject any executable/script file extensions.
    if any(norm.endswith(ext) for ext in forbidden_exts):
        unsafe = True

    # Reject .opencode/, .pi/, */hooks/* (and hooks/*), hooks.json, .mcp.json, mcp_config.json.
    if ".opencode" in parts:
        unsafe = True
    if ".pi" in parts:
        unsafe = True
    if "hooks" in parts[:-1]:
        unsafe = True
    if base in ("hooks.json", ".mcp.json", "mcp_config.json"):
        unsafe = True

    if norm in manifest_paths:
        manifests_to_check.append((norm, obj_type, mode, obj_sha))

for norm, obj_type, mode, obj_sha in manifests_to_check:
    if obj_type != "blob" or mode == "120000":
        unsafe = True
        continue
    try:
        mproc = subprocess.run(
            ["git", "-C", pack_dir, "cat-file", "blob", obj_sha],
            check=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        mdata = json.loads(mproc.stdout.decode("utf-8"))
    except (OSError, subprocess.CalledProcessError, UnicodeDecodeError, ValueError) as exc:
        sys.stderr.write(f"owo-sync: warn: could not parse manifest {norm} in {pack_dir}@{commit_sha}: {exc}\n")
        unsafe = True
        continue
    if not isinstance(mdata, dict):
        unsafe = True
        continue
    for key in manifest_forbidden_keys:
        if mdata.get(key):
            unsafe = True
    pi_meta = mdata.get("pi")
    if isinstance(pi_meta, dict) and pi_meta.get("extensions"):
        unsafe = True

if unsafe:
    sys.exit(1)
sys.exit(0)
