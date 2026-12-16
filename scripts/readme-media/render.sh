#!/bin/bash
# Rebuilds the README's pictures in docs/images from the app's own views:
#   scripts/readme-media/render.sh
# Run ./build.sh snapshots first; the framed screenshots come from .build/snapshots.
# Needs ffmpeg for the playback GIFs. Nothing is played or uploaded.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
cd "$root"
[[ -f .build/snapshots/light-history.png ]] || { echo "Run ./build.sh snapshots first." >&2; exit 1; }
command -v ffmpeg >/dev/null || { echo "ffmpeg is required." >&2; exit 1; }
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
sparkle=$(scripts/fetch-sparkle.sh)
swift scripts/dmg-background.swift "$work" >/dev/null
sources=()
for f in Sources/*.swift; do [[ "$f" == Sources/main.swift ]] || sources+=("$f"); done
swiftc -DTESTING -swift-version 5 -O -target arm64-apple-macosx26.0 \
  -F "$sparkle" -framework Sparkle -Xlinker -rpath -Xlinker "$sparkle" \
  "${sources[@]}" Worker/Sources/VoiceProtocol/*.swift Worker/Sources/SkydiveVoiceWorker/Inflections.swift \
  scripts/readme-media/ReadmeMedia.swift -o "$work/readme-media"
rm -f docs/images/*.png docs/images/*.gif
"$work/readme-media" docs/images "$work/frames" "$work/dmg-background@2x.png"
for tag in light dark; do
  ffmpeg -loglevel error -y -framerate 20 -i "$work/frames/$tag/%04d.png" \
    -vf "palettegen=max_colors=256:stats_mode=full" "$work/palette-$tag.png"
  ffmpeg -loglevel error -y -framerate 20 -i "$work/frames/$tag/%04d.png" -i "$work/palette-$tag.png" \
    -lavfi "paletteuse=dither=bayer:bayer_scale=4:diff_mode=rectangle" -loop 0 "docs/images/playback-$tag.gif"
done
ls -l docs/images
