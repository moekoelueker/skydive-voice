#!/bin/bash
# Decisions scripts/rehearse-update.sh makes, kept here so Tests/Release.swift can run each
# one against fixtures (saved log text, a fake `defaults` first in PATH). Sourced, never run.
# Works with /bin/bash 3.2 under set -euo pipefail.

REHEARSAL_LIB_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

# What Sparkle 2.9.6 logs when it rejects an update because of its EdDSA signature, and
# nothing else (FINAL-06). Its SUSignatureVerifier: "EdDSA signature does not match", "has an
# EdDSA signature, but it's invalid", "there is no EdDSA signature in the"; its SUUpdateValidator:
# "(Ed)DSA signature validation failed after using Apple code signing ..." (after the Developer ID
# fallback let the archive be unarchived) and "(Ed)DSA signature validation before unarchiving
# failed". Generic validation failures ("No suitable bundle is found", a corrupted Apple code
# signature, "The update will be rejected" alone) never count, and neither does a bare error
# code: Sparkle reports every validation failure as 3002 inside 4005 and never raises 3001.
REJECTION_PATTERN="EdDSA signature does not match|has an EdDSA signature, but it's invalid|there is no EdDSA signature in the|\(Ed\)DSA signature validation failed|\(Ed\)DSA signature validation before unarchiving failed"

# events_rejection <event log>: the rehearsal copy's own record (rehearsal builds, Updates.swift)
# of Sparkle aborting the update because of its signature. Updates.describe writes an abort as
# "abort <domain> <code>[ < <domain> <code>]..." and ends it with " signature" only when a level
# of the chain is SUSignatureError 3001, or SUValidationError 3002 whose own description names
# the (Ed)DSA signature. Prints that line; returns 1 when there is none (FINAL-06).
events_rejection() {
  local line
  line=$(grep -E '^abort [^ ]+ -?[0-9]+( < [^ ]+ -?[0-9]+)* signature$' "$1" 2>/dev/null | head -1 || true)
  [[ -n "$line" ]] || return 1
  echo "$line"
}

# events_installable <event log>: Sparkle was about to install the update, now or on quit.
# Never allowed for an update with a wrong signature, before or after the copy quits. An
# "extracted" line is: Sparkle 2.9.6 reports it once its installer took the update, before it
# unarchives or validates anything, and with SUVerifyUpdateBeforeExtraction a disk image whose
# EdDSA signature fails but whose Developer ID team matches is unarchived and then rejected.
events_installable() {
  grep -qE '^(will-install|ready-on-quit) ' "$1" 2>/dev/null
}

# rejection_in <log file> <app pid> [<installer pid>...]
# Prints the first signature rejection that this rehearsal's own processes logged: the
# rehearsal copy's app process (SkydiveVoice[<pid>:) or a Sparkle installer (Autoupdate)
# the rehearsal saw running from the copy's own bundle. A line from any other process,
# another app's Sparkle included, never counts (INS-11). Returns 1 when there is none.
rejection_in() {
  local log=$1 app=$2 procs line pid
  shift 2
  [[ $app =~ ^[0-9]+$ ]] || return 1
  procs="(^|[[:space:]])SkydiveVoice\\[$app:"
  for pid in "$@"; do
    [[ $pid =~ ^[0-9]+$ ]] && procs+="|(^|[[:space:]])Autoupdate\\[$pid:"
  done
  line=$(grep -E "$procs" "$log" 2>/dev/null | grep -E "$REJECTION_PATTERN" | head -1 || true)
  [[ -n "$line" ]] || return 1
  echo "$line"
}

# installer_pids <app bundle>: Sparkle installers running from that bundle's own framework.
installer_pids() {
  pgrep -f "^$1/Contents/Frameworks/Sparkle.framework/Versions/B/Autoupdate" 2>/dev/null || true
}

# login_gate <before> <after>: the enabled-login-item check (INS-11). "ok" when the item was
# enabled before the update and is still enabled after it. "incomplete" (status 2) when
# macOS still waits for approval in System Settings, so nothing was proven. Anything else
# failed (status 1).
login_gate() {
  if [[ $1 == enabled && $2 == enabled ]]; then echo ok; return 0; fi
  if [[ $1 == requiresApproval || $2 == requiresApproval ]]; then echo incomplete; return 2; fi
  echo "failed ($1 -> $2)"
  return 1
}

