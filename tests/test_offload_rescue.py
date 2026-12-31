"""Generated file tests. No NAS, live media or server connection is required."""

import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import zipfile

import pytest

SCRIPT = Path(__file__).resolve().parents[1] / "contrib/unraid/ftpdropbox-rescue.py"
spec = importlib.util.spec_from_file_location("rescue", SCRIPT)
rescue = importlib.util.module_from_spec(spec)
spec.loader.exec_module(rescue)
DAY = "2026-11-07"


@pytest.fixture()
def roll(tmp_path):
    hot, cold = tmp_path / "hot", tmp_path / "cold"
    src = hot / "sorted" / DAY / "D 1"
    dst = cold / "sorted" / DAY / "D 1"
    hold = src / ".offload-hold"
    hold.mkdir(parents=True)
    dst.mkdir(parents=True)
    (hold / "a.nef").write_bytes(b"original")
    return hot, cold, src, dst, hold, tmp_path / "saved.zip"


def snapshot(roots):
    def evidence(path):
        st = path.lstat()
        return (
            st.st_ino,
            st.st_size,
            st.st_mtime_ns,
            st.st_ctime_ns,
            path.read_bytes() if path.is_file() else None,
        )

    return {path: evidence(path) for root in roots for path in [root, *root.rglob("*")]}


def cli(*args, rc=0):
    out = subprocess.run([sys.executable, SCRIPT, *args], text=True, capture_output=True, timeout=20)
    assert out.returncode == rc, (out.stderr, out.stdout)
    assert "Traceback" not in out.stderr
    if rc:
        assert not out.stdout and out.stderr
        return out.stderr
    return json.loads(out.stdout)


def test_no_change_and_no_misleading_second_copy(roll):
    hot, cold, src, dst, hold, output = roll
    os.link(hold / "a.nef", src / "a.nef")
    (dst / "a.nef").write_bytes(b"foreign1")
    (dst / "a_offload_2.nef").write_bytes(b"original")
    (dst / "a_offload_1000.nef").write_bytes(b"ignore")
    start = snapshot([hot, cold])
    plan = cli("inspect", hot, DAY, "--cold-root", cold)
    row = plan["files"][0]
    assert row["public"]["comparison"] == "same-file"
    assert [r["comparison"] for r in row["cold"]] == ["different", "same-bytes"]
    assert plan == cli("inspect", hot, DAY, "--cold-root", cold)
    assert snapshot([hot, cold]) == start and not output.exists()


def test_save_large_files_duplicate_names_and_unicode(roll):
    hot, cold, src, dst, hold, output = roll
    second = src.parent / "東京 ★" / ".offload-hold"
    second.mkdir(parents=True)
    (second / "a.nef").write_bytes(b"\0\1" * 1100000)
    (second / "B [1].α.raw").write_bytes(b"123")
    start = snapshot([hot, cold])
    info = cli("inspect", hot, DAY, "--cold-root", cold)
    result = cli("save", hot, DAY, "--cold-root", cold, "--expect", info["id"], "--output", output)
    assert result["count"] == 3 and result["bytes"] == 2200011
    assert result["state"] == "saved" and result["id"] == info["id"]
    assert snapshot([hot, cold]) == start
    with zipfile.ZipFile(output) as z:
        assert z.testzip() is None and len(z.namelist()) == 4
        for row in info["files"]:
            p = Path(row["path"])
            assert z.read(row["archive"]) == (src.parent / p.parent / ".offload-hold" / p.name).read_bytes()
    assert not output.stat().st_mode & 0o077
    hot.rename(hot.with_name("source-offline"))
    cold.rename(cold.with_name("array-offline"))
    assert cli("verify", output)["state"] == "verified"


def test_missing_cold_requires_explicit_omission(roll):
    hot, cold, src, dst, hold, output = roll
    cold.rename(cold.with_name("offline"))
    cli("inspect", hot, DAY, "--cold-root", cold, rc=1)
    result = cli("inspect", hot, DAY)
    assert result["cold_inspected"] is False
    assert cli("save", hot, DAY, "--expect", result["id"], "--output", output)["state"] == "saved"


