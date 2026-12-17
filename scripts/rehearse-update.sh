#!/bin/bash
# scripts/rehearse-update.sh [--keep] [--from-ref <commit>] [--pause-at-ready] [--interactive] [--legs <list>]
#
# Proves the update path end to end on this Mac without touching an installed Skydive Voice.
# Every copy is Developer ID signed, has its own bundle identifier
# (com.zenalabs.SkydiveVoice.UpdateRehearsal), its own preferences and Application Support folder
# ("Skydive Voice Rehearsal"), a feed at http://127.0.0.1:<port>/appcast.xml and the public half of a
# throwaway EdDSA key made for this run (scripts/rehearsal-key.swift): the release key is never
# used. Only these copies carry that feed, the local-network ATS exception and the
# SVUpdateRehearsal marker; the release bundle check rejects all three. Nothing plays audio.
#
# Builds: 1.0.0 (5) from the live release's source, this source as 1.0.1 (6), and this source again
# as fixtures 1.0.2 (7) and 1.0.3 (8), which get rehearsal-only release notes so What's new is
# exercised (build.sh bundles docs/release-notes/VERSION.txt up to the version it builds). The live
# release's source is --from-ref (scripts/publish-update.sh passes the sourceCommit of the live
# feed's own dist/<version>/release.json), or else the highest notarized
# dist/<version>/release.json below Info.plist's version (scripts/rehearsal-baseline.py): a dry
# run's prepare-only output and the release being published never count.
# Legs (--legs picks some, comma separated):
#   from100     1.0.0 seeded with each permission-prompt outcome Sparkle 2.9.6 writes (Tests/
#               Fixtures): with the box ticked it downloads 1.0.1 by itself and installs it on quit
#               (Sparkle's stock path, with an enabled login item that must survive); the other
#               outcomes never update by themselves in 1.0.0, so the bundle is replaced the way
#               Sparkle replaces it. Then 1.0.1's one-time migration (U21, U22) and everything kept.
#   skip        catch-up: the feed holds only its newest item, so 1.0.0 (box ticked) is offered 1.0.3
#               (8), never 1.0.1 or 1.0.2, installs it on quit and lands on 8 with everything kept.
#   badsig      a correctly signed feed whose update has the wrong EdDSA signature: rejected,
#               remembered (updates.rejectedBuild) and not downloaded again by the next check.
#   badfeed     a feed whose own signature is wrong: nothing found, nothing shown.
#   automatic   1.0.1 to 1.0.2 with Settings open: staged, held at least 20 s because of the
#               window, then installed and relaunched by Sparkle within 30 s of the window
#               closing; the indicator is gone, the menu has its What's new in 1.0.2 row, no
#               Sparkle window was shown and Update complete is in front without focus.
#   remembered  automatic install off, a critical update: shown, no window, not installed on
#               quit, still shown with the server down, superseded by 1.0.3, cleared when the
#               feed has nothing newer.
#   clicked     staged with Settings open: the update button's own action installs at once, and
#               the relaunched copy has its What's new row.
#   unwritable  a read-only Applications folder: nothing staged or installed, no password prompt.
#   unwritableclick  staged with Settings open, then the folder made read-only: a click waits with
#               its own reason (the staged block would quit without installing, M0 item 6b), the
#               app keeps running on 6, and once the folder is writable again a click installs.
#   quit        staged, then quit: installed on quit, not relaunched; the next launch shows Update
#               complete quietly and the What's new row.
# After every update the first launch on the new version shows Update complete: quietly (in front,
# app not activated, window not key) after an automatic install, an install on quit or 1.0.0's
# update, activated after a click; the skip leg turns "Show this after updates" off and gets only
# the What's new row. A Skydive running on this Mac holds automatic installs for 30 quiet minutes,
# as designed: a leg held by it says so and switches the Skydive check off for the rest of the leg
# (rehearsal.ignoreSkydive, compiled into rehearsal copies only), as it does for the microphone.
# Every leg seeds preferences, three History rows and voice-file stand-ins, then requires them
# unchanged except for the keys it names (scripts/rehearsal-state.py). Every server this run
# starts is stopped by its own pid and the run fails if one is left (U39).
#
# scripts/rehearse-update.sh --notarized <1.0.0 app> <1.0.1 dmg> --feed-url <https URL> [--wait <seconds>]
#   repeats the signature and genuine phases with notarized artifacts (real bundle identifier,
#   so the real folder: the seeded preferences keep history and monitoring off). Those copies
#   trust the release key, so this mode signs with scripts/sparkle-sign.sh. Upload the DMG and the
#   appcast this prints to the HTTPS location first. Refuses to run while any Skydive Voice with
#   the real identifier is open, and touches the real preferences domain only when it does not
#   exist or its backup verifies; cleanup restores it. Notarized builds keep no event log, so the
#   rejection must show in Sparkle's unified log, and the genuine phase quits after --wait
#   seconds (default 120).
# Decisions that can be tested without a rehearsal live in scripts/rehearsal-lib.sh.
set -euo pipefail
cd "$(dirname "$0")/.."
root=$PWD
identity='Developer ID Application: Zena Labs LLC (9RM56HB5B4)'
keep=0; notarized=0; from=""; to=""; feed_url=""; genuine_wait=120; from_ref=""; pause=0; interactive=0
legs="from100,skip,badsig,badfeed,automatic,remembered,clicked,unwritable,unwritableclick,quit"
while [[ $# -gt 0 ]]; do
  case $1 in
    --keep) keep=1; shift ;;
    --notarized) notarized=1; from=$2; to=$3; shift 3 ;;
    --feed-url) feed_url=$2; shift 2 ;;
    --wait) genuine_wait=$2; shift 2 ;;
    --from-ref) from_ref=$2; shift 2 ;;
    --pause-at-ready) pause=1; shift ;;
    --interactive) interactive=1; shift ;;
    --legs) legs=$2; shift 2 ;;
    *) echo 'Usage: scripts/rehearse-update.sh [--keep] [--from-ref <commit>] [--pause-at-ready] [--interactive] [--legs <list>] | --notarized <app> <dmg> --feed-url <url> [--wait <seconds>]' >&2; exit 2 ;;
  esac
done
[[ $genuine_wait =~ ^[0-9]+$ ]] || { echo "--wait needs a number of seconds" >&2; exit 2; }
source scripts/rehearsal-lib.sh
say() { echo "== $*"; }
fail() {
  echo "REHEARSAL FAILED: $*" >&2
  if [[ -n "${events:-}" && -f "$events" ]]; then tail -40 "$events" | sed 's/^/  event: /' >&2; fi
  if [[ -n "${started:-}" ]]; then
    log show --start "$started" --style compact --predicate 'subsystem == "org.sparkle-project.Sparkle"' 2>/dev/null \
      | tail -15 | sed 's/^/  sparkle: /' >&2 || true
  fi
  exit 1
}
plist() { /usr/libexec/PlistBuddy -c "Print :$1" "$2" 2>/dev/null || true; }
wants() { [[ ",$legs," == *",$1,"* ]]; }

