#!/bin/bash
set -euo pipefail
# Tests for tools/homebrew/package-companions.sh, run with fake binaries so no Rust build is needed.
# Run: bash tools/homebrew/test.sh

script_dir="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
package_path="$script_dir/package-companions.sh"

scratch_folder="$(mktemp -d "${TMPDIR:-/tmp}/homebrew-test.XXXXXX")"
trap 'rm -rf "$scratch_folder"' EXIT

failure_count=0

check() {
    local description="$1"
    shift
    if "$@"; then
        echo "ok    $description"
    else
        echo "FAIL  $description"
        failure_count=$((failure_count + 1))
    fi
}

fake_bins="$scratch_folder/bins"
mkdir -p "$fake_bins"
printf '#!/bin/sh\necho owo-monitor\n' > "$fake_bins/owo-monitor"
printf '#!/bin/sh\necho control-panel\n' > "$fake_bins/control-panel"
printf '#!/bin/sh\necho owo-harness-mcp\n' > "$fake_bins/owo-harness-mcp"
chmod 755 "$fake_bins/owo-monitor" "$fake_bins/control-panel" "$fake_bins/owo-harness-mcp"

out="$scratch_folder/out"
bash "$package_path" --version 1.2.3 --out "$out" --bin-dir "$fake_bins" > "$scratch_folder/package.log"

names="owo-monitor control-panel owo-harness-mcp owo-statusline owo-harness-macros"

lists_tarball() {
    local listing
    listing="$(tar -tzf "$1")" && printf '%s\n' "$listing" | grep -qxF "$2"
}

for name in $names; do
    tarball="$out/$name-1.2.3-aarch64-apple-darwin.tar.gz"
    check "$name tarball exists" test -f "$tarball"
    formula="$out/Formula/$name.rb"
    check "$name formula rendered" test -f "$formula"
    sha="$(shasum -a 256 "$tarball" | cut -d' ' -f1)"
    check "$name formula pins the tarball's sha256" grep -qF "sha256 \"$sha\"" "$formula"
    check "$name formula points at the companions-v1.2.3 release" \
        grep -qF "releases/download/companions-v1.2.3/$name-1.2.3-aarch64-apple-darwin.tar.gz" "$formula"
    check "$name formula has no placeholders left" bash -c '! grep -q "{{" "$1"' _ "$formula"
    check "$name formula is arm64 only" grep -qF 'depends_on arch: :arm64' "$formula"
    check "$name formula needs no Rust toolchain" bash -c '! grep -q "\"rust\"" "$1"' _ "$formula"
    check "$name formula pulls in no other OwO product" bash -c '! grep -qE "depends_on \"[^\"]*owo" "$1"' _ "$formula"
    check "$name formula is valid Ruby" bash -c 'ruby -c "$1" >/dev/null' _ "$formula"
    check "$name formula installs into libexec" grep -qF "libexec.install" "$formula"
    check "$name formula has no standalone bin.install" bash -c '! grep -qE "bin\.install|\(bin/" "$1"' _ "$formula"
    check "SHA256SUMS.txt lists $name" grep -qF "$sha  $name-1.2.3-aarch64-apple-darwin.tar.gz" "$out/SHA256SUMS.txt"
done

check "SHA256SUMS.txt passes shasum -a 256 -c" bash -c 'cd "$1" && shasum -a 256 -c SHA256SUMS.txt >/dev/null' _ "$out"
check "SHA256SUMS.txt is sorted by filename" bash -c 'awk "{print \$2}" "$1/SHA256SUMS.txt" | LC_ALL=C sort -c' _ "$out"
check "legacy SHA256SUMS is not emitted" test ! -e "$out/SHA256SUMS"

check "owo-monitor tarball holds the binary under libexec" \
    lists_tarball "$out/owo-monitor-1.2.3-aarch64-apple-darwin.tar.gz" "owo-monitor-1.2.3/libexec/owo-monitor"
check "owo-monitor tarball has no bin/ entry" \
    bash -c '! tar -tzf "$1" | grep -q "/bin/"' _ "$out/owo-monitor-1.2.3-aarch64-apple-darwin.tar.gz"
check "owo-monitor formula references OwO-Workshop/owo/owo-statusline" \
    grep -qF "OwO-Workshop/owo/owo-statusline" "$out/Formula/owo-monitor.rb"
check "owo-monitor formula omits legacy OwO-Workshop/tap/owo-statusline" \
    bash -c '! grep -qF "OwO-Workshop/tap/owo-statusline" "$1"' _ "$out/Formula/owo-monitor.rb"
check "owo-harness-mcp tarball holds the binary under libexec" \
    lists_tarball "$out/owo-harness-mcp-1.2.3-aarch64-apple-darwin.tar.gz" "owo-harness-mcp-1.2.3/libexec/owo-harness-mcp"
