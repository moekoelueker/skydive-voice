#!/bin/bash
# Fails when Skydive Voice.app is missing a required part or holds something it must
# never ship.   scripts/check-bundle.sh <Skydive Voice.app> [--release | --rehearsal]
#   --release    also rejects builder home paths in binaries, the update-rehearsal
#                marker and any App Transport Security exception
#   --rehearsal  for scripts/rehearse-update.sh copies only (other id, localhost feed)
set -euo pipefail
app="${1%/}"
mode=${2:-dev}
fail() { echo "Bundle check failed: $*" >&2; exit 1; }
[[ -d "$app/Contents" ]] || fail "not an app bundle: $app"

# No espeak-ng in any form, and no espeak-derived data. FluidAudio 0.15.6 carries a
# LuxTTS lexicon "probed from espeak" in its resource bundle; the worker never uses
# LuxTTS and build.sh never copies that bundle. This keeps it that way.
found=$(find "$app" \( -iname '*espeak*' -o -iname '*luxtts*' -o -iname '*.tsv.zz' \
  -o -name 'FluidAudio_FluidAudio.bundle' \) -print)
[[ -z "$found" ]] || fail "espeak-derived or unused vendor files are inside the app: $found"

# Exactly the nested code build.sh signs, nothing else.
expected="Contents/Frameworks/Sparkle.framework/Versions/B/Autoupdate
Contents/Frameworks/Sparkle.framework/Versions/B/Sparkle
Contents/Frameworks/Sparkle.framework/Versions/B/Updater.app/Contents/MacOS/Updater
Contents/Helpers/SkydiveVoiceWorker
Contents/MacOS/SkydiveVoice"
actual=""
while IFS= read -r -d '' file; do
  if file -b "$file" | grep -q 'Mach-O'; then actual+="${file#"$app"/}"$'\n'; fi
done < <(find "$app" -type f -print0)
actual=$(printf '%s' "$actual" | sort)
[[ "$actual" == "$expected" ]] || fail "unexpected nested code:
$actual"

while IFS= read -r relative; do
  file="$app/$relative"
  # Libraries only from the system or inside the bundle; run paths only relative.
  while IFS= read -r lib; do
    case "$lib" in /System/*|/usr/lib/*|@rpath/*|@executable_path/*|@loader_path/*) ;;
      *) fail "$relative links $lib" ;; esac
  done < <(otool -L "$file" | awk '/^\t/ {print $1}')
  while IFS= read -r rpath; do
    case "$rpath" in @executable_path|@executable_path/*|@loader_path|@loader_path/*) ;; *) fail "$relative has run path $rpath" ;; esac
  done < <(otool -l "$file" | awk '/LC_RPATH/ {getline; getline; print $2}')
  if otool -L "$file" | awk '/^\t/' | grep -qi 'espeak'; then fail "$relative links espeak"; fi
  [[ "$(lipo -archs "$file")" == arm64 ]] || fail "$relative is not arm64 only"
  if [[ $mode == --release && -n "${HOME:-}" ]] && grep -qaF "$HOME/" "$file"; then
    fail "$relative contains a path inside $HOME"
  fi
done <<< "$actual"

for part in Contents/Info.plist Contents/Resources/AppIcon.icns Contents/Resources/LICENSE \
  Contents/Resources/THIRD_PARTY_LICENSES.md; do
  [[ -e "$app/$part" ]] || fail "missing $part"
done
plist() { /usr/libexec/PlistBuddy -c "Print :$1" "$app/Contents/Info.plist" 2>/dev/null || true; }
key=$(plist SUPublicEDKey)
[[ ${#key} -eq 44 ]] || fail "SUPublicEDKey is missing or malformed"
if [[ $mode == --rehearsal ]]; then
  [[ "$(plist SVUpdateRehearsal)" == true ]] || fail "a rehearsal copy must carry SVUpdateRehearsal"
else
  [[ "$(plist CFBundleIdentifier)" == com.zenalabs.SkydiveVoice ]] || fail "unexpected bundle identifier"
  [[ "$(plist SUFeedURL)" == https://github.com/moekoelueker/skydive-voice/releases/latest/download/appcast.xml ]] \
    || fail "unexpected update feed"
  [[ -z "$(plist SVUpdateRehearsal)" ]] || fail "the update-rehearsal marker must never ship"
  [[ -z "$(plist NSAppTransportSecurity)" ]] || fail "no App Transport Security exception may ship"
fi
[[ "$(codesign -d --verbose=1 "$app/Contents/Helpers/SkydiveVoiceWorker" 2>&1 | sed -n 's/^Identifier=//p')" \
  == com.zenalabs.SkydiveVoice.Worker ]] || fail "the voice worker has the wrong signing identifier"
echo "Bundle check passed ($mode): 5 code objects as expected, no espeak data, run paths relative, required parts present."
