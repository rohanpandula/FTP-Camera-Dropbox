#!/bin/bash
# Verified space- and age-aware NVMe -> parity array offload for FTPDropbox.
# Moves sorted/YYYY-MM-DD/ folders from HOT_ROOT (single-drive NVMe) into
# COLD_ROOT (/mnt/user0/FTPDropbox on the parity array) while preserving the
# unified //Tower/FTPDropbox SMB share path forever.
#
# Spin-up friendly: checks only NVMe before ever touching /mnt/user0. When no
# folder exceeds OFFLOAD_DAYS (by min(folder_date_age, newest_ctime_age)) and
# NVMe usage is below OFFLOAD_HIGH_WATER_PCT, exits silently without waking HDDs.
set -uo pipefail

HOT_ROOT="${HOT_ROOT:-/mnt/nvmenetworkstorage/FTPDropbox}"
COLD_ROOT="${COLD_ROOT:-/mnt/user0/FTPDropbox}"
POOL_MOUNT="${POOL_MOUNT:-/mnt/nvmenetworkstorage}"
OFFLOAD_DAYS="${OFFLOAD_DAYS:-30}"
OFFLOAD_MIN_DAYS="${OFFLOAD_MIN_DAYS:-3}"
OFFLOAD_HIGH_WATER_PCT="${OFFLOAD_HIGH_WATER_PCT:-80}"
OFFLOAD_LOW_WATER_PCT="${OFFLOAD_LOW_WATER_PCT:-72}"
MAX_FOLDERS="${MAX_FOLDERS:-0}"
DRY_RUN="${DRY_RUN:-0}"
COLD_INDEX="${COLD_INDEX:-$HOT_ROOT/.panel/cold-index.json}"
TG_JSON="${TG_JSON:-/mnt/user/appdata/camera-sorter/telegram.json}"
LOG="${LOG:-/var/log/ftpdropbox-offload.log}"
LOCK_FILE="${LOCK_FILE:-/mnt/user/appdata/ftpdropbox-health/offload.lock}"
NOW_EPOCH="${NOW_EPOCH:-$(date +%s)}"
ALLOW_NONROOT="${ALLOW_NONROOT:-0}"
SKIP_MOUNTPOINT_CHECK="${SKIP_MOUNTPOINT_CHECK:-0}"

log() {
  local line="[$(date '+%F %T')] $*"
  echo "$line" >> "$LOG"
  if [[ "$DRY_RUN" == 1 ]]; then
    echo "$line"
  fi
}

tg() {
  local text=$1 token chat response
  [[ -f "$TG_JSON" ]] || return 1
  if command -v jq >/dev/null 2>&1; then
    token=$(jq -er '.bot_token | select(type == "string" and length > 0)' "$TG_JSON" 2>/dev/null || true)
    chat=$(jq -er '.chat_id | if type == "number" then tostring elif type == "string" and length > 0 then . else empty end' "$TG_JSON" 2>/dev/null || true)
  else
    token=$(sed -n 's/.*"bot_token"[^"]*"\([^"]*\)".*/\1/p' "$TG_JSON" 2>/dev/null)
    chat=$(sed -n 's/.*"chat_id"[^"]*"\([^"]*\)".*/\1/p' "$TG_JSON" 2>/dev/null)
  fi
  [[ -n "$token" && -n "$chat" ]] || return 1
  response=$(curl -fsS -m 15 -X POST "https://api.telegram.org/bot${token}/sendMessage" \
    --data-urlencode "chat_id=${chat}" --data-urlencode "text=${text}" 2>/dev/null) || return 1
  if command -v jq >/dev/null 2>&1; then
    jq -e '.ok == true' >/dev/null 2>&1 <<< "$response"
  else
    grep -Eq '"ok"[[:space:]]*:[[:space:]]*true' <<< "$response"
  fi
}

