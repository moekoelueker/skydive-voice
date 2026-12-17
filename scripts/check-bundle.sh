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

# Resources holds exactly the icon, the licenses and the release notes of versions up to this
# one (Settings > About > What's new); a release carries its own version's notes.
version_le() { # version_le A B: A <= B, compared number by number
  local IFS=. i
  local -a a=($1) b=($2)
  for ((i = 0; i < ${#a[@]} || i < ${#b[@]}; i++)); do
    (( 10#${a[i]:-0} < 10#${b[i]:-0} )) && return 0
    (( 10#${a[i]:-0} > 10#${b[i]:-0} )) && return 1
  done
  return 0
}
version=$(plist CFBundleShortVersionString)
[[ $version =~ ^[0-9]+(\.[0-9]+)*$ ]] || fail "unexpected version: $version"
while IFS= read -r -d '' entry; do
  relative=${entry#"$app/Contents/Resources/"}
  case $relative in
    AppIcon.icns|LICENSE|THIRD_PARTY_LICENSES.md) [[ -f "$entry" && ! -L "$entry" ]] || fail "Resources/$relative is not a plain file" ;;
    ReleaseNotes) [[ -d "$entry" && ! -L "$entry" ]] || fail "Resources/ReleaseNotes is not a folder" ;;
    ReleaseNotes/*.txt)
      notes_version=${relative#ReleaseNotes/}; notes_version=${notes_version%.txt}
      [[ -f "$entry" && ! -L "$entry" && $notes_version =~ ^[0-9]+(\.[0-9]+)*$ ]] || fail "unexpected release notes: $relative"
      version_le "$notes_version" "$version" || fail "release notes for $notes_version in a $version bundle" ;;
    *) fail "unexpected resource: Resources/$relative" ;;
  esac
done < <(find "$app/Contents/Resources" -mindepth 1 -print0)
if [[ $mode == --release ]]; then
  [[ -s "$app/Contents/Resources/ReleaseNotes/$version.txt" ]] || fail "no release notes for $version (docs/release-notes/$version.txt)"
fi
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
  # The rehearsal's microphone and Skydive switches are compiled into rehearsal copies only
  # (build.sh REHEARSAL).
  for switch in rehearsal.ignoreMicrophone rehearsal.ignoreSkydive; do
    ! grep -qaF "$switch" "$app/Contents/MacOS/SkydiveVoice" || fail "the update rehearsal's switch $switch is compiled in"
  done
fi
[[ "$(codesign -d --verbose=1 "$app/Contents/Helpers/SkydiveVoiceWorker" 2>&1 | sed -n 's/^Identifier=//p')" \
  == com.zenalabs.SkydiveVoice.Worker ]] || fail "the voice worker has the wrong signing identifier"
echo "Bundle check passed ($mode): 5 code objects as expected, no espeak data, run paths relative, required parts and only allowed resources present."
