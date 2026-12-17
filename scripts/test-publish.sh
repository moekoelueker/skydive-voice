#!/bin/bash
# scripts/test-publish.sh: tests scripts/publish-update.sh with no network and no GitHub.
# ./build.sh test runs it. Each case builds a throwaway world in a temporary folder:
#   src/        a git repository holding the real publish-update.sh, verify-release.sh and feed
#               helpers, with stand-ins for build.sh, release.sh and rehearse-update.sh
#   origin.git  a bare repository standing in for github.com/moekoelueker/skydive-voice
#   public/     a clone of it whose origin URL is the real GitHub URL
#   gh/         the stand-in GitHub's releases: v1.0.0 published and latest
#   bin/        stand-ins for gh, curl, xcrun and spctl, and a git that sends push, fetch and
#               ls-remote to origin.git (https and ssh refused); every call is logged
# The publish runs under env -i with bin/ first and no folder that holds the real gh, so no
# network, GitHub or notarization is reachable. Prints one PASS line, or FAIL with the output.
set -euo pipefail
cd "$(dirname "$0")/.."
repo_root=$PWD
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
real_git=$(command -v git)
real_python=$(command -v python3)
base=$(mktemp -d "${TMPDIR:-/tmp}/skydive-voice-publish-test.XXXXXX")
base=$(cd "$base" && pwd -P)
fake_servers=()
cleanup() {
  local pid
  for pid in ${fake_servers[@]+"${fake_servers[@]}"}; do kill "$pid" 2>/dev/null || true; done
  # PUBLISH_TEST_KEEP=1 keeps the worlds for a look (each world's output is in <world>/out).
  if [[ "${PUBLISH_TEST_KEEP:-0}" == 1 ]]; then echo "kept: $base" >&2; return; fi
  if [[ -n "$base" && -d "$base" ]]; then chmod -R u+rwx "$base" 2>/dev/null || true; rm -rf "$base"; fi
}
trap cleanup EXIT
trap 'exit 130' INT TERM

T=""; status=0; cases=0
extra=(); shell=(/bin/bash)
identity_name=Publisher; identity_email=12345+publisher@users.noreply.github.com
fail_test() {
  echo "FAIL publish tests: $*" >&2
  if [[ -n "$T" && -f "$T/out" ]]; then sed 's/^/  | /' "$T/out" >&2; fi
  if [[ -n "$T" && -f "$T/calls.log" ]]; then sed 's/^/  call: /' "$T/calls.log" >&2; fi
  exit 1
}
fixture_git() { git -c user.name=Fixture -c user.email=fixture@example.com "$@"; }

# ---------------------------------------------------------------- stand-ins
write_stubs() {
  mkdir -p "$T/bin" "$T/tmp"
  ln -s "$real_python" "$T/bin/python3"
  cat > "$T/bin/git" <<'EOF'
#!/bin/bash
# Local commands go to the real git. push, fetch and ls-remote go to the fixture's origin.git
# (the GitHub URL is rewritten for that one call; https and ssh are refused) and are logged.
args=("$@"); i=0; sub=""
while (( i < ${#args[@]} )); do
  case ${args[i]} in
    -C|-c|--git-dir|--work-tree) i=$((i + 2)) ;;
    -*) i=$((i + 1)) ;;
    *) sub=${args[i]}; break ;;
  esac
done
case $sub in
  push|fetch|ls-remote|pull)
    echo "git $sub ${args[*]:$((i + 1))}" >> "$STUB_DIR/calls.log"
    if [[ " ${STUB_FAIL:-} " == *" $sub "* ]]; then echo "stub git: $sub failed (injected)" >&2; exit 1; fi
    "$REAL_GIT" -c "url.$STUB_DIR/origin.git.insteadOf=https://github.com/moekoelueker/skydive-voice.git" \
      -c protocol.https.allow=never -c protocol.ssh.allow=never -c protocol.git.allow=never "$@"
    rc=$?
    if [[ $sub == push && " ${STUB_FAIL:-} " == *" push-after "* ]]; then echo "stub git: connection lost after the push" >&2; exit 1; fi
    exit $rc ;;
  *) exec "$REAL_GIT" "$@" ;;
esac
EOF
  cat > "$T/bin/gh" <<'EOF'
#!/bin/bash
# Releases are folders under $STUB_DIR/gh/<tag> (assets/ and a draft marker); gh/latest names
# the latest published release.
set -euo pipefail
state=$STUB_DIR/gh
echo "gh $*" >> "$STUB_DIR/calls.log"
injected() { [[ " ${STUB_FAIL:-} " == *" $1 "* ]]; }
if [[ ${1:-} == auth ]]; then exit 0; fi
[[ ${1:-} == release && $# -ge 3 ]] || { echo "stub gh: unsupported: $*" >&2; exit 1; }
sub=$2; tag=$3; shift 3
repo=""; draft=""; latest=0; clobber=0; dir=""; pattern=""; files=(); title=""; notes_file=""; json_fields=""
has_title=0; has_notes=0
while [[ $# -gt 0 ]]; do
  case $1 in
    --repo|-R) repo=$2; shift 2 ;;
    --draft) draft=true; shift ;;
    --draft=*) draft=${1#--draft=}; shift ;;
    --latest) latest=1; shift ;;
    --clobber) clobber=1; shift ;;
    --verify-tag) shift ;;
    --title) title=$2; has_title=1; shift 2 ;;
    --notes-file) notes_file=$2; has_notes=1; shift 2 ;;
    --json) json_fields=$2; shift 2 ;;
    --dir|-D) dir=$2; shift 2 ;;
    --pattern|-p) pattern=$2; shift 2 ;;
    -*) echo "stub gh: unknown flag $1" >&2; exit 1 ;;
    *) files+=("$1"); shift ;;
  esac
done
[[ $repo == moekoelueker/skydive-voice ]] || { echo "stub gh: unexpected repository $repo" >&2; exit 1; }
rel=$state/$tag
case $sub in
  view)
    [[ -d $rel ]] || { echo "release not found" >&2; exit 1; }
    # STUB_LAG=N: a new draft is not found by the next N lookups (GitHub's read-after-write lag).
    if [[ -s $rel/lag ]]; then
      left=$(cat "$rel/lag")
      if (( left > 0 )); then echo $((left - 1)) > "$rel/lag"; echo "release not found" >&2; exit 1; fi
    fi
    python3 - "$rel" "$tag" "$json_fields" <<'PY'
import json, os, sys
rel, tag, fields = sys.argv[1:]
names = sorted(os.listdir(os.path.join(rel, 'assets')))
read = lambda name: open(os.path.join(rel, name), encoding='utf-8').read() if os.path.exists(os.path.join(rel, name)) else ''
view = {'tagName': tag, 'isDraft': os.path.exists(os.path.join(rel, 'draft')),
        'assets': [{'name': n} for n in names], 'name': read('title'), 'body': read('body')}
print(json.dumps({k: v for k, v in view.items() if k in fields.split(',')}))
PY
    ;;
  create)
    [[ ! -e $rel ]] || { echo "a release with the same tag name already exists" >&2; exit 1; }
    git --git-dir "$STUB_DIR/origin.git" rev-parse -q --verify "refs/tags/$tag" >/dev/null \
      || { echo "tag $tag does not exist in the remote repository" >&2; exit 1; }
    mkdir -p "$rel/assets"
    if [[ $draft == true ]]; then touch "$rel/draft"; fi
    printf '%s' "$title" > "$rel/title"
    if [[ -n $notes_file ]]; then cp "$notes_file" "$rel/body"; else : > "$rel/body"; fi
    if [[ -n ${STUB_LAG:-} ]]; then echo "$STUB_LAG" > "$rel/lag"; fi
    for f in ${files[@]+"${files[@]}"}; do
      cp "$f" "$rel/assets/"
      if injected create-partial; then echo "stub gh: connection lost while uploading" >&2; exit 1; fi
    done ;;
  upload)
    [[ -d $rel ]] || { echo "release not found" >&2; exit 1; }
    for f in ${files[@]+"${files[@]}"}; do
      name=$(basename "$f")
      [[ ! -e $rel/assets/$name || $clobber == 1 ]] || { echo "asset under the same name already exists: $name" >&2; exit 1; }
      if injected "upload-$name"; then echo "stub gh: uploading $name failed" >&2; exit 1; fi
      cp "$f" "$rel/assets/$name"
      rm -f "$rel/broken-$name"
    done ;;
  download)
    # A broken-<name> marker stands for an upload GitHub never finished: it cannot be downloaded.
    [[ -d $rel ]] || { echo "release not found" >&2; exit 1; }
    [[ -n $pattern && -f $rel/assets/$pattern ]] || { echo "no assets match the file pattern" >&2; exit 1; }
    [[ ! -e $rel/broken-$pattern ]] || { echo "HTTP 404: asset not found" >&2; exit 1; }
    if injected "download-$pattern"; then echo "HTTP 502: Bad Gateway (fixture)" >&2; exit 1; fi
    mkdir -p "$dir"; cp "$rel/assets/$pattern" "$dir/" ;;
  edit)
    [[ -d $rel ]] || { echo "release not found" >&2; exit 1; }
    if injected edit; then echo "stub gh: publishing failed" >&2; exit 1; fi
    if [[ $has_title == 1 ]]; then printf '%s' "$title" > "$rel/title"; fi
    if [[ $has_notes == 1 ]]; then cp "$notes_file" "$rel/body"; fi
    if [[ $draft == false ]]; then
      rm -f "$rel/draft"
      if [[ $latest == 1 ]]; then echo "$tag" > "$state/latest"; fi
    elif [[ $draft == true ]]; then
      touch "$rel/draft"
      python3 - "$state" <<'PY'