work=$(cd "$(mktemp -d "${TMPDIR:-/tmp}/skydive-voice-rehearsal.XXXXXX")" && pwd -P)
server_pid=""; server_port=""; app_pid=""; real_domain=""   # real_domain: backup | absent (only in --notarized)
restore_failed=0; login_registered=0; servers_left=0
rehearsal_support="$HOME/Library/Application Support/Skydive Voice Rehearsal"
events="$rehearsal_support/rehearsal-events.log"
state_file="$rehearsal_support/rehearsal-state.json"
apps="$work/Applications"
cleanup() {
  # Local: finish() keeps its own exit status in a variable named status.
  local status pid
  if [[ $login_registered == 1 ]]; then
    "$apps/$name.app/Contents/MacOS/SkydiveVoice" --login-unregister >/dev/null 2>&1 || true
    status=$("$apps/$name.app/Contents/MacOS/SkydiveVoice" --login-status 2>/dev/null || echo error)
    [[ $status == notRegistered || $status == notFound ]] \
      || echo "LOGIN ITEM LEFT ($status): remove Skydive Voice Rehearsal in System Settings > General > Login Items" >&2
  fi
  chmod u+w "$apps" 2>/dev/null || true
  for pid in $app_pid $(pgrep -f "^$apps/" 2>/dev/null || true); do
    kill -TERM "$pid" 2>/dev/null || true
    for _ in $(seq 1 25); do kill -0 "$pid" 2>/dev/null || break; sleep 0.2; done
    kill -KILL "$pid" 2>/dev/null || true
  done
  if [[ -n "$server_port" ]]; then
    stop_server "$server_pid" "$server_port" || { servers_left=1; echo "SERVER LEFT on port $server_port" >&2; }
  fi
  if [[ $notarized == 0 ]]; then
    defaults delete com.zenalabs.SkydiveVoice.UpdateRehearsal >/dev/null 2>&1 || true
    # An emptied domain can leave its file behind; it belongs to the rehearsal identifier only.
    rm -f "$HOME/Library/Preferences/com.zenalabs.SkydiveVoice.UpdateRehearsal.plist"
    rm -rf "$rehearsal_support" "$HOME/Library/Caches/com.zenalabs.SkydiveVoice.UpdateRehearsal" \
      "$HOME/Library/HTTPStorages/com.zenalabs.SkydiveVoice.UpdateRehearsal"
  elif [[ -n $real_domain ]]; then
    if ! restore_domain com.zenalabs.SkydiveVoice "$work" "$real_domain"; then
      restore_failed=1
      if [[ $real_domain == backup ]]; then
        echo "RESTORE FAILED: the real preferences were not put back; import $work/real-domain.plist by hand (defaults import com.zenalabs.SkydiveVoice <file>)" >&2
      else
        echo "RESTORE FAILED: the rehearsal's preferences were left behind; run 'defaults delete com.zenalabs.SkydiveVoice' by hand" >&2
      fi
    fi
  fi
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister \
    -u "$apps/"*.app "$work"/build-*/*.app >/dev/null 2>&1 || true
  # The backup of real preferences stays only when restoring it failed.
  if [[ $keep == 1 || $restore_failed == 1 ]]; then echo "Kept $work"; else rm -rf "$work"; fi
}
# Cleanup decides the result too: a restore of the real preferences that failed, or a server
# left running, fails the run, whatever happened before (INS-12, U39). PASS is printed only after.
finish() {
  local status=$?
  trap - EXIT INT TERM
  cleanup
  [[ $restore_failed == 0 && $servers_left == 0 ]] || status=1
  exit $status
}
trap finish EXIT
trap 'exit 130' INT TERM

port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
site="$work/site"; mkdir -p "$site" "$apps"
sparkle=$(scripts/fetch-sparkle.sh)

launch() {
  open -g "$apps/$name.app"
  for _ in $(seq 1 50); do
    app_pid=$(pgrep -f "^$apps/$name.app/Contents/MacOS/SkydiveVoice" | head -1 || true)
    [[ -n "$app_pid" ]] && return 0
    sleep 0.2
  done
  fail "the app did not start"
}
quit() {
  [[ -n "$app_pid" ]] || return 0
  kill -TERM "$app_pid" 2>/dev/null || true
  for _ in $(seq 1 50); do kill -0 "$app_pid" 2>/dev/null || break; sleep 0.2; done
  kill -0 "$app_pid" 2>/dev/null && fail "the app did not quit on SIGTERM"
  app_pid=""
}
fetched() { grep -c "GET /$1 " "$work/server.log" 2>/dev/null || true; }
installed_build() { plist CFBundleVersion "$apps/$name.app/Contents/Info.plist"; }
login_status() {
  [[ $notarized == 0 ]] || { echo unchecked; return 0; }
  local status
  status=$("$apps/$name.app/Contents/MacOS/SkydiveVoice" --login-status "$@" 2>/dev/null || echo error)
  case $status in notRegistered|notFound) echo none ;; *) echo "$status" ;; esac
}
# wait_event <pattern> <seconds>: the first matching line of the event log, or failure.
wait_event() {
  local pattern=$1 limit=$2 line
  for _ in $(seq 1 $((limit * 5))); do
    line=$(grep -E "$pattern" "$events" 2>/dev/null | head -1 || true)
    [[ -n "$line" ]] && { echo "$line"; return 0; }
    sleep 0.2
  done
  return 1
}

if [[ $notarized == 1 ]]; then
  exec_notarized=1
else
  exec_notarized=0
fi

# ---------------------------------------------------------------------------------------------
# --notarized: the earlier two phases against notarized artifacts and the release key.
# ---------------------------------------------------------------------------------------------
if [[ $exec_notarized == 1 ]]; then
  domain=com.zenalabs.SkydiveVoice
  name=$(basename "$from" .app)
  [[ -n "$feed_url" ]] || fail "--notarized needs --feed-url"
  pgrep -f "/Contents/MacOS/SkydiveVoice" >/dev/null && fail "quit every copy of Skydive Voice first"
  real_domain=$(backup_domain "$domain" "$work") \
    || { real_domain=""; fail "could not back up the $domain preferences, or tell that they do not exist; nothing was changed"; }
  base=${feed_url%/*}
  dmg_name="Skydive-Voice-update-$(plist CFBundleShortVersionString "$from/Contents/Info.plist")-to-next.dmg"
  cp "$to" "$site/$dmg_name"; cp "$to" "$site/badsig-$dmg_name"; cp "$to" "$work/other.dmg"
  python3 -c "import sys;p=sys.argv[1];d=bytearray(open(p,'rb').read());d[len(d)//2]^=0xFF;open(p,'wb').write(d)" "$work/other.dmg"
  signature=$(sed -n 's/.*sparkle:edSignature="\([^"]*\)".*/\1/p' <<< "$(scripts/sparkle-sign.sh "$site/$dmg_name")")
  wrong=$(sed -n 's/.*sparkle:edSignature="\([^"]*\)".*/\1/p' <<< "$(scripts/sparkle-sign.sh "$work/other.dmg")")
  [[ -n "$signature" && -n "$wrong" && "$signature" != "$wrong" ]] || fail "could not sign the update"
  length=$(stat -f%z "$site/$dmg_name")
  mount=$(hdiutil attach -nobrowse -readonly "$to" | awk -F'\t' '/\/Volumes\// {print $NF}')
  next_build=$(plist CFBundleVersion "$mount/$name.app/Contents/Info.plist")
  next_version=$(plist CFBundleShortVersionString "$mount/$name.app/Contents/Info.plist")
  hdiutil detach "$mount" -quiet
  for kind in genuine tampered; do
    file=$dmg_name; sig=$signature
    [[ $kind == tampered ]] && { file="badsig-$dmg_name"; sig=$wrong; }
    python3 scripts/appcast.py --version "$next_version" --build "$next_build" --url "$base/$file" --length "$length" \
      --signature "$sig" --output "$site/appcast-$kind.xml"
    scripts/sparkle-sign.sh "$site/appcast-$kind.xml" >/dev/null
    scripts/sparkle-sign.sh --verify "$site/appcast-$kind.xml" >/dev/null || fail "the $kind feed's own signature does not verify"
  done
  echo "Upload these next to $feed_url before continuing:"
  echo "  $site/$dmg_name, $site/badsig-$dmg_name, appcast-tampered.xml then appcast-genuine.xml as appcast.xml"
  read -r -p "Press Return when appcast.xml is the TAMPERED feed... " _
  install_notarized() {
    rm -rf "$apps/$name.app"; ditto "$from" "$apps/$name.app"
    defaults delete "$domain" >/dev/null 2>&1 || true
    for kv in "setup.completed -bool true" "welcomed -bool true" "SUHasLaunchedBefore -bool true" "SUEnableAutomaticChecks -bool true" \
              "SUAutomaticallyUpdate -bool true" "speed -float 1.35" "loginItem.offered -bool true" "autoStart.enabled -bool false" \
              "history.enabled -bool false"; do
      # shellcheck disable=SC2086
      defaults write "$domain" $kv
    done
    defaults write "$domain" SULastCheckTime -date "2020-01-01 00:00:00 +0000"
    defaults write "$domain" SUFeedURL "$feed_url"
  }
  say "An update with a wrong signature must be rejected"
  install_notarized
  start_build=$(installed_build)
  started=$(date '+%Y-%m-%d %H:%M:%S')
  launch
  phase_pid=$app_pid; installers=(); seen=""; deadline=$((SECONDS + 180))
  while (( SECONDS < deadline )); do
    for pid in $(installer_pids "$apps/$name.app"); do
      [[ " ${installers[*]-} " == *" $pid "* ]] || installers+=("$pid")
    done
    log show --start "$started" --style compact --predicate 'subsystem == "org.sparkle-project.Sparkle"' > "$work/sparkle.log" 2>/dev/null || true
    seen=$(rejection_in "$work/sparkle.log" "$phase_pid" ${installers[@]+"${installers[@]}"}) || seen=""
    [[ -n "$seen" ]] && break
    sleep 2
  done
  [[ -n "$seen" ]] || fail "no signature rejection attributable to this copy within 180 s"
  quit
  sleep 3
  [[ "$(installed_build)" == "$start_build" ]] || fail "an update with a wrong signature was installed"
  echo "ok: rejected ($seen); still build $start_build"
  say "Genuine update must install and keep preferences"
  read -r -p "Press Return when appcast.xml is the GENUINE feed... " _
  install_notarized
  launch
  sleep "$genuine_wait"
  quit
  for _ in $(seq 1 60); do [[ "$(installed_build)" == "$next_build" ]] && break; sleep 1; done
  [[ "$(installed_build)" == "$next_build" ]] || fail "the update did not install after quitting (still $(installed_build))"
  codesign --verify --deep --strict "$apps/$name.app" || fail "the installed update fails its signature"
  launch
  sleep 3
  [[ "$(defaults read "$domain" speed 2>/dev/null)" == 1.35 && "$(defaults read "$domain" setup.completed)" == 1 ]] || fail "preferences were not kept"
  quit
  echo "ok: installed $next_version ($next_build) on quit; preferences kept; the login item is not exercised in --notarized mode"
  trap - EXIT
  cleanup
  [[ $restore_failed == 0 ]] || { echo "REHEARSAL FAILED: the real preferences could not be restored; see the message above" >&2; exit 1; }
  say "PASS update rehearsal"
  exit 0
fi

# ---------------------------------------------------------------------------------------------
# Rehearsal copies from source.
# ---------------------------------------------------------------------------------------------
domain=com.zenalabs.SkydiveVoice.UpdateRehearsal
name="Skydive Voice Rehearsal"
base="http://127.0.0.1:$port"
swift scripts/rehearsal-key.swift "$work/key" > "$work/key.pub" || fail "could not make a throwaway key"
public_key=$(cat "$work/key.pub")
[[ ${#public_key} -eq 44 ]] || fail "the throwaway public key is malformed"
sign() { "$sparkle/bin/sign_update" --ed-key-file "$work/key" "$@"; }
swiftc -O scripts/rehearsal-command.swift -o "$work/command" 2>/dev/null || fail "could not build the rehearsal command sender"
# rehearsal_cmd <command>: sends a rehearsal command to the running copy.
rehearsal_cmd() { "$work/command" "$1"; }
# state <key>: asks the running copy for its update state and prints one field.
state() {
  rm -f "$state_file"
  rehearsal_cmd state
  for _ in $(seq 1 25); do [[ -s "$state_file" ]] && break; sleep 0.2; done
  python3 -c 'import json,sys; v=json.load(open(sys.argv[1])).get(sys.argv[2]); print("" if v is None else (json.dumps(v) if isinstance(v,(list,dict,bool)) else v))' "$state_file" "$1" 2>/dev/null || echo "?"
}

if [[ -z "$from_ref" ]]; then
  baseline=$(python3 scripts/rehearsal-baseline.py dist Info.plist 2>&1) || fail "$baseline"
  read -r from_ref base_version base_build <<< "$baseline"
  echo "note: 1.0.0 is built from $base_version (build $base_build), the newest notarized dist/<version>/release.json below Info.plist's version: $from_ref"
fi
git cat-file -e "$from_ref^{commit}" 2>/dev/null || fail "unknown commit $from_ref"

build_copy() { # build_copy <source folder> <version> <build> <out app>
  local src=$1 version=$2 build=$3 out=$4 info="$work/Info-$2.plist"
  cp "$src/Info.plist" "$info"
  plist_set "$info" CFBundleIdentifier string "$domain"
  plist_set "$info" CFBundleName string "$name"
  plist_set "$info" CFBundleDisplayName string "$name"
  plist_set "$info" CFBundleShortVersionString string "$version"
  plist_set "$info" CFBundleVersion string "$build"
  plist_set "$info" SUFeedURL string "$base/appcast.xml"
  plist_set "$info" SUPublicEDKey string "$public_key"
  plist_set "$info" SVUpdateRehearsal bool true
  /usr/libexec/PlistBuddy -c "Add :NSAppTransportSecurity dict" -c "Add :NSAppTransportSecurity:NSAllowsLocalNetworking bool true" "$info"
  (cd "$src" && RELEASE=1 REHEARSAL=1 INFO_PLIST="$info" SIGN_IDENTITY="$identity" DSYM_DIR="$work/dSYMs-$version" \
    WORKER_SCRATCH="$root/.build/worker" APP_OUTPUT="$out" ./build.sh build) > "$work/build-$version.log" 2>&1 \
    || { tail -30 "$work/build-$version.log"; fail "build $version"; }
}
say "Build 1.0.0 (5) from $from_ref, and 1.0.1 (6), 1.0.2 (7), 1.0.3 (8) from this source"
old_src="$work/src-1.0.0"
mkdir -p "$old_src/.build"
git archive "$from_ref" | tar -x -C "$old_src"
cp -cR "$sparkle" "$old_src/.build/" 2>/dev/null || cp -R "$sparkle" "$old_src/.build/"
build_copy "$old_src" 1.0.0 5 "$work/build-1.0.0/$name.app"
# This source (its tracked and untracked files as they are now, not .build, dist or internal),
# plus release notes for the fixtures. 1.0.1 bundles only the notes up to 1.0.1, as a release does.
new_src="$work/src-new"
python3 - "$root" "$new_src" <<'EOF'
import os, shutil, subprocess, sys
root, out = (os.fsencode(a) for a in sys.argv[1:])
listed = subprocess.run(['git', '-C', root, 'ls-files', '-z', '-co', '--exclude-standard'], capture_output=True, check=True).stdout
for path in filter(None, listed.split(b'\0')):
    source = os.path.join(root, path)
    if not os.path.lexists(source):
        continue   # deleted in the working tree
    target = os.path.join(out, path)
    os.makedirs(os.path.dirname(target), exist_ok=True)
    shutil.copy2(source, target, follow_symlinks=False)
EOF
mkdir -p "$new_src/.build"
cp -cR "$sparkle" "$new_src/.build/" 2>/dev/null || cp -R "$sparkle" "$new_src/.build/"
for v in 1.0.2 1.0.3; do
  printf 'Rehearsal fixture %s.\nThis build exists only in the update rehearsal.\n' "$v" > "$new_src/docs/release-notes/$v.txt"
done
for spec in "1.0.1 6" "1.0.2 7" "1.0.3 8"; do
  set -- $spec
  build_copy "$new_src" "$1" "$2" "$work/build-$1/$name.app"
  notes=$(ls "$work/build-$1/$name.app/Contents/Resources/ReleaseNotes" 2>/dev/null | tr '\n' ' ' || true)
  [[ "$notes" == *"$1.txt "* && "$notes" != *README* ]] || fail "build $1 bundles the release notes $notes"
  # build.sh compiles the microphone and Skydive switches into rehearsal copies only (#if REHEARSAL).
  for switch in rehearsal.ignoreMicrophone rehearsal.ignoreSkydive; do
    grep -qaF "$switch" "$work/build-$1/$name.app/Contents/MacOS/SkydiveVoice" \
      || fail "build $1 lacks the rehearsal's switch $switch (build.sh REHEARSAL=1)"
  done
done
[[ ! -e "$work/build-1.0.1/$name.app/Contents/Resources/ReleaseNotes/1.0.2.txt" ]] || fail "1.0.1 bundles notes of a later version"
old_app="$work/build-1.0.0/$name.app"; new_app="$work/build-1.0.1/$name.app"
for v in 1.0.1 1.0.2 1.0.3; do
  DMG_VOLUME="$name" scripts/make-dmg.sh "$work/build-$v/$name.app" "$site/update-$v.dmg" >/dev/null
  codesign --force --timestamp --sign "$identity" "$site/update-$v.dmg"
done
cp "$site/update-1.0.2.dmg" "$work/other.dmg"
python3 -c "import sys;p=sys.argv[1];d=bytearray(open(p,'rb').read());d[len(d)//2]^=0xFF;open(p,'wb').write(d)" "$work/other.dmg"
cp "$site/update-1.0.2.dmg" "$site/badsig-update-1.0.2.dmg"

# feed <version> <build> <file> [critical|tampered-dmg|tampered-feed]: appcast.xml announcing it,
# made by the release's own generator (a critical update through its --critical).
feed() {
  local version=$1 build=$2 file=$3 extra=${4:-} sig flags=()
  sig=$(sign -p "$site/$file")
  [[ $extra == tampered-dmg ]] && sig=$(sign -p "$work/other.dmg")
  [[ $extra == critical ]] && flags=(--critical)
  python3 scripts/appcast.py --version "$version" --build "$build" --url "$base/$file" --length "$(stat -f%z "$site/$file")" \
    --signature "$sig" --output "$site/appcast.xml" ${flags[@]+"${flags[@]}"}
  sign "$site/appcast.xml" >/dev/null
  sign --verify "$site/appcast.xml" >/dev/null || fail "the feed's own signature does not verify"
  # A feed whose own signature no longer matches its bytes: changed after signing.
  [[ $extra == tampered-feed ]] && sed -i '' 's/Skydive Voice updates/Skydive Voice update list/' "$site/appcast.xml"
  return 0
}
start_server "$port" "$site" "$work/server.log" || fail "the test server did not start"

# Everything an update must keep (plan 3.7), seeded into each copy.
seed() { # seed <with SU keys: yes|no>
  defaults delete "$domain" >/dev/null 2>&1 || true
  microphone_switched=0; skydive_switched=0
  rm -rf "$rehearsal_support"
  mkdir -m 700 "$rehearsal_support" "$rehearsal_support/Models"
  head -c 65536 /dev/urandom > "$rehearsal_support/Models/stand-in.bin"
  chmod 600 "$rehearsal_support/Models/stand-in.bin"
  defaults write "$domain" setup.completed -bool true
  defaults write "$domain" setup.upgradingFrom04 -bool false
  defaults write "$domain" welcomed -bool true
  defaults write "$domain" speed -float 1.35
  defaults write "$domain" appearance -string Dark
  defaults write "$domain" loginItem.offered -bool true
  defaults write "$domain" autoStart.enabled -bool false
  defaults write "$domain" autoStart.pauseForMic -bool true
  defaults write "$domain" autoStart.approvedOutputUIDs -array REHEARSAL-HEADPHONES
  defaults write "$domain" autoStart.outputNames -dict REHEARSAL-HEADPHONES "Rehearsal Headphones"
  defaults write "$domain" autoStart.micAllowedApps -array com.example.recorder
  defaults write "$domain" autoStart.micAllowedNames -dict com.example.recorder Recorder
  defaults write "$domain" history.keepDays -int 30
  # History: three rows written by this source's own code, then history off so the copy never
  # records anything itself.
  defaults write "$domain" history.enabled -bool true
  "$new_app/Contents/MacOS/SkydiveVoice" --rehearsal-seed-history || fail "could not seed History"
  defaults write "$domain" history.enabled -bool false
  if [[ $1 == yes ]]; then
    # A 1.0.1 install: its one-time migration from 1.0.0 already ran, and it ran as 1.0.1.
    defaults write "$domain" updates.migratedTo -int 1
    defaults write "$domain" updates.lastVersion -string 1.0.1
    defaults write "$domain" SUHasLaunchedBefore -bool true
    defaults write "$domain" SUEnableAutomaticChecks -bool true
    defaults write "$domain" SUAutomaticallyUpdate -bool true
  fi
  defaults write "$domain" SULastCheckTime -date "2020-01-01 00:00:00 +0000"
}
install_copy() { # install_copy <app>
  chmod u+w "$apps" 2>/dev/null || true
  rm -rf "$apps/$name.app"
  ditto "$1" "$apps/$name.app"
  rm -f "$events"
}
snapshot() { # snapshot <label>
  defaults export "$domain" "$work/prefs-$1.plist"
  python3 scripts/rehearsal-state.py snapshot "$work/prefs-$1.plist" "$rehearsal_support" "$work/state-$1.json"
}
# Sparkle's own bookkeeping, and AppKit's window and status item records, change by themselves.
sparkle_keys=(SUHasLaunchedBefore SULastCheckTime SUUpdateGroupIdentifier SUSendProfileInfo SUSkippedVersion
  SUInitialFailedFeedSigningValidationDate "NSWindow Frame SUUpdateAlert2" "NSWindow Frame Skydive Voice Settings"
  "NSStatusItem Preferred Position Item-0" "NSStatusItem VisibleCC Item-0" "NSStatusItem Visible Item-0")
kept() { # kept <before> <after> [rehearsal-state.py diff options...]
  local before=$1 after=$2 allow=() key
  shift 2
  for key in "${sparkle_keys[@]}" updates.lastCheck updates.migratedTo updates.whatsNew updates.lastVersion \
    rehearsal.ignoreMicrophone rehearsal.ignoreSkydive; do allow+=(--allow "$key"); done
  python3 scripts/rehearsal-state.py diff "$work/state-$before.json" "$work/state-$after.json" "${allow[@]}" "$@" \
    || fail "state not kept ($before -> $after)"
}
staged_quietly() { # the copy found, downloaded and staged <build> without showing anything
  wait_event "^ready $1\$" 120 >/dev/null || fail "build $1 was not staged within 120 s"
  ! grep -q '^shown-window' "$events" || fail "a window was shown for a scheduled update"
}
# If another app on this Mac uses the microphone (a call, dictation), an install is held for it, as
# designed (U52). The rehearsal records that and switches the microphone check off for the rest of
# the leg (rehearsal.ignoreMicrophone, compiled into rehearsal copies only: #if REHEARSAL).
microphone_off() {
  echo "note: another app uses the microphone here; the install was held for it, as designed"
  defaults write "$domain" rehearsal.ignoreMicrophone -bool true
  microphone_switched=1
  rehearsal_cmd recheck
}
# The same for a Skydive running on this Mac (its 30 quiet minutes, or its panel on screen, F4).
skydive_off() { # skydive_off <the hold event>
  echo "note: Skydive runs on this Mac and the install was held for it ($1), as designed; the Skydive check is off for the rest of this leg"
  defaults write "$domain" rehearsal.ignoreSkydive -bool true
  skydive_switched=1
  rehearsal_cmd recheck
}
# What the leg had to switch off, for its ok line.
switched() {
  local parts=()
  [[ ${microphone_switched:-0} == 1 ]] && parts+=("microphone")
  [[ ${skydive_switched:-0} == 1 ]] && parts+=("Skydive")
  if [[ ${#parts[@]} == 0 ]]; then echo "no check switched off"; else echo "switched off after a real hold: ${parts[*]}"; fi
}
# held_for_window: the staged update waits for the open window. Cheap blockers come first (S2),
# so a busy microphone usually shows only once the window has closed (relaunched_after).
held_for_window() {
  local first
  first=$(wait_event "^held " 30) || fail "the staged update was not held"
  [[ $first != "held microphone" ]] || microphone_off
  wait_event "^held window\$" 30 >/dev/null || fail "the staged update was not held for the open window"
}
event_count() { [[ -f "$events" ]] && wc -l < "$events" | tr -d ' ' || echo 0; }
# wait_after <lines> <pattern> <seconds>: the first matching event after the first <lines> lines.
wait_after() {
  local from=$1 pattern=$2 limit=$3 line
  for _ in $(seq 1 $((limit * 5))); do
    line=$(tail -n +"$((from + 1))" "$events" 2>/dev/null | grep -E "$pattern" | head -1 || true)
    [[ -n "$line" ]] && { echo "$line"; return 0; }
    sleep 0.2
  done
  return 1
}
# relaunched_after <lines> <build> <seconds>: "relaunched <build>" after the first <lines> events.
# An install held for the microphone first switches the check off, and <seconds> count again from
# there (cleared= that moment).
relaunched_after() {
  local from=$1 build=$2 limit=$3 line round
  cleared=$SECONDS
  for round in 1 2 3 4; do
    line=$(wait_after "$from" "^(relaunched $build|held (microphone|skydiveRecent|skydiveOverlay))\$" "$limit") || return 1
    from=$(event_count)
    case $line in
      "held microphone") microphone_off ;;
      "held skydive"*) skydive_off "$line" ;;
      *) return 0 ;;
    esac
    cleared=$SECONDS
  done
  return 1
}
# complete_shown <how> <label>: the copy shows Update complete that way. quiet: in front, the app not
# active and the window not key; activate: in front, brought forward by the app.
complete_shown() {
  local how=$1 label=$2 shown="" visible key active
  for _ in $(seq 1 15); do shown=$(state updateComplete); [[ $shown == "$how" ]] && break; sleep 0.2; done
  visible=$(state updateCompleteVisible); key=$(state updateCompleteKey); active=$(state active)
  [[ $shown == "$how" && $visible == true ]] || fail "$label: Update complete is $shown (visible $visible), expected $how"
  if [[ $how == quiet ]]; then
    [[ $key == false && $active == false ]] || fail "$label: the quiet Update complete took focus (key $key, app active $active)"
  fi
  [[ $(state windows) == '["Update Complete"]' ]] || fail "$label: windows on screen $(state windows)"
  complete_note="Update complete $how (key $key, app active $active)"
}

# seed_outcome <outcome>: the keys Sparkle 2.9.6 writes for that 1.0.0 permission-prompt outcome
# (Tests/Fixtures), then a check that is due now.
seed_outcome() {
  python3 - "Tests/Fixtures/sparkle-2.9.6-prompt-$1.plist" "$domain" <<'EOF'
import plistlib, subprocess, sys
values = plistlib.load(open(sys.argv[1], 'rb'))
for key, value in values.items():
    if key == 'SULastCheckTime': continue
    kind = {bool: '-bool', int: '-int'}.get(type(value))
    if kind: subprocess.run(['defaults', 'write', sys.argv[2], key, kind, str(value).lower() if kind == '-bool' else str(value)], check=True)
EOF
  defaults write "$domain" SULastCheckTime -date "2020-01-01 00:00:00 +0000"
}

if [[ $(pgrep -x Skydive 2>/dev/null; pgrep -f 'com.openai.sky.dive' 2>/dev/null) != "" ]]; then
  echo "note: Skydive is running on this Mac; it holds automatic installs (30 quiet minutes), so a leg it holds switches the Skydive check off and says so" >&2
fi

# ---------------------------------------------------------------------------------------------
if wants from100; then
  say "From 1.0.0: each permission-prompt outcome, then 1.0.1's migration; everything kept"
  feed 1.0.1 6 update-1.0.1.dmg
  for outcome in check-ticked check-unticked dont-check never-shown; do
    install_copy "$old_app"
    seed no
    seed_outcome "$outcome"
    snapshot "old-$outcome"
    if [[ $outcome == check-ticked ]]; then
      # Sparkle's stock path in 1.0.0, with an enabled login item that must survive.
      login_registered=1
      before=$(login_status --login-register)
      [[ $before != requiresApproval ]] || fail "INCOMPLETE: macOS asks to approve the rehearsal login item; approve Skydive Voice Rehearsal in System Settings > General > Login Items, then run again"
      [[ $before == enabled ]] || fail "could not register the rehearsal copy's login item ($before)"
      launch
      outcome_line=$(wait_event "^(abort|ready-on-quit) " 180) || fail "1.0.0 did not stage 1.0.1 within 180 s"
      [[ $outcome_line == "ready-on-quit 6" ]] || fail "1.0.0's update failed: $outcome_line"
      quit
      for _ in $(seq 1 60); do [[ "$(installed_build)" == 6 ]] && break; sleep 1; done
      [[ "$(installed_build)" == 6 ]] || fail "1.0.0 did not install 1.0.1 on quit"
      codesign --verify --deep --strict "$apps/$name.app" || fail "the installed update fails its signature"
    else
      # 1.0.0 never updates by itself here (a reminder or nothing): Sparkle's install replaces
      # only the bundle, which is what happens here.
      install_copy "$new_app"
    fi
    launch
    wait_event "^started\$" 30 >/dev/null || fail "1.0.1 did not start its updater"
    notice=$(state notice)
    complete_shown quiet "$outcome"
    [[ $(state whatsNew) == 1.0.1 ]] || fail "$outcome: no What's new in 1.0.1 row after the update from 1.0.0 ($(state whatsNew))"
    quit
    snapshot "new-$outcome"
    case $outcome in
      check-ticked) expect=(--expect 'SUAutomaticallyUpdate=true') ; want_notice=false ;;
      check-unticked) expect=(--allow SUAutomaticallyUpdate --expect 'SUAutomaticallyUpdate=true' --allow updates.notice) ; want_notice=true ;;
      dont-check) expect=(--expect 'SUEnableAutomaticChecks=false') ; want_notice=false ;;
      never-shown) expect=(--allow updates.notice) ; want_notice=true ;;
    esac
    kept "old-$outcome" "new-$outcome" "${expect[@]}"
    [[ $notice == "$want_notice" ]] || fail "$outcome: the one-time Settings note is $notice, expected $want_notice"
    [[ $(defaults read "$domain" updates.migratedTo) == 1 ]] || fail "$outcome: no migration marker"
    if [[ $outcome == check-ticked ]]; then
      after=$(login_status)
      gate=$(login_gate "$before" "$after") && gate_status=0 || gate_status=$?
      [[ $gate_status != 2 ]] || fail "INCOMPLETE: the login item waits for approval ($before -> $after)"
      [[ $gate_status == 0 ]] || fail "the enabled login item did not survive the update: $gate"
      [[ $(login_status --login-unregister) == none ]] || fail "could not remove the rehearsal login item"
      login_registered=0
    fi
    echo "ok: $outcome: updated to 1.0.1, migration as planned (note $notice), $complete_note, What's new row, preferences, History, modes and voice files kept"
  done
