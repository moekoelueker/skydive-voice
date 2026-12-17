#!/bin/bash
# ./build.sh [build | test | bench [--extended] | cold [n] | sample <png> | snapshots | offline | download <new dir>]
#
# Builds Skydive Voice.app with its embedded voice worker and Sparkle, signs it inside
# out, checks the bundle, and for anything but "build" also compiles and runs the
# .build/check harness against that app. "test" then runs scripts/test-publish.sh.
#
# APP_OUTPUT      where the app goes (default .build/Skydive Voice.app)
# SIGN_IDENTITY   codesign identity (default: the first Apple Development identity)
# RELEASE=1       secure timestamps, dSYMs to DSYM_DIR, stripped binaries and the release
#                 bundle check (scripts/release.sh sets it)
# WORKER_SCRATCH  SwiftPM scratch folder for the worker (default .build/worker)
# INFO_PLIST      a different Info.plist; only scripts/rehearse-update.sh uses this, with
#                 REHEARSAL=1, and the release check rejects what it adds
set -euo pipefail
cd "$(dirname "$0")"
root=$PWD
mode=${1:-build}
case $mode in
  build|test|bench|cold|sample|snapshots|offline|transport|download|release|folders) ;;
  *) echo "Usage: ./build.sh build|test|bench|cold|sample|snapshots|offline|download" >&2; exit 2 ;;
esac
app="${APP_OUTPUT:-$root/.build/Skydive Voice.app}"
app="${app%/}"
[[ "$app" == *.app ]] || { echo "APP_OUTPUT must end in .app" >&2; exit 2; }
release=${RELEASE:-0}
identity=${SIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk -F'"' '/Apple Development/ {print $2; exit}')}
[[ -n "$identity" ]] || { echo 'An Apple Development signing identity is required.' >&2; exit 1; }
if [[ $release == 1 ]]; then timestamp=--timestamp; else timestamp=--timestamp=none; fi
mkdir -p .build

# Pinned dependencies.
sparkle=$(scripts/fetch-sparkle.sh)
grep -q '"revision" : "4dbf4f9f9a5ff3a53ade848d7ba4e3df13db859b"' Worker/Package.resolved \
  || { echo 'Worker/Package.resolved must pin FluidAudio 0.15.6 (4dbf4f9f).' >&2; exit 1; }

# The voice worker. Release mode always: synthesis speed depends on it. Release builds
# map the source and scratch folders so no builder path lands in the binary.
scratch=${WORKER_SCRATCH:-$root/.build/worker}
maps=()
[[ $release == 1 ]] && maps=(-Xswiftc -debug-prefix-map -Xswiftc "$scratch=/build" -Xswiftc -debug-prefix-map -Xswiftc "$root=/src"
  -Xswiftc -file-prefix-map -Xswiftc "$scratch=/build" -Xswiftc -file-prefix-map -Xswiftc "$root=/src")
swift build -c release --package-path Worker --product SkydiveVoiceWorker --scratch-path "$scratch" ${maps[@]+"${maps[@]}"} >&2
worker="$scratch/release/SkydiveVoiceWorker"
[[ -x "$worker" ]] || { echo "The worker build did not produce $worker" >&2; exit 1; }

