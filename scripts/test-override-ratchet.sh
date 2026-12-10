#!/bin/bash
set -euo pipefail
# Unit tests for scripts/check-override-ratchet.py (ADR-0001).

script_dir="$(cd "$(dirname "$0")" && pwd)"
repo_root="$(cd "$script_dir/.." && pwd)"
checker="$repo_root/scripts/check-override-ratchet.py"

tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/test-override-ratchet.XXXXXX")"
trap 'rm -rf -- "$tmp_dir"' EXIT

make_fixture() {
    local root="$1"
    mkdir -p "$root/tools/monitor/src" "$root/tools/control-panel/web" "$root/scripts" "$root/tools/artifact"
    printf 'fn main() {}\n' > "$root/tools/monitor/src/main.rs"
    printf '// theme\n' > "$root/tools/control-panel/web/theme.js"
    printf 'body {}\n' > "$root/tools/control-panel/web/shared.css"
    printf '#!/bin/bash\nexec python3 -c '\''\nprint("hi")\n'\''\n' > "$root/scripts/secret-guard.sh"
    printf '#!/bin/bash\nexec python3 lib/git_guard.py\n' > "$root/scripts/git-guard.sh"
    printf '#!/bin/bash\n_parse_toml() {\n  echo ok\n}\n' > "$root/tools/artifact/artifact.sh"
    cat > "$root/scripts/override-ceiling.json" <<'JSON'
{
  "monitor_main_path": "tools/monitor/src/main.rs",
  "max_monitor_main_loc": 1,
  "theme_js_path": "tools/control-panel/web/theme.js",
  "max_theme_js_loc": 1,
  "shared_css_path": "tools/control-panel/web/shared.css",
  "max_shared_css_loc": 1,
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
printf '%s\n' "$out" | grep -q 'override-ratchet ok: monitor_main=1/1, theme_js=1/1, shared_css=1/1, inline_py_guards=1/1, toml_parsers=1/1'

# 2. Ceiling breach fails closed
fx_breach="$tmp_dir/breach"
make_fixture "$fx_breach"
printf 'fn extra() {}\n' >> "$fx_breach/tools/monitor/src/main.rs"
if python3 "$checker" --repo-root "$fx_breach" >/dev/null 2>&1; then
    echo "FAIL: expected monitor_main ceiling breach to fail" >&2
    exit 1
fi

# 3. Unallowlisted hand-rolled TOML parser fails closed
fx_toml="$tmp_dir/toml"
make_fixture "$fx_toml"
printf 'fn strip_toml_comment(s: &str) -> &str { s }\n' > "$fx_toml/tools/monitor/src/extra.rs"
if python3 "$checker" --repo-root "$fx_toml" >/dev/null 2>&1; then
    echo "FAIL: expected unallowlisted TOML parser to fail" >&2
    exit 1
fi

# 4. tomllib-based shell parser is NOT flagged and triggers ratchet-down hint
fx_hint="$tmp_dir/hint"
make_fixture "$fx_hint"
printf '#!/bin/bash\n_parse_toml() {\n  python3 -c "import tomllib"\n}\n' > "$fx_hint/tools/artifact/artifact.sh"
out="$(python3 "$checker" --repo-root "$fx_hint")"
printf '%s\n' "$out" | grep -q 'ratchet-down hint: remove `tools/artifact/artifact.sh`'

# 5. Live repo passes against its own ceiling file
python3 "$checker" --repo-root "$repo_root" >/dev/null

echo "test-override-ratchet.sh: all checks passed."
