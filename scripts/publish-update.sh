#!/bin/bash
# scripts/publish-update.sh VERSION [--dry-run] [--critical] [--resume]
# scripts/publish-update.sh VERSION --check-rollback
#
# Publishes Skydive Voice VERSION as an update, in this order, and stops at the first problem
# with one line that says what is wrong:
#   1. Preflight: config, the Sparkle key backup (a regular file of at least 100 bytes, checked
#      with stat only: never opened, read, hashed or printed), a clean tree on main, Info.plist
#      version and build above the live feed's, the live feed's signature verifying with
#      Info.plist's SUPublicEDKey (so installed copies accept this update), release notes,
#      gh signed in, the public clone pinned to github.com/moekoelueker/skydive-voice.
#   2. ./build.sh test
#   3. scripts/rehearse-update.sh --from-ref <commit> (before notarization, so a failure costs
#      nothing): its "1.0.0" is built from the sourceCommit of the live feed's own notarized
#      dist/<live version>/release.json, which must describe the live feed byte for byte. It must
#      print PASS and leave no local web server running.
#   4. scripts/release.sh VERSION [--critical]: build, sign, notarize, dist/VERSION.
#   5. The public snapshot: the source commit's files (git archive) as one new commit on the
#      public clone's main, tagged vVERSION. Its tree must equal the source commit's tree;
#      author, committer and tagger must be the noreply identity; the commit and tag messages
#      must be exactly "Skydive Voice VERSION"; no internal/ or .claudex/ path and no private
#      text (internal/public-denylist.txt, your home folder path, your user name) may be in it,
#      except verified pairs in internal/public-scan-allow.txt.
#   6. git push --atomic --no-follow-tags origin main vVERSION (both or neither, nothing else), to
#      the clone's one push URL.
#   7. A draft GitHub release with both disk images, then appcast.xml (the feed goes last),
#      every asset checked by name, size and SHA-256 against dist/VERSION/release.json, its title
#      and notes checked against "Skydive Voice VERSION" and docs/release-notes/VERSION.txt (a
#      release left by an earlier run or edited on GitHub is set back to them, and private text
#      in it is never published), then published as the latest release.
#   8. scripts/verify-release.sh VERSION, retried for up to 10 minutes while GitHub's latest
#      link catches up. If it fails, the rollback is printed.
#
# --dry-run  runs steps 1 to 3, release.sh --prepare-only and the snapshot in a throwaway copy
#            of the public clone, then prints the push and gh commands and the feed it would
#            publish. No notarization, no tag or commit in your clone, no push, no GitHub change.
# --critical marks the update critical (release.sh --critical: <sparkle:criticalUpdate/>).
# --resume   continues a publish that stopped. Without it, the script refuses to touch a
#            version that is already partly published (a notarized dist/VERSION, a vVERSION tag
#            in the clone or on GitHub, or a GitHub release). A resume reuses dist/VERSION only
#            if it is notarized, built from HEAD with the same --critical and its files match
#            release.json; reuses a matching local snapshot commit and tag even when they were
#            not pushed yet, only with the exact messages above; and never tags anything
#            differently.
# --check-rollback  after `gh release edit vVERSION --draft=true`, checks that the latest feed
#            on GitHub is the previous release again.
#
# Settings come from internal/publish.env (git-ignored; see scripts/publish.env.example).
# Environment variables of the same names win:
#   PUBLIC_CLONE   a clone of the public repository, used only for publishing
#   KEY_BACKUP     the encrypted Sparkle key backup (scripts/backup-sparkle-key.sh)
#   PUBLISH_NAME   the name on the public commit and tag
#   PUBLISH_EMAIL  a GitHub noreply address (12345+login@users.noreply.github.com)
# The key itself is never touched here: only scripts/sparkle-sign.sh (called by release.sh)
# uses it, for one signature at a time.
#
# Children run without SHELLOPTS, BASHOPTS, BASH_ENV and ENV, and the script refuses to run
# with xtrace. Logs go to .build/publish/VERSION/.

# Nothing below may be traced, so xtrace is refused before anything else runs.
case $- in *x*) echo "Publish stopped: run this without xtrace (bash -x or set -x)." >&2; exit 2 ;; esac
# SHELLOPTS and BASHOPTS are read-only inside bash, so they cannot be unset here. Start again
# without them (and without startup files) so no child inherits shell options.
if [[ -z "${SKYDIVE_PUBLISH_CLEAN:-}" ]] && env | grep -qE '^(SHELLOPTS|BASHOPTS|BASH_ENV|ENV)='; then
  exec env -u SHELLOPTS -u BASHOPTS -u BASH_ENV -u ENV SKYDIVE_PUBLISH_CLEAN=1 /bin/bash "$0" "$@"
fi
set -euo pipefail
cd "$(dirname "$0")/.."
root=$PWD

repo=moekoelueker/skydive-voice
pinned_urls=" https://github.com/$repo.git https://github.com/$repo git@github.com:$repo.git ssh://git@github.com/$repo.git "
feed_url="https://github.com/$repo/releases/latest/download/appcast.xml"
bundle_id=com.zenalabs.SkydiveVoice
verify_timeout=${PUBLISH_VERIFY_TIMEOUT:-600}
verify_interval=${PUBLISH_VERIFY_INTERVAL:-30}
lookup_interval=${PUBLISH_LOOKUP_INTERVAL:-2}

usage() {
  echo 'Usage: scripts/publish-update.sh VERSION [--dry-run] [--critical] [--resume]' >&2
  echo '       scripts/publish-update.sh VERSION --check-rollback' >&2
  exit 2
}
[[ $# -ge 1 ]] || usage
version=$1; shift
dry=0; critical=0; resume=0; check_rollback=0
while [[ $# -gt 0 ]]; do
  case $1 in
    --dry-run) dry=1 ;;
    --critical) critical=1 ;;
    --resume) resume=1 ;;
    --check-rollback) check_rollback=1 ;;
    *) usage ;;
  esac
  shift
done
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || usage
if [[ $check_rollback == 1 ]] && (( dry + critical + resume > 0 )); then usage; fi
tag="v$version"
dist="dist/$version"
notes="docs/release-notes/$version.txt"
logs="$root/.build/publish/$version"

step="preflight"; reported=0; published=0; previous_version=""; previous_build=""
scratch=$(mktemp -d "${TMPDIR:-/tmp}/skydive-voice-publish.XXXXXX")
finish() {
  local rc=$?
  trap - EXIT
  if (( rc != 0 )); then
    (( reported )) || echo "Publish stopped during $step (exit $rc). The output above says why." >&2
    if (( published )); then rollback_text >&2; fi
  fi
  rm -rf "$scratch"
  exit "$rc"
}
trap finish EXIT
trap 'exit 130' INT TERM HUP

