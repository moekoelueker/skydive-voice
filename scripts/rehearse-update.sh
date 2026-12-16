#!/bin/bash
# scripts/rehearse-update.sh [--keep]
#
# Proves the update path end to end on this Mac without touching an installed Skydive Voice:
#   1. builds a 1.0.0 (5) and a 1.0.1 (6) copy from this source, Developer ID signed, under a
#      separate bundle identifier (com.zenalabs.SkydiveVoice.UpdateRehearsal) with a feed at
#      http://127.0.0.1:<port>/appcast.xml. Only these copies carry that feed, the local-network
#      ATS exception and the SVUpdateRehearsal marker; the release bundle check rejects all three.
#   2. packages 1.0.1 as a signed disk image and signs it and the feeds with the real EdDSA key.
#   3. serves a correctly signed feed whose enclosure signature is wrong for that valid disk
#      image: 1.0.0 must download it and Sparkle must reject it because of its EdDSA signature,
#      seen in the rehearsal copy's own event log (an abort whose error chain names the
#      signature) or logged by this copy's own process or a Sparkle installer running from this
#      copy's bundle (never another app's Sparkle, never a generic validation failure); an
#      update made ready to install (now or on quit), an installed update or no attributable
#      rejection within the time limit fails. Sparkle 2.9.6 reports the update as extracted
#      before it validates it, so that event alone proves nothing either way. It stays 1.0.0.
#   4. registers the copy as a login item (rehearsal builds only), serves the genuine feed:
#      1.0.0 must extract 1.0.1, install it when it quits, then open again as 1.0.1 with its
#      preferences and its login item still enabled; the login item is removed afterwards. A
#      login item macOS keeps waiting for approval proves nothing: the run stops as incomplete.
# Sparkle runs with automatic updates on so no click is needed; the app quits on SIGTERM.
#
# Isolation: the rehearsal copies have their own bundle identifier, preferences domain and
# Application Support folder ("Skydive Voice Rehearsal", from the SVUpdateRehearsal marker),
# so real history, voice files and preferences are never read or written. Each copy is seeded
# with Open at login already offered, automatic start off and history off, so the app itself
# never registers a login item, never monitors and never writes history. The script registers
# and removes the rehearsal copy's login item itself (--login-register/--login-unregister,
# rehearsal builds only). Cleanup (on success and on any failure) removes that login item,
# quits the copy, unregisters it from Launch Services and deletes its domain and folder.
#
# scripts/rehearse-update.sh --notarized <1.0.0 app> <1.0.1 dmg> --feed-url <https URL> [--wait <seconds>]
#   repeats steps 3-4 with notarized artifacts (real bundle identifier, so the real folder:
#   the seeded preferences keep history and monitoring off). Upload the 1.0.1 DMG and the
#   appcast this prints to the HTTPS location first. Sparkle 2 reads a SUFeedURL set in user
#   defaults before Info.plist, which is how the copy is pointed at that location. Refuses to
#   run while any Skydive Voice with the real identifier is open, and refuses to touch the real
#   preferences domain unless it either does not exist or its backup verifies; cleanup restores
#   the backup (or deletes what the rehearsal wrote); a restore that fails fails the run and
#   keeps the backup. Notarized builds keep no event log, so the rejection must show in
#   Sparkle's unified log, from this copy's process or its own Sparkle installer, within the
#   time limit or the run fails. Sparkle logs nothing that says an update is staged to
#   install on quit, so the genuine phase quits after --wait seconds (default 120); quitting
#   too early only fails the install check that follows. The login item is not exercised
#   there and the run says so.
# Decisions that can be tested without a rehearsal live in scripts/rehearsal-lib.sh.
set -euo pipefail
cd "$(dirname "$0")/.."
root=$PWD
identity='Developer ID Application: Zena Labs LLC (9RM56HB5B4)'
keep=0; notarized=0; from=""; to=""; feed_url=""; genuine_wait=120
while [[ $# -gt 0 ]]; do
  case $1 in
    --keep) keep=1; shift ;;
    --notarized) notarized=1; from=$2; to=$3; shift 3 ;;
    --feed-url) feed_url=$2; shift 2 ;;
    --wait) genuine_wait=$2; shift 2 ;;
    *) echo 'Usage: scripts/rehearse-update.sh [--keep] | --notarized <app> <dmg> --feed-url <url> [--wait <seconds>]' >&2; exit 2 ;;
  esac
