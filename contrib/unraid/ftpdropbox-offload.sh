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
# Keep an explicitly empty setting separate from an unset scheduled default.
DRY_RUN="${DRY_RUN-0}"
COLD_INDEX="${COLD_INDEX:-$HOT_ROOT/.panel/cold-index.json}"
TG_JSON="${TG_JSON:-/mnt/user/appdata/camera-sorter/telegram.json}"
LOG="${LOG:-/var/log/ftpdropbox-offload.log}"
LOCK_FILE="${LOCK_FILE:-/mnt/user/appdata/ftpdropbox-health/offload.lock}"
NOW_EPOCH="${NOW_EPOCH:-$(date +%s)}"
ALLOW_NONROOT="${ALLOW_NONROOT:-0}"
SKIP_MOUNTPOINT_CHECK="${SKIP_MOUNTPOINT_CHECK:-0}"

usage() {
  cat <<'HELP'
Usage: ftpdropbox-offload.sh [--dry-run | --help]
Without arguments this moves eligible folders and removes verified hot files.
Use --dry-run or set DRY_RUN=1 to estimate candidates without copying or removing.
Estimates do not check the destination, reserve space or block scheduled jobs.
HELP
}

parse_mode() {
  if (( $# > 1 )); then usage >&2; exit 2; fi
  if (( $# == 1 )); then
    case "$1" in
      --help|-h) usage; exit 0 ;;
      --dry-run) DRY_RUN=1 ;;
      *) usage >&2; exit 2 ;;
    esac
  fi
  case "${DRY_RUN,,}" in
    1|true) DRY_RUN=1 ;;
    0|false) DRY_RUN=0 ;;
    *) echo "ftpdropbox-offload: set DRY_RUN to 1 for preview or 0 for a live run" >&2; exit 2 ;;
  esac
}

