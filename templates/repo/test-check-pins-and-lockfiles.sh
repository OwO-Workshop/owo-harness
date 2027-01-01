#!/bin/bash
set -euo pipefail
# Standalone fixture test suite for templates/repo/check-pins-and-lockfiles.py (PROG-030, PROG-034).
# Bash 3.2 compatible. Override interpreter via PYTHON=/path/to/python3.

script_dir="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
checker="$script_dir/check-pins-and-lockfiles.py"

find_tomllib_python() {
    local candidate
    for candidate in python3 python3.15 python3.14 python3.13 python3.12 python3.11 /opt/homebrew/bin/python3 /usr/local/bin/python3; do
        if command -v "$candidate" >/dev/null 2>&1 && "$candidate" -c 'import tomllib' >/dev/null 2>&1; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done
    return 1
}

find_non_tomllib_python() {
    local candidate
    for candidate in /usr/bin/python3 python3.10 python3.9 python3.8 python3; do
        if command -v "$candidate" >/dev/null 2>&1 && ! "$candidate" -c 'import tomllib' >/dev/null 2>&1; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done
    return 1
}

if [ -n "${PYTHON:-}" ]; then
    python_bin="$PYTHON"
elif python_bin="$(find_tomllib_python)"; then
    :
else
    echo "FAIL  no Python 3.11+ interpreter with stdlib tomllib found" >&2
    exit 1
fi

scratch_dir="$(mktemp -d)"
trap 'rm -rf "$scratch_dir"' EXIT

failure_count=0
out=""
rc=0

check() {
    local description="$1"
    shift
    if "$@"; then
        echo "ok    $description"
    else
        echo "FAIL  $description"
        if [ -n "$out" ]; then
            printf '  output: %s\n' "$out"
        fi
        failure_count=$((failure_count + 1))
    fi
}

contains() {
    case "$1" in
        *"$2"*) return 0 ;;
        *) return 1 ;;
    esac
}

run_checker() {
    out="$("$python_bin" "$checker" "$@" 2>&1)" && rc=0 || rc=$?
}

# 1. Green fixture: Cargo exact pins, path, workspace=true, git+rev, ancestor Cargo.lock
cargo_green="$scratch_dir/cargo-green"
mkdir -p "$cargo_green/crates/core" "$cargo_green/crates/app"
cat > "$cargo_green/Cargo.toml" <<'EOF'
[workspace]
members = ["crates/core", "crates/app"]

[workspace.dependencies]
serde = "=1.0.219"
anyhow = { version = "=1.0.98", features = ["std"] }
EOF
printf '# lockfile\n' > "$cargo_green/Cargo.lock"

cat > "$cargo_green/crates/core/Cargo.toml" <<'EOF'
[package]
name = "core"
version = "0.1.0"
edition = "2024"

[dependencies]
serde = { workspace = true }
EOF

cat > "$cargo_green/crates/app/Cargo.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"
edition = "2024"

[dependencies]
core = { path = "../core" }
anyhow = { workspace = true }
tok = "=1.44.0-rc.1"
pinned_git = { git = "https://github.com/example/repo.git", rev = "0123456789abcdef0123456789abcdef01234567" }

[dev-dependencies]
insta = "=1.42.2"

[build-dependencies]
cc = { version = "=1.2.16" }

[target.'cfg(unix)'.dependencies]
libc = "=0.2.171"
EOF

run_checker --root "$cargo_green"
check "cargo: exact pins + path + workspace=true + git+rev + ancestor Cargo.lock exits 0" [ "$rc" -eq 0 ]

# 2. Red fixtures: Cargo unpinned versions (^, ~, bare, inline, git without rev, target/workspace)
cargo_caret="$scratch_dir/cargo-caret"
mkdir -p "$cargo_caret"
printf '# lock\n' > "$cargo_caret/Cargo.lock"
cat > "$cargo_caret/Cargo.toml" <<'EOF'
[package]
name = "bad-caret"
version = "0.1.0"
[dependencies]
serde = "^1.0.219"
EOF
run_checker --root "$cargo_caret"
check "cargo: caret pin exits 1" [ "$rc" -eq 1 ]
check "cargo: caret pin mentions PROG-030" contains "$out" "PROG-030"
check "cargo: caret pin mentions dep name" contains "$out" "serde"