check "owo-harness-mcp tarball has no bin/ entry" \
    bash -c '! tar -tzf "$1" | grep -q "/bin/"' _ "$out/owo-harness-mcp-1.2.3-aarch64-apple-darwin.tar.gz"
check "control-panel tarball holds the binary under libexec" \
    lists_tarball "$out/control-panel-1.2.3-aarch64-apple-darwin.tar.gz" "control-panel-1.2.3/libexec/control-panel"
check "control-panel tarball has no bin/ entry" \
    bash -c '! tar -tzf "$1" | grep -q "/bin/"' _ "$out/control-panel-1.2.3-aarch64-apple-darwin.tar.gz"
check "control-panel tarball holds the web page" \
    lists_tarball "$out/control-panel-1.2.3-aarch64-apple-darwin.tar.gz" "control-panel-1.2.3/web/index.html"
check "control-panel tarball leaves out the web tests" \
    bash -c '! tar -tzf "$1" | grep -q "/web/test"' _ "$out/control-panel-1.2.3-aarch64-apple-darwin.tar.gz"
check "control-panel tarball holds the drop-in component manifest" \
    lists_tarball "$out/control-panel-1.2.3-aarch64-apple-darwin.tar.gz" "control-panel-1.2.3/share/owo/components/harness.json"
check "control-panel tarball holds the harness config schema" \
    lists_tarball "$out/control-panel-1.2.3-aarch64-apple-darwin.tar.gz" "control-panel-1.2.3/share/owo/schemas/v1/harness.schema.json"
check "control-panel formula installs share/owo/components/harness.json" \
    grep -qF '(share/"owo/components").install "share/owo/components/harness.json"' "$out/Formula/control-panel.rb"
check "control-panel formula installs share/owo/schemas/v1/harness.schema.json" \
    grep -qF '(share/"owo/schemas/v1").install "share/owo/schemas/v1/harness.schema.json"' "$out/Formula/control-panel.rb"
check "control-panel formula caveats omit retired standalone serve command" \
    bash -c '! grep -qF "control-panel serve" "$1"' _ "$out/Formula/control-panel.rb"
check "owo-statusline tarball holds statusline.py under libexec" \
    lists_tarball "$out/owo-statusline-1.2.3-aarch64-apple-darwin.tar.gz" "owo-statusline-1.2.3/libexec/statusline.py"
check "owo-harness-macros tarball holds the macros" \
    lists_tarball "$out/owo-harness-macros-1.2.3-aarch64-apple-darwin.tar.gz" "owo-harness-macros-1.2.3/macros/new-ticket.sh"
check "owo-harness-macros tarball holds the shared lib the macros source" \
    lists_tarball "$out/owo-harness-macros-1.2.3-aarch64-apple-darwin.tar.gz" "owo-harness-macros-1.2.3/lib/owo-mux.sh"
check "owo-harness-macros tarball leaves out the macro tests" \
    bash -c '! tar -tzf "$1" | grep -q "/macros/test.sh"' _ "$out/owo-harness-macros-1.2.3-aarch64-apple-darwin.tar.gz"
check "no owo-macros formula emitted (reserved for OwO-Workshop/owo-macros cask)" \
    test ! -e "$out/Formula/owo-macros.rb"
check "no owo-macros tarball emitted" \
    test ! -e "$out/owo-macros-1.2.3-aarch64-apple-darwin.tar.gz"

macros_unpacked="$scratch_folder/macros-unpacked"
mkdir -p "$macros_unpacked"
tar -xzf "$out/owo-harness-macros-1.2.3-aarch64-apple-darwin.tar.gz" -C "$macros_unpacked"
check "packed macro-helpers.sh finds its lib" \
    bash -c 'OWO_HOME="$2" source "$1" && declare -F open_in_terminal >/dev/null' \
    _ "$macros_unpacked/owo-harness-macros-1.2.3/macros/macro-helpers.sh" "$scratch_folder/owo-home"

fails() {
    ! bash "$package_path" "$@" >/dev/null 2>&1
}
check "refuses a version with a leading v" fails --version v1.2.3 --out "$scratch_folder/bad1" --bin-dir "$fake_bins"
check "refuses a non-semver version" fails --version 1.2 --out "$scratch_folder/bad2" --bin-dir "$fake_bins"
check "refuses a missing --out" fails --version 1.2.3 --bin-dir "$fake_bins"
check "refuses an unknown argument" fails --version 1.2.3 --out "$scratch_folder/bad3" --bogus
check "refuses a bin dir without the binaries" fails --version 1.2.3 --out "$scratch_folder/bad4" --bin-dir "$scratch_folder"
check "refuses a non-empty out dir" fails --version 1.2.3 --out "$out" --bin-dir "$fake_bins"

if [ "$failure_count" -ne 0 ]; then
    echo "$failure_count check(s) failed"
    exit 1
fi
echo "all checks passed"
