#!/bin/bash
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
SCRIPT="$ROOT/contrib/unraid/ftpdropbox-offload.sh"

WORK=$(mktemp -d /tmp/offload-test.XXXXXX)
trap 'rm -rf "$WORK"' EXIT

export ALLOW_NONROOT=1
export SKIP_MOUNTPOINT_CHECK=1

# Helper to mock df usage percentage via shell function.
df() {
  if [[ -n "${FAKE_DF_STATE:-}" && -f "$FAKE_DF_STATE" ]]; then
    local pct size used
    read -r pct size used < "$FAKE_DF_STATE"
    case "$*" in
      *"--output=pcent"*) printf 'Use%%\n%s%%\n' "$pct"; return 0 ;;
      *"--output=size"*)  printf '1B-blocks\n%s\n' "$size"; return 0 ;;
      *"--output=used"*)  printf 'Used\n%s\n' "$used"; return 0 ;;
    esac
  fi
  command df "$@"
}
export -f df

NOW=$(date +%s)
NOW_FUTURE=$((NOW + 45 * 86400))
# Helper: create a date folder N days before NOW_FUTURE with a file.
make_day() {
  local base_hot=$1 days_ago=$2 fname=$3 content=$4 ref=${5:-$NOW_FUTURE}
  local d epoch
  epoch=$((ref - days_ago * 86400))
  d=$(date -u -d "@$epoch" +%Y-%m-%d)
  mkdir -p "$base_hot/sorted/$d/raw"
  printf '%s' "$content" > "$base_hot/sorted/$d/raw/$fname"
  touch -d "@$epoch" "$base_hot/sorted/$d/raw/$fname"
  printf '%s' "$d"
}

new_env() {
  CASE=$(mktemp -d "$WORK/case.XXXXXX")
  HOT="$CASE/hot"
  COLD="$CASE/cold"
  mkdir -p "$HOT/sorted" "$CASE/state"
  chmod 0700 "$CASE/state"
  DF_STATE="$CASE/df.state"
  echo "50 1000000000 500000000" > "$DF_STATE"
  LOG="$CASE/offload.log"
  LOCK="$CASE/state/offload.lock"
}

run_offload() {
  env \
    HOT_ROOT="$HOT" \
    COLD_ROOT="$COLD" \
    POOL_MOUNT="$HOT" \
    TG_JSON="$CASE/no-tg.json" \
    LOG="$LOG" \
    LOCK_FILE="$LOCK" \
    NOW_EPOCH="$NOW" \
    FAKE_DF_STATE="$DF_STATE" \
    "$@" \
    bash "$SCRIPT"
}

# 1. Idle skip: all folders <= 30d and NVMe < 80% -> never creates/touches COLD.
new_env
d_recent=$(make_day "$HOT" 5 "a.arw" "recent")
run_offload
[[ ! -e "$COLD" ]] || { echo "FAIL: idle run touched COLD" >&2; exit 1; }
[[ -f "$HOT/sorted/$d_recent/raw/a.arw" ]]
echo "PASS: idle skip when all folders <= 30d and NVMe < 80%"

# 2. Age offload > 30d copies, SHA-256 verifies, deletes hot copy.
new_env
d_old=$(make_day "$HOT" 45 "old.arw" "old-raw-bytes" "$NOW_FUTURE")
d_keep=$(make_day "$HOT" 10 "new.arw" "new-raw-bytes" "$NOW_FUTURE")
run_offload NOW_EPOCH="$NOW_FUTURE"
[[ ! -e "$HOT/sorted/$d_old" ]] || { echo "FAIL: old folder still on hot" >&2; exit 1; }
[[ -f "$COLD/sorted/$d_old/raw/old.arw" ]] || { echo "FAIL: old file missing on cold" >&2; exit 1; }
[[ "$(cat "$COLD/sorted/$d_old/raw/old.arw")" == "old-raw-bytes" ]]
[[ -f "$HOT/sorted/$d_keep/raw/new.arw" ]] || { echo "FAIL: recent folder was offloaded" >&2; exit 1; }
echo "PASS: age offload (>30d) verifies and removes hot copy while keeping recent dates"