cargo_range="$scratch_dir/cargo-range"
mkdir -p "$cargo_range"
printf '# lock\n' > "$cargo_range/Cargo.lock"
cat > "$cargo_range/Cargo.toml" <<'EOF'
[package]
name = "bad-range"
version = "0.1.0"
[dependencies]
serde = "=1.0.0-rc.1, <2.0.0"
EOF
run_checker --root "$cargo_range"
check "cargo: prerelease range expression exits 1" [ "$rc" -eq 1 ]
check "cargo: prerelease range mentions PROG-030" contains "$out" "PROG-030"

cargo_tilde="$scratch_dir/cargo-tilde"
mkdir -p "$cargo_tilde"
printf '# lock\n' > "$cargo_tilde/Cargo.lock"
cat > "$cargo_tilde/Cargo.toml" <<'EOF'
[package]
name = "bad-tilde"
version = "0.1.0"
[dev-dependencies]
insta = "~1.42.2"
EOF
run_checker --root "$cargo_tilde"
check "cargo: tilde pin exits 1" [ "$rc" -eq 1 ]
check "cargo: tilde pin mentions PROG-030" contains "$out" "PROG-030"

cargo_bare="$scratch_dir/cargo-bare"
mkdir -p "$cargo_bare"
printf '# lock\n' > "$cargo_bare/Cargo.lock"
cat > "$cargo_bare/Cargo.toml" <<'EOF'
[package]
name = "bad-bare"
version = "0.1.0"
[build-dependencies]
cc = "1.2.16"
EOF
run_checker --root "$cargo_bare"
check "cargo: bare version pin exits 1" [ "$rc" -eq 1 ]
check "cargo: bare version pin mentions PROG-030" contains "$out" "PROG-030"

cargo_git_norev="$scratch_dir/cargo-git-norev"
mkdir -p "$cargo_git_norev"
printf '# lock\n' > "$cargo_git_norev/Cargo.lock"
cat > "$cargo_git_norev/Cargo.toml" <<'EOF'
[package]
name = "bad-git"
version = "0.1.0"
[dependencies]
foo = { git = "https://github.com/example/foo.git", branch = "main" }
EOF
run_checker --root "$cargo_git_norev"
check "cargo: git dep without rev exits 1" [ "$rc" -eq 1 ]
check "cargo: git dep without rev mentions PROG-030" contains "$out" "PROG-030"

cargo_ws_target="$scratch_dir/cargo-ws-target"
mkdir -p "$cargo_ws_target"
printf '# lock\n' > "$cargo_ws_target/Cargo.lock"
cat > "$cargo_ws_target/Cargo.toml" <<'EOF'
[workspace.dependencies]
tokio = "1.44.0"

[target.'cfg(unix)'.dependencies]
libc = { version = "^0.2.171" }
EOF
run_checker --root "$cargo_ws_target"
check "cargo: unpinned workspace.dependencies and target.*.dependencies exit 1" [ "$rc" -eq 1 ]
check "cargo: flags tokio in workspace.dependencies" contains "$out" "tokio"
check "cargo: flags libc in target.*.dependencies" contains "$out" "libc"

# 3. Red fixture: missing Cargo.lock
cargo_nolock="$scratch_dir/cargo-nolock"
mkdir -p "$cargo_nolock"
cat > "$cargo_nolock/Cargo.toml" <<'EOF'
[package]
name = "no-lock"
version = "0.1.0"
[dependencies]
serde = "=1.0.219"
EOF
run_checker --root "$cargo_nolock"
check "cargo: missing Cargo.lock exits 1" [ "$rc" -eq 1 ]
check "cargo: missing Cargo.lock mentions PROG-034" contains "$out" "PROG-034"

# 4. Green fixture: package.json exact pins + workspace: + file: + single lockfile + workspace member
js_green="$scratch_dir/js-green"
mkdir -p "$js_green/app/packages/web" "$js_green/nodeps"
cat > "$js_green/app/package.json" <<'EOF'
{
  "name": "app",
  "version": "1.0.0",
  "dependencies": {
    "react": "19.1.0",
    "ui": "workspace:*",
    "local": "file:../local"
  },
  "devDependencies": {
    "typescript": "5.8.2"
  },
  "optionalDependencies": {
    "fsevents": "2.3.3"
  },
  "peerDependencies": {
    "react-dom": "19.1.0-rc.1"
  }
}
EOF
printf '{}\n' > "$js_green/app/package-lock.json"

