#!/bin/bash
set -euo pipefail
# The checks for artifact.sh - run it with: bash tools/artifact/test.sh
# Every run gets a throwaway HOME and a fake opener, so no browser opens and the real $OWO_HOME is never touched

script_path="$(cd "$(dirname "$0")" && pwd)/artifact.sh"
scratch_folder="$(mktemp -d)"
trap 'rm -rf "$scratch_folder"' EXIT

fake_home="$scratch_folder/home"
artifact_folder="$fake_home/.owo/artifacts"
opened_record="$scratch_folder/opened"
fake_bin="$scratch_folder/bin"
mkdir -p "$fake_home" "$fake_bin"

# The fake opener writes down what it was asked to open, in place of a browser
printf '#!/bin/bash\nprintf "%%s\\n" "$1" >> "%s"\n' "$opened_record" > "$fake_bin/fake-opener"
# The fake scp serves files and folders from $scratch_folder/remotes/<host>/<relpath>
# Mirrors real OpenSSH scp: strict flags, scp -r follows symlinks (cp -RL), non-recursive
# rejects directories, and special test hostnames simulate OpenSSH 8.x/9.x error strings.
cat > "$fake_bin/scp" <<EOF
#!/bin/bash
set -euo pipefail
recursive=0
while [ "\$#" -gt 0 ]; do
    case "\$1" in
        --) shift; break ;;
        -r | -rq | -qr) recursive=1; shift ;;
        -q) shift ;;
        -*) echo "scp: unknown option: \$1" >&2; exit 2 ;;
        *) break ;;
    esac
done
[ "\$#" -eq 2 ] || { echo "scp: expected src and dst" >&2; exit 2; }
src="\$1"
dst="\$2"
host="\${src%%:*}"
rel="\${src#*:}"
if [ "\$host" = "deniedbox" ]; then
    echo "scp: \$rel: Permission denied" >&2
    exit 1
fi
if [ "\$host" = "deniedhtmlbox" ] && [ "\$rel" = ".owo/artifacts/latest.html" ]; then
    echo "scp: \$rel: Permission denied" >&2
    exit 1
fi
if [ "\$host" = "legacyscpbox" ]; then
    case "\$rel" in
        */.)
            echo "error: unexpected filename: ." >&2
            exit 1
            ;;
    esac
fi
copy_contents=0
rel_clean="\$rel"
case "\$rel" in
    */.)
        copy_contents=1
        rel_clean="\${rel%/.}"
        ;;