import os, sys
state = sys.argv[1]
tags = [t for t in os.listdir(state) if t.startswith('v') and not os.path.exists(os.path.join(state, t, 'draft'))]
open(os.path.join(state, 'latest'), 'w').write(max(tags, key=lambda t: [int(x) for x in t[1:].split('.')]) + '\n' if tags else '')
PY
    fi
    if injected edit-after; then echo "stub gh: connection lost after publishing" >&2; exit 1; fi ;;
  *) echo "stub gh: unsupported release $sub" >&2; exit 1 ;;
esac
EOF
  cat > "$T/bin/curl" <<'EOF'
#!/bin/bash
# Serves the stand-in GitHub's published release assets by URL; any other URL fails.
out=""; fmt=""; url=""
while [[ $# -gt 0 ]]; do
  case $1 in
    -o|--output) out=$2; shift 2 ;;
    -w|--write-out) fmt=$2; shift 2 ;;
    --max-time|--retry|--connect-timeout|-m) shift 2 ;;
    -*) shift ;;
    *) url=$1; shift ;;
  esac
done
echo "curl $url" >> "$STUB_DIR/calls.log"
releases=https://github.com/moekoelueker/skydive-voice/releases
tag=""; name=""
case $url in
  "$releases"/latest/download/*) tag=${STUB_LATEST:-$(cat "$STUB_DIR/gh/latest" 2>/dev/null || true)}; name=${url#"$releases"/latest/download/} ;;
  "$releases"/download/*) rest=${url#"$releases"/download/}; tag=${rest%%/*}; name=${rest#*/} ;;
  *) echo "stub curl: no network in tests ($url)" >&2; if [[ -n $fmt ]]; then printf 000; fi; exit 6 ;;
esac
tag=$(echo "$tag" | tr -d '[:space:]')
file=$STUB_DIR/gh/$tag/assets/$name
if [[ -n $tag && -f $file && ! -e $STUB_DIR/gh/$tag/draft ]]; then code=200; cp "$file" "${out:-/dev/stdout}"
else code=404; if [[ -n $out ]]; then printf 'Not Found' > "$out"; fi; fi
if [[ -n $fmt ]]; then printf '%s' "$code"; fi
exit 0
EOF
  cat > "$T/bin/xcrun" <<'EOF'
#!/bin/bash
echo "xcrun $*" >> "$STUB_DIR/calls.log"
case "$1 ${2:-}" in
  "swift scripts/edsig.swift") exit "${STUB_EDSIG:-0}" ;;
  "stapler validate") exit 0 ;;
  *) echo "stub xcrun: not allowed in tests: $*" >&2; exit 1 ;;
esac
EOF
  cat > "$T/bin/spctl" <<'EOF'
#!/bin/bash
echo "spctl $*" >> "$STUB_DIR/calls.log"
EOF
  chmod +x "$T/bin/git" "$T/bin/gh" "$T/bin/curl" "$T/bin/xcrun" "$T/bin/spctl"
}

write_source() {
  local src=$T/src
  mkdir -p "$src/scripts" "$src/docs/release-notes" "$src/internal" "$src/dist/1.0.0"
  # The live 1.0.0 was built from its own commit; dist/1.0.0/release.json names it (write_github).
  printf 'internal/\ndist/\n.build/\n' > "$src/.gitignore"
  printf 'Skydive Voice 1.0.0, test fixture.\n' > "$src/README.md"
  info_plist 1.0.0 5 > "$src/Info.plist"
  fixture_git -C "$src" init -q -b main
  fixture_git -C "$src" add -A
  fixture_git -C "$src" commit -q -m "Fixture source of 1.0.0"
  base_commit=$(git -C "$src" rev-parse HEAD)
  for f in publish-update.sh verify-release.sh check-feed.sh check-feed-item.py feed-build.py appcast.py release-output.sh rehearsal-baseline.py; do
    cp "$repo_root/scripts/$f" "$src/scripts/$f"
  done
  printf 'Skydive Voice, test fixture.\n' > "$src/README.md"
  printf 'Fixes for the test fixture.\n' > "$src/docs/release-notes/1.0.1.txt"
  info_plist 1.0.1 6 > "$src/Info.plist"
  cat > "$src/build.sh" <<'EOF'
#!/bin/bash
echo "build.sh $*" >> "$STUB_DIR/calls.log"
if env | grep -q '^SHELLOPTS='; then echo "SHELLOPTS seen by build.sh" >> "$STUB_DIR/calls.log"; fi
if [[ " ${STUB_FAIL:-} " == *" tests "* ]]; then echo "FAIL a fixture test"; exit 1; fi
echo "PASS fixture tests"
EOF
  cat > "$src/scripts/rehearse-update.sh" <<'EOF'
#!/bin/bash
echo "rehearse-update.sh $*" >> "$STUB_DIR/calls.log"
# The real rehearsal's own choice when it gets no --from-ref (the same helper, the same
# arguments), recorded so the tests see what it would build 1.0.0 from.
if auto=$(python3 scripts/rehearsal-baseline.py dist Info.plist 2>&1); then
  echo "auto-baseline ${auto%% *}" >> "$STUB_DIR/calls.log"
else
  echo "auto-baseline failed: $auto" >> "$STUB_DIR/calls.log"
fi
[[ ${1:-} == --from-ref && -n ${2:-} ]] || { echo "REHEARSAL FAILED: publish-update.sh passed no --from-ref" >&2; exit 1; }
git cat-file -e "$2^{commit}" 2>/dev/null || { echo "REHEARSAL FAILED: unknown commit $2" >&2; exit 1; }
case " ${STUB_FAIL:-} " in
  *" rehearsal "*) echo "REHEARSAL FAILED: fixture" >&2; exit 1 ;;
  *" rehearsal-silent "*) echo "== done"; exit 0 ;;
  *" rehearsal-server "*)
    python3 -c 'import time; time.sleep(120)' -m http.server 8765 --bind 127.0.0.1 >/dev/null 2>&1 &
    echo $! > "$STUB_DIR/server.pid" ;;
esac
echo "== PASS update rehearsal"
EOF
  cat > "$src/scripts/release.sh" <<'EOF'
#!/bin/bash
# Writes dist/VERSION the way scripts/release.sh does, with fake disk images and a fake
# signature block, through the real appcast.py.
set -euo pipefail
cd "$(dirname "$0")/.."
echo "release.sh $*" >> "$STUB_DIR/calls.log"
if env | grep -q '^SHELLOPTS='; then echo "SHELLOPTS seen by release.sh" >> "$STUB_DIR/calls.log"; fi
version=$1; shift; prepare=0; critical=0
for arg in "$@"; do case $arg in --prepare-only) prepare=1 ;; --critical) critical=1 ;; *) exit 2 ;; esac; done
out=dist/$version
case $(scripts/release-output.sh "$out") in
  finished) echo "Release stopped: $out holds a notarized release" >&2; exit 1 ;;
  replace) rm -rf "$out" ;;
