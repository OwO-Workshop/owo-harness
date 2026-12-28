#!/usr/bin/env python3
"""owo-sync helper extracted from libexec/owo-sync (ADR-0001). """

import json
import os
import stat
import sys
import tempfile

home_dir = sys.argv[1]
op = sys.argv[2]
args = sys.argv[3:]
REMOTE_PREFIXES = ("npm:", "git:", "http://", "https://", "ssh://")
NOFOLLOW = getattr(os, "O_NOFOLLOW", 0)

def fail(msg, code=1, to_stdout=False):
    stream = sys.stdout if to_stdout else sys.stderr
    prefix = "" if to_stdout else "owo-sync: error: "
    stream.write(f"{prefix}{msg}\n")
    sys.exit(code)

def load_json_obj(path, required=False, to_stdout=False):
    if not os.path.exists(path) and not os.path.islink(path):
        if required:
            fail(f"missing file: {path}", 1, to_stdout=to_stdout)
        return None
    fd = -1
    try:
        fd = os.open(path, os.O_RDONLY | NOFOLLOW)
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            os.close(fd)
            fd = -1
            fail(f"{path} must be a regular file", 1, to_stdout=to_stdout)
        fh = os.fdopen(fd, "r", encoding="utf-8")
        fd = -1
        with fh:
            data = json.load(fh)
    except (OSError, ValueError) as exc:
        if fd >= 0:
            os.close(fd)
        fail(f"invalid JSON in {path}: {exc}", 1, to_stdout=to_stdout)
    if not isinstance(data, dict):
        fail(f"{path} must contain a JSON object", 1, to_stdout=to_stdout)
    return data

def write_json_atomic_0600(dest_path, data):
    dest_dir = os.path.dirname(dest_path)
    fd, tmp_path = tempfile.mkstemp(prefix=".owo-sync.", dir=dest_dir)
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            json.dump(data, fh, indent=2)
            fh.write("\n")
        os.replace(tmp_path, dest_path)
    except OSError as exc:
        if os.path.exists(tmp_path):
            try:
                os.unlink(tmp_path)
            except OSError as rm_exc:
                sys.stderr.write(f"owo-sync: warn: failed removing temp {tmp_path}: {rm_exc}\n")
        fail(f"failed writing {dest_path}: {exc}", 2)

def resolve_local(raw, base_dir):
    if not isinstance(raw, str):
        return None
    stripped = raw.strip()
    if not stripped or stripped.startswith(REMOTE_PREFIXES):
        return None
    expanded = os.path.expanduser(stripped)
    if not os.path.isabs(expanded):
        expanded = os.path.join(base_dir, expanded)
    return (os.path.normpath(expanded), os.path.realpath(expanded))

def entry_source(entry):
    if isinstance(entry, str):
        return entry
    if isinstance(entry, dict):
        src = entry.get("source")
        return src if isinstance(src, str) else None
    return None

def normalize_ext_path(pattern):
    s = pattern.strip()
    if s.startswith("+"):
        s = s[1:].strip()
    while s.startswith("./"):
        s = s[2:]
    return s.rstrip("/")

def entry_enables_guard(entry):
    if isinstance(entry, str):
        return True
    if not isinstance(entry, dict):
        return False
    if "extensions" not in entry:
        return True
    exts = entry.get("extensions")
    if not isinstance(exts, list) or len(exts) == 0:
        return False
    covers_guard = False
    for raw in exts:
        if not isinstance(raw, str) or not raw.strip():
            return False
        s = raw.strip()
        if s.startswith(("!", "-")):
            return False
        if normalize_ext_path(s) in (".pi/extensions", ".pi/extensions/owo-guard.ts"):
            covers_guard = True
    return covers_guard

def pkg_json_is_owo_harness(pkg_root):
    pkg_json = os.path.join(pkg_root, "package.json")
    if not os.path.isfile(pkg_json) or os.path.islink(pkg_json):
        return False
    try:
        with open(pkg_json, "r", encoding="utf-8") as fh:
            pdata = json.load(fh)
        return isinstance(pdata, dict) and pdata.get("name") == "@owo-workshop/owo-harness"
    except (OSError, ValueError) as exc:
        sys.stderr.write(f"owo-sync: warn: could not read {pkg_json}: {exc}\n")
        return False

