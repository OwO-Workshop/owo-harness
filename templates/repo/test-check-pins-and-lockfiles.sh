#!/bin/bash
set -euo pipefail
# Standalone fixture test suite for templates/repo/check-pins-and-lockfiles.py (PROG-030, PROG-034).
# Bash 3.2 compatible. Override interpreter via PYTHON=/path/to/python3.

script_dir="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
checker="$script_dir/check-pins-and-lockfiles.py"
python_bin="${PYTHON:-python3}"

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
pinned_git = { git = "https://github.com/example/repo.git", rev = "deadbeef1234" }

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

if [ "$failure_count" -ne 0 ]; then
    echo "FAILED: $failure_count check(s) failed." >&2
    exit 1
fi
echo "ALL CHECKS PASSED."