@pytest.mark.parametrize("target", ["held", "public", "cold", "suffix", "new", "same-bytes"])
def test_edit_rejects_old_inspection_even_if_timestamp_restored(roll, target):
    hot, cold, src, dst, hold, output = roll
    (src / "a.nef").write_bytes(b"uploaded")
    (dst / "a.nef").write_bytes(b"coldfile")
    inspected = rescue.inspect(hot, DAY, cold)
    path = {
        "held": hold / "a.nef",
        "cold": dst / "a.nef",
        "public": src / "a.nef",
        "suffix": dst / "a_offload_99.nef",
        "new": hold / "other.nef",
        "same-bytes": hold / "a.nef",
    }[target]
    old = path.stat() if path.exists() else None
    staging = path.with_suffix(".stage")
    staging.write_bytes(path.read_bytes() if target == "same-bytes" else b"changed!")
    os.replace(staging, path)
    if old:
        os.utime(path, ns=(old.st_atime_ns, old.st_mtime_ns))
    with pytest.raises(ValueError, match="Inspect again"):
        rescue.save(hot, DAY, cold, inspected["id"], output)
    assert not output.exists()


@pytest.mark.parametrize("issue", ["empty", "missing", "invalid", "linked", "folder", "same-root"])
def test_invalid_sources_are_never_rescued(roll, issue):
    hot, cold, src, dst, hold, output = roll
    day = DAY
    if issue == "empty":
        (hold / "a.nef").unlink()
        plan = rescue.inspect(hot, day, cold)
        assert plan["empty_holds"] == ["D 1/.offload-hold"]
        with pytest.raises(ValueError):
            rescue.save(hot, day, cold, plan["id"], output)
        return
    if issue == "missing":
        hot = src / "gone"
    elif issue == "invalid":
        day = "2026-02-29"
    elif issue == "linked":
        (hold / "also.nef").symlink_to(hold / "a.nef")
    elif issue == "folder":
        (hold / "folder").mkdir()
    elif issue == "same-root":
        cold = hot
    with pytest.raises((ValueError, OSError)):
        rescue.inspect(hot, day, cold)
    assert not output.exists()


@pytest.mark.parametrize("issue", ["hot", "cold", "existing", "other-archive", "not-zip"])
def test_no_rescue_overwrites_another_file(roll, issue):
    hot, cold, src, dst, hold, output = roll
    if issue in ("hot", "cold"):
        output = (src if issue == "hot" else dst) / "saved.zip"
    elif issue == "existing":
        output.write_bytes(b"other")
    elif issue == "other-archive":
        other = rescue.inspect(hot, DAY)
        rescue.save(hot, DAY, None, other["id"], output)
    else:
        output = output.with_suffix(".raw")
    start = snapshot([hot, cold])
    contents = output.read_bytes() if output.exists() else None
    plan = rescue.inspect(hot, DAY, cold)
    with pytest.raises((ValueError, OSError, zipfile.BadZipFile)):
        rescue.save(hot, DAY, cold, plan["id"], output)
    assert (output.read_bytes() if output.exists() else None) == contents
    assert snapshot([hot, cold]) == start


