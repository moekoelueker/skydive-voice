#!/bin/bash
# scripts/check-release-plist.sh <Skydive Voice.app> <version> <build> <SUPublicEDKey> <feed URL>
#
# Fails unless the packaged app's Info.plist says exactly what this release announces:
# version, build, bundle identifier, update feed, the Sparkle public key the keychain signs
# with, both Sparkle verification switches on (SUVerifyUpdateBeforeExtraction and
# SURequireSignedFeed), daily checks and automatic install on by default (SUEnableAutomaticChecks,
# SUAutomaticallyUpdate, SUScheduledCheckInterval 86400), and no update-rehearsal marker or App
# Transport Security exception.
# scripts/release.sh runs it before anything is notarized (INS-13), so a build from another
# Info.plist can never ship under this release's appcast.
set -euo pipefail
[[ $# -eq 5 ]] || { echo "Usage: scripts/check-release-plist.sh <app> <version> <build> <public key> <feed>" >&2; exit 2; }
app="${1%/}"; version=$2; build=$3; key=$4; feed=$5
info="$app/Contents/Info.plist"
[[ -f "$info" ]] || { echo "Release plist check failed: no $info" >&2; exit 1; }
value() { /usr/libexec/PlistBuddy -c "Print :$1" "$info" 2>/dev/null || true; }
problems=()
expect() { [[ "$(value "$1")" == "$2" ]] || problems+=("$1 is \"$(value "$1")\", expected \"$2\""); }
expect CFBundleShortVersionString "$version"
expect CFBundleVersion "$build"
expect CFBundleIdentifier com.zenalabs.SkydiveVoice
expect CFBundleExecutable SkydiveVoice
expect SUFeedURL "$feed"
expect SUPublicEDKey "$key"
expect SUVerifyUpdateBeforeExtraction true
expect SURequireSignedFeed true
# 1.0.1: daily checks and automatic install on by default, so Sparkle never asks (U2, U20).
expect SUEnableAutomaticChecks true
expect SUAutomaticallyUpdate true
expect SUScheduledCheckInterval 86400
for forbidden in SVUpdateRehearsal NSAppTransportSecurity; do
  [[ -z "$(value "$forbidden")" ]] || problems+=("$forbidden must not ship")
done
if (( ${#problems[@]} )); then
  echo "Release plist check failed for $app:" >&2
  printf '  %s\n' "${problems[@]}" >&2
  exit 1
fi
echo "Release plist check passed: $version ($build), com.zenalabs.SkydiveVoice, signed feed and update checks required."
