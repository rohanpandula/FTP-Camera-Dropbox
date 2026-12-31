#!/bin/bash
# Integration checks for a disposable Linux test machine with GNU tools and real rsync.
set -euo pipefail
script=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/contrib/unraid/ftpdropbox-backup.sh
[[ -d /mnt/user0/Media ]] || { echo "Missing test array mount in VM" >&2; exit 2; }
[[ $EUID == 0 ]] || { echo "Run in a disposable Linux VM as root" >&2; exit 2; }
type -P rsync >/dev/null
tmp=$(mktemp -d /tmp/backup-integration.XXXXXX)
trap 'rm -rf -- "$tmp"' EXIT
new_case() {
  local dir
  dir=$(mktemp -d "$tmp/case.XXXXXX")
  export SRC="$dir/in" DEST="$dir/out" STAMP="$dir/state/backup.stamp" LOG="$dir/log"
  export LOCK="$dir/lock" TG_JSON="$dir/missing.json" BACKUP_IF_STALE=0 STALE_SECONDS=86400
  FROM="$SRC/sorted"
  TO="$DEST/sorted"
  mkdir -p "$FROM" "$SRC/quarantine" "$dir/state"
  chmod 0700 "$dir/state"
}

# Only the mount check and failure triggers are simulated. The production script
# chooses the real rsync flags and paths. No real credentials are available.
mountpoint() { return 0; }
find() {
  if [[ ${INJECT:-} == scan_error ]]; then return 1; fi
  command find "$@"
}
rsync() {
  local pid trial
  if [[ ${INJECT:-} == interrupt ]]; then
    # Interrupt a real sender only after the receiver has opened its temp file.
    command rsync --bwlimit=64 "$@" &
    pid=$!
    for ((trial=0; trial<200; trial++)); do
      if compgen -G "$TO/.large.raw.*" >/dev/null; then
        kill -TERM "$pid" || return 98
        wait "$pid" || :
        touch "$SRC.interrupted"
        return 20
      fi
      sleep 0.01
    done
    kill -TERM "$pid" 2>/dev/null || :
    wait "$pid" || :
    return 98
  fi
  command rsync "$@" || return $?
  if [[ ${INJECT:-} == *disconnect && ! -d "$DEST.paused" ]]; then
    command mv -- "$DEST" "$DEST.paused" && mkdir -- "$DEST" || return 98
  fi
  if [[ ${INJECT:-} == late && ! -e "$FROM/late.raw" ]]; then
    printf 'late\0bytes' > "$FROM/late.raw"
    # A completion-based checkpoint would mask this change.
    sleep 1
  fi
}
mv() {
  if [[ ${INJECT:-} == stamp && ${!#} == "$STAMP" ]]; then return 1; fi
  command mv "$@"
}
export -f mountpoint find rsync mv
export FROM TO
backup() {
  INJECT=${1:-} SKIP_IF_UNCHANGED=${2:-0} bash "$script"
}

quarantine() {
  new_case
  mkdir -p "$SRC/quarantine/_dupes" "$SRC/quarantine/_trash"
  printf 'skip' > "$SRC/quarantine/_dupes/x"
  printf 'skip' > "$SRC/quarantine/_trash/x"
  printf 'old' > "$SRC/quarantine/a"
  backup
  printf 'new' > "$SRC/quarantine/a"
  touch -r "$DEST/quarantine/a" "$SRC/quarantine/a"
  backup '' 1
  cmp "$SRC/quarantine/a" "$DEST/quarantine/a"
  [[ ! -e "$DEST/quarantine/_dupes" && ! -e "$DEST/quarantine/_trash" ]]
}
late() {
  new_case
  printf 'first' > "$FROM/first.raw"
  backup late
  cmp "$FROM/first.raw" "$TO/first.raw"
  [[ ! -e "$TO/late.raw" ]]
  backup '' 1
  cmp "$FROM/late.raw" "$TO/late.raw"
  [[ $(stat -c %Y "$STAMP") -lt $(cat "$STAMP") ]]
}
same() {
  new_case
  printf 'AAAA' > "$FROM/a.raw"
  backup
  printf 'BBBB' > "$FROM/a.raw"
  touch -r "$TO/a.raw" "$FROM/a.raw"
  backup '' 1
  cmp "$FROM/a.raw" "$TO/a.raw"
  rm -- "$FROM/a.raw"
  backup
  [[ $(cat "$TO/a.raw") == BBBB ]]
}
interrupt() {
  new_case
  printf 'prior' > "$FROM/large.raw"
  backup
  before=$(stat -c '%i:%y' "$STAMP")
  saved=$(cat "$STAMP")
  dd if=/dev/zero of="$FROM/large.raw" bs=1024 count=1024 status=none
  if backup interrupt; then echo 'unexpected success' >&2; return 1; fi
  [[ -f "$SRC.interrupted" && $(cat "$TO/large.raw") == prior ]]
  [[ $(stat -c '%i:%y' "$STAMP") == "$before" && $(cat "$STAMP") == "$saved" ]]
  backup '' 1
  cmp "$FROM/large.raw" "$TO/large.raw"
}
scan() {
  new_case
  printf 'first' > "$FROM/a.raw"
  sleep 2
  backup
  before=$(stat -c '%i:%y' "$STAMP")
  backup '' 1
  grep -q 'skipped array wakeup' "$LOG"
  [[ $(stat -c '%i:%y' "$STAMP") == "$before" ]]
  rm -- "$TO/a.raw"
  backup scan_error 1
  cmp "$FROM/a.raw" "$TO/a.raw"
}
legacy() {
  new_case
  printf 'older than legacy stamp' > "$FROM/pre-upgrade.raw"
  sleep 1
  date +%s > "$STAMP"
  touch -d "@$(cat "$STAMP")" "$STAMP"
  chmod 0600 "$STAMP"
  backup '' 1
  cmp "$FROM/pre-upgrade.raw" "$TO/pre-upgrade.raw"
}

failed_commit() {
  local cause=$1 before
  new_case
  printf 'prior' > "$FROM/current.raw"
  if [[ $cause == idle_disconnect ]]; then sleep 2; fi
  backup
  before=$(stat -c '%i:%y' "$STAMP")
  if [[ $cause != idle_disconnect ]]; then
    printf 'fresh' > "$FROM/current.raw"
    touch -r "$TO/current.raw" "$FROM/current.raw"
  fi
  if backup "$cause"; then echo "missed $cause failure" >&2; return 1; fi
  [[ $(stat -c '%i:%y' "$STAMP") == "$before" ]]
  [[ $(grep -c 'files transferred:' "$LOG") == 1 ]]
  [[ -d "$STAMP.incomplete" ]]
  backup '' 1
  [[ ! -e "$STAMP.incomplete" ]]
  cmp "$FROM/current.raw" "$TO/current.raw"
}
disconnect() { failed_commit disconnect; }
idle_disconnect() { failed_commit idle_disconnect; }
stamp() { failed_commit stamp; }

ran=0
for scenario in late same interrupt scan legacy disconnect idle_disconnect stamp quarantine; do
  if [[ ${1:-all} == all || $1 == "$scenario" ]]; then
    ran=1
    "$scenario"
    echo "PASS: $scenario"
  fi
done
(( ran )) || { echo "Unknown scenario" >&2; exit 2; }
