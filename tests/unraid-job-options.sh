#!/bin/bash
# Run inside the isolated Linux sorter test environment only.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
fixture="$root/tests/fixtures/healthcheck"
[[ $EUID == 0 && -x "$fixture/docker" && -x "$fixture/curl" && -d /mnt/user0/Media ]] || exit 2
work=$(mktemp -d /tmp/job-options.XXXXXX)
trap 'rm -rf -- "$work"' EXIT
export PATH="$fixture:$PATH"
mountpoint() { return 0; }
export -f mountpoint
failures=0
trial() {
    local kind=$1 expected=$2 setting=$3 c original action=0 status=0 success=1
    shift 3
    c=$(mktemp -d "$work/test.XXXXXX")
    export SRC="$c/source" DEST="$c/backup" STATE="$c/state/health.state"
    export STAMP="$c/state/backup.stamp" LOG="$c/events.log" INCOMING="$c/incoming"
    export CAMERA_INCOMING="$c/incoming" BACKUP_STAMP="$STAMP" TG_JSON="$c/local.json"
    export FAKE_CURL_LOG="$c/curl.log" REQUIRE_FRAMEIO=1
    mkdir -p "$SRC/sorted" "$SRC/quarantine" "$INCOMING" "$c/state"
    chmod 0700 "$c/state"
    printf 'generated' > "$SRC/sorted/new.raw"
    printf 'fixture' > "$INCOMING/camera.raw"
    touch -d '1 hour ago' "$INCOMING/camera.raw"
    original=$(stat -c '%u:%g:%a' "$INCOMING/camera.raw")
    printf '{"bot_token":"fixture","chat_id":1}\n' > "$TG_JSON"
    chmod 0600 "$TG_JSON"
    if [[ $kind == healthcheck ]]; then
        date +%s > "$STAMP"
        chmod 0600 "$STAMP"
    fi
    unset DRY_RUN
    if [[ "$setting" != unset ]]; then export DRY_RUN="$setting"; fi
    bash "$root/contrib/unraid/ftpdropbox-$kind.sh" "$@" > "$c/console" 2>&1 || status=$?
    if [[ -e "$DEST" || -e "$LOG" || -e "$FAKE_CURL_LOG" || -e "$STATE" ||
          "$(stat -c '%u:%g:%a' "$INCOMING/camera.raw")" != "$original" ]]; then
        action=1
    fi
    case "$expected" in
        live) [[ $status == 0 && $action == 1 ]] || success=0 ;;
        help) [[ $status == 0 && $action == 0 ]] && grep -q Usage "$c/console" || success=0 ;;
        reject) [[ $status == 2 && $action == 0 && -s "$c/console" ]] || success=0 ;;
        *) exit 2 ;;
    esac
    if (( success == 0 )); then
        echo "FAIL: $kind $expected setting=$setting args=$* rc=$status acted=$action"
        failures=$((failures+1))
    else
        echo "PASS: $kind $expected setting=$setting args=$*"
    fi
}

for job in backup healthcheck fixperms; do
    trial "$job" help unset --help
    trial "$job" reject unset --dry-run
    trial "$job" reject unset --help extra
    trial "$job" reject 1
    trial "$job" reject true
    trial "$job" reject ''
    trial "$job" live unset
    trial "$job" live 0
done
(( failures == 0 ))
