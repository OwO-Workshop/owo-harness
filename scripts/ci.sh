#!/bin/bash
set -euo pipefail
# Single CI entry point for owo-harness (PROG-084).
# Run locally or in GitHub Actions: bash scripts/ci.sh [--check|--fix]

script_dir="$(cd "$(dirname "$0")" && pwd)"
repo_root="$(cd "$script_dir/.." && pwd)"

usage() {
    cat <<'EOF'
Usage: bash scripts/ci.sh [--check | --fix | --check-python [FILE...]]

Modes:
  --check (default)         Run all syntax, lint, unit/integration, clippy, and privacy checks.
  --fix                     Apply safe Clippy auto-fixes on Rust crates, then run --check.
  --check-python [FILE...]  Run the Python AST bare-except gate on FILE... (or tracked *.py).
  -h, --help                Show this help text.
EOF
}

section() {
    printf '\n==> %s\n' "$1"
}

check_python_bare_except() {
    if ! command -v python3 >/dev/null 2>&1; then
        echo "python3 is required for the Python AST bare-except check." >&2
        exit 1
    fi
    if [ "$#" -eq 0 ]; then
        cd "$repo_root"
    fi
    python3 - "$@" <<'PY'
import ast
import subprocess
import sys

if len(sys.argv) > 1:
    files = sys.argv[1:]
else:
    raw = subprocess.check_output(["git", "ls-files", "-z", "*.py"])
    files = [entry.decode("utf-8") for entry in raw.split(b"\0") if entry]

violations = []
for path in files:
    try:
        with open(path, "r", encoding="utf-8") as fh:
            source = fh.read()
        tree = ast.parse(source, filename=path)
    except (OSError, UnicodeDecodeError, SyntaxError) as err:
        print(f"{path}: failed to parse Python file: {err}", file=sys.stderr)
        sys.exit(1)

    for node in ast.walk(tree):
        if isinstance(node, ast.ExceptHandler) and node.type is None:
            violations.append(f"{path}:{node.lineno}: bare except: is forbidden (RULE-025)")

if violations:
    for line in violations:
        print(line, file=sys.stderr)
    sys.exit(1)

print(f"Python AST bare-except check passed ({len(files)} file(s)).")
PY
}

run_shellcheck() {
    if ! command -v shellcheck >/dev/null 2>&1; then
        echo "shellcheck is required for shell linting." >&2
        exit 1
    fi
    local scripts=()
    local file
    while IFS= read -r -d '' file; do
        case "$file" in
            */test*.sh|test*.sh) continue ;;
        esac
        scripts+=("$file")
    done < <(git ls-files -z '*.sh' 'libexec/owo-sync')
    if [ "${#scripts[@]}" -gt 0 ]; then
        shellcheck -S warning "${scripts[@]}"
    fi
}

run_privacy_leak_gate() {
    local matches rc filtered filter_rc
    set +e
    # .owo-spec/ is a verbatim mirror of OwO-Workshop/owo-spec verified by check-owo-spec.yml
    matches=$(git grep -n -I -E '[c]onstdecimals9|[c]onst-decimals-harness|/[V]olumes/[A-Za-z0-9._-]+|100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.[0-9]+\.[0-9]+|/[U]sers/[A-Za-z0-9._-]+|[L]hava|[B]abylon|[c]lockwork|[B]EGIN (.* )?PRIVATE KEY|[g]hp_|[g]ho_|[s]k-ant-|[s]k-proj-' -- ':!*.lock' ':!.owo-spec')
    rc=$?
    set -e
    if [ "$rc" -gt 1 ]; then
        echo "Privacy leak gate errored with exit code $rc." >&2
        exit "$rc"
    fi
    if [ "$rc" -eq 0 ]; then
        set +e
        filtered=$(printf '%s\n' "$matches" | grep -vE '^tools/install-wizard/screens\.md:[0-9]+:[[:space:]]*/[U]sers/jd/Documents/workspace  \(default\)$')
        filter_rc=$?
        set -e
        if [ "$filter_rc" -gt 1 ]; then
            echo "Privacy leak gate filter errored with exit code $filter_rc." >&2
            exit "$filter_rc"
        fi
        if [ -n "$filtered" ]; then
            printf '%s\n' "$filtered" >&2
            echo "Privacy leak gate failed: forbidden legacy or private reference found." >&2
            exit 1
        fi
    fi
}