cat > "$js_green/app/packages/web/package.json" <<'EOF'
{
  "name": "web",
  "version": "1.0.0",
  "dependencies": {
    "react": "19.1.0",
    "ui": "workspace:*"
  }
}
EOF

cat > "$js_green/nodeps/package.json" <<'EOF'
{
  "name": "nodeps",
  "version": "1.0.0"
}
EOF

run_checker --root "$js_green"
check "js: exact pins + workspace:/file: + single/ancestor lockfile + nodeps exits 0" [ "$rc" -eq 0 ]

# 5. Red fixtures: package.json unpinned, missing lockfile, duplicate lockfiles
js_unpinned="$scratch_dir/js-unpinned"
mkdir -p "$js_unpinned"
cat > "$js_unpinned/package.json" <<'EOF'
{
  "name": "bad-js",
  "dependencies": {
    "react": "^19.1.0"
  },
  "devDependencies": {
    "vite": "~6.2.0"
  },
  "optionalDependencies": {
    "alpha-range": "1.0.0-alpha.1 || ^2.0.0"
  }
}
EOF
printf '{}\n' > "$js_unpinned/package-lock.json"
run_checker --root "$js_unpinned"
check "js: unpinned package.json exits 1" [ "$rc" -eq 1 ]
check "js: unpinned package.json mentions PROG-030" contains "$out" "PROG-030"
check "js: unpinned package.json flags react" contains "$out" "react"
check "js: unpinned package.json flags vite" contains "$out" "vite"
check "js: unpinned package.json flags prerelease OR range" contains "$out" "alpha-range"

js_nolock="$scratch_dir/js-nolock"
mkdir -p "$js_nolock"
cat > "$js_nolock/package.json" <<'EOF'
{
  "name": "no-lock",
  "dependencies": {
    "react": "19.1.0"
  }
}
EOF
run_checker --root "$js_nolock"
check "js: missing lockfile exits 1" [ "$rc" -eq 1 ]
check "js: missing lockfile mentions PROG-034" contains "$out" "PROG-034"

js_duplock="$scratch_dir/js-duplock"
mkdir -p "$js_duplock"
cat > "$js_duplock/package.json" <<'EOF'
{
  "name": "dup-lock",
  "dependencies": {
    "react": "19.1.0"
  }
}
EOF
printf '{}\n' > "$js_duplock/package-lock.json"
printf 'lockfileVersion: 9.0\n' > "$js_duplock/pnpm-lock.yaml"
run_checker --root "$js_duplock"
check "js: duplicate lockfiles exits 1" [ "$rc" -eq 1 ]
check "js: duplicate lockfiles mentions PROG-034" contains "$out" "PROG-034"

js_nodeps_duplock="$scratch_dir/js-nodeps-duplock"
mkdir -p "$js_nodeps_duplock"
cat > "$js_nodeps_duplock/package.json" <<'EOF'
{
  "name": "workspace-root-dup-lock",
  "private": true,
  "workspaces": ["packages/*"]
}
EOF
printf '{}\n' > "$js_nodeps_duplock/package-lock.json"
printf 'lockfileVersion: 9.0\n' > "$js_nodeps_duplock/pnpm-lock.yaml"
run_checker --root "$js_nodeps_duplock"
check "js: dep-less workspace root with duplicate lockfiles exits 1" [ "$rc" -eq 1 ]
check "js: dep-less workspace root duplicate lockfiles mentions PROG-034" contains "$out" "PROG-034"

# 6. Green and red fixtures: requirements*.txt
py_green="$scratch_dir/py-green"
mkdir -p "$py_green"
cat > "$py_green/requirements.txt" <<'EOF'
# comment line
-r requirements-dev.txt
requests==2.32.3 \
    --hash=sha256:deadbeef \
    --hash sha256:cafebabe
uvicorn[standard]==0.30.1 ; python_version >= "3.11"
EOF
cat > "$py_green/requirements-dev.txt" <<'EOF'
pytest==8.3.5
EOF
run_checker --root "$py_green"
check "python: exact == pins + continuation + --hash in requirements*.txt exits 0" [ "$rc" -eq 0 ]