fail() { reported=1; echo "Publish stopped: $*" >&2; exit 1; }
say() { echo; echo "== $*"; }
note() { echo "   $*"; }
# Children never inherit shell options or startup files (U33).
run() { env -u SHELLOPTS -u BASHOPTS -u BASH_ENV -u ENV "$@"; }
# act <command...>: runs a command that changes something, or prints it in a dry run.
act() {
  if (( dry )); then printf '   would run:'; printf ' %q' "$@"; echo; return 0; fi
  printf '   running:'; printf ' %q' "$@"; echo
  run "$@"
}
plist() { /usr/libexec/PlistBuddy -c "Print :$1" "$2" 2>/dev/null || true; }
size_of() { /usr/bin/stat -f%z "$1"; }
sha_of() { /usr/bin/shasum -a 256 "$1" | cut -d' ' -f1; }
json_field() { python3 -c 'import json,sys
v = json.load(open(sys.argv[1])).get(sys.argv[2])
print("" if v is None else (str(v).lower() if isinstance(v, bool) else v))' "$1" "$2"; }
lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }
trim() { local s=$1; s="${s#"${s%%[![:space:]]*}"}"; printf '%s' "${s%"${s##*[![:space:]]}"}"; }

rollback_text() {
  local back="the previous release"
  [[ -n "$previous_build" ]] && back="${previous_version:-the previous release} (build $previous_build)"
  cat <<EOF

To take $tag back, so the latest feed is $back again:
  gh release edit $tag --repo $repo --draft=true
  scripts/publish-update.sh $version --check-rollback
The second command checks the latest feed; GitHub's latest link can take a few minutes.
EOF
}

# fetch <url> <file>: follows redirects and prints the HTTP status (000 when unreachable).
fetch() {
  local code
  code=$(run curl -sSL --max-time 60 -o "$2" -w '%{http_code}' "$1" 2>/dev/null) || code=000
  printf '%s' "${code:-000}"
}

# ---------------------------------------------------------------- rollback check
if [[ $check_rollback == 1 ]]; then
  step="the rollback check"
  [[ -f "$dist/release.json" ]] || fail "no $dist/release.json, so the published build is unknown"
  build=$(json_field "$dist/release.json" build)
  if [[ -f "$dist/publish.json" ]]; then
    previous_build=$(json_field "$dist/publish.json" previousBuild)
    previous_version=$(json_field "$dist/publish.json" previousVersion)
  fi
  code=$(fetch "$feed_url" "$scratch/latest.xml")
  [[ $code == 200 ]] || fail "the latest feed answered HTTP $code"
  latest=$(python3 scripts/feed-build.py "$scratch/latest.xml" 2>&1) || fail "the latest feed does not parse: $latest"
  if [[ -n "$previous_build" ]]; then
    [[ "$latest" == "$previous_build" ]] \
      || fail "ROLLBACK NOT DONE: the latest feed offers build $latest, expected $previous_build (${previous_version:-previous release}). If $tag is a draft now, wait a few minutes and run this again."
    if [[ -n "$previous_version" && -f "dist/$previous_version/release.json" ]]; then
      scripts/check-feed.sh "$scratch/latest.xml" "dist/$previous_version/release.json" >/dev/null \
        || fail "ROLLBACK NOT DONE: the latest feed is build $latest but not byte for byte the feed of dist/$previous_version"
    fi
  else
    (( latest < build )) || fail "ROLLBACK NOT DONE: the latest feed still offers build $latest"
  fi
  echo "PASS rollback: the latest feed offers build $latest${previous_version:+ ($previous_version)} again, not $version (build $build)."
  exit 0
fi

# ---------------------------------------------------------------- settings
say "Preflight for Skydive Voice $version$( (( critical )) && echo ', critical update' || true )$( (( dry )) && echo ' (dry run)' || true )$( (( resume )) && echo ' (resume)' || true )"
config="$root/internal/publish.env"
settings="PUBLIC_CLONE KEY_BACKUP PUBLISH_NAME PUBLISH_EMAIL"
config_template() {
  cat >&2 <<'EOF'
Create internal/publish.env (git-ignored) from the example and fill it in:
  cp scripts/publish.env.example internal/publish.env
EOF
}
if [[ -f "$config" ]]; then
  n=0
  while IFS= read -r line || [[ -n "$line" ]]; do
    n=$((n + 1))
    line=$(trim "${line%$'\r'}")
    [[ -z "$line" || "$line" == \#* ]] && continue
    [[ "$line" =~ ^([A-Z_]+)=(.*)$ ]] || fail "internal/publish.env line $n is not NAME=value"
    key=${BASH_REMATCH[1]}; value=${BASH_REMATCH[2]}
    [[ " $settings " == *" $key "* ]] || fail "internal/publish.env line $n: unknown setting $key (known: $settings)"
    if [[ "$value" =~ ^\"(.*)\"$ || "$value" =~ ^\'(.*)\'$ ]]; then value=${BASH_REMATCH[1]}; fi
    [[ "$value" == "~/"* ]] && value="$HOME/${value#\~/}"
    # The environment wins over the file.
    [[ -n "${!key:-}" ]] || printf -v "$key" '%s' "$value"
  done < "$config"
fi
for key in $settings; do
  if [[ -z "${!key:-}" ]]; then config_template; fail "$key is not set (internal/publish.env or the environment)"; fi
done
[[ "$PUBLIC_CLONE" == /* && "$KEY_BACKUP" == /* ]] || fail "PUBLIC_CLONE and KEY_BACKUP must be absolute paths"
PUBLIC_CLONE=${PUBLIC_CLONE%/}

# The key backup: a regular file, not a symbolic link or a folder, of at least 100 bytes.
# Only its metadata is read (U32).
[[ ! -L "$KEY_BACKUP" ]] || fail "KEY_BACKUP is a symbolic link. Point it at the backup file itself."
[[ -f "$KEY_BACKUP" ]] || fail "no Sparkle key backup at KEY_BACKUP ($KEY_BACKUP). Make it first: scripts/backup-sparkle-key.sh <age recipients file> <output.age>. Without it no installed copy can be updated if this Mac is lost."
backup_size=$(size_of "$KEY_BACKUP") || fail "cannot read the size of KEY_BACKUP"
(( backup_size >= 100 )) || fail "KEY_BACKUP is only $backup_size bytes; an encrypted key backup is larger. Check the file."
note "key backup present ($backup_size bytes; not opened)"

[[ "$PUBLISH_EMAIL" =~ ^[0-9]+\+[A-Za-z0-9-]+@users\.noreply\.github\.com$ ]] \
  || fail "PUBLISH_EMAIL must be a GitHub noreply address (12345+login@users.noreply.github.com)"
[[ "$PUBLISH_NAME" != *"<"* && "$PUBLISH_NAME" != *">"* ]] || fail "PUBLISH_NAME must not contain < or >"
identity="$PUBLISH_NAME <$PUBLISH_EMAIL>"

# Private text that must never reach the public repository.
denylist="$root/internal/public-denylist.txt"
allowlist="$root/internal/public-scan-allow.txt"
if [[ ! -f "$denylist" ]]; then
  cat >&2 <<'EOF'
Create internal/public-denylist.txt (git-ignored): one piece of private text per line that must
never appear in the public repository, for example a private email address, your real name if
it is not public, private folder names and other private project names. Lines starting with #
are ignored; matching ignores case. Your home folder path and user name are always checked.
Optional, internal/public-scan-allow.txt: "path text" pairs (path may use * and ?) for files
you verified, where that denylisted text is allowed.
EOF
  fail "internal/public-denylist.txt is missing"
fi
needles=(); labels=()
n=0
while IFS= read -r line || [[ -n "$line" ]]; do
  n=$((n + 1)); line=$(trim "${line%$'\r'}")
  [[ -z "$line" || "$line" == \#* ]] && continue
  needles+=("$line"); labels+=("denylist line $n")
done < "$denylist"
(( ${#needles[@]} )) || fail "internal/public-denylist.txt has no entries"
needles+=("$HOME"); labels+=("your home folder path")
user_name=$(id -un)
if (( ${#user_name} >= 4 )); then needles+=("$user_name"); labels+=("your user name"); fi
allow_paths=(); allow_texts=()
if [[ -f "$allowlist" ]]; then
  n=0
  while IFS= read -r line || [[ -n "$line" ]]; do
    n=$((n + 1)); line=$(trim "${line%$'\r'}")
    [[ -z "$line" || "$line" == \#* ]] && continue
    [[ "$line" =~ ^([^[:space:]]+)[[:space:]]+(.+)$ ]] || fail "internal/public-scan-allow.txt line $n is not \"path text\""
    allow_paths+=("${BASH_REMATCH[1]}"); allow_texts+=("$(lower "$(trim "${BASH_REMATCH[2]}")")")
  done < "$allowlist"
fi
for i in "${!needles[@]}"; do
  if grep -qiF -e "${needles[i]}" <<< "$PUBLISH_NAME
$PUBLISH_EMAIL"; then
    fail "PUBLISH_NAME or PUBLISH_EMAIL contains private text (${labels[i]})"
  fi
done

# ---------------------------------------------------------------- source tree
head=$(git rev-parse HEAD)
if [[ -n "$(git status --porcelain --untracked-files=normal)" ]]; then
  (( dry )) || fail "the git tree is not clean. Commit or stash first."
  note "warning: the git tree is not clean; the snapshot uses HEAD $head (allowed in a dry run)"
fi
branch=$(git symbolic-ref -q --short HEAD || echo "(detached)")
if [[ "$branch" != main ]]; then
  (( dry )) || fail "publish from main (HEAD is on $branch)"
  note "warning: HEAD is on $branch, not main (allowed in a dry run)"
fi
[[ "$(plist CFBundleShortVersionString Info.plist)" == "$version" ]] \
  || fail "Info.plist says $(plist CFBundleShortVersionString Info.plist), not $version"
build=$(plist CFBundleVersion Info.plist)
[[ "$build" =~ ^[0-9]+$ ]] || fail "CFBundleVersion must be a whole number"
[[ "$(plist CFBundleIdentifier Info.plist)" == "$bundle_id" ]] || fail "CFBundleIdentifier must stay $bundle_id"
[[ "$(plist SUFeedURL Info.plist)" == "$feed_url" ]] || fail "SUFeedURL must stay $feed_url"
public_key=$(plist SUPublicEDKey Info.plist)
[[ -n "$public_key" ]] || fail "Info.plist has no SUPublicEDKey"
[[ -s "$notes" ]] || fail "release notes missing or empty: $notes"
mkdir -p "$logs"

# Private folders and private text, checked on HEAD now (seconds) and again on the public
# snapshot itself before it is committed.
# check_private_paths <commit>: the tree's raw paths (NUL-separated, never quoted by git), each
# compared byte for byte with the private folders, ignoring case, before anything is decoded
# for the message.
check_private_paths() {
  local paths
  paths=$(git ls-tree -r -z --name-only "$1" | python3 -c '
import sys
private = (b"internal/", b".claudex/", b"dist/", b".build/")
hits = [p for p in sys.stdin.buffer.read().split(b"\0") if p.lower().startswith(private)]
show = lambda p: "".join(c if c.isprintable() else repr(c)[1:-1] for c in p.decode("utf-8", "backslashreplace"))
print(" ".join(show(p) for p in hits[:3]))') || fail "cannot list the paths of $1"
  [[ -z "$paths" ]] || fail "the source commit tracks private paths: $paths"
}
allowed() { # allowed <path> <needle>: a verified pair in internal/public-scan-allow.txt
  local i want
  (( ${#allow_paths[@]} )) || return 1
  want=$(lower "$2")
  for i in "${!allow_paths[@]}"; do
    # shellcheck disable=SC2053  # the allowlist path is a glob on purpose
    if [[ "$1" == ${allow_paths[i]} && "$want" == "${allow_texts[i]}" ]]; then return 0; fi
  done
  return 1
}
# scan_tree <repository folder> <tree>: lists private text in files and file names. Names are
# git's raw ones (no quoting), so a name with accents is matched and allowed as written.
scan_tree() {
  local dir=$1 tree=$2 i rc out file hits=() names
  names=$(run git -C "$dir" ls-tree -r -z --name-only "$tree" | tr '\0' '\n') || fail "cannot list the tree $tree"
  for i in "${!needles[@]}"; do
    run git -C "$dir" grep -z -l -i -F -a -e "${needles[i]}" "$tree" -- > "$scratch/grep.out" && rc=0 || rc=$?
    (( rc <= 1 )) || fail "git grep failed while scanning for private text (exit $rc)"
    while IFS= read -r -d '' file; do
      file=${file#"$tree:"}
      allowed "$file" "${needles[i]}" || hits+=("$file (${labels[i]})")
    done < "$scratch/grep.out"
    if out=$(printf '%s\n' "$names" | grep -iF -e "${needles[i]}"); then
      while IFS= read -r file; do
        allowed "$file" "${needles[i]}" || hits+=("file name $file (${labels[i]})")
      done <<< "$out"
    fi
  done
  if (( ${#hits[@]} )); then
    printf '   private text: %s\n' "${hits[@]}" >&2
    return 1
  fi
}
# scan_text <label> <file>: private text in a piece of text that is not a file of the tree (a
# commit or tag message, a release's title and notes). Prints only where and which list line.
scan_text() {
  local i hits=()
  for i in "${!needles[@]}"; do
    if grep -qiF -e "${needles[i]}" "$2"; then hits+=("$1 (${labels[i]})"); fi
  done
  if (( ${#hits[@]} )); then
    printf '   private text: %s\n' "${hits[@]}" >&2
    return 1
  fi
}
check_private_paths "$head"
scan_tree "$root" "$(git rev-parse "$head^{tree}")" \
  || fail "private text in HEAD (listed above). Remove it, or add a verified \"path text\" pair to internal/public-scan-allow.txt."

# ---------------------------------------------------------------- GitHub and the public clone
run gh auth status >/dev/null 2>&1 || fail "gh is not signed in (run: gh auth login)"
[[ -d "$PUBLIC_CLONE" ]] || fail "PUBLIC_CLONE does not exist: make it with git clone https://github.com/$repo.git <folder>"
clone_top=$(git -C "$PUBLIC_CLONE" rev-parse --show-toplevel 2>/dev/null) || fail "PUBLIC_CLONE is not a git clone"
[[ "$(cd "$clone_top" && pwd -P)" == "$(cd "$PUBLIC_CLONE" && pwd -P)" ]] || fail "PUBLIC_CLONE must be the top folder of the clone"
[[ "$(cd "$PUBLIC_CLONE" && pwd -P)" != "$(pwd -P)" ]] || fail "PUBLIC_CLONE is this repository; it must be a separate clone of the public one"
[[ "$(cd "$PUBLIC_CLONE" && cd "$(git rev-parse --git-common-dir)" && pwd -P)" != "$(cd "$(git rev-parse --git-common-dir)" && pwd -P)" ]] \
  || fail "PUBLIC_CLONE shares this repository's history; clone the public repository instead"
# Exactly one fetch URL and one push URL, both the pinned repository, as git will use them
# (insteadOf and pushInsteadOf applied): a second URL would get the snapshot too.
origin_urls=$(git -C "$PUBLIC_CLONE" remote get-url --all origin 2>/dev/null || true)
origin_push=$(git -C "$PUBLIC_CLONE" remote get-url --push --all origin 2>/dev/null || true)
[[ -n "$origin_urls" && "$origin_urls" != *$'\n'* && "$pinned_urls" == *" $origin_urls "* ]] \
  || fail "the public clone's origin must be github.com/$repo, and exactly one URL (it is: $(printf '%s' "${origin_urls:-not set}" | tr '\n' ' '))"
[[ -n "$origin_push" && "$origin_push" != *$'\n'* && "$pinned_urls" == *" $origin_push "* ]] \
  || fail "the public clone's origin must have exactly one push URL, github.com/$repo (it pushes to: $(printf '%s' "${origin_push:-nothing}" | tr '\n' ' '))"
[[ "$(git -C "$PUBLIC_CLONE" symbolic-ref -q --short HEAD || true)" == main ]] || fail "check out main in the public clone"
[[ -z "$(git -C "$PUBLIC_CLONE" --no-optional-locks status --porcelain --untracked-files=all)" ]] \
  || fail "the public clone has changes or untracked files; it must hold nothing but the published repository"

# The live feed: the version users have now, and proof that they accept this key.
live="$scratch/live.xml"
code=$(fetch "$feed_url" "$live")
[[ $code == 200 ]] || fail "could not read the live feed (HTTP $code from $feed_url)"
live_build=$(python3 scripts/feed-build.py "$live" 2>&1) || fail "the live feed does not parse: $live_build"
live_version=$(python3 -c 'import sys, xml.etree.ElementTree as ET
S = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"
print(ET.parse(sys.argv[1]).getroot().find("channel/item").findtext(S + "shortVersionString") or "")' "$live" 2>/dev/null) || live_version=""
live_length=$(sed -n 's/^length: \([0-9]*\)$/\1/p' "$live")
live_signature=$(sed -n 's/^edSignature: \(.*\)$/\1/p' "$live")
[[ -n "$live_length" && -n "$live_signature" ]] || fail "the live feed is not signed"
head -c "$live_length" "$live" > "$scratch/live-signed.xml"
run xcrun swift scripts/edsig.swift "$scratch/live-signed.xml" "$live_signature" "$public_key" >/dev/null 2>&1 \
  || fail "the live feed's signature does not verify with Info.plist's SUPublicEDKey. Installed copies would reject this update; the key must stay the one $live_version shipped with."
note "live feed: $live_version (build $live_build), signed with Info.plist's key"
# The live app, when this Mac still has it: same identifier, key and team, so Open at login,
# Screen Recording and updates keep working (release.sh pins the signing identity too).
live_app="dist/$live_version/Skydive Voice.app"
if [[ -n "$live_version" && "$live_version" != "$version" && -d "$live_app" ]]; then
  [[ "$(plist CFBundleIdentifier "$live_app/Contents/Info.plist")" == "$bundle_id" ]] || fail "$live_app has another bundle identifier"
  [[ "$(plist SUPublicEDKey "$live_app/Contents/Info.plist")" == "$public_key" ]] || fail "SUPublicEDKey differs from the one $live_version shipped with"
  signing=$(codesign -dvv "$live_app" 2>&1) || true
  grep -qx 'TeamIdentifier=9RM56HB5B4' <<< "$signing" || fail "$live_app is not signed by team 9RM56HB5B4"
  note "same bundle identifier, team and SUPublicEDKey as $live_app"
fi

# ---------------------------------------------------------------- what exists already
# dist_check <expect notarized 0|1>: prints "ok" or why dist/VERSION does not match this run.
dist_check() {
  python3 - "$dist" "$version" "$build" "$head" "$critical" "$1" <<'EOF'
import hashlib, json, os, sys
dist, version, build, head, critical, notarized = sys.argv[1:]
def sha(path):
    h = hashlib.sha256()
    with open(path, 'rb') as f:
        for chunk in iter(lambda: f.read(1 << 20), b''):
            h.update(chunk)
    return h.hexdigest()
def matches(name, length, digest):
    path = os.path.join(dist, name or '')
    return bool(name) and os.path.isfile(path) and os.path.getsize(path) == length and sha(path) == digest
try:
    r = json.load(open(os.path.join(dist, 'release.json')))
except Exception:
    print('release.json cannot be read'); sys.exit(0)
problems = []
if r.get('notarized') is not (notarized == '1'):
    problems.append('it is notarized' if r.get('notarized') else 'it is not notarized')
if r.get('version') != version or r.get('build') != int(build):
    problems.append('it is %s (%s), not %s (%s)' % (r.get('version'), r.get('build'), version, build))
if r.get('sourceCommit') != head:
    problems.append('it was built from %s, not HEAD %s' % (str(r.get('sourceCommit'))[:10], head[:10]))
if notarized == '1' and r.get('sourceDirty') is not False:
    problems.append('it was built from a tree with uncommitted changes')
if bool(r.get('critical', False)) != (critical == '1'):
    problems.append('it was built %s --critical' % ('with' if r.get('critical') else 'without'))
for name in (r.get('dmg'), r.get('stableDmg')):
    if not matches(name, r.get('length'), r.get('sha256')):
        problems.append('%s does not match release.json' % name)
if not matches('appcast.xml', r.get('feedLength'), r.get('feedSha256')):
    problems.append('appcast.xml does not match release.json')
print('ok' if not problems else '; '.join(problems))
EOF
}
dist_state=new; dist_problem=""
case $(scripts/release-output.sh "$dist") in
  new) ;;
  replace) dist_state=prepared ;;
  *) dist_problem=$(dist_check 1)
     if [[ "$dist_problem" == ok ]]; then dist_state=reusable; else dist_state=mismatch; fi ;;
esac
local_tag=$(git -C "$PUBLIC_CLONE" rev-parse -q --verify "refs/tags/$tag" || true)
git -C "$PUBLIC_CLONE" ls-remote origin refs/heads/main "refs/tags/$tag" > "$scratch/remote.txt" \
  || fail "could not read the public repository's branches and tags (git ls-remote origin)"
remote_ref() { awk -v r="$1" '$2 == r {print $1}' "$scratch/remote.txt"; }
remote_tag=$(remote_ref "refs/tags/$tag")
# release_state: sets rel_state to none, draft or published (view JSON in $scratch/view.json).
release_state() {
  local err
  if run gh release view "$tag" --repo "$repo" --json tagName,isDraft,assets,name,body > "$scratch/view.json" 2> "$scratch/view.err"; then
    if [[ "$(json_field "$scratch/view.json" isDraft)" == true ]]; then rel_state=draft; else rel_state=published; fi
  else
    err=$(cat "$scratch/view.err")
    [[ "$err" == *"not found"* ]] || fail "could not read release $tag from GitHub: $err"
    rel_state=none
  fi
}
release_state
started=()
[[ $dist_state == reusable || $dist_state == mismatch ]] && started+=("a notarized build in $dist")
[[ -n "$local_tag" ]] && started+=("tag $tag in the public clone")
[[ -n "$remote_tag" ]] && started+=("tag $tag on GitHub")
[[ $rel_state != none ]] && started+=("a $rel_state GitHub release $tag")
if (( ${#started[@]} )) && (( ! resume )); then
  joined=$(printf '%s, ' "${started[@]}")
  fail "$version is already partly published (${joined%, }). To continue from there, run: scripts/publish-update.sh $version --resume$( (( critical )) && echo ' --critical' || true )$( (( dry )) && echo ' --dry-run' || true )"
fi
[[ $dist_state != mismatch ]] || fail "$dist holds a notarized build that does not match this run: $dist_problem. It is never rebuilt or deleted here; move it away (for example into dist/archive/) to build again."

# Build numbers: only a higher build installs; a resume after publishing finds its own feed live.
if (( live_build == build )); then
  [[ $dist_state == reusable ]] && cmp -s "$live" "$dist/appcast.xml" \
    || fail "the live feed already offers build $build, and it is not this run's dist/$version/appcast.xml. Raise CFBundleVersion."
  note "the live feed is already this release (a resume after publishing)"
  if [[ -f "$dist/publish.json" ]]; then
    previous_build=$(json_field "$dist/publish.json" previousBuild)
    previous_version=$(json_field "$dist/publish.json" previousVersion)
  fi
else
  (( build > live_build )) || fail "CFBundleVersion $build must be higher than the live feed's build $live_build"
  python3 -c 'import sys; a, b = ([int(x) for x in v.split(".")] for v in sys.argv[1:3]); sys.exit(0 if a > b else 1)' "$version" "${live_version:-0.0.0}" \
    || fail "version $version must be higher than the live $live_version"
  previous_build=$live_build; previous_version=$live_version
fi
if (( ${#started[@]} )); then joined=$(printf '%s; ' "${started[@]}"); note "already done: ${joined%; }"; fi

# ---------------------------------------------------------------- tests and rehearsal
checks_recorded=""
if [[ $dist_state == reusable && -f "$dist/publish.json" ]]; then checks_recorded=$(json_field "$dist/publish.json" checksPassed); fi
if [[ "$checks_recorded" == "$head" ]]; then
  say "Tests and rehearsal"
  note "skipped: they passed for $head before $dist was built"
else
  # The rehearsal starts from the build users have now: the live release's own notarized
  # manifest names its source commit. A dry run's prepare-only dist/VERSION, or this release's
  # own notarized one on a resume, never does (scripts/rehearsal-baseline.py).
  step="the rehearsal baseline"
  [[ -n "$previous_version" && -n "$previous_build" ]] \
    || fail "the release before $version is unknown (no $dist/publish.json), so the rehearsal has nothing to start from"
  baseline=$(python3 scripts/rehearsal-baseline.py dist Info.plist "$previous_version" "$previous_build" 2>&1) \
    || fail "the rehearsal starts from the live release's source: $baseline"
  read -r from_ref _ <<< "$baseline"
  git cat-file -e "$from_ref^{commit}" 2>/dev/null \
    || fail "dist/$previous_version/release.json names commit $from_ref, which this repository does not have"
  if [[ "$previous_build" == "$live_build" ]]; then
    scripts/check-feed.sh "$live" "dist/$previous_version/release.json" >/dev/null 2>&1 \
      || fail "dist/$previous_version/release.json does not describe the live feed byte for byte, so its source commit may not be what users run. Copy dist/$previous_version from the Mac that published it."
  fi
  note "the rehearsal starts from $previous_version (build $previous_build), built from $from_ref"

  step="the tests"
  say "./build.sh test (log: .build/publish/$version/test.log)"
  run ./build.sh test 2>&1 | tee "$logs/test.log" || fail "./build.sh test failed (log: .build/publish/$version/test.log)"

  step="the update rehearsal"
  say "scripts/rehearse-update.sh --from-ref $from_ref (log: .build/publish/$version/rehearsal.log)"
  servers() { pgrep -U "$(id -u)" -f 'http[.]server' 2>/dev/null | sort || true; }
  servers_before=$(servers)
  run scripts/rehearse-update.sh --from-ref "$from_ref" 2>&1 | tee "$logs/rehearsal.log" || fail "the update rehearsal failed (log: .build/publish/$version/rehearsal.log)"
  grep -q 'PASS update rehearsal' "$logs/rehearsal.log" || fail "the update rehearsal did not print PASS (log: .build/publish/$version/rehearsal.log)"
  left=$(comm -13 <(printf '%s\n' "$servers_before") <(servers) | tr '\n' ' ')
  [[ -z "$(trim "$left")" ]] || fail "the rehearsal left a local web server running (pid $(trim "$left")). Stop it, then run again."
  note "rehearsal passed; no web server left running"
fi

# ---------------------------------------------------------------- release.sh
step="the release build"
release_flags=()
(( critical )) && release_flags+=(--critical)
if [[ $dist_state == reusable ]]; then
  say "scripts/release.sh"
  note "skipped: $dist is notarized, built from HEAD with the same --critical, and its files match release.json"
else
  (( dry )) && release_flags+=(--prepare-only)
  say "scripts/release.sh $version${release_flags[*]+ ${release_flags[*]}} (log: .build/publish/$version/release.log)"
  run scripts/release.sh "$version" ${release_flags[@]+"${release_flags[@]}"} 2>&1 | tee "$logs/release.log" \
    || fail "scripts/release.sh failed (log: .build/publish/$version/release.log)"
fi
expect_notarized=1
(( dry )) && [[ $dist_state != reusable ]] && expect_notarized=0
problem=$(dist_check "$expect_notarized")
[[ "$problem" == ok ]] || fail "$dist does not match this run after release.sh: $problem"
python3 scripts/check-feed-item.py "$dist/appcast.xml" "$dist/release.json" || fail "$dist/appcast.xml does not describe release.json"
source_commit=$(json_field "$dist/release.json" sourceCommit)
if (( ! dry )); then
  python3 - "$dist/publish.json" "$version" "$build" "$head" "$critical" "$previous_version" "$previous_build" <<'EOF'
import json, sys
path, version, build, head, critical, prev_version, prev_build = sys.argv[1:]
json.dump({'version': version, 'build': int(build), 'sourceCommit': head, 'critical': critical == '1',
           'previousVersion': prev_version or None, 'previousBuild': int(prev_build) if prev_build else None,
           'checksPassed': head}, open(path, 'w'), indent=2)
EOF
fi

# ---------------------------------------------------------------- public snapshot
step="the public snapshot"
say "Public snapshot of $source_commit"
if (( dry )); then
  clone="$scratch/public"
  cp -R "$PUBLIC_CLONE" "$clone"
  note "working in a throwaway copy of the public clone"
else
  clone=$PUBLIC_CLONE
fi
g() { run git -C "$clone" "$@"; }
g fetch -q --no-tags origin "+refs/heads/main:refs/remotes/origin/main" || fail "could not fetch main from the public repository"
source_tree=$(git rev-parse "$source_commit^{tree}")
check_private_paths "$source_commit"

# check_identity <commit> [<tag object>]: author, committer and tagger are the noreply identity.
check_identity() {
  local who line
  for who in author committer; do
    line=$(g cat-file commit "$1" | sed -n "s/^$who \(.*\) [0-9][0-9]* [-+][0-9][0-9]*\$/\1/p" | head -1)
    [[ "$line" == "$identity" ]] || fail "the snapshot commit's $who is \"$line\", not $identity"
  done
  if [[ -n "${2:-}" ]]; then
    [[ "$(g cat-file -t "$2")" == tag ]] || fail "$tag in the public clone is not an annotated tag"
    g cat-file tag "$2" > "$scratch/tag.txt"
    line=$(sed -n 's/^tagger \(.*\) [0-9][0-9]* [-+][0-9][0-9]*$/\1/p' "$scratch/tag.txt" | head -1)
    [[ "$line" == "$identity" ]] || fail "the tagger of $tag is \"$line\", not $identity"
    [[ "$(sed -n 's/^object //p' "$scratch/tag.txt" | head -1)" == "$1" ]] || fail "$tag does not point at the snapshot commit"
    [[ "$(sed -n 's/^tag //p' "$scratch/tag.txt" | head -1)" == "$tag" ]] || fail "the tag object is not named $tag"
  fi
}
# check_messages <commit> <tag object>: the snapshot's commit and tag messages are exactly
# "Skydive Voice VERSION" and hold no private text. A reused snapshot was made by an earlier run
# or by hand, so its messages were never reviewed (Astra 6).
check_messages() {
  local want="Skydive Voice $version"
  g cat-file commit "$1" | sed '1,/^$/d' > "$scratch/commit-message.txt"
  g cat-file tag "$2" | sed '1,/^$/d' | sed '/^-----BEGIN PGP SIGNATURE-----$/,$d' > "$scratch/tag-message.txt"
  local how="If it was never pushed, delete it in the public clone (git tag -d $tag; git reset --hard origin/main) and run again."
  scan_text "the snapshot commit's message" "$scratch/commit-message.txt" || fail "private text in the snapshot commit's message (listed above). $how"
  scan_text "the message of $tag" "$scratch/tag-message.txt" || fail "private text in the message of $tag (listed above). $how"
  [[ "$(cat "$scratch/commit-message.txt")" == "$want" ]] || fail "the snapshot commit's message is not exactly \"$want\". $how"
  [[ "$(cat "$scratch/tag-message.txt")" == "$want" ]] || fail "the message of $tag is not exactly \"$want\". $how"
}
restore_clone() { g reset -q --hard HEAD >/dev/null 2>&1 || true; g clean -fdq >/dev/null 2>&1 || true; }

origin_main=$(g rev-parse refs/remotes/origin/main)
local_main=$(g rev-parse refs/heads/main)
if [[ "$local_main" != "$origin_main" ]] && g merge-base --is-ancestor "$local_main" "$origin_main"; then
  g merge -q --ff-only refs/remotes/origin/main
  local_main=$origin_main
  note "fast-forwarded the clone's main to GitHub's"
fi
local_tag=$(g rev-parse -q --verify "refs/tags/$tag" || true)
if [[ -z "$local_tag" && -n "$remote_tag" ]]; then
  g fetch -q --no-tags origin "refs/tags/$tag:refs/tags/$tag" || fail "could not fetch $tag from the public repository"
  local_tag=$(g rev-parse -q --verify "refs/tags/$tag")
  note "fetched $tag from GitHub to check it"
fi
if [[ -n "$local_tag" ]]; then
  commit=$(g rev-parse "$local_tag^{commit}")
  [[ "$(g rev-parse "$commit^{tree}")" == "$source_tree" ]] \
    || fail "$tag already exists for a different tree than $source_commit. A published tag is never moved; if it was never pushed, delete it in the public clone (git tag -d $tag; git reset --hard origin/main) and run again."
  [[ -z "$remote_tag" || "$remote_tag" == "$local_tag" ]] || fail "$tag on GitHub is a different tag object than the one in the public clone"
  check_identity "$commit" "$local_tag"
  check_messages "$commit" "$local_tag"
  if [[ "$local_main" != "$commit" ]]; then
    fail "the public clone's main is not at $tag's commit $commit"
  fi
  [[ "$commit" == "$origin_main" || "$(g rev-parse "$commit^")" == "$origin_main" ]] \
    || fail "$tag's commit is neither GitHub's main nor one commit on top of it"
  scan_tree "$clone" "$source_tree" || fail "private text in the existing snapshot (listed above)"
  note "reusing the snapshot commit $commit and tag $tag"
else
  [[ "$local_main" == "$origin_main" ]] || fail "the public clone's main has commits that are not on GitHub; reset it to origin/main first"
  g rm -r -q -f -- . >/dev/null
  git archive --format=tar "$source_commit" | tar -x -f - -C "$clone" || { restore_clone; fail "could not unpack the source commit into the public clone"; }
  why="an export-ignore or export-subst attribute, a submodule or another file git archive leaves out or changes"
  git ls-tree -r -z --name-only "$source_commit" | g --literal-pathspecs add -f --pathspec-from-file=- --pathspec-file-nul >/dev/null 2>&1 \
    || { restore_clone; fail "the public snapshot is not the source tree $source_tree: git archive left files out ($why)"; }
  snapshot_tree=$(g write-tree)
  if [[ "$snapshot_tree" != "$source_tree" ]]; then
    restore_clone
    fail "the public snapshot's tree $snapshot_tree is not the source tree $source_tree ($why)"
  fi
  if ! scan_tree "$clone" "$snapshot_tree"; then
    restore_clone
    fail "private text in the public snapshot (listed above). Remove it, or add a verified \"path text\" pair to internal/public-scan-allow.txt."
  fi
  git_id=(env -u GIT_AUTHOR_DATE -u GIT_COMMITTER_DATE GIT_AUTHOR_NAME="$PUBLISH_NAME" GIT_AUTHOR_EMAIL="$PUBLISH_EMAIL"
          GIT_COMMITTER_NAME="$PUBLISH_NAME" GIT_COMMITTER_EMAIL="$PUBLISH_EMAIL"
          git -C "$clone" -c user.name="$PUBLISH_NAME" -c user.email="$PUBLISH_EMAIL" -c user.useConfigOnly=true
          -c commit.gpgSign=false -c tag.gpgSign=false -c tag.forceSignAnnotated=false)
  run "${git_id[@]}" commit -q --no-verify -m "Skydive Voice $version" || { restore_clone; fail "could not commit the snapshot"; }
  run "${git_id[@]}" tag -a "$tag" -m "Skydive Voice $version" || fail "could not tag the snapshot"
  commit=$(g rev-parse HEAD)
  local_tag=$(g rev-parse "refs/tags/$tag")
  check_identity "$commit" "$local_tag"
  check_messages "$commit" "$local_tag"
  note "snapshot commit $commit, tag $tag$( (( dry )) && echo ' (throwaway copy)' || true )"
fi
[[ "$(g rev-parse "$commit^{tree}")" == "$source_tree" ]] || fail "the snapshot commit's tree is not the source tree"
[[ "$(g rev-list --count "$origin_main..$commit")" -le 1 ]] || fail "the snapshot is more than one commit on top of GitHub's main"
if (( dry )); then
  note "snapshot compared with GitHub's main:"
  g diff --stat "$origin_main" "$commit" | sed 's/^/     /'
fi

# ---------------------------------------------------------------- push
step="the push"
say "Push main and $tag"
if [[ "$(remote_ref refs/heads/main)" == "$commit" && "$remote_tag" == "$local_tag" ]]; then
  note "already on GitHub"
else
  # Exactly these two refs: --no-follow-tags keeps push.followTags from adding other local tags.
  act git -C "$PUBLIC_CLONE" push --atomic --no-follow-tags origin refs/heads/main "refs/tags/$tag" || fail "the push failed (an atomic push changes both refs or neither); run again with --resume"
  if (( ! dry )); then
    g ls-remote origin refs/heads/main "refs/tags/$tag" > "$scratch/remote.txt" || fail "could not read back the pushed refs"
    [[ "$(remote_ref refs/heads/main)" == "$commit" && "$(remote_ref "refs/tags/$tag")" == "$local_tag" ]] \
      || fail "GitHub does not show main at $commit and $tag after the push"
  fi
fi

# ---------------------------------------------------------------- release, feed last
step="the GitHub release"
say "GitHub release $tag (disk images first, the feed last)"
dmg=$(json_field "$dist/release.json" dmg); stable=$(json_field "$dist/release.json" stableDmg)
# check_assets dmg|all: sets bad (assets to upload again) and extra (assets that do not belong).
# Each asset is downloaded on its own and checked by its bytes (size and SHA-256); one that
# cannot be downloaded (a broken upload) counts as wrong and is uploaded again, and gh's own
# message for it is printed. An asset verified earlier in this run, and not uploaded since, is
# not downloaded again.
verified=" "
check_assets() {
  local name
  mkdir -p "$scratch/assets"
  release_state
  [[ $rel_state != none ]] || fail "release $tag is not on GitHub"
  python3 -c 'import json,sys; print("\n".join(a["name"] for a in json.load(open(sys.argv[1])).get("assets") or []))' \
    "$scratch/view.json" > "$scratch/names.txt" || fail "could not read the asset names of $tag"
  for name in "$dmg" "$stable" appcast.xml; do
    [[ $1 == all || $name != appcast.xml ]] || continue
    [[ "$verified" != *" $name "* ]] || continue
    rm -f "$scratch/assets/$name" "$scratch/download-$name.err"
    grep -qxF -- "$name" "$scratch/names.txt" || continue
    run gh release download "$tag" --repo "$repo" --dir "$scratch/assets" --pattern "$name" --clobber \
      >/dev/null 2> "$scratch/download-$name.err" || true
  done
  python3 - "$dist/release.json" "$scratch/names.txt" "$scratch/assets" "$1" > "$scratch/check.txt" <<'EOF' \
    || fail "could not compare the assets of $tag with release.json"
import hashlib, json, os, sys
manifest, names, folder, mode = sys.argv[1:]
r = json.load(open(manifest))
want = {r['dmg']: (r['length'], r['sha256']), r['stableDmg']: (r['length'], r['sha256'])}
if mode == 'all':
    want['appcast.xml'] = (r['feedLength'], r['feedSha256'])
have = set(line.strip() for line in open(names) if line.strip())
def sha(path):
    h = hashlib.sha256()
    with open(path, 'rb') as f:
        for chunk in iter(lambda: f.read(1 << 20), b''):
            h.update(chunk)
    return h.hexdigest()
def good(name, length, digest):
    path = os.path.join(folder, name)
    return name in have and os.path.isfile(path) and os.path.getsize(path) == length and sha(path) == digest
bad = [n for n, (length, digest) in sorted(want.items()) if not good(n, length, digest)]
extra = sorted(have - {r['dmg'], r['stableDmg'], 'appcast.xml'})
print(' '.join(bad)); print(' '.join(extra))
EOF
  bad=$(sed -n 1p "$scratch/check.txt"); extra=$(sed -n 2p "$scratch/check.txt")
  [[ -z "$extra" ]] || fail "release $tag holds assets that do not belong to it: $extra. Remove them on GitHub, then resume."
  for name in "$dmg" "$stable" appcast.xml; do
    [[ $1 == all || $name != appcast.xml ]] || continue
    if [[ " $bad " == *" $name "* ]]; then
      if [[ -s "$scratch/download-$name.err" ]]; then
        echo "   gh release download $name: $(tr '\n' ' ' < "$scratch/download-$name.err")" >&2
      fi
    else
      [[ "$verified" == *" $name "* ]] || verified+="$name "
    fi
  done
}
# check_release_text: the release's title is "Skydive Voice VERSION" and its notes are exactly
# docs/release-notes/VERSION.txt (the reviewed notes, scanned with the tree). A release left by an
# earlier run or edited on GitHub is set back to them before anything is published or reported
# done (Astra 6). Private text in it is named by list line, never printed.
release_text() { # prints ok, or what differs; writes the text to scan
  python3 - "$scratch/view.json" "$notes" "Skydive Voice $version" "$scratch/release-text.txt" <<'PY'
import json, sys
view, notes, title, out = sys.argv[1:]
v = json.load(open(view))
def norm(t):
    t = (t or "").replace("\r\n", "\n").replace("\r", "\n").strip()
    return "\n".join(line.rstrip() for line in t.split("\n"))
open(out, "w", encoding="utf-8").write((v.get("name") or "") + "\n" + (v.get("body") or "") + "\n")
problems = []
if v.get("name") != title:
    problems.append("its title")
if norm(v.get("body")) != norm(open(notes, encoding="utf-8").read()):
    problems.append("its notes")
print(" and ".join(problems) or "ok")
PY
}
check_release_text() {
  local what clean=1
  release_state
  [[ $rel_state != none ]] || return 0
  what=$(release_text) || fail "could not read the title and notes of $tag"
  scan_text "the title or notes of the $rel_state release $tag" "$scratch/release-text.txt" || clean=0
  if [[ "$what" == ok && $clean == 1 ]]; then return 0; fi
  [[ "$what" == ok ]] && what="its text"
  note "$what on GitHub differ from $notes; setting them back"
  act gh release edit "$tag" --repo "$repo" --title "Skydive Voice $version" --notes-file "$notes" \
    || fail "could not set the title and notes of $tag back to $notes"
  (( dry )) && return 0
  release_state
  what=$(release_text) || fail "could not read the title and notes of $tag"
  scan_text "the title or notes of $tag" "$scratch/release-text.txt" || fail "private text is still in the title or notes of $tag (listed above)"
  [[ "$what" == ok ]] || fail "$what of $tag still differ from $notes after setting them"
}
upload_again() { # upload_again <names...>
  local files=() name
  for name in "$@"; do files+=("$dist/$name"); verified=${verified// $name / }; done
  act gh release upload "$tag" --repo "$repo" --clobber "${files[@]}" || fail "uploading ${*} to $tag failed; run again with --resume"
}
release_state
if [[ $rel_state == none ]]; then
  act gh release create "$tag" --repo "$repo" --draft --verify-tag --title "Skydive Voice $version" --notes-file "$notes" \
    "$dist/$dmg" "$dist/$stable" || fail "creating the draft release $tag failed; run again with --resume"
  if (( dry )); then
    act gh release upload "$tag" --repo "$repo" --clobber "$dist/appcast.xml"
    note "then: every asset checked (name, size, SHA-256) against $dist/release.json"
    act gh release edit "$tag" --repo "$repo" --draft=false --latest
  else
    # GitHub can take a moment to list a release it has just made: three lookups, a little apart.
    for attempt in 1 2 3; do
      release_state
      [[ $rel_state == none ]] || break
      if (( attempt < 3 )); then sleep "$lookup_interval"; fi
    done
    [[ $rel_state != none ]] \
      || fail "GitHub does not list the draft release $tag it just made (3 lookups, ${lookup_interval}s apart). Wait a minute, then run again with --resume."
  fi
fi
if (( ! dry )) || [[ $rel_state != none ]]; then
  check_release_text
  if [[ $rel_state == published ]]; then
    published=1
    note "$tag is already published"
  else
    check_assets dmg
    if [[ -n "$bad" ]]; then
      note "disk images missing or different on the draft: $bad"
      # shellcheck disable=SC2086  # asset names hold no spaces
      upload_again $bad
      (( dry )) || { check_assets dmg; [[ -z "$bad" ]] || fail "the disk images on $tag still differ from release.json: $bad"; }
    fi
    check_assets all
    if [[ -n "$bad" ]]; then
      # shellcheck disable=SC2086
      upload_again $bad
      (( dry )) || { check_assets all; [[ -z "$bad" ]] || fail "the assets of $tag still differ from release.json: $bad"; }
    fi
    (( dry )) || note "assets checked: $dmg, $stable and appcast.xml match release.json"
    (( dry )) || published=1
    act gh release edit "$tag" --repo "$repo" --draft=false --latest || fail "publishing $tag failed"
    if (( ! dry )); then
      release_state
      [[ $rel_state == published ]] || fail "$tag is still a draft after publishing"
    fi
  fi
fi

# ---------------------------------------------------------------- verify
step="the release check"
if (( dry )); then
  say "Feed it would publish ($dist/appcast.xml)"
  sed 's/^/     /' "$dist/appcast.xml"
  say "Then"
  note "would run: scripts/verify-release.sh $version (retried for up to $((verify_timeout / 60)) minutes)"
  echo
  echo "DRY RUN done: nothing was notarized, committed or tagged in your clone, pushed or changed on GitHub."
  exit 0
fi
say "scripts/verify-release.sh $version"
deadline=$((SECONDS + verify_timeout)); attempt=0
until run scripts/verify-release.sh "$version" > "$logs/verify.log" 2>&1; do
  attempt=$((attempt + 1))
  if (( SECONDS >= deadline )); then
    sed 's/^/     /' "$logs/verify.log" >&2
    fail "scripts/verify-release.sh $version did not pass within $((verify_timeout / 60)) minutes ($attempt attempts)"
  fi
  note "not consistent yet (attempt $attempt): $(tail -1 "$logs/verify.log")"
  note "GitHub's latest link can lag; trying again in ${verify_interval}s"
  sleep "$verify_interval"
done
sed 's/^/     /' "$logs/verify.log"
echo
echo "PASS Skydive Voice $version is published: https://github.com/$repo/releases/tag/$tag"
rollback_text
