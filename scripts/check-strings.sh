#!/bin/bash
# scripts/check-strings.sh <binary> <needle>...
# Fails if any needle (a builder path, the user name) appears among the binary's strings.
# The strings are written to a file once and searched there, so a match found early can
# never be lost to a pipe closing under pipefail (REV-17). Empty needles are skipped.
#   exit 0  none found      exit 1  a needle found (named on stderr)      exit 2  unreadable
set -euo pipefail
[[ $# -ge 1 ]] || { echo 'Usage: scripts/check-strings.sh <binary> <needle>...' >&2; exit 2; }
binary=$1; shift
[[ -f "$binary" ]] || { echo "not a file: $binary" >&2; exit 2; }
list=$(mktemp "${TMPDIR:-/tmp}/skydive-voice-strings.XXXXXX")
trap 'rm -f "$list"' EXIT
strings -a "$binary" > "$list" || { echo "could not read the strings of $binary" >&2; exit 2; }
for needle in "$@"; do
  [[ -n "$needle" ]] || continue
  if grep -qF -- "$needle" "$list"; then
    echo "$binary mentions $needle" >&2
    exit 1
  fi
done
exit 0