# backup_domain <domain> <folder>: before the notarized rehearsal touches the real
# preferences. Prints "backup" once <folder>/real-domain.plist is a verified copy of the
# domain (every top-level key defaults read shows), or "absent" when defaults says the
# domain does not exist. Anything else (a domain that cannot be read, an empty dump, an
# export missing keys) returns 1 and changes nothing. defaults read runs once, its status
# and its words are checked separately, never through a pipe (INS-12, Neon round 3).
backup_domain() {
  local domain=$1 folder=$2 dump status keys
  dump=$(defaults read "$domain" 2>&1) && status=0 || status=$?
  if [[ $status == 0 ]]; then
    keys=$(grep -cE '^    [^ })]' <<< "$dump" || true)
    [[ $keys =~ ^[0-9]+$ ]] && (( keys > 0 )) || return 1
    defaults export "$domain" "$folder/real-domain.plist" || return 1
    plutil -lint -s "$folder/real-domain.plist" || return 1
    python3 "$REHEARSAL_LIB_DIR/check-backup.py" "$folder/real-domain.plist" "$keys" || return 1
    echo backup
  elif [[ $dump == *"does not exist"* ]]; then
    echo absent
  else
    return 1
  fi
}

# restore_domain <domain> <folder> <backup|absent|"">: after the notarized rehearsal. Puts the
# backup back, or removes what the rehearsal wrote to a domain that did not exist. Returns 1
# when that did not work, so the caller fails the run and keeps the backup (INS-12).
restore_domain() {
  local domain=$1 folder=$2 state=$3 dump status
  case $state in
    backup)
      defaults delete "$domain" >/dev/null 2>&1 || true
      defaults import "$domain" "$folder/real-domain.plist" || return 1
      ;;
    absent)
      defaults delete "$domain" >/dev/null 2>&1 || true
      dump=$(defaults read "$domain" 2>&1) && status=0 || status=$?
      [[ $status != 0 && $dump == *"does not exist"* ]] || return 1
      ;;
  esac
  return 0
}

# start_server <port> <folder> <log>: Python's http.server on 127.0.0.1 only, started directly
# (not in a subshell), so `server_pid` is Python itself and stop_server stops exactly it (U39).
# Returns 1 if it did not start.
start_server() {
  server_pid=""
  python3 -m http.server "$1" --bind 127.0.0.1 --directory "$2" > "$3" 2>&1 &
  server_pid=$!
  server_port=$1
  local i
  for i in $(seq 1 50); do
    if curl -s -o /dev/null --max-time 1 "http://127.0.0.1:$1/"; then return 0; fi
    kill -0 "$server_pid" 2>/dev/null || return 1
    sleep 0.1
  done
  return 1
}

# server_running <port>: a Python http.server with exactly this port and binding runs. Matches
# the whole "http.server <port> --bind 127.0.0.1" command, never a substring of another port.
server_running() {
  [[ $1 =~ ^[0-9]+$ ]] || return 1
  pgrep -f "http\.server $1 --bind 127\.0\.0\.1( |$)" >/dev/null 2>&1
}

# stop_server <pid> <port>: stops that process, waits for it, and fails if a server for that
# port is still running.
stop_server() {
  local pid=$1 port=$2 i
  if [[ $pid =~ ^[0-9]+$ ]]; then
    kill "$pid" 2>/dev/null || true
    for i in $(seq 1 50); do kill -0 "$pid" 2>/dev/null || break; sleep 0.1; done
    kill -9 "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  fi
  ! server_running "$port"
}

# plist_set <plist> <key> <type> <value>: Set, or Add when the key is missing (Info.plist
# already carries some of the keys a rehearsal copy changes).
plist_set() {
  /usr/libexec/PlistBuddy -c "Set :$2 $4" "$1" 2>/dev/null || /usr/libexec/PlistBuddy -c "Add :$2 $3 $4" "$1"
}
