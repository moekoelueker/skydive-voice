#!/bin/bash
# scripts/release-output.sh <dist/VERSION folder>
# Says what scripts/release.sh may do with an existing output folder:
#   new       nothing there yet
#   replace   a prepare-only run or an unfinished run: safe to rebuild (prepare -> full works)
#   finished  a notarized release (release.json "notarized": true): never deleted automatically
# Exits 0 and prints one word. Anything it cannot read counts as finished.
set -euo pipefail
[[ $# -eq 1 ]] || { echo 'Usage: scripts/release-output.sh <folder>' >&2; exit 2; }
out=$1
if [[ ! -e "$out" ]]; then echo new; exit 0; fi
manifest="$out/release.json"
if [[ ! -e "$manifest" ]]; then
  # Stapled artifacts without a manifest still mean a notarization happened: keep them.
  if compgen -G "$out/notary-*.json" >/dev/null && grep -qs '"status" *: *"Accepted"' "$out"/notary-*.json; then echo finished; else echo replace; fi
  exit 0
fi
state=$(python3 -c 'import json,sys
try: print("finished" if json.load(open(sys.argv[1])).get("notarized") is not False else "replace")
except Exception: print("finished")' "$manifest")
echo "$state"