fi

# ---------------------------------------------------------------------------------------------
if wants skip; then
  say "Skip: 1.0.0 is offered only the newest build and goes straight to 1.0.3 (8); everything kept"
  feed 1.0.3 8 update-1.0.3.dmg
  install_copy "$old_app"
  seed no
  seed_outcome check-ticked
  # "Show this after updates" off (1.0.0 never reads it; 1.0.3 does): only the What's new row.
  defaults write "$domain" updates.showAfterUpdate -bool false
  snapshot skip-old
  skipped="$(fetched update-1.0.1.dmg) $(fetched update-1.0.2.dmg)"
  launch
  outcome_line=$(wait_event "^(abort|ready-on-quit) " 180) || fail "1.0.0 did not stage 1.0.3 within 180 s"
  [[ $outcome_line == "ready-on-quit 8" ]] || fail "1.0.0's catch-up update failed: $outcome_line"
  quit
  for _ in $(seq 1 60); do [[ "$(installed_build)" == 8 ]] && break; sleep 1; done
  [[ "$(installed_build)" == 8 ]] || fail "1.0.0 did not install 1.0.3 on quit (build $(installed_build))"
  codesign --verify --deep --strict "$apps/$name.app" || fail "the installed update fails its signature"
  [[ "$(fetched update-1.0.1.dmg) $(fetched update-1.0.2.dmg)" == "$skipped" ]] || fail "1.0.1 or 1.0.2 was downloaded on the way to 1.0.3"
  launch
  wait_event "^started\$" 30 >/dev/null || fail "1.0.3 did not start its updater"
  notice=$(state notice)
  sleep 1
  [[ $(state updatedOnLaunch) == true && $(state updateComplete) == none && $(state windows) == "[]" ]] \
    || fail "skip: with Show this after updates off a window opened ($(state updateComplete), $(state windows))"
  [[ $(state whatsNew) == 1.0.3 ]] || fail "skip: no What's new in 1.0.3 row with the window off ($(state whatsNew))"
  quit
  snapshot skip-new
  kept skip-old skip-new --expect 'SUAutomaticallyUpdate=true'
  [[ $notice == false ]] || fail "skip: the one-time Settings note is $notice, expected false"
  [[ $(defaults read "$domain" updates.migratedTo) == 1 ]] || fail "skip: no migration marker"
  echo "ok: 1.0.0 went straight to 1.0.3 (build 8), 1.0.1 and 1.0.2 never downloaded; window off: no Update complete, What's new row shown; migration as planned, preferences, History, modes and voice files kept"