log() {
  local line
  line="[$(date '+%F %T')] $*"
  if [[ "$DRY_RUN" == 1 ]]; then
    echo "$line"
  else
    echo "$line" >> "$LOG"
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
  find "$dir" -name .offload-hold -printf 'HOLD\n' -o -type f -printf '%C@\n' 2>/dev/null | awk '
    BEGIN { max = -1 }
    $1 == "HOLD" { exit 1 }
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
  # BusyBox lsof ignores +D and reports every open file on the host.
  if command -v lsof >/dev/null 2>&1 && [[ $(readlink -f "$(command -v lsof)") != */busybox ]]; then
    lsof +D "$dir" >/dev/null 2>&1 && return 0
    return 1
  fi
  if command -v fuser >/dev/null 2>&1; then
    local hit=0
    while IFS= read -r -d '' f; do
      if fuser -s "$f" 2>/dev/null; then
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
  local LC_ALL=C pair k v max_integer=9223372036854775807
  for pair in \
    "OFFLOAD_DAYS:$OFFLOAD_DAYS" \
    "OFFLOAD_MIN_DAYS:$OFFLOAD_MIN_DAYS" \
    "OFFLOAD_HIGH_WATER_PCT:$OFFLOAD_HIGH_WATER_PCT" \
    "OFFLOAD_LOW_WATER_PCT:$OFFLOAD_LOW_WATER_PCT" \
    "NOW_EPOCH:$NOW_EPOCH" \
    "MAX_FOLDERS:$MAX_FOLDERS"; do
    k=${pair%%:*}
    v=${pair#*:}
    if ! [[ "$v" =~ ^[0-9]+$ ]]; then
      echo "ftpdropbox-offload: $k must be a non-negative integer" >&2
      exit 2
    fi
    # Strip padding before arithmetic. Bash otherwise interprets 030 as
    # octal and can silently treat a malformed limit as unlimited.
    v=${v#"${v%%[!0]*}"}
    v=${v:-0}
    # Equal-length decimal strings compare in C locale without overflow.
    if (( ${#v} > 19 )) || { (( ${#v} == 19 )) && [[ "d$v" > "d$max_integer" ]]; }; then
      echo "ftpdropbox-offload: $k exceeds the supported integer range" >&2
      exit 2
    fi
    printf -v "$k" '%s' "$v"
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
  # Backup locks its stamp directory. Use the same directory with the
  # default layout so neither job can move originals during the other's scan.
  exec 8<"$lock_dir" || { log "FAILED: cannot open state directory"; exit 1; }
  flock -n -E 75 8 || {
    if [[ $? == 75 ]]; then
      log "SKIP offload: another camera job holds the lock"
      exit 0
    fi
    log "FAILED: cannot lock state directory"
    exit 1
  }
  # Keep the lock file for compatibility with older offload jobs.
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
  local dir=$1 base=$2 source=$3 stem ext n candidate peer
  if [[ "$base" == *.* && "$base" != .* ]]; then
    stem=${base%.*}
    ext=".${base##*.}"
  else
    stem=$base
    ext=""
  fi
  for ((n = 2; n <= 999; n++)); do
    candidate="${dir}/${stem}_offload_${n}${ext}"
    # A namesake in the hot folder owns this path even if its bytes match.
    peer="${source%/*}/${candidate##*/}"
    [[ -e "$peer" || -L "$peer" || -L "$candidate" ]] && continue
    # A previous failed retirement can leave an already correct suffix.
    if [[ ! -e "$candidate" ]] || { [[ -f "$candidate" ]] && cmp -s -- "$source" "$candidate"; }; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  return 1
}

file_identity() {
  # Include subsecond ctime and mtime so a same-size edit still invalidates a pair.
  LC_ALL=C stat -c '%d:%i:%s:%.9Z:%.9Y:%f' -- "$@" 2>/dev/null
}

# A successful hash can still be served from dirty pages in memory.
# Flush the whole verified batch before retiring even its first source.
sync_verified_batch() {
  # Keep the NUL-delimited file list on fd 3 while stdin carries the program.
  python3 -I - "$COLD_ROOT" "$1" "$2" 3<&0 <<'PYTHON'
import os
import stat
import sys


def flush(path, *, directory=False):
    flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
    if directory:
        flags |= os.O_DIRECTORY
    fd = os.open(path, flags)
    try:
        if not directory and not stat.S_ISREG(os.fstat(fd).st_mode):
            raise OSError(f"unexpected destination type: {path!r}")
        os.fsync(fd)
    finally:
        os.close(fd)


def sync_batch():
    root, anchor, total = sys.argv[1:]
    with os.fdopen(3, "rb") as items:
        raw = items.read().split(b"\0")
    if len(raw) != int(total) + 1 or raw[-1] != b"":
        raise OSError("incomplete destination list")
    directories = set()
    for name in raw[:-1]:
        target = os.fsdecode(name)
        if not target.startswith(root + "/sorted/") or os.path.realpath(target) != target:
            raise OSError("unexpected destination path")
        flush(target)
        parent = os.path.dirname(target)
        while parent not in directories:
            directories.add(parent)
            if parent == anchor:
                break
            if parent == "/":
                raise OSError("destination parent changed")
            parent = os.path.dirname(parent)
    # Sync child directory entries before publishing their parents.
    for directory in sorted(directories, key=lambda p: (-p.rstrip("/").count("/"), p)):
        flush(directory, directory=True)


try:
    sync_batch()
except (OSError, ValueError) as exc:
    sys.exit(f"destination sync failed: {exc}")
PYTHON
}

# Never unlink a public camera path. A last-second rename can swap in a
# different RAW even after a successful stat. Claim it in a private directory,
# verify the claimed inode, and lease both copies until retirement.
# Missing Python, unsupported leases or an active writer all leave a hold.
retire_verified() {
  python3 -I - "$@" <<'PY'
import fcntl
import os
import signal
import stat
import sys

source, target, pair = sys.argv[1:]
parent, leaf = os.path.split(source)
pending = ".offload-hold"
hold_path = os.path.join(parent, pending, leaf)


def identity(st):
    # Same fields as GNU stat in file_identity. Avoid floating-point timestamps.
    return (st.st_dev, st.st_ino, st.st_size, st.st_ctime_ns, st.st_mtime_ns, st.st_mode)


def parse(line):
    dev, ino, size, ctime, mtime, mode = line.split(":")
    return (int(dev), int(ino), int(size), int(ctime.replace(".", "")),
            int(mtime.replace(".", "")), int(mode, 16))


def retire():
    hot, cold = map(parse, pair.splitlines())
    if hot[:2] == cold[:2] or not all(stat.S_ISREG(s[-1]) for s in (hot, cold)):
        raise OSError("not two independent regular files")
    if os.path.realpath(source) != source or os.path.realpath(target) != target:
        raise OSError("unsafe hot or cold path")
    directory = os.O_DIRECTORY | os.O_NOFOLLOW | os.O_RDONLY
    root = os.open(parent, directory)
    flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
    src = os.open(leaf, flags, dir_fd=root)
    dst = os.open(target, flags)
    if identity(os.fstat(src)) != hot or identity(os.fstat(dst)) != cold:
        raise OSError("verified pair changed before claim")
    # A lease fails if a writer already has the file open. A later write-open
    # requests a lease break. Check for that again just before unlinking.
    signal.signal(signal.SIGIO, signal.SIG_IGN)
    for side, fd in (("source", src), ("destination", dst)):
        try:
            fcntl.fcntl(fd, fcntl.F_SETLEASE, fcntl.F_RDLCK)
        except (AttributeError, OSError) as error:
            raise OSError(f"cannot lease {side} against writes: {error}") from error
    if identity(os.fstat(src)) != hot or identity(os.fstat(dst)) != cold:
        raise OSError("verified pair changed before writer exclusion")
    os.mkdir(pending, 0o700, dir_fd=root)
    held = os.open(pending, directory, dir_fd=root)
    permissions = os.fstat(held)
    if permissions.st_uid != os.geteuid() or permissions.st_mode & 0o077:
        raise OSError("unsafe hold directory")
    try:
        os.rename(leaf, leaf, src_dir_fd=root, dst_dir_fd=held)
        try:
            claimed = os.stat(leaf, dir_fd=held, follow_symlinks=False)
            # Rename changes ctime. The leased descriptor pins the original inode.
            if not os.path.samestat(claimed, os.fstat(src)):
                raise OSError("replacement at claim")
            if identity(os.lstat(target)) != cold:
                raise OSError("destination changed after claim")
            if fcntl.fcntl(dst, fcntl.F_GETLEASE) != fcntl.F_RDLCK:
                raise OSError("destination writer requested access")
            if fcntl.fcntl(src, fcntl.F_GETLEASE) != fcntl.F_RDLCK:
                raise OSError("source writer requested access")
            os.unlink(leaf, dir_fd=held)
        except BaseException:
            # Link first so a newer upload at the public path always wins.
            # On conflict or interruption the claimed file remains recoverable.
            try:
                os.link(leaf, leaf, src_dir_fd=held, dst_dir_fd=root, follow_symlinks=False)
                os.unlink(leaf, dir_fd=held)
            except OSError as error:
                raise OSError(f"inspect retained claim {hold_path!r}: {error}") from error
            raise
    finally:
        try:
            os.rmdir(pending, dir_fd=root)
        except OSError:
            pass


try:
    retire()
except (AttributeError, OSError, ValueError) as exc:
    sys.exit(str(exc))
PY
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
  if ! special=$(find "$hot_dir" \( -name .offload-hold -o \( ! -type d ! -type f \) \) -print -quit 2>/dev/null); then
    log "FAILED $date_name: incomplete safety scan"
    return 1
  fi
  if [[ -n "$special" ]]; then
    log "HOLD $date_name: inspect non-regular entry or interrupted claim ($special)"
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

  if ! command -v python3 >/dev/null 2>&1; then
    log "HOLD $date_name: safe retirement requires Python 3 with Linux file leases"
    return 1
  fi
  # Include the parent of a newly created cold root, even for nested roots.
  local sync_parent=${COLD_ROOT%/*}
  while [[ "$sync_parent" == /* && ! -d "$sync_parent" ]]; do
    sync_parent=${sync_parent%/*}
  done
  sync_parent=${sync_parent:-/}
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

  if [[ "$cold_dir" -ef "$hot_dir" ]]; then
    log "FAILED $date_name: hot and cold directories are the same"
    return 1
  fi

  local rs_out rs_rc=0
  rs_out=$(rsync -a --ignore-existing -- "$hot_dir/" "$cold_dir/" 2>&1) || rs_rc=$?
  if (( rs_rc != 0 )); then
    log "FAILED $date_name: rsync rc=$rs_rc ($(echo "$rs_out" | tail -n 2 | tr '\n' ' '))"
    return 1
  fi

  # Verify every single regular file by size + SHA-256 before deleting anything.
  local -a verified_files=() verified_copies=() verified_ids=()
  local listing_fd listing_pid
  local folder_ok=1
  local files_in_folder=0

  exec {listing_fd}< <(find "$hot_dir" -type f -print0 2>/dev/null | LC_ALL=C sort -z) || return 1
  listing_pid=$!
  while IFS= read -r -d '' hot_file; do
    local rel=${hot_file#"$hot_dir/"}
    local cold_file="$cold_dir/$rel"
    local before_id after_id copy_id hot_size hot_sha cold_size cold_sha

    if [[ -L "$hot_file" || ! -f "$hot_file" ]]; then
      log "FAILED $date_name/$rel: hot file is not a regular file"
      folder_ok=0
      break
    fi

    before_id=$(file_identity "$hot_file") || {
      log "FAILED $date_name/$rel: cannot stat hot file"
      folder_ok=0
      break
    }
    hot_size=${before_id#*:*:}
    hot_size=${hot_size%%:*}
    if ! hot_sha=$(sha256sum -- "$hot_file" 2>/dev/null | awk '{print $1}') || [[ ! "$hot_sha" =~ ^[0-9a-f]{64}$ ]]; then
      log "FAILED $date_name/$rel: cannot hash hot file"
      folder_ok=0
      break
    fi

    if [[ -L "$cold_file" || ! -f "$cold_file" ]]; then
      log "FAILED $date_name/$rel: cold file missing or unsafe"
      folder_ok=0
      break
    fi
    copy_id=$(file_identity "$cold_file") || { folder_ok=0; break; }
    cold_size=${copy_id#*:*:}
    cold_size=${cold_size%%:*}
    if ! cold_sha=$(sha256sum -- "$cold_file" 2>/dev/null | awk '{print $1}') || [[ ! "$cold_sha" =~ ^[0-9a-f]{64}$ ]]; then
      log "FAILED $date_name/$rel: cannot hash cold file"
      folder_ok=0
      break
    fi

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
      alt_file=$(find_alt_dest "$parent_dir" "$leaf" "$hot_file") || {
        log "FAILED $date_name/$rel: no free collision suffix"
        folder_ok=0
        break
      }
      if [[ ! -e "$alt_file" ]] && ! cp -pnT -- "$hot_file" "$alt_file"; then
        log "FAILED $date_name/$rel: collision copy failed -> $alt_file"
        folder_ok=0
        break
      fi
      copy_id=$(file_identity "$alt_file") || { folder_ok=0; break; }
      alt_size=${copy_id#*:*:}
      alt_size=${alt_size%%:*}
      if ! alt_sha=$(sha256sum -- "$alt_file" 2>/dev/null | awk '{print $1}') ||
          [[ -L "$alt_file" || "$alt_size" != "$hot_size" || "$alt_sha" != "$hot_sha" ]]; then
        log "FAILED $date_name/$rel: collision copy hash mismatch ($alt_file)"
        folder_ok=0
        break
      fi
      cold_file=$alt_file
      log "COLLISION preserved: $date_name/$rel -> ${alt_file#"$COLD_ROOT/sorted/"}"
    fi

    before_id+=$'\n'"$copy_id"
    if ! after_id=$(file_identity "$hot_file" "$cold_file") || [[ "$after_id" != "$before_id" ]]; then
      log "FAILED $date_name/$rel: hot or cold file changed during verification"
      folder_ok=0
      break
    fi

    verified_files+=("$hot_file")
    verified_copies+=("$cold_file")
    verified_ids+=("$after_id")
    files_in_folder=$((files_in_folder + 1))
  done <&"$listing_fd"
  exec {listing_fd}<&-
  if ! wait "$listing_pid"; then
    log "FAILED $date_name: incomplete file listing"
    folder_ok=0
  fi

  if (( folder_ok != 1 || files_in_folder == 0 )); then
    log "ABORT delete for $date_name — hot files left intact"
    return 1
  fi

  # Keep the pair check below this barrier. A writer or remount can
  # replace a destination while these syncs are in progress.
  local vf i pair err
  if ! err=$(printf '%s\0' "${verified_copies[@]}" | sync_verified_batch "$sync_parent" "$files_in_folder" 2>&1); then
    log "HOLD $date_name: cold storage could not confirm the copy ($err). Hot files retained."
    return 1
  fi

  # Preflight the whole batch before moving any file out of the public tree.
  if dir_is_busy "$hot_dir"; then
    log "HOLD $date_name: hot folder reopened during verification"
    return 1
  fi
  for i in "${!verified_files[@]}"; do
    if ! pair=$(file_identity "${verified_files[i]}" "${verified_copies[i]}") || [[ "$pair" != "${verified_ids[i]}" ]]; then
      log "ABORT delete for $date_name: verified pair changed during preflight"
      return 1
    fi
  done
  for i in "${!verified_files[@]}"; do
    vf=${verified_files[i]}
    if ! err=$(retire_verified "$vf" "${verified_copies[i]}" "${verified_ids[i]}" 2>&1); then
      log "HOLD $date_name: cannot retire $(printf '%q' "$vf"): $err"
      return 1
    fi
  done
  if ! special=$(find "$hot_dir" ! -type d -print -quit 2>/dev/null) || [[ -n "$special" ]]; then
    log "HOLD $date_name: new files or unreadable folder after retirement"
    return 1
  fi
  find "$hot_dir" -depth -type d -empty -delete 2>/dev/null || true

  FOLDERS_DONE=$((FOLDERS_DONE + 1))
  FILES_DONE=$((FILES_DONE + files_in_folder))
  BYTES_DONE=$((BYTES_DONE + fbytes))
  update_cold_index || true
  log "OFFLOADED $date_name (reason=$reason, effective_age=${eff_age}d, files=$files_in_folder, size=$(human_bytes "$fbytes"))"
  return 0
}

# --- Main ---
parse_mode "$@"
validate_config
if [[ "$ALLOW_NONROOT" != 1 && $(id -u) -ne 0 ]]; then
  echo "ftpdropbox-offload: must run as root" >&2
  exit 1
fi
if [[ "$SKIP_MOUNTPOINT_CHECK" != 1 ]]; then
  if ! mountpoint -q /mnt/user || ! mountpoint -q /mnt/user0; then
    if [[ "$DRY_RUN" == 1 ]]; then
      echo "Preview unavailable: required array mounts are missing." >&2
      exit 1
    fi
    exit 0
  fi
fi

if [[ "$DRY_RUN" == 1 ]]; then
  log "DRY-RUN estimate only: no destination check, transfer or removal"
else
  prepare_lock
fi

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

exec {dates_fd}< <(find "$HOT_SORTED" -mindepth 1 -maxdepth 1 -type d -print0 2>/dev/null | LC_ALL=C sort -z) || exit 1
dates_pid=$!
while IFS= read -r -d '' entry; do
  base=${entry##*/}
  [[ "$base" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || continue
  safe_existing_dir "$entry" || continue
  date_epoch=$(date_to_epoch "$base") || continue
  date_age_days=$(( (NOW_EPOCH - date_epoch) / 86400 ))
  if ! newest_ct=$(newest_file_ctime "$entry"); then
    log "HOLD $base: incomplete age scan or interrupted .offload-hold, inspect before retry"
    [[ "$DRY_RUN" == 1 ]] || tg "⚠️ FTPDropbox offload held for $base. Check the age scan and .offload-hold." || true
    exit 1
  fi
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
  # A short retention setting must still respect the minimum age.
  if (( eff_age > OFFLOAD_DAYS && eff_age >= OFFLOAD_MIN_DAYS )); then
    AGE_CANDIDATES+=("$base")
  elif (( eff_age >= OFFLOAD_MIN_DAYS )); then
    SPACE_CANDIDATES+=("$base")
  fi
done <&"$dates_fd"
exec {dates_fd}<&-
if ! wait "$dates_pid"; then
  log "FAILED: incomplete date listing"
  exit 1
fi

# Spin-up-free fast exit: nothing old and NVMe below high-water mark.
if (( ${#AGE_CANDIDATES[@]} == 0 && START_PCT < OFFLOAD_HIGH_WATER_PCT )); then
  [[ "$DRY_RUN" == 1 ]] && log "DRY-RUN summary: folders=0 est_freed=0 B"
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
  log "DRY-RUN summary: folders=$FOLDERS_DONE est_freed=$(human_bytes "$DRY_BYTES") NVMe ${START_PCT}% -> ~${CUR_PCT}% errors=$ERRORS"
  (( ERRORS == 0 )) || exit 1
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
