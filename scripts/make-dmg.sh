#!/bin/bash
# Builds the Skydive Voice disk image: a fixed icon-view window with a background that shows
# an arrow from the app to the Applications folder.
#   scripts/make-dmg.sh <path to Skydive Voice.app> <output.dmg>
# dmgbuild (pinned, hash-checked, in .build/dmg-venv) writes the .DS_Store and the background
# straight into the image, so no Finder window opens. Signing and notarization stay in release.sh.
set -euo pipefail
cd "$(dirname "$0")/.."

[[ $# -eq 2 ]] || { echo 'Usage: scripts/make-dmg.sh <Skydive Voice.app> <output.dmg>' >&2; exit 2; }
app="${1%/}"; dmg="$2"
[[ -d "$app/Contents" ]] || { echo "Not an app bundle: $app" >&2; exit 1; }
[[ ! -e "$dmg" ]] || { echo "Refusing to replace the existing $dmg" >&2; exit 1; }
mkdir -p "$(dirname "$dmg")"
app=$(cd "$app" && pwd -P); dmg="$(cd "$(dirname "$dmg")" && pwd -P)/$(basename "$dmg")"

venv="${DMG_VENV:-$PWD/.build/dmg-venv}"
requirements="$PWD/scripts/dmg-requirements.txt"
wanted=$(shasum -a 256 "$requirements" | cut -d' ' -f1)
if [[ ! -x "$venv/bin/dmgbuild" || "$(cat "$venv/.requirements-sha256" 2>/dev/null)" != "$wanted" ]]; then
  rm -rf "$venv"
  python3 -m venv "$venv"
  "$venv/bin/python" -m pip install --quiet --disable-pip-version-check --require-hashes -r "$requirements"
  echo "$wanted" > "$venv/.requirements-sha256"
fi

work=$(mktemp -d "${TMPDIR:-/tmp}/skydive-voice-dmg.XXXXXX")
trap 'rm -rf "$work"' EXIT
xcrun swift scripts/dmg-background.swift "$work/art"
"$venv/bin/dmgbuild" -s scripts/dmg-settings.py \
  -D "app=$app" -D "app_name=$(basename "$app")" -D "background=$work/art/dmg-background.png" \
  -D "layout=$PWD/scripts/dmg-layout.json" "${DMG_VOLUME:-Skydive Voice}" "$dmg" > "$work/dmgbuild.log" 2>&1 || { cat "$work/dmgbuild.log" >&2; exit 1; }
[[ -f "$dmg" ]] || { echo "dmgbuild did not produce $dmg" >&2; exit 1; }