fi

# ---------------------------------------------------------------------------------------------
if wants badsig; then
  say "An update with a wrong signature is rejected, remembered and not downloaded again"
  feed 1.0.2 7 badsig-update-1.0.2.dmg tampered-dmg
  install_copy "$new_app"; seed yes; snapshot badsig-before
  launch
  line=$(wait_event "^abort " 120) || fail "no abort within 120 s"
  events_rejection "$events" >/dev/null || fail "the abort was not put down to the signature: $line"
  ! grep -qE '^(ready|ready-on-quit|will-install) ' "$events" || fail "an update with a wrong signature was staged"
  [[ $(state rejectedBuild) == 7 && $(state phase) == idle ]] || fail "the rejection was not remembered ($(state phase), $(state rejectedBuild))"
  quit
  downloads=$(fetched badsig-update-1.0.2.dmg)
  defaults write "$domain" SULastCheckTime -date "2020-01-01 00:00:00 +0000"
  launch
  wait_event "^refused 7\$" 60 >/dev/null || fail "the next scheduled check did not refuse the rejected build"
  sleep 2
  [[ $(fetched badsig-update-1.0.2.dmg) == "$downloads" ]] || fail "the rejected build was downloaded again"
  quit
  [[ "$(installed_build)" == 6 ]] || fail "an update with a wrong signature was installed"
  snapshot badsig-after
  kept badsig-before badsig-after --allow updates.rejectedBuild
  echo "ok: rejected ($(events_rejection "$events")), remembered, not downloaded again, still build 6"
