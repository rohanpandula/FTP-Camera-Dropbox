#!/usr/bin/env python3
"""Inspect interrupted camera offloads and save only held originals, without clearing a hold."""

import argparse
from datetime import date
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import sys
import tempfile
import time
import zipfile


HOLD = ".offload-hold"
MANIFEST = "Inventory.json"


def require(ok, message):
    if not ok:
        raise ValueError(message)


def encode(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=True).encode()


def sha(value):
    return hashlib.sha256(value).hexdigest()


def fingerprint(st):
    return st.st_dev, st.st_ino, st.st_size, st.st_mtime_ns, st.st_ctime_ns


def present(path):
    # Only a missing entry means absent. A failed lookup must stop review.
    try:
        os.lstat(path)
        return True
    except FileNotFoundError:
        return False


def directory(path):
    absolute = path.absolute()
    require(
        absolute.resolve(strict=True) == absolute and absolute.is_dir(),
        f"Use the real directory path for {path}",
    )
    return absolute


def transfer(source, target=None):
    count = 0
    digest = hashlib.sha256()
    while chunk := source.read(1024 * 1024):
        digest.update(chunk)
        count += len(chunk)
        if target is not None:
            require(target.write(chunk) == len(chunk), "Incomplete archive write")
    return count, digest.hexdigest()


def read_file(path, target=None):
    st = path.lstat()
    require(
        stat.S_ISREG(st.st_mode) and path.resolve(strict=True) == path, f"Expected a regular file at {path}"
    )
    version = fingerprint(st)
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as stream:
        require(fingerprint(os.fstat(fd)) == version, f"File changed before reading {path}")
        size, digest = transfer(stream, target)
        require(
            size == st.st_size
            and fingerprint(os.fstat(fd)) == version
            and fingerprint(path.lstat()) == version,
            f"File changed during read at {path}",
        )
    return dict(size=size, sha256=digest, mtime_ns=st.st_mtime_ns, version=sha(encode(version)))


def compare(path, base, original):
    item = read_file(path)
    if item["version"] == original["version"]:
        result = "same-file"
    elif item["sha256"] == original["sha256"]:
        result = "same-bytes"
    else:
        result = "different"
    return dict(path=path.relative_to(base).as_posix(), comparison=result, **item)


def find_holds(folder):
    def failed(error):
        raise error

    for root, dirs, files in os.walk(folder, onerror=failed):
        require(HOLD not in files, f"Expected a holding directory under {root}")
        for name in sorted(dirs):
            directory(Path(root) / name)
        if HOLD in dirs:
            dirs.remove(HOLD)
            yield Path(root) / HOLD


def cold_matches(root, rel, item):
    if root is None:
        return []
    path = root / rel
    if not present(path.parent):
        # Missing subdirectories are normal for a newly arrived camera.
        require(path.parent.resolve() == path.parent, "Unexpected cold folder path")
        return []
    parent = directory(path.parent)
    name = path.name
    stem, extension = name, ""
    if "." in name and not name.startswith("."):
        stem, suffix = name.rsplit(".", 1)
        extension = "." + suffix
    other = re.compile(re.escape(stem) + r"_offload_(?:[2-9]|[1-9][0-9]{1,2})" + re.escape(extension))
    return [
        compare(p, root, item) for p in sorted(parent.iterdir()) if p.name == name or other.fullmatch(p.name)
    ]


def inspect(hot, day, cold=None):
    require(date.fromisoformat(day).isoformat() == day, "Use a YYYY-MM-DD date")
    hot = directory(hot)
    source = directory(hot / "sorted" / day)
    target = None
    if cold is not None:
        cold = directory(cold)
        require(not os.path.samefile(hot, cold), "The two locations are the same directory")
        target = directory(cold / "sorted") / day
        if present(target):
            directory(target)
    rows, empty = [], []
    for hold in sorted(find_holds(source)):
        entries = sorted(hold.iterdir())
        if not entries:
            empty.append(hold.relative_to(source).as_posix())
        for path in entries:
            require(
                "\\" not in path.name and path.name.encode("utf-8"),
                "Use manual review for ambiguous file names",
            )
            public = hold.parent / path.name
            rel = public.relative_to(source)
            value = read_file(path)
            record = dict(
                path=rel.as_posix(),
                held=value,
                archive=f"photos/{len(rows) + 1:06d}/{path.name}",
                public=compare(public, source, value) if present(public) else None,
                cold=cold_matches(target, rel, value),
            )
            rows.append(record)
    summary = dict(
        format=1,
        day=day,
        files=rows,
        empty_holds=empty,
        cold_inspected=cold is not None,
        bytes=sum(row["held"]["size"] for row in rows),
    )
    return dict(id=sha(encode(summary)), **summary)