py_bad="$scratch_dir/py-bad"
mkdir -p "$py_bad"
cat > "$py_bad/requirements.txt" <<'EOF'
# trailing backslash in comment \
requests>=2.32.0
flask
ruff==0.9.*
EOF
run_checker --root "$py_bad"
check "python: unpinned requirements.txt exits 1" [ "$rc" -eq 1 ]
check "python: unpinned requirements.txt mentions PROG-030" contains "$out" "PROG-030"
check "python: flags >= pin after backslash comment" contains "$out" "requests>=2.32.0"
check "python: flags bare package" contains "$out" "flask"
check "python: flags wildcard == pin" contains "$out" "ruff==0.9.*"

# 7. Skipped directories (.venv, node_modules, target) are ignored
skip_dir="$scratch_dir/skip-dir"
mkdir -p "$skip_dir/node_modules/pkg" "$skip_dir/target/debug" "$skip_dir/.venv/lib"
cat > "$skip_dir/node_modules/pkg/package.json" <<'EOF'
{"name": "ignored", "dependencies": {"x": "^1.0.0"}}
EOF
cat > "$skip_dir/target/debug/Cargo.toml" <<'EOF'
[dependencies]
x = "^1.0.0"
EOF
printf 'unpinned\n' > "$skip_dir/.venv/lib/requirements.txt"
run_checker --root "$skip_dir"
check "walker: skips node_modules, target, and .venv" [ "$rc" -eq 0 ]

# 8. Malformed manifests fail loudly
bad_toml="$scratch_dir/bad-toml"
mkdir -p "$bad_toml"
printf '[dependencies\nfoo = "=1.0.0"\n' > "$bad_toml/Cargo.toml"
run_checker --root "$bad_toml"
check "parse error: malformed Cargo.toml exits nonzero" [ "$rc" -ne 0 ]

bad_json="$scratch_dir/bad-json"
mkdir -p "$bad_json"
printf '{not json\n' > "$bad_json/package.json"
run_checker --root "$bad_json"
check "parse error: malformed package.json exits nonzero" [ "$rc" -ne 0 ]

# 9. Git mode (without --root) enforces committed lockfiles via git ls-files
git_repo="$scratch_dir/git-repo"
mkdir -p "$git_repo"
git -C "$git_repo" init -q
cat > "$git_repo/Cargo.toml" <<'EOF'
[package]
name = "git-test"
version = "0.1.0"
[dependencies]
serde = "=1.0.219"
EOF
printf '# untracked lock\n' > "$git_repo/Cargo.lock"
git -C "$git_repo" add Cargo.toml
out="$(cd "$git_repo" && "$python_bin" "$checker" 2>&1)" && rc=0 || rc=$?
check "git mode: untracked Cargo.lock exits 1 (PROG-034)" [ "$rc" -eq 1 ]
check "git mode: untracked Cargo.lock mentions PROG-034" contains "$out" "PROG-034"

git -C "$git_repo" add Cargo.lock
out="$(cd "$git_repo" && "$python_bin" "$checker" 2>&1)" && rc=0 || rc=$?
check "git mode: tracked Cargo.lock exits 0" [ "$rc" -eq 0 ]

# 10. .owo-spec/ mirror (e.g., .owo-spec/crates/owo-ctl/Cargo.toml without Cargo.lock) is excluded in both --root and git modes
owo_spec_root="$scratch_dir/owo-spec-root"
mkdir -p "$owo_spec_root/.owo-spec/crates/owo-ctl"
cat > "$owo_spec_root/.owo-spec/crates/owo-ctl/Cargo.toml" <<'EOF'
[package]
name = "owo-ctl"
version = "0.1.0"
[dependencies]
serde = "1.0"
EOF
run_checker --root "$owo_spec_root"
check "walker: skips .owo-spec/crates/owo-ctl/Cargo.toml without Cargo.lock" [ "$rc" -eq 0 ]