done
[[ $genuine_wait =~ ^[0-9]+$ ]] || { echo "--wait needs a number of seconds" >&2; exit 2; }
source scripts/rehearsal-lib.sh
say() { echo "== $*"; }
fail() {
  echo "REHEARSAL FAILED: $*" >&2
  # What Sparkle reported, for the diagnosis (rehearsal event log and Sparkle's own log).
  if [[ -n "${events:-}" && -f "$events" ]]; then sed 's/^/  event: /' "$events" >&2; fi
  if [[ -n "${started:-}" ]]; then
    log show --start "$started" --style compact --predicate 'subsystem == "org.sparkle-project.Sparkle"' 2>/dev/null \
      | tail -15 | sed 's/^/  sparkle: /' >&2 || true
  fi
  exit 1
}
plist() { /usr/libexec/PlistBuddy -c "Print :$1" "$2" 2>/dev/null || true; }

work=$(cd "$(mktemp -d "${TMPDIR:-/tmp}/skydive-voice-rehearsal.XXXXXX")" && pwd -P)
server_pid=""; app_pid=""; real_domain=""   # real_domain: backup | absent (only in --notarized)
restore_failed=0; login_registered=0
rehearsal_support="$HOME/Library/Application Support/Skydive Voice Rehearsal"
events="$rehearsal_support/rehearsal-events.log"
cleanup() {
  if [[ $login_registered == 1 ]]; then
    "$work/Applications/$name.app/Contents/MacOS/SkydiveVoice" --login-unregister >/dev/null 2>&1 || true
    status=$("$work/Applications/$name.app/Contents/MacOS/SkydiveVoice" --login-status 2>/dev/null || echo error)
    [[ $status == notRegistered || $status == notFound ]] \
      || echo "LOGIN ITEM LEFT ($status): remove Skydive Voice Rehearsal in System Settings > General > Login Items" >&2
  fi
  if [[ -n "$app_pid" ]]; then
    kill -TERM "$app_pid" 2>/dev/null || true
    for _ in $(seq 1 25); do kill -0 "$app_pid" 2>/dev/null || break; sleep 0.2; done
    kill -KILL "$app_pid" 2>/dev/null || true
  fi
  if [[ -n "$server_pid" ]]; then { kill "$server_pid"; wait "$server_pid"; } 2>/dev/null || true; fi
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
    -u "$work/Applications/"*.app >/dev/null 2>&1 || true
  # The backup of real preferences stays only when restoring it failed.
  if [[ $keep == 1 || $restore_failed == 1 ]]; then echo "Kept $work"; else rm -rf "$work"; fi
}
# Cleanup decides the result too: a restore of the real preferences that failed fails the
# run, whatever happened before (INS-12). The success line is printed only after cleanup.
finish() {
  local status=$?
  trap - EXIT
  cleanup
  [[ $restore_failed == 0 ]] || status=1
  exit $status
}
trap finish EXIT

port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
site="$work/site"; mkdir -p "$site" "$work/Applications"

if [[ $notarized == 0 ]]; then
  domain=com.zenalabs.SkydiveVoice.UpdateRehearsal
  name="Skydive Voice Rehearsal"
  base="http://127.0.0.1:$port"
  say "Build 1.0.0 (5) and 1.0.1 (6) rehearsal copies"
  for spec in "1.0.0 5" "1.0.1 6"; do
    set -- $spec
    info="$work/Info-$1.plist"
    cp Info.plist "$info"
    /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $domain" -c "Set :CFBundleName $name" \
      -c "Set :CFBundleDisplayName $name" -c "Set :CFBundleShortVersionString $1" -c "Set :CFBundleVersion $2" \
      -c "Set :SUFeedURL $base/appcast.xml" -c "Add :SUEnableAutomaticChecks bool true" \
      -c "Add :SUAutomaticallyUpdate bool true" -c "Add :SVUpdateRehearsal bool true" \
      -c "Add :NSAppTransportSecurity dict" -c "Add :NSAppTransportSecurity:NSAllowsLocalNetworking bool true" "$info"
    RELEASE=1 REHEARSAL=1 INFO_PLIST="$info" SIGN_IDENTITY="$identity" DSYM_DIR="$work/dSYMs" \
      APP_OUTPUT="$work/build-$1/$name.app" ./build.sh build > "$work/build-$1.log" 2>&1 \
      || { tail -30 "$work/build-$1.log"; fail "build $1"; }
  done
  from="$work/build-1.0.0/$name.app"
  say "Package, sign and tamper 1.0.1"
  to="$work/update.dmg"
  DMG_VOLUME="$name" scripts/make-dmg.sh "$work/build-1.0.1/$name.app" "$to"
  codesign --force --timestamp --sign "$identity" "$to"