esac
target="$scratch_folder/remotes/\$host/\$rel_clean"
if [ "\$recursive" -eq 1 ]; then
    if [ -d "\$target" ]; then
        if [ "\$copy_contents" -eq 1 ]; then
            mkdir -p -- "\$dst"
            for item in "\$target"/* "\$target"/.[!.]* "\$target"/..?*; do
                [ -e "\$item" ] || [ -L "\$item" ] || continue
                cp -RL -- "\$item" "\$dst/"
            done
        else
            cp -RL -- "\$target" "\$dst"
        fi
        exit 0
    fi
    if [ -e "\$target" ] || [ -L "\$target" ]; then
        echo "scp: \$rel: Not a directory" >&2
        exit 1
    fi
    if [ "\$host" = "sftp9box" ]; then
        echo "scp: \$rel: No such file" >&2
    else
        echo "scp: \$rel: No such file or directory" >&2
    fi
    exit 1
fi
if [ -d "\$target" ]; then
    echo "scp: \$rel: not a regular file" >&2
    exit 1
fi
if [ -f "\$target" ]; then
    cp -- "\$target" "\$dst"
    exit 0
fi
if [ "\$host" = "sftp9box" ]; then
    echo "scp: \$rel: No such file" >&2
else
    echo "scp: \$rel: No such file or directory" >&2
fi
exit 1
EOF
chmod +x "$fake_bin/fake-opener" "$fake_bin/scp"

failure_count=0

# Prints ok or FAIL for one check, and counts the failures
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

# env -i keeps this machine's own SSH and editor variables out, so each run sees only the session we give it
clean_sys_path="/usr/bin:/bin"
run_local() {
    env -i HOME="$fake_home" PATH="$fake_bin:$clean_sys_path" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" bash "$script_path" "$@" 2>&1
}
run_remote() {
    env -i HOME="$fake_home" PATH="$fake_bin:$clean_sys_path" SSH_CONNECTION='10.0.0.2 50000 10.0.0.1 22' ARTIFACT_SSH_HOST=devbox ARTIFACT_OPENER="$fake_bin/fake-opener" bash "$script_path" "$@" 2>&1
}
contains() { printf '%s' "$1" | grep -qF -- "$2"; }
nothing_opened() { [ ! -s "$opened_record" ]; }
last_log_line() { tail -n 1 "$artifact_folder/log.tsv"; }

echo '<html><body>audit</body></html>' > "$scratch_folder/page.html"

# Nothing opened yet - there's nothing to reopen
set +e
output="$(run_local)"; exit_code=$?
set -e
check "empty log exits 1 with a message" [ "$exit_code" -eq 1 ]
check "empty log says how to open one" contains "$output" "no artifacts yet"

# Local file - stored in a per-artifact subfolder under a short safe name, logged, opened, and latest pointers updated
output="$(run_local open "Audit Report: Q4!" "$scratch_folder/page.html")"
check "local file prints the block" contains "$output" "📄 Artifact - Audit Report: Q4!"
check "local file stored under subfolder index.html" cmp -s "$scratch_folder/page.html" "$artifact_folder/audit-report-q4/index.html"
check "local file does not create legacy flat html" [ ! -e "$artifact_folder/audit-report-q4.html" ]
check "local file opened from the stable subfolder" [ "$(cat "$opened_record")" = "$artifact_folder/audit-report-q4/index.html" ]
check "local file logged" contains "$(last_log_line)" "	Audit Report: Q4!	$artifact_folder/audit-report-q4/index.html"
check "latest points at subfolder slug" [ "$(readlink "$artifact_folder/latest")" = "audit-report-q4" ]
check "latest.html points at subfolder index.html" [ "$(readlink "$artifact_folder/latest.html")" = "audit-report-q4/index.html" ]

# Local URL - opened as given, logged as URL, and records index.md inside its subfolder without moving latest pointers
rm -f "$opened_record"
output="$(run_local open "Design doc" "https://example.com/doc?id=1&tab=2")"
check "url opened as given" [ "$(cat "$opened_record")" = "https://example.com/doc?id=1&tab=2" ]
check "url logged" contains "$(last_log_line)" "	Design doc	https://example.com/doc?id=1&tab=2"
check "url prints the block with the url" contains "$output" "   https://example.com/doc?id=1&tab=2"
check "url writes subfolder index.md" [ -f "$artifact_folder/design-doc/index.md" ]
check "url index.md has title heading" grep -qF "# Design doc" "$artifact_folder/design-doc/index.md"
check "url index.md has UTC timestamp" grep -qE '20[0-9]{2}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z' "$artifact_folder/design-doc/index.md"
check "url index.md has clickable markdown link" grep -qF "[Design doc](https://example.com/doc?id=1&tab=2)" "$artifact_folder/design-doc/index.md"
check "url leaves latest pointer unchanged" [ "$(readlink "$artifact_folder/latest")" = "audit-report-q4" ]
check "url leaves latest.html pointer unchanged" [ "$(readlink "$artifact_folder/latest.html")" = "audit-report-q4/index.html" ]

# Remote URL - writes index.md, prints the block with the URL, and launches nothing on the server
rm -f "$opened_record"
output="$(run_remote open "Remote doc" "https://example.com/remote")"
check "remote url launches nothing" nothing_opened
check "remote url prints the block" [ "$output" = "$(printf '📄 Artifact - Remote doc\n   https://example.com/remote')" ]
check "remote url writes subfolder index.md" grep -qF "[Remote doc](https://example.com/remote)" "$artifact_folder/remote-doc/index.md"

# Remote URL in a remote editor's terminal - its BROWSER helper opens it on the laptop
env -i HOME="$fake_home" PATH="$fake_bin:$PATH" SSH_CONNECTION='10.0.0.2 50000 10.0.0.1 22' VSCODE_IPC_HOOK_CLI=/tmp/fake.sock BROWSER="$fake_bin/fake-opener" bash "$script_path" open "Editor doc" "https://example.com/editor" > /dev/null 2>&1
check "remote editor url goes to its BROWSER" [ "$(cat "$opened_record")" = "https://example.com/editor" ]
rm -f "$opened_record"

# Remote file - the block with the short pull command, nothing launched, latest & latest.html point at it
output="$(run_remote open "Remote page" "$scratch_folder/page.html")"
check "remote file launches nothing" nothing_opened
check "remote file prints the pull command" [ "$output" = "$(printf '📄 Artifact - Remote page\n   artifact pull devbox')" ]
check "remote file moves latest without dereferencing prior symlink" [ "$(readlink "$artifact_folder/latest")" = "remote-page" ]
check "remote file does not create nested link inside prior artifact dir" [ ! -e "$artifact_folder/audit-report-q4/remote-page" ]
check "remote file moves latest.html" [ "$(readlink "$artifact_folder/latest.html")" = "remote-page/index.html" ]

# Reopen - list numbers the newest first, a number and no argument both reopen
output="$(run_local list)"
check "list puts the newest first" contains "$(printf '%s' "$output" | head -n 1)" " 1  "
check "list names the newest" contains "$(printf '%s' "$output" | head -n 1)" "Remote page"
rm -f "$opened_record"
run_local 4 > /dev/null
check "a number reopens that one" [ "$(cat "$opened_record")" = "https://example.com/doc?id=1&tab=2" ]
rm -f "$opened_record"
run_local > /dev/null
check "no argument reopens the latest" [ "$(cat "$opened_record")" = "$artifact_folder/remote-page/index.html" ]
check "reopening adds no log line" [ "$(wc -l < "$artifact_folder/log.tsv" | tr -d ' ')" -eq 5 ]

# The same title again is an update - overwrites content in place and list shows it once
echo '<html><body>audit v2</body></html>' > "$scratch_folder/page-v2.html"
run_local open "Audit Report: Q4!" "$scratch_folder/page-v2.html" > /dev/null
check "an update keeps one entry in list" [ "$(run_local list | grep -c 'Audit Report')" -eq 1 ]
check "single-file update overwrites stored index.html" grep -qF "audit v2" "$artifact_folder/audit-report-q4/index.html"

# Rejecting a strict_csp-violating single-HTML v2 update preserves v1 intact
printf '<html><script src="https://cdn.example.com/bad.js"></script></html>\n' > "$scratch_folder/page-bad.html"
set +e
run_local open "Audit Report: Q4!" "$scratch_folder/page-bad.html" > /dev/null 2>&1
v2_bad_rc=$?
set -e
check "strict_csp-violating v2 update exits non-zero" [ "$v2_bad_rc" -ne 0 ]
check "strict_csp-violating v2 update preserves v1 content" grep -qF "audit v2" "$artifact_folder/audit-report-q4/index.html"

# In-place single HTML re-open (source is already $ARTIFACT_FOLDER/<slug>/index.html) succeeds without clobbering
run_local open "Audit Report: Q4!" "$artifact_folder/audit-report-q4/index.html" > /dev/null
check "in-place single HTML open preserves file" cmp -s "$scratch_folder/page-v2.html" "$artifact_folder/audit-report-q4/index.html"

# Hosted URL with the same title as an existing local HTML artifact writes index.md without breaking index.html or latest
run_local open "Audit Report: Q4!" "https://example.com/audit-q4" > /dev/null
check "colliding URL writes index.md alongside existing index.html" grep -qF "[Audit Report: Q4!](https://example.com/audit-q4)" "$artifact_folder/audit-report-q4/index.md"
check "colliding URL preserves existing local index.html" grep -qF "audit v2" "$artifact_folder/audit-report-q4/index.html"
check "colliding URL keeps latest.html pointing at existing file" [ -f "$artifact_folder/$(readlink "$artifact_folder/latest.html")" ]

# Hosted URL title with brackets escapes Markdown link syntax, and control/whitespace URLs fail closed
run_local open "[critical] Release Notes" "https://en.wikipedia.org/wiki/Foo_(bar)" > /dev/null
check "hosted URL escapes brackets and wraps paren URL in index.md" grep -qF '[\[critical\] Release Notes](<https://en.wikipedia.org/wiki/Foo_(bar)>)' "$artifact_folder/critical-release-notes/index.md"
log_lines_before="$(wc -l < "$artifact_folder/log.tsv" | tr -d ' ')"
set +e
bad_url_out="$(run_local open "Bad URL" "$(printf 'https://example.com/a\n2027-01-01T00:00:00Z\tForged\t/tmp/x')")"
bad_url_rc=$?
set -e
check "URL with newline fails closed" [ "$bad_url_rc" -ne 0 ]
check "URL with newline explains invalid URL" contains "$bad_url_out" "invalid URL"
check "URL with newline adds no log.tsv lines" [ "$(wc -l < "$artifact_folder/log.tsv" | tr -d ' ')" -eq "$log_lines_before" ]

# Legacy flat HTML entry already in log.tsv can still be reopened cleanly
echo '<html><body>legacy flat</body></html>' > "$artifact_folder/legacy-flat.html"
printf '2026-01-01T00:00:00Z\tLegacy Flat\t%s\n' "$artifact_folder/legacy-flat.html" >> "$artifact_folder/log.tsv"
rm -f "$opened_record"
run_local 1 > /dev/null
check "legacy flat log.tsv entry reopens cleanly" [ "$(cat "$opened_record")" = "$artifact_folder/legacy-flat.html" ]
check "legacy flat reopen updates latest.html" [ "$(readlink "$artifact_folder/latest.html")" = "legacy-flat.html" ]
check "legacy flat reopen clears stale latest dir pointer" [ ! -e "$artifact_folder/latest" ] && [ ! -L "$artifact_folder/latest" ]

# Directory bundle - multi-asset HTML + CSS + JS + images stored under subfolder and opened cleanly
rich_bundle="$scratch_folder/rich-bundle"
mkdir -p "$rich_bundle/css" "$rich_bundle/js" "$rich_bundle/assets"
cat > "$rich_bundle/index.html" <<'EOF'
<!doctype html>
<html>
<head>
  <link rel="stylesheet" href="./css/style.css">
  <script src="./js/app.js"></script>
</head>
<body>
  <img src="assets/logo.png" alt="logo">
  <a href="https://example.com/docs">Docs</a>
</body>
</html>
EOF
cat > "$rich_bundle/css/style.css" <<'EOF'
@import "./tokens.css";
body { background: url("../assets/logo.png"); }
EOF
printf ':root { --ink: #111; }\n' > "$rich_bundle/css/tokens.css"
printf '// https://example.com/comment-only\nconsole.log("ok");\n' > "$rich_bundle/js/app.js"
printf 'PNGDATA-1234' > "$rich_bundle/assets/logo.png"

rm -f "$opened_record"
output="$(run_local open "Rich Bundle" "$rich_bundle/")"
check "bundle open prints canonical block" contains "$output" "📄 Artifact - Rich Bundle"
check "bundle copies index.html" cmp -s "$rich_bundle/index.html" "$artifact_folder/rich-bundle/index.html"
check "bundle copies css/style.css" cmp -s "$rich_bundle/css/style.css" "$artifact_folder/rich-bundle/css/style.css"
check "bundle copies css/tokens.css" cmp -s "$rich_bundle/css/tokens.css" "$artifact_folder/rich-bundle/css/tokens.css"
check "bundle copies js/app.js" cmp -s "$rich_bundle/js/app.js" "$artifact_folder/rich-bundle/js/app.js"
check "bundle copies binary assets/logo.png" cmp -s "$rich_bundle/assets/logo.png" "$artifact_folder/rich-bundle/assets/logo.png"
check "bundle opens stored index.html" [ "$(cat "$opened_record")" = "$artifact_folder/rich-bundle/index.html" ]
check "bundle logged as stored index.html" contains "$(last_log_line)" "	Rich Bundle	$artifact_folder/rich-bundle/index.html"
check "bundle sets latest pointer to slug" [ "$(readlink "$artifact_folder/latest")" = "rich-bundle" ]
check "bundle sets latest.html pointer to slug/index.html" [ "$(readlink "$artifact_folder/latest.html")" = "rich-bundle/index.html" ]

# Opening an already-stored bundle directory in place succeeds without deleting itself
printf ':root { --ink: #222; }\n' > "$artifact_folder/rich-bundle/css/tokens.css"
run_local open "Rich Bundle" "$artifact_folder/rich-bundle" > /dev/null
check "in-place bundle open preserves modified tokens.css" grep -qF "#222" "$artifact_folder/rich-bundle/css/tokens.css"
check "in-place bundle open preserves assets/logo.png" cmp -s "$rich_bundle/assets/logo.png" "$artifact_folder/rich-bundle/assets/logo.png"

# Read-only 0555/0444 source bundle installs with owner-writable permissions and updates cleanly
ro_bundle="$scratch_folder/ro-bundle"
mkdir -p "$ro_bundle"
printf '<html><body>ro v1</body></html>\n' > "$ro_bundle/index.html"
chmod 0444 "$ro_bundle/index.html"
chmod 0555 "$ro_bundle"
run_local open "Read Only Bundle" "$ro_bundle" > /dev/null
check "read-only bundle installs writable destination" [ -w "$artifact_folder/read-only-bundle" ] && [ -w "$artifact_folder/read-only-bundle/index.html" ]
run_local open "Read Only Bundle" "$scratch_folder/page.html" > /dev/null
check "read-only bundle can be updated afterwards" cmp -s "$scratch_folder/page.html" "$artifact_folder/read-only-bundle/index.html"
chmod 0755 "$ro_bundle" && chmod 0644 "$ro_bundle/index.html"

# Concurrent same-slug opens never nest bundle/ inside destination directory
for _ in 1 2 3 4; do
    run_local open "Concurrent Slug" "$rich_bundle" > /dev/null &
done
wait
check "concurrent opens install index.html cleanly" [ -f "$artifact_folder/concurrent-slug/index.html" ]
check "concurrent opens never nest bundle/ inside dest_dir" [ ! -e "$artifact_folder/concurrent-slug/bundle" ]

# Updating a bundle atomically replaces old assets with the new bundle
rich_bundle_v2="$scratch_folder/rich-bundle-v2"
mkdir -p "$rich_bundle_v2/assets"
printf '<html><body>v2</body></html>\n' > "$rich_bundle_v2/index.html"
printf 'NEW-ASSET' > "$rich_bundle_v2/assets/new.txt"
run_local open "Rich Bundle" "$rich_bundle_v2" > /dev/null
check "bundle update installs new index.html" grep -qF "v2" "$artifact_folder/rich-bundle/index.html"
check "bundle update removes stale files from prior version" [ ! -e "$artifact_folder/rich-bundle/js/app.js" ]
check "bundle update keeps single list entry" [ "$(run_local list | grep -c 'Rich Bundle')" -eq 1 ]

# Bundle counterexamples: missing index.html, dir index.html, symlinks, FIFO, find-operator dir '!',
# ancestor containment, and strict_csp across bundled HTML/CSS/SVG/non-UTF-8
# All must fail closed with exit 1, launch nothing, add no log line, AND leave existing rich-bundle untouched
rm -f "$opened_record"
rich_log_before="$(wc -l < "$artifact_folder/log.tsv" | tr -d ' ')"
no_index_dir="$scratch_folder/no-index-dir"
mkdir -p "$no_index_dir"
printf 'body {}\n' > "$no_index_dir/style.css"
set +e
no_index_out="$(run_local open "Rich Bundle" "$no_index_dir")"
no_index_rc=$?
set -e
check "bundle missing index.html exits non-zero" [ "$no_index_rc" -ne 0 ]
check "bundle missing index.html explains why" contains "$no_index_out" "index.html"
check "bundle missing index.html leaves existing bundle intact" grep -qF "v2" "$artifact_folder/rich-bundle/index.html"
check "bundle missing index.html launches nothing" nothing_opened
check "bundle missing index.html adds no log line" [ "$(wc -l < "$artifact_folder/log.tsv" | tr -d ' ')" -eq "$rich_log_before" ]

dir_index_bundle="$scratch_folder/dir-index-bundle"
mkdir -p "$dir_index_bundle/index.html"
set +e
dir_index_out="$(run_local open "Rich Bundle" "$dir_index_bundle")"
dir_index_rc=$?
set -e
check "bundle with directory index.html exits non-zero" [ "$dir_index_rc" -ne 0 ]
check "bundle with directory index.html explains why" contains "$dir_index_out" "index.html"

escape_dir="$scratch_folder/escape-dir"
mkdir -p "$escape_dir/assets"
printf '<html><body>ok</body></html>\n' > "$escape_dir/index.html"
printf 'SECRET-OUTSIDE\n' > "$scratch_folder/outside-secret.txt"
ln -s "$scratch_folder/outside-secret.txt" "$escape_dir/assets/leak.txt"
set +e
escape_out="$(run_local open "Rich Bundle" "$escape_dir")"
escape_rc=$?
set -e
check "bundle with escaping symlink exits non-zero" [ "$escape_rc" -ne 0 ]
check "bundle with escaping symlink explains refusal" contains "$escape_out" "symlink"
check "bundle with escaping symlink leaves existing bundle intact" [ ! -e "$artifact_folder/rich-bundle/assets/leak.txt" ]

dir_sym_bundle="$scratch_folder/dir-sym-bundle"
mkdir -p "$dir_sym_bundle"
printf '<html><body>ok</body></html>\n' > "$dir_sym_bundle/index.html"
ln -s "$scratch_folder" "$dir_sym_bundle/linked-dir"
set +e
dir_sym_out="$(run_local open "Rich Bundle" "$dir_sym_bundle")"
dir_sym_rc=$?
set -e
check "bundle with directory symlink exits non-zero" [ "$dir_sym_rc" -ne 0 ]
check "bundle with directory symlink explains refusal" contains "$dir_sym_out" "symlink"

fifo_bundle="$scratch_folder/fifo-bundle"
mkdir -p "$fifo_bundle"
printf '<html><body>ok</body></html>\n' > "$fifo_bundle/index.html"
mkfifo "$fifo_bundle/stream.fifo"
set +e
fifo_out="$(run_local open "Rich Bundle" "$fifo_bundle")"
fifo_rc=$?
set -e
check "bundle with FIFO non-regular file exits non-zero" [ "$fifo_rc" -ne 0 ]
check "bundle with FIFO explains non-regular refusal" contains "$fifo_out" "non-regular"

sym_root="$scratch_folder/sym-root"
ln -s "$rich_bundle" "$sym_root"
set +e
sym_root_out="$(run_local open "Rich Bundle" "$sym_root/")"
sym_root_rc=$?
set -e
check "symlinked bundle root (with trailing slash) exits non-zero" [ "$sym_root_rc" -ne 0 ]
check "symlinked bundle root explains refusal" contains "$sym_root_out" "symlink"
set +e
sym_root_dot_out="$(run_local open "Rich Bundle" "$sym_root/.")"
sym_root_dot_rc=$?
set -e
check "symlinked bundle root (with trailing /.) exits non-zero" [ "$sym_root_dot_rc" -ne 0 ]
check "symlinked bundle root /. explains refusal" contains "$sym_root_dot_out" "symlink"

# Relative directory named '!' (find expression operator) is still validated fail-closed
bang_work="$scratch_folder/bang-work"
mkdir -p "$bang_work/!"
printf '<html><script src="https://cdn.example.com/evil.js"></script></html>\n' > "$bang_work/!/index.html"
set +e
bang_out="$(cd "$bang_work" && run_local open "Rich Bundle" "!")"
bang_rc=$?
set -e
check "relative bundle dir named '!' fails closed on strict_csp" [ "$bang_rc" -ne 0 ]
check "relative bundle dir named '!' mentions strict_csp" contains "$bang_out" "strict_csp"

# Ancestor directory containing ARTIFACT_FOLDER is refused before copying
printf '<html><body>root</body></html>\n' > "$fake_home/.owo/index.html"
set +e
anc_out="$(run_local open "Rich Bundle" "$fake_home/.owo")"
anc_rc=$?
set -e
check "ancestor directory containing artifact storage exits non-zero" [ "$anc_rc" -ne 0 ]
check "ancestor containment explains refusal" contains "$anc_out" "contains artifact storage"
rm -f "$fake_home/.owo/index.html"

sym_index_dir="$scratch_folder/sym-index-dir"
mkdir -p "$sym_index_dir"
ln -s "$scratch_folder/page.html" "$sym_index_dir/index.html"
set +e
sym_index_out="$(run_local open "Rich Bundle" "$sym_index_dir")"
sym_index_rc=$?
set -e
check "bundle with symlinked index.html exits non-zero" [ "$sym_index_rc" -ne 0 ]
check "bundle with symlinked index.html explains refusal" contains "$sym_index_out" "index.html"

bad_css_bundle="$scratch_folder/bad-css-bundle"
mkdir -p "$bad_css_bundle/css"
printf '<html><head><link rel="stylesheet" href="./css/style.css"></head><body>ok</body></html>\n' > "$bad_css_bundle/index.html"
printf '@import url("https://cdn.example.com/app.css");\n' > "$bad_css_bundle/css/style.css"
set +e
bad_css_out="$(run_local open "Rich Bundle" "$bad_css_bundle")"
bad_css_rc=$?
set -e
check "bundle with external CSS @import violates strict_csp" [ "$bad_css_rc" -ne 0 ]
check "bundle external CSS explains strict_csp" contains "$bad_css_out" "strict_csp"
check "bundle external CSS leaves existing bundle intact" grep -qF "v2" "$artifact_folder/rich-bundle/index.html"

bad_html_bundle="$scratch_folder/bad-html-bundle"
mkdir -p "$bad_html_bundle/sub"
printf '<html><head><base href="https://cdn.example.com/"></head><body>ok</body></html>\n' > "$bad_html_bundle/index.html"
set +e
bad_base_out="$(run_local open "Rich Bundle" "$bad_html_bundle")"
bad_base_rc=$?
set -e
check "bundle with <base href=https://...> violates strict_csp" [ "$bad_base_rc" -ne 0 ]
check "bundle <base href> explains strict_csp" contains "$bad_base_out" "strict_csp"

printf '<html><body>ok</body></html>\n' > "$bad_html_bundle/index.html"
printf '\xff<script src="https://cdn.example.com/app.js"></script>\n' > "$bad_html_bundle/sub/frame.htm"
set +e
bad_sub_out="$(env -i LC_ALL=en_US.UTF-8 HOME="$fake_home" PATH="$fake_bin:$clean_sys_path" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" bash "$script_path" open "Rich Bundle" "$bad_html_bundle" 2>&1)"
bad_sub_rc=$?
set -e
check "bundle nested .htm with non-UTF-8 prefix byte violates strict_csp under UTF-8 locale" [ "$bad_sub_rc" -ne 0 ]
check "bundle nested .htm explains strict_csp" contains "$bad_sub_out" "strict_csp"

bad_svg_bundle="$scratch_folder/bad-svg-bundle"
mkdir -p "$bad_svg_bundle/assets"
printf '<html><body><img src="./assets/fig.svg"></body></html>\n' > "$bad_svg_bundle/index.html"
printf '<svg xmlns="http://www.w3.org/2000/svg"><image href="https://cdn.example.com/x.png"/></svg>\n' > "$bad_svg_bundle/assets/fig.svg"
set +e
bad_svg_out="$(run_local open "Rich Bundle" "$bad_svg_bundle")"
bad_svg_rc=$?
set -e
check "bundle .svg with external <image href> violates strict_csp" [ "$bad_svg_rc" -ne 0 ]
check "bundle .svg explains strict_csp" contains "$bad_svg_out" "strict_csp"

bad_css_url_bundle="$scratch_folder/bad-css-url-bundle"
mkdir -p "$bad_css_url_bundle"
printf '<html><body>ok</body></html>\n' > "$bad_css_url_bundle/index.html"
printf 'body { background: url("//cdn.example.com/bg.png"); }\n' > "$bad_css_url_bundle/THEME.CSS"
set +e
bad_css_url_out="$(run_local open "Rich Bundle" "$bad_css_url_bundle")"
bad_css_url_rc=$?
set -e
check "bundle with uppercase .CSS protocol-relative url() violates strict_csp" [ "$bad_css_url_rc" -ne 0 ]
check "bundle uppercase .CSS explains strict_csp" contains "$bad_css_url_out" "strict_csp"

# With strict_csp=false, external CSS bundle is permitted
rm -f "$opened_record"
env -i HOME="$fake_home" PATH="$fake_bin:$clean_sys_path" DISPLAY=:0 OWO_ARTIFACT_STRICT_CSP=false ARTIFACT_OPENER="$fake_bin/fake-opener" bash "$script_path" open "Ext CSS Bundle Allowed" "$bad_css_bundle" > /dev/null 2>&1
check "strict_csp=false allows external CSS inside bundle" cmp -s "$bad_css_bundle/css/style.css" "$artifact_folder/ext-css-bundle-allowed/css/style.css"

# Symlinked destination slug inside ARTIFACT_FOLDER is refused fail-closed
outside_dest="$scratch_folder/outside-dest"
mkdir -p "$outside_dest"
ln -s "$outside_dest" "$artifact_folder/symlink-dest"
set +e
sym_dest_out="$(run_local open "Symlink Dest" "$scratch_folder/page.html")"
sym_dest_rc=$?
set -e
check "symlinked destination slug refused for HTML open" [ "$sym_dest_rc" -ne 0 ]
check "symlinked destination slug explains symlink refusal" contains "$sym_dest_out" "symlink"
check "symlinked destination slug leaves outside dir empty" [ ! -e "$outside_dest/index.html" ]
set +e
run_local open "Symlink Dest" "https://example.com/nope" > /dev/null 2>&1
sym_dest_url_rc=$?
set -e
check "symlinked destination slug refused for URL open" [ "$sym_dest_url_rc" -ne 0 ]
check "symlinked destination slug leaves outside dir free of index.md" [ ! -e "$outside_dest/index.md" ]
rm -f "$artifact_folder/symlink-dest"

# Pull - fetches full folder bundle via .owo/artifacts/latest/. first, falling back cleanly
mkdir -p "$scratch_folder/remotes/bundlebox/.owo/artifacts/my-report/assets" "$scratch_folder/remotes/bundlebox/.owo/artifacts/my-report/js"
printf '<html><head><link rel="stylesheet" href="./style.css"></head><body>from bundlebox</body></html>\n' > "$scratch_folder/remotes/bundlebox/.owo/artifacts/my-report/index.html"
printf 'body { background: url("./assets/pic.png"); }\n' > "$scratch_folder/remotes/bundlebox/.owo/artifacts/my-report/style.css"
printf 'console.log("bundlebox");\n' > "$scratch_folder/remotes/bundlebox/.owo/artifacts/my-report/js/app.js"
printf 'BUNDLEBOX-PNG' > "$scratch_folder/remotes/bundlebox/.owo/artifacts/my-report/assets/pic.png"
ln -sfn "my-report" "$scratch_folder/remotes/bundlebox/.owo/artifacts/latest"
ln -sfn "my-report/index.html" "$scratch_folder/remotes/bundlebox/.owo/artifacts/latest.html"

rm -f "$opened_record"
run_local pull bundlebox > /dev/null
check "pull folder bundle stores index.html" cmp -s "$scratch_folder/remotes/bundlebox/.owo/artifacts/my-report/index.html" "$artifact_folder/bundlebox-latest/index.html"
check "pull folder bundle preserves style.css" cmp -s "$scratch_folder/remotes/bundlebox/.owo/artifacts/my-report/style.css" "$artifact_folder/bundlebox-latest/style.css"
check "pull folder bundle preserves js/app.js" cmp -s "$scratch_folder/remotes/bundlebox/.owo/artifacts/my-report/js/app.js" "$artifact_folder/bundlebox-latest/js/app.js"
check "pull folder bundle preserves assets/pic.png" cmp -s "$scratch_folder/remotes/bundlebox/.owo/artifacts/my-report/assets/pic.png" "$artifact_folder/bundlebox-latest/assets/pic.png"
check "pull folder bundle opens stored index.html" [ "$(cat "$opened_record")" = "$artifact_folder/bundlebox-latest/index.html" ]
check "pull folder bundle updates latest pointer" [ "$(readlink "$artifact_folder/latest")" = "bundlebox-latest" ]
check "pull folder bundle updates latest.html pointer" [ "$(readlink "$artifact_folder/latest.html")" = "bundlebox-latest/index.html" ]

# Pull folder bundle rejects remote CSS strict_csp violation, missing index.html, and dangling symlink without clobbering prior bundle
printf '@import "https://cdn.example.com/evil.css";\n' > "$scratch_folder/remotes/bundlebox/.owo/artifacts/my-report/style.css"
set +e
run_local pull bundlebox > /dev/null 2>&1
pull_bundle_csp_rc=$?
set -e
check "pull rejects remote bundle violating strict_csp in CSS" [ "$pull_bundle_csp_rc" -ne 0 ]
check "pull CSS failure preserves prior bundlebox-latest style.css" grep -qF "assets/pic.png" "$artifact_folder/bundlebox-latest/style.css"

printf 'body { color: #000; }\n' > "$scratch_folder/remotes/bundlebox/.owo/artifacts/my-report/style.css"
mv "$scratch_folder/remotes/bundlebox/.owo/artifacts/my-report/index.html" "$scratch_folder/remotes/bundlebox/.owo/artifacts/my-report/not-index.html"
set +e
run_local pull bundlebox > /dev/null 2>&1
pull_bundle_noidx_rc=$?
set -e
check "pull rejects remote bundle missing index.html" [ "$pull_bundle_noidx_rc" -ne 0 ]
check "pull missing index.html preserves prior bundlebox-latest" grep -qF "from bundlebox" "$artifact_folder/bundlebox-latest/index.html"
mv "$scratch_folder/remotes/bundlebox/.owo/artifacts/my-report/not-index.html" "$scratch_folder/remotes/bundlebox/.owo/artifacts/my-report/index.html"

ln -s "/nonexistent/dangling-target" "$scratch_folder/remotes/bundlebox/.owo/artifacts/my-report/assets/dangling"
set +e
run_local pull bundlebox > /dev/null 2>&1
pull_bundle_dangling_rc=$?
set -e
check "pull fails cleanly on dangling remote symlink" [ "$pull_bundle_dangling_rc" -ne 0 ]
check "pull dangling symlink failure preserves prior bundlebox-latest" [ ! -e "$artifact_folder/bundlebox-latest/assets/dangling" ]
rm -f "$scratch_folder/remotes/bundlebox/.owo/artifacts/my-report/assets/dangling"

# Legacy OpenSSH < 9.0 ("error: unexpected filename: .") retries without '/.' and pulls full bundle
mkdir -p "$scratch_folder/remotes/legacyscpbox/.owo/artifacts/old-scp/assets"
printf '<html><body>legacy scp bundle</body></html>\n' > "$scratch_folder/remotes/legacyscpbox/.owo/artifacts/old-scp/index.html"
printf 'ASSET-OLD-SCP' > "$scratch_folder/remotes/legacyscpbox/.owo/artifacts/old-scp/assets/a.txt"
ln -sfn "old-scp" "$scratch_folder/remotes/legacyscpbox/.owo/artifacts/latest"
rm -f "$opened_record"
run_local pull legacyscpbox > /dev/null
check "pull handles legacy OpenSSH unexpected filename and pulls bundle" cmp -s "$scratch_folder/remotes/legacyscpbox/.owo/artifacts/old-scp/assets/a.txt" "$artifact_folder/legacyscpbox-latest/assets/a.txt"

# OpenSSH 9.0-9.3 SFTP "No such file" (without " or directory") falls back cleanly to latest.html
mkdir -p "$scratch_folder/remotes/sftp9box/.owo/artifacts"
printf '<html><body>sftp9 fallback</body></html>\n' > "$scratch_folder/remotes/sftp9box/.owo/artifacts/latest.html"
rm -f "$opened_record"
run_local pull sftp9box > /dev/null
check "pull falls back on OpenSSH 9.0-9.3 No such file to latest.html" grep -qF "sftp9 fallback" "$artifact_folder/sftp9box-latest/index.html"

# Remote where latest is a regular file ("Not a directory") falls back to latest.html
mkdir -p "$scratch_folder/remotes/filelatestbox/.owo/artifacts"
printf 'not a dir\n' > "$scratch_folder/remotes/filelatestbox/.owo/artifacts/latest"
printf '<html><body>not-a-dir fallback</body></html>\n' > "$scratch_folder/remotes/filelatestbox/.owo/artifacts/latest.html"
run_local pull filelatestbox > /dev/null
check "pull falls back on Not a directory to latest.html" grep -qF "not-a-dir fallback" "$artifact_folder/filelatestbox-latest/index.html"

# Upgraded ~/context remote folder bundle pulls full bundle via context/artifacts/latest/.
mkdir -p "$scratch_folder/remotes/ctxbundlebox/context/artifacts/ctx-rep/assets"
printf '<html><body>ctx bundle</body></html>\n' > "$scratch_folder/remotes/ctxbundlebox/context/artifacts/ctx-rep/index.html"
printf 'CTX-ASSET' > "$scratch_folder/remotes/ctxbundlebox/context/artifacts/ctx-rep/assets/a.txt"
ln -sfn "ctx-rep" "$scratch_folder/remotes/ctxbundlebox/context/artifacts/latest"
run_local pull ctxbundlebox > /dev/null
check "pull supports upgraded ~/context folder bundles" cmp -s "$scratch_folder/remotes/ctxbundlebox/context/artifacts/ctx-rep/assets/a.txt" "$artifact_folder/ctxbundlebox-latest/assets/a.txt"

# Non-NotFound error on second fallback (.owo/artifacts/latest.html) aborts without falling back to context/
mkdir -p "$scratch_folder/remotes/deniedhtmlbox/context/artifacts"
printf '<html><body>should not reach</body></html>\n' > "$scratch_folder/remotes/deniedhtmlbox/context/artifacts/latest.html"
set +e
denied_html_out="$(run_local pull deniedhtmlbox)"
denied_html_rc=$?
set -e
check "pull aborts on Permission denied during latest.html fallback" [ "$denied_html_rc" -ne 0 ]
check "pull preserves latest.html Permission denied stderr" contains "$denied_html_out" "Permission denied"

# Invalid hostnames (leading '-', ':', '/') are rejected fail-closed before scp
for bad_host in "-oProxyCommand=id" "box:evil" "../local"; do
    set +e
    bad_host_out="$(run_local pull "$bad_host")"
    bad_host_rc=$?
    set -e
    check "pull rejects invalid host ($bad_host)" [ "$bad_host_rc" -ne 0 ]
    check "pull invalid host explains why ($bad_host)" contains "$bad_host_out" "invalid host"
done

# Legacy single-file pull fallbacks (.owo/artifacts/latest.html then context/artifacts/latest.html)
mkdir -p "$scratch_folder/remotes/devbox/.owo/artifacts"
echo '<html><body>from devbox</body></html>' > "$scratch_folder/remotes/devbox/.owo/artifacts/latest.html"
rm -f "$opened_record"
run_local pull devbox > /dev/null
check "pull falls back to legacy .owo/artifacts/latest.html" cmp -s "$scratch_folder/remotes/devbox/.owo/artifacts/latest.html" "$artifact_folder/devbox-latest/index.html"
check "pull opens legacy .owo file from subfolder" [ "$(cat "$opened_record")" = "$artifact_folder/devbox-latest/index.html" ]

mkdir -p "$scratch_folder/remotes/legacybox/context/artifacts"
echo '<html><body>from legacybox</body></html>' > "$scratch_folder/remotes/legacybox/context/artifacts/latest.html"
rm -f "$opened_record"
run_local pull legacybox > /dev/null
check "pull falls back to legacy context/artifacts/latest.html" cmp -s "$scratch_folder/remotes/legacybox/context/artifacts/latest.html" "$artifact_folder/legacybox-latest/index.html"
check "pull fallback opens it from subfolder" [ "$(cat "$opened_record")" = "$artifact_folder/legacybox-latest/index.html" ]

# No leaked staging directories left behind after opens and failed pulls
check "no leaked .stage or .pull directories in artifact folder" [ -z "$(find "$artifact_folder" -maxdepth 1 \( -name '.stage.*' -o -name '.pull.*' \))" ]

# Explicit OWO_HOME overrides default ~/.owo (and works when HOME is unset)
explicit_owo="$scratch_folder/explicit-owo"
rm -f "$opened_record"
env -i HOME="$fake_home" OWO_HOME="$explicit_owo" PATH="$fake_bin:$PATH" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" bash "$script_path" open "Explicit Home" "$scratch_folder/page.html" > /dev/null
check "explicit OWO_HOME stores artifact under OWO_HOME/artifacts/<slug>/index.html" cmp -s "$scratch_folder/page.html" "$explicit_owo/artifacts/explicit-home/index.html"

rm -f "$opened_record"
no_home_output="$(env -i OWO_HOME="$explicit_owo" PATH="$fake_bin:$PATH" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" bash "$script_path" open "No Home" "$scratch_folder/page.html" 2>&1)"
check "explicit OWO_HOME works with unset HOME" cmp -s "$scratch_folder/page.html" "$explicit_owo/artifacts/no-home/index.html"
check "unset HOME keeps full path in block" contains "$no_home_output" "$explicit_owo/artifacts/no-home/index.html"

# Legacy ~/context fallback when ~/.owo is absent
legacy_home="$scratch_folder/legacy-home"
mkdir -p "$legacy_home/context"
rm -f "$opened_record"
env -i HOME="$legacy_home" PATH="$fake_bin:$PATH" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" bash "$script_path" open "Legacy Home" "$scratch_folder/page.html" > /dev/null
check "legacy ~/context fallback stores artifact under ~/context/artifacts/<slug>/index.html" cmp -s "$scratch_folder/page.html" "$legacy_home/context/artifacts/legacy-home/index.html"
check "legacy ~/context fallback does not create ~/.owo" [ ! -e "$legacy_home/.owo" ]

# Invoking artifact.sh through a symlink resolves lib/owo-home.sh
symlink_bin="$scratch_folder/symlink-artifact"
ln -s "$script_path" "$symlink_bin"
rm -f "$opened_record"
env -i HOME="$fake_home" PATH="$fake_bin:$PATH" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" bash "$symlink_bin" open "Via Symlink" "$scratch_folder/page.html" > /dev/null
check "symlinked artifact.sh resolves owo-home.sh and stores artifact" cmp -s "$scratch_folder/page.html" "$artifact_folder/via-symlink/index.html"

# Opened twice within 30 seconds - a hook and the agent both open each new artifact, so the second only prints the block
rm -f "$opened_record"
run_local open "Twice" "https://example.com/twice" > /dev/null
output="$(run_local open "Twice" "https://example.com/twice")"
check "a second open within 30 seconds launches nothing" [ "$(wc -l < "$opened_record" | tr -d ' ')" -eq 1 ]
check "a second open still prints the block" contains "$output" "📄 Artifact - Twice"

# The hook - opens the artifact a publish returns, and skips every other call
hook_path="$(dirname "$script_path")/hook.sh"
run_hook() {
    printf '%s' "$1" | env -i HOME="$fake_home" PATH="$fake_bin:$PATH" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" bash "$hook_path"
}
printf '<html><title>Hook Page</title></html>\n' > "$scratch_folder/hook-page.html"
rm -f "$opened_record"
run_hook "{\"tool_input\":{\"file_path\":\"$scratch_folder/hook-page.html\"},\"tool_response\":\"Published at https://example.com/artifact/AbC123 (Version 1)\"}"
check "hook opens a published artifact" [ "$(cat "$opened_record")" = "https://example.com/artifact/AbC123" ]
check "hook takes the page's title" contains "$(last_log_line)" "	Hook Page	https://example.com/artifact/AbC123"
check "hook records subfolder index.md" grep -qF "[Hook Page](https://example.com/artifact/AbC123)" "$artifact_folder/hook-page/index.md"
rm -f "$opened_record"
run_hook '{"tool_input":{"action":"read","url":"https://example.com/artifact/Read1"},"tool_response":"the page"}'
check "hook skips a read" nothing_opened
run_hook '{"tool_input":{"url":"https://example.com/artifact/Up1","asset":true},"tool_response":"uploaded"}'
check "hook skips an asset upload" nothing_opened
run_hook '{"tool_input":{"type_url":"https://example.com/artifact/Type1","title":"From Type"},"tool_response":"Created https://example.com/artifact/New1"}'
check "hook opens the new artifact, not its type" [ "$(cat "$opened_record")" = "https://example.com/artifact/New1" ]
check "hook falls back to the title field" contains "$(last_log_line)" "	From Type	https://example.com/artifact/New1"

# Bad input - each exits non-zero and says what to do
expect_failure() {
    local description="$1"
    local expected_text="$2"
    shift 2
    local failure_output
    set +e
    failure_output="$(run_local "$@")"
    local failure_exit_code=$?
    set -e
    check "$description exits non-zero" [ "$failure_exit_code" -ne 0 ]
    check "$description says why" contains "$failure_output" "$expected_text"
}
expect_failure "open with no target" "usage" open "Only a title"
expect_failure "missing file" "no such file" open "Gone" "$scratch_folder/missing.html"
expect_failure "non-html file" "not an HTML file" open "Notes" "$script_path"
expect_failure "number past the end" "no artifact number 99" 99
expect_failure "unknown command" "usage" frobnicate
expect_failure "pull missing on all paths" "could not fetch latest artifact from missingbox" pull missingbox
expect_failure "pull preserves non-NotFound scp error" "Permission denied" pull deniedbox

# Control routing with isolated CLI and browser fixtures.
mux_home="$scratch_folder/mux-home"
mux_artifact_folder="$mux_home/.owo/artifacts"
mux_custom_sock="$scratch_folder/legacy.sock"
mux_bin="$scratch_folder/mux-bin"
mkdir -p "$mux_bin" "$mux_home"
mux_ctl_log="$scratch_folder/control.log"
browser_log="$scratch_folder/browser-opened.log"
cat > "$mux_bin/owo" <<'EOF'
#!/bin/bash
set -euo pipefail
if [ "$1" = config ]; then
    [ "${2:-}" = "get" ] || exit 99
    exit 1
fi
[ "$#" = 4 ] && [ "$1 $2 $3" = 'ptyd artifact_open --json' ] || exit 9
python3 - "$4" >> "$FAKE_OWO_MUX_LOG" <<'JSON'
import json, os, sys
payload = json.loads(sys.argv[1])
assert list(payload) == ["path"] and os.path.isabs(payload["path"])
print(payload["path"])
JSON
case "${FAILURE:-}" in
    timeout) echo 'TIMEOUT' >&2; exit 124 ;;
    read_timeout) printf 'Error: RPC call failed.\nCause: I/O error (read frame header): Operation timed out\nFix: Verify `owod` is running.\n' >&2; exit 1 ;;
    eagain) printf 'Error: RPC call failed.\nCause: I/O error (read frame header): Resource temporarily unavailable (os error 35)\nFix: Verify `owod` is running.\n' >&2; exit 1 ;;
    artifact_invalid) printf 'Error: RPC call failed.\nCause: INVALID_PARAMS: artifact unavailable: outside root\nFix: Check arguments.\n' >&2; exit 1 ;;
    unavailable) echo 'SERVICE_UNAVAILABLE' >&2; exit 1 ;;
    offline) printf 'Error: RPC call failed.\nCause: connect owod.sock: No such file or directory\nFix: Verify `owod` is running.\n' >&2; exit 1 ;;
    not_registered) printf "Error: Service 'ptyd' was not found.\nCause: No registered service with ID 'ptyd' is advertised by \`owod\`.\nFix: Ensure the service is installed and connected to \`owod.sock\`.\n" >&2; exit 1 ;;
    peerauth) printf 'Error: RPC call failed.\nCause: PeerAuth: uid mismatch\nFix: Check socket ownership.\n' >&2; exit 1 ;;
    invalid) echo '{"opened":false}'; exit 0 ;;
esac
python3 -c 'import json,sys; print(json.dumps(dict(opened=True, **json.loads(sys.argv[1]))))' "$4"
EOF
printf '#!/bin/bash\nprintf "%%s\\n" "$1" >> "$FAKE_BROWSER_LOG"\n' > "$mux_bin/open"
cp "$mux_bin/open" "$mux_bin/xdg-open"
chmod +x "$mux_bin/"*
run_mux_local() {
    env -i HOME="$mux_home" PATH="$mux_bin:$fake_bin:$clean_sys_path" DISPLAY=:0 \
        FAKE_OWO_MUX_LOG="$mux_ctl_log" FAKE_BROWSER_LOG="$browser_log" "$@"
}

output="$(run_mux_local TERM_PROGRAM=OwO-Mux bash "$script_path" open "Mux Report" "$scratch_folder/page.html" 2>&1)"
check "local HTML routes via Control" [ "$(cat "$mux_ctl_log" 2>/dev/null || true)" = "$mux_artifact_folder/mux-report/index.html" ]
check "Control owns the viewer" [ ! -s "$browser_log" ]
check "canonical block" contains "$output" "📄 Artifact - Mux Report"
run_mux_local bash "$script_path" open "Mux Report" "$scratch_folder/page.html" >/dev/null
check "quiet repeat does not dispatch again" [ "$(wc -l < "$mux_ctl_log")" -eq 1 ]
run_mux_local TERM_PROGRAM=iTerm.app bash "$script_path" latest >/dev/null
check "explicit reopen works outside Mux" [ "$(wc -l < "$mux_ctl_log")" -eq 2 ]

rm -f "$mux_ctl_log" "$browser_log"
output="$(run_mux_local TERM_PROGRAM=OwO-Mux bash "$script_path" open "Mux Bundle" "$rich_bundle" 2>&1)"
check "directory bundle routes stored index.html via Control" [ "$(cat "$mux_ctl_log" 2>/dev/null || true)" = "$mux_artifact_folder/mux-bundle/index.html" ]
check "directory bundle Control owns the viewer" [ ! -s "$browser_log" ]
check "directory bundle copies assets alongside Control open" cmp -s "$rich_bundle/assets/logo.png" "$mux_artifact_folder/mux-bundle/assets/logo.png"

rm -f "$mux_ctl_log" "$browser_log" "$opened_record"
run_mux_local TERM_PROGRAM=OwO-Mux ARTIFACT_OPENER="$fake_bin/fake-opener" bash "$script_path" open "Opener Override" "$scratch_folder/page.html" >/dev/null
check "custom opener receives stored path" [ "$(cat "$opened_record")" = "$mux_artifact_folder/opener-override/index.html" ]
run_mux_local bash "$script_path" open "Mux URL" "https://example.com/mux-url" >/dev/null
check "URLs and explicit openers skip Control" [ ! -s "$mux_ctl_log" ]
check "URL uses OS browser" [ "$(cat "$browser_log")" = "https://example.com/mux-url" ]
check "URL writes index.md under mux_home artifacts" grep -qF "[Mux URL](https://example.com/mux-url)" "$mux_artifact_folder/mux-url/index.md"

# Uncertain failures (timeout, post-send read timeout/EAGAIN, invalid reply, peer-auth security error) stay fail-closed with zero browser launch.
for failure in timeout read_timeout eagain artifact_invalid invalid peerauth; do
    rm -f "$mux_ctl_log" "$browser_log"
    status=0
    output="$(run_mux_local FAILURE="$failure" bash "$script_path" open "$failure" "$scratch_folder/page.html" 2>&1)" || status=$?
    check "$failure reported" [ "$status" -ne 0 ]
    check "$failure prints recovery block" contains "$output" "📄 Artifact - $failure"
    status=0
    run_mux_local FAILURE="$failure" bash "$script_path" open "$failure" "$scratch_folder/page.html" >/dev/null 2>&1 || status=$?
    check "$failure repeat remains unconfirmed" [ "$status" -ne 0 ]
    check "$failure dispatches once" [ "$(wc -l < "$mux_ctl_log")" -eq 1 ]
    check "$failure never launches a second viewer" [ ! -s "$browser_log" ]
done

# Offline owod/ptyd falls back cleanly to OS browser open.
for offline_case in unavailable offline not_registered; do
    rm -f "$mux_ctl_log" "$browser_log"
    status=0
    output="$(run_mux_local FAILURE="$offline_case" bash "$script_path" open "Fallback $offline_case" "$scratch_folder/page.html" 2>&1)" || status=$?
    check "$offline_case falls back cleanly with exit 0" [ "$status" -eq 0 ]
    check "$offline_case prints canonical block" contains "$output" "📄 Artifact - Fallback $offline_case"
    expected_slug="fallback-${offline_case//_/-}/index.html"
    check "$offline_case opens in OS browser" [ "$(cat "$browser_log" 2>/dev/null || true)" = "$mux_artifact_folder/$expected_slug" ]
    run_mux_local FAILURE="$offline_case" bash "$script_path" open "Fallback $offline_case" "$scratch_folder/page.html" >/dev/null 2>&1
    check "$offline_case quiet repeat deduplicates after browser fallback" [ "$(wc -l < "$browser_log" | tr -d ' ')" -eq 1 ]
done

# Non-login shell owo_bin discovery: $OWO_HOME/global/releases/current/{bin/,}owo and ~/.local/bin/owo without PATH.
rel_home="$scratch_folder/rel-bin-home"
mkdir -p "$rel_home/.owo/global/releases/current/bin" "$rel_home/.local/bin"
cp "$mux_bin/owo" "$rel_home/.owo/global/releases/current/bin/owo"
chmod +x "$rel_home/.owo/global/releases/current/bin/owo"
rm -f "$mux_ctl_log" "$browser_log"
env -i HOME="$rel_home" PATH="$fake_bin:$clean_sys_path" DISPLAY=:0 FAKE_OWO_MUX_LOG="$mux_ctl_log" FAKE_BROWSER_LOG="$browser_log" bash "$script_path" open "Release Bin" "$scratch_folder/page.html" >/dev/null
check "artifact.sh discovers \$OWO_HOME/global/releases/current/bin/owo without PATH" [ "$(cat "$mux_ctl_log" 2>/dev/null || true)" = "$rel_home/.owo/artifacts/release-bin/index.html" ]

rm -f "$rel_home/.owo/global/releases/current/bin/owo" "$mux_ctl_log" "$browser_log"
cp "$mux_bin/owo" "$rel_home/.owo/global/releases/current/owo"
chmod +x "$rel_home/.owo/global/releases/current/owo"
env -i HOME="$rel_home" PATH="$fake_bin:$clean_sys_path" DISPLAY=:0 FAKE_OWO_MUX_LOG="$mux_ctl_log" FAKE_BROWSER_LOG="$browser_log" bash "$script_path" open "Release Root" "$scratch_folder/page.html" >/dev/null
check "artifact.sh discovers \$OWO_HOME/global/releases/current/owo without PATH" [ "$(cat "$mux_ctl_log" 2>/dev/null || true)" = "$rel_home/.owo/artifacts/release-root/index.html" ]

rm -f "$rel_home/.owo/global/releases/current/owo" "$mux_ctl_log" "$browser_log"
cp "$mux_bin/owo" "$rel_home/.local/bin/owo"
chmod +x "$rel_home/.local/bin/owo"
env -i HOME="$rel_home" PATH="$fake_bin:$clean_sys_path" DISPLAY=:0 FAKE_OWO_MUX_LOG="$mux_ctl_log" FAKE_BROWSER_LOG="$browser_log" bash "$script_path" open "Local Bin" "$scratch_folder/page.html" >/dev/null
check "artifact.sh discovers ~/.local/bin/owo without PATH" [ "$(cat "$mux_ctl_log" 2>/dev/null || true)" = "$rel_home/.owo/artifacts/local-bin/index.html" ]
rm -f "$rel_home/.local/bin/owo"

rel_work="$scratch_folder/rel-owo-work"
mkdir -p "$rel_work"
rm -f "$mux_ctl_log" "$browser_log"
(
    cd "$rel_work"
    run_mux_local OWO_HOME='.rel-owo "quoted"' OWO_MUX_SOCKET="$mux_custom_sock" bash "$script_path" open "Rel Path" "$scratch_folder/page.html" >/dev/null
)
expected_rel_abs="$(cd -P "$rel_work/"'.rel-owo "quoted"/artifacts' && pwd)/rel-path/index.html"
check "relative OWO_HOME resolves with quotes and legacy socket ignored" [ "$(cat "$mux_ctl_log")" = "$expected_rel_abs" ]

# CDPATH does not break invoking artifact.sh via relative path
check "artifact.sh runs cleanly via relative path when CDPATH is set" \
    bash -c 'set -euo pipefail; cd "$1" && env -i CDPATH=".:$2" HOME="$3" PATH="$4" DISPLAY=:0 ARTIFACT_OPENER="$5" bash tools/artifact/artifact.sh list >/dev/null' \
    _ "$(cd "$(dirname "$script_path")/../.." && pwd)" "$scratch_folder" "$fake_home" "$fake_bin:$clean_sys_path" "$fake_bin/fake-opener"

# Active SSH session (SSH_CONNECTION / SSH_TTY) never touches local GUI socket even with leaked TERM_PROGRAM=OwO-Mux or OWO_MUX_SOCKET
rm -f "$mux_ctl_log" "$browser_log"
output="$(env -i HOME="$mux_home" PATH="$mux_bin:$fake_bin:$PATH" SSH_CONNECTION='10.0.0.2 50000 10.0.0.1 22' ARTIFACT_SSH_HOST=devbox TERM_PROGRAM=OwO-Mux OWO_MUX_SOCKET="$mux_custom_sock" FAKE_OWO_MUX_LOG="$mux_ctl_log" FAKE_BROWSER_LOG="$browser_log" bash "$script_path" open "SSH Leak" "$scratch_folder/page.html" 2>&1)"
check "SSH_CONNECTION with leaked TERM_PROGRAM=OwO-Mux never invokes Control" [ ! -s "$mux_ctl_log" ]
check "SSH_CONNECTION never launches OS browser" [ ! -s "$browser_log" ]
check "SSH_CONNECTION falls back cleanly to artifact pull block" [ "$output" = "$(printf '📄 Artifact - SSH Leak\n   artifact pull devbox')" ]

rm -f "$mux_ctl_log" "$browser_log"
output="$(env -i HOME="$mux_home" PATH="$mux_bin:$fake_bin:$PATH" SSH_TTY=/dev/ttys001 ARTIFACT_SSH_HOST=devbox TERM_PROGRAM=OwO-Mux FAKE_OWO_MUX_LOG="$mux_ctl_log" FAKE_BROWSER_LOG="$browser_log" bash "$script_path" open "SSH TTY Leak" "$scratch_folder/page.html" 2>&1)"
check "SSH_TTY with leaked TERM_PROGRAM=OwO-Mux never invokes Control" [ ! -s "$mux_ctl_log" ]
check "SSH_TTY falls back cleanly to artifact pull block" [ "$output" = "$(printf '📄 Artifact - SSH TTY Leak\n   artifact pull devbox')" ]

# harness.toml & owo config get integration (schemas/v1/harness.schema.json)
cfg_home="$scratch_folder/cfg-home"
mkdir -p "$cfg_home/.config/owo"
chmod 0700 "$cfg_home/.config/owo"
cfg_toml="$cfg_home/.config/owo/harness.toml"

ext_html="$scratch_folder/external.html"
cat > "$ext_html" <<'EOF'
<html><head><script src="https://cdn.example.com/app.js"></script></head><body>ext</body></html>
EOF

link_html="$scratch_folder/with-link.html"
cat > "$link_html" <<'EOF'
<html><body><a href="https://example.com/docs">Docs</a></body></html>
EOF

css_ext_html="$scratch_folder/css-ext.html"
cat > "$css_ext_html" <<'EOF'
<html><head><style>body { background: url("https://cdn.example.com/bg.png"); }</style></head><body>css</body></html>
EOF

# Default strict_csp=true rejects external resource fetches, but allows <a href="https://...">
set +e
csp_out="$(env -i HOME="$cfg_home" PATH="$fake_bin:$clean_sys_path" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" bash "$script_path" open "Ext Script" "$ext_html" 2>&1)"
csp_rc=$?
set -e
check "default strict_csp=true rejects external script src" [ "$csp_rc" -ne 0 ]
check "default strict_csp=true explains violation" contains "$csp_out" "strict_csp"

set +e
css_out="$(env -i HOME="$cfg_home" PATH="$fake_bin:$clean_sys_path" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" bash "$script_path" open "Ext CSS" "$css_ext_html" 2>&1)"
css_rc=$?
set -e
check "default strict_csp=true rejects external CSS url()" [ "$css_rc" -ne 0 ]
check "default strict_csp=true explains CSS violation" contains "$css_out" "strict_csp"

rm -f "$opened_record"
env -i HOME="$cfg_home" PATH="$fake_bin:$clean_sys_path" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" bash "$script_path" open "Safe Link" "$link_html" > /dev/null 2>&1
check "default strict_csp=true allows normal <a href> hyperlink" [ "$(cat "$opened_record" 2>/dev/null || true)" = "$cfg_home/.owo/artifacts/safe-link/index.html" ]

# Valid harness.toml configures [workspace].owo_home and [artifact] (history_dir, dedup_window_secs, strict_csp, opener)
cat > "$cfg_toml" <<'EOF'
schema_version = 1

[workspace]
owo_home = "~/toml-owo"

[artifact]
opener = "browser"
history_dir = "${OWO_HOME}/custom-artifacts"
dedup_window_secs = 0
strict_csp = false
EOF
chmod 0600 "$cfg_toml"

rm -f "$opened_record"
env -i HOME="$cfg_home" PATH="$fake_bin:$clean_sys_path" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" bash "$script_path" open "Toml Ext" "$ext_html" > /dev/null 2>&1
env -i HOME="$cfg_home" PATH="$fake_bin:$clean_sys_path" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" bash "$script_path" open "Toml Ext" "$ext_html" > /dev/null 2>&1
check "harness.toml workspace.owo_home + artifact.history_dir store artifact in custom dir" cmp -s "$ext_html" "$cfg_home/toml-owo/custom-artifacts/toml-ext/index.html"
check "harness.toml dedup_window_secs=0 launches on immediate repeat" [ "$(wc -l < "$opened_record" | tr -d ' ')" -eq 2 ]
check "harness.toml strict_csp=false permits external script src" [ "$(head -n 1 "$opened_record")" = "$cfg_home/toml-owo/custom-artifacts/toml-ext/index.html" ]

# harness.toml [artifact].opener = "browser" skips Control even when TERM_PROGRAM=OwO-Mux & OWO_MUX_SOCKET are set
mkdir -p "$mux_home/.config/owo"
chmod 0700 "$mux_home/.config/owo"
cat > "$mux_home/.config/owo/harness.toml" <<'EOF'
schema_version = 1
[artifact]
opener = "browser"
EOF
chmod 0600 "$mux_home/.config/owo/harness.toml"
rm -f "$mux_ctl_log" "$browser_log"
env -i HOME="$mux_home" PATH="$mux_bin:$fake_bin:$clean_sys_path" DISPLAY=:0 TERM_PROGRAM=OwO-Mux OWO_MUX_SOCKET="$mux_custom_sock" FAKE_OWO_MUX_LOG="$mux_ctl_log" FAKE_BROWSER_LOG="$browser_log" bash "$script_path" open "Force Browser" "$scratch_folder/page.html" > /dev/null 2>&1
check "harness.toml opener=browser skips Control even inside OwO-Mux" [ ! -s "$mux_ctl_log" ]
check "harness.toml opener=browser opens in OS browser" [ "$(cat "$browser_log" 2>/dev/null || true)" = "$mux_artifact_folder/force-browser/index.html" ]

# harness.toml [artifact].opener = "owo-mux" routes to Control even outside TERM_PROGRAM=OwO-Mux
cat > "$mux_home/.config/owo/harness.toml" <<'EOF'
schema_version = 1
[artifact]
opener = "owo-mux"
EOF
chmod 0600 "$mux_home/.config/owo/harness.toml"
rm -f "$mux_ctl_log" "$browser_log"
env -i HOME="$mux_home" PATH="$mux_bin:$fake_bin:$clean_sys_path" DISPLAY=:0 TERM_PROGRAM=iTerm.app FAKE_OWO_MUX_LOG="$mux_ctl_log" FAKE_BROWSER_LOG="$browser_log" bash "$script_path" open "Force Mux" "$scratch_folder/page.html" > /dev/null 2>&1
check "harness.toml opener=owo-mux routes through Control" contains "$(cat "$mux_ctl_log" 2>/dev/null || true)" "$mux_artifact_folder/force-mux/index.html"
check "harness.toml opener=owo-mux avoids duplicate browser dispatch" [ ! -s "$browser_log" ]
rm -f "$mux_home/.config/owo/harness.toml"

# Fail-closed security checks: 0644, group-writable, world-writable, symlinked harness.toml, and wrong schema_version
chmod 0644 "$cfg_toml"
set +e
env -i HOME="$cfg_home" PATH="$fake_bin:$clean_sys_path" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" bash "$script_path" open "Mode 0644" "$ext_html" > /dev/null 2>&1
m644_rc=$?
set -e
check "0644 harness.toml fails closed to strict_csp=true" [ "$m644_rc" -ne 0 ]

chmod 0620 "$cfg_toml"
set +e
env -i HOME="$cfg_home" PATH="$fake_bin:$clean_sys_path" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" bash "$script_path" open "Group Writable" "$ext_html" > /dev/null 2>&1
gw_rc=$?
set -e
check "group-writable harness.toml fails closed to strict_csp=true" [ "$gw_rc" -ne 0 ]

chmod 0602 "$cfg_toml"
set +e
env -i HOME="$cfg_home" PATH="$fake_bin:$clean_sys_path" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" bash "$script_path" open "World Writable" "$ext_html" > /dev/null 2>&1
ww_rc=$?
set -e
check "world-writable harness.toml fails closed to strict_csp=true" [ "$ww_rc" -ne 0 ]

chmod 0600 "$cfg_toml"
chmod 0720 "$cfg_home/.config/owo"
set +e
env -i HOME="$cfg_home" PATH="$fake_bin:$clean_sys_path" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" bash "$script_path" open "Writable Dir" "$ext_html" > /dev/null 2>&1
wd_rc=$?
set -e
check "group-writable ~/.config/owo dir fails closed" [ "$wd_rc" -ne 0 ]
chmod 0700 "$cfg_home/.config/owo"

mv "$cfg_toml" "$scratch_folder/target-harness.toml"
ln -s "$scratch_folder/target-harness.toml" "$cfg_toml"
set +e
env -i HOME="$cfg_home" PATH="$fake_bin:$clean_sys_path" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" bash "$script_path" open "Symlink Toml" "$ext_html" > /dev/null 2>&1
sym_rc=$?
set -e
check "symlinked harness.toml fails closed" [ "$sym_rc" -ne 0 ]
rm -f "$cfg_toml"

cat > "$cfg_toml" <<'EOF'
schema_version = 2
[artifact]
strict_csp = false
EOF
chmod 0600 "$cfg_toml"
set +e
env -i HOME="$cfg_home" PATH="$fake_bin:$clean_sys_path" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" bash "$script_path" open "Bad Schema" "$ext_html" > /dev/null 2>&1
schema_rc=$?
set -e
check "unsupported schema_version fails closed" [ "$schema_rc" -ne 0 ]

# Out-of-range / invalid values in harness.toml fall back to defaults without breaking valid fields
cat > "$cfg_toml" <<'EOF'
schema_version = 1
[artifact]
opener = "invalid-opener"
history_dir = "../escape"
dedup_window_secs = 999
strict_csp = "notabool"
EOF
chmod 0600 "$cfg_toml"
rm -f "$opened_record"
env -i HOME="$cfg_home" PATH="$fake_bin:$clean_sys_path" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" bash "$script_path" open "Invalid Values" "$scratch_folder/page.html" > /dev/null 2>&1
env -i HOME="$cfg_home" PATH="$fake_bin:$clean_sys_path" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" bash "$script_path" open "Invalid Values" "$scratch_folder/page.html" > /dev/null 2>&1
check "invalid history_dir falls back to default ~/.owo/artifacts" cmp -s "$scratch_folder/page.html" "$cfg_home/.owo/artifacts/invalid-values/index.html"
check "out-of-range dedup_window_secs falls back to default 30s" [ "$(wc -l < "$opened_record" | tr -d ' ')" -eq 1 ]

# owo config get stub: overrides harness.toml, explicit runtime env overrides config get, and never calls retired export-env
owo_bin_dir="$scratch_folder/owo-bin"
mkdir -p "$owo_bin_dir"
cat > "$owo_bin_dir/owo" <<'EOF'
#!/bin/bash
set -euo pipefail
if [ "${1:-}" = "config" ] && [ "${2:-}" = "export-env" ]; then
    echo "retired owo config export-env must not be called" >&2
    exit 99
fi
if [ "${1:-}" = "config" ] && [ "${2:-}" = "get" ]; then
    if [ "${FAKE_OWO_FAIL:-0}" = "1" ]; then
        echo "owo: config error" >&2
        exit 1
    fi
    printf '%s\n' "$FAKE_OWO_CONFIG_JSON"
    exit 0
fi
exit 1
EOF
chmod +x "$owo_bin_dir/owo"

export_owo_dir="$scratch_folder/export-owo"
export_hist_dir="$scratch_folder/export-history"
rm -f "$opened_record"
fake_cfg_json="$(python3 -c 'import json,sys; print(json.dumps({"config_rev":1,"config":{"workspace.owo_home":sys.argv[1],"artifact.history_dir":sys.argv[2],"artifact.dedup_window_secs":0,"artifact.strict_csp":False,"artifact.opener":"browser"}}))' "$export_owo_dir" "$export_hist_dir")"
env -i HOME="$cfg_home" PATH="$owo_bin_dir:$fake_bin:$clean_sys_path" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" FAKE_OWO_CONFIG_JSON="$fake_cfg_json" bash "$script_path" open "From Config" "$ext_html" > /dev/null 2>&1
env -i HOME="$cfg_home" PATH="$owo_bin_dir:$fake_bin:$clean_sys_path" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" FAKE_OWO_CONFIG_JSON="$fake_cfg_json" bash "$script_path" open "From Config" "$ext_html" > /dev/null 2>&1
check "owo config get history_dir and strict_csp=false apply" cmp -s "$ext_html" "$export_hist_dir/from-config/index.html"
check "owo config get dedup_window_secs=0 applies" [ "$(wc -l < "$opened_record" | tr -d ' ')" -eq 2 ]

# Explicit runtime env overrides owo config get
explicit_hist_dir="$scratch_folder/explicit-history"
rm -f "$opened_record"
env -i HOME="$cfg_home" OWO_ARTIFACT_HISTORY_DIR="$explicit_hist_dir" OWO_ARTIFACT_DEDUP_WINDOW_SECS=30 PATH="$owo_bin_dir:$fake_bin:$clean_sys_path" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" FAKE_OWO_CONFIG_JSON="$fake_cfg_json" bash "$script_path" open "Env Wins" "$ext_html" > /dev/null 2>&1
env -i HOME="$cfg_home" OWO_ARTIFACT_HISTORY_DIR="$explicit_hist_dir" OWO_ARTIFACT_DEDUP_WINDOW_SECS=30 PATH="$owo_bin_dir:$fake_bin:$clean_sys_path" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" FAKE_OWO_CONFIG_JSON="$fake_cfg_json" bash "$script_path" open "Env Wins" "$ext_html" > /dev/null 2>&1
check "explicit OWO_ARTIFACT_HISTORY_DIR overrides owo config get" cmp -s "$ext_html" "$explicit_hist_dir/env-wins/index.html"
check "explicit OWO_ARTIFACT_DEDUP_WINDOW_SECS overrides owo config get" [ "$(wc -l < "$opened_record" | tr -d ' ')" -eq 1 ]

# Failing owo config get falls back cleanly to harness.toml
cat > "$cfg_toml" <<'EOF'
schema_version = 1
[artifact]
history_dir = "~/fallback-hist"
EOF
chmod 0600 "$cfg_toml"
rm -f "$opened_record"
env -i HOME="$cfg_home" PATH="$owo_bin_dir:$fake_bin:$clean_sys_path" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" FAKE_OWO_FAIL=1 bash "$script_path" open "Fallback Ok" "$scratch_folder/page.html" > /dev/null 2>&1
check "failing owo config get falls back cleanly to harness.toml" cmp -s "$scratch_folder/page.html" "$cfg_home/fallback-hist/fallback-ok/index.html"

# Review regression tests: [[array_of_tables]] isolation, auto_execute_in_zone_b, dedup overflow, OWO_ARTIFACT_OPENER env, strict_csp edge cases, pull staging
cat > "$cfg_toml" <<'EOF'
schema_version = 1
[artifact]
strict_csp = true
[[other]]
strict_csp = false
dedup_window_secs = 0
EOF
chmod 0600 "$cfg_toml"
set +e
env -i HOME="$cfg_home" PATH="$fake_bin:$clean_sys_path" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" bash "$script_path" open "Array Table" "$ext_html" > /dev/null 2>&1
at_rc=$?
set -e
check "[[other]] array-of-tables does not leak into [artifact]" [ "$at_rc" -ne 0 ]

cat > "$cfg_toml" <<'EOF'
schema_version = 1
[workspace]
auto_execute_in_zone_b = true
[artifact]
strict_csp = false
EOF
chmod 0600 "$cfg_toml"
set +e
env -i HOME="$cfg_home" PATH="$fake_bin:$clean_sys_path" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" bash "$script_path" open "Zone B True" "$ext_html" > /dev/null 2>&1
zb_true_rc=$?
set -e
check "workspace.auto_execute_in_zone_b=true is accepted (matches harness-core)" [ "$zb_true_rc" -eq 0 ]

cat > "$cfg_toml" <<'EOF'
schema_version = 1
[workspace]
auto_execute_in_zone_b = "yes"
[artifact]
strict_csp = false
EOF
chmod 0600 "$cfg_toml"
set +e
env -i HOME="$cfg_home" PATH="$fake_bin:$clean_sys_path" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" bash "$script_path" open "Zone B Invalid" "$ext_html" > /dev/null 2>&1
zb_bad_rc=$?
set -e
check "non-boolean workspace.auto_execute_in_zone_b fails closed" [ "$zb_bad_rc" -ne 0 ]

# OWO_CONFIG_DIR override is honored (parity with harness-core::paths::resolve_config_dir)
alt_cfg_dir="$scratch_folder/alt-cfg"
mkdir -p "$alt_cfg_dir"
chmod 0700 "$alt_cfg_dir"
cat > "$alt_cfg_dir/harness.toml" <<'EOF'
schema_version = 1
[artifact]
history_dir = "~/from-owo-config-dir"
EOF
chmod 0600 "$alt_cfg_dir/harness.toml"
env -i HOME="$cfg_home" OWO_CONFIG_DIR="$alt_cfg_dir" PATH="$fake_bin:$clean_sys_path" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" bash "$script_path" open "Alt Cfg" "$scratch_folder/page.html" > /dev/null 2>&1
check "OWO_CONFIG_DIR overrides ~/.config/owo for harness.toml" cmp -s "$scratch_folder/page.html" "$cfg_home/from-owo-config-dir/alt-cfg/index.html"

cat > "$cfg_toml" <<'EOF'
schema_version = 1
[artifact]
dedup_window_secs = 18446744073709551616
EOF
chmod 0600 "$cfg_toml"
rm -f "$opened_record"
env -i HOME="$cfg_home" PATH="$fake_bin:$clean_sys_path" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" bash "$script_path" open "Dedup Overflow" "$scratch_folder/page.html" > /dev/null 2>&1
env -i HOME="$cfg_home" PATH="$fake_bin:$clean_sys_path" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" bash "$script_path" open "Dedup Overflow" "$scratch_folder/page.html" > /dev/null 2>&1
check "64-bit overflowing dedup_window_secs falls back to default 30s" [ "$(wc -l < "$opened_record" | tr -d ' ')" -eq 1 ]

# OWO_ARTIFACT_OPENER runtime env overrides owo config get
rm -f "$mux_ctl_log" "$browser_log"
env -i HOME="$mux_home" PATH="$owo_bin_dir:$mux_bin:$fake_bin:$clean_sys_path" DISPLAY=:0 TERM_PROGRAM=OwO-Mux OWO_ARTIFACT_OPENER=browser FAKE_OWO_CONFIG_JSON='{"config_rev":1,"config":{"artifact.opener":"owo-mux"}}' FAKE_OWO_MUX_LOG="$mux_ctl_log" FAKE_BROWSER_LOG="$browser_log" bash "$script_path" open "Env Opener" "$scratch_folder/page.html" > /dev/null 2>&1
check "OWO_ARTIFACT_OPENER=browser runtime env overrides owo config get" [ ! -s "$mux_ctl_log" ]
check "OWO_ARTIFACT_OPENER=browser launches OS browser" [ "$(cat "$browser_log" 2>/dev/null || true)" = "$mux_artifact_folder/env-opener/index.html" ]

# strict_csp catches multi-line <link> and srcset, allows data-src= and query-param src=
multiline_link_html="$scratch_folder/multiline-link.html"
printf '<html><head><link\n rel="stylesheet"\n href="https://cdn.example.com/a.css"></head></html>\n' > "$multiline_link_html"
set +e
env -i HOME="$cfg_home" PATH="$fake_bin:$clean_sys_path" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" bash "$script_path" open "Multiline Link" "$multiline_link_html" > /dev/null 2>&1
ml_rc=$?
set -e
check "strict_csp rejects multi-line <link> external href" [ "$ml_rc" -ne 0 ]

srcset_html="$scratch_folder/srcset.html"
printf '<html><body><img srcset="local.png 1x, https://cdn.example.com/hi.png 2x"></body></html>\n' > "$srcset_html"
set +e
env -i HOME="$cfg_home" PATH="$fake_bin:$clean_sys_path" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" bash "$script_path" open "Srcset Ext" "$srcset_html" > /dev/null 2>&1
ss_rc=$?
set -e
check "strict_csp rejects external img srcset" [ "$ss_rc" -ne 0 ]

safe_attrs_html="$scratch_folder/safe-attrs.html"
printf '<html><body><div data-src="https://example.com/x"></div><a href="https://example.com/?src=https://a">ok</a></body></html>\n' > "$safe_attrs_html"
rm -f "$opened_record"
env -i HOME="$cfg_home" PATH="$fake_bin:$clean_sys_path" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" bash "$script_path" open "Safe Attrs" "$safe_attrs_html" > /dev/null 2>&1
check "strict_csp allows data-src and query-param src in <a>" [ "$(cat "$opened_record" 2>/dev/null || true)" = "$cfg_home/.owo/artifacts/safe-attrs/index.html" ]

# pull staging: rejecting a remote HTML via strict_csp must not clobber an existing stored copy
cp "$ext_html" "$scratch_folder/remotes/devbox/.owo/artifacts/latest.html"
set +e
run_local pull devbox > /dev/null 2>&1
pull_csp_rc=$?
set -e
check "pull rejects remote HTML violating strict_csp" [ "$pull_csp_rc" -ne 0 ]
check "pull failure preserves previously stored devbox-latest/index.html" grep -qF "from devbox" "$artifact_folder/devbox-latest/index.html"

if [ "$failure_count" -ne 0 ]; then
    echo "$failure_count check(s) failed"
    exit 1
fi
echo "all checks passed"