def verify(path, expected=None):
    """Read members without extracting anything. Verify content against the embedded record."""
    before = path.lstat()
    require(
        stat.S_ISREG(before.st_mode) and path.resolve(strict=True) == path,
        "Expected a regular recovery archive",
    )
    with zipfile.ZipFile(path, "r") as z:
        raw = z.read(MANIFEST)
        plan = json.loads(raw)
        require(isinstance(plan, dict) and plan.get("format") == 1, "Unexpected archive format")
        key = plan.pop("id")
        require(sha(encode(plan)) == key, "Inventory identifier mismatch")
        plan["id"] = key
        require(
            raw == encode(plan) and (expected is None or plan == expected),
            "Existing archive is from a different inspection",
        )
        rows = plan["files"]
        require(isinstance(rows, list) and len(rows) > 0, "Empty inventory")
        require(z.namelist() == [MANIFEST] + [r["archive"] for r in rows], "Member list changed")
        total = 0
        for n, row in enumerate(rows, 1):
            leaf = Path(row["path"]).name
            require(
                leaf
                and leaf not in (".", "..")
                and "\\" not in leaf
                and row["archive"] == f"photos/{n:06d}/{leaf}",
                "Invalid member name",
            )
            with z.open(row["archive"]) as part:
                size, digest = transfer(part)
            require(
                (size, digest) == (row["held"]["size"], row["held"]["sha256"]),
                "Recovered contents differ from the inventory",
            )
            total += size
        require(total == plan["bytes"], "Inconsistent size")
    require(fingerprint(before) == fingerprint(path.lstat()), "Archive changed during verification")
    return dict(state="verified", id=key, count=len(rows), bytes=total)


def flush_directory(path):
    fd = os.open(path, os.O_DIRECTORY | os.O_RDONLY | os.O_NOFOLLOW)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def save(hot, day, cold, expected, output):
    output = output.absolute()
    parent = directory(output.parent)
    require(output.suffix.lower() == ".zip", "Choose a new .zip file")
    for tree in [hot, cold]:
        if tree is not None:
            require(not output.is_relative_to(directory(tree)), "Choose a destination outside both trees")
    plan = inspect(hot, day, cold)
    require(plan["id"] == expected, "Files changed or inspection ID differs. Inspect again.")
    require(plan["files"], "There are no held photos to save")
    if present(output):
        result = verify(output, plan)
        flush_directory(parent)
        result["state"] = "already-saved"
        return result
    base = directory(hot) / "sorted" / day
    with tempfile.NamedTemporaryFile(prefix=".offload-rescue-", dir=parent) as tmp:
        with zipfile.ZipFile(tmp, mode="w", compression=zipfile.ZIP_STORED, allowZip64=True) as z:
            z.writestr(MANIFEST, encode(plan))
            for row in plan["files"]:
                rel = Path(row["path"])
                # The ZIP timestamp has a 1980 floor and a two-second resolution.
                # Preserve the original nanoseconds separately in Inventory.json.
                seconds = row["held"]["mtime_ns"] // 1_000_000_000
                stamp = time.gmtime(min(4354819198, max(315532800, seconds)))[:6]
                member = zipfile.ZipInfo(row["archive"], stamp)
                with z.open(member, "w", force_zip64=True) as entry:
                    current = read_file(base / rel.parent / HOLD / rel.name, entry)
                require(current == row["held"], "Held file changed. Inspect again.")
        tmp.flush()
        os.fsync(tmp.fileno())
        verify(Path(tmp.name), plan)
        require(inspect(hot, day, cold) == plan, "Inputs changed. Inspect again.")
        try:
            os.link(tmp.name, output)
        except OSError as error:
            if present(output) and os.path.samestat(os.lstat(output), os.fstat(tmp.fileno())):
                raise ValueError(
                    f"Archive published but confirmation was interrupted. Repeat save to recheck {output}"
                ) from error
            raise
    try:
        flush_directory(parent)
        result = verify(output, plan)
    except Exception as error:
        raise ValueError(
            f"Archive published but final confirmation failed. Keep the hold and verify {output}: {error}"
        ) from error
    result["state"] = "saved"
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    group = parser.add_subparsers(dest="mode", required=True)
    for mode in ("inspect", "save"):
        sub = group.add_parser(mode, allow_abbrev=False)
        sub.add_argument("hot_root", type=Path)
        sub.add_argument("day", help="YYYY-MM-DD folder below sorted")
        sub.add_argument("--cold-root", type=Path, help="Compare copies under the mounted cold root")
        if mode == "save":
            sub.add_argument("--expect", required=True, help="ID from the reviewed inspection")
            sub.add_argument("--output", type=Path, required=True, help="New ZIP outside both trees")
    group.add_parser("verify", allow_abbrev=False).add_argument("archive", type=Path)
    args = parser.parse_args()
    try:
        if args.mode == "verify":
            result = verify(args.archive.absolute())
        elif args.mode == "inspect":
            result = inspect(args.hot_root, args.day, args.cold_root)
        else:
            result = save(args.hot_root, args.day, args.cold_root, args.expect, args.output)
    except (OSError, ValueError, RuntimeError, KeyError, TypeError, zipfile.BadZipFile) as error:
        print(f"Hold unchanged. {error}", file=sys.stderr)
        return 1
    print(json.dumps(result, indent=2, ensure_ascii=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