esac
mkdir -p "$out"
build=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' Info.plist)
dmg=$out/Skydive-Voice-$version.dmg
head -c 3000 /dev/urandom > "$dmg"
cp "$dmg" "$out/Skydive-Voice.dmg"
length=$(stat -f%z "$dmg"); sha=$(shasum -a 256 "$dmg" | cut -d' ' -f1)
url=https://github.com/moekoelueker/skydive-voice/releases/download/v$version/Skydive-Voice-$version.dmg
flag=()
if [[ $critical == 1 ]]; then flag=(--critical); fi
python3 scripts/appcast.py --version "$version" --build "$build" --url "$url" --length "$length" \
  --signature ZG1n --output "$out/appcast.xml" --notes "docs/release-notes/$version.txt" --history docs/release-notes ${flag[@]+"${flag[@]}"}
printf '<!-- sparkle-signatures:\nedSignature: ZmVlZA==\nlength: %s\n-->\n' "$(stat -f%z "$out/appcast.xml")" >> "$out/appcast.xml"
python3 - "$out" "$version" "$build" "$url" "$sha" "$length" "$prepare" "$critical" <<'PY'
import hashlib, json, os, subprocess, sys
out, version, build, url, sha, length, prepare, critical = sys.argv[1:]
feed = open(os.path.join(out, 'appcast.xml'), 'rb').read()
commit = subprocess.run(['git', 'rev-parse', 'HEAD'], capture_output=True, text=True).stdout.strip()
dirty = bool(subprocess.run(['git', 'status', '--porcelain'], capture_output=True, text=True).stdout.strip())
json.dump({'version': version, 'build': int(build), 'dmg': 'Skydive-Voice-%s.dmg' % version,
           'stableDmg': 'Skydive-Voice.dmg', 'downloadURL': url,
           'feed': 'https://github.com/moekoelueker/skydive-voice/releases/latest/download/appcast.xml',
           'sha256': sha, 'length': int(length), 'edSignature': 'ZG1n', 'feedLength': len(feed),
           'feedSha256': hashlib.sha256(feed).hexdigest(), 'notarized': prepare == '0',
           'critical': critical == '1', 'sourceCommit': commit, 'sourceDirty': dirty},
          open(os.path.join(out, 'release.json'), 'w'), indent=2)
PY
if [[ " ${STUB_FAIL:-} " == *" release-after "* ]]; then echo "interrupted after writing $out" >&2; exit 1; fi
echo "built $out"
EOF
  chmod +x "$src/build.sh" "$src/scripts/"*.sh "$src/scripts/"*.py
  head -c 200 /dev/urandom > "$T/backup.age"
  chmod 000 "$T/backup.age"
  cat > "$src/internal/publish.env" <<EOF
# test settings
PUBLIC_CLONE=$T/public
KEY_BACKUP="$T/backup.age"
PUBLISH_NAME=$identity_name
PUBLISH_EMAIL=$identity_email
EOF
  printf '# private text\nSecret Person\nprivate-project-x\n' > "$src/internal/public-denylist.txt"
  fixture_git -C "$src" add -A
  fixture_git -C "$src" commit -q -m "Fixture source"
}

info_plist() { # info_plist <version> <build>
  cat <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.zenalabs.SkydiveVoice</string>
<key>CFBundleShortVersionString</key><string>$1</string>
<key>CFBundleVersion</key><string>$2</string>
<key>SUFeedURL</key><string>https://github.com/moekoelueker/skydive-voice/releases/latest/download/appcast.xml</string>
<key>SUPublicEDKey</key><string>fixture-public-key</string>
</dict></plist>
EOF
}

write_github() {
  local seed=$T/seed rel=$T/gh/v1.0.0/assets
  fixture_git init -q -b main "$seed"
  printf 'Skydive Voice 1.0.0\n' > "$seed/README.md"
  fixture_git -C "$seed" add -A
  git -C "$seed" -c user.name="$identity_name" -c user.email="$identity_email" commit -q -m "Skydive Voice 1.0.0"
  git -C "$seed" -c user.name="$identity_name" -c user.email="$identity_email" tag -a v1.0.0 -m "Skydive Voice 1.0.0"
  git init -q --bare -b main "$T/origin.git"
  git -C "$seed" push -q "$T/origin.git" refs/heads/main refs/tags/v1.0.0
  git clone -q "$T/origin.git" "$T/public"
  git -C "$T/public" remote set-url origin https://github.com/moekoelueker/skydive-voice.git
  mkdir -p "$rel"
  head -c 2000 /dev/urandom > "$rel/Skydive-Voice-1.0.0.dmg"
  cp "$rel/Skydive-Voice-1.0.0.dmg" "$rel/Skydive-Voice.dmg"
  python3 "$repo_root/scripts/appcast.py" --version 1.0.0 --build 5 --length 2000 --signature ZG1n \
    --url https://github.com/moekoelueker/skydive-voice/releases/download/v1.0.0/Skydive-Voice-1.0.0.dmg --output "$rel/appcast.xml"
  printf '<!-- sparkle-signatures:\nedSignature: ZmVlZA==\nlength: %s\n-->\n' "$(stat -f%z "$rel/appcast.xml")" >> "$rel/appcast.xml"
  echo v1.0.0 > "$T/gh/latest"
  printf '{"version": "1.0.0", "build": 5, "feedLength": %s, "feedSha256": "%s", "notarized": true, "sourceCommit": "%s", "sourceDirty": false}\n' \
    "$(stat -f%z "$rel/appcast.xml")" "$(shasum -a 256 "$rel/appcast.xml" | cut -d' ' -f1)" "$base_commit" > "$T/src/dist/1.0.0/release.json"
}

world() { # world <name>: a fresh fixture in $T
  T=$base/$1
  mkdir -p "$T"
  : > "$T/calls.log"
  write_stubs
  write_source
  write_github
  extra=(); shell=(/bin/bash)
}