def is_owo_harness_pkg(entry, base_dir, extra_roots=()):
    resolved = resolve_local(entry_source(entry), base_dir)
    if not resolved:
        return False
    norm_p, real_p = resolved
    target_set = set()
    for base in extra_roots:
        if base:
            target_set.add(os.path.normpath(base))
            target_set.add(os.path.realpath(base))
    if norm_p in target_set or real_p in target_set:
        return True
    if os.path.exists(os.path.join(real_p, ".pi", "extensions", "owo-guard.ts")):
        return True
    return pkg_json_is_owo_harness(real_p)

def verify_active_guard_dir(pkg_dir):
    real_root = os.path.realpath(pkg_dir)
    pi_dir = os.path.join(real_root, ".pi")
    ext_dir = os.path.join(pi_dir, "extensions")
    guard_path = os.path.join(ext_dir, "owo-guard.ts")
    if os.path.islink(pi_dir) or os.path.islink(ext_dir) or os.path.islink(guard_path):
        return None
    try:
        fd = os.open(guard_path, os.O_RDONLY | NOFOLLOW)
        try:
            st = os.fstat(fd)
        finally:
            os.close(fd)
    except OSError:
        return None
    if not stat.S_ISREG(st.st_mode) or st.st_size <= 0:
        return None
    pkg_json = os.path.join(real_root, "package.json")
    if os.path.exists(pkg_json):
        if os.path.islink(pkg_json):
            return None
        try:
            with open(pkg_json, "r", encoding="utf-8") as fh:
                pdata = json.load(fh)
        except (OSError, ValueError):
            return None
        if not isinstance(pdata, dict):
            return None
        pi_cfg = pdata.get("pi")
        if pi_cfg is not None:
            if not isinstance(pi_cfg, dict):
                return None
            exts = pi_cfg.get("extensions")
            if not isinstance(exts, list) or not any(
                isinstance(e, str) and normalize_ext_path(e) in (".pi/extensions", ".pi/extensions/owo-guard.ts")
                for e in exts
            ):
                return None
    return guard_path

def known_pack_aliases(owo_home, pack_names):
    roots = [os.path.join(owo_home, "packs")]
    for fallback in (os.path.join(home_dir, ".owo", "packs"), os.path.join(home_dir, "context", "packs")):
        if fallback not in roots:
            roots.append(fallback)
    alias_to_pack = {}
    for root in roots:
        for pname in pack_names:
            pdir = os.path.join(root, pname)
            for cand in (pdir, os.path.join(pdir, "skills")):
                alias_to_pack[os.path.normpath(cand)] = pname
                alias_to_pack[os.path.realpath(cand)] = pname
    return alias_to_pack

def read_marketplace_pack_names(repo_dir):
    names = {"mattpocock-skills", "ponytail"}
    mkt_path = os.path.join(repo_dir, ".claude-plugin", "marketplace.json")
    if not os.path.isfile(mkt_path):
        return names
    try:
        with open(mkt_path, "r", encoding="utf-8") as fh:
            mdata = json.load(fh)
    except (OSError, ValueError) as exc:
        sys.stderr.write(f"owo-sync: warn: could not parse {mkt_path}, using default pack list: {exc}\n")
        return names
    if isinstance(mdata, dict) and isinstance(mdata.get("plugins"), list):
        for entry in mdata["plugins"]:
            if isinstance(entry, dict):
                src = entry.get("source")
                name = entry.get("name")
                if isinstance(src, dict) and src.get("source") == "github" and isinstance(name, str) and name:
                    names.add(name)
    return names

if op == "validate-existing":
    settings_path, mcp_path = args[0:2]
    sdata = load_json_obj(settings_path, required=False)
    if sdata is not None:
        if "packages" in sdata and not isinstance(sdata["packages"], list):
            fail(f"\"packages\" in {settings_path} must be a JSON array")
        if "skills" in sdata and not isinstance(sdata["skills"], list):
            fail(f"\"skills\" in {settings_path} must be a JSON array")
    mdata = load_json_obj(mcp_path, required=False)
    if mdata is not None:
        if "mcpServers" in mdata and not isinstance(mdata["mcpServers"], dict):
            fail(f"\"mcpServers\" in {mcp_path} must be a JSON object")
    sys.exit(0)

