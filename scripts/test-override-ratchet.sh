#!/bin/bash
set -euo pipefail
# Unit tests for scripts/check-override-ratchet.py (ADR-0001).

script_dir="$(cd "$(dirname "$0")" && pwd)"
repo_root="$(cd "$script_dir/.." && pwd)"
checker="$repo_root/scripts/check-override-ratchet.py"

tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/test-override-ratchet.XXXXXX")"
live_sync_bak=""
live_logging_bak=""
restore_live_files() {
    if [ -n "$live_sync_bak" ] && [ -f "$live_sync_bak" ]; then
        cp "$live_sync_bak" "$repo_root/libexec/owo-sync"
    fi
    if [ -n "$live_logging_bak" ] && [ -f "$live_logging_bak" ]; then
        cp "$live_logging_bak" "$repo_root/tools/monitor/src/logging.rs"
    fi
}
trap 'restore_live_files; rm -rf -- "$tmp_dir"' EXIT

make_fixture() {
    local root="$1"
    mkdir -p "$root/tools/monitor/src" "$root/scripts" "$root/tools/artifact"
    printf 'fn main() {}\n' > "$root/tools/monitor/src/main.rs"
    printf '#!/bin/bash\nexec python3 -c '\''\nprint("hi")\n'\''\n' > "$root/scripts/secret-guard.sh"
    printf '#!/bin/bash\nexec python3 lib/git_guard.py\n' > "$root/scripts/git-guard.sh"
    printf '#!/bin/bash\n_parse_toml() {\n  echo ok\n}\n' > "$root/tools/artifact/artifact.sh"
    cat > "$root/scripts/override-ceiling.json" <<'JSON'
{
  "monitor_main_path": "tools/monitor/src/main.rs",
  "max_monitor_main_loc": 1,
  "inline_python_guard_paths": [
    "scripts/secret-guard.sh",
    "scripts/git-guard.sh"
  ],
  "max_inline_python_guard_loc": 1,
  "hand_rolled_toml_parser_allowlist": [
    "tools/artifact/artifact.sh"
  ]
}
JSON
}

# 1. Passing baseline fixture
fx_ok="$tmp_dir/ok"
make_fixture "$fx_ok"
out="$(python3 "$checker" --repo-root "$fx_ok")"
printf '%s\n' "$out" | grep -q 'override-ratchet ok: monitor_main=1/1, inline_py_guards=1/1, toml_parsers=1/1'

# 2. Ceiling breach fails closed
fx_breach="$tmp_dir/breach"
make_fixture "$fx_breach"
printf 'fn extra() {}\n' >> "$fx_breach/tools/monitor/src/main.rs"
if python3 "$checker" --repo-root "$fx_breach" >/dev/null 2>&1; then
    echo "FAIL: expected monitor_main ceiling breach to fail" >&2
    exit 1
fi

# 3. Unallowlisted hand-rolled TOML parser fails closed (including evasive names)
for fn_decl in \
    'fn strip_toml_comment(s: &str) -> &str { s }' \
    'fn strip_inline_comment(s: &str) -> &str { s }' \
    'fn extract_custom_toml(s: &str) -> &str { s }' \
    'fn extract_logging_settings(s: &str) -> &str { s }'; do
    fx_toml="$tmp_dir/toml-$$-${RANDOM:-0}"
    make_fixture "$fx_toml"
    printf '%s\n' "$fn_decl" > "$fx_toml/tools/monitor/src/extra.rs"
    if python3 "$checker" --repo-root "$fx_toml" >/dev/null 2>&1; then
        echo "FAIL: expected unallowlisted TOML parser to fail: $fn_decl" >&2
        exit 1
    fi
done

