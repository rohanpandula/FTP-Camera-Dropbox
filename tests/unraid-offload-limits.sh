#!/bin/bash
# Isolated Linux test. Only generated inputs and a synthetic pool gauge.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
app="$root/contrib/unraid/ftpdropbox-offload.sh"
work=$(mktemp -d /tmp/limit-test.XXXXXX)
trap 'rm -rf -- "$work"' EXIT
export ALLOW_NONROOT=1 SKIP_MOUNTPOINT_CHECK=1
lsof() { return 1; }
df() {
    case "$*" in
        *"--output=pcent"*) printf 'Use%%\n%s%%\n' "$PCT" ;;
        *"--output=size"*) printf '1B-blocks\n1000000000\n' ;;
        *"--output=used"*) printf 'Used\n%s0000000\n' "$PCT" ;;
        *) command df "$@" ;;
    esac
}
export -f lsof df
failures=0
trial() {
    local label=$1 age=$2 pct=$3 total=$4 count=$5 status=$6 rc=0
    shift 6
    local c hot cold i day actual=0
    c=$(mktemp -d "$work/roll.XXXXXX")
    hot="$c/hot"; cold="$c/cold"
    mkdir -p "$c/state"; chmod 700 "$c/state"
    for ((i=1; i<=total; i++)); do
        day=$(date -u -d "$i days ago" +%F)
        mkdir -p "$hot/sorted/$day/raw"
        printf 'test-%d' "$i" > "$hot/sorted/$day/raw/photo.nef"
    done
    env PCT="$pct" HOT_ROOT="$hot" COLD_ROOT="$cold" POOL_MOUNT="$hot" LOG="$c/log" \
        LOCK_FILE="$c/state/job" TG_JSON="$c/absent" COLD_INDEX="$c/index" \
        NOW_EPOCH=$(( $(date +%s) + age*86400 + 60 )) "$@" bash "$app" > "$c/console" 2>&1 || rc=$?
    for ((i=1; i<=total; i++)); do
        day=$(date -u -d "$i days ago" +%F)
        path="sorted/$day/raw/photo.nef"
        if [[ -e "$cold/$path" ]]; then
            [[ ! -e "$hot/$path" && $(cat "$cold/$path") == "test-$i" ]]
            actual=$((actual+1))
        else
            [[ $(cat "$hot/$path") == "test-$i" ]]
        fi
    done
    if (( status == rc && actual == count )) && ! grep -qE 'value too great|arithmetic syntax' "$c/console"; then
        echo "PASS: $label ($actual moved)"
    else
        echo "FAIL: $label rc=$rc moved=$actual expected rc=$status moved=$count"
        failures=$((failures+1))
    fi
}
trial 'zero-padded age is thirty days' 26 50 1 0 0 OFFLOAD_DAYS=030
trial 'decimal age still moves eligible folders' 31 50 1 1 0 OFFLOAD_DAYS=030
trial 'minimum age is always honored' 2 50 1 0 0 OFFLOAD_DAYS=1 OFFLOAD_MIN_DAYS=3
trial 'default minimum is respected under pressure' 2 91 1 0 0 OFFLOAD_DAYS=0
trial 'padded minimum is ten days' 9 91 1 0 0 OFFLOAD_MIN_DAYS=010
trial 'water mark is decimal' 10 70 1 0 0 OFFLOAD_HIGH_WATER_PCT=075 OFFLOAD_LOW_WATER_PCT=50
trial 'zero padded low and high' 12 91 1 1 0 OFFLOAD_HIGH_WATER_PCT=080 OFFLOAD_LOW_WATER_PCT=072
trial 'eight-folder limit protects the ninth folder' 60 50 9 8 0 MAX_FOLDERS=08
trial 'one-folder cap stays in force across both passes' 50 90 2 1 0 MAX_FOLDERS=01
trial 'overflowing folder cap cannot become unlimited' 60 50 1 0 2 MAX_FOLDERS=18446744073709551616
trial 'overflowing age cannot become zero' 60 50 1 0 2 OFFLOAD_DAYS=18446744073709551616
trial 'invalid clock exits before the scan' 50 50 1 0 2 NOW_EPOCH=unknown
trial 'overflowing clock stops before retirement' 50 50 1 0 2 NOW_EPOCH=9223372036854775808
trial 'equal water marks are invalid' 50 50 1 0 2 OFFLOAD_LOW_WATER_PCT=080 OFFLOAD_HIGH_WATER_PCT=80
trial 'negative values remain invalid' 50 50 1 0 2 MAX_FOLDERS=-1
trial 'ordinary scheduled run' 60 50 1 1 0
(( failures == 0 ))