fi

# ---------------------------------------------------------------------------------------------
if wants badfeed; then
  say "A feed whose own signature is wrong: nothing found, nothing shown"
  feed 1.0.2 7 update-1.0.2.dmg tampered-feed
  install_copy "$new_app"; seed yes
  launch
  line=$(wait_event "^abort " 60) || fail "no abort within 60 s"
  [[ $line == *"SUSparkleErrorDomain 1000 <"*"signature" ]] || fail "unexpected abort for a bad feed: $line"
  ! grep -qE '^(found|ready) ' "$events" || fail "something was found in a badly signed feed"
  [[ $(state phase) == idle && $(state lastResult) == feedRejected ]] || fail "the bad feed is not recorded ($(state phase), $(state lastResult))"
  quit
  echo "ok: $line; nothing found or shown"
fi

# ---------------------------------------------------------------------------------------------
if wants automatic; then
  say "Automatic: staged with Settings open, held while it is open, installed by Sparkle once it closes"
  feed 1.0.2 7 update-1.0.2.dmg
  install_copy "$new_app"; seed yes; snapshot auto-before
  launch
  wait_event "^started\$" 30 >/dev/null || fail "the updater did not start"
  rehearsal_cmd openSettings
  staged_quietly 7
  held_for_window
  held_pid=$app_pid
  [[ $(state menu) == "Update to 1.0.2…" ]] || fail "the menu does not offer the update ($(state menu))"
  if [[ $pause == 1 ]]; then read -r -p "Staged and held. Look at the menu, the icon and the Settings footer, then press Return... " _; fi
  sleep 20
  kill -0 "$held_pid" 2>/dev/null && [[ "$(installed_build)" == 6 ]] || fail "it did not hold for 20 s with Settings open"
  mark=$(event_count)
  rehearsal_cmd closeWindows
  relaunched_after "$mark" 7 30 || fail "not relaunched as 7 within 30 s of the window closing"
  took=$((SECONDS - cleared))
  (( took <= 30 )) || fail "the install took longer than 30 s"
  app_pid=$(pgrep -f "^$apps/$name.app/Contents/MacOS/SkydiveVoice" | head -1 || true)
  [[ -n $app_pid && $app_pid != "$held_pid" && "$(installed_build)" == 7 ]] || fail "Sparkle did not relaunch the new build"
  sleep 1
  [[ $(state phase) == idle && $(state menu) == "Check for Updates…" ]] || fail "the indicator did not clear ($(state phase))"
  [[ $(state whatsNew) == 1.0.2 ]] || fail "no What's new in 1.0.2 row after the update ($(state whatsNew))"
  complete_shown quiet automatic
  ! grep -q '^shown-window' "$events" || fail "a Sparkle window was shown"
  quit
  snapshot auto-after
  kept auto-before auto-after --allow updates.offer
  echo "ok: staged silently, held 20+ s for Settings, relaunched as 7 in $took s, indicator cleared, What's new row shown, $complete_note, no Sparkle window, everything kept; $(switched)"