safe_existing_dir() {
  local path=$1 canonical
  [[ "$path" == /* && "$path" != / && -d "$path" && ! -L "$path" ]] || return 1
  canonical=$(realpath -e -- "$path" 2>/dev/null) || return 1
  [[ "$canonical" == "$path" ]]
}

pool_used_pct() {
  df --output=pcent "$POOL_MOUNT" 2>/dev/null | tail -n 1 | tr -dc '0-9'
}

pool_size_bytes() {
  df --output=size --block-size=1 "$POOL_MOUNT" 2>/dev/null | tail -n 1 | tr -dc '0-9'
}

pool_used_bytes() {
  df --output=used --block-size=1 "$POOL_MOUNT" 2>/dev/null | tail -n 1 | tr -dc '0-9'
}

folder_size_bytes() {
  local dir=$1 kb
  kb=$(du -sk -- "$dir" 2>/dev/null | awk '{print $1}')
  if [[ "$kb" =~ ^[0-9]+$ ]]; then
    echo $((kb * 1024))
  else
    echo 0
  fi
}

date_to_epoch() {
  local d=$1
  date -u -d "${d} 00:00:00" +%s 2>/dev/null || return 1
}

newest_file_ctime() {
  local dir=$1
  find "$dir" -type f -printf '%C@\n' 2>/dev/null | awk '
    BEGIN { max = -1 }
    {
      v = $1 + 0
      if (v > max) max = v
    }
    END {
      if (max >= 0) printf "%.0f\n", max
    }
  '
}

dir_is_busy() {
  local dir=$1
  if command -v lsof >/dev/null 2>&1; then
    lsof +D "$dir" >/dev/null 2>&1 && return 0
    return 1
  fi
  if command -v fuser >/dev/null 2>&1; then
    local hit=0
    while IFS= read -r -d '' f; do
      if fuser -s -- "$f" 2>/dev/null; then
        hit=1
        break
      fi
    done < <(find "$dir" -type f -print0 2>/dev/null)
    (( hit == 1 )) && return 0
  fi
  return 1
}

human_bytes() {
  local b=${1:-0}
  awk -v b="$b" 'BEGIN {
    if (b >= 1073741824) printf "%.1f GB", b / 1073741824;
    else if (b >= 1048576) printf "%.1f MB", b / 1048576;
    else if (b >= 1024) printf "%.1f KB", b / 1024;
    else printf "%d B", b;
  }'
}

validate_config() {
  for pair in \
    "OFFLOAD_DAYS:$OFFLOAD_DAYS" \
    "OFFLOAD_MIN_DAYS:$OFFLOAD_MIN_DAYS" \
    "OFFLOAD_HIGH_WATER_PCT:$OFFLOAD_HIGH_WATER_PCT" \
    "OFFLOAD_LOW_WATER_PCT:$OFFLOAD_LOW_WATER_PCT" \
    "MAX_FOLDERS:$MAX_FOLDERS"; do
    local k=${pair%%:*} v=${pair#*:}
    if ! [[ "$v" =~ ^[0-9]+$ ]]; then
      echo "ftpdropbox-offload: $k must be a non-negative integer" >&2
      exit 2
    fi
  done
  if (( OFFLOAD_LOW_WATER_PCT >= OFFLOAD_HIGH_WATER_PCT || OFFLOAD_HIGH_WATER_PCT > 100 )); then
    echo "ftpdropbox-offload: require 0 <= OFFLOAD_LOW_WATER_PCT < OFFLOAD_HIGH_WATER_PCT <= 100" >&2
    exit 2
  fi
}

prepare_lock() {
  local lock_dir=${LOCK_FILE%/*}
  if [[ ! -d "$lock_dir" ]]; then
    install -d -m 0700 -- "$lock_dir" || exit 1
  fi
  [[ -d "$lock_dir" && ! -L "$lock_dir" ]] || { log "FAILED: unsafe lock dir $lock_dir"; exit 1; }
  [[ ! -L "$LOCK_FILE" ]] || { log "FAILED: lock file is symlink $LOCK_FILE"; exit 1; }
  exec 9>"$LOCK_FILE" || { log "FAILED: cannot open lock $LOCK_FILE"; exit 1; }
  flock -n 9 || exit 0
}

ensure_cold_sorted() {
  local canonical
  [[ "$COLD_ROOT" == /* && "$COLD_ROOT" != / ]] || return 1
  canonical=$(realpath -m -- "$COLD_ROOT" 2>/dev/null) || return 1
  [[ "$canonical" == "$COLD_ROOT" ]] || return 1
  if [[ ! -e "$COLD_ROOT" ]]; then
    if [[ "$ALLOW_NONROOT" == 1 ]]; then
      install -d -m 0775 -- "$COLD_ROOT" || return 1
    else
      install -d -m 0775 -o 99 -g 100 -- "$COLD_ROOT" || return 1
    fi
  fi
  safe_existing_dir "$COLD_ROOT" || return 1
  local cold_sorted="$COLD_ROOT/sorted"
  if [[ ! -e "$cold_sorted" ]]; then
    if [[ "$ALLOW_NONROOT" == 1 ]]; then
      install -d -m 0775 -- "$cold_sorted" || return 1
    else
      install -d -m 0775 -o 99 -g 100 -- "$cold_sorted" || return 1
    fi
  fi
  safe_existing_dir "$cold_sorted"
}

update_cold_index() {
  command -v python3 >/dev/null 2>&1 || return 0
  local cold_sorted="$COLD_ROOT/sorted"
  [[ -d "$cold_sorted" && ! -L "$cold_sorted" ]] || return 0
  local idx_dir=${COLD_INDEX%/*}
  if [[ ! -d "$idx_dir" ]]; then
    if [[ "$ALLOW_NONROOT" == 1 ]]; then
      install -d -m 0775 -- "$idx_dir" || return 1
    else
      install -d -m 0775 -o 99 -g 100 -- "$idx_dir" || return 1
    fi
  fi
  python3 - "$cold_sorted" "$COLD_INDEX" "$ALLOW_NONROOT" <<'PY' || log "WARNING: cold-index update failed"
import json, os, re, sys
cold_sorted, idx_path, allow_nonroot = sys.argv[1], sys.argv[2], sys.argv[3]
data = {}
date_re = re.compile(r"20[0-9]{2}-[0-9]{2}-[0-9]{2}")
cats = ("raw", "jpg", "heif", "video")
with os.scandir(cold_sorted) as it:
    for d in it:
        if not date_re.fullmatch(d.name) or not d.is_dir(follow_symlinks=False):
            continue
        for cat in cats:
            folder = os.path.join(d.path, cat)
            if not os.path.isdir(folder) or os.path.islink(folder):
                continue
            try:
                with os.scandir(folder) as fit:
                    for f in fit:
                        if f.name.startswith(".") or not f.is_file(follow_symlinks=False):
                            continue
                        try:
                            st = f.stat(follow_symlinks=False)
                        except OSError:
                            continue
                        if st.st_size > 0:
                            data[f"{d.name}/{cat}/{f.name}"] = [st.st_size, st.st_mtime_ns, st.st_ctime_ns]
            except OSError:
                continue
tmp = f"{idx_path}.tmp.{os.getpid()}"
with open(tmp, "w", encoding="utf-8") as fh:
    json.dump(data, fh, separators=(",", ":"))
os.chmod(tmp, 0o644)
if allow_nonroot != "1":
    try:
        os.chown(tmp, 99, 100)
    except OSError:
        pass
os.replace(tmp, idx_path)
PY
}

find_alt_dest() {
  local dir=$1 base=$2 stem ext n candidate
  if [[ "$base" == *.* && "$base" != .* ]]; then
    stem=${base%.*}
    ext=".${base##*.}"
  else
    stem=$base
    ext=""
  fi
  for ((n = 2; n <= 999; n++)); do
    candidate="${dir}/${stem}_offload_${n}${ext}"
    if [[ ! -e "$candidate" && ! -L "$candidate" ]]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  return 1
}

offload_one_folder() {
  local date_name=$1 reason=$2 eff_age=$3
  local hot_dir="$HOT_ROOT/sorted/$date_name"
  local cold_dir="$COLD_ROOT/sorted/$date_name"

  if ! safe_existing_dir "$hot_dir"; then
    log "SKIP $date_name: unsafe or missing hot directory"
    return 2
  fi

  # Refuse symlinks, FIFOs, sockets, or device nodes anywhere inside hot_dir.
  local special
  special=$(find "$hot_dir" ! -type d ! -type f -print -quit 2>/dev/null || true)
  if [[ -n "$special" ]]; then
    log "SKIP $date_name: contains non-regular entry ($special)"
    return 1
  fi

  # Check open handles before touching array or copying.
  if dir_is_busy "$hot_dir"; then
    log "SKIP $date_name: file(s) currently open"
    return 2
  fi

  local fbytes
  fbytes=$(folder_size_bytes "$hot_dir")

  if [[ "$DRY_RUN" == 1 ]]; then
    log "DRY-RUN would offload $date_name (reason=$reason, effective_age=${eff_age}d, size=$(human_bytes "$fbytes"))"
    DRY_BYTES=$((DRY_BYTES + fbytes))
    FOLDERS_DONE=$((FOLDERS_DONE + 1))
    return 0
  fi

  if ! ensure_cold_sorted; then
    log "FAILED $date_name: cannot prepare $COLD_ROOT/sorted"
    return 1
  fi
  if [[ -e "$cold_dir" || -L "$cold_dir" ]]; then
    safe_existing_dir "$cold_dir" || {
      log "FAILED $date_name: cold destination is unsafe ($cold_dir)"
      return 1
    }
  else
    if [[ "$ALLOW_NONROOT" == 1 ]]; then
      install -d -m 0775 -- "$cold_dir" || { log "FAILED $date_name: cannot mkdir $cold_dir"; return 1; }
    else
      install -d -m 0775 -o 99 -g 100 -- "$cold_dir" || { log "FAILED $date_name: cannot mkdir $cold_dir"; return 1; }
    fi
  fi

  local rs_out rs_rc=0
  rs_out=$(rsync -a --ignore-existing -- "$hot_dir/" "$cold_dir/" 2>&1) || rs_rc=$?
  if (( rs_rc != 0 )); then
    log "FAILED $date_name: rsync rc=$rs_rc ($(echo "$rs_out" | tail -n 2 | tr '\n' ' '))"
    return 1
  fi

  # Verify every single regular file by size + SHA-256 before deleting anything.
  local -a verified_files=()
  local folder_ok=1
  local files_in_folder=0

  while IFS= read -r -d '' hot_file; do
    local rel=${hot_file#"$hot_dir/"}
    local cold_file="$cold_dir/$rel"
    local before_id after_id hot_size hot_sha cold_size cold_sha

    if [[ -L "$hot_file" || ! -f "$hot_file" ]]; then
      log "FAILED $date_name/$rel: hot file is not a regular file"
      folder_ok=0
      break
    fi

    before_id=$(stat -c '%d:%i:%s:%Z' -- "$hot_file" 2>/dev/null) || {
      log "FAILED $date_name/$rel: cannot stat hot file"
      folder_ok=0
      break
    }
    hot_size=${before_id#*:*:}
    hot_size=${hot_size%:*}
    hot_sha=$(sha256sum -- "$hot_file" 2>/dev/null | awk '{print $1}') || true
    if [[ ! "$hot_sha" =~ ^[0-9a-f]{64}$ ]]; then
      log "FAILED $date_name/$rel: cannot hash hot file"
      folder_ok=0
      break
    fi

    if [[ -L "$cold_file" || ! -f "$cold_file" ]]; then
      log "FAILED $date_name/$rel: cold file missing or unsafe"
      folder_ok=0
      break
    fi
    cold_size=$(stat -c '%s' -- "$cold_file" 2>/dev/null || echo "")
    cold_sha=$(sha256sum -- "$cold_file" 2>/dev/null | awk '{print $1}') || true

    if [[ "$cold_size" != "$hot_size" || "$cold_sha" != "$hot_sha" ]]; then
      # Name collision with different bytes: preserve both via _offload_N suffix.
      local parent_dir leaf alt_file alt_size alt_sha
      parent_dir=${cold_file%/*}
      leaf=${cold_file##*/}
      if ! safe_existing_dir "$parent_dir"; then
        log "FAILED $date_name/$rel: unsafe cold parent for collision copy"
        folder_ok=0
        break
      fi
      alt_file=$(find_alt_dest "$parent_dir" "$leaf") || {
        log "FAILED $date_name/$rel: no free collision suffix"
        folder_ok=0
        break
      }
      if ! cp -p -- "$hot_file" "$alt_file"; then
        log "FAILED $date_name/$rel: collision copy failed -> $alt_file"
        folder_ok=0
        break
      fi
      alt_size=$(stat -c '%s' -- "$alt_file" 2>/dev/null || echo "")
      alt_sha=$(sha256sum -- "$alt_file" 2>/dev/null | awk '{print $1}') || true
      if [[ "$alt_size" != "$hot_size" || "$alt_sha" != "$hot_sha" ]]; then
        log "FAILED $date_name/$rel: collision copy hash mismatch ($alt_file)"
        folder_ok=0
        break
      fi
      log "COLLISION preserved: $date_name/$rel -> ${alt_file#"$COLD_ROOT/sorted/"}"
    fi

    after_id=$(stat -c '%d:%i:%s:%Z' -- "$hot_file" 2>/dev/null || echo "")
    if [[ "$after_id" != "$before_id" ]]; then
      log "FAILED $date_name/$rel: hot file changed during verification"
      folder_ok=0
      break
    fi

    verified_files+=("$hot_file")
    files_in_folder=$((files_in_folder + 1))
  done < <(find "$hot_dir" -type f -print0 2>/dev/null | LC_ALL=C sort -z)

  if (( folder_ok != 1 )); then
    log "ABORT delete for $date_name — hot files left intact"
    return 1
  fi

  # Remove only verified regular files, then prune empty subdirectories.
  local vf
  for vf in "${verified_files[@]}"; do
    rm -f -- "$vf" || {
      log "FAILED $date_name: could not remove verified hot file $vf"
      return 1
    }
  done
  find "$hot_dir" -depth -type d -empty -delete 2>/dev/null || true

  FOLDERS_DONE=$((FOLDERS_DONE + 1))
  FILES_DONE=$((FILES_DONE + files_in_folder))
  BYTES_DONE=$((BYTES_DONE + fbytes))
  update_cold_index || true
  log "OFFLOADED $date_name (reason=$reason, effective_age=${eff_age}d, files=$files_in_folder, size=$(human_bytes "$fbytes"))"
  return 0
}

# --- Main ---
validate_config
if [[ "$ALLOW_NONROOT" != 1 && $(id -u) -ne 0 ]]; then
  echo "ftpdropbox-offload: must run as root" >&2
  exit 1
fi
if [[ "$SKIP_MOUNTPOINT_CHECK" != 1 ]]; then
  mountpoint -q /mnt/user && mountpoint -q /mnt/user0 || exit 0
fi

prepare_lock

HOT_SORTED="$HOT_ROOT/sorted"
if ! safe_existing_dir "$HOT_SORTED"; then
  log "FAILED: hot sorted directory missing or unsafe: $HOT_SORTED"
  exit 1
fi

START_PCT=$(pool_used_pct)
if ! [[ "$START_PCT" =~ ^[0-9]+$ ]]; then
  log "FAILED: cannot read pool usage for $POOL_MOUNT"
  exit 1
fi

# Collect YYYY-MM-DD folders strictly on NVMe (never touches /mnt/user0).
declare -a ALL_DATES=()
declare -A DATE_EFF_AGE=()
declare -a AGE_CANDIDATES=()
declare -a SPACE_CANDIDATES=()

while IFS= read -r entry; do
  base=${entry##*/}
  [[ "$base" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || continue
  safe_existing_dir "$entry" || continue
  date_epoch=$(date_to_epoch "$base") || continue
  date_age_days=$(( (NOW_EPOCH - date_epoch) / 86400 ))
  newest_ct=$(newest_file_ctime "$entry")
  if [[ -z "$newest_ct" ]]; then
    # Empty directory: prune only if strictly older than OFFLOAD_DAYS.
    if (( date_age_days > OFFLOAD_DAYS )); then
      dir_ct=$(stat -c '%Z' -- "$entry" 2>/dev/null || echo "$NOW_EPOCH")
      dir_age_days=$(( (NOW_EPOCH - dir_ct) / 86400 ))
      if (( dir_age_days > OFFLOAD_DAYS )); then
        if [[ "$DRY_RUN" == 1 ]]; then
          log "DRY-RUN would remove empty old dir $base"
        else
          find "$entry" -depth -type d -empty -delete 2>/dev/null || true
        fi
      fi
    fi
    continue
  fi
  ctime_age_days=$(( (NOW_EPOCH - newest_ct) / 86400 ))
  eff_age=$date_age_days
  (( ctime_age_days < eff_age )) && eff_age=$ctime_age_days

  ALL_DATES+=("$base")
  DATE_EFF_AGE["$base"]=$eff_age
  if (( eff_age > OFFLOAD_DAYS )); then
    AGE_CANDIDATES+=("$base")
  elif (( eff_age >= OFFLOAD_MIN_DAYS )); then
    SPACE_CANDIDATES+=("$base")
  fi
done < <(find "$HOT_SORTED" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | LC_ALL=C sort)

# Spin-up-free fast exit: nothing old and NVMe below high-water mark.
if (( ${#AGE_CANDIDATES[@]} == 0 && START_PCT < OFFLOAD_HIGH_WATER_PCT )); then
  exit 0
fi

FOLDERS_DONE=0
FILES_DONE=0
BYTES_DONE=0
DRY_BYTES=0
ERRORS=0
CUR_PCT=$START_PCT
TOTAL_BYTES=$(pool_size_bytes)
USED_BYTES=$(pool_used_bytes)

# Pass 1: Age-based offload (> OFFLOAD_DAYS).
for d in "${AGE_CANDIDATES[@]}"; do
  if (( MAX_FOLDERS > 0 && FOLDERS_DONE >= MAX_FOLDERS )); then
    break
  fi
  offload_one_folder "$d" "age" "${DATE_EFF_AGE[$d]}"
  rc=$?
  (( rc == 1 )) && ERRORS=$((ERRORS + 1))
done

# Pass 2: Space-aware high-water offload (>= HIGH_WATER_PCT -> < LOW_WATER_PCT, protecting < MIN_DAYS).
if [[ "$DRY_RUN" == 1 ]]; then
  if [[ "$TOTAL_BYTES" =~ ^[0-9]+$ && "$USED_BYTES" =~ ^[0-9]+$ ]] && (( TOTAL_BYTES > 0 )); then
    sim_used=$((USED_BYTES - DRY_BYTES))
    (( sim_used < 0 )) && sim_used=0
    CUR_PCT=$(( (sim_used * 100) / TOTAL_BYTES ))
  fi
else
  CUR_PCT=$(pool_used_pct)
fi

if (( CUR_PCT >= OFFLOAD_HIGH_WATER_PCT )); then
  for d in "${SPACE_CANDIDATES[@]}"; do
    if (( MAX_FOLDERS > 0 && FOLDERS_DONE >= MAX_FOLDERS )); then
      break
    fi
    if (( CUR_PCT < OFFLOAD_LOW_WATER_PCT )); then
      break
    fi
    offload_one_folder "$d" "space" "${DATE_EFF_AGE[$d]}"
    rc=$?
    (( rc == 1 )) && ERRORS=$((ERRORS + 1))
    if [[ "$DRY_RUN" == 1 ]]; then
      if [[ "$TOTAL_BYTES" =~ ^[0-9]+$ && "$USED_BYTES" =~ ^[0-9]+$ ]] && (( TOTAL_BYTES > 0 )); then
        sim_used=$((USED_BYTES - DRY_BYTES))
        (( sim_used < 0 )) && sim_used=0
        CUR_PCT=$(( (sim_used * 100) / TOTAL_BYTES ))
      fi
    else
      CUR_PCT=$(pool_used_pct)
    fi
  done
fi

if [[ "$DRY_RUN" == 1 ]]; then
  log "DRY-RUN summary: folders=$FOLDERS_DONE est_freed=$(human_bytes "$DRY_BYTES") NVMe ${START_PCT}% -> ~${CUR_PCT}%"
  exit 0
fi

END_PCT=$(pool_used_pct)
if (( FOLDERS_DONE > 0 || ERRORS > 0 )); then
  msg="FTPDropbox offload: ${FOLDERS_DONE} folder(s), ${FILES_DONE} file(s), $(human_bytes "$BYTES_DONE") moved to parity; NVMe ${START_PCT}% -> ${END_PCT}%"
  (( ERRORS > 0 )) && msg+=" (${ERRORS} error(s))"
  log "$msg"
  if (( ERRORS > 0 )); then
    tg "⚠️ $msg" || true
  else
    tg "📦 $msg" || true
  fi
fi

if (( END_PCT >= OFFLOAD_HIGH_WATER_PCT )) && (( MAX_FOLDERS == 0 )); then
  warn="FTPDropbox offload: NVMe still at ${END_PCT}% (>= ${OFFLOAD_HIGH_WATER_PCT}%) after offloading all eligible dates (> ${OFFLOAD_MIN_DAYS}d). Check FilmscanWorkingDrive."
  log "WARNING: $warn"
  tg "⚠️ $warn" || true
fi

(( ERRORS == 0 ))