run_fix() {
    cd "$repo_root"
    section "Clippy auto-fix (Rust crates)"
    cargo clippy --manifest-path tools/monitor/Cargo.toml --locked --all-targets --fix --allow-dirty --allow-staged
    cargo clippy --manifest-path tools/mcp/Cargo.toml --locked --all-targets --fix --allow-dirty --allow-staged
}

run_check() {
    cd "$repo_root"
    section "Shell syntax checks"
    git ls-files -z '*.sh' | xargs -0 -n1 bash -n
    bash -n libexec/owo-sync

    section "ShellCheck (production shell scripts)"
    run_shellcheck

    section "Python AST bare-except gate"
    check_python_bare_except

    section "Override governance ratchet (ADR-0001)"
    python3 scripts/check-override-ratchet.py

    section "Override governance ratchet tests"
    bash scripts/test-override-ratchet.sh

    section "Dependency pins and single lockfile gate (PROG-030, PROG-034)"
    python3 templates/repo/check-pins-and-lockfiles.py

    section "Dependency pins and lockfile checker tests"
    bash templates/repo/test-check-pins-and-lockfiles.sh

    section "Unit graph checker tests"
    bash templates/repo/test-check-unit-graph.sh

    section "CI script regression tests"
    bash scripts/test-ci.sh

    section "Context diet tests"
    bash scripts/test-context-diet.sh

    section "Native plugin and zero-token hook tests"
    bash scripts/test-plugin.sh

    section "Secret guard tests"
    bash scripts/test-secret-guard.sh

    section "Git guard tests"
    bash scripts/test-git-guard.sh

    section "owo-sync CLI and migration tests"
    bash scripts/test-sync.sh

    section "Clean removal (uninstall.sh) tests"
    bash scripts/test-uninstall.sh

    section "OWO_HOME, OwO Mux, and OwO Log library tests"
    bash tools/lib/test-owo-home.sh
    bash tools/lib/test-owo-mux.sh
    bash tools/lib/test-owo-log.sh

    section "Aliases bash tests"
    bash -n tools/aliases/aliases.sh
    bash -c 'tmp_home="$(mktemp -d)" && trap "rm -rf -- \"$tmp_home\"" EXIT && mkdir -p "$tmp_home/.owo/global/releases/current/bin" && printf "#!/bin/sh\nexit 0\n" > "$tmp_home/.owo/global/releases/current/bin/owo" && chmod +x "$tmp_home/.owo/global/releases/current/bin/owo" && env -i HOME="$tmp_home" PATH="/usr/bin:/bin" bash -c "source tools/aliases/aliases.sh && alias caffeine | grep -q \"mux caffeine\" && alias monitor | grep -q \"harness monitor_snapshot\" && alias new-chat | grep -q \"harness new_chat\" && alias new-ticket | grep -q \"harness new_ticket\" && alias artifact | grep -q \"harness artifact\" && ! alias system-tui >/dev/null 2>&1 && test -n \"\$OWO_HOME\""'
    bash -c 'tmp_home="$(mktemp -d)" && trap "rm -rf -- \"$tmp_home\"" EXIT && env -i HOME="$tmp_home" PATH="/usr/bin:/bin" bash -c "source tools/aliases/aliases.sh && alias caffeine | grep -q \"owo-monitor\" && alias monitor | grep -q \"owo-monitor\" && alias new-chat | grep -q \"tools/macros/new-chat.sh\" && alias new-ticket | grep -q \"tools/macros/new-ticket.sh\" && alias artifact | grep -q \"tools/artifact/artifact.sh\""'

    section "OWO_HOME, OwO Mux, OwO Log, and aliases zsh tests"
    if command -v zsh >/dev/null 2>&1; then
        zsh -n tools/lib/owo-home.sh tools/lib/owo-mux.sh tools/lib/owo-log.sh tools/aliases/aliases.sh tools/aliases/aliases.zsh
        zsh tools/lib/test-owo-home.sh
        zsh tools/lib/test-owo-mux.sh
        zsh tools/lib/test-owo-log.sh
        zsh -c 'source tools/lib/owo-home.sh && test -n "$OWO_HOME"'
        zsh -c 'tmp_home="$(mktemp -d)" && trap "rm -rf -- \"$tmp_home\"" EXIT && mkdir -p "$tmp_home/.local/bin" && printf "#!/bin/sh\nexit 0\n" > "$tmp_home/.local/bin/owo" && chmod +x "$tmp_home/.local/bin/owo" && env -i HOME="$tmp_home" PATH="/usr/bin:/bin" zsh -c "source tools/aliases/aliases.sh && alias artifact | grep -q \"harness artifact\" && alias new-chat | grep -q \"harness new_chat\" && alias new-ticket | grep -q \"harness new_ticket\" && alias caffeine | grep -q \"mux caffeine\" && alias monitor | grep -q \"harness monitor_snapshot\" && ! alias system-tui >/dev/null 2>&1 && test -n \"\$OWO_HOME\""'
        zsh -c 'tmp_home="$(mktemp -d)" && trap "rm -rf -- \"$tmp_home\"" EXIT && env -i HOME="$tmp_home" PATH="/usr/bin:/bin" zsh -c "source tools/aliases/aliases.zsh && alias artifact >/dev/null && alias new-chat >/dev/null && alias new-ticket >/dev/null && alias caffeine | grep -q \"owo-monitor\" && alias monitor | grep -q \"owo-monitor\" && ! alias system-tui >/dev/null 2>&1 && test -n \"\$OWO_HOME\""'
    else
        echo "zsh not installed; skipping zsh tests."
    fi

    section "Macros and 7-harness installer tests"
    bash tools/macros/test.sh

    section "Artifact tool tests"
    bash tools/artifact/test.sh

    section "Proof runner tests"
    bash tools/proof/test.sh

    section "Ticket CLI tool tests"
    bash tools/ticket/test.sh

    section "Ticket-close tool tests"
    bash tools/ticket-close/test.sh

    section "Statusline tests"
    bash tools/statusline/test.sh

    section "Install wizard tests"
    bash tools/install-wizard/test.sh

    section "Homebrew companions packaging tests"
    bash tools/homebrew/test.sh

    section "Drop-in component manifest schema validation"
    python3 scripts/validate-component-manifest.py

    section "OwO Monitor Rust tests"
    cargo test --manifest-path tools/monitor/Cargo.toml --locked

    section "OwO Monitor Clippy"
    cargo clippy --manifest-path tools/monitor/Cargo.toml --locked --all-targets -- -D warnings

    section "OwO Harness MCP Rust tests"
    cargo test --manifest-path tools/mcp/Cargo.toml --locked

    section "OwO Harness MCP Clippy"
    cargo clippy --manifest-path tools/mcp/Cargo.toml --locked --all-targets -- -D warnings

    section "Privacy leak gate"
    run_privacy_leak_gate

    printf '\nALL CI CHECKS PASSED.\n'
}

mode="--check"
if [ "$#" -gt 0 ]; then
    mode="$1"
    shift
fi

case "$mode" in
    --check|check)
        if [ "$#" -ne 0 ]; then
            echo "Unexpected arguments for $mode: $*" >&2
            usage >&2
            exit 2
        fi
        run_check
        ;;
    --fix|fix)
        if [ "$#" -ne 0 ]; then
            echo "Unexpected arguments for $mode: $*" >&2
            usage >&2
            exit 2
        fi
        run_fix
        run_check
        ;;
    --check-python)
        check_python_bare_except "$@"
        ;;
    -h|--help)
        usage
        ;;
    *)
        echo "Unknown option: $mode" >&2
        usage >&2
        exit 2
        ;;
esac