fi

# ---------------------------------------------------------------------------------------------
if wants remembered; then
  say "Remembered: automatic install off, a critical update shown without a window and kept across launches"
  feed 1.0.2 7 update-1.0.2.dmg critical
  install_copy "$new_app"; seed yes
  defaults write "$domain" SUAutomaticallyUpdate -bool false
  launch
  wait_event "^found 7\$" 60 >/dev/null || fail "the critical update was not found"
  sleep 1
  [[ $(state phase) == available && $(state offer) == 7 ]] || fail "not shown as available ($(state phase))"
  [[ $(state windows) == "[]" ]] && ! grep -q '^shown-window' "$events" || fail "a window was shown for a scheduled critical update"
  quit
  [[ "$(installed_build)" == 6 ]] || fail "installed on quit without being downloaded"
  stop_server "$server_pid" "$port" || fail "the server did not stop"
  defaults write "$domain" SULastCheckTime -date "2020-01-01 00:00:00 +0000"
  launch
  sleep 3
  [[ $(state phase) == available && $(state offer) == 7 ]] || fail "not remembered with the server down ($(state phase))"
  quit
  start_server "$port" "$site" "$work/server.log" || fail "the test server did not restart"
  feed 1.0.3 8 update-1.0.3.dmg
  defaults write "$domain" SULastCheckTime -date "2020-01-01 00:00:00 +0000"
  launch
  wait_event "^found 8\$" 60 >/dev/null || fail "1.0.3 was not found"
  sleep 1
  [[ $(state offer) == 8 ]] || fail "not superseded by 1.0.3 ($(state offer))"
  quit
  feed 1.0.1 6 update-1.0.1.dmg
  defaults write "$domain" SULastCheckTime -date "2020-01-01 00:00:00 +0000"
  rm -f "$events"
  launch
  wait_event "^no-update\$" 60 >/dev/null || fail "no check with nothing newer"
  sleep 1
  [[ $(state phase) == idle ]] || fail "not cleared when the feed has nothing newer ($(state phase))"
  quit
  echo "ok: shown without a window, kept with the server down, superseded, cleared"
