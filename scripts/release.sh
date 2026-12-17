#!/bin/bash
# scripts/release.sh VERSION [--prepare-only] [--critical] [--notes notes.txt]
#
# Release notes come from docs/release-notes/VERSION.txt (or --notes); a missing file stops it.
# The feed's description is "What's new in VERSION" with those items, then up to three earlier
# versions from docs/release-notes/ (docs/release-notes/README.md has the convention).
#
# Builds, signs, notarizes and packages Skydive Voice into dist/VERSION/:
#   Skydive Voice.app          Developer ID, hardened runtime, secure timestamps, stapled
#   Skydive-Voice-VERSION.dmg  signed, notarized, stapled (upload this to the vVERSION release)
#   Skydive-Voice.dmg          byte-identical copy with a stable name
#   appcast.xml                signed feed; its enclosure is the versioned DMG
#   release.json (sizes and SHA-256 of the DMG and the signed feed), dSYMs zip, notary logs
# --critical marks the update critical in the feed (<sparkle:criticalUpdate/>) and in
# release.json ("critical"); scripts/verify-release.sh checks that the two agree.
# --prepare-only runs everything up to notarization (no Apple submission, nothing stapled)
# so the signing and the disk image can be checked first. Nothing is uploaded either way.
# A later full run replaces a prepare-only output. A notarized release in dist/VERSION is
# never deleted by this script: move it away yourself (scripts/release-output.sh decides).
#
# NOTARY_PROFILE  notarytool keychain profile (default zenalabs-notary). Create it once, either
#                 with an App Store Connect API key (the key file is read once, then kept in the
#                 keychain):
#                   xcrun notarytool store-credentials zenalabs-notary --key AuthKey_<KEYID>.p8 --key-id <KEYID> --issuer <ISSUER-UUID>
#                 or with an Apple ID and an app-specific password (it asks for the password):
#                   xcrun notarytool store-credentials zenalabs-notary --apple-id <apple id> --team-id 9RM56HB5B4
set -euo pipefail
cd "$(dirname "$0")/.."
root=$PWD