# 3. Recent ctime with old YYYY-MM-DD folder name stays hot (ctime is current!).
new_env
d_rescan="2025-01-01"
mkdir -p "$HOT/sorted/$d_rescan/raw"
printf 'fresh-upload-old-exif' > "$HOT/sorted/$d_rescan/raw/scan.arw"
# Pass NOW_EPOCH = current real time so ctime is 0 days old while folder date is >365d old.
NOW_REAL=$(date +%s)
NOW_EPOCH="$NOW_REAL" run_offload NOW_EPOCH="$NOW_REAL"
[[ -f "$HOT/sorted/$d_rescan/raw/scan.arw" ]] || { echo "FAIL: freshly uploaded old-EXIF file was offloaded" >&2; exit 1; }
[[ ! -e "$COLD" ]] || { echo "FAIL: freshly uploaded old-EXIF triggered cold access" >&2; exit 1; }
echo "PASS: recent ctime keeps old-EXIF folder hot"

# 4. High-water >= 80% offloads oldest eligible folders (protecting < 3d floor).
new_env
NOW_REAL=$(date +%s)
# Use real NOW_EPOCH? Wait: find -printf '%C@' reads real kernel ctime (cannot be spoofed via touch).
# So set OFFLOAD_DAYS=100, OFFLOAD_MIN_DAYS=0 to test high-water selection purely with real ctime.
mkdir -p "$HOT/sorted/2026-12-01/raw" "$HOT/sorted/2026-12-10/raw" "$HOT/sorted/2026-12-25/raw"
printf 'oldest' > "$HOT/sorted/2026-12-01/raw/1.arw"
printf 'middle' > "$HOT/sorted/2026-12-10/raw/2.arw"
printf 'newest' > "$HOT/sorted/2026-12-25/raw/3.arw"
echo "85 1000000000 850000000" > "$DF_STATE"
# With MAX_FOLDERS=1 and OFFLOAD_MIN_DAYS=0, only the single oldest folder should move!
env \
  HOT_ROOT="$HOT" COLD_ROOT="$COLD" POOL_MOUNT="$HOT" \
  TG_JSON="$CASE/no-tg.json" LOG="$LOG" LOCK_FILE="$LOCK" \
  NOW_EPOCH="$NOW_REAL" FAKE_DF_STATE="$DF_STATE" \
  OFFLOAD_DAYS=365 OFFLOAD_MIN_DAYS=0 OFFLOAD_HIGH_WATER_PCT=80 OFFLOAD_LOW_WATER_PCT=72 MAX_FOLDERS=1 \
  bash "$SCRIPT"
[[ ! -e "$HOT/sorted/2026-12-01" ]] || { echo "FAIL: high-water did not offload oldest folder" >&2; exit 1; }
[[ -f "$COLD/sorted/2026-12-01/raw/1.arw" ]]
[[ -f "$HOT/sorted/2026-12-10/raw/2.arw" ]]
[[ -f "$HOT/sorted/2026-12-25/raw/3.arw" ]]
# And verify < MIN_DAYS floor is strictly protected when OFFLOAD_MIN_DAYS=3!
env \
  HOT_ROOT="$HOT" COLD_ROOT="$COLD" POOL_MOUNT="$HOT" \
  TG_JSON="$CASE/no-tg.json" LOG="$LOG" LOCK_FILE="$LOCK" \
  NOW_EPOCH="$NOW_REAL" FAKE_DF_STATE="$DF_STATE" \
  OFFLOAD_DAYS=365 OFFLOAD_MIN_DAYS=3 OFFLOAD_HIGH_WATER_PCT=80 OFFLOAD_LOW_WATER_PCT=72 \
  bash "$SCRIPT"
[[ -f "$HOT/sorted/2026-12-10/raw/2.arw" ]] || { echo "FAIL: min-days floor did not protect fresh ctime" >&2; exit 1; }
echo "PASS: high-water offloads oldest eligible folder and respects OFFLOAD_MIN_DAYS floor"