fi

# ---------------------------------------------------------------------------------------------
if wants clicked; then
  say "Clicked: staged with Settings open, the update button installs at once"
  feed 1.0.2 7 update-1.0.2.dmg
  install_copy "$new_app"; seed yes
  launch
  wait_event "^started\$" 30 >/dev/null || fail "the updater did not start"
  rehearsal_cmd openSettings
  staged_quietly 7
  held_for_window
  held_pid=$app_pid; mark=$(event_count)
  rehearsal_cmd click
  relaunched_after "$mark" 7 20 || fail "the click did not install within 20 s"
  took=$((SECONDS - cleared))
  app_pid=$(pgrep -f "^$apps/$name.app/Contents/MacOS/SkydiveVoice" | head -1 || true)
  [[ $app_pid != "$held_pid" && "$(installed_build)" == 7 ]] || fail "not relaunched as 7"
  sleep 1
  [[ $(state whatsNew) == 1.0.2 ]] || fail "no What's new in 1.0.2 row after the clicked update ($(state whatsNew))"
  complete_shown activate clicked
  quit
  echo "ok: installed $took s after the click with Settings open, What's new row shown, $complete_note; $(switched)"
fi

# ---------------------------------------------------------------------------------------------
if wants unwritable; then
  say "Unwritable Applications folder: nothing staged or installed, no password prompt"
  feed 1.0.2 7 update-1.0.2.dmg
  install_copy "$new_app"; seed yes
  chmod 555 "$apps"
  launch
  wait_event "^found 7\$" 60 >/dev/null || fail "the update was not found"
  sleep 4
  ! grep -qE '^(ready|install|ready-on-quit) ' "$events" || fail "staged or installed into a read-only folder"
  [[ $(state phase) == available ]] || fail "not shown as available ($(state phase))"
  ! pgrep -x SecurityAgent >/dev/null 2>&1 || echo "note: SecurityAgent is running (it may belong to another app)" >&2
  quit
  chmod u+w "$apps"
  [[ "$(installed_build)" == 6 ]] || fail "the build changed"
  echo "ok: shown as available, nothing staged, no prompt, still build 6"