git_owo_spec="$scratch_dir/git-owo-spec"
mkdir -p "$git_owo_spec/.owo-spec/crates/owo-ctl"
git -C "$git_owo_spec" init -q
cat > "$git_owo_spec/.owo-spec/crates/owo-ctl/Cargo.toml" <<'EOF'
[package]
name = "owo-ctl"
version = "0.1.0"
[dependencies]
serde = "1.0"
EOF
git -C "$git_owo_spec" add .owo-spec/crates/owo-ctl/Cargo.toml
out="$(cd "$git_owo_spec" && "$python_bin" "$checker" 2>&1)" && rc=0 || rc=$?
check "git mode: skips tracked .owo-spec/crates/owo-ctl/Cargo.toml without Cargo.lock" [ "$rc" -eq 0 ]

# 11. Cargo git rev must be a 40-char hex SHA
cargo_git_shortrev="$scratch_dir/cargo-git-shortrev"
mkdir -p "$cargo_git_shortrev"
printf '# lock\n' > "$cargo_git_shortrev/Cargo.lock"
cat > "$cargo_git_shortrev/Cargo.toml" <<'EOF'
[package]
name = "short-rev"
version = "0.1.0"
[dependencies]
foo = { git = "https://github.com/example/foo.git", rev = "deadbeef1234" }
EOF
run_checker --root "$cargo_git_shortrev"
check "cargo: short git rev exits 1" [ "$rc" -eq 1 ]
check "cargo: short git rev mentions PROG-030" contains "$out" "PROG-030"
check "cargo: short git rev mentions 40-char" contains "$out" "40-char"

# 12. GitHub Actions uses pins
PINNED_SHA="11d5960a326750d5838078e36cf38b85af677262"
wf_green="$scratch_dir/wf-green"
mkdir -p "$wf_green/.github/workflows" "$wf_green/.github/actions/local"
cat > "$wf_green/.github/workflows/ci.yml" <<EOF
name: CI
on: push
jobs:
  check:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@${PINNED_SHA} # v4
      - uses: ./.github/actions/local
      - uses: docker://alpine@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
EOF
run_checker --root "$wf_green"
check "actions: 40-char SHA + local ./ + docker sha256 exits 0" [ "$rc" -eq 0 ]

wf_tag="$scratch_dir/wf-tag"
mkdir -p "$wf_tag/.github/workflows"
cat > "$wf_tag/.github/workflows/ci.yml" <<'EOF'
name: CI
on: push
jobs:
  check:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
EOF
run_checker --root "$wf_tag"
check "actions: unpinned uses: actions/checkout@v4 exits 1" [ "$rc" -eq 1 ]
check "actions: unpinned tag mentions PROG-030" contains "$out" "PROG-030"
check "actions: unpinned tag mentions checkout" contains "$out" "actions/checkout@v4"
check "actions: unpinned tag mentions 40-char" contains "$out" "40-char"

wf_short="$scratch_dir/wf-short"
mkdir -p "$wf_short/.github/workflows"
cat > "$wf_short/.github/workflows/ci.yml" <<'EOF'
name: CI
on: push
jobs:
  check:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@11d5960a3267
EOF
run_checker --root "$wf_short"
check "actions: short SHA exits 1" [ "$rc" -eq 1 ]
check "actions: short SHA mentions 40-char" contains "$out" "40-char"

wf_docker_latest="$scratch_dir/wf-docker-latest"
mkdir -p "$wf_docker_latest/.github/workflows"
cat > "$wf_docker_latest/.github/workflows/ci.yml" <<'EOF'
name: CI
on: push
jobs:
  check:
    runs-on: ubuntu-latest
    steps:
      - uses: docker://alpine:latest
EOF
run_checker --root "$wf_docker_latest"
check "actions: docker:// :latest exits 1" [ "$rc" -eq 1 ]
check "actions: docker:// :latest mentions sha256" contains "$out" "sha256"

wf_yaml="$scratch_dir/wf-yaml"
mkdir -p "$wf_yaml/.github/workflows"
cat > "$wf_yaml/.github/workflows/ci.yaml" <<'EOF'
name: CI
on: push
jobs:
  check:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
EOF
run_checker --root "$wf_yaml"
check "actions: unpinned .yaml workflow exits 1" [ "$rc" -eq 1 ]

# 13. --json envelope
run_checker --root "$wf_tag" --json
check "json: unpinned workflow exits 1" [ "$rc" -eq 1 ]
json_ok=0
printf '%s\n' "$out" | "$python_bin" -c '
import json, sys
data = json.load(sys.stdin)
assert data["ok"] is False
assert data["violations"]
item = data["violations"][0]
for key in ("code", "file", "summary", "cause", "remediation_hint"):
    assert key in item and item[key]