# publish <arguments>: runs the fixture's publish-update.sh; output in $T/out, exit in $status.
publish() {
  set +e
  (cd "$T/src" && env -i HOME="$HOME" USER="${USER:-}" LOGNAME="${LOGNAME:-}" LANG=en_US.UTF-8 \
    PATH="$T/bin:/usr/bin:/bin:/usr/sbin:/sbin" TMPDIR="$T/tmp" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 \
    STUB_DIR="$T" REAL_GIT="$real_git" PUBLISH_VERIFY_TIMEOUT=0 PUBLISH_VERIFY_INTERVAL=0 PUBLISH_LOOKUP_INTERVAL=0 ${extra[@]+"${extra[@]}"} \
    "${shell[@]}" scripts/publish-update.sh "$@") > "$T/out" 2>&1
  status=$?
  set -e
  { echo "### publish $* (${extra[*]+${extra[*]}}) -> exit $status"; cat "$T/out"; } >> "$T/all-out"
  cases=$((cases + 1))
}
expect_status() { # expect_status <0|nonzero|N> <what>
  case $1 in
    0) [[ $status == 0 ]] || fail_test "$2: exit $status, expected success" ;;
    nonzero) [[ $status != 0 ]] || fail_test "$2: succeeded, expected a refusal" ;;
    *) [[ $status == "$1" ]] || fail_test "$2: exit $status, expected $1" ;;
  esac
}
expect_out() { grep -qF -- "$1" "$T/out" || fail_test "$2: the output lacks \"$1\""; }
expect_not_out() { ! grep -qiF -- "$1" "$T/out" || fail_test "$2: the output shows \"$1\""; }
expect_stop() { # the last line says what stopped it
  expect_status nonzero "$2"
  tail -1 "$T/out" | grep -q '^Publish stopped: ' || fail_test "$2: the last line is not one clear \"Publish stopped\" line"
  expect_out "$1" "$2"
}
expect_call() { grep -qE -- "$1" "$T/calls.log" || fail_test "$2: no call matching $1"; }
expect_no_call() { ! grep -qE -- "$1" "$T/calls.log" || fail_test "$2: unexpected call matching $1"; }
count_calls() { grep -cE -- "$1" "$T/calls.log" || true; }
# expect_baseline <what>: every rehearsal ran from 1.0.0's own source commit (dist/1.0.0/release.json),
# passed by publish-update.sh, and the rehearsal's own choice without --from-ref agrees.
expect_baseline() {
  local line
  [[ "$(count_calls '^rehearse-update\.sh')" -ge 1 ]] || fail_test "$1: no rehearsal ran"
  while IFS= read -r line; do
    [[ "$line" == "rehearse-update.sh --from-ref $base_commit" ]] || fail_test "$1: the rehearsal ran as \"$line\", not from 1.0.0's commit $base_commit"
  done < <(grep '^rehearse-update\.sh' "$T/calls.log")
  while IFS= read -r line; do
    [[ "$line" == "auto-baseline $base_commit" ]] || fail_test "$1: without --from-ref the rehearsal would start from \"$line\", not 1.0.0's commit"
  done < <(grep '^auto-baseline' "$T/calls.log")
}
expect_order() { # expect_order <what> <pattern>...: first matches, in this order, in calls.log
  local what=$1 previous=0 line pattern
  shift
  for pattern in "$@"; do
    line=$(grep -nE -- "$pattern" "$T/calls.log" | head -1 | cut -d: -f1 || true)
    [[ -n "$line" && "$line" -gt "$previous" ]] || fail_test "$what: \"$pattern\" missing or out of order"
    previous=$line
  done
}
world_state() { # every ref of GitHub and the clone, the clone's status, and the stand-in GitHub's files
  git --git-dir "$T/origin.git" for-each-ref
  git -C "$T/public" for-each-ref
  git -C "$T/public" rev-parse HEAD
  git -C "$T/public" status --porcelain --untracked-files=all
  (cd "$T/gh" && find . -type f -exec shasum -a 256 {} \; | sort)
}
expect_published() { # the end state of a good publish of 1.0.1
  local what=$1 commit tag_object
  commit=$(git --git-dir "$T/origin.git" rev-parse refs/heads/main)
  [[ "$(git --git-dir "$T/origin.git" rev-parse "$commit^{tree}")" == "$(git -C "$T/src" rev-parse 'HEAD^{tree}')" ]] \
    || fail_test "$what: GitHub's main does not hold the source tree"
  [[ "$(git --git-dir "$T/origin.git" rev-parse "$commit^")" == "$(git --git-dir "$T/origin.git" rev-parse 'refs/tags/v1.0.0^{commit}')" ]] \
    || fail_test "$what: the snapshot is not one commit on top of 1.0.0"
  tag_object=$(git --git-dir "$T/origin.git" rev-parse refs/tags/v1.0.1)
  [[ "$(git --git-dir "$T/origin.git" cat-file -t "$tag_object")" == tag ]] || fail_test "$what: v1.0.1 is not an annotated tag"
  [[ "$(git --git-dir "$T/origin.git" rev-parse 'refs/tags/v1.0.1^{commit}')" == "$commit" ]] || fail_test "$what: v1.0.1 is not on main"
  git --git-dir "$T/origin.git" log -1 --format='%an <%ae>|%cn <%ce>' "$commit" | grep -qxF "$identity_name <$identity_email>|$identity_name <$identity_email>" \
    || fail_test "$what: the commit is not by the noreply identity"
  git --git-dir "$T/origin.git" cat-file tag "$tag_object" | grep -q "^tagger $identity_name <$identity_email> " \
    || fail_test "$what: the tagger is not the noreply identity"
  [[ ! -e "$T/gh/v1.0.1/draft" && "$(cat "$T/gh/latest")" == v1.0.1 ]] || fail_test "$what: v1.0.1 is not the published latest release"
  [[ "$(ls "$T/gh/v1.0.1/assets" | tr '\n' ' ')" == "Skydive-Voice-1.0.1.dmg Skydive-Voice.dmg appcast.xml " ]] \
    || fail_test "$what: the release does not hold exactly the two disk images and the feed"
  cmp -s "$T/gh/v1.0.1/assets/appcast.xml" "$T/src/dist/1.0.1/appcast.xml" || fail_test "$what: the published feed is not dist/1.0.1/appcast.xml"
  cmp -s "$T/gh/v1.0.1/assets/Skydive-Voice.dmg" "$T/src/dist/1.0.1/Skydive-Voice-1.0.1.dmg" || fail_test "$what: the stable disk image differs"
  expect_no_call 'notarytool' "$what"
  expect_no_call 'SHELLOPTS seen' "$what"
}

# ---------------------------------------------------------------- feed helpers
feeds=$base/feeds; mkdir -p "$feeds"
for flag in "" --critical; do
  python3 scripts/appcast.py --version 1.0.1 --build 6 --url https://example.com/a.dmg --length 10 --signature ZG1n \
    --output "$feeds/feed$flag.xml" $flag
done
grep -q '<sparkle:criticalUpdate />' "$feeds/feed--critical.xml" || fail_test "appcast.py --critical writes no <sparkle:criticalUpdate/>"
! grep -q criticalUpdate "$feeds/feed.xml" || fail_test "appcast.py writes criticalUpdate without --critical"
manifest() { # manifest <critical: true|false|absent>
  local field=""
  [[ $1 == absent ]] || field=", \"critical\": $1"
  printf '{"version": "1.0.1", "build": 6, "downloadURL": "https://example.com/a.dmg", "length": 10, "edSignature": "ZG1n"%s}\n' "$field" > "$feeds/release.json"
}
item() { python3 scripts/check-feed-item.py "$feeds/$1" "$feeds/release.json" >/dev/null 2>&1; }
manifest true;   item feed--critical.xml || fail_test "a critical feed with critical true fails check-feed-item.py"
                 ! item feed.xml || fail_test "a plain feed passes when release.json says critical"
manifest false;  item feed.xml || fail_test "a plain feed with critical false fails"
                 ! item feed--critical.xml || fail_test "a critical feed passes when release.json says not critical"
manifest absent; item feed.xml || fail_test "a manifest without critical (1.0.0) does not count as not critical"
                 ! item feed--critical.xml || fail_test "a critical feed passes a manifest without critical"
# A critical release has <sparkle:criticalUpdate/> as a direct child of <item>. One nested deeper
# (Sparkle 1's <sparkle:tags> form, which Sparkle 2 still reads as critical) fails either way.
python3 - "$feeds/feed.xml" "$feeds/feed-nested.xml" <<'EOF'
import sys
s = open(sys.argv[1]).read()
s = s.replace('<sparkle:version>', '<sparkle:tags><sparkle:criticalUpdate /></sparkle:tags>\n      <sparkle:version>', 1)
open(sys.argv[2], 'w').write(s)
EOF
manifest true;   ! item feed-nested.xml || fail_test "a criticalUpdate nested below <item> passes as critical"
manifest false;  ! item feed-nested.xml || fail_test "a criticalUpdate nested below <item> passes as not critical"

# Release notes with history (docs/release-notes/README.md): "What's new in X" with X's items,
# then "Earlier updates" with up to three older versions, newest first, each with its line 1.
notes=$base/notes
history_feed() { # history_feed <folder>: prints the item description of a feed for 1.2.0
  python3 scripts/appcast.py --version 1.2.0 --build 9 --url https://example.com/a.dmg --length 10 --signature ZG1n \
    --notes "$1/1.2.0.txt" --history "$1" --output "$1/feed.xml" || return 1
  python3 -c 'import sys, xml.etree.ElementTree as ET; print(ET.parse(sys.argv[1]).getroot().findtext("channel/item/description"))' "$1/feed.xml"
}
for set in 0 1 4; do
  mkdir -p "$notes/$set"
  printf "Faster starts.\n- Answers start sooner after you're back.\n\nThe pill remembers its place.\n" > "$notes/$set/1.2.0.txt"
  # Never listed: a later version, this README and files that are not VERSION.txt.
  printf 'Not out yet.\nLater.\n' > "$notes/$set/1.3.0.txt"
  printf '# Release notes\n' > "$notes/$set/README.md"
  printf 'Draft.\n' > "$notes/$set/draft.txt"
done
printf 'First public release.\nEverything.\n' > "$notes/1/1.0.0.txt"
printf 'Ten.\nA.\n' > "$notes/4/1.0.10.txt"; printf 'Nine & more.\nB.\n' > "$notes/4/1.0.9.txt"
printf 'Two.\n' > "$notes/4/1.0.2.txt"; printf 'Old.\nC.\n' > "$notes/4/0.9.0.txt"
whats_new="<h3>What's new in 1.2.0</h3><ul><li>Answers start sooner after you're back.</li><li>The pill remembers its place.</li></ul>"
[[ "$(history_feed "$notes/0")" == "$whats_new" ]] || fail_test "notes with no earlier version: $(history_feed "$notes/0" 2>&1)"
[[ "$(history_feed "$notes/1")" == "$whats_new<h3>Earlier updates</h3><ul><li>1.0.0: First public release.</li></ul>" ]] \
  || fail_test "notes with one earlier version: $(history_feed "$notes/1" 2>&1)"