elif op == "sync-settings":
    settings_path, repo_dir, owo_home, pack_names_raw = args[0:4]
    pi_agent_dir = os.path.dirname(settings_path)
    pack_names = [line.strip() for line in pack_names_raw.splitlines() if line.strip()]
    data = load_json_obj(settings_path, required=False)
    if data is None:
        data = {}
    if "packages" in data and not isinstance(data["packages"], list):
        fail(f"\"packages\" in {settings_path} must be a JSON array")
    if "skills" in data and not isinstance(data["skills"], list):
        fail(f"\"skills\" in {settings_path} must be a JSON array")

    existing_packages = data.get("packages", [])
    existing_skills = data.get("skills", [])
    extra_roots = (
        repo_dir,
        os.path.join(owo_home, "harness"),
        os.path.join(home_dir, ".owo", "harness"),
        os.path.join(home_dir, "context", "harness"),
    )
    repo_real = os.path.realpath(repo_dir)

    new_packages = []
    seen_repo = False
    for entry in existing_packages:
        if is_owo_harness_pkg(entry, pi_agent_dir, extra_roots):
            resolved = resolve_local(entry_source(entry), pi_agent_dir)
            same_checkout = resolved is not None and resolved[1] == repo_real
            if not seen_repo:
                if isinstance(entry, dict) and same_checkout and entry_enables_guard(entry):
                    new_packages.append(entry)
                else:
                    new_packages.append(repo_dir)
                seen_repo = True
            continue
        new_packages.append(entry)
    if not seen_repo:
        new_packages.append(repo_dir)
    data["packages"] = new_packages

    packs_root = os.path.join(owo_home, "packs")
    pack_targets = {}
    for pname in pack_names:
        pack_dir = os.path.join(packs_root, pname)
        skills_sub = os.path.join(pack_dir, "skills")
        if os.path.islink(skills_sub):
            fail(f"refusing symlinked skills directory in pack: {skills_sub}")
        pack_targets[pname] = skills_sub if os.path.isdir(skills_sub) else pack_dir

    alias_to_pack = known_pack_aliases(owo_home, pack_names)
    new_skills = []
    emitted = set()
    for entry in existing_skills:
        resolved = resolve_local(entry, pi_agent_dir) if isinstance(entry, str) else None
        matched = (alias_to_pack.get(resolved[0]) or alias_to_pack.get(resolved[1])) if resolved else None
        if matched is not None:
            if matched not in emitted:
                new_skills.append(pack_targets[matched])
                emitted.add(matched)
            continue
        new_skills.append(entry)
    for pname in pack_names:
        if pname not in emitted:
            new_skills.append(pack_targets[pname])
            emitted.add(pname)
    if pack_names or "skills" in data:
        data["skills"] = new_skills

    write_json_atomic_0600(settings_path, data)
    sys.exit(0)

elif op == "sync-mcp":
    mcp_path, resolved_owo = args[0:2]
    data = load_json_obj(mcp_path, required=False)
    if data is None:
        data = {}
    if "mcpServers" in data:
        if not isinstance(data["mcpServers"], dict):
            fail(f"\"mcpServers\" in {mcp_path} must be a JSON object")
    else:
        data["mcpServers"] = {}
    existing_owo = data["mcpServers"].get("owo")
    owo_cfg = dict(existing_owo) if isinstance(existing_owo, dict) else {}
    owo_cfg["command"] = resolved_owo
    owo_cfg["args"] = ["mcp"]
    data["mcpServers"]["owo"] = owo_cfg
    write_json_atomic_0600(mcp_path, data)
    sys.exit(0)

