#!/bin/bash
# scripts/sparkle-sign.sh [sign_update arguments] <file> [signature]
# Runs Sparkle's sign_update with the EdDSA key from the login keychain (account
# skydive-voice, or SPARKLE_ACCOUNT). The keychain item trusts generate_keys only, so the
# key is exported into a private temporary folder for this one call and erased right after.
# It never enters argv, the repository or a log.
set -euo pipefail
cd "$(dirname "$0")/.."
sparkle=$(scripts/fetch-sparkle.sh)
dir=$(mktemp -d "${TMPDIR:-/tmp}/skydive-voice-key.XXXXXX")
chmod 700 "$dir"
trap 'rm -P "$dir/key" 2>/dev/null || true; rm -rf "$dir"' EXIT
(umask 077; "$sparkle/bin/generate_keys" --account "${SPARKLE_ACCOUNT:-skydive-voice}" -x "$dir/key" >/dev/null)
"$sparkle/bin/sign_update" --ed-key-file "$dir/key" "$@"