usage() { echo 'Usage: scripts/release.sh VERSION [--prepare-only] [--critical] [--notes notes.txt]' >&2; exit 2; }
[[ $# -ge 1 ]] || usage
version=$1; shift
prepare=0; critical=0; notes=""; notes_given=0
while [[ $# -gt 0 ]]; do
  case $1 in
    --prepare-only) prepare=1; shift ;;
    --critical) critical=1; shift ;;
    --notes) [[ $# -ge 2 ]] || usage; notes=$2; notes_given=1; shift 2 ;;
    *) usage ;;
  esac
done
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || usage
[[ $notes_given == 1 ]] || notes="docs/release-notes/$version.txt"

identity='Developer ID Application: Zena Labs LLC (9RM56HB5B4)'
team=9RM56HB5B4
profile=${NOTARY_PROFILE:-zenalabs-notary}
repo=moekoelueker/skydive-voice
feed="https://github.com/$repo/releases/latest/download/appcast.xml"
dmg_url="https://github.com/$repo/releases/download/v$version/Skydive-Voice-$version.dmg"
out="$root/dist/$version"
fail() { echo "Release stopped: $*" >&2; exit 1; }
step() { echo; echo "== $*"; }
plist() { /usr/libexec/PlistBuddy -c "Print :$1" "$2" 2>/dev/null || true; }

# ---------------------------------------------------------------- preflight
step "Preflight"
[[ "$(plist CFBundleShortVersionString Info.plist)" == "$version" ]] \
  || fail "Info.plist says $(plist CFBundleShortVersionString Info.plist), not $version. Update CFBundleShortVersionString and CFBundleVersion first."
build=$(plist CFBundleVersion Info.plist)
[[ "$build" =~ ^[0-9]+$ ]] || fail "CFBundleVersion must be a whole number"
[[ "$(plist SUFeedURL Info.plist)" == "$feed" ]] || fail "SUFeedURL must be $feed"
[[ -z "$(plist SVUpdateRehearsal Info.plist)" && -z "$(plist NSAppTransportSecurity Info.plist)" ]] \
  || fail "Info.plist carries update-rehearsal settings"
[[ "$(plist SUVerifyUpdateBeforeExtraction Info.plist)" == true && "$(plist SURequireSignedFeed Info.plist)" == true ]] \
  || fail "Info.plist must turn on SUVerifyUpdateBeforeExtraction and SURequireSignedFeed"
# The build below always uses this Info.plist, whatever the environment says (INS-13).
[[ -z "${INFO_PLIST:-}" && -z "${REHEARSAL:-}" ]] || echo "note: INFO_PLIST/REHEARSAL in the environment are ignored; the release uses Info.plist"
if [[ -n "$(git status --porcelain --untracked-files=normal)" ]]; then
  [[ $prepare == 1 ]] || fail "the git tree is not clean. Commit or stash first."
  echo "warning: the git tree is not clean (allowed with --prepare-only)"
fi
security find-identity -v -p codesigning | grep -qF "$identity" || fail "missing signing identity: $identity"
sparkle=$(scripts/fetch-sparkle.sh)
public=$("$sparkle/bin/generate_keys" --account skydive-voice -p 2>/dev/null) \
  || fail "no Sparkle signing key in the login keychain (account skydive-voice)"
[[ "$public" == "$(plist SUPublicEDKey Info.plist)" ]] || fail "the keychain's Sparkle key does not match SUPublicEDKey"
command -v python3 >/dev/null || fail "python3 is needed for dmgbuild"
notary_help="Create the notary profile \"$profile\" once, with an App Store Connect API key:
  xcrun notarytool store-credentials $profile --key AuthKey_<KEYID>.p8 --key-id <KEYID> --issuer <ISSUER-UUID>
or with an Apple ID and an app-specific password (it asks for the password):
  xcrun notarytool store-credentials $profile --apple-id <apple id> --team-id $team
then run this again (or set NOTARY_PROFILE to another profile)."
if [[ $prepare == 0 ]]; then
  xcrun notarytool history --keychain-profile "$profile" >/dev/null 2>&1 \
    || fail "notary profile \"$profile\" is missing or not signed in.
$notary_help"
fi
[[ -f "$notes" ]] || fail "release notes not found: $notes (write docs/release-notes/$version.txt)"
[[ -s "$notes" ]] || fail "release notes are empty: $notes"
# Temporary files (the live feed, the build scratch) live in one folder, removed on any exit.
scratch=$(mktemp -d "${TMPDIR:-/tmp}/skydive-voice-release.XXXXXX")
# The worker builds in a folder under /tmp, not this user's temporary folder: SwiftPM writes
# the absolute path of FluidAudio's resource bundle into the binary as a string (its
# Bundle.module fallback), which no prefix map rewrites, and a per-user /var/folders path
# must not ship. mktemp makes it private (0700) with a random name.
worker_scratch=$(mktemp -d /tmp/skydive-voice-worker.XXXXXX)
trap 'rm -rf "$scratch" "$worker_scratch"' EXIT
# Sparkle installs only a higher build: compare with the feed users have now.
live_feed="$scratch/live-appcast.xml"
live_code=$(curl -sSL --max-time 20 -o "$live_feed" -w '%{http_code}' "$feed" 2>/dev/null) || live_code=000
case $live_code in
  200)
    live_build=$(python3 scripts/feed-build.py "$live_feed" 2>&1) || fail "the live feed at $feed does not parse: $live_build"
    (( build > live_build )) || fail "CFBundleVersion $build must be higher than the live feed's build $live_build"
    echo "live feed: build $live_build; this release: build $build" ;;
  404) echo "no live feed yet (first release)" ;;
  *) [[ $prepare == 1 ]] || fail "could not read the live feed (HTTP $live_code) to compare build numbers"
     echo "warning: could not read the live feed (HTTP $live_code); a full release checks it" ;;
esac
out_state=$(scripts/release-output.sh "$out") || fail "could not tell what dist/$version holds"
case $out_state in
  new) ;;
  finished) fail "$out holds a notarized release. It is never deleted automatically; move it away first." ;;
  replace) echo "replacing the earlier unfinished or prepare-only output in dist/$version"; rm -rf "$out" ;;
  *) fail "unexpected state of dist/$version: $out_state" ;;
esac
mkdir -p "$out"
echo "Skydive Voice $version ($build), $( [[ $prepare == 1 ]] && echo 'prepare only' || echo 'full release' )$( [[ $critical == 1 ]] && echo ', critical update' || true )"

