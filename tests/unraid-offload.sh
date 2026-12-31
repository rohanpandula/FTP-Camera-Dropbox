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
  export COLD_INDEX="$HOT/.panel/cold-index.json"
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
ln -s "$HOT/sorted/$d_sym/raw/real.arw" "$HOT/sorted/$d_sym/raw/badlink"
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
# shellcheck disable=SC2329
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

# Change the first verified file while hashing a later file in the same folder.
for side in hot cold collision; do
  new_env
  d_late=$(make_day "$HOT" 45 "a.arw" "original")
  make_day "$HOT" 45 "b.arw" "another" >/dev/null
  folder="sorted/$d_late/raw"
  case "$side" in
    hot) target="$HOT/$folder/a.arw" ;;
    cold) target="$COLD/$folder/a.arw" ;;
    collision)
      mkdir -p "$COLD/$folder"
      printf 'unrelated' > "$COLD/$folder/a.arw"
      target="$COLD/$folder/a_offload_2.arw"
      ;;
  esac
  # shellcheck disable=SC2329
  sha256sum() {
    if [[ ${!#} == "$LATE_TRIGGER" ]]; then
      printf 'replaced' > "$LATE_TARGET.next"
      mv -- "$LATE_TARGET.next" "$LATE_TARGET"
    fi
    command sha256sum "$@"
  }
  export -f sha256sum
  if run_offload NOW_EPOCH="$NOW_FUTURE" LATE_TRIGGER="$HOT/$folder/b.arw" LATE_TARGET="$target"; then
    echo "FAIL: verified $side replacement was ignored" >&2
    exit 1
  fi
  unset -f sha256sum
  grep -q 'verified pair changed during preflight' "$LOG"
  [[ $(cat "$target") == replaced && -f "$HOT/$folder/a.arw" && -f "$HOT/$folder/b.arw" ]]
  [[ "$side" == hot || $(cat "$HOT/$folder/a.arw") == original ]]
  echo "PASS: late $side replacement leaves both hot files in place"
done

new_env
d_partial=$(make_day "$HOT" 45 "a.arw" "original")
# shellcheck disable=SC2329
find() {
  if [[ ${!#} == -print0 && "$1" == "$PARTIAL_DIR" ]]; then
    command find "$@"
    return 1
  fi
  command find "$@"
}
export -f find
if run_offload NOW_EPOCH="$NOW_FUTURE" PARTIAL_DIR="$HOT/sorted/$d_partial"; then
  echo "FAIL: incomplete file listing allowed deletion" >&2
  exit 1
fi
unset -f find
grep -q 'incomplete file listing' "$LOG"
[[ $(cat "$HOT/sorted/$d_partial/raw/a.arw") == original ]]
echo "PASS: a failed enumeration preserves the hot source"

# Fail with a partial date stream before the first transfer.
new_env
d_partial=$(make_day "$HOT" 45 "a.arw" "original")
# shellcheck disable=SC2329
find() {
  command find "$@"
  if [[ "$1" == "$HOT_ROOT/sorted" ]]; then return 1; fi
}
export -f find
if run_offload NOW_EPOCH="$NOW_FUTURE"; then
  echo "FAIL: incomplete date scan accepted" >&2
  exit 1
fi
unset -f find
grep -q 'incomplete date listing' "$LOG"
[[ ! -e "$COLD" && -f "$HOT/sorted/$d_partial/raw/a.arw" ]]
echo "PASS: incomplete date listing prevents transfers"

# Inject a failure at the actual rename or unlink with a Python wrapper.
# This keeps the production code free of test-only callbacks.
# shellcheck disable=SC2329
python3() {
  if [[ $1 != -I || ${3:-} != "$PROBE_FILE" ]]; then
    command python3 "$@"
    return
  fi
  shift 2
  command python3 -I -c '
import errno, os, sys
src, dst = sys.argv[1:3]
mode = os.environ["PROBE"]
rename, unlink = os.rename, os.unlink
def replace(path):
    with open(path + ".new", "wb") as out:
        out.write(b"replaced")
    os.replace(path + ".new", path)
def inject_rename(*args, **kwargs):
    if mode == "swap":
        replace(src)
    rename(*args, **kwargs)
    if mode == "interrupt":
        os._exit(77)
    if mode == "disconnect":
        os.rename = rename
        rename(dst, dst + ".offline")
    if mode == "conflict":
        replace(src)
        replace(dst)
    if mode in ("break", "cold_break"):
        claimed = os.path.join(os.path.dirname(src), ".offload-hold", os.path.basename(src))
        try:
            os.open(dst if mode == "cold_break" else claimed, os.O_WRONLY | os.O_NONBLOCK)
        except BlockingIOError as e:
            assert e.errno == errno.EAGAIN
def inject_unlink(*args, **kwargs):
    if mode == "reuse":
        replace(src)
    unlink(*args, **kwargs)
os.rename, os.unlink = inject_rename, inject_unlink
if mode in ("writer", "cold_writer"):
    writer = open(dst if mode == "cold_writer" else src, "ab")
if mode == "no_lease":
    import fcntl
    del fcntl.F_SETLEASE
exec(sys.stdin.read())
' "$@"
}
export -f python3
for probe in swap writer cold_writer break cold_break no_lease disconnect conflict interrupt reuse; do
  new_env
  d_claim=$(make_day "$HOT" 45 "a.arw" "original")
  folder="sorted/$d_claim/raw"
  src="$HOT/$folder/a.arw"
  dst="$COLD/$folder/a.arw"
  held="$HOT/$folder/.offload-hold/a.arw"
  if run_offload NOW_EPOCH="$NOW_FUTURE" PROBE="$probe" PROBE_FILE="$src"; then
    echo "FAIL: $probe was ignored at retirement" >&2
    exit 1
  fi
  grep -q 'HOLD' "$LOG"
  case "$probe" in
    swap|reuse)
      [[ $(cat "$src") == replaced && $(cat "$dst") == original && ! -e "$held" ]]
      ;;
    writer|cold_writer|break|cold_break|no_lease)
      [[ $(cat "$src") == original && $(cat "$dst") == original && ! -e "$held" ]]
      case "$probe" in
        break) grep -q 'source writer requested access' "$LOG" ;;
        cold_break) grep -q 'destination writer requested access' "$LOG" ;;
        cold_writer) grep -q 'cannot lease destination' "$LOG" ;;
        writer|no_lease) grep -q 'cannot lease source' "$LOG" ;;
      esac
      ;;
    disconnect)
      [[ $(cat "$src") == original && $(cat "$dst.offline") == original && ! -e "$held" ]]
      ;;
    conflict|interrupt)
      [[ $(cat "$held") == original ]]
      if [[ $probe == conflict ]]; then
        [[ $(cat "$src") == replaced ]]
        grep -q 'inspect retained claim' "$LOG"
      fi
      if run_offload NOW_EPOCH="$NOW"; then
        echo "FAIL: interrupted claim was processed on retry" >&2
        exit 1
      fi
      grep -q 'interrupted .offload-hold' "$LOG"
      [[ $(cat "$held") == original && ! -e "$COLD/$folder/.offload-hold" ]]
      ;;
  esac
  echo "PASS: $probe at final claim preserves all recoverable copies"