elif op == "check-settings":
    settings_path = args[0]
    pi_agent_dir = os.path.dirname(settings_path)
    data = load_json_obj(settings_path, required=True, to_stdout=True)
    packages = data.get("packages")
    if not isinstance(packages, list):
        fail(
            f"owo-harness (containing .pi/extensions/owo-guard.ts) is not registered in {settings_path}",
            1,
            to_stdout=True,
        )

    valid_guard_path = None
    for entry in packages:
        resolved = resolve_local(entry_source(entry), pi_agent_dir)
        if not resolved:
            continue
        _, real_p = resolved
        looks_like_harness = is_owo_harness_pkg(entry, pi_agent_dir)
        if not entry_enables_guard(entry):
            if looks_like_harness:
                fail(
                    f"owo-harness entry in {settings_path} disables or restricts extensions (owo-guard.ts mandatory; run owo-sync)",
                    1,
                    to_stdout=True,
                )
            continue
        verified = verify_active_guard_dir(real_p)
        if verified and valid_guard_path is None:
            valid_guard_path = verified

    if valid_guard_path:
        sys.stdout.write(f"Pi settings registers owo-harness with owo-guard.ts ({valid_guard_path})\n")
        sys.exit(0)
    fail(
        f"owo-harness (containing .pi/extensions/owo-guard.ts) is not registered in {settings_path} (mandatory YOLO guard; run owo-sync)",
        1,
        to_stdout=True,
    )

elif op == "check-mcp":
    mcp_path, resolved_owo = args[0:2]
    data = load_json_obj(mcp_path, required=True, to_stdout=True)
    servers = data.get("mcpServers")
    if servers is not None and not isinstance(servers, dict):
        fail(f"\"mcpServers\" in {mcp_path} must be a JSON object", 1, to_stdout=True)
    owo_entry = servers.get("owo") if isinstance(servers, dict) else None
    owo_args = owo_entry.get("args") if isinstance(owo_entry, dict) else None
    has_valid_owo = (
        isinstance(owo_entry, dict)
        and isinstance(owo_entry.get("command"), str)
        and bool(owo_entry.get("command").strip())
        and isinstance(owo_args, list)
        and "mcp" in owo_args
    )
    if has_valid_owo:
        sys.stdout.write(f"{mcp_path} registers \"owo\" MCP server\n")
        sys.exit(0)
    if resolved_owo:
        fail(f"{mcp_path} missing or invalid \"owo\" MCP server entry (run owo-sync)", 1, to_stdout=True)
    sys.stdout.write(f"{mcp_path} valid JSON (owo CLI not installed; \"owo\" server optional)\n")
    sys.exit(0)

elif op == "uninstall-settings":
    settings_path, repo_dir, owo_home, dry_run_s = args[0:4]
    dry_run = dry_run_s == "1"
    pi_agent_dir = os.path.dirname(settings_path)
    data = load_json_obj(settings_path, required=True)
    extra_roots = (
        repo_dir,
        os.path.join(owo_home, "harness"),
        os.path.join(home_dir, ".owo", "harness"),
        os.path.join(home_dir, "context", "harness"),
    )
    managed_packs = read_marketplace_pack_names(repo_dir)
    alias_to_pack = known_pack_aliases(owo_home, managed_packs)

    changed = False
    if isinstance(data.get("packages"), list):
        kept_pkgs = [e for e in data["packages"] if not is_owo_harness_pkg(e, pi_agent_dir, extra_roots)]
        if len(kept_pkgs) != len(data["packages"]):
            data["packages"] = kept_pkgs
            changed = True
    if isinstance(data.get("skills"), list):
        kept_skills = []
        skills_changed = False
        for e in data["skills"]:
            resolved = resolve_local(e, pi_agent_dir) if isinstance(e, str) else None
            if resolved and (resolved[0] in alias_to_pack or resolved[1] in alias_to_pack):
                skills_changed = True
                continue
            kept_skills.append(e)
        if skills_changed:
            data["skills"] = kept_skills
            changed = True
    if not changed:
        sys.exit(10)
    if not dry_run:
        write_json_atomic_0600(settings_path, data)
    sys.exit(0)

elif op == "uninstall-mcp":
    mcp_path, dry_run_s = args[0:2]
    dry_run = dry_run_s == "1"
    data = load_json_obj(mcp_path, required=True)
    servers = data.get("mcpServers")
    if not isinstance(servers, dict) or "owo" not in servers:
        sys.exit(10)
    del servers["owo"]
    if not dry_run:
        write_json_atomic_0600(mcp_path, data)
    sys.exit(0)

else:
    fail(f"unsupported pi_json_op: {op}", 2)