else
  domain=com.zenalabs.SkydiveVoice
  name=$(basename "$from" .app)
  [[ -n "$feed_url" ]] || fail "--notarized needs --feed-url"
  pgrep -f "/Contents/MacOS/SkydiveVoice" >/dev/null && fail "quit every copy of Skydive Voice first"
  # Touch the real domain only with a verified backup, or when it verifiably does not exist
  # (backup_domain: the export must hold every key the domain has; Neon P2-2, INS-12).
  real_domain=$(backup_domain "$domain" "$work") \
    || { real_domain=""; fail "could not back up the $domain preferences, or tell that they do not exist; nothing was changed"; }
  base=${feed_url%/*}
fi

dmg_name="Skydive-Voice-update-$(plist CFBundleShortVersionString "$from/Contents/Info.plist")-to-next.dmg"
cp "$to" "$site/$dmg_name"
# The bad-signature case: the same valid disk image under another name, announced in a
# correctly signed feed with the signature of a different file, so the only defect Sparkle
# can find is the enclosure signature.
cp "$to" "$site/badsig-$dmg_name"
cp "$to" "$work/other.dmg"
python3 - "$work/other.dmg" <<'EOF'
import sys
path = sys.argv[1]
data = bytearray(open(path, 'rb').read())
data[len(data) // 2] ^= 0xFF
open(path, 'wb').write(data)
EOF
signed=$(scripts/sparkle-sign.sh "$site/$dmg_name")
signature=$(sed -n 's/.*sparkle:edSignature="\([^"]*\)".*/\1/p' <<< "$signed")
wrong=$(sed -n 's/.*sparkle:edSignature="\([^"]*\)".*/\1/p' <<< "$(scripts/sparkle-sign.sh "$work/other.dmg")")
[[ -n "$signature" && -n "$wrong" && "$signature" != "$wrong" ]] || fail "could not sign the update"
length=$(stat -f%z "$site/$dmg_name")
next_build=6
if [[ $notarized == 1 ]]; then
  mount=$(hdiutil attach -nobrowse -readonly "$to" | awk -F'\t' '/\/Volumes\// {print $NF}')
  next_build=$(plist CFBundleVersion "$mount/$name.app/Contents/Info.plist")
  next_version=$(plist CFBundleShortVersionString "$mount/$name.app/Contents/Info.plist")
  hdiutil detach "$mount" -quiet
else
  next_version=1.0.1
fi
for kind in genuine tampered; do
  file=$dmg_name; sig=$signature
  [[ $kind == tampered ]] && { file="badsig-$dmg_name"; sig=$wrong; }
  python3 scripts/appcast.py --version "$next_version" --build "$next_build" --url "$base/$file" --length "$length" \
    --signature "$sig" --output "$site/appcast-$kind.xml"
  scripts/sparkle-sign.sh "$site/appcast-$kind.xml" >/dev/null
  scripts/sparkle-sign.sh --verify "$site/appcast-$kind.xml" >/dev/null || fail "the $kind feed's own signature does not verify"
done
if [[ $notarized == 1 ]]; then
  echo "Upload these next to $feed_url before continuing:"
  echo "  $site/$dmg_name, $site/badsig-$dmg_name, appcast-tampered.xml then appcast-genuine.xml as appcast.xml"
  read -r -p "Press Return when appcast.xml is the TAMPERED feed... " _
else
  (cd "$site" && python3 -m http.server "$port" --bind 127.0.0.1 > "$work/server.log" 2>&1) &
  server_pid=$!
  sleep 1
fi

install_copy() {
  rm -rf "$work/Applications/$name.app"
  ditto "$from" "$work/Applications/$name.app"
  defaults delete "$domain" >/dev/null 2>&1 || true
  defaults write "$domain" setup.completed -bool true
  defaults write "$domain" welcomed -bool true
  defaults write "$domain" SUHasLaunchedBefore -bool true
  defaults write "$domain" SUEnableAutomaticChecks -bool true
  defaults write "$domain" SUAutomaticallyUpdate -bool true
  defaults write "$domain" SULastCheckTime -date "2020-01-01 00:00:00 +0000"
  defaults write "$domain" speed -float 1.35
  # Never a login item, never monitoring, never history from a rehearsal copy.
  defaults write "$domain" loginItem.offered -bool true
  defaults write "$domain" autoStart.enabled -bool false
  defaults write "$domain" history.enabled -bool false
  [[ $notarized == 1 ]] && defaults write "$domain" SUFeedURL "$feed_url"
  return 0
}
launch() {
  open -g "$work/Applications/$name.app"
  for _ in $(seq 1 50); do
    app_pid=$(pgrep -f "^$work/Applications/$name.app/Contents/MacOS/SkydiveVoice" | head -1 || true)
    [[ -n "$app_pid" ]] && return 0
    sleep 0.2
  done
  fail "the app did not start"
}
quit() {
  kill -TERM "$app_pid" 2>/dev/null || true
  for _ in $(seq 1 50); do kill -0 "$app_pid" 2>/dev/null || break; sleep 0.2; done
  kill -0 "$app_pid" 2>/dev/null && fail "the app did not quit on SIGTERM"
  app_pid=""
}
fetched() { grep -c "GET /$1 " "$work/server.log" 2>/dev/null || true; }
installed_build() { plist CFBundleVersion "$work/Applications/$name.app/Contents/Info.plist"; }
# The copy's Open at login state, from the copy itself (rehearsal builds only). A copy that
# was never registered reports notFound or notRegistered: both mean no login item.
login_status() {
  [[ $notarized == 0 ]] || { echo unchecked; return 0; }
  local status
  status=$("$work/Applications/$name.app/Contents/MacOS/SkydiveVoice" --login-status "$@" 2>/dev/null || echo error)
  case $status in notRegistered|notFound) echo none ;; *) echo "$status" ;; esac
}
# Waits for the first event-log line matching a pattern (rehearsal builds only), at most
# $2 seconds, and prints it. Returns non-zero if none came.
wait_event() {
  local pattern=$1 limit=$2 line
  for _ in $(seq 1 $((limit * 2))); do
    line=$(grep -E "$pattern" "$events" 2>/dev/null | head -1 || true)
    [[ -n "$line" ]] && { echo "$line"; return 0; }
    sleep 0.5
  done
  return 1
}