[[ "$(history_feed "$notes/4")" == "$whats_new<h3>Earlier updates</h3><ul><li>1.0.10: Ten.</li><li>1.0.9: Nine &amp; more.</li><li>1.0.2: Two.</li></ul>" ]] \
  || fail_test "notes with four earlier versions (three newest, newest first): $(history_feed "$notes/4" 2>&1)"
# The feed with history still describes its release.
printf '{"version": "1.2.0", "build": 9, "downloadURL": "https://example.com/a.dmg", "length": 10, "edSignature": "ZG1n", "critical": false}\n' > "$notes/4/release.json"
python3 scripts/check-feed-item.py "$notes/4/feed.xml" "$notes/4/release.json" || fail_test "a feed with history fails check-feed-item.py"
# The notes that ship follow the convention: line 1 one short sentence, items after it.
for file in docs/release-notes/*; do
  name=${file##*/}
  [[ $name == README.md ]] && continue
  [[ $name =~ ^[0-9]+\.[0-9]+\.[0-9]+\.txt$ ]] || fail_test "$file is not named VERSION.txt"
  summary=$(head -1 "$file")
  [[ -n "$summary" && ${#summary} -le 100 && "$summary" == *. && "$summary" != *". "* ]] \
    || fail_test "$file: line 1 must be one short sentence ending in a period: $summary"
  [[ $(grep -c . "$file") -ge 2 ]] || fail_test "$file has no items after its summary"
  ! grep -q $'\xe2\x80\x94' "$file" || fail_test "$file has an em dash"
done
[[ "$(python3 scripts/appcast.py --version 1.0.1 --build 6 --url https://example.com/a.dmg --length 10 --signature ZG1n \
      --notes docs/release-notes/1.0.1.txt --history docs/release-notes --output "$feeds/real.xml" \
      && python3 -c 'import sys, xml.etree.ElementTree as ET; print(ET.parse(sys.argv[1]).getroot().findtext("channel/item/description"))' "$feeds/real.xml")" \
  == *"<h3>Earlier updates</h3><ul><li>1.0.0: First public release.</li></ul>" ]] || fail_test "the 1.0.1 feed does not list 1.0.0 as an earlier update"

# ---------------------------------------------------------------- rehearsal baseline
# scripts/rehearsal-baseline.py: the rehearsal builds its "1.0.0" from the release users have now,
# never from a dry run's prepare-only output or the release being published.
bl=$base/baseline; mkdir -p "$bl/dist"
info_plist 1.0.1 6 > "$bl/Info.plist"
commit_for() { printf '%s%039d' "$1" 0; }   # a 40-digit stand-in commit per digit
release_manifest() { # release_manifest <folder> <version> <build> <notarized> <digit> [<dirty>]
  mkdir -p "$bl/dist/$1"
  printf '{"version": "%s", "build": %s, "notarized": %s, "sourceCommit": "%s", "sourceDirty": %s}\n' \
    "$2" "$3" "$4" "$(commit_for "$5")" "${6:-false}" > "$bl/dist/$1/release.json"
}
pick() { python3 scripts/rehearsal-baseline.py "$bl/dist" "$bl/Info.plist" "$@" 2>&1; }
expect_pick() { # expect_pick <digit> <what> [live version and build]
  local digit=$1 what=$2 out
  shift 2
  out=$(pick "$@") || fail_test "$what: no baseline ($out)"
  [[ "${out%% *}" == "$(commit_for "$digit")" ]] || fail_test "$what: picked \"$out\""
}
expect_no_pick() { # expect_no_pick <text> <what> [live version and build]
  local text=$1 what=$2 out
  shift 2
  if out=$(pick "$@"); then fail_test "$what: picked \"$out\""; fi
  [[ "$out" == *"$text"* ]] || fail_test "$what: the refusal does not say \"$text\": $out"
}
expect_no_pick "--from-ref" "an empty dist"
release_manifest 1.0.0 1.0.0 5 true 1
expect_pick 1 "the live release alone"
[[ "$(pick)" == "$(commit_for 1) 1.0.0 5" ]] || fail_test "the baseline line is not \"commit version build\": $(pick)"
release_manifest 1.0.1 1.0.1 6 false 2
expect_pick 1 "after a dry run (dist/1.0.1 prepare-only)"
release_manifest 1.0.1 1.0.1 6 true 2
expect_pick 1 "on a resume after release.sh (dist/1.0.1 notarized)"
release_manifest 1.0.2 1.0.2 7 true 3
release_manifest 0.9.0 0.9.0 4 true 4
release_manifest 1.0.0-old 1.0.0 5 true 5
expect_pick 1 "with older, newer and misfiled manifests"
release_manifest 1.0.0 1.0.0 5 true 1 true
expect_pick 4 "1.0.0 built from a dirty tree does not count"
release_manifest 1.0.0 1.0.0 5 false 1
expect_pick 4 "1.0.0 not notarized does not count"
info_plist 1.0.10 12 > "$bl/Info.plist"
release_manifest 1.0.9 1.0.9 11 true 6
expect_pick 6 "versions compare as numbers (1.0.9 below 1.0.10)"
info_plist 1.0.1 6 > "$bl/Info.plist"
rm -rf "$bl/dist/0.9.0" "$bl/dist/1.0.9"
expect_no_pick "--from-ref" "only prepare-only, newer or misfiled manifests"
release_manifest 1.0.0 1.0.0 5 true 1
expect_pick 1 "the live feed's version and build" 1.0.0 5
expect_no_pick "build 5" "a live build that is not the manifest's" 1.0.0 4
expect_no_pick "dist/0.9.9/release.json" "a live version without a local manifest" 0.9.9 3
expect_no_pick "not older" "a live version that is not below Info.plist's" 1.0.1 6
release_manifest 1.0.0 1.0.0 5 false 1
expect_no_pick "not notarized" "the live version's manifest from a dry run" 1.0.0 5

# ---------------------------------------------------------------- dry run
world dry
before=$(world_state)
publish 1.0.1 --dry-run
expect_status 0 "dry run"
[[ "$(world_state)" == "$before" ]] || fail_test "the dry run changed GitHub, the stand-in releases or the public clone"
expect_call '^release\.sh 1\.0\.1 --prepare-only$' "the dry run uses release.sh --prepare-only"
expect_no_call '^git push' "the dry run pushes nothing"
expect_no_call '^gh release (create|upload|edit|delete)' "the dry run changes no release"
expect_no_call 'notarytool' "the dry run notarizes nothing"
expect_order "dry run order" '^build\.sh test' '^rehearse-update\.sh' '^release\.sh'
expect_out "push --atomic --no-follow-tags origin refs/heads/main refs/tags/v1.0.1" "the dry run prints the push"
expect_out "would run: gh release create v1.0.1 --repo moekoelueker/skydive-voice --draft --verify-tag" "the dry run prints the draft release"
expect_out "would run: gh release upload v1.0.1 --repo moekoelueker/skydive-voice --clobber dist/1.0.1/appcast.xml" "the dry run prints the feed upload"
expect_out "would run: gh release edit v1.0.1 --repo moekoelueker/skydive-voice --draft=false --latest" "the dry run prints the publish"
expect_out "<sparkle:version>6</sparkle:version>" "the dry run prints the feed"
expect_out "files changed" "the dry run prints the snapshot diff"
expect_out "DRY RUN done" "the dry run ends with its summary"
[[ "$(cd "$T/src" && python3 -c 'import json; print(json.load(open("dist/1.0.1/release.json"))["notarized"])')" == False ]] \
  || fail_test "the dry run's release is not prepare-only"
[[ ! -e "$T/src/dist/1.0.1/publish.json" ]] || fail_test "the dry run wrote publish state"
expect_baseline "dry run"
# A second dry run, then the real publish: each rehearsal starts from 1.0.0's source again, never
# from the prepare-only dist/1.0.1 the dry run left.
publish 1.0.1 --dry-run
expect_status 0 "a second dry run"
expect_baseline "a second dry run"
publish 1.0.1
expect_status 0 "a publish after two dry runs"
expect_published "a publish after two dry runs"
expect_baseline "a publish after two dry runs"

# Children never see SHELLOPTS, even when it was exported to the script; xtrace is refused.
world shellopts
extra=(SHELLOPTS=braceexpand:hashall:interactive-comments:nounset)
publish 1.0.1 --dry-run
expect_status 0 "dry run with SHELLOPTS exported"
expect_call '^build\.sh test' "build.sh ran"
expect_no_call 'SHELLOPTS seen' "children see no SHELLOPTS"
: > "$T/calls.log"
shell=(/bin/bash -x)
publish 1.0.1 --dry-run
expect_status 2 "bash -x"
expect_out "without xtrace" "bash -x is refused"
shell=(/bin/bash); extra=(SHELLOPTS=xtrace)
publish 1.0.1 --dry-run
expect_status 2 "SHELLOPTS=xtrace"
[[ ! -s "$T/calls.log" ]] || fail_test "something ran under xtrace"

# ---------------------------------------------------------------- the key backup gate
world backup
mkdir -p "$T/backup-dir"; ln -s "$T/backup.age" "$T/backup-link"; head -c 50 /dev/urandom > "$T/backup-small"
for bad in "$T/missing.age:no Sparkle key backup" "$T/backup-link:symbolic link" "$T/backup-dir:no Sparkle key backup" "$T/backup-small:only 50 bytes"; do
  extra=(KEY_BACKUP="${bad%%:*}")
  publish 1.0.1 --dry-run
  expect_stop "${bad#*:}" "backup ${bad%%:*}"
  [[ ! -s "$T/calls.log" ]] || fail_test "something ran without a good backup (${bad%%:*})"
done
extra=()
publish 1.0.1 --dry-run
expect_status 0 "a 200-byte backup with mode 000 (never opened)"
expect_out "key backup present (200 bytes; not opened)" "the backup's size is reported"

# ---------------------------------------------------------------- a full publish
world full
publish 1.0.1
expect_status 0 "full publish"
expect_order "publish order" '^build\.sh test' '^rehearse-update\.sh' '^release\.sh 1\.0\.1$' \
  '^git push --atomic --no-follow-tags origin refs/heads/main refs/tags/v1\.0\.1' '^gh release create v1\.0\.1 .*--draft' \
  '^gh release upload v1\.0\.1 .*appcast\.xml' '^gh release edit v1\.0\.1 .*--draft=false --latest' '^xcrun stapler validate'
grep -qE '^gh release create .*Skydive-Voice-1\.0\.1\.dmg .*Skydive-Voice\.dmg' "$T/calls.log" || fail_test "the draft is not created with both disk images"
! grep -qE '^gh release create .*appcast' "$T/calls.log" || fail_test "the feed went up with the draft, not last"
expect_published "full publish"
expect_baseline "full publish"
expect_out "PASS Skydive Voice 1.0.1 is published" "full publish"
# Each asset is downloaded once: one verified in this run is not fetched again.
for name in 'Skydive-Voice-1\.0\.1\.dmg' 'Skydive-Voice\.dmg' 'appcast\.xml'; do
  [[ "$(count_calls "^gh release download v1\.0\.1 .*--pattern $name ")" == 1 ]] \
    || fail_test "full publish: $name was downloaded $(count_calls "^gh release download v1\.0\.1 .*--pattern $name ") times"
done
expect_out "gh release edit v1.0.1 --repo moekoelueker/skydive-voice --draft=true" "the rollback is printed"
[[ "$(python3 -c 'import json,sys; d = json.load(open(sys.argv[1])); print(d["previousVersion"], d["previousBuild"], d["critical"])' "$T/src/dist/1.0.1/publish.json")" == "1.0.0 5 False" ]] \
  || fail_test "publish.json does not record the previous release"
publish 1.0.1
expect_stop "already partly published" "a second plain run refuses"
publish 1.0.1 --resume
expect_status 0 "a resume after everything is done only verifies"
[[ "$(count_calls '^release\.sh')" == 1 && "$(count_calls '^git push')" == 1 && "$(count_calls '^gh release create')" == 1 ]] \
  || fail_test "a finished publish was redone"

# ---------------------------------------------------------------- interrupted, then --resume
for point in release-after push push-after create-partial upload-appcast.xml edit edit-after; do
  world "resume-$point"
  extra=(STUB_FAIL="$point")
  publish 1.0.1
  expect_status nonzero "interrupted at $point"
  case $point in
    edit|edit-after) expect_out "gh release edit v1.0.1 --repo moekoelueker/skydive-voice --draft=true" "the rollback once publishing was attempted" ;;
    *) tail -1 "$T/out" | grep -q '^Publish stopped' || fail_test "interrupted at $point: no clear last line" ;;
  esac
  first_tag=$(git -C "$T/public" rev-parse -q --verify refs/tags/v1.0.1 || true)
  extra=()
  publish 1.0.1
  expect_stop "--resume" "a plain run after $point asks for --resume"
  publish 1.0.1 --resume
  expect_status 0 "resume after $point"
  expect_published "resume after $point"
  expect_baseline "resume after $point"
  [[ "$(count_calls '^release\.sh')" == 1 ]] || fail_test "resume after $point built the release again"
  [[ -z "$first_tag" || "$(git -C "$T/public" rev-parse refs/tags/v1.0.1)" == "$first_tag" ]] || fail_test "resume after $point re-tagged"
  [[ "$(git --git-dir "$T/origin.git" rev-parse refs/tags/v1.0.1)" == "$(git -C "$T/public" rev-parse refs/tags/v1.0.1)" ]] \
    || fail_test "resume after $point: GitHub's tag is not the clone's"
done

# A damaged draft asset and one that cannot be downloaded are uploaded again, before the feed.
world resume-damaged
extra=(STUB_FAIL=upload-appcast.xml)
publish 1.0.1
expect_status nonzero "stopped before the feed"
printf 'garbage' >> "$T/gh/v1.0.1/assets/Skydive-Voice.dmg"
touch "$T/gh/v1.0.1/broken-Skydive-Voice-1.0.1.dmg"
extra=(); : > "$T/calls.log"
publish 1.0.1 --resume
expect_status 0 "resume with a damaged disk image"
expect_call '^gh release upload v1\.0\.1 .*--clobber .*Skydive-Voice-1\.0\.1\.dmg .*Skydive-Voice\.dmg' "the broken and the damaged disk images are uploaded again"
expect_order "damaged asset before the feed" '^gh release upload v1\.0\.1 .*Skydive-Voice\.dmg' '^gh release upload v1\.0\.1 .*appcast\.xml'
expect_published "resume with a damaged disk image"

# ---------------------------------------------------------------- GitHub's answers
# A draft GitHub does not list yet right after it was made: looked up three times, 2 s apart.
world lookup-lag
extra=(STUB_LAG=2)
publish 1.0.1
expect_status 0 "a draft that shows up on the third lookup"
expect_published "a draft that shows up on the third lookup"
world lookup-missing
extra=(STUB_LAG=3)
publish 1.0.1
expect_stop "GitHub does not list the draft release v1.0.1" "a draft that never shows up"
expect_out "--resume" "the way on after a missing draft is named"
expect_no_call '^gh release (upload|edit)' "nothing is uploaded or published for a draft GitHub does not list"
# An asset gh cannot download: gh's own words are printed, not only "differs".
world download-error
extra=(STUB_FAIL=download-Skydive-Voice.dmg)
publish 1.0.1
expect_stop "still differ from release.json: Skydive-Voice.dmg" "an asset that cannot be downloaded"
expect_out "HTTP 502: Bad Gateway (fixture)" "gh's download error is printed"
expect_no_call '^gh release edit' "nothing is published when an asset cannot be checked"

# A local tag that is not part of this release is never pushed, even with push.followTags.
world follow-tags
git -C "$T/public" -c user.name="$identity_name" -c user.email="$identity_email" tag -a private-note -m "not for GitHub" HEAD
git -C "$T/public" config push.followTags true
publish 1.0.1
expect_status 0 "publish with push.followTags on"
expect_published "publish with push.followTags on"
expect_call '^git push --atomic --no-follow-tags origin refs/heads/main refs/tags/v1\.0\.1$' "the push names exactly main and the tag"
! git --git-dir "$T/origin.git" rev-parse -q --verify refs/tags/private-note >/dev/null || fail_test "push.followTags sent a local tag to GitHub"

# ---------------------------------------------------------------- rollback
world rollback
extra=(STUB_LATEST=v1.0.0)
publish 1.0.1
expect_status nonzero "verify fails while the latest link still serves 1.0.0"
expect_out "did not pass" "the verify failure is named"
expect_out "gh release edit v1.0.1 --repo moekoelueker/skydive-voice --draft=true" "the rollback is printed after a failure past publishing"
expect_out "scripts/publish-update.sh 1.0.1 --check-rollback" "the rollback's feed check is printed"
extra=()
publish 1.0.1 --check-rollback
expect_stop "ROLLBACK NOT DONE" "the rollback check fails while the new feed is still latest"
(cd "$T/src" && PATH="$T/bin:$PATH" STUB_DIR="$T" gh release edit v1.0.1 --repo moekoelueker/skydive-voice --draft=true)
publish 1.0.1 --check-rollback
expect_status 0 "the rollback check passes once 1.0.0 is latest again"
expect_out "PASS rollback" "rollback check"
publish 1.0.1 --resume
expect_status 0 "publishing again after a rollback"
expect_published "publishing again after a rollback"

# ---------------------------------------------------------------- reviewed text only (Astra 6)
# A draft left by an earlier run whose title and notes were changed on GitHub (here with private
# text): the resume sets them back to docs/release-notes before publishing, and never prints them.
world draft-text
extra=(STUB_FAIL=upload-appcast.xml)
publish 1.0.1
expect_status nonzero "stopped before the feed"
[[ "$(cat "$T/gh/v1.0.1/title")" == "Skydive Voice 1.0.1" ]] && cmp -s "$T/gh/v1.0.1/body" "$T/src/docs/release-notes/1.0.1.txt" \
  || fail_test "the draft is not created with the title and the release notes"
printf 'Skydive Voice 1.0.1 beta' > "$T/gh/v1.0.1/title"
printf 'Fixes.\nThanks to Secret Person for testing.\n' > "$T/gh/v1.0.1/body"
extra=(); : > "$T/calls.log"
publish 1.0.1 --resume
expect_status 0 "resume with an edited draft"
expect_out "its title and its notes on GitHub differ" "the edited draft is named"
expect_out "the title or notes of the draft release v1.0.1 (denylist line 2)" "the private text is found by its list line"
expect_not_out "secret person" "the private text itself is not printed"
expect_order "text set back before publishing" '^gh release edit v1\.0\.1 .*--title Skydive Voice 1\.0\.1 --notes-file docs/release-notes/1\.0\.1\.txt' '^gh release edit v1\.0\.1 .*--draft=false --latest'
[[ "$(cat "$T/gh/v1.0.1/title")" == "Skydive Voice 1.0.1" ]] && cmp -s "$T/gh/v1.0.1/body" "$T/src/docs/release-notes/1.0.1.txt" \
  || fail_test "the published release does not carry the reviewed title and notes"
expect_published "resume with an edited draft"
# Published already, then edited on GitHub: a resume sets the text back too.
printf 'Notes for Secret Person.\n' > "$T/gh/v1.0.1/body"
: > "$T/calls.log"
publish 1.0.1 --resume
expect_status 0 "resume after an edit of the published release"
expect_call '^gh release edit v1\.0\.1 .*--notes-file docs/release-notes/1\.0\.1\.txt' "the published notes are set back"
cmp -s "$T/gh/v1.0.1/body" "$T/src/docs/release-notes/1.0.1.txt" || fail_test "the published notes were not set back"
# A dry run against such a draft only says what it would run.
world draft-text-dry
extra=(STUB_FAIL=upload-appcast.xml)
publish 1.0.1
printf 'Private text: Secret Person\n' > "$T/gh/v1.0.1/body"
extra=()
publish 1.0.1 --resume --dry-run
expect_status 0 "a dry run with an edited draft"
expect_out "would run: gh release edit v1.0.1 --repo moekoelueker/skydive-voice --title Skydive\ Voice\ 1.0.1 --notes-file docs/release-notes/1.0.1.txt" "the correction is printed"
grep -q "Secret Person" "$T/gh/v1.0.1/body" || fail_test "a dry run changed the draft"

# A snapshot made earlier with other messages (by hand, or with private text) is never pushed.
for message in "Skydive Voice 1.0.1 for Secret Person" "Release notes draft"; do
  world "messages-$(echo "$message" | tr -cd 'a-z' | head -c 12)"
  extra=(STUB_FAIL=push)
  publish 1.0.1
  expect_status nonzero "stopped at the push"
  extra=()
  git -C "$T/public" -c user.name="$identity_name" -c user.email="$identity_email" commit -q --amend -m "$message"
  git -C "$T/public" -c user.name="$identity_name" -c user.email="$identity_email" tag -f -a v1.0.1 -m "Skydive Voice 1.0.1" >/dev/null
  : > "$T/calls.log"
  publish 1.0.1 --resume
  expect_stop "the snapshot commit's message" "a commit message other than the release's"
  expect_not_out "secret person" "the private text itself is not printed"
  expect_no_call '^git push' "nothing is pushed with another commit message"
done
world messages-tag
extra=(STUB_FAIL=push)
publish 1.0.1
extra=()
git -C "$T/public" -c user.name="$identity_name" -c user.email="$identity_email" tag -f -a v1.0.1 -m "Skydive Voice 1.0.1, see private-project-x" >/dev/null
: > "$T/calls.log"
publish 1.0.1 --resume
expect_stop "private text in the message of v1.0.1" "a tag message with private text"
expect_out "the message of v1.0.1 (denylist line 3)" "the tag message's list line is named"
expect_no_call '^git push' "nothing is pushed with a private tag message"
git -C "$T/public" -c user.name="$identity_name" -c user.email="$identity_email" tag -f -a v1.0.1 -m "Skydive Voice 1.0.1 (final)" >/dev/null
publish 1.0.1 --resume
expect_stop "the message of v1.0.1 is not exactly" "a tag message other than the release's"
git -C "$T/public" -c user.name="$identity_name" -c user.email="$identity_email" tag -f -a v1.0.1 -m "Skydive Voice 1.0.1" >/dev/null
publish 1.0.1 --resume
expect_status 0 "the right messages resume"
expect_published "the right messages resume"

# ---------------------------------------------------------------- reuse refused
world reuse
extra=(STUB_FAIL=push)
publish 1.0.1
expect_status nonzero "stopped at the push"
extra=()
publish 1.0.1 --resume --critical
expect_stop "built without --critical" "reuse refused when --critical differs"
printf 'x' >> "$T/src/dist/1.0.1/Skydive-Voice-1.0.1.dmg"
publish 1.0.1 --resume
expect_stop "does not match release.json" "reuse refused when a disk image differs"
expect_out "move it away" "the way out is named"
[[ "$(count_calls '^release\.sh')" == 1 && "$(count_calls '^git push')" == 1 ]] || fail_test "a refused reuse rebuilt or pushed"

# ---------------------------------------------------------------- the snapshot
world tree
printf 'README.md export-ignore\n' > "$T/src/.gitattributes"
fixture_git -C "$T/src" add .gitattributes
fixture_git -C "$T/src" commit -q -m "export-ignore"
clone_head=$(git -C "$T/public" rev-parse HEAD)
publish 1.0.1
expect_stop "is not the source tree" "a snapshot whose tree differs is refused"
expect_no_call '^git push' "nothing is pushed after a tree mismatch"
[[ "$(git -C "$T/public" rev-parse HEAD)" == "$clone_head" && -z "$(git -C "$T/public" status --porcelain --untracked-files=all)" ]] \
  || fail_test "the public clone was not restored after a tree mismatch"
git -C "$T/public" rev-parse -q --verify refs/tags/v1.0.1 >/dev/null && fail_test "a tag was made after a tree mismatch"
mv "$T/src/dist/1.0.1" "$T/src/dist/1.0.1-refused"
printf 'README.md export-subst\n' > "$T/src/.gitattributes"
printf 'Built from $Format:%%H$\n' > "$T/src/README.md"
fixture_git -C "$T/src" commit -q -am "export-subst"
publish 1.0.1 --dry-run
expect_stop "is not the source tree" "a file git archive rewrites is refused"

world retag
git -C "$T/public" -c user.name="$identity_name" -c user.email="$identity_email" tag -a v1.0.1 -m "wrong" HEAD
publish 1.0.1 --resume
expect_stop "already exists for a different tree" "a tag for another tree is never reused or moved"
expect_no_call '^git push' "nothing is pushed when the tag differs"

world privacy
printf 'Thanks to secret person for testing.\n' > "$T/src/docs/credits.md"
fixture_git -C "$T/src" add docs/credits.md
fixture_git -C "$T/src" commit -q -m "credits"
clone_head=$(git -C "$T/public" rev-parse HEAD)
publish 1.0.1
expect_stop "private text in HEAD" "a denylisted text is refused in preflight"
expect_out "docs/credits.md (denylist line 2)" "the file and the denylist line are named"
expect_not_out "secret person" "the private text itself is not printed"
expect_no_call '^(build\.sh|rehearse-update\.sh|release\.sh)' "nothing is built or rehearsed before the scan passes"
expect_no_call '^git push' "nothing is pushed after a privacy hit"
[[ "$(git -C "$T/public" rev-parse HEAD)" == "$clone_head" && -z "$(git -C "$T/public" status --porcelain --untracked-files=all)" ]] \
  || fail_test "the public clone changed after a privacy hit"
printf 'docs/credits.md Secret Person\n' > "$T/src/internal/public-scan-allow.txt"
publish 1.0.1 --dry-run
expect_status 0 "an allowed file and text pair passes"
printf 'docs/other.md Secret Person\n' > "$T/src/internal/public-scan-allow.txt"
publish 1.0.1 --dry-run
expect_stop "private text" "an allow entry for another file does not count"
printf 'notes in %s/Desktop/notes.txt\n' "$HOME" > "$T/src/docs/credits.md"
fixture_git -C "$T/src" commit -q -am "home path"
publish 1.0.1 --dry-run
expect_stop "private text" "a home folder path is refused"
expect_out "(your home folder path)" "the home folder hit is named"
fixture_git -C "$T/src" rm -q docs/credits.md
printf 'notes\n' > "$T/src/internal/notes.txt"
fixture_git -C "$T/src" add -f internal/notes.txt
fixture_git -C "$T/src" commit -q -m "internal file"
publish 1.0.1 --dry-run
expect_stop "tracks private paths: internal/notes.txt" "a tracked internal/ file is refused"
# git quotes such a name ("internal/\303\251.txt") unless asked for raw paths.
fixture_git -C "$T/src" rm -q internal/notes.txt
printf 'notes\n' > "$T/src/internal/é.txt"
fixture_git -C "$T/src" add -f "internal/é.txt"
fixture_git -C "$T/src" commit -q -m "internal file with an accent"
publish 1.0.1 --dry-run
expect_stop "tracks private paths: internal/é.txt" "a tracked internal/ file with a non-ASCII name is refused"

# ---------------------------------------------------------------- preflight refusals
world preflight
git -C "$T/public" remote set-url origin https://github.com/someone-else/skydive-voice.git
publish 1.0.1 --dry-run
expect_stop "origin must be github.com/moekoelueker/skydive-voice" "another repository is refused"
git -C "$T/public" remote set-url origin https://github.com/moekoelueker/skydive-voice.git
# Exactly one push URL: a second one would get the snapshot too.
git -C "$T/public" config --add remote.origin.pushurl https://github.com/moekoelueker/skydive-voice.git
git -C "$T/public" config --add remote.origin.pushurl https://example.com/mirror.git
publish 1.0.1 --dry-run
expect_stop "exactly one push URL" "a second push URL is refused"
expect_out "https://example.com/mirror.git" "the second push URL is named"
git -C "$T/public" config --unset-all remote.origin.pushurl
git -C "$T/public" config --add remote.origin.url https://example.com/mirror.git
publish 1.0.1 --dry-run
expect_stop "exactly one" "a second origin URL is refused"
git -C "$T/public" config --unset-all remote.origin.url
git -C "$T/public" config remote.origin.url https://github.com/moekoelueker/skydive-voice.git
# A setting whose name is only the end of a known one is not a known setting.
cp "$T/src/internal/publish.env" "$T/publish.env.good"
printf 'NAME=someone\n' >> "$T/src/internal/publish.env"
publish 1.0.1 --dry-run
expect_stop "unknown setting NAME" "a setting named like the end of a known one is refused"
cp "$T/publish.env.good" "$T/src/internal/publish.env"
# The rehearsal starts from the live release's own notarized manifest, which must describe the live feed.
mv "$T/src/dist/1.0.0/release.json" "$T/release-1.0.0.json"
publish 1.0.1 --dry-run
expect_stop "dist/1.0.0/release.json" "no local manifest of the live release"
expect_no_call '^(build\.sh|rehearse-update\.sh)' "nothing is tested or rehearsed without a baseline"
python3 - "$T/release-1.0.0.json" "$T/src/dist/1.0.0/release.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1])); d['feedSha256'] = '0' * 64
json.dump(d, open(sys.argv[2], 'w'))
PY
publish 1.0.1 --dry-run
expect_stop "does not describe the live feed" "a local manifest that is not the live release's"
cp "$T/release-1.0.0.json" "$T/src/dist/1.0.0/release.json"
extra=(STUB_EDSIG=1)
publish 1.0.1 --dry-run
expect_stop "does not verify with Info.plist's SUPublicEDKey" "a key the live copies do not trust is refused"
extra=()
mkdir -p "$T/src/dist/1.0.0/Skydive Voice.app/Contents"
info_plist 1.0.0 5 | sed 's/fixture-public-key/another-key/' > "$T/src/dist/1.0.0/Skydive Voice.app/Contents/Info.plist"
publish 1.0.1 --dry-run
expect_stop "SUPublicEDKey differs from the one 1.0.0 shipped with" "a key that differs from the local live app's is refused"
mv "$T/src/dist/1.0.0/Skydive Voice.app" "$T/src/dist/1.0.0/other.app"
info_plist 1.0.1 4 > "$T/src/Info.plist"; fixture_git -C "$T/src" commit -q -am "build 4"
publish 1.0.1 --dry-run
expect_stop "must be higher than the live feed's build 5" "a build that is not above the live feed is refused"
info_plist 1.0.1 6 > "$T/src/Info.plist"; fixture_git -C "$T/src" rm -q docs/release-notes/1.0.1.txt; fixture_git -C "$T/src" commit -q -am "no notes"
publish 1.0.1 --dry-run
expect_stop "release notes missing" "missing release notes are refused"
mkdir -p "$T/src/docs/release-notes"; printf 'Notes.\n' > "$T/src/docs/release-notes/1.0.1.txt"; fixture_git -C "$T/src" add -A; fixture_git -C "$T/src" commit -q -m notes
printf 'dirty\n' >> "$T/src/README.md"; : > "$T/calls.log"
publish 1.0.1
expect_stop "not clean" "a dirty tree is refused"
[[ ! -s "$T/calls.log" ]] || fail_test "something ran before the preflight passed"
git -C "$T/src" checkout -q README.md
extra=(STUB_FAIL=rehearsal-silent)
publish 1.0.1
expect_stop "did not print PASS" "a rehearsal without PASS stops it"
extra=(STUB_FAIL=rehearsal-server)
publish 1.0.1
server=$(cat "$T/server.pid" 2>/dev/null || true)
[[ -n "$server" ]] && fake_servers+=("$server")
expect_stop "left a local web server running (pid $server)" "a leftover server stops it"
kill "$server" 2>/dev/null || true
expect_no_call '^release\.sh' "release.sh never runs after a failed rehearsal"

echo "PASS publish script: feed critical flag (top level only), notes with earlier updates, rehearsal baseline, dry run changes nothing, two dry runs then a publish, children without SHELLOPTS, xtrace refused, key backup gate, order with the feed last, interruptions at 7 points then --resume, damaged draft asset, draft lookup lag, gh download errors shown, each asset downloaded once, no follow-tags, rollback and its check, reuse refusals, tree and tag mismatches, private text and raw private paths, reviewed commit and tag messages, draft and published title and notes set back, one push URL, settings names, preflight refusals, rehearsal gate ($cases publish runs)"