assert "ci.yml" in item["file"]
' && json_ok=1 || json_ok=0
check "json: unpinned workflow emits ok false and violation fields" [ "$json_ok" -eq 1 ]

run_checker --root "$wf_green" --json
check "json: pinned workflow exits 0" [ "$rc" -eq 0 ]
json_ok=0
printf '%s\n' "$out" | "$python_bin" -c '
import json, sys
data = json.load(sys.stdin)
assert data["ok"] is True
assert data["violations"] == []
' && json_ok=1 || json_ok=0
check "json: pinned workflow emits ok true and empty violations" [ "$json_ok" -eq 1 ]

run_checker --json --nope
check "json: invalid arguments exit 2" [ "$rc" -eq 2 ]
json_ok=0
printf '%s\n' "$out" | "$python_bin" -c '
import json, sys
data = json.load(sys.stdin)
assert data["ok"] is False
assert data["violations"][0]["code"] == "invalid_arguments"
' && json_ok=1 || json_ok=0
check "json: invalid arguments emit JSON envelope" [ "$json_ok" -eq 1 ]

# 14. Toolchain pin files
tc_green="$scratch_dir/tc-green"
mkdir -p "$tc_green"
cat > "$tc_green/rust-toolchain.toml" <<'EOF'
[toolchain]
channel = "1.99.0"
EOF
printf '22.12.0\n' > "$tc_green/.nvmrc"
printf '22.12.0\n' > "$tc_green/.node-version"
printf '3.12.8\n' > "$tc_green/.python-version"
run_checker --root "$tc_green"
check "toolchain: exact rust/node/python pins exit 0" [ "$rc" -eq 0 ]

tc_float="$scratch_dir/tc-float"
mkdir -p "$tc_float"
printf 'stable\n' > "$tc_float/rust-toolchain"
printf 'lts/*\n' > "$tc_float/.nvmrc"
run_checker --root "$tc_float"
check "toolchain: floating rust-toolchain and .nvmrc exit 1" [ "$rc" -eq 1 ]
check "toolchain: floating rust-toolchain mentions PROG-030" contains "$out" "PROG-030"
check "toolchain: floating rust-toolchain mentions stable" contains "$out" "stable"

tc_toml_float="$scratch_dir/tc-toml-float"
mkdir -p "$tc_toml_float"
cat > "$tc_toml_float/rust-toolchain.toml" <<'EOF'
[toolchain]
channel = "nightly"
EOF
run_checker --root "$tc_toml_float"
check "toolchain: floating rust-toolchain.toml nightly exits 1" [ "$rc" -eq 1 ]

tc_nightly_pin="$scratch_dir/tc-nightly-pin"
mkdir -p "$tc_nightly_pin"
cat > "$tc_nightly_pin/rust-toolchain.toml" <<'EOF'
[toolchain]
channel = "nightly-2026-12-01"
EOF
run_checker --root "$tc_nightly_pin"
check "toolchain: dated nightly channel exits 0" [ "$rc" -eq 0 ]

# 15. pyproject.toml exact pins and single Python lockfile
pyproj_green="$scratch_dir/pyproj-green"
mkdir -p "$pyproj_green"
cat > "$pyproj_green/pyproject.toml" <<'EOF'
[project]
name = "demo"
version = "0.1.0"
dependencies = ["requests==2.32.3"]

[project.optional-dependencies]
dev = ["pytest==8.3.5"]
EOF
printf '# lock\n' > "$pyproj_green/uv.lock"
run_checker --root "$pyproj_green"
check "python: pyproject exact == pins + uv.lock exits 0" [ "$rc" -eq 0 ]

pyproj_unpinned="$scratch_dir/pyproj-unpinned"
mkdir -p "$pyproj_unpinned"
cat > "$pyproj_unpinned/pyproject.toml" <<'EOF'
[project]
name = "demo"
version = "0.1.0"
dependencies = ["requests>=2.32.3"]
EOF
printf '# lock\n' > "$pyproj_unpinned/uv.lock"
run_checker --root "$pyproj_unpinned"
check "python: pyproject unpinned dependency exits 1" [ "$rc" -eq 1 ]
check "python: pyproject unpinned mentions PROG-030" contains "$out" "PROG-030"