@pytest.mark.parametrize("when", ["copy", "sync", "link", "after-link", "folder", "race", "editing"])
def test_interruption_and_competing_output(roll, when, monkeypatch):
    hot, cold, src, dst, hold, output = roll
    plan = rescue.inspect(hot, DAY, cold)
    move = os.link
    stream = rescue.transfer

    def interrupt(*args, **kw):
        raise OSError("outage")

    def conflict(a, b):
        if when == "race":
            Path(b).write_bytes(b"a different archive")
        if when == "after-link":
            move(a, b)
        interrupt()

    def edited(source, target=None):
        result = stream(source, target)
        if target:
            (src / "a.nef").write_bytes(b"newer")
        return result

    with monkeypatch.context() as m:
        if when == "copy":
            m.setattr(zipfile.ZipFile, "writestr", interrupt)
        elif when == "sync":
            m.setattr(os, "fsync", interrupt)
        elif when == "folder":
            m.setattr(rescue, "flush_directory", interrupt)
        elif when == "editing":
            m.setattr(rescue, "transfer", edited)
        else:
            m.setattr(os, "link", conflict)
        with pytest.raises((ValueError, OSError)):
            rescue.save(hot, DAY, cold, plan["id"], output)
    assert (hold / "a.nef").read_bytes() == b"original"
    assert not list(output.parent.glob(".offload-rescue-*"))
    if when == "race":
        assert output.read_bytes() == b"a different archive"
        output = output.with_name("alternate.zip")
    published = when in ("folder", "after-link")
    assert output.exists() == published
    if published:
        assert rescue.verify(output)["id"] == plan["id"]
    retry = rescue.save(hot, DAY, cold, rescue.inspect(hot, DAY, cold)["id"], output)
    assert retry["state"] == ("already-saved" if published else "saved")


@pytest.mark.parametrize("part", ["data", "inventory", "truncated", "extra"])
def test_independent_verification_checks_payload_not_just_zip_crc(roll, part):
    hot, cold, src, dst, hold, output = roll
    plan = rescue.inspect(hot, DAY, cold)
    rescue.save(hot, DAY, cold, plan["id"], output)
    with zipfile.ZipFile(output) as z:
        members = {p: z.read(p) for p in z.namelist()}
    if part == "truncated":
        output.write_bytes(output.read_bytes()[:-80])
    else:
        if part == "data":
            members[plan["files"][0]["archive"]] = b"other123"
        elif part == "inventory":
            plan["bytes"] += 1
            members["Inventory.json"] = rescue.encode(plan)
        else:
            members["extra"] = b"unexpected"
        with zipfile.ZipFile(output, "w") as z:
            for name, value in members.items():
                z.writestr(name, value)
    cli("verify", output, rc=1)


def test_incomplete_inspection_cannot_look_like_a_missing_public_file(roll, monkeypatch):
    hot, cold, src, dst, hold, output = roll
    (src / "a.nef").write_bytes(b"newer")
    original = os.lstat

    def deny(path, *args, **kwargs):
        if Path(path) == src / "a.nef":
            raise PermissionError("temporary denial")
        return original(path, *args, **kwargs)

    with monkeypatch.context() as m:
        m.setattr(os, "lstat", deny)
        with pytest.raises(PermissionError):
            rescue.inspect(hot, DAY, cold)
    assert not output.exists()


def test_error_after_link_explains_publication_and_retry(roll, monkeypatch):
    hot, cold, src, dst, hold, output = roll
    link = os.link

    def after_install(old, new):
        link(old, new)
        raise OSError("lost filesystem response")

    monkeypatch.setattr(os, "link", after_install)
    with pytest.raises(ValueError, match="published"):
        rescue.save(hot, DAY, cold, rescue.inspect(hot, DAY, cold)["id"], output)
    assert rescue.verify(output)["state"] == "verified"


@pytest.mark.parametrize("seconds", [0, 1700000001, 2200000000])
def test_archive_preserves_modification_time_without_zip_rounding_loss(roll, seconds):
    import time

    hot, cold, src, dst, hold, output = roll
    stamp = seconds * 1_000_000_000 + 123456789
    os.utime(hold / "a.nef", ns=(stamp, stamp))
    expected = (hold / "a.nef").stat().st_mtime_ns
    plan = rescue.inspect(hot, DAY, cold)
    rescue.save(hot, DAY, cold, plan["id"], output)
    with zipfile.ZipFile(output) as z:
        record = json.loads(z.read("Inventory.json"))["files"][0]
        assert record["held"]["mtime_ns"] == expected
        if seconds > 315532800:
            assert z.getinfo(record["archive"]).date_time == time.gmtime(seconds - seconds % 2)[:6]
