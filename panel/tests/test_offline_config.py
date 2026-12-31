"""Exercise the real routes and queue scan in a disposable panel directory."""
import json
import os
from pathlib import Path
import sys
import tempfile

import pytest
from fastapi.testclient import TestClient

_panel_root = tempfile.TemporaryDirectory()
os.environ.setdefault("DATA_ROOT", _panel_root.name)
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import app


@pytest.fixture
def panel(tmp_path, monkeypatch):
    data = tmp_path.resolve()
    for key, value in {
        "DATA": data, "PANEL_DIR": data / ".panel", "CONFIG_PATH": data / ".panel/config.json",
        "INCOMING": data / "incoming", "RESERVED": {data / "incoming", data / ".panel"},
    }.items():
        monkeypatch.setattr(app, key, value)
    app.PANEL_DIR.mkdir()
    app.INCOMING.mkdir()
    # Don't start the background workers.
    return TestClient(app.app)


def test_offline_folder_survives_unrelated_save_and_remount(panel):
    folder = app.DATA / "SD card"
    folder.mkdir()
    presets = [{"label": "manual", "lens_model": "Lens 50"}]
    original = {"features": {"lens_massage": False}, "lens_presets": presets,
                "watched_folders": [str(folder)]}
    assert panel.put("/api/config", json=original).status_code == 200
    folder.rmdir()
    offline_view = panel.get("/api/config").json()
    assert panel.put("/api/config", json={"features": {"ask_on_unknown": False}}).status_code == 200
    folder.mkdir()
    after = json.loads(app.CONFIG_PATH.read_text())
    assert not after["features"]["lens_massage"]
    assert not after["features"]["ask_on_unknown"]
    assert after["lens_presets"] == presets
    assert after["watched_folders"] == [str(folder)]
    assert not offline_view["_invalid"]


def test_only_prior_offline_paths_can_be_retained(panel):
    old = str(app.DATA / "old")
    app.save_config({"watched_folders": [old]})
    before = app.CONFIG_PATH.read_bytes()
    for added in (str(app.DATA / "new"), str(app.INCOMING), str(app.DATA.parent)):
        response = panel.put("/api/config", json={"watched_folders": [old, added]})
        assert response.status_code == 400
        assert app.CONFIG_PATH.read_bytes() == before
    assert panel.put("/api/config", json={"watched_folders": []}).status_code == 200
    assert panel.put("/api/config", json={"watched_folders": [old]}).status_code == 400


@pytest.mark.parametrize("invalid", [b"{", b'{"features": {"watch_funnel": "no"}}'])
def test_unreadable_or_invalid_cannot_be_replaced_by_default_merge(panel, invalid):
    app.CONFIG_PATH.write_bytes(invalid)
    assert panel.get("/api/config").json()["_invalid"]
    result = panel.put("/api/config", json={"features": {"watch_funnel": False}})
    assert result.status_code == 409
    assert app.CONFIG_PATH.read_bytes() == invalid


def test_scan_skips_disconnected_folder_but_keeps_sibling(panel, monkeypatch):
    folders = [app.DATA / name for name in ("lost", "good")]
    for folder in folders:
        folder.mkdir()
    app.save_config({"watched_folders": list(map(str, folders))})
    clip = folders[1] / "shot.NEF"
    clip.write_bytes(b"intact")
    os.utime(clip, (1, 1))
    scan = os.scandir

    def disconnect(path):
        if path == folders[0]:
            raise FileNotFoundError()
        return scan(path)

    monkeypatch.setattr(os, "scandir", disconnect)
    app.funnel_once()
    assert (app.INCOMING / clip.name).read_bytes() == b"intact"
