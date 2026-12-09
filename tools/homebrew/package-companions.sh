#!/bin/bash
set -euo pipefail
# Packs the five optional companions into Apple Silicon release tarballs and renders their
# Homebrew formulas, so `brew install OwO-Workshop/owo/<name>` needs no Rust toolchain.
# Usage: package-companions.sh --version X.Y.Z --out DIR [--bin-dir DIR]
# Without --bin-dir it builds owo-monitor, control-panel, and owo-harness-mcp for aarch64-apple-darwin first.

script_dir="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
repo_root="$(CDPATH='' cd -- "$script_dir/../.." && pwd)"
target="aarch64-apple-darwin"

die() {
    printf 'package-companions: %s\n' "$1" >&2
    exit 1
}

version=""
out=""
bin_dir=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        --version) version="${2:?--version needs a value}"; shift 2 ;;
        --out) out="${2:?--out needs a value}"; shift 2 ;;
        --bin-dir) bin_dir="${2:?--bin-dir needs a value}"; shift 2 ;;
        *) die "unknown argument: $1" ;;
    esac
done

printf '%s\n' "$version" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+$' || die "--version must be X.Y.Z with no leading v, got '$version'"
[ -n "$out" ] || die "--out is required"
command -v ruby >/dev/null || die "ruby is needed to check the rendered formulas"
if [ -e "$out" ] && [ -n "$(ls -A "$out")" ]; then
    die "--out must be empty or missing (remove it to re-run): $out"
fi
mkdir -p "$out/Formula"
out="$(CDPATH='' cd -- "$out" && pwd)"

if [ -z "$bin_dir" ]; then
    bin_dir="$out/build/$target/release"
    for crate in monitor control-panel mcp; do
        RUSTFLAGS="${RUSTFLAGS:-} -C target-cpu=apple-m1" CARGO_TARGET_DIR="$out/build" \
            cargo build --manifest-path "$repo_root/tools/$crate/Cargo.toml" --release --locked --target "$target"
    done
fi
for binary in owo-monitor control-panel owo-harness-mcp; do
    [ -x "$bin_dir/$binary" ] || die "no executable $binary in $bin_dir"
done

stage="$out/stage"

# Stages one companion's files under $stage/<name>-<version>/; Homebrew unpacks into that folder.
stage_companion() {
    local dest="$stage/$1-$version"
    mkdir -p "$dest"
    case "$1" in
        owo-monitor)
            mkdir -p "$dest/libexec"
            cp "$bin_dir/owo-monitor" "$dest/libexec/"
            ;;
        control-panel)
            mkdir -p "$dest/libexec" "$dest/share/owo/components" "$dest/share/owo/schemas/v1"
            cp "$bin_dir/control-panel" "$dest/libexec/"
            cp -R "$repo_root/tools/control-panel/web" "$dest/web"
            rm -rf "$dest/web/test"
            cp "$repo_root/share/owo/components/harness.json" "$dest/share/owo/components/harness.json"
            cp "$repo_root/.owo-spec/schemas/v1/harness.schema.json" "$dest/share/owo/schemas/v1/harness.schema.json"
            ;;
        owo-harness-mcp)
            mkdir -p "$dest/libexec"
            cp "$bin_dir/owo-harness-mcp" "$dest/libexec/"
            ;;
        owo-statusline)
            mkdir -p "$dest/libexec"
            cp "$repo_root/tools/statusline/statusline.py" "$dest/libexec/"
            cp "$repo_root/tools/statusline/README.md" "$dest/"
            ;;
        owo-harness-macros)
            cp -R "$repo_root/tools/macros" "$dest/macros"
            rm -f "$dest/macros/test.sh"
            mkdir -p "$dest/lib"
            cp "$repo_root/tools/lib/owo-home.sh" "$repo_root/tools/lib/owo-mux.sh" "$dest/lib/"
            ;;
    esac
    cp "$repo_root/LICENSE" "$dest/"
}

for name in owo-monitor control-panel owo-harness-mcp owo-statusline owo-harness-macros; do
    stage_companion "$name"
    tarball="$name-$version-$target.tar.gz"
    COPYFILE_DISABLE=1 tar -czf "$out/$tarball" -C "$stage" "$name-$version"
    sha="$(shasum -a 256 "$out/$tarball" | cut -d' ' -f1)"
    sed -e "s/{{VERSION}}/$version/g" -e "s/{{SHA256}}/$sha/g" \
        "$script_dir/formula/$name.rb.tmpl" > "$out/Formula/$name.rb"
    ruby -c "$out/Formula/$name.rb" >/dev/null || die "rendered Formula/$name.rb is not valid Ruby"
done
(
    cd "$out"
    tarballs=()
    while IFS= read -r f; do
        [ -n "$f" ] && tarballs+=("$f")
    done < <(find . -maxdepth 1 -type f -name '*.tar.gz' -print | sed 's|^\./||' | LC_ALL=C sort)
    shasum -a 256 -- "${tarballs[@]}" > SHA256SUMS.txt
)
rm -rf "$stage"

printf 'Packed %s companions into %s\n' "$version" "$out"