fi

# ---------------------------------------------------------------------------------------------
if wants unwritableclick; then
  say "Unwritable after staging: a click waits for a writable folder, then installs"
  feed 1.0.2 7 update-1.0.2.dmg
  install_copy "$new_app"; seed yes
  launch
  wait_event "^started\$" 30 >/dev/null || fail "the updater did not start"
  rehearsal_cmd openSettings
  staged_quietly 7
  held_for_window
  held_pid=$app_pid
  chmod 555 "$apps"
  mark=$(event_count)
  rehearsal_cmd click
  line=$(wait_after "$mark" "^held (notWritable|microphone)\$" 20) || { chmod u+w "$apps"; fail "the click was not held for the read-only folder"; }
  if [[ $line == "held microphone" ]]; then
    microphone_off
    wait_after "$mark" "^held notWritable\$" 20 >/dev/null || { chmod u+w "$apps"; fail "the click was not held for the read-only folder"; }
  fi
  sleep 5
  tail -n +"$((mark + 1))" "$events" | grep -qE '^install ' && { chmod u+w "$apps"; fail "the staged block was called into a read-only folder"; }
  [[ "$(pgrep -f "^$apps/$name.app/Contents/MacOS/SkydiveVoice" | head -1 || true)" == "$held_pid" && "$(installed_build)" == 6 ]] \
    || { chmod u+w "$apps"; fail "the app quit or changed while the folder was read-only"; }
  [[ $(state blocker) == notWritable && $(state phase) == ready-held ]] || { chmod u+w "$apps"; fail "not waiting for the folder ($(state blocker), $(state phase))"; }
  chmod u+w "$apps"
  mark=$(event_count)
  rehearsal_cmd click
  relaunched_after "$mark" 7 20 || fail "the click did not install once the folder was writable"
  app_pid=$(pgrep -f "^$apps/$name.app/Contents/MacOS/SkydiveVoice" | head -1 || true)
  [[ $app_pid != "$held_pid" && "$(installed_build)" == 7 ]] || fail "not relaunched as 7"
  quit
  echo "ok: held for the read-only folder with its own reason, still running on 6, installed after a click once writable; $(switched)"
fi

# ---------------------------------------------------------------------------------------------
if wants quit; then
  say "Staged, then quit: installed on quit, not relaunched"
  feed 1.0.2 7 update-1.0.2.dmg
  install_copy "$new_app"; seed yes
  launch
  wait_event "^started\$" 30 >/dev/null || fail "the updater did not start"
  rehearsal_cmd openSettings
  staged_quietly 7
  wait_event "^held " 30 >/dev/null || fail "not held"
  quit
  for _ in $(seq 1 30); do [[ "$(installed_build)" == 7 ]] && break; sleep 0.5; done
  [[ "$(installed_build)" == 7 ]] || fail "not installed on quit"
  sleep 4
  [[ -z "$(pgrep -f "^$apps/$name.app/Contents/MacOS/SkydiveVoice" || true)" ]] || fail "relaunched after a quit"
  # The next launch is the first on 1.0.2: Update complete, quietly, and the What's new row.
  mark=$(event_count)
  launch
  wait_after "$mark" "^started\$" 30 >/dev/null || fail "1.0.2 did not start after the install on quit"
  complete_shown quiet "install on quit"
  [[ $(state whatsNew) == 1.0.2 ]] || fail "no What's new in 1.0.2 row after the install on quit ($(state whatsNew))"
  quit
  echo "ok: installed on quit, not relaunched; next launch: $complete_note, What's new row shown"
fi

if [[ $interactive == 1 ]]; then
  say "Interactive: Sparkle's clicked window"
  feed 1.0.2 7 update-1.0.2.dmg
  install_copy "$new_app"; seed yes
  defaults write "$domain" SUAutomaticallyUpdate -bool false
  launch
  echo "Choose Update to 1.0.2… in the Skydive Voice Rehearsal menu, then Install Update, then Install and Relaunch."
  echo "Cancel a download once. Check that no Dock icon stays after the window closes."
  read -r -p "Press Return when done... " _
  quit
fi

# Every server this run started is stopped by its pid; none may be left (U39).
stop_server "$server_pid" "$port" || fail "a test server is still running on port $port"
server_port=""
trap - EXIT INT TERM
cleanup
[[ $servers_left == 0 ]] || { echo "REHEARSAL FAILED: a server was left running" >&2; exit 1; }
echo "legs passed: $legs"
say "PASS update rehearsal"
