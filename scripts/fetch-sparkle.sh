#!/bin/bash
# Downloads the official Sparkle release once, checks its SHA-256 and prints the
# folder that holds Sparkle.framework and Sparkle's bin/ tools (sign_update,
# generate_keys, generate_appcast).
set -euo pipefail
cd "$(dirname "$0")/.."
version=2.9.6
sha256=52bf9e88cdd972fc0c81501377a880e90d47031bd8ca5462488f843e2609e192
dir="$PWD/.build/sparkle-$version"
if [[ ! -f "$dir/.verified" ]]; then
  mkdir -p .build/downloads
  archive=".build/downloads/Sparkle-$version.tar.xz"
  if [[ ! -f "$archive" ]]; then
    curl -fsSL --retry 3 -o "$archive.part" \
      "https://github.com/sparkle-project/Sparkle/releases/download/$version/Sparkle-$version.tar.xz" >&2
    mv "$archive.part" "$archive"
  fi
  if ! echo "$sha256  $archive" | shasum -a 256 -c - >/dev/null 2>&1; then
    rm -f "$archive"
    echo "The Sparkle $version download did not match its checksum." >&2
    exit 1
  fi
  rm -rf "$dir"
  mkdir -p "$dir"
  tar -xJf "$archive" -C "$dir" Sparkle.framework bin LICENSE
  touch "$dir/.verified"
fi
echo "$dir"