# Assemble in a fresh folder, then swap into place.
work=$(mktemp -d "$root/.build/assemble.XXXXXX")
trap 'rm -rf "$work"' EXIT
bundle="$work/Skydive Voice.app"
contents="$bundle/Contents"
mkdir -p "$contents/MacOS" "$contents/Helpers" "$contents/Frameworks" "$contents/Resources"
cp "${INFO_PLIST:-Info.plist}" "$contents/Info.plist"
cp Assets/AppIcon.icns LICENSE THIRD_PARTY_LICENSES.md "$contents/Resources/"
# Release notes for Settings > About > What's new: docs/release-notes/VERSION.txt for every
# version up to the one being built (line 1 a one-sentence summary, then one item per line).
version_le() { # version_le A B: A <= B, compared number by number
  local IFS=. i
  local -a a=($1) b=($2)
  for ((i = 0; i < ${#a[@]} || i < ${#b[@]}; i++)); do
    (( 10#${a[i]:-0} < 10#${b[i]:-0} )) && return 0
    (( 10#${a[i]:-0} > 10#${b[i]:-0} )) && return 1
  done
  return 0
}
built_version=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$contents/Info.plist")
for notes in docs/release-notes/*.txt; do
  [[ -f "$notes" ]] || continue
  notes_version=$(basename "$notes" .txt)
  [[ $notes_version =~ ^[0-9]+(\.[0-9]+)*$ ]] && version_le "$notes_version" "$built_version" || continue
  mkdir -p "$contents/Resources/ReleaseNotes"
  cp "$notes" "$contents/Resources/ReleaseNotes/$notes_version.txt"
done
debug=()
[[ $release == 1 ]] && debug=(-g)
# Update-rehearsal copies only (scripts/rehearse-update.sh sets REHEARSAL=1): compiles in the
# rehearsal's microphone switch. Every other build, release builds included, defines nothing.
defines=()
[[ ${REHEARSAL:-0} == 1 ]] && defines=(-DREHEARSAL)
# Run from the work folder: with -g, swiftc leaves its dSYM and module files there.
(cd "$work" && swiftc -swift-version 5 -O -whole-module-optimization -target arm64-apple-macosx26.0 ${debug[@]+"${debug[@]}"} \
  ${defines[@]+"${defines[@]}"} \
  -file-prefix-map "$root=/src" -debug-prefix-map "$root=/src" -F "$sparkle" -framework Sparkle \
  -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
  "$root"/Sources/*.swift "$root"/Worker/Sources/VoiceProtocol/*.swift -o "$work/SkydiveVoice")
cp "$work/SkydiveVoice" "$contents/MacOS/SkydiveVoice"
ditto "$worker" "$contents/Helpers/SkydiveVoiceWorker"
# Sparkle without what a non-sandboxed app never loads: its XPC services and headers.
framework="$contents/Frameworks/Sparkle.framework"
ditto "$sparkle/Sparkle.framework" "$framework"
rm -rf "$framework/XPCServices" "$framework/Versions/B/XPCServices" "$framework/Headers" \
  "$framework/Versions/B/Headers" "$framework/PrivateHeaders" "$framework/Versions/B/PrivateHeaders" \
  "$framework/Modules" "$framework/Versions/B/Modules"
# Apple Silicon only.
for code in "$framework/Versions/B/Sparkle" "$framework/Versions/B/Autoupdate" "$framework/Versions/B/Updater.app/Contents/MacOS/Updater"; do
  lipo "$code" -thin arm64 -output "$code.arm64" && mv "$code.arm64" "$code"
done

# Release binaries ship stripped; their symbols are kept as dSYMs for crash reports.
if [[ $release == 1 ]]; then
  dsyms=${DSYM_DIR:-$root/.build/dSYMs}
  mkdir -p "$dsyms"
  rm -rf "$dsyms/SkydiveVoice.dSYM" "$dsyms/SkydiveVoiceWorker.dSYM"
  mv "$work/SkydiveVoice.dSYM" "$dsyms/SkydiveVoice.dSYM"
  dsymutil "$worker" -o "$dsyms/SkydiveVoiceWorker.dSYM"
  strip -x "$contents/MacOS/SkydiveVoice" "$contents/Helpers/SkydiveVoiceWorker"
fi

# Sign nested code first, the app last, each once and never with --deep. Hardened
# runtime everywhere, no entitlements. check-bundle.sh fails on any code not listed here.
sign() { codesign --force --options runtime "$timestamp" --sign "$identity" "$@"; }
sign "$framework/Versions/B/Autoupdate"
sign "$framework/Versions/B/Updater.app"
sign "$framework"
sign --identifier com.zenalabs.SkydiveVoice.Worker "$contents/Helpers/SkydiveVoiceWorker"
sign "$bundle"
codesign --verify --deep --strict "$bundle"
if [[ $release == 1 && ${REHEARSAL:-0} == 1 ]]; then scripts/check-bundle.sh "$bundle" --rehearsal
elif [[ $release == 1 ]]; then scripts/check-bundle.sh "$bundle" --release
else scripts/check-bundle.sh "$bundle"; fi

# Never replace a copy that is running.
if pgrep -f "^$app/Contents/MacOS/SkydiveVoice" >/dev/null; then
  echo "$app is running. Quit it first, or set APP_OUTPUT to stage the build elsewhere." >&2
  exit 1
fi
rm -rf "$app"
mkdir -p "$(dirname "$app")"
mv "$bundle" "$app"
echo "Built $app" >&2

case $mode in
  build) ;;
  *)
    sources=()
    for f in Sources/*.swift; do [[ "$f" == Sources/main.swift ]] || sources+=("$f"); done
    swiftc -DTESTING -swift-version 5 -O -whole-module-optimization -target arm64-apple-macosx26.0 \
      -F "$sparkle" -framework Sparkle -Xlinker -rpath -Xlinker "$sparkle" \
      "${sources[@]}" Worker/Sources/VoiceProtocol/*.swift Worker/Sources/SkydiveVoiceWorker/Inflections.swift \
      Tests/*.swift -o .build/check
    SKYDIVE_VOICE_APP="$app" .build/check "$@"
    # The publish script, against stand-ins for GitHub (no network).
    if [[ $mode == test ]]; then scripts/test-publish.sh; fi ;;
esac
