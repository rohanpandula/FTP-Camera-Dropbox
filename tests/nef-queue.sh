#!/bin/bash
# Linux + GNU coreutils. No cameras, host paths, pending jobs or network.
# shellcheck disable=SC2329,SC1090  # named test cases and isolated definitions
set -eu
cd "$(dirname "$0")/.."
root=$(mktemp -d)
trap 'rm -rf -- "$root"' EXIT
export INCOMING="$root/in" SORTED="$root/sorted" QUARANTINE="$root/quarantine"
export LOCK_ROOT="$root/private" NEF_QUEUE="$root/render" TG_CONFIG="$root/unused"
export PANEL_CONFIG="$root/config.json"
# Only load definitions, never the startup traps, watcher or notification worker.
source <(sed '/^trap shutdown SIGTERM SIGINT/,$d' sort.sh)
prepare_data_roots
prepare_lock_directory "$QUEUE_DIR" queue
rel=2026-02-03/raw
base='Frame 01.NEF'
mkdir -p "$SORTED/$rel"
raw="$SORTED/$rel/$base"
target="$NEF_QUEUE/$rel/$base"
seed() { printf 'II*\0original bytes' >"$raw"; }
submit() { queue_nef_for_render "$raw" "$rel" "$base"; }
accepted() {
    [[ -f "$target" && ! -L "$target" && ! "$raw" -ef "$target" ]]
    [[ $(stat -c %h -- "$target") == 1 && $(stat -c %h -- "$raw") == 1 ]]
    cmp -s -- "$raw" "$target"
}
retry() { if declare -F reconcile_nef_queue >/dev/null; then reconcile_nef_queue; else prune_nef_queue; fi; }

disabled() {
    printf '{"features":{"nef_render_queue":false}}' >"$PANEL_CONFIG"
    submit
    [[ ! -e "$target" ]]
}

independent() {
    submit
    accepted
    printf 'edit' >"$target"
    cmp -s "$raw" <(printf 'II*\0original bytes')
}

replay() {
    submit
    accepted
    local id
    id=$(path_identity "$target")
    submit
    retry
    retry
    [[ $(path_identity "$target") == "$id" ]]
    accepted
}

two_dates() {
    submit
    local first=$target
    rel=2026-02-04/raw
    raw="$SORTED/$rel/$base"
    target="$NEF_QUEUE/$rel/$base"
    mkdir -p "$SORTED/$rel"
    printf 'second' >"$raw"
    submit
    accepted
    cmp -s "$first" <(printf 'II*\0original bytes')
}

interrupt() {
    cp() { printf 'partial' >"${!#}"; return 1; }
    submit
    unset -f cp
    [[ ! -e "$target" && -f "$raw" ]]
    retry
    retry
    accepted
}

corrupt_copy() {
    cp() { command cp "$@" && printf 'bad' >"${!#}"; }
    submit
    unset -f cp
    [[ ! -e "$target" ]]
    retry
    accepted
}

changed_during_copy() {
    cp() { command cp "$@" && printf 'changed' >"$raw"; }
    submit
    unset -f cp
    retry
    [[ ! -e "$target" && $(cat "$raw") == changed ]]
}

existing() {
    mkdir -p "$(dirname "$target")"
    printf 'previous' >"$target"
    submit
    retry
    [[ $(cat "$target") == previous ]]
}

late_writer() {
    mv() {
        if [[ "${!#}" == "./$base" || "${!#}" == "$target" ]]; then
            printf 'arrived' >"$target"
        fi
        command mv "$@"
    }
    submit
    unset -f mv
    [[ $(cat "$target") == arrived ]]
}

unsafe_parent() {
    mkdir "$NEF_QUEUE" "$root/elsewhere"
    ln -s "$root/elsewhere" "$NEF_QUEUE/2026-02-03"
    submit
    [[ ! -e "$root/elsewhere/raw/$base" ]]
}

legacy_link() {
    mkdir -p "$(dirname "$target")"
    ln "$raw" "$target"
    submit
    retry
    [[ "$target" -ef "$raw" ]]
    compgen -G "$QUEUE_DIR/.nef-job.*" >/dev/null
}

overlap() {
    NEF_QUEUE="$SORTED/nested"
    submit
    [[ ! -e "$NEF_QUEUE" ]]
}

swapped_stage() {
    mkdir "$root/foreign"
    printf 'preserve' >"$root/foreign/payload"
    cp() {
        local dir
        dir=$(find . -maxdepth 1 -type d -name '.nef-copy.*')
        command mv "$dir" .moved
        ln -s "$root/foreign" "$dir"
        return 1
    }
    submit
    unset -f cp
    [[ $(cat "$root/foreign/payload") == preserve && ! -e "$target" ]]
    retry
    accepted
}

reconnect() {
    cp() { return 1; }
    submit
    unset -f cp
    printf '{"features":{"nef_render_queue":false}}' >"$PANEL_CONFIG"
    retry
    [[ ! -e "$target" ]]
    rm "$PANEL_CONFIG"
    retry
    accepted
    ! compgen -G "$QUEUE_DIR/.nef-job.*" >/dev/null
}

unacknowledged() {
    submit
    # Force all time filters to match, simulating a long outage.
    find() {
        local -a args=()
        while (( $# )); do
            if [[ $1 == -ctime ]]; then shift 2; else args+=("$1"); shift; fi
        done
        command find "${args[@]}"
    }
    retry
    unset -f find
    accepted
}

count=0
fail=0
for scenario in disabled independent replay two_dates interrupt corrupt_copy changed_during_copy existing late_writer unsafe_parent legacy_link overlap swapped_stage reconnect unacknowledged; do
    set +e
    (
        set -e
        # Unique private files per case, including retry records.
        QUEUE_DIR="$LOCK_ROOT/$scenario"
        prepare_lock_directory "$QUEUE_DIR" queue
        NEF_QUEUE="$root/render-$scenario"
        PANEL_CONFIG="$root/$scenario.json"
        raw="$SORTED/$rel/$scenario.NEF"
        base="$scenario.NEF"
        [[ "$scenario" != independent ]] || { base='A photo.NEF'; raw="$SORTED/$rel/$base"; }
        target="$NEF_QUEUE/$rel/$base"
        seed
        "$scenario"
    )
    rc=$?
    set -e
    count=$((count+1))
    if (( rc )); then echo "FAIL $scenario"; fail=$((fail+1)); else echo "PASS $scenario"; fi
done
echo "$count scenarios, $fail failures"
exit "$fail"