say "An update with a wrong signature must be rejected"
install_copy
start_build=$(installed_build)
[[ "$start_build" == "$(plist CFBundleVersion "$from/Contents/Info.plist")" ]] || fail "the starting copy did not install"
before=$(login_status)
[[ $before == none || $before == unchecked ]] || fail "the rehearsal copy starts with a login item ($before)"
started=$(date '+%Y-%m-%d %H:%M:%S')
if [[ $notarized == 0 ]]; then
  cp "$site/appcast-tampered.xml" "$site/appcast.xml"
  rm -f "$events"
fi
launch
phase_pid=$app_pid
if [[ $notarized == 0 ]]; then
  wait_event "^found $next_build\$" 120 >/dev/null || fail "1.0.0 found no update within 120 s"
  [[ "$(wait_event "^(downloaded|abort) " 120)" == "downloaded $next_build" ]] || fail "the update was not downloaded"
  [[ "$(fetched "badsig-$dmg_name")" -gt 0 ]] || fail "the download did not come from the test server"
fi
# Wait for the rejection itself, never a fixed time (Neon round 3): the copy's own event log
# (rehearsal builds), or Sparkle's unified log from this copy's process or from a Sparkle
# installer seen running from this copy's own bundle (INS-11). Another app's Sparkle never
# counts. An update made ready to install fails at once.
installers=()
seen=""
deadline=$((SECONDS + 180))
while (( SECONDS < deadline )); do
  for pid in $(installer_pids "$work/Applications/$name.app"); do
    [[ " ${installers[*]-} " == *" $pid "* ]] || installers+=("$pid")
  done
  if [[ $notarized == 0 ]]; then
    ! events_installable "$events" || fail "Sparkle was ready to install an update with a wrong signature"
    # Only an abort Sparkle put down to the (Ed)DSA signature counts (FINAL-06).
    seen=$(events_rejection "$events") || seen=""
  fi
  if [[ -z "$seen" ]]; then
    log show --start "$started" --style compact --predicate 'subsystem == "org.sparkle-project.Sparkle"' > "$work/sparkle.log" 2>/dev/null || true
    seen=$(rejection_in "$work/sparkle.log" "$phase_pid" ${installers[@]+"${installers[@]}"}) || seen=""
  fi
  [[ -n "$seen" ]] && break
  sleep 2
