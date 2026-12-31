#!/bin/bash
# Linux VM only. Real fsync except for the named injected failure.
set -euo pipefail
app=$(cd "$(dirname "$0")/.." && pwd)/contrib/unraid/ftpdropbox-offload.sh
work=$(mktemp -d /tmp/offload-sync.XXXXXX)
trap 'rm -rf -- "$work"' EXIT
export ALLOW_NONROOT=1 SKIP_MOUNTPOINT_CHECK=1
export NOW_EPOCH=$(( $(date +%s) + 50 * 86400 ))
day=$(date -u +%F)
rel="sorted/$day/raw"
failures=0

# Wrap only the isolated Python programs emitted by this shell script.
python3() {
    if [[ ${1:-} != -I || ${2:-} != - ]]; then
        command python3 "$@"
        return
    fi
    shift 2
    command python3 -I -c '
import os, sys, errno
mode = os.environ["FAIL_AT"]
base = os.environ["COLD_ROOT"]
trace = os.environ["TRACE"]
fsync, rename = os.fsync, os.rename
def event(item):
    with open(trace,"a") as out:
        out.write(item+"\n")
def sync(fd):
    name = os.readlink(f"/proc/self/fd/{fd}")
    event("flush "+name)
    leaf = os.path.basename(name)
    parent = os.path.dirname(base)
    if ((mode == "first" and leaf == "a.nef")
            or (mode == "last" and leaf == "b.nef")
            or (mode == "directory" and leaf == "raw")
            or (mode == "sorted" and leaf == "sorted")
            or (mode == "nested" and name == os.path.dirname(os.path.dirname(parent)))
            or (mode == "root" and name == base)
            or (mode == "parent" and name == parent)
            or (mode == "collision" and leaf == "a_offload_2.nef")
            or (mode == "reuse" and leaf == "a.nef")):
        raise OSError(errno.EIO,"synthetic delayed I/O error")
    if mode == "interrupt" and leaf == "b.nef":
        os._exit(71)
    fsync(fd)
    if mode in ("edit","replace") and leaf == "b.nef":
        if mode == "edit":
            with open(name,"wb") as out: out.write(b"otherB")
        else:
            with open(name+".new","wb") as out: out.write(b"otherB")
            os.replace(name+".new",name)
def claim(*args, **kwargs):
    event("claim")
    return rename(*args, **kwargs)
os.fsync,os.rename = sync,claim
exec(sys.stdin.read())
' "$@"
}
export -f python3

trial() {
    local mode=$1 rc=0 okay=1 c
    c=$(mktemp -d "$work/test.XXXXXX")
    export HOT_ROOT="$c/hot" COLD_ROOT="$c/cold" TRACE="$c/trace" FAIL_AT="$mode"
    export POOL_MOUNT="$HOT_ROOT" TG_JSON="$c/absent" COLD_INDEX="$c/cold-index.json"
    export LOCK_FILE="$c/state/lock" LOG="$c/log"
    if [[ "$mode" == nested ]]; then COLD_ROOT="$c/new parent/deeper/cold"; fi
    local from="$HOT_ROOT/$rel" to="$COLD_ROOT/$rel"
    mkdir -p "$from" "$c/state"
    chmod 0700 "$c/state"
    printf 'data-A' > "$from/a.nef"
    printf 'data-B' > "$from/b.nef"
    : > "$TRACE"
    case "$mode" in
        collision) mkdir -p "$to"; printf 'olderA' > "$to/a.nef" ;;
        reuse) mkdir -p "$to"; cp "$from/a.nef" "$to/a.nef" ;;
    esac
    bash "$app" > "$c/console" 2>&1 || rc=$?
    if [[ $mode == normal ]]; then
        [[ $rc == 0 && ! -e $from ]] || okay=0
        printf '%s\n' "flush $to/a.nef" "flush $to/b.nef" "flush $to" \
            "flush $COLD_ROOT/sorted/$day" "flush $COLD_ROOT/sorted" \
            "flush $COLD_ROOT" "flush $c" "claim" "claim" > "$c/sequence"
        cmp -s "$TRACE" "$c/sequence" || okay=0
    else
        [[ $rc == 1 && -f "$from/a.nef" && -f "$from/b.nef" ]] || okay=0
        if grep -q '^claim' "$TRACE" || grep -q 'OFFLOADED' "$LOG" || [[ -e $COLD_INDEX ]]; then okay=0; fi
        if (( okay == 1 )); then
            [[ $(cat "$from/a.nef") == data-A && $(cat "$from/b.nef") == data-B ]] || okay=0
            FAIL_AT=retry bash "$app" >> "$c/console" 2>&1 || okay=0
        fi
    fi
    if (( okay == 1 )); then
        [[ ! -e $from && -e $COLD_INDEX ]] || okay=0
        if [[ "$mode" == collision ]]; then
            [[ $(cat "$to/a.nef") == olderA && $(cat "$to/a_offload_2.nef") == data-A ]] || okay=0
        else
            [[ $(cat "$to/a.nef") == data-A ]] || okay=0
        fi
        if [[ "$mode" == edit || "$mode" == replace ]]; then
            [[ $(cat "$to/b.nef") == otherB && $(cat "$to/b_offload_2.nef") == data-B ]] || okay=0
        else
            [[ $(cat "$to/b.nef") == data-B ]] || okay=0
        fi
    fi
    if (( okay == 0 )); then
        echo "FAIL: $mode first_rc=$rc claims=$(grep -c '^claim' "$TRACE" || true) syncs=$(grep -c '^flush' "$TRACE" || true)"
        tail -3 "$LOG" || true
        failures=$((failures+1))
    else
        echo "PASS: $mode verified both camera files after cold sync and any retry"
    fi
}
# Invalid configuration must return promptly without publishing anything.
c=$(mktemp -d "$work/relative.XXXXXX")
mkdir -p "$c/hot/$rel" "$c/state"
chmod 0700 "$c/state"
printf 'retained' > "$c/hot/$rel/a.nef"
rc=0
env HOT_ROOT="$c/hot" COLD_ROOT="not-created" POOL_MOUNT="$c/hot" LOG="$c/log" \
    LOCK_FILE="$c/state/job" TG_JSON="$c/none" COLD_INDEX="$c/index" FAIL_AT=normal TRACE="$c/trace" \
    timeout 2 bash "$app" > "$c/out" 2>&1 || rc=$?
if [[ $rc == 1 && "$(cat "$c/hot/$rel/a.nef")" == retained && ! -e "$c/index" && ! -e not-created ]]; then
    echo "PASS: relative destination refused before moving any files"
else
    echo "FAIL: invalid destination returned $rc"
    failures=$((failures+1))
fi
for mode in first last directory sorted root parent nested collision reuse interrupt edit replace normal; do
    trial "$mode"
done
(( failures == 0 ))
