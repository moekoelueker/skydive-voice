#!/bin/bash
# scripts/backup-sparkle-key.sh <age recipients file> <output.age>
# Exports the Sparkle EdDSA private key (login keychain, account skydive-voice) and writes it
# only as an age-encrypted file. The plaintext exists for a moment in a private temporary
# folder and is erased. Keep the .age file and the matching age identity in separate safe
# places: without this key no update can ever be signed for existing installs.
#
# Restore on a new Mac:
#   age -d -i <identity> <file.age> > key && generate_keys --account skydive-voice -f key; rm -P key
set -euo pipefail
cd "$(dirname "$0")/.."
[[ $# -eq 2 ]] || { echo 'Usage: scripts/backup-sparkle-key.sh <age recipients file> <output.age>' >&2; exit 2; }
recipients=$1; output=$2
command -v age >/dev/null || { echo 'age is required (brew install age).' >&2; exit 1; }
[[ -f "$recipients" ]] || { echo "No recipients file at $recipients" >&2; exit 1; }
[[ ! -e "$output" ]] || { echo "Refusing to replace $output" >&2; exit 1; }
sparkle=$(scripts/fetch-sparkle.sh)
dir=$(mktemp -d "${TMPDIR:-/tmp}/skydive-voice-key.XXXXXX")
chmod 700 "$dir"
trap 'rm -P "$dir/key" 2>/dev/null || true; rm -rf "$dir"' EXIT
(umask 077; "$sparkle/bin/generate_keys" --account skydive-voice -x "$dir/key" >/dev/null)
mkdir -p "$(dirname "$output")"
(umask 077; age -R "$recipients" -o "$output" "$dir/key")
if ! head -c 30 "$output" | grep -q 'age-encryption.org'; then rm -f "$output"; echo 'Encryption failed' >&2; exit 1; fi
echo "Encrypted Sparkle key written to $output"
echo "Public key: $("$sparkle/bin/generate_keys" --account skydive-voice -p)"