# ---------------------------------------------------------------- clean build
step "Clean build, signed with $identity"
app="$out/Skydive Voice.app"
# The canonical Info.plist and no rehearsal mode, never anything inherited (INS-13).
RELEASE=1 REHEARSAL=0 INFO_PLIST="$root/Info.plist" SIGN_IDENTITY="$identity" WORKER_SCRATCH="$worker_scratch/worker" DSYM_DIR="$out/dSYMs" \
  APP_OUTPUT="$app" ./build.sh build > "$out/build.log" 2>&1 || { tail -40 "$out/build.log"; fail "build failed (dist/$version/build.log)"; }
(cd "$out" && ditto -c -k --keepParent dSYMs "Skydive-Voice-$version-dSYMs.zip" && rm -rf dSYMs)

step "Signatures"
codesign --verify --deep --strict --verbose=2 "$app"
for code in "$app/Contents/Frameworks/Sparkle.framework/Versions/B/Autoupdate" \
  "$app/Contents/Frameworks/Sparkle.framework/Versions/B/Updater.app" "$app/Contents/Frameworks/Sparkle.framework" \
  "$app/Contents/Helpers/SkydiveVoiceWorker" "$app"; do
  details=$(codesign -dvv "$code" 2>&1)
  grep -qF "Authority=$identity" <<< "$details" || fail "${code#"$out/"} is not signed by $identity"
  grep -qF "TeamIdentifier=$team" <<< "$details" || fail "${code#"$out/"} has the wrong team"
  grep -q '^Timestamp=' <<< "$details" || fail "${code#"$out/"} has no secure timestamp"
  grep -q 'flags=.*runtime' <<< "$details" || fail "${code#"$out/"} lacks the hardened runtime"
  [[ -z "$(codesign -d --entitlements - --xml "$code" 2>/dev/null)" ]] || fail "${code#"$out/"} carries entitlements"
  echo "ok ${code#"$out/"}"
done
scripts/check-bundle.sh "$app" --release
# What ships is exactly the canonical Info.plist, and it says what this release announces:
# version, build, identifier, feed, the keychain's public key and both verification switches.
cmp -s "$root/Info.plist" "$app/Contents/Info.plist" || fail "the packaged Info.plist is not the repository's Info.plist"
scripts/check-release-plist.sh "$app" "$version" "$build" "$public" "$feed" || fail "the packaged Info.plist does not match this release"
# No builder path in the shipped binaries: home folder, the source folder (also outside the
# home folder), temporary build folders or user name.
# check-strings.sh searches a saved copy of the strings, so a match is never lost to a pipe.
for binary in "$app/Contents/MacOS/SkydiveVoice" "$app/Contents/Helpers/SkydiveVoiceWorker"; do
  scripts/check-strings.sh "$binary" "$HOME" "$root/" "${TMPDIR:+${TMPDIR%/}}" "/private/var/folders/" "/var/folders/" "$scratch" "/Users/$(id -un)/" \
    || fail "${binary#"$out/"} mentions a builder path (see above)"
done

step "Smoke test from a temporary folder with .build moved aside"
smoke="$scratch/smoke"
mkdir -p "$smoke"
ditto "$app" "$smoke/Skydive Voice.app"
[[ ! -e .build.release-aside ]] || fail ".build.release-aside exists from an earlier run. Move it back to .build (or delete it), then run again."
mv .build .build.release-aside
restore() { if [[ -d .build.release-aside ]]; then mv .build.release-aside .build; fi; }
trap 'restore; rm -rf "$scratch" "$worker_scratch"' EXIT
"$smoke/Skydive Voice.app/Contents/MacOS/SkydiveVoice" --smoke-test || { restore; fail "the smoke test failed"; }
restore

notarize() { # notarize <file> <label>
  local file=$1 label=$2 result id status
  result=$(xcrun notarytool submit "$file" --keychain-profile "$profile" --wait --output-format json) || true
  echo "$result" > "$out/notary-$label.json"
  id=$(python3 -c 'import json,sys; print(json.load(sys.stdin).get("id",""))' <<< "$result" 2>/dev/null || true)
  status=$(python3 -c 'import json,sys; print(json.load(sys.stdin).get("status",""))' <<< "$result" 2>/dev/null || true)
  if [[ "$status" != Accepted ]]; then
    [[ -n "$id" ]] && xcrun notarytool log "$id" --keychain-profile "$profile" "$out/notary-$label-log.json" || true
    [[ -f "$out/notary-$label-log.json" ]] && cat "$out/notary-$label-log.json" >&2
    fail "notarization of $label returned \"${status:-no answer}\" (see dist/$version/notary-$label*.json)"
  fi
  xcrun notarytool log "$id" --keychain-profile "$profile" "$out/notary-$label-log.json" >/dev/null 2>&1 || true
  echo "notarized $label ($id)"
}