done
unset -f python3

# Retry a failed claim after a collision without allocating another suffix.
new_env
d_retry=$(make_day "$HOT" 45 "a.arw" "original")
folder="sorted/$d_retry/raw"
mkdir -p "$COLD/$folder"
printf 'unrelated' > "$COLD/$folder/a.arw"
printf 'original' > "$COLD/$folder/a_offload_2.arw"
for _ in 1 2; do
  run_offload NOW_EPOCH="$NOW_FUTURE"
  [[ ! -e "$HOT/sorted/$d_retry" && ! -e "$COLD/$folder/a_offload_3.arw" ]]
  [[ $(cat "$COLD/$folder/a.arw") == unrelated && $(cat "$COLD/$folder/a_offload_2.arw") == original ]]
done
echo "PASS: two clean runs preserve both copies without making another suffix"

new_env
d_peer=$(make_day "$HOT" 45 "a.arw" "original")
make_day "$HOT" 45 "a_offload_2.arw" "original" >/dev/null
folder="sorted/$d_peer/raw"
mkdir -p "$COLD/$folder"
printf 'unrelated' > "$COLD/$folder/a.arw"
run_offload NOW_EPOCH="$NOW_FUTURE"
[[ ! -e "$HOT/sorted/$d_peer" && $(cat "$COLD/$folder/a.arw") == unrelated ]]
[[ $(cat "$COLD/$folder/a_offload_2.arw") == original && $(cat "$COLD/$folder/a_offload_3.arw") == original ]]
echo "PASS: a real source named like a collision suffix always gets its own destination"

# The backup uses the same state directory by default.
new_env
day=$(make_day "$HOT" 45 "hold.arw" "photo")
(
  exec 7<"$CASE/state"
  flock -n 7
  run_offload NOW_EPOCH="$NOW_FUTURE"
)
grep -q 'SKIP offload' "$LOG"
[[ ! -e "$COLD" && -f "$HOT/sorted/$day/raw/hold.arw" ]]
run_offload NOW_EPOCH="$NOW_FUTURE"
[[ ! -e "$HOT/sorted/$day" && $(cat "$COLD/sorted/$day/raw/hold.arw") == photo ]]
echo "PASS: backup lock protects the source until a clean retry"

echo "All Unraid offload tests passed."
