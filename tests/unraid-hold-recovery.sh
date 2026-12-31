#!/bin/bash
# Reproduce a real interrupted retirement with generated files, then rescue the hidden original.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
offload="$root/contrib/unraid/ftpdropbox-offload.sh"
rescue="$root/contrib/unraid/ftpdropbox-rescue.py"
grep -q '\.offload-hold' "$offload" || { echo "Requires the offload hold implementation" >&2; exit 2; }
work=$(mktemp -d /tmp/held-roll.XXXXXX)
trap 'rm -rf -- "$work"' EXIT
export ALLOW_NONROOT=1 SKIP_MOUNTPOINT_CHECK=1
export NOW_EPOCH=$(( $(date +%s) + 50 * 86400 ))
day=$(date -u +%F)
export HOT_ROOT="$work/hot" COLD_ROOT="$work/cold" POOL_MOUNT="$work/hot"
export LOCK_FILE="$work/state/offload.lock" LOG="$work/log"
export TG_JSON="$work/no-config" COLD_INDEX="$HOT_ROOT/.panel/cold-index.json"
dir="$HOT_ROOT/sorted/$day/raw"
cold="$COLD_ROOT/sorted/$day/raw"
src="$dir/sunrise.nef"
held="$dir/.offload-hold/sunrise.nef"
mkdir -p "$dir" "$cold" "$work/state" "$work/rescue"
chmod 0700 "$work/state"
printf 'neg-001' > "$src"
printf 'prior-A' > "$cold/sunrise.nef"

# Stop the offload immediately after the rename into the private holding folder.
# Bash invokes this exported function from the child offload process.
# shellcheck disable=SC2329
python3() {
    if [[ ${1:-} != -I || ${2:-} != - || ${3:-} != "$BREAK_HERE" ]]; then
        command python3 "$@"
        return
    fi
    shift 2
    command python3 -I -c '
import sys,os
move=os.rename
def stop(*a,**kw):
    move(*a,**kw)
    os._exit(72)
os.rename=stop
exec(sys.stdin.read())
' "$@"
}
export -f python3
export BREAK_HERE="$src"
if bash "$offload"; then echo "FAIL: interruption reported success";exit 1;fi
unset -f python3
[[ ! -e "$src" && $(cat "$held") == neg-001 && $(cat "$cold/sunrise_offload_2.nef") == neg-001 ]]
echo 'PASS: interrupted claim preserved the original and a separate collision copy'
printf 'neg-002' > "$src"
if bash "$offload"; then echo "FAIL: resumed without review";exit 1;fi
grep -q 'interrupted .offload-hold' "$LOG"
echo 'PASS: retry stopped with a different public upload at the old path'
[[ -e "$rescue" ]] || { echo 'FAIL: no recovery command for the retained original'; exit 1; }
args=("$HOT_ROOT" "$day" --cold-root "$COLD_ROOT")
preview=$(python3 "$rescue" inspect "${args[@]}")
[[ $(jq -r '.files[0].public.comparison' <<<"$preview") == different ]]
[[ $(jq -r '.files[0].cold[] | select(.comparison == "same-bytes") | .path' <<<"$preview") == raw/sunrise_offload_2.nef ]]
echo 'PASS: inspection distinguished the new upload and found the matching suffix'
id=$(jq -r .id <<<"$preview")
zip="$work/rescue/held.zip"
printf 'neg-003' > "$src"
if python3 "$rescue" save "${args[@]}" --expect "$id" --output "$zip" 2>/dev/null; then exit 1; fi
[[ ! -e $zip ]]
echo 'PASS: another change required a fresh inspection'
id=$(python3 "$rescue" inspect "${args[@]}" | jq -r .id)
result=$(python3 "$rescue" save "${args[@]}" --expect "$id" --output "$zip")
[[ $(jq -r .state <<<"$result") == saved ]]
python3 "$rescue" verify "$zip" | jq -e '.state == "verified"' >/dev/null
python3 - "$zip" <<'PY'
import sys,zipfile
with zipfile.ZipFile(sys.argv[1])as z:
    assert z.read("photos/000001/sunrise.nef")==b"neg-001"
    assert len(z.namelist())==2 and z.testzip() is None
PY
echo 'PASS: independent ZIP reader recovered only the original RAW'
result=$(python3 "$rescue" save "${args[@]}" --expect "$id" --output "$zip")
[[ $(jq -r .state <<<"$result") == already-saved ]]
[[ $(cat "$src") == neg-003 && $(cat "$held") == neg-001 && $(cat "$cold/sunrise.nef") == prior-A ]]
[[ $(cat "$cold/sunrise_offload_2.nef") == neg-001 ]]
if bash "$offload"; then exit 1;fi
echo 'PASS: repeated save rechecked the archive and retained all four paths and the hold'
