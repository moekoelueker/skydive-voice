#!/bin/bash
# scripts/verify-release.sh VERSION
# Run after the GitHub release vVERSION is published. Downloads what users and Sparkle get and
# checks it against dist/VERSION/release.json and SUPublicEDKey:
#   - appcast.xml via releases/latest (the feed URL in the app): HTTP 200, exactly the signed
#     appcast release.sh made (size and SHA-256 from release.json), signed feed valid, version,
#     build, minimum system, enclosure URL, length and EdDSA signature as released
#   - the versioned DMG and the stable Skydive-Voice.dmg: HTTP 200, expected size and SHA-256,
#     the enclosure signature verifies, the DMG is stapled and Gatekeeper accepts it
set -euo pipefail
cd "$(dirname "$0")/.."
[[ $# -eq 1 ]] || { echo 'Usage: scripts/verify-release.sh VERSION' >&2; exit 2; }
version=$1
manifest="dist/$version/release.json"
[[ -f "$manifest" ]] || { echo "Missing $manifest (made by scripts/release.sh)" >&2; exit 1; }
repo=moekoelueker/skydive-voice
key=$(/usr/libexec/PlistBuddy -c 'Print :SUPublicEDKey' Info.plist)
field() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$manifest" "$1"; }
sha=$(field sha256); length=$(field length); signature=$(field edSignature); build=$(field build)
url=$(field downloadURL)
work=$(mktemp -d "${TMPDIR:-/tmp}/skydive-voice-verify.XXXXXX")
trap 'rm -rf "$work"' EXIT
fail() { echo "VERIFY FAILED: $*" >&2; exit 1; }

get() { # get <url> <file>: follows redirects, requires HTTP 200
  local code
  code=$(curl -sSL --retry 3 -o "$2" -w '%{http_code}' "$1")
  [[ "$code" == 200 ]] || fail "$1 answered HTTP $code"
}

get "https://github.com/$repo/releases/latest/download/appcast.xml" "$work/appcast.xml"
scripts/check-feed.sh "$work/appcast.xml" "$manifest" || fail "the published feed is not the signed appcast from dist/$version"
feed_length=$(sed -n 's/^length: \([0-9]*\)$/\1/p' "$work/appcast.xml")
feed_signature=$(sed -n 's/^edSignature: \(.*\)$/\1/p' "$work/appcast.xml")
[[ -n "$feed_length" && -n "$feed_signature" ]] || fail "the feed is not signed"
head -c "$feed_length" "$work/appcast.xml" > "$work/feed-signed.xml"
xcrun swift scripts/edsig.swift "$work/feed-signed.xml" "$feed_signature" "$key" >/dev/null || fail "the feed signature is wrong"
python3 - "$work/feed-signed.xml" "$version" "$build" "$url" "$length" "$signature" <<'EOF' || fail "the feed does not describe this release"
import sys, xml.etree.ElementTree as ET
path, version, build, url, length, signature = sys.argv[1:]
S = '{http://www.andymatuschak.org/xml-namespaces/sparkle}'
item = ET.parse(path).getroot().find('channel/item')
enclosure = item.find('enclosure')
checks = {
    'version': (item.findtext(S + 'version'), build),
    'shortVersionString': (item.findtext(S + 'shortVersionString'), version),
    'minimumSystemVersion': (item.findtext(S + 'minimumSystemVersion'), '26.0'),
    'enclosure url': (enclosure.get('url'), url),
    'enclosure length': (enclosure.get('length'), length),
    'edSignature': (enclosure.get(S + 'edSignature'), signature),
}
bad = {k: v for k, v in checks.items() if v[0] != v[1]}
for k, (got, want) in bad.items(): print(f'{k}: {got!r} != {want!r}', file=sys.stderr)
sys.exit(1 if bad else 0)
EOF
echo "ok appcast.xml (latest): signed, version $version ($build), enclosure $url"

for asset in "$url" "https://github.com/$repo/releases/latest/download/Skydive-Voice.dmg"; do
  get "$asset" "$work/asset.dmg"
  [[ "$(stat -f%z "$work/asset.dmg")" == "$length" ]] || fail "$asset has the wrong size"
  [[ "$(shasum -a 256 "$work/asset.dmg" | cut -d' ' -f1)" == "$sha" ]] || fail "$asset has the wrong SHA-256"
  xcrun swift scripts/edsig.swift "$work/asset.dmg" "$signature" "$key" >/dev/null || fail "$asset fails its EdDSA signature"
  xcrun stapler validate "$work/asset.dmg" >/dev/null || fail "$asset is not stapled"
  spctl -a -t open --context context:primary-signature "$work/asset.dmg" || fail "Gatekeeper rejects $asset"
  echo "ok $asset: $length bytes, SHA-256 $sha, EdDSA valid, stapled, accepted"
done
echo "PASS release $version is live and consistent"