done
[[ -n "$seen" ]] || fail "no signature rejection attributable to this rehearsal copy within 180 s; nothing counts as passed"
quit
[[ $notarized == 1 ]] || ! events_installable "$events" || fail "Sparkle was ready to install the update with a wrong signature"
echo "ok: the update with a wrong signature was rejected: $seen"
# Both records, for the log: the copy's own event line (rehearsal builds) as well.
if [[ $notarized == 0 ]]; then
  echo "   its event: $(events_rejection "$events" || grep -m1 '^abort ' "$events" 2>/dev/null || echo 'no abort event')"
fi
sleep 3
[[ "$(installed_build)" == "$start_build" ]] || fail "an update with a wrong signature was installed"
echo "ok: still build $start_build"

say "Genuine update must install and keep preferences and an enabled login item"
if [[ $notarized == 1 ]]; then read -r -p "Press Return when appcast.xml is the GENUINE feed... " _; fi
install_copy
if [[ $notarized == 0 ]]; then
  login_registered=1
  before=$(login_status --login-register)
  # Only an enabled item can prove it survives (INS-11).
  [[ $before != requiresApproval ]] || fail "INCOMPLETE: macOS asks to approve the rehearsal login item; approve Skydive Voice Rehearsal in System Settings > General > Login Items, then run again"
  [[ $before == enabled ]] || fail "could not register the rehearsal copy's login item ($before)"
  echo "ok: rehearsal login item registered ($before)"
  cp "$site/appcast-genuine.xml" "$site/appcast.xml"
  rm -f "$events"
fi
launch
if [[ $notarized == 0 ]]; then
  wait_event "^found $next_build\$" 120 >/dev/null || fail "1.0.0 found no update within 120 s"
  # Quit only once Sparkle says quitting installs it (checked and staged), never on a timer.
  outcome=$(wait_event "^(abort|ready-on-quit) " 180) || fail "the genuine update was not ready to install within 180 s"
  [[ "$outcome" == "ready-on-quit $next_build" ]] || fail "the genuine update failed: $outcome"
  grep -q "^extracted $next_build\$" "$events" || fail "the genuine update was never extracted"
  [[ "$(fetched "$dmg_name")" -gt 0 ]] || fail "1.0.0 never fetched the genuine update"
  echo "ok: downloaded, verified, extracted and staged $next_build to install on quit"
else
  # No Sparkle event says the update is staged; the install check below fails closed.
  sleep "$genuine_wait"
fi
quit
for _ in $(seq 1 60); do [[ "$(installed_build)" == "$next_build" ]] && break; sleep 1; done
[[ "$(installed_build)" == "$next_build" ]] || fail "the update did not install after quitting (still $(installed_build))"
codesign --verify --deep --strict "$work/Applications/$name.app" || fail "the installed update fails its signature"
echo "ok: installed build $next_build on quit; signature valid"
launch
sleep 3
running=$(ps -o command= -p "$app_pid")
[[ "$running" == "$work/Applications/$name.app/Contents/MacOS/SkydiveVoice"* ]] || fail "the updated app did not open"
[[ "$(defaults read "$domain" speed 2>/dev/null)" == 1.35 && "$(defaults read "$domain" setup.completed)" == 1 \
   && "$(defaults read "$domain" loginItem.offered)" == 1 ]] || fail "preferences were not kept"
echo "ok: relaunched as $next_version ($next_build); speed, setup.completed and loginItem.offered kept"
quit
after=$(login_status)
if [[ $notarized == 0 ]]; then
  gate=$(login_gate "$before" "$after") && gate_status=0 || gate_status=$?
  [[ $gate_status != 2 ]] || fail "INCOMPLETE: the login item waits for approval in System Settings ($before -> $after); nothing was proven"
  [[ $gate_status == 0 ]] || fail "the enabled login item did not survive the update: $gate"
  echo "ok: the enabled login item survived the update ($before -> $after)"
  removed=$(login_status --login-unregister)
  [[ $removed == none ]] || fail "could not remove the rehearsal login item ($removed)"
  login_registered=0
  echo "ok: rehearsal login item removed"
else
  echo "not checked in --notarized mode: the login item (rehearsal builds only)"
fi
# The real preferences are back (or the rehearsal's own domain is gone) before PASS is said.
trap - EXIT
cleanup
[[ $restore_failed == 0 ]] || { echo "REHEARSAL FAILED: the real preferences could not be restored; see the message above" >&2; exit 1; }
say "PASS update rehearsal"