# 4. tomllib-based shell parser is NOT flagged and triggers ratchet-down hint
fx_hint="$tmp_dir/hint"
make_fixture "$fx_hint"
printf '#!/bin/bash\n_parse_toml() {\n  python3 -c "import tomllib"\n}\n' > "$fx_hint/tools/artifact/artifact.sh"
out="$(python3 "$checker" --repo-root "$fx_hint")"
printf '%s\n' "$out" | grep -q 'ratchet-down hint: remove `tools/artifact/artifact.sh`'

# 5. Live repo passes against its own ceiling file
python3 "$checker" --repo-root "$repo_root" >/dev/null

# 6. Injected inline Python in libexec/owo-sync fails closed
live_sync_bak="$tmp_dir/owo-sync.bak"
cp "$repo_root/libexec/owo-sync" "$live_sync_bak"
cat >> "$repo_root/libexec/owo-sync" <<'EOF'

python3 - <<'PY'
print("injected-inline-python")
PY
EOF
if python3 "$checker" --repo-root "$repo_root" >/dev/null 2>&1; then
    echo "FAIL: expected injected libexec/owo-sync inline Python to fail" >&2
    exit 1
fi
cp "$live_sync_bak" "$repo_root/libexec/owo-sync"
live_sync_bak=""

# 7. Injected extract_custom_toml in logging.rs fails closed
live_logging_bak="$tmp_dir/logging.rs.bak"
cp "$repo_root/tools/monitor/src/logging.rs" "$live_logging_bak"
printf '\nfn extract_custom_toml() {}\n' >> "$repo_root/tools/monitor/src/logging.rs"
if python3 "$checker" --repo-root "$repo_root" >/dev/null 2>&1; then
    echo "FAIL: expected injected extract_custom_toml parser to fail" >&2
    exit 1
fi
cp "$live_logging_bak" "$repo_root/tools/monitor/src/logging.rs"
live_logging_bak=""

# 8. Restored live repo still passes
python3 "$checker" --repo-root "$repo_root" >/dev/null

# 9. Smuggled $(cat <<'PY') + python3 -c "$var" fails closed
fx_cat="$tmp_dir/cat-smuggle"
make_fixture "$fx_cat"
mkdir -p "$fx_cat/tools/ticket"
cat > "$fx_cat/tools/ticket/ticket.sh" <<'EOF'
#!/bin/bash
py=$(cat <<'PY'
print("smuggled-cat-heredoc")
print("second-line")
PY
)
python3 -c "$py"
EOF
if python3 "$checker" --repo-root "$fx_cat" >/dev/null 2>&1; then
    echo "FAIL: expected \$(cat <<'PY') smuggling to fail closed" >&2
    exit 1
fi

# 10. Indirect "$py_bin" <<'PY' heredoc fails closed
fx_pybin="$tmp_dir/pybin-smuggle"
make_fixture "$fx_pybin"
cat > "$fx_pybin/tools/artifact/artifact.sh" <<'EOF'
#!/bin/bash
py_bin=python3
"$py_bin" - "$cfg" <<'PY'
print("smuggled-py-bin-heredoc")
print("second-line")
PY
EOF
if python3 "$checker" --repo-root "$fx_pybin" >/dev/null 2>&1; then
    echo "FAIL: expected \"\$py_bin\" <<'PY' smuggling to fail closed" >&2
    exit 1
fi

# 11. Live ticket/artifact scripts report 0 inline Python LOC
python3 - "$repo_root" <<'PY'
import importlib.util
import pathlib
import sys

root = pathlib.Path(sys.argv[1])
spec = importlib.util.spec_from_file_location(
    "check_override_ratchet", root / "scripts" / "check-override-ratchet.py"
)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
for rel in (
    "tools/ticket/ticket.sh",
    "tools/ticket-close/ticket-close.sh",
    "tools/artifact/artifact.sh",
):
    loc = mod.count_inline_python_loc((root / rel).read_text(encoding="utf-8"))
    if loc != 0:
        sys.stderr.write(f"FAIL: {rel} still has {loc} inline Python LOC\n")
        sys.exit(1)
PY

echo "test-override-ratchet.sh: all checks passed."
