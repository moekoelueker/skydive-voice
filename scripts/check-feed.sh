#!/bin/bash
# scripts/check-feed.sh <downloaded appcast.xml> <release.json>
# The published feed must be byte for byte the signed appcast release.sh produced:
# same size and SHA-256 (release.json feedLength and feedSha256). Checked before the
# feed is parsed, so extra or changed bytes anywhere, signed or not, fail.
set -euo pipefail
[[ $# -eq 2 ]] || { echo 'Usage: scripts/check-feed.sh <appcast.xml> <release.json>' >&2; exit 2; }
feed=$1; manifest=$2
field() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get(sys.argv[2],""))' "$manifest" "$1"; }
want_length=$(field feedLength); want_sha=$(field feedSha256)
[[ -n "$want_length" && -n "$want_sha" ]] || { echo "release.json has no feedLength/feedSha256 (made by an older release.sh)" >&2; exit 1; }
length=$(stat -f%z "$feed"); sha=$(shasum -a 256 "$feed" | cut -d' ' -f1)
[[ "$length" == "$want_length" ]] || { echo "the feed is $length bytes, the signed appcast was $want_length" >&2; exit 1; }
[[ "$sha" == "$want_sha" ]] || { echo "the feed's SHA-256 differs from the signed appcast" >&2; exit 1; }
echo "ok feed: $length bytes, SHA-256 $sha"