if [[ $prepare == 0 ]]; then
  step "Notarize and staple the app"
  ditto -c -k --keepParent "$app" "$scratch/app.zip"
  notarize "$scratch/app.zip" app
  xcrun stapler staple "$app"
  xcrun stapler validate "$app"
  spctl -a -t exec -vv "$app"
fi

step "Disk image"
dmg="$out/Skydive-Voice-$version.dmg"
scripts/make-dmg.sh "$app" "$dmg"
codesign --force --timestamp --sign "$identity" "$dmg"
codesign --verify --strict --verbose=2 "$dmg"
if [[ $prepare == 0 ]]; then
  notarize "$dmg" dmg
  xcrun stapler staple "$dmg"
  xcrun stapler validate "$dmg"
  spctl -a -t open --context context:primary-signature -vv "$dmg"
fi
cp "$dmg" "$out/Skydive-Voice.dmg"
sha=$(shasum -a 256 "$dmg" | cut -d' ' -f1)
[[ "$(shasum -a 256 "$out/Skydive-Voice.dmg" | cut -d' ' -f1)" == "$sha" ]] || fail "the stable-named DMG differs"

step "Appcast"
signed=$(scripts/sparkle-sign.sh "$dmg")
signature=$(sed -n 's/.*sparkle:edSignature="\([^"]*\)".*/\1/p' <<< "$signed")
length=$(sed -n 's/.*length="\([0-9]*\)".*/\1/p' <<< "$signed")
[[ -n "$signature" && "$length" == "$(stat -f%z "$dmg")" ]] || fail "sign_update gave no usable signature"
xcrun swift scripts/edsig.swift "$dmg" "$signature" "$(plist SUPublicEDKey "$app/Contents/Info.plist")" \
  || fail "the DMG signature does not verify against the app's SUPublicEDKey"
critical_flag=()
[[ $critical == 1 ]] && critical_flag=(--critical)
python3 scripts/appcast.py --version "$version" --build "$build" --url "$dmg_url" --length "$length" \
  --signature "$signature" --output "$out/appcast.xml" --notes "$notes" --history docs/release-notes ${critical_flag[@]+"${critical_flag[@]}"}
scripts/sparkle-sign.sh "$out/appcast.xml"
scripts/sparkle-sign.sh --verify "$out/appcast.xml" >/dev/null || fail "the signed feed does not verify"
# verify-release.sh compares the published feed with exactly these bytes.
feed_length=$(stat -f%z "$out/appcast.xml")
feed_sha=$(shasum -a 256 "$out/appcast.xml" | cut -d' ' -f1)

python3 - "$out" "$version" "$build" "$dmg_url" "$feed" "$sha" "$length" "$signature" "$prepare" "$feed_length" "$feed_sha" "$critical" <<'EOF'
import json, subprocess, sys
out, version, build, url, feed, sha, length, signature, prepare, feed_length, feed_sha, critical = sys.argv[1:]
commit = subprocess.run(['git', 'rev-parse', 'HEAD'], capture_output=True, text=True).stdout.strip()
dirty = bool(subprocess.run(['git', 'status', '--porcelain'], capture_output=True, text=True).stdout.strip())
json.dump({'version': version, 'build': int(build), 'dmg': 'Skydive-Voice-%s.dmg' % version, 'stableDmg': 'Skydive-Voice.dmg',
           'downloadURL': url, 'feed': feed, 'sha256': sha, 'length': int(length), 'edSignature': signature,
           'feedLength': int(feed_length), 'feedSha256': feed_sha,
           'notarized': prepare == '0', 'critical': critical == '1', 'sourceCommit': commit, 'sourceDirty': dirty},
          open(out + '/release.json', 'w'), indent=2)
EOF

step "Done"
ls -l "$out"
if [[ $prepare == 1 ]]; then
  echo "PREPARED, NOT NOTARIZED: dist/$version. Run scripts/release.sh $version again without --prepare-only to notarize."
else
  echo "Upload to the GitHub release v$version: Skydive-Voice-$version.dmg, Skydive-Voice.dmg and appcast.xml."
  echo "Then run scripts/verify-release.sh $version."
fi