# 5. Collision with different bytes preserves BOTH via _offload_2 suffix without clobbering.
new_env
d_col="2020-01-01"
mkdir -p "$HOT/sorted/$d_col/raw" "$COLD/sorted/$d_col/raw"
printf 'hot-version-bytes' > "$HOT/sorted/$d_col/raw/dup.arw"
printf 'cold-different-bytes' > "$COLD/sorted/$d_col/raw/dup.arw"
# Real ctime is 0 days old, so trigger with OFFLOAD_DAYS=365 + OFFLOAD_MIN_DAYS=0 + high-water 85%
echo "85 1000000000 850000000" > "$DF_STATE"
env \
  HOT_ROOT="$HOT" COLD_ROOT="$COLD" POOL_MOUNT="$HOT" \
  TG_JSON="$CASE/no-tg.json" LOG="$LOG" LOCK_FILE="$LOCK" \
  NOW_EPOCH="$(date +%s)" FAKE_DF_STATE="$DF_STATE" \
  OFFLOAD_DAYS=365 OFFLOAD_MIN_DAYS=0 OFFLOAD_HIGH_WATER_PCT=80 OFFLOAD_LOW_WATER_PCT=72 \
  bash "$SCRIPT"
[[ ! -e "$HOT/sorted/$d_col" ]] || { echo "FAIL: collision folder not cleaned after verified suffix copy" >&2; exit 1; }
[[ "$(cat "$COLD/sorted/$d_col/raw/dup.arw")" == "cold-different-bytes" ]]
[[ "$(cat "$COLD/sorted/$d_col/raw/dup_offload_2.arw")" == "hot-version-bytes" ]]
echo "PASS: byte-different collision preserved both copies via _offload_2 suffix"

# 6. Unsafe symlink inside hot folder fails closed without deleting hot source.
new_env
d_sym="2020-02-02"
mkdir -p "$HOT/sorted/$d_sym/raw"
printf 'keep-me' > "$HOT/sorted/$d_sym/raw/real.arw"
ln -s /etc/passwd "$HOT/sorted/$d_sym/raw/badlink"
echo "85 1000000000 850000000" > "$DF_STATE"
if env \
  HOT_ROOT="$HOT" COLD_ROOT="$COLD" POOL_MOUNT="$HOT" \
  TG_JSON="$CASE/no-tg.json" LOG="$LOG" LOCK_FILE="$LOCK" \
  NOW_EPOCH="$(date +%s)" FAKE_DF_STATE="$DF_STATE" \
  OFFLOAD_DAYS=365 OFFLOAD_MIN_DAYS=0 OFFLOAD_HIGH_WATER_PCT=80 OFFLOAD_LOW_WATER_PCT=72 \
  bash "$SCRIPT"; then
  echo "FAIL: symlinked hot dir succeeded" >&2
  exit 1
fi
[[ -f "$HOT/sorted/$d_sym/raw/real.arw" ]] || { echo "FAIL: hot file deleted despite failure" >&2; exit 1; }
echo "PASS: symlink inside hot folder fails closed without deleting hot files"

# 7. Corrupted/mismatched rsync destination with failing collision copy fails closed.
new_env
d_bad="2020-03-03"
mkdir -p "$HOT/sorted/$d_bad/raw" "$COLD/sorted/$d_bad/raw"
printf 'good-hot-bytes' > "$HOT/sorted/$d_bad/raw/img.arw"
printf 'corrupt-cold-bytes' > "$COLD/sorted/$d_bad/raw/img.arw"
echo "85 1000000000 850000000" > "$DF_STATE"
# Fake sha256sum to force mismatch on alt_file verification too.
sha256sum() {
  if [[ "$*" == *"_offload_"* ]]; then
    echo "0000000000000000000000000000000000000000000000000000000000000000  fake"
    return 0
  fi
  command sha256sum "$@"
}
export -f sha256sum
if env \
  HOT_ROOT="$HOT" COLD_ROOT="$COLD" POOL_MOUNT="$HOT" \
  TG_JSON="$CASE/no-tg.json" LOG="$LOG" LOCK_FILE="$LOCK" \
  NOW_EPOCH="$(date +%s)" FAKE_DF_STATE="$DF_STATE" \
  OFFLOAD_DAYS=365 OFFLOAD_MIN_DAYS=0 OFFLOAD_HIGH_WATER_PCT=80 OFFLOAD_LOW_WATER_PCT=72 \
  bash "$SCRIPT"; then
  echo "FAIL: mismatched copy hash was accepted" >&2
  exit 1
fi
unset -f sha256sum
[[ -f "$HOT/sorted/$d_bad/raw/img.arw" ]] || { echo "FAIL: hot file deleted after hash mismatch" >&2; exit 1; }
grep -q 'hash mismatch' "$LOG"
echo "PASS: hash mismatch on destination fails closed without deleting hot source"

echo "All Unraid offload tests passed."
