#!/bin/bash
# Run only inside the disposable Linux sorter test environment.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
script="$root/contrib/unraid/ftpdropbox-offload.sh"
work=$(mktemp -d /tmp/offload-preview.XXXXXX)
trap 'rm -rf -- "$work"' EXIT
export ALLOW_NONROOT=1 SKIP_MOUNTPOINT_CHECK=1
export NOW_EPOCH=$(( $(date +%s) + 70 * 86400 ))
unset DRY_RUN
day=$(date -u +%F)
failures=0

# These files have no open users. BusyBox lsof ignores the +D selector.
lsof() { return 1; }
export -f lsof
# Any attempt at delivery would create a local sentinel.
curl() { printf 'sent\n' >> "$CHECK_SENT"; return 1; }
export -f curl
trial() {
    local label=$1 mode=$2 expectation=$3 rc=0
    shift 3
    local c hot cold src log lock output
    c=$(mktemp -d "$work/case.XXXXXX")
    hot="$c/hot"
    cold="$c/cold"
    src="$hot/sorted/$day/raw/one.nef"
    log="$c/log"
    lock="$c/state/offload.lock"
    output="$c/console"
    mkdir -p "${src%/*}" "$c/state"
    chmod 700 "$c/state"
    printf original > "$src"
    printf 'log before\n' > "$log"
    printf 'lock before\n' > "$lock"
    if [[ "$expectation" == idle ]]; then
        mv "${src%/*}" "$c/outside"
    fi
    (
        export HOT_ROOT="$hot" COLD_ROOT="$cold" POOL_MOUNT="$hot" LOG="$log" LOCK_FILE="$lock"
        export TG_JSON="$c/absent" CHECK_SENT="$c/sent" COLD_INDEX="$c/cold-index.json"
        if [[ "$mode" != unset ]]; then export DRY_RUN="$mode"; fi
        bash "$script" "$@" > "$output" 2>&1
    ) || rc=$?
    local observed=unchanged good=1
    if [[ -e "$cold" || -e "$c/cold-index.json" ]]; then observed=copied; fi
    if [[ "$expectation" != idle && ! -f "$src" ]]; then observed=removed; fi
    case "$expectation" in
        live) [[ $rc == 0 && ! -e "$src" && $(cat "$cold/sorted/$day/raw/one.nef") == original ]] || good=0 ;;
        preview) [[ $rc == 0 ]] && grep -Fq "would offload $day" "$output" || good=0 ;;
        idle) [[ $rc == 0 ]] && grep -Fq "folders=0" "$output" || good=0 ;;
        usage) [[ $rc == 0 ]] && grep -Fq 'Usage' "$output" || good=0 ;;
        reject) [[ $rc == 2 && -s "$output" ]] || good=0 ;;
        *) exit 2 ;;
    esac
    if [[ "$expectation" != live ]]; then
        [[ "$observed" == unchanged && ! -e "$c/sent" ]] || good=0
        [[ $(cat "$log") == "log before" && $(cat "$lock") == "lock before" ]] || good=0
        if [[ "$expectation" != idle ]]; then
            [[ -f "$src" && $(cat "$src") == original ]] || good=0
        fi
    fi
    if (( good == 0 )); then
        echo "FAIL: $label expected=$expectation rc=$rc source=$observed"
        failures=$((failures+1))
    else
        echo "PASS: $label ($expectation)"
    fi
}
trial 'argument' unset preview --dry-run
trial 'argument overrides default environment' 0 preview --dry-run
trial 'both previews' 1 preview --dry-run
trial 'boolean setting' true preview
trial 'uppercase boolean' TRUE preview
trial 'legacy setting' 1 preview
trial 'empty pool' 1 idle
trial 'help' unset usage --help
trial 'typo' unset reject --dryrun
trial 'unknown arguments' unset reject --dry-run extra
trial 'empty setting' '' reject
trial 'space in setting' '1 ' reject
trial 'unrecognized setting' maybe reject
trial 'misplaced assignment' unset reject DRY_RUN=1
trial 'numeric setting outside the domain' 2 reject
trial 'scheduled invocation' unset live
trial 'explicit live value' 0 live
(( failures == 0 ))