pyproj_nolock="$scratch_dir/pyproj-nolock"
mkdir -p "$pyproj_nolock"
cat > "$pyproj_nolock/pyproject.toml" <<'EOF'
[project]
name = "demo"
version = "0.1.0"
dependencies = ["requests==2.32.3"]
EOF
run_checker --root "$pyproj_nolock"
check "python: pyproject missing lockfile exits 1" [ "$rc" -eq 1 ]
check "python: pyproject missing lockfile mentions PROG-034" contains "$out" "PROG-034"

pyproj_duplock="$scratch_dir/pyproj-duplock"
mkdir -p "$pyproj_duplock"
cat > "$pyproj_duplock/pyproject.toml" <<'EOF'
[project]
name = "demo"
version = "0.1.0"
dependencies = ["requests==2.32.3"]
EOF
printf '# lock\n' > "$pyproj_duplock/uv.lock"
printf '# lock\n' > "$pyproj_duplock/poetry.lock"
run_checker --root "$pyproj_duplock"
check "python: pyproject duplicate lockfiles exits 1" [ "$rc" -eq 1 ]
check "python: pyproject duplicate lockfiles mentions PROG-034" contains "$out" "PROG-034"

# 16. --exclude-dir skips a named directory; .owo-spec stays skipped by default
excl="$scratch_dir/exclude-dir"
mkdir -p "$excl/vendor"
cat > "$excl/vendor/Cargo.toml" <<'EOF'
[dependencies]
x = "^1.0.0"
EOF
run_checker --root "$excl"
check "exclude-dir: vendor Cargo.toml without exclude exits 1" [ "$rc" -eq 1 ]
run_checker --root "$excl" --exclude-dir vendor
check "exclude-dir: --exclude-dir vendor exits 0" [ "$rc" -eq 0 ]

# 17. Python < 3.11 (missing tomllib) fails closed without raw traceback
sim_help_out="$("$python_bin" -c '
import runpy, sys
script = sys.argv[1]
sys.modules["tomllib"] = None
sys.argv = [script, "--help"]
runpy.run_path(script, run_name="__main__")
' "$checker" 2>&1)" && rc=0 || rc=$?
out="$sim_help_out"
check "missing-tomllib (simulated): --help exits 0" [ "$rc" -eq 0 ]
check "missing-tomllib (simulated): --help prints usage" contains "$sim_help_out" "--root"
check "missing-tomllib (simulated): --help emits no traceback" [ -z "$(printf '%s' "$sim_help_out" | grep 'Traceback' || true)" ]

sim_err_stdout="$scratch_dir/sim-err.stdout"
sim_err_stderr="$scratch_dir/sim-err.stderr"
"$python_bin" -c '
import runpy, sys
script, root_dir = sys.argv[1], sys.argv[2]
sys.modules["tomllib"] = None
sys.argv = [script, "--root", root_dir]
runpy.run_path(script, run_name="__main__")
' "$checker" "$cargo_green" >"$sim_err_stdout" 2>"$sim_err_stderr" && rc=0 || rc=$?
out="$(cat "$sim_err_stderr")"
check "missing-tomllib (simulated): normal run exits 2" [ "$rc" -eq 2 ]
check "missing-tomllib (simulated): normal run leaves stdout empty" [ ! -s "$sim_err_stdout" ]
check "missing-tomllib (simulated): normal run hints Python 3.11+ on stderr" contains "$out" "3.11"
check "missing-tomllib (simulated): normal run emits no traceback" [ -z "$(grep 'Traceback' "$sim_err_stderr" || true)" ]

sim_json_stdout="$scratch_dir/sim-json.stdout"
sim_json_stderr="$scratch_dir/sim-json.stderr"
"$python_bin" -c '
import runpy, sys
script, root_dir = sys.argv[1], sys.argv[2]
sys.modules["tomllib"] = None
sys.argv = [script, "--root", root_dir, "--json"]
runpy.run_path(script, run_name="__main__")
' "$checker" "$cargo_green" >"$sim_json_stdout" 2>"$sim_json_stderr" && rc=0 || rc=$?
out="$(cat "$sim_json_stdout")"
check "missing-tomllib (simulated): --json exits 2" [ "$rc" -eq 2 ]
check "missing-tomllib (simulated): --json leaves stderr empty" [ ! -s "$sim_json_stderr" ]
json_ok=0
"$python_bin" -c '
import json, sys
data = json.load(open(sys.argv[1], encoding="utf-8"))
assert data["ok"] is False
assert len(data["violations"]) == 1
item = data["violations"][0]
assert item["code"] == "unsupported_python"
assert 1 <= len(item["summary"]) <= 120
assert "3.11" in item["remediation_hint"]
assert item["cause"]
assert item["retryable"] is False
' "$sim_json_stdout" && json_ok=1 || json_ok=0
check "missing-tomllib (simulated): --json emits one valid PROG-012 JSON error object" [ "$json_ok" -eq 1 ]

if old_python="$(find_non_tomllib_python)"; then
    old_help_out="$("$old_python" "$checker" --help 2>&1)" && rc=0 || rc=$?
    out="$old_help_out"
    check "python<3.11 ($old_python): --help exits 0" [ "$rc" -eq 0 ]
    check "python<3.11 ($old_python): --help prints usage" contains "$old_help_out" "--root"
    check "python<3.11 ($old_python): --help emits no traceback" [ -z "$(printf '%s' "$old_help_out" | grep 'Traceback' || true)" ]

    old_err_stdout="$scratch_dir/old-err.stdout"
    old_err_stderr="$scratch_dir/old-err.stderr"
    "$old_python" "$checker" --root "$cargo_green" >"$old_err_stdout" 2>"$old_err_stderr" && rc=0 || rc=$?
    out="$(cat "$old_err_stderr")"
    check "python<3.11 ($old_python): normal run exits 2" [ "$rc" -eq 2 ]
    check "python<3.11 ($old_python): normal run leaves stdout empty" [ ! -s "$old_err_stdout" ]
    check "python<3.11 ($old_python): normal run hints Python 3.11+ on stderr" contains "$out" "3.11"
    check "python<3.11 ($old_python): normal run mentions tomllib on stderr" contains "$out" "tomllib"
    check "python<3.11 ($old_python): normal run emits no traceback" [ -z "$(grep 'Traceback' "$old_err_stderr" || true)" ]

    old_json_stdout="$scratch_dir/old-json.stdout"
    old_json_stderr="$scratch_dir/old-json.stderr"
    "$old_python" "$checker" --root "$cargo_green" --json >"$old_json_stdout" 2>"$old_json_stderr" && rc=0 || rc=$?
    out="$(cat "$old_json_stdout")"
    check "python<3.11 ($old_python): --json exits 2" [ "$rc" -eq 2 ]
    check "python<3.11 ($old_python): --json leaves stderr empty" [ ! -s "$old_json_stderr" ]
    json_ok=0
    "$python_bin" -c '
import json, sys
data = json.load(open(sys.argv[1], encoding="utf-8"))
assert data["ok"] is False
assert len(data["violations"]) == 1
item = data["violations"][0]
assert item["code"] == "unsupported_python"
assert 1 <= len(item["summary"]) <= 120
assert "3.11" in item["remediation_hint"]
assert item["cause"]
assert item["retryable"] is False
' "$old_json_stdout" && json_ok=1 || json_ok=0
    check "python<3.11 ($old_python): --json emits one valid PROG-012 JSON error object" [ "$json_ok" -eq 1 ]

    old_bad_stdout="$scratch_dir/old-bad.stdout"
    old_bad_stderr="$scratch_dir/old-bad.stderr"
    "$old_python" "$checker" --json --nope >"$old_bad_stdout" 2>"$old_bad_stderr" && rc=0 || rc=$?
    out="$(cat "$old_bad_stdout")"
    check "python<3.11 ($old_python): --json --nope exits 2" [ "$rc" -eq 2 ]
    check "python<3.11 ($old_python): --json --nope emits invalid_arguments JSON" contains "$out" '"invalid_arguments"'
else
    echo "skip  python<3.11 real interpreter check (no Python lacking tomllib on PATH)"
fi

if [ "$failure_count" -ne 0 ]; then
    echo "FAILED: $failure_count check(s) failed." >&2
    exit 1
fi
echo "ALL CHECKS PASSED."
